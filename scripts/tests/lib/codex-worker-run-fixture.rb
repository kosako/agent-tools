# frozen_string_literal: true
require "json"
require "fileutils"
require "open3"
require "rbconfig"
require "digest"

SOURCE, ROOT = ARGV.map { |v| File.realpath(v) }
# macOS の TMPDIR は /tmp と別の実体。子の TMPDIR は fixture 内の専用 directory にする。
# Linux の /tmp の下でも境界の単体検査は実行できるが、成功の結合検査には /tmp 外の TMPDIR が必要。
$count = 0
def assert(value, message)
  abort "FAIL: #{message}" unless value
  $count += 1
end

def write_exec(path, text)
  File.write(path, text)
  File.chmod(0755, path)
end

REAL_GIT = Open3.capture3("which", "git").first.strip
ENV.keys.grep(/\A(?:GIT_|CODEX_|GH_|HERDR_|FAKE_)/).each { |k| ENV.delete(k) }
# 短命な Ruby 子 process が多い。標準ライブラリだけなので RubyGems の起動を省く。
# 失敗や時計を -r で注入する起動は RUBYOPT を差し替えるので、そこでも --disable-gems を前に付けて渡す。
ENV["RUBYOPT"] = "--disable-gems"
ENV["HOME"] = File.join(ROOT, "home")
ENV["XDG_CONFIG_HOME"] = File.join(ROOT, "config")
CONFIG_FILE = File.join(ENV.fetch("HOME"), ".gitconfig")
ENV["CODEX_HOME"] = File.join(ROOT, "codex-home")
ENV["TMPDIR"] = File.join(ROOT, "tmp")
ENV["XDG_STATE_HOME"] = File.join(ROOT, "state ' $(touch INJECTED) `touch BACKTICK`")
ENV["HERDR_WORKSPACE_ID"] = "ws-test"
[ENV["HOME"], ENV["CODEX_HOME"], ENV["TMPDIR"]].each { |p| FileUtils.mkdir_p(p) }
BIN = File.join(ROOT, "bin")
DEPLOY = File.join(ROOT, "deployed ' scripts")
HOOKS = File.join(ROOT, "hooks")
[BIN, DEPLOY, HOOKS].each { |p| FileUtils.mkdir_p(p) }
%w[pre-commit commit-msg].each { |name| write_exec(File.join(HOOKS, name), "#!/bin/sh\nexit 0\n") }
File.write(CONFIG_FILE, <<~CONFIG)
  [user]
    name = Test Worker
    email = worker@example.invalid
  [core]
    hooksPath = #{HOOKS}
    excludesFile = /dev/null
  [init]
    defaultBranch = main
  [protocol "file"]
    allow = always
CONFIG

def with_git_color(key)
  original = File.binread(CONFIG_FILE)
  begin
    File.binwrite(CONFIG_FILE, original + "[color]\n  #{key} = always\n")
    yield
  ensure
    File.binwrite(CONFIG_FILE, original)
  end
end

File.write(File.join(ENV["CODEX_HOME"], "config.toml"), "model = \"fixture-model\"\nmodel_reasoning_effort = \"high\"\n")
%w[personal-codex-worker-run personal-codex-worker-preflight personal-packet].each do |name|
  FileUtils.cp(File.join(SOURCE, "shared", "scripts", name + ".rb"), File.join(DEPLOY, name))
  File.chmod(0755, File.join(DEPLOY, name))
end
%w[personal-git-hook-dispatcher personal-public-safety-gate personal-git-identity-gate personal-ai-trailer-gate].each do |name|
  write_exec(File.join(DEPLOY, name), "#!/bin/sh\nexit 0\n")
end
# 起動の回数が多い小さな偽の command は sh で書く (Ruby の起動を省く)。macOS の /bin/sh は bash を exec し直すので、
# 1 回ごとに数 ms 余分にかかる。dash があれば dash を使う。
FAKE_SHELL = File.executable?("/bin/dash") ? "/bin/dash" : "/bin/sh"

# 偽の command の記録を、起動ごとの配列にして返す。記録は起動ごとに、要素の数と各要素を NUL で区切って書く形
# (printf '%s\0' "$#" "$@")。引用符・改行・空の引数を含む値も元のとおりに戻る。
def nul_trace(path)
  data = File.binread(path).force_encoding(Encoding::UTF_8)
  return [] if data.empty?
  fields = data.split("\0", -1)
  abort "FAIL: trace must end with NUL: #{path}" unless fields.pop == ""
  calls = []
  until fields.empty?
    size = Integer(fields.shift, 10)
    abort "FAIL: truncated trace: #{path}" if fields.size < size
    calls << fields.shift(size)
  end
  calls
end

