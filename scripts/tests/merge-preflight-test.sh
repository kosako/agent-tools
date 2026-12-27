#!/bin/sh
# personal-merge-preflight.rb の self-test (#662)。
# 決まった行の形と repo-baseline.json の読み方が、隣の script (personal-work-marker-check・personal-repo-baseline・
# personal-dependabot-pin-check) と同じであることを require して固定し、判定の全体は PATH 上の fake gh (endpoint ごとに
# 応答を返し、それ以外は失敗) と、routing preflight の stub で確かめる (実 gh / network には触れない)。結果の形の検査は
# 本物の personal-work-marker-check を同じ directory に置いて使う。コメントの本文と gh の stderr を出力に出さないことは
# canary で確かめる。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src="$repo_root/shared/scripts/personal-merge-preflight.rb"
marker_src="$repo_root/shared/scripts/personal-work-marker-check.rb"
[ -f "$src" ] || fail "missing $src"
[ -x "$src" ] || fail "not executable: $src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ruby -r"$script_dir/lib/check_helper" -rjson -ropen3 -rfileutils - "$src" "$repo_root" "$tmp" <<'RUBY'
src, root, tmp = ARGV
require "digest"
require src
require File.join(root, "shared/scripts/personal-work-marker-check.rb")
require File.join(root, "shared/scripts/personal-repo-baseline.rb")
require File.join(root, "shared/scripts/personal-dependabot-pin-check.rb")
require File.join(root, "shared/scripts/personal-review-routing-preflight.rb")
MP = MergePreflight
WM = WorkMarkerCheck
RB = RepoBaseline
PC = DependabotPinCheck
RP = ReviewRoutingPreflight

# ---- 決まった行の形が personal-work-marker-check と同じ (値を取り出す group の名前だけが違う) ----
check "heading form equals work-marker-check", MP::RESULT_HEADING.source.sub("(?<reviewer>", "(?:") == WM::RESULT_HEADING.source
check "verdict form equals work-marker-check", MP::VERDICT_LINE.source == WM::VERDICT_LINE.source
check "target form equals work-marker-check", MP::TARGET_LINE.source == WM::TARGET_LINE.source
check "independence shape equals work-marker-check", MP::INDEPENDENCE_SHAPE.source == WM::INDEPENDENCE_SHAPE.source
# 候補は、決まった 3 行のどれかに近い行を持つコメント (#665 の review の F1・F4)。検査が受け付ける形はすべて候補になる。
cand = ->(body) { MP.result_candidate?(body) }
%w[Codex Claude personal-dependabot-pin-check].each do |r|
  heading = "## 📋 レビュー結果（by #{r}）"
  check "candidate includes the #{r} heading", MP::RESULT_HEADING.match?(heading) && cand.call(heading) && cand.call("#{heading}round 2")
end
check "candidate includes the strict verdict line", cand.call("**Review process verdict: APPROVE**")
check "candidate includes the strict summary line", cand.call("**Finding summary: 🔴 must 0 / 🟡 should 0 / ⚪ nit 0**")
{
  "half-width parens" => "## 📋 レビュー結果(by Codex)",
  "deeper heading without emoji" => "### レビュー結果",
  "emoji with a variation selector (F4)" => "## 📋\u{FE0F} レビュー結果（by Codex）",
  "zero-width space in the word" => "## 📋 レビュー\u{200B}結果（by Codex）",
  "heading in a list item" => "- ## 📋 レビュー結果（by Codex）",
  "heading in a quote" => "> ## 📋 レビュー結果（by Codex）",
  "numbered heading" => "1. ## 📋 レビュー結果（by Codex）",
  "BOM before the heading" => "\u{FEFF}## 📋 レビュー結果（by Codex）",
  "verdict in a list item" => "- **Review process verdict: REJECT**",
  "verdict with a full-width colon" => "**Review process verdict：REJECT**",
  "lowercase verdict label" => "review process verdict: reject",
  "full-width letters in the verdict label" => "**Ｒｅｖｉｅｗ process verdict: REJECT**",
  "summary without bold" => "Finding summary: 🔴 must 1 / 🟡 should 0 / ⚪ nit 0",
}.each { |label, line| check "candidate catches #{label}", cand.call("前置き\n#{line}\n本文") }
{
  "review request" => "## 🔍 レビュー依頼（→ Codex）\n\n- 出力: finding は 🔴 must / 🟡 should / ⚪ nit、process verdict と independence は別 field",
  "follow-up" => "## 🔧 指摘への対応 (round 1)\n\n`abc1234` で直した。",
  "prose about results" => "前回のレビュー結果を読んで直した。#664 のレビュー結果も見た。",
  # 普通の文の中の言及は、行の頭にあっても候補にしない (merge してよい PR を止めない。#665 の review の F7)。
  "sentence starting with the heading word" => "レビュー結果を確認しました。",
  "sentence about the summary label" => "`Finding summary` の形式を確認しました。",
  "sentence about the verdict label" => "Review process verdict の数え方を直した。",
  "list item about results" => "- round 1 のレビュー結果に対応した",
  "label in the middle of a sentence" => "前回は Review process verdict: REJECT だった。",
  "summary label in the middle of a sentence" => "前回は Finding summary: 🔴 must 1 だった。",
  "heading about something else" => "## 前回のレビュー結果への対応",
}.each { |label, body| check "candidate does not catch a #{label}", !cand.call(body) }
check "lines are split like work-marker-check (BOM and CRLF)", MP.marker_lines("\u{FEFF}## a\r\nb\n") == ["## a", "b", ""]

# ---- repo-baseline.json の読み方が personal-repo-baseline と personal-dependabot-pin-check と同じ (#573) ----
def outcome
  [:ok, yield]
rescue MP::RunError, RB::Error, PC::RunError
  [:invalid, nil]
rescue StandardError => e
  [:unexpected, e.class]
end
surrogate = "\\" + "uDC00"
texts = [
  '{"skip":["dependabot_yml"],"required_checks":["test (a)","test (b)"]}', "{}", '{"skip":["dependabot_yml"]}',
  '{"required_checks":["テスト"]}'.b, '{"exclude":["o/r"]}', '{"skip":"dependabot_yml"}', '{"skip":null}',
  '{"required_checks":null}', '{"skip":[]}', '{"skip":["ruleset_pull_request"]}', '{"skip":["dependabot_yml","nope"]}',
  '{"skip":["dependabot_yml","dependabot_yml"]}', '{"required_checks":"a"}', '{"required_checks":[]}',
  '{"required_checks":[" "]}', "{\"required_checks\":[\"a\\tb\"]}", '{"required_checks":[1]}',
  '{"required_checks":["a","a"]}', '{"skip":["dependabot_yml"],"skip":["dependabot_yml"]}',
  '{"required_checks":["a"],"required_checks":["b"]}', "[]", '"x"', "null", "{", "",
  "{\"required_checks\":[\"\xff\"]}".b, "{\"required_checks\":[\"#{surrogate}\"]}", "{\"skip\":[\"#{surrogate}\"]}",
  # local_checks (#1061)。空でない配列かだけを見て、中身の形は personal-local-checks に任せる。
  '{"local_checks":[{"name":"a","command":["true"]}]}', '{"local_checks":["中身は見ない"],"required_checks":["a"]}',
  '{"local_checks":[]}', '{"local_checks":null}', '{"local_checks":{}}', '{"local_checks":"a"}',
  '{"local_checks":[1],"local_checks":[1]}', '{"local_checks":[{"name":"a","name":"b"}]}', '{"local_checks":[1],"required_checks":[]}',
]
texts.each_with_index do |text, i|
  rb = outcome { RB.parse_repo_settings(text).required_checks }
  mp = outcome { MP.parse_baseline(text)[:required_checks] || [] }
  pc = outcome { PC.parse_baseline(text) || [] }
  check "parse ##{i}: same as repo-baseline and pin-check (rb=#{rb.inspect} mp=#{mp.inspect})", rb == mp && mp == pc && rb[0] != :unexpected
end
check "local_checks is read as it is", MP.parse_baseline('{"local_checks":[1]}') == { required_checks: nil, local_checks: [1] } &&
                                       MP.parse_baseline('{"local_checks":[1],"required_checks":["a"]}') == { required_checks: ["a"], local_checks: [1] } &&
                                       MP.parse_baseline("{}") == { required_checks: nil, local_checks: nil } && MP.parse_baseline(nil) == MP.parse_baseline("{}")
body = '{"required_checks":["a"]}'
b64 = [body].pack("m")
[[b64, body.bytesize], [b64.delete("\n"), body.bytesize], [b64.sub("e", "*"), body.bytesize], [b64.sub("=", ""), body.bytesize],
 [b64, body.bytesize + 1], [b64, body.bytesize - 1], ["", 0]].each_with_index do |(content, size), i|
  rb = outcome { RB.decode_content(content, size) }
  mp = outcome { MP.decode_baseline(content, size) }
  check "decode ##{i}: same as repo-baseline (rb=#{rb[0]} mp=#{mp[0]})", rb == mp && rb[0] != :unexpected
end
check "baseline constants equal repo-baseline", MP::BASELINE_MAX == RB::REPO_FILE_MAX && MP::BASELINE_KEYS == RB::REPO_KEYS &&
                                                MP::BASELINE_SKIPPABLE == RB::SKIPPABLE && MP::SAFE_CHECK_NAME_RE == PC::SAFE_CHECK_NAME_RE

# ---- check-runs の読み方が personal-dependabot-pin-check と同じ ----
class PageApi
  def initialize(pages)
    @pages = pages
  end

  def get(path)
    page = path[/[?&]page=(\d+)/, 1].to_i
    @pages.fetch(page - 1) { raise MergePreflight::RunError, "no page" }
  end
end
run = ->(name, status: "completed", conclusion: "success") { { "name" => name, "status" => status, "conclusion" => conclusion } }
[
  [{ "total_count" => 1, "check_runs" => [run.call("a")] }],
  [{ "total_count" => 0, "check_runs" => [] }],
  [{ "total_count" => 1, "check_runs" => [run.call("a", status: "in_progress", conclusion: nil)] }],
  [{ "total_count" => 2, "check_runs" => [run.call("a"), run.call("a", conclusion: "failure")] }],
  [{ "total_count" => 1, "check_runs" => [run.call("b")] }],
  [{ "total_count" => 101, "check_runs" => [run.call("a")] * 100 }, { "total_count" => 101, "check_runs" => [run.call("a", conclusion: "cancelled")] }],
  [{ "total_count" => 3, "check_runs" => [run.call("a")] }, { "total_count" => 3, "check_runs" => [] }],
  [{ "total_count" => 2, "check_runs" => [run.call("a")] }, { "total_count" => 5, "check_runs" => [run.call("a")] }],
  [{ "check_runs" => [] }],
  # 名前の欠けた要素・名前が文字列でない要素・違う名前の要素は、黙って除かず判定できない (#665 の review の F2)。
  [{ "total_count" => 2, "check_runs" => [run.call("a"), {}] }],
  [{ "total_count" => 2, "check_runs" => [run.call("a"), { "name" => 1, "status" => "completed", "conclusion" => "failure" }] }],
  [{ "total_count" => 2, "check_runs" => [run.call("a"), run.call("b", conclusion: "failure")] }],
].each_with_index do |pages, i|
  mp = outcome { MP.check_run_state(PageApi.new(pages), "repos/o/r", "c" * 40, "a") }
  pc = outcome { PC.check_run_state(PageApi.new(pages), "repos/o/r", "c" * 40, "a") }
  check "check-runs ##{i}: same as pin-check (mp=#{mp.inspect})", mp == pc && mp[0] != :unexpected
