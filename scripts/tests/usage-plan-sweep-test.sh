#!/bin/sh
# personal-maintenance-sweep の規模の判定に、週の設定 (#941) を読む規則があることを検査する。BUDGET.md と SKILL.md で、
# 次の単位を比べる。
# 1. BUDGET.md の「## 判定の順番」の 4 の全文 (EXPECTED_RULE4)。番号の付いた項目は、行頭の `N. ` の行と、字下げした
#    続きの行 (fence の外)。比べるのは行頭の `4. ` を含めた全体。4 の後半の文は、順に次を書いている。読む場面と command
#    (#941 の共通の規則 6)、依頼の範囲があるときは読まない (規則 3)、使う条件と上限 (規則 2)、判定に入れる tool と
#    JSON の key、small も収まらないとき、使い切りを根拠にしない (規則 4)、読めないとき (規則 2)、読めないときを
#    1 と 3 に当てない、報告の理由と GitHub に書かないこと、正本の参照 (規則 1)。
# 2. 「判定の順番」の top-level の番号付きの項目が、番号 1、2、3、4 の 4 つだけであること。
# 3. 「判定の順番」の本文が、番号付きの項目と、項目でない 3 つの段落 (頭の「監査役と検証役の tool について」の段落と、
#    品質の要求との比較の分を足す段落 (#984) と、検証役が使えないときの段落) だけでできていること。3 つの段落の全文
#    (EXPECTED_RULE_PLAINS) も比べる。
# 4. BUDGET.md の中で `personal-usage-plan` が出るのは、4 の中の 1 回だけ。「## 使い切りのモード (#411)」の節には、
#    `personal-usage-plan` も「週の設定」も出ない。
# 5. BUDGET.md と SKILL.md に、設定を書く command (`personal-usage-plan set` と `clear`。空白を除いて探す) と、code span の
#    `set` と `clear` が無いこと (規則 5)。地の文の set と clear の語は見ない。
# 6. SKILL.md の「### 2. 規模を決める (予算)」の、判定の順番をまとめた項目の全文 (EXPECTED_ITEMS)。
# 7. SKILL.md の「## 副作用と組み合わせ」の副作用の項目の全文 (EXPECTED_ITEMS)。
# 8. SKILL.md の上の 2 つの節の top-level の項目の数 (ITEM_COUNTS) と、項目でない段落の全文 (EXPECTED_SKILL_PLAINS)。
#    節の本文が、項目と項目でない段落だけでできていること。
# 9. SKILL.md の中で `personal-usage-plan` が出るのは、副作用の項目の中の 1 回だけ (規則 6。読む手順は BUDGET.md の 4 が持つ)。
# 全文で比べる単位 (1、3 と 8 の段落、6、7) は、単位の中の語とその並びを見て、空白の並びは 1 つの空白とみなす。
# Markdown の描き方 (行末の空白 2 つによる改行、行のつなぎ方で決まる子の項目の入れ子、改行の位置) は見ないので、単位の中の
# 語とその並びを変えずに、描き方だけを変える書き換えは通ってよい。単位の中で、語を変える・消す・足す、並びを変える、
# 空白を消す・ずらす、空白の無い所で改行する (語の間に空白が入る) 書き換えは落ちる。挙げた単位の外 (比べていない項目の文、
# 「判定の順番」の 1〜3 の文など) は、この test の範囲の外で、書き換えても落ちないことがある。
# personal-project-operating-loop の「割当」の週の設定に足した sweep の文は、usage-plan-rules-test.sh が見るので、ここでは
# 見ない。比べ方は下の norm の 1 つだけ。期待の全文は、この file の EXPECTED_ の定数に 1 か所だけ置く。文書を単位に分ける
# 読み方は lib/markdown_units.rb が持つ (#685)。番号の付いた項目は lib が受けない形なので、この file の numbered が読む。
# 文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
dir = "shared/skills/personal-maintenance-sweep"
budget_rel = "#{dir}/BUDGET.md"
skill_rel = "#{dir}/SKILL.md"
budget = File.read(File.join(root, budget_rel), encoding: "UTF-8")
skill = File.read(File.join(root, skill_rel), encoding: "UTF-8")

