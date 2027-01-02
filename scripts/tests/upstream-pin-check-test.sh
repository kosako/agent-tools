#!/bin/sh
# shared/scripts/personal-upstream-pin-check.rb (参照元の pin の検査, #623) の self-test。
# 一時 directory の git repo と偽の gh で、一覧の形の検査・blob の hash の比べ方・確かめられない参照元の扱いを固定し、
# 実 repo では .github/upstream-pins.json の形、NOTICE の現在の pin、無改変のコピー 3 本の blob を検査する。
# NOTICE の説明文や、加工したファイルの中身は照合しない。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH= cd -- "$script_dir/../.." && pwd)

exec ruby -r"$script_dir/lib/markdown_units" - "$repo_root" <<'RUBY'
require "digest/sha1"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

repo_root = ARGV.fetch(0)
script = File.join(repo_root, "shared/scripts/personal-upstream-pin-check.rb")
load script
U = UpstreamPinCheck

$failures = []
def check(label, ok)
  $failures << label unless ok
end

SHA = ->(c) { c * 40 }
def config(upstreams)
  JSON.generate("schema_version" => 1, "upstreams" => upstreams)
end
GOOD = { "name" => "lib-a", "repo" => "o/lib", "pin" => SHA.("a"), "notice" => "shared/x/NOTICE.md",
         "files" => { "src/a.md" => SHA.("1"), "src/b.md" => SHA.("2") } }.freeze

# ---- 一覧の形 ----
check("parse: valid", U.parse_config(config([GOOD])).size == 1)
bad = {
  "duplicate key" => '{"schema_version":1,"schema_version":1,"upstreams":[]}',
  "extra top key" => JSON.generate("schema_version" => 1, "upstreams" => [GOOD], "x" => 1),
  "schema 2" => JSON.generate("schema_version" => 2, "upstreams" => [GOOD]),
  "empty upstreams" => config([]),
  "extra upstream key" => config([GOOD.merge("extra" => 1)]),
  "missing key" => config([GOOD.reject { |k, _| k == "notice" }]),
  "bad name" => config([GOOD.merge("name" => "Lib A")]),
  "duplicate name" => config([GOOD, GOOD]),
  "bad repo" => config([GOOD.merge("repo" => "o/../x")]),
  "repo without owner" => config([GOOD.merge("repo" => "lib")]),
  "short pin" => config([GOOD.merge("pin" => "abc123")]),
  "upper pin" => config([GOOD.merge("pin" => "A" * 40)]),
  "notice with .." => config([GOOD.merge("notice" => "shared/../x")]),
  "empty files" => config([GOOD.merge("files" => {})]),
  "path with .." => config([GOOD.merge("files" => { "src/../a.md" => SHA.("1") })]),
  "path with empty segment" => config([GOOD.merge("files" => { "src//a.md" => SHA.("1") })]),
  "absolute path" => config([GOOD.merge("files" => { "/etc/a" => SHA.("1") })]),
  "bad blob sha" => config([GOOD.merge("files" => { "src/a.md" => "x" })]),
  "duplicate file key" => config([GOOD]).sub('"src/b.md"', '"src/a.md"'),
  "not json" => "{",
}
bad.each do |label, text|
  raised = begin
    U.parse_config(text)
    false
  rescue U::RunError
    true
  end
  check("parse rejects #{label}", raised)
end

# ---- CLI (一時 repo と偽の gh) ----
tmp = Dir.mktmpdir
at_exit { FileUtils.rm_rf(tmp) }

# 最初の git より前に、親から継承した git の環境変数 (GIT_DIR や GIT_INDEX_FILE など、repo や index や設定を選ぶもの) を
# 外し、global と system の設定と hook を test のものに差し替える。fixture を作る git が、親の repo や index に触れない
# ようにする (#987)。GIT_DIR の継承を検査する case は env: で渡す。
ENV.keys.grep(/\AGIT_/).each { |key| ENV.delete(key) }
File.write(File.join(tmp, "gitconfig"), <<~CONFIG)
  [user]
  \tname = t
  \temail = t@example.invalid
  [init]
  \tdefaultBranch = main
  [core]
  \thooksPath = /dev/null
  \texcludesFile = /dev/null
  [commit]
  \tgpgsign = false
