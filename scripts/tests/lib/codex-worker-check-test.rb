# frozen_string_literal: true
require_relative "codex-worker-run-fixture"

# Only the three permitted, read-only gh commands exist in this fixture.
# gh と下の検査の wrapper は、同じ記録に名前と引数を書く。形は偽の git と同じ (要素の数と各要素を NUL で区切る)。
ENV["FAKE_CHECK_LOG"] = File.join(ROOT, "check-trace.bin")
write_exec(File.join(BIN, "gh"), <<~'FAKE')
  #!/usr/bin/env ruby
  require "json"
  File.open(ENV.fetch("FAKE_CHECK_LOG"), "a") { |f| f.write([ARGV.size + 1, "gh", *ARGV].join("\0") + "\0") }
  case ARGV
  when %w[repo view --json nameWithOwner]
    exit 1 if ENV["FAKE_GH_VIEW_FAIL"]
    # 検査の途中 (公開先の確認の間) に packet が変わる形 (#719)
    File.write(ENV.fetch("FAKE_PACKET_PATH"), File.read(ENV["FAKE_GH_VIEW_PACKET"])) if ENV["FAKE_GH_VIEW_PACKET"]
    # 検査の途中に clone が変わる形 (#718)。file を作る、または同じ OID の別の branch に切り替える。
    File.write(ENV["FAKE_GH_VIEW_TOUCH"], "left\n") if ENV["FAKE_GH_VIEW_TOUCH"]
    if (target = ENV["FAKE_GH_VIEW_SWITCH"])
      clone, branch = target.split("\n", 2)
      system(ENV.fetch("FAKE_GIT_REAL"), "-C", clone, "switch", "-qc", branch) || exit(1)
    end
    if ENV["FAKE_GH_REMOVE_ORIGIN"]
      system(ENV.fetch("FAKE_GIT_REAL"), "-C", ENV.fetch("FAKE_GH_MAIN"), "remote", "remove", "origin") || exit(1)
    end
    puts JSON.generate("nameWithOwner" => ENV.fetch("FAKE_GH_SLUG", "owner/project"))
  when %w[api user]
    exit 1 if ENV["FAKE_OWNER_FAIL"]
    print ENV.fetch("FAKE_USER_JSON", '{"login":"owner"}')
  when %w[api repos/owner/project]
    print ENV.fetch("FAKE_OWNER_JSON", '{"owner":{"type":"User","login":"owner"}}')
  else
    abort "unexpected gh command"
  end
FAKE
# Select late git failures without breaking packet reads or the earlier trailer scan.
# fixture の write_fake_git の exec の前に足す sh の分岐。git -C <dir> の後に -c が無いときは $3 が verb。
write_fake_git(<<~'FAKE')
  # 取り込みの直前に clone の branch を進める形 (#718。状態を読んだ後に branch が動く)。
  if [ -n "${FAKE_CHECK_MOVE_CLONE+set}" ] && [ "${3-}" = fetch ]; then
    for arg in "$@"; do
      if [ "$arg" = "$FAKE_CHECK_MOVE_CLONE" ]; then
        "$FAKE_GIT_REAL" -C "$FAKE_CHECK_MOVE_CLONE" commit --allow-empty -qm "moved

  Co-Authored-By: Codex <codex@example.invalid>" || exit 1
        break
      fi
    done
  fi
  fail_here=
  case ${FAKE_CHECK_GIT_STEP-} in
    origin-fetch) [ "${3-}" = fetch ] && [ "${4-}" = origin ] && fail_here=1 ;;
    head)
      for last in "$@"; do :; done
      if [ "${3-}" = rev-parse ] && [ "${4-}" = --verify ]; then
        case $last in refs/heads/*) fail_here=1 ;; esac
      fi ;;
    base) [ "${3-}" = rev-parse ] && [ "${4-}" = --verify ] && [ "${5-}" = --end-of-options ] && fail_here=1 ;;
    messages) for arg in "$@"; do [ "$arg" = --format=%B ] && fail_here=1; done ;;
    patches) for arg in "$@"; do [ "$arg" = -p ] && fail_here=1; done ;;
    paths) [ "${3-}" = diff-tree ] && fail_here=1 ;;
    identity) for arg in "$@"; do [ "$arg" = --no-mailmap ] && fail_here=1; done ;;
    identity-short)
      # identity の取得だけを、exit 0 のまま 1 commit 分に縮める (#1009。材料の欠けを見るか)。
      for arg in "$@"; do
        if [ "$arg" = --no-mailmap ]; then exec "$FAKE_GIT_REAL" "$@" -n 1; fi
      done ;;
    identity-cut)
      # identity の取得の最後の欄 (最後の commit の committer のメール) だけを、exit 0 のまま落とす (#1009)。
      case " $* " in *" --no-mailmap "*)
        "$FAKE_GIT_REAL" "$@" | ruby -e 'f = $stdin.read.split("\0", -1); f.pop; f.pop; print f.join("\0") + "\0"'
        exit $? ;;
      esac ;;
    identity-other)
      # identity の取得だけを、同じ数の別の commit (main の最後の 1 つ) に差し替える (#1009。OID の対応を見るか)。
      case " $* " in *" --no-mailmap "*)
        i=0 n=$#
        for arg in "$@"; do
          i=$((i + 1))
          [ "$i" -eq 1 ] && set --
          if [ "$i" -eq "$n" ]; then set -- "$@" HEAD~1..HEAD; else set -- "$@" "$arg"; fi
        done
        exec "$FAKE_GIT_REAL" "$@" ;;
      esac ;;
  esac
  if [ -n "$fail_here" ]; then
    echo PRIVATE-BODY >&2
    exit 1
  fi
  if [ -n "${FAKE_ORIGIN_FETCH_URL+set}" ] && [ "${3-}" = fetch ] && [ "${4-}" = origin ]; then
    a1=$1 a2=$2 a3=$3
    shift 4
    exec "$FAKE_GIT_REAL" "$a1" "$a2" "$a3" "$FAKE_ORIGIN_FETCH_URL" "$@"
  fi
  if [ -n "${FAKE_PATHS_GIT_NOTE+set}" ] && [ "${3-}" = diff-tree ]; then
    echo "early git diagnostic" >&2
  fi
FAKE
%w[personal-ja-style-check personal-work-marker-check personal-public-safety-gate].each do |name|
  FileUtils.cp(File.join(SOURCE, "shared/scripts", name + ".rb"), File.join(DEPLOY, name + "-real"))
  File.chmod(0755, File.join(DEPLOY, name + "-real"))
  # 記録して <name>-real を exec する。gate の分岐は、WARNING を FAIL だけの分岐より先に見る (両方のときは警告を出して exit 1)。
  # env の真偽は Ruby の ENV["X"] と同じく、空の値も設定ありとみなす (${X+set})。記録に失敗したら止める。
  write_exec(File.join(DEPLOY, name), "#!#{FAKE_SHELL}\n" + <<~'WRAPPER')
    name=${0##*/}
    printf '%s\0' "$(($# + 1))" "$name" "$@" >> "$FAKE_CHECK_LOG" || exit 1
    if [ "$name" = personal-public-safety-gate ] && [ "$#" -eq 1 ]; then
      if [ "$1" = --paths ] && [ -n "${FAKE_GATE_PATHS_FAIL+set}" ]; then
        echo "path gate diagnostic" >&2
        exit 2
      fi
      if [ "$1" = --stdin ] && [ -n "${FAKE_GATE_WARNING+set}" ]; then
        cat > "$FAKE_GATE_STDIN_COPY" || exit 1
        echo "public-safety-gate: warning: PRIVATE-BODY" >&2
        [ -n "${FAKE_GATE_FAIL+set}" ] && exit 1
        exit 0
      fi
      if [ "$1" = --stdin ] && [ -n "${FAKE_GATE_FAIL+set}" ]; then
        echo PRIVATE-BODY >&2
        exit 2
      fi
    fi
    if [ "$name" = personal-ja-style-check ] && [ "${1-}" = --base ]; then
      if [ -n "${FAKE_DOCS_STYLE_FAIL+set}" ]; then
        echo "docs style diagnostic" >&2
        exit 2
      fi
      if [ -n "${FAKE_DOCS_STYLE_BASE+set}" ]; then
        printf '%s\n' '{"tool":"personal-ja-style-check","version":"2","base":"0000000000000000000000000000000000000000","inputs":[]}'
        exit 0
      fi
    fi
    exec "$0-real" "$@"
  WRAPPER
