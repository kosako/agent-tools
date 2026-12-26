#!/bin/sh
# personal-ja-style-check の --base (#925) の self-test。
# 一時の git repo を作り、基準の版と作業ツリーを比べて、変更で増えた指摘だけが出ることを CLI で確かめる。
# check の名前の頭の T01〜T29 は、#925 の 1 本目の期待値の表の行 (T30 は worker の check で、2 本目の PR)。
# git は HOME と global / system の設定を一時の場所に向け、hook を外す。実 HOME と network には触れない。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
src="$repo_root/shared/scripts/personal-ja-style-check.rb"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

[ -f "$src" ] || fail "missing $src"

ruby -r"$script_dir/lib/check_helper" - "$src" "$tmp" <<'RUBY'
require "json"
require "open3"
require "fileutils"
src, tmp = ARGV

REPO_ENV = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
              GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE].freeze
REPO_ENV.each { |key| ENV.delete(key) }
ENV["HOME"] = File.join(tmp, "home")
ENV["XDG_CONFIG_HOME"] = File.join(tmp, "config")
ENV["GIT_CONFIG_GLOBAL"] = File.join(tmp, "gitconfig")
ENV["GIT_CONFIG_SYSTEM"] = "/dev/null"
FileUtils.mkdir_p(ENV.fetch("HOME"))
File.write(ENV.fetch("GIT_CONFIG_GLOBAL"),
           "[user]\n name = test\n email = test@example.invalid\n[core]\n hooksPath = /dev/null\n excludesFile = /dev/null\n" \
           "[init]\n defaultBranch = main\n[commit]\n gpgsign = false\n[tag]\n gpgsign = false\n")

DASH = "前の文 — 後の文。\n"          # em-dash の finding
BOLD = "- **見出し**: 中身。\n"        # bold-label の finding
PLAIN = "普通の文です。\n"

def sh!(dir, *cmd)
  out, err, st = Open3.capture3(*cmd, chdir: dir)
  raise "#{cmd.join(" ")}: #{err}" unless st.success?
  out
end

def git!(dir, *args)
  sh!(dir, "git", *args)
end

@n = 0
def new_repo
  @n += 1
  dir = File.join(ARGV[1], "r#{@n}")
  FileUtils.mkdir_p(dir)
  git!(dir, "init", "-q")
  dir
end

def write(dir, path, text)
  full = File.join(dir, path)
  FileUtils.mkdir_p(File.dirname(full))
  File.binwrite(full, text)
end

def commit(dir)
  git!(dir, "add", "-A")
  git!(dir, "commit", "-q", "--allow-empty", "-m", "c")
  git!(dir, "rev-parse", "HEAD").chomp
end

def run(dir, *args, env: {})
  Open3.capture3(env, "ruby", ARGV[0], *args, chdir: dir)
end

# --base <rev> --json の結果。[JSON, status, stderr]
def jrun(dir, base = "HEAD", env: {})
  out, err, st = run(dir, "--base", base, "--json", env: env)
  [st.success? ? JSON.parse(out) : nil, st, err]
end

def rules_of(input)
  input["findings"].map { |f| f["rule"] }
end

def by_name(json)
  json["inputs"].map { |i| [i["name"], i] }.to_h
end

# --- T01 引数
r = new_repo
commit(r)
[[["--base"], "no value"], [["--base", "-x"], "dash value"], [["--base", ""], "empty value"],
 [["--base", "HEAD", "--stdin"], "with --stdin"], [["--base", "HEAD", "a.md"], "with a file"],
 [["--base", "HEAD", "--title-line"], "with --title-line"], [["--base", "HEAD", "--base", "HEAD"], "twice"]].each do |(args, label)|
  out, err, st = run(r, *args)
  check "T01 usage: #{label}", st.exitstatus == 2 && out.empty? && err.start_with?("usage:")
end

# --- T02 作業ツリーの外と bare
outside = File.join(tmp, "outside")
FileUtils.mkdir_p(outside)
out, err, st = run(outside, "--base", "HEAD")
check "T02 outside a work tree is exit 2", st.exitstatus == 2 && out.empty? && err.include?("作業ツリー")
bare = File.join(tmp, "bare.git")
git!(tmp, "init", "-q", "--bare", bare)
_out, _err, st = run(bare, "--base", "HEAD")
check "T02 bare repository is exit 2", st.exitstatus == 2

