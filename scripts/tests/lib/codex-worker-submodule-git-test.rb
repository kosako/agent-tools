# frozen_string_literal: true
require_relative "codex-worker-run-fixture"

TRACE = File.join(ROOT, "git-trace2.jsonl")
SCRIPT = File.read(ENTRY)
USER_CONFIG = File.read(CONFIG_FILE)
TRAILER = "Co-Authored-By: Codex <codex@example.invalid>"
RESULT = "### 到達点\n済み。\n### 判断\nなし。\n### 未完\nなし。\n### 停止理由 または 質問\nなし。\n### commits\nなし。\n### 次の 1 アクション\nreview 待ち\n"
BODY = File.join(ROOT, "body.md")
File.write(BODY, "本文。\n")

write_exec(File.join(BIN, "pgrep"), "#!/bin/sh\nexit 1\n")
# 公開先の確認の間に登録が足される形は、FAKE_REGISTER に clone を渡して作る。
write_exec(File.join(BIN, "gh"), <<~'FAKE')
  #!/bin/sh
  [ "$1 $2" = "repo view" ] || exit 1
  if [ -n "${FAKE_REGISTER-}" ]; then
    "$FAKE_GIT_REAL" -C "$FAKE_REGISTER" update-index --add --cacheinfo "160000,1111111111111111111111111111111111111111,late" || exit 1
  fi
  echo '{"nameWithOwner":"owner/project"}'
FAKE
%w[personal-ja-style-check personal-work-marker-check].each do |name|
  FileUtils.cp(File.join(SOURCE, "shared/scripts", name + ".rb"), File.join(DEPLOY, name))
  File.chmod(0o755, File.join(DEPLOY, name))
end
STYLE = File.join(DEPLOY, "personal-ja-style-check")
STYLE_SCRIPT = File.read(STYLE)
# FAKE_VERIFY_OK があれば、回収前の照合だけを通す (照合の後に登録が足された形)。起動前の検査は本物のまま。
FileUtils.mv(File.join(DEPLOY, "personal-codex-worker-preflight"), File.join(DEPLOY, "preflight-real"))
write_exec(File.join(DEPLOY, "personal-codex-worker-preflight"), <<~'WRAPPER')
  #!/bin/sh
  if [ "$1" = --verify-git-snapshot ] && [ -n "${FAKE_VERIFY_OK-}" ]; then exit 0; fi
  exec "${0%/*}/preflight-real" "$@"
WRAPPER

def finish(run, nonce, code = 0, text = RESULT)
  reset_packet("branch: feat/7-test\nrun: #{run.to_json}\ntab: \"#7\"\n")
  File.write(File.join(run, "done.txt"), "CODEX-WORKER-DONE-#{nonce} exit=#{code}\n")
  File.write(File.join(run, "result.md"), text)
  File.write(File.join(run, "codex.log"), "log\n")
end

# 登録先の repository。作業ツリーに変更を残し、中へ入った git が必ず作業ツリーを調べる形にする。
def nested(dir)
  run_cmd(REAL_GIT, "init", "-q", dir)
  File.write(File.join(dir, "f"), "x\n")
  git(dir, "add", "f")
  git(dir, "commit", "-qm", "nested")
  File.write(File.join(dir, "f"), "changed\n")
  git(dir, "rev-parse", "HEAD")
end

MODULES = "[submodule \"n\"]\n\tpath = n\n\turl = ./n\n\tignore = none\n\tfetchRecurseSubmodules = true\n"
def register(commit: false)
  oid = nested(File.join(CLONE, "n"))
  File.write(File.join(CLONE, ".gitmodules"), MODULES)
  git(CLONE, "add", ".gitmodules")
  git(CLONE, "update-index", "--add", "--cacheinfo", "160000,#{oid},n")
  git(CLONE, "commit", "-qm", "link\n\n#{TRAILER}") if commit
  oid
end

# product の command を、登録先に入りやすい user の設定で走らせ、登録先を作業ツリーにした git の数を返す。
def traced(expected, argv, env = {}, ignore: "none")
  File.write(CONFIG_FILE, USER_CONFIG + "[diff]\n submodule = diff\n ignoreSubmodules = #{ignore}\n[submodule]\n recurse = true\n active = .\n")
  File.write(TRACE, "")
  result = launch(expected, { "GIT_TRACE2_EVENT" => TRACE, "FAKE_VERIFY_OK" => "1" }.merge(env), [], explicit: argv)
  [result, inside]