end
# 警告の分岐で gate が受け取った byte 列の写し (#1009。承認の digest をこの byte 列と照合する)。
ENV["FAKE_GATE_STDIN_COPY"] = File.join(ROOT, "gate-stdin-copy.bin")
ANY_DIGEST = "0" * 64
# gate-warning で止めた回の digest を gate-publish.err の末尾の行から読み、gate-publish.stdin と gate の受け取った byte 列の両方と照合する。
def warning_digest
  err = File.read(File.join(RUN, "gate-publish.err"))
  digest = err[/^personal-codex-worker-run: 警告を受け入れるときの digest: ([0-9a-f]{64})$/, 1]
  assert(digest && err.end_with?("digest: #{digest}\n"), "warning digest is the last line of gate-publish.err")
  assert(digest == Digest::SHA256.file(File.join(RUN, "gate-publish.stdin")).hexdigest &&
         digest == Digest::SHA256.file(ENV.fetch("FAKE_GATE_STDIN_COPY")).hexdigest, "digest matches the bytes given to the gate")
  digest
end
# Local patterns make each public material independently detectable, without real secrets.
FileUtils.mkdir_p(File.join(ENV.fetch("HOME"), ".config/agent-tools"))
PATH_PATTERNS = ["検査対象.txt", "quoted\"name.txt", "tab\tname.txt"].freeze
File.open(File.join(ENV.fetch("HOME"), ".config/agent-tools/public-safety-patterns.local"), "w") do |file|
  file.puts "publish-denied-value", "公開禁止の値"
  PATH_PATTERNS.each { |name| file.puts "^#{Regexp.escape(name)}$" }
end
BODY = File.join(ROOT, "body ' $(touch BODY-INJECTED).md")
File.write(BODY, "PRIVATE-BODY\nCloses #7\n")
TRAILER = "Co-Authored-By: Codex <codex@example.invalid>"

reset_packet
reset_herdr
started = launch(0, {}, ["--branch", "feat/7-initial"])
RUN = started.fetch("run_dir")
# check only uses last_run, the preflight snapshot and request.sha256, not launch.json or done.txt.
File.unlink(File.join(RUN, "launch.json"))
REQUEST_RECORD = File.join(RUN, "request.sha256")
assert(File.binread(REQUEST_RECORD) == Digest::SHA256.hexdigest(REQUEST) + "\n", "launch records the request digest")
git(MAIN, "remote", "set-url", "--push", "origin", "https://github.com/owner/project.git")

$branch_number = 0
def branch
  $branch_number += 1
  name = "feat/7-check-#{$branch_number}"
  git(CLONE, "switch", "-qc", name, BASE)
  reset_packet("branch: #{name}\nlast_run: #{RUN.to_json}\n")
  name
end

def commit(message = "implementation\n\n#{TRAILER}", content = "safe\n")
  File.write(File.join(CLONE, "work.txt"), content)
  git(CLONE, "add", "work.txt")
  git(CLONE, "commit", "--allow-empty", "-qm", message)
  git(CLONE, "rev-parse", "HEAD")
end

def commit_path(path, content = "safe\n")
  FileUtils.mkdir_p(File.dirname(File.join(CLONE, path)))
  File.binwrite(File.join(CLONE, path), content)
  git(CLONE, "add", "-f", "--", path)
  git(CLONE, "commit", "-qm", "path check\n\n#{TRAILER}")
end

# collect が照合して転記した HEAD の記録 (#718)。この fixture は collect を通さないので、check の直前の HEAD で書く。
# 記録と食い違う形を見る case は、これを通さずに launch を呼ぶ。
def collected!
  File.write(File.join(RUN, "collected-head"), git(CLONE, "rev-parse", "HEAD") + "\n")
end

def check_events
  nul_trace(ENV.fetch("FAKE_CHECK_LOG"))
end

def git_events
  git_trace
end

def invoke_check(expected = 0, env = {}, title: "検査を追加する (#7)", body: BODY, args: [])
  before = File.binread(PACKET)
  main_head = git(MAIN, "rev-parse", "HEAD")
  # Check must never write into the clone's .git, including refs and FETCH_HEAD.
  snapshot = lambda do
    Dir.glob(File.join(CLONE, ".git/**/*"), File::FNM_DOTMATCH).select { |p| File.file?(p) }.sort.map do |p|
      [p, File.stat(p).mode, Digest::SHA256.file(p).hexdigest]
    end
  end
  collected!
  clone_before = snapshot.call
  File.write(ENV.fetch("FAKE_GIT_LOG"), "")
  File.write(ENV.fetch("FAKE_CHECK_LOG"), "")
  result = launch(expected, env, [], explicit: ["check", "--repo", MAIN, "--issue", "7", "--title", title, "--body-file", body, *args]) do |out, err|
    assert(err.empty?, "check stderr stays empty")
    (%w[PRIVATE-BODY publish-denied-value 公開禁止の値] + PATH_PATTERNS).each do |value|
      assert(!out.include?(value) && !err.include?(value), "private material does not leak")
    end
  end
  assert(File.binread(PACKET) == before, "check never changes packet")
  assert(git(MAIN, "rev-parse", "HEAD") == main_head, "main checkout remains unchanged")
  assert(snapshot.call == clone_before, "clone git is read-only")
  assert(git_events.none? { |a| a.include?("push") || a.include?("checkout") || a.include?("switch") }, "no push or checkout")
  allowed = [%w[gh repo view --json nameWithOwner], %w[gh api user], %w[gh api repos/owner/project]]
  assert(check_events.select { |a| a.first == "gh" }.all? { |a| allowed.include?(a) }, "gh is limited to the permitted reads")
  result
end

def failure(at, code, env = {}, **opts)
  result = invoke_check(1, env, **opts)
  assert(result["status"] == "BLOCKED" && result["blocked_at"] == at && result["reason_code"] == code,
         "classification #{result} at #{caller.first}")
  assert(result["packet"] == { "written" => false }, "blocked check records no update")
  result
end

def no_fetch
  assert(git_events.none? { |a| a.include?("fetch") }, "no fetch after earlier failure")
  assert(check_events.empty?, "no gates or gh after earlier failure")
end