# --- T03 repository を選ぶ env (空でも止める)
REPO_ENV.each do |key|
  out, err, st = run(r, "--base", "HEAD", env: { key => "" })
  check "T03 empty #{key} is exit 2", st.exitstatus == 2 && out.empty? && err.include?(key)
end

# --- T04 / T05 基準の版
r = new_repo
write(r, "a.md", PLAIN)
c1 = commit(r)
git!(r, "tag", "-a", "-m", "t", "v1")
tree = git!(r, "rev-parse", "HEAD^{tree}").chomp
write(r, "a.md", PLAIN + DASH)
%w[HEAD v1].push(c1).each do |base|
  j, st, = jrun(r, base)
  check "T04 #{base == c1 ? "commit OID" : base} resolves to the commit", st.success? && j["base"] == c1 &&
                                                                          rules_of(by_name(j)["a.md"]) == ["em-dash"]
end
["no-such-rev", tree].each do |base|
  out, _err, st = run(r, "--base", base)
  check "T05 #{base == tree ? "tree OID" : "missing rev"} is exit 2", st.exitstatus == 2 && out.empty?
end

# --- T06 staged / unstaged / 両方 (作業ツリーの内容で比べる)
r = new_repo
write(r, "a.md", PLAIN)
commit(r)
write(r, "a.md", PLAIN + DASH)
git!(r, "add", "a.md")
j, = jrun(r)
check "T06 staged only change is compared", rules_of(by_name(j)["a.md"]) == ["em-dash"]
git!(r, "reset", "-q")
j, = jrun(r)
check "T06 unstaged only change is compared", rules_of(by_name(j)["a.md"]) == ["em-dash"]
git!(r, "add", "a.md")
write(r, "a.md", PLAIN + BOLD)
j, = jrun(r)
check "T06 both: the work tree content wins", rules_of(by_name(j)["a.md"]) == ["bold-label"]

# --- T07 untracked と ignore
r = new_repo
write(r, ".gitignore", "ignored.md\n")
commit(r)
write(r, "new.md", DASH)
write(r, "ignored.md", DASH)
j, = jrun(r)
check "T07 untracked md is compared with an empty base", rules_of(by_name(j)["new.md"]) == ["em-dash"]
check "T07 ignored md is not compared", !by_name(j).key?("ignored.md") && j["inputs"].size == 1

# --- T08 削除
r = new_repo
write(r, "gone.md", DASH)
write(r, "keep.md", PLAIN)
commit(r)
File.delete(File.join(r, "gone.md"))
j, = jrun(r)
check "T08 deleted md is not compared", j["inputs"].empty?
git!(r, "rm", "-q", "keep.md")
j, = jrun(r)
check "T08 staged delete is not compared", j["inputs"].empty?

# --- T09 改名は元の path の内容と比べる
r = new_repo
long_body = (1..12).map { |i| "段落 #{i} の普通の文です。\n" }.join
write(r, "old.md", DASH + long_body)
commit(r)
git!(r, "mv", "old.md", "new.md")
write(r, "new.md", DASH + long_body + BOLD)
j, = jrun(r)
check "T09 renamed file shows only the added finding", j["inputs"].map { |i| i["name"] } == ["new.md"] &&
                                                       rules_of(by_name(j)["new.md"]) == ["bold-label"]
git!(r, "config", "diff.renames", "false")
j, = jrun(r)
check "T09 diff.renames=false does not change rename detection", rules_of(by_name(j)["new.md"]) == ["bold-label"]

# --- T10 コピーは追加として扱う
r = new_repo
write(r, "a.md", DASH + long_body)
commit(r)
write(r, "b.md", DASH + long_body)
git!(r, "add", "b.md")
j, = jrun(r)
check "T10 copied file is compared with an empty base", j["inputs"].map { |i| i["name"] } == ["b.md"] &&
                                                       rules_of(by_name(j)["b.md"]) == ["em-dash"]
git!(r, "config", "diff.renames", "copies")
j, = jrun(r)
check "T10 diff.renames=copies still treats the copy as an addition", rules_of(by_name(j)["b.md"]) == ["em-dash"]

# --- T11 拡張子と file の種類
r = new_repo
commit(r)
write(r, "a.md", DASH)
write(r, "b.MD", DASH)
write(r, "c.md.txt", DASH)
FileUtils.mkdir_p(File.join(r, "dir.md"))
j, = jrun(r)
check "T11 only regular files ending in .md", j["inputs"].map { |i| i["name"] } == ["a.md"]

