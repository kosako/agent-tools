#!/bin/sh
# 運用 instruction の「## reasoning escalation のサジェスト」に、週の設定 (#941) を読む規則の文があることを検査する。
# 規則の項目は節の中にちょうど 1 つあり、key の文 (Claude Code で分解型を提案するかを決める場面に来たときだけ読む) で始まる。
# key の文から続く 7 文のつながりで、次を固定する。
# - 読む場面と command: Claude Code で分解型の提案を決める場面だけ、配備済みの `personal-usage-plan show` を読む (key の文)。
# - 使う条件と控えるもの: exit 0 のときだけ JSON を使い、`tools.claude-code.mode` が `save` なら分解型の提案を控える。
# - 読めないとき: exit 0 以外と、script が無いか起動できないときは、人に聞かずに設定なしとして扱う。
#   この 3 文は続いた 1 つの句として見る (読む文、使う条件、それ以外の分岐の順)。
# - 深掘り型の提案は変えない。使い切りは分解型を提案する理由にしない。session の中の人の指示が優先する。正本の参照。
#   この 4 文は、つながりの中に、前後を「。」で区切った 1 文としてある (文の頭と末尾に足した変更を通さない)。
# - 読むだけで書かない: 節の中に `personal-usage-plan` の `set` と `clear` が無い。
# - 読むのは決める場面だけ: 節の中で `personal-usage-plan` を含む項目は、上の 1 つだけ。
# - 項目の文は、この 7 文だけ (7 文の後ろに、例外や書く手順を足した変更を通さない)。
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

key = "Claude Code で分解型を提案するかを決める場面に来たときだけ、週の設定を配備済みの `personal-usage-plan show` " \
      "(`<tool home>/agent-tools/scripts/`) で読む。"
# key の文に続く 2 文。読む文、使う条件、それ以外の分岐を、続いた 1 つの句として見る。
chain = [
  key,
  "exit 0 のときだけ stdout の JSON を使い、`tools.claude-code.mode` が `save` (節約) なら、分解型の提案を控える。",
  "exit 0 以外のときと、script が無いか起動できないときは、人に聞かずに設定なしとして扱う。"
]
# つながりの中に、前後を「。」で区切った 1 文としてある文。
rest = {
  "深掘り型を変えない文" => "深掘り型の提案は、週の設定で変えない。",
  "使い切りの文" => "使い切り (`drain`) は、分解型を提案する理由にしない。",
  "人の指示が優先する文" => "人がその session で分解型を頼んだときは提案ではないので、週の設定より人の指示を優先する。",
  "正本の参照の文" => "週の設定の正本は、`personal-project-operating-loop` の「割当」にある (#941)。"
}
n = chain.size + rest.size

bullets = MU.containing(MU.bullets(body), key)
if bullets.size != 1
  errors << "#{where}に、週の設定を読む項目 (#{key.inspect} を含む項目) が #{bullets.size} 個ある (1 個のはず)"
else
  item = bullets[0]
  # 前置きで読む場面を狭めるか広げる変更を通さないため、項目は key の文で始まる。
  unless MU.squash(item).start_with?(MU.squash("- " + key))
    errors << "#{where}の週の設定を読む項目が、#{key.inspect} で始まらない"
  end
  # 項目の最初の文は、頭に項目の `-` が付いている。
  run = MU.sentence_runs(item, key, n).first.to_s.delete_prefix("-")
  unless run.start_with?(MU.squash(chain.join))
    errors << "#{where}の週の設定を読む項目で、key の文から #{chain.size} 文が続いた句になっていない: #{chain.drop(1).map(&:inspect).join(" → ")}"
  end
  rest.each do |label, sentence|
    next if run.include?(MU.squash("。" + sentence))

    errors << "#{where}の週の設定を読む項目の、key の文から #{n} 文に、#{label} (#{sentence.inspect}) が無い"
  end
  # つながりは key から n 文だけを見るので、後ろに足した文 (「ただし、〜なら提案してよい」など) は上の検査に入らない。
  count = MU.sentences(item).size
  if count != n
    errors << "#{where}の週の設定を読む項目の文が #{count} 個ある (#{n} 個のはず)"
  end
end

# 読むだけで書かない (#941 の共通の規則 5)。節の中に、設定を書く subcommand を書かない。
squashed = MU.squash(body)
%w[set clear].each do |sub|
  if squashed.include?("personal-usage-plan#{sub}") || MU.code_spans(body).include?(sub)
    errors << "#{where}に、設定を書く `#{sub}` がある (読むのは `show` だけ)"
  end
end

# 読むのは決める場面だけ (共通の規則 6)。節の中で `personal-usage-plan` を含む項目は、上の 1 つだけ。
readers = MU.containing(MU.bullets(body), "personal-usage-plan")
if readers.size != 1
  errors << "#{where}に、`personal-usage-plan` を含む項目が #{readers.size} 個ある (週の設定を読む項目の 1 個だけのはず)"
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-escalation-test"