# 各 commit の名前を独立した行として照合する (#1145)。
material_path = File.join(RUN, "gate-publish.stdin")
PATH_PATTERNS.each_with_index do |path, index|
  branch
  commit_path(path)
  failure("public-safety", "publish-gate")
  diagnostic = File.read(File.join(RUN, "gate-publish.err"))
  assert(diagnostic.include?("[local-pattern:#{index + 3}]"), "path matches its local pattern")
  assert(!diagnostic.include?(path) && !diagnostic.include?(Regexp.escape(path)), "path pattern stays private")
end
branch
commit_path("publish-denied-value.txt")
failure("public-safety", "publish-gate")

branch
commit_path(PATH_PATTERNS.first)
git(CLONE, "rm", "--", PATH_PATTERNS.first)
git(CLONE, "commit", "-qm", "remove\n\n#{TRAILER}")
failure("public-safety", "publish-gate")
branch
git(CLONE, "mv", "base.txt", PATH_PATTERNS.first)
git(CLONE, "commit", "-qm", "rename\n\n#{TRAILER}")
failure("public-safety", "publish-gate")

# 非 UTF-8 の名前は作業ツリーに展開せず、途中の commit にだけ入れる。
branch
invalid = "invalid-\xff.txt".b
blob = git(CLONE, "rev-parse", "HEAD:base.txt")
entries = "100644 blob #{blob}\tbase.txt\0".b + "100644 blob #{blob}\t".b + invalid + "\0"
tree = run_cmd(REAL_GIT, "-C", CLONE, "mktree", "-z", stdin_data: entries).strip
added = git(CLONE, "commit-tree", tree, "-p", BASE, "-m", "add\n\n#{TRAILER}")
removed = git(CLONE, "commit-tree", "HEAD^{tree}", "-p", added, "-m", "remove\n\n#{TRAILER}")
git(CLONE, "update-ref", "HEAD", removed, BASE)
assert(invoke_check["status"] == "READY", "non-UTF-8 path is accepted")
assert(File.binread(material_path).lines.include?(invalid + "\n"), "original path bytes reach the gate")
commit_path("publish-denied-value.txt")
failure("public-safety", "publish-gate")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("[local-pattern:1]"), "other lines are scanned")

branch
commit_path("説明.txt")
git(MAIN, "config", "core.quotepath", "true")
assert(invoke_check["status"] == "READY", "safe Japanese path")
plain = File.binread(material_path)
warning = { "FAKE_GATE_WARNING" => "1" }
failure("public-safety", "gate-warning", warning)
digest = warning_digest
git(MAIN, "config", "core.quotepath", "false")
failure("public-safety", "gate-warning", warning)
assert(warning_digest == digest && File.binread(material_path) == plain, "core.quotepath preserves digest and bytes")
git(MAIN, "config", "--unset", "core.quotepath")

# 行頭に置くと色の escape が token の直前に来る。後で消した token は log -p だけに残る (#1072)。
branch
commit("add\n\n#{TRAILER}", "ghp_" + "a" * 36 + "\n")
%w[ui diff].each do |key|
  with_git_color(key) { failure("public-safety", "publish-gate") }
end
commit
%w[ui diff].each do |key|
  with_git_color(key) { failure("public-safety", "publish-gate") }
end

# 同じ branch で色の設定だけを変える。diff と log -p の片方だけに色が付いても検出する。
branch
commit
assert(invoke_check["status"] == "READY", "default color: safe branch")
plain = File.binread(material_path)
assert(!plain.include?("\x1b"), "no ESC in publication material")
%w[ui diff].each do |key|
  with_git_color(key) do
    assert(invoke_check["status"] == "READY", "color.#{key}: safe branch")
    assert(File.binread(material_path) == plain, "color.#{key}: identical publication bytes")
  end
end
calls = git_events
assert(calls.any? { |a| a.first(5) == ["-C", MAIN, "-c", "core.quotepath=false", "diff"] && a.include?("--text") && a.include?("--no-color") },
       "publish diff disables color")
assert(calls.any? { |a| a.first(5) == ["-C", MAIN, "-c", "core.quotepath=false", "log"] && a.include?("-p") && a.include?("--no-color") },
       "publish log -p disables color")
failure("public-safety", "gate-warning", warning)
digest = warning_digest
with_git_color("diff") do
  accepted = invoke_check(0, warning, args: ["--accept-warnings", digest])
  assert(accepted["status"] == "READY" && accepted["accepted_warnings"] == true, "color change keeps warning digest valid")
end

name = branch
head = commit
result = invoke_check
assert(result == { "status" => "READY", "issue" => 7, "branch" => name, "base_oid" => BASE,
  "head_oid" => head, "commits" => 1, "slug" => "owner/project", "style_findings" => 0,
  "docs_style_findings" => 0, "marker" => "ok", "run_dir" => RUN }, "READY fields")
assert(git(MAIN, "rev-parse", "refs/heads/#{name}") == head, "branch imported into main")
assert(git_events.include?(["-C", MAIN, "fetch", "--no-tags", "--", CLONE, "refs/heads/#{name}:refs/heads/#{name}"]), "fetch uses explicit unforced refspec")
assert(check_events.map(&:first) == %w[personal-ja-style-check personal-ja-style-check personal-public-safety-gate personal-public-safety-gate gh gh gh personal-work-marker-check], "gate and destination order")
# docs と skill の本文の検査は、clone で merge-base を基準に、題名と本文の検査の後にかける (#925)。
assert(check_events.select { |e| e.first == "personal-ja-style-check" }.last == ["personal-ja-style-check", "--base", BASE, "--json"], "docs style check gets the merge-base")
assert(check_events.grep(Array).select { |e| e.first == "personal-public-safety-gate" }.map(&:last) == %w[--paths --stdin], "path gate precedes content gate")
# 題名と本文は「題名、空行、本文」で渡すので、1 行目を題名として見る (#947)。
assert(check_events.find { |e| e.first == "personal-ja-style-check" } == %w[personal-ja-style-check --stdin --json --title-line], "style check sees the first line as the title")
assert(File.file?(File.join(RUN, "snapshot-verify.txt")), "snapshot diagnostic retained")
# Review state and several NUL-delimited records, including multiple coauthors.
head = commit("二つ目\n\nCo-Authored-By: Human <human@example.invalid>\n#{TRAILER}")
head = commit("three\n\n#{TRAILER}\nCo-Authored-By: Codex Extra <extra@example.invalid>")
File.write(PACKET, File.read(PACKET).sub("state: open", "state: review"))
result = invoke_check
assert(result["commits"] == 3 && result["head_oid"] == head, "all NUL-delimited commits parsed")
raw = run_cmd(REAL_GIT, "-C", MAIN, "log", "-z", "--format=%H%x00%(trailers:key=Co-Authored-By,valueonly)", "#{BASE}..#{head}")
assert(raw.count("\0") == 6, "fixture contains NUL delimiters")
# The base follows a newly fetched origin/main, even when the local main is stale.
parent = git(CLONE, "rev-parse", "HEAD^")
git(ORIGIN, "fetch", "--no-tags", CLONE, "refs/heads/#{name}:refs/heads/check-base")
git(ORIGIN, "update-ref", "refs/heads/main", parent, BASE)
result = invoke_check
assert(result["base_oid"] == parent && result["commits"] == 1, "base uses refreshed origin/main")
git(ORIGIN, "update-ref", "refs/heads/main", BASE, parent)