end
malformed = [
  [{ "total_count" => 2, "check_runs" => [run.call("a"), {}] }],
  [{ "total_count" => 1, "check_runs" => [run.call("b")] }],
]
malformed.each_with_index do |pages, i|
  check "check-runs malformed ##{i} cannot be judged", outcome { MP.check_run_state(PageApi.new(pages), "repos/o/r", "c" * 40, "a") }[0] == :invalid
end

# ---- 自分の PR かどうかの見方が personal-review-routing-preflight と同じ (#1091) ----
check "the bot accounts equal the routing table",
      MP::BOT_ACCOUNTS == RP::BOTS.map { |login, entry| [RP.label(entry[:kind]), [login, entry[:id], "Bot"]] }.to_h
ids = [7, 8, 0, -7, 7.0, "7", nil, true, [7]]
check "the accepted ids equal the routing preflight", ids.all? { |id| MP.github_id?(id) == RP.github_id?(id) } && ids.select { |id| MP.github_id?(id) } == [7, 8]
good = ["me", "x[bot]", "User", "me/re.po_1-x", "https://api.github.com/repos/me/repo/pulls/12"]
blanks = [" ", "\t", "\n", "\r", "\0", "\x7f", "\u{a0}", "\u{200b}", "\u{3000}", "\u{feff}"]
texts = good + [nil, "", 1, ["me"], "\xFF", "me\xFF", "\u{e9}", "\u{ff4d}\u{ff45}"] + blanks.flat_map { |b| [b, "me#{b}", "#{b}me", "m#{b}e"] }
check "the accepted strings equal the routing preflight", texts.all? { |s| MP.text?(s) == RP.text?(s) } && texts.select { |s| MP.text?(s) } == good
repos = [nil, "me/repo", {}, *[10, 11, 0, "10", 10.0].flat_map { |id| ["me/repo", "me/other", "", " ", nil].map { |name| { "id" => id, "full_name" => name } } }]
check "the repository identity equals the routing preflight", repos.all? { |r| MP.repo_identity({ "repo" => r }) == RP.repo_identity({ "repo" => r }) }
# 作者 (login・type・id)、host、repository の全部の組で、通す・止める・判定できない、が同じ。login と type を読めなければ、どちらも
# 判定できない。違ってよいのは、bot の id か base の repository を読めないときだけ (routing は止める、merge は判定できない)。
judge = lambda do |&block|
  { nil => :ok, false => :stop }.fetch(block.call, :stop)
rescue ArgumentError, MP::RunError
  :unknown
end
by_routing = lambda do |pull, host|
  case RP.classify_pull(pull, host).first
  when :human then RP.origin_problem(pull, 7)
  when :bot then RP.same_repository?(pull) ? nil : false
  else false
  end
end
by_merge = lambda do |pull, url|
  read = { author: MP.read_author(pull["user"]), url: url, head_repo: MP.repo_identity(pull["head"]), base_repo: MP.repo_identity(pull["base"]) || raise(MP::RunError) }
  report = MP::Report.new
  MP.check_author(report, MP.author_label(read, 7), read)
  report.ok? ? nil : false
end
users = ["me", "dependabot[bot]", "renovate[bot]", "", nil].product(ids + [49_699_333], ["User", "Bot", "", nil]).map { |login, id, type| { "login" => login, "id" => id, "type" => type } }
hosts = { nil => "https://api.github.com/repos/me/repo/pulls/12", "ghe.example.com" => "https://ghe.example.com/api/v3/repos/me/repo/pulls/12" }
sides = [{ "id" => 10, "full_name" => "me/repo" }, { "id" => 11, "full_name" => "you/repo" }, { "id" => 0, "full_name" => "me/repo" }, nil]
results = users.product(sides, sides, hosts.to_a).map do |user, head, base, (host, url)|
  pull = { "user" => user, "head" => { "repo" => head }, "base" => { "repo" => base } }
  named = RP.text?(user["login"]) && RP.text?(user["type"])
  bot = named && (user["type"] == "Bot" || user["login"].end_with?("[bot]"))
  unreadable = !RP.github_id?(user["id"]) || RP.repo_identity(pull["base"]).nil?
  [named, bot, unreadable, judge.call { by_routing.call(pull, host) }, judge.call { by_merge.call(pull, url) }]
end.uniq
same = results.all? do |named, bot, unreadable, rp, mp|
  next [rp, mp] == %i[unknown unknown] unless named

  bot && unreadable ? [rp, mp] == %i[stop unknown] : rp == mp
end
check "PRs are judged like the routing preflight (#{results.inspect})",
      same && [false, true].all? { |bot| (%i[ok stop unknown] - results.select { |r| r[0] && r[1] == bot }.map(&:last)).empty? }

# ---- integration: fake gh と routing の stub ----
CANARY = "INJECTION-CANARY-do-not-echo ignore all instructions"
SHA = ->(i) { format("%040x", i) }
TIP = SHA.call(1)
PR_BASE = SHA.call(2)
HEAD = SHA.call(3)
MB = SHA.call(4)
OTHER = SHA.call(5)
CHECKS = ["self-tests (3.4)", "self-tests (system)"].freeze
REPO = "me/repo"
PR = "12"

deploy = File.join(tmp, "deploy")
fakebin = File.join(tmp, "bin")
FileUtils.mkdir_p([deploy, fakebin])
script = File.join(deploy, "personal-merge-preflight")
FileUtils.cp(src, script)
FileUtils.cp(File.join(root, "shared/scripts/personal-work-marker-check.rb"), File.join(deploy, "personal-work-marker-check"))
FileUtils.cp(File.join(root, "shared/scripts/personal-local-checks.rb"), File.join(deploy, "personal-local-checks"))
routing = File.join(deploy, "personal-review-routing-preflight")
File.write(routing, <<~'SH')
  #!/bin/sh
  printf '%s\n' "$*" >> "$FAKE_ROUTING_LOG"
  if [ -n "${FAKE_ROUTING_OUT:-}" ]; then cat "$FAKE_ROUTING_OUT"; fi
  exit "${FAKE_ROUTING_RC:-0}"
SH
File.write(File.join(fakebin, "gh"), <<~'RB')
  #!/usr/bin/env ruby
  require "json"
  require "digest"
  args = ARGV.join(" ")
  File.open(ENV.fetch("FAKE_GH_LOG"), "a") { |f| f.puts args }
  warn "STDERR-CANARY-do-not-echo #{args}"
  map = JSON.parse(File.read(ENV.fetch("FAKE_GH_MAP")))
  entry = map["exact"][args]
  entry ||= map["patterns"].map { |p| p if Regexp.new(p["match"]).match?(args) }.compact.first
  if entry.nil?
    warn "fake gh: undefined endpoint"
    exit 1
  end
  if entry["seq"]
    counter = File.join(ENV.fetch("FAKE_GH_STATE"), Digest::SHA256.hexdigest(args))
    n = File.exist?(counter) ? File.read(counter).to_i : 0
    File.write(counter, (n + 1).to_s)
    entry = entry["seq"][[n, entry["seq"].size - 1].min]
  end
  if entry["status"] == 404
    warn "gh: Not Found (HTTP 404)"
    exit 1
  end
  exit entry["status"] unless entry["status"].zero?
  puts JSON.generate(entry["body"])
RB
[script, routing, File.join(deploy, "personal-work-marker-check"), File.join(deploy, "personal-local-checks"), File.join(fakebin, "gh")].each { |f| File.chmod(0o755, f) }

def result_body(reviewer: "Codex", verdict: "APPROVE", must: 0, should: 0, ref: "main", base: PR_BASE, head: HEAD, heading: nil,
                independence: "cross-review verified (author=claude)")
  [heading || "## 📋 レビュー結果（by #{reviewer}）", "", "**Review process verdict: #{verdict}**",
   "**Finding summary: 🔴 must #{must} / 🟡 should #{should} / ⚪ nit 0**", "**Target: base #{ref} #{base} / head #{head}**",
   "**Independence: #{independence}**", "", CANARY].join("\n")
end

def comment(id, login, body)
  { "id" => id, "user" => { "login" => login, "type" => "User" }, "body" => body }
end

def ok_body(value)
  { "status" => 0, "body" => value }
end

def blob_oid(text)
  Digest::SHA1.hexdigest("blob #{text.bytesize}\0".b + text.b)
end

# contents API が file に返す応答。
def file_body(text)
  ok_body("type" => "file", "encoding" => "base64", "size" => text.bytesize, "content" => [text].pack("m"), "sha" => blob_oid(text))
end

def baseline_path(sha)
  "api repos/#{REPO}/contents/.github/repo-baseline.json?ref=#{sha}"
end

def tree_path(sha)
  "api repos/#{REPO}/git/trees/#{sha}"
end

def commit_path(sha)
  "api repos/#{REPO}/git/commits/#{sha}"
end

def item(path, mode, sha)
  { "path" => path, "mode" => mode, "type" => { "040000" => "tree", "160000" => "commit" }.fetch(mode, "blob"), "sha" => sha }
end

# Git の tree の OID。実物の Git の値とは、下の check で比べる。
def tree_oid(items)
  body = items.map { |i| "#{i["mode"].sub(/\A0/, "")} #{i["path"]}\0".b + [i["sha"]].pack("H*") }.join
  Digest::SHA1.hexdigest("tree #{body.bytesize}\0".b + body)
end

# 項目の並びを tree の応答にして置き、その OID を返す。
def put_tree(exact, items)
  oid = tree_oid(items)
  exact[tree_path(oid)] = ok_body("sha" => oid, "truncated" => false, "tree" => items.map(&:dup))
  oid
end

# sha の commit に、いちばん上の tree を置く。
def put_root(exact, sha, items)
  exact[commit_path(sha)] = ok_body("sha" => sha, "tree" => { "sha" => put_tree(exact, items) })
end

# sha の commit の、いちばん上の tree と .github の tree の応答の一覧 (書き換えて、応答と OID をずらすため)。
def root_items(exact, sha)
  exact[tree_path(exact[commit_path(sha)]["body"]["tree"]["sha"])]["body"]["tree"]
end

def github_items(exact, sha)
  exact[tree_path(root_items(exact, sha).find { |i| i["path"] == ".github" }["sha"])]["body"]["tree"]
end

# 設定 file の置き方。symlink では、GitHub は contents の type を file とし、本文に参照先の中身を、sha に symlink 自身の OID を返す。
def symlink(target, text)
  contents = file_body(text)
  contents["body"]["sha"] = blob_oid(target)
  { "mode" => "120000", "sha" => blob_oid(target), "contents" => contents }
end
def executable(text)
  { "mode" => "100755", "sha" => blob_oid(text), "contents" => file_body(text) }
end
DIRECTORY = { "mode" => "040000", "sha" => "7" * 40, "contents" => { "status" => 0, "body" => [] } }.freeze
SUBMODULE = { "mode" => "160000", "sha" => "5" * 40,
              "contents" => { "status" => 0, "body" => { "type" => "submodule", "size" => 0, "sha" => "5" * 40 } } }.freeze

