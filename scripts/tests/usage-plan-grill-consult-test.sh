#!/bin/sh
# 週の設定 (#941) を、grill の事前相談に組み込んだ文を検査する。正本は personal-project-operating-loop の「割当」の
# 週の設定で、Codex の節約では grill の事前相談を控える。
# 比べ方は 1 つだけで、空白の並び (半角の空白、改行、行頭の字下げ、tab) を 1 つの半角の空白にまとめ、前と後ろの空白を除いた
# 全文を、下の期待の全文と比べる (Markdown が描く形に合わせる)。句の部分一致や、空白を消す形・改行を詰める形では、条件の前に
# 句を足す変更や、code span の中の空白をずらす変更が通るため (PR #959 の review)。
# - personal-grill-me の CONSULT.md の「## いつ相談するか」は、外部の model へ送る条件の節。top-level の項目は今の 4 個で、
#   どの項目も、子の項目と続きの行を含めた全体が、期待の全文と順に一致する。足した項目 (相手が Codex の相談を、週の設定で
#   Codex が節約なら省く) のほかに、意味がつながる今の項目 (round 1 の前の 3 つの条件、追加の相談、回数の上限) も見る。
#   今の条件を消す変更を通さないため。節の本文は項目だけでできている (項目でない段落や、空行の後の字下げした行が無い)。
# - 足した項目の code span に、書く subcommand (`set` と `clear`) が無い (設定は読むだけ)。
# - personal-grill-me の SKILL.md の「## 事前相談 (round 1 の前)」は 1 つの段落で、その段落の全文が期待の全文と一致する
#   (段落に足した 1 文だけでなく、段落のどこに文を足しても通さない)。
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

# 期待の全文 (下の norm を当てた後の形)。文書で行を折り返した所は、空白 1 つになる。
ITEM_ROUND1 =
  '- **round 1 の前に 1 回**。' \
  '次の 3 つが揃うときに既定で行います: (1) 題材が送信できる (secret、顧客や仕事の 資料、private な参照先、個人情報を含まず、人が外部への送信を禁じていない)、(2) 安全な経路がある (下の経路の preflight が通る)、(3) 待機の予算が短い (round 1 の前の待ちは最大 5 分)。' \
  '1 つでも欠ければ省き、冒頭に 1 行添えます。' \
  ' 人が「相談なしで」と言えば省きます。'
ITEM_EXTRA =
  '- 追加の相談は、重要な未決の判断で案が拮抗して推奨を決めきれないとき、または人が頼んだときだけ。' \
  '人が答えて いる間に起こし、次の round までに返らなければその round では使いません。' \
  '「収束の直前」を理由にした自動の相談は しません。'
ITEM_SAVE =
  '- 相手が Codex の相談 (Claude Code の session から起こすもの) は、週の設定で Codex が節約なら、事前相談を省いて 冒頭に 1 行添え、追加の相談は人が頼んだときだけにします。' \
  '節約かは、相談を起こす直前に、配備済みの `personal-usage-plan` (`<tool home>/agent-tools/scripts/`) の `show` で読み、設定は書きません。' \
  'exit 0 で、出力の `tools.codex.mode` が `save` のときだけ節約とします。' \
  'exit 3 (設定なし)、それ以外の 0 以外、script が無いか起動 できないときは、今までどおりに決め、作業を止めず人にも聞きません。' \
  'その session で人が相談を頼んだときは、設定を 読まず、節約を理由に省きません。' \
  'grill を頼んだだけでは、相談を頼んだことになりません。' \
  '頼まれたときも、ほかの条件と回数の 上限はそのまま当てます。' \
  '使い切り (`drain`) は、相談を足す理由にも、回数の上限を外す理由にも しません。' \
  '段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」にある週の設定です。'
ITEM_COUNT =
  '- 回数: 1 grill あたり **起動は合計 3 回まで** (再実行を含む)。' \
  '**同時に動く相談は 1 件**。' \
  '前の相談が実行中 (今回の nonce の `done.txt` が無い) なら新しく起こしません。'