failure("preflight", "gh-repo", { "GH_REPO" => "owner/other" })
no_fetch
saved_packet = File.read(PACKET)
["state: blocked", "state: closed"].each do |state|
  File.write(PACKET, saved_packet.sub("state: review", state))
  result = invoke_check(1)
  assert(result["blocked_at"] == "launch-record", "invalid state blocks at launch-record")
  no_fetch
end
File.write(PACKET, saved_packet.sub(/^last_run:.*\n/, ""))
failure("launch-record", "check-record")
no_fetch
File.write(PACKET, saved_packet.sub("last_run:", "run:").sub("state: review", "state: open").sub("---\n## 依頼", "tab: \"#7\"\n---\n## 依頼"))
failure("launch-record", "check-record")
no_fetch
# 起動のときの依頼と今の依頼が同じと確かめられなければ、公開に進めない (#719)。
[saved_packet.sub(REQUEST, REQUEST + "足した依頼\n"), saved_packet.sub(REQUEST, REQUEST + "\n"), saved_packet.sub(REQUEST, "書き直した依頼\n")].each do |text|
  File.write(PACKET, text)
  failure("launch-record", "request-changed")
  no_fetch
end
[saved_packet.sub(REQUEST, " \n"), saved_packet.sub(REQUEST, REQUEST + "## 知らない節\n"), saved_packet.sub(REQUEST, REQUEST + "## 依頼\nもう 1 つ\n")].each do |text|
  File.write(PACKET, text)
  failure("launch-record", "check-record")
  no_fetch
end
File.write(PACKET, saved_packet)
digest = Digest::SHA256.hexdigest(REQUEST)
[nil, "", "\n", digest, digest + "\n\n", digest + " \n", digest.upcase + "\n", digest[0, 63] + "\n", "x\n" + digest + "\n"].each do |text|
  text ? File.write(REQUEST_RECORD, text) : File.unlink(REQUEST_RECORD)
  failure("launch-record", "request-unrecorded")
  no_fetch
end
File.write(REQUEST_RECORD, digest + "\n")
# 検査の途中に依頼が変わる、または回収した run が変わると、READY を返さない (#719)。返す直前に packet を読み直す。
# 別の run は依頼の記録が同じなので、run の比較だけが止める。
other_run = RUN + "-other"
FileUtils.mkdir_p(other_run)
FileUtils.cp(REQUEST_RECORD, other_run)
[[saved_packet.sub(REQUEST, REQUEST + "足した依頼\n"), "request-changed"],
 [saved_packet.sub(/^last_run:.*\n/, "last_run: #{JSON.generate(other_run)}\n"), "check-record"]].each do |text, code|
  swap = File.join(ROOT, "packet-swap")
  File.write(swap, text)
  result = launch(1, { "FAKE_GH_VIEW_PACKET" => swap, "FAKE_PACKET_PATH" => PACKET }, [],
                  explicit: ["check", "--repo", MAIN, "--issue", "7", "--title", "検査を追加する (#7)", "--body-file", BODY])
  assert(result.values_at("status", "phase", "blocked_at", "reason_code") == ["BLOCKED", "packet-again", "launch-record", code],
         "a packet changed during check blocks before READY: #{result}")
  assert(File.read(PACKET) == text, "check keeps the packet written during it")
  File.write(PACKET, saved_packet)
end
FileUtils.rm_rf(other_run)
assert(invoke_check["status"] == "READY", "the unchanged packet still reaches READY")

# clone の状態 (#718)。HEAD が branch を指さない、または未 commit の変更が残ると、fetch の前に止まる。
# 両方なら clone-head を先に返す。gitignore された file と空の directory は数えない。変更は消さない。
clean_up = lambda do |name|
  current, = Open3.capture2(REAL_GIT, "-C", CLONE, "symbolic-ref", "-q", "--short", "HEAD")
  git(CLONE, "switch", "-q", name) unless current.strip == name
  git(CLONE, "add", "-A")
  git(CLONE, "commit", "--allow-empty", "-qm", "cleanup\n\n#{TRAILER}")
end
[["K2 branch から外れた HEAD", "clone-head", lambda { git(CLONE, "switch", "-q", "--detach"); commit }],
 ["K2 別の branch", "clone-head", lambda { git(CLONE, "switch", "-qc", "other-#{$branch_number}"); commit }],
 ["K3 untracked", "clone-dirty", lambda { File.write(File.join(CLONE, "left.txt"), "left\n") }],
 ["K3 staged", "clone-dirty", lambda { File.write(File.join(CLONE, "work.txt"), "staged\n"); git(CLONE, "add", "work.txt") }],
 ["K3 unstaged", "clone-dirty", lambda { File.write(File.join(CLONE, "work.txt"), "unstaged\n") }],
 ["K3 unstaged の削除", "clone-dirty", lambda { File.unlink(File.join(CLONE, "work.txt")) }],
 ["K4 両方", "clone-head", lambda { git(CLONE, "switch", "-q", "--detach"); File.write(File.join(CLONE, "left.txt"), "left\n") }]].each do |label, code, setup|
  name = branch
  commit
  setup.call
  before = Dir.glob(File.join(CLONE, "**/*"), File::FNM_DOTMATCH).reject { |p| p.include?("/.git/") }.sort
  failure("fetch", code)
  no_fetch
  after = Dir.glob(File.join(CLONE, "**/*"), File::FNM_DOTMATCH).reject { |p| p.include?("/.git/") }.sort
  assert(after == before, "#{label}: check keeps the clone's files")
  clean_up.call(name)
end
# clone の状態は index を書かずに読む。stat の古い file があると、ふつうの status は index を書き直す (#718)。
name = branch
commit
past = Time.now - 600
File.utime(past, past, File.join(CLONE, "work.txt"))
assert(invoke_check["status"] == "READY", "a stale index stat does not block, and check does not rewrite the index")
# gitignore された file と空の directory だけなら通る (C16、C21)。
name = branch
File.write(File.join(CLONE, ".gitignore"), "*.out\n")
git(CLONE, "add", ".gitignore")
commit
File.write(File.join(CLONE, "test.out"), "generated\n")
Dir.mkdir(File.join(CLONE, "empty-dir"))
assert(invoke_check["status"] == "READY", "ignored files and empty directories do not block")
FileUtils.rm_rf(File.join(CLONE, "empty-dir"))
File.unlink(File.join(CLONE, "test.out"))
# 依頼の照合が先 (K5)。依頼が変わっていれば、clone が汚れていても request-changed。
File.write(File.join(CLONE, "left.txt"), "left\n")
File.write(PACKET, File.read(PACKET).sub(REQUEST, REQUEST + "足した依頼\n"))
failure("launch-record", "request-changed")
no_fetch
File.unlink(File.join(CLONE, "left.txt"))
# 状態を読んだ後に clone の branch が動くと、取り込んだ先端が worker のいた commit と違う (#718)。
check_argv = ["check", "--repo", MAIN, "--issue", "7", "--title", "検査を追加する (#7)", "--body-file", BODY]
name = branch
head = commit
collected!
result = launch(1, { "FAKE_CHECK_MOVE_CLONE" => CLONE }, [], explicit: check_argv)
assert(result.values_at("status", "phase", "blocked_at", "reason_code") == ["BLOCKED", "fetched-head", "fetch", "clone-head"],
       "a branch moved after the clone state blocks: #{result}")
