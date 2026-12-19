#!/bin/sh
# personal-ci-check.rb の self-test (#541)。
# 規則の判定 (check_workflow) は require して直接、CLI は tmp の git repo に commit した workflow で確かめる。CLI の
# 出力は personal-repo-audit の findings.schema.json に当て (型・required・additionalProperties・enum)、HEAD の
# commit だけを読む (作業ツリーの未 commit の変更を読まない) ことも確かめる。git の global / system の設定と hook は
# tmp の設定に差し替える。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
src="$repo_root/shared/scripts/personal-ci-check.rb"
schema="$repo_root/shared/skills/personal-repo-audit/findings.schema.json"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

[ -f "$src" ] || fail "missing $src"
[ -f "$schema" ] || fail "missing $schema"

# 最初の git より前に、親から継承した git の環境変数 (GIT_DIR や GIT_INDEX_FILE など、repo や index や設定を選ぶもの) を
# 外す。fixture を作る git が、親の repo や index に触れないようにする (#987)。環境変数を検査する case は env: で 1 つずつ渡す。
# 一覧は 1 つの command (Ruby の ENV.keys) で名前だけを読み、その command が失敗したら最初の git より前に終わる。
# env の出力を sed に通す形は、値に不正な byte があると sed が途中で止まり、env が失敗しても pipeline は成功しうるため。
# 名前は shell で unset できる形 (英数字と _) に限る。git が読む変数は、どれもこの形をしている。
_git_vars=$(ruby -e 'puts ENV.keys.grep(/\AGIT_[A-Za-z0-9_]*\z/)') || fail "GIT_ で始まる環境変数の一覧を作れない"
for _git_var in $_git_vars; do
  unset "$_git_var"
done
unset _git_var _git_vars
GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_SYSTEM
GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_GLOBAL
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
git config --file "$GIT_CONFIG_GLOBAL" core.hooksPath /dev/null
git config --file "$GIT_CONFIG_GLOBAL" core.excludesFile /dev/null

ruby -r"$script_dir/lib/check_helper" - "$src" "$schema" "$tmp" <<'RUBY'
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "digest"
require "time"
src, schema_path, tmp = ARGV
require src

CC = CiCheck
SCHEMA = JSON.parse(File.read(schema_path))

# ---- 規則の判定 (check_workflow) ----

def check_wf(content, path = ".github/workflows/ci.yml")
  CC.check_workflow(path, content)
end

def file_error(content)
  check_wf(content)
  nil
rescue CC::FileError => e
  e.message
end

def fps(result)
  result[:findings].map { |f| f["fingerprint"] }
end

# timeout の無い job は所見。場所は jobs の key の行、fingerprint は path@job#topic。
r = check_wf(<<~YAML)
  name: ci
  on: push
  jobs:
    build:
      runs-on: ubuntu-latest
      timeout-minutes: 10
      steps: [{ run: "true" }]
    test:
      runs-on: ubuntu-latest
      steps: [{ run: "true" }]
YAML
check("timeout-missing: only the job without timeout-minutes", fps(r) == [".github/workflows/ci.yml@test#timeout-missing"])
f = r[:findings].first
check("timeout-missing: location is the job key line", f["locations"] == [".github/workflows/ci.yml:8"])
check("timeout-missing: kind/severity/confidence/dimension",
      [f["kind"], f["severity"], f["confidence"], f["dimension"]] == ["debt", "medium", "確証", "ci"])
check("timeout-missing: no decision needed", f["needs_decision"] == false && f["decision_reason"] == "")
check("push-only workflow: no concurrency proposal", r[:not_problems].empty?)

# 値が空 (null) の timeout-minutes は無いとみなす。式の値は在るとみなす。
r = check_wf(<<~YAML)
  on: push
  jobs:
    a:
      runs-on: ubuntu-latest
      timeout-minutes:
    b:
      runs-on: ubuntu-latest
      timeout-minutes: ${{ inputs.minutes }}
YAML
check("null timeout-minutes is missing, expression is present", fps(r) == [".github/workflows/ci.yml@a#timeout-missing"])

# reusable workflow を呼ぶ job は timeout を書けないので所見にせず、not_problems に出す。
r = check_wf(<<~YAML)
  on: push
  jobs:
    call:
      uses: ./.github/workflows/reusable.yml
    remote:
      uses: example/other/.github/workflows/x.yml@v1
YAML
check("reusable caller jobs: no finding", r[:findings].empty?)
check("reusable caller jobs: not_problems with the job line",
      r[:not_problems].map { |n| n["location"] } == [".github/workflows/ci.yml:3", ".github/workflows/ci.yml:5"])
check("reusable caller jobs: the uses value is not echoed",
      !JSON.generate(r).include?("example/other"))

# pull_request の workflow に concurrency が無ければ proposal (判断が要る)。
pr_jobs = <<~YAML
  jobs:
    a:
      runs-on: ubuntu-latest
      timeout-minutes: 5
    b:
      runs-on: ubuntu-latest
      timeout-minutes: 5
YAML
r = check_wf("on: [push, pull_request]\n" + pr_jobs)
check("pull_request without concurrency: proposal", fps(r) == [".github/workflows/ci.yml#concurrency-missing"])
f = r[:findings].first
check("concurrency-missing: kind/severity", [f["kind"], f["severity"]] == ["proposal", "low"])
check("concurrency-missing: needs a decision", f["needs_decision"] == true && !f["decision_reason"].empty?)
check("concurrency-missing: location is the file", f["locations"] == [".github/workflows/ci.yml"])

# on の書き方 (文字列・配列・mapping) のどれでも pull_request を読む。
check("on as a string", fps(check_wf("on: pull_request\n" + pr_jobs)) == [".github/workflows/ci.yml#concurrency-missing"])
check("on as a mapping", fps(check_wf("on:\n  pull_request:\n    branches: [main]\n  push:\n" + pr_jobs)) ==
      [".github/workflows/ci.yml#concurrency-missing"])
check("on as a quoted key", fps(check_wf("\"on\": pull_request\n" + pr_jobs)) == [".github/workflows/ci.yml#concurrency-missing"])
check("pull_request_target alone is not pull_request", check_wf("on: pull_request_target\n" + pr_jobs)[:findings].empty?)

# concurrency は top level か、すべての job にあれば足りる。一部の job だけなら proposal。
check("top-level concurrency", check_wf("on: pull_request\nconcurrency: ci-${{ github.ref }}\n" + pr_jobs)[:findings].empty?)
all_jobs = <<~YAML
  on: pull_request
  jobs:
    a:
      runs-on: ubuntu-latest
      timeout-minutes: 5
      concurrency: a-${{ github.ref }}
    b:
      runs-on: ubuntu-latest
      timeout-minutes: 5
      concurrency:
        group: b-${{ github.ref }}
        cancel-in-progress: true
YAML
check("concurrency on every job", check_wf(all_jobs)[:findings].empty?)
some_jobs = all_jobs.sub("    concurrency: a-${{ github.ref }}\n", "")
check("fixture: the job-level concurrency was removed", some_jobs != all_jobs)
check("concurrency on only some jobs: proposal", fps(check_wf(some_jobs)) == [".github/workflows/ci.yml#concurrency-missing"])

# anchor と alias を受け付ける (GitHub が workflow で受け付ける)。日付の literal も読める。
r = check_wf(<<~YAML)
  on: push
  env:
    since: 2026-01-01
  jobs:
    a:
      runs-on: ubuntu-latest
      timeout-minutes: &t 5
    b:
      runs-on: ubuntu-latest
      timeout-minutes: *t
YAML
check("aliases and date literals are accepted", r[:findings].empty?)

# 確かめられない形は FileError (ずれ無しに倒さない)。
check("invalid YAML", file_error("on: [push\njobs: {}\n") == "YAML として読めない (Psych::SyntaxError)")
check("ruby object tag", file_error("on: push\njobs: !ruby/object:Object {}\n") == "明示の tag は読まない")
check("empty file", file_error("") == "YAML の文書が 1 つでない")
# safe_load は先頭の文書しか読まないので、後ろの文書の構文の誤りも、2 つ目の文書も確かめられないにする。
ok_doc = "on: push\njobs:\n  a:\n    runs-on: x\n    timeout-minutes: 5\n"
check("a broken second document", file_error(ok_doc + "---\n[\n") == "YAML として読めない (Psych::SyntaxError)")
check("two documents", file_error(ok_doc + "---\n" + ok_doc) == "YAML の文書が 1 つでない")
# 書かれた key と load 後の key が 1 対 1 でない形 (後の値で上書き・解決で衝突・merge key)。
check("duplicate plain on", file_error("on: pull_request\non: push\n" + pr_jobs) == "key が重なる")
check("plain on and quoted on", file_error("on: push\n\"on\": pull_request\n" + pr_jobs) == "key が重なる")
check("on and true collide", file_error("on: push\ntrue: pull_request\n" + pr_jobs) == "key が YAML の解決で重なる")
# 衝突が mapping の最後にあると、並びがずれても後ろに mapping が無い (件数の比較だけが止める)。
check("on and true collide at the end", file_error(pr_jobs + "on: push\ntrue: pull_request\n") == "key が YAML の解決で重なる")
check("duplicate job ids", file_error("on: push\njobs:\n  a:\n    runs-on: x\n  a:\n    runs-on: y\n") == "key が重なる")
check("duplicate nested key", file_error("on: push\njobs:\n  a:\n    timeout-minutes: 5\n    timeout-minutes:\n") == "key が重なる")
check("merge key", file_error("base: &b {runs-on: x}\non: push\njobs:\n  a:\n    <<: *b\n    timeout-minutes: 5\n") ==
      "merge key (<<) は読まない")
check("alias key", file_error("k: &k name\non: push\njobs:\n  a:\n    *k : x\n    timeout-minutes: 5\n") ==
      "mapping の key が scalar でない")
