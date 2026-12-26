#!/bin/sh
# shared/scripts/personal-catalog-requirements.rb (採用した版の品質の要求を取る, #984) の self-test。
# 一時 directory の git repo とテスト用の gh で、対象の判定・版の決め方・文書の選び方・途中の失敗で何も残さないことを固定する。
# case の名前の C01〜C18 は、#984 の期待値の表の ID。network access なし。
# 引数で script を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH= cd -- "$script_dir/../.." && pwd)

exec ruby - "${1:-$repo_root/shared/scripts/personal-catalog-requirements.rb}" <<'RUBY'
# encoding: UTF-8
require "digest/sha1"
require "fileutils"
require "json"
require "open3"
require "stringio"
require "tmpdir"

$script = File.expand_path(ARGV.fetch(0))
load $script
C = CatalogRequirements

$failures = []
def check(label, ok)
  $failures << label unless ok
end

$tmp = File.realpath(Dir.mktmpdir)
at_exit { FileUtils.rm_rf($tmp) }

# 最初の git より前に、親から継承した git の環境変数 (repo や index を選ぶもの) を外し、global と system の設定と hook を
# test のものに差し替える。fixture を作る git が、親の repo や index に触れないようにする。C17 は env: で 1 つずつ渡す。
ENV.keys.grep(/\AGIT_/).each { |key| ENV.delete(key) }
File.write(File.join($tmp, "gitconfig"), <<~CONFIG)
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
ENV["GIT_CONFIG_GLOBAL"] = File.join($tmp, "gitconfig")

PIN = "a" * 40
OTHER = "b" * 40
THIRD = "c" * 40
PART = "kosako/engineering-catalog/actions/python-uv-ci"

def git!(dir, *args, stdin: "")
  o, e, st = Open3.capture3("git", *args, chdir: dir, stdin_data: stdin)
  raise "git #{args.join(' ')}: #{e}" unless st.success?

  o
end

$repo_count = 0
def make_repo(files, name = nil) # name は位置の引数 (keyword にすると Ruby 3 で波括弧の無い hash が keyword と読まれる)
  $repo_count += 1
  dir = File.join($tmp, name || "repo#{$repo_count}")
  FileUtils.mkdir_p(dir)
  git!(dir, "init", "-q")
  files.each do |rel, body|
    target = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(target))
    body.is_a?(Hash) ? File.symlink(body.fetch(:symlink), target) : File.binwrite(target, body)
  end
  git!(dir, "add", "-A")
  git!(dir, "commit", "-q", "--allow-empty", "-m", "fixture")
  dir
end

def ci(*uses)
  steps = uses.map { |u| "      - uses: #{u}\n" }.join
  "name: CI\non: push\njobs:\n  test:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: echo hi\n#{steps}"
end

def ci_repo(*uses)
  make_repo(C::CI_FILE => ci(*uses))
end

# ---- テスト用の gh ----
$gh_dir = File.join($tmp, "fake-gh")
gh_bin = File.join($gh_dir, "bin")
FileUtils.mkdir_p(gh_bin)
File.write(File.join(gh_bin, "gh"), <<~'FAKE')
  #!/usr/bin/env ruby
  require "json"
  dir = ENV.fetch("FAKE_GH_DIR")
  File.open(File.join(dir, "calls.log"), "a") { |f| f.puts(JSON.generate("args" => ARGV, "gh_repo" => ENV.key?("GH_REPO"))) }
  route = JSON.parse(File.read(File.join(dir, "routes.json")))[ARGV.last]
  exit 1 if route.nil?
  if route.is_a?(Hash) && (route.key?("raw") || route.key?("raw64"))
    File.write(File.join(dir, "gh.pid"), Process.pid.to_s)
    if route["swap"] # API を待つ間に、親の directory を動かし、同じ path に別の場所への symlink を置く
      from, to = route["swap"]
      File.rename(from, "#{from}.moved")
      File.symlink(to, from)
    end
    if route["move_into"] # API を待つ間に、親の directory そのものを別の場所へ動かし、元の path にそこへの symlink を置く
      from, to = route["move_into"]
      File.rename(from, to)
      File.symlink(to, from)
    end
    if route["remove"] # API を待つ間に、親の directory を消す
      Dir.rmdir(route["remove"])
    end
    if route["repoint"] # API を待つ間に、親の symlink を別の directory へ張り替える
      link, to = route["repoint"]
      File.unlink(link)
      File.symlink(to, link)
    end
    if route["mkdir_out"] # API を待つ間に、--out の名前の空の directory を作り、その実体を残す
      Dir.mkdir(route["mkdir_out"])
      File.write(File.join(dir, "made.ino"), File.stat(route["mkdir_out"]).ino.to_s)
    end
    if route["quiet_child"] # 自分の stderr を閉じ、どちらの pipe も持たない子を同じ group に残す
      $stderr.reopen(File::NULL)
      child = Process.spawn("sleep", route["quiet_child"].to_s, out: File::NULL, err: File::NULL)
      File.write(File.join(dir, "quiet.pid"), child.to_s)
      Process.detach(child)
    end
    # 同じ group の子が pipe を握ったまま残る。close_err なら子は stderr を持たない。orphan_first なら、出力の前に子を
    # 起動して pid を書く (上限を超えた出力で gh が止められる前に、子が必ずいるように)。
    orphan = lambda do
      child = Process.spawn("sleep", route["orphan"].to_s, err: route["close_err"] ? :close : :err)
      File.write(File.join(dir, "orphan.pid"), child.to_s)
      Process.detach(child)
    end
    orphan.call if route["orphan"] && route["orphan_first"]
    sleep route["sleep"] if route["sleep"]
    if route["wait_go"] # 合図の file ができるまで出力しない。合図が来なければ、出力せずに失敗する
      limit = Time.now + 10
      sleep 0.01 until File.exist?(route["wait_go"]) || Time.now > limit
      exit 1 unless File.exist?(route["wait_go"])
      File.write(File.join(dir, "gh.got-go"), "")
    end
    print(route.key?("raw64") ? route["raw64"].unpack1("m0") : route["raw"])
    if route["wait_go"]
      $stdout.flush
      File.write(File.join(dir, "gh.exiting"), "")
    end
    if route["orphan"] && !route["orphan_first"]
      $stdout.flush
      orphan.call
    end
    exit route.fetch("exit", 0)
  end
  print JSON.generate(route)
FAKE
File.chmod(0o755, File.join(gh_bin, "gh"))
GH_ENV = { "PATH" => "#{gh_bin}:#{ENV.fetch('PATH')}", "FAKE_GH_DIR" => $gh_dir, "GH_REPO" => "evil/elsewhere" }.freeze

def blob_sha(body)
  Digest::SHA1.hexdigest("blob #{body.bytesize}\0".b + body.b)
end

BASE = "repos/kosako/engineering-catalog"
TREE = "#{BASE}/git/trees/#{PIN}?recursive=1"
def tag_page(number)
  "#{BASE}/tags?per_page=100&page=#{number}"
end

def tag(name, sha)
  { "name" => name, "commit" => { "sha" => sha } }
end

def blob_route(body)
  { "encoding" => "base64", "content" => [body.b].pack("m"), "size" => body.bytesize }
end

