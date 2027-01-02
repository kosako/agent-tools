#!/bin/sh
# RECORD.md の起票前の手順を実行し、一覧と候補の絞り込み、役割の集計、公開を止める条件を検査する (#1129)。
# 説明文や節の順序は照合しない。引数で変異を加えた sweep の directory を指定できる。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}
command -v zsh >/dev/null 2>&1 || fail "zsh is required"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin" "$tmp/zdot"
# 子の PATH に実物の gh がある directory を含めない。ruby は CI が選んだ版を使う。
for tool in sh zsh ruby git grep cat; do
  path=$(command -v "$tool") || fail "$tool is required"
  ln -s "$path" "$tmp/bin/$tool"
done

isolate_git_fixture_env "$tmp"
repo="$tmp/repo"
git init -q --template="$git_template_dir" "$repo"
# base 自身には trailer が無い。直近 90 日の列挙だけがこの commit を含む。
for author in base Claude Codex 'OpenCode (anthropic/claude)'; do
  printf '%s\n' "$author" > "$repo/file"
  git -C "$repo" add file
  if [ "$author" = base ]; then
    commit_git_fixture "$repo" base
    base=$(git -C "$repo" rev-parse HEAD)
  else
    commit_git_fixture "$repo" "change

Co-Authored-By: $author <test@example.com>"
  fi
done
# topic の Codex はどちらの集計にも含めず、マージ自体は trailer なしの 1 件に数える。
git -C "$repo" checkout -q -b topic "$base"
printf 'topic\n' > "$repo/topic"
git -C "$repo" add topic
commit_git_fixture "$repo" "topic

Co-Authored-By: Codex <test@example.com>"
git -C "$repo" checkout -q main
git -C "$repo" -c user.name=test -c user.email=test@example.com merge -q --no-ff -m merge topic
tree=$(git -C "$repo" rev-parse 'HEAD^{tree}')

ruby -r"$script_dir/lib/markdown_units" - "$sweep_dir/RECORD.md" "$repo_root" "$tmp" "$base" "$tree" <<'RUBY'
# encoding: UTF-8
require "fileutils"
require "json"
require "open3"
Encoding.default_external = Encoding::UTF_8

record, root, tmp, base, tree = ARGV
blocks = MarkdownUnits.blocks(File.read(record, encoding: "UTF-8"), dedent: true).select { |info, _| info == "sh" }.map(&:last)
commands = {
  list: "gh api user", body: '"$safe_gh" issue view', range: "git rev-parse --verify",
  recent: /git log .*--since=/, count: "load ARGV.fetch", gate: "gh issue create"
}
# 照合のときだけ行継続と空白をまとめる。原文の引数の例だけを、引用した変数に置き換える。
examples = { body: ["'<候補の Issue 番号>'", '"$candidate"'],
             range: ["'<前回の監査の対象の commit の OID>'", '"$previous"'] }
commands.each do |name, command|
  matches = blocks.select { |b| MarkdownUnits.norm(MarkdownUnits.sh_join(b)).index(command) }
  abort "FAIL: RECORD.md の #{command} の block が #{matches.size} 個" unless matches.size == 1
  source = matches.first
  if examples.key?(name)
    example, variable = examples.fetch(name)
    abort "FAIL: #{name} の引数の例が一つに決まらない" unless source.scan(example).size == 1
    source = source.sub(example, variable)
  end
  File.write("#{tmp}/#{name}.sh", source)
end

home = "#{tmp}/home"
safe_gh = "#{home}/.codex/agent-tools/scripts/personal-safe-gh"
gate = "#{home}/.claude/agent-tools/scripts/personal-public-safety-gate"
patterns = "#{home}/.config/agent-tools/public-safety-patterns.local"
FileUtils.mkdir_p([safe_gh, gate, patterns].map { |path| File.dirname(path) })
marker = "sweep-record-gate-marker"
File.write(patterns, "#{marker}\n")
clean = "#{tmp}/clean body.md"
dirty = "#{tmp}/dirty body.md"
File.write(clean, "clean body\n")
File.write(dirty, "body #{marker}\n")

