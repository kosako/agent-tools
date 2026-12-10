#!/bin/sh
# 運用 instruction の「## reasoning escalation のサジェスト」に、週の設定 (#941) を読む規則の項目があることを検査する。
# - 規則の項目は、項目の全文が下の EXPECTED と一致する。比べるのは、行頭の `- ` と、改行を含む空白をすべて除いた形
#   (折り返しの位置だけを変えた書き直しは通し、文の追加・削除・入れ替え・書き換えは通さない)。EXPECTED の 7 文は、順に
#   次を書いている。
#   1. 読む場面と command: Claude Code で分解型の提案を決める場面に来たときだけ、配備済みの `personal-usage-plan show` を読む
#      (#941 の共通の規則 2・6)。
#   2. 使う条件と控えるもの: exit 0 のときだけ JSON を使い、`tools.claude-code.mode` が `save` なら分解型の提案を控える (規則 2)。
#   3. 読めないとき: exit 0 以外と、script が無いか起動できないときは、人に聞かずに設定なしとして扱う (規則 2)。
#   4. 深掘り型の提案は変えない。
#   5. 使い切りは分解型を提案する理由にしない (規則 4)。
#   6. session の中の人の指示が優先する (規則 3)。
#   7. 正本の参照 (規則 1)。
# - 節の top-level の項目の数が TOP_LEVEL_ITEMS と一致する (項目の追加・分割・削除を通さない)。
# - 読むだけで書かない (規則 5): 節の中に `personal-usage-plan` の `set` と `clear` が無い。
# - 読むのは決める場面だけ (規則 6): 節の中で `personal-usage-plan` を含む項目は上の 1 つだけで、節の全体でも 1 回だけ出る。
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

# 週の設定を読む項目の全文。期待の全文は、test の中でこの 1 か所だけに持つ。
EXPECTED = [
  "Claude Code で分解型を提案するかを決める場面に来たときだけ、週の設定を配備済みの `personal-usage-plan show` " \
  "(`<tool home>/agent-tools/scripts/`) で読む。",
  "exit 0 のときだけ stdout の JSON を使い、`tools.claude-code.mode` が `save` (節約) なら、分解型の提案を控える。",
  "exit 0 以外のときと、script が無いか起動できないときは、人に聞かずに設定なしとして扱う。",
  "深掘り型の提案は、週の設定で変えない。",
  "使い切り (`drain`) は、分解型を提案する理由にしない。",
  "人がその session で分解型を頼んだときは提案ではないので、週の設定より人の指示を優先する。",
  "週の設定の正本は、`personal-project-operating-loop` の「割当」にある (#941)。"
].join
# 節の top-level の項目の数 (普段の reasoning、方向は 2 つ、断られたら、週の設定を読む項目、subagent)。
TOP_LEVEL_ITEMS = 5

items = MU.items(body)
if items.size != TOP_LEVEL_ITEMS
  errors << "#{where}の top-level の項目が #{items.size} 個ある (#{TOP_LEVEL_ITEMS} 個のはず)"
end

# 読むのは決める場面だけ (共通の規則 6)。節の中で `personal-usage-plan` を含む項目は、週の設定を読む項目の 1 つだけ。
# top-level の項目は字下げした子の項目を含むので、子の項目に足した文も、その項目の全文に入る。
readers = MU.containing(items, "personal-usage-plan")
if readers.size != 1
  errors << "#{where}に、`personal-usage-plan` を含む項目が #{readers.size} 個ある (週の設定を読む項目の 1 個だけのはず)"
else
  # 項目の全文を、行頭の `- ` と、改行を含む空白を除いた形で比べる。
  actual = MU.squash(readers[0]).delete_prefix("-")
  want = MU.squash(EXPECTED)
  if actual != want
    at = (0...[actual.size, want.size].min).find { |i| actual[i] != want[i] } || [actual.size, want.size].min
    from = [at - 10, 0].max
    errors << "#{where}の週の設定を読む項目の全文が期待と違う (空白を除いて #{at + 1} 文字目から。" \
              "期待 #{want[from, 40].inspect}、実際 #{actual[from, 40].inspect})"
  end
end

squashed = MU.squash(body)
# 項目の外 (節の中の段落) に読む文を足した変更も通さないため、節の全体で数える。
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