DOCS = {
  "docs/requirements/README.md" => "# 要求\n",
  "docs/requirements/quality.lint-format.md" => "# quality.lint-format\r\n1. 条件\n",
  "docs/requirements/testing.ci-test-evidence.md" => "# testing.ci-test-evidence\n",
  "docs/requirements/ci.hardened-workflow.md" => "# ci\n",
  "docs/requirements/deps.update-automation.md" => "# deps\n",
  "docs/requirements/old/quality.nested.md" => "# nested\n",
  "docs/guidelines/quality.guide.md" => "# guide\n",
}.freeze
WANT = %w[README.md quality.lint-format.md testing.ci-test-evidence.md].freeze

def tree_entry(path, body, over = {})
  { "path" => path, "mode" => "100644", "type" => "blob", "sha" => blob_sha(body), "size" => body.bytesize }.merge(over)
end

def routes(docs: DOCS, tags: [tag("v0.1.0", OTHER), tag("v0.2.0", PIN)], entry_over: {}, blob_over: {}, truncated: false)
  r = { tag_page(1) => tags }
  entries = docs.map { |path, body| tree_entry(path, body, entry_over.fetch(path, {})) }
  entries << { "path" => "docs", "mode" => "040000", "type" => "tree", "sha" => THIRD }
  r[TREE] = { "sha" => THIRD, "truncated" => truncated, "tree" => entries }
  docs.each { |path, body| r["#{BASE}/git/blobs/#{blob_sha(body)}"] = blob_over.fetch(path, blob_route(body)) }
  r
end

def calls
  log = File.join($gh_dir, "calls.log")
  File.exist?(log) ? File.readlines(log).map { |l| JSON.parse(l) } : []
end

Result = Struct.new(:code, :json, :out, :err, :dir)
$out_count = 0
# 期待した JSON の形かも毎回見る。exit 2 では stdout が空で stderr に理由がある。--out の親が directory なら、実行の前後で
# 中身を比べ、exit 0 で --out が増えた以外に、増えた物も減った物も無いことを見る (watch: false は親を差し替える case)。
def run(repo, with: {}, out: nil, env: {}, args: nil, watch: true, umask: nil)
  File.write(File.join($gh_dir, "routes.json"), JSON.generate(with))
  FileUtils.rm_f(File.join($gh_dir, "calls.log"))
  $out_count += 1
  holder = File.join($tmp, "out#{$out_count}")
  FileUtils.mkdir_p(holder)
  out ||= File.join(holder, "docs")
  parent = args ? holder : File.expand_path(File.dirname(out), repo) # 相対の --out は、子の cwd (repo) が基準
  before = watch && File.directory?(parent) ? Dir.children(parent) : nil
  options = umask ? { chdir: repo, umask: umask } : { chdir: repo }
  stdout, stderr, st = Open3.capture3(GH_ENV.merge(env), "ruby", $script, *(args || ["--out", out]), **options)
  json = JSON.parse(stdout) rescue nil
  if before
    after = File.directory?(parent) ? Dir.children(parent) : []
    added = after - before - (st.exitstatus.zero? ? [File.basename(out)] : [])
    removed = before - after
    unless added.empty? && removed.empty?
      $failures << "run #{$out_count}: --out の親で増えた #{added.inspect}、減った #{removed.inspect}"
    end
  end
  Result.new(st.exitstatus, json, stdout, stderr, out)
end

KEYS = %w[schema_version status reason catalog files].freeze
def not_applicable?(r)
  r.code == 3 && r.json && r.json.keys == KEYS && r.json["status"] == "not_applicable" && r.json["reason"].is_a?(String) &&
    r.json["catalog"].nil? && r.json["files"] == [] && !File.exist?(r.dir)
end

def unavailable?(r, reason = nil)
  r.code == 1 && r.json && r.json.keys == KEYS && r.json["status"] == "unavailable" && r.json["files"] == [] &&
    r.json["reason"].is_a?(String) && (reason.nil? || r.json["reason"].include?(reason)) && !File.exist?(r.dir)
end

def ready?(r, version = "v0.2.0", names = WANT)
  r.code == 0 && r.json && r.json.keys == KEYS && r.json["status"] == "ready" && r.json["reason"].nil? &&
    r.json["catalog"] == { "repo" => "kosako/engineering-catalog", "version" => version, "commit" => PIN } &&
    r.json["files"].map { |f| f["name"] } == names &&
    Dir.children(r.dir).sort == (names + ["manifest.json"]).sort &&
    JSON.parse(File.read(File.join(r.dir, "manifest.json"))) == r.json
end

def error?(r, word)
  r.code == 2 && r.out.empty? && r.err.lines.size == 1 && r.err.include?(word) && !r.err.include?("想定外")
end

good = ci_repo("actions/checkout@#{OTHER} # v7", "#{PART}@#{PIN} # v9.9.9")

# ---- 対象の判定 (C01〜C04) ----
r = run(good, with: routes)
first = ready?(r)
check("C12 採用した版の README と quality / testing だけを置く", first)
check("C12 中身は byte のまま", first && DOCS.all? do |path, body|
  name = File.basename(path)
  !WANT.include?(name) || File.dirname(path) != "docs/requirements" || File.binread(File.join(r.dir, name)) == body.b
end)
check("C12 files の hash と大きさ", first && r.json["files"].all? do |f|
  body = DOCS.fetch("docs/requirements/#{f['name']}")
  f == { "name" => f["name"], "sha" => blob_sha(body), "size" => body.bytesize }
end)
check("C12 directory は自分だけが読める", first && format("%o", File.stat(r.dir).mode & 0o777) == "700")
check("C18 GET だけを github.com に送る", !calls.empty? && calls.all? do |c|
  c["args"].size == 6 && c["args"][0..4] == ["api", "--hostname", "github.com", "--method", "GET"] &&
    c["args"][5].start_with?("repos/kosako/engineering-catalog/")
end)
check("C18 GH_REPO を渡さない", calls.none? { |c| c["gh_repo"] })

none = make_repo("README.md" => "x\n")
FileUtils.mkdir_p(File.join(none, ".github/workflows"))
File.write(File.join(none, C::CI_FILE), ci("#{PART}@#{PIN}"))
r = run(none, with: routes)
check("C01 HEAD に ci.yml が無ければ対象外", not_applicable?(r))
check("C01 API を呼ばない", calls.empty?)
File.write(File.join(good, C::CI_FILE), ci("#{PART}@#{OTHER}"))
check("C01 作業ツリーの pin を使わない", ready?(run(good, with: routes)))
git!(good, "checkout", "-q", "--", C::CI_FILE)
check("C01 subdirectory から起動しても HEAD の root を読む", begin
  FileUtils.mkdir_p(File.join(good, "sub"))
  ready?(run(File.join(good, "sub"), with: routes))
end)
replaced = ci_repo("#{PART}@#{PIN}")
original = git!(replaced, "rev-parse", "HEAD:#{C::CI_FILE}").strip
substitute = git!(replaced, "hash-object", "-w", "--stdin", stdin: ci("#{PART}@#{OTHER}")).strip
git!(replaced, "replace", original, substitute)
check("C01 replace の ref で、HEAD の ci.yml を差し替えない", ready?(run(replaced, with: routes)))

