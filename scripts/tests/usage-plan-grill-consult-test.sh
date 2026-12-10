#!/bin/sh
# 週の設定 (#941) を、grill の事前相談に組み込んだ文を検査する。正本は personal-project-operating-loop の「割当」の
# 週の設定で、Codex の節約では grill の事前相談を控える。
# - personal-grill-me の CONSULT.md の「## いつ相談するか」に、相手が Codex の相談 (Claude Code の session から起こすもの)
#   を、週の設定で Codex が節約なら省く項目がある。同じ項目の中で、次の句を固定する。
#   省く条件と処理 (事前相談を省いて冒頭に 1 行、追加の相談は人が頼んだときだけ)、読む時と command (相談を起こす直前に、
#   配備済みの `personal-usage-plan` の `show` で読み、設定は書かない)、節約と読む条件 (exit 0 で `tools.codex.mode` が
#   `save`)、読めないときは今までどおりで作業を止めず人に聞かないこと、その session の人の依頼が優先すること (grill の
#   依頼は相談の依頼に当たらず、ほかの条件と回数の上限は変わらない)、使い切りを相談を足す理由にしないこと、正本への参照。
#   項目の code span に `set` と `clear` が無いことも見る (設定は読むだけ)。
# - personal-grill-me の SKILL.md の「## 事前相談 (round 1 の前)」の段落に、同じ省く条件を短く書き、CONSULT.md の
#   「いつ相談するか」を指す文がある。
# 句は続いた 1 つの句として、1 つの単位 (子を分けた項目、段落) の中で探し、受ける文は続いた文のつながりで見る。文書を単位に
# 分ける読み方は lib/markdown_units.rb が持つ (#685)。文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits

read_section = lambda do |rel, heading|
  path = File.join(root, rel)
  body = File.exist?(path) ? MU.section(File.read(path, encoding: "UTF-8"), heading) : nil
  errors << "#{rel} に「#{heading}」の節が無い" if body.nil?
  body
end

# units の中で、key を含む文から始まる n 個の文のつながりのどれかに、terms がすべてある。
run_check = lambda do |where, units, label, key, n, terms|
  runs = MU.containing(units, key).flat_map { |u| MU.sentence_runs(u, key, n) }
  if runs.empty?
    errors << "#{where}に、#{label} (#{key.inspect}) を含む文が無い"
  elsif runs.none? { |r| MU.missing(r, terms).empty? }
    errors << "#{where}の#{label}の、#{key.inspect} から #{n} 文に #{MU.missing(runs[0], terms).map(&:inspect).join("、")} が無い"
  end
end

# 1. CONSULT.md の「## いつ相談するか」の、相手が Codex の相談を節約で省く項目。
consult = "shared/skills/personal-grill-me/CONSULT.md"
when_h = "## いつ相談するか"
when_body = read_section.call(consult, when_h)
unless when_body.nil?
  lead = "相手が Codex の相談 (Claude Code の session から起こすもの) は、週の設定で Codex が節約なら"
  items = MU.containing(MU.bullets(when_body), lead)
  where = "#{consult} の「#{when_h}」の、節約で省く項目"
  if items.size != 1
    errors << "#{consult} の「#{when_h}」に、#{lead.inspect} を含む項目がちょうど 1 つでない (#{items.size} 個)"
  else
    # 省く条件と処理は 1 つの文の中 (処理を別の条件の文へ移した変更を通さない)。
    run_check.call(where, items, "省く条件と処理の句", lead, 1,
                   ["事前相談を省いて冒頭に 1 行添え、追加の相談は人が頼んだときだけにします。"])
    # 読む時・読む command・書かないこと、節約と読む条件、読めないときの扱いは、続いた 3 つの文。
    run_check.call(where, items, "読む時と command の句",
                   "節約かは、相談を起こす直前に、配備済みの `personal-usage-plan` (`<tool home>/agent-tools/scripts/`) の `show` で読み", 3,
                   ["`show` で読み、設定は書きません。",
                    "exit 0 で、出力の `tools.codex.mode` が `save` のときだけ節約とします。",
                    "exit 3 (設定なし)、それ以外の 0 以外、script が無いか起動できないときは、今までどおりに決め、作業を止めず人にも聞きません。"])
    # その session の人の依頼が優先する。依頼の範囲 (grill の依頼は当たらない) と、変わらない条件を続いた文で見る。
    run_check.call(where, items, "人の依頼が優先する句",
                   "その session で人が相談を頼んだときは、設定を読まず、節約を理由に省きません。", 3,
                   ["grill を頼んだだけでは、相談を頼んだことになりません。",
                    "頼まれたときも、ほかの条件と回数の上限はそのまま当てます。"])
    run_check.call(where, items, "使い切りの句",
                   "使い切り (`drain`) は、相談を足す理由にも、回数の上限を外す理由にもしません。", 1, [])
    run_check.call(where, items, "正本の句",
                   "段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」にある週の設定です。", 1, [])
    # 設定は読むだけ。書く subcommand を項目の code span に書かない。
    spans = MU.code_spans(items[0])
    %w[set clear].each do |w|
      errors << "#{where}の code span に、書く subcommand (#{w.inspect}) がある" if spans.any? { |s| s == w || s.include?("personal-usage-plan#{w}") }
    end
  end
end

# 2. SKILL.md の「## 事前相談 (round 1 の前)」の段落の、同じ省く条件を短く書いた文。
skill = "shared/skills/personal-grill-me/SKILL.md"
pre_h = "## 事前相談 (round 1 の前)"
pre_body = read_section.call(skill, pre_h)
unless pre_body.nil?
  run_check.call("#{skill} の「#{pre_h}」の段落", MU.paragraphs(pre_body), "節約で省く句",
                 "Claude Code の session で相手が Codex のときは、週の設定で Codex が節約なら", 1,
                 ["人が頼まない限り相談を省きます", "(読み方と冒頭の 1 行は [CONSULT.md](CONSULT.md) の「いつ相談するか」)。"])
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-grill-consult-test"