CONFIG
ENV["GIT_CONFIG_SYSTEM"] = "/dev/null"
ENV["GIT_CONFIG_GLOBAL"] = File.join(tmp, "gitconfig")

def git!(dir, *args)
  _o, e, st = Open3.capture3("git", *args, chdir: dir)
  raise "git #{args.join(' ')}: #{e}" unless st.success?
end

def make_repo(dir, files)
  FileUtils.mkdir_p(dir)
  git!(dir, "init", "-q")
  files.each do |rel, body|
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    if body.is_a?(Hash) && body[:symlink]
      File.symlink(body[:symlink], path)
    else
      File.write(path, body)
    end
  end
  git!(dir, "add", "-A")
  git!(dir, "commit", "-q", "-m", "fixture")
end

gh_dir = File.join(tmp, "fake-gh")
gh_bin = File.join(gh_dir, "bin")
FileUtils.mkdir_p(gh_bin)
File.write(File.join(gh_bin, "gh"), <<~'FAKE')
  #!/usr/bin/env ruby
  require "json"
  dir = ENV.fetch("FAKE_GH_DIR")
  File.open(File.join(dir, "calls.log"), "a") { |f| f.puts(JSON.generate("args" => ARGV, "gh_repo" => ENV.key?("GH_REPO"))) }
  routes = JSON.parse(File.read(File.join(dir, "routes.json")))
  route = ARGV.size == 2 && ARGV[0] == "api" ? routes[ARGV[1]] : nil
  exit 1 if route.nil?
  # {"body": …} の形の route は、期限の test のための振る舞い (sleep / close_and_sleep / orphan / linger) を持てる。
  if route.is_a?(Hash) && route.key?("body")
    sleep route["sleep"] if route["sleep"]
    if route["close_and_sleep"]
      $stdout.reopen(File::NULL)
      $stderr.reopen(File::NULL)
      sleep route["close_and_sleep"]
    end
    if route["orphan"]
      # linger なら、子を残したまま本体も走り続ける (本体の pid も file に残す)。pid の file は、一時の名前に書いてから
      # rename する (file が見えた時点で pid を読めるように)。
      put = lambda do |name, value|
        File.write(File.join(dir, "#{name}.tmp"), value)
        File.rename(File.join(dir, "#{name}.tmp"), File.join(dir, name))
      end
      put.call("gh.pid", Process.pid.to_s)
      child = Process.spawn("sleep", route["orphan"].to_s, pgroup: route["detached"] ? true : nil)
      put.call("orphan.pid", child.to_s)
      Process.detach(child)
      sleep route["linger"] if route["linger"]
    end
    route = route["body"]
  end
  print route.is_a?(String) ? route : JSON.generate(route)
FAKE
File.chmod(0o755, File.join(gh_bin, "gh"))
ENV_GH = { "PATH" => "#{gh_bin}:#{ENV.fetch('PATH')}", "FAKE_GH_DIR" => gh_dir, "GH_REPO" => "evil/elsewhere" }.freeze

def routes_for(repo, head, blobs, truncated: false, branch: "main")
  {
    "repos/#{repo}" => { "default_branch" => branch },
    "repos/#{repo}/git/ref/heads/#{branch}" => { "object" => { "sha" => head, "type" => "commit" } },
    "repos/#{repo}/git/trees/#{head}?recursive=1" => {
      "truncated" => truncated,
      "tree" => blobs.map { |p, s| { "path" => p, "type" => "blob", "sha" => s } } + [{ "path" => "src", "type" => "tree", "sha" => SHA.("f") }]
    }
  }
end

