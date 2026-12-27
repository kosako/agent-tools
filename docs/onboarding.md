# Onboarding / Architecture

このドキュメントは、`agent-tools` に新しく参加する人 / AI agent が、
**全体像・設計・現在地・今後の予定**を一度に把握するための入口です。

詳細な個別仕様は各 docs にリンクします。コードは `file` (`Module.method`) 形式で
参照します (行番号は陳腐化しやすいので使いません)。

## 1. このプロジェクトは何か

`agent-tools` は、再利用可能な AI agent asset (skills / prompts / workflows /
agent definitions / instruction templates / scripts / plugins) を **管理・運用するフレームワーク**です。
asset を量産することが目的ではなく、**asset を安全に検証・生成・配置する仕組み**が本体です。

- Codex と Claude Code の共通 source repository。OpenCode には plugin だけを配る (#295)。
- `shared/` の source asset から、tool 別 artifact を生成して各 tool home に配置する。
- public repository 前提。secrets / private planning 情報は tracked file に入れない。
- `dotfiles` とは別 repository。境界は [boundary-with-dotfiles](boundary-with-dotfiles.md)。

## 2. 全体像 (pipeline)

asset は左から右へ流れる。各段は依存ゼロ・network 不要の Ruby script。

```text
shared/<category>/personal-*        ← source asset + manifest (sidecar .asset.yml / directory asset.yml)
        │
        ▼  check-manifests.sh       schema 検証 (CheckManifests::Runner)
        │
        ▼  check-injection.sh       static prompt injection 検査 (CheckInjection::Runner)
        │
        ▼  build.sh                 generated/<tool>/ に skill / instruction / script / plugin を生成 + marker 埋め込み
        │                           (tool ごとに配れる kind は ArtifactTargets::TOOL_KINDS の組だけ)
        │
        ▼  register.sh              generated/catalog.json に「配ってよいか」を記録
        │
        ▼  connect.sh               instruction のみ: 所有ファイルを確立し CLAUDE.md に
        │  (--apply, 初回のみ)        import を繋ぐ (skill は不要 / sync が直接 create)
        │
        ▼  sync.sh                  catalog を見て registered のものだけ tool home に配置
                                    (default dry-run / --apply で実書き込み)

  status.sh / doctor.sh             pipeline の状態を read-only で観測
```

実行は手動。典型的には `setup.sh` で build → register → connect → sync を通す
(dry-run で確認 → `setup.sh --apply`)。`--apply` は、配る元が手元の `origin/main` と同じかを先に
照合する (#1094)。setup は register の exit 3 (`human_review_required` の entry がある。承認が要るのに
有効な承認が無いもの) を致命にせず先へ進む。個別に `build.sh && register.sh && sync.sh` と繋ぐと、
`human_review_required` の entry が 1 つでもあれば sync に進まない。個別に回して instruction を初めて配るときは sync の前に
`connect.sh --apply` で所有を確立する(冪等・初回のみ)。connect は catalog に registered な
instruction entry が無いと skip するので、register の後に回す。sync は register と connect の両方の後。
図の順 (`setup.sh` と同じ build → register → connect → sync) は推奨ではなく必須の順。CI は PR ごとに
全 self-test と check-manifests / check-injection / build / register / status / doctor を回す
(connect と sync は self-test が一時 home で確かめ、一周の中では回さない)。新環境への install / update 手順は
[install-and-usage](install-and-usage.md)。

## 3. コンポーネントとコードの場所

| 役割 | entrypoint | 実装 (module / 主要 method) |
| --- | --- | --- |
| asset の発見・読み込み (共通基盤) | — | `scripts/lib/assets.rb` (`Assets.load_all` / `manifest_paths` / `sources_by_name` / `manifest_digest`) |
| artifact_kind / 配置先 path 解決 (共通基盤) | — | `scripts/lib/artifact_targets.rb` (`ArtifactTargets.resolve` / `target_path` / `TOOL_KINDS` / `tool_supports?` / `CATALOG_VERSION`) |
| 致命 gate (安全判定の source of truth) | — | `scripts/lib/gate.rb` (`Gate.evaluate` / `Gate.fatal_errors`) |
| manifest schema 検証 | `check-manifests.sh` | `scripts/lib/check_manifests.rb` (`CheckManifests::Runner#run`) |
| static prompt injection 検査 | `check-injection.sh` | `scripts/lib/check_injection.rb` (`CheckInjection::Runner#run`, `PATTERNS`) |
| credential 隔離 acceptance 判定 | `check-credential-isolation.sh` | `scripts/lib/check_credential_isolation.rb` (`CheckCredentialIsolation.judge`) |
| skill routing acceptance 判定 | `check-skill-routing.sh` | `scripts/lib/check_skill_routing.rb` (`CheckSkillRouting.evaluate`) |
| skill の挙動の評価の判定 | `check-skill-behavior.sh` | `scripts/lib/check_skill_behavior.rb` (`CheckSkillBehavior.verdict`) |
| build (生成 + marker) | `build.sh` | `scripts/lib/build.rb` (`Build::Runner#run`, `Build.build_id_for`, `Build.run_gates`) |
| instruction marker の生成・解析 | — | `scripts/lib/instruction_marker.rb` (`InstructionMarker.render` / `parse`) |
| plugin marker (先頭 1 行 JS コメント) の生成・解析 | — | `scripts/lib/plugin_marker.rb` (`PluginMarker.render` / `parse` / `managed?` / `matches?`) |
| skill / script の YAML marker の生成・解析 | — | `scripts/lib/yaml_marker.rb` (`YamlMarker.render` / `read_file` / `managed?`) |
| register (catalog 生成) | `register.sh` | `scripts/lib/register.rb` (`Register::Runner#run`, `catalog_entries`) |
| catalog の共有 reader (sync / connect / status / doctor) | — | `scripts/lib/catalog.rb` (`Catalog.read`) |
| connect (instruction 所有確立) | `connect.sh` | `scripts/lib/connect.rb` (`Connect::Runner#plan` / `apply`) |
| sync (配置) | `sync.sh` | `scripts/lib/sync.rb` (`Sync::Runner#plan` / `plan_for_entry` / `apply`) |
| status (観測) | `status.sh` | `scripts/lib/status.rb` (`Status::Runner#report`, `target_state`) |
| doctor (環境点検) | `doctor.sh` | `scripts/lib/doctor.rb` (`Doctor::Runner#run`, `check_catalog`)、body の検査は `scripts/lib/body_check.rb` (`BodyCheck.run`) |
| psych 3/4 両対応 YAML loader | — | `scripts/lib/yaml_util.rb` (`YamlUtil.load`) |
| vendor する takt の policy の include の展開 (#622) | `expand-vendored-policy.sh` | `scripts/lib/expand_vendored_policy.rb` (`ExpandVendoredPolicy.expand`) |

補助: 実機の probe 4 本 (`probe-credential-isolation.sh` / `probe-skill-routing.sh` / `probe-skill-behavior.sh` / `probe-opencode-plugin.sh`。
network と各 CLI に依存し、CI では回さない。[scripts/README](../scripts/README.md))。分類器の不変条件の試行の入口
`probe-classifier-invariants.sh` は network を使わず、分類器が `read` と区分した command を `sandbox-exec` の隔離の中で
走らせて確かめる ([classifier-invariants](classifier-invariants.md)。self-test は CI で走る)。共有 lib は CLI 引数解析
(`scripts/lib/cli.rb`)、sync / connect の plan 表示と集計 (`scripts/lib/plan_report.rb`)、sync / connect が配置先を
一時 file + rename で入れ替える書き込み (`scripts/lib/file_replace.rb`)、literal な directory の下の
glob (`scripts/lib/path_glob.rb`)、directory skill の `evals/evals.json` 検査 (`scripts/lib/check_evals.rb`。
CI の self-test が通す)。

self-test は `scripts/tests/*-test.sh`。各 entrypoint に対応するほか、配布される shared script
asset (safe-gh / safe-gh-hook など) にも純ロジックの test がある。

## 4. 安全モデル (このフレームワークの核心)

### 4.1 致命 gate を一箇所に集約

安全判定の唯一の真実は `scripts/lib/gate.rb` の `Gate.evaluate` (build は error だけを返す `Gate.fatal_errors` を使う)。
**build と register が同じ gate を呼ぶ**ので、同じ asset への合否は必ず一致する。register は gate が作った injection の
finding と manifest の一覧をそのまま medium の帰属に使い、同じ検査を走らせ直さない (#569)。

致命 gate (どれか 1 つでも該当すれば fail):

- root に `shared/` が無い (agent-tools の repo ではない。空の generated/ と catalog で上書きしないため、#305)
- manifest validation error (`CheckManifests`)
- static injection の high finding (`CheckInjection`)
- manifest 宣言 risk が `high` (prompt_injection / privacy)
- `review.human_review: rejected`

medium の扱いは段階で異なる:

- **build** (`Build.run_gates`): medium で止めない。artifact は中間物として生成する。
- **register** (`Register::Runner#run`): medium を `review.human_review` と
  突き合わせ、catalog に `registered` / `human_review_required` を記録する。
  script / plugin に解決される asset と、宣言 risk が `medium` / `unknown` の asset も、finding の
  有無によらず承認が要る (`Register::Runner#review_needed?`。承認の根拠は [register-catalog](register-catalog.md)
  の「承認の意味と根拠」)。
- **sync** (`Sync::Runner#plan_for_entry`): catalog を読み、`registered` の artifact
  だけ配置する。`human_review_required` / catalog 不在は理由つきで skip。

「build は生成する、承認が要るのに有効な承認が無いものは sync が止める」という一貫した流れ。
詳細は [register-catalog](register-catalog.md)。

### 4.2 prompt injection 検査の二層構造

- **必須層**: 自前 static checker (`check-injection.sh`)。依存ゼロ・network 不要・常に動く。
- **opt-in 拡張層** (未実装): 外部 skill scanner (NVIDIA skillspector /
  Cisco skill-scanner)。SARIF 契約・有効時 fail-closed。設計は GitHub Issue #43。

詳細は [prompt-injection-check](prompt-injection-check.md)。

### 4.3 配置の安全則

- 生成・配置対象は `personal-` prefix の asset のみ。
- skill の配置先は `<tool home>/skills/personal-*` のみ。instruction は connect が確立した
  所有ファイル (`~/.codex/AGENTS.md` / `~/.claude/agent-tools/CLAUDE.md`) のみ。script は
  `<tool home>/agent-tools/scripts/personal-*` (sidecar marker つき)。plugin は
  `<opencode home>/plugins/personal-*.js` のみ (opencode home の `skills/` と `agent-tools/` は
  走査しない)。禁止 target (auth / cache / sessions / config / OpenCode の `opencode.json` /
  `node_modules` 等) には構造的に到達しない。詳細は [sync-policy](sync-policy.md)。
- tool と artifact_kind の組は `ArtifactTargets::TOOL_KINDS` が正本 (codex / claude-code は
  skill / instruction / script、opencode は plugin)。build の生成と prune、sync の plan と prune、
  status の列挙、doctor の表示はこの組だけを回し、表に無い組は check-manifests が error にする
  ([tool-compatibility](tool-compatibility.md))。
- agent-tools management marker (`.agent-tools-managed.yml`、instruction / plugin は本体先頭の
  1 行コメント) を持つ target だけ更新。unmanaged な同名 target / symlink は上書きせず conflict で停止。
- sync は default dry-run。書き込みは `--apply` 明示が必須。

### 4.4 一貫した identity

- asset name は repository 全体で一意 (`CheckManifests` が重複検出)。生成 artifact の
  path になるため。
- `build_id` = source content の sha256 (`Build.build_id_for`)。build の marker、
  catalog、doctor の鮮度判定すべてが同じ hash を使う。

## 5. データの流れ (何がどこに書かれるか)

| データ | 置き場所 | tracked? | 書く主体 |
| --- | --- | --- | --- |
| source asset + manifest | `shared/<category>/` | yes | 人間 |
| 生成 skill artifact + marker | `generated/<tool>/skills/` | no (ignored) | build |
| 生成 instruction artifact + marker | `generated/<tool>/instructions/` | no (ignored) | build |
| 生成 script artifact + sidecar marker | `generated/<tool>/scripts/` | no (ignored) | build |
| 生成 plugin artifact (先頭行 marker) | `generated/opencode/plugins/` | no (ignored) | build |
| catalog (登録状態) | `generated/catalog.json` | no (ignored) | register |
| 配置済み skill | `~/.codex` `~/.claude` の `skills/personal-*` | — | sync (--apply) |
| 配置済み instruction | `~/.codex/AGENTS.md` / `~/.claude/agent-tools/CLAUDE.md` | — | connect (確立) / sync (更新) |
| 配置済み script | `~/.codex` `~/.claude` の `agent-tools/scripts/personal-*` | — | sync (--apply) |
| 配置済み plugin | `~/.config/opencode/plugins/personal-*.js` | — | sync (--apply) |
| status JSON | stdout のみ | — | status |

原則: **manifest = 変更の作者が PR で宣言する metadata、catalog = 機械が計測した結果**。
check 結果を manifest に書き戻さない (diff churn を避ける)。

## 6. ここまでの流れと現在地

設計を先に固めてから実装する方針で進めてきた。主な足跡:

1. scaffold + 方針 docs (boundary / sync-policy / injection-check / compatibility)。
2. asset manifest schema 設計 → manifest validator 実装。
3. static injection checker 実装。
4. dotfiles 連携用の status / manifest contract 設計。
5. build adapters → dry-run sync → status → doctor → register を順に実装。
6. CI 導入 + hardening (SHA pin / Dependabot)。
7. register / catalog 設計 (catalog 形式・check 結果の扱いを確定)。
8. 中間 review でバグ・設計乖離を洗い出し、A/B/C 群を修正。
9. **pipeline 統合 (#44/#45)**: gate を一箇所に集約し、build/register の判定一致 +
   sync が catalog を尊重するように再構成。asset discovery を `assets.rb` に集約。

**現在地**: check-manifests / check-injection / check-credential-isolation / build /
register / connect / sync / status / doctor / setup の pipeline の 10 script が揃い (`scripts/*.sh` は
ほかに check-skill-routing・check-skill-behavior と probe 4 本)、各 entrypoint に
self-test が対応して CI で回る (加えて配布 script asset の純ロジック test)。gate 一本化で
安全判定が pipeline 全体で一貫した状態。

`shared/` には実 asset が 52 個 (source kind は skill 13 / workflow 1 / instruction 1 / script 36 / plugin 1) 入っている
(2026-12-19、[Assets.load_all](../scripts/lib/assets.rb) による manifest 集計)。
directory 形式 skill・複数 target・script kind (safe-gh / hook など)・内容に紐づく承認の gate
を持つ medium asset (`personal-asset-miner` の runtime-state) まで、多様な asset 形状で
pipeline を実証済み。skill 作成は skill-creator で `shared/skills/<name>/` に作り、
check/build/register → PR → 相互レビュー → merge → sync の確立フローで回す。撤去も
`sync --prune` で対称に回る (`shared/` から消した asset の deployed コピーを marker-gated
で撤去、#154)。

workflow も build 後に `artifact_kind=skill` へ解決されるため、runtime skill inventory は source
directory の件数ではなく catalog の `artifact_kind` で数える。現行 14 skill の境界と routing
query set は [skill routing contracts](skill-routing-contracts.md) を参照 (件数の正本は同 doc の inventory)。description を変えるときは
[skill routing acceptance](skill-routing-acceptance.md) の harness で両 tool の before / after
(発火した skill と token 量) を実測する (#280)。

## 7. 今後の予定 (open issue)

open issue の**正本は GitHub Issues** (この一覧は代表的な設計系のみで、網羅しない)。

- **#43 external skill scanner 連携**: 設計確定済み、実装は需要待ち
  (script を含む skill を扱う時 or CI に pip 層を足す時)。

OpenCode plugin の init の目印 (#343) は、plugin 側と公開契約 ([boundary-with-dotfiles](boundary-with-dotfiles.md)
「OpenCode plugin の init の目印」) を実装し、OpenCode 1.18.30 の実機で確かめて close した。log を読む
doctor の reader は dotfiles 側の follow-up (kosako/dotfiles#311)。前提の実測は
[opencode-plugin-probe](opencode-plugin-probe.md)。

追加 artifact kind (#24。`agent` 定義や共有 reference を独立 kind にする設計) は not planned で
close した。配れる tool と kind の組は 4 章の `ArtifactTargets::TOOL_KINDS` (skill / instruction /
script / plugin) のまま。

## 8. 開発ワークフロー

この repository 自体の進め方は
[personal-project-operating-loop](../shared/workflows/personal-project-operating-loop.md)
に従う。要点:

- 作業単位は GitHub Issue に切り、変更は PR で管理する。
- Issue ごとに branch → 実装 → self-test → public safety check → PR → CI green →
  相互レビュー (author ≠ reviewer、`personal-review-request`) → merge の前の検査 → squash merge。
  個人 project の merge の条件は、配備済みの `personal-merge-preflight` で確かめる ([merge-preflight](merge-preflight.md))。
- project planning / management docs は repository 外で別管理 (tracked file に
  tool 名や URL を書かない)。
- commit / PR 前に public safety check: secrets / private path / planning tool の
  情報が tracked file に入っていないか確認する。
- 作業単位 (Issue) の状態は local の packet (`.agent-packets/<issue>.md`) で agent 間に
  受け渡す。規約は [agent-packets](agent-packets.md)。
- herdr の上で作業単位を同時に進めるときの範囲 (1 + 1)、tab / pane の命名、dashboard、通知は
  [herdr-operations](herdr-operations.md)。
- 投稿の前の 3 つの検査 (文体・目印・public-safety の gate) は、配備済みの `personal-post-check` で 1 回にまとめて
  かけられる ([post-check](post-check.md)。投稿は別の呼び出しのまま)。
- 人が merge する PR の merge の検知は、配備済みの `personal-pr-merge-wait` が受け持つ ([pr-merge-wait](pr-merge-wait.md)。
  検知だけで、merge の後の手順は operating-loop)。
- 参照先の note (`.agent-context.local.md`) の書き換えは、人が自分の terminal で配備済みの `personal-context-note-apply` を
  実行して行う ([context-note-apply](context-note-apply.md)。agent は案の file と 1 行の command を渡すまで)。
- read-only の Codex (review・監査・反証・相談) の起動と回収は、配備済みの `personal-codex-launch` が受け持つ
  ([codex-launch](codex-launch.md)。起動の境界と完了の判定の正本は、各 skill の LAUNCH のまま)。
- `personal-codex-worker` の後始末が退避した clone のうち、退避から 14 日を過ぎたものは、配備済みの
  `personal-cleaned-clone-prune` で、次の後始末の終わりに消す ([cleaned-clone-prune](cleaned-clone-prune.md)。既定は dry-run)。
- 挙動を変える Issue では、実装の前に、別系列の AI に「読んで気づいたこと」と期待値の表を書いてもらう
  ([expectation-table](expectation-table.md)。#768)。
- session の途中の目的・段・結果・未解決の判断は、`personal-session-progress` で local に保存・表示できます
  ([session-progress](session-progress.md)。packet と handoff の分担も同 doc)。
- user が頼んだ週ごとの tool の使い方 (使い切り・節約と、実装の寄せる先) は、`personal-usage-plan` で local の設定 file に
  置き、割当のときに読みます ([usage-plan](usage-plan.md)。期限はその tool の週の reset 時刻まで)。
- 開発の流れを外から数えるための目印 (trailer・Issue との紐付け・review の結果の 5 行・`escape` の label) の
  約束は [work-markers](work-markers.md)。

新しく入る AI agent はまず `AGENTS.md` (この repository での振る舞い) と
本ドキュメントを読むとよい。
