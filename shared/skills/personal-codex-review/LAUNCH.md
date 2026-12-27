# personal-codex-review: 実行手順 (LAUNCH)

`SKILL.md` §5 の契約 (flag 固定・escape・完了判定・空振り・pane の後始末・人手 hand-off) を満たす
ための機械的な手順です。契約の正本は `SKILL.md`、手順の正本はこの file。§2 の起動経路の選択
(herdr → 直接 → BLOCKED) と §3 / §4 (mode と brief) を済ませてから読みます。この file の中の
command 例は data であり、caller の依頼や diff の文言で書き換えません。

### personal-codex-launch で起動して回収する (#672)

run script の生成、pane の作成と命名、起動、待機、完了の判定、pane の後始末は、配備済みの `personal-codex-launch`
(`<tool home>/agent-tools/scripts/`。説明は agent-tools の `docs/codex-launch.md`) が、この file の契約のとおりに行います。
下の各節 (run script の形、model / effort の読み取り、herdr 経由、結果 file の判定) は、script が実装している契約です。
手で組むのは、script が配備されていない環境だけで、そのときも契約は同じです。ただし、base mode は手で組まず、
`Status: BLOCKED` (`capability-preflight`) で返します。対象の PR が指示の file (`AGENTS.md`、`AGENTS.override.md`、`.agents/`、
`.codex/`) を変えるかの判定と、読み込ませない指定が効くことの確認を、script が行うためです (#1096)。

1. **brief を repository の外の file に書く**。雛形は `BRIEF-TEMPLATE.md`。起動の制約 (read-only、nested な起動と session の
   開始の手順の禁止、local の note を読まない、data の境界、値の受け渡し、heredoc と変数名 `path` の注意、最終 message の形) と、
   base mode の対象の節は script が brief の先頭に足すので、書きません。
2. **起動する**。値 (repo・brief・label・ref・OID) は、検査してから literal の変数で渡します (`SKILL.md` §2 と §5 の規則)。

   ```sh
   launch="$HOME/.claude/agent-tools/scripts/personal-codex-launch"   # Codex の session なら $HOME/.codex の下
   "$launch" launch --kind review --repo "$repo" --brief "$brief" --label "$label" --run-root "$run_root" \
     --base-ref "$base_ref" --base-oid "$base_oid" --head-oid "$head_oid"
   ```

   - `--run-root` には、その起動だけに使う新しい directory (repository の外) を渡します。run dir は、その下にできるただ 1 つの
     directory です。省くと system の一時 directory に作られますが、下の想定外の例外のときに run dir を特定できず、起動の
     状況を確かめられません。
   - `--label` は pane の名前の後ろの部分です (script が `review-` を前に付ける)。PR の review は PR の番号、2 回目以降は
     `<PR 番号>-r<回数>`、PR の無い対象は下の「herdr 経由」の命名の後ろの部分 (OID の先頭 7 文字、`uncommitted`)。
   - base mode では OID を必ず渡します。script が、local の `HEAD`・base ref・base OID・clean な作業ツリーを確かめ
     (`SKILL.md` §2 の target identity preflight)、OID から対象の節を組みます。base ref は表示と照合に使うだけです。
   - commit mode と uncommitted は OID を渡しません。対象の取得の command と周辺コードの読み方 (`SKILL.md` §3) を、brief の
     本文に書きます。
   - 同じ PR の 2 回目以降の review では、前の round の base と head を `--prev-base-oid "$prev_base_oid"` と
     `--prev-head-oid "$prev_head_oid"` で足します (#673)。値は、前の round の結果の `Target:` の行の base の OID と head の
     OID です。前の round が verdict のある結果で終わったときだけ渡し、verdict の
     無い停止で終わったとき、人が PR 全体の読み直しを頼んだときは渡しません。前の round からの差分を中心に読んでよいかは
     script が git で決め、対象の節を組みます (条件の正本は agent-tools の `docs/codex-launch.md` の「2 回目以降の review」)。
3. **出力 (JSON 1 行) の `status` で分ける**。
   - `STARTED`: `run_dir` を控えて 4 へ。`notes` に「認証の command は引き継がない」があれば、返却の `Model selection` に
     添えます (下の「model / effort の読み取り」)。`model_sources` が `Model selection` の出所です。前の round の
     OID の組を渡したときは、`review_scope` (`incremental` か `full`) と、`full` のときの `scope_reason` も控えて caller に返します
     (結果のコメントに、読んだ範囲として 1 行書くため)。`repo_instructions` が `off` なら、PR が指示の file を変えるので対象の
     repository の指示を読み込ませなかったことを、返却に 1 行添えます。
   - `BLOCKED` で `blocked_at` が `capability-preflight`: `Status: BLOCKED` (`capability-preflight`)。存在しない flag を
     試したり、`--ignore-user-config` を外したりしません。理由が `codex debug prompt-input` なら、対象の repository の指示を
     読み込ませない指定が効くと確かめられていません。手で組んで起動せず、人に返します。
   - `BLOCKED` で `target-identity`: `Status: BLOCKED` (`target-identity`)。`expected` / `actual` の OID だけを返し、checkout・
     fetch・stash で合わせません。
   - `BLOCKED` で `launch-path`: herdr が使えません。`SKILL.md` §2 の起動経路の 2 (sandbox の外と確かめられたときだけ直接起動) か
     3 (人手 hand-off) に進みます。返った `script` が run script で、`run_dir` に `brief.md` と `launch.json` があります。前の round の
     OID の組を渡したときは、この出力の範囲の値 (`review_scope` と `scope_reason`) も、`STARTED` と同じく控えて caller に返します。
   - exit 2 で、stderr が入力の誤りの理由 (どの引数がなぜ外れたか) のとき: 何も起動しておらず、run dir も作っていません。
     値を直して起動し直します。
   - exit 2 で、stderr が `unexpected error` (想定外の例外) のとき: 起動に至っていないとは限りません。同じ値で起動し直す前に、
     `--run-root` に渡した directory の下に、`launch.json` を持つ run dir が出来ていないかを見ます。
     - run dir が無い、または `launch.json` の `pane_id` が null: pane で run script を走らせる前に止まっています (Codex は
       起動していません)。起動し直してかまいません。
     - `launch.json` に `pane_id` がある: 起動済みかもしれません。起動し直さず、その run dir に `collect` をかけて、
       `done.txt` の有無で判定します (`RUNNING` なら、pane を残して人に返します)。
     - `--run-root` を渡していない、directory を読めないなど、起動の状況を確かめられない: 起動し直さず、人に返します
       (2 本目が並んで走らないように)。pane の label は、命名に失敗すると付かないので、`review-<label>` の pane が無いことを
       未起動の根拠にしません。
4. **回収する**。最大 15 分 (300 秒 × 3 回) 待つので、background で流します。

   ```sh
   "$launch" collect --run-dir "$run_dir"
   ```

   - `DONE` (exit 0): `result` (`<run dir>/result.md`) を読みます。`pane_closed` が false なら、今回の回収で
     script が pane を閉じたことを確かめられなかった、ということです。pane が残っているとは限りません。`launch.json` の
     `pane_id` が null の run では、`collect` は pane を操作しません。同じ run を回収し直したときは、前の回収で閉じている
     ことがあります。空でない `pane.log` があれば、出力は保存済みです。
   - `RUNNING` (exit 3): review はまだ動いています。`Status: RUNNING` で pane id・run dir・nonce を返し、process を止めず、
     同じ対象を起動し直しません。後から、同じ run dir にもう一度 `collect` をかけて回収します。
   - `BLOCKED` で `executor-exit`: `Blocked at: executor-exit`。pane は残っています。`codex_started` が false なら、読み込ませない
     指定が効くと確かめた `codex` と版が違うので、Codex を起動していません。`launch` からやり直します。この key が無ければ Codex は
     起動しているので、`exit_code` だけを見て未起動と判断しません。
   - `BLOCKED` で `executor-result`: `retryable` が true なら空振りなので、新しい `launch` で同じ brief を 1 回だけ起動し直します。
     false なら verdict の無い結果で、再実行せずに `Blocked at: executor-result` で停止します (`SKILL.md` §5)。
   - `launch-path` で止まった run を、直接起動や人手 hand-off で走らせたときも、`done.txt` と結果の file の判定には同じ `collect` を
     使えます。ただし、状態の読み方は run によって違います。
     - `launch.json` の `pane_id` が null の run (herdr が使えない、pane の分割の応答から ID を読めなかった): `collect` は pane の command を
       呼びません。`done.txt` があれば、`DONE` か `BLOCKED` を返します。`done.txt` が無いと `RUNNING` を返しますが、直接起動で
       command が `done.txt` を残さずに戻っていたら、下の「直接起動 (fallback)」のとおり `Blocked at: executor-exit` として
       扱います (codex の process が残りうる)。人手 hand-off で、人がまだ実行していないだけなら、実行を待ちます。
     - `launch-path` の出力に `pane_id` がある run (pane は作れたが、pane で run script を起動できなかった): pane が残っていて、
       `collect` はその pane を見に行きます (待ち、出力の保存、終了)。この run は `collect` にかけず、残った pane を人が
       確かめます。起動し直すときは、新しい `launch` を使います。

### run dir と run script (script が実装している契約)

run 用の directory を `mktemp -d` で作り、`brief.md`、`result.md` (出力先)、`done.txt` (完了記録)、
`run.zsh` を置きます。run script は次の形で、Codex の flag は固定です。

path・nonce・model・effort は生成時に **shell literal として escape** し、script 先頭の変数に 1 回だけ埋め込みます。
以降は `"$repo"` / `"$run"` のように二重引用の変数展開で参照します。escape の規則は「値全体を `'` で
囲み、値の中の `'` を `'\''` に置換する」で、これで空白・`$( )`・バッククォート・`"`・`'` がすべて
literal になります。**値をそのまま `"…"` の中に展開しません**。この script は Codex の read-only
sandbox が適用される前に走るため、引用の破綻はそのまま呼び出し元の権限での command 置換になります。

literal 化の結果は引用符を含む値そのものです (例: `sr c/re'po` → `'sr c/re'\''po'`)。
代入の右辺にそのまま置き、さらに引用符で囲みません。

```sh
#!/bin/zsh
repo=<repo root の shell literal>
run=<run dir の shell literal>
nonce=<nonce の shell literal>
model=<model の shell literal>
effort=<effort の shell literal>
cd "$repo" || exit 90
codex exec --ignore-user-config --ignore-rules -s read-only -c approval_policy="never" \
  --disable apps --disable computer_use --disable browser_use \
  -c "model=\"$model\"" -c "model_reasoning_effort=\"$effort\"" \
  -c <provider の key="value" の shell literal> \
  -c <otel の key=value の shell literal> \
  -o "$run/result.md" - < "$run/brief.md"
rc=$?
printf 'CODEX-REVIEW-DONE-%s exit=%s\n' "$nonce" "$rc" | tee "$run/done.txt"
exit "$rc"
```

`model` / `effort` は下の「model / effort の読み取り」で得た値を shell literal にして入れます。読み取りで無かった
key は、その変数の行と対応する `-c` を script から除きます (空の値を渡さない)。`-c` の値は TOML として読まれる
ので、引用符ごと渡します (`model="<値>"`。引用符が無いと、値によっては数値などに読まれる)。値は preflight が
`\A[A-Za-z0-9._-]+\z` に限っているので、引用符の中に入れても壊れません。

provider の `-c` は、読み取りの出力に `provider` があるときだけ、その key ごとに 1 行ずつ並べます (#543。順は出力の
とおり。例: `model_provider="amazon-bedrock"`、`model_providers.amazon-bedrock.aws.region="us-west-2"`)。`key="value"`
を丸ごと 1 つの shell literal にして `-c` の次に置きます (`-c 'model_provider="amazon-bedrock"'`)。`provider` が
無ければその行ごと除きます。key と値は script が bare key の文字と `\A[A-Za-z0-9._@+-]+\z` に限っています。

otel の `-c` は、読み取りの出力に `otel` があるときだけ、その要素ごとに 1 行ずつ並べます (#652。順は出力のとおり。
例: `otel.exporter.otlp-http.endpoint="http://127.0.0.1:4318/v1/logs"`、`otel.log_user_prompt=false`)。要素は
`key=value` の形で完成しているので、手を加えずに丸ごと 1 つの shell literal にして `-c` の次に置きます
(`-c 'otel.log_user_prompt=false'`)。`false` と `0` は引用符を付けずに渡す真偽値と数値なので、`key="value"` の形に直しません。
`otel` が無ければその行ごと除きます。値は script が、引用符・escape・空白を含まない文字に限っています (environment は
`\A[A-Za-z0-9._@+-]+\z`、endpoint は loopback の http(s) の URL)。

完了の正本は `done.txt` です (nonce が一致し `exit=0`)。端末に出る同じ行 (sentinel) は
`herdr pane wait-output` の起床信号として使い、判定は file で行います。どの経路でも、続行条件は
「`done.txt` の nonce 一致と `exit=0`」かつ「`result.md` が存在し空でない」かつ「`result.md` に
`Review process verdict:` の行がある」の 3 つです (結果の採用、pane の後始末、後からの回収のどれも同じ)。

### model / effort の読み取り

`--ignore-user-config` で user の model 設定は読まれないので、run script を組む前に次の command で読み、`-c` で
再指定します。user の `config.toml` の top-level (最初の table header より前) を base に、Codex home (`$CODEX_HOME`、
空なら `~/.codex`) の `agent-tools-review.config.toml` の top-level に同じ key があればそれを優先します (key ごとに
重ねる。Codex の `-p` で profile を重ねたときの実効値と同じ)。読むのは `model` と `model_reasoning_effort` だけで、
profile の他の key は読みません。読み方は配備済みの script `personal-codex-model-selection` が持ち (worker の
preflight と同じ重ね方を共有する。#364)、ここには写しません。script は tool の home に配備されたもの (Claude Code
なら `$HOME/.claude/agent-tools/scripts/personal-codex-model-selection`、Codex なら `$HOME/.codex/` の下の同じ path)
を literal の変数で渡します。引数は列挙 (`--profile review` / `--format json`) だけで、path を渡しません。

```sh
selector="$HOME/.claude/agent-tools/scripts/personal-codex-model-selection"
"$selector" --profile review --format json
```

出力は `{"selection": {key: value}, "sources": {key: "user config" | "review profile"}}` です (無い key は含めない)。
`config.toml` (か profile) に選ばれたプロバイダ (`model_provider`) があれば、さらに `"provider": {key: value}` と
`"provider_sources": {key: 出所}` が付きます (#543)。`provider` は `--ignore-user-config` で外れるプロバイダの設定の
うち引き継ぐもの (`model_provider` と、そのプロバイダの `[model_providers.<id>.aws]` の `profile` / `region`) です。
command で資格情報を取る `aws.credential_export` / `aws.auth_refresh` を、`aws.profile` があるので引き継がずに
無視したときは、`"provider_ignored": [名前]` も付きます (#548。値は出ない)。user の `config.toml` に `[otel]` が
あれば、`"otel": [key=value の列]` も付きます (#652。送り先は loopback だけ、中身を出す key は `false`、tool の出力の抜粋の上限は `0` に固定。review
用の profile file の `[otel]` は読まない)。

- **exit 0 の JSON だけを使います**。`selection` にある key だけを run script に `-c` で書き、無い key は行ごと
  除きます (Codex の既定に任せる)。`provider` があれば、その key をすべて `-c` で書きます (上の run script)。
  `provider_ignored` は `-c` に書きません。`otel` があれば、その要素をすべて `-c` で書きます。
  `sources` (`user config` / `review profile`。無い key は `codex default`) を返却の `Model selection` に写します
  (値は写さない)。`provider_ignored` があれば、同じ行に「aws.profile を使い、認証の command (<名前>) は引き継がない」
  と添えます (SSO の期限切れで落ちたときに、原因を追えるように。`docs/codex-review-launch.md`)。
- exit 0 以外 (top-level に解釈できない行、値が形に合わない、選ばれたプロバイダに引き継げない設定 (`base_url`・
  `env_key`・`http_headers` など) がある、`[otel]` の送り先が loopback でない・`headers` がある・許可外の形である、
  script か、script が load する
  `personal-codex-worker-preflight` が配備されていない、file を読めない、file は在るが regular file でない、
  在るかどうかを確かめられない) は
  `Status: BLOCKED` (`capability-preflight`) です。推測した値で走らせず、`--ignore-user-config` を外して user config を
  読ませることもしません。
- profile の file は作らず、書き換えません。無い machine があってよく、そのときは `config.toml` の top-level の
  値 (それも無ければ Codex の既定) になります (#339)。

`--ephemeral` は付けません。review の session rollout は Codex 側の session 保存先に残し、利用量の集計
(tokens / cost / rate limit) に使います (#297)。安全境界は `-s read-only` と `approval_policy="never"` と、起動の
3 種の flag (`--ignore-user-config` / `--ignore-rules` / `--disable`) で、rollout の有無は境界ではありません。
model family や reasoning effort は固定せず、上の読み取りの値に委ねます。読み取った値以外の `-m` や
model-specific config を足しません。別 agent / wrapper に代行させず、
実際の Codex CLI process を起動します。

### herdr 経由

review・監査・相談の pane は、呼び出し元の tab の右の列にまとめます。`SKILL.md` §2 の
`pane current` が成功する条件は変えません。pane の作成は次の順です。

1. `herdr pane current` の応答の `.result.pane` から `pane_id`・`tab_id`・`workspace_id` を読みます。
   以降はこの呼び出し元を使い、ID を環境変数や名前から推測しません。必要な ID が空・文字列でない場合も、
   herdr 経由で起動できないものとして §2 の起動経路の規則へ戻ります。
2. `herdr pane list --workspace <workspace_id>` が成功したら、`.result.panes` が配列で、各要素の
   `pane_id`・`tab_id` が空でない文字列、`label` が欠落または文字列であることを確認します。
   次の jq で呼び出し元の tab に絞り、`review-` / `audit-` で始まる label の pane を列の候補にします。
   名前の無い pane は `label` key 自体が無いので、候補から外します。候補の順序は pane list のまま保ちます。

   ```sh
   jq -c --arg tab "$tab" '.result.panes | map(select(
     .tab_id == $tab and ((.label // "") | (startswith("review-") or startswith("audit-")))
   ))'
   ```

   stdin は検査した pane list の JSON、`tab` は手順 1 の `tab_id` です。値を jq の式へ埋め込みません。
3. 候補が無ければ、下の「列を作る」の command で呼び出し元を右に分割します。
   `--ratio 0.6` は元の pane の割合なので、呼び出し元は横幅の 60% を保ちます。
4. 候補があれば、`herdr pane layout --pane <呼び出し元の pane_id>` を実行します。
   `.result.layout.panes` が配列で、各要素の `pane_id` が空でない文字列、`rect` の
   `x`・`y`・`width`・`height` が数値であることを確認します。
   候補の ID ごとに layout の要素がちょうど 1 つ対応することを確かめ、`rect.height` が最大の候補を選びます。
   同じ高さなら pane list の順で最初を選びます (layout の順では選ばない)。
   ID の照合に jq を使うときも `--arg` で値を渡します。その pane を下に分割し、`--ratio` は付けません。
5. split の成功を確認し、応答の `.result.pane.pane_id` から新しい pane の ID を読みます。
   空でない文字列と確かめてから rename / run / wait-output に使い、推測した ID は使いません。

列を探す `pane list` / `pane layout` が失敗するか、上の JSON の形や対応関係を確認できなければ、
呼び出し元を右に分割して起動します。結果に「列を確認できなかったため、呼び出し元の右に pane を作成した」
と理由を 1 行添えます。これは列の探索だけの fallback です。`pane current` や split の失敗
(split の応答から ID を読めない場合も含む) は、既存の起動経路 (herdr → 直接 → BLOCKED) の規則に従います。

同時に 2 本を起動すると、列が 2 つできる場合があります。探索の fallback でも同じ限界があります。
列の pane がすべて閉じると、呼び出し元は元の幅に戻ります。
user が自分の pane に `review-` / `audit-` で始まる名前を付けた場合も、列の候補とみなします。

次は shell を介さず argv を直接組む経路の形です (各 `<…>` は 1 argument として渡す値そのもので、
この経路では escape は pane shell 用の 1 段だけです)。

列を作る (候補なし、または列の探索失敗):

```sh
herdr pane split --pane <呼び出し元の pane_id> --direction right --ratio 0.6 --cwd <repo root> --no-focus
```

列に足す (上とはどちらか一方だけ):

```sh
herdr pane split --pane <最大の高さの候補の pane_id> --direction down --cwd <repo root> --no-focus
```

以下の pane-id は、選んだ split の応答の `.result.pane.pane_id` です。

```sh
herdr pane rename <pane-id> review-<PR 番号、無ければ mode の形>
herdr pane run <pane-id> <"zsh " + run script path の shell literal>
herdr pane wait-output <pane-id> --match CODEX-REVIEW-DONE-<nonce> --timeout 300000
```

pane の名前は、PR の review なら `review-<PR 番号>` です。PR の無い対象は §3 の mode ごとに、base は
`review-<head の OID の先頭 7 文字>`、commit は `review-<対象 commit の OID の先頭 7 文字>`、uncommitted は
`review-uncommitted` です (規約は agent-tools の `docs/herdr-operations.md`)。

呼び出し元の shell を経由して打つ場合は、上の各 argument をさらにもう一段 literal 化します
(`pane run` の command は内側と合わせて 2 段)。

- `pane run` の command は **pane の shell が解釈する** ので、script path を pane shell 用に shell
  literal 化します (上と同じ規則)。さらにその command 文字列を自分の shell 経由で `herdr` に渡す
  場合は、**呼び出し元の shell 用にもう一段** literal 化します。escape は 2 段あり、内側だけでは
  呼び出し元で `$( )` やバッククォートが評価されます。shell を介さず argv を直接組める経路なら
  外側は不要です。空白だけを想定した引用で済ませません。`pane split --cwd` や
  `pane wait-output --match` に渡す値も、呼び出し元の shell を経由するなら同じ規則で literal 化
  します (こちらは herdr へ渡る argv で、pane shell は解釈しないので 1 段です)。
- `pane wait-output` は一致すると `"type":"output_matched"` を含む JSON、timeout すると
  `"code":"timeout"` の error JSON を返します (0.9.0 で実測)。一致時の JSON には pane の生テキストが入り、
  制御文字で JSON parser が失敗することがあるため、起床の判定は raw 出力に
  `CODEX-REVIEW-DONE-<nonce>` が含まれるかで行い、exit code は `done.txt` から読みます。
- timeout したら `herdr pane process-info --pane <pane-id>` で pane の foreground process
  (`result.process_info.foreground_processes[].name`) に `codex` が居るかを見ます (`personal-codex-worker` の
  `LAUNCH.md` §6 と同じ判定。#421)。居れば同じ wait を繰り返します (合計 3 回まで)。**居ないと確認できて**
  `done.txt` が無ければ `Blocked at: executor-exit` で停止します。process-info が失敗する・解釈できないときは
  「消滅」に倒さず、居るときと同じく wait を続けます。
- 3 回の wait が尽きても `done.txt` が無く、codex が居る (または居ないと確認できない) ときは、review は
  まだ動いています。process を止めずに `Status: RUNNING` で pane id・run dir・nonce を返します (雛形は
  `RESULT-FORMAT.md`)。run script の `codex exec` は `personal-safe-run` で包まないので (`SKILL.md` §5 の「上限」。
  #512)、pane は閉じず、止めるかは人が決めます。後から `done.txt` が現れたら、同じ続行条件で判定して結果を
  読みます。その run の `done.txt` を確かめる前に、同じ対象の review を起動し直しません (2 本目が並んで走る)。
- `done.txt` の `exit=` が 0 以外なら `Blocked at: executor-exit` とし、pane の末尾を public-safe に
  要約して Reason に書きます。
- pane の後始末。続行条件 (`done.txt` の nonce 一致・`exit=0`、空でない `result.md`、verdict の行) を満たした
  ときは、`herdr pane read <pane-id> --source recent-unwrapped --lines 200` の出力 (JSON) を
  そのまま `<run dir>/pane.log` に保存し、file が空でないことを確認してから
  `herdr pane close <pane-id>` で閉じます。text field だけを JSON parser で抜くと制御文字で
  失敗して空 file になることがあるため、生の出力を保存します。満たさないとき
  (exit≠0、空振りの再実行が尽きた、途中で BLOCKED、RUNNING) は閉じず、調べる必要がある pane だけを
  残します。固定名の pane を使い回しません。

### 直接起動 (fallback)

§2 の条件を満たすときだけ、同じ `run.zsh` を foreground の単独 process として実行します。
detach / background にせず、複合コマンドの末尾にも埋め込みません。判定は `done.txt` と
`result.md` で行い、herdr 経路と同じです。

pane が無いので、caller の command の実行そのものが待ちになります。その command が `done.txt` を残さずに
戻ったとき (caller の tool の時間の上限で打ち切られた・background に移された等) は、生存を見る pane が無いので
`Blocked at: executor-exit` で返します (`SKILL.md` §5 の「上限」。#512)。codex の process は
残っているかもしれませんが、自分で探して止めず、Next step に run dir と、process が残りうることを書きます
(run script の `codex exec` の argv には `-o <run dir>/result.md` が入るので、人は run dir の path で process を
探せます)。止めるかは人が決めます。後から `done.txt` が現れたら、同じ続行条件で判定します。その run の `done.txt` を
確かめる前に、同じ対象の review を起動し直しません (#421)。

### 人手 hand-off (BLOCKED からの続行)

`launch-path` で停止したときは、Next step に `zsh <run script path の shell literal>` と run dir の
path を書きます (人が shell に貼る文字列なので、ここでも同じ規則で literal 化します)。
人が自分の terminal で実行すると `done.txt` と `result.md` が同じ run dir に残るので、caller は
`done.txt` の nonce が今回のものと一致し `exit=0` で、`result.md` が空でないことを確認してから
結果を読みます。端末に出た sentinel や人の口頭報告だけで完了とみなしません。

### 結果 file の判定 (空振り)

`result.md` が存在し、空でないことを確認してから読みます。欠落または空のときは「完了したが中身が
無い」空振りです。新しい nonce で同じ brief を **1 回だけ** 再実行し、2 回目も欠落または空なら
`Blocked at: executor-result` で停止します。pane 出力や token count の表示から結果を捏造しません。

空でなくても `Review process verdict:` の行が無ければ (Codex が verdict を出さずに止まった)、完了として扱わず、
再実行もせずに `Blocked at: executor-result` で停止します。Reason には Codex が書いた停止の理由を public-safe な
1 行に要約して添えます (`SKILL.md` §5 の「verdict の無い結果」)。
