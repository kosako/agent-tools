#!/bin/sh
# 手順 2 の sh を実行し、作者ごとの要求項目と出力、取得に失敗した一覧の扱いを検査する (#1147)。
# 説明文や手順 3 の要約は照合しない。引数で検査する SKILL.md を指定できる。
set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
skill_md=${1:-"$repo_root/shared/skills/personal-resume-project/SKILL.md"}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/gh" <<'RUBY'
#!/usr/bin/env ruby
require "json"

File.open("calls", "a") { |f| f.puts JSON.generate([ARGV, File.identical?(STDIN, File::NULL)]) }
kind, action, *args = ARGV
abort unless action == "list"
opts = Hash[*args]
items = JSON.parse(File.read("items")).fetch(kind)
if opts["--author"] == "@me"
  items = items.take(1)
elsif opts["--search"] == "-author:@me"
  items = items.drop(1)
end
fields = opts.fetch("--json").split(",")
puts JSON.generate(items.map { |item| item.slice(*fields) })
# 途中まで結果を返した場合も、失敗した一覧と診断の中身は表示しない。
abort "fixture-diagnostic" if ENV["FAKE_FAILURE"] == items.first.fetch("number").to_s
RUBY
chmod +x "$tmp/gh"

set -- "$(command -v sh)"
if command -v zsh >/dev/null 2>&1; then
  set -- "$@" "$(command -v zsh)"
fi
ruby -EUTF-8 -r"$script_dir/lib/markdown_units" -rjson -ropen3 - "$skill_md" "$tmp" "$@" <<'RUBY'
# encoding: UTF-8
skill, tmp, *shells = ARGV
body = MarkdownUnits.section(File.read(skill, encoding: "UTF-8"), "### 2. 直近の状況を集める")
abort "FAIL: 手順 2 がない" unless body
tracking = MarkdownUnits.items(body).find { |item| item.start_with?("- work tracking") }
abort "FAIL: work tracking の項目がない" unless tracking
# MarkdownUnits.blocks が読む fence に合わせ、sh の中身はそのまま渡す。
blocks = MarkdownUnits.blocks(tracking.gsub(/^([ \t]*)~~~/, '\1```'), dedent: true)
commands = blocks.select { |info, _| info == "sh" }.map(&:last)
abort "FAIL: work tracking の sh ブロックが 1 つ必要" unless commands.size == 1

items = {}
expected = {}
%w[issue pr].each_with_index do |kind, i|
  items[kind] = %w[mine other bot].each_with_index.map do |owner, j|
    id = (i + 1) * 100 + j + 1
    item = { "number" => id, "updatedAt" => "2026-12-0#{j + 1}T00:00:00Z",
             "title" => "#{owner}-#{kind}-title", "author" => { "login" => "#{owner}-login" },
             "labels" => [{ "name" => "#{owner}-label" }] }
    item.merge!("headRefName" => "#{owner}-branch", "isDraft" => true) if kind == "pr"
    item
  end
  mine, *others = items.fetch(kind)
  fields = %w[number updatedAt]
  own_fields = fields + %w[title]
  own_fields << "isDraft" if kind == "pr"
  expected[[kind, "--author", "@me"]] = [mine.slice(*own_fields)]
  expected[[kind, "--search", "-author:@me"]] = others.map { |row| row.slice(*fields) }
end

Dir.chdir(tmp)
File.write("items", JSON.generate(items))
env = { "HOME" => tmp, "PATH" => "#{tmp}:#{ENV.fetch('PATH')}", "TMPDIR" => tmp }
[nil, *expected.keys].each do |failure|
  env["FAKE_FAILURE"] = failure && expected.fetch(failure).first.fetch("number").to_s
  outputs = shells.map do |shell|
    label = "#{File.basename(shell)} #{failure || 'success'}"
    File.write("calls", "")
    out, err, status = Open3.capture3(env, shell, "-c", commands.first, unsetenv_others: true)
    abort "FAIL: #{label} 終了状態または標準エラー" unless status.success? && err.empty?
    pending = expected.dup
    File.foreach("calls") do |line|
      (kind, action, *args), null_input = JSON.parse(line)
      abort "FAIL: #{label} list の標準入力" unless action == "list" && null_input
      opts = Hash[*args]
      abort "FAIL: #{label} 引数の重複" unless opts.size * 2 == args.size
      abort "FAIL: #{label} 状態と件数" unless opts.delete("--state") == "open" && opts.delete("--limit") == "100"
      fields = opts.delete("--json").to_s.split(",")
      key = [kind, *opts.to_a.flatten]
      rows = pending.delete(key)
      abort "FAIL: #{label} #{kind} の作者条件または取得回数" unless rows
      abort "FAIL: #{label} #{key} の取得項目" unless fields.sort == rows.first.keys.sort
    end
    abort "FAIL: #{label} 一覧が不足" unless pending.empty?

    lines = out.lines
    expected.each do |key, rows|
      kind, filter = key
      index = lines.index do |s|
        s.start_with?(kind == "pr" ? "PR " : "Issue ") && s.include?("ほかの人のもの") == (filter == "--search")
      end
      abort "FAIL: #{label} #{key} の表示区分" unless index
      line = lines.delete_at(index)
      if key == failure
        abort "FAIL: #{label} 失敗の通知" unless line.include?("取得できませんでした") && !line.include?("[")
      else
        data = line[/\[.*\]$/]
        abort "FAIL: #{label} #{key} の一覧" unless data && JSON.parse(data) == rows
      end
    end
    abort "FAIL: #{label} 余分な出力" unless lines.empty?
    abort "FAIL: #{label} 表示対象外の値" if out.match?(/other-|bot-|-branch|-label|-login|fixture-diagnostic/)
    out
  end
  abort "FAIL: shell 間の出力差" unless outputs.uniq.size == 1
end
puts "ok: resume-work-listing (#{shells.map { |s| File.basename(s) }.join(', ')})"
RUBY
