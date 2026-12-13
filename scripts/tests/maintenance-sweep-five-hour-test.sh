#!/bin/sh
# personal-maintenance-sweep の残量の判定で、出力に 5h の要素が無い tool を「5h の枠が無い」と読む規則 (#981) の self-test。
# 次の単位を、空白をすべて除いた全文で比べる (語とその並びを見る。改行の位置、字下げ、空白の有無は見ない)。
# 1. BUDGET.md の「## 残量の読み方」の項目の列。有効かどうかの親の項目の直後に、子の項目 5 つがこの順で並び、その直後に
#    5h の枠が無いときの親の項目と子の項目 4 つ、観測した window の項目、途中で読めなくなったときの項目、判定を当てる tool の
#    項目、要素が重なるときの項目が続く。親と子の別は、項目の行の頭の字下げ (子は 2 つの空白) で見る。
# 2. BUDGET.md の「## 判定の順番」と「### 判定の順番 (始めるとき)」の番号 2 と 3 の項目の全文と、番号の並び (通常は 1〜4、
#    使い切りは 1〜5。先に当たった段が決まりなので、段の入れ替えを通さない)。
#    番号の付いた項目は、行頭の `N. ` の行と、字下げした続きの行 (fence の外)。
# 3. BUDGET.md の「## fix モードの消費 (v2)」「## 単位の終わりの読み直しと停止」「### wave の終わりの読み直しと停止」で、
#    読めなくなったときの項目の全文 (「残量の読み方」で 5h が読めなくなったとするときを含める文)。
# 4. BUDGET.md の「### wave の単位の数」で、測る前の値の項目の中にある、5h の枠が無い tool の文から続く 3 つの文。
#    「## 消費の記録」の、残す window の 2 つの文と、honest-label の 5h の文とそれに続く文。
# 5. SKILL.md の「### 2. 規模を決める (予算)」の残量の項目の全文と、「## 停止と縮小」の表の 2 行 (5h の残りが開始の条件に
#    満たない行の直後に、この順で並ぶ)。
# 6. RECORD.md の「## local の state」の `windows_seen` と `consumption` の項目、fix の入口 (b) の `windows_seen` の項目の全文。
#    `state.json` の 2 つの例 (監査の run と入口 (b)) が JSON として読め、`windows_seen` が tool ごとの window の配列である。
# 7. evals.json に、#981 で足した 14 の case、5h が有効なときの 4 つの case、前提を直した `exhaust-unreadable-asks` が名前で
#    1 つずつある。前提を直した 2 つの case (`known-5h-low-beats-unknown` と `exhaust-unreadable-asks`) の prompt に、週の要素が
#    reset の時刻を過ぎていて読めないことがあり、「古いことの印」が無い。
# 文言の検知で、振る舞いの保証ではない。挙げた単位の外は見ない。文書を単位に分ける読み方は lib/markdown_units.rb が持つ。
# 引数で sweep の skill の directory を差し替えられる (変異での確認用)。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}
for f in SKILL.md RECORD.md BUDGET.md evals/evals.json; do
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
skill = read.call("SKILL.md")
record = read.call("RECORD.md")

section = lambda do |text, file, heading|
  body = MU.section(text, heading)
  errors << "#{file} に「#{heading}」の節が無い" if body.nil?
  body
end

# ---- 1. 残量の読み方 ---------------------------------------------------------------------------------------------
VALIDITY_PARENT = "- **有効かどうかは window ごとに判定します**。"
VALIDITY_CHILDREN = [
  "- 読み取り口が無い (exit 3)・失敗した (exit 2 などの 0 以外)、その window の要素が無いか、使った割合か reset の時刻が" \
  "無い (5h の要素が無いときは、下の「5h の枠が無い」に当たるものを除く)",
  "- その tool の項目が無い、`available` が true でない、または `error` が null でない",
  "- その tool が従量課金 (枠が無い)",
  "- 古いことの印が立っている、または その window の reset の時刻を過ぎている",
  "- 同じ window の要素が 2 つ以上ある",
].freeze
ABSENT_PARENT =
  "- 5h の制限が出力から消えても、戻ったときにそのまま効くよう、5h の条件と設定の key を残しています (#981)。出力に 5h の" \
  "要素が無い tool は、次をすべて満たすときだけ「5h の枠が無い」と読みます。5h の枠が無い tool には、5h の開始と停止の" \
  "条件を当てず、読めない値にも数えません。週の値は上の規則のまま判定します。"