assert(git(CLONE, "rev-parse", "HEAD") != head, "fixture: the clone branch moved")
# collect の記録が無い run (古い版で回収した) は、比べる相手が無いので止まる (#718)。
name = branch
commit
File.unlink(File.join(RUN, "collected-head"))
result = launch(1, {}, [], explicit: check_argv)
assert(result.values_at("blocked_at", "reason_code") == %w[launch-record check-record], "a run without the collect record blocks: #{result}")
# collect の後に人が branch を前の commit に戻すと、公開する先端は worker の最後の commit と違う (#718 の review)。
name = branch
first = commit
commit
collected!
git(CLONE, "switch", "-q", "-C", name, first)
result = launch(1, {}, [], explicit: check_argv)
assert(result.values_at("phase", "blocked_at", "reason_code") == %w[clone-state fetch clone-head], "a branch reset after collect blocks: #{result}")
# 検査の途中に clone が変わる (file が増える、同じ OID の別の branch に切り替える) と、返す直前の照合で止まる。
name = branch
commit
collected!
touched = File.join(CLONE, "late.txt")
result = launch(1, { "FAKE_GH_VIEW_TOUCH" => touched }, [], explicit: check_argv)
assert(result.values_at("phase", "blocked_at", "reason_code") == %w[clone-again fetch clone-dirty], "a file left during check blocks: #{result}")
assert(File.read(touched) == "left\n", "check keeps the late file")
File.unlink(touched)
name = branch
commit
collected!
result = launch(1, { "FAKE_GH_VIEW_SWITCH" => "#{CLONE}\nsame-oid-#{$branch_number}" }, [], explicit: check_argv)
assert(result.values_at("phase", "blocked_at", "reason_code") == %w[clone-again fetch clone-head], "a branch switch during check blocks: #{result}")
git(CLONE, "switch", "-q", name)

["", "\xff".b, " \n"].each do |text|
  invalid = File.join(ROOT, "invalid-body")
  File.binwrite(invalid, text)
  invoke_check(2, {}, body: invalid)
  no_fetch
end
[ROOT, File.join(ROOT, "missing"), File.join(MAIN, "base.txt"), File.join(CLONE, "work.txt")].each do |path|
  invoke_check(2, {}, body: path)
  no_fetch
end
File.symlink(BODY, File.join(ROOT, "body-link"))
invoke_check(2, {}, body: File.join(ROOT, "body-link"))
no_fetch
invoke_check(2, {}, title: "")
no_fetch

# Config mismatch must stop before git is run against the clone or used to fetch.
config = File.join(CLONE, ".git/config")
saved_config = File.join(ROOT, "saved-config")
FileUtils.cp(config, saved_config)
File.open(config, "a") { |f| f.puts "# changed" }
failure("fetch", "snapshot-mismatch")
no_fetch
assert(git_events.none? { |a| a.include?(CLONE) }, "unverified clone never passed to git")
assert(!File.read(File.join(RUN, "snapshot-verify.txt")).empty?, "snapshot failure stderr retained")
FileUtils.cp(saved_config, config)

# Non-fast-forward main branch is preserved. No origin fetch or later inspection.
name = branch
commit
other = git(MAIN, "rev-parse", "HEAD")
git(MAIN, "update-ref", "refs/heads/#{name}", other)
failure("fetch", "fetch")
assert(git(MAIN, "rev-parse", "refs/heads/#{name}") == other, "non-fast-forward branch preserved")
assert(git_events.count { |a| a.include?("fetch") } == 1 && check_events.empty?, "fetch failure stops subsequent stages")

["missing", "#{TRAILER}\nCo-Authored-By: Claude Extra <claude@example.invalid>",
 "#{TRAILER}\nCo-Authored-By: OpenCode (anthropic/model) <oc@example.invalid>"].each do |trailers|
  branch
  commit("invalid\n\n#{trailers}")
  failure("trailer", "trailer")
  assert(check_events.empty?, "trailer stops all publication checks")
end
branch
failure("trailer", "trailer")
branch
commit("first without trailer")
commit
failure("trailer", "trailer")
branch
commit
commit("last without trailer")
failure("trailer", "trailer")

name = branch
commit
side = name + "-side"
git(CLONE, "switch", "-qc", side, BASE)
File.write(File.join(CLONE, "side.txt"), "side\n")
git(CLONE, "add", "side.txt")
git(CLONE, "commit", "-qm", "side\n\n#{TRAILER}")
git(CLONE, "switch", "-q", name)
git(CLONE, "merge", "--no-ff", "-qm", "merge\n\n#{TRAILER}", side)
failure("public-safety", "merge-commit")
assert(check_events.empty?, "merge stops style and gate")
assert(File.read(File.join(RUN, "gate-publish.err")).include?(git(CLONE, "rev-parse", "HEAD")), "merge oid diagnostic retained")

branch
commit_path("notes.local.md")
failure("public-safety", "publish-gate")
assert(check_events.map(&:last).include?("--paths") && check_events.none? { |e| e.last == "--stdin" || e.first == "gh" },
       "local-only path stops before content gate and destination")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("local-only-file"), "path finding saved")
failure("public-safety", "publish-gate", {}, args: ["--accept-warnings", ANY_DIGEST])
branch
commit_path("x.local")
git(CLONE, "rm", "--", "x.local")
git(CLONE, "commit", "-qm", "remove\n\n#{TRAILER}")
assert(git(CLONE, "diff", BASE, "HEAD").empty?, "deleted path is absent from cumulative diff")
failure("public-safety", "publish-gate")
branch
commit
FileUtils.mkdir_p(File.join(CLONE, ".agent-packets"))
git(CLONE, "mv", "work.txt", ".agent-packets/1.md")
git(CLONE, "commit", "-qm", "rename\n\n#{TRAILER}")
failure("public-safety", "publish-gate")
branch
commit_path("a b\nc.local")
failure("public-safety", "publish-gate")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("blocked: a b\nc.local:0"),
       "space and newline remain one path")
branch
commit
failure("public-safety", "publish-gate", { "FAKE_GATE_PATHS_FAIL" => "1", "FAKE_PATHS_GIT_NOTE" => "1" })
diagnostic = File.read(File.join(RUN, "gate-publish.err"))
assert(diagnostic.include?("early git diagnostic") && diagnostic.include?("path gate diagnostic"),
       "path gate stderr appends after earlier publish diagnostics")

# base に既にある local-only file の削除と変更は staged mode と同じ範囲で扱う。
branch
commit_path("seed.local", "base\n")
local_base = git(CLONE, "rev-parse", "HEAD")
git(ORIGIN, "fetch", "--no-tags", CLONE, local_base)
git(ORIGIN, "update-ref", "refs/heads/main", local_base, BASE)
name = "feat/7-delete-base-local"
git(CLONE, "switch", "-qc", name, local_base)
reset_packet("branch: #{name}\nlast_run: #{RUN.to_json}\n")
git(CLONE, "rm", "--", "seed.local")
git(CLONE, "commit", "-qm", "delete local file\n\n#{TRAILER}")
assert(invoke_check["status"] == "READY", "deleting base local-only path is allowed")
name = "feat/7-modify-base-local"
git(CLONE, "switch", "-qc", name, local_base)
reset_packet("branch: #{name}\nlast_run: #{RUN.to_json}\n")
File.write(File.join(CLONE, "seed.local"), "changed\n")
git(CLONE, "add", "-f", "seed.local")
git(CLONE, "commit", "-qm", "modify local file\n\n#{TRAILER}")
assert(invoke_check["status"] == "READY", "modifying base local-only path is allowed")
git(ORIGIN, "update-ref", "refs/heads/main", BASE, local_base)