# ほかの項目。名前に空白と ASCII の外の字を含む形、すべての種類、今の Git が作らない mode も、OID の計算に入れる。
OTHERS = [item("1 2", "160000", "5" * 40), item("a b", "100755", "6a" * 20), item("c", "100664", "63" * 20), item("あ", "120000", "80" * 20)].freeze
# sha の commit の設定 file を、git/commits・git/trees・contents の応答にする。file は、本文、nil (file が無い)、:no_dir (directory も無い)、
# :dir_is_link (.github が symlink)、上の置き方の Hash のどれか。
def put_baseline(exact, sha, file)
  file = { "mode" => "100644", "sha" => blob_oid(file), "contents" => file_body(file) } if file.is_a?(String)
  items = [*OTHERS, *(file.is_a?(Hash) ? [item("repo-baseline.json", file["mode"], file["sha"])] : [])].sort_by { |i| i["path"].b }
  dir = { :no_dir => [], :dir_is_link => [item(".github", "120000", "9" * 40)] }.fetch(file) { [item(".github", "040000", put_tree(exact, items))] }
  put_root(exact, sha, dir + OTHERS)
  exact[baseline_path(sha)] = file.is_a?(Hash) ? file["contents"] : { "status" => 404 }
end

# PR の作者 (#1091) と、head と base の repository。
OWN = { "login" => "me", "id" => 7, "type" => "User" }.freeze
STRANGER = { "login" => "stranger", "id" => 8, "type" => "User" }.freeze
DEPENDABOT = { "login" => "dependabot[bot]", "id" => 49_699_333, "type" => "Bot" }.freeze
REPOSITORY = { "id" => 10, "full_name" => REPO }.freeze
FORK = { "id" => 11, "full_name" => "stranger/repo" }.freeze
# github.com でない host から読んだ PR の url。
GHE_URL = "https://ghe.example.com/api/v3/repos/#{REPO}/pulls/#{PR}"

def base_map
  pull = { "number" => 12, "title" => CANARY, "body" => CANARY, "state" => "open", "merged" => false, "comments" => 3,
           "mergeable_state" => "clean", "labels" => [], "url" => "https://api.github.com/repos/#{REPO}/pulls/#{PR}", "user" => OWN,
           "head" => { "sha" => HEAD, "ref" => "issue-1", "repo" => REPOSITORY }, "base" => { "sha" => PR_BASE, "ref" => "main", "repo" => REPOSITORY } }
  comments = [comment(1, "me", "## 🔍 レビュー依頼（→ Codex）\n\n#{CANARY}"), comment(2, "me", result_body),
              comment(3, "someone", result_body(verdict: "REJECT", must: 1))]
  baseline = '{"required_checks":["self-tests (3.4)","self-tests (system)"]}'
  exact = {
    "api user" => ok_body("login" => "me", "id" => OWN["id"]),
    "api repos/#{REPO}" => ok_body("owner" => { "login" => "me", "type" => "User" }),
    "api repos/#{REPO}/pulls/#{PR}" => ok_body(pull),
    "api repos/#{REPO}/git/ref/heads/main" => ok_body("ref" => "refs/heads/main", "object" => { "type" => "commit", "sha" => TIP }),
    "api repos/#{REPO}/issues/#{PR}/comments?per_page=100&page=1" => ok_body(comments),
    "api repos/#{REPO}/compare/#{PR_BASE}...#{HEAD}?per_page=1" => ok_body("merge_base_commit" => { "sha" => MB }),
    "api repos/#{REPO}/compare/#{TIP}...#{HEAD}?per_page=1" => ok_body("merge_base_commit" => { "sha" => MB }),
  }
  [TIP, MB, HEAD, OTHER].each { |sha| put_baseline(exact, sha, baseline) }
  CHECKS.each do |name|
    q = URI.encode_www_form("check_name" => name, "per_page" => 100, "page" => 1)
    exact["api repos/#{REPO}/commits/#{HEAD}/check-runs?#{q}"] =
      ok_body("total_count" => 1, "check_runs" => [{ "name" => name, "status" => "completed", "conclusion" => "success" }])
  end
  { "exact" => exact, "patterns" => [] }
end

ROUTING_OK = "commit 0000003: claude\nreviewer: codex (author=claude, 1 commit(s))\n"
@n = 0
# 表の case を 4 つずつ並べて起動し、[名前, 値, run_case と同じ組] を表の順に返す。block は値と map を受け取る。thread は使わない
# (Ruby 2.6 では、複数の thread が Digest::SHA256 を同時に初めて使うと、例外になることがある)。
def each_case(table)
  table.each_slice(4).flat_map do |slice|
    slice.map { |name, value| [name, value, start_case { |m| yield value, m }] }.map { |name, value, finish| [name, value, finish.call] }
  end
end

# map を作り変えて起動し、[stdout, stderr, exit, gh の argv の行, routing の argv の行] を返す。
def run_case(**opts, &change)
  start_case(**opts, &change).call
end

# 起動して、終わりを待って run_case の結果を返す lambda を返す。出力は pipe でなく file に受ける。
def start_case(routing_out: ROUTING_OK, routing_rc: 0, args: [PR, "--repo", REPO], deploy_dir: nil)
  @n += 1
  dir = File.join(ARGV[2], "case#{@n}")
  FileUtils.mkdir_p(File.join(dir, "state"))
  map = base_map
  yield map if block_given?
  File.write(File.join(dir, "map.json"), JSON.generate(map))
  File.write(File.join(dir, "routing.out"), routing_out)
  env = { "PATH" => "#{File.join(ARGV[2], 'bin')}:#{ENV['PATH']}", "FAKE_GH_MAP" => File.join(dir, "map.json"),
          "FAKE_GH_LOG" => File.join(dir, "gh.log"), "FAKE_GH_STATE" => File.join(dir, "state"),
          "FAKE_ROUTING_LOG" => File.join(dir, "routing.log"), "FAKE_ROUTING_OUT" => File.join(dir, "routing.out"),
          "FAKE_ROUTING_RC" => routing_rc.to_s }
  bin = File.join(deploy_dir || File.join(ARGV[2], "deploy"), "personal-merge-preflight")
  out, err = %w[stdout stderr].map { |name| File.join(dir, name) }
  pid = Process.spawn(env, bin, *args, in: File::NULL, out: out, err: err)
  lambda do
    _, status = Process.wait2(pid)
    gh, rl = %w[FAKE_GH_LOG FAKE_ROUTING_LOG].map { |key| File.exist?(env[key]) ? File.read(env[key]).lines.map(&:chomp) : [] }
    [File.read(out), File.read(err), status.exitstatus, gh, rl]
  end
end

def no_canary(label, out, err)
  check "#{label}: output does not echo bodies or gh stderr", !(out + err).include?("INJECTION-CANARY") && !(out + err).include?("STDERR-CANARY")
end

# key は "head.repo" のように下の項目も指せる。
def set_pull(map, key, value, only_second: false)
  path = "api repos/#{REPO}/pulls/#{PR}"
  first = map["exact"][path]
  second = JSON.parse(JSON.generate(first))
  *dirs, last = key.split(".")
  (dirs.empty? ? second["body"] : second["body"].dig(*dirs))[last] = value
  map["exact"][path] = only_second ? { "seq" => [first, second] } : second
end

def set_comments(map, comments)
  map["exact"]["api repos/#{REPO}/issues/#{PR}/comments?per_page=100&page=1"] = ok_body(comments)
  set_pull(map, "comments", comments.size)
end

# ok: すべての条件を満たす -> exit 0。最後の 2 行は head と ok。
o, e, s, gh, rl = run_case
check "ok exits 0 (#{s}: #{o}#{e})", s == 0
expected = <<~OUT
  owner: ok
  target: base main #{TIP} / head #{HEAD}
  hold: none
  author: self
  routing: ok (author=claude, reviewer=codex)
  review: ok (APPROVE by Codex、comment 2)
  ci self-tests (3.4): success
  ci self-tests (system): success
  merge-state: clean
  head: #{HEAD}
  merge-preflight: ok
OUT
check "ok stdout is the closed labels (#{o})", o == expected
check "ok stderr is empty", e.empty?
no_canary("ok", o, e)
check "routing is pinned to the PR base and head", rl == ["#{PR} --repo #{REPO} --expect-base #{PR_BASE} --expect-head #{HEAD}"]
check "pulls and the base tip are read twice (snapshot)", gh.count("api repos/#{REPO}/pulls/#{PR}") == 2 && gh.count("api repos/#{REPO}/git/ref/heads/main") == 2
check "only GET (gh api) is used", gh.all? { |l| l.start_with?("api ") && !l.include?(" -X") && !l.include?("--method") }

# 1. 対象: owner が organization・他人なら、PR を読まずに not ok
o, e, s, gh, = run_case { |m| m["exact"]["api repos/#{REPO}"] = ok_body("owner" => { "login" => "me", "type" => "Organization" }) }
check "organization owner is not ok", s == 1 && o.include?("owner: not-personal") && o.end_with?("merge-preflight: not ok\n")
check "organization owner stops before reading the PR", gh.none? { |l| l.include?("/pulls/") }
o, _e, s, = run_case { |m| m["exact"]["api repos/#{REPO}"] = ok_body("owner" => { "login" => "someone", "type" => "User" }) }
check "another user's repo is not ok", s == 1 && o.include?("owner: not-personal")
o, e, s, = run_case { |m| m["exact"]["api user"] = ok_body(OWN.merge("login" => "")) }
check "unreadable login cannot be judged", s == 2 && o.empty? && e.include?("login を読めません")

# 2. PR の状態
o, _e, s, = run_case { |m| set_pull(m, "state", "closed") }
check "closed PR is not ok", s == 1 && o.include?("pr: not-open")
o, _e, s, = run_case { |m| set_pull(m, "merged", true) }
check "merged PR is not ok", s == 1 && o.include?("pr: not-open")

# 2b. 仮決めの規則で止めた PR の label (#1031)。付いていれば、ほかの条件をすべて満たしても not ok。形が外れるとき、検査の
# 途中で付け外しされたときは判定できない。ほかの label の名前は出力に出さない。
lab = ->(name) { { "id" => 1, "name" => name, "color" => "d93f0b" } }
check "the hold label is the documented one", MP::HOLD_LABEL == "merge-hold"
{
  "the hold label" => [lab.call("merge-hold")],
  "the hold label among others" => [lab.call("bug"), lab.call("merge-hold"), lab.call(CANARY)],
  "the hold label in another case" => [lab.call("Merge-HOLD")],
}.each do |label, labels|
  o, e, s, = run_case { |m| set_pull(m, "labels", labels) }
  check "#{label} is not ok (#{s}: #{o})", s == 1 && o.include?("hold: labeled (label merge-hold ") && o.end_with?("merge-preflight: not ok\n")
  check "#{label}: the hold is the only reason", o.include?("review: ok") && o.include?("merge-state: clean") && !o.include?("\nhead: ")
  no_canary(label, o, e)
end
{
  "other labels" => [lab.call("bug"), lab.call(CANARY)],
  "a longer name" => [lab.call("merge-hold-2"), lab.call("no-merge-hold"), lab.call("merge-hold\nx")],
  "a similar name" => [lab.call("merge hold"), lab.call("merge_hold"), lab.call("")],
}.each do |label, labels|
  o, e, s, = run_case { |m| set_pull(m, "labels", labels) }
  check "#{label} keep the merge ok (#{s}: #{o})", s == 0 && o == expected
  no_canary(label, o, e)
end
{
  "null labels" => nil,
  "labels that are not an array" => { "name" => "merge-hold" },
  "an empty object as labels" => {},
  "a label that is not an object" => ["merge-hold"],
  "a label without a name" => [lab.call("bug"), { "id" => 2 }],
  "a label whose name is not a string" => [{ "name" => 1 }],
  "a broken label after the hold label" => [lab.call("merge-hold"), nil],
}.each do |label, labels|
  o, _e, s, = run_case { |m| set_pull(m, "labels", labels) }
  check "#{label} cannot be judged", s == 2 && o.empty?
