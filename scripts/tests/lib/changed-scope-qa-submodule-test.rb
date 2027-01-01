# frozen_string_literal: true
# changed-scope-qa-submodule-test.sh の本体。配備と同じ layout の script を、使い捨ての repository で走らせる。
require "fileutils"
require "json"
require "open3"

# 第 3 引数は走らせる組。組ごとに別の directory を使うので、並べて走らせられる。
SOURCE, base, GROUP = ARGV
ROOT = File.join(base, GROUP)
DEPLOY = File.join(ROOT, "deploy")
CONFIG = File.join(ROOT, "checks.json")
STATE = File.join(ROOT, "state")
HOME = File.join(ROOT, "home")
TRACE = File.join(ROOT, "trace.jsonl")
GITCONFIG = File.join(ROOT, "gitconfig")
CHECK_LOG = File.join(ROOT, "check.log")
CHECK = File.join(ROOT, "check")
QA = File.join(DEPLOY, "personal-changed-scope-qa")
SCRIPT = File.read(File.join(SOURCE, "shared/scripts/personal-changed-scope-qa.rb"), encoding: "UTF-8")
FileUtils.mkdir_p([DEPLOY, HOME])
%w[inner head moved unborn commits before registered plain].include?(GROUP) or abort("FAIL: unknown group #{GROUP}")
FileUtils.cp(File.join(SOURCE, "shared/scripts/personal-safe-run.rb"), File.join(DEPLOY, "personal-safe-run"))
File.chmod(0o755, File.join(DEPLOY, "personal-safe-run"))
File.write(CHECK, "#!/bin/sh\nprintf 'run\\n' >> \"$QA_TEST_LOG\"\n")
File.chmod(0o755, CHECK)

# 入れ子の git に渡る環境から、呼び出し元の GIT_ の指定を外す。
CLEAN = ENV.keys.grep(/\AGIT_/).map { |key| [key, nil] }.to_h
BASE = CLEAN.merge("GIT_CONFIG_SYSTEM" => "/dev/null", "GIT_CONFIG_GLOBAL" => GITCONFIG, "HOME" => HOME).freeze
# submodule の中を開く側に倒した user の設定。
LOOKING = "[core]\n excludesFile = /dev/null\n[user]\n name = test\n email = test@example.invalid\n" \
          "[init]\n defaultBranch = main\n[diff]\n submodule = diff\n" \
          " ignoreSubmodules = none\n[status]\n submoduleSummary = true\n[submodule]\n recurse = true\n active = .\n"
MODULES = "[submodule \"n\"]\n\tpath = n\n\turl = ./n\n\tignore = none\n"

def assert(condition, message)
  condition or abort("FAIL: #{message}")
end

def git(dir, *args)
  out, err, status = Open3.capture3(BASE, "git", "-C", dir, *args)
  status.success? or abort("FAIL: git #{args.inspect}: #{err}")
  out.chomp
end

def install(source = SCRIPT)
  File.write(QA, source)
  File.chmod(0o755, QA)
end

# hook を 1 回走らせ、check の起動の数と、submodule の中で起動した git の数と、残した指紋を返す。
def stop(repo, keep_state: false)
  FileUtils.rm_rf(STATE) unless keep_state
  File.write(TRACE, "")
  File.write(CHECK_LOG, "")
  File.write(CONFIG, JSON.generate(File.realpath(repo) => { "qa_checks" => [{ "name" => "suite", "command" => [CHECK] }] }))
  env = BASE.merge("GIT_TRACE2_EVENT" => TRACE, "AGENT_TOOLS_CHECKS_CONFIG" => CONFIG, "AGENT_TOOLS_QA_STATE_DIR" => STATE, "QA_TEST_LOG" => CHECK_LOG)
  out, err, status = Open3.capture3(env, QA, stdin_data: JSON.generate("hook_event_name" => "Stop", "stop_hook_active" => false), chdir: repo)
  assert(status.exitstatus.zero? && out.empty?, "hook must pass silently: #{status} #{out} #{err}")
  state = Dir.glob(File.join(STATE, "*.json")).map { |path| JSON.parse(File.read(path)) }.first
  { runs: File.readlines(CHECK_LOG).size, inside: inside(repo), scope: state && state["fingerprint"] }
