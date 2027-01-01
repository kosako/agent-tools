# frozen_string_literal: true
# no-opencode-home-file: 子プロセスの HOME をテスト用の一時ディレクトリに差し替える。
# setup-source-test.sh の本体。scripts/ を写した一時の repository から、一時の home に配る。
require "digest"
require "fileutils"
require "find"
require "open3"
require "yaml"
require_relative "markdown_units"

SOURCE, base, GROUP = ARGV
ROOT = File.join(File.realpath(base), GROUP)
HOME = File.join(ROOT, "home")
REPO = File.join(HOME, "src/agent/agent-tools")
SKILL = "shared/skills/personal-demo.md"
MANIFEST = "shared/skills/personal-demo.asset.yml"
GITCONFIG = File.join(ROOT, "gitconfig")
FileUtils.mkdir_p([HOME, REPO])
# 自動の maintenance は止める。fixture の commit の後に裏で .git を書き換えて、「何も書かない」の比較に混ざるため。
File.write(GITCONFIG, "[user]\n name = test\n email = test@example.invalid\n[init]\n defaultBranch = main\n" \
                      "[gc]\n auto = 0\n[maintenance]\n auto = false\n")
CLEAN = ENV.keys.grep(/\AGIT_/).map { |key| [key, nil] }.to_h
BASE = CLEAN.merge("GIT_CONFIG_SYSTEM" => "/dev/null", "GIT_CONFIG_GLOBAL" => GITCONFIG, "HOME" => HOME,
                   "XDG_CONFIG_HOME" => File.join(HOME, ".config")).freeze

def assert(condition, message)
  condition or abort("FAIL: #{GROUP}: #{message}")
end

def run(*argv, env: {}, chdir: REPO)
  out, err, status = Open3.capture3(BASE.merge(env), *argv, stdin_data: "", chdir: chdir)
  [status.exitstatus, out, err]
end

def git(*args, chdir: REPO)
  code, out, err = run("git", *args, chdir: chdir)
  assert(code.zero?, "git #{args.inspect}: #{err}")
  out.chomp
end

def skill(body)
  "---\nname: personal-demo\ndescription: demo\n---\n\n#{body}\n"
end

def manifest(name)
  YAML.dump("schema_version" => 1, "name" => name, "kind" => "skill", "visibility" => "public", "targets" => %w[codex claude-code],
            "risk" => { "prompt_injection" => "low", "privacy" => "low" },
            "source" => { "path" => "shared/skills/#{name}.md", "format" => "markdown" }, "summary" => "demo")
end

def write(path, text, root: REPO)
  full = File.join(root, path)
  FileUtils.mkdir_p(File.dirname(full))
  File.write(full, text)
end

def commit(message)
  git("add", "-A")
  git("commit", "-qm", message)
  git("rev-parse", "HEAD")
end

def main_at(oid)
  git("update-ref", "refs/remotes/origin/main", oid)
end

# scripts/ (test を除く) と skill 1 つの repository。手元の origin/main を先端に合わせる。
def make_repo
  FileUtils.rm_rf(REPO)
  FileUtils.mkdir_p(REPO)
  git("init", "-q")
  FileUtils.cp_r(File.join(SOURCE, "scripts"), REPO)
  FileUtils.rm_rf(File.join(REPO, "scripts/tests"))
  write(".gitignore", "generated/\n*.log\n*.ignored.asset.yml\n")
  write(SKILL, skill("version one"))
  write(MANIFEST, manifest("personal-demo"))
  write("docs/closed/a.md", "a\n")
  write("docs/名前.md", "a\n")
  File.symlink("closed/a.md", File.join(REPO, "docs/link.md"))
  main_at(commit("one"))
end

# 中身を変えても、git の index の記録 (大きさと時刻) では気づけないようにする。
def keep_time(path)
  full = File.join(REPO, path)
  time = File.mtime(full)
  yield full
  File.utime(time, time, full)
end