# --- T12 / T13 除く一覧と、その境界
r = new_repo
commit(r)
excluded = ["evals/a.md", "x/evals/b.md", "generated/c.md", "generated/x/d.md",
            "shared/skills/personal-production-rail/references/policies/e.md", "NOTICE.md", "x/NOTICE.md"]
kept = ["myevals/a.md", "evals-x/b.md", "x/evals.md", "generated-extra/c.md", "NOTICE-extra.md", "y/notice.md",
        "shared/skills/personal-production-rail/references/policy-index.md"]
(excluded + kept).each { |p| write(r, p, DASH) }
j, = jrun(r)
names = j["inputs"].map { |i| i["name"] }
check "T12 excluded paths are not compared", (names & excluded).empty?
check "T13 boundary paths are compared", names.sort == kept.sort

# --- T14 path の表示と順序
r = new_repo
commit(r)
odd = ["b c.md", "a\nb.md", "日本語.md", "Z.md"]
odd.each { |p| write(r, p, DASH) }
j, = jrun(r)
check "T14 JSON names are exact and in byte order", j["inputs"].map { |i| i["name"] } == odd.map(&:b).sort.map { |p| p.force_encoding("UTF-8") }
out, _err, st = run(r, "--base", "HEAD")
lines = out.lines.map(&:chomp)
check "T14 text keeps one finding per line", st.success? && lines.size == 5 && lines.include?(lines.find { |l| l.start_with?("a?b.md:1: [em-dash]") }) &&
                                             lines.last == "ja-style-check: 4 finding(s) in 4 input(s)"

# 変更した tracked の file と untracked の file を混ぜても、byte の順に並ぶ。
r = new_repo
write(r, "b.md", PLAIN)
commit(r)
write(r, "b.md", DASH)
write(r, "a.md", DASH)
write(r, "c.md", DASH)
j, = jrun(r)
check "T14 tracked and untracked paths are merged in byte order", j["inputs"].map { |i| i["name"] } == %w[a.md b.md c.md]

# --- T15 作業ツリーの側が通常の file でない
r = new_repo
commit(r)
write(r, "real.txt", DASH)
File.symlink("real.txt", File.join(r, "link.md"))
File.symlink(File.join(tmp, "outside-target.md"), File.join(r, "out.md"))
File.binwrite(File.join(tmp, "outside-target.md"), DASH)
File.mkfifo(File.join(r, "fifo.md"))
j, st, = jrun(r)
check "T15 symlink and fifo are not read nor counted", st.success? && j["inputs"].empty?

# submodule (gitlink) の path は作業ツリーでは directory なので、読まずに飛ばす。
# FIFO は git が untracked として選ばないので、上の FIFO は「止まらずに終わる」ことを見る。
r = new_repo
inner = commit(r)
FileUtils.mkdir_p(File.join(r, "sub.md"))
git!(r, "update-index", "--add", "--cacheinfo", "160000,#{inner},sub.md")
j, st, = jrun(r)
check "T15 a submodule path is not read nor counted", st.success? && j["inputs"].empty?

# 登録先の中に変更があっても、その中で git を起動しない (#1088)。ふつうの Markdown の指摘は変わらない。
def entered(trace, dir)
  root = File.realpath(dir) + "/"
  File.readlines(trace).map { |line| JSON.parse(line) }.select { |event| event["event"] == "def_repo" }
      .uniq { |event| event["sid"] }.count { |event| (event["worktree"] + "/").start_with?(root) }
end
r = new_repo
nested = File.join(r, "nested")
write(r, "nested/inner.md", PLAIN)
git!(nested, "init", "-q")
inner = commit(nested)
git!(r, "update-index", "--add", "--cacheinfo", "160000,#{inner},nested")
git!(r, "commit", "-qm", "link")
write(r, "nested/inner.md", DASH)
write(r, "a.md", DASH)
control = File.join(tmp, "trace-control")
Open3.capture3({ "GIT_TRACE2_EVENT" => control }, "git", "diff", "--name-status", "HEAD", chdir: r)
check "T15 fixture: a plain diff runs git inside the registered repository", entered(control, nested).positive?
trace = File.join(tmp, "trace-style")
j, st, = jrun(r, env: { "GIT_TRACE2_EVENT" => trace })
check "T15 git does not run inside the registered repository", entered(trace, nested).zero?
check "T15 findings around the registered repository stay the same", st.success? && j["inputs"].map { |i| [i["name"], rules_of(i)] } == [["a.md", ["em-dash"]]]