elsewhere = make_repo(
  C::CI_FILE => "# #{PART}@#{PIN}\non: push\njobs:\n  a:\n    uses: #{PART}@#{PIN}\n  b:\n    runs-on: x\n    steps:\n" \
                "      - run: echo #{PART}@#{PIN}\n      - name: #{PART}@#{PIN}\n      - uses: kosako/engineering-catalog@#{PIN}\n" \
                "      - uses: other/engineering-catalog/actions/x@#{PIN}\n      - uses: ./actions/x\n",
  ".github/workflows/other.yml" => ci("#{PART}@#{PIN}")
)
check("C02 step の uses でないものと、別の workflow は数えない", not_applicable?(run(elsewhere, with: routes)))
check("C02 API を呼ばない", calls.empty?)

mention = "#{PART}@#{PIN}"
broken = {
  "重なった key" => ci(mention) + "name: again\n",
  "明示の tag" => ci(mention).sub("name: CI", "name: !!str CI"),
  "merge key" => ci(mention) + "    <<: {}\n",
  "merge key で key を足す" => "on: push\nbase: &b\n  uses: #{mention}\njobs:\n  test:\n    runs-on: x\n    steps:\n      - <<: *b\n",
  "書き方が違って同じ値になる key (on と true)" => ci(mention) + "true: x\n",
  "同じ書き方で別の値になる key (1 と \"1\")" => ci(mention) + "1: a\n\"1\": b\n",
  "複数の文書" => ci(mention) + "---\na: 1\n",
  "深い入れ子" => ci(mention) + "deep: #{'[' * 70}#{']' * 70}\n",
  "構文の誤り" => ci(mention) + "bad: [\n",
  "jobs が mapping でない" => "jobs: [1]\n# #{mention}\n",
  "job が mapping でない" => ci(mention) + "  other: 1\n",
  "steps が配列でない" => ci(mention) + "  other:\n    steps: {}\n",
  "steps が null の job (別の job は正しい)" => ci(mention) + "  other:\n    runs-on: x\n    steps:\n",
  "step が mapping でない" => ci(mention) + "      - text\n",
  "uses が文字列でない" => ci(mention) + "      - uses: 1\n",
  "大文字の owner" => "bad: [\n# KOSAKO/Engineering-Catalog/actions/x\n",
  "UTF-8 でない" => ci(mention).b + "# \xff\n".b,
}
broken.each do |label, text|
  r = run(make_repo(C::CI_FILE => text), with: routes)
  check("C03 #{label}: 部品の名前があれば比べない", unavailable?(r, "ci.yml を読めない"))
  check("C03 #{label}: API を呼ばない", calls.empty?)
end
check("C04 読めない YAML でも、部品の名前が無ければ対象外", not_applicable?(run(make_repo(C::CI_FILE => "bad: [\n"), with: routes)))
check("C04 形の崩れた workflow でも、部品の名前が無ければ対象外", not_applicable?(run(make_repo(C::CI_FILE => "jobs: 1\n"), with: routes)))
check("C04 部品を呼ばない普通の workflow は対象外", not_applicable?(run(ci_repo("actions/checkout@#{PIN}"), with: routes)))

linked = make_repo("real.yml" => ci(mention), C::CI_FILE => { symlink: "../../real.yml" })
check("C03 symlink の ci.yml は読まない", unavailable?(run(linked, with: routes), "通常の file でない"))
big = make_repo(C::CI_FILE => ci(mention) + "# #{'x' * C::MAX_CI_BYTES}\n")
check("C03 大きすぎる ci.yml は読まない", unavailable?(run(big, with: routes), "大きすぎる"))
anchors = make_repo(C::CI_FILE => "on: push\njobs:\n  a:\n    steps: &s\n      - uses: #{mention}\n  b:\n    steps: *s\n")
check("C05 anchor と alias は読む", ready?(run(anchors, with: routes)))
wide_jobs = (1..C::MAX_DEPTH + 10).map { |i| "  j#{i}:\n    runs-on: x\n    steps:\n      - uses: actions/checkout@#{OTHER}\n" }
wide = make_repo(C::CI_FILE => "on: push\njobs:\n#{wide_jobs.join}  last:\n    runs-on: x\n    steps:\n      - uses: #{mention}\n")
check("C05 広くて浅い workflow は読む (数えるのは入れ子の深さだけ)", ready?(run(wide, with: routes)))
# alias で同じ step を何度も指しても、長い uses を alias の数だけ読み直さない (直す前は 3,000 個で約 3 秒、30,000 個で
# 約 30 秒かかった。直した後は 30,000 個で 0.1 秒に満たない)。
long_call = "kosako/engineering-catalog/actions/#{'a' * 200_000}@#{PIN}"
aliased = make_repo(C::CI_FILE => "on: push\njobs:\n  a:\n    runs-on: x\n    steps:\n      - &s\n        uses: #{long_call}\n" +
                                  ("      - *s\n" * 30_000))
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
r = run(aliased, with: routes)
took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
check("C05 同じ step を指す alias が多くても、長い uses を 1 回だけ読む (#{took.round(1)}s)", ready?(r) && took < 10)
# 別々の step が、alias で同じ uses の文字列を指すときも同じ。
aliased_uses = make_repo(C::CI_FILE => "on: push\njobs:\n  a:\n    runs-on: x\n    steps:\n      - uses: &u #{long_call}\n" +
                                       ("      - uses: *u\n" * 30_000))
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
r = run(aliased_uses, with: routes)
took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
check("C05 別々の step が alias で同じ uses を指しても、1 回だけ読む (#{took.round(1)}s)", ready?(r) && took < 10)

# ---- pin と版 (C05〜C11) ----
twice = make_repo(C::CI_FILE => ci(mention, "KoSaKo/Engineering-Catalog/actions/other/nested@#{PIN}"),
                  ".copier-answers.yml" => "_commit: v0.3.0\n")
check("C05 同じ SHA の 2 つの部品", ready?(run(twice, with: routes(tags: [tag("v0.3.0", OTHER), tag("v0.2.0", PIN)]))))

{
  "版の名前" => "#{PART}@v0.2.0", "短い SHA" => "#{PART}@#{PIN[0, 12]}", "大文字の SHA" => "#{PART}@#{PIN.upcase}",
  "長い SHA" => "#{PART}@#{PIN}a", "後ろの空白" => "\"#{PART}@#{PIN} \"", "前の空白" => "\" #{PART}@#{PIN}\"",
  "後ろの改行" => "\"#{PART}@#{PIN}\\n\"", "@ が無い" => PART, "@ が 2 つ" => "#{PART}@#{PIN}@#{PIN}",
  "部品の名前が無い" => "kosako/engineering-catalog/actions/@#{PIN}", ".. を含む" => "kosako/engineering-catalog/actions/../x@#{PIN}",
}.each do |label, uses|
  r = run(ci_repo(uses), with: routes)
  check("C06 #{label}", unavailable?(r, "40 桁の SHA"))
  check("C06 #{label}: API を呼ばない", calls.empty?)
  check("C06 #{label}: 正しい呼び出しが別にあっても比べない", unavailable?(run(ci_repo(mention, uses), with: routes), "40 桁の SHA"))
end
both = routes(tags: [tag("v0.1.0", OTHER), tag("v0.2.0", PIN)])
check("C07 pin が違う 2 つの部品", unavailable?(run(ci_repo(mention, "#{PART}@#{OTHER}"), with: both), "1 つに決まらない"))