end

# 子の process を submodule の下で始めた記録と、process ごとの最初の def_repo (その git の作業ツリー) を数える。同じ process が
# 後から出す def_repo は、submodule の HEAD を読んだだけなので数えない (codex-worker-submodule-git-test.rb と同じ数え方)。
def inside(repo)
  root = File.realpath(repo)
  under = ->(path) { (path + "/").start_with?(root + "/n/") }
  events = File.readlines(TRACE).map { |line| JSON.parse(line) }
  assert(events.any? { |event| event["event"] == "start" }, "trace must record the hook's git")
  started = events.count { |event| event["event"] == "child_start" && event["cd"] && under.call(File.expand_path(event["cd"], root)) }
  repos = events.select { |event| event["event"] == "def_repo" }.uniq { |event| event["sid"] }
  started + repos.count { |event| under.call(event["worktree"]) }
end

# 登録先の repository。作業ツリーに変更を残し、中へ入った git が必ず作業ツリーを調べる形にする。
def nested(dir)
  git(ROOT, "init", "-q", dir)
  File.write(File.join(dir, "f"), "x\n")
  git(dir, "add", "f")
  git(dir, "commit", "-qm", "one")
  File.write(File.join(dir, "f"), "dirty\n")
  git(dir, "rev-parse", "HEAD")
end

def repository(name, commit:, submodule: true)
  repo = File.join(ROOT, name)
  FileUtils.rm_rf(repo)
  git(ROOT, "init", "-q", repo)
  File.write(File.join(repo, "base.txt"), "base\n")
  git(repo, "add", "base.txt")
  if submodule
    oid = nested(File.join(repo, "n"))
    File.write(File.join(repo, ".gitmodules"), MODULES)
    git(repo, "add", ".gitmodules")
    git(repo, "update-index", "--add", "--cacheinfo", "160000,#{oid},n")
  end
  git(repo, "commit", "-qm", "seed") if commit
  repo
end

# submodule の HEAD を、登録された commit と違うものにする。
def advance(repo)
  git(File.join(repo, "n"), "commit", "-qam", "next")
  File.write(File.join(repo, "n", "f"), "dirty again\n")
end

# source の 1 か所だけを変えた script。変わらなければ、その対照は何も見ていない。
def changed(label, source = SCRIPT)
  result = yield(source.dup)
  assert(result != source, "control must change the script: #{label}")
  result
end

