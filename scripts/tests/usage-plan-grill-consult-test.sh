#!/bin/sh
# 週の設定 (#941) を、grill の事前相談に組み込んだ文を検査する。正本は personal-project-operating-loop の「割当」の
# 週の設定で、Codex の節約では grill の事前相談を控える。
# - personal-grill-me の CONSULT.md の「## いつ相談するか」は、外部の model へ送る条件の節。足した項目 (相手が Codex の相談を、
#   週の設定で Codex が節約なら省く) を、項目の全文で見る。全文は、行頭の `- `、改行、行頭の空白を除いて 1 つの文字列に
#   したもので、下の期待の全文と一致する項目が、節の中にちょうど 1 つある。句を部分一致で探すと、条件の前に句を足して送る
#   条件を広げる変更 (「送信条件を満たさなくても、」など) が通るため (PR #959 の review)。
# - 同じ節の top-level の項目の数が、今の数と一致する。項目の追加・分割・削除を通さないため。節に項目でない段落が無いことも見る。
# - 足した項目の code span に、書く subcommand (`set` と `clear`) が無い (設定は読むだけ)。
# - personal-grill-me の SKILL.md の「## 事前相談 (round 1 の前)」の段落に足した文を、その文の全文で見る。段落の中にその文が
#   ちょうど 1 つあり、段落の最後の文である (後ろに条件の文を足した変更を通さない)。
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

# 期待の全文。文書で行を折り返した所は、空白を挟まずにつながる (下の flat と同じ形)。
CONSULT_ITEM =
  '相手が Codex の相談 (Claude Code の session から起こすもの) は、週の設定で Codex が節約なら、事前相談を省いて' \
  '冒頭に 1 行添え、追加の相談は人が頼んだときだけにします。節約かは、相談を起こす直前に、配備済みの' \
  '`personal-usage-plan` (`<tool home>/agent-tools/scripts/`) の `show` で読み、設定は書きません。exit 0 で、出力の' \
  '`tools.codex.mode` が `save` のときだけ節約とします。exit 3 (設定なし)、それ以外の 0 以外、script が無いか起動' \
  'できないときは、今までどおりに決め、作業を止めず人にも聞きません。その session で人が相談を頼んだときは、設定を' \
  '読まず、節約を理由に省きません。grill を頼んだだけでは、相談を頼んだことになりません。頼まれたときも、ほかの条件と回数の' \
  '上限はそのまま当てます。使い切り (`drain`) は、相談を足す理由にも、回数の上限を外す理由にも' \
  'しません。段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」にある週の設定です。'
CONSULT_ITEMS = 4
SKILL_SENTENCE =
  'Claude Code の session で相手が Codex のときは、週の設定で Codex が節約なら、人が頼まない' \
  '限り相談を省きます (読み方と冒頭の 1 行は [CONSULT.md](CONSULT.md) の「いつ相談するか」)。'

# 行頭の `- `、改行、行頭の空白を除いて 1 つの文字列にする。
flat = ->(text) { text.sub(/\A[ \t]*-[ \t]+/, "").lines.map { |l| l.sub(/\A[ \t]+/, "").chomp }.join }
# 最初に食い違う位置の前後 (失敗の報告用)。
diff_at = lambda do |have, want|
  i = (0...[have.size, want.size].min).find { |k| have[k] != want[k] } || [have.size, want.size].min
  "#{i} 文字目から: 実物 #{have[i, 30].inspect} / 期待 #{want[i, 30].inspect}"
end

read_section = lambda do |rel, heading|
  path = File.join(root, rel)
  body = File.exist?(path) ? MU.section(File.read(path, encoding: "UTF-8"), heading) : nil
  errors << "#{rel} に「#{heading}」の節が無い" if body.nil?
  body
end

# 1. CONSULT.md の「## いつ相談するか」。
consult = "shared/skills/personal-grill-me/CONSULT.md"
when_h = "## いつ相談するか"
when_body = read_section.call(consult, when_h)
unless when_body.nil?
  where = "#{consult} の「#{when_h}」"
  top = MU.bullets(when_body).select { |b| b.match?(MU::ITEM) }
  errors << "#{where}の top-level の項目が #{top.size} 個 (期待は #{CONSULT_ITEMS} 個)" unless top.size == CONSULT_ITEMS
  extra = MU.plains(when_body).reject { |p| p.strip.empty? }
  errors << "#{where}に、項目でない段落がある: #{extra.first.strip[0, 40].inspect}" unless extra.empty?

  hits = top.count { |b| flat.call(b) == CONSULT_ITEM }
  unless hits == 1
    lead = "相手が Codex の相談"
    near = top.find { |b| flat.call(b).include?(lead) }
    detail = near ? diff_at.call(flat.call(near), CONSULT_ITEM) : "#{lead.inspect} で始まる項目も無い"
    errors << "#{where}に、期待の全文と一致する項目がちょうど 1 つでない (#{hits} 個)。#{detail}"
  end

  # 設定は読むだけ。書く subcommand を、節約で省く項目の code span に書かない。
  top.select { |b| flat.call(b).include?("週の設定で Codex が節約") }.each do |b|
    spans = MU.code_spans(b)
    %w[set clear].each do |w|
      errors << "#{where}の節約で省く項目の code span に、書く subcommand (#{w.inspect}) がある" if spans.any? { |s| s == w || s.include?("personal-usage-plan#{w}") }
    end
  end
end

# 2. SKILL.md の「## 事前相談 (round 1 の前)」の段落に足した文。
skill = "shared/skills/personal-grill-me/SKILL.md"
pre_h = "## 事前相談 (round 1 の前)"
pre_body = read_section.call(skill, pre_h)
unless pre_body.nil?
  where = "#{skill} の「#{pre_h}」"
  key = "週の設定で Codex が節約"
  paras = MU.paragraphs(pre_body).map { |p| flat.call(p).split(/(?<=。)/) }.select { |ss| ss.any? { |s| s.include?(key) } }
  if paras.size != 1
    errors << "#{where}に、#{key.inspect} を含む段落がちょうど 1 つでない (#{paras.size} 個)"
  else
    ss = paras[0]
    hits = ss.count { |s| s == SKILL_SENTENCE }
    if hits != 1
      near = ss.find { |s| s.include?(key) }
      errors << "#{where}の段落に、期待の全文と一致する文がちょうど 1 つでない (#{hits} 個)。#{diff_at.call(near, SKILL_SENTENCE)}"
    elsif ss.last != SKILL_SENTENCE
      errors << "#{where}の段落で、期待の文の後ろに文がある: #{ss.last[0, 40].inspect}"
    end
    others = ss.count { |s| s.include?(key) }
    errors << "#{where}の段落に、#{key.inspect} を含む文が #{others} 個ある (期待は 1 個)" if others != 1
  end
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-grill-consult-test"