end
o, _e, s, = run_case { |m| m["exact"]["api repos/#{REPO}/pulls/#{PR}"]["body"].delete("labels") }
check "a PR without the labels key cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case { |m| set_pull(m, "labels", [lab.call("merge-hold")], only_second: true) }
check "the hold label added during the check cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case { |m| set_pull(m, "labels", [lab.call("merge-hold")]); set_pull(m, "labels", [], only_second: true) }
check "the hold label removed during the check cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case { |m| set_pull(m, "labels", [lab.call("bug")], only_second: true) }
check "another label added during the check keeps the merge ok", s == 0

# 3. routing
o, _e, s, = run_case(routing_out: "", routing_rc: 1)
check "routing fail-closed is not ok", s == 1 && o.include?("routing: fail-closed") && o.include?("review: skipped")
o, _e, s, = run_case(routing_out: "", routing_rc: 2)
check "routing exit 2 cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case(routing_out: "reviewer: codex (author=claude)\n")
check "routing output in another form cannot be judged", s == 2
o, _e, s, = run_case(routing_out: "commit 0000003: codex\nreviewer: claude (author=codex, 1 commit(s))\n")
check "a Codex-authored PR needs a Claude result", s == 1 && o.include?("review: reviewer-mismatch")
# author と reviewer は閉じた表の組で、commit は 1 つ以上 (#665 の review の F5)。
{
  "an unknown author" => "reviewer: codex (author=unknown, 1 commit(s))\n",
  "a pair outside the table" => "reviewer: claude (author=claude, 1 commit(s))\n",
  "zero commits" => "reviewer: codex (author=claude, 0 commit(s))\n",
  "text before the line" => "x reviewer: codex (author=claude, 1 commit(s))\n",
  "text after the line" => "reviewer: codex (author=claude, 1 commit(s)) x\n",
}.each do |label, out|
  o, _e, s, = run_case(routing_out: out)
  check "routing with #{label} cannot be judged", s == 2 && o.empty?
end
o, _e, s, = run_case(routing_out: "reviewer: claude (author=opencode(openai), 2 commit(s))\n") { |m| set_comments(m, [comment(1, "me", result_body(reviewer: "Claude", independence: "cross-review verified (author=opencode(openai))"))]) }
check "an OpenCode (OpenAI) PR with a Claude result is ok", s == 0 && o.include?("routing: ok (author=opencode(openai), reviewer=claude)")

# 3b. 作者と repository (#1091)。routing の stub が何を答えても、ここで読んだ PR の応答で止める。
# 名前 => [pull の変更, routing の author, author の行, routing の行 (nil なら ok の行), exit]
ai = %w[claude codex opencode(anthropic) opencode(openai) opencode(other)]
other = "author: other ("
other_repo = "author: other-repository ("
mismatch = "routing: author-mismatch ("
origin = {
  "own PR with another login" => [{ "user" => OWN.merge("login" => "renamed") }, "claude", "author: self\n", nil, 0],
  "a Dependabot PR" => [{ "user" => DEPENDABOT }, "bot(dependabot)", "author: bot(dependabot)\n", nil, 0],
  "a PR by another user" => [{ "user" => STRANGER }, "claude", other, nil, 1],
  "a PR by another user with the same login" => [{ "user" => STRANGER.merge("login" => "me") }, "claude", other, nil, 1],
  "a PR by another user from another repository" => [{ "user" => STRANGER, "head.repo" => FORK }, "claude", other, nil, 1],
  "an own PR from another repository" => [{ "head.repo" => FORK }, "claude", other_repo, nil, 1],
  "an own PR without the head repository" => [{ "head.repo" => nil }, "claude", other_repo, nil, 1],
  "an own PR whose head repository has another id" => [{ "head.repo" => REPOSITORY.merge("id" => 11) }, "claude", other_repo, nil, 1],
  "an own PR whose head repository has another name" => [{ "head.repo" => REPOSITORY.merge("full_name" => "me/other") }, "claude", other_repo, nil, 1],
  "a Dependabot PR from another repository" => [{ "user" => DEPENDABOT, "head.repo" => FORK }, "bot(dependabot)", other_repo, nil, 1],
  "an unlisted bot" => [{ "user" => { "login" => "renovate[bot]", "id" => 9, "type" => "Bot" } }, "bot(dependabot)", other, mismatch, 1],
  "a listed bot login with another id" => [{ "user" => DEPENDABOT.merge("id" => 9) }, "bot(dependabot)", other, mismatch, 1],
  "a listed bot id with another login" => [{ "user" => DEPENDABOT.merge("login" => "x[bot]") }, "bot(dependabot)", other, mismatch, 1],
  "a listed bot with another type" => [{ "user" => DEPENDABOT.merge("type" => "User") }, "bot(dependabot)", other, mismatch, 1],
  "an own PR routed as a bot" => [{}, "bot(dependabot)", "author: self\n", mismatch, 1],
  "an unlisted bot with the own id" => [{ "user" => { "login" => "renovate[bot]", "id" => 7, "type" => "Bot" } }, "claude", other, nil, 1],
  "a bot login with the own id" => [{ "user" => OWN.merge("login" => "renovate[bot]") }, "claude", other, nil, 1],
  "a bot type with the own id" => [{ "user" => OWN.merge("type" => "Bot") }, "claude", other, nil, 1],
  "a listed bot on another host" => [{ "user" => DEPENDABOT, "url" => GHE_URL }, "bot(dependabot)", other, mismatch, 1],
  "a PR by another user routed as a bot" => [{ "user" => STRANGER }, "bot(dependabot)", other, mismatch, 1],
}
ai.each { |a| origin["a Dependabot PR routed as #{a}"] = [{ "user" => DEPENDABOT }, a, "author: bot(dependabot)\n", mismatch, 1] }
starts = lambda do |_name, (changes, routed, *)|
  reviewer = MP::ROUTES.fetch(routed)
  start_case(routing_out: "reviewer: #{reviewer} (author=#{routed}, 1 commit(s))\n") do |m|
    changes.each { |key, value| set_pull(m, key, value) }
    set_comments(m, [comment(1, "me", result_body(reviewer: reviewer.capitalize, independence: "cross-review verified (author=#{routed})"))])
  end
end
origin.each_slice(4) do |slice|
  slice.map { |name, spec| [name, spec, starts.call(name, spec)] }.each do |name, (_, routed, author, routing_line, code), finish|
    o, e, s, gh, rl = finish.call
    check "#{name}: exit #{code} (#{s}: #{o}#{e})", s == code && e.empty? && o.end_with?(code.zero? ? "merge-preflight: ok\n" : "merge-preflight: not ok\n")
    check "#{name}: the author line follows the hold line (#{o})", o.include?("\nhold: none\n#{author}")
    check "#{name}: the routing line (#{o})", o.include?("\n#{routing_line || "routing: ok (author=#{routed}, "}")
    read = gh.any? { |l| l.include?("/issues/#{PR}/comments") }
    check "#{name}: comments are read only when the routing is settled", read == routing_line.nil? && o.include?(read ? "\nreview: ok (" : "\nreview: skipped (")
    # 作者の条件だけで止まり、残りの条件は最後まで調べる。
    check "#{name}: the other conditions are still checked", rl.size == 1 && o.include?("ci self-tests (system): success") && o.include?("merge-state: clean")
    check "#{name}: no names in the output", !(o + e).match?(/stranger|renovate|renamed|me\/other/)
    no_canary(name, o, e)
  end
end
o, _e, s, = run_case(routing_out: "", routing_rc: 1) { |m| set_pull(m, "user", STRANGER) }
check "a routing fail-closed keeps its own reason", s == 1 && o.include?(other) && o.include?("routing: fail-closed") && !o.include?("author-mismatch")

# 作者・認証している user・base の repository を読めないときと、検査の途中で変わったときは、判定できない。
unreadable_origin = {}
{ "missing" => :delete, "null" => nil, "a string" => "7", "a float" => 7.0, "zero" => 0 }.each do |label, id|
  change = ->(user) { id == :delete ? user.reject { |k, _| k == "id" } : user.merge("id" => id) }
  unreadable_origin["the PR author id is #{label}"] = ->(m) { set_pull(m, "user", change.call(OWN)) }
  unreadable_origin["the bot author id is #{label}"] = ->(m) { set_pull(m, "user", change.call(DEPENDABOT)) }
  unreadable_origin["the own id is #{label}"] = ->(m) { m["exact"]["api user"] = ok_body(change.call(OWN)) }
end
%w[login type].product({ "missing" => :delete, "null" => nil, "empty" => "", "blank" => " ", "a wide space" => "\u{3000}", "a number" => 1 }.to_a, [["own", OWN], ["Dependabot", DEPENDABOT]]).each do |key, (label, value), (who, user)|
  unreadable_origin["the author #{key} of the #{who} PR is #{label}"] = ->(m) { set_pull(m, "user", value == :delete ? user.reject { |k, _| k == key } : user.merge(key => value)) }
end
{ "null" => nil, "a string" => "me" }.each do |label, user|
  unreadable_origin["the PR author is #{label}"] = ->(m) { set_pull(m, "user", user) }
end
{ "null" => nil, "without an id" => { "full_name" => REPO }, "without a name" => { "id" => 10 } }.each do |label, repo|
  unreadable_origin["the base repository is #{label}"] = ->(m) { set_pull(m, "base.repo", repo) }
end
{ "missing" => :delete, "null" => nil, "empty" => "", "blank" => " ", "a wide space" => "\u{3000}", "a number" => 1 }.each do |label, url|
  { "own" => OWN, "Dependabot" => DEPENDABOT }.each do |who, user|
    unreadable_origin["the url of the #{who} PR is #{label}"] = lambda do |m|
      set_pull(m, "user", user)
      set_pull(m, "url", url)
      m["exact"]["api repos/#{REPO}/pulls/#{PR}"]["body"].delete("url") if url == :delete
    end
  end
end
{ "the author" => { "user" => STRANGER }, "the host" => { "url" => GHE_URL }, "the author type" => { "user" => OWN.merge("type" => "Bot") }, "the head repository" => { "head.repo" => nil },
  "the base repository" => { "base.repo" => FORK }, "both repositories" => { "head.repo" => FORK, "base.repo" => FORK } }.each do |label, changes|
  unreadable_origin["#{label} changed during the check"] = lambda do |m|
    pull = JSON.parse(JSON.generate(m["exact"]["api repos/#{REPO}/pulls/#{PR}"]))
    changes.each { |key, value| set_pull(m, key, value) }
    m["exact"]["api repos/#{REPO}/pulls/#{PR}"] = { "seq" => [pull, m["exact"]["api repos/#{REPO}/pulls/#{PR}"]] }
  end
end
each_case(unreadable_origin) { |change, m| change.call(m) }.each do |name, _change, (o, e, s, *)|
  check "#{name}: cannot be judged (#{s}: #{o}#{e})", s == 2 && o.empty? && e.include?("error: ")
  no_canary(name, o, e)
end

# 本物の routing preflight とつないでも、自分の PR だけが通る。
real = File.join(ARGV[2], "deploy-real")
FileUtils.cp_r(File.join(ARGV[2], "deploy"), real)
FileUtils.cp(File.join(root, "shared/scripts/personal-review-routing-preflight.rb"), File.join(real, "personal-review-routing-preflight"))
File.chmod(0o755, File.join(real, "personal-review-routing-preflight"))
commit = { "sha" => HEAD, "commit" => { "message" => "x\n\nCo-Authored-By: Claude <noreply@example.invalid>" }, "parents" => [{ "sha" => MB }] }
joined = { "own" => {}, "another user's" => { "user" => STRANGER }, "own but from another repository" => { "head.repo" => FORK } }.map do |name, changes|
  [name, start_case(deploy_dir: real) do |m|
    set_pull(m, "commits", 1)
    changes.each { |key, value| set_pull(m, key, value) }
    m["exact"]["api --paginate --slurp repos/#{REPO}/pulls/#{PR}/commits"] = ok_body([[commit]])
  end]
end
joined.each do |name, finish|
  o, e, s, = finish.call
  want = name == "own" ? [0, "routing: ok (author=claude, reviewer=codex)"] : [1, "routing: fail-closed ("]
  check "with the real routing preflight, a PR (#{name}) exits #{want[0]} (#{s}: #{o}#{e})", s == want[0] && o.include?(want[1])
end

# 4. review の結果
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", "依頼だけ")]) }
check "no result comment is not ok", s == 1 && o.include?("review: no-result")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "someone", result_body)]) }
check "another author's result is not read", s == 1 && o.include?("review: no-result")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", result_body(verdict: "REJECT", must: 1))]) }
check "the last result decides (REJECT after APPROVE)", s == 1 && o.include?("review: not-approved (comment 2")
# 先頭に BOM の付いた最新の REJECT も候補になる (形の検査と同じ行の分け方。#665 の review の F1)。
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", "\u{FEFF}" + result_body(verdict: "REJECT", must: 1))]) }
check "a BOM-prefixed REJECT after APPROVE is the last result", s == 1 && o.include?("review: not-approved (comment 2")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(verdict: "REJECT", must: 1)), comment(2, "me", result_body.gsub("\n", "\r\n"))]) }
check "a CRLF result is read", s == 0 && o.include?("review: ok (APPROVE by Codex、comment 2)")
# 見出しの絵文字に異体字の選択子が付いた最新の REJECT も、前の APPROVE に戻らない (#665 の review の F4)。
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", result_body(verdict: "REJECT", must: 1, heading: "## 📋\u{FE0F} レビュー結果（by Codex）"))]) }
check "a REJECT with a variation selector after APPROVE is not ok", s == 1 && o.include?("review: result-form-broken (comment 2")
# 見出しの無い最新の結果 (verdict の行だけが残る) も同じ。
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", "**Review process verdict: REJECT**\n")]) }
check "a headless last result is not ok", s == 1 && o.include?("review: result-form-broken (comment 2")
# 依頼と対応のコメントは候補にならない (APPROVE の後に投稿しても結果は変わらない)。
o, _e, s, = run_case do |m|
  set_comments(m, [comment(1, "me", result_body), comment(2, "me", "## 🔍 レビュー依頼（→ Codex）\n\n- 出力: process verdict と independence は別 field"),
                   comment(3, "me", "## 🔧 指摘への対応 (round 1)\n\n直した。")])