filler = (1..99).map { |i| tag("x#{i}", OTHER) }
paged = routes(tags: filler + [tag("v0.9.0", PIN)]).merge(tag_page(2) => [tag("v0.10.0", PIN), tag("v1.0.0", OTHER)])
check("C08 最後の page まで読み、数で一番新しい版を選ぶ", ready?(run(good, with: paged), "v0.10.0"))
check("C08 同じ page の中でも数で比べる",
      ready?(run(good, with: routes(tags: [tag("v0.10.0", PIN), tag("v0.9.9", PIN)])), "v0.10.0"))
check("C08 桁数で版を除かない",
      ready?(run(good, with: routes(tags: [tag("v999999.0.0", PIN), tag("v1000000.0.0", PIN)])), "v1000000.0.0"))
check("C09 形の外れた tag だけなら比べない",
      unavailable?(run(good, with: routes(tags: %w[v0.2 0.2.0 v0.2.0-rc1 v00.2.0 v0.02.0 latest].map { |n| tag(n, PIN) } +
                                                 [tag("v0.3.0", OTHER)])), "版の tag が無い"))
check("C09 tag が 1 つも無ければ比べない", unavailable?(run(good, with: routes(tags: [])), "版の tag が無い"))
cut = routes(tags: filler + [tag("v0.2.0", PIN)])
check("C11 後の page を読めなければ、途中の一致を使わない", unavailable?(run(good, with: cut), "tag の一覧を読めない"))
endless = routes(tags: filler + [tag("v0.2.0", PIN)])
(2..12).each { |n| endless[tag_page(n)] = filler + [tag("y#{n}", OTHER)] }
check("C11 page の上限を超えたら比べない", unavailable?(run(good, with: endless), "page の上限"))
check("C11 上限より先の page は読まない", calls.size == C::MAX_TAG_PAGES)
{
  "配列でない" => { "name" => "v0.2.0" }, "commit が無い" => [tag("v0.2.0", PIN), { "name" => "v0.3.0" }],
  "SHA の形が違う" => [tag("v0.2.0", PIN), tag("v0.3.0", "abc")], "名前が無い" => [tag("v0.2.0", PIN), tag(nil, OTHER)],
  "JSON でない" => { "raw" => "<html>" }, "gh の失敗" => { "raw" => JSON.generate([tag("v0.2.0", PIN)]), "exit" => 1 },
  "UTF-8 でない" => { "raw64" => [JSON.generate([tag("v0.2.0", PIN), tag("x", OTHER)]).b.sub('"x"', "\"x\xff\"".b)].pack("m0") },
}.each do |label, body|
  check("C11 tag の応答: #{label}", unavailable?(run(good, with: routes.merge(tag_page(1) => body)), "tag の一覧を読めない"))
end
crowded = routes(tags: filler + [tag("v0.2.0", PIN), tag("x100", OTHER)]).merge(tag_page(2) => [])
check("C11 tag の応答: 1 page に上限より多い", unavailable?(run(good, with: crowded), "tag の一覧を読めない (応答の形)"))

# ---- 文書 (C12〜C15) ----
lint = "docs/requirements/quality.lint-format.md"
last = "docs/requirements/testing.ci-test-evidence.md"
readme = "docs/requirements/README.md"
without = ->(*paths) { DOCS.reject { |k, _| paths.include?(k) } }
many = ->(n) { (1..n).map { |i| ["docs/requirements/quality.r#{i}.md", "r#{i}\n"] }.to_h.merge(readme => "# 要求\n") }
full = "x" * C::MAX_DOC_BYTES
r = run(good, with: routes(docs: without.call(readme)))
check("C13 README が無い", unavailable?(r, "そろっていない"))
check("C13 版が決まった後の失敗では、版を出す", r.json.is_a?(Hash) && r.json["catalog"].is_a?(Hash) && r.json["catalog"]["version"] == "v0.2.0")
check("C13 要求が 0 件", unavailable?(run(good, with: routes(docs: without.call(lint, last))), "そろっていない"))
check("C13 要求の数の上限ちょうどは通す", run(good, with: routes(docs: many.call(C::MAX_REQUIREMENTS))).code == 0)
check("C13 要求の数の上限を超える", unavailable?(run(good, with: routes(docs: many.call(C::MAX_REQUIREMENTS + 1))), "そろっていない"))
check("C13 大きさの上限ちょうどは通す", ready?(run(good, with: routes(docs: DOCS.merge(lint => full)))))
check("C13 大きさの上限を超える", unavailable?(run(good, with: routes(docs: DOCS.merge(lint => full + "x"))), "決まりの外"))
heavy = (1..8).map { |i| ["docs/requirements/quality.h#{i}.md", full.sub("x", i.to_s)] }.to_h.merge(readme => "# 要求\n")
check("C13 合計の上限を超える", unavailable?(run(good, with: routes(docs: heavy)), "決まりの外"))
check("C13 空の文書", unavailable?(run(good, with: routes(docs: DOCS.merge(lint => ""))), "決まりの外"))
{
  "symlink" => { "mode" => "120000" }, "submodule" => { "type" => "commit", "mode" => "160000" },
  "directory" => { "type" => "tree", "mode" => "040000" }, "大きさが無い" => { "size" => nil },
}.each do |label, over|
  [lint, readme].each do |path|
    check("C13 #{File.basename(path)} が#{label}", unavailable?(run(good, with: routes(entry_over: { path => over })), "決まりの外"))
  end
end
%w[quality.Upper.md quality.under_score.md quality..md testing.a.b.md quality.md testing.md].each do |name|
  check("C13 候補の名前 #{name} が形の外なら、飛ばさずに止める",
        unavailable?(run(good, with: routes(docs: DOCS.merge("docs/requirements/#{name}" => "x\n"))), "決まりの外"))
end
extra = DOCS.merge("docs/requirements/Quality.x.md" => "x\n", "docs/requirements/quality.notes.txt" => "x\n",
                   "docs/requirements/CI_Odd.md" => "x\n", "docs/requirements/aquality.x.md" => "x\n")
check("C12 候補でない名前は、形が外れていても見ない", ready?(run(good, with: routes(docs: extra))))
newer = DOCS.merge("docs/requirements/quality.type-check.md" => "# type\n")
check("C12 その版にある要求は全部置く", ready?(run(good, with: routes(docs: newer)), "v0.2.0", WANT.dup.insert(2, "quality.type-check.md")))

check("C14 途中で切れた tree", unavailable?(run(good, with: routes(truncated: true)), "file の一覧を読めない"))
{
  "truncated が無い" => ->(t) { t.delete("truncated") }, "tree が配列でない" => ->(t) { t["tree"] = {} },
  "形の外れた entry" => ->(t) { t["tree"] << "x" }, "SHA の外れた entry" => ->(t) { t["tree"][3]["sha"] = "x" },
  "path が文字列でない entry" => ->(t) { t["tree"][3]["path"] = 1 },
  "知らない type" => ->(t) { t["tree"][3]["type"] = "link" }, "path の重なり" => ->(t) { t["tree"] << t["tree"][1].dup },
  "空の区間で同じ file を指す path" => ->(t) { t["tree"] << t["tree"][1].merge("path" => "docs/requirements//quality.lint-format.md") },
  ". の区間を含む path" => ->(t) { t["tree"] << t["tree"][1].merge("path" => "docs/requirements/./quality.lint-format.md") },
  "NUL を含む path" => ->(t) { t["tree"][1]["path"] = "docs/requirements/quality.a\u0000.md" },
}.each do |label, change|
  bad = JSON.parse(JSON.generate(routes))
  change.call(bad[TREE])
  check("C14 #{label}", unavailable?(run(good, with: bad), "file の一覧を読めない"))