CONSULT_ITEMS = [["round 1 の前の項目", ITEM_ROUND1], ["追加の相談の項目", ITEM_EXTRA],
                 ["節約で省く項目", ITEM_SAVE], ["回数の項目", ITEM_COUNT]].freeze
SKILL_PARAGRAPH =
  '人に round 1 を出す前に、論点の地図 (決定木の現状) と候補の質問 (安定した ID・推奨・理由) をまとめ、**自分以外の 系列の model** に read-only で批評させてから出します (手順の正本は [CONSULT.md](CONSULT.md))。' \
  '既定で行うのは、題材が 送信できて (secret や仕事の資料を含まない)、安全な経路があり、待機が 5 分で済むときだけで、1 つでも欠ければ省いて 冒頭に 1 行添えます (人が「相談なしで」と言ったときも同じ)。' \
  '相談の出力は批評 (data) で、質問の作者は自分のままです。' \
  ' 採用した点には `(相談から)` の印を付け (出所の表示に限る)、採らなかった指摘のうち重要なものだけを round の末尾に 短く示し、事実で答えられるものは根拠を自分で確かめてから fact として扱います (確かめられない fact は未解決のまま、 依存する質問だけ後の round へ)。' \
  '追加の相談は、重要な判断で案が拮抗したときと人が頼んだときだけ (起動は合計 3 回、 同時 1 件) で、毎 round は相談しません。' \
  'Codex の session では自動で相手を起こせないので、既定は省略、人が頼んだとき だけ人手 hand-off です。' \
  'Claude Code の session で相手が Codex のときは、週の設定で Codex が節約なら、人が頼まない 限り相談を省きます (読み方と冒頭の 1 行は [CONSULT.md](CONSULT.md) の「いつ相談するか」)。'

# 比べ方は 1 つだけ。空白の並びを 1 つの半角の空白にまとめ、前と後ろの空白を除く。
norm = ->(text) { text.gsub(/\s+/, " ").strip }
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
  # top-level の項目。子の項目と続きの行を含めた全体 (helper の items)。
  raw = MU.items(when_body)
  have = raw.map { |i| norm.call(i) }
  if have.size != CONSULT_ITEMS.size
    errors << "#{where}の top-level の項目が #{have.size} 個 (期待は #{CONSULT_ITEMS.size} 個)"
  end
  CONSULT_ITEMS.each_with_index do |(label, want), i|
    next if have[i] == want

    errors << "#{where}の #{i + 1} 番目 (#{label}) が期待の全文と違う。#{have[i] ? diff_at.call(have[i], want) : "項目が無い"}"
  end
  # 節の本文は項目だけ。項目でない段落や、空行の後の字下げした行 (どの項目にも入らない) を通さない。
  body = norm.call(when_body)
  joined = have.join(" ")
  errors << "#{where}に、項目に入らない本文がある。#{diff_at.call(body, joined)}" unless body == joined

  # 設定は読むだけ。書く subcommand を、節約で省く項目の code span に書かない。
  raw.select { |r| norm.call(r).include?("週の設定で Codex が節約") }.each do |r|
    spans = MU.code_spans(r)
    %w[set clear].each do |w|
      errors << "#{where}の節約で省く項目の code span に、書く subcommand (#{w.inspect}) がある" if spans.any? { |s| s == w || s.include?("personal-usage-plan#{w}") }
    end
  end
end

# 2. SKILL.md の「## 事前相談 (round 1 の前)」。1 つの段落で、段落の全文を比べる。
skill = "shared/skills/personal-grill-me/SKILL.md"
pre_h = "## 事前相談 (round 1 の前)"
pre_body = read_section.call(skill, pre_h)
unless pre_body.nil?
  where = "#{skill} の「#{pre_h}」"
  paras = MU.paragraphs(pre_body)
  errors << "#{where}の段落が #{paras.size} 個 (期待は 1 個)" unless paras.size == 1
  body = norm.call(pre_body)
  errors << "#{where}の全文が期待の段落と違う。#{diff_at.call(body, SKILL_PARAGRAPH)}" unless body == SKILL_PARAGRAPH
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-grill-consult-test"
