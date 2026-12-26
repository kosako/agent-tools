#!/bin/sh
# personal-maintenance-sweep の規模の判定で、週の設定 (#941) を読む規則が消えたり弱まったりしていないことを検査する。
# 何を照合し、何を照合しないかは、scripts/README.md の「文言を照合する test の基準」に従う (#1063)。
#
# 守る条件と、照合する単位:
# 1. BUDGET.md の「## 判定の順番」の頭の段落の全文 (ORDER_LEAD)。上から順に当て、先に当たったものが決まる (開始しない条件が、
#    4 より先に当たる)。
# 2. 同じ節の番号 4 の項目の全文 (RULE4)。依頼の範囲があれば週の設定を読まない、節約なら small まで、使い切り (`drain`) を根拠に規模を
#    広げず使い切りのモードも始めない、読めなければ設定なしとして扱い人に聞かない、中身を GitHub に書かない。
# 3. 同じ節の、検証役が使えないときの段落の全文 (AUDIT_ONLY)。監査役だけで 2〜4 を当て、使えないことの確認を判定より先に行う。
# 4. SKILL.md の「### 2. 規模を決める (予算)」の判定の項目の 2 つの文 (STEP2_SENTENCES)。開始しない条件の順番と、節約なら small
#    までにすること。
# 5. SKILL.md の「## 副作用と組み合わせ」の副作用の項目の、読むだけの範囲と、モードごとに書き込んでよい範囲を決める文
#    (EFFECT_SENTENCES)。`personal-catalog-requirements` の文は maintenance-sweep-catalog-test.sh が全文で見るので、ここでは見ない。
# 6. 設定は読むだけで、読む所を増やさない。BUDGET.md と SKILL.md に `personal-usage-plan` が出るのは 1 回ずつで、書く
#    subcommand の `set` と `clear` は、週の設定に触れる項目と段落に出ない。BUDGET.md の「## 使い切りのモード (#411)」には、
#    週の設定が出ない。
#
# 見ないもの: 上の単位の外の文 (番号 1〜3 の項目、SKILL.md のほかの項目、maintenance-sweep-catalog-test.sh が全文で見る
# 比較の単位の段落)、項目と段落の数、節の全体。別の文や、子を含む別の項目で上の条件を打ち消す変更も見ない (差分の review で見る)。
# 単位は、段落を `- ` と `N. ` の行で切ったもの。子の項目は親と分け、それだけで見る。続きの行は、それより浅い字下げの項目のうち
# いちばん近いものに付ける (子の項目の後ろにある親の続きは、親に付く)。対象は書き出しや位置で探さず、守る文と同じ単位が節の中に
# ちょうど 1 つあることを見る。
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
AUDIT_ONLY =
  "検証役が使えず、監査だけの report を選んだとき (`SKILL.md` 手順 1) は、検証役の tool を判定から外し、監査役の" \
  " tool だけで 2〜4 を当てます (動かさない tool の不足で止めない)。検証役が使えないことの確認 (手順 1) は、この判定より" \
  " 先に行います。"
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
  "参照元の pin の後の更新は `personal-upstream-pin-check` で読むだけ (手順 3 の `upstream` の単位)。",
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

# 節 (または文書) を単位に分け、norm の形で返す。切り方は、頭の説明の「単位は」のとおり。
def units_of(text)
  MU.paragraphs(text).flat_map do |para|
    units = []
    open = []
    para.each_line do |line|
      next if line.strip.empty?

      depth = line[/\A[ \t]*/].size
      open.pop while open.any? && open.last[0] >= depth
      if units.empty? || line.match?(/\A[ \t]*(?:[-*+]|\d+\.)[ \t]/)
        units << line.dup
        open << [depth, units.last]
      else
        (open.any? ? open.last[1] : units.last) << line
      end
    end
    units.map { |unit| norm(unit) }
  end
end

def sentences(unit)
  unit.split(/(?<=。)/).map(&:strip)
end

# want と全文が同じ単位が、ちょうど 1 つあるか。無ければ、頭からいちばん長く一致する単位との違いを出す。
def exact_unit(where, units, want)
  count = units.count(want)
  return if count == 1
  return ERRORS << "#{where}と同じ全文の単位が #{count} 個ある (1 個のはず)" if count > 1

  same = units.map { |unit| (0...[unit.size, want.size].min).find { |i| unit[i] != want[i] } || [unit.size, want.size].min }
  at = same.max || 0
  near = units[same.index(at) || 0].to_s
  from = [at - 10, 0].max
  ERRORS << "#{where}が期待と違う (#{at + 1} 文字目から。期待 #{want[from, 40].inspect}、いちばん近い単位 #{near[from, 40].inspect})"
end

# wants の文をすべて持つ単位が、ちょうど 1 つあるか。無ければ、いちばん多く持つ単位に無い文を出す。
def unit_with(where, units, wants)
  missing = units.map { |unit| wants - sentences(unit) }
  count = missing.count(&:empty?)
  return if count == 1
  return ERRORS << "#{where}の文をすべて持つ単位が #{count} 個ある (1 個のはず)" if count > 1

  (missing.min_by(&:size) || wants).each { |want| ERRORS << "#{where}に、次の文が無い: #{want}" }
end

# 1〜3: BUDGET.md の判定の順番。
order = units_of(section(BUDGET, "## 判定の順番"))
exact_unit("#{BUDGET} の「## 判定の順番」の頭の段落", order, ORDER_LEAD)
exact_unit("#{BUDGET} の「## 判定の順番」の 4", order, RULE4)
exact_unit("#{BUDGET} の「## 判定の順番」の、検証役が使えないときの段落", order, AUDIT_ONLY)

# 4・5: SKILL.md の項目の中の文。
unit_with("#{SKILL} の判定の項目", units_of(section(SKILL, "### 2. 規模を決める (予算)")), STEP2_SENTENCES)
unit_with("#{SKILL} の副作用の項目", units_of(section(SKILL, "## 副作用と組み合わせ")), EFFECT_SENTENCES)

# 6: 読む所は 1 か所ずつで、書かない。
TEXTS.each do |rel, text|
  squashed = MU.squash(text)
  count = squashed.scan("personal-usage-plan").size
  ERRORS << "#{rel} に、`personal-usage-plan` が #{count} 回出る (1 回だけのはず)" if count != 1
  # 週の設定に触れる単位の中だけを見る (shell の `set` などの説明は当たらない)。
  spans = units_of(text).select { |unit| MU.squash(unit).match?(/週の設定|personal-usage-plan/) }.flat_map { |unit| MU.code_spans(unit) }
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