ensure
  File.write(CONFIG_FILE, USER_CONFIG)
end

# 登録先で起動した git を 2 つの記録で数える。子の process を登録先の下の directory で始めた記録と、process ごとの最初の
# def_repo (その git の作業ツリー)。fetch の子は登録先の .git の中で動くので、登録先の下をすべて見る。
# 同じ process が後から出す登録先の def_repo は、登録先の HEAD を読んだだけなので数えない。
def inside
  root = File.realpath(CLONE)
  under = ->(path) { (path + "/").start_with?(root + "/n/") }
  events = File.readlines(TRACE).map { |line| JSON.parse(line) }
  started = events.count { |event| event["event"] == "child_start" && event["cd"] && under.call(File.expand_path(event["cd"], root)) }
  repos = events.select { |event| event["event"] == "def_repo" }.uniq { |event| event["sid"] }
  started + repos.count { |event| under.call(event["worktree"]) }
end

# 対照: 指定を 1 つ空にした script では、同じ流れで登録先の中の git が 1 つ以上起動する。無ければ、その形は指定を見ていない。
def without(constant)
  if constant == :style
    changed = STYLE_SCRIPT.sub('"--ignore-submodules=dirty", ', "")
    assert(changed != STYLE_SCRIPT, "control removes the style flag")
    File.write(STYLE, changed)
  else
    changed = SCRIPT.sub(/^    #{constant} = %w\[[^\]]+\]\.freeze$/) { "    #{constant} = [].freeze" }
    assert(changed != SCRIPT, "control removes #{constant}")
    File.write(ENTRY, changed)
  end
  yield
ensure
  File.write(ENTRY, SCRIPT)
  File.write(STYLE, STYLE_SCRIPT)
end

SAVED = File.join(ROOT, "saved-clone")
def restore(from = SAVED)
  FileUtils.rm_rf(CLONE)
  run_cmd("cp", "-R", from, CLONE)
end

# setup は clone を戻した後の用意、check は結果と起動の数を受け取る。対照と本物で同じ流れを走らせる。
def flow(label, constants, expected, argv, setup, env = {})
  constants.each do |constant|
    restore
    setup.call
    _result, count = without(constant) { traced(expected, argv, env) }
    assert(count.positive?, "#{label}: without #{constant} git must run inside the nested repository")
  end
  restore
  setup.call
  result, count = traced(expected, argv, env)
  assert(count.zero?, "#{label}: git must not run inside the nested repository (#{count})")
  yield result if block_given?
end

reset_packet
reset_herdr
first = launch(0, {}, ["--branch", "feat/7-test"])
RUN, NONCE = first.values_at("run_dir", "nonce")
git(MAIN, "remote", "set-url", "--push", "origin", "https://github.com/owner/project.git")
File.write(File.join(CLONE, "work.txt"), "work\n")
git(CLONE, "add", "work.txt")
git(CLONE, "commit", "-qm", "work\n\n#{TRAILER}")
run_cmd("cp", "-R", CLONE, SAVED)
COLLECT = ["collect", "--repo", MAIN, "--issue", "7"].freeze
LAUNCH = ["launch", "--repo", MAIN, "--issue", "7"].freeze
CHECK = ["check", "--repo", MAIN, "--issue", "7", "--title", "題名", "--body-file", BODY].freeze

# 回収: 未 commit の登録は、今までどおり staged の残りとして数える。登録先の中だけの変更は数えない。
flow("collect", %w[NO_SUBMODULE_STATUS], 0, COLLECT, -> { register; finish(RUN, NONCE) }) do |result|
  assert(result["clone"] == { "head_on_branch" => true, "staged" => 2, "unstaged" => 0, "untracked" => 0 }, "collect counts the entry: #{result}")
end
# user の設定と .gitmodules が登録の変更を隠す値でも、同じ数になる。
restore
register
File.write(File.join(CLONE, ".gitmodules"), MODULES.sub("ignore = none", "ignore = all"))
git(CLONE, "add", ".gitmodules")
finish(RUN, NONCE)
result, count = traced(0, COLLECT, ignore: "all")
assert(count.zero? && result["clone"].values_at("staged", "unstaged", "untracked") == [2, 0, 0], "collect counts the entry against the user's setting: #{result}")
# 登録先の HEAD が登録と違えば、unstaged の残りとして数える。
moved = lambda do
  register(commit: true)
  git(File.join(CLONE, "n"), "commit", "-qam", "moved")
end
flow("collect moved", [], 0, COLLECT, -> { moved.call; finish(RUN, NONCE) }) do |result|
  assert(result["clone"].values_at("staged", "unstaged", "untracked") == [0, 1, 0], "collect counts the moved entry: #{result}")
end

# 停止の退避: patch は登録の OID の差分を残し、登録先の中の差分は開かない。
backup = lambda do
  register
  git(File.join(CLONE, "n"), "commit", "-qam", "moved")
  File.write(File.join(CLONE, "work.txt"), "changed\n")
  finish(RUN, NONCE, 17)
  Dir.glob(File.join(RUN, "wip-*")).each { |path| FileUtils.rm_rf(path) }
end
flow("backup", %w[NO_SUBMODULE_STATUS NO_SUBMODULE_DIFF], 1, COLLECT, backup) do |result|
  assert(result["reason_code"] == "executor-exit", "backup completes the stop: #{result}")
  staged, unstaged, status = %w[wip-staged.patch wip-unstaged.patch wip-status.txt].map { |name| File.read(File.join(RUN, name)) }
  assert(staged.include?("+Subproject commit ") && staged.include?("new file mode 160000"), "staged patch keeps the entry")
  assert(unstaged.include?("-Subproject commit ") && unstaged.include?("+changed\n") && !unstaged.include?("Submodule n"), "unstaged patch keeps the moved OID and ordinary changes")
  assert(status == "A  .gitmodules\nAM n\n M work.txt\n", "status keeps the entry: #{status}")
end

# 再利用の起動: 作業ツリーの確認、fetch、branch の 3 つの解決のどれでも入らない。最後は起動前の検査が登録を見つけて止め、診断を残す。
reuse = ->(fields = "branch: feat/7-test\n") { reset_packet("#{fields}last_run: #{RUN.to_json}\n") }
stopped = lambda do |result|
  assert(result.values_at("blocked_at", "reason_code") == %w[preflight preflight], "launch stops at the preflight: #{result}")
  assert(File.read(File.join(result["run_dir"], "preflight.err")).include?('登録された submodule があります (worker の clone では使えません): "n"'), "launch keeps the diagnosis")
end
flow("reuse", %w[NO_SUBMODULE_STATUS NO_SUBMODULE_FETCH], 1, LAUNCH, -> { register; reuse.call }, &stopped)
flow("reuse for a new branch", %w[NO_SUBMODULE_FETCH], 1, LAUNCH, -> { register; reuse.call("branch: feat/7-other\n") }, &stopped)
# 移り先だけに登録があり、登録先の directory が作業ツリーに残っている形。
local = lambda do
  register(commit: true)
  FileUtils.mv(File.join(CLONE, "n"), File.join(ROOT, "n-kept"))
  git(CLONE, "switch", "-q", "--detach", "HEAD~1")
  FileUtils.rm_rf(File.join(CLONE, "n"))
  FileUtils.mv(File.join(ROOT, "n-kept"), File.join(CLONE, "n"))
  reuse.call
end
flow("reuse local branch", %w[NO_SUBMODULE_SWITCH], 1, LAUNCH, local, &stopped)

# origin の同名 branch と、origin の main に登録がある形。登録は指揮役の repository から来る。
restore
register(commit: true)
linked = git(CLONE, "rev-parse", "HEAD")
FileUtils.cp_r(File.join(CLONE, "n"), File.join(ROOT, "n-source"))
git(MAIN, "fetch", "-q", CLONE, "feat/7-test:refs/heads/feat/7-remote")
unregistered = lambda do |fields|
  FileUtils.cp_r(File.join(ROOT, "n-source"), File.join(CLONE, "n"))
  reuse.call(fields)
end
remote = lambda do
  git(CLONE, "fetch", "-q", "origin", "refs/heads/feat/7-remote:refs/remotes/origin/feat/7-remote")
  unregistered.call("branch: feat/7-remote\n")
end
flow("reuse remote branch", %w[NO_SUBMODULE_SWITCH], 1, LAUNCH, remote, &stopped)
origin_main = git(ORIGIN, "rev-parse", "HEAD")
git(ORIGIN, "fetch", "-q", MAIN, "feat/7-remote")
git(ORIGIN, "update-ref", "refs/heads/main", linked)
flow("new branch from main", %w[NO_SUBMODULE_SWITCH], 1, LAUNCH, -> { unregistered.call("branch: feat/7-new\n") }, &stopped)
git(ORIGIN, "update-ref", "refs/heads/main", origin_main)
git(MAIN, "fetch", "-q", "origin", "+refs/heads/main:refs/remotes/origin/main")

# 公開前の検査: 登録先の中だけの変更は残りに数えない。文体検査の差分も入らず、ふつうの Markdown の指摘は変わらない。
publish = lambda do
  register(commit: true)
  File.write(File.join(CLONE, "doc.md"), "前の文 — 後の文。\n")
  git(CLONE, "add", "doc.md")
  git(CLONE, "commit", "-qm", "doc\n\n#{TRAILER}")
  reset_packet("branch: feat/7-test\nlast_run: #{RUN.to_json}\n")
  File.write(File.join(RUN, "collected-head"), git(CLONE, "rev-parse", "HEAD") + "\n")
  Open3.capture3(REAL_GIT, "-C", MAIN, "update-ref", "-d", "refs/heads/feat/7-test")
end
restore
publish.call
_result, count = without("NO_SUBMODULE_STATUS") { traced(1, CHECK) }
assert(count.positive?, "check: without NO_SUBMODULE_STATUS git must run inside the nested repository")
flow("check", %i[style], 0, CHECK, publish) do |result|
  assert(result["status"] == "READY" && result["docs_style_findings"] == 1, "check stays ready and counts the Markdown finding: #{result}")
end

# 照合を効かせると、どの入口も、登録を見つけて止まる。
real = { "FAKE_VERIFY_OK" => "" }
mismatch = lambda do |label, at, argv, env = real|
  before = File.binread(PACKET)
  result, count = traced(1, argv, env)
  assert(result.values_at("blocked_at", "reason_code") == [at, "snapshot-mismatch"], "#{label} stops at the verification: #{result}")
  assert(count.zero? && File.binread(PACKET) == before, "#{label} neither enters nor records")
  dir = %w[launch retry-empty].include?(argv.first) ? result["run_dir"] : RUN
  text = File.read(File.join(dir, "snapshot-verify.txt"))
  assert(text.include?("snapshot: 登録された submodule があります") && !JSON.generate(result).include?("submodule"), "#{label} keeps the diagnosis in the file: #{text}")
end
restore
register
finish(RUN, NONCE)
mismatch.call("collect", "clone", COLLECT)
finish(RUN, NONCE, 17)
Dir.glob(File.join(RUN, "wip-*")).each { |path| FileUtils.rm_rf(path) }
mismatch.call("stop", "clone", COLLECT)
assert(Dir.glob(File.join(RUN, "wip-*")).empty?, "stop makes no backup before the verification")
reuse.call
mismatch.call("reuse", "clone", LAUNCH)
finish(RUN, NONCE, 0, "")
result, count = traced(1, COLLECT, real)
assert(count.zero?, "the first empty result does not enter the nested repository")
assert(result["reason_code"] == "empty-result" && result["retryable"] == true, "the first empty result stays retryable: #{result}")
mismatch.call("retry-empty", "clone", ["retry-empty", "--repo", MAIN, "--issue", "7"])
restore
publish.call
mismatch.call("check", "fetch", CHECK)
# 検査の途中で足された登録は、返す直前の照合で止める。
restore
git(CLONE, "commit", "-q", "--allow-empty", "-m", "last\n\n#{TRAILER}")
reset_packet("branch: feat/7-test\nlast_run: #{RUN.to_json}\n")
File.write(File.join(RUN, "collected-head"), git(CLONE, "rev-parse", "HEAD") + "\n")
result, = traced(0, CHECK, real)
assert(result["status"] == "READY", "check without an entry stays ready: #{result}")
mismatch.call("check again", "fetch", CHECK, real.merge("FAKE_REGISTER" => CLONE))
puts "ok: codex-worker-submodule-git (#{$count} checks)"
