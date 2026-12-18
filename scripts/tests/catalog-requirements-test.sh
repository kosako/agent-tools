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
def make_repo(files)
  $repo_count += 1
  dir = File.join($tmp, "repo#{$repo_count}")
  FileUtils.mkdir_p(dir)
  git!(dir, "init", "-q")
  git!(dir, "config", "user.email", "t@example.invalid")
  git!(dir, "config", "user.name", "t")
  files.each do |rel, body|
    target = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(target))
    body.is_a?(Hash) ? File.symlink(body.fetch(:symlink), target) : File.binwrite(target, body)
  end
  git!(dir, "add", "-A")
  git!(dir, "-c", "commit.gpgsign=false", "commit", "-q", "--no-verify", "--allow-empty", "-m", "fixture")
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
    sleep route["sleep"] if route["sleep"]
    print(route.key?("raw64") ? route["raw64"].unpack1("m0") : route["raw"])
    if route["orphan"]
      $stdout.flush
      child = Process.spawn("sleep", route["orphan"].to_s)
      File.write(File.join(dir, "orphan.pid"), child.to_s)
      Process.detach(child)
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
# 期待した JSON の形かも毎回見る。exit 2 では stdout が空で stderr に理由がある。
def run(repo, with: {}, out: nil, env: {}, args: nil)
  File.write(File.join($gh_dir, "routes.json"), JSON.generate(with))
  FileUtils.rm_f(File.join($gh_dir, "calls.log"))
  $out_count += 1
  holder = File.join($tmp, "out#{$out_count}")
  FileUtils.mkdir_p(holder)
  out ||= File.join(holder, "docs")
  stdout, stderr, st = Open3.capture3(GH_ENV.merge(env), "ruby", $script, *(args || ["--out", out]), chdir: repo)
  json = JSON.parse(stdout) rescue nil
  leftovers = Dir.children(holder) - (st.exitstatus.zero? ? ["docs"] : [])
  $failures << "run #{$out_count}: 途中の file が残る #{leftovers.inspect}" unless leftovers.empty?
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
  r.code == 2 && r.out.empty? && r.err.include?(word) && !r.err.include?("想定外")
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
%w[quality.Upper.md quality.under_score.md quality..md testing.a.b.md].each do |name|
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
File.symlink(good, File.join($tmp, "link-in"))
check("C16 symlink で repo の中を指す親", error?(run(good, with: routes, out: File.join($tmp, "link-in", "docs")), "repo の外"))
File.symlink(File.join($tmp, "nowhere"), File.join($tmp, "dangling"))
check("C16 行き先の無い symlink も、ある物として扱う", error?(run(good, with: routes, out: File.join($tmp, "dangling")), "もうあります"))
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

# ---- gh の上限 (GitHubApi を直接使う) ----
saved = ENV.to_h.slice("PATH", "FAKE_GH_DIR")
GH_ENV.each { |k, v| ENV[k] = v unless k == "GH_REPO" }
probe = lambda do |route, options = {}|
  File.write(File.join($gh_dir, "routes.json"), JSON.generate("x" => route))
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  message = begin
    C::GitHubApi.new(good, **options).json("x", "読めない")
    "ok"
  rescue C::Unavailable => e
    e.message
  end
  [message, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
end
gone = lambda do |pid|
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
  api = C::GitHubApi.new(good)
  C::MAX_API_CALLS.times { api.json("x", "読めない") rescue nil }
  message = begin
    api.json("x", "読めない")
  rescue C::Unavailable => e
    e.message
  end
  check("C15 呼び出しの数の上限", message.to_s.include?("呼び出しの上限") && api.calls == C::MAX_API_CALLS)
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