name = branch
head = commit
failure("public-safety", "publish-gate", { "FAKE_GATE_FAIL" => "1" })
assert(File.read(File.join(RUN, "gate-publish.err")).include?("PRIVATE-BODY"), "gate stderr saved only in run")
failure("public-safety", "gate-warning", { "FAKE_GATE_WARNING" => "1" })
assert(check_events.none? { |a| a.first == "gh" }, "gate warning prevents gh")
assert(git(MAIN, "rev-parse", "refs/heads/#{name}") == head, "warning stop already imported branch")
digest = warning_digest
assert(!File.read(File.join(RUN, "gate-publish.err")).include?("違います"), "no mismatch note without a digest")
result = invoke_check(0, { "FAKE_GATE_WARNING" => "1" }, args: ["--accept-warnings", digest])
assert(result["status"] == "READY" && result["accepted_warnings"] == true && result["head_oid"] == head,
       "accepted warning retries the same imported head")
assert(check_events.map(&:first) == %w[personal-ja-style-check personal-ja-style-check personal-public-safety-gate personal-public-safety-gate gh gh gh personal-work-marker-check],
       "accepted warning still checks destination and marker")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("public-safety-gate: warning:"), "accepted warning retained")
assert(!File.read(File.join(RUN, "gate-publish.err")).include?("digest:"), "accepted warning adds no digest line")
# #1009: 確かめた回と違う digest、確かめた後に本文が変わった、のどちらも gate-warning で止め、新しい digest を出す。
failure("public-safety", "gate-warning", { "FAKE_GATE_WARNING" => "1" }, args: ["--accept-warnings", ANY_DIGEST])
assert(File.read(File.join(RUN, "gate-publish.err")).include?("--accept-warnings の digest が今の公開材料と違います"), "mismatch is noted")
assert(warning_digest == digest, "same material gives the same digest")
assert(check_events.none? { |a| a.first == "gh" }, "digest mismatch prevents gh")
File.write(BODY, "PRIVATE-BODY changed\nCloses #7\n")
failure("public-safety", "gate-warning", { "FAKE_GATE_WARNING" => "1" }, args: ["--accept-warnings", digest])
changed = warning_digest
assert(changed != digest, "a changed body changes the digest")
File.write(BODY, "PRIVATE-BODY\nCloses #7\n")
failure("public-safety", "gate-warning", { "FAKE_GATE_WARNING" => "1" })
# #1046: Ruby の警告を止める設定 (-W0) を gate が継いでも、本物の gate の警告で止まる。値は明らかに偽のものを組み立てる。
plain_body = File.binread(BODY)
File.write(BODY, ["token", "=", %("CHECK_ONLY_FAKE_VALUE")].join(" ") + "\n" + plain_body)
failure("public-safety", "gate-warning", { "RUBYOPT" => "--disable-gems -W0" })
assert(File.read(File.join(RUN, "gate-publish.err")).include?("public-safety-gate: warning: "), "real gate warning is saved under -W0")
File.binwrite(BODY, plain_body)
# 警告が無ければ digest を照合しない (受け入れる警告が無い)。
result = invoke_check(0, {}, args: ["--accept-warnings", ANY_DIGEST])
assert(result["status"] == "READY" && !result.key?("accepted_warnings"), "no warning was accepted when gate is clean")
failure("public-safety", "publish-gate", { "FAKE_GATE_FAIL" => "1" }, args: ["--accept-warnings", digest])
failure("public-safety", "publish-gate", { "FAKE_GATE_WARNING" => "1", "FAKE_GATE_FAIL" => "1" })
assert(File.read(File.join(RUN, "gate-publish.err")).include?("public-safety-gate: warning:"), "failed gate warning retained")
assert(!File.read(File.join(RUN, "gate-publish.err")).include?("digest:"), "a rejected gate adds no digest line")
failure("public-safety", "publish-gate", { "FAKE_GATE_WARNING" => "1", "FAKE_GATE_FAIL" => "1" }, args: ["--accept-warnings", digest])
failure("public-safety", "destination", { "FAKE_GATE_WARNING" => "1", "FAKE_GH_VIEW_FAIL" => "1" }, args: ["--accept-warnings", digest])
failure("public-safety", "gate-warning", { "FAKE_GATE_WARNING" => "1" }, title: "wrong issue (#8)")
failure("public-safety", "marker", { "FAKE_GATE_WARNING" => "1" }, title: "wrong issue (#8)", args: ["--accept-warnings", warning_digest])
# #1009: 本文の file を packet の last_run の中に置かせない。check が書く gate-publish.stdin を本文にすると、検査した本文と
# PR を作るときに読む本文が変わる。check を起動したときの XDG_STATE_HOME によらず last_run そのもので照合し、hardlink の
# 別名も拒む。拒んだときは file を書き換えない。
stdin_body = File.join(RUN, "gate-publish.stdin")
File.write(stdin_body, "PRIVATE-BODY\nCloses #7\n")
result = invoke_check(2, { "FAKE_GATE_WARNING" => "1" }, body: stdin_body)
assert(result["reason_code"] == "input" && result["blocked_at"] == "authorization", "a body inside last_run is rejected")
assert(File.read(stdin_body) == "PRIVATE-BODY\nCloses #7\n", "a rejected body file is not overwritten")
other_state = File.join(ROOT, "other-state")
FileUtils.mkdir_p(other_state)
result = invoke_check(2, { "FAKE_GATE_WARNING" => "1", "XDG_STATE_HOME" => other_state }, body: stdin_body)
assert(result["reason_code"] == "input", "a body inside last_run is rejected whatever XDG_STATE_HOME is")
assert(File.read(stdin_body) == "PRIVATE-BODY\nCloses #7\n", "the body stays with another XDG_STATE_HOME")
linked_body = File.join(ROOT, "linked-body.md")
File.unlink(linked_body) if File.exist?(linked_body)
File.link(stdin_body, linked_body)
result = invoke_check(2, { "FAKE_GATE_WARNING" => "1" }, body: linked_body)
assert(result["reason_code"] == "input", "a hardlink to a check output is rejected")
assert(File.read(linked_body) == "PRIVATE-BODY\nCloses #7\n", "a hardlinked body is not overwritten")
File.unlink(linked_body)
File.unlink(stdin_body)
# 最初に書く snapshot-verify.txt の hardlink も拒み、拒んだ後も元の内容が残る (#1012)。body-place の段が snapshot の段の
# 後ろに移ると、照合が file を書き換えた後に拒むので、内容が変わる (止まる区分は同じ input)。
verify_out = File.join(RUN, "snapshot-verify.txt")
verify_before = File.binread(verify_out)
File.write(verify_out, "PRIVATE-BODY\nCloses #7\n")
File.unlink(linked_body) if File.exist?(linked_body)
File.link(verify_out, linked_body)
result = invoke_check(2, {}, body: linked_body)
assert(result["reason_code"] == "input" && result["blocked_at"] == "authorization", "a hardlink to snapshot-verify.txt is rejected")
assert(File.read(linked_body) == "PRIVATE-BODY\nCloses #7\n", "a body hardlinked to snapshot-verify.txt is not overwritten")
File.unlink(linked_body)
File.binwrite(verify_out, verify_before)
# check が書かない file でも、last_run の中には置かせない (本文の置き場の規則)。
run_body = File.join(RUN, "pr-body.md")
File.write(run_body, "PRIVATE-BODY\nCloses #7\n")
assert(invoke_check(2, {}, body: run_body)["reason_code"] == "input", "any body inside last_run is rejected")
File.unlink(run_body)
# 値の無い形、形の違う値、2 回の指定は入力の誤り。
[["--accept-warnings"], ["--accept-warnings", "--title"], ["--accept-warnings", digest.upcase], ["--accept-warnings", digest[0, 63]],
 ["--accept-warnings", digest + "0"], ["--accept-warnings", ""],
 ["--accept-warnings", digest, "--accept-warnings", digest]].each do |extra|
  result = invoke_check(2, {}, args: extra)
  assert(result["reason_code"] == "input", "accept-warnings input rejected: #{extra.size} args")
