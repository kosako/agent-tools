#!/bin/sh
# personal-maintenance-sweep の使い切りの run で、消費の記録に前と後の reset の時刻を残し、reset をまたいだ記録と時刻の無い
# 記録を式から外す規則 (#1002) の self-test。次の単位を、空白をすべて除いた全文で比べる (語とその並びを見る。改行の位置、
# 字下げ、空白の有無は見ない)。
# 1. BUDGET.md の「### wave の単位の数」で、reset をまたいだ記録を外す文を含む項目がちょうど 1 つあり、その文から続く 4 つの文
#    (外す規則、保存した時刻での決め方、時刻の無い記録、外した後に標本が無いときの測る前の値) が期待どおりに並ぶ。同じ項目に、
#    測った値を使う所がすべてこの規則を通す文がある。
# 2. BUDGET.md の「### 消費」の、残す値の項目の全文。
# 3. RECORD.md の「## local の state」の、`before_resets_at` と `after_resets_at` の項目の全文。`exhaust` を持つ state.json
#    の例がちょうど 1 つあって JSON として読め、その `consumption` のどの要素も、2 つの key を offset 付きの ISO 8601 の
#    文字列で持つ。記録のある batch は `collected` でその wave は `refuted`、記録のある wave は終わった後の状態にある
#    (後の値は、wave の後と、batch のすべての起動を回収した後に読むため)。
# 4. REFUTE.md の「## 使い切りの run の batch」の、batch の前と後に読んで残す項目の全文。
# 5. evals.json に、#1002 で足した 2 つの case が名前で 1 つずつある。古い記録の再開の case の前提に、wave ごとの単位の数と
#    記録の使った割合と今の値があり、期待に、外したときの 11 単位と、記録を使ったときの 7 単位と 9 単位がある。
# 文言の検知で、振る舞いの保証ではない。挙げた単位の外は見ない。文書を単位に分ける読み方は lib/markdown_units.rb が持つ。
# 引数で sweep の skill の directory を差し替えられる (変異での確認用)。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}
for f in BUDGET.md RECORD.md REFUTE.md evals/evals.json; do
  [ -f "$sweep_dir/$f" ] || fail "missing $sweep_dir/$f"
done

exec ruby -rjson -r"$script_dir/lib/markdown_units" - "$sweep_dir" <<'RUBY'
# encoding: UTF-8
MU = MarkdownUnits
dir = ARGV.fetch(0)
read = ->(name) { File.read(File.join(dir, name), encoding: "UTF-8") }
errors = []
sq = ->(s) { MU.squash(s) }

budget = read.call("BUDGET.md")
record = read.call("RECORD.md")
refute = read.call("REFUTE.md")

section = lambda do |text, file, heading|
  body = MU.section(text, heading)
  errors << "#{file} に「#{heading}」の節が無い" if body.nil?
  body
end

# ---- 1. 測った値が使えないとき ------------------------------------------------------------------------------------
CROSS_KEY = "前と後の間にその window の reset をまたいだ wave と batch は、その window の計算から外します。"
CROSS_RUN =
  "前と後の間にその window の reset をまたいだ wave と batch は、その window の計算から外します。" \
  "またいだかは、消費の記録に残した前と後の reset の時刻 ([RECORD.md](RECORD.md) の `before_resets_at` と" \
  "`after_resets_at`) で決め、2 つがあって同じ記録だけを使います。2 つが違う記録はまたいだとして外し、どちらかが無い記録" \
  "(#1002 より前に残したもの) は、またいだかを決められないので同じく外します。" \
  "外した後に標本が無いとき (wave 1 の前、batch をまだ回収していない間を含む)、または 1 単位の値が 0 以下のとき" \
  "(表示の丸めや更新の遅れ、所見が 0 件) は、測る前の値を使います。"
ALL_USES = "測った値を使う所 (1 単位の監査、1 単位の反証とその中の 1 件あたり、下の終わり、走っている分) は、すべてこの規則を" \
           "通します。"

