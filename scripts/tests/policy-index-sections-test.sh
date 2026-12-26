#!/bin/sh
# personal-production-rail の索引 (references/policy-index.md) の節の案内が、参照先の本文の見出しに
# 着くことを検査する (#217)。本文は vendored のまま変えず、索引から読む節を案内する方式なので、
# re-import で見出しが変わると案内だけが古くなる。それをここで止める。
# - エントリ (## エントリ の下の ### 見出し) ごとに `**file**` と `**sections(読む節)**` の行がある。
# - sections の行の「」で囲んだ名前は、file の見出し (## / ### …) の名前とちょうど 1 つ一致する。
# - 300 行を超える file の sections には、名前を 1 つ以上挙げる (全体を読ませない)。行は改行の数ではなく
#   行の数で数える (末尾に改行の無い最後の行も 1 行)。300 行 / 301 行 × 末尾の改行の有無の fixture で、
#   この境界を毎回確かめる。
# - review の項の sections が「review は「…」「…」を必ず読む。」の 1 文で始まり、その並びに指摘の対象の範囲を決める 4 節が入っている
#   (#1044)。1 つでも外すか再レビューの並びへ移したとき、この文に条件を書き足したときに落ちることを、索引の copy で確かめる。
#   見るのはこの 1 文だけで、後の文が打ち消していないかは見ない (review で見る)。
# 文言と構造の検知で、agent が節から読むことの保証ではない。節・見出し・項目・code span の取り方は lib/markdown_units.rb が持つ
# (#685。fence の中の見出しの形の行は見出しに数えず、名前は空白を除いて比べる)。
# 引数で skill の directory を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

skill_dir=${1:-"$script_dir/../../shared/skills/personal-production-rail"}

# skill の directory の索引を検査する。問題があれば stderr に理由を出して 0 以外で終わる。
# 使い方: check_index <skill の directory> [scope]  (scope を渡すと、review の項の 4 節も見る)
check_index() {
  ruby -r"$script_dir/lib/markdown_units" - "$@" <<'RUBY'
# encoding: UTF-8
MU = MarkdownUnits
refs = File.join(ARGV.fetch(0), "references")
index_path = File.join(refs, "policy-index.md")
abort "FAIL: policy-index-sections\n  policy-index.md が無い: #{index_path}" unless File.file?(index_path)

LONG_LINES = 300
SECTIONS_KEY = "**sections(読む節)**".freeze

body = MU.section(File.read(index_path, encoding: "UTF-8"), "## エントリ")
abort "FAIL: policy-index-sections\n  「## エントリ」の節が無い" if body.nil?

# ### 見出しごとにエントリへ分ける (出てくる位置の順。同じ名前のエントリも、それぞれの本文で検査する)。
entries = MU.sections(body, 3)

# "- **key**: …" の項目 (字下げした続きの行を含む)。
def bullet(entry, key)
  MU.items(entry).find { |item| MU.squash(item).start_with?(MU.squash("- #{key}")) }
end

# 「」で囲んだ名前の列 (入れ子は無い前提で、開きと閉じの対を順に取る)。
def bracketed(text)
  out = []
  at = 0
  while (open = text.index("「", at)) && (close = text.index("」", open + 1))
    out << text[(open + 1)...close]
    at = close + 1
  end
  out
end

errors = []
errors << "エントリが 1 つも無い" if entries.empty?
entries.each do |name, entry|
  file_line = bullet(entry, "**file**")
  rel = file_line && MU.code_spans(file_line).first
  if rel.nil?
    errors << "#{name}: **file** の行が無い"
    next
  end
  path = File.join(refs, rel)
  unless File.file?(path)
    errors << "#{name}: file が無い: #{rel}"
    next
  end
  sections = bullet(entry, SECTIONS_KEY)
  if sections.nil?
    errors << "#{name}: #{SECTIONS_KEY} の行が無い"
    next
  end
  text = File.read(path, encoding: "UTF-8")
  # 見出し (## から ######) の名前。fence の中の見出しの形の行は数えない。名前は空白を除いて比べる。
  headings = MU.headings(text).select { |level, _| (2..6).cover?(level) }.map { |_, title| MU.squash(title) }
  names = bracketed(sections.gsub("\n", " "))
  # 改行の数ではなく行の数 (末尾に改行の無い最後の行も 1 行と数える)。
  if names.empty? && text.each_line.count > LONG_LINES
    errors << "#{name}: #{rel} は #{LONG_LINES} 行を超えるのに sections に節の名前が無い"
  end
  names.uniq.each do |n|
    hits = headings.count(MU.squash(n))
    errors << "#{name}: 「#{n}」は #{rel} の見出しに無い" if hits.zero?
    errors << "#{name}: 「#{n}」は #{rel} の見出しに #{hits} 個ある (どの節か決まらない)" if hits > 1
  end
end

# 指摘の対象の範囲を決める節 (#1044)。通常の review で、差分の中身に関わらず読む。
SCOPE_SECTIONS = ["入力・状態の適用範囲", "値を決める主体と信頼境界", "並行処理と量", "指摘の前提"].freeze
if ARGV[1] == "scope"
  review = entries.select { |name, _| MU.squash(name) == "review" }.map { |_, entry| bullet(entry, SECTIONS_KEY) }.compact
  # 項目の頭から句点までを 1 つの文として受ける。文の中のどこに条件を書き足しても、この形から外れて落ちる。
  form = /\A#{Regexp.escape(MU.squash("- #{SECTIONS_KEY}"))}:?reviewは((?:「[^」]*」)+)を必ず読む。/
  always = review.length == 1 ? MU.squash(review.first)[form, 1] : nil
  if always.nil?
    errors << "review: 通常の review で読む節の並びが、決まった文 (review は「…」「…」を必ず読む。) でない"
  else
    (SCOPE_SECTIONS - bracketed(always)).each { |n| errors << "review: 通常の review で読む節に「#{n}」が無い" }
  end
end

abort "FAIL: policy-index-sections\n  " + errors.join("\n  ") unless errors.empty?
puts "ok: policy-index-sections (#{entries.length} entries)"
RUBY
}

