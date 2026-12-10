#!/bin/sh
# 週の設定 (#941) を、期待値の表を当てる条件 (docs/expectation-table.md の「## 当てる条件」) に組み込んだ文を検査する。
# 比べ方は 1 つだけ: 空白の並び (半角の空白、改行、行頭の字下げ、tab) を 1 つの半角の空白にまとめ、前と後ろの空白を除く
# (Markdown が描く形に合わせる)。空白を消す形と、改行を詰めてつなぐ形は使わない。code span の中の空白を消す、ずらす、
# 空白の無い所で改行する変更を通さないため。
# - 節の top-level の項目はちょうど 3 つ。当てる条件を変える項目の追加を通さないため、数を固定する (段落を挟んで後ろに
#   続く別の一覧の項目も数える)。
# - 3 つの項目の全体 (子の項目と続きの行を含む) が、下の EXPECTED_ITEMS とそれぞれ一致する。1 つ目は挙動を変える Issue、
#   2 つ目は Codex の週の枠の 20%、3 つ目が週の設定の項目。週の設定の項目が「上の 2 つの条件」と書くので、隣の 2 つの
#   項目も全体で比べる (今の条件の文を消す変更を通さない)。週の設定の項目が持つ句は次のとおり。
#   頼む前に `personal-usage-plan show` を読み、exit 0 で `tools.codex.mode` が `save` のときだけ当てず、理由を残す。
#   exit 0 以外、script が無い・起動できない、`save` でないときは、今までどおり上の 2 つの条件で決める。session の中の
#   user の指示が節約の設定に勝つ。Codex の使い切りは、20% の条件を外す根拠にしない。段の意味の正本は
#   `personal-project-operating-loop` の「割当」の週の設定。
# - 節の中に、項目の外の text (地の文の段落、字下げの無い続きの行、fence) が無い。今の節に段落は無いので、段落で例外を
#   足す変更を通さない。
# - 節の中に、設定を書く `set` と `clear` が無い (読むのは `show` だけ)。
# 期待の全文は今の file の項目から作った形で、折り返しの位置には空白 1 つが入る。折り返しを変えると落ちる。項目の切り出しは
# lib/markdown_units.rb の items (字下げした続きの行と子の項目を含む) が持つ (#685)。文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
rel = "docs/expectation-table.md"
heading = "## 当てる条件"
text = File.read(File.join(root, rel), encoding: "UTF-8")
body = MU.section(text, heading)
if body.nil?
  warn "FAIL: #{rel} に「#{heading}」の節が無い"
  exit 1
end

# 比べ方: 空白の並びを 1 つの半角の空白にまとめ、前と後ろの空白を除く。比べるのは Markdown が描く形で、CommonMark では
# 段落と項目の行頭の字下げは除かれ、改行は空白 1 つとして描かれる (code span の中の改行も同じ)。そのため、描く形が同じ
# 書き換え (空白を改行と字下げに替える、折り返しの位置を空白の所で変える) は通る。描く形が変わる書き換え (空白を消す、
# 空白の位置をずらす、空白の無い所で改行する) は落ちる。
norm = ->(s) { s.gsub(/\s+/, " ").strip }

# 節の項目の全体 ([名前, 期待])。期待はこの 1 か所だけに持つ。
EXPECTED_ITEMS = [
  ["挙動を変える Issue",
   "- agent-tools で挙動を変える Issue (script・hook・起動の形・設定)。文章だけの Issue と Dependabot は外す。"],
  ["Codex の週の枠の 20%",
   "- Codex の週の枠の残りが 20% 以上のとき (配備済みの `personal-usage-reader` で読む)。切っているときは当てず、当てなかった " \
   "ことをその Issue か PR に残す。"],
  ["週の設定",
   "- 表を Codex に頼むときは、週の設定で Codex を節約していないこと。頼む前に配備済みの `personal-usage-plan show` を読み、 " \
   "exit 0 で `tools.codex.mode` が `save` なら当てず、当てなかったことと理由をその Issue か PR に残す。exit 0 以外のとき、 " \
   "script が無いか起動できないとき、`tools.codex.mode` が `save` でないときは、今までどおり上の 2 つの条件で決める。 " \
   "その session で user が表を頼んだときは、節約の設定より user の指示を優先する。Codex の使い切り (`drain`) は、20% の " \
   "条件を外す根拠にしない。段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」の週の設定。"]
].freeze

items = MU.items(body)
if items.size != EXPECTED_ITEMS.size
  errors << "#{rel} の「#{heading}」の top-level の項目が #{items.size} 個ある (#{EXPECTED_ITEMS.size} 個のはず)"
end

EXPECTED_ITEMS.each_with_index do |(label, want), i|
  actual = items[i] && norm.call(items[i])
  next if actual == want

  at = actual.to_s.each_char.with_index.find { |ch, j| want[j] != ch }&.last || [actual.to_s.size, want.size].min
  errors << "#{rel} の「#{heading}」の #{i + 1} つ目の項目 (#{label}) の全文が期待と違う (#{at} 字目から。" \
            "実際: #{actual.to_s[at, 40].inspect}、期待: #{want[at, 40].inspect})"
end

# 項目の外の text が無い。節の全体と、項目をつないだものが、同じ比べ方で一致する。
unless norm.call(body) == norm.call(items.join("\n"))
  extra = body.lines.map { |l| norm.call(l) }.reject(&:empty?)
  items.join.lines.map { |l| norm.call(l) }.each do |l|
    at = extra.index(l)
    extra.delete_at(at) if at
  end
  errors << "#{rel} の「#{heading}」に、項目の外の text がある (#{extra.first(3).map(&:inspect).join("、")})"
end

# 読むだけで書かない。節の中に、設定を書く subcommand を置かない。
written = MU.code_spans(body).select { |s| %w[set clear].include?(s) || s.start_with?("personal-usage-planset", "personal-usage-planclear") }
written << "personal-usage-plan set/clear" if MU.squash(MU.prose(body)) =~ /personal-usage-plan`?(set|clear)/
unless written.empty?
  errors << "#{rel} の「#{heading}」に、設定を書く subcommand (#{written.uniq.map(&:inspect).join("、")}) がある (読むのは `show` だけ)"
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-expectation-table-test"
