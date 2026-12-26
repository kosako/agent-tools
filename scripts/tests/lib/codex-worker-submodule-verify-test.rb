# frozen_string_literal: true
require "fileutils"
require "json"
require "open3"

src, TMP = ARGV
ENV.keys.grep(/\AGIT_/).each { |key| ENV.delete(key) }
ENV["HOME"] = File.join(TMP, "home")
ENV["XDG_CONFIG_HOME"] = File.join(TMP, "config")
FileUtils.mkdir_p(ENV.fetch("HOME"))
# 自動 maintenance は、launch が作る clone と同じく止める。commit が戻った後も動くことがあり、`.git` の照合に一時 file が見える。
File.write(File.join(ENV.fetch("HOME"), ".gitconfig"),
           "[user]\n name = test\n email = test@example.invalid\n[core]\n hooksPath = /dev/null\n[init]\n defaultBranch = main\n" \
           "[maintenance]\n auto = false\n[gc]\n auto = 0\n")
require src
P = CodexWorkerPreflight
REAL_GIT = Open3.capture3("which", "git").first.strip
OID = "1" * 40

def git(dir, *args, input: "")
  out, err, status = Open3.capture3(REAL_GIT, "-C", dir, *args, stdin_data: input, binmode: true)
  raise "git #{args.join(' ')}: #{err}" unless status.success?
  out.strip
end

# 指揮役の repository の中から呼ぶ (validate_clone の前提)。
main = File.join(TMP, "main")
FileUtils.mkdir_p(main)
git(main, "init", "-q")
File.write(File.join(main, "a"), "a\n")
git(main, "add", "a")
git(main, "commit", "-qm", "base")
Dir.chdir(main)

TEMPLATE = File.join(TMP, "template")
git(main, "clone", "-q", "--no-hardlinks", main, TEMPLATE)
git(TEMPLATE, "switch", "-qc", "work")

$number = 0
# 登録の無い clone を作り、起動のときの snapshot を取ってから block で変える。
def clone(source = TEMPLATE)
  $number += 1
  dir = File.join(TMP, "clone-#{$number}")
  system("cp", "-R", source, dir) || raise("cp failed")
  File.write(dir + ".json", JSON.generate(P.snapshot_git_dir(File.join(dir, ".git"))))
  yield dir if block_given?
  dir
end

def register(dir, path = "n", stage = 0)
  git(dir, "update-index", "-z", "--index-info", input: "160000 #{OID} #{stage}\t".b + path.b + "\0".b)
end

def message
  yield
  nil
rescue ArgumentError => e
  e.message
end

def verify(dir)
  message { P.verify_git_snapshot(dir + ".json", dir) }
end

def launch_check(dir)
  message { P.validate_clone(dir) }
end

FOUND = "登録された submodule があります"
UNREADABLE = "登録された submodule の有無を確かめられません"
BOTH = { "回収前" => method(:verify), "起動前" => method(:launch_check) }.freeze

# 登録の場所ごとに、2 つの入口の両方が、path を名指して止める。
places = {
  "index だけ" => ->(dir) { register(dir) },
  "HEAD だけ (index では消した)" => lambda do |dir|
    git(dir, "switch", "-q", "--detach")
    register(dir)
    git(dir, "commit", "-qm", "link")
    git(dir, "rm", "-q", "--cached", "n")
  end,
  "使っていない branch だけ" => lambda do |dir|
    git(dir, "switch", "-qc", "other")
    register(dir)
    git(dir, "commit", "-qm", "link")
    git(dir, "switch", "-q", "work")
  end,
  "index・HEAD・branch のすべて" => lambda do |dir|
    register(dir)
    git(dir, "commit", "-qm", "link")
  end,
  "下の directory の index だけ" => ->(dir) { register(dir, "deep/er/n") },
  "下の directory の HEAD だけ" => lambda do |dir|
    git(dir, "switch", "-q", "--detach")
    register(dir, "deep/er/n")
    git(dir, "commit", "-qm", "link")
    git(dir, "rm", "-q", "--cached", "deep/er/n")
  end,
}
[1, 2, 3].each { |stage| places["conflict の stage #{stage} だけ"] = ->(dir) { register(dir, "n", stage) } }
places.each do |label, change|
  dir = clone(&change)
  path = label.start_with?("下の directory") ? "deep/er/n" : "n"
  BOTH.each do |entry, run|
    text = run.call(dir)
    check("#{entry}: #{label} の登録で止まる (#{text})", text.to_s.include?(FOUND) && text.end_with?(": #{path.inspect}"))
  end