check_index "$skill_dir" scope

# ---- 行数の境界 -------------------------------------------------------------------------
# sections に節の名前が無い entry 1 つと、n 行の参照先 long.md を持つ skill の directory で、
# 300 行は通り、301 行は落ちることを、末尾の改行の有無の両方で確かめる。
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 使い方: boundary <行数> <nl|nonl> <pass|fail>  (nl は末尾に改行を付け、nonl は付けない)
boundary() {
  b_dir="$tmp/$1-$2"
  b_file="$b_dir/references/long.md"
  mkdir -p "$b_dir/references"
  cat > "$b_dir/references/policy-index.md" <<'MD'
# fixture

## エントリ

### long

- **file**: `long.md`
- **sections(読む節)**: 全体を読む。
MD
  ruby -e 'n = Integer(ARGV[0]); s = (1..n).map { |i| "line #{i}" }.join("\n"); s += "\n" if ARGV[1] == "nl"; print s' \
    "$1" "$2" > "$b_file"
  # fixture の形を別の道具で確かめる (wc -l は改行の数、tail -c 1 は最後の byte)。
  b_newlines=$(wc -l < "$b_file" | tr -d ' ')
  b_last=$(tail -c 1 "$b_file" | od -An -tx1 | tr -d ' \n')
  case $2 in
    nl) [ "$b_newlines" -eq "$1" ] && [ "$b_last" = 0a ] || fail "fixture $1-$2 の形が違う (改行 $b_newlines 個、最後の byte $b_last)" ;;
    nonl) [ "$b_newlines" -eq $(($1 - 1)) ] && [ "$b_last" != 0a ] || fail "fixture $1-$2 の形が違う (改行 $b_newlines 個、最後の byte $b_last)" ;;
  esac

  if check_index "$b_dir" > "$tmp/out" 2> "$tmp/err"; then b_rc=0; else b_rc=$?; fi
  case $3 in
    pass)
      [ "$b_rc" -eq 0 ] || fail "$1 行 ($2) の参照先は sections に名前が無くても通るはず: $(cat "$tmp/err")"
      grep -qF "ok: policy-index-sections (1 entries)" "$tmp/out" || fail "$1 行 ($2) の検査が ok を出さない"
      ;;
    fail)
      [ "$b_rc" -ne 0 ] || fail "$1 行 ($2) の参照先は sections に名前が無いと落ちるはず"
      grep -qF "long: long.md は 300 行を超えるのに sections に節の名前が無い" "$tmp/err" ||
        fail "$1 行 ($2) の落ち方が違う: $(cat "$tmp/err")"
      ;;
  esac
}