# 呼ばれたら HOME の下に file を残す filter を、全部の file に付ける。
def watch_filter
  write(".git/watch", "#!/bin/sh\necho ran >> '#{File.join(HOME, 'filter-ran')}'\ncat\n")
  File.chmod(0o755, File.join(REPO, ".git/watch"))
  %w[clean smudge].each { |side| git("config", "filter.watch.#{side}", File.join(REPO, ".git/watch")) }
  write(".git/info/attributes", "* filter=watch\n")
end

HOMES = { "codex" => ".codex", "claude" => ".claude", "opencode" => ".config/opencode" }.freeze
FLAGS = HOMES.flat_map { |tool, dir| ["--#{tool}-home", File.join(HOME, dir)] }.freeze
HOMES.each_value { |dir| FileUtils.mkdir_p(File.join(HOME, dir)) }

def setup(*args, env: {}, script: File.join(REPO, "scripts/setup.sh"), chdir: REPO)
  run(script, *args, *FLAGS, env: env, chdir: chdir)
end

# HOME の下 (repository と .git、tool home を含む) の全部の path と中身と時刻。読んだだけの時刻は見ない。split index の共有の
# index は、git が読むたびに更新の時刻を変えるので、中身だけを見る。
def snapshot
  Find.find(HOME).map do |path|
    stat = File.lstat(path)
    body = stat.symlink? ? File.readlink(path) : (stat.file? && stat.readable? ? Digest::SHA256.file(path).hexdigest : "")
    shared = File.basename(path).start_with?("sharedindex.")
    [path, stat.ftype, stat.mode, shared ? nil : stat.mtime.to_f, body]
  end
end

# --apply が、決まった exit と理由で、何も書かずに、build より前に止まることを見る。
def stops(label, code, reason, *args, **options)
  before = snapshot
  got, out, err = setup("--apply", *args, **options)
  assert(got == code, "#{label}: exit #{got}, expected #{code}: #{out}#{err}")
  assert(out.empty?, "#{label}: stdout must be empty: #{out}")
  assert(err.include?(reason) && err.include?("何も書かずに止まりました"), "#{label}: reason #{reason.inspect}: #{err}")
  assert(snapshot == before, "#{label}: nothing may be written: #{(snapshot - before).first(3).inspect}")
end

DIFFERS = "配る元が手元の origin/main と同じでない"
UNSURE = "配る元が手元の origin/main と同じかを判定できない"