# 明示の tag は型や構造を変えるので、どこにあっても読まない (!!omap の sequence は mapping に読まれ、重なった key が
# 後の値で上書きされる)。
omap = "!!omap\n- on: pull_request\n- on: push\n- jobs:\n    build:\n      runs-on: x\n      timeout-minutes: 5\n"
check("!!omap", file_error(omap) == "明示の tag は読まない")
check("tag on a value", file_error("on: push\njobs:\n  a:\n    runs-on: x\n    timeout-minutes: !!str 5\n") == "明示の tag は読まない")
check("tag on a key", file_error("!!str on: push\njobs:\n  a:\n    runs-on: x\n    timeout-minutes: 5\n") == "明示の tag は読まない")
# 深い入れ子は、再帰する読み込みの前に止める (SystemStackError にしない)。workflow の普通の深さは読める。
nested = ->(n) { "on: push\njobs:\n  a:\n    runs-on: x\n    timeout-minutes: 5\n    env:\n      X: " + ("[" * n) + ("]" * n) + "\n" }
# 落ちたときに版の違いを追えるよう、読んでいる libyaml の版を出す (#880)。
warn "note: libyaml #{Psych::LIBYAML_VERSION}"
deep_error = file_error(nested.call(100_000))
check("deep nesting (#{deep_error.inspect}、libyaml #{Psych::LIBYAML_VERSION})", deep_error == "入れ子が深すぎる (64 段まで)")
check("moderate nesting is read", file_error(nested.call(40)).nil?)
# libyaml は 0.2.6 から、scanner が入れ子 1000 段で止まる (problem は "exceeded maximum nesting depth")。scanner は先を
# 読むので、深い flow の入れ子は DepthGuard が上限を検出する前に Psych::SyntaxError になる。手元の libyaml の版によらず確かめるため、
# parse の失敗を差し替えて、DepthGuard と同じ理由に揃うことと、ほかの構文の誤りは今の理由のままであることを見る (#880)。
def with_parse_error(problem)
  original = Psych::Parser.instance_method(:parse)
  Psych::Parser.send(:define_method, :parse) do |*|
    raise Psych::SyntaxError.new("ci.yml", 6, 1027, 1100, problem, "while increasing flow level")
  end
  yield
ensure
  Psych::Parser.send(:define_method, :parse, original)
end
with_parse_error("exceeded maximum nesting depth") do
  check("libyaml の入れ子の上限は同じ理由", file_error("on: push\n") == "入れ子が深すぎる (64 段まで)")
end
with_parse_error("found unexpected end of stream") do
  check("ほかの構文の誤りは YAML として読めない", file_error("on: push\n") == "YAML として読めない (Psych::SyntaxError)")
end
check("parse の差し替えを戻した", file_error(nested.call(40)).nil?)
check("top level is a list", file_error("- a\n") == "top level が mapping でない")
check("jobs missing", file_error("on: push\n") == "jobs が mapping でない")
check("jobs empty", file_error("on: push\njobs: {}\n") == "jobs が mapping でない")
check("job id outside the rule", file_error("on: push\njobs:\n  \"bad id\":\n    runs-on: x\n") == "job の名前が規則の外")
check("job id not a string", file_error("on: push\njobs:\n  1:\n    runs-on: x\n") == "job の名前が規則の外")
check("job not a mapping", file_error("on: push\njobs:\n  a: x\n") == "job `a` が mapping でない")
check("on missing", file_error("jobs:\n  a:\n    runs-on: x\n    timeout-minutes: 5\n") == "on が無い")
# 引用した "on" は文字列のまま、plain の yes は true に読まれる (key は 1 対 1 だが、on として読める key が 2 つ)。
check("on twice (quoted on and yes)", file_error("\"on\": push\nyes: pull_request\njobs:\n  a:\n    runs-on: x\n") == "on が 2 つある")
check("on event not a string", file_error("on: [1]\njobs:\n  a:\n    runs-on: x\n") == "on の event が文字列でない")

# ---- self-hosted の規則 (#803 の PR 3。ID は #803 の期待値の表。式の規則 (ungated) は #822 に移した) ----

# runs-on の値だけを替えた workflow (timeout は付ける)。extra は job に足す行
def sh_wf(runs_on, extra = "")
  "on: push\njobs:\n  build:\n    runs-on: #{runs_on}\n    timeout-minutes: 5\n#{extra}"