def drop_flag(constant, flag)
  changed("#{constant} #{flag}") { |text| text.sub(/^(  #{constant} = %w\[)([^\]]+)(\])/) { $1 + ($2.split - [flag]).join(" ") + $3 } }
end

def drop_call(marker, constant)
  changed("#{marker} #{constant}") { |text| text.sub(/^(.*#{Regexp.escape(marker)}.*), \*#{constant}\)/) { "#{$1})" } }
end

File.write(GITCONFIG, LOOKING)
STATUS_CALL = '"status", "--porcelain"'
HEAD_CALL = '"diff", "HEAD"'
STAGED_CALL = '"diff", "--cached"'
UNSTAGED_CALL = 'unstaged = git_output(root, "diff"'

# 形ごとに、repository と、外すと submodule の中で git が起動する指定を並べる。
flows = {
  "only the inside of the submodule is dirty" => ["inner", -> { repository("inner", commit: true) }, 0, -> { [
    drop_call(STATUS_CALL, "NO_SUBMODULE_STATUS"),
  ] }],
  "a tracked file is dirty too" => ["head", lambda {
    repo = repository("head", commit: true)
    File.write(File.join(repo, "base.txt"), "edit\n")
    repo
  }, 1, -> { [
    drop_call(STATUS_CALL, "NO_SUBMODULE_STATUS"), drop_call(HEAD_CALL, "NO_SUBMODULE_DIFF"),
    drop_flag("NO_SUBMODULE_DIFF", "--ignore-submodules=dirty"),
  ] }],
  "the submodule moved to another commit" => ["moved", lambda {
    repo = repository("moved", commit: true)
    advance(repo)
    repo
  }, 1, -> { [
    drop_call(HEAD_CALL, "NO_SUBMODULE_DIFF"), drop_flag("NO_SUBMODULE_DIFF", "--submodule=short"),
  ] }],
  "before the first commit" => ["unborn", lambda {
    repo = repository("unborn", commit: false)
    advance(repo)
    repo
  }, 1, -> { [
    drop_call(STATUS_CALL, "NO_SUBMODULE_STATUS"), drop_call(STAGED_CALL, "NO_SUBMODULE_DIFF"),
    drop_call(UNSTAGED_CALL, "NO_SUBMODULE_DIFF"), drop_flag("NO_SUBMODULE_DIFF", "--submodule=short"),
  ] }],
}
flows.each do |label, (group, setup, runs, controls)|
  next unless group == GROUP

  install
  result = stop(setup.call)
  assert(result[:inside].zero?, "#{label}: git must not run inside the submodule (#{result[:inside]})")
  assert(result[:runs] == runs, "#{label}: check runs #{result[:runs]}, expected #{runs}")
  controls.call.each_with_index do |source, index|
    install(source)
    assert(stop(setup.call)[:inside].positive?, "#{label}: control #{index} must start git inside the submodule")
  end
end

def write(repo, path, text)
  File.write(File.join(repo, path), text)
end

if GROUP == "commits"
  # submodule の中の変更は、親の変更と混ざっていても scope に数えない。親の変更は数える。
  install
  repo = repository("commits", commit: true)
  git(File.join(repo, "n"), "add", "f")
  assert(stop(repo)[:runs].zero?, "a staged change inside the submodule leaves no scope")
  write(repo, "n/new", "untracked\n")
  assert(stop(repo)[:runs].zero?, "an untracked file inside the submodule leaves no scope")
  write(repo, "base.txt", "edit one\n")
  first = stop(repo)
  assert(first[:runs] == 1, "a change of the parent must run the check")
  assert(stop(repo, keep_state: true)[:runs].zero?, "the same scope must use the cache")
  write(repo, "n/f", "only the inside changed\n")
  assert(stop(repo, keep_state: true)[:runs].zero?, "a change inside the submodule must not change the scope")
  write(repo, "base.txt", "edit two\n")
  second = stop(repo, keep_state: true)
  assert(second[:runs] == 1 && second[:scope] != first[:scope], "another change of the parent must run the check again")
  # 中がきれいなときの指紋と比べる。中に変更があるかどうかだけが指紋に混ざる形も見つける。
  repo = repository("cleaninside", commit: true)
  git(File.join(repo, "n"), "commit", "-qam", "clean")
  write(repo, "base.txt", "edit\n")
  clean = stop(repo)
  assert(clean[:runs] == 1, "a change of the parent must run the check with a clean submodule")
  { "an edit" => "n/f", "an untracked file" => "n/new" }.each do |label, path|
    write(repo, path, "first change\n")
    inner = stop(repo, keep_state: true)
    assert(inner[:runs].zero? && inner[:scope] == clean[:scope], "#{label} in a clean submodule must not change the scope")
  end

  # 登録された commit の変更は scope に数える。user の設定と .gitmodules が隠す側でも同じ。
  File.write(GITCONFIG, LOOKING.sub("ignoreSubmodules = none", "ignoreSubmodules = all"))
  repo = repository("moves", commit: true)
  write(repo, ".gitmodules", MODULES.sub("ignore = none", "ignore = all"))
  git(repo, "config", "submodule.n.ignore", "all")
  git(repo, "commit", "-qam", "hide")
  assert(git(repo, "status", "--porcelain").empty?, "the settings must hide the submodule from a plain status")
  advance(repo)
  first = stop(repo)
  assert(first[:runs] == 1, "a moved submodule commit must run the check")
  advance(repo)
  second = stop(repo, keep_state: true)
  assert(second[:runs] == 1 && second[:scope] != first[:scope], "another submodule commit must run the check again")
  git(repo, "update-index", "--cacheinfo", "160000,#{git(File.join(repo, 'n'), 'rev-parse', 'HEAD')},n")
  assert(stop(repo, keep_state: true)[:runs] == 1, "staging the new submodule commit must run the check")
  git(repo, "commit", "-qm", "move")
  assert(stop(repo, keep_state: true)[:runs].zero?, "a committed submodule move leaves no scope")
end

if GROUP == "before"
  # 初回 commit の前も、stage 済みの登録と、作業ツリー側の commit の移動の両方を数える。
  install
  repo = repository("before", commit: false)
  first = stop(repo)
  assert(first[:runs] == 1, "before the first commit the check must run")
  advance(repo)
  second = stop(repo, keep_state: true)
  assert(second[:runs] == 1, "a moved submodule commit must run the check before the first commit")
  advance(repo)
  third = stop(repo, keep_state: true)
  assert(third[:runs] == 1 && third[:scope] != second[:scope], "another moved commit must run the check before the first commit")
  # index と作業ツリーを同じ commit にそろえると、status は最初と同じ「追加」だけになる。違いは stage 済みの差分にだけ出る。
  git(repo, "update-index", "--cacheinfo", "160000,#{git(File.join(repo, 'n'), 'rev-parse', 'HEAD')},n")
  fourth = stop(repo, keep_state: true)
  assert(fourth[:runs] == 1 && fourth[:scope] != first[:scope], "another staged commit must run the check before the first commit")
end

if GROUP == "registered"
  # 登録の追加と削除、directory の消失は数え、初期化していない空の directory は数えない。
  install
  repo = repository("added", commit: true, submodule: false)
  git(repo, "update-index", "--add", "--cacheinfo", "160000,#{nested(File.join(repo, 'n'))},n")
  assert(stop(repo)[:runs] == 1, "a new submodule must run the check")
  repo = repository("removed", commit: true)
  FileUtils.rm_rf(File.join(repo, "n"))
  assert(stop(repo)[:runs] == 1, "a missing submodule directory must run the check")
  git(repo, "update-index", "--force-remove", "n")
  assert(stop(repo)[:runs] == 1, "a removed submodule must run the check")
  repo = repository("empty", commit: true)
  FileUtils.rm_rf(File.join(repo, "n"))
  FileUtils.mkdir(File.join(repo, "n"))
  assert(stop(repo)[:runs].zero?, "an uninitialized submodule leaves no scope")
end

if GROUP == "plain"
  # submodule の無い repository では、指定の有無で指紋が変わらない。
  plain = changed("no flags") { |text| text.gsub(/^(  NO_SUBMODULE_(?:STATUS|DIFF) = %w\[)[^\]]+\]/) { "#{$1}]" } }
  [true, false].each do |commit|
    repo = repository("plain", commit: commit, submodule: false)
    File.write(File.join(repo, "staged.txt"), "staged\n")
    git(repo, "add", "staged.txt")
    File.write(File.join(repo, "base.txt"), "unstaged\n")
    File.write(File.join(repo, "new.txt"), "untracked\n")
    scopes = [plain, SCRIPT].map do |source|
      install(source)
      result = stop(repo)
      assert(result[:runs] == 1, "a repository without submodules must run the check")
      result[:scope]
    end
    assert(scopes.first.is_a?(String) && scopes.first == scopes.last, "the flags must not change the scope of a repository without submodules")
  end
end
