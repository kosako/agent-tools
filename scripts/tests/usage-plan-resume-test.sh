#!/bin/sh
# 週の設定 (#941) を、resume の現在地に 1 行添える句を検査する。personal-resume-project の SKILL.md で、次を固定する。
# - 「## 副作用と組み合わせ」: status-only の read-only の宣言に、`personal-usage-plan show` で週の設定を読むことが入っている。
# - 「### 2. 直近の状況を集める」: 週の設定を読む項目。読む command と、exit 0 のときだけ `summary` を使うこと、`set` と
#   `clear` を呼ばずに status-only でも読むこと、exit 0 以外と script が無い・起動できないときは何も足さず、質問にせず、
#   作業を止めないこと、段の意味と効く範囲の正本を参照すること。
# - 「### 3. 現在地をまとめて提示する」: exit 0 のときだけ `summary` の 1 行を添えること、読めないときは何も足さず質問にも
#   しないこと、着手の authorization と割当の決定に使わないこと、session の中のユーザーの指示が優先すること、使い切りでも
#   何も起動せず、使い切る run の提案もしないこと。
# - file の全体に `personal-usage-plan` の `set` と `clear` の command が無く、「## 実行モード (continuation gate)」は
#   週の設定に触れない。
# 句は、key の文から続いた文のつながりを、key を含む項目 (helper の bullets。子の項目は親と分ける) の中だけで見る。
# 項目と節の 2 と 3 は、句ごとに文の全体で照合する (文の前後に条件や否定を足した変更を通さないため)。文書を単位に分ける
# 読み方は lib/markdown_units.rb が持つ (#685)。文言の検知で、振る舞いの保証ではない。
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

section = lambda do |heading|
  body = MU.section(text, heading)
  errors << "#{rel} に「#{heading}」の節が無い" if body.nil?
  body
end

# 節の項目 (行の頭の `- ` を外した形) のうち、key を含む文から始まる n 個の文のつながりのどれかに、sentences がすべて
# 文の全体としてある。つながりと文は、頭に「。」を付けて比べる (文の頭に条件を足した変更も通さない)。
whole_check = lambda do |heading, label, key, n, sentences|
  body = section.call(heading)
  next if body.nil?
  units = MU.bullets(body).map { |b| b.sub(/\A[ \t]*-[ \t]+/, "") }
  runs = MU.containing(units, key).flat_map { |u| MU.sentence_runs(u, key, n) }.map { |r| "。#{r}" }
  want = sentences.map { |s| "。#{s}" }
  if runs.empty?
    errors << "#{rel} の「#{heading}」に、#{label} (#{key.inspect}) を含む文が無い"
  elsif runs.none? { |r| MU.missing(r, want).empty? }
    errors << "#{rel} の「#{heading}」の#{label}の、#{key.inspect} から #{n} 文に、文の全体として " \
              "#{MU.missing(runs[0], want).map { |s| s.delete_prefix("。").inspect }.join("、")} が無い"
  end
end

# 副作用の宣言: status-only の read-only の括弧の中に、週の設定を読むことがある。
effects = "## 副作用と組み合わせ"
body = section.call(effects)
if body
  clause = "副作用: status-only では read-only (packet の一覧と herdr の状態の読み取り、品質ループの宣言があるかの読み取り、" \
           "`personal-usage-plan show` で週の設定を読むことを含む)。"
  if MU.containing(MU.bullets(body), clause).empty?
    errors << "#{rel} の「#{effects}」の status-only の宣言に、#{clause.inspect} が無い"
  end
end

# 手順 2: 読む command、exit 0 のときだけ使うこと、書かないこと、読めないときは今までどおりなこと、正本の参照。
collect_key = "週の設定 (#941) も読みます。"
whole_check.call("### 2. 直近の状況を集める", "週の設定を読む項目", collect_key, 5, [
  collect_key,
  "配備済みの `personal-usage-plan show` (`<tool home>/agent-tools/scripts/`) を起動し、" \
  "exit 0 のときだけ、stdout に出た JSON の `summary` を使います。",
  "読み取りだけで `set` と `clear` は呼ばないので、status-only でも行います。",
  "exit 0 以外 (exit 3 の設定なしを含む) と、script が無い・起動できないときは、何も足さずに次へ進みます" \
  " (質問にせず、作業を止めない)。",
  "段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」と `docs/usage-plan.md` です。",
])

# 手順 3: exit 0 のときだけ添える、読めないときは足さない、authorization と割当に使わない、ユーザーの指示が優先、
# 使い切りでも起動も提案もしない。
show_key = "週の設定は、手順 2 で `show` が exit 0 だったときだけ、`summary` の 1 行を添える。"
whole_check.call("### 3. 現在地をまとめて提示する", "週の設定の 1 行の項目", show_key, 5, [
  show_key,
  "exit 0 以外のときと、script が無い・起動できないときは何も足さず、質問にもしない。",
  "この 1 行は現在地の表示で、着手の authorization にも、割当の決定にも使わない" \
  " (割当は `personal-project-operating-loop` の「割当」が決める)。",
  "表示した設定と、その session でユーザーが出した指示が食い違うときは、ユーザーの指示に従う。",
  "使い切りの tool があっても、ここでは何も起動せず、枠を使い切る run を回すかの提案もしない" \
  " (提案は、割当の規則のとおり作業の区切りで行う)。",
])

# 書かない: file のどこにも、週の設定を書く command が無い。
if text.match?(/personal-usage-plan[ \t\n]+(set|clear)\b/)
  errors << "#{rel} に、`personal-usage-plan` の `set` か `clear` の command がある (resume は週の設定を読むだけ)"
end

# 実行モード (continuation gate) は週の設定に触れない (着手の authorization に使わないため)。
gate = "## 実行モード (continuation gate)"
gate_body = section.call(gate)
if gate_body
  ["週の設定", "usage-plan"].each do |word|
    errors << "#{rel} の「#{gate}」に、#{word.inspect} がある" if MU.squash(gate_body).include?(word)
  end
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-resume-test"