# --- T16 基準の版の側だけ symlink
r = new_repo
# link の先の文字列 (blob の中身) を、作業ツリーの側と同じ文にする。中身を本文として読むと相殺されて見落とす。
File.symlink(DASH.chomp, File.join(r, "link.md"))
commit(r)
File.delete(File.join(r, "link.md"))
write(r, "link.md", DASH)
j, = jrun(r)
check "T16 base-side symlink is read as empty", rules_of(by_name(j)["link.md"]) == ["em-dash"]

# --- T17 基準の版の側が directory (submodule は作らず、同じ規則の directory で見る)
r = new_repo
write(r, "d.md/inner.txt", PLAIN)
commit(r)
FileUtils.rm_rf(File.join(r, "d.md"))
write(r, "d.md", DASH)
j, st, = jrun(r)
check "T17 base-side directory is read as empty", st.success? && rules_of(by_name(j)["d.md"]) == ["em-dash"]

# --- T18〜T22 比べ方
r = new_repo
para_a = "段落 A の文。\n" + DASH
para_b = "段落 B の普通の文です。\n"
write(r, "a.md", para_a + "\n" + para_b)
commit(r)
write(r, "a.md", para_b + "\n" + para_a)
j, = jrun(r)
check "T18 moving a paragraph adds nothing", by_name(j)["a.md"]["findings"].empty?

r = new_repo
write(r, "a.md", BOLD)
commit(r)
write(r, "a.md", BOLD + PLAIN + BOLD)
j, = jrun(r)
f = by_name(j)["a.md"]["findings"]
check "T19 one more of the same finding is one finding, on the later line", f.size == 1 && f.first["line"] == 3

long_s = ->(head) { head + "あ" * 70 + "。" }
r = new_repo
write(r, "a.md", [long_s.("最初"), long_s.("次"), long_s.("最後")].join + "\n")
commit(r)
write(r, "a.md", [long_s.("書き換えた最初"), long_s.("次"), long_s.("最後")].join + "\n")
j, = jrun(r)
check "T20 long-run with a rewritten first sentence is increased", rules_of(by_name(j)["a.md"]) == ["long-run"]

r = new_repo
prefix = "い" * 45
write(r, "a.md", prefix + "う" * 90 + "。\n")
commit(r)
write(r, "a.md", prefix + "え" * 90 + "。\n")
j, = jrun(r)
check "T21 same 40-char snippet is cancelled (accepted limit)", by_name(j)["a.md"]["findings"].empty?

r = new_repo
verbs = ->(n) { (1..n).map { |i| "項目 #{i} を足す。\n" }.join }
write(r, "a.md", verbs.(3))
commit(r)
write(r, "a.md", verbs.(5))
j, = jrun(r)
check "T22 verb-repeat with more occurrences is cancelled", by_name(j)["a.md"]["notes"].none? { |n| n["rule"] == "verb-repeat" }

# --- T23 1 MiB の上限 (両側)
max = 1024 * 1024
r = new_repo
write(r, "big.md", "a" * (max + 1))
write(r, "edge.md", "a" * max)
commit(r)
write(r, "big.md", PLAIN)
out, _err, st = run(r, "--base", "HEAD")
check "T23 base side over 1 MiB is exit 2", st.exitstatus == 2 && out.empty?
File.delete(File.join(r, "big.md"))
git!(r, "rm", "-q", "--cached", "big.md")
write(r, "edge.md", "b" * max)
j, st, = jrun(r)
check "T23 exactly 1 MiB on both sides is compared", st.success? && by_name(j).key?("edge.md")
# 作業ツリーの側だけが上限を超える (基準の版の側は小さい)。
r = new_repo
write(r, "a.md", PLAIN)
commit(r)
write(r, "a.md", "c" * (max + 1))
out, _err, st = run(r, "--base", "HEAD")
check "T23 work tree side over 1 MiB is exit 2", st.exitstatus == 2 && out.empty?
# 上限を超える file を指す symlink は、開かずに飛ばす (大きさで止めない)。
File.binwrite(File.join(tmp, "huge.txt"), "d" * (max + 1))
File.delete(File.join(r, "a.md"))
File.symlink(File.join(tmp, "huge.txt"), File.join(r, "a.md"))
j, st, = jrun(r)
check "T23 a symlink to a large file is skipped, not read", st.success? && j["inputs"].empty?

