# Codex review の起動経路と sandbox

`personal-codex-review` が Codex CLI (`codex exec`) をどう起動し、呼び出し元の Bash sandbox と
どう共存するかを説明します。skill 本体の契約は
`shared/skills/personal-codex-review/SKILL.md` が正本 (起動の機械的な手順は同 directory の
`LAUNCH.md`、返却の雛形は `RESULT-FORMAT.md`) で、この文書は運用者向けの背景と前提です。
起動と回収の実行は、配備済みの `personal-codex-launch` が受け持ちます ([codex-launch](codex-launch.md)。#672)。

## 問題: sandbox の入れ子

Claude Code の Bash sandbox (macOS では Seatbelt) が有効な環境で、その Bash から `codex exec` を
起動すると、Codex は自前の sandbox を適用できず (`sandbox-exec: sandbox_apply: Operation not
permitted`)、model がローカル command を一切実行できません。Seatbelt は入れ子に適用できないため
で、Codex 側の欠陥ではなく起動経路の問題です。Codex TUI の中で `codex exec` を起動しても同じ構図に
なります (`CODEX_SANDBOX=seatbelt` が立つ環境)。この構図 (Codex の sandbox の中から入れ子で `codex exec` を
起動する場合) では、起動直後に `failed to initialize in-process app-server client: Operation not permitted` で
終了することもあります。Codex の session 記録に残る過去の観測 (#246、15 件) は、どれも外側の Codex session が
read-only の sandbox の中で入れ子の `codex exec` を起動した場合でした。今の起動経路 (herdr の pane と、sandbox の
外での直接起動だけ) はこの形を選びません。

sandbox が無効な環境では同じ flag の `codex exec -s read-only` が command 実行に成功します
(2026-09-14 実測)。つまり挙動は「どの環境で skill を使うか」で変わります。

## 解: herdr の pane から起動する

[herdr](https://herdr.dev) は AI coding agent 向けの terminal workspace manager で、socket API を
持ちます。`herdr pane run` で実行した process は herdr server が pane の shell で起動するため、
呼び出し元 Bash の sandbox を継承しません。sandbox が有効な環境の Bash からも herdr の socket に
届くことを確認済みです (2026-09-15、strict 設定の環境で `herdr status` 成功)。

skill は次の順で起動経路を 1 つ選びます。

1. **herdr 経由 (primary)**: `herdr status` と `herdr pane current` が通るとき。review 用の pane を作り、
   run script をその pane で実行する。pane の作り方を含む command は
   [LAUNCH.md](../shared/skills/personal-codex-review/LAUNCH.md) の「herdr 経由」の節が正本で、ここには写しません。
2. **直接起動 (fallback)**: herdr が使えず、かつ自分が sandbox の外にいると設定と環境変数で確認
   できたときだけ (Claude Code: user / project / managed の全 scope の settings に
   `sandbox.enabled: true` が無い。managed settings は file のほか MDM や claude.ai console からも
   配布されるので、組織管理された環境や managed settings を読めない環境では直接起動しない。
   Codex: `CODEX_SANDBOX` 未設定。値が空でも設定ありとみなす。session の判定の非空の契約の例外で、
   [git-hook-gates](git-hook-gates.md) に書く)。`sandbox-exec` などの probe は打ちません。strict な環境では
   回避操作と判定されるためです。
3. **BLOCKED + 人手**: どちらも使えないとき。run script と run dir の場所を提示し、人が terminal で
   実行したあと `done.txt` と `result.md` を caller が確認すれば続行できます。

Codex 側の境界は経路によらず固定です: `-s read-only -c approval_policy="never"` と、下の「起動の境界 (#358)」の
flag (`--ignore-user-config` / `--ignore-rules` / `--disable`)。`--ephemeral` は付けず、
session rollout を Codex 側に残して利用量の集計に使います (#297。rollout の有無は安全境界ではありません)。
`-s danger-full-access` や `--dangerously-bypass-approvals-and-sandbox`、呼び出し元 sandbox の
無効化で入れ子を回避することはしません。herdr 経由は「codex を呼び出し元 sandbox の外で走らせる」
点で Claude Code の `sandbox.excludedCommands` と同等ですが、Claude の設定を触らず、実行が pane
として可視化される点が異なります。

## 完了判定と結果

run script の組み方、完了判定 (`done.txt` と `result.md`)、空振りの再実行、pane の後始末の手順は
[LAUNCH.md](../shared/skills/personal-codex-review/LAUNCH.md) が正本で、ここには写しません (契約の正本は
SKILL.md §5)。完了の正本は端末に出る行ではなく run dir の file です。人手 hand-off で人が terminal から
実行した場合も同じ file で確認するので、経路によらず判定は同じです。LAUNCH.md の続行条件を満たした pane は
閉じ、満たさなかった pane だけを一次情報として残します。review のたびに pane が溜まらないようにするためです。
wait が尽きても codex の process が生きている (または生存を確かめられない) ときは、止めずに `Status: RUNNING` で
返し、pane を残します (#421。`personal-codex-worker` と同じ形)。その run の `done.txt` を確かめる前に、同じ対象の
review を起動し直しません。

## brief と target

`codex exec review` の target selector (`--base` / `--commit` / `--uncommitted`) は custom brief と
排他なので使いません。代わりに `codex exec -` の custom prompt に、検証済みの base / head OID
(または commit OID) と `git diff` の取得コマンドを書き、diff と周辺コードは Codex に read-only
sandbox の中で読ませます。brief は file 経由で渡し、diff 本文を埋め込みません。
commit mode では周辺コードも検証済み commit OID の tree から読ませ (`git show <oid>:<path>` など)、現在の HEAD や
worktree の file は根拠にしません (#356。tree に無い file・読めない object の扱いを含む規則の正本は SKILL.md §3)。

## 起動の境界 (#358)

review は PR の diff という untrusted な内容を Codex に読ませるので、`personal-repo-audit` の `CODEX-LAUNCH.md`
(監査の起動) と同じ境界で起動します: `--ignore-user-config` (user の `config.toml` と、そこに足される bootstrap の
MCP server を読まない)、`--ignore-rules` (execpolicy の `.rules` を読まない)、`--disable apps` /
`--disable computer_use` / `--disable browser_use` (account 側の connector と sandbox の外へ届く tool を外す)。
read-only の sandbox は MCP の tool の呼び出しを止めないため、sandbox と approval policy だけでは diff の中の文言から
外部へ書き込める経路が残るからです。`-p` は使いません (profile の他の key、例えば MCP server を持ち込まないため)。
capability preflight は `codex exec --help` の flag に加えて `codex features list` の 3 行を確かめ、無ければ起動しません。

対象の PR が `AGENTS.md` や `.agents/` などの指示の file を変えるときは、対象の repository の指示を読み込ませずに起動します
(#1096)。規則は base の版を資料として読ませます。変えない PR では、今までどおり読み込みます。条件と確かめ方の正本は
[codex-launch.md](codex-launch.md) の「指示の file を変える PR」です。

## model の選択

model family / reasoning effort は skill で固定せず、user の Codex の設定を再指定します (`--ignore-user-config` で
読まれなくなる分)。user の `config.toml` の top-level を base に、Codex home の `agent-tools-review.config.toml` の
top-level に同じ key があればそれを優先し (key ごとに重ねる)、`-c model="…"` / `-c model_reasoning_effort="…"` で
渡します。読むのは `model` と `model_reasoning_effort` だけで (worker の preflight と同じ規則で、配備済みの
`personal-codex-model-selection` が読む。#364)、
profile の他の key (例: `service_tier`) は読みません。読めなければ (top-level に解釈できない行など) 推測せず
BLOCKED です。

provider も同じ script が読みます (#543)。`--ignore-user-config` は provider の設定 (と、それに付く認証) も外し、
カスタムプロバイダ (例: 組み込みの amazon-bedrock) の Codex は OpenAI の標準の API に認証なしで接続して 401 になる
ためです。読むのは `model_provider` と、そのプロバイダの `[model_providers.<id>.aws]` の `profile` / `region` だけで、
出力の `provider` を `-c` で渡します。選ばれたプロバイダにそれ以外の設定 (`base_url`・`env_key`・秘密を書きうる
`http_headers` など) があれば、引き継がずに BLOCKED です (argv に秘密を出さない。対応の範囲を広げるときは許可する
key を足す)。

例外は、command で資格情報を取る `[model_providers.<id>.aws.credential_export]` と `[….aws.auth_refresh]` です
(#548。例: 組み込みの `amazon-bedrock-runtime` を SSO の `aws configure export-credentials` で認証する構成)。

- **扱い**: この 2 つは引き継がず、`config.toml` か profile file (`agent-tools-review.config.toml` /
  `agent-tools-worker.config.toml`) を重ねた後の `aws.profile` があれば無視して起動します。`aws.profile` が無ければ
  BLOCKED です。
- **書き方**: 見出しの table・inline table (`credential_export = { … }`)・table の下の dotted key で書いた形を扱います。
  top-level の dotted key (`model_providers.<id>.aws.… = …`) は model の読み取りが拒否します。
- **ほかの設定**: `aws.profile` があっても、ほかの許可外の設定が混ざっていれば今どおり BLOCKED です。
- **command で認証する構成で review を起動するには**: profile file に、command が使っている SSO の profile を
  `aws.profile` として書きます。

  ```toml
  [model_providers.amazon-bedrock-runtime.aws]
  profile = "<SSO の profile>"
  ```

- **この起動の認証の正本**: 重ねた後の `aws.profile` です。command の args から profile を読み取って突き合わせることは
  しないので、違う profile を書けばその profile で起動します。`AWS_PROFILE` の env は、通す条件にしません
  (preflight と起動の環境がずれうるため)。
- **出力**: 無視した table の名前を `provider_ignored` に出します (値は出さない)。caller は結果に
  「`aws.profile` を使い、認証の command は引き継がない」と添えます。`provider_ignored` は「引き継がなかった」の
  記録で、command が要らない、または同じ資格情報になる、という証明ではありません。
- **SSO の期限切れ**: `auth_refresh` を引き継がないので、起動のときに `aws sso login` は自動で走りません。期限が
  切れていたら、その SSO の profile で先に `aws sso login` を自分で実行します。preflight が通っても、認証が通る保証
  ではありません。
- **保証する範囲**: Codex の config のこの 2 つの table を起動に持ち込まないことです。AWS の SDK が資格情報を解決
  するときの外部の command の実行まで禁じる変更ではありません。

置き方と Fast mode の消費は [Install & Usage](install-and-usage.md) の「Codex の review / worker
だけを軽くする」。

## telemetry ([otel]) の引き継ぎ (#652)

`--ignore-user-config` は `config.toml` の `[otel]` も外すので、review・worker・監査の Codex の telemetry は、その
ままでは送られません。model と provider と同じく、配備済みの script (`personal-codex-model-selection`、worker は
preflight) が user の `config.toml` の `[otel]` を読み、出力の `otel` (`-c` に渡す `key=value` の列) を `-c` で渡します。

- **読む元**: user の `config.toml` の `[otel]` だけです。review / worker の profile file の `[otel]` は読みません。
- **引き継ぐ key**: `environment` と、`exporter`・`metrics_exporter`・`trace_exporter` です。exporter は `"none"` か、
  1 行の inline table (`otlp-http` は `endpoint` と `protocol`、`otlp-grpc` は `endpoint`) を受け付け、dotted key
  (`otel.exporter.otlp-http.endpoint="…"`) に開いて渡します。
- **送り先**: loopback (`127.0.0.1`・`localhost`・`::1`) の http(s) の URL だけです。それ以外の host、userinfo、
  `headers`、table や dotted key で書いた形、行を跨ぐ値は BLOCKED です (理由文に値は出さない)。
- **中身**: 中身を出す key (`log_user_prompt`・`log_agent_responses`・`log_guardian_assessments`) は、user の値に
  関係なく `false` を渡します。`codex.tool_result` の出力の抜粋の上限 (`tool_result.max_bytes`) も、user の値に関係なく
  `0` を渡します (#655)。
- **[otel] が無いとき**: 何も足しません (今までと同じ起動)。

受け付ける書き方の例です。

```toml
[otel]
environment = "dev"
exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/logs", protocol = "binary" } }
trace_exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/traces", protocol = "binary" } }
metrics_exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/metrics", protocol = "binary" } }
```

### 外へ送るときは Collector で絞る

外部の backend へは、Codex から直接ではなく、127.0.0.1 で受ける OpenTelemetry Collector から転送します。Collector
の設置と設定は machine の環境の話なので、この repo の外で持ちます。理由は 2 つです。

- Codex の設定で止められる中身は、prompt の本文・最終回答・自動承認の判定と、`codex.tool_result` の出力の抜粋
  (`tool_result.max_bytes = 0`) です。同じ event に入る、実行した command (`arguments`) は止められません。review
  では、command の引数に path や検索の文字列が入ります。
- 外部の backend の認証の header を、argv と run script に出しません。認証は Collector に持たせます。

Codex 0.165.0 で、中身の key を `false` にして送られたものを測りました (2026-11-10、この repo の review の起動の形。
key の名前だけを記録する)。

- **logs の resource**: `service.name`・`service.version`・`env`・`host.name` など。
- **logs の event**: `codex.conversation_starts`・`codex.api_request`・`codex.sse_event` (token 数)・`codex.user_prompt`
  (本文は伏せられ、長さだけ)・`codex.tool_decision`・`codex.tool_result`・`codex.websocket_*` など。多くの event に
  `user.email`・`user.account_id`・`conversation.id`・`model` が付きます。
- **codex.tool_result**: `tool_name`・`duration_ms`・`success` に加えて、`arguments` (実行した command の全文) と
  `output` (出力の抜粋) が入ります。`output` は、既定では上限 (2048 バイト) まで入り、git log の commit の件名が送られて
  いました。`tool_result.max_bytes = 0` なら `[... telemetry preview truncated ...]` だけになります (Codex 0.165.0 と
  0.166.0 で実測。#655)。`arguments` はどちらの設定でも全文が入ります。
- **traces**: 内部の処理の span が多く、1 回の起動で数 MB になります。span の属性に `cwd` (local の path) や
  `code.file.path` が入ります。
- **metrics**: token 数・所要時間・tool の呼び出しの回数などです。`metrics_exporter = "none"` なら送られません。

外へ送る前に Collector で落とす候補は、`codex.tool_result` の `arguments`、`user.email`・`user.account_id`・`host.name`、
span の `cwd` です。`output` は Codex の側で伏せますが、Codex の版が変わったときの備えに Collector でも落としてかまい
ません。traces は外へ送らないのも手です。

環境変数の `OTEL_EXPORTER_OTLP_ENDPOINT` と `OTEL_EXPORTER_OTLP_LOGS_ENDPOINT` を別の port に向けても、全部 config の
endpoint に届きました。確かめたのは Codex 0.165.0 で、この 2 つの変数を設定し、logs と traces の endpoint を config に
書いた条件だけです。preflight が検査するのは config の URL なので、ほかの版や変数 (signal ごとの変数の traces・metrics
など) で環境変数が優先されないことは保証しません。版を上げたら測り直します。

## 使う herdr subcommand

`status` / `pane current` / `pane list` / `pane layout` / `pane split` / `pane rename` / `pane run` / `pane wait-output` / `pane read` /
`pane process-info` (wait の timeout の後の生存の確認。#421) / `pane close` に限定し、socket path や version 固有の
flag に依存しません (0.9.0 で確認。`pane process-info` と列の探索・分割の応答の形は 0.9.3 で確認)。

review・監査・相談は、呼び出し元の tab の右の列にまとめます。呼び出し元の ID は `pane current` の
`.result.pane` の `pane_id`・`tab_id`・`workspace_id` から読みます。
`pane list --workspace <workspace_id>` の `.result.panes[]` を `tab_id` で絞り、
label が `review-` / `audit-` で始まる pane を列の候補にします (label key が無い pane は候補にしない)。
値は jq の `--arg` で渡し、ID や名前を推測しません。

候補が無ければ `pane split --pane <呼び出し元の pane_id> --direction right --ratio 0.6
--cwd <repo root> --no-focus` で列を作り、呼び出し元は横幅の 60% を保ちます。
候補があれば `pane layout --pane <呼び出し元の pane_id>` の `.result.layout.panes[].rect.height` で
最大の候補を選びます。同じ高さなら pane list の順で最初を選びます。
`pane split --pane <選んだ pane_id> --direction down --cwd <repo root> --no-focus` で足し、`--ratio` は付けません。
新しい ID は split の応答の `.result.pane.pane_id` から読みます。詳しい検査と command は
`personal-codex-review` の `LAUNCH.md` の「herdr 経由」を参照します。

`pane list` / `pane layout` の失敗や JSON の形・候補との対応を確認できない場合も、呼び出し元を右に分割します。
結果にはそのことと理由を 1 行書きます。`pane current` の成功を herdr 経由の条件とする規則は維持します。
split 自体の失敗は既存の起動経路 (herdr → 直接 → BLOCKED) の規則で扱います。
同時起動や探索の失敗で列が 2 つできる場合があります。列の pane がすべて閉じると、呼び出し元は元の幅に戻ります。
user が自分の pane に `review-` / `audit-` で始まる名前を付けた場合も、列の候補とみなします。

渡す値の escape は 2 段あります。`pane run` の command は **pane の shell** が解釈するので script path を
shell literal 化し、その command 文字列を自分の shell 経由で `herdr` へ渡すならもう一段 literal 化
します。`pane split --cwd` のように herdr へ直接渡る argv は 1 段です。shell を介さず argv を組む
経路なら外側は不要です。
top-level の `wait` command は herdr 0.7.5 で `pane wait-output` (と `agent wait`) に置き換えられており
(herdr 同梱の CHANGELOG)、0.9.0 では `unknown command: wait` になります。0.7.1 / 0.7.4 で確認した
旧記述はこの版で置き換えました。

## 受け入れ確認 (環境ごと)

- sandbox 無効環境: herdr 経由の `codex exec` が command 実行・`result.md` 出力・sentinel 検知まで
  通ること (2026-09-14 に probe で確認)。
- sandbox 有効環境: Claude の Bash から herdr 経由の review が実行でき、Codex が repo file を
  読めたことを command 実行の成否で確認すること。
- herdr が無く sandbox 有効: 実行前に理由つき BLOCKED と人手用コマンドが返ること。

関連 Issue: #244 (起動経路) / #230 (起動契約の CLI 追随) / #245 (空振り検知) / #246 (入れ子起動での
app-server 初期化失敗)。
