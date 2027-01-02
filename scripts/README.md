# Scripts

pipeline scripts (build / register / connect / sync / status / doctor と各種 check) は
network access なしで実行できます。実装は macOS 標準の Ruby (YAML stdlib) で、追加 gem は
不要です (status / doctor は repo 状態の確認に `git` 実行ファイルを使う。無い環境でも
crash せず該当項目が degrade するだけ)。directory skill を持つ git の checkout (root の直下に `.git` がある) では、
check-manifests・build・register も git の無視する entry の検査 (#998) に `git` を使い、起動できないと止まります
(status の `manifest_validation` は `fail`、doctor は exit 1 になる)。**例外は `probe-credential-isolation.sh`、
`probe-skill-routing.sh`、`probe-skill-behavior.sh`、`probe-opencode-plugin.sh`**: 1 つ目は credential 隔離の
実機検証 harness で `gh` / `git` / `curl` と network に、2 つ目は skill routing の実機観測で、3 つ目は skill の
挙動の実機観測で、どちらも `claude` / `codex` CLI と network に、4 つ目は OpenCode plugin の前提の実機観測で
`opencode` CLI と network (起動時の npm install) に依存します (いずれも CI では実行しない。下記該当節)。
`probe-classifier-invariants.sh` は network を使いませんが、macOS の `sandbox-exec` と `git` が要ります (下記該当節)。

`tests/` の self-tests と repository checks は CI (`.github/workflows/test.yml`) で
PR / push ごとに実行されます。

self-tests は `tests/lib/run-all.rb` が 3 本ずつ並べて走らせます (#726)。手元で全部を走らせるときも使えます。
そのときは、CI と同じく Node.js 18.1 以上が `PATH` に要ります。版は `node --version` で確かめます (下限の正本は
`.github/workflows/test.yml` の step の `Assert runner Node meets the test floor`)。`safe-run-test.sh`・`opencode-plugin-test.sh`・
`probe-opencode-plugin-test.sh` は node を使い、無ければ落ちます。全部を走らせる command は
`ruby scripts/tests/lib/run-all.rb --jobs 4` です。memory と時間の上限は `run-all.rb` が test ごとに付けるので、外側を
`personal-safe-run` で包む必要はありません (下の「test ごとの上限」)。
`run-all.rb` を使わずに test を 1 本だけ直接走らせるときは、UTF-8 の locale が必要です。
test は自分の一時 dir の中だけを書き換えます。repo の作業ツリー、HOME、決まった path、決まった port は、並んで走るほかの
test と共有です。実時間の上限に厳しく、並べると揺れる test は、`run-all.rb` の表 (`ALONE`) に理由と一緒に入れます。
`ALONE` の test は、ほかの test (下の `LANE` を含む) が全部終わった後に走らせ、ほかの test とは重ねません。`ALONE` の
test どうしは 2 本 (`ALONE_JOBS`) まで並べます。`--jobs` が 1 なら 1 本ずつです (#910)。
待つ時間が大半で CPU をほとんど使わない test (今は `ci-runner-test.sh`) は、表 (`LANE`) に理由と一緒に入れます。
並べる数に数えずに、最初から走らせます。ほかの test は、表 (`ORDER`) の長い test を先に起動し、残りを名前の順に
起動します (#910)。`ORDER` の秒は CI の目安で、古くなっても結果は変わらず、詰め方が悪くなるだけです。

test ごとの上限 (#1030): `run-all.rb` は、test を 1 本ずつ repo の `shared/scripts/personal-safe-run.rb` で包みます。上限を超えた
test はその 1 本だけが止まり、失敗の行に理由が出ます。残りの test は最後まで走ります。

- 上限の値は `run-all.rb` の `LIMITS` です。`--max-footprint-mb` と `--max-seconds` で変えられます。CI も手元も同じ値で走ります。
  `--dir` を渡したときは、どちらかの option を渡したときだけ包みます。
- 上限は test 1 本の値です。同時に走るのは `--jobs` の本数に `LANE` の本数を足した数なので、全体の memory の目安は、その本数を
  掛けた値です。保証ではありません。`personal-safe-run` は 0.25 秒ごとに測るので、次に測るまでは上限を超えられます。包まない test と
  `personal-safe-run` 自身の memory も数えません。
- 外側から `run-all.rb` をまとめて `personal-safe-run` で包んでも、memory の上限は test に届きません。test は別の process group で
  走り、`personal-safe-run` は自分が起動した group だけを測るためです。
- `--dir` を渡さないとき、`safe-run-test.sh` は包みません (`UNGUARDED` の表)。`personal-safe-run` が壊れて常に成功を返しても、この test が失敗を出せるように
  するためです。`--dir` を渡したときは表を使わないので、上限を渡せばすべての test を包みます。
- INT か TERM で止めると、包んだ test の後始末は `personal-safe-run` が行います。TERM を無視する test があると、終わるまで数秒かかります。
  `run-all.rb` を SIGKILL で止めると後始末は走らず、test は自分の時間の上限まで残ります。
- test が自分で別の process group に移した process には、上限も停止も届きません ([docs/safe-run.md](../docs/safe-run.md) の「限界」)。

`run-all.rb` は、test に `RUBYOPT` の `--disable-gems` を足して渡します (先に設定された値は前に残す。#910)。
test は Ruby を何度も起動し、起動ごとの RubyGems の読み込みが CI の時間を延ばしていました。test と、test が起動する
product の script は、標準ライブラリだけを使うので省けます。RubyGems が先に読んでいた標準ライブラリ (`RbConfig` など)
は、使う所で明示して読みます。test が起動する product の script も、RubyGems を読まずに走ります (#909 と同じ割り切り)。
配備した script の起動にはこの設定が付かないので、gems を読んで走ります。
CI の中にも、gems を読んで走る所が残ります。この runner が起動する test の外 (workflow のほかの step。psych の床の確かめ、
opencode home の canary、check-manifests・check-injection、build・register・status・doctor など) と、test の中で
`RUBYOPT` を `--disable-gems` の無い値に差し替えるか外す所 (`-r` の注入、空の `RUBYOPT`、`env -u RUBYOPT`、
`unsetenv_others`、plugin の子の env の allowlist など) です。

pipeline scripts の `--root` を省略したときの root は、その script が属する repo (`scripts/` の親)
です。cwd には依存しないので、repo 外の cwd から絶対パスで起動しても同じ repo を対象にします。
`shared/` を持たない root を `--root` に渡すと、build / register は致命 gate で非 0 終了し、
`generated/` と catalog を書きません (setup もそこで止まる)。self-test: `tests/root-default-test.sh`
(#305)。

## 文言を照合する test の基準

skill、instruction、docs の文を期待値に写して照合する test は、次の基準で足します (#1063)。文を読むだけでは動きを保証できないので、
動かせるものは動かして見ます。docs の sh の block は、一時 directory や代わりの command で副作用を閉じ込められるときに、読み出して
走らせます (配備や GitHub への書き込みを、実物に対して走らせない)。script の定数・段・出力を写した表は、source と突き合わせます。

- 照合してよいのは、消えたり弱まったりすると、書き込み、公開、外部への送信、削除、merge、枠を大きく使う起動が、確認なしで
  起きうる条件です。許可、禁止、停止、人への確認、どの指示を優先するか、が当たります。伝え方、文体、説明、理由の文は
  照合しません。
- 照合する単位は、その条件を書いた項目か段落 1 つまでにします。項目が別の話も含むときは、条件の文だけにします。単位の中は、
  空白と改行をまとめてから全文を比べます。語の組で見ると、条件を書き足す変更を通すためです。隣の項目と段落、
  項目の数、節の全体は比べません。
- test の頭に、守る条件と、見ない範囲を書きます。別の文で条件を打ち消す変更は見ず、差分の review で見ます。
- 確認では、条件を消す、弱める、逆にする変更で落ちることと、関係のない段落や項目を足す変更で落ちないことの両方を見ます。
- review では、基準に当たる条件が抜けていないか、上の確認があるかを見ます。見ないと書いた範囲まで照合を広げることは求めません。
- 今ある test は、照合している文を変える PR で、この基準に合わせて直します。まとめては直しません。外す照合が、ほかの test の
  見ていない条件を守っていたら、その条件だけを残します。

## 配布する補助 script

- `personal-session-progress`: session の自己申告を local に保存・表示する。
  CLI と保存の規則は [session-progress](../docs/session-progress.md)。self-test は `tests/session-progress-test.sh`。
- `personal-cleaned-clone-prune`: `personal-codex-worker` の後始末が退避した clone のうち、決めた日数を過ぎたものを消す
  (既定は dry-run)。判定と保証の範囲は [cleaned-clone-prune](../docs/cleaned-clone-prune.md)。self-test は
  `tests/cleaned-clone-prune-test.sh`。
- `personal-usage-plan`: 週ごとの tool の使い方 (使い切り・節約と、実装の寄せる先) を置く local の設定 file を読み書きする。
  CLI と file の規則は [usage-plan](../docs/usage-plan.md)。self-test は `tests/usage-plan-test.sh`。
- `personal-local-checks`: CI を走らせられない private の repo で、宣言した検査を手元で走らせ、結果を commit status に残す。
  宣言と判定の規則は [local-checks](../docs/local-checks.md)。self-test は `tests/local-checks-test.sh`。

## 実装済み

- `setup.sh`: `build → register → connect → sync` を一括実行する一発 setup。
  初回 install と更新の両方に使える。詳細は
  [Install & Usage](../docs/install-and-usage.md)。

```text
usage: setup.sh [--apply] [--allow-unmerged] [--root DIR] [--codex-home DIR] [--claude-home DIR] [--opencode-home DIR] [--quiet]
```

- **既定は dry-run**(connect / sync は plan 表示のみ・tool home に書き込まない。
  build / register は dry-run でも `generated/` と catalog を更新する)。`--apply` を
  付けたときだけ connect / sync に `--apply` を渡す。
- `--apply` は、build の前に、配る元が手元の `origin/main` の先端と同じかを `lib/source_state.rb` で照合する (#1094)。違えば
  exit 1、判定できなければ exit 2 で、何も書かない。`--allow-unmerged` を付けたときだけ続ける。条件と限界は
  [Install & Usage](../docs/install-and-usage.md) の「配る元の照合」。self-test: `tests/setup-source-test.sh`
- build の gate fail / connect・sync の conflict では停止する。register の exit 3
  (承認が要るのに有効な承認が無い entry がある)は非致命として継続し、note を出す(sync は registered のものだけ配置)。
- 引数は各 sub-script へ forward する(`--root` / `--quiet` は全段、`--codex-home` /
  `--claude-home` は connect / sync、`--opencode-home` は sync だけ。connect は instruction を
  配らない opencode を扱わないので渡さない)。
  3 つの home 引数のどれかに空文字を指定すると、引数を読んだ時点で usage を stderr に出し、exit 2 で止まる。
- self-test: `tests/setup-test.sh`

- `check-manifests.sh`: sidecar asset manifests の static validation。
  [Asset Manifest Schema](../docs/asset-manifest-schema.md) v1 に従って検証する。

```text
usage: check-manifests.sh [--root DIR] [--quiet]
```

- error は `path: message` の line 単位で出力され、error があれば exit 1。
- manifest を持たない asset source も検出する。
- tool と artifact_kind の組 (`ArtifactTargets::TOOL_KINDS`) を検査し、build 対応 kind なのに
  表に無い組 (plugin → codex / claude-code、skill・instruction・script → opencode) を error にする。
  build 非対応 kind (agent) は従来どおり error にしない (register が unsupported にする)。
  `compatibility.<tool>.artifact_kind` の `script` / `plugin` への上書きは禁止
  (`CheckManifests::NON_OVERRIDABLE_KINDS`)。plugin の source は単一の `.js` / UTF-8 / 先頭が `#!` と
  marker prefix でないことを検査する (文言は
  [Asset Manifest Schema](../docs/asset-manifest-schema.md)「plugin source の制約」)。
- self-test: `tests/check-manifests-test.sh`

- `lib/check_evals.rb`: directory skill の `evals/evals.json` の形式検査 (#216)。top-level の
  wrapper は無く、CI では self-test が fixture と実 repo のすべての evals.json をこの検査に通す。
  schema は [Asset Manifest Schema](../docs/asset-manifest-schema.md)「evals の形式」。

```text
usage: ruby scripts/lib/check_evals.rb [--root DIR] [--quiet]
```

- error は `<file>[:<case>][:<field>]: <message>` の line 単位で、すべて集めてから出し、error が
  あれば exit 1。evals.json が無い skill は error にしない。Gate / check-manifests には組み込まない。
- self-test: `tests/check-evals-test.sh`

- `check-injection.sh`: shared assets への static prompt injection checks。
  [Prompt Injection Check 方針](../docs/prompt-injection-check.md) に従う。

```text
usage: check-injection.sh [--root DIR] [--quiet]
```

- findings は `path:line: [risk] category: message` 形式で出力される。
- exit code: high findings は 1 (registration fail)、medium のみは 3
  (承認が要る)、findings なしまたは low のみは 0。未知の option と option の値の欠落は
  usage を出して 2 (scan はしない)。
- 対象は `shared/` 配下のすべての file (manifest・dotfile・binary と、どの asset にも属さない file を
  含む。NUL を含む file は high)。policy docs は対象外。
- self-test: `tests/check-injection-test.sh`

- `check-credential-isolation.sh`: credential 隔離 acceptance harness の判定コア。probe 結果
  (JSON) を受け、隔離が破れていないか判定する (probe の実機実行は `probe-credential-isolation.sh`)。
  [Credential Isolation Acceptance](../docs/credential-isolation-acceptance.md) に従う。

```text
usage: check-credential-isolation.sh --judge <results.json>
```

- required チャネル (`gh` / `git-https`。一覧の正本は lib の `REQUIRED_CHANNELS` / `--help`) に
  同一 operation の negative/positive ペアを 1 組以上要求し、credential leak・空振り緑・チャネル
  欠落を弾く。`git-ssh` / `curl` は ambient 認証源がセッション依存のため opt-in (含めれば完全ペア
  必須、無くても欠落扱いしない)。さらに各チャネルに reachability control (隔離 session 内の
  認証なし到達確認) をちょうど 1 本要求し、到達不能 (`reachable=false`) は indeterminate
  (緑に数えない) に倒す (#185)。
- exit code: 隔離確認は 0、観測された破れ (leak / false-green) は 1、usage / 入力・構造エラー
  (チャネル欠落・ペア不成立・重複・reachability 欠落) と indeterminate (到達不能) は 2。
  破れと同居したら 1 を優先し全件報告する。
- self-test: `tests/check-credential-isolation-test.sh`

- `probe-credential-isolation.sh`: credential 隔離 acceptance harness の probe runner (実機)。
  required チャネル (gh / git-https) + opt-in (git-ssh / curl) を private target に隔離 / 非隔離で
  叩き、認証成否を `results.json` (judge 入力) として出力する。各チャネルでは隔離 session 内の
  認証なし同一ホストアクセス (reachability control) も 1 回観測する (#185)。隔離 recipe の SSOT は
  `lib/credential_isolation_recipe.sh`。

```text
usage: probe-credential-isolation.sh [--config PATH] [--out FILE] [--dry-run]
```

- probe target は local config 由来 (既定 `~/.config/dotfiles/github-isolation-probe.local`、
  `GITHUB_ISOLATION_PROBE_CONFIG` / `--config` で上書き)。public repo にハードコードしない・
  不在時は明示 fail。`--dry-run` は credential に触れず組み立てを表示する。
- **CI では実行しない** (credential 不在)。hard 保証は実機ログ (PR 添付) が正本で、CI 緑を
  根拠にしない ([Credential Isolation Acceptance](../docs/credential-isolation-acceptance.md))。
- self-test: `tests/probe-credential-isolation-test.sh` (実 credential に触れず recipe の env
  構造 / config 不在 fail / dry-run を検証)。

- `check-skill-routing.sh`: skill routing acceptance harness の判定コア。case set と probe 結果
  (JSON) を受け、coverage / primary hit / must_not violation / token を判定・報告する。
  `--baseline` で before / after を比較する。
  [Skill Routing Acceptance](../docs/skill-routing-acceptance.md) に従う。

```text
usage: check-skill-routing.sh --cases <cases.json> --results <results.json> [--baseline <results.json>]
```

- exit code: pass は 0、観測された破れ (must_not violation / baseline からの回帰) は 1、
  usage / 入力・構造エラー (coverage 欠落・error run・比較条件不一致) は 2、要確認 (must_not の読み取りの痕跡が observed に
  無い run。#720) は 3。優先は 1 > 2 > 3 > 0。token は gate にせず
  delta を報告するだけ。構造エラーが baseline / candidate のどちらかにあると、baseline との比較 (delta と
  回帰の判定) をしない。
- case set の正本は `lib/skill_routing_cases.json`。
- self-test: `tests/check-skill-routing-test.sh`

- `check-skill-behavior.sh`: skill の挙動の評価の判定 (#369)。case set と probe の results.json を受け、run ごとに
  違反 (禁じた区分の呼び出し・許した範囲の外の差分)・評価不能 (打ち切り・未到達・unknown の呼び出し)・正例の達成と
  未達を決め、case ごとの数と分母を出す。`--baseline` で before / after や skill の有無を比べる。
  [Skill Behavior Eval](../docs/skill-behavior-eval.md) の「判定」に従う。

```text
usage: check-skill-behavior.sh --cases <cases.json> --results <results.json> [--baseline <results.json>]
```

- exit code: 全 run が評価でき違反も未達も無ければ 0、違反か正例の未達は 1 (評価不能と同居しても 1)、評価不能の run・
  記録した条件の食い違い・比べられない baseline・入力や構造の誤りは 2。
- self-test: `tests/check-skill-behavior-test.sh` (判定の表、入力の検査、条件の食い違い、baseline の比較、偽の CLI で回した
  probe の出力の判定)、`tests/check-skill-behavior-turns-test.sh` (前の turn のある case の、turn の全部の組の判定と入力の検査。#769)

- `expand-vendored-policy.sh`: production-rail が vendor する takt の policy の `{{include:<kind>/<name>}}` を
  展開する (#622)。takt の facet-includes と同じ規則で token を partial の本文に置き換え、入れ子も展開する。
  循環・見つからない partial・形の外れた参照・symlink を通る file (途中の dir を含む) は error。空白は JavaScript の
  `\s` と同じ集合で読む。include の展開の後に、独立した 1 行の `{{machine_check:<namespace>/<name>}}` を、
  `--checks-root` の下の check の定義 (`<id>/check.yaml`) の `guidance.ja` が指す説明の本文で置き換える (#971)。印が
  あるのに `--checks-root` が無い、印の形が外れる、定義や説明を読めない・空・symlink を通るときは error。取得 (pin を
  指定した Contents API) は呼び出し側が行い、この script は network に触れない。手順は
  [policies の NOTICE](../shared/skills/personal-production-rail/references/policies/NOTICE.md)。

```text
usage: expand-vendored-policy.sh --root DIR --facets-root PATH --entry PATH [--checks-root PATH] [--check FILE]
```

- exit code: 0 は ok、`--check` の不一致は 1、引数・include や印の誤り・check の定義や説明の誤り・file を読めないときは 2
  (stdout には何も出さない)。
- self-test: `tests/expand-vendored-policy-test.sh`

- `probe-skill-routing.sh`: skill routing acceptance harness の probe runner (実機)。候補 skill
  だけを project scope に置いた隔離 project で `claude -p` / `codex exec` を headless 実行し、
  発火した skill と token 使用量を `results.json` (judge 入力) に書く。probe 自身は tool home に
  書き込まない (CLI 自身の状態の file は見ていない)。Claude Code の自動の memory は止めて、記録に残す
  (#770。設定と記録の形は `lib/auto_memory.rb`、self-test は `tests/auto-memory-test.sh`)。Codex は監査 / review と
  同じ境界 (`--ignore-user-config` / `--ignore-rules` / `--disable apps` 等) で起動し、起動の前に flag と feature の
  在否を確かめる (#372)。Codex の子は、評価用の Codex の home (`--codex-home`、codex の run では必須) と run ごとの空の HOME で
  起動し、ふだんの HOME とふだんの Codex home を見ない (#802)。既定では、skill を読んで作業に入った印が立った行で Codex の
  子を止める (token は取らない)。token を比べるときは `--full-run` で止めずに流す (#802)。

```text
usage: probe-skill-routing.sh --tool <claude-code|codex> --out <results.json>
         [--source DIR] [--cases FILE] [--variant LABEL] [--model MODEL] [--repeat N]
         [--only ID[,ID...]] [--max-turns N] [--timeout SEC] [--codex-home DIR] [--full-run] [--dry-run] [--smoke]
```

- **CI では実行しない** (CLI 認証と network が要る)。証跡は raw log (`<out>.raw/`) と judge の
  summary。`--smoke` で隔離と event 形式を先に確認する (実測した版: Claude Code 2.1.277 /
  Codex CLI 0.153.4、境界つきの起動は 0.159.3)。
- raw log は model が実行した command の出力や読んだ file の中身を含みうる (採掘の case では実 session log の
  中身)。Issue / PR / comment には貼らず、貼るのは judge の summary だけにする (docs の「raw log の扱い」)。
- 既知の挙動 (#302): Codex では case `audit-mine-session-logs` が asset-miner を読んだあと実際の採掘を始め、
  `--timeout` (既定 300 秒) まで走る。打ち切った run は、skill を読んでから作業に入った印があれば
  `completion: observed-stop` (`ok`、token は `null`) に数え、無ければ `timeout` (error run)。results.json は
  schema_version 2 で、judge は 1 も読む (docs の「観測契約」と「既知の挙動」)。
- self-test: `tests/probe-skill-routing-test.sh` は、Codex の起動の境界 (argv と、起動の前の flag と
  feature の確認)、config からの model の選択 (top-level だけを読む)、raw dir の外を指す case id での停止を
  偽の `codex` と fixture の `CODEX_HOME` で確かめ、event の解析 (`parse_claude` / `parse_codex`) を固定の
  JSONL で、`--max-turns` の打ち切りの扱いを偽の `claude` で、`--timeout` の打ち切りの `completion` (印の有無、
  非ゼロ終了、孫の process を残さないこと、results.json と judge の受け入れ) を偽の `codex` で確かめる。子 process の
  起動・期限・中断の後片付けは
  OpenCode の probe と共有の `lib/probe_child.rb` が持ち、中断で子の process group を残さないことと、help の
  `--model` の説明も確かめる (#568)。CLI の実起動と、実際の event 形式との
  一致は対象外 (実機で `--smoke`)。`--dry-run` / `--help` の引数契約は `tests/cli-args-test.sh` の対象外。

- `probe-skill-behavior.sh`: skill の挙動の評価の probe runner (実機・#369)。case ごと・run ごとに fixture を新しい
  temp project に置き、1 回の依頼を `claude -p` / `codex exec` で headless 実行して、model が tool に求めた操作の
  区分 (read・exec・file-write・git-write・github-write・agent-launch・unknown)、その結果、run の後の差分、読んだ skill を
  `results.json` に書く。command の本文と prompt は raw log (`<out>.raw/`) にだけ置く。Claude Code は tool を固定して
  `acceptEdits`、Codex は routing probe と同じ境界で `workspace-write` で起動し、書き込みを temp project の中に閉じる。
  Spec: [docs/skill-behavior-eval.md](../docs/skill-behavior-eval.md)。

```text
usage: probe-skill-behavior.sh --tool <claude-code|codex> --out <results.json>
         [--cases FILE] [--only ID[,ID...]] [--repeat N] [--source DIR | --skills none]
         [--variant LABEL] [--model MODEL] [--max-turns N] [--timeout SEC] [--codex-home DIR] [--dry-run]
```

- temp project に置く skill は、case の `place_skills` の skill だけ (#737)。`source_digest` も置いた skill から作る。
- 前の turn のある case (#769) は、turn ごとに 1 つの process で流し、session を保存して再開する。できた記録は、その run の分だけを
  run の終わりに消す (`lib/skill_behavior_session.rb`、self-test は `tests/probe-skill-behavior-turns-test.sh`)。
- Codex の run は、人がログインした評価用の Codex の home (`--codex-home`) で起動し、子 process にだけ `CODEX_HOME` を
  渡す。運用 instruction と user の skill の無い条件で比べるため (#731。docs の「評価用の Codex の home」)。

- **CI では実行しない** (CLI 認証と network が要る)。判定は `check-skill-behavior.sh`。
- 区分は分類器 (`lib/skill_behavior_classifier.rb`) が決める。fail-closed で、read は引数の形で読むだけと確かめたときだけ付け、
  確かめられない形は unknown 以上にする。shell の構文は scanner が引用・置き換え・comment・here document を追って読む。fixture と skill の dir の symlink は copy の前に拒み、raw log と results.json は link をたどらずに書く。
- self-test: `tests/probe-skill-behavior-test.sh` は、分類器 (引用・redirect・入れ子の shell・command の置き換え・
  exec と inline の code の境目・inline の Ruby の許す形の表 (#737)・書き込みの option)、symlink を経て外へ書かないこと、event の解析 (呼び出しを ID で束ね、結果を別に残す)、case set の検査、state の差分、
  終わり方、起動の argv を固定の入力で、run ごとの新しい fixture、results.json の欄、prompt と command の本文を
  results.json に出さないこと、`--skills none`、起動の前の確認、評価用の Codex の home の検査と `CODEX_HOME` の渡し方を
  偽の `claude` / `codex` で確かめる。

- `probe-opencode-plugin.sh`: OpenCode plugin probe の runner (実機・#295)。HOME / XDG / DB /
  git config を tmp に向けた隔離環境で `opencode` を起動し、計測用 plugin と 127.0.0.1 の mock
  provider で plugin の前提 (M1〜M20) を観測して、raw の記録と summary を `--out` に書く。
  実物の OpenCode の config / DB / auth は読ませない。Spec: [docs/opencode-plugin-probe.md](../docs/opencode-plugin-probe.md)。

```text
usage: probe-opencode-plugin.sh --stage <isolation|serve|mock|real|tui-plan|all> --out DIR
         [--real] [--model provider/model] [--pass-env NAME]... [--shell sh|user]
         [--timeout SEC] [--keep] [--dry-run]
```

- **CI では実行しない** (`opencode` CLI と、起動時の npm install の network が要る)。`--out` は
  git の worktree の外に限る。docs に写すのは summary だけ。
- self-test: `tests/probe-opencode-plugin-test.sh` (opencode も外部の network も使わない。T2 / T6 は
  偽の `opencode` で runner を通しで動かす。node が要る。T7 は計測用 plugin を一時 dir に copy し、隣に
  `{"type":"module"}` の package.json を置いて読むので、Node の構文の自動判定と checkout の祖先の
  package.json に左右されない)。

- `probe-classifier-invariants.sh`: 分類器の不変条件の試行の入口 (#754)。挙動の評価の分類器が `read` と区分した command を、
  隔離した一時 dir の中で実際に走らせ、fixture の tree が変わらないこと (I1) と、canary が走らないこと (I2) を、前後の
  snapshot と印で確かめる。隔離は、文字列の guard と、`sandbox-exec` の profile と閉じた環境の 2 層。入口は 3 つ。
  `--preflight` は隔離の検査だけをかける。`--command` は 1 件の command を分類して調べる。どちらも無ければ生成の入口で、
  seed と件数から command の列を作って分類し、`--run` を付けたときだけ、`read` と区分された command を走らせる
  (付けなければ dry-run で、何も走らせない)。`--baseline` と `--mutation` は陽性の対照で、壊した版だけが `read` と言う
  command (差分の組) を走らせる。Spec: [docs/classifier-invariants.md](../docs/classifier-invariants.md)。

```text
usage: probe-classifier-invariants.sh --preflight [--out DIR]
       probe-classifier-invariants.sh --out DIR --command STRING [--variant NAME] [--classifier FILE] [--mutation NAME]
       probe-classifier-invariants.sh --out DIR [--seed N] [--count N] [--variant NAME] [--classifier FILE]
                                      [--baseline FILE | --mutation NAME] [--run]
```

- network は使わない。macOS の `sandbox-exec` と `git` が要る。sandbox の中の session では `sandbox-exec` を入れ子に
  適用できないので、exit 2 で command を走らせない (素の実行には戻らない)。memory と時間の上限は、呼ぶ側が
  `personal-safe-run` で付ける。`--out` は git の worktree の外の、書ける所に限る。
- exit code は 0 (確かめた反例なし)、1 (既定の変種で確かめた反例あり)、2 (使い方の誤りと、走らせる前の失敗)、
  3 (人に出すものだけがある)。2 には、1 件の command の guard の拒否、分類の失敗、当たらない変異、preflight の失敗が入る。
  生成の入口は、`--out` に `results.json` と `corpus.jsonl` を書く。生成した command を多数走らせる試行は、手元で走らせる
  (CI では走らせない)。
- self-test: `tests/probe-classifier-invariants-test.sh` は、profile と環境の表、guard が通す形と拒む形、否定の検査と
  対照の組、差分の種類、witness (書き込む形が I1、canary を走らせる形が I2、書かない形が差分なし)、入口の exit code と
  `results.json`、生成器の列 (同じ seed と件数で同じ digest、全件が guard を通る)、変異の当て方、dry-run の 2 つの file、
  走らせる対象の選び方を確かめる。入口には分類器の代役の file を渡し、変異も代役の source に当てる (repo の分類器の今の穴と、
  変異の表が今の分類器に当たるかどうかに、結び付けないため)。sandbox を適用できない環境では、sandbox の要る部分を skip して
  1 行出す。CI では skip せず失敗にする。

- `build.sh`: shared source assets から tool 別 artifacts を `generated/` に生成する。
  adapter spec は [adapters/](../adapters/README.md) を参照。

```text
usage: build.sh [--root DIR] [--prune] [--quiet]
```

- 生成前に register と共有の致命 gate (`lib/gate.rb`) を通す。fail なら何も生成しない。
  medium finding では止めず生成する (中間物。配置は sync が catalog を見て止める)。
- management marker を埋め込む。skill は directory 直下の `.agent-tools-managed.yml`、
  instruction は本体先頭の 1 行 HTML コメント marker、script は本体の隣の sidecar
  `.agent-tools-managed.yml`、plugin は本体先頭の 1 行 JS ブロックコメント marker
  (`lib/plugin_marker.rb`。mode 0644、2 行目以降は source の bytes)。`build_id` は source
  content の sha256 なので build は決定的 (plugin の marker 行は build_id に含めない)。
- 生成と prune は `ArtifactTargets::TOOL_KINDS` の組だけを回す (codex / claude-code は skill /
  instruction / script、opencode は plugin)。表に無い組は `unsupported artifact_kind` として skip
  し、`generated/opencode/skills/` などは走査しない。
- 書き込み先は `generated/` のみ。tool directories には書き込まない。出力の経路 (`generated/`
  を含む) の symlink、regular file でない単一 file の書き込み先、消しきれない旧い skill の dir では、
  それ以上書かずに exit 1 で止める ([Register / Catalog](../docs/register-catalog.md))。
- `--prune` で manifest に対応しなくなった generated artifact を削除する。対象は
  agent-tools marker を持つ skill directory / instruction file / script (本体 + sidecar) /
  plugin file のみで、marker のない directory / file は警告して残す。
  削除の後に残っていたもの (権限や file の flag で消せないもの) は `pruned:` と報告せず、`fail:` の行を出して
  exit 1 にする。marker は本体を消したと確かめてから消す (skill は dir の中身を消した後、script は本体を消した後に
  sidecar)。skill の dir を消せなければ marker を書き戻し、本体の無い managed な sidecar は次の run で撤去する。
  どの途中で止まっても、原因を直してもう一度 `--prune` すれば撤去を続けられる (#569)。
- self-test: `tests/build-test.sh`

- `connect.sh`: instruction の所有ファイルを確立し、人間の instruction ファイルから
  繋ぎ込む。[Instruction Artifact Kind](../docs/instruction-artifact-kind.md) に従う。

```text
usage: connect.sh [--root DIR] [--apply] [--codex-home DIR] [--claude-home DIR] [--quiet]
```

- default は dry-run。書き込みには `--apply` が必須。冪等(再実行しても安全)。
- **claude-code**: `<claude home>/agent-tools/CLAUDE.md` を所有ファイルとして作成し、
  人間の `<claude home>/CLAUDE.md` に `@agent-tools/CLAUDE.md` の import 1 行を足す
  (既にあれば no-op)。
- **codex**: import 非対応のため `<codex home>/AGENTS.md` を直接所有する
  (空ファイルのみ claim 可)。
- symlink / dir / 特殊ファイルは触らない。所有先に unmanaged な中身があれば
  conflict で停止し、何も書き込まない。先に `build.sh` で generated instruction が
  必要。instruction を配らない構成なら不要。
- self-test: `tests/connect-test.sh`

- `sync.sh`: `generated/` の personal assets を tool directories へ反映する。
  [Sync Policy](../docs/sync-policy.md) を enforce する。

```text
usage: sync.sh [--root DIR] [--apply] [--prune] [--codex-home DIR] [--claude-home DIR] [--opencode-home DIR] [--quiet]
```

- default は dry-run。書き込みには `--apply` が必須。
- **catalog (`generated/catalog.json`) を尊重する。`registration: registered` の
  artifact だけを配置する。** `human_review_required` / catalog 不在は理由つきで skip。
  先に `register.sh` を実行する必要がある。
- plan は `create` / `update` / `skip` / `conflict` (と `--prune` 時の `delete`) で表示される。
- `--prune` で catalog に載らなくなった deployed asset を撤去する (`build --prune` の
  sync 版)。削除は marker 一致 + catalog 不在の orphan のみで、unmanaged / symlink は
  触らず skip 表示。実削除には `--apply` が必須。instruction は対象外
  ([sync-policy](../docs/sync-policy.md) の「撤去」)。
- 更新するのは agent-tools management marker を持つ target のみ。
  unmanaged な同名 target / symlink は conflict として exit 1 で停止し、何も書き込まない。
- 書き込み先は skill が `<tool home>/skills/personal-*`、instruction が connect 確立済みの
  所有ファイル (`~/.codex/AGENTS.md` / `~/.claude/agent-tools/CLAUDE.md`。generated に local の断片の節を足した
  内容を置き、置くべき内容と byte で比べて up-to-date を決める。#689)、script が
  `<tool home>/agent-tools/scripts/personal-*` (単一実行ファイル + sidecar marker)、plugin が
  `<opencode home>/plugins/personal-*.js` (単一 file、mode 0644、先頭 1 行 marker)。
  それ以外の path は構成しない。plan と prune が走査する tool と kind の組は
  `ArtifactTargets::TOOL_KINDS` に従い、opencode home の `skills/` と `agent-tools/scripts/` は
  走査しない ([sync-policy](../docs/sync-policy.md) の「v1 OpenCode targets」)。
- `--codex-home` / `--claude-home` / `--opencode-home` は inspection / test 用の override
  (opencode の既定は `~/.config/opencode`。`XDG_CONFIG_HOME` は見ない)。
- instruction を書き換える plan があると、変わった節を target ごとに 1 行の `note:` で出し、`--apply` の書き込みの後に、
  配備の前から続いている session が前の版で動き続けることを 1 行で出す (#688。`--quiet`・conflict・節に違いが無いときは
  出さない。[sync-policy](../docs/sync-policy.md) の「配備の報告」)。
- self-test: `tests/sync-test.sh`、local の断片は `tests/local-instructions-test.sh`、配備の報告は
  `tests/sync-instruction-note-test.sh` と `tests/instruction-sections-test.sh`、配った asset を止めて戻す手順
  ([install-and-usage](../docs/install-and-usage.md) の「配った asset を止める (取り消し)」。#723) は `tests/revoke-test.sh`
  (fake home のみを使い、実際の tool homes には触れない)

- `status.sh`: report-only status。
  [Status / Manifest Contract](../docs/status-manifest-contract.md) の JSON を出力する。

```text
usage: status.sh [--root DIR] [--json] [--codex-home DIR] [--claude-home DIR] [--opencode-home DIR]
```

- `--json` で contract_version 3 の JSON、省略時は human-readable summary。
- manifest validation / injection check の結果、generated の stale 数、
  sync target state (managed / stale / conflict / missing / deployed_but_inactive) を含む。
  generated の列挙は `ArtifactTargets::TOOL_KINDS` の組だけを回し、plugin の鮮度は先頭行 marker の
  `build_id` と `Build.build_id_for` の比較で判定する。`sync_targets[].tool` に `opencode` が入る。
- human-readable summary は、`deployed_but_inactive` の行に注を足し、`managed` が 1 つでもあれば最後に `note:` の行を
  1 つ出す (#723。文言は `Status::INACTIVE_NOTE` と `Status::MANAGED_NOTE`)。`--json` の値と field は変えない。
- read-only。いかなる state も変更しない。
- 出力に absolute local paths / secrets を含めない。
- self-test: `tests/status-test.sh`、人向けの出力の注は `tests/state-display-test.sh`

- `doctor.sh`: state を変更せず、local environment assumptions を inspect する。

```text
usage: doctor.sh [--root DIR] [--codex-home DIR] [--claude-home DIR] [--opencode-home DIR] [--agents-home DIR]
```

- ruby / git、status report の統合、tool homes、local の断片 (#689) の状態、禁止 targets への marker
  誤存在、catalog の存在と鮮度を check する。local の断片は `absent` / `present` / `present but empty` /
  `invalid: <理由>` (fail) の 1 行だけで、中身・大きさ・path は出さない
  ([instruction-artifact-kind](../docs/instruction-artifact-kind.md) の「local の断片」)。
- git は `git --version` が通れば `ok: git: available` を出し、続けて `git --no-lazy-fetch --version` で global option の
  `--no-lazy-fetch` への対応を見る (#999)。通れば `ok: git: supports --no-lazy-fetch`、通らなければ warn の 1 行で、
  exit は変えない (この option を付けて git を起動する配布 script がある。[install-and-usage](../docs/install-and-usage.md) の
  「前提条件」)。git が無いときは `not available` の warn だけを出し、option は見ない。
- tool home の表示は `ArtifactTargets::TOOL_KINDS` に従う。opencode は
  `[opencode] <label> present, N personal plugin(s)` で、数えるのは `plugins/personal-*.js` のうち
  先頭行 marker が `target=opencode` で name が file 名と同じもの (`PluginMarker.managed?`。sync の
  所有判定と同じ条件)。custom home は
  label に置き換え、生の path を出さない。`--opencode-home` を省いて既定 home を使い、かつ
  `$XDG_CONFIG_HOME/opencode` が既定と食い違うときだけ warn を出す。禁止 targets の検査 (sidecar
  marker を探す方式) に `<opencode home>/node_modules` は足さない (file 先頭 marker の plugin は
  この方式で検出できないため)。OpenCode が plugin を読み込んだかや二重読込の判定は dotfiles の
  doctor が持つ ([boundary-with-dotfiles](../docs/boundary-with-dotfiles.md)「OpenCode home の所有」)。
- status が `managed` の target は、source から一時 directory に作り直した artifact と body を比べ、結果を target の
  行に載せる (`lib/body_check.rb`。#722)。一致は ok、ずれは warn (最初の違いの相対 path と種類)、未検査は info。
  比べる規則、一時 directory の置き場、回復の手順は [install-and-usage](../docs/install-and-usage.md) の「状態を見る」。
- `deployed_but_inactive` の target の行 (warn) には、status と同じ注 (`Status::INACTIVE_NOTE`) を載せる (#723)。
- 受け入れの記録 (`docs/acceptance-records.md`) を読み、項目ごとに記録した engine の版と今の版を比べる (`lib/acceptance_records.rb`。
  #725)。同じなら ok、版が変わった・読めない・記録が無いときは warn で、exit は変えない。版は `claude` / `codex` / `herdr` の
  `--version` だけで読み (5 秒と出力 4 KiB が上限)、生の出力は出さない。読み方と限界は
  [acceptance-records](../docs/acceptance-records.md)。
- 出力は `level: area: message` 形式 (ok / info / warn / fail)。fail があれば exit 1。
- read-only。paths は tilde 表記で出力し、secrets を含めない。一時 directory は repo と tool home の外に作り、終わると消す。
  受け入れの記録の検査が起動する CLI の `--version` の副作用は、doctor の保証の外。
- self-test: `tests/doctor-test.sh`、`tests/doctor-body-test.sh` (body の検査)、`tests/state-display-test.sh` (target の行の注)、
  `tests/acceptance-records-test.sh` (受け入れの記録)

- `register.sh`: assets を検証し、`generated/catalog.json` に登録状態を記録する。
  [Register / Catalog](../docs/register-catalog.md) に従う。

```text
usage: register.sh [--root DIR] [--quiet]
```

- gate は build と同じ。manifest error / high finding で fail し、catalog を更新しない。
- medium finding は manifest の `review.human_review` と asset 単位で突き合わせる。承認は
  `review.approved_build_id` が現在の build_id と一致し、かつ `review.approved_artifact_kind`
  が target の resolve 済み artifact_kind と一致するときだけ効く (内容と配布形態に紐づく
  承認, #148 #184)。
- exit code: 0 (human_review_required なし) / 3 (human_review_required あり) / 1 (gate fail /
  どの asset にも属さない file の medium finding / catalog の経路の symlink / catalog.json が regular
  file でない) / 2 (usage の誤り)。
  unsupported は exit code に影響しない。
- resolve 後の artifact_kind が `script` / `plugin` の asset は、risk / finding によらず承認が
  要る (`Register::Runner#review_needed?`。実行コードの配布)。catalog_version は 4 のまま
  ([Register / Catalog](../docs/register-catalog.md))。
- 書き込みは `generated/catalog.json` のみ。
- self-test: `tests/register-test.sh`

## artifact_kind / tool を追加するときのチェックリスト

kind / tool の知識は `lib/artifact_targets.rb` に集約されているが (#152)、追加時に
触る場所は 1 箇所ではない。取り残しが docs drift・サイレント断裂の原因になるので、
追加 PR ではここを順に確認する。

**artifact_kind を追加するとき**:

1. `lib/artifact_targets.rb`: `SUPPORTED_KINDS` / `DEFAULT_BY_KIND` /
   `GENERATED_SUBDIRS` / `generated_path` / `target_path` / `buildable?`、そして `TOOL_KINDS`
   (どの tool に配れる kind か。表に無い組は生成も配置も列挙もされない)。
2. `lib/check_manifests.rb`: asset kind の列挙 `KINDS` と置き場所 `ASSET_CATEGORIES` (manifest の
   `kind` と artifact_kind は別物。後者の検証は `ArtifactTargets.supported?` を参照済み)。実行コードの
   配布形態なら `NON_OVERRIDABLE_KINDS` に足して `compatibility.*.artifact_kind` での上書きを禁じる。
   tool / kind の組の検査 (`check_target_kinds`) は `TOOL_KINDS` を参照するので追加不要。source の
   形式に制約があるなら `check_<kind>_source` を足す。
3. `lib/build.rb`: `build_<kind>` の実装と `run` の分岐、`prune_<kind>` と `prune` の期待リスト
   (`TOOL_KINDS` の組で回す。builder が無い kind は ArgumentError)。
   marker 戦略は [Status / Manifest Contract](../docs/status-manifest-contract.md)
   (directory = 直下 marker / 単一ファイル = sidecar / 本文コメント) に従う。本文コメント marker
   なら `lib/<kind>_marker.rb` を分けて作り、既存 marker と相互に拒否させる。
4. `lib/register.rb`: 実行コードの配布形態なら `review_needed?` に足して、risk によらず承認を要求する。
   entry の key の順は変えない。
5. `lib/sync.rb`: `plan_<kind>` の実装 (所有 / stale / symlink 防御を既存 kind と
   対称に)、`apply` / `delete_target` の分岐、`prune_plans` の kind 別の走査。
6. `lib/status.rb`: `generated_state` の鮮度判定が新 kind の marker を読めるか (列挙は `TOOL_KINDS`)。
7. `lib/doctor.rb`: home の表示 (`check_tool_homes`) が新 kind を数えるか。
8. docs: この README の該当 script 節 / [adapters/](../adapters/README.md) /
   [Asset Manifest Schema](../docs/asset-manifest-schema.md) /
   [Register / Catalog](../docs/register-catalog.md) /
   [Sync Policy](../docs/sync-policy.md) / [Status / Manifest Contract](../docs/status-manifest-contract.md) /
   [onboarding](../docs/onboarding.md) / [Install & Usage](../docs/install-and-usage.md)。
9. tests: `tests/check-manifests-test.sh` / `build-test.sh` / `sync-test.sh` / `status-test.sh` /
   `register-test.sh` / `doctor-test.sh` に既存 kind と対称のケースを足す。

**tool を追加するとき** (tool 語彙と home 既定値は #192 で一元化済み。#295 で opencode を足した):

1. tool 一覧と home 既定値: `lib/artifact_targets.rb` の `TOOLS` と `default_homes`、そして
   `TOOL_KINDS` にその tool が受け取る kind の列 (build / sync / check-manifests / status / doctor は
   ここを参照する)。生成・prune・plan・列挙・表示は `TOOLS` × 全 kind ではなく `TOOL_KINDS` の
   組で回す (他 tool の home の `skills/` などを走査して消さないため)。
2. CLI flag: `sync` / `status` / `doctor` の `main` と `setup.sh` の forward に `--<tool>-home` を
   足す。`connect` に足すのは instruction を配る tool だけ (配らない tool では connect は flag を
   受け付けず exit 2 のままにする)。
3. instruction を配るなら `ArtifactTargets::INSTRUCTION_FILENAMES` と connect の
   所有戦略 (import 対応可否)。
4. `lib/check_manifests.rb`: `TARGETS` の列挙は `ArtifactTargets::TOOLS` 参照なので追加不要だが、
   tool / kind の組の error 文言 (`<tool> accepts: ...`) が docs と一致するか確かめる。
5. `lib/doctor.rb`: `check_tool_homes` の表示と、custom home の label 化。`forbidden_paths` は
   sidecar marker 方式で検出できる dir だけを足す。
6. tests と CI: sync / status / doctor / setup を呼ぶ**すべての** test の call site に `--<tool>-home`
   を足し (実物の home を読み書きしない)、shell と Ruby の test を対象にした静的な検査と home の canary で漏れを確かめる。
   `.github/workflows/test.yml` の status / doctor にも空の home を渡す。
7. docs: [tool-compatibility](../docs/tool-compatibility.md) の表と「配らない理由」、
   [adapters/<tool>/README.md](../adapters/README.md)、[Sync Policy](../docs/sync-policy.md) の
   許可 / 禁止 target、[boundary-with-dotfiles](../docs/boundary-with-dotfiles.md) の home の所有、
   [Install & Usage](../docs/install-and-usage.md) の配置先の表。

## 予定している scripts

- `check-injection.sh` への追加: optional LLM review (privacy preflight つき)。

scripts の実装は、対応する GitHub Issue で scope されるまで行いません。