# route を差し替え、前の case の呼び出しの記録と pid の file を消す (前の case の PID を今の case のものとして読まない)。
def set_routes(dir, routes)
  File.write(File.join(dir, "routes.json"), JSON.generate(routes))
  %w[calls.log gh.pid gh.pid.tmp orphan.pid orphan.pid.tmp].each { |name| FileUtils.rm_f(File.join(dir, name)) }
end

def calls(dir)
  path = File.join(dir, "calls.log")
  File.exist?(path) ? File.readlines(path).map { |l| JSON.parse(l) } : []
end

def run_cli(dir, env: {})
  Open3.capture3(env, "ruby", $script_path, chdir: dir)
end
$script_path = script

# 一覧が無い repo: 所見なしで exit 0、gh を呼ばない。
none = File.join(tmp, "none")
make_repo(none, "README.md" => "x\n")
set_routes(gh_dir, {})
out, _err, st = run_cli(none, env: ENV_GH)
rep = JSON.parse(out) rescue nil
check("no config: exit 0", st.exitstatus == 0 && rep && rep["findings"] == [] && rep["scope"]["not_seen"].size == 1)
check("no config: gh is not called", calls(gh_dir).empty?)

# 変わっていない: exit 0。gh に GH_REPO を渡さない。
repo = File.join(tmp, "repo")
other = GOOD.merge("name" => "lib-b", "repo" => "o/other", "files" => { "docs/c.md" => SHA.("3") })
make_repo(repo, ".github/upstream-pins.json" => config([GOOD, other]))
same = routes_for("o/lib", SHA.("b"), { "src/a.md" => SHA.("1"), "src/b.md" => SHA.("2") })
       .merge(routes_for("o/other", SHA.("c"), { "docs/c.md" => SHA.("3") }))
set_routes(gh_dir, same)
out, _err, st = run_cli(repo, env: ENV_GH)
rep = JSON.parse(out)
check("unchanged: exit 0 and no findings", st.exitstatus == 0 && rep["findings"].empty? && rep["scope"]["seen"].size == 2)
check("unchanged: gh never sees GH_REPO", !calls(gh_dir).empty? && calls(gh_dir).none? { |c| c["gh_repo"] })
check("unchanged: only GET api calls", calls(gh_dir).all? { |c| c["args"].size == 2 && c["args"][0] == "api" })

# 変わった file と無くなった file: exit 1、参照元ごとに 1 件。
changed = routes_for("o/lib", SHA.("b"), { "src/a.md" => SHA.("9") })
          .merge(routes_for("o/other", SHA.("c"), { "docs/c.md" => SHA.("3") }))
set_routes(gh_dir, changed)
out, _err, st = run_cli(repo, env: ENV_GH)
rep = JSON.parse(out)
f = rep["findings"].first
check("changed: exit 1 with one finding", st.exitstatus == 1 && rep["findings"].size == 1)
check("changed: fingerprint and id", f && f["fingerprint"] == ".github/upstream-pins.json#upstream-lib-a" && f["id"] == "U01")
check("changed: claim names changed and removed files", f && f["claim"].include?("変わった file: src/a.md") && f["claim"].include?("無くなった file: src/b.md"))
check("changed: locations are notice and config", f && f["locations"] == ["shared/x/NOTICE.md", ".github/upstream-pins.json"])
check("changed: needs decision", f && f["needs_decision"] == true && rep["decisions"].size == 1)
required = %w[id fingerprint dimension kind severity confidence locations claim evidence impact recommendation needs_decision decision_reason]
check("changed: finding has the schema keys", f && (required - f.keys).empty?)

# tree の中の同じ path でも、blob でない entry は無くなったものとして扱う。
dir_only = routes_for("o/lib", SHA.("b"), { "src/b.md" => SHA.("2") })
dir_only["repos/o/lib/git/trees/#{SHA.('b')}?recursive=1"]["tree"] << { "path" => "src/a.md", "type" => "tree", "sha" => SHA.("1") }
set_routes(gh_dir, dir_only.merge(routes_for("o/other", SHA.("c"), { "docs/c.md" => SHA.("3") })))
out, _err, st = run_cli(repo, env: ENV_GH)
rep = JSON.parse(out)
check("non-blob entry counts as removed", st.exitstatus == 1 && rep["findings"].first["claim"].include?("無くなった file: src/a.md"))