end
def sh_topics(content)
  fps(check_wf(content)).select { |fp| fp.include?("#self-hosted") }.map { |fp| fp.sub(/\A.*#/, "") }
end
FIXED = ["self-hosted-fixed"].freeze
GATED = %q{"${{ github.event.repository.private && fromJSON('[\"self-hosted\",\"linux\",\"arm64\"]') || 'ubuntu-26.04' }}"}
check("E01 self-hosted string", sh_topics(sh_wf("self-hosted")) == FIXED)
check("E02 GitHub runner", sh_topics(sh_wf("ubuntu-latest")).empty?)
check("E03 subset of the runner labels without self-hosted", sh_topics(sh_wf("[linux, arm64]")) == FIXED)
check("E03 single subset label", sh_topics(sh_wf("[linux]")) == FIXED)
check("E04 case and duplicates", sh_topics(sh_wf("[Linux, linux, ARM64]")) == FIXED)
check("E04 SELF-HOSTED in upper case", sh_topics(sh_wf("[SELF-HOSTED, x64]")) == FIXED)
check("E05 a label the runner does not have", sh_topics(sh_wf("[linux, gpu]")).empty?)
check("E05 self-hosted with a foreign label is still self-hosted", sh_topics(sh_wf("[self-hosted, gpu]")) == FIXED)
check("E06 mapping with a string label", sh_topics(sh_wf("{ labels: linux }")) == FIXED)
check("E07 group and labels", sh_topics(sh_wf("{ group: g, labels: [linux] }")) == FIXED)
check("E08 group only", sh_topics(sh_wf("{ group: g }")).empty?)
check("E09 no runs-on", sh_topics("on: push\njobs:\n  build:\n    timeout-minutes: 5\n").empty?)
check("E10 empty array", sh_topics(sh_wf("[]")).empty?)
check("E10 empty string", sh_topics(sh_wf('""')).empty?)
check("E10 an empty label in a subset array (round 5)", sh_topics(sh_wf('[linux, ""]')).empty?)
check("E10 a blank label with self-hosted", sh_topics(sh_wf('[self-hosted, " "]')).empty?)
# E11: 文字列でない label と、形の違う mapping は、確かめられない file
[%w[number 1], %w[bool true], %w[null-in-array [linux,\ null]], %w[nested [[linux]]], %w[labels-number {\ labels:\ 1\ }],
 %w[unknown-key {\ group:\ g,\ size:\ 2\ }], %w[empty-mapping {}], %w[group-number {\ group:\ 1\ }], %w[null ~]].each do |name, value|
  check("E11 #{name} is not readable", file_error(sh_wf(value)) == "runs-on の形が違う")
end
# E12: anchor と alias、引用、折り返しの scalar は、load した後の値で判定する
check("E12 alias to a self-hosted list",
      sh_topics("on: push\nx: &r [self-hosted]\njobs:\n  build:\n    runs-on: *r\n    timeout-minutes: 5\n") == FIXED)
check("E12 single quoted", sh_topics(sh_wf("'self-hosted'")) == FIXED)
check("E16 a fixed label with a trailing newline",
      sh_topics("on: push\njobs:\n  build:\n    runs-on: |\n      self-hosted\n    timeout-minutes: 5\n") == FIXED)
check("E26 a longer name is not the self-hosted label", sh_topics(sh_wf("my-self-hosted-runner")).empty? && sh_topics(sh_wf("self-hosted2")).empty?)
# 式を含む runs-on は見ない (#822)。round 4 の指摘の、group に式があり labels が固定の値の形も含む
{
  "the gated form" => GATED,
  "a folded gated form" => ">-\n      ${{ github.event.repository.private &&\n      fromJSON('[\"self-hosted\"]') || 'ubuntu-26.04' }}",
  "an ungated expression" => %q{"${{ inputs.x && 'self-hosted' || 'ubuntu-latest' }}"},
  "a mixed array" => '[self-hosted, "${{ matrix.arch }}"]',
  "an expression in group with fixed labels" => %q{{ group: "${{ inputs.g }}", labels: [self-hosted] }},
  "an expression in labels" => %q{{ group: g, labels: ["${{ inputs.l }}"] }},
  "an expression in a labels array" => %q{{ labels: [linux, "${{ inputs.l }}"] }},
}.each do |name, value|
  check("expression runs-on is not checked: #{name}", sh_topics(sh_wf(value)).empty?)
end
# 式を含む runs-on は、strategy に self-hosted があっても見ない (strategy は読まない。循環する alias でも落ちない)
check("expression runs-on with a self-hosted matrix is not checked",
      sh_topics(sh_wf('"${{ matrix.runner }}"', "    strategy:\n      matrix:\n        runner: [self-hosted]\n")).empty?)
check("a self-referencing strategy alias does not crash",
      file_error(sh_wf('"${{ matrix.r }}"', "    strategy: &s\n      matrix: *s\n")).nil?)
# E27: reusable workflow を呼ぶ job は見ない (not_problems は残す)
r = check_wf("on: push\njobs:\n  call:\n    uses: ./.github/workflows/r.yml\n    runs-on: self-hosted\n")
check("E27 reusable caller is not checked", r[:findings].empty? && r[:not_problems].size == 1)
# E28: timeout-missing と並ぶ (別の fingerprint)
r = check_wf("on: push\njobs:\n  build:\n    runs-on: self-hosted\n")
check("E28 both findings for one job",
      fps(r).sort == [".github/workflows/ci.yml@build#self-hosted-fixed", ".github/workflows/ci.yml@build#timeout-missing"])
f = r[:findings].find { |x| x["fingerprint"].end_with?("#self-hosted-fixed") }
check("self-hosted-fixed: kind/severity/confidence/dimension/location",
      [f["kind"], f["severity"], f["confidence"], f["dimension"], f["locations"]] == ["debt", "medium", "確証", "ci", [".github/workflows/ci.yml:3"]])
check("self-hosted-fixed: no decision needed", f["needs_decision"] == false && f["decision_reason"] == "")
# E30: label の文字列は、どの欄にも載せない
marker = "zz-marker-label-77"
r = check_wf(sh_wf("[self-hosted, #{marker}]"))
check("E30 fixed: label is not echoed", sh_topics(sh_wf("[self-hosted, #{marker}]")) == FIXED && !JSON.generate(r).include?(marker))

# ---- run の記録の判定 (evaluate_events。network なし) ----

# slug には必ず元の文字列の hash (6 文字) を添える (hash を添える経路と添えない経路を混ぜない)。
def h6(text)
  Digest::SHA256.hexdigest(text)[0, 6]
end
SLUG34 = "self-tests-3-4-#{h6('self-tests (3.4)')}"
TIMEOUT_FP = ".github/workflows/test.yml@#{SLUG34}#job-timed-out"
FLAKY_FP = ".github/workflows/test.yml@check-#{h6('check')}#flaky-rerun"
LABEL_FP = ".github/workflows/test.yml#deprecation-runner-label-ubuntu-latest-#{h6('ubuntu-latest')}"
WINDOW = CC.parse_window(%w[--since 2026-10-15T00:00:00Z --until 2026-10-22T00:00:00Z])
check("window parsed", WINDOW[:since_s] == "2026-10-15T00:00:00Z" && WINDOW[:until_s] == "2026-10-22T00:00:00Z")
check("window is (since, until]", !CC.in_window?("2026-10-15T00:00:00Z", WINDOW) && CC.in_window?("2026-10-22T00:00:00Z", WINDOW))

def ev_run(id, path: ".github/workflows/test.yml", event: "pull_request", branch: "feat", conclusion: "success",
           attempt: 1, updated: "2026-10-18T00:00:00Z", status: "completed")
  { "id" => id, "path" => path, "event" => event, "head_branch" => branch, "status" => status,
    "conclusion" => conclusion, "run_attempt" => attempt, "updated_at" => updated }
end

def ev_job(id, name, conclusion, attempt: 1, completed: "2026-10-18T00:00:00Z")
  { "id" => id, "name" => name, "status" => "completed", "conclusion" => conclusion, "run_attempt" => attempt,
    "completed_at" => completed }
end

def ann(level, message)
  { "annotation_level" => level, "message" => message }
end

TIMEOUT_ANN = ann("failure", "The job has exceeded the maximum execution time of 15m0s")
NOT_ACQUIRED = ann("failure", "The job was not acquired by Runner of type hosted even after multiple attempts")
SENTINEL = "SENTINEL-free-text-do-not-echo"
runs = [
  ev_run(1, conclusion: "cancelled", updated: "2026-10-19T00:00:00Z"),                          # timeout
  ev_run(2, attempt: 2), ev_run(3, attempt: 2), ev_run(4, attempt: 2),                          # やり直し
  ev_run(5, attempt: 2),                                                                         # runner を確保できない → やり直し
  ev_run(6, path: "dynamic/dependabot/dependabot-updates", event: "dynamic", conclusion: "cancelled"),
  ev_run(7, event: "push", branch: "main", updated: "2026-10-20T00:00:00Z"),                     # deprecation
  ev_run(8, conclusion: "cancelled", updated: "2026-10-14T12:00:00Z"),                           # 窓の外
  ev_run(9, conclusion: "cancelled", updated: "2026-10-19T00:00:00Z"),                           # 規則の外の job の名前
]
data = {
  runs: runs.select { |r| CC.workflow_run?(r) },
  jobs: {
    1 => [ev_job(11, "self-tests (3.4)", "cancelled", completed: "2026-10-19T00:00:00Z"), ev_job(12, "self-tests (system)", "success")],
    2 => [ev_job(21, "check", "failure"), ev_job(22, "check", "success", attempt: 2), ev_job(23, "lint", "success"),
          ev_job(24, "lint", "success", attempt: 2)],
    3 => [ev_job(31, "check", "failure"), ev_job(32, "check", "success", attempt: 2)],
    4 => [ev_job(41, "other", "failure"), ev_job(42, "other", "success", attempt: 2)],
    5 => [ev_job(51, "bash32 (others)", "cancelled"), ev_job(52, "bash32 (others)", "success", attempt: 2)],
    7 => [ev_job(71, "a", "success", completed: "2026-10-20T00:00:00Z"), ev_job(72, "b", "success", completed: "2026-10-20T00:00:00Z")],
    8 => [ev_job(81, "self-tests (3.4)", "cancelled", completed: "2026-10-14T12:00:00Z")],
    9 => [ev_job(91, "bad\u0007name #{SENTINEL}", "cancelled", completed: "2026-10-19T00:00:00Z")],
  },
  annotations: {
    11 => [TIMEOUT_ANN], 51 => [NOT_ACQUIRED], 91 => [TIMEOUT_ANN],
    71 => [ann("warning", "Node.js 20 is deprecated. The following actions target Node.js 20 #{SENTINEL}"),
           ann("notice", "\"The ubuntu-latest label will migrate to Ubuntu 26 beginning October 19, 2026. #{SENTINEL}"),
           ann("notice", "Due to capacity constraints, jobs targeting macOS arm64 runners may experience longer queue times."),
           ann("warning", "This input will be removed in the next major version #{SENTINEL}")],
    72 => [ann("warning", "Node.js 20 is deprecated. The following actions target Node.js 20 #{SENTINEL}")],
  },
  skipped: 0,
}
result = CC.evaluate_events("o/r", "main", WINDOW, data)
by_fp = result[:findings].map { |f| [f["fingerprint"], f] }.to_h
hashed_job = "job-#{Digest::SHA256.hexdigest("bad\u0007name #{SENTINEL}")[0, 8]}"
check("events: fingerprints (#{by_fp.keys.sort.inspect})", by_fp.keys.sort == [
  ".github/workflows/test.yml#deprecation-annotation-#{Digest::SHA256.hexdigest("this input will be removed in the next major version #{SENTINEL}".downcase)[0, 8]}",
  ".github/workflows/test.yml#deprecation-node-20",
  LABEL_FP,
  ".github/workflows/test.yml@#{hashed_job}#job-timed-out",
  FLAKY_FP,
  TIMEOUT_FP,
].sort)
t = by_fp[TIMEOUT_FP]
check("timeout: kind/severity/confidence", t && [t["kind"], t["severity"], t["confidence"]] == ["defect", "medium", "確証"])
check("timeout: links the job", t && t["evidence"].include?("https://github.com/o/r/actions/runs/1/job/11") && t["claim"].include?("(1 回)"))
f = by_fp[FLAKY_FP]
check("flaky: counts runs, links the passing attempt", f && f["claim"].include?("2 回") &&
      f["evidence"].include?("runs/2/job/22") && f["evidence"].include?("runs/3/job/32"))
check("flaky: a single rerun is only counted", !by_fp.keys.any? { |k| k.include?("@other#") } && result[:summary].include?("1 回だけの job 1 件"))
check("flaky: a cancelled first attempt is not a failure", !by_fp.keys.any? { |k| k.include?("bash32") })
n = by_fp[".github/workflows/test.yml#deprecation-node-20"]
check("deprecation: grouped by kind across jobs", n && n["evidence"].include?("runs/7/job/71") && n["evidence"].include?("runs/7/job/72") &&
      n["claim"].include?("Node.js 20 の deprecation の予告") && n["claim"].include?("(warning)"))
check("deprecation: kind/severity", n && [n["kind"], n["severity"], n["confidence"]] == ["debt", "low", "有力"])
check("events: free text is not echoed", !JSON.generate(result).include?(SENTINEL) && !JSON.generate(result).include?("\u0007"))
check("events: hashed job name", by_fp.key?(".github/workflows/test.yml@#{hashed_job}#job-timed-out") &&
      by_fp[".github/workflows/test.yml@#{hashed_job}#job-timed-out"]["claim"].include?("名前は規則の外"))
check("events: summary counts (#{result[:summary]})",
      result[:summary].include?("timeout に当たった job 2 回") && result[:summary].include?("やり直しで通った job 3 回") &&
        result[:summary].include?("それ以外の cancelled の job 1 回") && result[:summary].include?("deprecation の annotation 3 種類"))
check("events: dynamic and out-of-window runs are ignored", !JSON.generate(result).include?("runs/6/") && !JSON.generate(result).include?("runs/8/"))
missing = data.merge(annotations: data[:annotations].reject { |k, _| k == 11 })
check("events: a cancelled job without annotations fails closed",
      begin
        CC.evaluate_events("o/r", "main", WINDOW, missing)
        false
      rescue CC::EventError
        true
      end)
many = (1..7).map { |i| ev_run(100 + i, event: "push", branch: "main", updated: "2026-10-1#{6 + i % 3}T0#{i}:00:00Z") }
check("deprecation runs: the latest 5 per workflow",
      CC.deprecation_runs(many, "main", WINDOW).map { |r| r["id"] }.sort ==
        many.sort_by { |r| [Time.iso8601(r["updated_at"]), r["id"]] }.last(5).map { |r| r["id"] }.sort)
%w[--until\ 2026-10-22T00:00:00Z --since\ 2026-10-22 --since\ 2026-10-22T00:00:00Z\ --until\ 2026-10-21T00:00:00Z].each do |args|
  check("usage: #{args}", begin
    CC.parse_window(args.split(" "))
    false
  rescue CC::UsageError
    true
  end)
end
check("usage: no --since means no events", CC.parse_window([]).nil?)

# 実行中の run も job を読み、窓の中に終わった job (timeout) は今の窓で拾う。次の窓では二重に数えない (F01)。
running = ev_run(60, status: "in_progress", conclusion: nil, updated: "2026-10-21T00:00:00Z")
check("job runs: an unfinished run is read", CC.job_run?(running))
check("job runs: a finished clean run is not read", !CC.job_run?(ev_run(61)))
running_jobs = { 60 => [ev_job(601, "self-tests (3.4)", "cancelled", completed: "2026-10-20T00:00:00Z"),
                        { "id" => 602, "name" => "lint", "status" => "in_progress", "conclusion" => nil, "run_attempt" => 1, "completed_at" => nil }] }
now_data = { runs: [running], jobs: running_jobs, annotations: { 601 => [TIMEOUT_ANN] }, skipped: 0 }
check("adjacent windows: the timeout in a running run is found now",
      CC.evaluate_events("o/r", "main", WINDOW, now_data)[:findings].map { |x| x["fingerprint"] } == [TIMEOUT_FP])
next_window = CC.parse_window(%w[--since 2026-10-22T00:00:00Z --until 2026-10-29T00:00:00Z])
later = { runs: [ev_run(60, conclusion: "failure", updated: "2026-10-23T00:00:00Z")],
          jobs: { 60 => [running_jobs[60][0], ev_job(602, "lint", "success", completed: "2026-10-23T00:00:00Z")] },
          annotations: { 601 => [TIMEOUT_ANN] }, skipped: 0 }
check("adjacent windows: not counted again in the next window",
      CC.evaluate_events("o/r", "main", next_window, later)[:findings].empty?)

# 部分的なやり直しで写された job: 前の窓で failure → success になった job が、古い completed_at のまま次の attempt に
# 写っても、次の窓では flaky に数えない (所見にも、1 回だけの数にも) (F10)。
copied_runs = [ev_run(70, attempt: 3, updated: "2026-10-24T00:00:00Z"), ev_run(71, attempt: 3, updated: "2026-10-24T00:00:00Z")]
copied_jobs = copied_runs.each_with_object({}) do |run, jobs|
  base = run["id"] * 10
  jobs[run["id"]] = [
    ev_job(base + 1, "check", "failure", attempt: 1, completed: "2026-10-20T00:00:00Z"),
    ev_job(base + 2, "check", "success", attempt: 2, completed: "2026-10-21T00:00:00Z"),
    ev_job(base + 3, "check", "success", attempt: 3, completed: "2026-10-21T00:00:00Z"), # 写し (古い時刻)
    ev_job(base + 4, "lint", "failure", attempt: 2, completed: "2026-10-21T00:00:00Z"),
    ev_job(base + 5, "lint", "success", attempt: 3, completed: "2026-10-24T00:00:00Z"),
  ]
end
copied = CC.evaluate_events("o/r", "main", next_window, { runs: copied_runs, jobs: copied_jobs, annotations: {}, skipped: 0 })
check("copied jobs: the old pass is not counted in the next window (#{copied[:findings].map { |x| x['fingerprint'] }.inspect})",
      copied[:findings].map { |x| x["fingerprint"] } == [".github/workflows/test.yml@lint-#{h6('lint')}#flaky-rerun"])
check("copied jobs: the summary counts only the new reruns", copied[:summary].include?("やり直しで通った job 2 回") &&
      copied[:summary].include?("1 回だけの job 0 件"))

# 終わった job と run の要る値の欠け、key の欠けは確かめられない (正当な null とは区別する) (F02)。
def event_error?
  yield
  false
rescue CC::EventError
  true
end
done_job = ev_job(1, "a", "cancelled")
check("valid job: a finished job without completed_at", event_error? { CC.valid_job!(done_job.merge("completed_at" => nil)) })
check("valid job: a finished job without conclusion", event_error? { CC.valid_job!(done_job.merge("conclusion" => nil)) })
check("valid job: a missing key", event_error? { CC.valid_job!(done_job.reject { |k, _| k == "completed_at" }) })
# 終わっていない job の completed_at は null でよいが、key そのものの欠けは確かめられない (値の規則では捕まらない)。
check("valid job: a missing key on an unfinished job",
      event_error? { CC.valid_job!(done_job.merge("status" => "in_progress", "conclusion" => nil).reject { |k, _| k == "completed_at" }) })
check("valid job: an unfinished job may have nulls",
      !event_error? { CC.valid_job!(done_job.merge("status" => "in_progress", "conclusion" => nil, "completed_at" => nil)) })
check("valid run: a finished run without conclusion", event_error? { CC.valid_run!(ev_run(1, conclusion: nil)) })
check("valid run: a missing key", event_error? { CC.valid_run!(ev_run(1).reject { |k, _| k == "head_branch" }) })
check("valid run: an unfinished run may lack a conclusion", !event_error? { CC.valid_run!(running) })

# slug: どの名前にも hash を添え、変換で情報が落ちる名前同士も、ある名前の slug をそのまま名前にした別の job も
# ぶつからない (F06・F08)。runner の label の key も同じ部品で作る。
check("slug: a plain name gets its hash", CC.job_label("check") == ["check", "check-#{h6('check')}"])
check("slug: lossy names do not collide", CC.job_label("test (a.b)")[1] != CC.job_label("test (a-b)")[1] &&
      CC.job_label("test (a.b)")[1].start_with?("test-a-b-"))
check("slug: case is lossy too", CC.job_label("Build")[1] != CC.job_label("build")[1])
check("slug: a name equal to another slug does not collide", CC.job_label(SLUG34)[1] != SLUG34)
check("slug: empty kebab and unsafe names use the long hash", CC.job_label("(+)")[1] == "job-#{Digest::SHA256.hexdigest('(+)')[0, 8]}")
dotted = CC.deprecation_kind("The ubuntu-24.04 label will migrate to X", "will migrate")[0]
dashed = CC.deprecation_kind("The ubuntu-24-04 label will migrate to X", "will migrate")[0]
check("label key: dotted and dashed labels do not collide (#{dotted} / #{dashed})", dotted != dashed)

# ---- CLI ----

RUBY_BIN = RbConfig.ruby
SRC = src
# repo を選ぶ git の環境変数は、この test の外から継承しても CLI の結果が変わらないように外す。
CLEAN_ENV = CC::GIT_REPO_ENV.map { |k| [k, nil] }.to_h

def git!(dir, *args)
  out, err, status = Open3.capture3("git", *args, chdir: dir)
  raise "git #{args.join(' ')} failed: #{err}" unless status.success?

  out
end

def make_repo(dir, files)
  FileUtils.mkdir_p(dir)
  git!(dir, "init", "-q")
  files.each do |rel, body|
    path = File.join(dir, rel)
    FileUtils.mkdir_p(File.dirname(path))
    if body.is_a?(Hash) && body[:symlink]
      File.symlink(body[:symlink], path)
    else
      File.write(path, body)
    end
  end
  git!(dir, "add", "-A")
  git!(dir, "commit", "-q", "-m", "init")
  dir
end

def run_cli(dir, *args, env: {})
  Open3.capture3(CLEAN_ENV.merge(env), RUBY_BIN, SRC, *args, chdir: dir)
end

# 時間の上限つきで CLI を起動する。上限までに終わらなければ止めて nil を返す (load の処理量を抑える検査が外れると
# 終わらない入力に使う)。
def run_cli_timed(dir, seconds)
  out_r, out_w = IO.pipe
  err_r, err_w = IO.pipe
  pid = Process.spawn(CLEAN_ENV, RUBY_BIN, SRC, chdir: dir, out: out_w, err: err_w)
  out_w.close
  err_w.close
  readers = [Thread.new { out_r.read }, Thread.new { err_r.read }]
  deadline = Time.now + seconds
  status = nil
  until (status = Process.wait2(pid, Process::WNOHANG)&.last)
    if Time.now > deadline
      Process.kill("KILL", pid)
      Process.wait(pid)
      readers.each(&:join)
      return nil
    end
    sleep 0.1
  end
  [readers[0].value, readers[1].value, status]
end

# schema の instance の検証 (型・required・additionalProperties: false・enum)。違反を配列で返す。
def schema_errors(node, value, path = "$", errors = [])
  case node["type"]
  when "object"
    return errors << "#{path}: not an object" unless value.is_a?(Hash)

    (node["required"] || []).each { |k| errors << "#{path}.#{k}: missing" unless value.key?(k) }
    (value.keys - node["properties"].keys).each { |k| errors << "#{path}.#{k}: extra" } if node["additionalProperties"] == false
    node["properties"].each { |k, sub| schema_errors(sub, value[k], "#{path}.#{k}", errors) if value.key?(k) }
  when "array"
    return errors << "#{path}: not an array" unless value.is_a?(Array)

    value.each_with_index { |v, i| schema_errors(node["items"], v, "#{path}[#{i}]", errors) }
  when "string"
    errors << "#{path}: not a string" unless value.is_a?(String)
    errors << "#{path}: not in enum" if node["enum"] && !node["enum"].include?(value)
  when "boolean"
    errors << "#{path}: not a boolean" unless [true, false].include?(value)
  end
  errors
end

ci_yml = <<~YAML
  name: test
  on:
    push:
      branches: [main]
    pull_request:
  jobs:
    self-tests:
      runs-on: macos-latest
      steps: [{ run: "true" }]
YAML
reuse_yaml = <<~YAML
  on: workflow_call
  jobs:
    smoke:
      runs-on: ubuntu-latest
      timeout-minutes: 5
YAML

# 所見のある repo: exit 1、schema に適合、id は深刻度順、.yaml も読み、workflow でない file と subdirectory は見ない。
repo = make_repo(File.join(tmp, "repo"), {
  ".github/workflows/test.yml" => ci_yml,
  ".github/workflows/reuse.yaml" => reuse_yaml,
  ".github/workflows/README.md" => "not a workflow\n",
  ".github/workflows/sub/nested.yml" => "on: push\njobs:\n  x:\n    runs-on: x\n",
  ".github/workflows/archive.yml/nested.yml" => "on: push\njobs:\n  x:\n    runs-on: x\n",
  "README.md" => "x\n",
})
out, err, st = run_cli(repo)
check("cli findings: exit 1", st.exitstatus == 1)
check("cli findings: no stderr", err.empty?)
report = JSON.parse(out)
check("cli findings: matches findings.schema.json (#{schema_errors(SCHEMA, report).join(', ')})", schema_errors(SCHEMA, report).empty?)
check("cli findings: ids in severity order",
      report["findings"].map { |x| [x["id"], x["fingerprint"]] } ==
        [["F01", ".github/workflows/test.yml@self-tests#timeout-missing"], ["F02", ".github/workflows/test.yml#concurrency-missing"]])
check("cli findings: decision for the proposal", report["decisions"] == [{ "finding_id" => "F02", "question" => report["findings"][1]["decision_reason"] }])
check("cli findings: seen lists the workflow files only",
      report["scope"]["seen"] == [".github/workflows/reuse.yaml", ".github/workflows/test.yml"])
check("cli findings: nothing unverifiable", report["scope"]["not_seen"].empty?)
check("cli findings: summary counts", report["summary"].include?("2 本") && report["summary"].include?("medium 1 / low 1 (判断が要る 1)"))

# id は file の順ではなく深刻度順に振る (先の file の low が、後の file の medium より後になる)。
order = make_repo(File.join(tmp, "order"), {
  ".github/workflows/a.yml" => "on: pull_request\njobs:\n  x:\n    runs-on: x\n    timeout-minutes: 5\n",
  ".github/workflows/b.yml" => "on: push\njobs:\n  y:\n    runs-on: x\n",
})
out, _err, st = run_cli(order)
check("cli ids: severity first, then fingerprint",
      st.exitstatus == 1 && JSON.parse(out)["findings"].map { |x| [x["id"], x["fingerprint"]] } ==
        [["F01", ".github/workflows/b.yml@y#timeout-missing"], ["F02", ".github/workflows/a.yml#concurrency-missing"]])

# 作業ツリーの未 commit の変更は読まない (HEAD の commit だけ)。
File.write(File.join(repo, ".github/workflows/test.yml"), ci_yml.sub("runs-on: macos-latest\n", "runs-on: macos-latest\n    timeout-minutes: 15\n"))
out2, _err2, st2 = run_cli(repo)
check("cli reads HEAD only: same result with a dirty work tree", st2.exitstatus == 1 && JSON.parse(out2) == report)
git!(repo, "checkout", "--", ".")

# subdirectory から起動しても、repo の root の workflow を読む。
out3, _err3, st3 = run_cli(File.join(repo, ".github"))
check("cli from a subdirectory: same result", st3.exitstatus == 1 && JSON.parse(out3) == report)

# 所見の無い repo は exit 0。workflow の file が無い repo も exit 0。
clean = make_repo(File.join(tmp, "clean"), { ".github/workflows/reuse.yaml" => reuse_yaml })
out, err, st = run_cli(clean)
check("cli clean: exit 0", st.exitstatus == 0 && err.empty? && JSON.parse(out)["findings"].empty?)
none = make_repo(File.join(tmp, "none"), { "README.md" => "x\n" })
out, _err, st = run_cli(none)
report = JSON.parse(out)
check("cli no workflows: exit 0", st.exitstatus == 0 && report["findings"].empty? && report["scope"]["seen"].empty?)
check("cli no workflows: summary says so", report["summary"].include?("workflow の file") && report["summary"].include?("無い"))
check("cli no workflows: matches the schema", schema_errors(SCHEMA, report).empty?)

# 確かめられない file があれば exit 2。残りの file は確かめて出し、名前が規則の外の file は名前を出さない。
mixed = make_repo(File.join(tmp, "mixed"), {
  ".github/workflows/test.yml" => ci_yml,
  ".github/workflows/broken.yml" => "on: [push\n",
  ".github/workflows/link.yml" => { symlink: "test.yml" },
  ".github/workflows/big.yml" => "on: push\n" + ("# x\n" * 300_000),
  ".github/workflows/sp ace.yml" => "on: push\n",
  ".github/workflows/日本語.yml" => "on: push\n",
})
out, err, st = run_cli(mixed)
check("cli unverifiable: exit 2", st.exitstatus == 2)
check("cli unverifiable: no stderr", err.empty?)
report = JSON.parse(out)
check("cli unverifiable: matches the schema", schema_errors(SCHEMA, report).empty?)
check("cli unverifiable: other files are still checked", report["findings"].map { |x| x["fingerprint"] }.include?(".github/workflows/test.yml@self-tests#timeout-missing"))
ns = report["scope"]["not_seen"]
check("cli unverifiable: broken YAML", ns.include?(".github/workflows/broken.yml (YAML として読めない (Psych::SyntaxError))"))
check("cli unverifiable: symlink", ns.include?(".github/workflows/link.yml (通常の file でない)"))
check("cli unverifiable: too large", ns.include?(".github/workflows/big.yml (1048576 byte を超える)"))
check("cli unverifiable: unsafe names are counted without the name",
      ns.count { |x| x.include?("名前に規則の外の文字を含む") } == 2 && !out.include?("sp ace") && !out.include?("日本語.yml"))
check("cli unverifiable: summary mentions it", report["summary"].include?("確かめられない file が 5 件"))

# 後ろの文書の構文の誤りで落ちず (exit 1 = 所見あり と取り違えない)、確かめられない file として残りを出す。
multidoc = make_repo(File.join(tmp, "multidoc"), {
  ".github/workflows/test.yml" => ci_yml,
  ".github/workflows/two.yml" => "on: push\njobs:\n  a:\n    runs-on: x\n    timeout-minutes: 5\n---\n[\n",
})
out, err, st = run_cli(multidoc)
report = JSON.parse(out) rescue nil
check("cli broken second document: exit 2 with JSON (#{err})", st.exitstatus == 2 && report.is_a?(Hash))
check("cli broken second document: listed and others checked",
      report && report["scope"]["not_seen"] == [".github/workflows/two.yml (YAML として読めない (Psych::SyntaxError))"] &&
        report["scope"]["seen"] == [".github/workflows/test.yml"])

# E29 (#803 の PR 3): runs-on の形が違う file は確かめられない file で、別の file の self-hosted の所見は残る。
sh_mixed = make_repo(File.join(tmp, "sh-mixed"), {
  ".github/workflows/bad.yml" => "on: push\njobs:\n  a:\n    runs-on: [linux, 1]\n    timeout-minutes: 5\n",
  ".github/workflows/fixed.yml" => "on: push\njobs:\n  build:\n    runs-on: [self-hosted, linux, arm64]\n    timeout-minutes: 5\n",
})
out, err, st = run_cli(sh_mixed)
report = JSON.parse(out) rescue nil
check("E29 cli: exit 2 with JSON (#{err})", st.exitstatus == 2 && report.is_a?(Hash))
check("E29 cli: the bad runs-on file is listed and the other file keeps its finding",
      report && report["scope"]["not_seen"] == [".github/workflows/bad.yml (runs-on の形が違う)"] &&
        report["findings"].map { |x| x["fingerprint"] } == [".github/workflows/fixed.yml@build#self-hosted-fixed"])
check("E29 cli: matches the schema", report && schema_errors(SCHEMA, report).empty?)

# 深い入れ子の file も、落ちずに (exit 1 と取り違えずに) 確かめられない file として残りを出す。libyaml の parse は
# 深さに対して二乗の時間がかかる (50 万段なら数分) ので、上限の時間内に終わることも確かめる。
deep_body = nested.call(500_000)
check("fixture: the deep file is within the size limit", deep_body.bytesize <= CC::MAX_FILE_BYTES)
deep = make_repo(File.join(tmp, "deep"), {
  ".github/workflows/test.yml" => ci_yml,
  ".github/workflows/deep.yml" => deep_body,
})
res = run_cli_timed(deep, 30)
check("cli deep nesting: finishes in time", !res.nil?)
if res
  report = JSON.parse(res[0]) rescue nil
  check("cli deep nesting: exit 2 with JSON (#{res[1]})", res[2].exitstatus == 2 && report.is_a?(Hash))
  check("cli deep nesting: listed and others checked (#{report && report["scope"].inspect})",
        report && report["scope"]["not_seen"] == [".github/workflows/deep.yml (入れ子が深すぎる (64 段まで))"] &&
          report["scope"]["seen"] == [".github/workflows/test.yml"])
end

# alias で共有した配列を重ねて mapping の key にすると、load で Hash に入れるときの hash の計算が指数的に増える。
# load の前に止め、上限の時間内に exit 2 で残りの file を出す (検査が load の後なら終わらない)。
chain = (1..40).map { |i| "a#{i}: &a#{i} [*a#{i - 1}, *a#{i - 1}]\n" }.join
alias_bomb = "a0: &a0 [x]\n" + chain + "on: push\njobs:\n  j:\n    runs-on: x\n    timeout-minutes: 5\nk:\n  ? *a40\n  : v\n"
bomb = make_repo(File.join(tmp, "bomb"), {
  ".github/workflows/test.yml" => ci_yml,
  ".github/workflows/bomb.yml" => alias_bomb,
})
res = run_cli_timed(bomb, 30)
check("cli alias key bomb: finishes in time", !res.nil?)
if res
  report = JSON.parse(res[0]) rescue nil
  check("cli alias key bomb: exit 2, listed, others checked",
        res[2].exitstatus == 2 && report &&
          report["scope"]["not_seen"] == [".github/workflows/bomb.yml (mapping の key が scalar でない)"] &&
          report["scope"]["seen"] == [".github/workflows/test.yml"])
end

# replacement ref (refs/replace/) を当てず、HEAD の実体を読む (commit の置き換えも blob の置き換えも)。
replaced = make_repo(File.join(tmp, "replaced"), { ".github/workflows/test.yml" => ci_yml })
out_before, _err, st_before = run_cli(replaced)
empty_tree = git!(replaced, "hash-object", "-w", "-t", "tree", "/dev/null").strip
bare_commit = git!(replaced, "commit-tree", empty_tree, "-m", "no workflows").strip
git!(replaced, "replace", git!(replaced, "rev-parse", "HEAD").strip, bare_commit)
check("fixture: the replacement ref hides the workflows", git!(replaced, "ls-tree", "-r", "HEAD").strip.empty?)
out, _err, st = run_cli(replaced)
check("cli replaced commit: reads the real HEAD", st.exitstatus == st_before.exitstatus && JSON.parse(out) == JSON.parse(out_before))
git!(replaced, "replace", "-d", git!(replaced, "--no-replace-objects", "rev-parse", "HEAD").strip)
clean_blob_file = File.join(tmp, "clean-blob.yml")
File.write(clean_blob_file, reuse_yaml)
clean_blob = git!(replaced, "hash-object", "-w", clean_blob_file).strip
orig_blob = git!(replaced, "rev-parse", "HEAD:.github/workflows/test.yml").strip
git!(replaced, "replace", orig_blob, clean_blob)
check("fixture: the replacement ref swaps the blob", git!(replaced, "cat-file", "blob", orig_blob) == reuse_yaml)
out, _err, st = run_cli(replaced)
check("cli replaced blob: reads the real blob", st.exitstatus == st_before.exitstatus && JSON.parse(out) == JSON.parse(out_before))

# 今の directory の repo を読む。path の末尾の空白を削って隣の repo を読まない。
make_repo(File.join(tmp, "adjacent"), { ".github/workflows/reuse.yaml" => reuse_yaml })
spaced = make_repo(File.join(tmp, "adjacent "), { ".github/workflows/test.yml" => ci_yml })
out, _err, st = run_cli(spaced)
check("cli path with a trailing space: reads that repo",
      st.exitstatus == 1 && JSON.parse(out)["scope"]["seen"] == [".github/workflows/test.yml"])

# partial clone で取得していない object は取りに行かず (network に触れず、object database に書かない)、exit 2。
promisor = make_repo(File.join(tmp, "promisor"), { ".github/workflows/test.yml" => ci_yml })
git!(promisor, "config", "uploadpack.allowFilter", "true")
partial = File.join(tmp, "partial")
git!(tmp, "clone", "-q", "--filter=blob:none", "--no-checkout", "file://#{promisor}", partial)
blob = git!(partial, "--no-lazy-fetch", "ls-tree", "HEAD:.github/workflows").split.at(2)
missing = ->(oid) { !Open3.capture3("git", "--no-lazy-fetch", "cat-file", "-e", oid, chdir: partial)[2].success? }
check("fixture: the partial clone lacks the workflow blob", missing.call(blob))
out, err, st = run_cli(partial)
check("cli partial clone: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.lines.size == 1)
check("cli partial clone: the blob was not fetched", missing.call(blob))

# .github や .github/workflows が directory でなければ確かめられない。
link_dir = make_repo(File.join(tmp, "linkdir"), { "ci" => "x\n", ".github" => { symlink: "ci" } })
out, _err, st = run_cli(link_dir)
check("cli .github not a directory: exit 2", st.exitstatus == 2 && JSON.parse(out)["scope"]["not_seen"] == [".github (directory でない)"])
wf_file = make_repo(File.join(tmp, "wffile"), { ".github/workflows" => "x\n" })
out, _err, st = run_cli(wf_file)
check("cli workflows not a directory: exit 2", st.exitstatus == 2 && JSON.parse(out)["scope"]["not_seen"] == [".github/workflows (directory でない)"])

# run 全体の失敗は stdout を空にして stderr に 1 行、exit 2。
CC::GIT_REPO_ENV.each do |k|
  out, err, st = run_cli(repo, env: { k => "" })
  check("cli #{k} inherited (even empty): exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.include?(k))
end
plain = File.join(tmp, "plain")
FileUtils.mkdir_p(plain)
out, err, st = run_cli(plain, env: { "GIT_CEILING_DIRECTORIES" => tmp })
check("cli outside a git repo: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.lines.size == 1)
empty_repo = File.join(tmp, "empty")
FileUtils.mkdir_p(empty_repo)
git!(empty_repo, "init", "-q")
out, err, st = run_cli(empty_repo)
check("cli without a commit: exit 2 with stderr only", st.exitstatus == 2 && out.empty? && err.lines.size == 1)
out, err, st = run_cli(repo, "--check")
check("cli unknown argument: exit 2 with usage", st.exitstatus == 2 && out.empty? && err.include?("usage:"))
out, _err, st = run_cli(repo, "--help")
check("cli --help: exit 0", st.exitstatus == 0 && out.start_with?("usage:"))

# ---- CLI: run の記録 (偽の gh) ----
# 偽の gh は、`repo view --json nameWithOwner,defaultBranchRef` と `api <path>` だけを受け、routes.json の応答を返す
# (無い route は失敗)。呼ばれた引数と、env に GH_REPO があったかを calls.log に残す。

gh_dir = File.join(tmp, "fake-gh")
gh_bin = File.join(gh_dir, "bin")
FileUtils.mkdir_p(gh_bin)
File.write(File.join(gh_bin, "gh"), <<~'FAKE')
  #!/usr/bin/env ruby
  require "json"
  dir = ENV.fetch("FAKE_GH_DIR")
  File.open(File.join(dir, "calls.log"), "a") { |f| f.puts(JSON.generate("args" => ARGV, "gh_repo" => ENV.key?("GH_REPO"))) }
  routes = JSON.parse(File.read(File.join(dir, "routes.json")))
  key = if ARGV == ["repo", "view", "--json", "nameWithOwner,defaultBranchRef"] then "repo-view"
        elsif ARGV.size == 2 && ARGV[0] == "api" then ARGV[1]
        end
  route = key && routes[key]
  exit 1 if route.nil?
  sleep route["sleep"] if route["sleep"]
  if route["close_and_sleep"]
    # 出力の pipe を閉じたまま、本体だけが走り続ける (Ruby は標準の fd を close では閉じないので、reopen で閉じる)。
    $stdout.reopen(File::NULL)
    $stderr.reopen(File::NULL)
    sleep route["close_and_sleep"]
  end
  if route["orphan"]
    # stdout を握った子を残して、本体だけが先に終わる (子は同じ process group)。子の pid を file に残す。
    # detached なら、子を別の process group に移す (gh の group を止めても pipe は閉じない)。
    # linger なら、子を残したまま本体も走り続ける (本体の pid も file に残す)。pid の file は、一時の名前に書いてから
    # rename する (file が見えた時点で pid を読めるように)。
    put = lambda do |name, value|
      File.write(File.join(dir, "#{name}.tmp"), value)
      File.rename(File.join(dir, "#{name}.tmp"), File.join(dir, name))
    end
    put.call("gh.pid", Process.pid.to_s)
    child = Process.spawn("sleep", route["orphan"].to_s, pgroup: route["detached"] ? true : nil)
    put.call("orphan.pid", child.to_s)
    Process.detach(child)
    sleep route["linger"] if route["linger"]
  end
  print JSON.generate(route["body"])
FAKE
File.chmod(0o755, File.join(gh_bin, "gh"))
GH_ENV = { "PATH" => "#{gh_bin}:#{ENV.fetch('PATH')}", "FAKE_GH_DIR" => gh_dir, "GH_REPO" => "evil/elsewhere" }.freeze
EVENT_ARGS = %w[--since 2026-10-15T00:00:00Z --until 2026-10-22T00:00:00Z].freeze
# 作成の範囲は [since の 7 日前, until] (窓の後に作られた run は API の側で除く)。
RUNS_PATH = ->(page) { "repos/o/r/actions/runs?created=2026-10-08T00:00:00Z..2026-10-22T00:00:00Z&per_page=100&page=#{page}" }
JOBS_PATH = ->(id) { "repos/o/r/actions/runs/#{id}/jobs?filter=all&per_page=100&page=1" }
ANN_PATH = ->(id) { "repos/o/r/check-runs/#{id}/annotations?per_page=100&page=1" }

# route を差し替え、前の case の呼び出しの記録と pid の file を消す (前の case の PID を今の case のものとして読まない)。
def set_routes(dir, routes)
  File.write(File.join(dir, "routes.json"), JSON.generate(routes))
  %w[calls.log gh.pid gh.pid.tmp orphan.pid orphan.pid.tmp].each { |name| FileUtils.rm_f(File.join(dir, name)) }
end

def gh_calls(dir)
  path = File.join(dir, "calls.log")
  File.exist?(path) ? File.readlines(path).map { |l| JSON.parse(l) } : []
end

base_routes = {
  "repo-view" => { "body" => { "nameWithOwner" => "o/r", "defaultBranchRef" => { "name" => "main" } } },
  RUNS_PATH.call(1) => { "body" => { "total_count" => 3, "workflow_runs" => [
    ev_run(1, conclusion: "cancelled", updated: "2026-10-19T00:00:00Z"),
    ev_run(6, path: "dynamic/dependabot/dependabot-updates", event: "dynamic", conclusion: "cancelled"),
    ev_run(7, event: "push", branch: "main", updated: "2026-10-20T00:00:00Z"),
  ] } },
  JOBS_PATH.call(1) => { "body" => { "total_count" => 1, "jobs" => [ev_job(11, "self-tests (3.4)", "cancelled", completed: "2026-10-19T00:00:00Z")] } },
  JOBS_PATH.call(7) => { "body" => { "total_count" => 1, "jobs" => [ev_job(71, "a", "success", completed: "2026-10-20T00:00:00Z")] } },
  ANN_PATH.call(11) => { "body" => [TIMEOUT_ANN] },
  ANN_PATH.call(71) => { "body" => [ann("warning", "Node.js 20 is deprecated. #{SENTINEL}")] },
}.freeze

# 正常: 点検の所見が出て、schema に適合し、GH_REPO は gh に渡らず、dynamic な run の job は読まない。
set_routes(gh_dir, base_routes)
out, err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli events: exit 1 with JSON (#{err})", st.exitstatus == 1 && report.is_a?(Hash))
check("cli events: matches the schema", report && schema_errors(SCHEMA, report).empty?)
check("cli events: findings", report && report["findings"].map { |x| x["fingerprint"] }.sort ==
      [".github/workflows/test.yml#deprecation-node-20", TIMEOUT_FP])
check("cli events: scope.seen has the window", report && report["scope"]["seen"].include?("run の記録 (2026-10-15T00:00:00Z〜2026-10-22T00:00:00Z)"))
calls = gh_calls(gh_dir)
check("cli events: GH_REPO is not passed to gh", !calls.empty? && calls.none? { |c| c["gh_repo"] })
check("cli events: dynamic runs are not read", calls.none? { |c| c["args"].join(" ").include?("runs/6/") })
check("cli events: free text is not echoed", !out.include?(SENTINEL))
check("cli events: summary counts the calls", report && report["summary"].include?("API の呼び出し #{calls.size} 回"))

# --since が無ければ gh を呼ばない (network に触れない)。
set_routes(gh_dir, base_routes)
out, _err, st = run_cli(clean, env: GH_ENV)
check("cli without --since: gh is not called", st.exitstatus == 0 && gh_calls(gh_dir).empty?)

# gh の失敗: 点検の所見は捨て、静的な検査の結果は出し、run の記録を確かめられないにする。
set_routes(gh_dir, base_routes.reject { |k, _| k == ANN_PATH.call(71) })
out, _err, st = run_cli(repo, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli events failure: exit 2", st.exitstatus == 2 && report.is_a?(Hash))
check("cli events failure: event findings are dropped, static kept", report &&
      report["findings"].map { |x| x["fingerprint"] }.sort ==
        [".github/workflows/test.yml#concurrency-missing", ".github/workflows/test.yml@self-tests#timeout-missing"])
check("cli events failure: not_seen line", report &&
      report["scope"]["not_seen"] == ["run の記録 (2026-10-15T00:00:00Z〜2026-10-22T00:00:00Z。gh が失敗した)"] &&
      report["summary"].include?("run の記録を確かめられない"))

# 呼び出しの上限: 200 回で止め、それ以上は呼ばない。
failing = (1..250).map { |i| ev_run(1000 + i, conclusion: "failure") }
capped = base_routes.merge(
  RUNS_PATH.call(1) => { "body" => { "total_count" => 250, "workflow_runs" => failing[0, 100] } },
  RUNS_PATH.call(2) => { "body" => { "total_count" => 250, "workflow_runs" => failing[100, 100] } },
  RUNS_PATH.call(3) => { "body" => { "total_count" => 250, "workflow_runs" => failing[200, 50] } },
)
failing.each { |r| capped[JOBS_PATH.call(r["id"])] = { "body" => { "total_count" => 0, "jobs" => [] } } }
set_routes(gh_dir, capped)
out, _err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli call cap: exit 2 with the reason", st.exitstatus == 2 && report &&
      report["scope"]["not_seen"] == ["run の記録 (2026-10-15T00:00:00Z〜2026-10-22T00:00:00Z。API の呼び出しが上限の 200 回を超える)"])
check("cli call cap: stops at 200 calls (#{gh_calls(gh_dir).size})", gh_calls(gh_dir).size == 200)

# 一覧の上限 (created で絞ると 1000 本まで) を超える窓は読まない。
set_routes(gh_dir, base_routes.merge(RUNS_PATH.call(1) => { "body" => { "total_count" => 1001, "workflow_runs" => [] } }))
out, _err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli too many runs: exit 2", st.exitstatus == 2 && report && report["scope"]["not_seen"].first.to_s.include?("1000 本まで"))

# 応答の形が違えば (field の欠け) 所見なしに倒さない。
broken = base_routes.merge(JOBS_PATH.call(1) => { "body" => { "total_count" => 1, "jobs" => [{ "id" => 11 }] } })
set_routes(gh_dir, broken)
out, _err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli malformed response: exit 2", st.exitstatus == 2 && report && report["scope"]["not_seen"].first.to_s.include?("job の応答の形が想定と違う"))

# total_count に届かない一覧 (短い応答) や、読む間に total_count が変わる一覧は、確かめられない (F05)。
short = base_routes.merge(RUNS_PATH.call(1) => { "body" => { "total_count" => 4, "workflow_runs" => base_routes[RUNS_PATH.call(1)]["body"]["workflow_runs"] } })
set_routes(gh_dir, short)
out, _err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli short run list: exit 2", st.exitstatus == 2 && report && report["scope"]["not_seen"].first.to_s.include?("total_count と合わない"))
short_jobs = base_routes.merge(JOBS_PATH.call(1) => { "body" => { "total_count" => 2, "jobs" => base_routes[JOBS_PATH.call(1)]["body"]["jobs"] } })
set_routes(gh_dir, short_jobs)
out, _err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli short job list: exit 2", st.exitstatus == 2 && report && report["scope"]["not_seen"].first.to_s.include?("job の一覧が total_count と合わない"))
moving = (1..150).map { |i| ev_run(2000 + i) }
changed = base_routes.merge(
  RUNS_PATH.call(1) => { "body" => { "total_count" => 150, "workflow_runs" => moving[0, 100] } },
  RUNS_PATH.call(2) => { "body" => { "total_count" => 151, "workflow_runs" => moving[100, 50] } },
)
set_routes(gh_dir, changed)
out, _err, st = run_cli(clean, *EVENT_ARGS, env: GH_ENV)
report = JSON.parse(out) rescue nil
check("cli list changed while paging: exit 2", st.exitstatus == 2 && report && report["scope"]["not_seen"].first.to_s.include?("読む間に変わった"))

# --window-out: 窓と run の記録を確かめたかを、新しく作る file に JSON で書く (#580)。sweep は scope の人向けの行
# ではなく、この値でかけ直しと窓の時刻を進めるかを決める。
wo_dir = File.join(tmp, "window-out")
FileUtils.mkdir_p(wo_dir)
read_state = ->(path) { JSON.parse(File.read(path)) rescue nil }
set_routes(gh_dir, base_routes)
wo = File.join(wo_dir, "checked.json")
out, err, st = run_cli(clean, *EVENT_ARGS, "--window-out", wo, env: GH_ENV)
check("window-out checked: exit 1 with JSON (#{err})", st.exitstatus == 1 && (JSON.parse(out) rescue nil).is_a?(Hash))
check("window-out checked: state", read_state.call(wo) == { "since" => "2026-10-15T00:00:00Z", "until" => "2026-10-22T00:00:00Z", "events" => "checked" })
check("window-out checked: mode 600", File.exist?(wo) && (File.stat(wo).mode & 0o777) == 0o600)
set_routes(gh_dir, base_routes.reject { |k, _| k == ANN_PATH.call(71) })
wo = File.join(wo_dir, "unchecked.json")
out, _err, st = run_cli(repo, *EVENT_ARGS, "--window-out", wo, env: GH_ENV)
check("window-out unchecked: exit 2 with JSON", st.exitstatus == 2 && (JSON.parse(out) rescue nil).is_a?(Hash))
check("window-out unchecked: state", read_state.call(wo) == { "since" => "2026-10-15T00:00:00Z", "until" => "2026-10-22T00:00:00Z", "events" => "unchecked" })
# 在る file・指す先の無い symlink には書かない (stdout も出さず exit 2。sweep は「CI を確かめられない」にする)
set_routes(gh_dir, base_routes)
wo = File.join(wo_dir, "exists.json")
File.write(wo, "keep\n")
out, err, st = run_cli(clean, *EVENT_ARGS, "--window-out", wo, env: GH_ENV)
check("window-out existing file: exit 2, no stdout, file kept", st.exitstatus == 2 && out.empty? && File.read(wo) == "keep\n" &&
      err.include?("--window-out の file を書けません"))
wo = File.join(wo_dir, "link.json")
File.symlink(File.join(wo_dir, "link-target.json"), wo)
out, _err, st = run_cli(clean, *EVENT_ARGS, "--window-out", wo, env: GH_ENV)
check("window-out dangling symlink: exit 2, no stdout, target not created", st.exitstatus == 2 && out.empty? &&
      !File.exist?(File.join(wo_dir, "link-target.json")))
# --window-out は --since と一緒のときだけ (usage の誤り)。値の無い・- で始まる値も usage の誤り。
[["--window-out", File.join(wo_dir, "alone.json")], ["--since", "2026-10-15T00:00:00Z", "--window-out"],
 ["--since", "2026-10-15T00:00:00Z", "--window-out", "-x"]].each do |args|
  out, err, st = run_cli(clean, *args, env: GH_ENV)
  check("window-out usage #{args.first(3).inspect}: exit 2 with usage", st.exitstatus == 2 && out.empty? && err.include?("usage:"))
end
check("window-out usage: no file is created", !File.exist?(File.join(wo_dir, "alone.json")))
check("parse_window: --window-out is kept", CC.parse_window(EVENT_ARGS + %w[--window-out /x/y.json])[:out] == "/x/y.json")
check("parse_window: no --window-out is nil", CC.parse_window(EVENT_ARGS)[:out].nil?)

# 引数の誤りは run 全体の失敗 (stdout は空、usage を stderr に)。
[%w[--until 2026-10-22T00:00:00Z], %w[--since 2026-10-22], %w[--since 2026-10-22T00:00:00Z --since 2026-10-22T00:00:00Z]].each do |args|
  out, err, st = run_cli(clean, *args, env: GH_ENV)
  check("cli usage #{args.inspect}: exit 2 with usage", st.exitstatus == 2 && out.empty? && err.include?("usage:"))
end

# 時間の上限: 上限の時刻を過ぎた gh は止め、待ち続けない (GitHubApi を直接使う)。
set_routes(gh_dir, { "repo-view" => { "sleep" => 30, "body" => {} } })
saved_env = ENV.to_h.slice("PATH", "FAKE_GH_DIR")
ENV["PATH"] = GH_ENV["PATH"]
ENV["FAKE_GH_DIR"] = gh_dir
begin
  started = Time.now
  api = CC::GitHubApi.new(clean, Time.now + 1)
  err = begin
    api.json("repo", "view", "--json", "nameWithOwner,defaultBranchRef")
    nil
  rescue CC::EventError => e
    e.message
  end
  check("time cap: a hanging gh is stopped (#{err.inspect}, #{(Time.now - started).round(1)}s)",
        err.to_s.include?("時間が上限") && Time.now - started < 10)
  # gh の本体は終わったが、子が stdout を握ったまま: pipe の待ちも期限で止め、子 (同じ group) も止める (F03)。
  set_routes(gh_dir, { "repo-view" => { "orphan" => 30, "body" => {} } })
  started = Time.now
  orphan_api = CC::GitHubApi.new(clean, Time.now + 2)
  err = begin
    orphan_api.json("repo", "view", "--json", "nameWithOwner,defaultBranchRef")
    nil
  rescue CC::EventError => e
    e.message
  end
  check("time cap: a pipe held by a child is bounded (#{err.inspect}, #{(Time.now - started).round(1)}s)",
        err.to_s.include?("時間が上限") && Time.now - started < 10)
  orphan_pid = (File.read(File.join(gh_dir, "orphan.pid")).to_i rescue 0) # file が無ければ、確かめられないので失敗にする
  # kill された子は、親 (偽の gh) が先に終わっているので init に回収されるまで zombie で残りうる。zombie にも
  # Process.kill(0) は通るので、短い期限の中で消えるのを待つ (期限の後も残っていれば、止まっていないとして落とす)。
  # usage-reader-test の expect_group_stopped と同じ扱い (#571)。
  orphan_alive = lambda do
    Process.kill(0, orphan_pid)
    true
  rescue Errno::ESRCH
    false
  end
  orphan_gone_by = Time.now + 3
  sleep 0.1 while orphan_alive.call && Time.now < orphan_gone_by
  check("time cap: the child holding the pipe is stopped", orphan_pid.positive? && !orphan_alive.call)
  # 子が別の process group に移って pipe を握る: group を止めても pipe は閉じないが、reader を止めて待たない (F07)。
  # このとき gh の本体は先に終わっているが、回収 (wait) する前に signal を送り、回収した PID には送らない (F09)。
  # Process.kill と回収の順を記録して確かめる。
  signal_log = Module.new do
    class << self
      attr_accessor :events, :on
    end

    def kill(signal, *targets)
      SIGNAL_LOG.events << [:kill, targets.first] if SIGNAL_LOG.on
      super
    end

    def wait(*args)
      pid = super
      SIGNAL_LOG.events << [:reaped, pid] if SIGNAL_LOG.on && pid
      pid
    end

    def wait2(*args)
      result = super
      SIGNAL_LOG.events << [:reaped, result[0]] if SIGNAL_LOG.on && result
      result
    end
  end
  Object.const_set(:SIGNAL_LOG, signal_log)
  SIGNAL_LOG.events = []
  SIGNAL_LOG.on = true
  Process.singleton_class.prepend(SIGNAL_LOG)
  set_routes(gh_dir, { "repo-view" => { "orphan" => 30, "detached" => true, "body" => {} } })
  started = Time.now
  detached_api = CC::GitHubApi.new(clean, Time.now + 2)
  err = begin
    detached_api.json("repo", "view", "--json", "nameWithOwner,defaultBranchRef")
    nil
  rescue CC::EventError => e
    e.message
  ensure
    SIGNAL_LOG.on = false
  end
  events = SIGNAL_LOG.events
  late_kill = events.each_with_index.any? do |(kind, target), i|
    kind == :kill && events[0...i].any? { |(k, pid)| k == :reaped && pid == target.abs }
  end
  check("no signal to a reaped pid (#{events.inspect})", events.any? { |(k, _)| k == :kill } && !late_kill)
  check("time cap: a pipe held by a child in another group is bounded (#{err.inspect}, #{(Time.now - started).round(1)}s)",
        err.to_s.include?("時間が上限") && Time.now - started < 10)
  # pipe は読み終わったが、gh の本体が走り続ける: 本体の終わりの待ちも期限で止める。
  set_routes(gh_dir, { "repo-view" => { "close_and_sleep" => 30, "body" => {} } })
  started = Time.now
  closed_api = CC::GitHubApi.new(clean, Time.now + 2)
  err = begin
    closed_api.json("repo", "view", "--json", "nameWithOwner,defaultBranchRef")
    nil
  rescue CC::EventError => e
    e.message
  end
  check("time cap: a gh that closed its output and keeps running is bounded (#{err.inspect}, #{(Time.now - started).round(1)}s)",
        err.to_s.include?("時間が上限") && Time.now - started < 10)
  # 別の group に逃げた子は script では止められない。test も signal を送らず、fixture の sleep の上限で終わらせる
  # (後始末で PID の file を読むと、終わって再利用された PID を止めうるため)。
  past = CC::GitHubApi.new(clean, Time.now - 1)
  check("time cap: no call after the deadline", begin
    past.json("repo", "view", "--json", "nameWithOwner,defaultBranchRef")
    false
  rescue CC::EventError
    past.calls.zero?
  end)

  # ---- gh を起動した後の例外 (#987) ----
  # $thread_countdown 回目の Thread.new を、$thread_wait_for の file ができる (gh が group の子を起動する) のを待って
  # から失敗させる。$fail_pipe_read なら、pipe の read を失敗させる。$interrupt_after (:spawn / :wait2 / :wait) なら、
  # その呼び出しの直後に、別の thread から main の thread に割り込む (Interrupt)。起動した PID は $spawned に残す。
  failing_thread = Module.new do
    def new(*args, &block)
      if $thread_countdown
        $thread_countdown -= 1
        if $thread_countdown.zero?
          $thread_countdown = nil
          limit = Time.now + 5
          sleep 0.02 until File.exist?($thread_wait_for) || Time.now > limit
          raise ThreadError, "test"
        end
      end
      super
    end
  end
  Thread.singleton_class.prepend(failing_thread)
  failing_read = Module.new do
    def read(*args)
      raise IOError, "test" if $fail_pipe_read && !is_a?(File)

      super
    end
  end
  IO.prepend(failing_read)
  interrupting = Module.new do
    def spawn(*args)
      pid = super
      $spawned = pid
      interrupt_main(:spawn)
      pid
    end

    def wait2(*args)
      result = super
      interrupt_main(:wait2) if result
      result
    end

    def wait(*args)
      pid = super
      interrupt_main(:wait) if pid
      pid
    end

    private

    def interrupt_main(point)
      return unless $interrupt_after == point

      $interrupt_after = nil
      Thread.new { Thread.main.raise(Interrupt) }.join
    end
  end
  Process.singleton_class.prepend(interrupting)
  fault_call = lambda do |route, seconds|
    set_routes(gh_dir, { "repo-view" => route })
    $spawned = nil
    begin
      CC::GitHubApi.new(clean, Time.now + seconds).json("repo", "view", "--json", "nameWithOwner,defaultBranchRef")
      "ok"
    rescue CC::EventError => e
      e.message
    rescue Exception => e # 想定外の例外 (割り込みを含む) も、check の失敗として記録する
      "例外 #{e.class}"
    end
  end
  pid_in = ->(name) { File.read(File.join(gh_dir, name)).to_i rescue 0 }
  # gh (この process の直接の子) が止まって回収されたか。回収は呼び出しの中で済んでいるはずなので、待たずに waitpid で
  # 見る (ECHILD なら回収済み)。終わっていて未回収なら、ここで回収して失敗にする。走り続けていれば、test の後始末として
  # 止めて回収する。未回収の子の PID は再利用されないので、別の process に signal を送らない。
  reaped = lambda do |pid|
    return false unless pid.to_i.positive? # PID が無い (起動していない) なら、確かめられないので失敗にする

    begin
      done = Process.wait(pid, Process::WNOHANG)
    rescue Errno::ECHILD
      return true
    end
    if done.nil?
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
    false
  end
  # gh の子 (この process の孫) が止まったか。init に回収されるまで残りうるので、短い期限の中で消えるのを待つ。消えなくても
  # signal は送らない (回収された PID が再利用されていると、別の process を止めうるため)。残った子は fixture の sleep の
  # 上限で終わる。
  stopped = lambda do |pid|
    return false unless pid.to_i.positive? # PID が無い (起動していない) なら、確かめられないので失敗にする

    limit = Time.now + 3
    begin
      while Time.now < limit
        Process.kill(0, pid)
        sleep 0.05
      end
    rescue Errno::ESRCH, Errno::EPERM # EPERM はほかの user の process で、自分が起動した子ではない
      return true
    end
    false
  end
  kill_after_reap = lambda do |events|
    events.each_with_index.any? do |(kind, target), i|
      kind == :kill && events[0...i].any? { |(k, pid)| k == :reaped && pid == target.abs }
    end
  end

  # gh を起動できないときも、作った pipe をすべて閉じる (数える間は GC で閉じないようにする)。
  ENV["PATH"] = File.join(tmp, "no-gh")
  GC.disable
  open_fds = Dir.children("/dev/fd").size
  message = fault_call.call({ "body" => {} }, 20)
  left_fds = Dir.children("/dev/fd").size - open_fds
  GC.enable
  ENV["PATH"] = GH_ENV["PATH"]
  check("spawn failure: EventError (#{message})", message == "gh を起動できない")
  check("spawn failure: no pipe is left open (#{left_fds})", left_fds.zero?)
  # reader の thread を作れない: gh の本体と、group に残る子を止め、gh を回収する。
  $thread_countdown = 2
  $thread_wait_for = File.join(gh_dir, "orphan.pid")
  message = fault_call.call({ "orphan" => 30, "linger" => 30, "body" => {} }, 20)
  check("thread error: the ThreadError is raised (#{message})", message == "例外 ThreadError")
  check("thread error: gh is stopped and reaped", reaped.call(pid_in.call("gh.pid")))
  check("thread error: the child in the group of gh is stopped", stopped.call(pid_in.call("orphan.pid")))
  # reader の thread が読む途中で失敗しても、期限で止めたときは gh を回収してから決まった失敗 (EventError) にする。
  $fail_pipe_read = true
  message = fault_call.call({ "sleep" => 30, "body" => {} }, 1)
  $fail_pipe_read = false
  check("reader error: the deadline still ends in EventError (#{message})", message.include?("時間が上限"))
  check("reader error: gh is stopped and reaped", reaped.call($spawned))
  # 起動の直後 (PID を覚える前) に割り込まれても、gh を見失わずに止めて回収する (best effort)。
  $interrupt_after = :spawn
  message = fault_call.call({ "sleep" => 30, "body" => {} }, 20)
  check("interrupt after spawn (best effort): Interrupt is raised (#{message})", message == "例外 Interrupt")
  check("interrupt after spawn (best effort): gh is stopped and reaped", reaped.call($spawned))
  # 回収の直後 (PID を消す前) に割り込まれても、回収した PID と group に signal を送らない (best effort)。
  SIGNAL_LOG.events = []
  SIGNAL_LOG.on = true
  $interrupt_after = :wait2
  message = fault_call.call({ "body" => [] }, 20)
  SIGNAL_LOG.on = false
  events = SIGNAL_LOG.events
  check("interrupt after reap (best effort): Interrupt is raised (#{message})", message == "例外 Interrupt")
  check("interrupt after reap (best effort): no signal after the reap (#{events.inspect})",
        events.any? { |(k, _)| k == :reaped } && events.none? { |(k, _)| k == :kill })
  # 期限で止めて回収した直後 (PID を消す前) に割り込まれても、回収した PID に 2 回目の signal を送らない (best effort)。
  SIGNAL_LOG.events = []
  SIGNAL_LOG.on = true
  $interrupt_after = :wait
  message = fault_call.call({ "sleep" => 30, "body" => {} }, 1)
  SIGNAL_LOG.on = false
  events = SIGNAL_LOG.events
  check("interrupt after stop (best effort): Interrupt is raised (#{message})", message == "例外 Interrupt")
  check("interrupt after stop (best effort): no signal to the reaped pid (#{events.inspect})",
        events.any? { |(k, _)| k == :kill } && !kill_after_reap.call(events))
  $interrupt_after = nil
ensure
  saved_env.each { |k, v| ENV[k] = v }
  ENV.delete("FAKE_GH_DIR") unless saved_env.key?("FAKE_GH_DIR")
end

# 1 つの file の想定外の失敗は、その file を確かめられないにして、残りの file の結果を出す。
require "stringio"
orig_check_workflow = CC.method(:check_workflow)
CC.define_singleton_method(:check_workflow) do |path, content|
  raise NoMethodError, "boom" if path.end_with?("/reuse.yaml")

  orig_check_workflow.call(path, content)
end
saved_out, saved_err = $stdout, $stderr
$stdout, $stderr = StringIO.new, StringIO.new
saved_dir = Dir.pwd
begin
  Dir.chdir(repo)
  code = CC.main([])
  captured = [$stdout.string, $stderr.string]
ensure
  Dir.chdir(saved_dir)
  $stdout, $stderr = saved_out, saved_err
  CC.define_singleton_method(:check_workflow, orig_check_workflow)
end
report = JSON.parse(captured[0]) rescue nil
check("per-file unexpected exception: exit 2 with the other files",
      code == 2 && report && report["scope"]["not_seen"] == [".github/workflows/reuse.yaml (想定外の失敗 (NoMethodError))"] &&
        report["scope"]["seen"] == [".github/workflows/test.yml"] && !captured[0].include?("boom"))

# 想定外の例外は、Ruby の既定の exit 1 (所見あり と同じ値) でなく exit 2 で、stdout を空にする。
orig_check_repo = CC.method(:check_repo)
[NoMethodError, SystemStackError].each do |klass|
  CC.define_singleton_method(:check_repo) { |*_args| raise klass, "boom" }
  saved_out, saved_err = $stdout, $stderr
  $stdout, $stderr = StringIO.new, StringIO.new
  begin
    code = CC.main([])
    captured = [$stdout.string, $stderr.string]
  ensure
    $stdout, $stderr = saved_out, saved_err
    CC.define_singleton_method(:check_repo, orig_check_repo)
  end
  check("main #{klass}: exit 2, stdout empty, class on stderr",
        code == 2 && captured[0].empty? && captured[1].include?(klass.name) && !captured[1].include?("boom"))
end

# key の多い mapping でも、key の対応の検査は load 後の値の並びを 1 度だけ作る (key の数の二乗にしない)。時間では
# なく Hash#values の呼び出し回数で確かめる (in-process の検査の最後に置く。prepend はこの process の以後の Hash に
# 残るため。後ろの CLI の検査は別 process)。
module ValuesCounter
  class << self
    attr_accessor :count
  end
  self.count = 0

  def values
    ValuesCounter.count += 1
    super
  end
end
Hash.prepend(ValuesCounter)
many = "on: push\njobs:\n  j:\n    runs-on: x\n    timeout-minutes: 5\n    env:\n" +
       (1..2000).map { |i| "      K#{i}: v\n" }.join
ValuesCounter.count = 0
check("many keys: read", file_error(many).nil?)
check("many keys: values built once per mapping (#{ValuesCounter.count})", ValuesCounter.count < 20)

# C locale でも日本語の出力が壊れない。
out, err, st = run_cli(repo, env: { "LC_ALL" => "C", "LANG" => "C", "LC_CTYPE" => "C" })
check("cli under LC_ALL=C: exit 1 with valid JSON (#{err})", st.exitstatus == 1 && JSON.parse(out)["summary"].include?("確かめた"))

exit(@failed.zero? ? 0 : 1)
RUBY

echo "ok: ci-check-test"