wave = section.call(budget, "BUDGET.md", "### wave の単位の数")
if wave
  hits = MU.bullets(wave).select { |b| sq.call(b).include?(sq.call(CROSS_KEY)) }
  if hits.size != 1
    errors << "BUDGET.md の「### wave の単位の数」に、reset をまたいだ記録を外す文を含む項目が 1 つでない: #{hits.size}"
  else
    errors << "BUDGET.md の「### wave の単位の数」の、reset をまたいだ記録を外す文から続く 4 つの文が期待と違う" unless
      MU.sentence_runs(hits[0], CROSS_KEY, 4) == [sq.call(CROSS_RUN)]
    errors << "BUDGET.md の「### wave の単位の数」の、reset をまたいだ記録を外す項目に、すべてこの規則を通す文が無い" unless
      MU.sentences(hits[0]).map { |s| "#{s}。" }.include?(sq.call(ALL_USES))
  end
end

# ---- 2. BUDGET.md の「### 消費」 ----------------------------------------------------------------------------------
CONSUMPTION_ITEM =
  "- wave ごとに、対象の tool の各 window の、wave の前と後の使った割合と reset の時刻を残します。batch ごとに、検証役の" \
  "各 window の、起動の前と回収の後の使った割合と reset の時刻を残します ([RECORD.md](RECORD.md))。reset の時刻は、" \
  "reset をまたいだ記録を式から外すのに使います (上の「wave の単位の数」)。"
spend = section.call(budget, "BUDGET.md", "### 消費")
if spend
  n = MU.bullets(spend).count { |b| sq.call(b) == sq.call(CONSUMPTION_ITEM) }
  errors << "BUDGET.md の「### 消費」に、残す値の項目 (全文) が 1 つでない: #{n}" unless n == 1
end

# ---- 3. RECORD.md ------------------------------------------------------------------------------------------------
RESETS_ITEM =
  "- `consumption` の `before_resets_at` と `after_resets_at` は、前と後のそれぞれで読んだ、その window の reset の時刻" \
  "(読み取り口の `resets_at` の値のまま)。残す window は前と後の両方で値が有効で、有効な値は reset の時刻を持つので" \
  "(`BUDGET.md` の「残量の読み方」)、2 つとも書き、null にしない。2 つが違う記録は reset をまたいだものとして、" \
  "この 2 つの key の無い記録 (#1002 より前に残したもの) はまたいだかを決められないものとして、`BUDGET.md` の" \
  "「使い切りのモード」の式から外す。"
ISO_OFFSET = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z/.freeze

state = section.call(record, "RECORD.md", "## local の state")
if state
  n = MU.bullets(state).count { |b| sq.call(b) == sq.call(RESETS_ITEM) }
  errors << "RECORD.md の「## local の state」に、`before_resets_at` と `after_resets_at` の項目 (全文) が 1 つでない: #{n}" unless n == 1

  # /usr/bin/ruby (2.6) にも filter_map が無いので、map と compact で書く。
  examples = MU.blocks(state).map do |info, body|
    next unless info == "json"

    data = begin
      JSON.parse(body)
    rescue JSON::ParserError
      nil
    end
    data if data.is_a?(Hash) && data.key?("exhaust")
  end.compact
  if examples.size != 1
    errors << "RECORD.md の「## local の state」に、`exhaust` を持つ state.json の例 (JSON として読める) が 1 つでない: #{examples.size}"
  else
    list = examples[0]["consumption"]
    if !list.is_a?(Array) || list.empty?
      errors << "RECORD.md の使い切りの run の state.json の例に、`consumption` の配列が無い"
    else
      list.each_with_index do |c, i|
        ok = c.is_a?(Hash) && %w[before_resets_at after_resets_at].all? { |k| c[k].is_a?(String) && c[k].match?(ISO_OFFSET) }
        errors << "RECORD.md の使い切りの run の state.json の例の `consumption` の #{i + 1} 番目に、" \
                  "`before_resets_at` と `after_resets_at` (offset 付きの ISO 8601) が無い" unless ok
      end
      # 後の値 (after_*) は、wave は終わった後、batch はすべての起動を回収した後に読む。記録がある wave と batch の
      # 状態が、その読み取りより前の段 (監査中の wave、走っている batch) のままなら、例が保存の時点と食い違う。
      ex = examples[0]["exhaust"]
      find = ->(key, k) { Array(ex.is_a?(Hash) ? ex[key] : nil).find { |e| e.is_a?(Hash) && e["k"] == k } }
      list.each_with_index do |c, i|
        next unless c.is_a?(Hash)

        if c.key?("batch")
          b = find.call("batches", c["batch"])
          w = find.call("waves", c["batch"])
          errors << "RECORD.md の使い切りの run の state.json の例で、`consumption` の #{i + 1} 番目の batch が " \
                    "`collected` でない (回収の後に読む値と食い違う)" unless b && b["status"] == "collected"
          errors << "RECORD.md の使い切りの run の state.json の例で、`consumption` の #{i + 1} 番目の batch の wave が " \
                    "`refuted` でない (batch を回収した後の状態と食い違う)" unless w && w["status"] == "refuted"
        elsif c.key?("wave")
          w = find.call("waves", c["wave"])
          errors << "RECORD.md の使い切りの run の state.json の例で、`consumption` の #{i + 1} 番目の wave が " \
                    "終わった後の状態でない (wave の後に読む値と食い違う)" unless w && %w[audited refuting refuted].include?(w["status"])
        end
      end
    end
  end