# 1 つの参照元を確かめられない: exit 2 でも JSON を出し、残りは確かめる。
partial = routes_for("o/other", SHA.("c"), { "docs/c.md" => SHA.("4") })
set_routes(gh_dir, partial)
out, _err, st = run_cli(repo, env: ENV_GH)
rep = JSON.parse(out) rescue nil
check("one upstream unverifiable: exit 2 with JSON", st.exitstatus == 2 && rep && rep["scope"]["not_seen"].size == 1)
check("one upstream unverifiable: the other is still checked", rep && rep["findings"].size == 1 && rep["findings"][0]["fingerprint"].end_with?("lib-b"))

# 途中で切れた tree、形の外れた応答は確かめられない。
{
  "truncated tree" => routes_for("o/lib", SHA.("b"), { "src/a.md" => SHA.("1") }, truncated: true),
  "branch outside the form" => routes_for("o/lib", SHA.("b"), { "src/a.md" => SHA.("1") }, branch: "a/b"),
  "short head sha" => routes_for("o/lib", "abc", { "src/a.md" => SHA.("1") }),
  "not json" => { "repos/o/lib" => "not json" },
}.each do |label, r|
  set_routes(gh_dir, r.merge(routes_for("o/other", SHA.("c"), { "docs/c.md" => SHA.("3") })))
  out, _err, st = run_cli(repo, env: ENV_GH)
  rep = JSON.parse(out) rescue nil
  check("#{label}: exit 2 and not_seen", st.exitstatus == 2 && rep && rep["scope"]["not_seen"].any? { |l| l.start_with?("lib-a") })
end

# tree の entry の形が外れれば、その参照元を確かめられないにする (sha の欠けを「無くなった」、形の外れた sha を
# 「変わった」と読まない)。見る file でない entry の外れも同じ。残りの参照元は確かめる。
tree_path = "repos/o/lib/git/trees/#{SHA.('b')}?recursive=1"
{
  "short blob sha on a watched file" => { "path" => "src/a.md", "type" => "blob", "sha" => "x" },
  "missing sha on a watched file" => { "path" => "src/a.md", "type" => "blob" },
  "unknown type" => { "path" => "src/z", "type" => "link", "sha" => SHA.("5") },
  "non-object entry" => "src/a.md",
}.each do |label, entry|
  r = routes_for("o/lib", SHA.("b"), { "src/b.md" => SHA.("2") })
  r[tree_path]["tree"] << entry
  set_routes(gh_dir, r.merge(routes_for("o/other", SHA.("c"), { "docs/c.md" => SHA.("4") })))
  out, _err, st = run_cli(repo, env: ENV_GH)
  rep = JSON.parse(out) rescue nil
  check("#{label}: exit 2 and not_seen", st.exitstatus == 2 && rep && rep["scope"]["not_seen"].any? { |l| l.start_with?("lib-a") })
  check("#{label}: no finding for the unverifiable upstream", rep && rep["findings"].none? { |x| x["fingerprint"].end_with?("lib-a") })
  check("#{label}: the other upstream is still checked", rep && rep["findings"].any? { |x| x["fingerprint"].end_with?("lib-b") })
end

# ---- 時間の上限 (GitHubApi を直接使う。personal-ci-check の test と同じ形) ----
saved_env = ENV.to_h.slice("PATH", "FAKE_GH_DIR")
ENV["PATH"] = ENV_GH["PATH"]
ENV["FAKE_GH_DIR"] = gh_dir
api_call = lambda do |seconds|
  started = Time.now
  err = begin
    U::GitHubApi.new(repo, Time.now + seconds).json("repos/o/lib")
    nil
  rescue U::UpstreamError => e
    e.message
  end
  [err.to_s, Time.now - started]
