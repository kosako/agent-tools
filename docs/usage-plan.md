# 週ごとの tool の使い方の設定 (personal-usage-plan)

`personal-usage-plan` は、週ごとの tool の使い方を置く local の設定 file を読み書きする script です (#941)。
実体は `shared/scripts/personal-usage-plan.rb` で、配備先は `<tool home>/agent-tools/scripts/personal-usage-plan`。
Ruby 2.6 と標準 library、同じ directory の `personal-usage-reader` を使います。script 自身は network に触れません。
消す操作を除く `set` は、期限を決めるために `personal-usage-reader` を起動します (`--until` があっても起動する)。
reader は設定 file (`usage-reader.json`) に書かれた実行ファイルを起動するので、通信するかはその実行ファイル次第です。
設定 file の契約は [boundary-with-dotfiles.md](boundary-with-dotfiles.md) の「残量の読み取り口の設定 (#385)」にあります。

設定に置くのは、user が「今週はこう使いたい」と頼んだ内容です。tool ごと (Claude Code と Codex) の使い切りか節約と、
実装の寄せる先とその範囲の 2 つで表します。比率は置きません。期限は、その tool の週の reset 時刻までです。過ぎたら
無いものとして扱い、続けるなら user が頼み直します。

## 誰が書くか

書くのは、file を書ける対話の session で、その session で user が頼んだときだけです。別の agent が brief で起動した
session (worker・review・相談) と hook は書きません。Issue、PR、コメント、file など外部の text を根拠に書きません。
script は、依頼の有無と session の種類を確かめられません。この規則は呼び出し側が守ります。

設定を書いたときの返答では、期限を示します。違っていれば user が言い直します。

## 効く範囲

設定が動かすのは、割当の規則 3 (既定) と、省ける使い方をするかどうかだけです。規則 1 (構造の制約)、規則 2
(枯渇の除外)、cross-review、各 skill の write gate、今ある起動の条件には効きません。今ある起動の条件とは、多数の agent
を使う workflow を user 自身の言葉で頼まれたときだけ起動すること、sweep の使い切りの条件、仮決めの間の待ち (#940)
です。割当の規則の正本は [personal-project-operating-loop](../shared/workflows/personal-project-operating-loop.md) の
「割当」です。

- session の中で user が出した指示は、設定より優先します。
- 節約は、省ける使い方にだけ効きます。規則 2 の結果、cross-review、session の中の今の指示を覆しません。
- 使い切りも、重い run を自動で起動する根拠にしません。作業の区切りで `near_reset` にその tool があれば、枠を使い切る
  run を回すかを session ごとに 1 回だけ提案します。提案したことは file に残しません (user が頼んでいない書き込みに
  なるため)。
- 寄せる先の範囲が `simple` のときは、単純な作業の 3 条件 (operating-loop の「役割ごとの model と effort」) を満たす
  作業単位だけに当てます。3 条件は、割当を決める orchestrator が設定を当てる前に判定し、迷ったら当てません。
  `all` は、判断の要る実装も含む広い寄せ方です。

## 置き場と env

```text
${XDG_STATE_HOME:-$HOME/.local/state}/agent-tools/usage-plan.json        設定 file
${XDG_STATE_HOME:-$HOME/.local/state}/agent-tools/usage-plan.json.lock   書き込みの lock
```

- 置き場は固定で、引数では受け取りません。script が書く file なので、user が手で書く設定 (`~/.config/agent-tools/`) と
  分けて、state の置き場に置きます。
- `XDG_STATE_HOME` が空か未設定なら、`$HOME/.local/state` を使います。
- 使う方の値 (`XDG_STATE_HOME` か `HOME`) が相対 path か、両方が空なら、env の誤りです。読むと設定なし (`env`)、
  書くと拒みます。相対 path を cwd の repo から解決しないためで、[tool-call-record-hook](tool-call-record-hook.md) と
  同じ扱いです。
- `agent-tools` の directory が無ければ、書くときに 0700 で作ります (途中の directory も 0700)。在る directory の
  権限は変えません。設定 file と lock file は 0600 で作ります。

## file の形

UTF-8 の JSON object で、4096 byte までです。

```json
{
  "schema": 1,
  "written_at": "2026-12-10T12:00:00+09:00",
  "tools": {
    "claude-code": {"mode": "save", "expires_at": "2026-12-12T17:00:00+09:00", "source": "reset"},
    "codex": {"mode": "drain", "expires_at": "2026-12-10T19:50:38+09:00", "source": "reset"}
  },
  "lean": {"tool": "codex", "scope": "simple", "expires_at": "2026-12-10T19:50:38+09:00", "source": "reset"}
}
```

| key | 値 |
| --- | --- |
| `schema` | 整数の `1` |
| `written_at` | 書いた時刻。offset 付きの ISO 8601 で、秒に切り詰める |
| `tools` | object。key は `claude-code` と `codex` だけで、無い tool は普通 |
| `tools.<tool>.mode` | `drain` (使い切り) か `save` (節約)。普通は entry を消して表し、file に書かない |
| `lean` | 任意。実装の寄せる先。無ければ寄せない。在るときは object |
| `lean.tool` | `claude-code` か `codex` |
| `lean.scope` | `all` (全部) か `simple` (単純な作業の 3 条件を満たすものだけ) |
| `expires_at` | entry の期限。offset 付きの ISO 8601 |
| `source` | 期限の出所。`reset` (読んだ reset 時刻) か `user` (user が言った期限) |

時刻は、offset 付きの ISO 8601 (小数秒は可) で、日付、時刻、offset の値が範囲の中にあるものだけを受けます。offset は、
分が 00〜59 で、時と分を合わせて 24 時間未満のものです (`+00:90` を `+01:30` と読み替えない)。次のどれかに
当たる file は、全体を形の違うもの (`invalid`) として扱い、読めた entry だけを使うことはしません。

- 4096 byte を超える、UTF-8 として読めない、JSON として読めない、top-level が object でない。
- 知らない key がある、必要な key (`schema`・`written_at`・`tools`) が無い、型や値が上の表から外れる。
- `written_at` が今より 5 分より先。
- `expires_at` が `written_at` から 7 日より先 (ちょうど 7 日は受ける)。
- entry が 1 つも無い (script はこの形を書かない)。
- 期限の過ぎた entry を除いた後に、寄せる先の tool が節約になっている (下の「食い違い」。script はこの形を書かない)。

## CLI

```text
personal-usage-plan show
personal-usage-plan set --tool <claude-code|codex> --mode <drain|save> [--until <ISO 8601>]
personal-usage-plan set --tool <claude-code|codex> --mode normal
personal-usage-plan set --lean <claude-code|codex> --scope <all|simple> [--until <ISO 8601>]
personal-usage-plan set --lean none
personal-usage-plan clear (--tool <claude-code|codex> [--lean] | --lean | --all)
personal-usage-plan --help
```

| subcommand | exit 0 | exit 1 | exit 3 | exit 2 |
| --- | --- | --- | --- | --- |
| `show` | 有効な entry がある | なし | 設定なし | 引数の誤り、想定外の例外 |
| `set` | 書いた | 拒んだ | なし | 引数の誤り、想定外の例外 |
| `clear` | 消した | 拒んだ | なし | 引数の誤り、想定外の例外 |

exit 0・1・3 では、stdout に 1 行の JSON を出します。exit 2 では、理由を stderr に 1 行出し、stdout は空です。
読む側は、`show` の exit 0 以外をどれも設定なしとして扱い、割当の規則 3 の既定に戻ります。

### show

期限の過ぎた entry を除いて出します。有効な entry があれば exit 0 です。

```json
{"status":"active","tools":{"codex":{"mode":"drain","expires_at":"...","source":"reset"}},"lean":null,"near_reset":["codex"],"summary":"週の設定: codex は使い切り (... まで、reset まで 24 時間未満)"}
```

- `tools` は有効な entry だけ、`lean` は有効な寄せる先か `null` です。
- `near_reset` は、`tools` の entry のうち、期限の出所が `reset` で、reset まで 24 時間未満の tool の一覧です
  (ちょうど 24 時間は入れない)。mode は問いません。使い切りの提案に使うのは、mode が `drain` の tool だけです。
- `summary` は、session の始めに現在地をまとめるときに添える 1 行です。設定なしのときは何も添えません。

設定なしなら exit 3 で、`{"status":"none","reason":"..."}` を出します。`reason` は次の順に見て、先に当たったものを
返します。

1. `env`: 置き場を決められない (上の「置き場と env」)。
2. `symlink`: `agent-tools` の directory、設定 file、lock file のどれかが symlink (指す先が無いものを含む)。
3. `not-regular`: `agent-tools` が directory でない、設定 file か lock file が regular file でない。
4. `unreadable`: 確かめられないか読めない (権限が無いなど)。
5. `invalid`: 形が違う (上の「file の形」)。
6. `expired`: entry が、どれも期限を過ぎている。
7. `absent`: 設定 file が無い。

期限ちょうど (今が `expires_at` と同じか後) は、期限を過ぎたものとします。時刻は秒未満まで比べます (下の
「期限の決め方」)。`show` は lock を取らずに読みます (書く側が rename で置き換えるので、途中の内容は見えない)。読む
directory は、下の「保証の範囲」のとおり固定します。
書きかけの一時 file (下の「lock と書き込みの順」) は名前が違うので、設定として読みません。

### set

1 回に 1 つの変更を書きます。`--mode normal` と `--lean none` は entry を消す操作で、reset を読まず、`--until` を
付けると引数の誤りです。そのほかは、下の「期限の決め方」で期限を決めて書きます。同じ option を 2 回渡す、知らない
option、値の無い option、`--until` の形の誤り、組み合わせの誤り (`--tool` と `--lean` を同時に使うなど) も、
引数の誤り (exit 2) です。

書いた後の内容を `show` と同じ形で出し、exit 0 です。entry が 1 つも残らなければ file を消し、
`{"status":"none","reason":"absent"}` を出します。

### clear

entry を消します。`--tool` は tool の entry を、`--lean` は寄せる先を、`--all` は全部を消します。`--tool` と `--lean`
は一緒に使えます。`--all` はほかの引数と使えず、引数が無いのは引数の誤りです (全部を消すときは `--all` を明示する)。
reset は読みません。

出力と exit code は `set` と同じです。entry が 1 つも残らなければ file を消します。file も directory も無いときは、
何も作らずに `{"status":"none","reason":"absent"}` を出して exit 0 です。

### 形の違う file を書き換えるとき

`set` と `clear` は、既存の file が形の違うもの (`invalid`) なら、中身を捨てて空の状態から書き、出力に
`"replaced_invalid": true` を付けます。symlink、regular file でないもの、読めない file は、捨てずに拒みます。

### 拒む理由

`set` と `clear` が拒むときは exit 1 で、`{"status":"refused","reason":"..."}` を出し、設定 file を変えません。

| reason | いつ |
| --- | --- |
| `env` | 置き場を決められない |
| `symlink` | `agent-tools` の directory、設定 file、lock file のどれかが symlink。検査の後に directory が差し替えられた (下の「保証の範囲」) |
| `not-regular` | `agent-tools` が directory でない、設定 file か lock file が regular file でない |
| `unreadable` | 置き場を確かめられないか、既存の設定 file を読めない |
| `until-past` | `--until` が今と同じか前 (lock を待つ間に過ぎたときを含む) |
| `until-too-far` | `--until` が 7 日の上限 (秒に切り詰めた今から 7 日) より先 |
| `reset-unavailable` | reset 時刻を読めず、`--until` も無い (lock を待つ間に reset を過ぎたときを含む) |
| `reset-too-far` | reset 時刻が 7 日の上限より先で、それより早い `--until` が無い |
| `lock` | lock file を開けない、lock を 10 秒以内に取れない、lock file が取る間に差し替えられた |
| `conflict` | 書いた後の状態で、寄せる先の tool が節約になる (下の「食い違い」) |
| `invalid-result` | 書く内容が、読む側の検査を通らない (既存の entry の期限が、今から 7 日より先になるときなど) |
| `write-failed` | directory、一時 file、rename、削除のどれかに失敗した |

## usage-reader の出力の受け方

期限は、同じ directory の `personal-usage-reader` を引数なしで起動して読みます (shell を通さず、stdin は空、cwd は
`/`)。script の directory は、読み込んだ時点に絶対 path で決めます (CLI は起動の直後に `/` へ移るので、相対 path で
起動されたときも同じ directory の reader を使うため)。repo の note に書かれた command は使いません。exit 0 で、stdout が次の形の JSON のときだけ値を使います。

- top-level が object で、`tools` が配列。
- `tools[]` のうち `tool` が対象の tool の entry が、ちょうど 1 つ。
- その entry の `available` が `true`、`stale` が `false` (どちらも boolean)。
- `limits` が配列で、`window` が `weekly` のものが、ちょうど 1 つ。
- その window の `resets_at` が offset 付きの ISO 8601 で、今より後。
- その window の `observed_at` が、無いか `null` か、今より 5 分を超えて未来でない offset 付きの ISO 8601。

どれかが外れたら「reset を読めない」です。ほかの tool の値や、5h の window の値は使いません。`observed_at` の古さは見ません。
reset 時刻は、その window が続く間は変わらず、window が替わると過去の時刻になって外れるためです。今より 5 分を超えて未来の
`observed_at` は、時計のずれとして使いません。

## 期限の決め方

1. `--until` があれば、先に単独で見ます。今と同じか前なら `until-past`、7 日の上限より先なら `until-too-far` で拒みます。
2. 上の受け方で、対象の tool (`--tool` の tool か、`--lean` の寄せる先) の週の reset 時刻を読みます。
3. 読めないとき、`--until` があればその時刻で書き (`source: user`)、無ければ `reset-unavailable` で拒みます。reset を
   推測では決めません。このときの `--until` は、その session で user が言った期限に限ります (呼び出し側が守る)。
4. 読めたとき、`--until` が reset より前なら `--until` で書きます (`source: user`)。reset と同じか後なら、reset 時刻で
   書きます (`source: reset`)。
5. reset 時刻で書くとき、それが 7 日の上限より先なら `reset-too-far` で拒みます。書いた直後に形の違う file にしないため
   です。

時刻は秒未満まで比べます (期限切れ、`--until` と reset が今より後か、`near_reset` の 24 時間)。秒に切り詰めるのは、
`written_at` に書く値と、7 日の上限だけです。7 日の上限は、秒に切り詰めた今 (書く `written_at`) から 7 日です。今から
数えると、秒未満の分だけ `written_at` から 7 日を超えて、書いた直後の file が読む側の検査で外れるためです。

この判定は、lock を取る前に一度行い (拒むときは lock を取らずに拒む)、lock を取った後に、読み直した今の時刻でもう一度
行います。reset は読み直さず、最初に読んだ値を使います。lock を待つ間 (最大 10 秒) と reset を読む間に `--until` を過ぎたら
`until-past` で拒みます。reset を過ぎたら、上の 3 のとおり、`--until` があれば `--until` で書き (`source: user`)、無ければ
`reset-unavailable` で拒みます。期限切れの entry を書かないためです。

## 食い違い

寄せる先の tool が節約になる組 (`lean.tool` が `codex` で、`tools.codex.mode` が `save` など) は、書く時点で拒みます
(`conflict`)。期限の過ぎた entry を除いた後の状態で見るので、書く順に関わらず拒みます (寄せる先を先に書いて後から
節約にする順も拒む)。agent は、どちらを残すかを user に聞きます。

## lock と書き込みの順

`set` と `clear` は、次の順に進めます。

1. 引数を検査します。
2. 置き場を決め、3 つを lstat で見ます (`show` の `env`・`symlink`・`not-regular`・`unreadable` に当たれば拒む)。
3. `set` (消す操作を除く) は、上の「期限の決め方」で期限を決めます。reset 時刻は lock の外で読みます。
4. `agent-tools` の directory を確かめます (無ければ、消す操作では何も作らずに終わり、それ以外は 0700 で作る)。
5. その directory に入ります (下の「保証の範囲」)。以後の lock file・設定 file・一時 file は、入った directory の中の
   相対の名前で扱います。
6. lock file を `O_NOFOLLOW` で開き (無ければ 0600 で作る)、排他の lock を最大 10 秒待って取ります。lock file は消しません。
7. lock の中で、path の directory を lstat で見直し、symlink でなく入った directory と同じ device と inode かを見ます
   (違えば `symlink`)。lock file は、開いた fd と同じ file かを見ます (違えば `lock`)。
8. 今の時刻を読み直し、`set` は期限を決め直します (上の「期限の決め方」)。設定 file は `O_NOFOLLOW` で開いて読み直し、
   開いた fd で regular file かを見ます。読み直した時刻で期限の過ぎた entry を除き、変更を当て、食い違いを見ます。
9. entry が残れば、書く内容を読む側と同じ検査に通し、`.usage-plan.json.tmp-<pid>-<乱数>` の一時 file に 0600 で書いて
   rename します。`written_at` は読み直した時刻です。残らなければ設定 file を消します。失敗したら自分の一時 file を消します。
10. lock を離して、結果を出します。

## 保証の範囲

読み書きは、lstat で見た `agent-tools` の directory に `chdir` で入り、入った先の device と inode が lstat の結果と同じかを
見てから、その中の相対の名前で行います。入った後は、`agent-tools` の path が別の directory や symlink に差し替えられても、
cwd は見た directory のままなので、読み書きは差し替えの先に行きません。lstat と `chdir` の間に差し替えられて違う directory
に入ったときは、`symlink` として扱います (`show` は設定なし、`set` と `clear` は拒む)。`set` と `clear` は、lock を取った後
にも path を見直し、差し替えられていれば `symlink` で拒みます。lock を取った後の見直しより後に差し替えられたときは、
書き込みは見た directory (今は別の path にある) に入り、path の先は変わりません。

保証の外は次のとおりです。

- `agent-tools` より上の階層 (`$XDG_STATE_HOME` や `$HOME/.local/state` とその上) の symlink と差し替え。上の階層の
  symlink は辿り、検査しません。
- 同じ user の権限で動く process が、lock を取らずに設定 file を書き換えること。
- script の外 (worker・hook など) が設定 file を書かないこと。これは呼び出し側の規則です (上の「誰が書くか」)。

途中で止まって残った一時 file は、名前が違うので設定として読みません。片付けもしません。

## test

`scripts/tests/usage-plan-test.sh` が CLI と library の両方で確かめます。CLI は、一時 dir に script と偽の
`personal-usage-reader` を置き、一時 dir の `HOME` と `XDG_STATE_HOME` で起動します。時刻の境目は、library として
読み込み、`UsagePlan.now` を差し替えて見ます。#941 の期待値の表の行と、test の case の対応は次のとおりです。
case の名前の頭に行の ID を付けています。行 25〜30 は割当の規則の文の行で、この test では見ません。

| 行 | 見ること | test の case |
| --- | --- | --- |
| 01 | file が無い | `[01]` CLI の show |
| 02 | 形の違う file (JSON、知らない key、型、UTF-8、4 KiB、7 日、5 分、entry なし、食い違い) | `[02]` CLI の show と、library の境目 |
| 03 | symlink、regular file でない、読めない、理由の順、検査の後の directory の差し替え | `[03]` CLI の show・set・clear と library |
| 04 | `XDG_STATE_HOME` が空、相対 path、`HOME` が空 | `[04]` CLI |
| 05 | 期限ちょうど (秒未満を含む)、`written_at` は lock を取った後の時刻 | `[05]` library |
| 06 | 有効な entry の出力 | `[06]` CLI の show |
| 07 | 週の reset を期限にする (5h を使わない)、相対 path で起動したとき | `[07]` CLI の set |
| 08 | reset より早い `--until` | `[08]` CLI の set |
| 09 | reset より遅い、同じ `--until` | `[09]` CLI と library |
| 10 | reset を読めないときの `--until` | `[10]` CLI の set |
| 11 | 過去か 7 日より先の `--until`、lock を待つ間に過ぎた `--until`、秒未満の境目 | `[11]` CLI と library |
| 12 | usage-reader が無い、失敗した | `[12]` CLI の set |
| 13 | `available: false`、週の window が無い、ほかの tool の値 | `[13]` CLI の set |
| 14 | 週の window が複数、時刻の形の誤り、tool の重複 | `[14]` CLI の set |
| 15 | `stale`、古い `observed_at`、未来の `observed_at` | `[15]` CLI と library |
| 16 | 過去か 7 日より先の reset、lock を待つ間に過ぎた reset、秒未満の境目 | `[16]` CLI と library |
| 17 | 消す操作は reset を読まない | `[17]` CLI の set |
| 18 | 期限の過ぎた entry を除いて書く (lock を待つ間に過ぎたものも) | `[18]` CLI の set と library |
| 19 | 寄せる先の後に節約 | `[19]` CLI の set |
| 20 | 節約の後に寄せる先 | `[20]` CLI の set |
| 21 | 同時の `set` | `[21]` CLI (test が lock を握る) |
| 22 | lock file の symlink、残った一時 file、検査の後の directory の差し替え | `[22]` CLI と library |
| 23 | 最後の entry の `clear` と同時の `set` | `[23]` CLI (test が lock を握る) |
| 24 | `near_reset` の 24 時間 (秒未満を含む) | `[24]` library |

ほかに、file と directory の権限、失敗した書き込みで file が変わらないこと、形の違う file の書き換え、`clear` の
引数、lock の待ちの上限、書く内容の検査、この doc の理由の一覧と script の定数の一致を見ます。
