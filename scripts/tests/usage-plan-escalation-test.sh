#!/bin/sh
# 運用 instruction の「## reasoning escalation のサジェスト」に、週の設定 (#941) を読む規則の項目があることを検査する。
# この test が比べる単位は次の 5 つ。(1) 3 つの項目の全文 (週の設定を読む項目、「方向は 2 つある」の項目、「断られたら」の
# 項目)、(2) 節の top-level の項目の数、(3) 項目の外の本文 (今の節には無い)、(4) 節の中で `personal-usage-plan` が出る回数、
# (5) 節の中に、設定を書く command (`personal-usage-plan set` と `clear`) と、code span の `set` と `clear` が無いこと。地の文の
# set と clear の語は見ない。(1) は語とその並びで比べ、空白の並びは 1 つの空白とみなす。Markdown の描き方
# (行末の空白 2 つによる改行、行のつなぎ方で決まる子の項目の入れ子、改行の位置) は見ないので、語とその並びを変えずに描き方だけを
# 変える書き換えは通ってよい。(1) の 3 つの項目の中で、語を変える・消す・足す、並びを変える、空白を消す・ずらす、空白の無い所で
# 改行する (語の間に空白が入る) 書き換えは落ちる。「普段は」の項目と subagent の項目の文は、(2)〜(5) に当たる変更を除いて
# 比べない。ほかの節は、この test の範囲の外。
# - 週の設定を読む項目の全文が EXPECTED と一致する。項目は、字下げした続きの行と子の項目を含めた全体 (helper の items) で、
#   行頭の `- ` を除いて比べる。EXPECTED の 7 文は、順に次を書いている。
#   1. 読む場面と command: Claude Code で分解型の提案を決める場面に来たときだけ、配備済みの `personal-usage-plan show` を読む
#      (#941 の共通の規則 2・6)。
#   2. 使う条件と控えるもの: exit 0 のときだけ JSON を使い、`tools.claude-code.mode` が `save` なら分解型の提案を控える (規則 2)。
#   3. 読めないとき: exit 0 以外と、script が無いか起動できないときは、人に聞かずに設定なしとして扱う (規則 2)。
#   4. 深掘り型の提案は変えない。
#   5. 使い切りは分解型を提案する理由にしない (規則 4)。
#   6. session の中の人の指示が優先する (規則 3)。
#   7. 正本の参照 (規則 1)。
# - 「方向は 2 つある」の項目の全文が DIRECTIONS と一致する。週の設定を読む項目が使う分解型と深掘り型、Claude Code の
#   ultracode を決めている項目なので、今の定義を消す・変える変更も通さない。
# - 「断られたら」の項目の全文が REFUSED と一致する。足した項目のすぐ前で、提案を控える今の条件 (断られたら再提案しない、
#   escalation を内蔵する skill に委ねる) を書いている項目なので、今の条件を消す・変える変更も通さない。
# - 節の top-level の項目がちょうど TOP_LEVEL_ITEMS 個ある (項目の追加・分割・削除を通さない)。
# - 節の本文は項目だけでできている (項目でない段落、fence、項目の後ろに字下げせずに続けた行で例外を足す変更を通さない)。
# - 読むのは決める場面だけ (規則 6): 節の中で `personal-usage-plan` を含む項目は上の 1 つだけで、節の全体でも 1 回だけ出る。
# - 読むだけで書かない (規則 5): 節の中に、`personal-usage-plan set` と `personal-usage-plan clear` の command (空白を除いて探す) と、
#   code span の `set` と `clear` が無い。地の文の set と clear の語は見ない。
# 文書を単位に分ける読み方は lib/markdown_units.rb が持つ (#685)。文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
rel = "shared/instructions/personal-operating-rules.md"
heading = "## reasoning escalation のサジェスト"
text = File.read(File.join(root, rel), encoding: "UTF-8")
body = MU.section(text, heading)
if body.nil?
  warn "FAIL: #{rel} に「#{heading}」の節が無い"
  exit 1
end
where = "#{rel} の「#{heading}」"

# 比べ方 (空白の並びを 1 つの半角の空白にまとめ、前と後ろの空白を除く)。約束する範囲は file の頭に書いた。
norm = ->(s) { s.gsub(/\s+/, " ").strip }

