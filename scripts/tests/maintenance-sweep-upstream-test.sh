#!/bin/sh
# personal-maintenance-sweep の `upstream` の単位 (参照元の pin の検査, #623) の手順の self-test。
# SKILL.md・REFUTE.md・RECORD.md・BUDGET.md が、単位の足し方・script の出力の扱い・反証にかけないこと・確かめられない
# ときに止めないことを、節・項目・段落・表の行・fence の block の単位で見る。network access なし。
# 引数で sweep の skill の directory を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}
for f in SKILL.md REFUTE.md RECORD.md BUDGET.md; do
  [ -f "$sweep_dir/$f" ] || fail "missing $sweep_dir/$f"
done

exec ruby -r"$script_dir/lib/markdown_units" - "$sweep_dir" <<'RUBY'
# encoding: UTF-8
MU = MarkdownUnits
dir = ARGV.fetch(0)
read = ->(name) { File.read(File.join(dir, name), encoding: "UTF-8") }

want = {
  "SKILL.md" => [
    "参照元の pin の後の更新は `personal-upstream-pin-check` で読むだけ (手順 3 の `upstream` の単位)",
    "HEAD の commit に `.github/upstream-pins.json` がある repo では、AI を使わない `upstream` の単位 (観点 `upstream` × 領域 `.github/upstream-pins.json`) を 1 つ足します (#623)",
    "fix の入口 (b) の run は監査をしないので、どちらも足しません",
    "配備済みの `personal-upstream-pin-check`",
    "参照元の本文は読まない",
    "Codex の session では `pending` のまま残し、Claude Code の session の再開でかける",
    "反証にかけず、所見を confirmed として単位を `refuted` にし、手順 5 から他の単位と同じく進める",
    "所見なしで `done` にし、報告に「参照元を確かめられない」と理由 (stderr) を書く。sweep は止めない",
    "exit と stderr は state の単位の `upstream_check` に残す",
    "手順 3 の `ci` と `upstream` の単位は監査の結果に含まれないので、反証の前に足してかける",
    "`ci` と `upstream` の単位は監査で Codex を起動しないので記録が無く、`pending` なら手順 3 のとおり script をかけ直す",
    "| 参照元を確かめられない (`personal-upstream-pin-check` が無い、exit 2 で stdout が空、stdout が所見の JSON の形でない) | sweep は止めない。`upstream` の単位を所見なしで `done` にし、報告に理由を書く |",
  ],
  "REFUTE.md" => [
    "`upstream` の単位の所見 (`SKILL.md` 手順 3。参照元の blob の hash の比較) は入力に入れない",
  ],
  "RECORD.md" => [
    "`upstream` の単位は personal-upstream-pin-check の stdout",
    "personal-upstream-pin-check の結果 (`exit` は exit code、`stderr` は全文)",
    "所見は反証にかけないので、保存したら単位は `refuted` になる",
    "「## 反証」の節は、検証役と判定の 2 行の代わりに",
    "`- 反証: 省略 (AI の判断を含まない決まった規則の検査。personal-upstream-pin-check)`",
  ],
  "BUDGET.md" => [
    "AI を使わない `upstream` の単位も 1 つ加わります (#623)",
    "(プリセットの推定 ÷ 単位の数。`ci` と `upstream` の単位は数えない)",
  ],
}

errors = []

def unique(units, name, errors)
  return units.first if units.size == 1

  errors << "#{name} の単位が#{units.empty? ? '無い' : '1 つに決まらない'}"
  nil
end

