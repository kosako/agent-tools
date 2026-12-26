#!/bin/sh
# personal-maintenance-sweep の規模の判定で、週の設定 (#941) を読む規則が消えたり弱まったりしていないことを検査する。
# 何を照合し、何を照合しないかは、scripts/README.md の「文言を照合する test の基準」に従う (#1063)。
#
# 守る条件と、照合する単位:
# 1. BUDGET.md の「## 判定の順番」の「監査役と検証役の tool について」の段落の全文。上から順に当て、先に当たったものが決まる
#    (開始しない条件が、4 より先に当たる)。
# 2. 同じ節の番号 4 の項目の全文。依頼の範囲があれば週の設定を読まない、節約なら small まで、使い切り (`drain`) を根拠に規模を
#    広げず使い切りのモードも始めない、読めなければ設定なしとして扱い人に聞かない、中身を GitHub に書かない。
# 3. 同じ節の、検証役が使えないことの確認を判定より先に行う 1 文 (CONFIRM_FIRST)。
# 4. SKILL.md の「### 2. 規模を決める (予算)」の判定の項目の 2 つの文 (STEP2_SENTENCES)。開始しない条件の順番と、節約なら small
#    までにすること。
# 5. SKILL.md の「## 副作用と組み合わせ」の副作用の項目の、読むだけの範囲と、モードごとに書き込んでよい範囲を決める文
#    (EFFECT_SENTENCES)。`personal-upstream-pin-check` の文は maintenance-sweep-upstream-test.sh が、
#    `personal-catalog-requirements` の文は maintenance-sweep-catalog-test.sh が見るので、ここでは見ない。
# 6. 設定は読むだけで、読む所を増やさない。BUDGET.md と SKILL.md に `personal-usage-plan` が出るのは 1 回ずつで、書く
#    subcommand の `set` と `clear` は、週の設定に触れる項目と段落に出ない。BUDGET.md の「## 使い切りのモード (#411)」には、
#    週の設定が出ない。
#
# 見ないもの: 上の単位の外の文 (番号 1〜3 の項目、比較の単位の段落、SKILL.md のほかの項目)、項目と段落の数、節の全体。別の文で
# 上の条件を打ち消す変更も見ない (差分の review で見る)。
# 比べる前に、空白と改行の並びを 1 つの空白にまとめる。文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
MU = MarkdownUnits
ERRORS = []
DIR = "shared/skills/personal-maintenance-sweep"
BUDGET = "#{DIR}/BUDGET.md"
SKILL = "#{DIR}/SKILL.md"
TEXTS = [BUDGET, SKILL].map { |rel| [rel, File.read(File.join(ARGV.fetch(0), rel), encoding: "UTF-8")] }.to_h

# 期待の文。literal は元の行ごとに分け、2 つ目からは頭に空白を 1 つ置く (元の改行が空白 1 つになる所)。
ORDER_LEAD = "監査役と検証役の tool について、上から順に当てます。先に当たったものが決まりです。"
RULE4 =
  "4. 使える量で決める。依頼の範囲があれば、その推定消費 (覆う最小のプリセットの値) が両方の tool の使える量に" \
  " 収まるかを確かめ、収まれば開始し、収まらなければ範囲を縮めるかを確認する。依頼の範囲が無ければ、両方の" \
  " tool の使える量が推定消費 (監査役の値 / 検証役の値) 以上になる、いちばん大きいプリセットを選ぶ。small も" \
  " 収まらなければ開始しない。" \
  " 依頼の範囲が無いときだけ、プリセットを選ぶ前に、週の設定を配備済みの `personal-usage-plan show`" \
  " (`<tool home>/agent-tools/scripts/`) で読む。依頼の範囲 (観点や領域、プリセットの指定) は session の中の指示で、" \
  " 週の設定より優先するので、あるときは読まない。exit 0 のときだけ stdout の JSON を使い、判定に入れる tool の" \
  " どれかの `mode` が `save` (節約) なら、選べるのは small までにする。判定に入れる tool は監査役と検証役で、下の" \
  " 監査だけの report では監査役だけにする。役が `claude` なら `tools.claude-code`、`codex` なら `tools.codex` を見る。" \
  " small も収まらなければ、今までどおり開始しない。使い切り (`drain`) は、規模を広げる根拠にも、使い切りのモードを" \
  " 始める根拠にもしない。exit 0 以外のときと、script が無いか起動できないときは、人に聞かずに週の設定なしとして" \
  " 扱い、今までどおりいちばん大きいプリセットを選ぶ。1 の「設定が不正」と 3 の「読めない値」は「設定 (local)」と" \
  " `personal-usage-reader` のことで、週の設定が読めないときはどちらにも当てない。上限を当てたときは、報告の規模の" \
  " 理由に「週の設定で `<tool>` が節約」と添え、週の設定の中身は追跡 Issue やコメントなど GitHub に書かない。" \
  " 週の設定の正本は、`personal-project-operating-loop` の「割当」にある (#941)。"
