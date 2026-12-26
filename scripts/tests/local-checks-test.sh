#!/bin/sh
# personal-local-checks.rb の self-test (#1061)。
# GitHub の応答は、process の中の偽の API (World。status を id の大きい順に持つ) で返す。git の repo と personal-safe-run は本物を
# 使い、検査の command も実際に走らせる。最後の節だけ、PATH 上の偽の gh で、command としての入口と引数の渡し方を見る。
# 実際の GitHub の応答の形は見ない。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src="$repo_root/shared/scripts/personal-local-checks.rb"
safe_run="$repo_root/shared/scripts/personal-safe-run.rb"
[ -x "$src" ] || fail "not executable: $src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# この machine の git の設定 (commit の hook など) を、fixture の repo に効かせない。
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir "$tmp/deploy" "$tmp/bin"
cp "$src" "$tmp/deploy/personal-local-checks.rb"
cp "$safe_run" "$tmp/deploy/personal-safe-run"
git init -q -b main "$tmp/work"
git -C "$tmp/work" config user.email test@example.invalid
git -C "$tmp/work" config user.name test
echo one > "$tmp/work/file"
git -C "$tmp/work" add file
git -C "$tmp/work" commit -q -m one

ruby -r"$script_dir/lib/check_helper" -rstringio -rfileutils - "$tmp" "$safe_run" <<'RUBY'
TMP = File.realpath(ARGV[0])
require File.join(TMP, "deploy/personal-local-checks.rb")
load ARGV[1]
LC = LocalChecks
WORK = File.join(TMP, "work")
Dir.chdir(WORK)
HEAD = `git rev-parse HEAD`.chomp
TIP = "1" * 40
TIP2 = "2" * 40
REPO = "me/repo"
OPTIONS = { mode: "run", number: "12", "--repo" => REPO }.freeze
VERIFY = { mode: "verify", "--repo" => REPO, "--base-oid" => TIP, "--head-oid" => HEAD }.freeze

def copy(value)
  JSON.parse(JSON.generate(value))
end

def content(text)
  { "type" => "file", "encoding" => "base64", "size" => text.bytesize, "content" => [text].pack("m") }
end