ENV["FAKE_GIT_REAL"] = REAL_GIT
ENV["FAKE_GIT_LOG"] = File.join(ROOT, "git-trace.bin")
# 偽の git は product の git の呼び出しのたびに起動する。記録の後、FAKE_GIT_FAIL を含む呼び出しを止める。
# 止めるのは、2 つ目の引数 (git -C <dir> の dir) が FAKE_GIT_FAIL_ROOT と一致するときだけ。2 つは組で設定する
# (Ruby の ARGV[1] == ENV["FAKE_GIT_FAIL_ROOT"] と同じく、引数が 2 つ未満なら FAKE_GIT_FAIL_ROOT が無いときだけ一致とみなす)。
# extra は exec の前に足す分岐 (check の test が使う)。set -e は使わない (分岐の [ ] は偽を返すのが普通)。
def write_fake_git(extra = "")
  write_exec(File.join(BIN, "git"), "#!#{FAKE_SHELL}\n" + <<~'HEAD' + extra + "exec \"$FAKE_GIT_REAL\" \"$@\"\n")
    printf '%s\0' "$#" "$@" >> "$FAKE_GIT_LOG" || exit 1
    if [ -n "${FAKE_GIT_FAIL+set}" ]; then
      root_matches=
      if [ "$#" -ge 2 ]; then
        [ -n "${FAKE_GIT_FAIL_ROOT+set}" ] && [ "$2" = "$FAKE_GIT_FAIL_ROOT" ] && root_matches=1
      else
        [ -z "${FAKE_GIT_FAIL_ROOT+set}" ] && root_matches=1
      fi
      if [ -n "$root_matches" ]; then
        for arg in "$@"; do
          if [ "$arg" = "$FAKE_GIT_FAIL" ]; then
            echo PRIVATE-REQUEST >&2
            exit 1
          fi
        done
      fi
    fi
  HEAD
end
write_fake_git

def git_trace
  nul_trace(ENV.fetch("FAKE_GIT_LOG"))
end

ENV["FAKE_HERDR_FILE"] = File.join(ROOT, "herdr.json")
ENV["FAKE_HERDR_LOG"] = File.join(ROOT, "herdr.jsonl")
write_exec(File.join(BIN, "herdr"), <<~'FAKE')
  #!/usr/bin/env ruby
  require "json"
  file = ENV.fetch("FAKE_HERDR_FILE")
  state = JSON.parse(File.read(file))
  File.open(ENV.fetch("FAKE_HERDR_LOG"), "a") { |f| f.puts JSON.generate(ARGV) }
  verb = ARGV.first(2).join(" ")
  if ENV["FAKE_HERDR_FAIL"] == verb || ENV["FAKE_HERDR_FAIL_ALL"]
    warn "PRIVATE-REQUEST"
    exit 1
  end
  if ENV["FAKE_HERDR_BAD"] == verb
    puts "PRIVATE-REQUEST"
    exit
  end
  case verb
  when "status"
    puts(ENV["FAKE_HERDR_OFF"] ? "status: stopped" : "status: running")
    exit
  when "tab list" then result = { "tabs" => state["tabs"] }
  when "pane list" then result = { "panes" => state["panes"] }
  when "pane read"
    print ENV.fetch("FAKE_PANE_OUTPUT", "PRIVATE-PANE\n")
    exit
  when "pane wait-output"
    if ENV["FAKE_WAIT_DONE"]
      File.write(File.join(ENV.fetch("FAKE_WAIT_DONE"), "done.txt"), "#{ARGV[ARGV.index('--match') + 1]} exit=0\n")
    end
    exit 1
  when "pane process-info"
    names = state.fetch("running", []).include?(ARGV.last) ? ["codex"] : ["zsh"]
    result = { "process_info" => { "foreground_processes" => names.map { |n| { "name" => n } } } }
  when "tab create"
    tab = { "tab_id" => "t1", "label" => ARGV[ARGV.index("--label") + 1] }
    pane = { "pane_id" => "p1", "tab_id" => "t1" }
    state["tabs"] << tab
    state["panes"] << pane
    result = { "tab" => tab, "root_pane" => pane }
  when "pane split"
    base = state["panes"].find { |p| p["pane_id"] == ARGV[ARGV.index("--pane") + 1] }
    pane = { "pane_id" => "p#{state['panes'].size + 1}", "tab_id" => base.fetch("tab_id") }
    state["panes"] << pane
    result = { "pane" => pane }
  when "pane rename"
    state["panes"].find { |p| p["pane_id"] == ARGV[2] }["label"] = ARGV[3]
    result = {}
  when "pane run"
    # 起動の依頼だけを記録する。実行は test 本体が zsh で行う。
    result = {}
  else abort "unexpected fake herdr command"
  end
  File.write(file, JSON.generate(state))
  puts JSON.generate("result" => result)