end
alive = lambda do |pid|
  Process.kill(0, pid)
  true
rescue Errno::ESRCH
  false
end
begin
  set_routes(gh_dir, { "repos/o/lib" => { "sleep" => 30, "body" => {} } })
  err, took = api_call.call(1)
  check("time cap: a hanging gh is stopped (#{err}, #{took.round(1)}s)", err.include?("時間が上限") && took < 10)

  # gh の本体は終わったが、子 (同じ group) が stdout を握ったまま: pipe の待ちも期限で止め、子も止める。
  set_routes(gh_dir, { "repos/o/lib" => { "orphan" => 30, "body" => {} } })
  err, took = api_call.call(2)
  check("time cap: a pipe held by a child is bounded (#{err}, #{took.round(1)}s)", err.include?("時間が上限") && took < 10)
  orphan = (File.read(File.join(gh_dir, "orphan.pid")).to_i rescue 0) # file が無ければ、確かめられないので失敗にする
  gone_by = Time.now + 3
  sleep 0.1 while alive.call(orphan) && Time.now < gone_by
  check("time cap: the child holding the pipe is stopped", orphan.positive? && !alive.call(orphan))

  # 子が別の group に移って pipe を握る: group を止めても pipe は閉じないが、待ち続けない。
  set_routes(gh_dir, { "repos/o/lib" => { "orphan" => 30, "detached" => true, "body" => {} } })
  err, took = api_call.call(2)
  check("time cap: a pipe held by a child in another group is bounded (#{err}, #{took.round(1)}s)",
        err.include?("時間が上限") && took < 10)
  # 別の group に移った子は script では止められない。test も signal を送らず、fixture の sleep の上限で終わらせる
  # (後始末で PID の file を読むと、終わって再利用された PID を止めうるため)。

  # pipe は閉じたが、gh の本体が走り続ける: 本体の終わりの待ちも期限で止める。
  set_routes(gh_dir, { "repos/o/lib" => { "close_and_sleep" => 30, "body" => {} } })
  err, took = api_call.call(2)
  check("time cap: a gh that closed its output and keeps running is bounded (#{err}, #{took.round(1)}s)",
        err.include?("時間が上限") && took < 10)

  past = U::GitHubApi.new(repo, Time.now - 1)
  check("time cap: no call after the deadline", begin
    past.json("repos/o/lib")
    false
  rescue U::UpstreamError
    past.calls.zero?
  end)

  # ---- gh を起動した後の例外 (#987。personal-ci-check の test と同じ形) ----
  # $thread_countdown 回目の Thread.new を、$thread_wait_for の file ができる (gh が group の子を起動する) のを待って
  # から失敗させる。$fail_pipe_read なら、pipe の read を失敗させる。$interrupt_after (:spawn / :wait2 / :wait) なら、
  # その呼び出しの直後に、別の thread から main の thread に割り込む (Interrupt)。起動した PID を $spawned に残し、
  # $events が配列なら、signal と回収の順を記録する。
  failing_thread = Module.new do
    def new(*args, &block)
      if $thread_countdown
        $thread_countdown -= 1
        if $thread_countdown.zero?
          $thread_countdown = nil
          limit = Time.now + 5
          sleep 0.02 until File.exist?($thread_wait_for) || Time.now > limit
          raise ThreadError, "test"
        end
      end
      super
    end
  end
  Thread.singleton_class.prepend(failing_thread)
  failing_read = Module.new do
    def read(*args)
      raise IOError, "test" if $fail_pipe_read && !is_a?(File)

      super
    end
  end
  IO.prepend(failing_read)
  tracking = Module.new do
    def spawn(*args)
      pid = super
      $spawned = pid
      interrupt_main(:spawn)
      pid
    end

    def kill(signal, *targets)
      $events << [:kill, targets.first] if $events
      super
    end

    def wait2(*args)
      result = super
      $events << [:reaped, result[0]] if $events && result
      interrupt_main(:wait2) if result
      result
    end

    def wait(*args)
      pid = super
      $events << [:reaped, pid] if $events && pid
      interrupt_main(:wait) if pid
      pid
    end

    private

    def interrupt_main(point)
      return unless $interrupt_after == point

      $interrupt_after = nil
      Thread.new { Thread.main.raise(Interrupt) }.join
    end
  end
  Process.singleton_class.prepend(tracking)
  fault_call = lambda do |route, seconds|
    set_routes(gh_dir, { "repos/o/lib" => route })
    $spawned = nil
    begin
      U::GitHubApi.new(repo, Time.now + seconds).json("repos/o/lib")
      "ok"
    rescue U::UpstreamError => e
      e.message
    rescue Exception => e # 想定外の例外 (割り込みを含む) も、check の失敗として記録する
      "例外 #{e.class}"
    end
  end
  pid_in = ->(name) { File.read(File.join(gh_dir, name)).to_i rescue 0 }
  # gh (この process の直接の子) が止まって回収されたか。回収は呼び出しの中で済んでいるはずなので、待たずに waitpid で
  # 見る (ECHILD なら回収済み)。終わっていて未回収なら、ここで回収して失敗にする。走り続けていれば、test の後始末として
  # 止めて回収する。未回収の子の PID は再利用されないので、別の process に signal を送らない。
  reaped = lambda do |pid|
    return false unless pid.to_i.positive? # PID が無い (起動していない) なら、確かめられないので失敗にする

    begin
      done = Process.wait(pid, Process::WNOHANG)
    rescue Errno::ECHILD
      return true
    end
    if done.nil?
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
    false
  end
  # gh の子 (この process の孫) が止まったか。init に回収されるまで残りうるので、短い期限の中で消えるのを待つ。消えなくても
  # signal は送らない (回収された PID が再利用されていると、別の process を止めうるため)。残った子は fixture の sleep の
  # 上限で終わる。
  stopped = lambda do |pid|
    return false unless pid.to_i.positive? # PID が無い (起動していない) なら、確かめられないので失敗にする

    limit = Time.now + 3
    begin
      while Time.now < limit
        Process.kill(0, pid)
        sleep 0.05
      end
    rescue Errno::ESRCH, Errno::EPERM # EPERM はほかの user の process で、自分が起動した子ではない
      return true
    end
    false
  end
  kill_after_reap = lambda do |events|
    events.each_with_index.any? do |(kind, target), i|
      kind == :kill && events[0...i].any? { |(k, pid)| k == :reaped && pid == target.abs }
    end
  end

  # gh を起動できないときも、作った pipe をすべて閉じる (数える間は GC で閉じないようにする)。
  ENV["PATH"] = File.join(tmp, "no-gh")
  GC.disable
  open_fds = Dir.children("/dev/fd").size
  message = fault_call.call({ "body" => {} }, 20)
  left_fds = Dir.children("/dev/fd").size - open_fds
  GC.enable
  ENV["PATH"] = ENV_GH["PATH"]
  check("spawn failure: UpstreamError (#{message})", message == "gh を起動できない")
  check("spawn failure: no pipe is left open (#{left_fds})", left_fds.zero?)
  # reader の thread を作れない: gh の本体と、group に残る子を止め、gh を回収する。
  $thread_countdown = 2
  $thread_wait_for = File.join(gh_dir, "orphan.pid")
  message = fault_call.call({ "orphan" => 30, "linger" => 30, "body" => {} }, 20)
  check("thread error: the ThreadError is raised (#{message})", message == "例外 ThreadError")
  check("thread error: gh is stopped and reaped", reaped.call(pid_in.call("gh.pid")))
  check("thread error: the child in the group of gh is stopped", stopped.call(pid_in.call("orphan.pid")))
  # reader の thread が読む途中で失敗しても、期限で止めたときは gh を回収してから決まった失敗 (UpstreamError) にする。
  $fail_pipe_read = true
  message = fault_call.call({ "sleep" => 30, "body" => {} }, 1)
  $fail_pipe_read = false
  check("reader error: the deadline still ends in UpstreamError (#{message})", message.include?("時間が上限"))
  check("reader error: gh is stopped and reaped", reaped.call($spawned))
  # 起動の直後 (PID を覚える前) に割り込まれても、gh を見失わずに止めて回収する (best effort)。
  $interrupt_after = :spawn
  message = fault_call.call({ "sleep" => 30, "body" => {} }, 20)
  check("interrupt after spawn (best effort): Interrupt is raised (#{message})", message == "例外 Interrupt")
  check("interrupt after spawn (best effort): gh is stopped and reaped", reaped.call($spawned))
  # 回収の直後 (PID を消す前) に割り込まれても、回収した PID と group に signal を送らない (best effort)。
  $events = []
  $interrupt_after = :wait2
  message = fault_call.call({ "body" => [] }, 20)
  events = $events
  $events = nil
  check("interrupt after reap (best effort): Interrupt is raised (#{message})", message == "例外 Interrupt")
  check("interrupt after reap (best effort): no signal after the reap (#{events.inspect})",
        events.any? { |(k, _)| k == :reaped } && events.none? { |(k, _)| k == :kill })
  # 期限で止めて回収した直後 (PID を消す前) に割り込まれても、回収した PID に 2 回目の signal を送らない (best effort)。
  $events = []
  $interrupt_after = :wait
  message = fault_call.call({ "sleep" => 30, "body" => {} }, 1)
  events = $events
  $events = nil
  check("interrupt after stop (best effort): Interrupt is raised (#{message})", message == "例外 Interrupt")
  check("interrupt after stop (best effort): no signal to the reaped pid (#{events.inspect})",
        events.any? { |(k, _)| k == :kill } && !kill_after_reap.call(events))
  $interrupt_after = nil