end
dir = clone { |d| register(d) }
File.write(File.join(dir, ".gitmodules"), "[submodule \"n\"]\n\tpath = n\n\turl = ./n\n\tignore = all\n")
check(".gitmodules の ignore = all に依らず止まる", BOTH.values.all? { |run| run.call(dir).to_s.include?(FOUND) })
check("message の頭は入口を示す", verify(dir).start_with?("snapshot: ") && launch_check(dir).start_with?("clone: "))

# 登録が無ければ通る。
check("登録の無い clone は通る", BOTH.values.all? { |run| run.call(clone).nil? })
dir = clone { |d| File.write(File.join(d, ".gitmodules"), "[submodule \"n\"]\n\tpath = n\n\turl = ./n\n") }
check(".gitmodules があるだけなら通る", BOTH.values.all? { |run| run.call(dir).nil? })
dir = clone do |d|
  git(d, "init", "-q", "n")
  File.write(File.join(d, "n", "f"), "x\n")
end
check("登録の無い入れ子の repository は通る", BOTH.values.all? { |run| run.call(dir).nil? })
dir = clone { |d| git(d, "switch", "-q", "--detach") }
check("登録の無い detached HEAD は通る", BOTH.values.all? { |run| run.call(dir).nil? })
empty = File.join(TMP, "empty")
git(main, "init", "-q", empty)
git(empty, "commit", "-q", "--allow-empty", "-m", "empty")
check("file の無い commit と空の index は通る", BOTH.values.all? { |run| run.call(clone(empty)).nil? })

# HEAD を commit に解決できなければ、登録が無いとは読まない。
unborn = File.join(TMP, "unborn")
git(main, "init", "-q", unborn)
check("commit の無い repository は止まる", BOTH.values.all? { |run| run.call(clone(unborn)).to_s.include?(UNREADABLE) })
tree = git(TEMPLATE, "rev-parse", "HEAD^{tree}")
dir = clone { |d| File.write(File.join(d, ".git", "HEAD"), tree + "\n") }
check("HEAD が commit でない object を指すと止まる", verify(dir).to_s.include?(UNREADABLE))
# git が一覧から飛ばす branch の参照が 1 つでもあれば、登録が無いとは読まない。使っていない branch でも同じ。
{ "空の file" => "", "短い値" => "1234\n", "0 だけの OID" => "#{'0' * 40}\n", "無い object の OID" => "#{OID}\n", "先の無い symref" => "ref: refs/heads/none\n" }.each do |label, value|
  dir = clone { |d| File.write(File.join(d, ".git", "refs", "heads", "other"), value) }
  check("使っていない branch の参照が#{label}なら止まる", BOTH.values.all? { |run| run.call(dir).to_s.include?(UNREADABLE) })
end
dir = clone do |d|
  FileUtils.mkdir_p(File.join(d, ".git", "refs", "heads", "deep"))
  File.write(File.join(d, ".git", "refs", "heads", "deep", "a b"), git(d, "rev-parse", "HEAD") + "\n")
end
check("下の directory の、名前の不正な参照でも止まる", BOTH.values.all? { |run| run.call(dir).to_s.include?(UNREADABLE) })
dir = clone do |d|
  git(d, "switch", "-q", "--detach")
  FileUtils.rm_rf(File.join(d, ".git", "refs", "heads"))