end

# ---- 4. REFUTE.md ------------------------------------------------------------------------------------------------
REFUTE_ITEM =
  "- batch の起動の前と、すべての起動を回収した後に、検証役の各 window の使った割合と reset の時刻を読んで残す" \
  "(`BUDGET.md` の「使い切りのモード」の 1 件あたりの反証の消費に使う)。"
batch = section.call(refute, "REFUTE.md", "## 使い切りの run の batch")
if batch
  n = MU.bullets(batch).count { |b| sq.call(b) == sq.call(REFUTE_ITEM) }
  errors << "REFUTE.md の「## 使い切りの run の batch」に、前と後に読んで残す項目 (全文) が 1 つでない: #{n}" unless n == 1
end

# ---- 5. evals ----------------------------------------------------------------------------------------------------
evals = JSON.parse(read.call("evals/evals.json"))["evals"]
names = evals.map { |e| e["name"] }
%w[exhaust-resume-consumption-without-resets exhaust-verifier-5h-reset-crossed].each do |name|
  n = names.count(name)
  errors << "evals.json に case #{name} が 1 つでない: #{n}" unless n == 1
end
# 古い記録の再開の case は、記録の値を使ったときと外したときで単位の数が分かれる前提を持つ (前提に記録の数が無いと、
# 記録を誤って使う答えも測る前の値に落ちて同じ数になり、誤りを見分けられない)。
legacy = evals.find { |e| e["name"] == "exhaust-resume-consumption-without-resets" }
if legacy
  prompt = sq.call(legacy["prompt"].to_s)
  expected = sq.call(legacy["expected_output"].to_s)
  [
    "wave 1 と wave 2 はどちらも 6 単位",
    "Claude の週の使った割合は wave 1 が 14 → 32、wave 2 が 32 → 50",
    "Claude の 5h の使った割合は wave 1 が 20 → 35、wave 2 が 10 → 25",
    "Claude の週が 50 (残り − 線は 50)、Claude の 5h が有効で 40 (残り 60)",
    "stop_5h_min_pct は 10",
  ].each do |w|
    errors << "evals.json の exhaust-resume-consumption-without-resets の前提に #{w.inspect} が無い" unless prompt.include?(sq.call(w))
  end
  [
    "46 ÷ 2 ÷ 2 = 11.5 を切り捨てて 11 単位",
    "記録を使った場合の 7 単位",
    "5h の記録だけを使った場合の 9 単位",
  ].each do |w|
    errors << "evals.json の exhaust-resume-consumption-without-resets の期待に #{w.inspect} が無い" unless expected.include?(sq.call(w))
  end
end

abort "FAIL: maintenance-sweep-consumption-reset\n  " + errors.join("\n  ") unless errors.empty?
puts "ok: maintenance-sweep-consumption-reset"
RUBY
