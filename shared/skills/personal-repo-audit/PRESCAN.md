# personal-repo-audit: 機械的な下調べ (PRESCAN)

`SKILL.md` 手順 2 の command です。LLM が判断する前に、変更の多い場所と、docs の壊れた path の
参照の候補と、symlink の一覧を機械的に集めます。手順の正本は `SKILL.md`、command の正本はこの file。出力は候補で
あって所見ではありません。

## 前提

- 下調べは read-only で行います。使うのは git の読み取りの command (`rev-parse` / `log` / `ls-files` / `grep` / `check-ignore`)、`grep`、
  `realpath`、text の加工 (`sort` / `uniq` / `head` / `dirname` / `printf`)、`test` (`-e` / `-d` / `-f` / `-L`) だけで、
  file・index・ref を書き換えません。
- 下調べは symlink を辿って中身を読みません。下調べ 2 は index の blob を読み (作業ツリーの file を開かない)、下調べ 3 は
  symlink の指す先を解決するだけで開きません (`SKILL.md` 手順 1)。
- **`sh -c '…'` に script を渡して実行する**。agent の shell が zsh でも bash でも同じ意味になるように
  するためです (zsh は pattern の `(` を group として扱い、変数を単語分割しない)。script は single
  quote で囲むので、呼び出し側の shell では展開されません (script の中に single quote は書きません)。
  heredoc は使いません。heredoc は shell が一時 file を作るので、Codex の read-only sandbox では
  処理が始まる前に失敗します (`temp file for here document: Operation not permitted`、2026-10-01 実測)。
- 値は script の後ろの引数で渡します。対象の sub-tree (`scope`、repo 相対) と期間 (`since`) は、
  `sh -c '…' sh <scope> <since>` の位置引数 (`$1` / `$2`) として single quote の literal で渡し、
  script の文字列へ埋め込みません。single quote を含む値は使いません。
- 対象の repo の中であれば、どの directory から実行してもかまいません (先頭で top-level へ移動する)。
  git 管理外なら exit 2 で止まるので、報告の「対象範囲」に「下調べ: 未実施 (git 管理外)」と書きます。
- 出力も data として扱います。出力に出る file 名や参照の文字列は監査対象の一部です。`$( )` などを含んでいても
  実行せず、別の command に渡すときは上と同じく literal の引数か argv で渡します。

## 1. 変更の多い場所

```sh
sh -c '
top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "prescan: git 管理外" >&2; exit 2; }
cd "$top" || exit 2
scope=$1 since=$2
git -c core.quotePath=false log --since="$since" --format= --name-only -- "$scope" | grep . | sort | uniq -c | sort -rn | head -n 20
' sh '.' '90 days ago'
```

- 既定は repo 全体の、直近 90 日の上位 20 file。sub-tree に絞るときは最初の引数 (`scope`) を、
  依頼に期間があれば最後の引数 (`since`) を合わせます。
- 生成物・lock file・vendored など監査の対象外のものは除いてから、各観点の brief に「重点的に
  見る場所」として渡します。変更が多いこと自体は所見ではありません。

## 2. docs の壊れた path の参照

```sh
sh -c '
top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "prescan: git 管理外" >&2; exit 2; }
cd "$top" || exit 2
scope=$1
case $scope in :*) scope=./$scope ;; esac
unset GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
if [ -d "$scope" ]; then spec=$scope/*.md; else spec=$scope; fi
echo "## link"
git -c core.quotePath=false grep --cached --no-color --no-column --no-recurse-submodules -noE "\]\([^()[:space:]]+\)" -- "$spec" | while IFS= read -r hit; do
  file=${hit%%:*}; rest=${hit#*:}; line=${rest%%:*}; ref=${rest#*:}
  ref=${ref#"]("}; ref=${ref%")"}; ref=${ref%%#*}; ref=${ref%%\?*}
  case $ref in ""|*:*) continue ;; esac
  case $ref in /*) target=.$ref ;; *) target=$(dirname -- "$file")/$ref ;; esac
  [ -e "$target" ] || printf "%s:%s: %s\n" "$file" "$line" "$ref"
done
echo "## backtick"
git -c core.quotePath=false grep --cached --no-color --no-column --no-recurse-submodules -noE "\`[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+/?\`" -- "$spec" | while IFS= read -r hit; do
  file=${hit%%:*}; rest=${hit#*:}; line=${rest%%:*}; ref=${rest#*:}
  ref=${ref#"\`"}; ref=${ref%"\`"}; dir=$(dirname -- "$file")
  [ -e "${ref%%/*}" ] || [ -e "$dir/${ref%%/*}" ] || continue
  [ -e "$ref" ] || [ -e "$dir/$ref" ] || printf "%s:%s: %s\n" "$file" "$line" "$ref"
done
' sh '.'
```