CONFIRM_FIRST = "検証役が使えないことの確認 (手順 1) は、この判定より 先に行います。"
STEP2_SENTENCES = [
  "- 判定は次の順に当てる: 設定が不正なら開始しない → 有効な 5h の値が開始の条件に満たない tool があれば" \
  " 開始しない → 読めない値 (読み取り口が無い・失敗した・古い・従量課金) があれば規模を広げない (依頼の範囲、無ければ" \
  " 最小のプリセット) → 使える量 (週の残り − 床 − reset までの日数 × 1 日分の通常使用量) が監査役と検証役の" \
  " 両方に収まる、いちばん大きいプリセットを選ぶ。",
  "最後の段では、依頼の範囲が無く、判定に入れる tool のどれかが 週の設定で節約なら、small までにする。",
].freeze
EFFECT_SENTENCES = [
  "- 副作用: 監査と反証は read-only で、repo の file を書き換えない。",
  "repo の設定は `personal-repo-baseline --check` で 読むだけで、直さない (手順 0b)。",
  "CI の workflow と run の記録は `personal-ci-check` で読むだけ (手順 3 の `ci` の 単位)。",
  "週の設定は `personal-usage-plan show` で読むだけで、書かない (手順 2)。",
  "issues モードでは GitHub に書く (所見の Issue の作成、追跡 Issue の作成と本文の更新とコメント、label の作成)。",
  "fix モードではさらに、run dir の下の linked worktree で docs を直し、branch を push し、PR を作り、review の依頼 /" \
  " 結果 / follow-up をコメントする (`FIX.md`。",
  "コメントは personal-review-request の write gate の範囲だけ。",
  "merge と配備は sweep の外で、運用 instruction の「個人 project の GitHub の操作と merge」に従う)。",
  "書く本文と公開する差分は先に public-safety の gate に通す。",
  "local の state と run dir (repo の外) に書く。",
].freeze

def norm(text)
  text.gsub(/\s+/, " ").strip
end

def section(rel, heading)
  body = MU.section(TEXTS.fetch(rel), heading)
  ERRORS << "#{rel} に「#{heading}」の節が無い" if body.nil?
  body.to_s
end

# units のうち head で始まるものがちょうど 1 つなら、その norm の形を返す。
def pick(rel, heading, units, head)
  hits = units.map { |unit| norm(unit) }.select { |unit| unit.start_with?(head) }
  return hits[0] if hits.size == 1

  ERRORS << "#{rel} の「#{heading}」に、#{head.inspect} で始まる項目か段落が #{hits.size} 個ある (1 個のはず)"
  nil
end

def same(where, actual, want)
  return if actual.nil? || actual == want

  at = (0...[actual.size, want.size].min).find { |i| actual[i] != want[i] } || [actual.size, want.size].min
  from = [at - 10, 0].max
  ERRORS << "#{where}が期待と違う (#{at + 1} 文字目から。期待 #{want[from, 40].inspect}、実際 #{actual[from, 40].inspect})"
end

# item を「。」で文に分け、wants のそれぞれと全文が同じ文が 1 つずつあるかを見る。
def sentences_in(where, item, wants)
  return if item.nil?

  have = item.split(/(?<=。)/).map(&:strip)
  wants.each { |want| ERRORS << "#{where}に、次の文が無い: #{want}" unless have.count(want) == 1 }
end

# 1〜3: 番号の付いた項目は、行頭の `N. ` の行から、次の番号か空行まで。
order = "## 判定の順番"
chunks = MU.paragraphs(section(BUDGET, order)).flat_map { |para| para.lines.slice_before(/\A\d+\.[ \t]/).map(&:join) }
same("#{BUDGET} の「#{order}」の頭の段落", pick(BUDGET, order, chunks, "監査役と検証役の tool について"), ORDER_LEAD)
same("#{BUDGET} の「#{order}」の 4", pick(BUDGET, order, chunks, "4. "), RULE4)
sentences_in("#{BUDGET} の「#{order}」の、検証役が使えないときの段落", pick(BUDGET, order, chunks, "検証役が使えず、"), [CONFIRM_FIRST])

# 4・5: SKILL.md の項目の中の文。
[["### 2. 規模を決める (予算)", "- 判定は次の順に当てる:", STEP2_SENTENCES],
 ["## 副作用と組み合わせ", "- 副作用:", EFFECT_SENTENCES]].each do |heading, head, wants|
  item = pick(SKILL, heading, MU.items(section(SKILL, heading)), head)
  sentences_in("#{SKILL} の「#{heading}」の #{head.inspect} の項目", item, wants)
end

# 6: 読む所は 1 か所ずつで、書かない。
TEXTS.each do |rel, text|
  squashed = MU.squash(text)
  count = squashed.scan("personal-usage-plan").size
  ERRORS << "#{rel} に、`personal-usage-plan` が #{count} 回出る (1 回だけのはず)" if count != 1
  # 週の設定に触れる項目と段落の中だけを見る (shell の `set` などの説明は当たらない)。
  units = MU.paragraphs(text).flat_map { |para| para.lines.slice_before(/\A[ \t]*(?:[-*]|\d+\.)[ \t]/).map(&:join) }
  spans = units.select { |unit| MU.squash(unit).match?(/週の設定|personal-usage-plan/) }.flat_map { |unit| MU.code_spans(unit) }
  %w[set clear].each do |sub|
    next unless spans.include?(sub) || squashed.include?("personal-usage-plan#{sub}")

    ERRORS << "#{rel} に、週の設定を書く `#{sub}` がある (読むのは `show` だけ)"
  end
end
exhaust = "## 使い切りのモード (#411)"
ERRORS << "#{BUDGET} の「#{exhaust}」に、週の設定が出る" if MU.squash(section(BUDGET, exhaust)).match?(/週の設定|personal-usage-plan/)

unless ERRORS.empty?
  warn ERRORS.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-sweep-test"