# gh と safe-gh は呼び出しごとに command と argv を記録してから、指定された応答だけを返す。
# 失敗時にも読めるデータを返し、終了コードの見落としを検出する。
gh = "#{tmp}/bin/gh"
File.write(gh, <<~'FAKE')
  #!/usr/bin/env ruby
  require "json"
  call = [File.basename($0), *ARGV]
  File.open(ENV.fetch("TRACE"), "a") { |f| f.puts JSON.generate(call) }
  response = JSON.parse(ENV.fetch("RESPONSES")).find { |args, _, _| args == call }
  abort "unexpected arguments" unless response
  print response[1]
  exit response[2]
FAKE
File.chmod(0o755, gh)
FileUtils.cp(gh, safe_gh)

trace = "#{tmp}/calls"
env = {
  "HOME" => home, "PATH" => "#{tmp}/bin", "ZDOTDIR" => "#{tmp}/zdot", "TMPDIR" => tmp,
  "GIT_CONFIG_NOSYSTEM" => "1", "GIT_CONFIG_GLOBAL" => ENV.fetch("GIT_CONFIG_GLOBAL"),
  "LC_ALL" => "en_US.UTF-8", "RUBYOPT" => "--disable-gems", "TRACE" => trace, "GH_STUB" => gh,
  "preflight" => "#{root}/shared/scripts/personal-review-routing-preflight.rb",
  "candidate" => "23", "gate_err" => "#{tmp}/gate.err"
}
# 同じ shell で毎回、block より先に gh の解決先を確認する。失敗は異常系の成功に数えない。
runner = <<~'SH'
  [ "$(command -v gh)" = "$GH_STUB" ] || exit 125
  if [ "$FAIL_TITLE" = yes ]; then
    printf() { return 1; }
  fi
  if [ "$TRACE_GREP" = yes ]; then
    grep() {
      command grep "$@"
      grep_rc=$?
      echo "grep=$grep_rc"
      return "$grep_rc"
    }
  fi
  . "$1"
SH

login = %w[gh api user --jq .login]
issues = %w[gh api --paginate --slurp] + ["repos/{owner}/{repo}/issues?labels=maintenance-sweep&state=all&per_page=100"]
oid = "abcde12345" * 4
tracking = "<!-- maintenance-sweep:tracking v1 -->\n<!-- maintenance-sweep:last-commit=#{oid} -->\n" \
           "<!-- maintenance-sweep:last-auditor=codex -->"
finding = "<!-- maintenance-sweep:fingerprint=docs/a.md:typo -->"
own = { user: { login: "tester" }, state: "open" }
pages = JSON.generate([
  [own.merge(number: 11, body: "intro\n#{tracking}"),
   own.merge(number: 12, user: { login: "other" }, body: finding)],
  [own.merge(number: 22, pull_request: {}, body: finding),
   own.merge(number: 23, state: "closed", state_reason: "completed", body: "#{finding}\n<!-- maintenance-sweep:no-contention -->"),
   own.merge(number: 24, body: "<!-- maintenance-sweep:fingerprint=lib/b.rb:check -->")]
])
listing = "tracking\t11\topen\t#{oid}\tcodex\n" \
          "finding\t23\tclosed\tcompleted\tno-contention\tdocs/a.md:typo\n" \
          "finding\t24\topen\t-\t-\tlib/b.rb:check\n"
view = %w[personal-safe-gh issue view 23]
claim = "## 主張\n記述が古い\n"
location = "## 場所\ndocs/a.md\n"
body = "前書き\n#{claim}## 根拠\n対象外\n#{location}## 補足\n末尾\n"
self_view = JSON.generate(author_trust: "self", body: body)