ORDER = "## 判定の順番"
EXHAUST = "## 使い切りのモード (#411)"
EFFECTS = "## 副作用と組み合わせ"
STEP2 = "### 2. 規模を決める (予算)"

# 期待の全文。空白の並びを 1 つの半角の空白にまとめ、前と後ろの空白を除いた形で書く (行の頭の `4. ` と `- ` を含む)。
# literal は元の行ごとに分け、2 つ目からは頭に空白を 1 つ置く (元の改行が空白 1 つになる所)。
EXPECTED_RULE4 =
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

# 「判定の順番」の項目でない段落の全文 (出てくる順)。
EXPECTED_RULE_PLAINS = [
  "監査役と検証役の tool について、上から順に当てます。先に当たったものが決まりです。",
  "比較の単位を足す run (`CATALOG.md`) では、3 と 4 で、候補の規模の推定に比較の分を足して比べます。1 と 2 は変えません。" \
  " 自動で足す比較の分だけが収まらないときに比較を次の run に回すことと、名指しされた比較が収まらないときに範囲を縮めるかを" \
  " 確認することは、`CATALOG.md` の「予算」に従います。",
  "検証役が使えず、監査だけの report を選んだとき (`SKILL.md` 手順 1) は、検証役の tool を判定から外し、監査役の" \
  " tool だけで 2〜4 を当てます (動かさない tool の不足で止めない)。検証役が使えないことの確認 (手順 1) は、この判定より" \
  " 先に行います。",
].freeze

# SKILL.md の項目の全文。[節, 名前, 項目の頭 (norm の後の形の前方一致), 全文]。
EXPECTED_ITEMS = [
  [STEP2, "判定の順番をまとめた項目", "- 判定は次の順に当てる:",
   "- 判定は次の順に当てる: 設定が不正なら開始しない → 有効な 5h の値が開始の条件に満たない tool があれば" \
   " 開始しない → 読めない値 (読み取り口が無い・失敗した・古い・従量課金) があれば規模を広げない (依頼の範囲、無ければ" \
   " 最小のプリセット) → 使える量 (週の残り − 床 − reset までの日数 × 1 日分の通常使用量) が監査役と検証役の" \
   " 両方に収まる、いちばん大きいプリセットを選ぶ。最後の段では、依頼の範囲が無く、判定に入れる tool のどれかが" \
   " 週の設定で節約なら、small までにする。"],
  [EFFECTS, "副作用の項目", "- 副作用:",
   "- 副作用: 監査と反証は read-only で、repo の file を書き換えない。repo の設定は `personal-repo-baseline --check` で" \
   " 読むだけで、直さない (手順 0b)。CI の workflow と run の記録は `personal-ci-check` で読むだけ (手順 3 の `ci` の" \
   " 単位)。参照元の pin の後の更新は `personal-upstream-pin-check` で読むだけ (手順 3 の `upstream` の単位)。" \
   " 週の設定は `personal-usage-plan show` で読むだけで、書かない (手順 2)。採用した版の品質の要求は" \
   " `personal-catalog-requirements` で GitHub から読むだけで、文書は run dir の下に置く (手順 0c)。issues モードでは GitHub に書く (所見の" \
   " Issue の作成、追跡 Issue の作成と本文の更新とコメント、label の作成)。fix モードではさらに、run dir の下の" \
   " linked worktree で docs を直し、branch を push し、PR を作り、review の依頼 / 結果 / follow-up をコメントする" \
   " (`FIX.md`。コメントは personal-review-request の write gate の範囲だけ。merge と配備は sweep の外で、運用 instruction の「個人 project の GitHub の操作と merge」に従う)。書く本文と公開する差分は先に public-safety の gate に通す。local の state と" \
   " run dir (repo の外) に書く。"],
].freeze

