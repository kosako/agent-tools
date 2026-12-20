#!/bin/sh
# personal-repo-audit の PRESCAN.md の下調べ 2 (docs の壊れた path の参照) と下調べ 3 (symlink の一覧) の self-test。
# - PRESCAN.md の節ごとに sh の code block を 1 つ切り出し (次の節の block を拾わない)、temp repo で実際に走らせる。
# - 下調べ 2: scope が directory ならその下の Markdown を、file ならその file だけを見る (#419)。index の内容を読み、
#   symlink と、symlink に置き換わった directory の下の file を辿らない (#989)。git の設定と GIT_LITERAL_PATHSPECS で
#   出力が変わらない。
# - 下調べ 3: tracked と ignore されていない untracked の symlink を、6 つの理由の「読まない」と「指す先で読む」に分け、
#   repo の外の path を出さない (#989)。git 管理外・realpath が無い・repository を選ぶ git の環境変数・一覧の失敗で exit 2。
# 引数で repo-audit の skill の directory を差し替えられる (変異での確認用)。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
skill_dir=${1:-"$script_dir/../../shared/skills/personal-repo-audit"}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 節ごとに sh の block を 1 つだけ切り出し、末尾の scope の引数 ('.') を位置引数に差し替える。
ruby - "$skill_dir/PRESCAN.md" "$tmp" <<'RUBY'
src, out = ARGV
text = File.read(src)
[["## 2. docs の壊れた path の参照", "prescan2.sh"], ["## 3. symlink の一覧", "prescan3.sh"]].each do |heading, name|
  sec = text[/^#{Regexp.escape(heading)}\n(.*?)(?=^## |\z)/m, 1]
  abort "PRESCAN.md に「#{heading}」の節が無い" unless sec
  blocks = sec.scan(/^```sh\n(.*?)^```/m).flatten
  abort "「#{heading}」の節の sh の block が 1 つでない (#{blocks.size} 個)" unless blocks.size == 1
  block = blocks.first.rstrip
  tail = %q{' sh '.'}
  abort "「#{heading}」の block の末尾が「#{tail}」でない (scope の引数を差し替えられない)" unless block.end_with?(tail)
  File.write(File.join(out, name), block.delete_suffix(tail) + %q{' sh "$1"} + "\n")
end
RUBY

# 実 git config (global の hooksPath を含む) と GIT_* の環境変数に触れない。
isolate_git_fixture_env "$tmp"
git config --file "$GIT_CONFIG_GLOBAL" protocol.file.allow always

outside="$tmp/outside"
mkdir -p "$outside/dir"
printf '[外だけの壊れた link](outside-only-missing.md)\n' > "$outside/secret.md"
printf '[外の dir の壊れた link](outside-dir-missing.md)\n' > "$outside/dir/c.md"
# 置き換わった directory の下と同じ名前の file を外に置く (末尾の entry だけを見ると、通常の file として読めてしまう)。
printf 'outside s\n' > "$outside/dir/s.md"
printf 'outside h\n' > "$outside/dir/h.md"
nl='
'
outside_real=$(CDPATH= cd -P -- "$outside" && pwd -P)

# ======== 下調べ 2 ========
repo="$tmp/repo"
git init -q --template="$git_template_dir" "$repo"
mkdir -p "$repo/docs" "$repo/lib"
printf '# a\n\n[壊れた link](missing.md)\n' > "$repo/docs/a.md"
printf '# b\n\n[正しい link](a.md)\n' > "$repo/docs/b.md"
printf '[x](m1.md) [y](m2.md)\n`docs/nothing.md`\n' > "$repo/docs/日本語.md"
printf '[z](index-only-missing.md)\n' > "$repo/lib/c.md"
printf '# none\n' > "$repo/docs/none.md"
# 先頭が : の directory と、: を外した名前の別の directory。
mkdir -p "$repo/:dd" "$repo/dd"
printf '# colon\n' > "$repo/:dd/x.md"
printf '[w](wrong-dir-missing.md)\n' > "$repo/dd/y.md"
mkdir -p "$repo/docs/deep"
printf '[d](deep-missing.md)\n' > "$repo/docs/deep/d.md"
ln -s "$outside/secret.md" "$repo/docs/abs.md"
ln -s ../../outside/secret.md "$repo/docs/rel.md"
sub="$tmp/subsrc"
git init -q --template="$git_template_dir" "$sub"
printf '[q](sub-missing.md)\n' > "$sub/s.md"
git -C "$sub" add s.md
commit_git_fixture "$sub" sub
git -C "$repo" add docs lib dd ":(literal):dd"
git -C "$repo" submodule add -q "$sub" docs/sub
# 大文字小文字だけが違う docs/A.md を index にだけ置く (作業ツリーに作らないので、大文字小文字を区別しない file system でも置ける)。
icase_blob=$(printf '[i](icase-missing.md)\n' | git -C "$repo" hash-object -w --stdin)
git -C "$repo" update-index --add --cacheinfo "100644,$icase_blob,docs/A.md"
commit_git_fixture "$repo" fixture
# commit の後に作る: 壊れた link を持つ untracked の Markdown。
printf '[u](untracked-missing.md)\n' > "$repo/docs/untracked.md"

run2() {
  (cd "$repo" && sh "$tmp/prescan2.sh" "$1") > "$tmp/out" 2>&1 || fail "prescan 2 exited non-zero for scope $1: $(cat "$tmp/out")"
}

# --- case 1: directory の scope は、その下の壊れた link を出す ---
run2 docs
grep -q '^docs/a.md:3: missing.md$' "$tmp/out" || fail "directory scope did not report the broken link: $(cat "$tmp/out")"

# --- case 2: file の scope でも、その file の壊れた link を出す (#419) ---
run2 docs/a.md
grep -q '^docs/a.md:3: missing.md$' "$tmp/out" || fail "file scope did not report the broken link (pathspec treated the file as a directory?): $(cat "$tmp/out")"

# --- case 3: 壊れた link の無い file の scope は候補 0 件、別の file の候補を出さない ---
run2 docs/b.md
if grep -v '^## ' "$tmp/out" | grep -q .; then
  fail "file scope reported candidates outside the file: $(cat "$tmp/out")"
fi

# --- case 3b: link も backtick も無い file は候補 0 件で正常に終わる。untracked の Markdown は読まない ---
run2 docs/none.md
printf '%s\n' '## link' '## backtick' > "$tmp/expected2"
diff "$tmp/expected2" "$tmp/out" > "$tmp/diff" || fail "prescan 2 printed candidates for a file without matches: $(cat "$tmp/diff")"
run2 docs
if grep -q 'untracked-missing' "$tmp/out"; then
  fail "prescan 2 read an untracked Markdown file: $(cat "$tmp/out")"
fi

# --- case 3c: 先頭が : の directory の scope で、: を外した名前の別の directory を見ない ---
run2 :dd
printf '%s\n' '## link' '## backtick' > "$tmp/expected2"
diff "$tmp/expected2" "$tmp/out" > "$tmp/diff" || fail "prescan 2 read another directory for a scope starting with a colon: $(cat "$tmp/diff")"

# --- case 4: tracked な Markdown の symlink (絶対と相対) を辿らず、repo の外の file の link を候補にしない (#989) ---
run2 docs
if grep -q 'outside-only-missing\|^docs/abs.md:\|^docs/rel.md:' "$tmp/out"; then
  fail "prescan 2 read through a symlink to a file outside the repo: $(cat "$tmp/out")"
fi

# --- case 5: symlink でない file の候補は今の形のまま (非 ASCII の名前、1 行に 2 つの一致、backtick) ---
run2 docs
printf '%s\n' '## link' 'docs/A.md:1: icase-missing.md' 'docs/a.md:3: missing.md' 'docs/deep/d.md:1: deep-missing.md' \
  'docs/日本語.md:1: m1.md' 'docs/日本語.md:1: m2.md' \
  '## backtick' 'docs/日本語.md:2: docs/nothing.md' > "$tmp/expected2"
diff "$tmp/expected2" "$tmp/out" > "$tmp/diff" || fail "prescan 2 output changed for regular files: $(cat "$tmp/diff")"

# --- case 6: git の設定 (色・列の番号・submodule.recurse・quotePath) と pathspec の環境変数で出力が変わらない ---
noisy="$tmp/gitconfig-noisy"
cp "$GIT_CONFIG_GLOBAL" "$noisy"
git config --file "$noisy" color.ui always
git config --file "$noisy" color.grep always
git config --file "$noisy" grep.column true
git config --file "$noisy" submodule.recurse true
git config --file "$noisy" core.quotePath true
(GIT_CONFIG_GLOBAL=$noisy; export GIT_CONFIG_GLOBAL
 cd "$repo" && sh "$tmp/prescan2.sh" docs) > "$tmp/out" 2>&1 || fail "prescan 2 exited non-zero under a noisy git config: $(cat "$tmp/out")"
diff "$tmp/expected2" "$tmp/out" > "$tmp/diff" || fail "prescan 2 output depends on git config: $(cat "$tmp/diff")"
for var in GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS; do
  (eval "$var=1; export $var"; cd "$repo" && sh "$tmp/prescan2.sh" docs) > "$tmp/out" 2>&1 || fail "prescan 2 exited non-zero with $var: $(cat "$tmp/out")"
  diff "$tmp/expected2" "$tmp/out" > "$tmp/diff" || fail "prescan 2 output depends on $var: $(cat "$tmp/diff")"
done
# GIT_ICASE_PATHSPECS は、file の scope で、大文字小文字だけが違う docs/A.md を拾わないことで見る。
printf '%s\n' '## link' 'docs/a.md:3: missing.md' '## backtick' > "$tmp/expected2a"
(GIT_ICASE_PATHSPECS=1; export GIT_ICASE_PATHSPECS; cd "$repo" && sh "$tmp/prescan2.sh" docs/a.md) > "$tmp/out" 2>&1 || fail "prescan 2 exited non-zero with GIT_ICASE_PATHSPECS: $(cat "$tmp/out")"
diff "$tmp/expected2a" "$tmp/out" > "$tmp/diff" || fail "prescan 2 output depends on GIT_ICASE_PATHSPECS: $(cat "$tmp/diff")"

# --- case 7: tracked な directory が作業ツリーで外向きの symlink に置き換わっても、外の file を読まず index の内容を見る ---
mv "$repo/lib" "$tmp/lib.moved"
ln -s "$outside/dir" "$repo/lib"
run2 lib
grep -q '^lib/c.md:1: index-only-missing.md$' "$tmp/out" || fail "prescan 2 did not read the index content under a replaced directory: $(cat "$tmp/out")"
if grep -q 'outside-dir-missing' "$tmp/out"; then
  fail "prescan 2 read a file through a directory replaced by a symlink: $(cat "$tmp/out")"
fi

# --- case 8: stage していない変更は読まない (index の内容を見る) ---
printf '# b\n\n[正しい link](a.md)\n[n](unstaged-missing.md)\n' > "$repo/docs/b.md"
run2 docs/b.md
if grep -q 'unstaged-missing' "$tmp/out"; then
  fail "prescan 2 read the work tree instead of the index: $(cat "$tmp/out")"
fi
printf '# b\n\n[正しい link](a.md)\n' > "$repo/docs/b.md"

# ======== 下調べ 3 ========
r3="$tmp/repo3"
git init -q --template="$git_template_dir" "$r3"
mkdir -p "$r3/docs" "$r3/real" "$r3/links" "$r3/build" "$r3/ignored-dir" "$r3/extra" "$r3/swap" "$r3/glob" "$r3/un" "$r3/hidden" "$r3/hfile" "$r3/:colon" "$r3/:sc/swap" "$r3/sc"
printf '.env\nignored-dir/\nbuild/\nglob/a\\[1\\].md\nextra/u\\[x\\].md\nhidden\nlocal.env\nzlink\n/hfile\n:colon\ndswap/*.log\n' > "$r3/.gitignore"
printf 'a\n' > "$r3/docs/a.md"
printf 'r\n' > "$r3/real/r.md"
printf 'k\n' > "$r3/build/keep.txt"
printf 's\n' > "$r3/swap/s.md"
printf 'g\n' > "$r3/glob/a1.md"
printf 'w\n' > "$r3/w*"
printf 'z\n' > "$r3/z*"
printf 'h\n' > "$r3/hidden/h.md"
printf 'hf\n' > "$r3/hfile/h.md"
printf 'c\n' > "$r3/:colon/keep.txt"
printf 'd\n' > "$r3/dswap"
printf 'sc\n' > "$r3/:sc/swap/s.md"
printf 'sc plain\n' > "$r3/sc/plain.md"
printf 'jp\n' > "$r3/real/日本.md"
printf 'magic\n' > "$r3/:(icase)q.md"
printf 'nl\n' > "$r3/real/a${nl}b.md"
printf 'trail\n' > "$r3/real/trail"
printf 'trail nl\n' > "$r3/real/trail${nl}"
printf 'quote\n' > "$r3/real/q\"t.md"
ln -s "$outside/secret.md" "$r3/links/abs-out"
ln -s ../../outside/secret.md "$r3/links/rel-out"
ln -s rel-out "$r3/links/chain"
ln -s nothing-here "$r3/links/dangling"
ln -s .. "$r3/links/self"
ln -s ../.git/config "$r3/links/gitcfg"
ln -s ../real/r.md "$r3/links/in-file"
ln -s ../real "$r3/links/in-dir"
ln -s "$r3/real/r.md" "$r3/links/abs-in"
ln -s ../real/r.md "$r3/links/sp ace"
ln -s ../real/r.md "$r3/links/we\"ird"
ln -s ../build/keep.txt "$r3/links/tracked-ignored"
ln -s ../.env "$r3/links/env"
ln -s ../ignored-dir "$r3/links/ign-dir"
ln -s ../extra/u.md "$r3/links/untracked-src"
ln -s loop2 "$r3/links/loop1"
ln -s loop1 "$r3/links/loop2"
ln -s ../fifo "$r3/links/fifo"
ln -s ../nested/n.md "$r3/links/nested"
ln -s "../glob/a[1].md" "$r3/links/glob"
ln -s "../extra/u[x].md" "$r3/links/glob2"
ln -s ../real/r.md "$r3/links/日本語"
ln -s ../.GIT/config "$r3/links/case"
ln -s ../outside/secret.md "$r3/wlink"
ln -s ../build "$r3/links/build-dir"
ln -s ../real/local.env "$r3/links/icase"
ln -s "../real/a${nl}b.md" "$r3/links/to-nl"
ln -s "../real/trail${nl}" "$r3/links/to-trail"
ln -s "../real/q\"t.md" "$r3/links/to-quote"
ln -s ../real/r.md "$r3/links/nl${nl}name"
ln -s ../hfile "$r3/links/hfile"
ln -s ../:colon "$r3/links/colon"
ln -s ../dswap "$r3/links/dswap"
ln -s ../real/日本.md "$r3/links/to-jp"
ln -s "../:(icase)q.md" "$r3/links/magic"
ln -s "../:(icase)u.md" "$r3/links/magic-u"
git -C "$r3" add .gitignore docs real swap glob links "w*" wlink "z*" dswap ":(literal):(icase)q.md" ":(literal):sc" sc
git -C "$r3" add -f build/keep.txt hidden/h.md hfile/h.md ":(literal):colon/keep.txt"
# 大文字小文字だけが違う real/LOCAL.ENV を index にだけ置く。ignore された real/local.env を指す link の照合に使う。
icase_blob=$(printf 'tracked\n' | git -C "$r3" hash-object -w --stdin)
git -C "$r3" update-index --add --cacheinfo "100644,$icase_blob,real/LOCAL.ENV"
commit_git_fixture "$r3" fixture
# commit の後に作る: ignore された file と directory、ignore されていない untracked、FIFO、入れ子の repo、
# untracked の directory の中の外向きの link、作業ツリーで symlink に置き換わった tracked な directory。
printf 'SECRET=1\n' > "$r3/.env"
printf 'x\n' > "$r3/ignored-dir/x"
printf 'ignored\n' > "$r3/glob/a[1].md"
printf 'u\n' > "$r3/extra/u.md"
# 先頭が : の名前は、:(literal) が無いと pathspec の magic と読まれる (tracked と untracked の両方)。
printf 'magic u\n' > "$r3/:(icase)u.md"
printf 'ux\n' > "$r3/extra/ux.md"
printf 'ignored\n' > "$r3/extra/u[x].md"
mkfifo "$r3/fifo"
git init -q --template="$git_template_dir" "$r3/nested"
printf 'n\n' > "$r3/nested/n.md"
ln -s ../../outside/secret.md "$r3/un/out"
mv "$r3/swap" "$tmp/swap.moved"
ln -s "$outside/dir" "$r3/swap"
mv "$r3/hidden" "$tmp/hidden.moved"
ln -s "$outside/dir" "$r3/hidden"
printf 'ignored local\n' > "$r3/real/local.env"
# ignore された symlink。一覧に無いので出ない (entry の名前 z* を glob として展開すると拾ってしまう)。
ln -s ../outside/secret.md "$r3/zlink"
# index に directory の entry (hfile/h.md) を残したまま、ignore された通常の file に置き換える。
mv "$r3/hfile" "$tmp/hfile.moved"
printf 'ignored file\n' > "$r3/hfile"
# tracked な file (dswap) を、ignore された file だけを持つ directory に置き換える。
mv "$r3/:sc/swap" "$tmp/sc-swap.moved"
ln -s "$outside/dir" "$r3/:sc/swap"
rm "$r3/dswap"
mkdir "$r3/dswap"
printf 'log\n' > "$r3/dswap/x.log"

run3() {
  (cd "$r3" && sh "$tmp/prescan3.sh" "$1") > "$tmp/out" 2> "$tmp/err" || fail "prescan 3 exited non-zero for scope $1: $(cat "$tmp/out" "$tmp/err")"
  [ ! -s "$tmp/err" ] || fail "prescan 3 wrote to stderr for scope $1: $(cat "$tmp/err")"
}
# 節の本文を取り出す (見出しの行を除く)。
section3() {
  # 見出しは byte で比べる (en_US.UTF-8 などの locale の照合順では、日本語の 2 つの見出しが等しいと見なされる。実測)。
  LC_ALL=C awk -v h="$1" '/^## /{on = ($0 == h); next} on' "$tmp/out"
}

# --- case 9: 区分ごとの期待の集合 (大文字小文字の file system で結果が分かれる links/case は case 10 で見る) ---
run3 .
grep -c '^## ' "$tmp/out" | grep -qx 2 || fail "prescan 3 did not print exactly the two headings: $(cat "$tmp/out")"
head -n 1 "$tmp/out" | grep -qx '## 読まない' || fail "prescan 3 did not start with the skip heading: $(cat "$tmp/out")"
section3 '## 読まない' | grep -v '^links/case: ' | LC_ALL=C sort > "$tmp/skips"
printf '%s\n' \
  'links/abs-out: repo の外' \
  'links/rel-out: repo の外' \
  'links/chain: repo の外' \
  'links/dangling: 指す先が無いか解決できない' \
  'links/self: repo の root' \
  'links/gitcfg: 読む対象でない' \
  '"links/we\"ird": path を判定できない' \
  'links/env: 読む対象でない' \
  'links/ign-dir: 読む対象でない' \
  'links/loop1: 指す先が無いか解決できない' \
  'links/loop2: 指す先が無いか解決できない' \
  'links/fifo: 読めない種類の file' \
  'links/nested: 読む対象でない' \
  'links/glob: 読む対象でない' \
  'links/glob2: 読む対象でない' \
  'un/out: repo の外' \
  'swap: repo の外' \
  'hidden: repo の外' \
  ':sc/swap: repo の外' \
  'links/build-dir: 読む対象でない' \
  'links/hfile: 読む対象でない' \
  'links/colon: 読む対象でない' \
  'links/dswap: 読む対象でない' \
  'links/icase: 読む対象でない' \
  'links/to-nl: path を判定できない' \
  'links/to-trail: path を判定できない' \
  'links/to-quote: path を判定できない' \
  '"links/nl\nname": path を判定できない' \
  '"real/a\nb.md": path を判定できない' \
  '"real/trail\n": path を判定できない' \
  '"real/q\"t.md": path を判定できない' \
  'wlink: repo の外' | LC_ALL=C sort > "$tmp/skips.expected"
diff "$tmp/skips.expected" "$tmp/skips" > "$tmp/diff" || fail "prescan 3 skip list differs: $(cat "$tmp/diff")"
section3 '## 指す先で読む' | LC_ALL=C sort > "$tmp/reads"
printf '%s\n' \
  'links/abs-in -> real/r.md' \
  'links/in-dir -> real' \
  'links/in-file -> real/r.md' \
  'links/sp ace -> real/r.md' \
  'links/tracked-ignored -> build/keep.txt' \
  'links/untracked-src -> extra/u.md' \
  'links/日本語 -> real/r.md' \
  'links/to-jp -> real/日本.md' \
  'links/magic -> :(icase)q.md' \
  'links/magic-u -> :(icase)u.md' | LC_ALL=C sort > "$tmp/reads.expected"
diff "$tmp/reads.expected" "$tmp/reads" > "$tmp/diff" || fail "prescan 3 read list differs: $(cat "$tmp/diff")"

# --- case 9b: pathspec の 4 つの環境変数があっても、照合の :(literal)・大文字小文字の区別・check-ignore が効く ---
cp "$tmp/out" "$tmp/out9"
for var in GIT_LITERAL_PATHSPECS GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS; do
  (eval "$var=1; export $var"; cd "$r3" && sh "$tmp/prescan3.sh" .) > "$tmp/out" 2> "$tmp/err" || fail "prescan 3 failed with $var: $(cat "$tmp/out" "$tmp/err")"
  [ ! -s "$tmp/err" ] || fail "prescan 3 wrote to stderr with $var: $(cat "$tmp/err")"
  diff "$tmp/out9" "$tmp/out" > "$tmp/diff" || fail "prescan 3 output depends on $var: $(cat "$tmp/diff")"
done
cp "$tmp/out9" "$tmp/out"

# --- case 10: 大文字小文字だけが違う .GIT を指す link は読まない (理由は file system で分かれる) ---
case_lines=$(section3 '## 読まない' | grep -c '^links/case: \(読む対象でない\|指す先が無いか解決できない\)$' || true)
[ "$case_lines" = 1 ] || fail "prescan 3 did not skip the case-different .GIT link: $(cat "$tmp/out")"

# --- case 11: repo の外の path も、tmp の path も出さない ---
if grep -qF "$outside" "$tmp/out" || grep -qF "$outside_real" "$tmp/out" || grep -qF "$tmp" "$tmp/out"; then
  fail "prescan 3 printed an absolute path: $(cat "$tmp/out")"
fi

# --- case 12: scope の下だけを見る。symlink が無い scope は見出しだけ。file の scope でも途中の symlink を出す ---
run3 :sc
printf '%s\n' '## 読まない' ':sc/swap: repo の外' '## 指す先で読む' > "$tmp/expected3"
diff "$tmp/expected3" "$tmp/out" > "$tmp/diff" || fail "prescan 3 missed a symlink under a scope starting with a colon: $(cat "$tmp/diff")"
run3 swap/s.md
printf '%s\n' '## 読まない' 'swap: repo の外' '## 指す先で読む' > "$tmp/expected3"
diff "$tmp/expected3" "$tmp/out" > "$tmp/diff" || fail "prescan 3 missed a replaced parent directory for a file scope: $(cat "$tmp/diff")"
run3 un
printf '%s\n' '## 読まない' 'un/out: repo の外' '## 指す先で読む' > "$tmp/expected3"
diff "$tmp/expected3" "$tmp/out" > "$tmp/diff" || fail "prescan 3 did not limit itself to the scope: $(cat "$tmp/diff")"
run3 docs
printf '%s\n' '## 読まない' '## 指す先で読む' > "$tmp/expected3"
diff "$tmp/expected3" "$tmp/out" > "$tmp/diff" || fail "prescan 3 printed entries for a scope without symlinks: $(cat "$tmp/diff")"

# --- case 13: realpath が最後の要素の無い path を返しても (GNU の既定)、指す先が無いものは読まない ---
fakebin="$tmp/fakebin"
mkdir -p "$fakebin"
real_realpath=$(command -v realpath) || fail "realpath が無い (この test は realpath を前提にする)"
cat > "$fakebin/realpath" <<EOF
#!/bin/sh
for a; do last=\$a; done
case \$last in
  links/dangling) printf '%s\n' "\$(pwd -P)/links/nothing-here" ;;
  *) exec $(shq "$real_realpath") "\$@" ;;
esac
EOF
chmod +x "$fakebin/realpath"
(PATH="$fakebin:$PATH"; export PATH; cd "$r3" && sh "$tmp/prescan3.sh" links) > "$tmp/out" 2> "$tmp/err" || fail "prescan 3 failed with a GNU-like realpath: $(cat "$tmp/out" "$tmp/err")"
section3 '## 読まない' | grep -qx 'links/dangling: 指す先が無いか解決できない' || fail "prescan 3 trusted realpath for a missing target: $(cat "$tmp/out")"
if section3 '## 指す先で読む' | grep -q '^links/dangling '; then
  fail "prescan 3 listed a missing target as readable: $(cat "$tmp/out")"
fi

# --- case 14: exit 2 (git 管理外、repository を選ぶ git の環境変数、realpath が無い、一覧を取れない) ---
expect_exit2() {
  [ "$1" -eq 2 ] || fail "$2: expected exit 2, got $1: $(cat "$tmp/out" "$tmp/err")"
  [ ! -s "$tmp/out" ] || fail "$2: printed to stdout on exit 2: $(cat "$tmp/out")"
}
plain="$tmp/plain"
mkdir -p "$plain"
rc=0
(GIT_CEILING_DIRECTORIES=$tmp; export GIT_CEILING_DIRECTORIES; cd "$plain" && sh "$tmp/prescan3.sh" .) > "$tmp/out" 2> "$tmp/err" || rc=$?
expect_exit2 "$rc" "outside a git repo"
for var in GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE; do
  rc=0
  (eval "$var=; export $var"; cd "$r3" && sh "$tmp/prescan3.sh" .) > "$tmp/out" 2> "$tmp/err" || rc=$?
  expect_exit2 "$rc" "$var set (empty)"
done
nobin="$tmp/nobin"
mkdir -p "$nobin"
ln -s "$(command -v git)" "$nobin/git"
ln -s "$(command -v head)" "$nobin/head"
ln -s /bin/sh "$nobin/sh"
rc=0
(PATH=$nobin; export PATH; cd "$r3" && /bin/sh "$tmp/prescan3.sh" .) > "$tmp/out" 2> "$tmp/err" || rc=$?
expect_exit2 "$rc" "realpath missing"
grep -q 'realpath' "$tmp/err" || fail "realpath missing: stderr does not name realpath: $(cat "$tmp/err")"
bad="$tmp/bad"
git init -q --template="$git_template_dir" "$bad"
printf 'x\n' > "$bad/x"
git -C "$bad" add x
commit_git_fixture "$bad" bad
printf 'not an index' > "$bad/.git/index"
rc=0
(cd "$bad" && sh "$tmp/prescan3.sh" .) > "$tmp/out" 2> "$tmp/err" || rc=$?
expect_exit2 "$rc" "corrupt index"

echo "ok: repo-audit-prescan"
