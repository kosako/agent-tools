#!/bin/sh
# personal-maintenance-sweep の手順 3 の `ci` の単位 (personal-ci-check で CI の workflow を決まった規則に当てる。#541) の
# 契約を検査する。
# - 手順 3 が、どのプリセットでも単位の先頭に AI を使わない `ci` の単位を足すこと、script を `--since` / `--until` の窓を
#   付けてかけること、窓を RECORD.md の `ci.json` の block で決めること、--window-out の events で run の記録を確かめたかを
#   読み、確かめられなければ始まりを遅らせて
#   2 回までかけ直し、形でない出力ならかけ直しをやめて前の結果を使うこと、exit 0 / 1 か exit 2 で stdout が空でなく所見の
#   JSON の形なら audited にして他の単位と同じく反証へ進めること、exit 2 で stdout が空・形でない・script が無いなら所見
#   なしの done にすること (条件と遷移先を組で見る)、sweep を止めないこと、exit と stderr と窓を state に残すこと、Codex の
#   session では pending に残すこと、その単位の後は残量を読み直さないことを、それぞれ句として書いている
# - 手順 8 の「CI の窓」が、窓の時刻を進める条件 (起票まで進む run・done・state の ci_check の events が checked・上限で
#   回した所見と uncertain の所見が無い。判定は --window-out の events で、scope の行では決めない。#580) と進める先を 1 つの句で書き、それ以外は進めないこと、失敗の行が無いことでは
#   進めない理由と uncertain で進めない理由、所見を持ち越さず再検出に任せることとその限界 (deprecation の直近 5 本) を
#   書いている。REFUTE.md の Codex の検証役の節が、根拠が GitHub にしか無い所見を推測で決めず uncertain にすると書いている
# - 既存の監査結果から始める run と、中断した run の再開が、`ci` の単位を飛ばさない句を書いている
# - 手順 9 の報告に、CI を確かめられないときと、点検した窓・時刻を進めたか・見なかった期間がある。「停止と縮小」の表に、
#   CI を確かめられないときと run の記録を確かめられないときの扱いがある
# - RECORD.md の state.json の例が JSON として読め、先頭の単位が `ci` で ci_check に exit / stderr と窓の key があり、
#   consumption が `ci` の単位を指さない。`ci` の単位の bullet が、起動できなかったときの書き方と消費を残さないことを
#   書いている。tree に ci.json があり、ci.json の例が checked_until / run_id の JSON で、basis の表が 4 つの値を持ち、
#   書き直しが時刻を戻さない句がある (block の振る舞いは maintenance-sweep-ci-window-test.sh)
# - BUDGET.md が、`ci` の単位を単位の数に数えないこと・その後は読み直さないことを書いている
# - evals に ci の単位を扱う 13 件があり、各 prompt にどの session を前提とするかを書いている。want の順に、
#   毎回足す / script が無い / Codex の session では pending / exit 2 で JSON あり / 壊れた出力 /
#   初回に checked_until を進める / 期間を半分にして再試行 / report モードでは進めない / 30 日で切る /
#   対象期間のない保存結果から再開 /
#   保存結果に「run の記録」の行があっても events が無ければ進めない / 行の文言が変わっても events で決める /
#   Codex の検証役が uncertain と判定
# 句は空白を除いて比べ (行の折り返しの位置に依らない)、句の直後が区切り (。、( か末尾) であることも求める (否定は
# 句の後ろに付くので、反転した文を部分一致で通さない)。括弧の注釈を挟む句は、注釈を除いてから比べる。項目は、最上位の項目を
# 子の項目を外した本文で見る。節・項目・表の行・例の block の取り方と、区切りの判定・注釈の除き方は lib/markdown_units.rb が持つ (#685)。
# 引数で sweep の skill の directory を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}
for f in SKILL.md RECORD.md BUDGET.md REFUTE.md evals/evals.json; do
  [ -f "$sweep_dir/$f" ] || fail "missing $sweep_dir/$f"
done

ruby -r"$script_dir/lib/markdown_units" - "$sweep_dir" <<'RUBY'
# encoding: UTF-8
require "json"

MU = MarkdownUnits
dir = ARGV.fetch(0)
skill = File.read(File.join(dir, "SKILL.md"), encoding: "UTF-8")
record = File.read(File.join(dir, "RECORD.md"), encoding: "UTF-8")
budget = File.read(File.join(dir, "BUDGET.md"), encoding: "UTF-8")
refute = File.read(File.join(dir, "REFUTE.md"), encoding: "UTF-8")
evals = JSON.parse(File.read(File.join(dir, "evals/evals.json"), encoding: "UTF-8"))

