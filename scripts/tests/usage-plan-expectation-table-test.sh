#!/bin/sh
# 週の設定 (#941) を、期待値の表を当てる条件 (docs/expectation-table.md の「## 当てる条件」) に組み込んだ文を検査する。
# - 週の設定の項目が 1 つだけあり、「表を Codex に頼むときは、週の設定で Codex を節約していないこと。」から続く 6 文に、
#   次の句がある。頼む前に `personal-usage-plan show` を読み、exit 0 で `tools.codex.mode` が `save` のときだけ当てず、
#   理由を残す。exit 0 以外、script が無い・起動できない、`save` でないときは、今までどおり上の 2 つの条件で決める。
#   session の中の user の指示が節約の設定に勝つ。Codex の使い切りは、20% の条件を外す根拠にしない。段の意味の正本は
#   `personal-project-operating-loop` の「割当」の週の設定。
# - 週の設定の項目は、「上の 2 つの条件」が指す 2 つの項目 (挙動を変える Issue、Codex の週の枠の 20%) の後ろにある。
# - 節の中に、設定を書く `set` と `clear` が無い (読むのは `show` だけ)。
# 句は文の終わりの「。」まで含めて、key の文から続いた文のつながりの中で探す。つながりは key を含む項目 (helper の bullets)
# の中だけで数える。項目は key の文で始まり、続く句は前の文の「。」の直後から始まる (条件を前置きで狭めた変更を通さない)。文書を単位に分ける読み方は lib/markdown_units.rb が持つ (#685)。文言の検知で、振る舞いの保証ではない。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
rel = "docs/expectation-table.md"
heading = "## 当てる条件"
text = File.read(File.join(root, rel), encoding: "UTF-8")
body = MU.section(text, heading)
if body.nil?
  warn "FAIL: #{rel} に「#{heading}」の節が無い"
  exit 1
end
items = MU.bullets(body)

# 「上の 2 つの条件」が指す項目。週の設定の項目より前にある。
kind_key = "agent-tools で挙動を変える Issue (script・hook・起動の形・設定)"
quota_key = "Codex の週の枠の残りが 20% 以上のとき"
plan_key = "表を Codex に頼むときは、週の設定で Codex を節約していないこと。"
index_of = lambda do |label, key|
  hits = items.each_index.select { |i| MU.squash(items[i]).include?(MU.squash(key)) }
  errors << "#{rel} の「#{heading}」に、#{label} (#{key.inspect}) を含む項目が #{hits.size} 個ある (1 個のはず)" unless hits.size == 1
  hits.size == 1 ? hits[0] : nil
end
kind_at = index_of.call("挙動を変える Issue の項目", kind_key)
quota_at = index_of.call("Codex の週の枠の項目", quota_key)
plan_at = index_of.call("週の設定の項目", plan_key)
if plan_at && [kind_at, quota_at].compact.any? { |i| i > plan_at }
  errors << "#{rel} の「#{heading}」で、週の設定の項目が、上の 2 つの条件 (挙動を変える Issue、Codex の週の枠) の項目より前にある"
end

# 週の設定の項目の、key の文から続く 6 文。読む command と exit 0 だけを使うこと、控えること、記録、読めないときの扱い、
# session の中の指示の優先、使い切りの扱い、正本の参照。
if plan_at
  terms = [
    "頼む前に配備済みの `personal-usage-plan show` を読み、exit 0 で `tools.codex.mode` が `save` なら当てず、" \
    "当てなかったことと理由をその Issue か PR に残す。",
    "exit 0 以外のとき、script が無いか起動できないとき、`tools.codex.mode` が `save` でないときは、" \
    "今までどおり上の 2 つの条件で決める。",
    "その session で user が表を頼んだときは、節約の設定より user の指示を優先する。",
    "Codex の使い切り (`drain`) は、20% の条件を外す根拠にしない。",
    "段の意味と効く範囲の正本は、`personal-project-operating-loop` の「割当」の週の設定。"
  ]
  # 条件を前置きで狭めた変更 (「実装者が … のときに限り、」など) を通さないため、項目は key の文で始まり、続く文は
  # 前の文の「。」の直後から始まる。
  unless MU.squash(items[plan_at]).start_with?(MU.squash("- " + plan_key))
    errors << "#{rel} の「#{heading}」の週の設定の項目が、#{plan_key.inspect} で始まらない"
  end
  anchored = terms.map { |t| "。" + t }
  runs = MU.sentence_runs(items[plan_at], plan_key, terms.size + 1)
  if runs.none? { |r| MU.missing(r, anchored).empty? }
    errors << "#{rel} の「#{heading}」の週の設定の項目の、#{plan_key.inspect} から #{terms.size + 1} 文に " \
              "#{MU.missing(runs[0].to_s, anchored).map { |a| a.delete_prefix("。").inspect }.join("、")} で始まる文が無い"
  end
end

# 読むだけで書かない。節の中に、設定を書く subcommand を置かない。
written = MU.code_spans(body).select { |s| %w[set clear].include?(s) || s.start_with?("personal-usage-planset", "personal-usage-planclear") }
written << "personal-usage-plan set/clear" if MU.squash(MU.prose(body)) =~ /personal-usage-plan`?(set|clear)/
unless written.empty?
  errors << "#{rel} の「#{heading}」に、設定を書く subcommand (#{written.uniq.map(&:inspect).join("、")}) がある (読むのは `show` だけ)"
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: usage-plan-expectation-table-test"