# SKILL.md の節ごとの top-level の項目の数と、項目でない段落の全文 (出てくる順)。
ITEM_COUNTS = { EFFECTS => 3, STEP2 => 5 }.freeze
EXPECTED_SKILL_PLAINS = {
  EFFECTS => [],
  STEP2 => ["[BUDGET.md](BUDGET.md) の式とプリセットで決めます。要点:"],
}.freeze

# 空白の並び (半角の空白、改行、行頭の字下げ、tab) を 1 つの半角の空白にまとめ、前と後ろの空白を除く。比べるのは語とその
# 並びだけで、見る範囲と見ない範囲は file の頭の comment のとおり。
norm = ->(s) { s.gsub(/\s+/, " ").strip }

([EXPECTED_RULE4] + EXPECTED_RULE_PLAINS + EXPECTED_ITEMS.map(&:last) + EXPECTED_SKILL_PLAINS.values.flatten).each do |want|
  errors << "test の期待の全文が norm の後の形でない: #{want[0, 30].inspect}" unless norm.call(want) == want
end

# 番号の付いた top-level の項目 (行頭の `N. ` の行と、字下げした続きの行。fence の外) の列。空行か、字下げの無い行で閉じる。
NUMBERED = /\A(\d+)\.[ \t]+\S/.freeze
NUMBERED_ANY = /\A[ \t]*\d+\.[ \t]+\S/.freeze
numbered = lambda do |text|
  out = []
  open = false
  MU.prose(text).each_line do |line|
    if line =~ NUMBERED
      out << line.dup
      open = true
    elsif open && line =~ /\A[ \t]+\S/
      out[-1] << line
    else
      open = false
    end
  end
  out
end

# 段落を番号の付いた項目の始まりで切った範囲のうち、項目でない部分の列 (空白だけのものは除く)。
numbered_plains = lambda do |text|
  MU.paragraphs(text).flat_map { |para| para.lines.slice_before { |l| l.match?(NUMBERED_ANY) }.map(&:join) }
                     .reject { |chunk| chunk.match?(NUMBERED_ANY) || norm.call(chunk).empty? }
end

# 本文の全体 (fence の中も含む) が、units を本文の中の位置の順につないだものと、同じ正規化で一致するか。どの単位にも入らない
# 本文 (fence、字下げせずに続けた行、空行の後に字下げした行) があると食い違う。
covered = lambda do |where, body, units_list|
  placed = []
  units_list.each do |units|
    from = 0
    units.each do |unit|
      at = body.index(unit, from)
      if at.nil?
        errors << "#{where}で、項目か段落の位置が本文の中に見つからない: #{norm.call(unit)[0, 40].inspect}"
        next
      end
      placed << [at, unit]
      from = at + unit.size
    end
  end
  joined = placed.sort_by(&:first).map { |_, unit| norm.call(unit) }.join(" ")
  errors << "#{where}の本文に、どの項目にも段落にも入らない部分がある" unless norm.call(body) == joined
end

# 全文が want と違えば、ずれ始めた位置と前後を errors に積む。
compare = lambda do |where, label, actual, want|
  next if actual == want

  at = (0...[actual.size, want.size].min).find { |i| actual[i] != want[i] } || [actual.size, want.size].min
  from = [at - 10, 0].max
  errors << "#{where}の#{label}の全文が期待と違う (#{at + 1} 文字目から。期待 #{want[from, 40].inspect}、実際 #{actual[from, 40].inspect})"
end

# 1〜3: BUDGET.md の「判定の順番」。
order_body = MU.section(budget, ORDER)
order_where = "#{budget_rel} の「#{ORDER}」"
if order_body.nil?
  errors << "#{budget_rel} に「#{ORDER}」の節が無い"