# 偽の GitHub。seen は GET の path の回数、posts は届いた status の列。hook で応答を差し替える。
class World
  attr_accessor :user, :repo, :pull, :tips, :files, :statuses, :posts, :on_get, :on_post, :gets

  def initialize(declaration)
    @user = { "login" => "me" }
    @repo = { "full_name" => REPO, "private" => true, "owner" => { "login" => "me", "type" => "User" } }
    @pull = { "state" => "open", "merged" => false, "user" => { "login" => "me" },
              "head" => { "sha" => HEAD, "repo" => { "full_name" => REPO } }, "base" => { "ref" => "main" } }
    @tips = [TIP]
    @files = { TIP => declaration.is_a?(String) ? declaration : JSON.generate(declaration) }
    @statuses = []
    @posts = []
    @gets = Hash.new(0)
  end

  def add(state, description, login: "me", context: LC::CONTEXT)
    id = (@statuses.map { |s| s["id"] }.max || 100) + 1
    @statuses.unshift("id" => id, "context" => context, "state" => state, "description" => description,
                      "created_at" => "2026-12-26T00:00:00Z", "creator" => { "login" => login })
  end

  def get(path, allow_404: false)
    @gets[path] += 1
    found = @on_get&.call(path, @gets[path])
    return found unless found.nil?

    case path
    when "user" then @user
    when "repos/#{REPO}" then @repo
    when "repos/#{REPO}/pulls/12" then copy(@pull)
    when "repos/#{REPO}/git/ref/heads/main"
      { "ref" => "refs/heads/main", "object" => { "type" => "commit", "sha" => @tips.size > 1 ? @tips.shift : @tips[0] } }
    when %r{\Arepos/#{REPO}/contents/\.github/repo-baseline\.json\?ref=(\h{40})\z}
      text = @files.fetch(Regexp.last_match(1))
      raise LC::Stop, "404" if text.nil? && !allow_404

      text && content(text)
    when %r{\Arepos/#{REPO}/commits/#{HEAD}/statuses\?per_page=100&page=(\d+)\z}
      copy(@statuses.each_slice(100).to_a[Regexp.last_match(1).to_i - 1] || [])
    else raise "undefined path: #{path}"
    end
  end

  def post(path, body)
    raise "undefined post: #{path}" unless path == "repos/#{REPO}/statuses/#{HEAD}"

    @on_post&.call(@posts.size + 1)
    @posts << body.dup
    add(body["state"], body["description"], context: body["context"])
    copy(@statuses[0])
  end

  def states
    @posts.map { |post| post["state"] }
  end
end

# [exit, stdout, stderr (script の message と検査の出力)]。
def call(world, mode, options)
  $stdout = StringIO.new
  $stderr = StringIO.new
  saved = STDERR.dup
  child = File.join(TMP, "child.txt")
  STDERR.reopen(child, "w")
  code = begin
    LC.public_send(mode, world, options)
  rescue LC::Stop => e
    $stderr.puts e.message
    2
  end
  [code, $stdout.string, $stderr.string + File.read(child)]
ensure
  STDERR.reopen(saved)
  $stdout = STDOUT
  $stderr = STDERR
end

def run_it(world)
  call(world, :run, OPTIONS)
end

def verify_it(world, options = VERIFY)
  call(world, :verify, options)
end

def one(name, *command, **extra)
  { "name" => name, "command" => command }.merge(extra.map { |k, v| [k.to_s, v] }.to_h)
end

def decl(*checks)
  { "local_checks" => checks }
end

def reset_work
  system("git", "checkout", "-q", "main", exception: true)
  system("git", "reset", "-q", "--hard", HEAD, exception: true)
  system("git", "clean", "-qfdx", exception: true)
end

LOG = File.join(TMP, "order.log")
# 走ったことを LOG に残す検査。script は sh の本文で、args は $1 から渡す (path を sh の本文に埋め込まない)。
def logged(name, script = "true", *args)
  one(name, "sh", "-c", "printf '%s\\n' \"$1\" >> \"$2\"; shift 2; #{script}", "sh", name, LOG, *args)
end

def order
  File.exist?(LOG) ? File.read(LOG).split : []
ensure
  FileUtils.rm_f(LOG)
end

# ---- 宣言の形 (D01・D02) ----
check "limits equal personal-safe-run", LC::SECONDS_RANGE == SafeRun::SECONDS_RANGE && LC::FOOTPRINT_RANGE == SafeRun::FOOTPRINT_RANGE
parse = ->(value) { LC.parse_declaration(value.is_a?(String) ? value : JSON.generate(value)) }
stops = ->(value) { begin; parse.call(value); false; rescue LC::Stop; true; end }
{
  "one check" => decl(one("a", "true")),
  "twenty checks" => decl(*(1..20).map { |i| one("c#{i}", "true") }),
  "the longest name" => decl(one("a" * 40, "true")),
  "thirty-two arguments" => decl(one("a", *(["x"] * 32))),
  "the limits at the ends" => decl(one("a", "x", max_seconds: 1, max_footprint_mb: 1), one("b", "x", max_seconds: 86_400, max_footprint_mb: 1_048_576)),
  "Japanese arguments" => decl(one("a", "検査")),
  "other keys beside it" => decl(one("a", "true")).merge("required_checks" => ["x"]),
}.each { |label, value| check "accepts #{label}", !stops.call(value) }
{
  "null" => { "local_checks" => nil }, "an empty list" => decl, "an object" => { "local_checks" => {} },
  "twenty-one checks" => decl(*(1..21).map { |i| one("c#{i}", "true") }), "a string entry" => decl("a"),
  "a duplicate name" => decl(one("a", "true"), one("a", "false")), "an upper-case name" => decl(one("A", "true")),
  "a name with a newline" => decl(one("a\n", "true")), "a long name" => decl(one("a" * 41, "true")), "no name" => decl("command" => ["true"]),
  "an unknown key" => decl(one("a", "true", shell: true)), "no command" => decl("name" => "a"), "an empty command" => decl(one("a")),
  "a string command" => decl("name" => "a", "command" => "true"), "an empty argument" => decl(one("a", "true", "")),
  "a control character" => decl(one("a", "x\ty")), "a number argument" => decl(one("a", 1)), "thirty-three arguments" => decl(one("a", *(["x"] * 33))),
  "zero seconds" => decl(one("a", "x", max_seconds: 0)), "too many seconds" => decl(one("a", "x", max_seconds: 86_401)),
  "a float limit" => decl(one("a", "x", max_seconds: 60.0)), "a string limit" => decl(one("a", "x", max_footprint_mb: "1")),
  "a null limit" => decl(one("a", "x", max_footprint_mb: nil)), "too much memory" => decl(one("a", "x", max_footprint_mb: 1_048_577)),
  "a duplicate key" => '{"local_checks":[{"name":"a","command":["false"],"command":["true"]}]}',
  "a duplicate top-level key" => '{"local_checks":[{"name":"a","command":["false"]}],"local_checks":[{"name":"a","command":["true"]}]}',
  "a lone surrogate" => '{"local_checks":[{"name":"a","command":["\udc00"]}]}', "broken JSON" => "{", "a list at the top" => "[]", "bytes that are not UTF-8" => "\xFF",
}.each { |label, value| check "rejects #{label}", stops.call(value) }
check "no key means no declaration", parse.call("required_checks" => ["x"]).nil?
digest = ->(value) { parse.call(value).digest }
base = digest.call(decl(one("a", "x", "y"), one("b", "z")))
check "defaults written out give the same digest", base == digest.call(decl(one("a", "x", "y", max_seconds: 1800), one("b", "z", max_footprint_mb: 4096)))
{
  "a command" => decl(one("a", "x", "q"), one("b", "z")), "the split of arguments" => decl(one("a", "x y"), one("b", "z")), "a name" => decl(one("c", "x", "y"), one("b", "z")),
  "the order" => decl(one("b", "z"), one("a", "x", "y")), "a limit" => decl(one("a", "x", "y", max_seconds: 1799), one("b", "z")),
  "the number of checks" => decl(one("a", "x", "y")),
}.each { |label, value| check "#{label} changes the digest", base != digest.call(value) }

# ---- run の前提 (R01・R02)。どれも、status を付けず、検査を走らせない ----
world = ->(*checks) { World.new(decl(*(checks.empty? ? [logged("a")] : checks))) }
{
  "a public repo" => ->(w) { w.repo["private"] = false },
  "a repo whose visibility is unreadable" => ->(w) { w.repo.delete("private") },
  "someone else's repo" => ->(w) { w.repo["owner"]["login"] = "you" },
  "an organization's repo" => ->(w) { w.repo["owner"]["type"] = "Organization" },
  "a renamed repo" => ->(w) { w.repo["full_name"] = "me/other" },
  "a closed PR" => ->(w) { w.pull["state"] = "closed" },
  "a merged PR" => ->(w) { w.pull["merged"] = true },
  "a PR by a bot" => ->(w) { w.pull["user"]["login"] = "dependabot[bot]" },
  "a PR from a fork" => ->(w) { w.pull["head"]["repo"]["full_name"] = "you/repo" },
  "a PR whose fork is gone" => ->(w) { w.pull["head"]["repo"] = nil },
  "no baseline file" => ->(w) { w.files[TIP] = nil },
  "a baseline without the key" => ->(w) { w.files[TIP] = '{"required_checks":["x"]}' },
  "a broken declaration" => ->(w) { w.files[TIP] = '{"local_checks":[]}' },
  "another head" => ->(w) { w.pull["head"]["sha"] = "3" * 40 },
  "an untracked file" => ->(_w) { File.write("new", "x") },
  "an unstaged change" => ->(_w) { File.write("file", "x") },
  "a staged change" => ->(_w) { File.write("file", "x"); system("git", "add", "file", exception: true) },
}.each do |label, change|
  w = world.call
  change.call(w)
  code, out, = run_it(w)
  check "#{label} stops before anything (#{code} #{out})", code == 2 && w.posts.empty? && order.empty? && !out.include?("local-checks:")
  reset_work
end
system("git", "config", "status.showUntrackedFiles", "no", exception: true)
File.write("new", "x")
w = world.call
check "an untracked file is seen whatever the git config says", run_it(w)[0] == 2 && w.posts.empty?
system("git", "config", "--unset", "status.showUntrackedFiles", exception: true)
reset_work
# 同じ repo を指す値にする (git が失敗する値では、この検査が無くても後の git で止まる)。
ENV["GIT_DIR"] = File.join(WORK, ".git")
w = world.call
check "an inherited git variable stops", run_it(w)[0] == 2 && w.posts.empty? && order.empty?
ENV.delete("GIT_DIR")

# ---- run の結果 (R03〜R07・R10) と、verify で読んだときの区分 ----
w = world.call(logged("a", 'echo from-a; [ "$(pwd)" = "$1" ]', WORK), logged("b"))
code, out, err = run_it(w)
check "all pass (#{code} #{out} #{err})", code == 0 && out == "target: base #{TIP} / head #{HEAD}\ncheck a: success\ncheck b: success\nlocal-checks: success\n"
check "the declared order, at the root", order == %w[a b]
check "pending first, then one success for all", w.states == %w[pending success] && w.posts.map { |post| post["description"] }.uniq.size == 1
check "one context", w.posts.map { |post| post["context"] }.uniq == ["agent-tools/local-checks"]
check "the output of a check goes to stderr", err.include?("from-a")
check "verify accepts it", verify_it(w)[0, 2] == [0, "local-checks: success\n"]
first_run = w.posts[0]["description"]
run_it(w)
check "each run has its own number", w.posts[2]["description"] != first_run && verify_it(w)[0] == 0
order

w = world.call(logged("a", "exit 2"), logged("b"))
code, out, = run_it(w)
check "a failure does not stop the rest (#{out})", code == 1 && out.include?("check a: failure (exit 2)\ncheck b: success\nlocal-checks: failure") && order == %w[a b]
check "a failure is posted", w.states == %w[pending failure] && verify_it(w)[0, 2] == [1, "local-checks: failure\n"]
w = world.call(logged("a"), logged("b", "kill -KILL $$"))
code, out, = run_it(w)
check "a check that dies by a signal fails (#{out})", code == 1 && out.include?("check b: failure (signal 9)")
order
w = World.new(decl(one("slow", "sleep", "20", max_seconds: 1)))
code, out, = run_it(w)
check "the time limit fails (#{out})", code == 1 && out.include?("check slow: failure (時間の上限 1 秒)") && w.states == %w[pending failure]
w = World.new(decl(one("big", "ruby", "-e", "x = 'a' * 200_000_000; sleep 20", max_footprint_mb: 64), logged("b")))
code, out, = run_it(w)
check "the memory limit fails (#{out})", code == 1 && out.include?("check big: failure (memory の上限 64 MiB)") && order == %w[b]
w = World.new(decl(one("gone", "./no-such-command"), logged("b")))
code, out, = run_it(w)
check "a command that cannot start leaves pending (#{out})", code == 2 && w.states == %w[pending] && order.empty? && !out.include?("local-checks:")
check "verify says pending", verify_it(w)[0, 2] == [1, "local-checks: pending\n"]

w = world.call
w.on_post = ->(_n) { raise LC::Stop, "post failed" }
check "no pending, no check", run_it(w)[0] == 2 && order.empty?
w = world.call
run_it(w)
order
w.on_post = ->(n) { raise LC::Stop, "post failed" if n == 4 }
check "a result that cannot be posted is exit 2 and pending, not the old success", run_it(w)[0] == 2 && w.states == %w[pending success pending] && verify_it(w)[1] == "local-checks: pending\n"
order

# ---- 走らせている間の変化 (R09) ----
{
  "an untracked file" => "echo x > new", "a tracked change" => "echo x > file",
  "a new commit" => "git commit -q --allow-empty -m two",
}.each do |label, script|
  w = world.call(logged("a", script), logged("b"))
  code, out, = run_it(w)
  check "#{label} made by a check stops the rest (#{out})", code == 2 && order == %w[a] && w.states == %w[pending]
  reset_work
end
w = world.call(logged("a"), logged("b", "echo x > new"))
check "the last check that leaves a file posts no result", run_it(w)[0] == 2 && order == %w[a b] && w.states == %w[pending]
reset_work
w = world.call(logged("a", "echo x > new; exit 1"), logged("b"))
check "a failing check that leaves a file also stops", run_it(w)[0] == 2 && order == %w[a] && w.states == %w[pending]
reset_work
{
  "the head" => ->(w) { w.on_get = ->(path, n) { path.end_with?("/pulls/12") && n == 2 ? copy(w.pull).tap { |p| p["head"]["sha"] = "3" * 40 } : nil } },
  "the visibility" => ->(w) { w.on_get = ->(path, n) { path == "repos/#{REPO}" && n == 2 ? w.repo.merge("private" => false) : nil } },
  "the declaration" => ->(w) { w.tips = [TIP, TIP2]; w.files[TIP2] = JSON.generate(decl(one("a", "false"))) },
  "the declaration being gone" => ->(w) { w.tips = [TIP, TIP2]; w.files[TIP2] = nil },
}.each do |label, change|
  w = world.call
  change.call(w)
  check "a change of #{label} during the run leaves pending", run_it(w)[0] == 2 && w.states == %w[pending] && order == %w[a]
end
w = world.call
w.tips = [TIP, TIP2]
w.files[TIP2] = w.files[TIP].sub("{", "{ ")
check "a base that moved without changing the declaration is fine", run_it(w)[0] == 0 && order == %w[a]

# pending を付けている間に、別の commit が checkout されたら、その中身を 1 つも走らせない。
w = world.call(logged("a"), logged("b"))
w.on_post = ->(_n) { system("git", "commit", "-q", "--allow-empty", "-m", "other", exception: true) }
check "a checkout while posting the start runs nothing", run_it(w)[0] == 2 && order.empty? && w.states == %w[pending]
reset_work

# ---- safe-run の終わり方と report の食い違い ----
REPORT = { "version" => 1, "command_started" => true, "reason" => nil, "exit_status" => 0, "command_exit" => 0, "command_signal" => nil, "cleanup_complete" => true }.freeze
ended = ->(script) { Process.wait2(Process.spawn("sh", "-c", script))[1] }
reason = ->(status, **change) { begin; [:ok, LC.failure_reason(REPORT.merge(change.map { |k, v| [k.to_s, v] }.to_h), status, LC::Check.new("a", ["x"], 1, 1))]; rescue LC::Stop; :stop; end }
check "the report that agrees is read", reason.call(ended.call("exit 0")) == [:ok, nil] && reason.call(ended.call("exit 3"), exit_status: 3, command_exit: 3) == [:ok, "exit 3"] &&
                                        reason.call(ended.call("exit 137"), exit_status: 137, command_exit: nil, command_signal: 9) == [:ok, "signal 9"]
{
  "safe-run failed after a good report" => [ended.call("exit 1"), {}], "safe-run died by a signal" => [ended.call("kill -KILL $$"), {}],
  "a signal and no exit_status" => [ended.call("kill -KILL $$"), { exit_status: nil, reason: "time" }],
  "no exit_status" => [ended.call("exit 0"), { exit_status: nil }], "another command exit" => [ended.call("exit 3"), { exit_status: 3, command_exit: 0 }],
  "another signal" => [ended.call("exit 137"), { exit_status: 137, command_exit: nil, command_signal: 15 }],
  "both an exit and a signal" => [ended.call("exit 0"), { command_signal: 9 }], "neither" => [ended.call("exit 0"), { command_exit: nil }],
  "no cleanup" => [ended.call("exit 0"), { cleanup_complete: false }], "a lost monitor" => [ended.call("exit 0"), { reason: "monitor" }],
}.each { |name, (status, change)| check "a report with #{name} is not a result", reason.call(status, **change) == :stop }

# ---- 中断 (R08) ----
flag = File.join(TMP, "started")
w = world.call(logged("a", 'echo $$ > "$1.new"; mv "$1.new" "$1"; exec sleep 30', flag), logged("b"))
# 検査が始まらなければ 20 秒で諦める (signal を送らず、下の check が落ちる)。
killer = Thread.new do
  200.times { File.exist?(flag) ? break : sleep(0.1) }
  Process.kill("TERM", Process.pid) if File.exist?(flag)
end
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
code, out, = run_it(w)
killer.join
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
check "an interrupt stops the check and the rest (#{code} #{out} #{elapsed.round(1)})", code == 2 && order == %w[a] && w.states == %w[pending] && elapsed < 15
alive = begin
  Process.kill(0, Integer(File.read(flag)))
rescue Errno::ESRCH, Errno::ENOENT => e
  e.class
end
check "the interrupted check is gone (#{alive})", alive == Errno::ESRCH
# 検査の process が無い間に届いた signal。最初の読み取りのとき、pending を付けるとき、終わった後の見直しのとき。
w = world.call
w.on_get = ->(path, n) { Process.kill("TERM", Process.pid) if path == "user" && n == 1; nil }
check "an interrupt during the first reads posts nothing", run_it(w)[0] == 2 && order.empty? && w.posts.empty?
w = world.call
w.on_post = ->(_n) { Process.kill("TERM", Process.pid) }
code, _, err = run_it(w)
check "an interrupt before the first check starts none (#{code} #{err})", code == 2 && !err.include?("を走らせます") && order.empty? && w.states == %w[pending]
w = world.call
w.on_get = ->(path, n) { Process.kill("TERM", Process.pid) if path.end_with?("/pulls/12") && n == 2; nil }
check "an interrupt after the last check posts no result", run_it(w)[0] == 2 && order == %w[a] && w.states == %w[pending]
LC::TRAPPED_SIGNALS.each { |name| Signal.trap(name, "DEFAULT") }
LC.instance_variable_set(:@interrupted, false)

# ---- 重なった実行 (R11) と、実行の取り違え ----
D = LC.parse_declaration(JSON.generate(decl(logged("a")))).digest
mark = ->(run, decl_digest = D) { "v1 run=#{run * 16} decl=#{decl_digest}" }
label = lambda do |*list, &change|
  w = world.call
  list.each { |state, description, extra| w.add(state, description, **(extra || {})) }
  change&.call(w)
  code, out, = verify_it(w)
  [code, out[/\Alocal-checks: (.*)\n\z/, 1]]
end
{
  "the plain success" => [[["pending", mark.("a")], ["success", mark.("a")]], [0, "success"]],
  "an old success before the last run" => [[["pending", mark.("a")], ["success", mark.("a")], ["pending", mark.("b")], ["failure", mark.("b")]], [1, "failure"]],
  "a late success of an overlapped run" => [[["pending", mark.("a")], ["pending", mark.("b")], ["success", mark.("a")]], [1, "run-mismatch"]],
  "two successes in a row" => [[["pending", mark.("a")], ["success", mark.("a")], ["success", mark.("a")]], [1, "run-mismatch"]],
  "a success without a start" => [[["success", mark.("a")]], [1, "run-mismatch"]],
  "a start by someone else" => [[["pending", mark.("a"), { login: "you" }], ["success", mark.("a")]], [1, "run-mismatch"]],
  "a start with another declaration" => [[["pending", mark.("a", "0" * 64)], ["success", mark.("a")]], [1, "run-mismatch"]],
  # 区分 (V02〜V07)
  "nothing" => [[], [1, "missing"]],
  "only other contexts" => [[["success", mark.("a"), { context: "ci/test" }]], [1, "missing"]],
  "someone else's success on top" => [[["pending", mark.("a")], ["success", mark.("a")], ["success", mark.("a"), { login: "you" }]], [1, "other-user"]],
  "someone else's stale pending" => [[["pending", "x", { login: "you" }]], [1, "other-user"]],
  "another declaration" => [[["pending", mark.("a", "0" * 64)], ["success", mark.("a", "0" * 64)]], [1, "stale-declaration"]],
  "another form" => [[["pending", "#{mark.("a")} "], ["success", "#{mark.("a")} "]], [1, "stale-declaration"]],
  "a trailing newline" => [[["pending", "#{mark.("a")}\n"], ["success", "#{mark.("a")}\n"]], [1, "stale-declaration"]],
  "no description" => [[["success", nil]], [1, "stale-declaration"]],
  "a stale pending" => [[["pending", mark.("a", "0" * 64)]], [1, "stale-declaration"]],
  "a pending in upper case on top" => [[["pending", mark.("a")], ["success", mark.("a")], ["pending", mark.("b"), { context: "Agent-Tools/Local-Checks" }]], [1, "pending"]],
  "a failure" => [[["pending", mark.("a")], ["failure", mark.("a")]], [1, "failure"]],
  "an error" => [[["pending", mark.("a")], ["success", mark.("a")], ["error", mark.("a")]], [1, "failure"]],
  "an unknown state" => [[["pending", mark.("a")], ["skipped", mark.("a")]], [2, nil]],
}.each { |name, (list, want)| got = label.call(*list); check "verify: #{name} (#{got.inspect})", got == want }
others = ->(n) { (1..n).map { |i| ["success", "x", { context: "ci/#{i}" }] } }
pair = [["pending", mark.("a")], ["success", mark.("a")]]
check "verify reads the next page (V08)", label.call(*pair, *others.call(99)) == [0, "success"] && label.call(*pair, *others.call(100)) == [0, "success"]
check "verify gives up after ten pages", label.call(*pair, *others.call(1000))[0] == 2 && label.call(*pair, *others.call(998)) == [0, "success"]
check "a page that shifted while reading cannot be judged", label.call(*pair, *others.call(99)) { |world|
  world.on_get = ->(path, _n) { path.end_with?("page=2") ? copy(world.statuses[99, 2]) : nil }
}[0] == 2
# 見つけた 2 件の後ろにある並びの乱れ。A の成功と開始の後に、新しい B の開始が並ぶ。
check "a newer start after the found pair cannot be judged", label.call(*pair) { |world|
  world.statuses << world.statuses[0].merge("id" => 900, "state" => "pending", "description" => mark.("b"))
}[0] == 2
check "a broken entry after the found pair cannot be judged", label.call(*pair) { |world| world.statuses << { "id" => 1 } }[0] == 2
check "a creator that is gone cannot be judged", label.call(*pair) { |world| world.statuses[0]["creator"] = nil }[0] == 2
check "an id that is not a number cannot be judged", label.call(*pair) { |world| world.statuses[0]["id"] = "1" }[0] == 2
check "a failed read cannot be judged (V09)", label.call(*pair) { |world| world.on_get = ->(path, _n) { raise LC::Stop, "x" if path.include?("/statuses?") } }[0] == 2
check "verify: public", label.call(*pair) { |world| world.repo["private"] = false } == [1, "not-private"]
check "verify: not mine", label.call(*pair) { |world| world.repo["owner"]["login"] = "you" } == [1, "not-personal"]
check "verify: no declaration", label.call(*pair) { |world| world.files[TIP] = nil } == [1, "undeclared"]
check "verify: a broken declaration", label.call(*pair) { |world| world.files[TIP] = '{"local_checks":[]}' }[0] == 2
check "verify: a file whose size does not match", label.call(*pair) { |world|
  world.on_get = ->(path, _n) { path.include?("/contents/") ? content("{}").merge("size" => 3) : nil }
}[0] == 2
# --file-oid は、読んだ本文の blob の OID (git hash-object と同じ値) と照合する。
file_oid = lambda do |oid|
  w = world.call
  pair.each { |state, description| w.add(state, description) }
  oid ||= IO.popen(["git", "hash-object", "--stdin"], "r+") { |io| io.write(w.files[TIP]); io.close_write; io.read.strip }
  verify_it(w, VERIFY.merge("--file-oid" => oid))
end
check "verify with the OID of the file", file_oid.call(nil)[0, 2] == [0, "local-checks: success\n"]
code, out, err = file_oid.call("9" * 40)
check "verify with the OID of another file cannot be judged", code == 2 && out.empty? && err.include?("--file-oid")

exit(@failed.zero? ? 0 : 1)
RUBY

# ---- command としての入口。偽の gh は、読む順に決まった応答を返し、POST の本文を記録する ----
cp "$src" "$tmp/deploy/personal-local-checks"
head=$(git -C "$tmp/work" rev-parse HEAD)
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env ruby
require "json"
dir = ENV.fetch("FAKE_GH_DIR")
File.open(File.join(dir, "log"), "a") { |f| f.puts ARGV.join(" ") }
warn "STDERR-CANARY-do-not-echo"
log = File.join(dir, "statuses.json")
list = File.exist?(log) ? JSON.parse(File.read(log)) : []
head = ENV.fetch("FAKE_GH_HEAD")
declaration = '{"local_checks":[{"name":"a","command":["sh","-c","echo COMMAND-CANARY; exit 0"]}]}'
abort "host" unless ARGV[0, 3] == %w[api --hostname github.com]
case ARGV.drop(3)
when ["user"] then puts '{"login":"me"}'
when ["repos/me/repo"] then puts '{"full_name":"me/repo","private":true,"owner":{"login":"me","type":"User"}}'
when ["repos/me/repo/pulls/12"]
  puts JSON.generate("state" => "open", "merged" => false, "title" => "TITLE-CANARY", "user" => { "login" => "me" }, "base" => { "ref" => "main" },
                     "head" => { "sha" => head, "repo" => { "full_name" => "me/repo" } })
when ["repos/me/repo/git/ref/heads/main"] then puts JSON.generate("ref" => "refs/heads/main", "object" => { "type" => "commit", "sha" => "1" * 40 })
when ["repos/me/repo/contents/.github/repo-baseline.json?ref=#{'1' * 40}"]
  puts JSON.generate("type" => "file", "encoding" => "base64", "size" => declaration.bytesize, "content" => [declaration].pack("m"))
when ["repos/me/repo/commits/#{head}/statuses?per_page=100&page=1"] then puts JSON.generate(list)
when ["--method", "POST", "repos/me/repo/statuses/#{head}", "--input", "-"]
  list.unshift(JSON.parse($stdin.read).merge("id" => list.size + 1, "creator" => { "login" => "me" }))
  File.write(log, JSON.generate(list))
  puts JSON.generate(list[0])
else
  warn "gh: Not Found (HTTP 404)"
  exit 1
end
GH
chmod 755 "$tmp/bin/gh" "$tmp/deploy/personal-local-checks"
cli() {
  (cd "$tmp/work" && FAKE_GH_DIR="$tmp" FAKE_GH_HEAD="$head" GH_HOST=example.invalid PATH="$tmp/bin:$PATH" \
    "$tmp/deploy/personal-local-checks" "$@") > "$tmp/out" 2> "$tmp/err"
}
base=1111111111111111111111111111111111111111
cli verify --repo me/repo --base-oid $base --head-oid "$head" && fail "verify before a run must not pass"
[ "$(cat "$tmp/out")" = "local-checks: missing" ] || fail "verify before a run: $(cat "$tmp/out" "$tmp/err")"
cli run 12 --repo me/repo || fail "run through gh: $(cat "$tmp/out" "$tmp/err")"
[ "$(tail -1 "$tmp/out")" = "local-checks: success" ] || fail "run output: $(cat "$tmp/out")"
if grep -q CANARY "$tmp/out"; then fail "stdout must keep to the closed lines"; fi
if grep -q "STDERR-CANARY\|TITLE-CANARY" "$tmp/err"; then fail "gh stderr or the title leaked"; fi
cli verify --repo me/repo --base-oid $base --head-oid "$head" || fail "verify after a run: $(cat "$tmp/out" "$tmp/err")"
rc=0
cli verify --repo me/repo --base-oid $base --head-oid "$head" --file-oid $base || rc=$?
[ "$rc" = 2 ] && [ ! -s "$tmp/out" ] || fail "verify with the OID of another file: exit $rc $(cat "$tmp/out" "$tmp/err")"
for args in "" "run" "run x --repo me/repo" "run 0 --repo me/repo" "run 12" "run 12 --repo me" "run 12 --repo me/repo --repo me/repo" \
  "run 12 --repo me/repo --base-oid $base" "run 12 --repo me/repo --file-oid $base" "verify --repo me/repo --base-oid $base --head-oid $base --file-oid abc" "verify --repo me/repo" "verify --repo me/repo --base-oid $base --head-oid abc" "verify 12 --repo me/repo" "check"; do
  : > "$tmp/log"
  rc=0
  # shellcheck disable=SC2086
  cli $args || rc=$?
  [ "$rc" = 2 ] && [ ! -s "$tmp/out" ] && [ ! -s "$tmp/log" ] || fail "usage error must stop before gh: '$args' (exit $rc)"
done
rm "$tmp/deploy/personal-safe-run"
rc=0
cli run 12 --repo me/repo || rc=$?
[ "$rc" = 2 ] || fail "a missing safe-run must stop (exit $rc)"
if grep -q POST "$tmp/log"; then fail "a missing safe-run must stop before the first status"; fi

echo "ok: local-checks-test"