# 週の設定を読む項目の全文 (norm の後の形)。期待の全文は、test の中でこの 1 か所だけに持つ。文字列の区切りは今の file の
# 折り返しの位置で、区切りの前の半角の空白が折り返しに当たる。
EXPECTED = "Claude Code で分解型を提案するかを決める場面に来たときだけ、週の設定を配備済みの `personal-usage-plan show` " \
           "(`<tool home>/agent-tools/scripts/`) で読む。exit 0 のときだけ stdout の JSON を使い、`tools.claude-code.mode` が " \
           "`save` (節約) なら、分解型の提案を控える。exit 0 以外のときと、script が無いか起動できないときは、人に聞かずに " \
           "設定なしとして扱う。深掘り型の提案は、週の設定で変えない。使い切り (`drain`) は、分解型を提案する理由にしない。 " \
           "人がその session で分解型を頼んだときは提案ではないので、週の設定より人の指示を優先する。週の設定の正本は、 " \
           "`personal-project-operating-loop` の「割当」にある (#941)。"
# 「方向は 2 つある」の項目の全文 (norm の後の形)。
DIRECTIONS = "方向は 2 つある。深掘り型は、再修正で直らない、根本原因が分からない、「徹底的に」と明示された、複数の案が拮抗する、 " \
             "のどれかに当たるとき。分解型は、横断的な作業や大規模な作業、複数案の競争、独立した検証が要るとき。Claude Code では、 " \
             "深掘り型は Fable 5.2 への切り替え (人が `/model` で切り替え、足りなければ max effort に上げる)、分解型は ultracode に " \
             "当たる。同じ調整の手段が無い tool では、原則だけに従う。"
# 「断られたら」の項目の全文 (norm の後の形)。
REFUSED = "断られたら同じ作業/話題では再提案しない。escalation を内蔵する skill が発火している " \
          "ときは二重提案しない (skill に委ねる)。"
# 節の top-level の項目の数 (普段の reasoning、方向は 2 つ、断られたら、週の設定を読む項目、subagent)。
TOP_LEVEL_ITEMS = 5

[["EXPECTED", EXPECTED], ["DIRECTIONS", DIRECTIONS], ["REFUSED", REFUSED]].each do |name, want|
  errors << "test の #{name} が norm の後の形でない (空白の並びか、前後の空白がある)" unless norm.call(want) == want
end

# 項目の全文 (行頭の `- ` を除いた norm の形) が want と一致しなければ、ずれ始めた位置と前後を errors に積む。
compare = lambda do |label, item, want|
  actual = norm.call(item).delete_prefix("- ")
  next if actual == want

  at = (0...[actual.size, want.size].min).find { |i| actual[i] != want[i] } || [actual.size, want.size].min
  from = [at - 10, 0].max
  errors << "#{where}の#{label}の全文が期待と違う (#{at + 1} 文字目から。期待 #{want[from, 40].inspect}、実際 #{actual[from, 40].inspect})"
end

items = MU.items(body)
if items.size != TOP_LEVEL_ITEMS
  errors << "#{where}の top-level の項目が #{items.size} 個ある (#{TOP_LEVEL_ITEMS} 個のはず)"
end

# 節の本文は項目だけでできている。項目の外 (段落、fence、字下げせずに続けた行) があると、両辺が食い違う。
unless norm.call(body) == items.map { |item| norm.call(item) }.join(" ")
  errors << "#{where}に、項目でない本文 (段落、fence、項目の後ろに字下げせずに続けた行) がある"
end

# 読むのは決める場面だけ (共通の規則 6)。節の中で `personal-usage-plan` を含む項目は、週の設定を読む項目の 1 つだけ。
readers = MU.containing(items, "personal-usage-plan")
if readers.size != 1
  errors << "#{where}に、`personal-usage-plan` を含む項目が #{readers.size} 個ある (週の設定を読む項目の 1 個だけのはず)"
else
  compare.call("週の設定を読む項目", readers[0], EXPECTED)
end

# 足した項目と意味がつながる今の項目も、全文で比べる。項目は、norm の形の頭の文で探す。
[
  ["「方向は 2 つある」の項目", "方向は 2 つある。", DIRECTIONS],
  ["「断られたら」の項目", "断られたら", REFUSED]
].each do |label, start, want|
  found = items.select { |item| norm.call(item).start_with?("- #{start}") }
  if found.size != 1
    errors << "#{where}に、#{start.inspect} で始まる項目が #{found.size} 個ある (1 個のはず)"
  else
    compare.call(label, found[0], want)
  end
end

squashed = MU.squash(body)
# 項目の外に読む文を足した変更も通さないため、節の全体で数える。
mentions = squashed.scan("personal-usage-plan").size
if mentions != 1
  errors << "#{where}に、`personal-usage-plan` が #{mentions} 回出る (週の設定を読む項目の 1 回だけのはず)"
end

# 読むだけで書かない (共通の規則 5)。節の中に、設定を書く subcommand を書かない。
%w[set clear].each do |sub|
  if squashed.include?("personal-usage-plan#{sub}") || MU.code_spans(body).include?(sub)
    errors << "#{where}に、設定を書く `#{sub}` がある (読むのは `show` だけ)"
  end
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-escalation-test"