end
result = invoke_check(0, {}, title: "実装する—検査する (#7)")
assert(result["style_findings"] > 0, "style findings counted without blocking")
# 文体の検査の参考 (note) は findings に入らないので、style_findings に数えない (#925)。
result = invoke_check(0, {}, title: "写しを作る (#7)")
assert(result["style_findings"] == 0, "style notes are not counted as findings")

# Each public material is checked, even when the cumulative diff is empty.
branch
commit("implementation\n\n#{TRAILER}", "publish-denied-value\n")
failure("public-safety", "publish-gate")
File.unlink(File.join(CLONE, "work.txt"))
git(CLONE, "add", "work.txt")
git(CLONE, "commit", "-qm", "remove\n\n#{TRAILER}")
assert(git(CLONE, "diff", BASE, "HEAD").empty?, "cumulative diff contains no denied value")
failure("public-safety", "publish-gate")
branch
commit("binary\n\n#{TRAILER}", "binary\0publish-denied-value\n")
failure("public-safety", "publish-gate")
branch
commit("publish-denied-value\n\n#{TRAILER}")
failure("public-safety", "publish-gate")
branch
commit
failure("public-safety", "publish-gate", {}, title: "publish-denied-value (#7)")
File.write(BODY, "PRIVATE-BODY publish-denied-value\nCloses #7\n")
failure("public-safety", "publish-gate")
File.write(BODY, "PRIVATE-BODY\nCloses #7\n")
name = "feat/7-publish-denied-value"
git(CLONE, "switch", "-qc", name, BASE)
reset_packet("branch: #{name}\nlast_run: #{RUN.to_json}\n")
commit
failure("public-safety", "publish-gate")

# #1009: 公開する材料では、例外の印 (public-safety: allow) のある行も検査する。印を含むだけの行は止めない。
PRAGMA = ["public-safety", "allow"].join(": ")
branch
commit("pragma message publish-denied-value # #{PRAGMA}\n\n#{TRAILER}")
failure("public-safety", "publish-gate")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("[local-pattern:1]"), "pragma message line is scanned")
branch
commit("implementation\n\n#{TRAILER}", "publish-denied-value # #{PRAGMA}\n")
failure("public-safety", "publish-gate")
branch
commit("implementation\n\n#{TRAILER}", "the #{PRAGMA} pragma is only mentioned here\n")
result = invoke_check(0)
assert(result["status"] == "READY", "a pragma-only line passes the publish gate")
File.write(BODY, "PRIVATE-BODY # #{PRAGMA} publish-denied-value\nCloses #7\n")
failure("public-safety", "publish-gate")
File.write(BODY, "PRIVATE-BODY\nCloses #7\n")

# #1009: 各 commit の author と committer の名前とメールも公開する材料。どの欄も 1 つずつ検査する。途中の commit も見る。
IDENTITY_ENV = { "GIT_AUTHOR_NAME" => "Safe Author", "GIT_AUTHOR_EMAIL" => "author@example.invalid",
                 "GIT_COMMITTER_NAME" => "Safe Committer", "GIT_COMMITTER_EMAIL" => "committer@example.invalid" }.freeze
def identity_commit(overrides, content = "identity\n")
  File.write(File.join(CLONE, "work.txt"), content)
  git(CLONE, "add", "work.txt")
  run_cmd(IDENTITY_ENV.merge(overrides), REAL_GIT, "-C", CLONE, "commit", "--allow-empty", "-qm", "identity\n\n#{TRAILER}")
end
{ "GIT_AUTHOR_NAME" => "Name publish-denied-value", "GIT_AUTHOR_EMAIL" => "publish-denied-value@example.invalid",
  "GIT_COMMITTER_NAME" => "Name publish-denied-value", "GIT_COMMITTER_EMAIL" => "publish-denied-value@example.invalid" }.each do |key, value|
  branch
  identity_commit(key => value)
  identity_commit({}, "later\n")
  result = failure("public-safety", "publish-gate")
  assert(File.read(File.join(RUN, "gate-publish.err")).include?("[local-pattern:1]"), "#{key} is scanned")
  assert(!JSON.generate(result).include?("publish-denied-value"), "#{key} value is not returned")
end
# mailmap は通さない。mailmap の後の値だけが denied なら止めない。元の値だけが denied なら止める。mailmap は main の設定で渡す
# (.mailmap を commit すると、その差分が先に止まるため)。
IDENTITY_MAILMAP = File.join(ROOT, "identity.mailmap")
File.write(IDENTITY_MAILMAP, "Name publish-denied-value <publish-denied-value@example.invalid> Safe Author <author@example.invalid>\n")
git(MAIN, "config", "mailmap.file", IDENTITY_MAILMAP)
git(MAIN, "config", "log.mailmap", "true")
branch
identity_commit({})
result = invoke_check(0)
assert(result["status"] == "READY", "mailmap-only value does not stop")
File.write(IDENTITY_MAILMAP, "Safe Author <author@example.invalid> Name <publish-denied-value@example.invalid>\n")
branch
identity_commit("GIT_AUTHOR_EMAIL" => "publish-denied-value@example.invalid", "GIT_AUTHOR_NAME" => "Name")
failure("public-safety", "publish-gate")
git(MAIN, "config", "--unset", "mailmap.file")
git(MAIN, "config", "--unset", "log.mailmap")
# i18n.logOutputEncoding があっても、identity と message は UTF-8 で読んで検査する (日本語の local pattern に当たる)。
git(MAIN, "config", "i18n.logOutputEncoding", "Shift_JIS")
branch
identity_commit("GIT_AUTHOR_NAME" => "公開禁止の値")
failure("public-safety", "publish-gate")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("[local-pattern:2]"), "Japanese identity is scanned as UTF-8")
branch
commit("公開禁止の値を書いた message\n\n#{TRAILER}")
failure("public-safety", "publish-gate")
assert(File.read(File.join(RUN, "gate-publish.err")).include?("[local-pattern:2]"), "Japanese message is scanned as UTF-8")
git(MAIN, "config", "--unset", "i18n.logOutputEncoding")
# 取得した記録が公開範囲の commit より少ない (exit 0) なら、材料が欠けるので止める。
branch
identity_commit({})
identity_commit({}, "second\n")
failure("public-safety", "publish-material", { "FAKE_CHECK_GIT_STEP" => "identity-short" })
assert(check_events.none? { |a| a.first == "personal-public-safety-gate" || a.first == "gh" }, "short identity material prevents gate")
# 最後の記録だけが途中で切れても止める (欄の数の照合)。
branch
identity_commit({})
identity_commit({}, "second\n")
failure("public-safety", "publish-material", { "FAKE_CHECK_GIT_STEP" => "identity-cut" })
assert(check_events.none? { |a| a.first == "personal-public-safety-gate" || a.first == "gh" }, "cut identity material prevents gate")
# 数が同じでも、別の commit の記録なら止める。
assert(git(MAIN, "rev-list", "--count", "HEAD").to_i >= 2, "main has a parent for the substitute range")
branch
identity_commit({})
failure("public-safety", "publish-material", { "FAKE_CHECK_GIT_STEP" => "identity-other" })
assert(check_events.none? { |a| a.first == "personal-public-safety-gate" || a.first == "gh" }, "other identity material prevents gate")