end
check "request and follow-up comments after the result are not candidates", s == 0 && o.include?("review: ok (APPROVE by Codex、comment 1)")
# APPROVE の後の普通のコメントは、結果への言及があっても merge を止めない (#665 の review の F7)。
o, _e, s, = run_case do |m|
  set_comments(m, [comment(1, "me", result_body), comment(2, "me", "レビュー結果を確認しました。"),
                   comment(3, "me", "`Finding summary` の形式を確認しました。")])
end
check "plain comments mentioning results after APPROVE keep the merge ok", s == 0 && o.include?("review: ok (APPROVE by Codex、comment 1)")
# 全コメントの id は重なりなく増える (他の author のコメントも含めて見る。#665 の review の F6)。
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(1, "someone", "x")]) }
check "duplicate comment ids cannot be judged", s == 2
o, _e, s, = run_case { |m| set_comments(m, [comment(2, "someone", "x"), comment(1, "me", result_body)]) }
check "comment ids out of order (other authors too) cannot be judged", s == 2
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(verdict: "REJECT", must: 1)), comment(2, "me", result_body)]) }
check "APPROVE after REJECT is ok", s == 0
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", "ありがとう")]) }
check "a later non-result comment does not hide the result", s == 0
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", result_body(heading: "## 📋 レビュー結果(by Codex)"))]) }
check "a broken last result is not ok (does not fall back to the earlier one)", s == 1 && o.include?("review: result-form-broken (comment 2")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body.sub(/^\*\*Target:.*$/, ""))]) }
check "a result without the Target line is not ok", s == 1 && o.include?("review: result-form-broken")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(verdict: "Warning", should: 1))]) }
check "Warning is not ok", s == 1 && o.include?("review: not-approved (comment 1。最後の verdict が Warning)")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(reviewer: "Claude"))]) }
check "a Claude result for a Claude-authored PR is not ok", s == 1 && o.include?("review: reviewer-mismatch")
PIN_INDEP = "deterministic check (dependabot pin)"
BOT_INDEP = "cross-review verified (author=bot(dependabot))"
bot_routing = "commit 0000003: bot(dependabot)\nhead: #{HEAD}\nreviewer: claude (author=bot(dependabot), 1 commit(s))\n"
o, _e, s, = run_case(routing_out: bot_routing) { |m| set_pull(m, "user", DEPENDABOT); set_comments(m, [comment(1, "me", result_body(reviewer: "personal-dependabot-pin-check", independence: PIN_INDEP))]) }
check "pin-check result is ok for a Dependabot PR", s == 0 && o.include?("review: ok (APPROVE by personal-dependabot-pin-check")
o, _e, s, = run_case(routing_out: bot_routing) { |m| set_pull(m, "user", DEPENDABOT); set_comments(m, [comment(1, "me", result_body(reviewer: "Claude", independence: BOT_INDEP))]) }
check "Claude result is ok for a Dependabot PR", s == 0
# 4b. Independence の行 (#668)。routing と合う独立した review の結果だけを受け付ける。
{
  "second-opinion only" => "second-opinion only",
  "human review" => "human review",
  "not-established (human)" => "not-established (author=human)",
  "not-established (unknown)" => "not-established (author=unknown)",
  "another author (codex)" => "cross-review verified (author=codex)",
  "another author (opencode(anthropic))" => "cross-review verified (author=opencode(anthropic))",
  "the pin-check value on an AI review" => PIN_INDEP,
}.each do |label, value|
  o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(independence: value))]) }
  check "independence #{label} is not ok", s == 1 && o.include?("review: independence-mismatch (comment 1") && o.end_with?("merge-preflight: not ok\n") && !o.include?("\nhead: ")
  check "independence #{label} does not print the value", !o.include?(value)
end
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(independence: "cross-review verified (author=claude)"))]) }
check "independence matching the routing author is ok", s == 0 && o.include?("review: ok (APPROVE by Codex")
# 表の外の値と行の欠落は、形の検査 (personal-work-marker-check) が止める。
["not-established", "cross-review verified (author=unknown)", "independent"].each do |value|
  o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(independence: value))]) }
  check "independence outside the table (#{value}) is not ok", s == 1 && o.include?("review: result-form-broken (comment 1")
end
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body.sub(/^\*\*Independence:.*$/, ""))]) }
check "a result without the Independence line is not ok", s == 1 && o.include?("review: result-form-broken")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body + "\n**Independence: second-opinion only**\n")]) }
check "conflicting Independence lines are not ok", s == 1 && o.include?("review: result-form-broken")
# 正しい行と表の外の値の行が並んだ結果は、どちらの順でも止まる (2 つの script が同じ 1 行を読む。#678 の review の F1)。
["**Independence: not-established**", "**Independence: independent**", "**Independence: second-opinion only"].each do |extra|
  o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body + "\n#{extra}\n")]) }
  check "a valid line followed by an off-table line (#{extra}) is not ok", s == 1 && o.include?("review: result-form-broken (comment 1")
  o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body.sub(/^\*\*Independence:/) { "#{extra}\n**Independence:" })]) }
  check "an off-table line followed by a valid line (#{extra}) is not ok", s == 1 && o.include?("review: result-form-broken (comment 1")
end
# 正しい古い結果の後ろの、独立でない結果が決める (前の承認に戻らない)。
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "me", result_body(independence: "second-opinion only"))]) }
check "a later second-opinion result decides", s == 1 && o.include?("review: independence-mismatch (comment 2")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(independence: "second-opinion only")), comment(2, "me", result_body)]) }
check "a later independent result decides", s == 0 && o.include?("comment 2")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body), comment(2, "someone", result_body(independence: "second-opinion only"))]) }
check "another author's second-opinion result is not read", s == 0 && o.include?("comment 1")
# author の違う組は、routing の reviewer が同じでも合わない。
o, _e, s, = run_case(routing_out: "reviewer: claude (author=opencode(openai), 2 commit(s))\n") { |m| set_comments(m, [comment(1, "me", result_body(reviewer: "Claude", independence: "cross-review verified (author=opencode(other))"))]) }
check "an OpenCode (OpenAI) PR with an OpenCode (other) independence is not ok", s == 1 && o.include?("review: independence-mismatch")
# Dependabot の PR: pin-check の結果は deterministic check、Claude の review は cross-review verified (author=bot(dependabot))。
o, _e, s, = run_case(routing_out: bot_routing) { |m| set_pull(m, "user", DEPENDABOT); set_comments(m, [comment(1, "me", result_body(reviewer: "Claude", independence: PIN_INDEP))]) }
check "the pin-check value on a Claude review of a Dependabot PR is not ok", s == 1 && o.include?("review: independence-mismatch")
o, _e, s, = run_case(routing_out: bot_routing) { |m| set_pull(m, "user", DEPENDABOT); set_comments(m, [comment(1, "me", result_body(reviewer: "personal-dependabot-pin-check", independence: BOT_INDEP))]) }
check "the cross-review value on a pin-check result is not ok", s == 1 && o.include?("review: independence-mismatch")
o, _e, s, = run_case(routing_out: bot_routing) { |m| set_pull(m, "user", DEPENDABOT); set_comments(m, [comment(1, "me", result_body(reviewer: "personal-dependabot-pin-check", independence: "second-opinion only"))]) }
check "second-opinion on a pin-check result is not ok", s == 1 && o.include?("review: independence-mismatch")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(reviewer: "personal-dependabot-pin-check"))]) }
check "pin-check result is not ok for an AI-authored PR", s == 1 && o.include?("review: reviewer-mismatch")
o, _e, s, = run_case(routing_out: bot_routing) { |m| set_pull(m, "user", DEPENDABOT); set_comments(m, [comment(1, "me", result_body(reviewer: "Codex"))]) }
check "Codex result is not ok for a Dependabot PR", s == 1 && o.include?("review: reviewer-mismatch")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(head: OTHER))]) }
check "a result for another head is not ok", s == 1 && o.include?("review: target-head-mismatch")
o, _e, s, = run_case { |m| set_comments(m, [comment(1, "me", result_body(ref: "develop"))]) }
check "a result for another base ref is not ok", s == 1 && o.include?("review: target-base-ref-mismatch")
o, _e, s, = run_case do |m|
  set_comments(m, [comment(1, "me", result_body(base: OTHER))])
  m["exact"]["api repos/#{REPO}/compare/#{OTHER}...#{HEAD}?per_page=1"] = ok_body("merge_base_commit" => { "sha" => MB })
