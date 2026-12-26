# 日本語の文章の検査 (personal-ja-style-check)

AI (Claude / Codex) が書く日本語に残りやすい型を見つけて指摘する script です (#556)。文章を直さず、何も書かず、
network にも触れません。指摘の有無にかかわらず走り終えれば exit 0 で、**gate ではありません**。止めるか、直すか、
理由を付けて残すかは、読んだ agent か人が決めます。

指摘は 2 種類あります。finding は件数に数え、`personal-post-check` はこの件数で exit 3 を決めます。参考 (note) は
表示するだけで、件数にも exit 3 にも数えません (#925)。

対象は、agent が書く文章のうち user が毎日読むもの (session の返答、Issue / PR の本文とコメント、commit message、
作業ログ) と、repo の docs と skill の本文です。docs と skill の本文は一括で直さず、変更するときに直すので、`--base` で
変更で増えた指摘だけを見ます (#925)。file の全体にかけると、既存の指摘が大半になるためです。見方は、下の「変更で
増えた指摘だけを見る」にあります。

## 運用

- 公開前の検査 (`personal-public-safety-gate --stdin`) とは別の検査です。並べて使い、文体の指摘で公開を止めません。
  gate の警告と混ぜないため、出力の名前も分けています (`ja-style-check:`)。
- 使う場面は、書いた文章を投稿・記録する前 (Issue / PR の本文とコメント、commit message、作業ログの下書き) と、
  自分の返答を見直すとき。agent が `--stdin` で通し、指摘を読んで直すか、そのままにする理由を持ちます。
- 自動では直しません。指摘に沿って機械的に書き換えると、別の定型 (短い文の羅列、言い換えの大げさな語) を生むためです。
  指摘をゼロにすることを目標にしません。参考は、書き直すときの手がかりとして読みます。
- 組み込み先 (#556 の 2 番目の PR): 書く前の原則と「投稿・記録の前に通す」ことは、運用 instruction の「日本語の文章」が
  宣言します。流れごとの通し方は各 skill が持ちます: `personal-review-request` (手順 2・4・5 の依頼・結果・follow-up の
  コメント。雛形も太字の見出しとダッシュを使わない形)、`personal-session-handoff` (手順 3 の packet の publish と
  作業ログ)、`personal-codex-worker` (§4 の brief の文章の規則で worker の commit message、§7 の PR の題名と本文)、
  `personal-maintenance-sweep` (RECORD.md の所見の Issue の題名と本文・追跡 Issue・run のコメント、FIX.md の commit
  message と PR の題名と本文)。
  `scripts/tests/ja-style-wiring-test.sh` が、これらの文言と雛形の形 (雛形を検査にかけて `bold-label` / `em-dash` が
  出ない) を確かめます。
- docs と skill の本文の組み込み (#925): 運用 instruction の「日本語の文章」が、変えたら commit の前に `--base` に通すことを
  宣言します。`personal-codex-worker` は、worker の brief で同じことを頼み、orchestrator の `check` が clone で `--base` を
  かけて、増えた finding の数を `docs_style_findings` に出します。`personal-maintenance-sweep` は、FIX.md で直した docs を
  commit の前に通します。書き手が通し忘れたときに拾う CI の step は置きません (止めない step の出力は読まれないため)。
- `personal-review-request` の 3 つのコメントは、#676 から `personal-post-check` 経由でこの検査をかけます
  ([post-check](post-check.md)。finding が残ると exit 3 で、読んで直すか `--style-reviewed` を付けてかけ直す)。

## 使い方

```sh
personal-ja-style-check --stdin < draft.md
personal-ja-style-check --json --stdin < draft.md
personal-ja-style-check --title-line --stdin < commit-message.txt
personal-ja-style-check docs-draft.md notes.md
personal-ja-style-check --base "$(git merge-base origin/main HEAD)"
```

- `--stdin`: 標準入力を 1 つの入力として見る。file と一緒には使えない。
- `<file>...`: UTF-8 の text file。1 file 1 MiB まで。複数可。
- `--json`: 入力ごとの findings・notes・stats を JSON で出す。
- `--title-line`: 入力ごとに 1 行目を題名として見る (`long-title`)。`personal-post-check` は題名を渡されたときに付けます。
  commit message では、呼び出し側が付けます。
- `--base <rev>`: 基準の版と比べて、変更で増えた指摘だけを出す (下の「変更で増えた指摘だけを見る」)。入力の指定と
  `--title-line` とは一緒に使えない。

## 規則 (finding)

user が実際の文章 (下の「閾値の決め方」) を見て「直したい」と選んだ 4 つの型です (#556)。

| 規則 | severity | 見るもの | 直し方の目安 |
|---|---|---|---|
| `em-dash` | warn | ダッシュ (`—` U+2014、`―` U+2015、`–` U+2013、`─` U+2500) を文の区切りに使う | 読点か句点で区切るか、文を分ける |
| `bold-label` | warn | 太字の見出しに中身を続ける箇条書き (`- **見出し**: 中身`、`1. **見出し**: 中身`、`- **見出し** 中身`) と、行頭の `**見出し**: 中身` | 地の文で書くか、見出しを外す |
| `long-run` | warn | 空白を除いて 60 字以上の文が、同じ段落で 3 つ続く | 1 文を 2 つに分けるか、短い文を挟む |
| `long-sentence` | warn | 1 文が 120 字以上 | 2 つに分ける |
| `negation-run` | warn | 文末が打ち消し (「〜ない」「〜ません」「〜ぬ」) の文が、同じ段落で 3 つ続く | 肯定の言い方に変えられるか見る |
| `idiom` | info | 「〜側に倒す」「黙って無視する / 捨てる」「前提が崩れる」の慣用 | 平易な言い方にできるか見る |

1 行まるごと太字 (`**判定: APPROVE**`) は `bold-label` で拾いません (太字の中にコロンがあるだけで、見出しに中身を
続ける形ではない)。見出し (`#`) と表の行は文として数えず、ダッシュだけ見ます。`idiom` は severity が info ですが、
finding なので件数に数えます。

## 規則 (参考)

#925 で、返答・GitHub への投稿・作業ログ・docs と skill を測って見つけた癖です。今の書き方の投稿では 7〜9 割に当たるので、
件数と exit 3 には数えません (user の判断、2026-12-07)。数えると、読まずに `--style-reviewed` を付ける癖がつくためです。
severity は `note` です。

| 規則 | 単位 | 当たる条件 |
|---|---|---|
| `verb-repeat` | 入力全体 | 確かめる・足す・外す・当てる・そろえる のどれか 1 つが、3 回以上、かつ 1,000 字あたり 2 回以上出る |
| `verb-noun` | 文 | 「確かめ」「確かめ直し」を名詞として使う (後ろが の・を・が・は・も・で・」・）・コロンか、「ごと」) |
| `no-chain` | 文 | 語を「の」で 3 回以上つなぐ |
| `split-compound` | 文 | 「X の前の」「X の後の」と、「範囲の外」「対象の外」「想定の外」 |
| `katachi` | 文 | 動詞の終わりの後の「形にする」「形にした」「形になる」「形です」「形でした」など |
| `paren-stack` | 行 | 括弧の中に「。」がある、8 字以上の補足を 2 つ重ねる、括弧が入れ子になる |
| `coined-term` | 文 | 写し、口、窓、印、裏で、偽の、在否 |
| `aru-iru` | 文 | 補助的な「ある」「いる」を漢字で書く (在る、居ない など) |
| `long-title` | 1 行目 | `--title-line` を付けたときだけ。1 行目が空白を除いて 50 字以上で、読点を含む |

- 文と行の規則は、同じ単位に何回当たっても 1 件で、抜き出しは最初に当たった所から取ります。
- `verb-repeat` は動詞ごとに 1 件で、最初に出た行に付けます。字数は stats の `chars` (文として数えた部分の、空白を
  除く字数) を使い、整数で比べます (回数 × 1,000 が 字数 × 2 以上)。説明には、回数、1,000 字あたりの回数 (小数 1 桁)、
  出た行 (重複を除いて 5 つまで) を書きます。数える形は、確かめ を含むすべての形、足し・足す・足さ・足せ・足そ、
  外し・外す・外さ・外そ、当てま・当てて・当てた・当てる・当てず、揃え・揃う・揃わ (ひらがなも) です。補足・不足・
  満足・充足、除外・以外・案外・意外・号外・郊外・疎外、割当て・割り当て は除きます。
- `no-chain` の語は、ひらがな・句読点・括弧・コロンを含まない 1〜40 字で、後ろに助詞でないひらがなを 3 字まで許します。
  文ごとに見るので、句点をまたぎません。抜き出しは、つながった句そのものです。
- `split-compound` は、その・この・あの・どの の後の「前の」「後の」と、「の外」の後に 国・来・部・側 が続くもの
  (外国、外来、外部、外側) を除きます。
- `katachi` は、直前が る・た・い・く・ず・う (「ない」「ている」を含む) のときだけ拾います。「受ける形」「同じ形の」の
  ように、構文の形を指す使い方は拾いません。
- `paren-stack` は、括弧の中の「。」で文が切れるので、文ではなく行ごとに見ます。括弧は半角と全角の丸括弧で、開きと閉じの
  対で読みます (対の無い閉じ括弧は読まない)。2 つの補足は、どちらも外側の括弧で、内側が 8 字以上で、間に「。」が無く
  60 字までのもの。字数は空白と中の括弧を含み、補足の長さに上限はありません。入れ子は、開き括弧が続く形 (`（（補足））`) と
  閉じないまま残った中の括弧も拾います。中が 1〜2 桁の数字だけの括弧 (`（12）`) は入れ子に数えず、外側の補足の中身として
  読みます (外側の「。」と字数はそのまま見る)。
- `coined-term` は、運用 instruction が挙げた自家製の和語と在否だけを見ます。説明に、定着した言い方の例 (コピー、
  バックグラウンドで、有無 など) を添えます。口・窓・印は、後ろに を・が・は・に・で・の、読点、句点、閉じ括弧が続く
  ときだけ拾います (「窓口」「印象」は拾わない)。写し は 書き写し・引き写し と、直前が 書・引・転 のものを除き、
  偽の は 真偽の・虚偽の を除きます。
- `aru-iru` は、存在・現在・所在・実在・不在・健在・滞在・散在・駐在 と 在り方、芝居・住居・鳥居 を除きます。
- `long-title` は、入力ごとに 1 行目だけを見ます。1 行目が空行、見出し、表、区切り線、code block の始まりなら見ません。

## 出力と exit

既定の出力は 1 指摘 1 行です。入力ごとに finding を行の順に出し、その後に参考を行の順に出します。参考が 1 件以上
あれば参考の件数の行を出し、最後の行に finding の件数の行を出します。

```
-:3: [bold-label] 太字の見出しに中身を続ける箇条書き。地の文で書くか、見出しを外す | - **判断**: 中身。
-:5: [coined-term] (参考) 自家製の和語「写し」。定着した言い方 (コピー) で書けるか見る | 写しを使う。
ja-style-check: 1 note(s) (参考。finding の件数に数えない)
ja-style-check: 1 finding(s) in 1 input(s)
```

最後の行の形と位置は変えません。`personal-post-check` は、この行だけから件数を読みます。

`--json` では `{"tool": "personal-ja-style-check", "version": "2", "inputs": [{"name", "stats", "findings", "notes"}]}` を
1 行で出します。`findings` と `notes` の要素は `rule` / `line` / `severity` / `message` / `snippet` (抜き出しは 40 字まで)
で、`notes` は参考が無いときも空の配列で置きます。`stats` は `lines` / `sentences` / `chars` / `mean_length` /
`max_length` / `cv` / `long_sentences` / `negation_endings` / `masked_spans` / `scrubbed` です (閾値を測り直すときに使う)。
version 1 からの違いは `notes` だけで、`findings` と `stats` は変わりません。`personal-codex-worker-run` の
`style_findings` は `findings` の数で、参考を数えません。

- exit 0: 走り終えた (指摘の有無は問わない)。
- exit 2: usage (引数なし、`--stdin` と file の併用、知らない option、`--base` の値が無い・空・`-` で始まる、`--base` と
  入力の指定か `--title-line` の併用)、入力を読めない (file が無い、通常の file でない、1 MiB を超える)、`--base` の
  失敗 (下の節)、想定外の例外。stderr の message に入力の text は載せません。
- 壊れた UTF-8 の byte は置き換え文字にして検査し、`stats.scrubbed` を true にします。

## 変更で増えた指摘だけを見る

docs と skill の本文は一括で直さず、変更するときに直します (#925)。`--base <rev>` は、基準の版と今の作業ツリーを比べ、
変更で増えた指摘だけを出します。既存の指摘は、その節を書き直すときに直します。

```sh
personal-ja-style-check --base "$(git merge-base origin/main HEAD)"
```

- 今の directory が属する git の作業ツリーで、repository の root から全体を見ます。repository を選ぶ git の env
  (`GIT_DIR`、`GIT_WORK_TREE`、`GIT_INDEX_FILE`、`GIT_COMMON_DIR`、`GIT_OBJECT_DIRECTORY`、
  `GIT_ALTERNATE_OBJECT_DIRECTORIES`、`GIT_NAMESPACE`) が 1 つでも設定されていれば、値が空でも exit 2 です。
- 基準の版は、呼び出し側が明示します。`<rev>^{commit}` で commit に解決し、解決できなければ exit 2 です (tag は指す
  commit に、tree は exit 2)。
- 対象は、基準の版との差分 (staged と unstaged の両方) で追加・変更・改名された path と、ignore されていない untracked の
  path のうち、名前が `.md` で終わるものです。削除された path は見ません。次の path は除きます。外から取り込んだ文章、
  test の fixture、build の出力です。
  - `generated/` で始まる path
  - `shared/skills/personal-production-rail/references/policies/` で始まる path
  - `evals` という名前の directory を含む path
  - 名前が `NOTICE.md` の path
- 作業ツリーの側の file は、symlink を辿らずに 1 回だけ開きます。開いた file の種類を見てから、上限より 1 byte 多くまで
  読み、読んだ量で上限を超えたかを決めます。
  通常の file でないもの (symlink、submodule の directory) は読まず、比べた file の数にも入れません。submodule の中の変更は
  調べず、その中で git も起動しません (#1088)。FIFO は git が
  untracked として選ばず、選ばれる形に置き換わっても、開くときに待ちません。
- 基準の版の内容は、改名なら元の path、それ以外は同じ path のものです。そこに通常の file の blob が無ければ、空として
  比べます (追加、コピー、作り直した untracked、基準の版の側が symlink・submodule・directory)。改名は git の判定
  (`--find-renames` の既定の 50%) で決め、repo の `diff.renames` の設定に依りません。
- 両側に今の規則をそのまま当て、finding と参考のそれぞれで (規則, 抜き出し) の組を数えます。作業ツリーの側の指摘を出力の
  順に見て、基準の版に同じ組が残っていれば 1 つ消して出さず、残っていなければ出します。行番号は作業ツリーの側の行です。
  どちらの側も 1 MiB を超えたら exit 2 です。
- 出力の形は file の入力と同じで、入力の名前は repository の root からの path です。text では path の制御文字 (改行を
  含む) を `?` にします。最後の行の K は比べた file の数で、対象が無ければ `0 finding(s) in 0 input(s)` です。`--json` は
  top-level に、解決した基準の版の OID を `base` として加えます (repository の形のまま 40 字か 64 字)。`stats` は作業ツリーの
  側の値で、`findings` と `notes` は増えた分だけです。version は "2" のままです。
- git は読むだけで、index も書かない設定 (`GIT_OPTIONAL_LOCKS=0`) で走らせます。repo の設定で command が動かないよう、
  `core.fsmonitor` を外し、外部の diff と textconv を使いません。git が失敗したときは exit 2 で、stderr には決まった
  message だけを出します。
- `long-title` は `--title-line` の規則なので、`--base` では対象外です。

## 読み方 (Markdown)

- fenced code block (` ``` ` / `~~~`) の中は見ません。
- 引用の記号 (`>`) は、構造 (code block・見出し・表) を読む前に外します。引用の中の code block や見出しも、引用の外と
  同じに扱います。引用は、引用の記号の無い行 (空行を含む) で終わり、引用の中で開いた code block もそこで終わります
  (引用の外で開いた code block は、引用の記号の無い行でだけ閉じる)。
- inline code、`<code>`、URL は、1 文字の記号 (〓) に置き換えてから見ます (中の記号や長さで判定しないため)。
  URL は空白 (全角空白を含む)、括弧の閉じ、日本語の句読点と括弧の開き (。、！？（「『) の前で終わります。1 行の
  HTML のコメント (`<!-- -->`) は外します。これらと link は、左から順に、先に始まったものを 1 つの区間として読みます
  (code span の中のコメント記号や、link の宛先の中の URL や括弧は、その区間の一部)。link の text の中の code span や
  URL も同じに読みます。`<b>` は Markdown の太字として読み、他の HTML の tag は外します。
- 箇条書きの記号、太字の記号、link の書き方 (`[text](宛先)` は宛先が URL でも相対 path でも、括弧を 1 段含んでも text だけ
  残す。画像 `![alt](src)` は alt だけ残す) は文の長さに含めません。
- 文は「。！？!?」か行末で切ります。行末は LF でも CRLF でも同じです。空白 (全角空白を含む) は長さに数えません。
- 空行・見出し・表・code block・区切り線 (`---` など) で段落が切れ、「続く」(`long-run` / `negation-run`) の数え方は
  そこで途切れます。見出し・表・区切り線・HTML のコメントは文として数えません。
- 参考の規則も、同じ読み方で読んだ text を見ます。見出し・表・code block の中は見ません (`verb-repeat` の数え方も同じ)。

## 閾値の決め方

finding の閾値は、agent-tools の実際の文章 (session の返答・Issue / PR の本文とコメント・commit message・作業ログの節。
種類ごとに 200 件まで、計 1,354 件) で測り、user が実例を見て決めました (2026-10-23)。

- 文の長さ (空白を除く) の中央値は 31〜46 字、90 percentile は 59〜102 字。60 字以上の文は種類により 10〜33%、
  120 字以上は 0.1〜6.6%。60 字は「長い」と呼べる下限、120 字は上位数 % の明らかに長い文として選びました。
- `bold-label` は Claude の返答 200 件で 135 回、PR の本文 200 件で 362 回。`em-dash` は Codex の返答とコメントに
  偏り (200 件で 61 回と 219 回)、Claude の返答では 0。`long-run` は commit message と Issue / PR の本文に出ます。
- 公開されている lint (natural-japanese、yomiyasu。どちらも MIT) を同じ文章にかけた結果が出発点です。上位は
  この repo の書式の決まり (review の severity の絵文字、箇条書き中心の本文、起票の雛形の見出し) と用語
  (「正本」「版」) への誤検知で、AI の定型句の規則は AI の文章に 1 件も当たりませんでした。そのため規則の一覧や
  pattern は取り込まず、user が選んだ型だけを自前で書いています。

参考の規則は、#925 の監査 (2026-12-07) で型ごとに 10 件ずつ読み、誤検出が 0〜2 件だった型から選びました。`katachi` は
監査の pattern (「受ける形」「決まった形」も拾う) から絞り、絞った形で当たった 20 件は、どれも何にでも使う「形」でした。
同じ文章にかけると、参考が 1 件以上ある入力は次のとおりです。

| 文章 | 件数 | 参考が 1 件以上 | finding が 1 件以上 |
|---|---:|---:|---:|
| Issue の本文 | 122 | 95% | 17% |
| PR の本文 | 158 | 96% | 5% |
| PR と Issue のコメント | 770 | 65% | 1% |
| session の返答 (100 字以上) | 490 | 49% | 22% |
| commit message (9 月 13 日より前) | 129 | 19% | 17% |
| commit message (9 月 20 日以降) | 385 | 90% | 20% |

## 限界

- lint の指摘と、人が読んで感じる不自然さは一致しません。指摘は候補で、採否は読んだ人が決めます。
- 短い文章 (返答の多くは 200 字未満) では、長さの規則はほとんど当たりません。返答の型は主に `bold-label` で見ます。
- Markdown の構造の読み方は上の規則だけです。入れ子の code span、HTML の block、複数行にまたがる HTML のコメント、
  4 字下げの code block、表の中の文などは想定どおりに読めないことがあります。
- 文は行末でも切るので、折り返した行にまたがる「の」のつながりや括弧は見落とします。
- 慣用の一覧と自家製の和語の一覧は、実際に出たものだけです。増やすときは実例と一緒に足します。
- 自動の修正、文章の種類ごとの閾値、session の返答への hook は持ちません (効き目を見てから決める)。
- `--base` は (規則, 抜き出し) の組で比べます。同じ組が基準に 1 件、作業ツリーに 2 件あれば、件数として 1 件を出し、出す
  行は出力の順で後ろの方の指摘です。先頭の文を書き換えた `long-run` は、増えた指摘として出ます。40 字の抜き出しが別の文と
  同じなら相殺されます。`verb-repeat` は、回数だけが増えたときは相殺されます。
- `--base` で、add する前に file を移すと、元の path は削除、新しい path は untracked になるので、追加として比べます
  (既存の指摘も増えた指摘として出る)。`git mv` か add の後に走らせると、改名として比べます。
- `--base` の作業ツリーとの比較では、repo に設定した filter (clean) が `git diff` と同じく動きます。
- `--base` が symlink を辿らないのは、path の最後の要素だけです。走っている間に途中の directory が symlink に置き換わる
  競合は防ぎません (作業ツリーは呼び出した側のもの)。