branch
commit
failure("public-safety", "destination", { "FAKE_GH_VIEW_FAIL" => "1" })
failure("public-safety", "destination", { "FAKE_GH_SLUG" => "bad slug" })
["https://github.com/other/project.git", "https://github.com/owner/project.git/", "https://example.invalid/owner/project"].each do |url|
  git(MAIN, "remote", "set-url", "--push", "origin", url)
  failure("public-safety", "destination")
  assert(check_events.none? { |a| a.first(2) == %w[gh api] }, "unverified destination prevents API reads")
end
["https://github.com/owner/project", "git@github.com:owner/project", "ssh://git@github.com/owner/project"].each do |url|
  [url, url + ".git"].each do |accepted|
    git(MAIN, "remote", "set-url", "--push", "origin", accepted)
    assert(invoke_check["status"] == "READY", "all six push URL forms accepted")
  end
end
good_https = "https://github.com/owner/project.git"
good_ssh = "git@github.com:owner/project"
other = "https://github.com/other/project.git"
# D01
git(MAIN, "remote", "set-url", "--push", "origin", good_https)
assert(invoke_check["status"] == "READY", "D01: one valid push URL is ready")
# D02
git(MAIN, "config", "--replace-all", "remote.origin.pushurl", good_https)
git(MAIN, "config", "--add", "remote.origin.pushurl", good_ssh)
assert(invoke_check["status"] == "READY", "D02: both valid push URLs are ready")
# D03
git(MAIN, "config", "--replace-all", "remote.origin.pushurl", good_https)
git(MAIN, "config", "--add", "remote.origin.pushurl", other)
failure("public-safety", "destination")
# D04
git(MAIN, "config", "--replace-all", "remote.origin.pushurl", other)
git(MAIN, "config", "--add", "remote.origin.pushurl", good_https)
failure("public-safety", "destination")

# Fetch uses the fixture's local origin while destination reads the configured URLs.
original_origin = git(MAIN, "config", "--get", "remote.origin.url")
fetch_env = { "FAKE_ORIGIN_FETCH_URL" => original_origin }
# D05
git(MAIN, "config", "--unset-all", "remote.origin.pushurl")
git(MAIN, "config", "--replace-all", "remote.origin.url", good_https)
git(MAIN, "config", "--add", "remote.origin.url", other)
failure("public-safety", "destination", fetch_env)
git(MAIN, "config", "--replace-all", "remote.origin.url", original_origin)
git(MAIN, "remote", "set-url", "--push", "origin", good_https)

# D06
git(MAIN, "config", "--unset-all", "remote.origin.pushurl")
git(MAIN, "config", "--replace-all", "remote.origin.url", good_https)
git(MAIN, "config", "url.https://example.invalid/.pushInsteadOf", "https://github.com/")
failure("public-safety", "destination", fetch_env)
git(MAIN, "config", "--unset-all", "url.https://example.invalid/.pushInsteadOf")
git(MAIN, "config", "--replace-all", "remote.origin.url", original_origin)
# D08
git(MAIN, "remote", "set-url", "--push", "origin", "https://github.com/Owner/project.git")
failure("public-safety", "destination")
git(MAIN, "remote", "set-url", "--push", "origin", good_https)
failure("public-safety", "marker", {}, title: "wrong issue (#8)")
[{ "FAKE_OWNER_JSON" => '{"owner":{"type":"Organization","login":"owner"}}' },
 { "FAKE_OWNER_JSON" => '{"owner":{"type":"User","login":"other"}}' },
 { "FAKE_OWNER_FAIL" => "1" }, { "FAKE_OWNER_JSON" => 'bad json' },
 { "FAKE_USER_JSON" => '{"login":""}' }].each do |env|
  result = invoke_check(0, env, title: "wrong issue (#8)")
  assert(result["marker"] == "skipped", "unknown or non-personal repo skips marker")
  assert(check_events.none? { |a| a.first == "personal-work-marker-check" }, "marker not executed")
end

# Material-producing git failures cannot turn into a successful partial scan.
%w[fetch merge-base rev-parse log diff rev-list].each do |verb|
  result = invoke_check(verb == "rev-parse" ? 2 : 1, { "FAKE_GIT_FAIL" => verb, "FAKE_GIT_FAIL_ROOT" => MAIN })
  next if verb == "rev-parse"
  at = { "fetch" => "fetch", "merge-base" => "trailer", "log" => "trailer", "diff" => "public-safety", "rev-list" => "public-safety" }.fetch(verb)
  assert(result["blocked_at"] == at, "git failure classified")
  assert(check_events.none? { |a| a.first == "personal-public-safety-gate" || a.first == "gh" }, "git failure prevents publication gate and destination")
end
%w[origin-fetch head base messages patches paths identity].each do |step|
  at = %w[messages patches paths identity].include?(step) ? "public-safety" : "trailer"
  code = at == "trailer" ? "trailer" : "publish-material"
  failure(at, code, { "FAKE_CHECK_GIT_STEP" => step })
  assert(check_events.none? { |a| a.first == "personal-public-safety-gate" || a.first == "gh" }, "late git failure prevents gate and destination")
end
assert(!File.exist?(File.join(MAIN, "INJECTED")) && !File.exist?(File.join(MAIN, "BACKTICK")) &&
  !File.exist?(File.join(MAIN, "BODY-INJECTED")), "path values never execute")
# T30 (#925): docs と skill の本文 (Markdown) の変更で増えた finding は docs_style_findings に数え、止めない。
# 参考は数えない。検査が exit 0 以外か、出力の base が merge-base と違えば style で止める。
commit_path("docs/added.md", "前の文 — 後の文。\n")
result = invoke_check(0)
assert(result["status"] == "READY" && result["docs_style_findings"] == 1 && result["style_findings"] == 0,
       "docs style findings counted without blocking")
commit_path("docs/note.md", "写しを作る。\n")
result = invoke_check(0)
assert(result["docs_style_findings"] == 1, "docs style notes are not counted")
failure("public-safety", "style", { "FAKE_DOCS_STYLE_FAIL" => "1" })
assert(check_events.none? { |a| a.first == "personal-public-safety-gate" || a.first == "gh" }, "docs style failure stops before the gate")
failure("public-safety", "style", { "FAKE_DOCS_STYLE_BASE" => "1" })
# D07
failure("public-safety", "destination", { "FAKE_GH_REMOVE_ORIGIN" => "1", "FAKE_GH_MAIN" => MAIN })
puts "codex-worker-check: #{$count} assertions passed"