end
check("refs/heads の directory を読めなければ止まる", BOTH.values.all? { |run| run.call(dir).to_s.include?(UNREADABLE) })
# git が一覧に出さない名前の file でも止まる。大文字と小文字を区別しない file system では、別の表記で branch として解決できる。
%w[other.lock .hidden deep.lock/x].each do |name|
  dir = clone do |d|
    git(d, "switch", "-qc", "other")
    register(d)
    git(d, "commit", "-qm", "link")
    git(d, "switch", "-q", "work")
    file = File.join(d, ".git", "refs", "heads", name)
    FileUtils.mkdir_p(File.dirname(file))
    File.rename(File.join(d, ".git", "refs", "heads", "other"), file)
  end
  check("一覧に出ない #{name} が登録のある commit を指していれば止まる", BOTH.values.all? { |run| run.call(dir).to_s.include?(UNREADABLE) })
end
# 空の directory と、日本語・階層のある branch・symref では止めない。
dir = clone do |d|
  FileUtils.mkdir_p(File.join(d, ".git", "refs", "heads", "empty"))
  git(d, "branch", "feat/日本語")
  git(d, "symbolic-ref", "refs/heads/alias", "refs/heads/work")
end
check("空の directory と、解決できる branch は通る", BOTH.values.all? { |run| run.call(dir).nil? })
# 途中で切れた index は、git が mode か OID が 0 の件を exit 0 で返すことがある。
[33, 40].each do |size|
  dir = clone do |d|
    file = File.join(d, ".git", "index")
    File.binwrite(file, File.binread(file)[0, size])
  end
  check("#{size} byte で切れた index は止まる", BOTH.values.all? { |run| run.call(dir).to_s.include?(UNREADABLE) })
end
# HEAD が消えると、git は親の directory の repository を探す。親を読んで通さない (branch の名前は clone とそろえておく)。
outer = File.join(TMP, "outer")
git(main, "clone", "-q", main, outer)
git(outer, "branch", "work")
inner = File.join(outer, "clone")
system("cp", "-R", TEMPLATE, inner) || raise("cp failed")
File.write(inner + ".json", JSON.generate(P.snapshot_git_dir(File.join(inner, ".git"))))
register(inner)
File.unlink(File.join(inner, ".git", "HEAD"))
check("fixture: HEAD の無い clone では、git は親の repository を選ぶ", git(inner, "rev-parse", "--show-toplevel") == outer)
check("HEAD が消えた clone は、親の repository を読まずに止まる", verify(inner).to_s.include?(UNREADABLE))

# repository を選ぶ環境変数は、値が空でも、別の index を読む前に止める。
dir = clone { |d| register(d) }
{ "GIT_INDEX_FILE" => File.join(TMP, "no-index"), "GIT_DIR" => "", "GIT_CONFIG_KEY_0" => "core.bare" }.each do |key, value|
  ENV[key] = value
  texts = BOTH.values.map { |run| run.call(dir).to_s }
  ENV.delete(key)
  check("#{key} が立っていれば止まる", texts.all? { |text| text.include?("repository を選ぶ環境変数") && text.end_with?(key) })
end

# 一覧の形。登録の path だけを返し、合わない件があれば止める。
index = ->(out) { P.submodule_paths(out.b, P::INDEX_ENTRY, "x") }
entries = ->(out) { P.submodule_paths(out.b, P::TREE_ENTRY, "x") }
long = "a" * 64
check("空の出力は 0 件", index.call("") == [] && entries.call("") == [])
check("登録だけを拾う", index.call("100644 #{OID} 0\ta\0" + "160000 #{OID} 0\tn\0") == ["n"] &&
                        entries.call("100644 blob #{OID}\ta\0" + "160000 commit #{OID}\tn\0") == ["n"])