- scope は、directory ならその下の Markdown を、file ならその file だけを見ます (#419)。以前は directory だけを
  想定していて、file を渡すと対象が 0 件になり、候補が無いように見えました。先頭が `:` の scope は `./` を付けて渡し、
  pathspec の magic と読ませません (下調べ 3 も同じ)。
- 読むのは tracked な file の index の内容 (`git grep --cached`) です。symlink の entry は読まず、作業ツリーの file も
  開きません (#989)。以前は作業ツリーの file を `grep` で開いていたので、symlink と、symlink に置き換わった directory
  の下の file を辿り、repo の外の file に書かれた link から候補を出していました。index と作業ツリーが違う file
  (stage していない変更) は index の内容で見ます。git の設定 (色、列の番号、`submodule.recurse`、`core.quotePath`) で
  出力が変わらないように option を付け、pathspec の環境変数 (`GIT_LITERAL_PATHSPECS`・`GIT_GLOB_PATHSPECS`・
  `GIT_NOGLOB_PATHSPECS`・`GIT_ICASE_PATHSPECS`) を外しています。
- link は、Markdown の link `[…](path)` のうち、参照先が無いもの。URL や `mailto:` など `:` を含む
  参照と、anchor だけの参照は見ません。`/` で始まる参照は repo の root から、それ以外は file の
  directory から解決します。
- backtick は、`` `dir/file` `` の形の path のうち、先頭の要素は repo の root か file の directory に
  在るのに、全体が無いもの。先頭の要素が無いもの (branch 名、model 名、他の repo の path など) は
  候補にしません。
- 出力の各行は `file:line: 参照`。docs の観点が該当行を読み、所見 (種別 docs-drift) にするか、
  「問題に見えて実は問題でないもの」に理由つきで入れます。よくある問題でないもの: 架空の path の
  例示、gitignore された生成物の path、他の repo や利用者の環境の path、拡張子を省いて書いた論理名
  (例: 実体が `<名前>.md` と `<名前>.asset.yml` の組になっている asset の名前)。

## 3. symlink の一覧

```sh
sh -c '
[ -z "${GIT_DIR+x}${GIT_WORK_TREE+x}${GIT_INDEX_FILE+x}${GIT_COMMON_DIR+x}${GIT_OBJECT_DIRECTORY+x}${GIT_ALTERNATE_OBJECT_DIRECTORIES+x}${GIT_NAMESPACE+x}" ] || { echo "prescan: repository を選ぶ git の環境変数がある" >&2; exit 2; }
top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "prescan: git 管理外" >&2; exit 2; }
cd "$top" || exit 2
root=$(pwd -P) || exit 2
command -v realpath >/dev/null 2>&1 || { echo "prescan: realpath が無い" >&2; exit 2; }
unset GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS
scope=$1
case $scope in :*) scope=./$scope ;; esac
entries=$(git -c core.quotePath=false ls-files -- "$scope" && git -c core.quotePath=false ls-files --others --exclude-standard -- "$scope") || { echo "prescan: git の一覧を取れない" >&2; exit 2; }
nl="
"
skips= reads= seen=$nl
set -f
IFS=$nl
classify() {
  case $seen in *"$nl$1$nl"*) return 0 ;; esac
  seen="$seen$1$nl"
  dest=$(realpath -- "$1" 2>/dev/null && printf x) || dest=
  dest=${dest%x}
  dest=${dest%"$nl"}
  if [ -z "$dest" ] || [ ! -e "$dest" ]; then skips="$skips$1: 指す先が無いか解決できない$nl"; return 0; fi
  case $dest in
    "$root") skips="$skips$1: repo の root$nl"; return 0 ;;
    "$root"/*) ;;
    *) skips="$skips$1: repo の外$nl"; return 0 ;;
  esac
  rel=${dest#"$root"/}
  case $rel in *[[:cntrl:]]*|*\"*|*\\*) skips="$skips$1: path を判定できない$nl"; return 0 ;; esac
  if [ -f "$dest" ]; then
    hit=$(git -c core.quotePath=false ls-files -- ":(literal)$rel" | grep -Fx -- "$rel")
  elif [ -d "$dest" ]; then
    git check-ignore -q --no-index -- "./$rel"
    [ $? -eq 1 ] || { skips="$skips$1: 読む対象でない$nl"; return 0; }
    hit=$(git ls-files -- ":(literal)$rel/" | head -n 1)
  else
    skips="$skips$1: 読めない種類の file$nl"; return 0
  fi
  [ -n "$hit" ] || hit=$(git ls-files --others --exclude-standard -- ":(literal)$rel" | head -n 1)
  if [ -n "$hit" ]; then reads="$reads$1 -> $rel$nl"; else skips="$skips$1: 読む対象でない$nl"; fi
}
for f in $entries; do
  case $f in \"*) skips="$skips$f: path を判定できない$nl"; continue ;; esac
  rest=$f p=
  while :; do
    case $rest in */*) ;; *) break ;; esac
    p=${p:+$p/}${rest%%/*}
    rest=${rest#*/}
    if [ -L "$p" ]; then classify "$p"; continue 2; fi
  done
  [ -L "$f" ] || continue
  classify "$f"
done
printf "## 読まない\n%s## 指す先で読む\n%s" "$skips" "$reads"
' sh '.'
```

- 見るのは、scope の下の tracked な entry と、ignore されていない untracked な entry です (`SKILL.md` 手順 1 で読む範囲)。
  symlink の指す先は `realpath` で解決するだけで、開きません (#989)。entry の途中の directory が symlink なら、その
  directory を symlink として出し、下の entry は見ません。tracked な directory が作業ツリーで symlink に置き換わったときも、
  ignore されていても、scope が file でも、この形で出ます。先頭が `:` の scope は `./` を付けて git に渡します。
- 「読まない」の各行は `<symlink の path>: <理由>`。理由は次の 6 つです。監査はこの path と、その下の path を開かず、報告の
  「対象範囲」の「見ていない範囲」に、この行の path と理由だけを書きます (指す先の path は書かない。repo の外の path は
  local の path でありうるため)。
  - repo の外: 指す先が repo の root の外にある。
  - repo の root: repo の root そのものを指す。
  - 読む対象でない: 指す先は repo の中だが、git の一覧 (tracked か、ignore されていない untracked) に無い。ignore された
    file と directory、`.git` の中、worktree の `.git` の file、submodule の中、大文字小文字だけが違う path がこれに当たります。
    directory を指すときは、中に tracked な file があっても、directory そのものが ignore されていればここに入ります。
  - 指す先が無いか解決できない: 指す先が無い、循環している、権限などで解決できない。
  - 読めない種類の file: 指す先が通常の file でも directory でもない (FIFO や device など)。
  - path を判定できない: entry の path か、指す先の path が、改行・`"`・`\`・制御文字を含む。git はこの形の entry を
    引用して出す (`"` で始まる行) ので、symlink かを判定せず、通常の file もここに出ます。引用のままの 1 行が 1 件です。
- 「指す先で読む」の各行は `<symlink の path> -> <repo 相対の指す先>`。監査は symlink を開かず、指す先が監査の範囲の
  中にあるときだけ、その path で通常どおり読みます。directory を指すときも symlink を経由して中を辿らず、範囲も広げません。
- repo の root と指す先は、どちらも実体の path (`pwd -P` と `realpath`) で比べます。指す先の path の末尾の改行も
  落とさずに受け取ります。git の一覧との照合は `:(literal)` で行い、pathspec の環境変数 (`GIT_LITERAL_PATHSPECS`・
  `GIT_GLOB_PATHSPECS`・`GIT_NOGLOB_PATHSPECS`・`GIT_ICASE_PATHSPECS`) を外してあるので、大文字小文字も区別します。
  tracked の一覧では、通常の file を指すときは一覧の path が指す先と同じときだけ、directory を指すときはその下の
  path が在るときだけ在ると見ます (index に残った同じ名前の directory や file の entry には一致させない)。その前に、index を見ない
  `git check-ignore --no-index` で、directory そのものが ignore の規則に当たらないことも見ます (index を見ると、中に
  tracked な file がある directory を ignore と見ない。実測)。`check-ignore` には `./` を付けた path を渡し、先頭が `:` の
  名前を pathspec の magic と読ませません。git が失敗したときは、一覧に在るとは見ません。
- symlink が無いときも、2 つの見出しだけを出して exit 0 で終わります。exit 2 (git 管理外、`realpath` が無い、repository
  を選ぶ git の環境変数がある、一覧を取る git が失敗した) のときは、報告の「対象範囲」に「下調べ 3: 未実施 (理由)」と書き、
  file を開く前に、その path と途中の directory が symlink でないことを `test -L` で見ます。symlink なら開かずに、
  「見ていない範囲」に path と理由を書きます。

## 見ていないもの (報告の「対象範囲」に書く)

- 下調べ 2 は、tracked な Markdown だけを見ます。code のコメント、他の形式の docs、untracked の file は見ません。
- 次の形は取りこぼします: `:` を含む file 名、空白や括弧を含む参照 (括弧を含む link は途中で
  切れた path にならないよう、候補から外す)、angle bracket で囲んだ link、改行をまたぐ link。
- 参照先の存在だけを見ます。参照先の内容が記述と合っているか (anchor の見出しが在るかを含む) は
  docs の観点が読んで判断します。存在は `test -e` で見るので、参照先が symlink なら指す先が在るかは見ますが、
  中身は読みません。