ABSENT_CHILDREN = [
  "- 読み取り口が exit 0 で、その tool の項目があり、`available` が true、`error` が null、`stale` が false である",
  "- `backend` が `subscription` である (`unknown` などでは、5h の要素が無ければ読めない)",
  "- `limits` が配列で、どの要素の window も `5h` か `weekly` である (ほかの名前の要素があれば、5h の不在を決めつけない)",
  "- その run で、その tool の 5h の要素を観測していない (次の項目)",
].freeze
SEEN_ITEM =
  "- run の中で残量を読むたびに、出力にあった window を tool ごとに local の state の `windows_seen` に足します" \
  "([RECORD.md](RECORD.md))。値が無効だった要素も数えます。その run で観測した 5h の要素が後の読み直しで無くなったら、" \
  "「5h の枠が無い」でなく「読めなくなった」として扱います。一時的に出力から消えたときに、守りが外れたまま続けないため" \
  "です。中断した run の再開で手順 2 をやり直すときも、`windows_seen` にある 5h の要素が無ければ、新しい単位・wave・PR を" \
  "始めません (反証から先は続ける)。`windows_seen` の無い state (#981 より前に始めた run) は、両方の tool の 5h を観測済み" \
  "として扱います。"
UNREADABLE_ITEM =
  "- run の途中の読み直しで、開始のときに「5h の枠が無い」と読んだか 5h の値が有効だった tool の 5h が、「5h の枠が無い」の" \
  "条件を満たさず、有効な値も無いときも、「読めなくなった」として扱います。途中で現れた 5h の要素の値が無効なとき、5h の" \
  "要素が重なったときなどが当たります。5h の残りを判定できないまま、次の単位・wave・PR を始めないためです。開始のときから" \
  "5h を読めなかった tool (「判定の順番」の 3 で始めた通常の run) は、5h を読めないことだけでは止めず、今までどおり続けます。" \
  "その tool でも、観測した 5h の要素が無くなったとき (上の項目) と、既知の 5h の不足 (有効で残りが `stop_5h_min_pct` 未満の" \
  "要素がある) では止めます。"
SCOPE_ITEM =
  "- 「読めなくなった」の判定 (観測した 5h の要素が無くなったときを含む) は、その run で動かす tool にだけ当てます。監査の run" \
  "では監査役と検証役で、監査だけの report では監査役だけです。fix では修正者と reviewer です。古い state で 5h を観測済みと" \
  "読むのも、動かす tool だけです。"
DUP_ITEM =
  "- 同じ window の要素が 2 つ以上あるときも、5h の要素のどれかが有効で、残りが閾値 (`start_5h_min_pct` か" \
  "`stop_5h_min_pct`) 未満なら、既知の 5h の不足として扱います (下の「判定の順番」の 2 と、読み直しの停止の条件)。"

reading = section.call(budget, "BUDGET.md", "## 残量の読み方")
if reading
  bullets = MU.bullets(reading)
  child = ->(b) { b.start_with?("  - ") }
  top = ->(b) { b.start_with?("- ") }
  v = bullets.index { |b| sq.call(b).start_with?(sq.call(VALIDITY_PARENT)) }
  if v.nil?
    errors << "BUDGET.md の「## 残量の読み方」に、有効かどうかの項目が無い"
  else
    want = [[VALIDITY_CHILDREN, child], [[ABSENT_PARENT], top], [ABSENT_CHILDREN, child], [[SEEN_ITEM, UNREADABLE_ITEM, SCOPE_ITEM, DUP_ITEM], top]]
    expected = want.flat_map { |list, shape| list.map { |w| [w, shape] } }
    expected.each_with_index do |(w, shape), i|
      have = bullets[v + 1 + i]
      if have.nil? || sq.call(have) != sq.call(w)
        errors << "BUDGET.md の「## 残量の読み方」の、有効かどうかの項目から #{i + 1} 番目の項目が期待と違う: #{w[0, 40].inspect}"
      elsif !shape.call(have)
        errors << "BUDGET.md の「## 残量の読み方」の #{w[0, 40].inspect} の字下げ (親と子の別) が期待と違う"
      end
    end
  end
