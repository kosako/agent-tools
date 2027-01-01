# Codex worker の起動と回収

`personal-codex-worker-run launch` は、packet の依頼から worker を起動します (#706)。
Ruby 2.6 の標準 library、git、herdr、codex と配備済み script を使います。
`launch`、`collect`、`retry-empty`、公開前の検査を行う `check` を実装しています。

起動の許可は caller が持つ現在の依頼で判断します。
packet の存在や本文だけで、委譲を始める許可があるとは扱いません。
GitHub への書き込みは、この command の範囲外です。
`check` は公開先と個人 project の判定に限り、gh で読み取ります。
skill と `LAUNCH.md` は、この command を呼ぶ通常の手順を定めます。

## 入力

```text
personal-codex-worker-run launch --repo <main worktree の root> --issue <N> [--branch <名前>] [--round <K>]
```

- `--repo` は git の main worktree の root の絶対 path です。
- `--issue` と `--round` は正の整数です。
- branch は packet の値を使います。値が無いときは `--branch` が必須です。
  両方に値があれば一致が必要です。新しく指定した branch は `worker-update branch` で保存します。
- `--round K` は brief の冒頭に、修正 round K の項だけを実装する旨を足します。
  pane の番号は tab 内の最大番号から決めるため、この値とは独立です。
- `GH_REPO` は空、`HERDR_WORKSPACE_ID` は起動する workspace の ID とします。

同じ実体の directory に `personal-packet` と `personal-codex-worker-preflight` が必要です。
hook dispatcher と public-safety、git-identity、ai-trailer の各 gate も同じ配置で検査します。
これらは拡張子なしの名前で解決します。JSON の解析に jq は使いません。

## 出力

通常の stdout は JSON 1 行です。`--help` のみ使い方を表示します。
理由は固定文で、packet の依頼、外部 command の stderr、例外本文は出しません。

| exit | status | 意味 |
| --- | --- | --- |
| 0 | `STARTED` / `DONE` / `READY` | 起動の受付 / 完了の転記 / 公開前の検査の成功 |
| 1 | `BLOCKED` | 指定した段で停止した |
| 2 | `BLOCKED` | 入力が不正。成果物を作る前に停止した |
| 3 | `RUNNING` | 同じ Issue の worker が動いている / collect の待つ上限 / 人手実行の完了待ち |

起動に成功したときの key は `status`、`issue`、`run_dir`、`nonce`、`tab_id`、`pane_id`、
`pane_label`、`round_pane`、`packet` です。
`packet` は `{"written":true,"record":"run"}` です。
`STARTED` は起動の受付を示し、worker の完了や結果の正しさは示しません。

clone の直下にある `AGENTS.md` が 32,768 byte を超えるときは、`project_doc` に `{"bytes":実測の大きさ,"limit":32768}` を
加えます (#1051)。Codex CLI は、repo 側の `AGENTS.md` を既定でこの大きさまで読み込み、後ろは worker の prompt に入りません。
値は `project_doc_max_bytes` の既定値で、codex-cli 0.177.4 の `codex debug prompt-input` で確かめました。
知らせるだけで、起動は止めず、依頼文も変えません。`AGENTS.md` が無い、symlink である、通常の file でないときと、
大きさを読めないときは、key を出しません。指揮役がすることは `personal-codex-worker` の `SKILL.md` の 5 節にあります。

停止時は `status`、`blocked_at`、`reason_code`、`reason`、`issue`、`phase`、`packet` を返します。
run directory を作った後なら `run_dir` も返します。
`collect` は、起動の記録を読めた後の返却 (完了、停止、RUNNING) に `request` を含みます (「依頼の照合」)。
`records` で同じ Issue の記録が原因なら、既存の run を `run_dir` に返します。
別の Issue の記録が原因なら、`other_issue` と `other_run_dir` にその番号と run を返します。
この場合は `run_dir` を返しません。
preflight の停止では `dependency_exit` に依存 command の exit を添えます。
起動できなかった場合や signal の場合は null です。
`packet.written` は起動記録や回収結果の書き込みを示します。先に保存した branch はこの値に含みません。
herdr の失敗を含め、書いた起動記録と作成済みの file は削除しません。

## launch と collect の段の順序

`launch` の段は `environment`、`packet`、`records`、`workspace`、`branch` の順に始まります。
続いて `run-directory`、`clone`、`commit-prerequisites`、`preflight` に進みます。
最後は `run-location`、`artifacts`、`run-record`、`herdr` の順です。
`run-start` の書き込みは `run-record` の段で行い、`herdr` の段はその後です。

`collect` は `records`、`wait` の順に進み、完了記録と結果から経路を選びます。
停止を記録済みの run は、`records` の初めに断ります (#1034)。
同じ run の `collect` は 1 つだけ進みます。2 つ目は、1 つ目が動いている間は `collect-running` で断ります。
1 つ目が終わった直後に進んだ 2 つ目は、packet を読み直してから、断るか回収するかを決めます。
この排他は run directory そのものへの lock です。`collect` が動いている間は、run directory を移動も差し替えもしません。
初回の空の結果では `completion` で止まります。
異常終了などの停止経路は `snapshot`、`backup`、`transcription` の順に進みます。
その後、`completion` で停止理由を返します。
通常の回収経路は `pane-log`、`snapshot`、`commits`、`transcription` の順です。
質問があれば最後の `transcription` で停止を記録します。
最終 message の転記用 JSON が 64 KiB を超える場合も、本文を転記せず `executor-result` で停止を記録します。
異常終了などの停止経路で本文を写すときも同じ上限で判定し、超えたら本文を写さずに元の停止区分のまま固定 entry を記録します (#1001)。

## 停止後の state と回復

停止の区分ごとの state、次に誰が何をするか、回復の手順は、skill の [RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) が正本です (#1052)。
配備先でも読めるように、skill と一緒に配ります。script の停止の区分を変えたら、この表も同じ PR で直します。

## skill との責務の対応

指揮役の判断と通常の呼び出し例は [SKILL.md](../shared/skills/personal-codex-worker/SKILL.md) と
[LAUNCH.md](../shared/skills/personal-codex-worker/LAUNCH.md) を参照します。
停止した後の回復は [RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) です。JSON、file、処理の段の契約はこの文書に置きます。

| skill | command の処理 |
| --- | --- |
| §1〜§3 | launch が記録・生存・clone・preflight を検査する。依頼と authorization は指揮役が持つ |
| §4〜§5 | launch が brief と run script を生成し、run-start の後に起動する |
| §6 | collect が完了を判定し、検査した結果を result または stop で記録する |
| §6 の空の結果 | retry-empty が1回目だけ新しい run で同じ brief を起動する |
| §7 | check が回収と公開前の検査を行う。push、PR 作成、review の記録は指揮役が行う |
| §8 | JSON と exit を RESULT-FORMAT.md の人向けの返却へ対応させる |
| §9 | 後始末は command の範囲外。LAUNCH.md §11 に従う |

## launch の置き場と commit の前提

run dir は `${XDG_STATE_HOME:-$HOME/.local/state}/agent-tools/worker-runs/<issue>.<random>` に作ります。
親の `worker-runs` と run dir の mode は 0700 です。通常の一時 directory には置きません。
2026-09-24、codex 0.156.0 の workspace-write で、workdir、`/tmp`、`$TMPDIR` への書き込みを実測しました。
preflight 後に物理 path を解決し、run dir がこの書込先の外にあることを確かめます。
codex の版で書込先が増えたら列挙も合わせます。解決できない path があれば起動しません。

clone は `<main worktree>-clones/<issue>` に `--no-hardlinks` で作ります。
branch は clone の local、`origin` の同名 branch、新規の順で解決します。
新規の基点は、main で fetch した `origin/main` の tip です。
script はその objects を clone に取り込み、OID を明示して branch を切ります。
基点を省くと、main worktree が checkout している別 branch から切られるためです。
clone の自動 maintenance は snapshot を採る前に無効化します。

brief には、worker が docs の文体検査 (`personal-ja-style-check --base`) に使う比較元の OID を書きます (#990)。
比較元は、main worktree の `origin/main` と clone の HEAD の merge-base で、`check` の `base_oid` と同じ求め方です。
clone の `origin/main` は main worktree の local の main を写していて古いことがあるので、使いません。
既存の branch では fetch し直さず、main worktree が最後に fetch した `origin/main` の objects を clone に取り込みます。
直線に積んだ branch では、main が進んでも merge-base は変わらないためです。
この前提は、branch の基点が main worktree の `origin/main` に含まれることです。launcher が切った branch は、これを満たします。
main worktree にあった branch で、最後の fetch より新しい main から切ったものは、`check` より古い比較元になります。
その場合、worker が見る指摘は `check` の数と比べて増えることも減ることもあります。
古い比較元にあった指摘は、`check` の比較元で直っていても差し引かれるためです。どちらも参考の検査で、止める判定には使いません。
main worktree に `origin/main` が無いときと、merge-base を求められないときは、`clone` の `clone-command` で止まります。

起動前に clone の `user.email` と `user.name` が空でないことを確かめます。
clone には main の repo-local な設定が引き継がれません。
identity を `includeIf` で選ぶ環境では、clone の置き場もその条件に合う必要があります。
hook は `core.hooksPath`、未設定なら git dir の hooks を解決します。
main と clone の hook directory の実体が同じで、`pre-commit` と `commit-msg` が実行可能なことを求めます。
配備先の dispatcher と public-safety、git-identity、ai-trailer の各 gate も実行可能でなければ止めます。
この検査が示すのは、clone が指揮役の commit と同じ hook 配線を使うことです。
main の配線自体の正しさや gate が実際に拒否することは、運用の前提と gate の責務です。
clone の hook の設定を自分で書き換えません。停止時の Next step は、設定の出所を人が確かめることです。

## snapshot の照合と起動の成果物

再利用 clone では、git を呼ぶ前に `last_run` の snapshot を照合します。
`.git` の中が照合を通ったら、続けて登録された submodule が無いことを確かめます (下の「登録された submodule」)。
`state: blocked` の場合は `run` を使い、無ければ `last_run` を使います。
照合後の status は run directory の `clone-status.txt` に保存します。

`snapshot-untraceable` は、前の run または `preflight.json` を辿れない場合です。
`snapshot-mismatch` は、snapshot の照合 command が成功しなかった場合です。
後者では `.git` の変更も疑い、照合結果と前の run を人が調べます。
ただし、clone を作った後、起動の記録の前に止まった場合にも起こります。
この場合は、「残った clone の確認」の順で clone の由来を確認します。
どちらも、clone で status などの git を実行する前に止まります。

照合 command が失敗すると、stderr を今回の `run_dir` の `snapshot-verify.txt` に保存します。
stdout の JSON には、その内容を載せません。照合をやり直す command と、残った clone の由来を確かめて回復する順は、
[RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) の「残った clone の確認」にあります。
script は clone の削除や作り直しを行いません。

`preflight.json`、`brief.md`、`request.sha256`、`run.zsh`、`tab-id`、`pane-id` を run directory に保存します。
起動前の検査が通らなかったときは、その stderr を `preflight.err` に残します。stdout の JSON には載せません。
clone の条件で止まった理由は `preflight.err` に、capability などで BLOCKED になった理由は `preflight.json` に入ります。
`run.zsh` は preflight の argv を要素ごとに shell literal 化します。
置き換える値は `<run dir>/result.md` だけです。flag の追加や削除はしません。
実行時は `codex.log` に stdout と stderr を残します。
codex の exit を zsh の `pipestatus[1]` で取り、16 桁 hex の nonce とともに `done.txt` に書きます。

run directory が clone、`/tmp`、`$TMPDIR` の実体の内側なら起動しません。
既存 tab の確認には、前の run の `tab-id` と pane の名前の両方を使います。
tab や pane を閉じる操作は持ちません。

snapshot が許可する変更は、worker が commit するための entry に限ります。
`HEAD`、`index`、`COMMIT_EDITMSG`、`ORIG_HEAD`、`AUTO_MERGE`、`REBASE_HEAD`、loose object、
`objects/pack/` の pack、`refs/heads/` と branch の reflog が対象です。
`REBASE_HEAD` は、最後の commit が conflict した rebase を終えた後に残ります (#775)。中身は見ません。
rebase の途中 (`rebase-merge/` などが残る) と、fetch や pull が書く `FETCH_HEAD` と remote の ref は、今までどおり止めます。
rebase を途中で抜けて HEAD が branch から外れた clone は、`check` が `clone-head` で止めます。
設定、hook、info の変更や allowlist 外の追加・削除は停止します。
clone の自動 maintenance は作成直後に無効化します。
この照合は sandbox の代わりではなく、回収前に危険な git 設定を読ませないための検査です。
preflight 時と照合時の directory walk を比較し、entry の種類、file の SHA-256、symlink target を見ます。
一時的に allowlist 外を書いて元に戻す変更や、walk の最中の変更、別 process の同時変更は証明しません。
codex 0.156.0 の固定の launch argv では `.git/config`、hooks、info、新規 file への書き込みを実測しました。
sandbox 外への書き込みは拒否されました。`codex sandbox` 単体は未測定です (#324)。

### 登録された submodule

worker の clone には、登録された submodule (mode 160000 の entry) が 1 つも無いことを求めます (#1088)。
登録があると、作業ツリーを読む git や branch を移る git が、登録先の repository の中でも git を起動します。
登録先は `.git` の照合の対象に入らないので、登録そのものを受け付けません。

- 見る所は、snapshot が変更を許す entry のうち、登録を持てる 3 つのすべてです。`index` (conflict の stage を含む)、`HEAD` の
  commit、`refs/heads/` の branch の先端を見ます。使っていない branch の登録でも止まります。
- 起動前の検査と、回収前の照合の両方で見ます。起動前は `preflight`、照合では `snapshot-mismatch` で止まります。
  submodule のある repository は、worker に委譲できません。
- 照合の git は、clone の `.git` を明示して呼びます。`HEAD` を commit に解決できないとき、一覧を読めないとき、一覧に知らない形の
  件があるときも止まります。解決できない branch の参照を git は一覧から飛ばすので、`refs/heads/` の下の file と突き合わせ、一覧に
  無い file があれば止まります。repository を選ぶ環境変数が立っているときも止まります。
- 登録の無い入れ子の directory と、`.gitmodules` があるだけの clone は止めません。git が中へ入らないためです。
- 公開する範囲の途中の commit だけにある登録は見ません。その履歴を読む git は main の側で走るためです。

照合の後に登録が足されても登録先で git が起動しないように、clone で走らせる git にも指定を付けます。
status と diff には `--ignore-submodules=dirty`、patch にする diff には `--submodule=short` も付けます。
branch の切り替えには `--quiet --no-recurse-submodules`、fetch には `--no-recurse-submodules` を付けます。
未 commit の登録の変更と、登録先の HEAD の違いは残りとして数えます。登録先の中だけの変更は数えません。

### この確認の限界

この確認は現在の packet と herdr の観測に基づきます。同時に複数の caller を起動する lock ではありません。
起動記録のない外部 terminal の worker や、snapshot の照合中の差し替えまでは証明しません。

## 検証

`scripts/tests/codex-worker-run-test.sh` は一時の main と origin を使います。
packet と preflight は実装を配備と同じ名前で配置し、herdr と codex は偽物に置き換えます。
run script の実行、特殊文字を含む path、snapshot、起動記録、停止後の非実行を検証します。
本物の herdr、codex、GitHub には接続しません。

`scripts/tests/worker-request-order-test.sh` は、「依頼の照合」の性質を、操作の順序を並べて見ます (#719)。
packet と起動の script を1つの process に読み込み、外部の command (git、herdr、preflight、gate、gh、Issue の読み取り) だけを差し替えます。
起動、依頼の変更、回収、再実行、破棄、`publish`、`pull` などの操作を、届く状態が尽きるまで1つずつ当てます。
`pull` は、`publish` が投稿した写しを読みます (別の場所の写しは並べません)。
並べる操作は、packet と run directory を書く手順 (`worker-update`、`collect`、`check`、`publish`、`pull`、人の編集、session の区切りの記録) から引きます。
self-test の上限は、起動2回、依頼の変更1回です (状態の数と操作の数を固定しています)。
この範囲を変えるときや、起動と回収の契約を変えるときは、手元で上限を広げて走らせます。

```text
t=$(mktemp -d)
ruby scripts/tests/lib/worker-request-order-test.rb "$PWD" "$t" --report --bounds=2,2
```

- `--bounds=<起動>,<人の変更>` は上限です。人の変更は、依頼の変更 (round、上書き、誤字の直し)、session の区切りの
  記録 (結果への追記と次の入口の上書き)、`publish` の回数です。2,2 は約7分、3,1 は約4分かかります (2026-11-26、開発機)。
- self-test の上限では、人の変更を2つ重ねる順序 (誤字を直してから round を足す、など) は並びません。
- 同じ状態かを見るとき、後の判断に効かないと見なす値 (結果と次の入口の文面、回収し終えた run の成果物) を外します。
  `--full` は外さずに見ます。2,1 と 2,2 の範囲で、直す前の違反の種類と、直した後に違反が無いことが、外した形と同じでした
  (2,2 の外さない形は、直した後で 125,361 状態、約 18 分。2026-11-26、開発機)。
- 操作は subcommand の単位です。1つの subcommand の途中に入る変更は、`round` だけを見ます。入れる所は、`collect` が待つ間、
  `check` が公開先を確かめる間、`publish` が gate に通す間、`pull` が Issue を読む間の 4 つです。
- 印に加えて文面も見ます。結果の節は追記だけ、依頼の節は round なら追記だけで、書かないはずの節は byte で同じです。
  依頼が変わったときの回収は、次の入口を byte で保ちます。
- 違反が出た先はたどりません。

## 起動の記録 (`launch.json`)

brief と run script を生成する段で、起動記録を書く前に `launch.json` を保存します。
herdr から ID が返ったら、一時 file と rename で更新します。
`collect` と `retry-empty` はこの JSON を読みます。run script は解析しません。

```json
{"schema":1,"issue":7,"branch":"feat/7-example","clone_root":"<clone>","nonce":"0123456789abcdef","tab_id":null,"pane_id":null,"pane_label":null,"round":null,"previous_run":null,"start_head":"<起動時の HEAD OID>","created_at":"2026-11-18T00:00:00Z"}
```

`schema` は整数の 1 です。`round` は指定した整数か null です。
`previous_run` は前の run directory か null です。
`start_head` は branch 解決後の clone の HEAD です。retry-empty でも今回の起動前に読み直します。
`clone_root` と run directory の値には、実際には絶対 path を保存します。
`tab_id`、`pane_id`、`pane_label` は未確定の間だけ null です。
再実行では、`retry_of` に1回目の run directory を追加します。
古い run に JSON が無ければ、回収は `no-launch-record` で止まります。

## 依頼の照合 (`request.sha256`)

回収した結果は、起動したときの依頼の分だけを満たします (#719)。
`launch` は、brief に書いた依頼の節の SHA-256 (64桁の小文字の hex と改行) を、run directory の `request.sha256` に残します。
`retry-empty` は前の run の brief を使うので、`request.sha256` も前の run のものを写します。前に無ければ作りません。
`collect` と `check` は、この値を今の packet の依頼の節と比べます。packet のほかの変更は比べません。

| `request` | 意味 | `collect` の次の入口 | `check` |
| --- | --- | --- | --- |
| `same` | 依頼が起動のときと同じ | 結果の次の手に置き換える | 先へ進む |
| `changed` | 起動の後に依頼が変わった (`round` の追記、手の上書き、誤字の直し) | 保つ | `request-changed` で止まる |
| `unrecorded` | 記録が無いか、形が違う (古い版で起動した run など) | 保つ | `request-unrecorded` で止まる |

- 質問、limit、異常終了などの停止の記録も同じです。結果は、どの場合も結果の節に足します。
- `same` でなければ、entry の先頭に注記を付けます。
  最終 message を写せない停止では、次の入口に書くはずの案内を entry に書きます。
- 足した依頼を満たすには、その依頼で `launch` して回収します。依頼を起動のときの文面に戻しても `same` になります。
- `collect` は始めに読んだ packet の digest で書きます。待つ間に packet が変わると `packet-update` で止まるので、
  packet を読み直して、もう一度 `collect` を呼びます。
- `check` は、`READY` を返す直前に packet の記録と依頼を読み直します (`packet-again` の段)。検査の途中で依頼が
  変わったら `request-changed`、回収した run が変わったら `check-record` で止まります。
- 見ないものが1つあります。`check` が最後に読み直した後 (`READY` を返す前の一瞬を含む)、push や PR の作成の前に
  依頼が変わることです。`READY` は、最後に読み直した時点の判定です。この窓は残ります (閉じていない)。
  - 照合と push を同じ排他で行う command にはしません (人の判断、2026-11-27。#782)。network の push の間ずっと
    一時 file の印を持つことになり、途中で落ちると印が残って、人が片付けるまで packet を誰も書けなくなるためです。
    push の間に依頼を足せるのは別の session か人だけで、人の直接の編集はどの形でも止められません。
  - 代わりに手順で窓を短くします。`READY` を受けたら、間に別の作業を挟まずに push します。`READY` の後に人の確認を
    待った、別の作業をした、など間が空いたときは、push の前と PR の作成の前に `check` をかけ直し、`READY` でなければ
    先へ進みません。push の後のかけ直しで `READY` の `head_oid` が push した OID と違えば、PR の前に新しい OID を push します
    (委譲の skill の §7 と `LAUNCH.md` §9)。

## collect の入力と出力

```text
personal-codex-worker-run collect --repo <main worktree の root> --issue <N> [--wait-minutes <M>]
```

対象は packet の `run` だけです。`--run-dir` は受け付けません。
待つ上限は1〜120分の整数で、既定は120分です。
完了記録があれば待たずに照合します。無ければ `wait-output` を最大300秒ずつ呼びます。
残り時間が300秒未満なら、その時間に timeout を縮めます。
wait-output が早く戻った場合は、呼び出しから15秒になるまで待ちます。
待機は上限までの残り時間で短縮します。herdr の即時失敗でも短周期の再試行を避けます。
改行で終わらない done.txt は書き込み中として待ちます。
process の消滅を確認した場合も、1秒待って完了記録を読み直してから停止を判定します。
端末の一致は起床の合図で、終了の判定には `done.txt` を使います。
process-info が失敗した場合や読めない場合は、worker の消滅と判断せずに待ちます。

完了時は exit 0 で、次の形を返します。

```json
{"status":"DONE","issue":7,"run_dir":"<run dir>","head_oid":"<HEAD OID>","commits_this_run":1,"redacted":false,"leftover":{"foreground":{"checked":true,"processes":[]},"clone_arguments":{"checked":true,"processes":[]}},"request":"same","clone":{"head_on_branch":true,"staged":0,"unstaged":0,"untracked":0},"packet":{"written":true,"state":"open","record":"last_run"}}
```

`head_oid` は snapshot 照合後の clone の HEAD です。公開する branch の先端とは限りません。
`clone` は、照合の後に読んだ clone の状態です (#718)。`head_on_branch` は HEAD が packet の branch を指すか、
`staged`・`unstaged`・`untracked` は未 commit の変更の数です。数えるのは status の record 1 つごとで、rename の元の名前、
gitignore された file、空の directory は数えません。読むときは `--no-optional-locks` を付け、index を書きません。
collect はこの値では止まりません。`head_on_branch` が false か、数が 0 でない結果は受け入れません。
公開前の `check` が `clone-head` か `clone-dirty` で止めます。
照合した `HEAD` の OID は、run directory の `collected-head` (40 か 64 桁の小文字の hex と改行) に残します。
`check` は、公開する先端がこれと同じときだけ通します。collect の後に clone の branch を動かすと、`check` は止まります。
記録するのは collect の時点の HEAD です。worker の終了から collect までの間に人が clone を変えると、その変更を
worker の結果として記録します (印を使わない人の直接の編集で、#782 で書き手として残すと決めた窓)。
`commits_this_run` は、clone 内の `start_head..HEAD` の commit 数です。
start_head が無い場合や clone 内に該当 commit が無い場合は null とし、転記を続けます。
collect は clone にも main にも fetch しません。
`request` は、起動のときの依頼と今の依頼を比べた値です (「依頼の照合」)。`same` のときだけ、次の入口を置き換えています。
`leftover` は pane の shell 以外の process と、clone の path を引数に持つ process の観測です。
確認できない項目は `checked: false` だけを返します。観測結果は転記を妨げません。
残った process は pid と名前を返します。名前を確認できなければ name は null です。

待つ上限では exit 3、`status: RUNNING`、`reason_code: wait-limit` を返します。
`run_dir`、`pane_id`、`elapsed_minutes` と `packet.written: false` を含みます。
`RUNNING` に `blocked_at` は含めません。
process は止めず、packet を保持します。pane と tab は、成功と失敗のどちらでも閉じません。

`launch.json` の `pane_id` が null の run は、人手で run script を実行する経路です。
pane の rename または run が失敗した場合も、launch.json の pane_id を null に戻します。
作成済みの pane と tab は閉じず、pane-id と tab-id の file に記録を残します。
完了記録が無ければ即座に exit 3、`RUNNING`、`manual-completion-pending` を返します。
この場合も `blocked_at` は無く、packet は保持します。
完了記録があれば、pane.log と foreground の観測を省いて照合と転記へ進みます。
`leftover.foreground` は `{"checked":false}` です。

RUNNING の保持する記録と次の手も、RECOVERY.md の表に従います。

完了の転記は次の順です。

1. pane があれば生出力を `pane.log` に保存し、空でないことを確かめる。
2. 残った process を観測し、snapshot を照合する。
3. 最終 message の6つの見出しと順序、packet の予約構文が無いことを検査する。
4. public-safety gate に通し、必要なら home-path だけを置き換えて再検査する。
5. 次の入口を含む worker-update 用 JSON の byte 数を確かめる。64 KiB を超えたら短い固定 entry を stop で書く。
6. 停止理由の節が「なし」なら result として転記し、run から last_run への移動を読み直す。

見出しは `到達点`、`判断`、`未完`、`停止理由 または 質問`、`commits`、`次の 1 アクション` です。
この順に1回ずつ必要です。brief は `### ` を付けるよう求めますが、回収は `### <語>` の行と `<語>` だけの行の両方を
見出しとして受けます (#806)。照らす前に、行の前後の半角の空白と tab を外します。全角の空白は外しません。
本文に見出しの語だけの行があると見出しが増えるので、順と回数の検査で止まります。字下げした行と code block の中の行も
見出しの候補です。本物の見出しが欠け、ちょうどその位置に同じ語だけの行があるときだけ、その行を見出しとして受けます。
転記は逐語なので、語だけの見出しの行は packet にもそのまま残ります。home-path の置き換えの後にも同じ検査をかけ直し、
置き換えで本文の行が見出しの語だけになれば止まります。
停止理由の「なし」の前後では、空白と句点を除いて比較します。
brief は、この節を orchestrator の判断待ちで作業を止める理由に限ります。
実行できなかった test や読めなかった process 一覧は「未完」に書きます。
止まらずに終えた場合は、停止理由に「なし」とだけ書きます。
置き換えは clone 内の path を repo 相対、clone 自体を `<clone>`、run dir を `<run dir>` にします。
それ以外の home は `<home>` にします。path の区切りで一致した文字列だけを置き換えます。
home-path 以外の finding は置き換えず停止します。
原文を残して `result.redacted.md` を作り、転記 entry の先頭に注記を足します。
gate の stderr は `gate.err` に控えます。本文や診断の内容は stdout と stderr に出しません。

## collect の停止と packet

停止時は exit 1、`status: BLOCKED` です。理由は固定文です。

state と記録、回復の順は [RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) の表に従います。
終了後の照合失敗も、その snapshot 不一致の手順で回復します。

停止の退避は `wip-status.txt`、`wip-staged.patch`、`wip-unstaged.patch`、`wip-untracked.tar` に分けます。
各 command の成功を確認し、失敗した段で止めます。
停止を記録した run (`blocked` で `run` が残る packet) への `collect` は、`already-stopped` で断ります (#1034)。
run directory を読み書きする前に止まるので、最初の退避は、後で clone を片付けても残ります。
退避の後、停止を記録する前に失敗した run は `open` のままなので、原因を直して回収し直せます。
そのとき、残っている退避は消さずに `wip-previous-<番号>/` へ移し、今の clone の変更を新しく退避します。
番号は 1 から順に試し、使用中の番号は飛ばします。途中の番号を消していなければ、番号の小さい方が古い退避です。
退避の file は毎回新しく作り、既にある file には書きません。`collect` だけが強制終了されて `tar` が残っても、後の退避は変わりません。
packet の entry には新しい退避の file 名だけを書きます。
前の退避があるかを確かめられないときと、移せないときは、`io` (`backup_step` は `previous`) で止まり、新しい退避を始めません。
移す途中で止まると、空の `wip-previous-<番号>/` が残るか、1 回分の退避が 2 つに分かれます。移せた file はその directory に、残りは
run directory にあり、残りは次の回収で次の番号へ移ります。`previous` で止まった run の退避を復元するときは、続く番号の directory も見ます。
snapshot の stderr は `snapshot-verify.txt` に保存します。
最終 message が書式と gate を通れば worker/codex の entry を使います。
通らなければ orchestrator/claude の固定文で、区分、exit、退避 file 名だけを記録します。
`nonce-mismatch` では `result.md` を読まず、書式と gate も検査しません。
orchestrator/claude の固定 entry に区分、理由、未転記、退避 file 名を記録します。
次の入口も固定文にします。
exit が 0 以外の `executor-exit` と `limit` で本文を転記するときは、entry の先頭に exit 値と完了未確認の注記を付けます。
次の入口は `request` が `same` のときだけ worker の文を写します。
`result-too-large` は本文を転記せず、orchestrator/claude の短い固定 entry で停止します。
判定には `result` と質問の `stop` に渡す JSON 全体を使います。次の入口も含みます。
stop は run と tab を残します。次の入口は、`request` が `same` のときだけ置き換えます。
異常終了、`limit`、`done-invalid` で本文を写す `stop` も、注記と次の入口を含めた JSON 全体を同じ上限で判定します (#1001)。
超えたら本文を写さず、orchestrator/claude の固定 entry に区分、理由、exit、未転記、退避 file 名を記録します。次の入口も固定文にします。
返す `reason_code` は元の停止理由のままで、`result-too-large` にも `packet-update` にもなりません。

## retry-empty の入力と出力

```text
personal-codex-worker-run retry-empty --repo <main worktree の root> --issue <N>
```

packet の run が1回目で、nonce が一致し、exit 0 で結果が欠落または0 byte の場合だけ起動します。
対象外なら `launch-record` の `not-retryable` で止まり、packet を書きません。
新しい run directory と nonce を作り、元の snapshot で clone を照合してから preflight をやり直します。
brief と `request.sha256` は byte のまま写します。元の run directory は保持します。

`run-start` の `expected_run` に元の run を渡し、起動記録を新しい run に差し替えます。
tab の存在と元の `tab-id` との一致、pane の名前は、起動記録の書き換え前に確認します。
確認できなければ `launch-path` で止まり、元の run を保持します。
起動の段でも所有を再確認し、同じ tab に pane を足します。
成功時は launch と同じ `STARTED` の JSON で exit 0 です。
起動の共通段で止まった場合も、launch と同じ区分と packet.written を返します。

人手実行かどうかは、`launch.json` の `pane_id` が null であることで見分けます。
その1回目が空の結果で終わった場合、retry-empty は packet を変えずに止まります。
workspace の ID が無ければ `workspace`、herdr の応答を読めなければ `herdr-response` です。
動いている worker がいれば `worker-running`、それ以外は `tab-ownership` で止まります。
この workspace の検査と tab の検査の `blocked_at` は `launch-path` です。
先に別の Issue の未回収 run が見つかれば、起動と同じ `records` の区分で止まります。
この場合は LAUNCH.md §10 の人手の手順を続けます。
通常の起動を手で組む代替経路には使いません。

### 人手実行だけの空の結果の回復

pane が無い手渡しの1回目が、nonce 一致・exit 0・結果なしで終わった場合に限ります。
新しい run directory と nonce の run script を用意し、人に1回だけ渡します。
元の script の再実行では代えません。この手順用の subcommand はありません。

1. 元の起動記録と完了記録を確かめます。worker がまだ動いていれば再実行しません。
2. worker の書込先の外に新しい run directory を作ります。
   元の `preflight.json` で snapshot を照合してから preflight をやり直します。
   照合の失敗では clone に git を実行せず、元の記録を残して人に返します。
3. 元の `brief.md` と `request.sha256` (在れば) を byte のまま写します。新しい preflight の `launch_argv` から run script を作ります。
   `<run dir>/result.md` だけを置き換え、flag を足し引きしません。
   path、nonce、argv は要素ごとに shell literal 化します。
   clone に cd し、stdout / stderr を codex.log に tee します。
   codex の exit は zsh の `pipestatus[1]` から取り、新しい nonce とともに done.txt に書きます。
4. `worker-update` の `run-start` で、元の run を `expected_run` に指定します。
   新しい run を記録して読み直した後だけ、人に run script を渡します。
5. この手作りの run には `launch.json` がありません。`collect` は `no-launch-record` で止まります。
   caller が nonce、exit、結果の6見出し、snapshot、public-safety gate を確認します。
   clone の状態も、collect の `clone` と同じ読み方で確かめ、結果に書きます。公開前の `check` は同じ規則で止めます。
   照合した clone の `HEAD` の OID を、新しい run directory の `collected-head` に書きます (collect と同じ形)。
   書かないと、`check` は `check-record` で止まります。
   本文の置換と転記は上の collect と同じ契約に従い、`worker-update` の `result` を使います。
   依頼が、写した `request.sha256` と同じと確かめられなければ、`next` を省いて次の入口を保ちます。
   比べる値は、packet の `## 依頼` の次の行から、次の `## ` の行の前までの byte 列の SHA-256 です。
   pane が無いため pane.log の保存は省きます。
6. 2回目も空なら `executor-result` で停止します。終了失敗や limit も再実行しません。
   snapshot の照合後、staged と unstaged を別の binary patch、untracked を tar に退避します。
   patch には `--no-textconv --no-ext-diff --no-color --ignore-submodules=dirty --submodule=short` を指定します。
   色の escape が混じると `git apply` で復元できないため、`--no-color` で色を無効にします。
   tar の名前は NUL 区切りの list で渡します。
   退避が通ったら `worker-update` の `stop` を使います。`next` を省くかは、5と同じです。失敗なら記録を保持して人に返します。

原文、前の run directory、clone を残します。caller が代わりに commit しません。

結合検査は `scripts/tests/codex-worker-collect-test.sh` です。
launch の検査と fixture を共有し、herdr と codex は偽物を使います。
packet、snapshot の照合、public-safety gate の検出処理は実物で検査します。
一時 HOME の検査では、gate に渡す HOME の判定だけを fixture 用に差し替えます。

## check の入力と出力

```text
personal-codex-worker-run check --repo <main worktree の root> --issue <N> --title <題名> --body-file <file> [--accept-warnings <digest>]
```

対象は完了の転記後の `last_run` です。packet の state は `open` または `review` を受け付けます。
今の依頼が、その run の起動のときと同じと確かめられなければ止まります (「依頼の照合」)。
未回収の `run` がある、`last_run` が無い、state が対象外の場合は `launch-record` で止まります。
題名は空でない1行、本文は UTF-8 の空でない regular file にします。
本文の file は main、clone、`last_run` (run dir) の外に置きます。symlink は受け付けません。
check が `last_run` に書く file (`snapshot-verify.txt`、`gate-publish.err`、`gate-publish.stdin`) の hardlink も受け付けません (#1009)。
`GH_REPO` は空にします。herdr と codex は呼びません。

成功時は exit 0、stdout は次の JSON 1行です。

```json
{"status":"READY","issue":7,"branch":"feat/7-example","base_oid":"<base OID>","head_oid":"<head OID>","commits":2,"slug":"owner/repo","style_findings":0,"docs_style_findings":0,"marker":"ok","run_dir":"<last_run>"}
```

`head_oid` は main に取り込んだ branch の tip です。以後の検査もこの OID に固定します。
`base_oid` は fetch 済みの `origin/main` と head の merge-base です。
`commits` はその範囲の commit 数で、0件は成功しません。
`style_findings` は題名と本文の文体の指摘数です。指摘だけでは止めません。文体の検査の参考 (note) は数えません (#925)。
`docs_style_findings` は、docs と skill の本文 (Markdown) で、変更で増えた文体の指摘数です。clone で
`personal-ja-style-check --base <base_oid> --json` をかけて数えます (#925)。参考は数えず、指摘だけでは止めません。
検査が exit 0 以外のときと、出力の `base` が `base_oid` と違うか形が合わないときは、`style` で止まります。
`marker` は個人 project の目印が通れば `ok`、対象外または判定不能なら `skipped` です。
`--accept-warnings <digest>` を付け、gate の警告を受け入れて成功した場合は `"accepted_warnings":true` も返します。
警告が無い場合は、この項目を返しません。

## check の段と停止

次の順で実行します。前の段で止まったら、後ろの段を呼びません。
失敗は exit 1、入力の誤りは exit 2 です。どちらも `BLOCKED` の JSON 1行を返します。
`reason` は固定文です。題名、本文、差分、外部 command の診断を出力に載せません。

| phase | blocked_at | reason_code と検査 |
| --- | --- | --- |
| input | authorization | `input`: 引数、main root、本文の形式と置き場 |
| environment | preflight | `gh-repo`: GH_REPO が空でない |
| packet | launch-record | `packet-check` / `packet-list` / `check-record`: packet と回収済み run (`collected-head` の記録を含む)。`request-changed` / `request-unrecorded`: 起動のときの依頼との一致 |
| body-place | authorization | `input`: 本文の file が `last_run` の中に無く、check が `last_run` に書く file の hardlink でもないか (#1009。最初の書き込みより前) |
| snapshot | fetch | `snapshot-mismatch`: last_run の preflight.json との照合と、登録された submodule が無いこと (#1088) |
| clone-state | fetch | `clone-head` / `clone-dirty` / `clone-command`: clone の HEAD が branch を指すか、未 commit の変更が無いか (両方に当たれば `clone-head`)。HEAD が `collected-head` と同じか |
| fetch | fetch | `fetch`: clone から main への取り込み。non-fast-forward も拒否 |
| trailer | trailer | `trailer`: origin/main の fetch、base と head、全 commit の trailer |
| fetched-head | fetch | `clone-head`: 取り込んだ branch の先端が、clone の状態を読んだときの HEAD と同じか (読んだ後に branch が動いたら止まる) |
| merge-commits | public-safety | `merge-commit` / `publish-material`: merge commit の有無 |
| style | public-safety | `style`: 文体検査の実行または応答の失敗 |
| docs-style | public-safety | `style`: clone での docs と skill の本文の文体検査 (`--base`) の実行、応答の失敗、`base` の食い違い (#925) |
| publish-gate | public-safety | `publish-material` / `publish-gate` / `gate-warning`: 公開する材料と gate |
| destination | public-safety | `destination`: slug と origin の push URL すべて |
| marker | public-safety | `marker`: 個人 project の PR の目印 |
| packet-again | launch-record | `packet-check` / `packet-list` / `check-record` / `request-changed` / `request-unrecorded`: 返す直前に packet の段を繰り返し、回収した run と branch が始めと同じか |
| clone-again | fetch | `snapshot-mismatch` / `clone-head` / `clone-dirty` / `clone-command`: 返す直前に、snapshot の照合と clone-state の段を繰り返す (検査の途中に残った process や人が clone を変えたら止まる) |

予期しない file 操作などの失敗は、その段で `io` を返します。
snapshot の stderr は `last_run` の `snapshot-verify.txt` に保存します。
`.git` の中の照合が通るまでは clone を git に渡しません。clone の `.git` に書き込む操作もありません。
clone の状態は `--no-optional-locks` を付けて読み、index を書きません (#718)。
取り込みは `git fetch --no-tags -- <clone> refs/heads/<branch>:refs/heads/<branch>` です。
refspec に `+` を付けず、main の checkout も変えません。

全 commit に `Codex` 始まりの trailer が1つ以上必要です。
`Claude` または `OpenCode` 始まりが混在していれば止まります。
NUL 区切りの git 出力は Ruby の string で読みます。
merge commit は、その差分の検査を省かないため、公開前に止めます。

文体検査には `personal-ja-style-check --stdin --json --title-line` を使います (1 行目の題名を題名として見る。#947)。
docs と skill の本文の文体検査は、clone の root で `personal-ja-style-check --base <base_oid> --json` を使います (#925)。
public-safety gate には、各 commit が追加・copy・rename した path を NUL 区切りで先に渡します。
各 commit を見るので、後の commit で消した path も対象です。名前の検査は `--paths` で行います。
続けて、累積差分、各 commit の差分、全 message、各 commit の author と committer、branch 名、題名と本文を `--stdin` に渡します。
author と committer は、mailmap を通さない元の名前とメールです (#1009)。
message と author・committer は、`i18n.logOutputEncoding` の設定によらず UTF-8 で読みます (gate は UTF-8 として検査するため)。
取得した記録が公開範囲の commit と 1 対 1 で対応しないときは、`publish-material` で止まります。
gate の `--stdin` は、allow pragma (`public-safety: allow`) のある行も検査します。
累積差分と各 commit の差分には `--text --no-textconv --no-ext-diff --no-color` を指定します。
色の escape は英字の `m` で終わり、gate が直後の token を英数字の続きとみなすためです。
`--no-color` で行頭の token の見落としを防ぎ、色の設定が変わっても gate に渡す byte 列と digest を保ちます。
材料の git が1つでも失敗すれば、部分的な内容だけで gate を通しません。
git と gate の stderr は `gate-publish.err` に保存します。`--stdin` に渡した byte 列は `gate-publish.stdin` に保存します。
既定では、gate の exit 0 に加え、`public-safety-gate: warning:` の行が無いことも必要です。
exit が 0 でなければ、warning や `--accept-warnings` の有無によらず `publish-gate` で止まります。
exit 0 で warning がある場合は、`--accept-warnings` の digest が `gate-publish.stdin` の SHA-256 と同じでなければ
`gate-warning` で止まります (#1009)。
止まったときは、`gate-publish.err` の末尾に、その回の digest の行を足します。渡した digest が違ったときは、そのことの行も足します。
warning が無いときは、digest を渡していても照合しません (受け入れる警告が無いため、確かめた後に警告の消える書き換えをしても止めません)。

`gate-warning` で止まったら、指揮役は `gate-publish.err` と `gate-publish.stdin` を人に見せます (`stdin:<行>` は `gate-publish.stdin` の行)。
人が意図した内容だと確かめたときだけ、その回の digest を `--accept-warnings` に渡して `check` をやり直します。
指揮役は人の確認なしに、この option を付けません。新しい digest が出たら、人に見せ直す前に置き換えて再実行しません。
承認が結び付くのは `--stdin` に渡した材料だけで、head の OID、公開先、`--paths` の入力は、それぞれの検査が見ます。
`READY` の後、PR を作るまでの間に題名と本文を書き換えても、この照合では見つけません (`personal-post-check` と `check` をやり直します)。
一度目の `check` が main に branch を取り込んでいても、同じ tip なら再度の取り込みは通ります。
warning を受け入れても、公開先と個人 project の目印の検査は行います。
`READY` を得た後、返された `head_oid` で下記の push の手順へ進みます。
警告の確認を script が代行するものではありません。

題名と本文、または commit に修正が必要なときの順は、[RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) の「check の回復」にあります。

公開先は main で `gh repo view --json nameWithOwner` を読み、slug の形を確認します。
origin の push URL はすべて `LAUNCH.md` §9 の6形式のいずれかとの完全一致が必要です。
その後、`gh api user` と `gh api repos/<slug>` を GET で読みます。
owner.type が `User` で、owner.login が認証 user の login と一致した場合だけ目印を検査します。
目印には `personal-work-marker-check --kind pr --stdin` を使います。
owner を判定できない場合は `marker: skipped` とします。
公開先の判定が必要なので、この目印の検査は公開先の照合後に行います。

`check` は成功時も停止時も packet を変更しません。
`check` が BLOCKED を返しても `worker-update` の `stop` を記録しません。
packet は open のまま置き、既に review ならその状態を保ちます。
`check` は open か review だけを受け付け、blocked にすると再検査できず、原因を直さない限り同じ段で止まるためです。
停止区分、理由、人の次の手を返却の Next step に書き、直した後に `check` をやり直します。
gate-warning では、人が `gate-publish.err` と `gate-publish.stdin` を確かめて公開を認めたときだけ、その回の digest を
`--accept-warnings` に渡します。
worker に直させる場合は、`worker-update round` で修正 round の項を依頼に足してから `launch` で起動します。

## 公開前後の指揮役の手順

1. 受け入れを判断し、題名と本文を書いて `personal-post-check` に通します。
   exit 1 なら `check` も push もせず、本文と出力を人に見せます。人が公開を認めたときだけ進みます。
   exit 2 は検査不能として止め、原因を直してかけ直します。
   exit 3 は指摘を読んで直すか、理由を持って `--style-reviewed` を付けてかけ直します。
2. exit 0、または exit 1 の後に人が公開を認めた場合だけ、題名と本文を渡して `check` を呼びます。
   `READY` の結果を読み、文体の指摘を直すか、そのままにする理由を持ちます。
   題名や本文を直したら post-check から、commit を直したら `check` からやり直します。
3. 別の呼び出しで、main から `git push origin <head_oid>:refs/heads/<branch>` を実行します。
   `head_oid` は `check` が返した full OID を使います。push が失敗したら PR を作りません。
   `READY` の後に間が空いたときの扱い (push の前と PR の作成の前に `check` をかけ直す) の正本は、「依頼の照合」の項です (#782)。
4. `gh pr create --repo <slug> --base main --head <branch> --title <題名> --body-file <file>` で PR を作ります。
   修正 round では既存 PR を使います。PR を作る前に止まった後の修正 round では、PR がまだ無いので、`READY` の後に push してから PR を作ります (#782)。
   値は argv か shell literal で渡します。
5. packet を読み直して digest を得ます。
   `personal-packet worker-update <N> --stdin` の `review` で PR 番号を記録し、state を `review` にします。
   すでに `review` で PR 番号も一致する場合は、そのまま保持します。

これらの push、PR 作成、packet の更新は `check` の処理に含めません。
通常の手順の配線は `scripts/tests/codex-worker-wiring-test.sh` でも検査します。

結合検査は `scripts/tests/codex-worker-check-test.sh` です。
launch と collect の fixture を共有し、一時 directory を cwd にして実行します。
packet、snapshot、文体、目印、public-safety の検出は実物を使います。
gh は許可した3つの読み取りだけを受け付ける偽物です。