def squash(text)
  MU.squash(text)
end

# 句が空白を除いた本文にあり、直後が区切りか末尾であること。
def clause?(text, clause)
  MU.clause?(text, clause)
end

# 括弧の注釈 (入れ子を含む) を除いてから clause? で比べる。
def bare_clause?(text, clause)
  MU.clause?(MU.bare(text), clause)
end

# 節の最上位の項目 (子の項目は、その項目の中身としてまとめる)。名前はこの単位の頭で探す (項目を丸ごと子の項目に下げた変更を
# 通さない)。
def bullets(text)
  MU.items(text)
end

# 項目の中の 1 つの項目 (親の本文か、子の 1 つ) に、句が区切りまで収まっている。子の項目は親の項目の中身 (枝分かれの説明) なので
# 範囲に含めるが、親と子をまたぐ句は通さない。
def in_item?(item, clause, bare: false)
  MU.bullets(item).any? { |b| bare ? bare_clause?(b, clause) : clause?(b, clause) }
end

# 空白を除いて start で始まる項目。
def starting(list, start)
  list.find { |b| MU.squash(b).start_with?(MU.squash(start)) }
end

# 見出しの語で始まる項目の書き出し。見出しの語に続く助詞と読点まで比べ、同じ語で始まる別の項目に当たらないようにする
# (#925 で太字の見出しを文にした。前は太字の閉じで見出しの終わりを見ていた)。
LEADS = {
  "`ci` の単位" => "`ci` の単位では、",
  "CI の窓" => "CI の窓 (repo 単位の `ci.json`。[RECORD.md](RECORD.md)) は、",
  "中断した run を再開する" => "中断した run を再開するときは、",
  "既存の監査結果から始める" => "既存の監査結果から始めるときは、",
}.freeze

def find(list, label)
  starting(list, "- #{LEADS.fetch(label)}")
end

errors = []

step = MU.section(skill, "### 3. 監査する (単位ごと)")
if step.nil?
  errors << "SKILL.md に「### 3. 監査する (単位ごと)」の節が無い"
else
  intro = step.lines.take_while { |l| !l.start_with?("- ") }.join
  unless bare_clause?(intro, "どのプリセットでも依頼の範囲によらず、単位の先頭に、AI を使わない `ci` の単位を 1 つ足します")
    errors << "手順 3 の前置きに、どのプリセットでも単位の先頭に `ci` の単位を足す句が無い"
  end
  list = bullets(step)
  ci = find(list, "`ci` の単位")
  if ci.nil?
    errors << "手順 3 に「`ci` の単位」の bullet が無い"
  else
    # 分岐は、条件 (exit・stdout・JSON の形) と遷移先を 1 つの句の組で見る (条件だけを消しても落ちるように)。
    {
      plain: [
        "`ci` の単位は `pending` のまま残し、Claude Code の session の再開でかける",
        "sweep は止めない",
        "下の分岐は使う結果に当てる",
        "窓の時刻 (`ci.json`) を進めるかは手順 8 で決める",
      ],
      bare: [
        "を、`--since` と `--until` で run の記録の窓を付け、`--window-out` に `units/<n>/ci-window-<k>.json` を渡して" \
        "今の repo にかける",
        "窓: かける前に、`RECORD.md` の `ci.json` の block で決める",
        # かけ直しと窓の時刻は、人向けの scope の行ではなく --window-out の events で決める (#580)。
        "窓の状態: `--window-out` の file の `events` が、run の記録を確かめたかを表す",
        "かけ直しと窓の時刻は、この値で決める",
        "`scope` の「run の記録」の行は人向けの表示で、判定には使わない",
        "file が無い・JSON の object として読めない・`events` が 2 つの値のどちらでもないときは、確かめられないとして扱う",
        "かけ直し: 出力が下の形で、`events` が `checked` でないときは、block の `since` の次の始まりでかけ直す。2 回まで",
        "かけ直しの出力が下の形でなければ、かけ直しをやめて前の結果を使う",
        "exit と stderr、窓と、使った結果の `events` は state の単位に残す",
        "exit 0 か 1、または exit 2 で stdout が空でないとき: stdout が repo-audit の `findings.schema.json` の形なら " \
        "`units/<n>/result.json` に保存して `audited` にし、他の単位と同じく反証へ進む",
        "exit 2 で stdout が空、stdout が上の形でない、または script が無いとき: 所見なしで `done` にし、" \
        "報告に「CI を確かめられない」と理由を書く",
        "出力を所見として使わなかったので、`--window-out` の file の `events` が `checked` でも、state には null を残す",
      ],
    }.each do |kind, clauses|
      missing = clauses.reject { |c| in_item?(ci, c, bare: kind == :bare) }
      errors << "「`ci` の単位」の bullet に句 #{missing.inspect} が無い" unless missing.empty?
    end
  end
  reread = starting(list, "- 単位が終わるたびに")
  if reread.nil? || !in_item?(reread, "残量を読み直す (`ci` と `upstream` の単位は AI の枠を使わないので読み直さない)")
    errors << "手順 3 の読み直しの bullet に、`ci` の単位の後は読み直さない句が無い"
  end