end
check("C14 tree を読めない", unavailable?(run(good, with: routes.reject { |k, _| k == TREE }), "file の一覧を読めない"))

body = DOCS.fetch(last)
{
  "hash が違う (大きさは同じ)" => blob_route(body.sub("t", "T")), "大きさが違う" => blob_route("#{body}x"),
  "base64 でない encoding" => blob_route(body).merge("encoding" => "none"), "壊れた base64" => blob_route(body).merge("content" => "@@@@"),
  "content が無い" => { "encoding" => "base64" }, "gh の失敗" => { "raw" => "", "exit" => 1 },
}.each do |label, response|
  r = run(good, with: routes(blob_over: { last => response }))
  check("C15 最後の文書: #{label}", unavailable?(r, "要求の文書を読めない"))
  check("C15 #{label}: 先の文書は取れている (最後で止まった)", calls.size == 5)
end
r = run(good, with: routes(blob_over: { last => blob_route(body).merge("content" => "@@@@") }))
check("C15 壊れた base64 は、hash の前に応答の形で止める", unavailable?(r, "要求の文書を読めない (応答の形)"))
r = run(good, with: routes(entry_over: { last => { "size" => body.bytesize - 1 } }))
check("C15 tree の大きさと中身の大きさが違う (hash は同じ)", unavailable?(r, "要求の文書を読めない (hash が違う)"))
binary = "# \xff\n".b
check("C15 UTF-8 でない文書", unavailable?(run(good, with: routes(docs: DOCS.merge(last => binary))), "UTF-8 でない"))

# ---- 呼び方と環境 (C16、C17) ----
plain_file = File.join($tmp, "plain-file")
File.write(plain_file, "x\n")
{
  "相対 path" => "docs", "親が無い" => File.join($tmp, "no-such", "docs"), "repo の中" => File.join(good, "docs"),
  "repo の root そのもの" => good, ".git の中" => File.join(good, ".git", "docs"), "末尾の /" => File.join($tmp, "docs/"),
  "最後が .." => File.join($tmp, "a", ".."), "親が repo の外の file" => File.join(plain_file, "docs"),
}.each do |label, path|
  r = run(good, with: routes, out: path)
  check("C16 --out が#{label}", error?(r, "--out"))
  check("C16 --out が#{label}: API を呼ばない", calls.empty?)
end
existing = File.join($tmp, "existing")
FileUtils.mkdir_p(existing)
check("C16 空でも、もうある directory は使わない", error?(run(good, with: routes, out: existing), "もうあります") && Dir.empty?(existing))
linked_tree = File.join($tmp, "linked-tree")
git!(good, "worktree", "add", "-q", "--detach", "--no-checkout", linked_tree)
r = run(linked_tree, with: routes, out: File.join(good, ".git", "docs"))
check("C16 linked worktree から、共有の .git の中", error?(r, "repo の外") && calls.empty?)
# 名前が CR で終わる作業ツリーと、CR の無い名前の兄弟がある。git の出力の LF だけを外し、作業ツリーの中を repo の外と読み違えない。
FileUtils.mkdir_p(File.join($tmp, "cr-repo"))
cr_repo = make_repo({ C::CI_FILE => ci("#{PART}@#{PIN}") }, "cr-repo\r")
r = run(cr_repo, with: routes, out: File.join(cr_repo, "docs"))
check("C16 名前が CR で終わる作業ツリーの中", error?(r, "repo の外") && calls.empty? && !File.exist?(File.join(cr_repo, "docs")))
File.symlink(good, File.join($tmp, "link-in"))
check("C16 symlink で repo の中を指す親", error?(run(good, with: routes, out: File.join($tmp, "link-in", "docs")), "repo の外"))
File.symlink(File.join($tmp, "nowhere"), File.join($tmp, "dangling"))
check("C16 行き先の無い symlink も、ある物として扱う", error?(run(good, with: routes, out: File.join($tmp, "dangling")), "もうあります"))
swapdir = File.join($tmp, "swap")
FileUtils.mkdir_p(swapdir)
good_before = Dir.children(good).sort
swapping = routes.merge(tag_page(1) => { "raw" => JSON.generate([tag("v0.1.0", OTHER), tag("v0.2.0", PIN)]), "swap" => [swapdir, good] })
r = run(good, with: swapping, out: File.join(swapdir, "docs"), watch: false)
check("C16 API を待つ間に親の path が repo に差し替わっても、差し替え先に書かない",
      error?(r, "途中で変わりました") && Dir.children(good).sort == good_before && Dir.children("#{swapdir}.moved").empty?)

tag_json = JSON.generate([tag("v0.1.0", OTHER), tag("v0.2.0", PIN)])
r = run(good, with: routes, umask: 0o400)
modes = begin # 一覧を読めない (権限が欠けた) ときは、check の失敗にする
  r.code.zero? ? [File.stat(r.dir).mode & 0o777] + Dir.children(r.dir).map { |n| File.stat(File.join(r.dir, n)).mode & 0o777 } : []
rescue SystemCallError
  []
end
check("C12 umask によらず、directory は 0700、文書は 0600 (#{modes.map { |m| format('%o', m) }.join(' ')})",
      modes.first == 0o700 && modes.size == WANT.size + 2 && modes.drop(1).all? { |m| m == 0o600 })
eexist = File.join($tmp, "eexist")
FileUtils.mkdir_p(eexist)
FileUtils.rm_f(File.join($gh_dir, "made.ino"))
r = run(good, with: routes.merge(tag_page(1) => { "raw" => tag_json, "mkdir_out" => File.join(eexist, "docs") }),
        out: File.join(eexist, "docs"), watch: false)
made = (File.read(File.join($gh_dir, "made.ino")).to_i rescue 0)
check("C16 API を待つ間に --out の名前が現れたら、置き換えずに止め、一時の directory も残さない",
      error?(r, "途中で現れました") && Dir.children(eexist) == ["docs"] && Dir.empty?(File.join(eexist, "docs")) &&
        File.stat(File.join(eexist, "docs")).ino == made)
first_target = File.join($tmp, "link-a")
second_target = File.join($tmp, "link-b")
FileUtils.mkdir_p([first_target, second_target])
parent_link = File.join($tmp, "parent-link")
File.symlink(first_target, parent_link)
r = run(good, with: routes.merge(tag_page(1) => { "raw" => tag_json, "repoint" => [parent_link, second_target] }),
        out: File.join(parent_link, "docs"), watch: false)
check("C16 親が symlink で、API を待つ間に張り替えられたら、どちらにも書かない",
      error?(r, "途中で変わりました") && Dir.children(first_target).empty? && Dir.children(second_target).empty?)
movedir = File.join($tmp, "move")
FileUtils.mkdir_p(movedir)
moved = File.join(good, "moved-parent")
r = run(good, with: routes.merge(tag_page(1) => { "raw" => tag_json, "move_into" => [movedir, moved] }),
        out: File.join(movedir, "docs"), watch: false)