[["sh"], ["zsh", "-f"]].each do |shell|
  run = lambda do |id, block, vars: {}, calls: [], input: "", rc: 0, output: nil|
    label = "[#{shell.first}] #{id}"
    File.write(trace, "")
    child = env.merge(vars).merge("RESPONSES" => JSON.generate(calls))
    out, err, status = Open3.capture3(child, *shell, "-c", runner, "test", "#{tmp}/#{block}.sh",
                                     chdir: "#{tmp}/repo", unsetenv_others: true, stdin_data: input)
    abort "FAIL: #{label} gh が代役でない" if status.exitstatus == 125
    actual = File.readlines(trace).map { |line| JSON.parse(line) }
    abort "FAIL: #{label} gh / safe-gh の呼び出しが違う #{actual.inspect}" unless actual == calls.map(&:first)
    ok = rc == :failure ? status.exited? && !status.success? : status.exitstatus == rc
    abort "FAIL: #{label} exit=#{status.exitstatus} #{err}" unless ok
    abort "FAIL: #{label} stdout が違う #{out.inspect}" if output && out != output
    out
  end

  me = [login, "tester\n", 0]
  list = [issues, pages, 0]
  run.call("L1/L2", :list, calls: [me, list], output: listing)
  run.call("L3 login", :list, calls: [[login, "tester\n", 1]], rc: :failure, output: "")
  run.call("L3 pages", :list, calls: [me, [issues, pages, 1]], rc: :failure, output: "")

  run.call("B1", :body, calls: [[view, self_view, 0]], output: claim + location)
  # self 以外にも本文を含め、本文の欠落だけで止まる実装を区別する。
  other = JSON.generate(author_trust: "other", body: body)
  missing = JSON.generate(author_trust: "self", body: "## 補足\n対象外\n")
  run.call("B2 other", :body, calls: [[view, other, 0]], rc: :failure, output: "")
  run.call("B2 safe-gh", :body, calls: [[view, self_view, 1]], rc: :failure, output: "")
  run.call("B2 sections", :body, calls: [[view, missing, 0]], rc: :failure, output: "")

  # 両側の件数を変え、reviewer をそのまま数える変更を検出する。
  range = run.call("R1 range", :range, vars: { "previous" => base })
  recent = run.call("R1 recent", :recent)
  run.call("R1 range count", :count, input: range, output: "claude=2 codex=1 none=1\n")
  run.call("R1 recent count", :count, input: recent, output: "claude=2 codex=1 none=2\n")
  run.call("R2 ref", :range, vars: { "previous" => "HEAD" }, rc: 2, output: "")
  run.call("R2 tree", :range, vars: { "previous" => tree }, rc: 2, output: "")
  run.call("R2 message", :count, input: range + "0" * 40 + "\n", rc: :failure, output: "")

  title = "sweep finding"
  args = { "title" => title, "body_file" => clean }
  FileUtils.cp("#{root}/shared/scripts/personal-public-safety-gate.rb", gate)
  File.chmod(0o755, gate)
  # 起動エラーで gh に届かなかった場合と、実物の gate が入力を拒否した場合を区別する。
  { "title" => "#{title} #{marker}", "body_file" => dirty }.each do |key, value|
    result = run.call("G1 #{key}", :gate, vars: args.merge(key => value))
    abort "FAIL: [#{shell.first}] G1 #{key} が gate で止まらない" unless result.match?(/^public-safety-gate: blocked: stdin:/)
  end
  run.call("G3 missing body", :gate, vars: args.merge("body_file" => "#{tmp}/missing"))
  # cat の失敗だけでは、printf と cat の間の && を ; に変えても終了コードが同じになる。
  run.call("G3 printf", :gate, vars: args.merge("FAIL_TITLE" => "yes"))
  create = ["gh", "issue", "create", "--title", title, "--body-file", clean, "--label", "maintenance-sweep"]
  run.call("G5", :gate, vars: args, calls: [[create, "", 0]])

  File.write(gate, <<~'SH')
    #!/bin/sh
    cat >/dev/null || exit 1
    echo 'public-safety-gate: warning: test' >&2
    exit 0
  SH
  warning = run.call("G2 warning", :gate, vars: args)
  abort "FAIL: [#{shell.first}] G2 警告が出ていない" unless warning.match?(/^public-safety-gate: warning:/)

  # gate が開いたままの出力ファイルを削除すると、root でも grep とその後の cat が読み出せない。
  File.write(gate, <<~'FAKE')
    #!/usr/bin/env ruby
    STDIN.read
    File.unlink(ENV.fetch("gate_err"))
  FAKE
  run.call("G2 grep error", :gate, vars: args.merge("TRACE_GREP" => "yes"), rc: :failure, output: "grep=2\n")

  File.chmod(0o644, gate)
  run.call("G4 permission", :gate, vars: args)
  File.unlink(gate)
  run.call("G4 missing", :gate, vars: args)
end
RUBY

echo "ok: maintenance-sweep-record-blocks"
