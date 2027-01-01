#!/bin/sh
# #1071。反証で confirmed、具体的な影響があり対応できる所見だけを起票する。
# 攻撃の手順が分かる所見を公開せず、追跡 Issue のコメントにも security の所見の中身を書かない。
# 手順 5 は対象の項目ごとに全文を比べる。ほかの話を含む禁止事項と記録の項目では条件の文だけを見る。
# 別の文で条件を打ち消す変更や、実際の投稿内容は検査しない。引数で skill の directory を差し替えられる。
set -eu
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}

ruby -r"$script_dir/lib/markdown_units" - "$sweep_dir" <<'RUBY'
MU = MarkdownUnits
dir = ARGV.fetch(0)
skill = File.read(File.join(dir, "SKILL.md"), encoding: "UTF-8")
record = File.read(File.join(dir, "RECORD.md"), encoding: "UTF-8")
errors = []
items = lambda do |doc, heading|
  section = MU.section(doc, heading) or abort "FAIL: #{heading} が無い"
  MU.items(section).map { |item| MU.squash(item.delete_prefix("-")) }
end

triage = items.call(skill, "### 5. triage する")
filing = "起票するのは、反証で confirmed、具体的な影響がある、対応できる、のすべてを満たす所見。uncertain は起票せず、報告に残す。"
security = "security の所見のうち、攻撃の手順が分かるものは public にしない (Issue にも追跡 Issue にも書かない)。" \
           "local の記録と会話で報告し、扱いは人が決める。"
errors << "手順 5 の起票条件" unless triage.include?(MU.squash(filing))
errors << "手順 5 の security の非公開条件" unless triage.include?(MU.squash(security))

bans = items.call(skill, "## やってはいけないこと")
unless bans.any? { |item| MU.sentences(item).include?("反証を通っていない所見を起票する") }
  errors << "反証を通っていない所見の起票禁止"
end
unless bans.include?(MU.squash("残量の数字や、攻撃の手順が分かる security の所見を、public な Issue や追跡 Issue に書く。"))
  errors << "security の所見を公開することの禁止"
end

comments = items.call(record, "## 追跡 Issue").select { |item| item.start_with?(MU.squash("run のコメント:")) }
unless comments.any? { |item| MU.sentences(item).include?(MU.squash("**残量の数字と、security の所見の中身は書かない**")) }
  errors << "RECORD.md の run のコメントへの記載禁止"
end
abort "FAIL: maintenance-sweep-triage\n  #{errors.join("\n  ")}" unless errors.empty?
RUBY

echo "ok: maintenance-sweep-triage"
