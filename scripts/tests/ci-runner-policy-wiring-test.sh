#!/bin/sh
# 運用 instruction の「個人 project の CI の runner」(#803) が残っていて、指す先の docs と食い違わないことを検査する。
# 文言の検知で、振る舞いの保証ではない。
# - 「個人 project の CI の runner」に、private の repo の CI は手元の self-hosted runner で走らせる句、public の repo では
#   self-hosted runner を使わない句、公開に切り替えたら GitHub の runner に戻す句、`runs-on` を公開範囲で選ぶ式にする句、
#   runner を動かす repo は人が設定に書いて認める句、手順の正本を docs/ci-runner.md とする句がある。
# - docs/ci-runner.md に、その正本が持つ節 (「workflow の書き方」「公開に切り替えるとき」「限界」) があり、冒頭 (# の題から
#   最初の ## まで) の段落が運用 instruction の節の名前を指す。
# 句は、文か項目のどれか 1 つの単位の中で探す (節の全体からは探さない)。単位の分け方は lib/markdown_units.rb が持つ。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
read = ->(rel) { File.read(File.join(root, rel), encoding: "UTF-8") }
KIND_NAMES = { bullets: "項目", sentences: "文", paragraphs: "段落" }.freeze
name = "個人 project の CI の runner"
heading = "## #{name}"

# 節の中の kind の単位のうち、key を含むものがあり、その 1 つに terms がすべてある。
check = lambda do |rel, section_heading, label, kind, key, terms = []|
  body = MU.section(read.call(rel), section_heading)
  if body.nil?
    errors << "#{rel} に「#{section_heading}」の節が無い"
    next
  end
  hits = MU.containing(MU.public_send(kind, body), key)
  if hits.empty?
    errors << "#{rel} の「#{section_heading}」に、#{label} (#{key.inspect}) を含む#{KIND_NAMES.fetch(kind)}が無い"
  elsif hits.none? { |u| MU.missing(u, terms).empty? }
    errors << "#{rel} の「#{section_heading}」の#{label}の#{KIND_NAMES.fetch(kind)}に #{MU.missing(hits[0], terms).map(&:inspect).join("、")} が無い"
  end
end

rules = "shared/instructions/personal-operating-rules.md"
check.call(rules, heading, "private の repo の句", :sentences, "private の repo の CI", ["手元の machine の self-hosted runner", "走らせる"])
check.call(rules, heading, "public の repo の句", :sentences, "public の repo では", ["self-hosted runner を使わない"])
check.call(rules, heading, "公開に切り替えるときの句", :sentences, "公開に切り替えたら", ["GitHub の runner に戻す"])
check.call(rules, heading, "runs-on の句", :sentences, "`runs-on`", ["公開範囲で選ぶ式にする"])
check.call(rules, heading, "人が認める句", :sentences, "runner を動かす repo", ["人が設定に書いて認める"])
check.call(rules, heading, "正本の句", :sentences, "正本", ["`docs/ci-runner.md`"])

docs = "docs/ci-runner.md"
text = read.call(docs)
%w[workflow\ の書き方 公開に切り替えるとき 限界].each do |part|
  errors << "#{docs} に「#{part}」の節が無い" if MU.section(text, "## #{part}").nil?
end
# 冒頭 (# の題から最初の ## まで) の段落だけを見る (ほかの節へ移した参照文を通さないため)
title = text.each_line.find { |l| l.start_with?("# ") }.to_s.chomp
lead = title.empty? ? nil : MU.lead(text, title)
intro = lead && MU.paragraphs(lead).find { |p| p.include?("運用 instruction の") }
if intro.nil? || !intro.include?("「#{name}」")
  errors << "#{docs} に、運用 instruction の「#{name}」を指す段落が無い"
end

if errors.empty?
  puts "ok: ci-runner policy wiring"
else
  errors.each { |e| warn "FAIL: #{e}" }
  exit 1
end
RUBY