check("C16 API を待つ間に親の directory そのものが repo の中へ動いたら、書かない",
      error?(r, "repo の外") && Dir.children(moved).empty?)
FileUtils.rm_f(movedir)
FileUtils.rm_rf(moved)
gonedir = File.join($tmp, "gone")
FileUtils.mkdir_p(gonedir)
r = run(good, with: routes.merge(tag_page(1) => { "raw" => tag_json, "remove" => gonedir }), out: File.join(gonedir, "docs"),
        watch: false)
check("C16 API を待つ間に親が消えたら、書けないとして exit 2", error?(r, "書けません") && !File.exist?(gonedir))

# 読み手が stdout を閉じていたら、作った --out を消して exit 2 (Ruby 3.x でも signal で終わらない)。
closed = File.join($tmp, "closed-stdout")
FileUtils.mkdir_p(closed)
File.write(File.join($gh_dir, "routes.json"), JSON.generate(routes))
reader_end, writer_end = IO.pipe
reader_end.close
err_path = File.join($tmp, "closed-stdout.err")
pid = Process.spawn(GH_ENV, "ruby", $script, "--out", File.join(closed, "docs"), chdir: good, out: writer_end, err: err_path)
writer_end.close
_, status = Process.wait2(pid)
check("C16 stdout に書けなければ、作った --out を消して exit 2 (#{status.inspect})",
      status.exitstatus == 2 && Dir.children(closed).empty? && File.read(err_path).include?("stdout に書けません"))

locked = File.join($tmp, "locked")
FileUtils.mkdir_p(locked)
File.chmod(0o500, locked)
unless Process.uid.zero?
  check("C16 書けない親", error?(run(good, with: routes, out: File.join(locked, "docs")), "書けません"))
end
File.chmod(0o700, locked)
[[], ["--out"], ["--out", "/x", "--force"], ["/x"], ["--since", "/x"]].each do |args|
  check("C16 引数 #{args.inspect}", error?(run(good, with: routes, args: args), "usage:"))
end
check("--help", run(good, args: ["--help"]).then { |x| x.code.zero? && x.out.start_with?("usage:") })

C::GIT_REPO_ENV.each do |key|
  r = run(good, with: routes, env: { key => File.join(good, ".git") })
  check("C17 #{key} の継承", error?(r, key) && r.err.lines.size == 1 && calls.empty?)
end
plain = File.join($tmp, "plain")
FileUtils.mkdir_p(plain)
check("C17 git repo の外", error?(run(plain, with: routes, env: { "GIT_CEILING_DIRECTORIES" => $tmp }), "git rev-parse"))
empty = File.join($tmp, "empty")
FileUtils.mkdir_p(empty)
git!(empty, "init", "-q")
check("C17 commit の無い repo", error?(run(empty, with: routes), "git rev-parse"))

# ---- 想定外の例外 (main を直接呼ぶ) ----
# Ruby の既定の exit 1 は unavailable と同じ値なので、想定外の失敗は exit 2 にする。
original_run = C.method(:run)
[RuntimeError.new("boom"), SystemStackError.new("deep")].each do |error|
  C.define_singleton_method(:run) { |*| raise error }
  out_io = StringIO.new
  err_io = StringIO.new
  saved_out, saved_err = $stdout, $stderr
  begin
    $stdout, $stderr = out_io, err_io
    code = C.main(["--out", File.join($tmp, "unexpected", "docs")])
  rescue Exception => e # SystemStackError も受けて、check の失敗として記録する
    code = "main の外へ #{e.class}"
  ensure
    $stdout, $stderr = saved_out, saved_err
    C.define_singleton_method(:run, original_run)
  end
  check("想定外の #{error.class} は exit 2", code == 2 && out_io.string.empty? && err_io.string.include?("想定外の失敗です (#{error.class})"))
end

# ---- gh の上限と、書き込みの途中の失敗 (GitHubApi と run を直接使う) ----
# $thread_countdown 回目の Thread.new を失敗させる (gh が起動して pid を書くのを待ってから)。
module FailingThread
  def new(*args, &block)
    if $thread_countdown
      $thread_countdown -= 1
      if $thread_countdown.zero?
        $thread_countdown = nil
        limit = Time.now + 5
        # 空のうちに止めると、pid を読めないまま残る
        sleep 0.02 until File.size?(File.join($gh_dir, "gh.pid")) || Time.now > limit
        raise ThreadError, "test"
      end
    end
    super
  end
end
Thread.singleton_class.prepend(FailingThread)

# $fail_write で文書の書き込みを、$fail_rename で rename を失敗させる。$compete なら、rename の直前に、行き先が無ければ
# 別の process の代わりに空の directory を作る ($competitor にその実体を残す)。
module FailingFile
  def binwrite(*args)
    raise Errno::EACCES, "test" if $fail_write
    raise "test" if $fail_write_unexpected
    raise SystemStackError, "test" if $fail_write_stack

    super
  end

  def rename(from, to)
    raise Errno::EACCES, "test" if $fail_rename

    if $compete && !File.exist?(to) && !File.symlink?(to)
      Dir.mkdir(to)
      $competitor = File.lstat(to)
    end
    $claimed_mode = File.lstat(to).mode & 0o777 if $compete && File.directory?(to)
    result = super
    $renamed = true
    interrupt_now if $interrupt_after_rename
    result
  end

  # $lstat_after_mkdir なら、mkdir の直後の 1 回を失敗させる。$lstat_after_rename なら、rename の後の --out の lstat を
  # 失敗させ続ける。
  def lstat(name)
    if $lstat_after_mkdir && $just_made
      $just_made = false
      raise Errno::EIO, "test"
    end
    raise Errno::EIO, "test" if $lstat_after_rename && $renamed && File.basename(name.to_s) == "docs"

    super
  end
end
File.singleton_class.prepend(FailingFile)

module MarkMkdir
  def rmdir(*args)
    raise Errno::EACCES, "test" if $fail_rmdir

    result = super
    if $interrupt_in_rmdir
      $rmdir_interrupted = true
      interrupt_now
    end
    result
  end

  def mkdir(*args)
    result = super
    name = File.basename(args.first.to_s)
    $just_made = true if $lstat_after_mkdir && name == "docs" # 取った名前だけ
    interrupt_now if ($interrupt_after_claim && name == "docs") || ($interrupt_after_tmp && name.start_with?(".personal-"))
    result
  end
end
Dir.singleton_class.prepend(MarkMkdir)

# 別の thread から main の thread に割り込み (Interrupt) を送り、届くのを待つ。保留されていなければ、その場で届く。
def interrupt_now
  $interrupt_after_rename = $interrupt_after_claim = $interrupt_after_tmp = $interrupt_after_reap = false
  $interrupt_after_spawn = $interrupt_after_wait = $interrupt_in_rmdir = false
  Thread.new { Thread.main.raise(Interrupt) }.join
end