FAKE
ENV["FAKE_CODEX_FILE"] = File.join(ROOT, "codex.json")
# preflight が launch のたびに出す 3 つの問い合わせ (--version、exec --help、features list) は sh で返す。
# exec の形 (worker の起動) だけを、BIN の外に置いた Ruby の本体に渡す。本体は問い合わせの形を持たない。
ENV["FAKE_CODEX_BODY"] = File.join(ROOT, "codex-body.rb")
File.write(ENV.fetch("FAKE_CODEX_BODY"), <<~'BODY')
  require "json"
  File.write(ENV.fetch("FAKE_CODEX_FILE"), JSON.generate("argv" => ARGV, "cwd" => Dir.pwd, "stdin" => STDIN.read))
  File.write(ARGV[ARGV.index("-o") + 1], "fixture result\n")
  puts "fixture stdout"
  warn "fixture stderr"
  exit ENV.fetch("FAKE_CODEX_EXIT", "0").to_i
BODY
write_exec(File.join(BIN, "codex"), "#!#{FAKE_SHELL}\n" + <<~'FAKE')
  if [ "$#" -eq 1 ] && [ "$1" = --version ]; then
    printf '%s\n' 'codex-cli 0.156.0'
    exit 0
  fi
  if [ "$#" -eq 2 ] && [ "$1" = exec ] && [ "$2" = --help ]; then
    [ -n "${FAKE_CODEX_NO_HELP+set}" ] && exit 1
    printf '%s\n' '--sandbox workspace-write --config --disable --ignore-user-config --ignore-rules --output-last-message --add-dir `-`'
    exit 0
  fi
  if [ "$#" -eq 2 ] && [ "$1" = features ] && [ "$2" = list ]; then
    printf '%s\n' 'apps  stable  true' 'computer_use  stable  true' 'browser_use  stable  true'
    exit 0
  fi
  exec ruby "$FAKE_CODEX_BODY" "$@"
FAKE
ENV["PATH"] = BIN + File::PATH_SEPARATOR + ENV.fetch("PATH")
ENTRY = File.join(DEPLOY, "personal-codex-worker-run")

def run_cmd(*argv, **opts)
  out, err, status = Open3.capture3(*argv, **opts)
  assert(status.success?, "command failed: #{argv.first(3).inspect}: #{err}")
  out
end

def git(repo, *args)
  run_cmd(REAL_GIT, "-C", repo, *args).strip
end

ORIGIN = File.join(ROOT, "origin")
MAIN = File.join(ROOT, %q(main ' "quote" $(touch INJECTED) `touch BACKTICK`))
run_cmd(REAL_GIT, "init", "-q", ORIGIN)
File.write(File.join(ORIGIN, "base.txt"), "base\n")
git(ORIGIN, "add", ".")
git(ORIGIN, "commit", "-qm", "base")
BASE = git(ORIGIN, "rev-parse", "HEAD")
run_cmd(REAL_GIT, "clone", "-q", "--no-hardlinks", ORIGIN, MAIN)
git(MAIN, "switch", "-qc", "orchestrator")
File.write(File.join(MAIN, "local.txt"), "not origin main\n")
git(MAIN, "add", ".")
git(MAIN, "commit", "-qm", "local only")
FileUtils.mkdir_p(File.join(MAIN, ".agent-packets"))
REQUEST = "\n  PRIVATE-REQUEST\t\n\n### 内容\n文字列を保つ\n\n"
PACKET = File.join(MAIN, ".agent-packets", "7.md")
CLONE = MAIN + "-clones/7"

def reset_packet(fields = "", request = REQUEST)
  File.write(PACKET, "---\nissue: 7\ntitle: packet\nstate: open\nworker: codex\nupdated: 2026-01-01T00:00:00+09:00\n#{fields}---\n## 依頼\n#{request}## 結果\n\n## 次の入口\n\nnext\n")
end

def reset_herdr(state = { "tabs" => [], "panes" => [] })
  File.write(ENV.fetch("FAKE_HERDR_FILE"), JSON.generate(state))
  File.write(ENV.fetch("FAKE_HERDR_LOG"), "")
  File.write(ENV.fetch("FAKE_GIT_LOG"), "")
end

def events
  File.readlines(ENV.fetch("FAKE_HERDR_LOG")).map { |l| JSON.parse(l) }
end

def launch(expected = 0, env = {}, args = [], explicit: nil)
  argv = explicit || ["launch", "--repo", MAIN, "--issue", "7", *args]
  out, err, status = Open3.capture3(env, [ENTRY, ENTRY], *argv, chdir: MAIN)
  assert(status.exitstatus == expected, "launch exit #{status.exitstatus}, wanted #{expected}: #{out} #{err} at #{caller.first(2).join(', ')}")
  assert(out.lines.size == 1, "one JSON line")
  assert(!out.include?("PRIVATE-REQUEST") && !err.include?("PRIVATE-REQUEST"), "request must not leak")
  yield(out, err) if block_given?
  JSON.parse(out)
end

def blocked(at, code, env = {}, args = [], &block)
  before = events.count { |e| e.first(2) == %w[pane run] }
  result = launch(1, env, args, &block)
  assert(result["status"] == "BLOCKED" && result["blocked_at"] == at && result["reason_code"] == code, "block category: #{result}")
  assert(events.count { |e| e.first(2) == %w[pane run] } == before, "blocked must not run pane")
  result
end
