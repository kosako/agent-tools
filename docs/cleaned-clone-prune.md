# 退避した worker の clone の片付け (personal-cleaned-clone-prune)

`personal-codex-worker` の後始末が退避した worker の clone のうち、退避から決めた日数 (既定 14 日) を過ぎたものを消す script
です (#939)。実体は `shared/scripts/personal-cleaned-clone-prune.rb` で、配備先は
`<tool home>/agent-tools/scripts/personal-cleaned-clone-prune`。

後始末は、PR が merge された worker の clone を、同じ置き場の下の退避先 (`<main worktree>-clones/.cleaned/<issue>-<UTC の時刻>`) へ
rename で移すだけです。消す時期の決まりが無く、退避先が溜まり続けていたので、2026-12-09 に user が「退避してから 14 日を過ぎた
clone は消す」と決めました。この script はその決まりを機械で当てます。

```text
usage: personal-cleaned-clone-prune [--days N] [--apply] <clones dir>
```

既定は dry-run で、消す候補と残す entry を理由つきで 1 行ずつ出し、何も消しません。消すのは `--apply` を付けたときだけです。

## 引数

次のどれかに当たると、引数の誤り (exit 2) として何も見ずに止まります。置き場を自分で探し回らず、渡された path を補正もしません。

| 引数 | 受ける形 |
| --- | --- |
| `<clones dir>` | 絶対 path で、末尾に `/` が無く、空・`.`・`..` の要素を持たない。最後の要素は `<名前>-clones` の形 (`-clones` の前に 1 文字以上)。lstat で symlink でない directory |
| main worktree | `<clones dir>` から `-clones` を除いた path も、lstat で symlink でない directory (在りかの確認だけで、中で git は実行しない) |
| `--days N` | 先頭が 0 でない 10 進の 1〜365 (`014`、`+14`、`1_4` は受けない)。既定は 14 |
| そのほか | option は 1 回ずつ。知らない option と、`<clones dir>` が 1 つでないときも誤り |

## 判定の順

見るのは `<clones dir>/.cleaned` の直下だけです。全部の entry を列挙して判定し終えてから、消し始めます。entry は名前の byte の
順に、次の順で判定します。

1. 名前が `\A[1-9][0-9]{0,8}-[0-9]{8}T[0-9]{6}Z\z` (ASCII) に合うか。`<issue>` は後始末が付ける正の整数で、9 桁まで。時刻は
   後始末が付ける `date -u +%Y%m%dT%H%M%SZ` の形。
2. 名前の時刻が暦として正しいか。年・月・日・時・分・秒から時刻を組み立て直し、同じ値に戻るかで見る (13 月、2 月 30 日、24 時、
   閏秒の 60 秒は正しくない)。
3. 名前の時刻が、今より 5 分を超えて未来でないか。今は、始めに 1 回だけ UTC で取る。
4. 名前の時刻から `N × 24 時間` を超えて経ったか。ちょうど `N × 24 時間` は残す。経った時間は名前の時刻だけで決め、mtime は
   見ない (中身を書き換えると延びたり縮んだりするため)。
5. entry を lstat し、symlink でない directory で、device が `.cleaned` と同じか。

ここまで通った entry だけを消す候補にします。

### 残す理由の一覧

| 出力の理由 | 当たる条件 |
| --- | --- |
| `名前の形が違う` | 1 に合わない (`0`、先頭が 0、10 桁以上の `<issue>`、末尾の改行、大文字の `t`・`z` などを含む) |
| `名前の時刻が暦として正しくない` | 2 に合わない |
| `名前の時刻が 5 分を超えて未来` | 3 に合わない (ちょうど 5 分先は未来として扱わず、4 の理由になる) |
| `<N> 日以内` | 4 に合わない |
| `lstat できない (<errno の class>)` | entry の lstat が失敗した |
| `symlink` | entry が symlink (指す先は見ない) |
| `directory でない` | entry が通常の file、FIFO など |
| `device が .cleaned と違う (mount point)` | entry の device が `.cleaned` と違う |

### 止まるとき

`<clones dir>` の device と inode は、引数の検査の lstat で控えます。置き場を別の場所への symlink に差し替えられると、差し替え先の
`.cleaned` と entry を控えてしまうので、`.cleaned` の検査の後と、`.cleaned` の列挙の後に、`<clones dir>` を lstat し直して照合します。

`.cleaned` が無ければ、消すものは無いとして exit 0 で終わります。次のときは何も消さずに止まります (exit 1)。

| 出力の理由 | 当たる条件 |
| --- | --- |
| `.cleaned を lstat できない (<errno の class>)` | `.cleaned` の lstat が、無い (`ENOENT`) 以外の理由で失敗した |
| `.cleaned が symlink` | `.cleaned` が symlink |
| `.cleaned が directory でない` | `.cleaned` が通常の file など |
| `<clones dir> を列挙できない (<errno の class>)` | `<clones dir>` の一覧を読めない |
| `<clones dir> の一覧に .cleaned という名前が無い` | 大文字小文字を区別しない file system で、`.CLEANED` のような名前に lstat が当たった |
| `<clones dir> が .cleaned の検査の間に差し替わった` | `.cleaned` の検査の後の lstat で、`<clones dir>` が控えた device と inode の、symlink でない directory でない |
| `.cleaned を列挙できない (<errno の class>)` | `.cleaned` の一覧を読めない (列挙の途中の失敗を含む) |
| `.cleaned が列挙の間に差し替わった` | 列挙の後の lstat で、`.cleaned` の device か inode が変わった |
| `<clones dir> が列挙の間に差し替わった` | 列挙の後の lstat で、`<clones dir>` が控えた device と inode の、symlink でない directory でない |

## 消し方 (`--apply`)

- `--apply` は dry-run の一覧を使わず、走った時点でもう一度判定します。dry-run の後に境目を越えた entry や、新しく退避された
  entry も、条件に合えば消えます。
- 消す直前に、`<clones dir>`・`.cleaned`・entry のどれもが、控えたときと同じ device と inode の、symlink でない directory である
  ことを、この順に見ます。違えば消さずに `failed` にします (`<clones dir> が判定の後に差し替わった`、
  `.cleaned が判定の後に差し替わった`、`判定の後に差し替わった` のどれか)。止まらずに残りの entry も同じ照合を通すので、
  置き場が差し替わったままなら、残りの候補もすべて `failed` になります。
- 消すのは `FileUtils.remove_entry_secure` です。entry の中の symlink は辿らずに link として消し、指す先は残ります。
- 1 つの entry を消している途中で失敗しても、戻しません。その entry は `消せない (<例外の class>)` の `failed` にして、残りの
  entry を続けます。消えずに残った部分は、次の実行で、名前と種類からもう一度判定します。errno の class は Ruby で違うことが
  あります (2.6 の FileUtils は、子を消せなかった後に親の rmdir を試すので、`ENOTEMPTY` になる)。

## 出力と exit

stdout に、1 entry 1 行で出します。

| 場面 | 行 |
| --- | --- |
| dry-run | `would-delete: <名前> (<経った日数> 日)` か `keep: <名前> (<理由>)` |
| `--apply` | `deleted: <名前> (<経った日数> 日)`、`keep: <名前> (<理由>)`、`failed: <名前> (<理由>)` のどれか |
| 最後の行 | `prune: dry-run (消す候補 N、残す M)` か `prune: applied (消した N、残した M、失敗 K)` |
| 止まったとき | entry の行を出さず、`prune: stopped (<理由>)` の 1 行だけ。exit 2 のときは stderr に usage を 1 行 |

- 名前が UTF-8 として読めないか、表示できない文字 (制御・書式・未割り当ての文字と、行と段落の区切り)・`"`・`\` を含むときは、
  `String#dump` の形 (`"…"` で囲み、escape する) で 1 行に出します。そのまま出す名前は `"` と `\` を含まないので、2 つの
  表記は取り違えません。
- 経った日数は、経った秒を 86,400 で割って切り捨てます。
- 理由に path は載せません。

| exit | 意味 |
| --- | --- |
| 0 | 終わった (消すものが無いとき、`.cleaned` が無いときを含む) |
| 1 | `<clones dir>` か `.cleaned` の検査で止まった、または `--apply` で消せない entry があった |
| 2 | 引数の誤り |

## 守る性質

1. 消すのは、`.cleaned` の直下にあり、名前が形に合い、symlink でない directory で、`.cleaned` と同じ device にあり、名前の時刻
   から `N × 24 時間` を超えて経った entry だけ。
2. `--apply` が無ければ、何も消さない。
3. `.cleaned` が symlink か directory でないとき、検査できないときは、何も消さない。
4. symlink を辿って、渡された置き場の `.cleaned` の外を消さない (entry そのもの、entry の中、判定の間と後の `<clones dir>`・
   `.cleaned`・entry の差し替えのどれでも。範囲は下の「保証の範囲」)。
5. clone の中で git を実行せず、`cd` もしない。
6. 止まらなかった run では、すべての entry が 1 行に出る。dry-run では `would-delete` か `keep`、`--apply` では `deleted`・
   `keep`・`failed` のどれか。

## 保証の範囲 (偽らない)

- device と inode の照合で、判定の間と後の明らかな差し替え (`<clones dir>`・`.cleaned`・entry を、symlink や別の directory に
  置き換える) を拒みます。`<clones dir>` は、`.cleaned` の検査の後、列挙の後、各 entry を消す直前に照合します。照合は path の
  全体を辿り直すので、`<clones dir>` より上の directory を差し替えて別の置き場に届くようにした場合も、照合で気づきます。
- Ruby の標準では `openat` や `unlinkat` のような `*at` の system call を使えないので、照合と削除の間に別の process が path を
  差し替える競合は、完全には防げません。置き場に同時に書き込む process が無いこと (worker は終わり、clone は退避済み) を
  前提にします。
- 見る device は entry そのものだけです。entry の中のより深い mount point は見ません。退避した clone の中に mount しない前提です。
- 通常の hard link は、外の名前が残るので中身は消えません (link の数は減ります)。
- 経った日数は時計に頼ります。時計が正しいことを前提にします。
- 手順の守りであって境界ではありません。script は agent と同じ OS user が書き換えられます。

## clone の中で git を実行しない境界

`personal-codex-worker` の後始末と同じく、clone の中で git も shell も実行せず、中に `cd` もしません (`Dir.chdir` もしない)。
worker が書き換えうる `.git` や設定 (hook、`.gitattributes` など) を読ませないためです。使うのは、directory の列挙、lstat、
unlink、rmdir だけで、file の中身は読みません。この境界を変える変更 (中で git を実行して未 push の commit を確かめる、など) は
入れません。退避先の clone を git で調べたいときは、人が中身を確かめてから行います。

例外は、`.cleaned` が誰でも書ける directory のときです。sticky bit つきなら、`FileUtils.remove_entry_secure` が消す前に、entry の
中の directory の owner と mode を自分に変え、entry を開いて判定のときと同じものかを確かめます。sticky bit が無ければ
`ArgumentError` で消さず、`消せない (ArgumentError)` の `failed` にします。どちらも file の中身は読みません。後始末は
`.cleaned` を `mkdir -p` で作るので、通常の umask では誰でも書ける directory になりません。

## `--apply` を走らせる者

この節は許可の規則で、user が 2026-12-20 に決めました (#1005)。

`--days` を付けない run (既定の 14 日) は、agent が毎回の確認なしで `--apply` を走らせてよいです。消す範囲 (退避から 14 日を
過ぎた退避先) は user が 2026-12-09 に決めていて、`--apply` は dry-run と同じ判定でしか消さないためです。渡す `<clones dir>` は、
作業している repo の置き場 (`<main worktree>-clones`) だけです。

手順では、先に同じ `<clones dir>` で dry-run を走らせて出力を読み、exit 0 のときだけ `--apply` を別の呼び出しで走らせます。
dry-run が exit 0 以外で終わったら `--apply` は走らせず、出力を user に伝えます。`--apply` は走った時点でもう一度判定するので、
dry-run の後に境目を越えた entry も消えます。`--apply` の後は、消した entry の数と `failed` の行と exit を報告に書きます。

`--days` を付ける run は、値に関わらず (14 でも)、毎回 dry-run の一覧を user に見せ、確認を取ってから `--apply` を走らせます。
日数を縮めると、14 日の決まりより早く消すことになるためです。値で分けず引数の有無で分けるのは、判定で迷わないためです。

走らせる時点は、`personal-codex-worker` の後始末が `CLEANED` で終わったところです (user が 2026-12-26 に決めた。#1057)。続けて
同じ repo の置き場だけを点検します。手順は同 skill の `LAUNCH.md` §11 にあり、配備先でも読めます。
`personal-session-handoff` や session の始めからは呼びません。委譲をやめた repo の置き場は、頼まれたときに点検します。

## Test

`scripts/tests/cleaned-clone-prune-test.sh`。一時 dir に置き場 (`<名前>-clones` と、main worktree の代わりの directory) を作り、
期待値の表の行ごとに case を置きます。時刻は script を library として読み込み、`CleanedClonePrune.now` を差し替えて
2026-12-10 12:00:00 UTC に固定します。判定の間と後の差し替え (E29) は、test の driver が `remove_candidate`・`check_cleaned`・
`Dir.children` を差し替えて差し込みます。権限で失敗を作る case (E22・E30・X02・X16・X17) は、root では skip します。

### 表の行と test の case の対応

E01〜E30 は、実装の前に別の AI が書いた期待値の表の行です (`docs/expectation-table.md` の手順)。表で「決まらない」とした行と、
決めたことで期待が変わった行は、決めたことのとおりに見ます。X の行は、表に無い決めごとを見る case です。

| ID | 見ること | test の case | 期待 |
| --- | --- | --- | --- |
| E01 | 既定は dry-run | `E01 dry-run` | `would-delete` の 1 行と summary。置き場の中は変わらない |
| E02 | `--apply` は対象だけを消す | `E02 apply`、`E02 apply among others` | 対象だけが `deleted`。若い entry と形の違う entry は残る |
| E03 | 末尾に改行のある名前 | `E03 newline name` | `名前の形が違う` で残し、dump の形で 1 行に出す (先頭の行だけが形に合う名前も同じ) |
| E04 | 2 月 30 日 | `E04 Feb 30` | `名前の時刻が暦として正しくない` で残す |
| E05 | 秒の 60 | `E05 leap second` | 表は「決まらない」。決めたことで、暦として正しくないとして残す |
| E06 | `<issue>` が 0 | `E06 issue 0` | 表は候補。決めたことで、`名前の形が違う` として残す |
| E07 | `<issue>` の先頭が 0 | `E07 leading zero` | 表は候補。決めたことで、`名前の形が違う` として残す |
| E08 | 長い `<issue>` | `E08 issue digits` | 表は候補。決めたことで、10 桁は残し、9 桁は消す |
| E09 | ちょうど 5 分先 | `E09/E10 future` | 未来としては扱わず、`14 日以内` で残す |
| E10 | 5 分 1 秒先 | `E09/E10 future` | `名前の時刻が 5 分を超えて未来` で残す |
| E11 | ちょうど 14 日 | `E11 exactly 14 days` | `14 日以内` で残す |
| E12 | 14 日に 1 秒足りない | `E12 one second short` | `14 日以内` で残す |
| E13 | 14 日を 1 秒超える | `E13 one second over` | `deleted` (14 日) |
| E14 | mtime は見ない | `E14 mtime` | mtime が今でも古い名前は候補、mtime が古くても若い名前は残す |
| E15 | symlink の entry | `E15 symlink entry` | `symlink` で残し、link も指す先も残る |
| E16 | 通常の file の entry | `E16 regular file` | `directory でない` で残す |
| E17 | FIFO の entry | `E17 fifo` | `directory でない` で残す |
| E18 | entry の中の symlink | `E18 inner symlink` | entry を消し、symlink の指す先は残る |
| E19 | `.cleaned` が無い | `E19 no .cleaned (dry-run)`、`E19 no .cleaned (apply)` | summary の 1 行だけで exit 0 |
| E20 | `.cleaned` が symlink | `E20 .cleaned symlink` | `prune: stopped (.cleaned が symlink)` で exit 1。指す先は残る |
| E21 | `.cleaned` が通常の file | `E21 .cleaned file` | `prune: stopped (.cleaned が directory でない)` で exit 1 |
| E22 | `.cleaned` を列挙できない | `E22 unreadable .cleaned` | `prune: stopped (.cleaned を列挙できない (…))` で exit 1。entry は残る |
| E23 | 相対 path | `E23 relative path` | exit 2。cwd の下の置き場を消さない |
| E24 | 無い path | `E24 missing path` | exit 2 |
| E25 | symlink の置き場 | `E25 symlink clones dir` | exit 2。指す先の置き場を消さない |
| E26 | `-clones` で終わらない path | `E26 .cleaned given`、`E26 main worktree given`、`E26 bare -clones` | exit 2 |
| E27 | `--days` の範囲 | `E27 --days '<値>'`、`E27 --days without a value` | `0`・`366`・`-1` などは exit 2 |
| E28 | 末尾の `/` | `E28 trailing slash`、`E28 dot element` ほか | 表は「決まらない」。決めたことで exit 2 (`.`・`..`・空の要素も) |
| E29 | 判定の間と後の差し替え | `E29 .cleaned to symlink`、`E29 .cleaned to another dir`、`E29 entry to another dir`、`E29 entry to symlink`、`E29 continue after a swap`、`E29 clones dir to another place before the .cleaned check`、`E29 clones dir moved during listing`、`E29 clones dir moved before deletion` | 表は「決まらない」。決めたことで、消す前の差し替えは `failed`、`.cleaned` の検査の後と列挙の後の置き場の差し替えは `prune: stopped`。外の directory も差し替え先の置き場も残る |
| E30 | 途中の失敗 | `E30 partial failure`、`E30 next run` | `failed` と `deleted`、summary は消した 1・失敗 1 で exit 1。次の実行で消える |
| X01 | device が違う (mount point) | `X01 other device` | `device が .cleaned と違う (mount point)` で残す (driver が lstat の device を変える) |
| X02 | entry を lstat できない | `X02 lstat fails` | `lstat できない (…)` で残す |
| X03 | 13 月と 24 時 | `X03 month 13 and hour 24` | `名前の時刻が暦として正しくない` で残す |
| X04 | 大文字小文字だけ違う `.CLEANED` | `X04 .CLEANED (case-insensitive)` か `(case-sensitive)` | 区別しない file system では exit 1、区別する file system では `.cleaned` が無いとして exit 0。どちらも消さない |
| X05 | `--days 1` の境目 | `X05 --days 1` | ちょうど 1 日は残し、1 秒過ぎは候補 |
| X06 | `--days 365` の境目 | `X06 --days 365` | ちょうど 365 日は残し、1 秒過ぎは候補 |
| X07 | main worktree が無い | `X07 no main worktree`、`X07 main worktree is a file` | exit 2 |
| X08 | 入口から実時刻で走らせる | `X08 entrypoint`、`X08 entrypoint apply` | 古い entry を dry-run で候補にし、`--apply` で消す |
| X09 | C locale と日本語の path・名前 | `X09 C locale` | encoding の例外を出さずに終わる |
| X10 | 表示できない文字・`"`・`\` を含む名前 | `X10 escaped names` | dump の形で 1 行に出す |
| X11 | UTF-8 として読めない名前 | `X11 invalid UTF-8 name` | dump の形で出す (名前を作れない file system では、表示の処理だけを library で見る) |
| X12 | option の誤り | `X12 unknown option` ほか | exit 2 |
| X13 | 列挙の間の `.cleaned` の差し替え | `X13 swap during listing` | `prune: stopped (.cleaned が列挙の間に差し替わった)` で exit 1。何も消さない |
| X14 | 名前の byte の順に出す | `X14 byte order` | 作った順と違っても、byte の順に 1 行ずつ出す |
| X15 | 今は始めに 1 回だけ取る | `X15 now is read once` | 呼ぶたびに進む now でも、どの entry も始めの now で判定する |
| X16 | `<clones dir>` を列挙できない | `X16 unreadable clones dir` | `prune: stopped (<clones dir> を列挙できない (…))` で exit 1 |
| X17 | `.cleaned` を lstat できない | `X17 .cleaned lstat fails` | `prune: stopped (.cleaned を lstat できない (…))` で exit 1。無いことと取り違えない |
| X18 | device と inode が同じでも種類が変わった entry | `X18 reused inode` | 差し替えた symlink の lstat が控えた device と inode を返しても (inode の番号の再利用の代わり)、`failed` にして消さない |
| X19 | 誰でも書ける `.cleaned` | `X19 world-writable .cleaned`、`X19 sticky .cleaned` | sticky bit が無ければ `消せない (ArgumentError)` の `failed`、あれば消す |