# --- T24 壊れた UTF-8 と改行
r = new_repo
write(r, "a.md", DASH)
write(r, "b.md", PLAIN)
commit(r)
write(r, "a.md", DASH.gsub("\n", "\r\n"))
write(r, "b.md", PLAIN.b + "\xff\xfe".b + "\n".b)
j, st, = jrun(r)
check "T24 CRLF-only change adds nothing", st.success? && by_name(j)["a.md"]["findings"].empty?
check "T24 broken UTF-8 is scrubbed, not an error", by_name(j)["b.md"]["stats"]["scrubbed"] == true

# --- T25 対象が 0 本
r = new_repo
write(r, "a.md", DASH)
commit(r)
write(r, "x.txt", DASH)
out, _err, st = run(r, "--base", "HEAD")
check "T25 no target gives the zero count line", st.success? && out == "ja-style-check: 0 finding(s) in 0 input(s)\n"

# --- T26 text の順序と件数の行
r = new_repo
write(r, "a.md", PLAIN)
commit(r)
write(r, "a.md", PLAIN + "写しを使う。\n" + DASH)
write(r, "b.md", BOLD)
out, _err, st = run(r, "--base", "HEAD")
lines = out.lines.map(&:chomp)
check "T26 text order: findings, then notes, per input; counts last", st.success? && lines == [
  lines[0], lines[1], lines[2],
  "ja-style-check: 1 note(s) (参考。finding の件数に数えない)",
  "ja-style-check: 2 finding(s) in 2 input(s)",
] && lines[0].start_with?("a.md:3: [em-dash]") && lines[1].start_with?("a.md:2: [coined-term] (参考)") &&
  lines[2].start_with?("b.md:1: [bold-label]")

# --- T27 JSON の形
r = new_repo
write(r, "a.md", DASH)
c = commit(r)
write(r, "a.md", DASH + BOLD)
j, = jrun(r)
a = by_name(j)["a.md"]
check "T27 JSON keys and version", j.keys == %w[tool version base inputs] && j["version"] == "2" && j["base"] == c &&
                                   a.keys == %w[name stats findings notes]
file_out, = Open3.capture3("ruby", src, "--json", File.join(r, "a.md"))
check "T27 stats are of the work tree side, findings are increments",
      a["stats"] == JSON.parse(file_out)["inputs"][0]["stats"] && a["stats"]["sentences"] == 2 && rules_of(a) == ["bold-label"]

# --- T28 file と --stdin の出力は変えない
out, _err, st = Open3.capture3("ruby", src, "--json", "--stdin", stdin_data: DASH)
check "T28 --stdin JSON has no base key", st.success? && JSON.parse(out).keys == %w[tool version inputs]
write(r, "f.md", DASH)
out, _err, st = Open3.capture3("ruby", src, "--json", File.join(r, "f.md"))
check "T28 file JSON has no base key", st.success? && JSON.parse(out).keys == %w[tool version inputs]

# --- T29 exit と、git の読み取りが何も書かないこと
r = new_repo
write(r, "a.md", PLAIN)
commit(r)
write(r, "a.md", "秘密の本文 — 続き。\n")
index = File.join(r, ".git", "index")
before = [File.binread(index), File.mtime(index)]
out, _err, st = run(r, "--base", "HEAD")
check "T29 findings still exit 0", st.success? && out.include?("[em-dash]")
check "T29 the index is not written", [File.binread(index), File.mtime(index)] == before
_out, err, st = run(r, "--base", "no-such-rev")
check "T29 git failure is exit 2 without the input text", st.exitstatus == 2 && !err.include?("秘密")

# repo の設定で command を起動しない (fsmonitor、外部の diff)。
marker = File.join(tmp, "ran")
hook = File.join(tmp, "hook.sh")
File.write(hook, "#!/bin/sh\ntouch '#{marker}'\n")
File.chmod(0o755, hook)
git!(r, "config", "core.fsmonitor", hook)
git!(r, "config", "diff.external", hook)
_out, _err, st = run(r, "--base", "HEAD")
check "T29 fsmonitor and diff.external are not run", st.success? && !File.exist?(marker)

# 作業ツリーの下の directory から走らせても、repo の root からの path で全体を見る。
write(r, "sub/b.md", DASH)
j, = jrun(File.join(r, "sub"))
check "T29 runs from a subdirectory with root-relative names", j["inputs"].map { |i| i["name"] } == ["a.md", "sub/b.md"]

exit(@failed.zero? ? 0 : 1)
RUBY

echo "ok: ja-style-check-base-test"