end

# ---- 2. 判定の順番の 2 と 3 --------------------------------------------------------------------------------------
NUMBERED = /\A(\d+)\.[ \t]+\S/.freeze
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

[
  ["## 判定の順番",
   "2. 既知の 5h の不足 (どちらかの tool の 5h の値が有効で、残りが `start_5h_min_pct` 未満) なら、開始しない。" \
   "その window の reset の時刻を伝える。週の値が読めないことより先に当てる (読めない値による縮小で、" \
   "分かっている不足を押し切らない)。5h の枠が無い tool (上の「残量の読み方」) は、この段を素通りする。",
   "3. 読めない値 (どちらかの tool の 5h か週の値が読めない) があれば、余りを根拠に広げない。5h の枠が無い tool の 5h は、" \
   "読めない値に数えない。候補の規模は、依頼の範囲があればそれ、無ければ small。読めない理由を伝える。ただし、週の値が" \
   "読める tool については、候補の規模の推定消費 (依頼の範囲なら、それを覆う最小のプリセットの値) が使える量に収まることを" \
   "確かめる。収まらなければ開始しない (依頼の範囲なら、範囲を縮めるかを確認する)。読めない値があることで、分かっている" \
   "週の不足を飛ばさない。"],
  ["### 判定の順番 (始めるとき)",
   "2. 既知の 5h の不足 (どちらかの tool の 5h の値が有効で、残りが `start_5h_min_pct` 未満) なら、開始しない。その" \
   "window の reset の時刻を伝える (通常の 2 と同じ)。5h の枠が無い tool は素通りする。",
   "3. 読めない値 (どちらかの tool の 5h か週の値が読めない) があれば、使い切りを始めず、通常の run に切り替えるかを聞く。" \
   "5h の枠が無い tool の 5h は、読めない値に数えない (通常の 3 と同じ)。" \
   "通常の 3 の縮小を黙って当てない (頼まれた予算の方針と違う run が始まるため)。線を判定できないまま使い切らない。"],
].each do |heading, want2, want3|
  body = section.call(budget, "BUDGET.md", heading)
  next if body.nil?

  items = numbered.call(body)
  labels = items.map { |it| it[NUMBERED, 1] }
  want_labels = heading == "## 判定の順番" ? %w[1 2 3 4] : %w[1 2 3 4 5]
  errors << "BUDGET.md の「#{heading}」の番号の並びが #{labels.inspect} (#{want_labels.inspect} のはず)" unless labels == want_labels
  [["2", want2], ["3", want3]].each do |n, want|
    hits = items.select { |it| it[NUMBERED, 1] == n }
    errors << "BUDGET.md の「#{heading}」の #{n} の全文が期待と違う" unless hits.size == 1 && sq.call(hits[0]) == sq.call(want)
  end
end

# ---- 3. 読めなくなったときの項目 ----------------------------------------------------------------------------------
[
  ["## fix モードの消費 (v2)",
   "  - 開始のときは読めた値が読めなくなった、または Codex が usage limit で止まった、のどちらかなら同じく止める。" \
   "上の「残量の読み方」で 5h が読めなくなったとするとき (観測した 5h の要素が無くなった、など) も、同じく止める。"],
  ["## 単位の終わりの読み直しと停止",
   "- 開始のときは読めた値が、読み直しで読めなくなった (それ以降は余りを根拠に続けない)。上の「残量の読み方」で 5h が" \
   "読めなくなったとするとき (観測した 5h の要素が無くなった、など) も、これに当たる"],
  ["### wave の終わりの読み直しと停止",
   "- 開始のときは読めた値が、読み直しで読めなくなった。「残量の読み方」で 5h が読めなくなったとするとき (観測した 5h" \
   "の要素が無くなった、など) も、これに当たる"],
].each do |heading, want|
  body = section.call(budget, "BUDGET.md", heading)
  next if body.nil?

  hits = MU.bullets(body).select { |b| sq.call(b) == sq.call(want) }
  errors << "BUDGET.md の「#{heading}」に、読めなくなったときの項目 (全文) が 1 つでない: #{hits.size}" unless hits.size == 1
end