check("symlink、実行できる file、古い mode の file は読める",
      entries.call("120000 blob #{OID}\ta\0" + "100755 blob #{OID}\tb\0" + "100664 blob #{OID}\tc\0") == [])
zeros = "0" * 39 + "1"
check("0 で始まる OID を読む", index.call("160000 #{zeros} 0\tn\0") == ["n"])
check("64 桁の OID を読む", index.call("160000 #{long} 2\tn\0") == ["n"] && entries.call("160000 commit #{long}\tn\0") == ["n"])
check("同じ path は 1 つにまとめる", index.call([1, 2, 3].map { |s| "160000 #{OID} #{s}\tn\0" }.join) == ["n"])
odd = "t\tab\nline\xff".b
check("path のタブ・改行・UTF-8 でない byte を保つ", index.call("160000 #{OID} 0\t".b + odd + "\0".b) == [odd])
good = "100644 #{OID} 0\ta\0"
{ "末尾の NUL が無い" => "100644 #{OID} 0\ta", "登録の件だけ末尾の NUL が無い" => good + "160000 #{OID} 0\tn",
  "空の件" => good + "\0" + good, "NUL だけ" => "\0", "path が空" => "160000 #{OID} 0\t\0", "stage が範囲の外" => "160000 #{OID} 4\tn\0",
  "mode が 0" => "000000 #{OID} 0\tn\0", "mode が directory" => "040000 #{OID} 0\tn\0",
  "OID が 0 だけ" => "100644 #{'0' * 40} 0\tn\0", "OID が短い" => "160000 #{OID[0, 39]} 0\tn\0", "mode が短い" => "16000 #{OID} 0\tn\0", "前に文字がある" => "warning: 160000 #{OID} 0\tn\0",
  "前に行がある" => "warning\n160000 #{OID} 0\tn\0", "tree の形" => "160000 commit #{OID}\tn\0" }.each do |label, out|
  check("index の一覧: #{label}と止まる", message { index.call(out) }.to_s.include?(UNREADABLE))
end
{ "index の形" => "160000 #{OID} 0\tn\0", "知らない種類" => "160000 tag #{OID}\tn\0", "mode が 0" => "000000 blob #{OID}\tn\0", "末尾の NUL が無い" => "160000 commit #{OID}\tn" }.each do |label, out|
  check("tree の一覧: #{label}と止まる", message { entries.call(out) }.to_s.include?(UNREADABLE))
end

# 診断は escape して 20 件まで出し、残りは件数にする。index と HEAD の同じ path は 1 件に数える。
dir = clone do |d|
  register(d, odd)
  24.times { |i| register(d, format("n%02d", i)) }
  git(d, "commit", "-qm", "links")
end
text = verify(dir).to_s
check("診断は 20 件と残りの件数 (#{text})", text.include?(FOUND) && text.scan(/"n\d\d"/).size == 20 && text.end_with?(" (ほか 5 件)"))
text = verify(clone { |d| register(d, odd) }).to_s
check("診断は path を escape する", text.include?(FOUND) && !text.include?("\n") && text.include?("t\\tab\\nline\\xFF"))

# 偽の git を PATH の先頭に置く。呼び出しを記録し、stderr に書いてから、本物を走らせる。FAKE_FAIL の呼び出しは出力の後に
# 失敗させ、FAKE_EMPTY・FAKE_TEXT の呼び出しは、出力を空か FAKE_OUT に替えて exit 0 で終わる。
bin = File.join(TMP, "bin")
log = ENV["FAKE_LOG"] = File.join(TMP, "git.log")
ENV["FAKE_REAL"] = REAL_GIT
FileUtils.mkdir_p(bin)
File.write(File.join(bin, "git"), <<~'FAKE')
  #!/bin/sh
  echo "$*" >> "$FAKE_LOG"
  echo "warning: 160000 noise" >&2
  case " $* " in *" ${FAKE_EMPTY:-none} "*) exit 0 ;; esac
  case " $* " in *" ${FAKE_TEXT:-none} "*) printf '%s' "$FAKE_OUT"; exit 0 ;; esac
  case " $* " in *" ${FAKE_FAIL:-none} "*) "$FAKE_REAL" "$@"; exit 1 ;; esac
  exec "$FAKE_REAL" "$@"