case GROUP
when "stop"
  # 違うと分かる形 (exit 1)。1 つずつ外す。
  cases = {
    "another commit" => ["HEAD (", -> { write(SKILL, skill("two")); commit("two") }],
    "the same tree in another commit" => ["HEAD (", -> { git("commit", "-q", "--allow-empty", "-m", "empty") }],
    "behind the main" => ["HEAD (", -> { write(SKILL, skill("two")); main_at(commit("two")); git("checkout", "-q", "--detach", "HEAD~1") }],
    "a staged change" => [SKILL, -> { write(SKILL, skill("two")); git("add", SKILL) }],
    "a staged change reverted in the work tree" => [SKILL, lambda {
      write(SKILL, skill("two")); git("add", SKILL); write(SKILL, skill("version one"))
    }],
    "an unstaged change" => [SKILL, -> { write(SKILL, skill("two")) }],
    "a staged change under a replaced commit" => [SKILL, lambda {
      write(SKILL, skill("two")); other = commit("two"); git("reset", "-q", "--soft", "HEAD~1"); git("replace", "HEAD", other)
    }],
    "a change with a monitor hook in the settings" => [SKILL, lambda {
      write(".git/monitor", "#!/bin/sh\necho ran > '#{File.join(HOME, 'monitor-ran')}'\n")
      File.chmod(0o755, File.join(REPO, ".git/monitor"))
      git("config", "core.fsmonitor", File.join(REPO, ".git/monitor"))
      write(SKILL, skill("two"))
    }],
    "a deleted file" => [MANIFEST, -> { File.delete(File.join(REPO, MANIFEST)) }],
    "a changed script" => ["scripts/build.sh", -> { File.open(File.join(REPO, "scripts/build.sh"), "a") { |io| io.puts "# x" } }],
    "a change of the same size and time" => [SKILL, lambda {
      git("config", "core.checkStat", "minimal"); git("config", "core.trustctime", "false")
      sleep(1.1); git("update-index", "--refresh")
      keep_time(SKILL) { |full| File.write(full, skill("version two")) }
    }],
    "a file marked assume-unchanged" => [SKILL, -> { git("update-index", "--assume-unchanged", SKILL); write(SKILL, skill("two")) }],
    "a file marked skip-worktree" => [SKILL, -> { git("update-index", "--skip-worktree", SKILL); File.delete(File.join(REPO, SKILL)) }],
    "a name that differs only in case" => [SKILL, lambda {
      git("config", "core.ignoreCase", "true")
      File.rename(File.join(REPO, SKILL), File.join(REPO, SKILL.sub("demo.md", "DEMO.md")))
    }],
    "a directory that differs only in case" => ["shared/skills", lambda {
      git("config", "core.ignoreCase", "true")
      File.rename(File.join(REPO, "shared/skills"), File.join(REPO, "shared/Skills"))
    }],
    "an execute bit hidden by the settings" => [SKILL, lambda {
      git("config", "core.fileMode", "false"); File.chmod(0o755, File.join(REPO, SKILL))
    }],
    # 実行できる file で見る (symlink の mode には実行 bit があるので、実行できない file では mode の違いで先に止まる)。
    "a symlink in place of a file" => ["HEAD と違う: scripts/build.sh", lambda {
      file = File.join(REPO, "scripts/build.sh")
      FileUtils.mv(file, File.join(ROOT, "moved.sh")); File.symlink(File.join(ROOT, "moved.sh"), file)
    }],
    "a file in place of a symlink" => ["docs/link.md", lambda {
      File.delete(File.join(REPO, "docs/link.md")); write("docs/link.md", "closed/a.md")
    }],
    "a symlink that points elsewhere" => ["docs/link.md", lambda {
      File.delete(File.join(REPO, "docs/link.md")); File.symlink("other.md", File.join(REPO, "docs/link.md"))
    }],
    "a symlink in place of a directory" => ["HEAD と違う: shared", lambda {
      FileUtils.rm_rf(File.join(ROOT, "moved")); File.rename(File.join(REPO, "shared"), File.join(ROOT, "moved"))
      File.symlink(File.join(ROOT, "moved"), File.join(REPO, "shared"))
    }],
    "an empty directory under shared" => ["shared/skills/empty", -> { FileUtils.mkdir(File.join(REPO, "shared/skills/empty")) }],
    # shared/ が commit に無く、git にも無視されている。
    "an ignored shared directory" => ["HEAD に無い file か directory がある: shared", lambda {
      git("rm", "-rq", "--cached", "shared"); write(".git/info/exclude", "shared\n"); main_at(commit("without shared"))
    }],
    "a shared directory of another case in the main" => ["shared", lambda {
      git("rm", "-rq", "--cached", "shared"); write(".git/info/exclude", "shared\n")
      git("update-index", "--add", "--cacheinfo", "100644,#{git('rev-parse', 'HEAD:docs/closed/a.md')},Shared/a.md")
      git("commit", "-qm", "another case"); main_at(git("rev-parse", "HEAD"))
    }],
    # 走らせる script が commit に無く、git にも無視されている。
    "an ignored script" => ["HEAD に無い file か directory がある: scripts/lib/build.rb", lambda {
      git("rm", "-q", "--cached", "scripts/lib/build.rb"); write(".git/info/exclude", "build.rb\n"); main_at(commit("without the script"))
    }],
    "an ignored link to a script" => ["HEAD に無い file か directory がある: scripts/lib/build.rb", lambda {
      git("rm", "-q", "--cached", "scripts/lib/build.rb"); write(".git/info/exclude", "build.rb\nx.rb\n")
      File.rename(File.join(REPO, "scripts/lib/build.rb"), File.join(REPO, "x.rb"))
      File.symlink("../../x.rb", File.join(REPO, "scripts/lib/build.rb")); main_at(commit("without the script"))
    }],
    "an ignored scripts directory" => ["HEAD に無い file か directory がある: scripts", lambda {
      git("rm", "-rq", "--cached", "scripts"); write(".git/info/exclude", "scripts\n"); main_at(commit("without scripts"))
    }],
    "an ignored file under scripts" => ["scripts/x.log", -> { write("scripts/x.log", "x\n") }],
    "an ignored file under shared" => ["shared/skills/x.log", -> { write("shared/skills/x.log", "x\n") }],
    "a change with a filter" => [SKILL, -> { watch_filter; write(SKILL, skill("version two")) }],
    "a change with a split index" => [SKILL, lambda {
      git("update-index", "--split-index"); write(SKILL, skill("two"))
      assert(!Dir.glob(File.join(REPO, ".git/sharedindex.*")).empty?, "the fixture must split the index")
    }],
    "an unresolved merge of a file the main does not have" => ["解決していない merge がある: docs/old.md", lambda {
      blob = git("rev-parse", "HEAD:#{SKILL}")
      write(".git/entries", "100644 #{blob} 1\tdocs/old.md\n100644 #{blob} 3\tdocs/old.md\n")
      run("sh", "-c", "git update-index --index-info < .git/entries")
    }],
    "an unresolved merge" => ["解決していない merge がある: #{SKILL}", lambda {
      blob = git("rev-parse", "HEAD:#{SKILL}")
      write(".git/entries", "0 #{'0' * 40}\t#{SKILL}\n100644 #{blob} 1\t#{SKILL}\n100644 #{blob} 2\t#{SKILL}\n")
      run("sh", "-c", "git update-index --index-info < .git/entries")
    }],
    "a staged new file outside shared" => ["note.txt", -> { write("note.txt", "x\n"); git("add", "note.txt") }],
    "an untracked file outside shared" => ["note.txt", -> { write("note.txt", "x\n") }],
    "an untracked file hidden by the settings" => ["note.txt", -> { write("note.txt", "x\n"); git("config", "status.showUntrackedFiles", "no") }],
    "an ignored manifest" => ["shared/skills/personal-x.ignored.asset.yml", -> { write("shared/skills/personal-x.ignored.asset.yml", manifest("personal-x")) }],
  }
  cases.each do |label, (reason, change)|
    make_repo
    change.call
    stops(label, 1, reason)
    assert(setup("--apply")[2].include?(DIFFERS), "#{label}: the message must say it differs")
  end