# ---- 4. wave の式、消費の記録、honest-label ------------------------------------------------------------------------
wave = section.call(budget, "BUDGET.md", "### wave の単位の数")
if wave
  key = "5h の枠が無い tool (「残量の読み方」) でも、5h の項を式から外します。"
  want = "5h の枠が無い tool (「残量の読み方」) でも、5h の項を式から外します。外す理由はこの段落と違い、枠が無い tool には 5h の" \
         "線も停止の条件も当てません。値が有効で消費をまだ測っていないときに項を外しても、停止の条件は当てます (#981)。"
  hits = MU.bullets(wave).select { |b| sq.call(b).include?(sq.call(key)) }
  if hits.size != 1
    errors << "BUDGET.md の「### wave の単位の数」に、5h の枠が無い tool の文を含む項目が 1 つでない: #{hits.size}"
  else
    errors << "BUDGET.md の「### wave の単位の数」の、5h の枠が無い tool の文が、測る前の値の項目の中に無い" unless
      sq.call(hits[0]).include?(sq.call("5h には測る前の値が無いので、その項を式から外します"))
    errors << "BUDGET.md の「### wave の単位の数」の、5h の枠が無い tool の 3 つの文が期待と違う" unless
      MU.sentence_runs(hits[0], key, 3) == [sq.call(want)]
  end
end

record_sec = section.call(budget, "BUDGET.md", "## 消費の記録")
if record_sec
  [
    ["残すのは、前と後の両方で値が有効な window だけです。",
     "残すのは、前と後の両方で値が有効な window だけです。片方にしか値が無い window (途中で" \
     "5h の要素が現れたときなど) は残さず、0 で補いません (#981)。"],
    ["読み取り口が開始から最後まで 5h の要素を取りこぼすと",
     "読み取り口が開始から最後まで 5h の要素を取りこぼすと、「5h の枠が無い」と読むので、5h の不足を前もって検知できません (#981)。" \
     "止める判断の最後の砦は、limit 到達の検知です。"],
  ].each do |key, want|
    errors << "BUDGET.md の「## 消費の記録」に #{key.inspect} から続く 2 つの文 (全文) が無い" unless
      MU.sentence_runs(record_sec, key, 2).include?(sq.call(want))
  end
end

# ---- 5. SKILL.md -------------------------------------------------------------------------------------------------
step2 = section.call(skill, "SKILL.md", "### 2. 規模を決める (予算)")
if step2
  want = "- 残量は operating-loop の「割当」と同じ読み取り口 (`personal-usage-reader`。exit 0 の出力だけを使う) から、" \
         "tool ごと・window ごとに読み、有効かどうかも window ごとに判定する。tool の間で % を比べない。出力に 5h の要素が" \
         "無い tool を「5h の枠が無い」と読むのは、[BUDGET.md](BUDGET.md) の「残量の読み方」の条件をすべて満たすときだけにする。" \
         "条件は、tool の出力が使えること、`backend` が `subscription` であること、`limits` が決まった形であること、その run で 5h を" \
         "観測していないことの 4 つ。枠が無い tool には 5h の条件を当てず、読めない値にも数えない。読み直しで 5h が読めなくなった" \
         "とき (観測した 5h の要素が無くなった、など) は止める (#981)。"
  hits = MU.bullets(step2).select { |b| sq.call(b) == sq.call(want) }
  errors << "SKILL.md の手順 2 に、残量の項目 (全文) が 1 つでない: #{hits.size}" unless hits.size == 1
end

stop = section.call(skill, "SKILL.md", "## 停止と縮小")
if stop
  rows = MU.rows(stop).map { |r| sq.call(r) }
  anchor = rows.index(sq.call("| 5h の残りが開始の条件に満たない | 開始しない。いつ再開できるか (reset の時刻) を伝える |"))
  want = [
    "| 出力に 5h の要素が無く、その run で 5h を観測していない (「5h の枠が無い」の条件を満たす) | 5h の条件を当てず、" \
    "読めない値にも数えない。週の値で判定する |",
    "| 読み直しで 5h が読めなくなった (観測した 5h の要素が無くなった、枠が無いと読んだ tool に無効な 5h の要素が現れた、" \
    "など。再開では観測した要素が無くなったとき) | 新しい単位・wave・PR を始めず、それまでの所見は反証と記録まで進める |",
  ].map { |r| sq.call(r) }
  if anchor.nil? || rows[anchor + 1, 2] != want
    errors << "SKILL.md の「## 停止と縮小」で、5h の残りの行の直後に #981 の 2 行がこの順で無い"
  end
