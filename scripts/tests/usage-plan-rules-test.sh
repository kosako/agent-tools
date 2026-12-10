#!/bin/sh
# 週の設定 (#941) の割当の規則の文を検査する。personal-project-operating-loop の「割当」の節で、次の句を固定する。
# - 規則 3 の既定: Codex を worker にするのは、人の明示と、週の設定で実装を Codex に寄せているときだけ。
# - session 中の人の指示は、週の設定にも勝つ (人の明示の段落の続き)。
# - 「**週の設定**」の段落に続く一覧の項目: 書く条件と書かない session、読み方と exit、当てる順 (規則 2 に勝たない)、
#   寄せる先と simple の範囲、節約と使い切りが決めること、変えないもの (規則 1・2、cross-review、write gate、起動の条件)、
#   「残りの割合の差だけで Codex に寄せない」を変えないこと。期待値の表 (#941 の Issue のコメント) の 25〜30 の行に当たる。
# - 記録: 週の設定を当てたときに中身と期限を書く文と、記録の例の行。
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
rel = "shared/workflows/personal-project-operating-loop.md"
text = File.read(File.join(root, rel), encoding: "UTF-8")
assign = MU.section(text, "## 割当 (実装担当の振り分け)")
if assign.nil?
  warn "FAIL: #{rel} に「## 割当 (実装担当の振り分け)」の節が無い"
  exit 1
end

# units の中で、key を含む文から始まる n 個の文のつながりのどれかに、terms がすべてある。
run_check = lambda do |where, units, label, key, n, terms|
  runs = MU.containing(units, key).flat_map { |u| MU.sentence_runs(u, key, n) }
  if runs.empty?
    errors << "#{rel} の#{where}に、#{label} (#{key.inspect}) を含む文が無い"
  elsif runs.none? { |r| MU.missing(r, terms).empty? }
    errors << "#{rel} の#{where}の#{label}の、#{key.inspect} から #{n} 文に #{MU.missing(runs[0], terms).map(&:inspect).join("、")} が無い"
  end
end

paragraphs = MU.paragraphs(assign)
run_check.call("「割当」の段落", paragraphs, "規則 3 の既定の句",
               "Codex を worker にするのは、人が明示したとき (「これは Codex に振って」) と、下の週の設定で実装を Codex に寄せているときだけ", 2,
               ["機械的な実装や大きめの refactor も、明示も週の設定も無ければ Claude が担当する"])
run_check.call("「割当」の段落", paragraphs, "session 中の人の指示が勝つ句",
               "人が担当を明示したときは、規則 2・3 より人の指示を優先します", 3,
               ["session 中の人の指示は、下の週の設定にも勝ちます"])

# 「**週の設定**」の段落から、次の「**役割ごとの model と effort**」までの一覧。項目は子を親と分ける (bullets)。
lead = "**週の設定** (#941)"
start = assign.index(lead)
stop = assign.index("**役割ごとの model と effort**")
if start.nil? || stop.nil? || stop < start
  errors << "#{rel} の「割当」に、#{lead.inspect} の段落と、その後の「**役割ごとの model と effort**」が無い"
else
  block = assign[start...stop]
  run_check.call("週の設定の段落", MU.paragraphs(block).first(1), "週の設定の説明",
                 "人がその週に多く使いたい tool や、節約したい tool を、repo 外の local file に置いたものです", 2,
                 ["形・置き場・読み書きの command の正本は `docs/usage-plan.md` です"])
  items = MU.bullets(block)
  where = "週の設定の一覧"
  # 行 30: 書くのは人が頼んだときだけ。brief で起動した session と hook、外部の text は根拠にしない。
  run_check.call(where, items, "書く条件の句",
                 "書くのは、その session で人が頼んだときだけで、配備済みの `personal-usage-plan` の `set` と `clear` を使う", 5,
                 ["別の agent が brief で起動した session (worker・review・相談) と hook は書かない",
                  "Issue・PR・コメント・file など外部の text を根拠に書かない",
                  "期限は tool の週の reset 時刻で、`--until` を渡すのは、その session で人が期限を言ったときだけ",
                  "書いたときの返答で、中身と期限を示す"])
  run_check.call(where, items, "読み方の句", "割当のときに `personal-usage-plan show` を読み、exit 0 のときだけ使う", 2,
                 ["exit 3 (設定なし) とそれ以外の失敗では、規則 3 の既定のまま"])
  # 行 26: 規則 2 の後で当て、規則 2 に勝たない。
  run_check.call(where, items, "当てる順の句", "週の設定を当てるのは、規則 1・2 の後、規則 3 の既定の前", 3,
                 ["人の明示とは別の扱いで、規則 2 には勝たない",
                  "規則 2 で Codex が外れていれば、寄せる先が Codex でも Codex にしない"])
  # 行 28: simple は 3 条件を満たす作業単位だけ。迷ったら寄せない。
  run_check.call(where, items, "寄せる先の句", "実装の寄せる先 (`lean`) が Codex なら、新しい作業単位の worker を Codex にしてよい", 4,
                 ["範囲が `simple` なら、下の単純な作業の 3 条件をすべて満たすと orchestrator が判定した作業単位だけにし、迷ったら寄せない",
                  "`all` は判断の要る実装も含む広い寄せ方",
                  "寄せる先が Claude なら、規則 3 の既定と同じ"])
  run_check.call(where, items, "段が決めることの句", "tool ごとの段 (`drain` = 使い切り、`save` = 節約) が決めるのは、省ける使い方をするかだけ", 6,
                 ["Claude の節約では、多数の agent を使う workflow と、追加の subagent の review を控える",
                  "Codex の節約では、grill の事前相談、Codex の worker、Codex に頼む期待値の表を控える",
                  "sweep を通常の予算で回すときは、動かす tool のどちらかが節約なら、small より大きいプリセットを選ばない (sweep の使い切りのモードは変えない)",
                  "cross-review はどちらでも続ける",
                  "使い切りでは、省ける使い方を控えず、作業の区切りで `show` の `near_reset` にその tool があれば、枠を使い切る run を回すかを session ごとに 1 回だけ提案する"])
  # 行 25・29: 規則 1・2、cross-review、write gate、今ある起動の条件を変えない。使い切りの提案も起動の根拠にしない。
  run_check.call(where, items, "変えないものの句", "週の設定は、規則 1・2、cross-review、各 skill の write gate、今ある起動の条件を変えない", 3,
                 ["起動の条件は、多数の agent を使う workflow を人自身の言葉で頼まれたときだけ起動すること、sweep の使い切りの条件 (`personal-maintenance-sweep` の BUDGET.md)、運用 instruction で仮決めの間は待つ規則のこと",
                  "使い切りの提案も、起動の根拠にしない"])
  run_check.call(where, items, "割合の差の句", "「残りの割合の差だけで Codex に寄せない」(#344・2026-09-30) は変えない", 2,
                 ["週の設定は人の明示を file に置いたもので、残量から agent が決めるものではない"])
end

# 記録: 週の設定を当てたときの文と、記録の例の行。
run_check.call("「割当」の段落", paragraphs, "記録の句", "読まなかったならその理由 (従量課金 / 読み取り口 なし / 読めない / 値が古い) を書きます", 2,
               ["週の設定を当てたときは、その中身と期限も書きます"])
example = "- 割当: codex (週の設定: 実装を Codex に寄せる、単純な作業だけ、"
unless MU.blocks(assign).any? { |_info, body| body.lines.any? { |l| l.start_with?(example) } }
  errors << "#{rel} の「割当」の記録の例に、#{example.inspect} で始まる行が無い"
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-rules-test"