when "unknown"
  # 判定できない形 (exit 2)。
  cases = {
    "no origin/main" => ["show-ref", -> { git("update-ref", "-d", "refs/remotes/origin/main") }],
    "a look-alike of origin/main" => ["show-ref", lambda {
      git("update-ref", "refs/heads/refs/remotes/origin/main", "HEAD"); git("update-ref", "-d", "refs/remotes/origin/main")
    }],
    "no commit" => ["rev-parse", -> { FileUtils.rm_rf(File.join(REPO, ".git")); git("init", "-q") }],
    "not a repository" => ["rev-parse", -> { FileUtils.rm_rf(File.join(REPO, ".git")) }],
    "a directory inside another repository" => ["作業ツリーの root でない", lambda {
      FileUtils.rm_rf(File.join(REPO, ".git"))
      parent = File.dirname(REPO)
      git("init", "-q", chdir: parent)
      git("add", "-A", chdir: parent)
      git("commit", "-qm", "outer", chdir: parent)
      git("update-ref", "refs/remotes/origin/main", "HEAD", chdir: parent)
    }],
    "a missing object of a partial clone" => ["rev-parse", lambda {
      full = File.join(ROOT, "full")
      FileUtils.rm_rf(full)
      git("clone", "-q", "--bare", "--no-hardlinks", REPO, full)
      { "core.repositoryformatversion" => "1", "extensions.partialclone" => "origin", "remote.origin.url" => full,
        "remote.origin.promisor" => "true", "remote.origin.fetch" => "+refs/heads/*:refs/remotes/origin/*" }.each { |k, v| git("config", k, v) }
      oid = git("rev-parse", "HEAD")
      File.delete(File.join(REPO, ".git/objects", oid[0, 2], oid[2..-1]))
    }],
    "a broken index" => ["ls-files", -> { File.binwrite(File.join(REPO, ".git/index"), "broken") }],
    "a submodule" => ["submodule", lambda {
      dir = File.join(REPO, "n")
      git("init", "-q", dir)
      File.write(File.join(dir, "f"), "x\n")
      git("add", "f", chdir: dir)
      git("commit", "-qm", "n", chdir: dir)
      write(".gitmodules", "[submodule \"n\"]\n\tpath = n\n\turl = ./n\n")
      main_at(commit("link"))
    }],
    "an unreadable directory" => ["ls-files", -> { FileUtils.mkdir(File.join(REPO, "closed")); File.chmod(0, File.join(REPO, "closed")) }],
    "an unreadable directory of the main" => ["EACCES", -> { File.chmod(0, File.join(REPO, "docs/closed")) }],
    "an unreadable file" => ["EACCES", -> { File.chmod(0, File.join(REPO, "docs/closed/a.md")) }],
  }
  # 中身を git の無視する場所へ移し、commit には symlink だけを置く。
  { "shared" => "x.log", SKILL => "../../x.log", "scripts/lib/gate.rb" => "../../x.log" }.each do |path, link|
    cases["a symlink at #{path} in the main"] = ["通常の file でないものがある: #{path}", lambda {
      full = File.join(REPO, path)
      File.rename(full, File.join(REPO, "x.log"))
      File.symlink(link, full)
      assert(File.exist?(full), "the link must work")
      main_at(commit("link"))
    }]
  end
  cases.each do |label, (reason, change)|
    make_repo
    change.call
    stops(label, 2, reason)
    assert(setup("--apply")[2].include?(UNSURE), "#{label}: the message must say it cannot tell")
    %w[closed docs/closed docs/closed/a.md].map { |path| File.join(REPO, path) }.each { |path| File.chmod(0o755, path) if File.exist?(path) }
    FileUtils.rm_rf(File.join(File.dirname(REPO), ".git"))
  end

  # script と配る元が別の checkout。どちらも main と同じ。
  make_repo
  other = File.join(HOME, "other")
  git("worktree", "add", "-q", "--detach", other, "HEAD")
  own = "配る元の scripts/setup.sh でない"
  stops("another checkout", 2, own, "--root", other)
  # 照合の script だけが配る元への symlink でも、走る setup.sh のある checkout で決める。
  checker = File.join(other, "scripts/lib/source_state.rb")
  File.delete(checker)
  File.symlink(File.join(REPO, "scripts/lib/source_state.rb"), checker)
  stops("another checkout with a linked check", 2, own, "--root", REPO, script: File.join(other, "scripts/setup.sh"))
  # 同じ checkout の中でも、git の無視する写しからは進まない。scripts/ ごとの写し、setup.sh だけの写し、写しの directory から
  # setup.sh と照合の script だけを本物へ link した形 (各段は写しのまま)。
  write(".git/info/exclude", "*.bak*\n")
  FileUtils.cp_r(File.join(REPO, "scripts"), File.join(REPO, "scripts.bak"))
  stops("a copy of the scripts directory", 2, own, script: File.join(REPO, "scripts.bak/setup.sh"))
  %w[setup.sh lib/source_state.rb].each do |name|
    File.delete(File.join(REPO, "scripts.bak", name))
    File.symlink(File.join(REPO, "scripts", name), File.join(REPO, "scripts.bak", name))
  end
  stops("a copy with a linked setup.sh", 2, own, script: File.join(REPO, "scripts.bak/setup.sh"))
  FileUtils.rm_rf(File.join(REPO, "scripts.bak"))
  FileUtils.cp(File.join(REPO, "scripts/setup.sh"), File.join(REPO, "scripts/setup.bak.sh"))
  stops("a copy of setup.sh", 2, own, script: File.join(REPO, "scripts/setup.bak.sh"))
  File.delete(File.join(REPO, "scripts/setup.bak.sh"))
  code, _out, err = setup("--apply", "--root", File.join(HOME, "missing"))
  assert(code == 2 && err.include?("--root"), "a missing root must stop: #{err}")
  code, _out, err = setup("--apply", "--root", "")
  assert(code == 2 && err.include?("usage:"), "an empty root is a usage error: #{err}")

  # git を起動できない。
  tools = File.join(ROOT, "tools")
  FileUtils.mkdir_p(tools)
  %w[sh ruby dirname env uname].each { |name| File.symlink(`command -v #{name}`.chomp, File.join(tools, name)) }
  stops("no git", 2, "git を起動できない", env: { "PATH" => tools })

  # 継承した GIT_ の環境変数は、照合する repository と index を変えない。
  write(SKILL, skill("two"))
  clean = File.join(ROOT, "clean-index")
  FileUtils.cp(File.join(other, ".git").then { git("rev-parse", "--git-path", "index", chdir: other) }, clean)
  stops("inherited variables", 1, SKILL, env: { "GIT_DIR" => File.join(REPO, ".git"), "GIT_WORK_TREE" => other, "GIT_INDEX_FILE" => clean })
