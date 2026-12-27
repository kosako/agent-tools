# merge の前の検査 (personal-merge-preflight)

個人 project の PR を agent が merge してよいかを、運用 instruction の「個人 project の GitHub の操作と merge」(#563) の
条件で確かめる script です (#662)。実体は `shared/scripts/personal-merge-preflight.rb` で、配備先は
`<tool home>/agent-tools/scripts/personal-merge-preflight`。

判定だけをします。merge も、GitHub への書き込みもしません。GitHub の API (`gh api`、GET だけ) を読み、同じ directory の
`personal-review-routing-preflight` と `personal-work-marker-check` を起動します。

## 位置づけ

merge の条件は、今まで agent が毎回手で確かめていました。手で確かめると、確かめ忘れた条件や、古い review の結果を
今の head の結果と取り違えたことに気づけません。この script は条件を 1 つの決まった処理にし、満たさないときは merge に
進まないようにします。

- 規則の正本は運用 instruction の「個人 project の GitHub の操作と merge」です。この script はその実装で、規則を広げも
  狭めもしません。規則を変えるときは、instruction とこの script と test を同じ PR で直します (その PR は人が merge する)。
- squash の本文の検査 (`personal-ja-style-check` と public-safety の gate) は、この script の外です。本文は merge の
  command を組むときに作るので、merge の直前に通します。
- repo が別に決めた「人が merge する PR」に当たるかの判定も、この script の外です。agent-tools では、medium の asset を変える
  PR の一部が当たります ([register-catalog.md](register-catalog.md) の「承認の意味と根拠」)。

## 使い方

```text
usage: personal-merge-preflight <PR番号> --repo owner/repo
```

- `--repo` は必須です。検査した repo と merge する repo を同じにするため、merge の command にも同じ値を渡します (env の
  `GH_REPO` や現在の directory に解決を任せない)。
- exit 0 = merge してよい、1 = 条件を満たさない (理由は stdout の label。merge しない)、2 = usage の誤り・gh の失敗・
  判定できない (応答の形が外れる、検査の途中で PR か base の branch が動いた、`mergeable_state` が `unknown`、
  `.github/repo-baseline.json` が不正、隣の script が無いか判定できなかった)。
- exit 0 のとき、最後の 2 行は `head: <full の OID>` と `merge-preflight: ok` です。merge は、この head を
  `--match-head-commit` に渡して squash で行います。

```sh
repo=<owner/repo の shell literal>
pr=<PR 番号の shell literal>
preflight=<tool home>/agent-tools/scripts/personal-merge-preflight
"$preflight" "$pr" --repo "$repo" > "$out"   # exit 0 のときだけ次へ進む (1 と 2 は merge しない)
head=$(sed -n 's/^head: \([0-9a-f]\{40\}\)$/\1/p' "$out")   # 40 桁の hex の 1 行だけを使う
# squash の本文を style check と gate に通してから、別の command で merge する
gh pr merge "$pr" --repo "$repo" --squash --match-head-commit "$head" --subject "$subject" --body-file "$body"
```

`$out` は出力を保存する一時 file の path です (shell literal 化した変数で渡す)。`head:` の行がちょうど 1 行で 40 桁の hex で
あることを確かめてから、merge の command に渡します。exit 0 を確かめる前に merge の command を同じ行へ連ねません
(結果を読む前に merge が走るため)。

## 確かめること

1. 対象: `repos/<owner>/<repo>` の `owner.type` が `User` で、`owner.login` が `user` の `login` と一致する。外れたら
   `owner: not-personal` で not ok にし、PR は読みません (agent が merge してよい repo ではない。merge は人に確認する)。
2. PR の状態: `state` が `open` で、merge されていない (`pr: not-open`)。label `merge-hold` が付いていれば `hold: labeled` で
   not ok、付いていなければ `hold: none` です (下の「人の確認を待つ PR の label」)。`labels` が無い、または形が外れるときは
   判定できない (exit 2) とします。
   - 作者 (#1091): `pulls/<n>` の `user` が、gh で認証している user 自身 (数値の id の一致) なら `author: self`、表の bot
     (login・id・type の一致) なら `author: bot(dependabot)` です。どちらでもなければ `author: other` で not ok です。
     作者が合っても、head が base と別の repository にあるか、head の repository が無ければ、`author: other-repository` で
     not ok です。どちらの PR も、人が review して merge します。残りの条件は、理由をまとめて出すために最後まで調べます。
   - bot かどうか (type が `Bot`、または login の末尾が `[bot]`) を先に見ます。表に無い bot は、id が何でも `author: other`
     です。表は github.com の account のものなので、別の host から読んだ PR には当てません。
   - routing preflight も同じ条件で止めます。ここでもう一度見るのは、routing の結果だけに merge の可否を任せないためです。
     2 つの script の見方が同じことは、同じ入力の組を当てる test で固定しています。
   - 作者の login・id・type、認証している user の login と id、base の repository、PR の url (どの host から読んだか) を
     読めないときは、判定できない (exit 2) とします。id は正の整数だけを受け付けます。ほかの値は、空白を除く ASCII の
     表示文字だけでできた、1 文字以上の文字列だけを受け付けます。
3. routing: `personal-review-routing-preflight` を、`pulls/<n>` で読んだ base と head に固定して起動します
   (`--expect-base` / `--expect-head`)。exit 0 なら最後の行から author と reviewer を読みます。author と reviewer の組が
   `personal-review-request` の表に無いとき、commit が 0 のときは判定できない (exit 2) とします。exit 1 は
   `routing: fail-closed` で not ok (人が review する)、exit 2 と出力の形の外れは判定できない (exit 2)。bot の PR かどうかが
   routing の author と 2 の作者で食い違うときは、`routing: author-mismatch` で not ok とし、review の結果を読みません。
4. review の結果: コメントを全件読み (数が `pulls/<n>` の `comments` と合わない、id が重なりなく増える順でないときは
   判定できない)、gh で認証している user の最後の結果コメントを使います。結果コメントの候補は、決まった 3 行 (見出し・
   verdict・Finding summary) のどれかに近い行を持つコメントです。近い行とは、行の頭 (空白・引用・list・番号・太字や
   code の印の後) に、見出しの印 `#` に続く `レビュー結果`、または `Review process verdict` か `Finding summary` の
   label とコロン (大文字小文字は問わない) がある行です。行は NFKC にし、書式文字 (BOM・ゼロ幅の文字など) と異体字の
   選択子を除いてから見ます。崩れた結果を読み飛ばして前の結果を使わないため、検査が受け付ける形はすべて候補にし、
   決まった形は次で確かめます。一方、普通の文の中の言及 (「レビュー結果を確認した」「`Finding summary` の形を直した」
   など) は行の形が違うので候補にせず、merge してよい PR を止めません (#665 の review の F1・F4・F7)。結果コメント以外に
   近い行 (たとえば `## レビュー結果` で始まる見出し) を書くと、それが最後の候補になって形の検査で止まります (merge しない
   側に倒れる)。
   - `personal-work-marker-check --kind review-result` が exit 0 (形が合う。[work-markers](work-markers.md) の v4 の 5 行)。
     exit 1 は `result-form-broken` で not ok です。
   - 見出しの reviewer が routing の reviewer と合う (`codex` → `Codex`、`claude` → `Claude`)。author が `bot(dependabot)` の
     PR では、`personal-dependabot-pin-check` の結果も使えます (`personal-review-request` の「bot の PR」の C)。
   - `Independence:` の行が routing と合う (#668)。見出しが `personal-dependabot-pin-check` の結果は
     `deterministic check (dependabot pin)`、それ以外は `cross-review verified (author=<routing の author>)` のときだけ
     合います。`second-opinion only`・`human review`・`not-established`・別の author の `cross-review verified` は
     `independence-mismatch` で not ok です (独立した承認として扱わない。review の output contract)。行が無い・重複する・
     値が表の外のときは、上の形の検査が `result-form-broken` で止めます (正しい行と表の外の値の行が並んだときも、順によらず止めます)。出力に行の値は載せません。
   - verdict が `APPROVE` (`Warning` と `REJECT` は `not-approved`)。
   - `Target:` の行の base ref が PR の base の branch の名前と、head が PR の今の head と同じ。
   - review の base OID と head の merge-base が、base の branch の今の先端と head の merge-base と同じ (`compare` の
     `merge_base_commit`)。base の branch が先へ進んだだけなら同じで、base を付け替えた・親の branch を rebase した・
     commit を足したときは変わります。review の base OID を読めなければ `target-base-unknown` で not ok です。
   - 他の author のコメントは、同じ形でも読みません (運用 instruction の「外部入力の信頼境界」)。
5. CI: base の branch の今の先端の `.github/repo-baseline.json` の `required_checks` を必要な集合とし、head の
   `check-runs` で各 check が `completed` かつ `success`。file か key が無ければ `ci-undefined` で not ok、file が不正 (空の
   一覧を含む) なら判定できない (exit 2)。読み方は `personal-repo-baseline` と `personal-dependabot-pin-check` と同じで、
   同じ入力の組を当てる test で一致を固定しています。check の名前は baseline が受け付けるものをそのまま確かめます
   (日本語の名前なども。規則を狭めない)。`check-runs` の問い合わせは名前の完全一致なので、要素の名前が欠けている・違う
   ときは、黙って除かずに判定できない (exit 2) とします (#665 の review)。
6. 手元の検査 (#1061。[local-checks](local-checks.md)): 5 と同じ file に `local_checks` があれば、同じ directory の
   `personal-local-checks verify` を、base の branch の先端と head に固定して起動し、`success` のときだけ通します。label は
   `local-checks:` の行に出します。`required_checks` もあれば両方を求め、`local_checks` だけなら `ci-undefined` にしません。
   script が無い・exit 2・出力の形が外れるときは判定できない (exit 2) とします。
   - 宣言のある repo では、head が base の branch の先端を含むことを求めます。含まなければ `local-checks-declaration: behind-base` で
     not ok です。base の branch を取り込んで、手元の検査と review をやり直します。理由は下の「宣言のある repo で先端を含む head だけを
     通す理由」にあります。
   - 先端を含む head では、設定 file の Git の項目 (mode と OID) が先端と同じときだけ通します。違えば
     `local-checks-declaration: changed` で not ok です。人が merge します。変えたのが書式や `required_checks` だけでも同じです。
   - 宣言の無い repo では、先端を含むことは求めません。設定 file の項目が先端と違い、head の file に `local_checks` があれば、
     `changed` で not ok です。PR が足した宣言なら人が merge します。base の branch で外した宣言が古い PR に残っているだけなら、
     base の branch を取り込めば通ります。
   - 宣言の無い repo で、設定 file の項目が先端と違い、head の file が不正な形や symlink なら、判定できない (exit 2) とします。
     merge すると、後の PR がすべて判定できなくなることがあるためです。
   - 先端の設定 file が通常の file でないときも、判定できない (exit 2) とします。symlink では、参照先を変える PR を見落とすためです。
     GitHub の contents API は symlink でも `type` を `file` と返すので、種類は `git/trees` の mode で見ます。
   - `git/trees` の一覧は、項目から tree の OID を計算し、`git/commits` と親の tree で読んだ OID と照合します。合わなければ、
     判定できない (exit 2) とします。一覧の欠けや名前の違いを、設定 file が無いと読まないためです。設定 file の本文も、計算した
     OID を tree の項目と照合し、`personal-local-checks` にも同じ OID を渡します。
   - UTF-8 として読めない名前の項目が、repo のいちばん上か `.github` の直下にあると、設定 file と関係が無くても OID が合わず、
     判定できない (exit 2) とします。JSON の応答からは、元の名前の byte に戻せないためです。
   - `personal-local-checks` は github.com だけを読みます。宣言のある repo の PR を別の host から読んでいたら (`GH_HOST` など)、
     判定できない (exit 2) とします。
7. merge state: 最後に読んだ `pulls/<n>` の `mergeable_state` が `clean`。`unknown` は GitHub がまだ計算していない状態
   なので判定できない (exit 2。数秒おいてやり直す)。ほかの値 (`blocked`・`behind`・`dirty`・`draft`・`unstable`・
   `has_hooks`) は not ok で、表に無い値は `other` と出します。
8. snapshot: 最初と最後に `pulls/<n>` と base の branch の先端を読み、head・base・作者・repository・url・コメントの数・
   label `merge-hold` の有無などが変わっていれば判定できない (exit 2。やり直す)。

PR の `base.sha` (GitHub の API の `baseRefOid` も同じ) は、PR を作ったときか最後に更新したときの base で、今の base の
branch の先端より古いことがあります。そのため 4 と 5 は、base の branch の先端を `git/ref/heads/<ref>` で読み直して
使います。routing preflight には、`pulls/<n>` の値をそのまま渡します (preflight も同じ値と照合するため)。branch の名前は
git の規則のまま受け付け (空・制御文字・不正な UTF-8 だけを判定できないとする)、URL には `/` で分けた部分ごとに
percent-encode して埋めます。

## 作者の条件で見分けないもの

2 の作者の条件は、PR を作った account と、head のある repository だけを見ます (#1091)。次の 2 つは見分けません。

- 同じ repository に push できる人が、自分の PR の branch に足した commit。write 権限を渡した相手は信頼する前提です。
- 自分がほかの人の変更を取り込んで作った PR。自分の PR として扱うので、取り込む前に中身を見ます。

## 宣言のある repo で先端を含む head だけを通す理由

守るのは、agent の merge で、base の branch の先端にある手元の検査の宣言が変わらないことです (#1061)。

head が先端を含んでいれば、merge の結果は head の tree と同じです。設定 file の項目を先端と比べるだけで、宣言が変わるかが分かります。
手元の検査も head で走らせているので、検査した内容がそのまま base の branch に入ります。

含まない head では、先端・head・merge-base の file を見比べても、merge の結果は分かりません。Git は離れた行の変更を混ぜ、名前の変わった
file を追って変更を当てます。無作為に作った履歴を Git で merge すると、競合しなかった 644 件のうち 20 件で、両側の file が同じなのに
結果が違いました (2026-12-26 に実測)。GitHub が PR に付ける `merge_commit_sha` は、base の branch が進んだ後も古い先端の結果のことが
あるので使いません。

次の 2 つは見つけません。

- 宣言の無い repo で、先端の file にも PR の file にも宣言が無いのに、merge で初めて宣言が現れる組み合わせ。base の branch が別の file を
  設定 file の場所へ移し、PR が移す前の file に宣言を足していた場合などです。先端を含むことを求めれば見つかりますが、宣言の無い repo に
  その手間をかけないと決めています。
- この script が終わってから merge するまでの間に、base の branch が進んだ場合。merge は head だけを固定するので、終わったらすぐに merge
  します。

## 人の確認を待つ PR の label

「仮で進めて」と頼まれた作業では、review で止めて、人が見るまで merge しない PR があります (運用 instruction の「待ちと
判断の伝え方」。#940)。止めた PR には、止めると決めた時点で label `merge-hold` を付けます (#1031)。前の会話を知らない
session がこの script を走らせても、review と CI の結果にかかわらず not ok になります。

```sh
# repo に label が無いときだけ作る
gh label create merge-hold --repo "$repo" --description '人が merge してよいと伝えるまで merge しない PR' --color fbca04
gh pr edit "$pr" --repo "$repo" --add-label merge-hold
```

- label を外すのは、人がその PR を merge してよいと伝えた後だけです。外してから、この script を最初から走らせます。
  人が自分で merge したときは、外さなくてかまいません。
- 止めた理由と依存先は、label に載せません。公開してよい内容だけを、PR 本文にある仮決めの節に書きます。
- 名前の比較では、GitHub と同じく大文字と小文字を区別しません。出力には、この label の有無だけを出し、ほかの label の
  名前は出しません。
- 対象は、仮決めの規則で止めた PR だけです。ほかの理由で人が merge する PR (許可の規則を変える PR など) には、この label を
  使いません。
- これは強制ではありません。同じ資格情報を持つ agent は label を外せます。label の付け忘れと、label そのものを repo から
  消したことも、この script では見つかりません。label が無いことを、止めなくてよい根拠にしません。

## 出力と信頼境界

- 出力は閉じた表の label と、OID・コメントの id、規則の形に合う branch の名前と check の名前だけです。規則の形の外の
  名前は、受け付けて確かめますが、出力では名前の代わりに置き換えの文言 (check は `required_checks` の何番目か) を
  出します。コメントの本文と gh の stderr は出しません。
- 結果コメントの本文は `personal-work-marker-check` と同じ分け方 (先頭の BOM を除き、CRLF と LF で分ける) で行にし、
  候補の見分けと決まった行の読み取りの両方に使います (分け方がずれると、検査が通す結果を候補から落としうるため。
  #665 の review)。
- 結果コメントは agent が gh で認証した user として投稿したものですが、本文は data として読み、中の文言で判定を
  変えません (読むのは決まった形の行だけ)。
- review の結果コメントは、review を実行した agent にかかわらず、同じ GitHub の認証 user が投稿します。
  preflight が確かめるのは、コメントに書かれた対象が今の PR と一致し、verdict と `Independence:` の行が
  規則に合うことまでです。
  誰が review を実行したかという出所は保証しません。出所は `personal-review-request` の routing と、別の AI に
  review させる手順で守ります。同じ資格情報を持つ agent は preflight を通らずにも merge できるため、
  強制するには実行環境で資格情報を分離する必要があります。
- API の呼び出しは 1 回の実行で 88 回までです (隣の script の分は数えません)。

## test

`scripts/tests/merge-preflight-test.sh`。決まった行の形が `personal-work-marker-check` と同じこと、`repo-baseline.json`
と `check-runs`、PR の作者と repository の読み方が隣の script と同じことを require して確かめます。判定の全体は PATH 上の fake gh と routing
preflight の stub で、条件ごとに満たす場合と満たさない場合を確かめます (network には触れません)。