ensure
  saved_env.each { |k, v| ENV[k] = v }
end

# 一覧が symlink・形が外れる: stdout を出さず exit 2。
link = File.join(tmp, "link")
make_repo(link, "real.json" => config([GOOD]), ".github/upstream-pins.json" => { symlink: "../real.json" })
set_routes(gh_dir, same)
out, err, st = run_cli(link, env: ENV_GH)
check("symlinked config: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.lines.size == 1 && err.include?("通常の file"))
broken = File.join(tmp, "broken")
make_repo(broken, ".github/upstream-pins.json" => "{")
out, err, st = run_cli(broken, env: ENV_GH)
check("broken config: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.lines.size == 1)

# 一覧は HEAD の commit から読み、作業ツリーの変更は読まない。
File.write(File.join(repo, ".github/upstream-pins.json"), "{")
set_routes(gh_dir, same)
_out, _err, st = run_cli(repo, env: ENV_GH)
check("reads HEAD, not the work tree", st.exitstatus == 0)
git!(repo, "checkout", "-q", "--", ".github/upstream-pins.json")

# repo を選ぶ git の環境変数、引数、git repo の外。
out, err, st = run_cli(repo, env: ENV_GH.merge("GIT_DIR" => File.join(repo, ".git")))
check("inherited GIT_DIR: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.include?("GIT_DIR"))
out, err, st = Open3.capture3(ENV_GH, "ruby", script, "--since", chdir: repo)
check("unknown argument: exit 2 with usage", st.exitstatus == 2 && out.empty? && err.include?("usage:"))
out, _err, st = Open3.capture3("ruby", script, "--help", chdir: repo)
check("--help: exit 0", st.exitstatus == 0 && out.start_with?("usage:"))
plain = File.join(tmp, "plain")
FileUtils.mkdir_p(plain)
out, err, st = run_cli(plain, env: ENV_GH.merge("GIT_CEILING_DIRECTORIES" => tmp))
check("outside a git repo: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.lines.size == 1)

# ---- 実 repo の一覧 ----
def current_pin?(text, pin)
  items = MarkdownUnits.items(text).grep(/\A- 参照 commit:/)
  items.size == 1 && items.first[/\b[0-9a-f]{40}\b/i] == pin
end

def takt_pins?(text, pin)
  # 同じ NOTICE に、取り込み元の sha256 を記録した別の表もある。
  tables = MarkdownUnits.paragraphs(text).select { |p| p.lstrip.start_with?("|") }.map do |table|
    table.lines.map do |line|
      line.strip.delete_prefix("|").delete_suffix("|").split("|", -1).map(&:strip)
    end
  end
  matches = tables.select { |table| table.first.include?("pin commit") }
  return false unless matches.size == 1

  header, separator, *rows = matches.first
  return false if header.count("pin commit") != 1 || rows.empty?
  return false unless separator.size == header.size && separator.all? { |cell| cell.match?(/\A:?-+:?\z/) }

  column = header.index("pin commit")
  rows.all? { |row| [pin, "`#{pin}`"].include?(row[column]) }
end

def blob_matches?(bytes, sha)
  Digest::SHA1.hexdigest("blob #{bytes.bytesize}\0".b + bytes.b) == sha
end

pin = SHA.("a")
old = SHA.("b")
item = "- 参照 commit: `#{pin}` (旧版 `#{old}`)\n"
history = "- 前の参照 commit: `#{old}`\n"
check("notice: only the current pin counts", current_pin?(item + history, pin))
check("notice: reject a stale pin", !current_pin?(item + history, old))
check("notice: reject a stale first hash", !current_pin?("- 参照 commit: `#{old}` (`#{pin}`)", pin))
check("notice: reject duplicate items", !current_pin?(item * 2, pin))
check("notice: require the current item", !current_pin?(history, old))
table = "| pin commit | file |\n|---|---|\n| `#{pin}` | a |\n"
check("notice: find the pin column by name", takt_pins?(table, pin))
check("notice: reject one stale row", !takt_pins?(table + "| `#{old}` | b |\n", pin))
check("notice: require a data row", !takt_pins?(table.lines.take(2).join, pin))
hello = "ce013625030ba8dba906f756967f9e9ca394464a" # git hash-object of "hello\n"
check("blob: exact bytes", blob_matches?("hello\n", hello))
check("blob: reject a one-byte change", !blob_matches?("Hello\n", hello))

real = File.join(repo_root, ".github/upstream-pins.json")
ups = U.parse_config(File.read(real))
check("real config parses", !ups.empty?)
ups.each do |u|
  notice = File.join(repo_root, u["notice"])
  check("real config: #{u['name']} notice exists", File.file?(notice))
  next unless File.file?(notice)

  text = File.read(notice)
  case u["name"]
  when "grill-me", "grill-with-docs", "security-audit-skill"
    check("real config: #{u['name']} current reference commit", current_pin?(text, u["pin"]))
  when "takt-policies"
    check("real config: takt-policies pin commit in every row", takt_pins?(text, u["pin"]))
  else
    check("real config: unknown NOTICE format for #{u['name']}", false)
  end
end

takt = ups.find { |u| u["name"] == "takt-policies" }
check("real config: takt-policies exists", takt)
if takt
  policies = File.join(repo_root, "shared/skills/personal-production-rail/references/policies")
  %w[coding.md existing-system-respect.md design-planning.md].each do |name|
    key = "builtins/ja/facets/policies/#{name}"
    path = File.join(policies, name)
    check("real config: files includes #{key}", takt["files"].key?(key))
    check("real config: #{name} matches the pinned blob",
          File.file?(path) && blob_matches?(File.binread(path), takt["files"][key]))
  end
end

if $failures.empty?
  puts "ok: upstream-pin-check"
else
  $failures.each { |l| warn "FAIL: #{l}" }
  exit 1
end
RUBY