else
  items = numbered.call(order_body)
  labels = items.map { |item| item[NUMBERED, 1] }
  errors << "#{order_where}の番号付きの項目の番号が #{labels.inspect} (1〜4 のはず)" unless labels == %w[1 2 3 4]
  rule4 = items.select { |item| item[NUMBERED, 1] == "4" }
  if rule4.size == 1
    compare.call(order_where, "4", norm.call(rule4[0]), EXPECTED_RULE4)
  else
    errors << "#{order_where}に、番号 4 の項目が #{rule4.size} 個ある (1 個のはず)"
  end
  plains = numbered_plains.call(order_body)
  if plains.size == EXPECTED_RULE_PLAINS.size
    plains.zip(EXPECTED_RULE_PLAINS).each_with_index do |(have, want), i|
      compare.call(order_where, "#{i + 1} 個目の段落", norm.call(have), want)
    end
  else
    errors << "#{order_where}の項目でない段落が #{plains.size} 個ある (#{EXPECTED_RULE_PLAINS.size} 個のはず)"
  end
  covered.call(order_where, order_body, [items, plains])
end

# 4: `personal-usage-plan` は 4 の中の 1 回だけ。使い切りのモードの節には、週の設定を読む文を置かない。
mentions = MU.squash(budget).scan("personal-usage-plan").size
errors << "#{budget_rel} に、`personal-usage-plan` が #{mentions} 回出る (判定の順番の 4 の 1 回だけのはず)" if mentions != 1
exhaust_body = MU.section(budget, EXHAUST)
if exhaust_body.nil?
  errors << "#{budget_rel} に「#{EXHAUST}」の節が無い"
else
  ["personal-usage-plan", "週の設定"].each do |word|
    errors << "#{budget_rel} の「#{EXHAUST}」に、#{word.inspect} がある" if MU.squash(exhaust_body).include?(word)
  end
end

# 5: 読むだけで書かない。設定を書く subcommand を書かない。
[[budget_rel, budget], [skill_rel, skill]].each do |rel, text|
  %w[set clear].each do |sub|
    if MU.squash(text).include?("personal-usage-plan#{sub}") || MU.code_spans(text).include?(sub)
      errors << "#{rel} に、設定を書く `#{sub}` がある (読むのは `show` だけ)"
    end
  end
end

# 6〜8: SKILL.md の項目と節の形。
skill_section = lambda do |heading|
  body = MU.section(skill, heading)
  errors << "#{skill_rel} に「#{heading}」の節が無い" if body.nil?
  body
end

EXPECTED_ITEMS.each do |heading, label, head, want|
  body = skill_section.call(heading)
  next if body.nil?
  hits = MU.items(body).select { |item| norm.call(item).start_with?(head) }
  if hits.size == 1
    compare.call("#{skill_rel} の「#{heading}」", label, norm.call(hits[0]), want)
  else
    errors << "#{skill_rel} の「#{heading}」に、#{label} (#{head.inspect} で始まる項目) が #{hits.size} 個ある (1 個のはず)"
  end
end

ITEM_COUNTS.each do |heading, want|
  body = skill_section.call(heading)
  next if body.nil?
  where = "#{skill_rel} の「#{heading}」"
  items = MU.items(body)
  errors << "#{where}の top-level の項目が #{items.size} 個ある (#{want} 個のはず)" if items.size != want
  plains = MU.plains(body).reject { |chunk| norm.call(chunk).empty? }
  expected = EXPECTED_SKILL_PLAINS.fetch(heading)
  if plains.size == expected.size
    plains.zip(expected).each_with_index do |(have, exp), i|
      compare.call(where, "#{i + 1} 個目の段落", norm.call(have), exp)
    end
  else
    errors << "#{where}の項目でない段落が #{plains.size} 個ある (#{expected.size} 個のはず)"
  end
  covered.call(where, body, [items, plains])
end

# 9: SKILL.md の `personal-usage-plan` は、副作用の項目の 1 回だけ。
mentions = MU.squash(skill).scan("personal-usage-plan").size
errors << "#{skill_rel} に、`personal-usage-plan` が #{mentions} 回出る (副作用の項目の 1 回だけのはず)" if mentions != 1

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-sweep-test"
