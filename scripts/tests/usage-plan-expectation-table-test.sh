#!/bin/sh
# 週の設定 (#941) を、期待値の表を当てる条件 (docs/expectation-table.md の「## 当てる条件」) に組み込んだ文を検査する。
# - 節の top-level の項目はちょうど 3 つで、1 つ目は挙動を変える Issue、2 つ目は Codex の週の枠の 20% の項目。当てる条件を
#   変える項目の追加を通さないため、数を固定する (段落を挟んだ後ろの別の一覧の項目も数える)。
# - 3 つ目が週の設定の項目で、その全文 (行頭の `- `、改行、行頭の空白を除いて 1 つの文字列にしたもの) が、下の EXPECTED と
#   一致する。文の順、前置き、末尾に足した条件の文、子の項目も、全文の違いとして落ちる。EXPECTED が持つ句は次のとおり。
#   頼む前に `personal-usage-plan show` を読み、exit 0 で `tools.codex.mode` が `save` のときだけ当てず、理由を残す。
#   exit 0 以外、script が無い・起動できない、`save` でないときは、今までどおり上の 2 つの条件で決める。session の中の
#   user の指示が節約の設定に勝つ。Codex の使い切りは、20% の条件を外す根拠にしない。段の意味の正本は
#   `personal-project-operating-loop` の「割当」の週の設定。
# - 節の中に、設定を書く `set` と `clear` が無い (読むのは `show` だけ)。
# 項目の切り出しは lib/markdown_units.rb の items (字下げした続きの行と子の項目を含む) が持つ (#685)。文言の検知で、
# 振る舞いの保証ではない。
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

# 週の設定の項目の全文。期待はこの 1 か所だけに持つ。
EXPECTED = "表を Codex に頼むときは、週の設定で Codex を節約していないこと。" \
           "頼む前に配備済みの `personal-usage-plan show` を読み、exit 0 で `tools.codex.mode` が `save` なら当てず、" \
           "当てなかったことと理由をその Issue か PR に残す。" \
           "exit 0 以外のとき、script が無いか起動できないとき、`tools.codex.mode` が `save` でないときは、" \
           "今までどおり上の 2 つの条件で決める。" \
           "その session で user が表を頼んだときは、節約の設定より user の指示を優先する。" \
           "Codex の使い切り (`drain`) は、20% の条件を外す根拠にしない。" \
           "段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」の週の設定。"

# 項目の全文: 行頭の `- ` と、改行と続く行頭の空白を除いて 1 つの文字列にする。
flat = ->(item) { item.sub(/\A-[ \t]+/, "").gsub(/\n[ \t]*/, "") }

items = MU.items(body)
if items.size != 3
  errors << "#{rel} の「#{heading}」の top-level の項目が #{items.size} 個ある (3 個のはず)"
end

# 「上の 2 つの条件」が指す項目。週の設定の項目より前の 1 つ目と 2 つ目にある。
[["1 つ目", "挙動を変える Issue の項目", "agent-tools で挙動を変える Issue (script・hook・起動の形・設定)"],
 ["2 つ目", "Codex の週の枠の項目", "Codex の週の枠の残りが 20% 以上のとき"]].each_with_index do |(nth, label, key), i|
  next if items[i] && MU.squash(items[i]).include?(MU.squash(key))

  errors << "#{rel} の「#{heading}」の #{nth} の項目が、#{label} (#{key.inspect} を含む) でない"
end

# 3 つ目が週の設定の項目で、全文が EXPECTED と一致する。
actual = items[2] && flat.call(items[2])
if actual != EXPECTED
  at = actual.to_s.each_char.with_index.find { |ch, i| EXPECTED[i] != ch }&.last || [actual.to_s.size, EXPECTED.size].min
  errors << "#{rel} の「#{heading}」の 3 つ目の項目 (週の設定) の全文が期待と違う (#{at} 字目から。" \
            "実際: #{actual.to_s[at, 40].inspect}、期待: #{EXPECTED[at, 40].inspect})"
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