end

modes = MU.section(skill, "## 発火とモード")
if modes.nil?
  errors << "SKILL.md に「## 発火とモード」の節が無い"
else
  list = bullets(modes)
  {
    "既存の監査結果から始める" => "手順 3 の `ci` と `upstream` の単位は監査の結果に含まれないので、反証の前に足してかける",
    "中断した run を再開する" => "`ci` と `upstream` の単位は監査で Codex を起動しないので記録が無く、`pending` なら手順 3 のとおり script をかけ直す",
  }.each do |label, c|
    b = find(list, label)
    if b.nil?
      errors << "発火とモードに「#{label}」の bullet が無い"
    elsif !in_item?(b, c)
      errors << "「#{label}」の bullet に `ci` の単位を飛ばさない句 #{c.inspect} が無い"
    end
  end
end

record_step = MU.section(skill, "### 8. 記録する")
window = record_step && find(bullets(record_step), "CI の窓")
if window.nil?
  errors << "手順 8 に「CI の窓」の bullet が無い"
else
  # 進める条件と進める先は 1 つの句の組で見る (条件を 1 つ消しても、進める先を変えても落ちるように)。条件は
  # 失敗が無いことではなく、確かめたこと (`events` が `checked`。窓を付けずにかけた結果で進めない。#554 review R1)。
  # 判定は scope の人向けの行ではなく --window-out の events で行う (#580)。uncertain の所見でも進めない (run の
  # 記録の所見は窓を進めると見直さない。#554 review R4)。
  [
    "起票まで進む run で、`ci` の単位が `done`、state の `ci_check` の `events` が `checked` で、`ci` の単位の所見に" \
    "起票の上限で起票しなかったものと、反証で uncertain になったものが無いときだけ、`checked_until` をその `until` に進める",
    "それ以外は進めない",
    "失敗が無いことではなく `checked` で見るのは、窓を付けずにかけた結果で進めないため",
    "`scope` の「run の記録」の行は表示で、判定には使わない",
    "uncertain で進めないのは、run の記録の所見は窓を進めると次の run で見直さないため",
    # 持ち越さないことと、その限界 (#554 review R5。user の判断で限界として明記し、#425 で持ち越さないと決めた)。
    "所見そのものは次の run に持ち越さず、据え置いた窓での再検出に任せる",
    # 再検出されない経路は、窓を縮めた・切った期間と deprecation の直近 5 本の 2 つ (#554 review R6)。
    "次の run がかけ直しで縮めたり 30 日で切ったりして見なかった期間の所見と、警告が直近 5 本の run から消えた" \
    "deprecation の所見は出ず、窓が進みうる",
  ].each do |c|
    errors << "「CI の窓」の bullet に句 #{c.inspect} が無い" unless in_item?(window, c, bare: true)
  end
  # `checked` の events は、使った結果の --window-out の file で、窓が ci_check と同じものに限る (別の窓の file で進めない)。
  events_line = "`events` が `checked` (使った結果の `--window-out` の file で、その `since` と `until` が `ci_check` の" \
                "窓と同じ) で"
  errors << "「CI の窓」の bullet に events の条件 #{events_line.inspect} が無い" unless in_item?(window, events_line)
  errors << "「CI の窓」の bullet が、まだ scope.seen の行で窓を進めている" if window.include?("`scope.seen` に state の `ci_check` の窓の行")
end