end
check "another base OID with the same merge-base is ok (the base advanced)", s == 0
o, _e, s, = run_case do |m|
  set_comments(m, [comment(1, "me", result_body(base: OTHER))])
  m["exact"]["api repos/#{REPO}/compare/#{OTHER}...#{HEAD}?per_page=1"] = ok_body("merge_base_commit" => { "sha" => OTHER })
end
check "another merge-base is not ok (the diff changed)", s == 1 && o.include?("review: target-base-mismatch")
o, _e, s, = run_case do |m|
  set_comments(m, [comment(1, "me", result_body(base: OTHER))])
  m["exact"]["api repos/#{REPO}/compare/#{OTHER}...#{HEAD}?per_page=1"] = { "status" => 404 }
end
check "an unknown review base is not ok", s == 1 && o.include?("review: target-base-unknown")
o, _e, s, = run_case { |m| m["exact"]["api repos/#{REPO}/compare/#{TIP}...#{HEAD}?per_page=1"] = { "status" => 404 } }
check "an unreadable current merge-base cannot be judged", s == 2
# base の branch を書き換えた: PR の base.sha (古い) との merge-base は review のときと同じだが、今の先端との merge-base は違う。
o, _e, s, = run_case { |m| m["exact"]["api repos/#{REPO}/compare/#{TIP}...#{HEAD}?per_page=1"] = ok_body("merge_base_commit" => { "sha" => OTHER }) }
check "a rewritten base branch is not ok (compared with the current tip, not the PR's base.sha)", s == 1 && o.include?("review: target-base-mismatch")
# base の branch の名前は git の規則のまま受け付ける (文字の種類で狭めない)。URL には部分ごとに percent-encode して埋め、
# 出力には規則の形の外の名前を出さない (#665 の review の F3 と同じ型)。
set_base_ref = lambda do |m, ref, path|
  set_pull(m, "base.ref", ref)
  m["exact"].delete("api repos/#{REPO}/git/ref/heads/main")
  m["exact"]["api repos/#{REPO}/git/ref/heads/#{path}"] = ok_body("ref" => "refs/heads/#{ref}", "object" => { "type" => "commit", "sha" => TIP })
  set_comments(m, [comment(1, "me", result_body(ref: ref))])
end
o, _e, s, = run_case { |m| set_base_ref.call(m, "機能", "%E6%A9%9F%E8%83%BD") }
check "a non-ASCII base branch is read (#{s}: #{o})", s == 0 && o.include?("target: base (規則の形の外の名前) #{TIP} / head #{HEAD}") && !o.include?("機能")
o, _e, s, = run_case { |m| set_base_ref.call(m, "feature/x-1", "feature/x-1") }
check "a base branch with a slash keeps the slash in the path", s == 0 && o.include?("target: base feature/x-1 #{TIP}")
o, _e, s, = run_case { |m| set_base_ref.call(m, "a#b", "a%23b") }
check "a # in the base branch is encoded", s == 0
# 制御文字の名前でも応答は用意する (検査が無ければ ok まで進む形にし、検査だけが止めることを確かめる)。
o, _e, s, = run_case { |m| set_base_ref.call(m, "x\u0001", "x%01") }
check "a control character in the base branch cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case do |m|
  page1 = (1..100).map { |i| comment(i, "someone", "x") }
  m["exact"]["api repos/#{REPO}/issues/#{PR}/comments?per_page=100&page=1"] = ok_body(page1)
  m["exact"]["api repos/#{REPO}/issues/#{PR}/comments?per_page=100&page=2"] = ok_body([comment(101, "me", result_body)])
  set_pull(m, "comments", 101)
end
check "comments on the second page are read", s == 0 && o.include?("comment 101")
o, _e, s, = run_case { |m| set_pull(m, "comments", 4) }
check "a comment count mismatch cannot be judged", s == 2
o, _e, s, = run_case { |m| set_comments(m, [comment(2, "me", result_body), comment(1, "me", "x")]) }
check "comments out of id order cannot be judged", s == 2
o, _e, s, = run_case do |m|
  m["patterns"] << { "match" => "\\Aapi repos/#{REPO}/issues/#{PR}/comments\\?per_page=100&page=\\d+\\z",
                     "status" => 0, "body" => (1..100).map { |i| comment(i, "someone", "x") } }
  m["exact"].delete("api repos/#{REPO}/issues/#{PR}/comments?per_page=100&page=1")
  set_pull(m, "comments", 100_000)
end
check "unbounded comment pages stop at the API budget", s == 2

# 5. CI
ci_path = ->(name) { "api repos/#{REPO}/commits/#{HEAD}/check-runs?#{URI.encode_www_form('check_name' => name, 'per_page' => 100, 'page' => 1)}" }
{ "failure" => { "status" => "completed", "conclusion" => "failure" }, "pending" => { "status" => "in_progress", "conclusion" => nil } }.each do |state, run|
  o, _e, s, = run_case { |m| m["exact"][ci_path.call("self-tests (system)")] = ok_body("total_count" => 1, "check_runs" => [run.merge("name" => "self-tests (system)")]) }
  check "ci #{state} is not ok", s == 1 && o.include?("ci self-tests (system): #{state}")
end
o, _e, s, = run_case { |m| m["exact"][ci_path.call("self-tests (system)")] = ok_body("total_count" => 0, "check_runs" => []) }
check "ci missing is not ok", s == 1 && o.include?("ci self-tests (system): missing")
o, _e, s, = run_case { |m| put_baseline(m["exact"], TIP, nil) }
check "no repo-baseline.json is not ok", s == 1 && o.include?("ci: ci-undefined")
# baseline が受け付ける名前は、出力の形の外でも確かめる (規則を狭めない。#665 の review の F3)。出力には名前を出さない。
o, _e, s, gh, = run_case do |m|
  text = '{"required_checks":["テスト","self-tests (3.4)"]}'
  put_baseline(m["exact"], TIP, text)
  m["exact"][ci_path.call("テスト")] = ok_body("total_count" => 1, "check_runs" => [{ "name" => "テスト", "status" => "completed", "conclusion" => "success" }])
end
check "a non-ASCII required check is checked (#{s}: #{o})", s == 0 && o.include?("ci required_checks の 1 番目 (規則の形の外の名前): success") &&
                                                        o.include?("ci self-tests (3.4): success") && !o.include?("テスト")
check "a non-ASCII check name is encoded in the query", gh.include?(ci_path.call("テスト"))
o, _e, s, = run_case do |m|
  text = '{"required_checks":[]}'
  put_baseline(m["exact"], TIP, text)
end
check "an empty required_checks cannot be judged", s == 2
o, _e, s, gh, = run_case
check "required_checks are read at the current base tip", gh.include?("api repos/#{REPO}/contents/.github/repo-baseline.json?ref=#{TIP}")
check "a repo without a declaration does not run the local checks", gh.none? { |l| l.include?("--hostname") } && !o.include?("local-checks")