# 回収した PID と、回収した後に signal を送ったかを記録する。$interrupt_after_reap なら、回収の直後に割り込む。
module TrackProcess
  def spawn(*args)
    pid = super
    $spawned = pid if $track_reap
    interrupt_now if $interrupt_after_spawn
    pid
  end

  def wait2(*args)
    $wait2_after_over = true if $readers && $readers.any? { |t| t[:over] }
    result = super
    if $track_reap && result
      $reaped << result.first
      interrupt_now if $interrupt_after_reap
    end
    result
  end

  def wait(*args)
    pid = super
    if $track_reap && pid
      $reaped << pid
      interrupt_now if $interrupt_after_wait
    end
    pid
  end

  def kill(signal, *pids)
    $kill_after_reap = true if $track_reap && pids.any? { |pid| $reaped.include?(pid.abs) }
    super
  end
end
Process.singleton_class.prepend(TrackProcess)

# $sync_go なら、最初に上限を確かめた後に gh へ合図を送り (それまで gh は出力しない)、全部の reader と gh が終わるのを
# 待ってから戻る。確かめの後に reader が上限を超えて終わる順序を、毎回同じに起こす。
module SlowCheck
  def stop_at_limit(readers, what)
    super
    return unless $sync_go && !File.exist?($sync_go)

    $readers = readers
    File.write($sync_go, "")
    limit = Time.now + 10
    sleep 0.01 until (readers.none?(&:alive?) && File.exist?(File.join($gh_dir, "gh.exiting"))) || Time.now > limit
    $sync_timeout = true if Time.now > limit
    sleep 0.2
  end
end
C::GitHubApi.prepend(SlowCheck)

