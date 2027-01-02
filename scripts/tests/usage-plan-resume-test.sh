#!/bin/sh
# 週の設定 (#941) を、resume の現在地に 1 行添える句を検査する。personal-resume-project の SKILL.md で、次を固定する。
# - 「## 副作用と組み合わせ」の副作用の項目: status-only の read-only の宣言に、`personal-usage-plan show` で週の設定を
#   読むことが入っている。
# - 「### 2. 直近の状況を集める」の週の設定の項目: 読む command、exit 0 のときだけ `summary` を使うこと、`set` と `clear` を
#   呼ばずに status-only でも読むこと、exit 0 以外と script が無い・起動できないときは何も足さず、質問にせず、作業を止めない
#   こと、段の意味と効く範囲の正本の参照。
# - 「### 3. 現在地をまとめて提示する」の週の設定の項目: exit 0 のときだけ `summary` の 1 行を添えること、読めないときは何も
#   足さず質問にもしないこと、着手の authorization と割当の決定に使わないこと、session の中のユーザーの指示が優先すること、
#   使い切りでも何も起動せず、使い切る run の提案もしないこと。
# - 「### 4. 着手の合意を取る」の割当の要約の文: Codex を worker にする条件に、週の設定で実装を Codex に寄せているときがある。
#   この節は段落だけなので、段落の全文で見る (段落のどこに文を足しても落とすため)。
# - 上の 4 つの節の top-level の項目の数と、項目でない段落の全文 (節に項目や、段落で例外を足す変更を落とすため)。
# - 上の 4 つの節で囲みの数を固定し、項目、段落、囲みを出てくる順につなぐと節の本文全体に一致することを求める。
#   囲みの中身はここでは照合せず、resume-work-listing-test.sh が実行して検査する。
# - file の全体に `personal-usage-plan` の `set` と `clear` の command が無く、「## 実行モード (continuation gate)」は
#   週の設定に触れない。
# この test が全文で比べるのは、次の単位だけ。単位の中の語とその並びを見て、空白の並びは 1 つの空白とみなす。
# - 副作用の項目、手順 2 の週の設定の項目、手順 3 の週の設定の項目 (EXPECTED_ITEMS)。
# - 4 つの節 (副作用、手順 2、手順 3、手順 4) の項目でない段落 (EXPECTED_PLAINS)。
# - 4 つの節の top-level の項目数と囲みの数、項目、段落、囲みの外に本文が無いこと。
# 挙げた単位の中で、語を変える、消す、足す、並びを変える、空白を消す・ずらす、空白の無い所で改行する (語の間に空白が入る)
# 書き換えは落ちる。挙げた単位の外 (比べていない項目の文。手順 2 の workspace の項目など) は、この test の範囲の外で、
# 書き換えても落ちないことがある。単位のほかに見るのは、上の一覧の 2 つ (file の全体の set と clear の command、
# 実行モードの節の週の設定) が無いことだけ。
# Markdown の描き方 (行末の空白 2 つによる改行、行のつなぎ方で決まる子の項目の入れ子、改行の位置) も見ないので、単位の中の
# 語とその並びを変えずに、描き方だけを変える書き換えは通ってよい。
# helper の norm で空白をまとめる。項目は helper の items (子の項目と字下げした続きの行を含む) で、行の頭の `- ` も含めて
# 比べる。期待の全文は、この file の EXPECTED_ITEMS と EXPECTED_PLAINS に 1 か所だけ置く。文書を単位に分ける読み方は
# lib/markdown_units.rb が持つ (#685)。文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
rel = "shared/skills/personal-resume-project/SKILL.md"
text = File.read(File.join(root, rel), encoding: "UTF-8")

EFFECTS = "## 副作用と組み合わせ"
COLLECT = "### 2. 直近の状況を集める"
SHOW = "### 3. 現在地をまとめて提示する"
START = "### 4. 着手の合意を取る"
GATE = "## 実行モード (continuation gate)"

# 節ごとの top-level の項目数と囲みの数。
ITEM_COUNTS = { EFFECTS => 2, COLLECT => 6, SHOW => 6, START => 0 }.freeze
BLOCK_COUNTS = { EFFECTS => 0, COLLECT => 1, SHOW => 0, START => 0 }.freeze