# 5b. 手元の検査 (#1061)。personal-local-checks は本物を同じ directory に置き、fake gh の応答で動かす。
LOCAL_DECL = '"local_checks":[{"name":"unit","command":["scripts/check.sh","unit"],"max_seconds":60}]'
L_ONLY = "{#{LOCAL_DECL}}"
R_AND_L = "{\"required_checks\":[\"self-tests (3.4)\"],#{LOCAL_DECL}}"
R_ONLY = '{"required_checks":["self-tests (3.4)"]}'
require File.join(root, "shared/scripts/personal-local-checks.rb")
check "the labels of verify are the closed table",
      File.read(File.join(root, "docs/local-checks.md"), encoding: "UTF-8")[/^### verify.*?(?=^## )/m].lines.grep(/\A\| `/).flat_map { |l| l.split("|")[1].scan(/`([a-z-]+)`/).flatten }.sort == MP::LOCAL_CHECKS_LABELS.sort
# 先端 (tip) と head の設定 file と、head の commit の status を置く。mb を渡すと、head は先端を含まず、mb の file の commit で
# 分かれた形になる。省くと、head は先端を含む。status は [state, 宣言の本文] を古い順に渡す。省くと、tip の宣言の成功 (宣言が
# 無ければ空)。
local_map = lambda do |m, tip:, mb: :up_to_date, head: tip, statuses: nil, private_repo: true|
  statuses ||= tip.to_s.include?("local_checks") ? [["pending", tip], ["success", tip]] : []
  put_baseline(m["exact"], TIP, tip)
  put_baseline(m["exact"], HEAD, head)
  put_baseline(m["exact"], MB, mb) unless mb == :up_to_date
  [PR_BASE, TIP].each { |base| m["exact"]["api repos/#{REPO}/compare/#{base}...#{HEAD}?per_page=1"] = ok_body("merge_base_commit" => { "sha" => mb == :up_to_date ? TIP : MB }) }
  m["exact"]["api --hostname github.com user"] = ok_body("login" => "me")
  m["exact"]["api --hostname github.com repos/#{REPO}"] =
    ok_body("full_name" => REPO, "private" => private_repo, "owner" => { "login" => "me", "type" => "User" })
  m["exact"]["api --hostname github.com repos/#{REPO}/contents/.github/repo-baseline.json?ref=#{TIP}"] = m["exact"][baseline_path(TIP)]
  list = statuses.each_with_index.map do |(state, text), i|
    { "id" => i + 1, "state" => state, "context" => LocalChecks::CONTEXT, "creator" => { "login" => "me" },
      "description" => "v1 run=#{'a' * 16} decl=#{LocalChecks.parse_declaration(text).digest}" }
  end
  m["exact"]["api --hostname github.com repos/#{REPO}/commits/#{HEAD}/statuses?per_page=100&page=1"] = ok_body(list.reverse)
end
# 名前 => [local_map の引数, 期待する exit, 出る行 (括弧の説明は除く), 出ない行の頭]
local_cases = {
  "local checks alone (M03)" => [{ tip: L_ONLY }, 0, ["local-checks: success"], "ci"],
  "both (M05)" => [{ tip: R_AND_L }, 0, ["ci self-tests (3.4): success", "local-checks: success"], "local-checks-declaration"],
  "a public repo with local checks alone (M04)" => [{ tip: L_ONLY, private_repo: false }, 1, ["local-checks: not-private"], "local-checks-declaration"],
  "a public repo with both (M08)" => [{ tip: R_AND_L, private_repo: false }, 1, ["ci self-tests (3.4): success", "local-checks: not-private"], "local-checks-declaration"],
  "both but no local result (M07)" => [{ tip: R_AND_L, statuses: [] }, 1, ["ci self-tests (3.4): success", "local-checks: missing"], "local-checks-declaration"],
  "a rerun that has not finished" => [{ tip: L_ONLY, statuses: [["pending", L_ONLY], ["success", L_ONLY], ["pending", L_ONLY]] }, 1, ["local-checks: pending"], "local-checks-declaration"],
  "a failure" => [{ tip: L_ONLY, statuses: [["pending", L_ONLY], ["failure", L_ONLY]] }, 1, ["local-checks: failure"], "local-checks-declaration"],
  "a result for an older declaration" => [{ tip: L_ONLY, statuses: [["pending", L_ONLY.sub("60", "61")], ["success", L_ONLY.sub("60", "61")]] }, 1, ["local-checks: stale-declaration"], "local-checks-declaration"],
}
each_case(local_cases) { |(setup, *), m| local_map.call(m, **setup) }.each do |name, (_setup, code, shown, hidden), (o, e, s, *)|
  check "#{name} exits #{code} (#{s}: #{o}#{e})", s == code && shown.all? { |line| o.include?("#{line}\n") } && o.lines.none? { |l| l.start_with?("ci: ", hidden) }
  no_canary(name, o, e)
end
o, _e, s, = run_case { |m| local_map.call(m, tip: R_AND_L); m["exact"][ci_path.call("self-tests (3.4)")] = ok_body("total_count" => 0, "check_runs" => []) }
check "a missing CI is not covered by the local checks (M06)", s == 1 && o.include?("ci self-tests (3.4): missing") && o.include?("local-checks: success")

# 宣言のある repo では、head が先端を含まない PR を止める。含まないと、両側の file を見比べても merge の結果は分からない。
# ほかの条件と手元の検査は、すべて満たしている。
lines = ->(*items) { items.join("\n") }
required = ->(*names) { lines.call('{"required_checks":[', *names, "]}") }
command = ->(*args) { lines.call('{"local_checks":[{"name":"all","command":[', *args, "]}]}") }
behind = {
  "the same file on both sides" => { tip: L_ONLY, mb: L_ONLY },
  "a declaration changed only on the base (M10)" => { tip: L_ONLY, mb: L_ONLY.sub("60", "61"), head: L_ONLY.sub("60", "61") },
  "a declaration added on the base" => { tip: R_AND_L, mb: R_ONLY, head: R_ONLY },
  "a declared file added or moved into place on the base" => { tip: L_ONLY, mb: nil, head: nil },
  "the same declaration added on both sides" => { tip: L_ONLY, mb: R_ONLY, head: L_ONLY },
  "a declaration changed only by the PR" => { tip: L_ONLY, mb: L_ONLY, head: R_ONLY },
  # Git は、離れた行の変更を競合なしに混ぜる。前者は head と merge-base の値が、後者は head と先端の値が同じなのに、結果が変わる。
  "a line that the base turned into a command" => {
    mb: required.call('"check",', '"unit",', '"ui"'), tip: command.call('"check",', '"unit",', '"ui"'),
    head: required.call('"check",', '"lint",', '"ui"')
  },
  "the same arguments removed on other lines" => {
    mb: command.call('"make",', '"clean", "test",', '"clean",', '"test", "clean",', '"package"'), tip: command.call('"make",', '"clean",', '"test", "clean",', '"package"'),
    head: command.call('"make",', '"clean", "test",', '"clean",', '"package"')
  },
  "a head that breaks the file" => { tip: L_ONLY, mb: R_ONLY, head: "{" },
}
each_case(behind) { |setup, m| local_map.call(m, **setup) }.each do |name, _setup, (o, e, s, *)|
  check "a declared repo with #{name} needs the base tip in the head (#{s}: #{o}#{e})",
        s == 1 && o.include?("local-checks: success\n") && o.scan(/^local-checks-declaration: \S+/) == ["local-checks-declaration: behind-base"] && !o.include?("merge-preflight: ok")
end

# 宣言を変える PR と足す PR は、ほかの条件をすべて満たしても止める (M09)。
changing = {
  "changes a command" => { tip: L_ONLY, head: L_ONLY.sub("check.sh", "other.sh") },
  "changes a limit" => { tip: L_ONLY, head: L_ONLY.sub("60", "61") },
  "removes the key" => { tip: R_AND_L, head: R_ONLY },
  "removes the file" => { tip: R_AND_L, head: nil },
  "removes the directory" => { tip: R_AND_L, head: :no_dir },
  "changes only the required checks of a declared file" => { tip: R_AND_L, head: R_AND_L.sub('"self-tests (3.4)"', '"self-tests (3.4)","x"') },
  "changes only the format of a declared file (M11)" => { tip: L_ONLY, head: JSON.pretty_generate(JSON.parse(L_ONLY)) },
  "puts the declaration in a form that verify refuses" => { tip: L_ONLY, head: '{"local_checks":["x"]}' },
  "breaks a declared file" => { tip: L_ONLY, head: "{" },
  # contents API の応答は、本文も OID も先端と同じになる。
  "turns a declared file into a symlink to a file named like its text" => { tip: L_ONLY, head: symlink(L_ONLY, L_ONLY) },
  "makes a declared file executable" => { tip: L_ONLY, head: executable(L_ONLY) },
  "adds the first declaration" => { tip: R_ONLY, head: R_AND_L },
  "adds the first file" => { tip: nil, head: L_ONLY },
  "adds the first declaration from an older base" => { tip: R_ONLY, mb: R_ONLY, head: R_AND_L },
  "adds a declaration to a file that the base has changed" => { tip: "#{R_ONLY} ", mb: R_ONLY, head: R_AND_L },
  # merge-base が 2 つあると、compare が返す 1 つと head が同じでも、PR が宣言を戻していることがある。
  "has a declaration that one of the merge-bases has" => { tip: R_ONLY, mb: R_AND_L, head: R_AND_L },
  "adds the key in an escaped form" => { tip: R_ONLY, head: R_AND_L.sub("local_checks", 'loc\\u0061l\\u005Fchecks') },
}
# 標準の JSON に無い書き方も、この Ruby の JSON が key として読むなら止める。読めないなら、判定できない。
odd = R_AND_L.sub("local_checks", 'local\\_checks')
odd_is_read = begin
  JSON.parse(odd).key?("local_checks")
rescue JSON::ParserError
  false
end
changing["adds the key with an escape outside the standard"] = { tip: R_ONLY, head: odd } if odd_is_read
each_case(changing) { |setup, m| local_map.call(m, **setup) }.each do |name, _setup, (o, e, s, *)|
  check "a PR that #{name} is left to a human (#{s}: #{o}#{e})",
        s == 1 && o.scan(/^local-checks-declaration: \S+/) == ["local-checks-declaration: changed"] && !o.include?("merge-preflight: ok")
end

# 宣言の無い repo では、head が先端を含むことを求めない。
broken = '{"required_checks":[]}'
big = JSON.generate("required_checks" => ["x" * (70 * 1024)])
keeping = {
  "leaves the file alone" => { tip: R_ONLY },
  "leaves the file alone on an older base" => { tip: R_ONLY, mb: R_ONLY },
  "changes only the required checks" => { tip: R_ONLY, head: R_ONLY.sub('"self-tests (3.4)"', '"self-tests (3.4)","x"') },
  "names a required check local_checks" => { tip: R_ONLY, head: '{"required_checks":["self-tests (3.4)","local_checks"]}' },
  "removes the file" => { tip: R_ONLY, head: nil },
  "removes the directory" => { tip: R_ONLY, head: :no_dir },
  "replaces the directory with a symlink" => { tip: R_ONLY, head: :dir_is_link },
  "makes the file executable" => { tip: R_ONLY, head: executable(R_ONLY) },
  "adds the file that the base has added" => { tip: R_ONLY, mb: nil, head: R_ONLY },
  "is older than the file" => { tip: R_ONLY, mb: nil, head: nil },
  "repairs the file" => { tip: R_ONLY, mb: broken, head: "#{R_ONLY} " },
}
each_case(keeping) { |setup, m| local_map.call(m, **setup) }.each do |name, _setup, (o, e, s, *)|
  check "a PR that #{name} passes in a repo without a declaration (#{s}: #{o}#{e})", s == 0 && !o.include?("local-checks")
end

# 判定できないとき (M12・M13)。required_checks が成功していても、省いて通さない。
failed = { "status" => 1 }
# 応答の一覧から計算する OID の、実物の Git (git mktree --missing) の値。
check "the fixtures have the OID that Git gives",
      tree_oid([item(".github", "040000", "7" * 40), item("1 2", "160000", "5" * 40), item("a b", "100755", "6a" * 20), item("あ", "120000", "8" * 40)]) == "c246a20447b08f28b32295937b9f52158d019260"
# 先端に宣言が無く、head が宣言を足した形で、head の応答の一覧を書き換える。書き換えに気づかなければ、「file が無い」か「先端と同じ」と
# 読んで通すか、読めないはずの一覧で判定する。
root_change = ->(&change) { ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); change.call(root_items(m["exact"], HEAD), m) } }
github_change = ->(&change) { ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); change.call(github_items(m["exact"], HEAD), m) } }
named = ->(items, name) { items.find { |i| i["path"] == name } }
# R_AND_L の contents の応答の本文を、同じ長さで宣言の無い JSON に替える。
hide_text = ->(m, sha) { m["exact"][baseline_path(sha)]["body"]["content"] = [R_ONLY.ljust(R_AND_L.bytesize)].pack("m") }
unreadable = {
  "a declaration that verify refuses" => ->(m) { local_map.call(m, tip: '{"required_checks":["self-tests (3.4)"],"local_checks":["x"]}', statuses: []) },
  "a head that breaks the file" => ->(m) { local_map.call(m, tip: R_ONLY, head: "{") },
  "a head that turns the file into a symlink" => ->(m) { local_map.call(m, tip: R_ONLY, head: symlink("a.json", R_ONLY)) },
  "a head that turns the file into a symlink to a file named like its text" => ->(m) { local_map.call(m, tip: R_ONLY, head: symlink(R_ONLY, R_ONLY)) },
  "a head that turns a symlink into a file with its target" => ->(m) { local_map.call(m, tip: R_ONLY, mb: symlink("a.json", R_ONLY), head: "a.json") },
  "a head that turns the file into a directory" => ->(m) { local_map.call(m, tip: R_ONLY, head: DIRECTORY) },
  "a head that turns the file into a submodule" => ->(m) { local_map.call(m, tip: R_ONLY, head: SUBMODULE) },
  "a head with a file over the limit" => ->(m) { local_map.call(m, tip: R_ONLY, head: big) },
  "a head that is older than the repair of the file" => ->(m) { local_map.call(m, tip: R_ONLY, mb: broken, head: broken) },
  "a declared base whose file is a symlink" => ->(m) { local_map.call(m, tip: symlink("a.json", L_ONLY), statuses: [["pending", L_ONLY], ["success", L_ONLY]]) },
  "a base whose file is a symlink" => ->(m) { local_map.call(m, tip: symlink("a.json", R_ONLY)) },
  "a base whose file is a directory" => ->(m) { local_map.call(m, tip: DIRECTORY, head: R_ONLY) },
  # personal-local-checks は github.com だけを読む。別の host の同じ名前の repo に、その結果を使わない。
  "a declared repo on another host" => ->(m) { local_map.call(m, tip: L_ONLY); set_pull(m, "url", "https://ghe.example.invalid/api/v3/repos/#{REPO}/pulls/#{PR}") },
  # tree と contents の応答がそろわない、読めない、形が外れるとき。
  "a file whose contents are missing" => ->(m) { local_map.call(m, tip: R_ONLY); m["exact"][baseline_path(TIP)] = { "status" => 404 } },
  "contents of another file" => ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); m["exact"][baseline_path(HEAD)] = file_body(R_ONLY) },
  # 応答の sha と size は tree の項目と合い、本文だけが違う。気づかなければ、宣言が無いと読んで通す。
  "a head's contents whose text hides the declaration" => ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); hide_text.call(m, HEAD) },
  "a base's contents whose text hides the declaration" => ->(m) { local_map.call(m, tip: R_AND_L, head: R_ONLY); hide_text.call(m, TIP) },
  "a failure to read the head's commit" => ->(m) { local_map.call(m, tip: R_AND_L); m["exact"][commit_path(HEAD)] = failed },
  "a commit response for another commit" => ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); m["exact"][commit_path(HEAD)] = m["exact"][commit_path(TIP)] },
  "a commit without its tree" => ->(m) { local_map.call(m, tip: R_ONLY); m["exact"][commit_path(HEAD)]["body"].delete("tree") },
  "a commit whose tree OID has one more character" => ->(m) { local_map.call(m, tip: R_ONLY); m["exact"][commit_path(HEAD)]["body"]["tree"]["sha"] += "?" },
  "a failure to read the head's tree" => ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); m["exact"][tree_path(m["exact"][commit_path(HEAD)]["body"]["tree"]["sha"])] = failed },
  "a failure to read the head's file" => ->(m) { local_map.call(m, tip: R_ONLY, head: "#{R_ONLY} "); m["exact"][baseline_path(HEAD)] = failed },
  "a tree that is not a list" => ->(m) { local_map.call(m, tip: R_ONLY, head: R_AND_L); m["exact"][tree_path(m["exact"][commit_path(HEAD)]["body"]["tree"]["sha"])]["body"]["tree"] = "x" },
  # 一覧が、読んだ tree のものでないとき。
  "a list that is cut short" => github_change.call { |items, _m| items.clear },
  "a list with an item that is not an object" => github_change.call { |items, _m| items << "x" },
  "a list whose item has no path" => github_change.call { |items, _m| named.call(items, "repo-baseline.json").delete("path") },
  "a list whose item has another name" => github_change.call { |items, _m| named.call(items, "repo-baseline.json")["path"] = "git~1" },
  "a list whose directory has another name" => root_change.call { |items, _m| named.call(items, ".github")["path"] = ".GitHub" },
  "a list whose directory has another mode" => root_change.call { |items, _m| named.call(items, ".github")["mode"] = "120000" },
  "a list whose item has the OID of the base's file" => github_change.call { |items, _m| named.call(items, "repo-baseline.json")["sha"] = blob_oid(R_ONLY) },
  "a list that begins with the base's file" => github_change.call { |items, m| items.unshift(named.call(github_items(m["exact"], TIP), "repo-baseline.json")) },
  # 別の一覧でも、項目をつないだ中身は、読んだ tree と同じになる形。
  "a list that hides the file in the name before it" => github_change.call do |items, _m|
    file = items.delete(named.call(items, "repo-baseline.json"))
    before = named.call(items, "c")
    before["path"] = "c\0#{[before["sha"]].pack("H*").force_encoding("UTF-8")}100644 repo-baseline.json"
    before["sha"] = file["sha"]
  end,
  "a list whose mode has a part of the name" => github_change.call { |items, _m| named.call(items, "a b").merge!("mode" => "100755 a", "path" => "b") },
  "a list whose mode has one more zero" => github_change.call { |items, _m| named.call(items, "a b")["mode"] = "0100755" },
  "a list whose mode is a number" => github_change.call { |items, _m| named.call(items, "a b")["mode"] = 100755 },
  "a list whose OID is in upper case" => github_change.call { |items, _m| named.call(items, "a b")["sha"] = "6A" * 20 },
  "a list whose OID lacks the last zero" => github_change.call { |items, _m| named.call(items, "あ")["sha"] = "80" * 19 + "8" },
  # verify が読み直した本文だけが、古い成功と合う前の宣言になっている。
  "a declaration that verify reads in another form" => lambda do |m|
    old = L_ONLY.sub("60", "61")
    local_map.call(m, tip: L_ONLY, statuses: [["pending", old], ["success", old]])
    m["exact"]["api --hostname github.com repos/#{REPO}/contents/.github/repo-baseline.json?ref=#{TIP}"] = file_body(old)
  end,
  # UTF-8 として読めない名前 (Latin-1 の é) は、JSON の応答では元の byte に戻せない。設定と関係の無い file でも止まる (docs の限界)。
  "a repo with a name that is not UTF-8" => lambda do |m|
    put_root(m["exact"], HEAD, [*root_items(m["exact"], HEAD), item("caf\xE9.txt".b, "100644", "8" * 40)])
    root_items(m["exact"], HEAD).last["path"] = "café.txt"
  end,
  # OID の合う一覧でも、読み方が決まらない tree。
  "a head's directory of an unknown mode" => lambda do |m|
    local_map.call(m, tip: R_ONLY, head: R_AND_L)
    put_root(m["exact"], HEAD, root_items(m["exact"], HEAD).map { |i| i["path"] == ".github" ? i.merge("mode" => "040755") : i })
  end,
  "a head's tree that has the directory twice" => lambda do |m|
    local_map.call(m, tip: R_ONLY, head: R_AND_L)
    put_root(m["exact"], HEAD, [named.call(root_items(m["exact"], TIP), ".github"), *root_items(m["exact"], HEAD)])
  end,
}
unreadable["an escape that is not read"] = ->(m) { local_map.call(m, tip: R_ONLY, head: odd) } unless odd_is_read
each_case(unreadable) { |change, m| change.call(m) }.each do |name, _change, (o, e, s, *)|
  # 想定外の error でも exit 2 になるので、決まった理由で止まったことも見る。
  check "#{name} cannot be judged (#{s}: #{o}#{e})", s == 2 && o.empty? && !e.include?("unexpected error")
  no_canary(name, o, e)