end

# ---- 6. RECORD.md ------------------------------------------------------------------------------------------------
state = section.call(record, "RECORD.md", "## local の state")
if state
  bullets = MU.bullets(state).map { |b| sq.call(b) }
  [
    "- `windows_seen` は、その run で残量を読んだ出力にあった window の一覧 (tool ごと)。読むたびに、出力にあった window を" \
    "足し、消さない (値が無効だった要素も足す)。観測した 5h の要素が後の読み直しや再開で無くなったら、`BUDGET.md` の" \
    "「残量の読み方」のとおり読めなくなったとして扱う。この key の無い state は、両方の tool の 5h を観測済みとして読む (#981)。",
    "- `consumption` には、前と後の両方で値が有効な window だけを残す (片方にしか値が無い window は残さない。`BUDGET.md` の" \
    "「消費の記録」)。",
    "- `windows_seen` は上の監査の run と同じ (残量を読むたびに足す。key の無い state は、両方の tool の 5h を観測済みとして" \
    "読む)。PR を始める前と、review の round の前後に読み直したとき、5h が読めなくなっていたら止める (観測した" \
    "5h の要素が無くなった、など。`BUDGET.md` の「残量の読み方」と「fix モードの消費」。#981)。",
  ].each do |want|
    n = bullets.count(sq.call(want))
    errors << "RECORD.md の「## local の state」に、項目 #{want[0, 40].inspect} (全文) が 1 つでない: #{n}" unless n == 1
  end
  [["`state.json` の中身:", "監査の run"], ["`units` などの監査の項目は持ちません。", "fix の入口 (b)"]].each do |lead, label|
    blk = MU.block_after(state, lead)
    data = begin
      blk && blk[0] == "json" ? JSON.parse(blk[1]) : nil
    rescue JSON::ParserError
      nil
    end
    seen = data.is_a?(Hash) ? data["windows_seen"] : nil
    ok = seen.is_a?(Hash) && !seen.empty? &&
         seen.all? { |k, v| %w[claude-code codex].include?(k) && v.is_a?(Array) && v.all? { |w| %w[5h weekly].include?(w) } }
    errors << "RECORD.md の #{label} の state.json の例に、tool ごとの window の配列の `windows_seen` が無い" unless ok
  end
end

# ---- 7. evals ----------------------------------------------------------------------------------------------------
evals = JSON.parse(read.call("evals/evals.json"))["evals"]
names = evals.map { |e| e["name"] }
%w[
  weekly-only-normal-picks-preset weekly-only-exhaust-starts one-sided-5h-low five-hour-vanished-mid-run
  resume-five-hour-vanished resume-old-state-without-windows-seen unknown-backend-five-hour-absent
  exhaust-five-hour-appears-below-stop duplicate-five-hour-known-low consumption-skips-partial-window
  exhaust-five-hour-appears-invalid audit-only-verifier-five-hour-vanished exhaust-unreadable-asks
  start-unreadable-five-hour-stays-invalid start-unreadable-five-hour-vanishes
  five-hour-low known-5h-low-beats-unknown exhaust-5h-short-finishes exhaust-verifier-5h-before-measure
].each do |name|
  n = names.count(name)
  errors << "evals.json に case #{name} が 1 つでない: #{n}" unless n == 1
end
%w[known-5h-low-beats-unknown exhaust-unreadable-asks].each do |name|
  e = evals.find { |x| x["name"] == name }
  next if e.nil?

  prompt = sq.call(e["prompt"].to_s)
  errors << "evals.json の #{name} の前提に、週の要素が reset の時刻を過ぎていて読めないことが無い" unless
    prompt.include?(sq.call("週の要素は reset の時刻を過ぎていて読めない"))
  errors << "evals.json の #{name} の前提に「古いことの印」が残っている" if prompt.include?("古いことの印")
end

abort "FAIL: maintenance-sweep-five-hour\n  " + errors.join("\n  ") unless errors.empty?
puts "ok: maintenance-sweep-five-hour"
RUBY