FAKE
File.chmod(0o755, File.join(bin, "git"))
path = ENV.fetch("PATH")
ENV["PATH"] = bin + File::PATH_SEPARATOR + path
clean = clone
linked = clone { |d| register(d) }
check("git の stderr は判定に混ざらない", verify(clean).nil? && verify(linked).to_s.include?(FOUND))
%w[rev-parse for-each-ref ls-files ls-tree].each do |verb|
  ENV["FAKE_FAIL"] = verb
  check("#{verb} が失敗したら、出力があっても止まる", verify(clean).to_s.include?(UNREADABLE))
end
ENV.delete("FAKE_FAIL")
# HEAD は、branch の一覧とは別に、完全な OID がちょうど 1 件あることを見る。branch の一覧は file と突き合わせる。
%w[rev-parse for-each-ref].each do |verb|
  ENV["FAKE_EMPTY"] = verb
  check("#{verb} の出力が空なら止まる", verify(clean).to_s.include?(UNREADABLE))
end
ENV.delete("FAKE_EMPTY")
head = git(clean, "rev-parse", "HEAD")
list = "#{head} refs/heads/main\n#{head} refs/heads/work"
{ "rev-parse" => { "2 件" => "#{head}\n#{head}\n", "末尾の改行が無い" => head, "短い OID" => "#{head[0, 39]}\n", "空の行" => "#{head}\n\n" },
  "for-each-ref" => { "末尾の改行が無い" => list, "名前が無い" => "#{list}\n#{head}\n", "空の行" => "#{list}\n\n",
                      "refs/heads の外" => "#{list}\n#{head} refs/tags/work\n" } }.each do |verb, outs|
  ENV["FAKE_TEXT"] = verb
  ENV["FAKE_OUT"] = verb == "rev-parse" ? "#{head}\n" : "#{list}\n"
  check("fixture: #{verb} の正しい出力は通る", verify(clean).nil?)
  outs.each do |label, out|
    ENV["FAKE_OUT"] = out
    check("#{verb} の出力が#{label}なら止まる", verify(clean).to_s.include?(UNREADABLE))
  end
end
%w[FAKE_TEXT FAKE_OUT].each { |key| ENV.delete(key) }
# `.git` の照合が通るまで git を呼ばない (変わった設定を読ませない)。
changed = clone { |d| register(d) }
File.open(File.join(changed, ".git", "config"), "a") { |f| f.puts "# changed" }
File.write(log, "")
check("設定が変わっていれば、git を呼ぶ前に止まる", verify(changed).to_s.include?('"config"') && File.empty?(log))
verify(clean)
check("fixture: 照合が通れば git を呼ぶ", File.read(log).include?("ls-files"))
ENV["PATH"] = File.join(TMP, "no-bin")
check("git を起動できなければ止まる", verify(clean).to_s.include?(UNREADABLE))
ENV["PATH"] = path

# CLI の入口は exit 2 で、stdout に何も出さない。
out, err, status = Open3.capture3("ruby", "--disable-gems", src, "--verify-git-snapshot", linked + ".json", "--clone", linked)
check("照合の CLI は exit 2 で診断を stderr に出す", status.exitstatus == 2 && out.empty? && err.include?(FOUND) && err.include?('"n"'))
out, _err, status = Open3.capture3("ruby", "--disable-gems", src, "--verify-git-snapshot", clean + ".json", "--clone", clean)
check("登録が無ければ CLI は exit 0", status.exitstatus.zero? && out == "git snapshot: ok\n")

puts "ok: codex-worker-submodule-verify" if @failed.zero?
exit(@failed.zero? ? 0 : 1)