# 期待の全文。空白の並びを 1 つの半角の空白にまとめ、前と後ろの空白を除いた形で書く (行の頭の `- ` を含む)。
# literal は元の行ごとに分け、2 つ目からは頭に空白を 1 つ置く (元の改行が空白 1 つになる所)。
EXPECTED_ITEMS = [
  [EFFECTS, "副作用の項目", "- 副作用: status-only では read-only",
   "- 副作用: status-only では read-only (packet の一覧と herdr の状態の読み取り、品質ループの宣言があるかの読み取り、" \
   " `personal-usage-plan show` で週の設定を読むことを含む)。continuation /" \
   " new-work も明示された scope に限り、外部 knowledge write は別 authorization を要する。"],
  [COLLECT, "週の設定を読む項目", "週の設定 (#941) も読みます。",
   "- 週の設定 (#941) も読みます。配備済みの `personal-usage-plan show` (`<tool home>/agent-tools/scripts/`) を起動し、" \
   " exit 0 のときだけ、stdout に出た JSON の `summary` を使います。読み取りだけで `set` と `clear` は呼ばないので、" \
   " status-only でも行います。exit 0 以外 (exit 3 の設定なしを含む) と、script が無い・起動できないときは、何も足さずに" \
   " 次へ進みます (質問にせず、作業を止めない)。段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」と" \
   " `docs/usage-plan.md` です。"],
  [SHOW, "週の設定の 1 行の項目", "週の設定は、手順 2 で `show` が exit 0 だったときだけ",
   "- 週の設定は、手順 2 で `show` が exit 0 だったときだけ、`summary` の 1 行を添える。exit 0 以外のときと、script が" \
   " 無い・起動できないときは何も足さず、質問にもしない。この 1 行は現在地の表示で、着手の authorization にも、割当の" \
   " 決定にも使わない (割当は `personal-project-operating-loop` の「割当」が決める)。表示した設定と、その session で" \
   " ユーザーが出した指示が食い違うときは、ユーザーの指示に従う。使い切りの tool があっても、ここでは何も起動せず、" \
   " 枠を使い切る run を回すかの提案もしない (提案は、割当の規則のとおり作業の区切りで行う)。"],
].freeze

# 項目でない段落の全文 (出てくる順)。手順 4 の 3 つ目の段落が、割当の要約の文を含む段落。
EXPECTED_PLAINS = {
  EFFECTS => [],
  COLLECT => [
    "入手できる範囲で次を確認します (無いものは飛ばす):",
    "複数ソースが食い違うときは、より新しい時系列のものを優先し、矛盾自体も記録します。packet" \
    " (Issue 単位の現在地) と planning ドキュメント (project 単位) が食い違うときは、Issue 単位は packet、" \
    " project 単位の順番・判断は planning ドキュメントを正本として読み分けます。",
  ],
  SHOW => [
    "集めた情報を次の形で簡潔に提示します。推測と事実を分け、出典を示します:",
  ],
  START => [
    "status-only は手順 3 の提示で停止します。次の一手が明確でも、依頼されていない実作業を開始しません。",
    "continue-work / new-work では、次の一手が複数ありうる、scope が不明、または影響が大きいときだけ、着手前に" \
    " 「これで合っているか / どれから進めるか」を確認します。依頼された scope と次の一手が一意なら、不要な" \
    " 再確認で止まらず、その範囲の作業へ進みます。",
    "continue-work で packet のある Issue を続けるときは、その packet の `依頼` (受け入れ条件・制約) を" \
    " scope として読み、`結果` の最新節と `次の入口` から再開します。続ける packet は、起動 prompt が「packet #N で" \
    " 続けて」のように名指ししたものだけです (手順 2 の規則)。名指しの無い「前回の続き」で packet を見つけたときは、" \
    " その Issue を候補として示して確認し、確認までは `依頼` を scope として着手しません。ただし packet の `worker` が今の agent と" \
    " 違うとき (例: Codex の worker が limit で止まった packet を Claude の session で再開する) は、今の agent が" \
    " 同じ branch に commit を積みません。`personal-project-operating-loop` の「割当」の規則 1 (1 PR = 1 author)" \
    " を当て、元の worker に同じ branch で続けさせる (Codex なら `personal-codex-worker` で起動し直す。reset" \
    " 待ちを含む)、人に渡す、今の agent が新しい branch + 新しい PR で引き継ぐ (割当のやり直し)、のどれかに" \
    " します。new-work で別の agent に worker を" \
    " 割り当てる場面 (委譲) が生じたときも、`personal-project-operating-loop` の「割当」(実装の既定は Claude、" \
    " Codex の worker は人の明示、Claude の枠の枯渇、週の設定で実装を Codex に寄せているときのどれか。残量は枯渇の確認に" \
    " だけ使う) に従います。残量が" \
    " 読めないときも人には聞かず、その規則で割当先を決めます。人に割当先を聞くのは、割当の規則 (`personal-project-operating-loop`) 自体を読めない" \
    " ときだけです。",
    "continue-work / new-work で作業の範囲が決まった後、書き込みのある作業なら、目的と粗い段を local に記録し始めます。" \
    " 配備済みの `personal-session-progress` (`<tool home>/agent-tools/scripts/`) の `--help` と agent-tools の `docs/session-progress.md` を確認します。" \
    " session を始めた作業ツリーの root で、client を明示して `update --client CLIENT --stdin` を呼びます。" \
    " status-only、read-only、書き込みを禁じられた session では記録を作りません。" \
    " 無人で起動された session は、brief に指定があるときだけ記録します。" \
    " OpenCode の session では記録せず、進み具合を会話の中の下書きに留めます。" \
    " 判定は `personal-review-request` の Claude route の「どの session で動いているか」に従います。" \
    " 記録は表示のための自己申告です。承認や実行の根拠にはせず、更新に失敗しても作業を続け、原因を自分で直さずに、1 行で伝えます。",
  ],
}.freeze