report = MU.section(skill, "### 9. 報告する")
ci_report = report && starting(bullets(report), "- CI の検査 (手順 3 の `ci` の単位)")
if ci_report.nil? || !in_item?(ci_report, "確かめられない file、または確かめられない", bare: true)
  errors << "手順 9 に CI の検査の報告の bullet が無い"
else
  ["点検した run の記録の窓と、窓の時刻を進めたか", "見なかった期間と、`ci.json` を読めないことも書く"].each do |c|
    errors << "手順 9 の CI の検査の bullet に句 #{c.inspect} が無い" unless in_item?(ci_report, c, bare: true)
  end
end

stop = MU.section(skill, "## 停止と縮小")
row = stop && starting(MU.rows(stop), "| CI を確かめられない")
if row.nil? || !squash(row).include?(squash("sweep は止めない。`ci` の単位を所見なしで `done` にし、報告に理由を書く"))
  errors << "停止と縮小の表に、CI を確かめられないときに sweep を止めない行が無い"
end
# 表の行は、セルの区切りまで含めて比べる (句の後ろに否定を足す反転は「|」の前に入れられない)。
row = stop && starting(MU.rows(stop), "| run の記録を確かめられない")
if row.nil? || !squash(row).include?(squash("| 窓の始まりを until との中間まで遅らせて 2 回までかけ直す。それでも確かめられなければ" \
                                           "静的な検査の結果で進め、窓の時刻は進めない |"))
  errors << "停止と縮小の表に、run の記録を確かめられないときにかけ直して時刻を進めない行が無い"
end

info, block = MU.block_after(record, "`state.json` の中身:")
if block.nil? || info != "json"
  errors << "RECORD.md に state.json の例が無い"
else
  begin
    units = JSON.parse(block)["units"]
    first = units.is_a?(Array) ? units.first : nil
    if !first.is_a?(Hash) || first["n"] != 1 || first["dimension"] != "ci" || first["area"] != ".github/workflows"
      errors << "RECORD.md の state.json の例の先頭の単位 (n = 1) が `ci` (.github/workflows) でない"
    elsif !first["ci_check"].is_a?(Hash) || first["ci_check"].keys.sort != %w[basis events exit since stderr tries unseen_from until]
      errors << "RECORD.md の state.json の `ci` の単位の ci_check が exit / stderr と窓 (since / until / basis / unseen_from / tries) と events でない"
    end
    consumption = JSON.parse(block)["consumption"]
    if consumption.is_a?(Array) && consumption.any? { |c| c.is_a?(Hash) && c["unit"] == 1 }
      errors << "RECORD.md の state.json の例の consumption が `ci` の単位 (n = 1) を指している (消費を残さない単位)"
    end
  rescue JSON::ParserError => e
    errors << "RECORD.md の state.json の例が JSON として読めない: #{e.message[0, 80]}"
  end
end
# 0b の settings にも同じ書き方の句があるので、`ci` の単位の bullet に絞って見る。
ci_note = starting(bullets(record), "- `ci` の単位")
if ci_note.nil? || !in_item?(ci_note, "起動できなかったときは `exit` と `events` を null にし、`stderr` に理由を書く")
  errors << "RECORD.md の `ci` の単位の bullet に、起動できなかったときの ci_check の書き方が無い"
end
if ci_note.nil? || !in_item?(ci_note, "消費 (`consumption`) は AI の枠を使わないので残さない")
  errors << "RECORD.md の `ci` の単位の bullet に、消費を残さない句が無い"
end

# local の state の tree (text の block のうち `${XDG_STATE_HOME` で始まるもの) に、説明つきの `ci.json` の行がある。
tree = MU.blocks(record).find { |i, body| i == "text" && body.start_with?("${XDG_STATE_HOME") }&.last
unless tree && tree.lines.any? { |l| l.start_with?("  ci.json ") && !l.sub("  ci.json", "").strip.empty? }
  errors << "RECORD.md の local の state の tree に ci.json が無い"
end
ci_info, ci_json = MU.block_after(record, "`ci.json` の中身")
ci_json = nil unless ci_info == "json"
begin
  doc = ci_json && JSON.parse(ci_json)
  unless doc.is_a?(Hash) && doc.keys.sort == %w[checked_until run_id]
    errors << "RECORD.md の ci.json の例が checked_until / run_id の JSON でない"
  end
rescue JSON::ParserError => e
  errors << "RECORD.md の ci.json の例が JSON として読めない: #{e.message[0, 80]}"