when "go"
  make_repo
  oid = git("rev-parse", "HEAD")
  same = "source: #{oid} (手元の origin/main と同じ)\n"
  placed = File.join(HOME, ".claude/skills/personal-demo/SKILL.md")
  before = Digest::SHA256.file(File.join(REPO, ".git/index")).hexdigest

  code, out, err = setup("--quiet")
  assert(code.zero? && out.start_with?(same) && out.include?("--apply を付けて再実行"), "a dry run on the main: #{out}#{err}")
  assert(!File.exist?(placed), "a dry run must not write to the tool home")
  # dry-run が作った generated/ (無視される) があっても進む。detached HEAD と別名の branch でも、commit が同じなら進む。
  git("checkout", "-q", "-b", "renamed")
  code, out, err = setup("--apply", "--quiet")
  assert(code.zero? && out.start_with?(same) && !out.include?("dry-run のみ"), "apply on the main: #{out}#{err}")
  assert(File.read(placed).include?("version one"), "apply must place the skill")
  assert(Digest::SHA256.file(File.join(REPO, ".git/index")).hexdigest == before, "the index must stay as it was")
  # symlink と .. を含む --root も、照合と全部の段で同じ directory を指す。
  File.symlink(File.join(REPO, "scripts"), File.join(ROOT, "link"))
  code, out, err = setup("--apply", "--allow-unmerged", "--root", File.join(ROOT, "link/.."))
  assert(code.zero? && out.start_with?(same) && !out.include?("note: source:"), "the flag changes nothing on the main: #{out}#{err}")

  # 全部の file に filter があり、時刻が index の記録より新しくても、filter を起動せずに同じと分かる。
  watch_filter
  now = Time.now + 5
  git("ls-files", "-z").split("\0").each { |path| File.utime(now, now, File.join(REPO, path)) unless File.symlink?(File.join(REPO, path)) }
  code, out, err = setup("--quiet")
  assert(code.zero? && out.start_with?(same) && !File.exist?(File.join(HOME, "filter-ran")), "no filter may run: #{out}#{err}")
  File.delete(File.join(REPO, ".git/info/attributes"))
  # 中身の同じ file に、変更を隠すフラグが付いていても、同じと分かる。
  git("update-index", "--assume-unchanged", SKILL)
  code, out, err = setup("--quiet")
  assert(code.zero? && out.start_with?(same), "a flag without a change: #{out}#{err}")
  git("update-index", "--no-assume-unchanged", SKILL)
  # split index でも、同じと分かる。
  git("update-index", "--split-index")
  code, out, err = setup("--quiet")
  assert(code.zero? && out.start_with?(same), "a split index: #{out}#{err}")
  git("update-index", "--no-split-index")
  # ASCII でない名前の directory にある checkout でも、locale に依らず照合できる。
  named = File.join(HOME, "配る元/agent-tools")
  git("worktree", "add", "-q", "--detach", named, "HEAD")
  [{}, { "LC_ALL" => "C" }, { "LC_ALL" => "en_US.UTF-8" }].each do |locale|
    code, out, err = setup("--quiet", env: locale, script: File.join(named, "scripts/setup.sh"))
    assert(out.start_with?(same), "a checkout in a named directory: #{locale} #{code} #{out}#{err}")
  end
  FileUtils.rm_rf(File.join(named, "generated"))
  git("worktree", "remove", named)

  # 違うとき: dry-run は理由を出して続き、flag を付けた --apply は配る。
  write(SKILL, skill("version two"))
  code, out, = setup("--quiet")
  assert(code.zero? && out.start_with?("note: source: #{DIFFERS}: ") && out.include?(SKILL) && out.include?("このままでは止まります"), "a dry run off the main: #{out}")
  assert(out.include?("==> sync") && out.include?("残っている間は止まります") && !out.include?("付けて再実行"), "a dry run must finish: #{out}")
  code, out, = setup("--allow-unmerged")
  assert(code.zero? && out.include?("--allow-unmerged で続けます") && out.include?("--apply と --allow-unmerged を付けて再実行"), "a dry run with the flag: #{out}")
  assert(File.read(placed).include?("version one"), "a dry run must not write to the tool home")
  code, out, = setup("--apply", "--allow-unmerged", "--quiet")
  assert(code.zero? && out.start_with?("note: source: #{DIFFERS}: "), "apply with the flag: #{out}")
  assert(File.read(placed).include?("version two"), "apply with the flag must place the skill")

  # 判定できないときも、flag を付ければ続く。
  git("update-ref", "-d", "refs/remotes/origin/main")
  code, out, = setup("--quiet")
  assert(code.zero? && out.start_with?("note: source: #{UNSURE}: "), "a dry run without origin/main: #{out}")
  code, out, = setup("--apply", "--allow-unmerged", "--quiet")
  assert(code.zero? && out.start_with?("note: source: #{UNSURE}: "), "apply with the flag without origin/main: #{out}")

  # 照合の script が決めた exit 以外で終わったときと、理由を出さずに終わったとき (例外の exit 1 を含む) も、判定できないとする。
  ["exit 7\n", "puts 'x'\nexit 7\n", "raise 'x'\n", "exit 0\n"].each do |body|
    write("scripts/lib/source_state.rb", body)
    code, out, err = setup("--apply")
    assert(code == 2 && out.empty? && err.include?(UNSURE), "an unexpected end must stop: #{body.inspect}: #{code} #{out}#{err}")
  end