saved = ENV.to_h.slice("PATH", "FAKE_GH_DIR")
GH_ENV.each { |k, v| ENV[k] = v unless k == "GH_REPO" }
probe = lambda do |route, options = {}|
  File.write(File.join($gh_dir, "routes.json"), JSON.generate("x" => route))
  %w[gh.pid orphan.pid].each { |name| FileUtils.rm_f(File.join($gh_dir, name)) }
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  message = begin
    C::GitHubApi.new(good, **options).json("x", "読めない")
    "ok"
  rescue C::Unavailable => e
    e.message
  rescue Exception => e # 想定外の例外も、check の失敗として記録する
    "例外 #{e.class}"
  end
  [message, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
end
pid_of = ->(name) { File.read(File.join($gh_dir, name)).to_i rescue 0 }
gone = lambda do |pid|
  return false unless pid.positive? # pid の file が無い (子が起動しなかった) なら、確かめられないので失敗にする

  limit = Time.now + 3
  begin
    while Time.now < limit
      Process.kill(0, pid)
      sleep 0.05
    end
    false
  rescue Errno::ESRCH
    true
  end
end
begin
  message, took = probe.call({ "raw" => "{}", "sleep" => 30 }, seconds: 1)
  check("C15 終わらない gh を止める (#{message}, #{took.round(1)}s)", message.include?("時間の上限") && took < 10)
  message, took = probe.call({ "raw" => "{}", "orphan" => 30 }, seconds: 2)
  check("C15 子が pipe を握ったままでも止める (#{message}, #{took.round(1)}s)", message.include?("時間の上限") && took < 10)
  check("C15 その子も止める", gone.call(File.read(File.join($gh_dir, "orphan.pid")).to_i))
  check("C15 応答の大きさの上限ちょうどは通す", probe.call({ "raw" => "[#{' ' * 98}]" }, max_bytes: 100).first == "ok")
  check("C15 応答の大きさの上限を超える", probe.call({ "raw" => "[#{' ' * 99}]" }, max_bytes: 100).first.include?("大きさの上限"))
  # reader が上限で読むのをやめ、stderr も閉じて両方の reader が終わった後も、group に残った子を止める。
  message, took = probe.call({ "raw" => "x" * 70_000, "orphan" => 30, "orphan_first" => true, "close_err" => true }, max_bytes: 100, seconds: 20)
  check("C15 上限を超えた応答で reader が終わっても止める (#{message}, #{took.round(1)}s)", message.include?("大きさの上限") && took < 10)
  check("C15 上限を超えた応答の gh の子も止める", gone.call(pid_of.call("orphan.pid")))
  # 上限を少し超えた所で pipe が開いたままでも、届いた分で上限を見る (期限まで待たない)。
  message, took = probe.call({ "raw" => "x" * 101, "orphan" => 30, "orphan_first" => true }, max_bytes: 100, seconds: 6)
  check("C15 開いたままの pipe でも、届いた分で大きさの上限を見る (#{message}, #{took.round(1)}s)", message.include?("大きさの上限") && took < 4)
  check("C15 その gh の子も止める", gone.call(pid_of.call("orphan.pid")))
  # 確かめの直後に両方の reader が終わり (上限を超えた stdout と、閉じた stderr)、gh も終わる。回収の前に上限を見て、
  # どちらの pipe も持たない group の子を止める。
  FileUtils.rm_f(File.join($gh_dir, "quiet.pid"))
  $sync_go = File.join($gh_dir, "go")
  FileUtils.rm_f([$sync_go, File.join($gh_dir, "gh.exiting"), File.join($gh_dir, "gh.got-go")])
  $wait2_after_over = $sync_timeout = false
  message, took = probe.call({ "raw" => "x" * 101, "quiet_child" => 30, "wait_go" => $sync_go }, max_bytes: 100, seconds: 20)
  $sync_go = $readers = nil
  check("C15 確かめの後に reader が上限を超えて終わっても、回収の前に止める (#{message}, #{took.round(1)}s)",
        message.include?("大きさの上限") && !$wait2_after_over && !$sync_timeout && File.exist?(File.join($gh_dir, "gh.got-go")))
  check("C15 pipe を持たない group の子も止める", gone.call(pid_of.call("quiet.pid")))
  # 回収の直後 (@live を消す前) にthread から割り込まれても、回収した PID と group に signal を送らない。
  $track_reap = true
  $reaped = []
  $kill_after_reap = false
  $interrupt_after_reap = true
  message, = probe.call({ "raw" => "[]" })
  $track_reap = false
  check("C15 (前提の外、best effort) 回収の直後にthread から割り込まれても、回収した PID に signal を送らない (#{message})",
        message.include?("Interrupt") && !$reaped.empty? && !$kill_after_reap)
  # 起動の直後 (PID を覚える前) にthread から割り込まれても、gh を見失わずに止める。
  $track_reap = true
  $reaped = []
  $spawned = nil
  $interrupt_after_spawn = true
  message, = probe.call({ "raw" => "{}", "sleep" => 30 })
  $track_reap = false
  check("C15 (前提の外、best effort) 起動の直後にthread から割り込まれても、gh を止める (#{message})", message.include?("Interrupt") && gone.call($spawned.to_i))
  # 期限で止めて回収した直後 (@live を消す前) にthread から割り込まれても、回収した PID に 2 回目の signal を送らない。
  $track_reap = true
  $reaped = []
  $kill_after_reap = false
  $interrupt_after_wait = true
  message, = probe.call({ "raw" => "{}", "sleep" => 30 }, seconds: 1)
  $track_reap = false
  check("C15 (前提の外、best effort) 止めて回収した直後にthread から割り込まれても、回収した PID に signal を送らない (#{message})",
        message.include?("Interrupt") && !$reaped.empty? && !$kill_after_reap)
  # gh を起動した後に reader の thread を作れなくても、gh と group を止めて回収する。
  $thread_countdown = 2
  message, = probe.call({ "raw" => "{}", "sleep" => 30 })
  check("C15 reader を作れないときも gh を止める (#{message})", message.include?("ThreadError") && gone.call(pid_of.call("gh.pid")))
  File.write(File.join($gh_dir, "routes.json"), JSON.generate("x" => []))
  api = C::GitHubApi.new(good)
  C::MAX_API_CALLS.times { api.json("x", "読めない") rescue nil }
  message = begin
    api.json("x", "読めない")
  rescue C::Unavailable => e
    e.message
  end
  check("C15 呼び出しの数の上限", message.to_s.include?("呼び出しの上限") && api.calls == C::MAX_API_CALLS)

  # main を同じ process で呼び、書き込みの途中の失敗、rename の直前の競合、lstat の失敗、stdout の失敗を作る。
  # 返すのは [exit (想定外の例外なら文字列), stderr, --out の親, --out]。
  in_process = lambda do |label, stdout = StringIO.new|
    File.write(File.join($gh_dir, "routes.json"), JSON.generate(routes))
    holder = File.join($tmp, "in-process-#{label}")
    FileUtils.mkdir_p(holder)
    out = File.join(holder, "docs")
    err = StringIO.new
    saved_out, saved_err = $stdout, $stderr
    code = begin
      $stdout, $stderr = stdout, err
      Dir.chdir(good) { C.main(["--out", out]) }
    rescue Exception => e # 想定外の例外も、check の失敗として記録する
      "例外 #{e.class}"
    ensure
      $stdout, $stderr = saved_out, saved_err
    end
    [code, err.string, holder, out]
  end
  complete = ->(dir) { File.directory?(dir) && Dir.children(dir).sort == (WANT + ["manifest.json"]).sort }
  $fail_write = true
  code, err, holder, = in_process.call("write")
  $fail_write = false
  check("C15 文書を書く途中の失敗では、何も残さない (#{code})", code == 2 && err.include?("書けません") && Dir.children(holder).empty?)
  $fail_rename = true
  code, err, holder, = in_process.call("rename")
  $fail_rename = false
  check("C15 rename の失敗では、一時の directory も取った名前も残さない (#{code})",
        code == 2 && err.include?("書けません") && Dir.children(holder).empty?)
  # 後片付けにも失敗したら (rmdir を失敗させるので、一時の directory も取った名前も残る)、消せなかった物を stderr の 1 行に書く。
  $fail_rename = true
  $fail_rmdir = true
  code, err, holder, = in_process.call("cleanup")
  $fail_rename = false
  $fail_rmdir = false
  check("C15 後片付けに失敗したら、消せなかった物を書く (#{code})",
        code == 2 && err.lines.size == 1 && err.include?("消せなかった物: 一時の directory、取った --out の名前") &&
          Dir.children(holder).include?("docs") && Dir.children(holder).size == 2)
  # 想定外の例外で、後片付けにも失敗したときも、消せなかった物を stderr の 1 行に書く。
  $fail_write_unexpected = true
  $fail_rmdir = true
  code, err, holder, = in_process.call("unexpected")
  $fail_write_unexpected = false
  $fail_rmdir = false
  check("C15 想定外の例外でも、消せなかった物を書く (#{code})",
        code == 2 && err.lines.size == 1 && err.include?("RuntimeError") && err.include?("消せなかった物: 一時の directory") &&
          Dir.children(holder).size == 1)
  $fail_write_stack = true
  $fail_rmdir = true
  code, err, holder, = in_process.call("stack")
  $fail_write_stack = false
  $fail_rmdir = false
  check("C15 SystemStackError でも、消せなかった物を 1 行に書く (#{code}、#{err.lines.size} 行)",
        code == 2 && err.lines.size == 1 && err.include?("SystemStackError") && err.include?("消せなかった物: 一時の directory"))
  # rename に失敗した後の後片付けの途中 (一時の directory を消した直後) に thread から割り込まれても、取った名前まで消す。
  $fail_rename = true
  $interrupt_in_rmdir = true
  $rmdir_interrupted = false
  code, _, holder, = in_process.call("cleanup-interrupt")
  $fail_rename = false
  $interrupt_in_rmdir = false
  check("C15 (前提の外、best effort) 後片付けの途中で thread から割り込まれても、最後まで消す (#{code}、#{Dir.children(holder).inspect})",
        $rmdir_interrupted && code.to_s.include?("Interrupt") && Dir.children(holder).empty?)
  $compete = true
  $competitor = nil
  $claimed_mode = nil
  code, _, holder, out = in_process.call("compete")
  $compete = false
  check("C16 rename の直前に別の process が空の directory を作れない (名前を先に取る)",
        code.zero? && $competitor.nil? && Dir.children(holder) == ["docs"] && complete.call(out))
  check("C16 取った名前は自分だけが使える (#{format('%o', $claimed_mode.to_i)})", $claimed_mode == 0o700)
  $lstat_after_mkdir = true
  $just_made = false
  code, err, holder, = in_process.call("lstat-claim")
  $lstat_after_mkdir = false
  check("C15 名前を取った直後の lstat が失敗しても、取った名前を残さない (#{code})",
        code == 2 && err.include?("書けません") && Dir.children(holder).empty?)
  $lstat_after_rename = true
  $renamed = false
  code, _, holder, out = in_process.call("lstat-renamed")
  $lstat_after_rename = false
  check("C15 rename の後の lstat に頼らない (#{code})", code.zero? && Dir.children(holder) == ["docs"] && complete.call(out))
  { "tmp" => "一時の directory を作った", "claim" => "名前を取った", "rename" => "rename した" }.each do |key, label|
    $interrupt_after_tmp = key == "tmp"
    $interrupt_after_claim = key == "claim"
    $interrupt_after_rename = key == "rename"
    code, _, holder, = in_process.call("interrupt-#{key}")
    $interrupt_after_tmp = $interrupt_after_claim = $interrupt_after_rename = false
    check("C15 (前提の外、best effort) #{label}直後にthread から割り込まれても、作った物を残さない (#{code}、#{Dir.children(holder).inspect})",
          code.to_s.include?("Interrupt") && Dir.children(holder).empty?)
  end
  # stdout に書く直前に、親の directory が repo の外の別の名前へ動く。親の path から入り直さずに、作った --out を消す。
  breaking = Object.new
  breaking.define_singleton_method(:write) { |*| raise Errno::EPIPE }
  breaking.define_singleton_method(:flush) { breaking } # 子を起動する前の flush
  breaking.define_singleton_method(:syswrite) do |_data|
    File.rename($breaking_holder, "#{$breaking_holder}.away")
    raise Errno::EPIPE
  end
  $breaking_holder = File.join($tmp, "in-process-stdout")
  code, err, = in_process.call("stdout", breaking)
  check("C16 stdout の失敗の前に親が動いても、作った --out を消す (#{code})",
        code == 2 && err.include?("stdout に書けません") && Dir.children("#{$breaking_holder}.away").empty?)
  ENV["PATH"] = "/nonexistent"
  check("C15 gh が無い", probe.call([]).first.include?("gh を起動できない"))
ensure
  saved.each { |k, v| ENV[k] = v }
end

if $failures.empty?
  puts "ok: catalog-requirements"
else
  $failures.each { |l| warn "FAIL: #{l}" }
  exit 1
end
RUBY