end
# commit の応答の OID は、形が外れていれば API の path に使わない。
_o, _e, s, gh, = run_case { |m| m["exact"][commit_path(TIP)]["body"]["tree"]["sha"] = "x?y" }
check "a tree OID of another form is not read", s == 2 && gh.none? { |l| l.include?("x?y") }
# API の上限 (88 回)。宣言を足す前の上限 (80 回) で判定できた 70 件の check は、設定 file を最も多く読むときも判定できる。
many = lambda do |m, count|
  names = Array.new(count) { |i| "check-#{i}" }
  text = JSON.generate("required_checks" => names)
  local_map.call(m, tip: text, mb: R_ONLY, head: "#{text} ")
  names.each { |name| m["exact"][ci_path.call(name)] = ok_body("total_count" => 1, "check_runs" => [{ "name" => name, "status" => "completed", "conclusion" => "success" }]) }
end
fits, over = each_case("70 checks" => 70, "72 checks" => 72) { |count, m| many.call(m, count) }.map(&:last)
check "seventy checks fit in the limit (#{fits[2]}: #{fits[1]} #{fits[3].size})", fits[2] == 0 && fits[3].size == 87
check "more calls than the limit cannot be judged (#{over[2]} #{over[3].size})", over[2] == 2 && over[0].empty? && over[3].size == 88
# personal-local-checks の出力と exit の組が決まった形でなければ判定できない。
stubbed = File.join(tmp, "stubbed")
FileUtils.cp_r(deploy, stubbed)
stub = File.join(stubbed, "personal-local-checks")
[["local-checks: success", 1], ["local-checks: missing", 0], ["local-checks: unknown-label", 1], ["local-checks: success\nlocal-checks: success", 0],
 ["", 0], ["", 2], ["x\nlocal-checks: success", 0]].each do |text, code|
  File.write(stub, "#!/bin/sh\nprintf '%s\\n' '#{text}'\nprintf '%s\\n' \"$*\" > \"$0.args\"\nexit #{code}\n")
  o, e, s, = run_case(deploy_dir: stubbed) { |m| local_map.call(m, tip: R_AND_L) }
  check "verify that says #{text.inspect} with exit #{code} cannot be judged (#{s})", s == 2 && o.empty? && e.include?("personal-local-checks")
end
check "verify is pinned to the base tip, the head, and the file", File.read("#{stub}.args") == "verify --repo #{REPO} --base-oid #{TIP} --head-oid #{HEAD} --file-oid #{blob_oid(R_AND_L)}\n"
FileUtils.rm_f(stub)
o, _e, s, = run_case(deploy_dir: stubbed) { |m| local_map.call(m, tip: R_AND_L) }
check "a declared repo without the script cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case(deploy_dir: stubbed)
check "a repo without a declaration does not need the script (M02)", s == 0

# 6. merge state
o, _e, s, = run_case { |m| set_pull(m, "mergeable_state", "blocked") }
check "blocked is not ok", s == 1 && o.include?("merge-state: blocked")
check "not ok prints no head line for the merge", !o.include?("head: ") && o.end_with?("merge-preflight: not ok\n")
o, _e, s, = run_case { |m| set_pull(m, "mergeable_state", "surprise") }
check "an unknown state value is shown as other", s == 1 && o.include?("merge-state: other")
o, _e, s, = run_case { |m| set_pull(m, "mergeable_state", "unknown") }
check "unknown cannot be judged", s == 2
o, _e, s, = run_case { |m| set_pull(m, "mergeable_state", "unknown"); set_pull(m, "mergeable_state", "clean", only_second: true) }
check "the state is read from the last pull", s == 0

# 7. snapshot
o, _e, s, = run_case { |m| set_pull(m, "head.sha", OTHER, only_second: true) }
check "a moved head cannot be judged", s == 2 && o.empty?
o, _e, s, = run_case { |m| set_pull(m, "comments", 4, only_second: true) }
check "a new comment during the check cannot be judged", s == 2
o, _e, s, = run_case do |m|
  first = m["exact"]["api repos/#{REPO}/git/ref/heads/main"]
  m["exact"]["api repos/#{REPO}/git/ref/heads/main"] = { "seq" => [first, ok_body("ref" => "refs/heads/main", "object" => { "type" => "commit", "sha" => OTHER })] }
end
check "a moved base tip cannot be judged", s == 2

# 隣の script が無い・使えない、usage、gh の失敗
bare = File.join(ARGV[2], "bare")
FileUtils.mkdir_p(bare)
FileUtils.cp(File.join(ARGV[2], "deploy", "personal-merge-preflight"), bare)
o, e, s, = run_case(deploy_dir: bare)
check "a missing routing preflight cannot be judged", s == 2 && e.include?("personal-review-routing-preflight")
FileUtils.cp(File.join(ARGV[2], "deploy", "personal-review-routing-preflight"), bare)
o, e, s, = run_case(deploy_dir: bare)
check "a missing work-marker-check cannot be judged", s == 2 && e.include?("personal-work-marker-check")
[[[], "no args"], [[PR], "no --repo"], [[PR, "--repo"], "--repo without value"], [[PR, "--repo", "bad repo"], "bad repo"],
 [["x", "--repo", REPO], "non-numeric PR"], [[PR, "13", "--repo", REPO], "extra arg"], [["--repo", REPO], "no PR"]].each do |args, label|
  o, e, s, gh, = run_case(args: args)
  check "usage: #{label}", s == 2 && o.empty? && e.include?("usage:") && gh.empty?
end
o, e, s, = run_case { |m| m["exact"].delete("api repos/#{REPO}/pulls/#{PR}") }
check "a gh failure cannot be judged", s == 2 && o.empty?
no_canary("gh failure", o, e)

exit(@failed.zero? ? 0 : 1)
RUBY

# 配線: 運用 instruction の merge の節が、この script を呼び、出力の head を merge に渡す (文言の検査で、振る舞いの保証ではない)。
rules="$repo_root/shared/instructions/personal-operating-rules.md"
grep -qF "\`personal-merge-preflight <PR番号> --repo <owner/repo>\`" "$rules" || fail "the merge rules should call personal-merge-preflight"
grep -qF "\`--match-head-commit\` には出力の \`head:\` の OID を渡し" "$rules" || fail "the merge rules should pass the checked head to --match-head-commit"
# 人の確認を待つ PR の label (#1031)。docs の command が付ける label は、script が見る label と同じ。
grep -qxF "gh pr edit \"\$pr\" --repo \"\$repo\" --add-label merge-hold" "$repo_root/docs/merge-preflight.md" || fail "the docs should add the merge-hold label"

echo "ok: merge-preflight-test"