when "rollback"
  # docs の「前の版へ戻す」の sh の block を、書いてあるとおりに続けて走らせる。置き換えるのは <OID> だけ。
  doc = File.read(File.join(SOURCE, "docs/install-and-usage.md"), encoding: "UTF-8")
  section = MarkdownUnits.section(doc, "### 前の版へ戻す") or abort("FAIL: the docs must have the section")
  blocks = MarkdownUnits.blocks(section, dedent: true).select { |info, _body| info == "sh" }.map(&:last)
  assert(blocks.size == 3, "the section has three sh blocks: #{blocks.size}")
  placed = ->(name) { %w[.codex .claude].map { |dir| File.join(HOME, dir, "skills", name, "SKILL.md") } }
  rollback = lambda do |oid, count|
    # 前の block が失敗したら、次へ進まない。
    script = blocks.first(count).map { |body| "{\n#{body}\n}" }.join(" && ").sub("<OID>", oid)
    run("sh", "-c", script)
  end

  # 1 版目は、照合の入る前の setup.sh (flag を知らない) に当たる版。
  make_repo
  now = File.read(File.join(REPO, "scripts/setup.sh"), encoding: "UTF-8")
  before_check = now.sub(/^# 配る元の照合。.*?(?=^# 各 sub-script を)/m, "source_rc=0\n").gsub("--allow-unmerged", "--other-flag")
  assert(before_check != now && !before_check.include?("source_state.rb"), "the older setup.sh must have no check")
  write("scripts/setup.sh", before_check)
  write(SKILL, skill("version zero"))
  old = commit("before the check")
  write(SKILL, skill("version one"))
  write("scripts/setup.sh", now)
  one = commit("one")
  write(SKILL, skill("version two"))
  write("shared/skills/personal-new.md", skill("new").sub("personal-demo", "personal-new"))
  write("shared/skills/personal-new.asset.yml", manifest("personal-new"))
  main_at(commit("two"))
  code, out, err = setup("--apply", "--quiet")
  assert(code.zero?, "deploy two: #{out}#{err}")
  target = File.join(HOME, "src/agent/agent-tools-rollback")

  code, out, err = rollback.call(one, 1)
  assert(code.zero? && out.include?("note: source: #{DIFFERS}") && out.include?("update: "), "the dry run of the older version: #{out}#{err}")
  assert(placed.call("personal-demo").all? { |path| File.read(path).include?("version two") }, "the dry run must not write")
  git("worktree", "remove", target)

  # 配る途中で止まったら、doctor へ進まず、出した directory が残る。
  # dry-run は通り、書き込みだけが失敗する形にする。
  closed = [File.join(HOME, ".codex/skills/personal-demo"), File.join(HOME, ".codex/skills")]
  closed.each { |dir| File.chmod(0o555, dir) }
  code, out, err = rollback.call(one, 3)
  closed.each { |dir| File.chmod(0o755, dir) }
  assert(code != 0 && out.include?("==> sync (apply)") && !out.include?(": target: "), "a failed apply must stop the procedure: #{out}#{err}")
  assert(File.directory?(target), "a failed apply must keep the directory")
  git("worktree", "remove", target)

  # 残った新しい asset を隔離した後の確かめは、出した directory の status で行う (いつもの checkout では missing になる)。
  code, out, err = rollback.call(one, 2)
  assert(code.zero?, "the first two blocks: #{out}#{err}")
  state = ->(root) { run(File.join(root, "scripts/status.sh"), *FLAGS, chdir: root)[1].lines.grep(/personal-new/) }
  assert(state.call(target).any? { |line| line.include?("orphan") }, "the older status must name what is left")
  parked = placed.call("personal-new").map { |path| File.dirname(path) }
  parked.each_with_index { |dir, i| FileUtils.mv(dir, File.join(ROOT, "parked-#{i}")) }
  assert(state.call(target).empty? && state.call(REPO).any? { |line| line.include?("missing") }, "only the older status is right after the quarantine")
  parked.each_with_index { |dir, i| FileUtils.mv(File.join(ROOT, "parked-#{i}"), dir) }
  git("worktree", "remove", target)

  code, out, err = rollback.call(one, 3)
  assert(code.zero?, "the whole procedure: #{out}#{err}")
  assert(placed.call("personal-demo").all? { |path| File.read(path).include?("version one") }, "the older version must be placed")
  assert(placed.call("personal-new").all? { |path| File.exist?(path) }, "an asset the older version does not have stays")
  assert(out.scan(/personal-demo managed \(body matches a fresh build\)/).size == 2, "doctor must confirm the body: #{out}")
  assert(out.include?("personal-new orphan"), "doctor must name what is left: #{out}")
  assert(!File.exist?(target) && git("status", "--porcelain").empty?, "the extra directory must be gone")

  # いつもの checkout からは、また新しい版に進める。
  code, out, err = setup("--apply", "--quiet")
  assert(code.zero? && placed.call("personal-demo").all? { |path| File.read(path).include?("version two") }, "forward again: #{out}#{err}")

  # 出す directory がすでにあれば、最初の block は何も配らずに止まる。
  write("keep.txt", "x\n", root: target)
  code, out, = rollback.call(one, 1)
  assert(code != 0 && !out.include?("==> build") && File.exist?(File.join(target, "keep.txt")), "an existing directory must stop the first block: #{out}")
  FileUtils.rm_rf(target)

  # flag を知らない版でも、同じ block で戻せる。
  code, out, err = rollback.call(old, 3)
  assert(code.zero? && !out.include?("source: "), "a version without the flag: #{out}#{err}")
  assert(placed.call("personal-demo").all? { |path| File.read(path).include?("version zero") }, "that version must be placed")
end