section = lambda do |heading|
  body = MU.section(text, heading)
  errors << "#{rel} に「#{heading}」の節が無い" if body.nil?
  body
end

ITEM_COUNTS.each do |heading, want|
  body = section.call(heading)
  next if body.nil?
  got = MU.items(body).size
  errors << "#{rel} の「#{heading}」の top-level の項目が #{got} 個ある (#{want} 個のはず)" if got != want
end

EXPECTED_ITEMS.each do |heading, label, key, expected|
  body = section.call(heading)
  next if body.nil?
  hits = MU.items(body).map { |item| MU.norm(item) }.select { |item| item.include?(key) }
  if hits.size != 1
    errors << "#{rel} の「#{heading}」に、#{label} (#{key.inspect} を含む項目) が #{hits.size} 個ある (1 個のはず)"
  else
    errors << MU.exact_unit_error("#{rel} の「#{heading}」の#{label}", hits, expected)
  end
end

# 項目でない段落 (helper の plains。空白だけのものは除く) の全文を、出てくる順に比べる。
EXPECTED_PLAINS.each do |heading, want|
  body = section.call(heading)
  next if body.nil?
  got = MU.plains(body).map { |chunk| MU.norm(chunk) }.reject(&:empty?)
  if got.size != want.size
    errors << "#{rel} の「#{heading}」の項目でない段落が #{got.size} 個ある (#{want.size} 個のはず)"
  else
    got.zip(want).each_with_index do |(have, expected), i|
      errors << MU.exact_unit_error("#{rel} の「#{heading}」の #{i + 1} 個目の段落", [have], expected)
    end
  end
end

# MU.blocks と同じく閉じた囲みだけを取り、本文の照合に使うため、開始位置と両端の行を残す。
def positioned_blocks(body)
  placed = []
  start = nil
  offset = 0
  body.each_line do |line|
    if line.match?(MU::FENCE)
      if start
        placed << [start, body[start...(offset + line.size)]]
        start = nil
      else
        start = offset
      end
    end
    offset += line.size
  end
  placed
end

# 項目、段落、囲みを出てくる順につなぎ、節の本文全体と同じ正規化で比べる。
# 空行の後に字下げした子の項目など、どの単位にも入らない本文はここで落ちる。
BLOCK_COUNTS.each do |heading, want|
  body = section.call(heading)
  next if body.nil?
  placed = positioned_blocks(body)
  errors << "#{rel} の「#{heading}」の囲みが #{placed.size} 個ある (#{want} 個のはず)" if placed.size != want

  # 囲みの中に同じ文があっても、項目と段落の位置は囲みの外で探す。文字数は変えない。
  prose = body.dup
  placed.each { |at, block| prose[at, block.size] = "\n" * block.size }
  [MU.items(body), MU.plains(body).reject { |chunk| MU.norm(chunk).empty? }].each do |units|
    from = 0
    units.each do |unit|
      at = prose.index(unit, from)
      if at.nil?
        errors << "#{rel} の「#{heading}」で、項目か段落の位置が本文の中に見つからない: #{MU.norm(unit).inspect}"
        next
      end
      placed << [at, unit]
      from = at + unit.size
    end
  end
  joined = placed.sort_by(&:first).map { |_, unit| MU.norm(unit) }.join(" ")
  if MU.norm(body) != joined
    errors << "#{rel} の「#{heading}」の本文に、項目、段落、囲みのどれにも入らない部分がある"
  end
end

# 書かない: file のどこにも、週の設定を書く command が無い。
if text.match?(/personal-usage-plan[ \t\n]+(set|clear)\b/)
  errors << "#{rel} に、`personal-usage-plan` の `set` か `clear` の command がある (resume は週の設定を読むだけ)"
end

# 実行モード (continuation gate) は週の設定に触れない (着手の authorization に使わないため)。
gate_body = section.call(GATE)
if gate_body
  ["週の設定", "usage-plan"].each do |word|
    errors << "#{rel} の「#{GATE}」に、#{word.inspect} がある" if MU.squash(gate_body).include?(word)
  end
end

errors.compact!
unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-resume-test"