end
# basis の表の本体 (見出しと区切りの行の後、表が続く間) の 1 列目。
lines = record.lines
head = lines.index { |l| MU.squash(l).start_with?(MU.squash("| `basis` |")) }
rows = head ? lines[(head + 2)..-1].take_while { |l| l.start_with?("|") } : []
# 1 列目の code span の中身。
basis = rows.map { |l| l.split("|")[1].to_s.strip.delete_prefix("`").delete_suffix("`") }
unless basis == %w[checked_until capped first unreadable]
  errors << "RECORD.md の basis の表が checked_until / capped / first / unreadable の 4 行でない: #{basis.inspect}"
end
rewrite = starting(bullets(record), "- 書くのは手順 8 の条件を満たしたときだけ")
if rewrite.nil? || !in_item?(rewrite, "今の `checked_until` より後の時刻のときだけ書き直す")
  errors << "RECORD.md の ci.json の書き直しの bullet に、時刻を戻さない句が無い"
end

# REFUTE.md の Codex の検証役の brief に、根拠が GitHub にしか無い所見を推測で決めない句がある (#554 review R4)。
codex_refute = MU.section(refute, "## 検証役が Codex のとき")
gh_only = codex_refute && starting(bullets(codex_refute), "- 根拠が GitHub にしか無い所見")
if gh_only.nil? || !in_item?(gh_only, "根拠が GitHub にしか無い所見は、GitHub に触れずに確かめられなければ uncertain" \
                                          "にし、推測で confirmed や refuted にしない", bare: true)
  errors << "REFUTE.md の Codex の検証役の節に、根拠が GitHub にしか無い所見を uncertain にする句が無い"
end

unless clause?(budget, "AI を使わない `ci` の単位が先頭に 1 つ加わります")
  errors << "BUDGET.md にプリセットに `ci` の単位が加わることの句が無い"
end
# 括弧の注釈の中の句は、閉じの「)」まで含めて比べる (句の後ろに否定を足す反転は「)」の前に入れられない)。
{
  "(プリセットの推定 ÷ 単位の数。`ci` と `upstream` の単位は数えない)" => "単位の数に `ci` の単位を数えないこと",
  "(`ci` と `upstream` の単位は AI の枠を使わないので、その後は読み直さない)" => "`ci` の単位の後は読み直さないこと",
}.each do |c, what|
  errors << "BUDGET.md に#{what}の句が無い" unless squash(budget).include?(squash(c))
end

# evals: 毎回足す / script が無い / Codex の session では pending / exit 2 で JSON あり / 壊れた出力 / 初回の窓と進める /
# 縮めてかけ直す / report モードでは進めない / 30 日で切る / 窓の無い保存結果の再開 / Codex の検証役の uncertain /
# events の無い保存結果は行があっても進めない / 行の文言が変わっても events で決める。どの
# session の前提かを prompt に書く (Codex の session では script をかけないので、期待が変わる)。
want = {
  "ci-unit-every-run" => "Claude Code の session",
  "ci-check-unavailable" => "Claude Code の session",
  "ci-unit-codex-session-pending" => "Codex の session",
  "ci-check-exit2-with-json" => "Claude Code の session",
  "ci-check-broken-output" => "Claude Code の session",
  "ci-window-first-run-advance" => "Claude Code の session",
  "ci-window-retry-halved" => "Claude Code の session",
  "ci-window-report-mode-keeps" => "Claude Code の session",
  "ci-window-capped" => "Claude Code の session",
  "ci-window-legacy-resume" => "Claude Code の session",
  # 旧来の表示行と --window-out の events で判定が分かれる 2 件 (#611 の review の R1)
  "ci-window-saved-line-without-events" => "Claude Code の session",
  "ci-window-events-over-line-text" => "Claude Code の session",
  "ci-window-codex-verifier-uncertain" => "Claude Code の session",
}
cases = evals.fetch("evals").map { |e| [e["name"], e] }.to_h
want.each do |name, session|
  e = cases[name]
  if e.nil?
    errors << "evals に #{name} が無い"
  elsif !e["prompt"].to_s.include?("[前提: #{session}")
    errors << "evals の #{name} の prompt に「[前提: #{session}」が無い"
  end
end

abort "FAIL: maintenance-sweep-ci\n  " + errors.join("\n  ") unless errors.empty?
puts "ok: maintenance-sweep-ci"
RUBY