boundary 300 nl pass
boundary 300 nonl pass
boundary 301 nl fail
boundary 301 nonl fail
echo "ok: policy-index-sections の行数の境界 (4 cases)"

# ---- 指摘の対象の範囲を決める 4 節 (#1044) ------------------------------------------------
# 索引の copy から 1 節ずつ外した形 (drop) と、再レビューの並びへ移した形 (move) が、その節の名前を挙げて落ちることを確かめる。
# 並びの前 (lead)・途中 (cond)・直後 (tail) に条件を書き足した形は、文の形で落ちる。書き換えるのは、review の項の「必ず読む」の
# 1 文だけ (move はその後の再レビューの並びも)。
scope_case() { # $1=drop|move|lead|cond|tail $2=節の名前 $3=期待する文言
  c_dir="$tmp/scope"
  rm -rf "$c_dir"
  mkdir -p "$c_dir"
  cp -R "$skill_dir/references" "$c_dir/references"
  ruby - "$c_dir/references/policy-index.md" "$1" "$2" <<'RUBY'
# encoding: UTF-8
path, how, name = ARGV.map { |a| a.dup.force_encoding(Encoding::UTF_8) }
text = File.read(path, encoding: "UTF-8")
# review の項を、「必ず読む」の文より前・その文・後ろの 3 つに分ける。
m = text.match(/(?<=^### review\n)(.*?)(review\s*は[^。]*を\s*必ず読む。)(.*?)(?=^### )/m) or abort "review の項に「必ず読む」の文が無い"
before, line, after = m.captures
once = lambda do |part, old, new|
  abort "#{old} が 1 つでない" unless part.scan(old).length == 1
  part.sub(old) { new }
end
line = once.call(line, "「#{name}」", "") if %w[drop move].include?(how)
case how
when "move" then after = once.call(after, "再レビューは", "再レビューは「#{name}」")
when "lead" then line = "コード変更を含む " + line
when "cond" then line = once.call(line, "「#{name}」", "、当たる処理があれば「#{name}」")
when "tail" then line = once.call(line, /を\s*必ず読む。/, "を、コード変更を含むときは必ず読む。")
end
File.write(path, m.pre_match + before + line + after + m.post_match)
RUBY
  if check_index "$c_dir" scope > "$tmp/out" 2> "$tmp/err"; then fail "索引の「$2」の $1 で落ちない"; fi
  grep -qF "$3" "$tmp/err" || fail "「$2」の $1 の落ち方が違う: $(cat "$tmp/err")"
}
for scope_name in "入力・状態の適用範囲" "値を決める主体と信頼境界" "並行処理と量" "指摘の前提"; do
  scope_case drop "$scope_name" "review: 通常の review で読む節に「${scope_name}」が無い"
  scope_case move "$scope_name" "review: 通常の review で読む節に「${scope_name}」が無い"
done
for scope_how in lead cond tail; do
  scope_case "$scope_how" "並行処理と量" "review: 通常の review で読む節の並びが、決まった文"
done
echo "ok: policy-index-sections の指摘の範囲の節 (11 cases)"