def heading(body, file, name, errors)
  level = name[/\A#+/].size
  found = MU.headings(body).select do |found_level, title|
    found_level == level && MU.squash(title) == MU.squash(name.sub(/\A#+\s+/, ""))
  end
  unique(found, "#{file} の#{name}", errors) ? MU.section(body, name) : nil
end

def item(section, key, name, errors)
  return nil if section.nil?

  units = MU.items(section).select { |unit| MU.squash(unit).start_with?(MU.squash("- #{key}")) }
  unique(units, name, errors)
end

def check(name, unit_name, unit, clause, errors, kind = :clause)
  return if unit.nil?

  found = case kind
          when :clause then MU.clause?(unit, clause)
          when :row then MU.squash(unit) == MU.squash(clause)
          else MU.squash(unit).include?(MU.squash(clause))
          end
  errors << "#{name} の#{unit_name}に句が無い: #{clause}" unless found
end

skill = read.call("SKILL.md")
effects = heading(skill, "SKILL.md", "## 副作用と組み合わせ", errors)
effect = item(effects, "副作用:", "SKILL.md の副作用の項目", errors)
check("SKILL.md", "副作用の項目", effect, want["SKILL.md"][0], errors)

step = heading(skill, "SKILL.md", "### 3. 監査する (単位ごと)", errors)
intro = step && MU.lead(skill, "### 3. 監査する (単位ごと)")
intro = intro.lines.take_while { |line| !line.match?(/\A-[ \t]+/) }.join if intro
intro = unique(MU.plains(intro).select { |p| MU.squash(p).start_with?(MU.squash("監査の単位は")) },
               "SKILL.md の手順 3 の導入段落", errors) if intro
want["SKILL.md"][1..2].each { |clause| check("SKILL.md", "手順 3 の導入段落", intro, clause, errors) }
upstream = item(step, "**`upstream` の単位**", "SKILL.md の手順 3 の upstream の項目", errors)
want["SKILL.md"][3..8].each { |clause| check("SKILL.md", "手順 3 の upstream の項目", upstream, clause, errors) }

modes = heading(skill, "SKILL.md", "## 発火とモード", errors)
existing = item(modes, "**既存の監査結果から始める**", "SKILL.md の既存の監査結果の項目", errors)
resume = item(modes, "**中断した run を再開する**", "SKILL.md の中断した run の項目", errors)
check("SKILL.md", "既存の監査結果の項目", existing, want["SKILL.md"][9], errors)
check("SKILL.md", "中断した run の項目", resume, want["SKILL.md"][10], errors)

stop = heading(skill, "SKILL.md", "## 停止と縮小", errors)
table = unique(MU.paragraphs(stop).select do |p|
  lines = p.lines.reject { |line| line.strip.empty? }
  MU.squash(lines[0].to_s) == MU.squash("| 状況 | 動き |") &&
    MU.squash(lines[1].to_s) == MU.squash("| --- | --- |")
end, "SKILL.md の停止と縮小の表", errors) if stop
row = unique(MU.rows(table).select { |r| MU.squash(r).start_with?(MU.squash("| 参照元を確かめられない")) },
             "SKILL.md の参照元を確かめられない表の行", errors) if table
check("SKILL.md", "参照元を確かめられない表の行", row, want["SKILL.md"][11], errors, :row)

refute = read.call("REFUTE.md")
codex = heading(refute, "REFUTE.md", "## 検証役が Codex のとき", errors)
refute_item = item(codex, "`upstream` の単位の所見", "REFUTE.md の upstream の項目", errors)
check("REFUTE.md", "upstream の項目", refute_item, want["REFUTE.md"][0], errors)

record = read.call("RECORD.md")
state = heading(record, "RECORD.md", "## local の state", errors)
tree = MU.block_after(record, "## local の state") if state
tree = unique(tree && tree[0] == "text" && tree[1].start_with?("${XDG_STATE_HOME") ? [tree[1]] : [],
              "RECORD.md の local の state の tree block", errors) if state
check("RECORD.md", "local の state の tree block", tree, want["RECORD.md"][0], errors, :part)
upstream_state = item(state, "`upstream` の単位 (`SKILL.md` 手順 3。HEAD に",
                      "RECORD.md の local の state の upstream の項目", errors)
want["RECORD.md"][1..2].each { |clause| check("RECORD.md", "local の state の upstream の項目", upstream_state, clause, errors) }

issues = heading(record, "RECORD.md", "## 所見の Issue", errors)
upstream_issue = item(issues, "`upstream` の単位の所見 (`SKILL.md` 手順 3) は反証にかけないので",
                      "RECORD.md の所見の Issue の upstream の項目", errors)
want["RECORD.md"][3..4].each { |clause| check("RECORD.md", "所見の Issue の upstream の項目", upstream_issue, clause, errors, :part) }

budget = read.call("BUDGET.md")
presets = heading(budget, "BUDGET.md", "## プリセット", errors)
preset = item(presets, "どのプリセットにも、AI を使わない `ci` の単位が",
              "BUDGET.md のプリセットの ci の項目", errors)
check("BUDGET.md", "プリセットの ci の項目", preset, want["BUDGET.md"][0], errors)
stopping = heading(budget, "BUDGET.md", "## 単位の終わりの読み直しと停止", errors)
weekly = item(stopping, "週の値が有効で", "BUDGET.md の週の値の項目", errors)
check("BUDGET.md", "週の値の項目", weekly, want["BUDGET.md"][1], errors, :part)

if errors.empty?
  puts "ok: maintenance-sweep-upstream"
else
  errors.each { |e| warn "FAIL: #{e}" }
  exit 1
end
RUBY
