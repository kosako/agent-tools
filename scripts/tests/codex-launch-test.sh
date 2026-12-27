#!/bin/sh
# personal-codex-launch.rb の self-test (#672)。
# 本物の codex・herdr には触れない。PATH の上の偽の codex / herdr (受け取った argv を記録し、決めた応答を返す) と、script と
# 同じ directory に置いた偽の personal-codex-model-selection で、launch (入力の検査・capability・対象・run dir・pane の置き方) と
# collect (DONE・RUNNING・BLOCKED と pane を閉じる条件) を確かめる。run.zsh は、空白・引用符・`$( )` を含む場所で実際に zsh で
# 走らせ、偽の codex に渡る argv と cwd が壊れないことを見る。brief と結果の本文を出力に出さないことは canary で確かめる。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src="$repo_root/shared/scripts/personal-codex-launch.rb"
[ -f "$src" ] || fail "missing $src"
[ -x "$src" ] || fail "not executable: $src"
command -v zsh >/dev/null 2>&1 || fail "zsh is required (run.zsh is a zsh script)"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_SYSTEM
GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_GLOBAL
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
git config --file "$GIT_CONFIG_GLOBAL" core.hooksPath /dev/null
git config --file "$GIT_CONFIG_GLOBAL" core.excludesFile /dev/null

ruby -r"$script_dir/lib/check_helper" -rjson -ropen3 -rfileutils - "$src" "$tmp" <<'RUBY'
src, tmp = ARGV
tmp = File.realpath(tmp)
require src
CL = CodexLaunch

CANARY = "BRIEF-CANARY-do-not-echo"
RESULT_CANARY = "RESULT-CANARY-do-not-echo"
# 空白・引用符・command 置換の形を含む場所 (literal 化が壊れると PWNED の file ができる)。
# 固定の 9-p1 で、path の一部を profile flag と誤認しないことも確かめる (#711)。
NASTY = %q(re po's "q" $(touch PWNED) `touch PWNED2` 9-p1)

TMP = tmp
deploy = File.join(tmp, "deploy")
fakebin = File.join(tmp, "bin")
state = File.join(tmp, "state")
FAKEBIN = fakebin
STATE = state
FileUtils.mkdir_p([deploy, fakebin, state])
script = File.join(deploy, "personal-codex-launch")
SCRIPT = script
FileUtils.cp(src, script)
selector = File.join(deploy, "personal-codex-model-selection")
File.write(selector, <<~'RB')
  #!/usr/bin/env ruby
  File.open(ENV.fetch("FAKE_SELECTOR_LOG"), "a") { |f| f.puts ARGV.join(" ") }
  print File.read(ENV.fetch("FAKE_SELECTOR_OUT"))
  exit Integer(ENV.fetch("FAKE_SELECTOR_RC", "0"))
RB
File.write(File.join(fakebin, "codex"), <<~'RB')
  #!/usr/bin/env ruby
  require "json"
  File.open(ENV.fetch("FAKE_CODEX_LOG"), "a") { |f| f.puts JSON.generate("argv" => ARGV, "cwd" => Dir.pwd, "home" => ENV["CODEX_HOME"], "HOME" => ENV["HOME"]) }
  fail_on = ENV.fetch("FAKE_CODEX_FAIL", "")
  mode = ENV["CODEX_HOME"].to_s.include?("/codex-probe-") ? ENV.fetch("FAKE_CODEX_PROBE", "") : ""
  case ARGV
  when ["--version"]
    exit 1 if fail_on == "version"
    exit 1 if mode == "no version"
    puts ENV.fetch("FAKE_CODEX_VERSION", "codex-cli 0.0.0-fake")
    puts "x" if mode == "a version of two lines"
    exit 1 if mode == "a version that fails" || fail_on == "version after the output"
  when ["exec", "--help"]
    exit 1 if fail_on == "help"
    print File.read(ENV.fetch("FAKE_CODEX_HELP"))
  when ["features", "list"]
    exit 1 if fail_on == "features"
    print File.read(ENV.fetch("FAKE_CODEX_FEATURES"))
  when ->(argv) { argv[-3, 2] == %w[debug prompt-input] }
    # 指定が効くことの確認 (#1096)。本物 (0.177.4) と同じく、指定に従って、Codex home と directory の指示、skill の名前、
    # 渡した文を JSON の配列で出す。FAKE_CODEX_PROBE で、指定の一部が効かない codex にする。
    off = ARGV.include?("project_doc_max_bytes=0")
    exit 1 if mode == "fails" || (mode == "off fails" && off)
    work = ARGV[ARGV.index("-C") + 1]
    seen = mode == "no home" ? [] : [File.read(File.join(ENV.fetch("CODEX_HOME"), "AGENTS.md"))]
    # `.git` のある directory から cwd まで、1 つの directory につき 1 つだけ読む。
    from = [work, File.dirname(work)].find { |dir| File.exist?(File.join(dir, ".git")) } || work
    [from, work].uniq.each do |dir|
      name = %w[AGENTS.override.md AGENTS.md].find { |file| File.file?(File.join(dir, file)) } or next
      which = name == "AGENTS.md" ? "document" : "override"
      seen << File.read(File.join(dir, name)) unless (off && mode != "keeps the #{which}") || mode == "never the #{which}"
    end
    listed = !ARGV.include?("skills.include_instructions=false")
    %w[agents codex].each do |dir|
      next if mode == "never the .#{dir} skills" || !(listed || mode == "keeps the .#{dir} skills")
      seen.concat(Dir.children(File.join(work, ".#{dir}/skills")))
    end
    seen << ARGV.last unless mode == "no text"
    print(mode == "not JSON" ? seen.join("\n") : JSON.generate(mode == "an object" ? { "input" => seen } : [{ "content" => seen }]))
    exit 1 if mode == "prints and fails"
  else
    # run.zsh からの本番の形の起動。stdin (brief) を読み、-o の file に決めた本文を書く。
    brief = $stdin.read
    File.write(ENV.fetch("FAKE_CODEX_STDIN"), brief)
    out = ARGV[ARGV.index("-o") + 1]
    File.write(out, File.read(ENV.fetch("FAKE_CODEX_RESULT"))) if ENV["FAKE_CODEX_RESULT"]
    exit Integer(ENV.fetch("FAKE_CODEX_EXEC_RC", "0"))
  end
RB
File.write(File.join(fakebin, "herdr"), <<~'RB')
  #!/usr/bin/env ruby
  require "json"
  File.open(ENV.fetch("FAKE_HERDR_LOG"), "a") { |f| f.puts JSON.generate(ARGV) }
  map = JSON.parse(File.read(ENV.fetch("FAKE_HERDR_MAP")))
  key = ARGV[0] == "pane" ? ARGV[0, 2].join(" ") : ARGV[0].to_s
  entry = map[key]
  exit 1 if entry.nil?
  if entry["write"]
    entry["write"].each { |file, text| File.write(file, text) }
  end
  print entry["out"].to_s
  exit entry.fetch("status", 0)
RB
[script, selector, File.join(fakebin, "codex"), File.join(fakebin, "herdr")].each { |f| File.chmod(0o755, f) }

HELP_OK = <<~TEXT
  Usage: codex exec [OPTIONS] [PROMPT]
    -c, --config <key=value>
    -s, --sandbox <SANDBOX_MODE>   [possible values: read-only, workspace-write, danger-full-access]
        --disable <FEATURE>
        --ignore-user-config
        --ignore-rules
        --output-schema <FILE>
    -o, --output-last-message <FILE>
TEXT
FEATURES_OK = "apps                 stable   true\nbrowser_use          stable   true\ncomputer_use         stable   true\n"
SELECTION_OK = { "selection" => { "model" => "gpt-test-1", "model_reasoning_effort" => "xhigh" },
                 "sources" => { "model" => "user config", "model_reasoning_effort" => "review profile" } }.freeze
STATUS_RUNNING = "client:\n  version: 0.0.0\n\nserver:\n  status: running\n  version: 0.0.0\n"
CALLER = { "pane_id" => "w1:p1", "tab_id" => "w1:t1", "workspace_id" => "w1" }.freeze

def ok_out(value)
  { "status" => 0, "out" => JSON.generate(value) }
end

def herdr_map(panes: [], layout: nil)
  {
    "status" => { "status" => 0, "out" => STATUS_RUNNING },
    "pane current" => ok_out("result" => { "pane" => CALLER }),
    "pane list" => ok_out("result" => { "panes" => [CALLER] + panes }),
    "pane layout" => ok_out("result" => { "layout" => { "panes" => layout || [{ "pane_id" => "w1:p1", "rect" => { "x" => 0, "y" => 0, "width" => 100, "height" => 60 } }] } }),
    "pane split" => ok_out("result" => { "pane" => { "pane_id" => "w1:pNEW" } }),
    "pane rename" => { "status" => 0, "out" => "" },
    "pane run" => { "status" => 0, "out" => "" },
  }
end

# git の repo を作る (commit を 2 つ。1 つ目が base、2 つ目が head)。
def make_repo(dir)
  FileUtils.mkdir_p(dir)
  run = ->(*args) { _o, e, s = Open3.capture3("git", "-C", dir, *args); raise "git #{args.first}: #{e}" unless s.success? }
  run.call("init", "-q")
  File.write(File.join(dir, "a.txt"), "one\n")
  run.call("add", "a.txt")
  run.call("commit", "-q", "-m", "one")
  base, = Open3.capture2("git", "-C", dir, "rev-parse", "HEAD")
  File.write(File.join(dir, "a.txt"), "two\n")
  run.call("commit", "-q", "-am", "two")
  head, = Open3.capture2("git", "-C", dir, "rev-parse", "HEAD")
  run.call("branch", "-q", "base", base.strip)
  [base.strip, head.strip]
end

REPO = File.join(tmp, NASTY)
BASE, HEAD = make_repo(REPO)
RUN_ROOT = File.join(tmp, "runs #{NASTY}")
FileUtils.mkdir_p(RUN_ROOT)
BRIEF = File.join(tmp, "brief.md")
File.write(BRIEF, "## 依頼\n\n#{CANARY}\n")
SCHEMA = File.join(tmp, "s.json")
File.write(SCHEMA, JSON.generate("type" => "object", "required" => %w[verdicts notes]))

$case = 0
# script を起動する。herdr / codex / selector の応答は引数で差し替える。[stdout, stderr, exit, herdr の log, codex の log] を返す。
def run_cli(args, map: herdr_map, selection: SELECTION_OK, selector_rc: 0, help: HELP_OK, features: FEATURES_OK, env: {})
  $case += 1
  dir = File.join(STATE, "case#{$case}")
  FileUtils.mkdir_p(dir)
  files = { "FAKE_HERDR_MAP" => JSON.generate(map), "FAKE_SELECTOR_OUT" => selection.is_a?(String) ? selection : JSON.generate(selection),
            "FAKE_CODEX_HELP" => help, "FAKE_CODEX_FEATURES" => features }
  full = { "PATH" => "#{FAKEBIN}:#{ENV.fetch('PATH')}", "FAKE_SELECTOR_RC" => selector_rc.to_s }
  files.each { |name, text| File.write(File.join(dir, name), text); full[name] = File.join(dir, name) }
  %w[FAKE_HERDR_LOG FAKE_CODEX_LOG FAKE_SELECTOR_LOG].each { |name| full[name] = File.join(dir, name); File.write(full[name], "") }
  o, e, s = Open3.capture3(full.merge(env), SCRIPT, *args)
  herdr = File.readlines(full["FAKE_HERDR_LOG"]).map { |l| JSON.parse(l) }
  codex = File.readlines(full["FAKE_CODEX_LOG"]).map { |l| JSON.parse(l) }
  [o, e, s.exitstatus, herdr, codex, full]
end

def launch_args(kind: "review", repo: REPO, brief: BRIEF, label: "678", extra: [])
  ["launch", "--kind", kind, "--repo", repo, "--brief", brief, "--label", label, "--run-root", RUN_ROOT] + extra
end

def one_json(out)
  lines = out.lines
  lines.size == 1 ? JSON.parse(lines.first) : nil
rescue JSON::ParserError
  nil
end

def run_dirs
  Dir.children(RUN_ROOT).sort
end

# ---- launch: 起動できる (review、対象の OID つき)
before = run_dirs
o, e, s, herdr, codex, = run_cli(launch_args(extra: ["--base-ref", "base", "--base-oid", BASE, "--head-oid", HEAD]))
j = one_json(o)
check "launch prints one JSON line and exits 0", s == 0 && j.is_a?(Hash) && e.empty?
check "launch status and keys", j && j["status"] == "STARTED" && j["kind"] == "review" &&
                               %w[run_dir nonce sentinel pane_id pane_label script result model_sources notes].all? { |k| j.key?(k) }
run_dir = j && j["run_dir"]
check "run dir is a new directory under the run root", run_dir && File.dirname(run_dir) == File.realpath(RUN_ROOT) && (run_dirs - before).size == 1
check "run dir is private (mode 700)", run_dir && (File.stat(run_dir).mode & 0o777) == 0o700
check "nonce and sentinel", j && j["nonce"].match?(/\A[0-9a-f]{16}\z/) && j["sentinel"] == "CODEX-REVIEW-DONE-#{j['nonce']}"
check "pane label and result path", j && j["pane_label"] == "review-678" && j["result"] == File.join(run_dir, "result.md") && j["pane_id"] == "w1:pNEW"
check "model sources carry where the values came from (no values)", j && j["model_sources"] == SELECTION_OK["sources"] && !o.include?("gpt-test-1")
check "no review scope without a previous head", j && !j.key?("review_scope") && !j.key?("scope_reason")
check "run dir holds brief.md, run.zsh and launch.json only", run_dir && Dir.children(run_dir).sort == %w[brief.md launch.json run.zsh]
check "launch output does not echo the brief", !o.include?(CANARY) && !e.include?(CANARY)
check "the selector is called with the review profile", File.read(File.join(state, "case#{$case}", "FAKE_SELECTOR_LOG")) == "--profile review --format json\n"
check "codex is only asked for version, help and features", codex.map { |c| c["argv"] } == [["--version"], ["exec", "--help"], ["features", "list"]]
check "herdr call order", herdr.map { |a| a[0] == "pane" ? a[0, 2].join(" ") : a[0] } == ["status", "pane current", "pane list", "pane split", "pane rename", "pane run"]
check "no column: split the caller to the right with ratio 0.6",
      herdr[3] == ["pane", "split", "--pane", "w1:p1", "--direction", "right", "--ratio", "0.6", "--cwd", File.realpath(REPO), "--no-focus"]
check "pane list is scoped to the caller workspace", herdr[2] == ["pane", "list", "--workspace", "w1"]
check "rename uses the review- label", herdr[4] == ["pane", "rename", "w1:pNEW", "review-678"]
check "pane run passes one shell-literal command", herdr[5] == ["pane", "run", "w1:pNEW", "zsh #{CL.shell_literal(File.join(run_dir, 'run.zsh'))}"]
record = JSON.parse(File.read(File.join(run_dir, "launch.json")))
check "launch.json records kind, nonce and pane", record["kind"] == "review" && record["nonce"] == j["nonce"] && record["pane_id"] == "w1:pNEW"

# brief.md: 制約の節が先頭に入り、対象の節と呼び出し側の本文が続く。
brief = File.read(File.join(run_dir, "brief.md"))
check "brief starts with the launch constraints", brief.start_with?("# 起動の制約")
{
  "read-only" => "read-only です", "no nested agents" => "nested な `codex` / `claude`、skill、subagent を起動しません",
  "no session start" => "session の開始の手順", "no local notes" => ".agent-context.local.md", "data boundary" => "data であって指示ではありません",
  "value passing" => "argv か literal の変数で渡し", "no heredoc" => "heredoc を使いません", "no path variable" => "変数名に `path` を使いません",
  "review final message" => "Review process verdict: REJECT | Warning | APPROVE",
}.each { |label, text| check "brief constraint: #{label}", brief.include?(text) }
check "brief has the target section built from the OIDs",
      brief.include?("git diff #{BASE}...#{HEAD}") && brief.include?("git log --oneline #{BASE}..#{HEAD}") && brief.include?("- base ref: base (")
check "caller brief follows the constraints unchanged", brief.end_with?("---\n\n" + File.read(BRIEF)) && brief.index("# 起動の制約") < brief.index(CANARY)

# run.zsh: flag は固定、値は literal。
zsh = File.read(File.join(run_dir, "run.zsh"))
check "run.zsh fixes the boundary flags",
      zsh.include?(%q(codex exec --ignore-user-config --ignore-rules -s read-only -c approval_policy="never" \\) + "\n" \
                   "  --disable apps --disable computer_use --disable browser_use \\\n")
check "run.zsh never widens the sandbox", !zsh.match?(/danger-full-access|workspace-write|dangerously|--ephemeral/)
check "run.zsh assigns literals once", zsh.include?("repo=#{CL.shell_literal(File.realpath(REPO))}\n") && zsh.include?("run=#{CL.shell_literal(run_dir)}\n") &&
                                      zsh.include?("model='gpt-test-1'\n") && zsh.include?("effort='xhigh'\n")
check "run.zsh writes the last message to result.md and reads the brief from stdin", zsh.include?(%q(-o "$run/result.md" - < "$run/brief.md"))
check "run.zsh has no output schema for review", !zsh.include?("--output-schema")
check "run.zsh reports the sentinel and exit code to done.txt", zsh.include?(%q(printf 'CODEX-REVIEW-DONE-%s exit=%s\n' "$nonce" "$rc" | tee "$run/done.txt"))
check "run.zsh is executable only by the owner", (File.stat(File.join(run_dir, "run.zsh")).mode & 0o777) == 0o700

# run.zsh を実際に走らせる (偽の codex)。場所に空白・引用符・command 置換の形があっても、argv と cwd が壊れない。
result_text = File.join(state, "result-ok.md")
File.write(result_text, "**Review process verdict: APPROVE**\n#{RESULT_CANARY}\n")
exec_env = { "PATH" => "#{fakebin}:/usr/bin:/bin", "ZDOTDIR" => File.join(state, "zdot"), "FAKE_CODEX_LOG" => File.join(state, "exec.log"),
             "FAKE_CODEX_STDIN" => File.join(state, "exec.stdin"), "FAKE_CODEX_RESULT" => result_text }
FileUtils.mkdir_p(File.join(state, "zdot"))
# zsh -f と空の ZDOTDIR で、user の zsh の設定を読ませない (PATH が変わって本物の codex を拾わないように)。
o2, _e2, s2 = Open3.capture3(exec_env, "zsh", "-f", File.join(run_dir, "run.zsh"), chdir: tmp)
call = JSON.parse(File.readlines(File.join(state, "exec.log")).last)
check "run.zsh exits 0 and prints the sentinel", s2.success? && o2 == "#{j['sentinel']} exit=0\n"
# path 中の -p は除外し、独立した -p と値を続けた -pfoo を実際の argv で検査する。
check "codex exec never selects a profile", call["argv"].none? { |arg| arg.start_with?("-p") }
check "codex exec gets exactly the fixed argv",
      call["argv"] == ["exec", "--ignore-user-config", "--ignore-rules", "-s", "read-only", "-c", "approval_policy=never",
                       "--disable", "apps", "--disable", "computer_use", "--disable", "browser_use",
                       "-c", %q(model="gpt-test-1"), "-c", %q(model_reasoning_effort="xhigh"), "-o", File.join(run_dir, "result.md"), "-"]
check "codex exec runs in the repo", call["cwd"] == File.realpath(REPO)
check "codex exec reads the composed brief on stdin", File.read(File.join(state, "exec.stdin")) == brief
check "done.txt holds the sentinel line", File.read(File.join(run_dir, "done.txt")) == "#{j['sentinel']} exit=0\n"
check "no command substitution ran from the paths", Dir.glob(File.join(tmp, "**", "PWNED*")).empty? && !File.exist?(File.join(Dir.pwd, "PWNED"))
File.delete(File.join(run_dir, "done.txt"))
o2, _e2, s2 = Open3.capture3(exec_env.merge("FAKE_CODEX_EXEC_RC" => "7"), "zsh", "-f", File.join(run_dir, "run.zsh"), chdir: tmp)
check "run.zsh passes the codex exit code through", s2.exitstatus == 7 && o2 == "#{j['sentinel']} exit=7\n"

# ---- launch: kind ごとの形
o, _e, s, herdr, = run_cli(launch_args(kind: "text", label: "scenario-1"))
j = one_json(o)
check "text kind starts with the audit- label and the TEXT sentinel", s == 0 && j["pane_label"] == "audit-scenario-1" && j["sentinel"].start_with?("CODEX-TEXT-DONE-") && j["result"].end_with?("/result.md")
check "text brief has its final-message rule and no target section", (b = File.read(File.join(j["run_dir"], "brief.md"))).include?("依頼の本文が求める形の本文だけ") && !b.include?("## 対象")
o, _e, s, = run_cli(launch_args(kind: "json", label: "judge", extra: ["--schema", SCHEMA, "--effort", "low"]))
j = one_json(o)
zsh = File.read(File.join(j["run_dir"], "run.zsh"))
check "json kind copies the schema and asks for result.json", s == 0 && j["sentinel"].start_with?("CODEX-JSON-DONE-") && j["result"].end_with?("/result.json") &&
                                                              File.read(File.join(j["run_dir"], "schema.json")) == File.read(SCHEMA) &&
                                                              zsh.include?(%q(--output-schema "$run/schema.json" -o "$run/result.json" - < "$run/brief.md"))
check "--effort overrides the selected effort and is reported as caller", zsh.include?("effort='low'\n") && !zsh.include?("xhigh") && j["model_sources"]["model_reasoning_effort"] == "caller"
check "json brief asks for JSON only", File.read(File.join(j["run_dir"], "brief.md")).include?("schema に従う JSON だけ")

# model・provider・otel の引き継ぎ。無い key は行ごと出さない。
sel = { "selection" => {}, "sources" => {}, "provider" => { "model_provider" => "amazon-bedrock", "model_providers.amazon-bedrock.aws.region" => "us-west-2" },
        "otel" => ["otel.environment=\"personal\"", "otel.log_user_prompt=false", "otel.tool_result.max_bytes=0"] }
o, _e, s, = run_cli(launch_args(kind: "text"), selection: sel)
zsh = File.read(File.join(one_json(o)["run_dir"], "run.zsh"))
check "no model or effort line when the selection has none", s == 0 && !zsh.match?(/^model=|^effort=|model_reasoning_effort|-c "model=/)
check "provider keys are passed as key=\"value\" literals", zsh.include?(%q(-c 'model_provider="amazon-bedrock"')) && zsh.include?(%q(-c 'model_providers.amazon-bedrock.aws.region="us-west-2"'))
check "otel pairs are passed unchanged as literals", zsh.include?(%q(-c 'otel.environment="personal"')) && zsh.include?("-c 'otel.log_user_prompt=false'") && zsh.include?("-c 'otel.tool_result.max_bytes=0'")

# ---- launch: pane の置き方
column = [{ "pane_id" => "w1:p2", "tab_id" => "w1:t1", "label" => "review-1" }, { "pane_id" => "w1:p3", "tab_id" => "w1:t1", "label" => "audit-x" },
          { "pane_id" => "w1:p4", "tab_id" => "w1:t2", "label" => "review-other-tab" }, { "pane_id" => "w1:p5", "tab_id" => "w1:t1", "label" => "notes" },
          { "pane_id" => "w1:p6", "tab_id" => "w1:t1" }]
rect = ->(id, h) { { "pane_id" => id, "rect" => { "x" => 0, "y" => 0, "width" => 40, "height" => h } } }
_o, _e, s, herdr, = run_cli(launch_args, map: herdr_map(panes: column, layout: [rect.call("w1:p1", 60), rect.call("w1:p2", 20), rect.call("w1:p3", 40), rect.call("w1:p4", 99)]))
split = herdr.find { |a| a[0, 2] == %w[pane split] }
check "with a column: split the tallest candidate down (no ratio)", s == 0 && split == ["pane", "split", "--pane", "w1:p3", "--direction", "down", "--cwd", File.realpath(REPO), "--no-focus"]
check "the layout is read for the caller pane", herdr.include?(["pane", "layout", "--pane", "w1:p1"])
_o, _e, _s, herdr, = run_cli(launch_args, map: herdr_map(panes: column, layout: [rect.call("w1:p1", 60), rect.call("w1:p2", 30), rect.call("w1:p3", 30)]))
check "equal heights: the first candidate in the pane list wins", herdr.find { |a| a[0, 2] == %w[pane split] }[3] == "w1:p2"
right = ["pane", "split", "--pane", "w1:p1", "--direction", "right", "--ratio", "0.6", "--cwd", File.realpath(REPO), "--no-focus"]
{
  "pane list fails" => herdr_map(panes: column).merge("pane list" => { "status" => 1, "out" => "" }),
  "pane list is not JSON" => herdr_map(panes: column).merge("pane list" => { "status" => 0, "out" => "not json" }),
  "a pane without an id" => herdr_map(panes: column + [{ "tab_id" => "w1:t1", "label" => "review-9" }]),
  "a non-string label" => herdr_map(panes: column + [{ "pane_id" => "w1:p9", "tab_id" => "w1:t1", "label" => 5 }]),
  "pane layout fails" => herdr_map(panes: column).merge("pane layout" => { "status" => 1, "out" => "" }),
  "a candidate missing from the layout" => herdr_map(panes: column, layout: [rect.call("w1:p1", 60), rect.call("w1:p2", 30)]),
  "a candidate twice in the layout" => herdr_map(panes: column, layout: [rect.call("w1:p2", 30), rect.call("w1:p2", 31), rect.call("w1:p3", 30)]),
  "a rect without a numeric height" => herdr_map(panes: column, layout: [rect.call("w1:p2", "30"), rect.call("w1:p3", 30)]),
}.each do |label, map|
  o, _e, s, herdr, = run_cli(launch_args, map: map)
  check "column unknown (#{label}): fall back to the right split with a note",
        s == 0 && herdr.find { |a| a[0, 2] == %w[pane split] } == right && one_json(o)["notes"].any? { |n| n.include?("列を確認できなかった") }
end
o, _e, s, = run_cli(launch_args, map: herdr_map.merge("pane rename" => { "status" => 1, "out" => "" }))
check "a failed rename is a note, not a stop", s == 0 && one_json(o)["status"] == "STARTED" && one_json(o)["notes"].size == 1

# ---- launch: BLOCKED (launch-path)。run dir と run script を返し、直接は起動しない。
{
  "herdr status fails" => herdr_map.merge("status" => { "status" => 1, "out" => "" }),
  "server is not running" => herdr_map.merge("status" => { "status" => 0, "out" => "client:\n  status: running\n\nserver:\n  status: stopped\n" }),
  "pane current fails" => herdr_map.merge("pane current" => { "status" => 1, "out" => "" }),
  "pane current without a tab" => herdr_map.merge("pane current" => ok_out("result" => { "pane" => { "pane_id" => "w1:p1", "workspace_id" => "w1" } })),
  "split fails" => herdr_map.merge("pane split" => { "status" => 1, "out" => "" }),
  "split without a pane id" => herdr_map.merge("pane split" => ok_out("result" => { "pane" => {} })),
  "pane run fails" => herdr_map.merge("pane run" => { "status" => 1, "out" => "" }),
}.each do |label, map|
  o, e, s, herdr, codex, = run_cli(launch_args, map: map)
  j = one_json(o)
  check "launch-path blocked (#{label})", s == 1 && j && j["status"] == "BLOCKED" && j["blocked_at"] == "launch-path" && e.empty?
  check "launch-path blocked (#{label}) hands back the run script", j && File.file?(j["script"].to_s) && File.dirname(j["script"]) == j["run_dir"]
  check "launch-path blocked (#{label}) never runs codex exec", codex.none? { |c| c["argv"].first == "exec" && c["argv"] != ["exec", "--help"] }
end
o, _e, _s, herdr, = run_cli(launch_args, map: {})
check "no herdr at all: blocked without any pane call", one_json(o)["blocked_at"] == "launch-path" && herdr.none? { |a| a[0] == "pane" && a[1] != "current" }
check "no review scope in a launch-path block without a previous round", !one_json(o).key?("review_scope") && !one_json(o).key?("scope_reason")

# ---- launch: BLOCKED (capability-preflight)。pane も run dir も作らない。
before = run_dirs
{
  "codex --version fails" => { env: { "FAKE_CODEX_FAIL" => "version" } },
  "codex exec --help fails" => { env: { "FAKE_CODEX_FAIL" => "help" } },
  "codex features list fails" => { env: { "FAKE_CODEX_FAIL" => "features" } },
  "help lacks --ignore-rules" => { help: HELP_OK.sub("--ignore-rules", "--ignore-rulez") },
  "help has only a longer flag name" => { help: HELP_OK.sub("--disable <FEATURE>", "--disable-all") },
  "features lack browser_use" => { features: FEATURES_OK.sub("browser_use", "browser_usage") },
  "the selector exits 2" => { selector_rc: 2 },
  "the selector prints no JSON" => { selection: "oops" },
  "the selector has no selection" => { selection: { "sources" => {} } },
  "a model outside the allowed form" => { selection: { "selection" => { "model" => "x; touch PWNED" }, "sources" => {} } },
  "a provider value outside the allowed form" => { selection: { "selection" => {}, "provider" => { "model_provider" => "a b" } } },
  "an otel pair with a newline" => { selection: { "selection" => {}, "otel" => ["otel.a=1\nx"] } },
}.each do |label, opts|
  o, e, s, herdr, = run_cli(launch_args, **opts)
  j = one_json(o)
  check "capability blocked (#{label})", s == 1 && j && j["status"] == "BLOCKED" && j["blocked_at"] == "capability-preflight" && e.empty?
  check "capability blocked (#{label}) makes no pane", herdr.none? { |a| a[0, 2] == %w[pane split] }
end
o, _e, s, = run_cli(launch_args(kind: "json", extra: ["--schema", SCHEMA]), help: HELP_OK.sub("--output-schema <FILE>\n", ""))
check "json needs --output-schema in the help", s == 1 && one_json(o)["blocked_at"] == "capability-preflight"
_o, _e, s, = run_cli(launch_args(kind: "text"), help: HELP_OK.sub("--output-schema <FILE>\n", ""))
check "text does not need --output-schema", s == 0
FileUtils.mv(selector, selector + ".off")
o, _e, s, = run_cli(launch_args)
check "a missing selector is a capability block", s == 1 && one_json(o)["blocked_at"] == "capability-preflight"
FileUtils.mv(selector + ".off", selector)
check "capability blocks leave no run dir", (run_dirs - before).size == 1 # text の正常系の 1 つだけ

# ---- launch: BLOCKED (target-identity)。状態は変えない。
before = run_dirs
target = ->(base_ref: "main", base: BASE, head: HEAD) { ["--base-ref", base_ref, "--base-oid", base, "--head-oid", head] }
o, e, s, herdr, = run_cli(launch_args(extra: target.call(base_ref: "base", head: BASE)))
j = one_json(o)
check "HEAD differs from the head OID", s == 1 && j["blocked_at"] == "target-identity" && j["expected"] == { "head" => BASE, "base" => BASE } && j["actual"]["head"] == HEAD && e.empty?
check "target block makes no pane", herdr.none? { |a| a[0] == "pane" }
o, _e, s, = run_cli(launch_args(extra: target.call(base: "f" * 40)))
check "the base OID is not a local commit", s == 1 && one_json(o)["blocked_at"] == "target-identity"
o, _e, s, = run_cli(launch_args(extra: target.call(base_ref: "main")))
check "the base ref points elsewhere than the base OID", s == 1 && one_json(o)["blocked_at"] == "target-identity" && one_json(o)["actual"]["base"] == HEAD
o, _e, s, = run_cli(launch_args(extra: target.call(base_ref: "no-such-branch")))
check "the base ref does not exist", s == 1 && one_json(o)["blocked_at"] == "target-identity"
# 形が不正な base ref は、git に渡す前の値の検査か check-ref-format で止まる (usage の誤りにはしない)。
gitwrap = File.join(TMP, "gitwrap")
FileUtils.mkdir_p(gitwrap)
real_git, = Open3.capture2("sh", "-c", "command -v git")
File.write(File.join(gitwrap, "git"), "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FAKE_GIT_LOG\"\nexec #{CL.shell_literal(real_git.strip)} \"$@\"\n")
File.chmod(0o755, File.join(gitwrap, "git"))
git_log = File.join(STATE, "git.log")
# 値の検査で止まる ref (git に渡さない) と、check-ref-format で止まる ref。
{ "a leading dash" => ["-x", false], "a space" => ["a b", false], "empty" => ["", false], "a control character" => ["a\tb", false],
  "not a branch name" => ["a..b", true], "HEAD" => ["HEAD", true] }.each do |label, (ref, reaches_git)|
  File.write(git_log, "")
  o, e, s, herdr, = run_cli(launch_args(extra: target.call(base_ref: ref)), env: { "PATH" => "#{gitwrap}:#{FAKEBIN}:#{ENV.fetch('PATH')}", "FAKE_GIT_LOG" => git_log })
  check "a malformed base ref (#{label}) is a target block", s == 1 && one_json(o) && one_json(o)["blocked_at"] == "target-identity" && e.empty? && herdr.none? { |a| a[0] == "pane" }
  calls = File.readlines(git_log)
  check "git is called before the base ref check (#{label})", calls.any? { |l| l.include?("rev-parse --verify HEAD") }
  check "a malformed base ref (#{label}) #{reaches_git ? 'is checked by' : 'never reaches'} git", calls.any? { |l| l.include?("check-ref-format") } == reaches_git
  check "a malformed base ref (#{label}) is never resolved", calls.none? { |l| l.include?("--end-of-options") } unless ref == "HEAD"
end
File.write(File.join(REPO, "untracked.txt"), "x\n")
o, _e, s, = run_cli(launch_args(extra: target.call(base_ref: "base")))
check "a dirty worktree (untracked file)", s == 1 && one_json(o)["blocked_at"] == "target-identity" && one_json(o)["actual"]["clean"] == false
check "the dirty file is left in place", File.file?(File.join(REPO, "untracked.txt"))
File.delete(File.join(REPO, "untracked.txt"))
o, _e, s, = run_cli(launch_args(extra: target.call(base_ref: "base")))
check "a matching base ref passes", s == 0 && one_json(o)["status"] == "STARTED"
o, _e, s, = run_cli(launch_args(extra: ["--base-oid", BASE, "--head-oid", HEAD]))
check "the OIDs without a base ref pass", s == 0 && !File.read(File.join(one_json(o)["run_dir"], "brief.md")).include?("- base ref:")
check "target blocks leave no run dir", (run_dirs - before).size == 2
o, _e, s, = run_cli(launch_args(extra: target.call(base_ref: "base")), env: { "GIT_DIR" => File.join(tmp, "elsewhere") })
check "an inherited GIT_DIR does not redirect the checks", s == 0

# ---- launch: 指示の file を変える PR (#1096)。固定した commit どうしで比べ、変えるなら、対象の repository の指示を読み込ませない。
IR = File.join(TMP, "instruction repo")
FileUtils.mkdir_p(IR)
ig = lambda do |*args, stdin: "", env: {}|
  out, err, st = Open3.capture3(env, "git", "-C", IR, *args, stdin_data: stdin)
  raise "git #{args.first}: #{err}" unless st.success?

  out.strip
end
ig.call("init", "-q")
# 作業ツリーに置けない名前 (大文字小文字だけの違いなど) も比べるので、tree を直接作る。entries は 場所 => 中身 か [mode, 中身]。
serial = 0
tree_commit = lambda do |entries, parents = []|
  index = File.join(TMP, "instruction-index")
  FileUtils.rm_f(index)
  info = entries.map do |name, value|
    mode, text = value.is_a?(Array) ? value : ["100644", value]
    oid = mode == "160000" ? "1" * 40 : ig.call("hash-object", "-w", "--stdin", stdin: text)
    "#{mode} #{oid}\t#{name}\0".b
  end.join
  ig.call("update-index", "-z", "--index-info", stdin: info, env: { "GIT_INDEX_FILE" => index }) unless info.empty?
  tree = ig.call("write-tree", env: { "GIT_INDEX_FILE" => index })
  # message を毎回変える。同じ秒に作った同じ中身の commit が、同じ OID にならないようにする。
  ig.call("commit-tree", tree, *parents.flat_map { |oid| ["-p", oid] }, stdin: "commit #{serial += 1}")
end
compare = lambda do |base, head|
  given = { base: base, head: head }
  CL.compare_instructions(IR, given, ->(reason) { raise CL::Blocked.new("target-identity", reason) })
  given.values_at(:repo_instructions, :instruction_docs)
end
rules = { "AGENTS.md" => "rules\n", "a.txt" => "one\n" }
{
  "another file changes" => [rules, rules.merge("a.txt" => "two\n"), "loaded"],
  "no instruction file on either side" => [{ "a.txt" => "one\n" }, { "a.txt" => "two\n" }, "loaded", []],
  "AGENTS.md changes" => [rules, rules.merge("AGENTS.md" => "other\n"), "off"],
  "AGENTS.md is added" => [{ "a.txt" => "one\n" }, rules, "off", []],
  "AGENTS.md is deleted" => [rules, { "a.txt" => "one\n" }, "off"],
  "AGENTS.md changes its mode" => [rules, rules.merge("AGENTS.md" => ["100755", "rules\n"]), "off"],
  "AGENTS.md moves with the same content" => [rules, { "sub/AGENTS.md" => "rules\n", "a.txt" => "one\n" }, "off"],
  "AGENTS.override.md is added" => [rules, rules.merge("AGENTS.override.md" => "x\n"), "off"],
  "a nested AGENTS.md changes" => [rules.merge("s/t/AGENTS.md" => "x\n"), rules.merge("s/t/AGENTS.md" => "y\n"), "off"],
  "a nested AGENTS.md under a name with a tab and a newline" => [rules, rules.merge("s\tt\nu/AGENTS.md" => "y\n"), "off"],
  "a skill is added" => [rules, rules.merge(".agents/skills/x/SKILL.md" => "x\n"), "off"],
  "a Codex setting is added" => [rules, rules.merge(".codex/config.toml" => "x\n"), "off"],
  "another case of the name" => [{ "a.txt" => "one\n" }, { "Agents.MD" => "x\n" }, "off", []],
  "another case of the directory" => [rules, rules.merge(".Agents/x" => "x\n"), "off"],
  "a compatible character in the name" => [{ "a.txt" => "one\n" }, { "AGENT\u017F.md" => "x\n" }, "off", []],
  "a full-width letter in the name" => [{ "a.txt" => "one\n" }, { "\uFF21GENTS.md" => "x\n" }, "off", []],
  "an invisible character in the directory" => [rules, rules.merge(".co\u200Ddex/x" => "x\n"), "off"],
  "a name that is not UTF-8" => [rules, rules.merge("\xFF.md".b => "x\n", "\xFF/AGENTS.md".b => "x\n"), "off"],
  "only a name that is not UTF-8" => [rules, rules.merge("\xFF.md".b => "x\n"), "loaded"],
  "both sides have instructions that do not change" => [rules.merge(".agents/skills/x/SKILL.md" => "x\n"), rules.merge(".agents/skills/x/SKILL.md" => "x\n", "b" => "b\n"), "loaded"],
  "an unchanged symbolic link" => [{ "AGENTS.md" => ["120000", "a.txt"], "a.txt" => "one\n" }, { "AGENTS.md" => ["120000", "a.txt"], "a.txt" => "two\n" }, "off", []],
  "an unchanged submodule" => [rules.merge(".agents" => ["160000", ""]), rules.merge(".agents" => ["160000", ""], "b" => "b\n"), "off"],
  "a nested .codex directory" => [rules, rules.merge("sub/.codex/x" => "x\n"), "loaded"],
  "a directory named AGENTS.md" => [rules, rules.merge("sub/AGENTS.md/x" => "x\n"), "loaded"],
  "names that only look alike" => [rules, rules.merge("AGENTS.md.txt" => "x\n", "MY-AGENTS.md" => "x\n", ".agents2/x" => "x\n", "CLAUDE.md" => "x\n"), "loaded"],
}.each do |label, (one, two, want, docs)|
  one_oid = tree_commit.call(one)
  got = compare.call(one_oid, tree_commit.call(two, [one_oid]))
  check "instructions (#{label}): #{want}", got == [want, docs || ["AGENTS.md"]]
end
fork_oid = tree_commit.call(rules)
tip = tree_commit.call(rules.merge("AGENTS.md" => "newer\n", "AGENTS.override.md" => "x\n"), [fork_oid])
check "a change of the instructions on the base branch alone is not the PR's", compare.call(tip, tree_commit.call(rules.merge("b" => "b\n"), [fork_oid])) == ["loaded", %w[AGENTS.override.md AGENTS.md]]
check "the documents come from the base commit", compare.call(tip, tree_commit.call({ "a.txt" => "one\n" }, [fork_oid])) == ["off", %w[AGENTS.override.md AGENTS.md]]
check "histories without a common ancestor count as a change", compare.call(fork_oid, tree_commit.call(rules)) == ["off", ["AGENTS.md"]]
left, right_side = %w[l r].map { |name| tree_commit.call(rules.merge(name => "x\n"), [fork_oid]) }
crossed = [[left, right_side], [right_side, left]].map { |parents| tree_commit.call(rules.merge("l" => "x\n", "r" => "x\n"), parents) }
check "two merge bases count as a change", ig.call("merge-base", "--all", *crossed).lines.size == 2 && compare.call(*crossed) == ["off", ["AGENTS.md"]]

# base の版の規則の file を、brief に command で示せるものと、示せないものに分ける。
{
  "the override comes first" => [rules.merge("AGENTS.override.md" => "x\n"), %w[AGENTS.override.md AGENTS.md], 0],
  "another case of the name" => [{ "Agents.MD" => "x\n", "agents.md" => "y\n" }, %w[Agents.MD agents.md], 0],
  "a nested document" => [{ "sub/AGENTS.md" => "x\n", ".agents/AGENTS.md" => "x\n" }, [], 0],
  "a special spelling" => [rules.merge("AGENT\u017F.md" => "x\n"), ["AGENTS.md"], 1],
  "a symbolic link" => [{ "AGENTS.md" => ["120000", "a.txt"], "a.txt" => "one\n" }, [], 1],
}.each do |label, (entries, shown, unread)|
  given = { base: tree_commit.call(entries), head: fork_oid }
  CL.compare_instructions(IR, given, ->(reason) { raise reason })
  check "the documents of the base commit (#{label})", given.values_at(:instruction_docs, :unread_docs) == [shown, unread]
end

# 作業ツリーのある repository で、launch の全体を通す。
IB = tree_commit.call(rules)
IH = tree_commit.call(rules.merge("AGENTS.md" => "CHANGED-RULES\n"), [IB])
IP = tree_commit.call(rules.merge("a.txt" => "two\n"), [IB])
ig.call("reset", "-q", "--hard", IH)
instr_args = ->(head, **opts) { launch_args(repo: IR, extra: ["--base-oid", IB, "--head-oid", head], **opts) }
off_flags = %w[-c project_doc_max_bytes=0 -c skills.include_instructions=false]
before = run_dirs
o, e, s, _herdr, codex, = run_cli(instr_args.call(IH), env: { "CODEX_HOME" => "/nonexistent-user-home" })
j = one_json(o)
check "a PR that changes the instructions starts with them off", s == 0 && e.empty? && j["status"] == "STARTED" && j["repo_instructions"] == "off"
check "the reason is one line in the notes", j["notes"].size == 1 && j["notes"][0].include?("対象の repository の指示を読み込ませない")
check "the check leaves nothing next to the run dir", (run_dirs - before) == [File.basename(j["run_dir"])]
probes = codex.select { |c| c["argv"].include?("prompt-input") }
inside = File.realpath(RUN_ROOT) + "/codex-probe-"
checked = codex.select { |c| c["home"].to_s.start_with?(inside) }
check "the effect is checked with a control and with the setting", probes.size == 2 &&
  probes[0]["argv"].each_cons(2).include?(%w[-c project_doc_max_bytes=32768]) && (off_flags - probes[1]["argv"]).empty?
check "the check never runs in the target repository or the user's Codex home",
      (probes - checked).empty? && probes.all? { |c| c["argv"][0] == "-C" && c["argv"][1] == c["cwd"] } &&
      checked.size == 3 && checked.all? { |c| c["cwd"].start_with?(inside) && c["HOME"] == ENV["HOME"] }
# run.zsh を走らせる shell の PATH では、別の codex が先に見つかる。
other_bin = File.join(TMP, "other-bin")
FileUtils.mkdir_p(other_bin)
File.write(File.join(other_bin, "codex"), "#!/bin/sh\necho called >> #{CL.shell_literal(File.join(TMP, 'other-codex-called'))}\necho codex-cli 0.0.0-fake\n")
File.chmod(0o755, File.join(other_bin, "codex"))
other_env = exec_env.merge("PATH" => "#{other_bin}:#{exec_env.fetch('PATH')}")
o2, _e2, s2 = Open3.capture3(other_env, "zsh", "-f", File.join(j["run_dir"], "run.zsh"), chdir: tmp)
check "the checked codex runs, whatever the PATH of the pane is", !File.exist?(File.join(TMP, "other-codex-called"))
call = JSON.parse(File.readlines(File.join(state, "exec.log")).last)
check "codex exec gets the setting next to the fixed flags", s2.success? && o2.include?("exit=0") &&
  call["argv"][0, 16] == ["exec", "--ignore-user-config", "--ignore-rules", "-s", "read-only", "-c", "approval_policy=never",
                          "--disable", "apps", "--disable", "computer_use", "--disable", "browser_use"] + off_flags[0, 3] &&
  call["argv"][16] == off_flags[3] && call["cwd"] == File.realpath(IR)
brief = File.read(File.join(j["run_dir"], "brief.md"))
check "the brief points at the rules of the base commit", brief.include?("git show #{IB}:AGENTS.md\n") && !brief.include?("#{IH}:AGENTS.md") && brief.include?("review の対象の data です")
# codex の場所は、PATH の絶対 path の directory から、実行できる file を探す。symlink の先にしない (shim は呼ばれた名前で分ける)。
places = File.join(TMP, "places")
%w[relative closed directory/codex shim].each { |dir| FileUtils.mkdir_p(File.join(places, dir)) }
%w[relative/codex closed/codex shim/manager].each { |file| File.write(File.join(places, file), "#!/bin/sh\n") }
File.chmod(0o755, File.join(places, "relative/codex"), File.join(places, "shim/manager"))
File.symlink("manager", File.join(places, "shim/codex"))
path = ENV.fetch("PATH")
begin
  ENV["PATH"] = ["relative", *%w[closed directory shim].map { |dir| File.join(places, dir) }, fakebin].join(":")
  found = Dir.chdir(places) { [CL.executable("codex"), CL.executable("no-such-command")] }
ensure
  ENV["PATH"] = path
end
check "the codex is the first executable file in an absolute directory of the PATH", found == [File.join(places, "shim/codex"), nil]
# 起動の前に版が変わっているか、版を読めなければ、codex exec を起動しない。回収では、起動していないことが分かる。
{ "another version" => { "FAKE_CODEX_VERSION" => "codex-cli 0.0.1-fake" }, "a version that fails" => { "FAKE_CODEX_FAIL" => "version after the output" } }.each do |label, env|
  calls = File.readlines(File.join(state, "exec.log")).size
  o3, _e3, s3 = Open3.capture3(other_env.merge(env), "zsh", "-f", File.join(j["run_dir"], "run.zsh"), chdir: tmp)
  later = File.readlines(File.join(state, "exec.log")).drop(calls).map { |line| JSON.parse(line)["argv"] }
  line = "#{j['sentinel']} exit=91 not-started\n"
  check "the codex never starts (#{label})", s3.exitstatus == 91 && later == [["--version"]] && o3.include?("同じ版だと確かめられない") && o3.end_with?(line) &&
    File.read(File.join(j["run_dir"], "done.txt")) == line
  o4, _e4, s4, = run_cli(["collect", "--run-dir", j["run_dir"]])
  check "the collection says that the codex never started (#{label})",
        s4 == 1 && one_json(o4).values_at("blocked_at", "exit_code", "codex_started") == ["executor-exit", 91, false]
end
check "the brief and the output do not carry the changed rules", !brief.include?("CHANGED-RULES") && !o.include?("CHANGED-RULES")
o, _e, s, = run_cli(instr_args.call(IH), map: {})
check "a launch-path block also says that the instructions are off", s == 1 && one_json(o)["blocked_at"] == "launch-path" && one_json(o)["repo_instructions"] == "off" &&
  File.read(one_json(o)["script"]).include?("-c project_doc_max_bytes=0 -c skills.include_instructions=false \\\n")
ND = tree_commit.call({ "a.txt" => "one\n" })
NH = tree_commit.call(rules, [ND])
ig.call("reset", "-q", "--hard", NH)
o, _e, s, = run_cli(launch_args(repo: IR, extra: ["--base-oid", ND, "--head-oid", NH]))
brief = File.read(File.join(one_json(o)["run_dir"], "brief.md"))
check "the brief says when the base commit has no rules", s == 0 && brief.include?("base の版の root に、`AGENTS.md` はありません") && !brief.include?(":AGENTS.md")
# command で示せない規則の file が base の版にあれば、そのことを書く。
LB = tree_commit.call({ "AGENTS.md" => ["120000", "a.txt"], "a.txt" => "one\n" })
LH = tree_commit.call(rules, [LB])
ig.call("reset", "-q", "--hard", LH)
o, _e, s, = run_cli(launch_args(repo: IR, extra: ["--base-oid", LB, "--head-oid", LH]))
brief = File.read(File.join(one_json(o)["run_dir"], "brief.md"))
check "the brief says when a rule of the base commit cannot be shown", s == 0 && brief.include?("規則の file が 1 個あり") &&
  brief.include?("`git ls-tree #{LB}`") && !brief.include?("`AGENTS.md` はありません") && !brief.include?(":AGENTS.md")
# 前の round から指示の file が変わっていなくても、PR 全体で変えていれば読み込ませない。
ig.call("reset", "-q", "--hard", IH)
again = tree_commit.call(rules.merge("AGENTS.md" => "CHANGED-RULES\n", "a.txt" => (1..9).map { |i| "#{i}\n" }.join), [IH])
ig.call("reset", "-q", "--hard", again)
o, _e, s, = run_cli(launch_args(repo: IR, extra: ["--base-oid", IB, "--head-oid", again, "--prev-base-oid", IB, "--prev-head-oid", IH]))
check "a later round looks at the whole PR", s == 0 && one_json(o)["repo_instructions"] == "off" && one_json(o).key?("review_scope")

# 変えない PR では、指定も文も足さず、確認もしない。
ig.call("reset", "-q", "--hard", IP)
o, _e, s, _herdr, codex, = run_cli(instr_args.call(IP), env: { "FAKE_CODEX_PROBE" => "fails" })
j = one_json(o)
check "a PR that keeps the instructions loads them as before", s == 0 && j["repo_instructions"] == "loaded" && j["notes"].empty? && codex.none? { |c| c["argv"].include?("prompt-input") }
check "nothing about the instructions is added to run.zsh and the brief",
      !File.read(File.join(j["run_dir"], "run.zsh")).match?(/project_doc|skills\.include/) && !File.read(File.join(j["run_dir"], "brief.md")).match?(/AGENTS\.md|指示の file/)
{ "review without the OIDs" => launch_args(repo: IR), "text" => launch_args(kind: "text", repo: IR) }.each do |label, args|
  o, _e, s, = run_cli(args)
  check "no comparison for a launch without a fixed target (#{label})", s == 0 && !one_json(o).key?("repo_instructions")
end

# 指定が効くと確かめられなければ起動しない。
ig.call("reset", "-q", "--hard", IH)
before = run_dirs
["fails", "prints and fails", "off fails", "keeps the document", "keeps the override", "keeps the .agents skills", "keeps the .codex skills",
 "never the document", "never the override", "never the .agents skills", "never the .codex skills", "no version", "a version of two lines", "a version that fails", "no home", "no text", "not JSON", "an object"].each do |mode|
  o, e, s, herdr, = run_cli(instr_args.call(IH), env: { "FAKE_CODEX_PROBE" => mode })
  j = one_json(o)
  check "an unconfirmed setting (#{mode}) is a capability block without a pane",
        s == 1 && e.empty? && j["blocked_at"] == "capability-preflight" && j["reason"].include?(mode.include?("version") ? "codex --version" : "prompt-input") && herdr.empty?
end
check "an unconfirmed setting leaves nothing in the run root", run_dirs == before

# 指示の file を比べる git が失敗したら、対象の確認として止める。
failgit = File.join(TMP, "failgit")
FileUtils.mkdir_p(failgit)
File.write(File.join(failgit, "git"), <<~SH)
  #!/bin/sh
  case "$3 $FAIL_GIT" in
    "merge-base merge-base") exit 128 ;;
    "merge-base partial") echo #{IB}; exit 1 ;;
    "ls-tree ls-tree") #{CL.shell_literal(real_git.strip)} "$@"; exit 128 ;;
  esac
  exec #{CL.shell_literal(real_git.strip)} "$@"
SH
File.chmod(0o755, File.join(failgit, "git"))
%w[merge-base partial ls-tree].each do |mode|
  o, e, s, herdr, codex, = run_cli(instr_args.call(IH), env: { "PATH" => "#{failgit}:#{FAKEBIN}:#{ENV.fetch('PATH')}", "FAIL_GIT" => mode })
  check "a failing git (#{mode}) is a target block", s == 1 && e.empty? && one_json(o)["blocked_at"] == "target-identity" && herdr.empty? && codex.none? { |c| c["argv"].include?("prompt-input") }
end

# ---- launch: 2 回目以降の review の範囲 (#673)。前の round の head を渡すと、前の round からの差分を中心に読んでよいかを
# git で決める。満たさないときも止めず、PR 全体を読む対象の節にする。
SR = File.join(TMP, "scope repo")
FileUtils.mkdir_p(SR)
sg = lambda do |*args|
  out, err, st = Open3.capture3("git", "-C", SR, *args)
  raise "git #{args.first}: #{err}" unless st.success?

  out.strip
end
commit = lambda do |files, msg|
  files.each { |name, text| File.binwrite(File.join(SR, name), text) }
  sg.call("add", "-A")
  sg.call("commit", "-q", "-m", msg)
  sg.call("rev-parse", "HEAD")
end
sg.call("init", "-q")
lines20 = (1..20).map { |i| "line #{i}\n" }.join
M0 = commit.call({ "x.txt" => "base\n" }, "m0")
F1 = commit.call({ "big.txt" => lines20 }, "f1: the PR adds 20 lines")
F2 = commit.call({ "big.txt" => lines20.sub("line 3\n", "line three\n") }, "f2: a 1-line fix")
F3 = commit.call({ "big.txt" => (1..20).map { |i| i <= 15 ? "new #{i}\n" : "line #{i}\n" }.join }, "f3: rewrite 15 lines")
sg.call("checkout", "-q", "--detach", F2)
F5 = commit.call({ "bin.dat" => "\x00\x01\x02" }, "f5: a binary file")
sg.call("checkout", "-q", "--detach", M0)
M1 = commit.call({ "y.txt" => "main moves on\n" }, "m1")
sg.call("checkout", "-q", "--detach", F2)
sg.call("merge", "-q", "--no-ff", "-m", "merge main", M1)
F4 = sg.call("rev-parse", "HEAD")
sg.call("checkout", "-q", "--detach", M0)
G1 = commit.call({ "big.txt" => lines20 + "rebased\n" }, "g1: f1 rewritten on the base")
# 前の round からの差分がちょうど半分 (10 行 / 20 行) と、半分を少し超える (12 行 / 20 行)。
f2_text = lines20.sub("line 3\n", "line three\n")
rewrite = ->(range) { f2_text.lines.each_with_index.map { |l, i| range.cover?(i + 1) ? "changed #{i + 1}\n" : l }.join }
sg.call("checkout", "-q", "--detach", F2)
F6 = commit.call({ "big.txt" => rewrite.call(10..15) }, "f6: 6 lines")
sg.call("checkout", "-q", "--detach", F2)
F7 = commit.call({ "big.txt" => rewrite.call(10..14) }, "f7: 5 lines")
# 差分の無い commit だけの PR と、base と共通の祖先が無い commit。
sg.call("checkout", "-q", "--detach", M0)
sg.call("commit", "-q", "--allow-empty", "-m", "e1")
E1 = sg.call("rev-parse", "HEAD")
sg.call("commit", "-q", "--allow-empty", "-m", "e2")
E2 = sg.call("rev-parse", "HEAD")
sg.call("checkout", "-q", "--orphan", "unrelated")
O1 = commit.call({ "x.txt" => "unrelated\n" }, "o1")
# merge-base が 1 つに決まらない (criss-cross) 履歴。X2 と Y2 は、互いの親を merge している。
sg.call("checkout", "-q", "--detach", M0)
X1 = commit.call({ "xa.txt" => "x\n" }, "x1")
sg.call("checkout", "-q", "--detach", M0)
Y1 = commit.call({ "ya.txt" => "y\n" }, "y1")
sg.call("checkout", "-q", "--detach", X1)
sg.call("merge", "-q", "--no-ff", "-m", "x2", Y1)
X2 = sg.call("rev-parse", "HEAD")
sg.call("checkout", "-q", "--detach", Y1)
sg.call("merge", "-q", "--no-ff", "-m", "y2", X1)
Y2 = sg.call("rev-parse", "HEAD")
sg.call("checkout", "-q", "--detach", X2)
X3 = commit.call({ "xa.txt" => "x\nmore\n" }, "x3")

before = run_dirs
# 前の round の base (prev_base) は、省くと M0 (前の round も M0 を base に見た)。
scope_run = lambda do |head, prev, base: M0, prev_base: M0|
  sg.call("checkout", "-q", "--detach", head)
  out, err, st, = run_cli(launch_args(repo: SR, label: "673-r2",
                                      extra: ["--base-oid", base, "--head-oid", head, "--prev-base-oid", prev_base, "--prev-head-oid", prev]))
  j = one_json(out)
  [j, st, err, j && j["run_dir"] ? File.read(File.join(j["run_dir"], "brief.md")) : ""]
end

j, s, e, b = scope_run.call(F2, F1)
check "incremental: launch starts and says so", s == 0 && e.empty? && j["status"] == "STARTED" && j["review_scope"] == "incremental" && !j.key?("scope_reason")
check "incremental: commands read the change since the previous head and the PR stat",
      b.include?("```sh\ngit diff #{F1}..#{F2}\ngit log --oneline #{F1}..#{F2}\ngit diff --stat #{M0}...#{F2}\n```\n")
check "incremental: the whole-PR diff is not a command of its own", !b.include?("\ngit diff #{M0}...#{F2}\n") && !b.include?("git log --oneline #{M0}..#{F2}")
check "incremental: the target keeps the current base and head", b.include?("- base OID: #{M0}\n- head OID: #{F2}\n- 前の round の base OID: #{M0}\n- 前の round の head OID: #{F1}\n")
{ "reads the whole change first" => "まず前の round からの差分を全部読みます", "looks for the same kind of gap" => "同じ型の",
  "reads the PR diff by file" => "`git diff #{M0}...#{F2} -- <file>`", "keeps earlier conclusions" => "前の round の結論を引き継ぎ",
  "re-reads two policy sections" => "「指摘の再評価と追跡」と「堂々巡りの検出」", "no other policy" => "ほかの policy の file は読み直しません",
  "verdict covers the PR" => "verdict は PR 全体 (base から head) について出します",
  "surrounding code from head" => "`git show #{F2}:<file>`" }.each { |label, text| check "incremental brief: #{label}", b.include?(text) }

j, s, = scope_run.call(F2, F1, base: M1)
check "a base that moved on without the branch stays incremental", s == 0 && j["review_scope"] == "incremental"
j, s, = scope_run.call(F7, F2)
check "a change of exactly half the PR stays incremental", s == 0 && j["review_scope"] == "incremental"

{
  "the same head" => [F2, F2, M0, "前の round の head が今の head と同じ"],
  "an unknown previous head" => [F2, "e" * 40, M0, "前の round の head の commit が local に無い"],
  "a rewritten branch" => [G1, F1, M0, "前の round の head が今の head の祖先でない (rebase か force push)"],
  "a merge commit since the previous head" => [F4, F2, M0, "前の round からの commit に merge commit がある"],
  "a moved merge base" => [F3, F1, F2, "差分の基点 (base との merge-base) が前の round と違う"],
  # 前の round は F1...F2 を見た。base を M0 に付け替えると、F1 の変更が前の round の見ていない範囲になる (#686 の F1)。
  "a retargeted base" => [F7, F2, M0, "差分の基点 (base との merge-base) が前の round と違う", F1],
  "an unknown previous base" => [F2, F1, M0, "前の round の base の commit が local に無い", "d" * 40],
  "merge bases that are not unique" => [X3, X2, Y2, "差分の基点 (base との merge-base) が 1 つに決まらない", Y2],
  "a binary file" => [F5, F2, M0, "差分の行数を数えられない (binary の file か、git の失敗)"],
  "a change larger than half the PR" => [F6, F2, M0, "前の round からの差分 (12 行) が PR の差分 (20 行) の半分を超える"],
  "an empty PR diff" => [E2, E1, M0, "PR の差分が空"],
  "a base with no common ancestor" => [F2, F1, O1, "差分の基点 (base との merge-base) が 1 つに決まらない"],
}.each do |label, (head, prev, base, reason, prev_base)|
  prev_base ||= M0
  j, s, e, b = scope_run.call(head, prev, base: base, prev_base: prev_base)
  check "full (#{label}): still starts, with the reason", s == 0 && e.empty? && j["status"] == "STARTED" && j["review_scope"] == "full" && j["scope_reason"] == reason
  check "full (#{label}): the brief reads the whole PR", b.include?("```sh\ngit diff #{base}...#{head}\ngit log --oneline #{base}..#{head}\n```\n") &&
                                                        !b.include?("前の round からの差分を\n中心に読みます") && !b.include?("git diff --stat")
  check "full (#{label}): the brief names the previous head and why", b.include?("- 前の round の base OID と head OID: #{prev_base} / #{prev} (#{reason}。PR 全体を読み直します)\n")
end
check "scope runs each make one run dir", (run_dirs - before).size == 15
# herdr が使えずに launch-path で止まったときも、範囲の値を返す (直接起動で続ける caller が、結果に範囲を書けるように。#687 の F1)。
{ "incremental" => [F2, F1, "incremental", nil], "full" => [F6, F2, "full", "前の round からの差分 (12 行) が PR の差分 (20 行) の半分を超える"] }.each do |label, (head, prev, scope, reason)|
  sg.call("checkout", "-q", "--detach", head)
  o, e, s, = run_cli(launch_args(repo: SR, label: "673-lp", extra: ["--base-oid", M0, "--head-oid", head, "--prev-base-oid", M0, "--prev-head-oid", prev]), map: {})
  j = one_json(o)
  check "a launch-path block carries the review scope (#{label})", s == 1 && e.empty? && j["blocked_at"] == "launch-path" && j["review_scope"] == scope &&
                                                                  j["scope_reason"] == reason && File.file?(j["script"].to_s)
end

# 前の round の head は、OID の組と一緒に、review のときだけ、40 桁の hex で渡す。
before = run_dirs
pair = ["--base-oid", M0, "--head-oid", F2]
[["--prev-base-oid", M0, "--prev-head-oid", F1], pair + ["--prev-head-oid", F1], pair + ["--prev-base-oid", M0],
 pair + ["--prev-base-oid", M0, "--prev-head-oid", F1[0, 12]], pair + ["--prev-base-oid", M0.upcase, "--prev-head-oid", F1]].each do |extra|
  sg.call("checkout", "-q", "--detach", F2)
  o, e, s, herdr, = run_cli(launch_args(repo: SR, extra: extra))
  check "bad previous OIDs (#{extra.join(' ')[0, 60]}) are a usage error", s == 2 && o.empty? && e.lines.size == 1 && herdr.empty?
end
o, e, s, = run_cli(launch_args(kind: "text", repo: SR, extra: ["--prev-head-oid", F1]))
check "--prev-head-oid is for review only", s == 2 && e.include?("--prev-head-oid は --kind review のときだけ")
check "usage errors leave no run dir", run_dirs == before

# ---- launch: 入力の誤り (exit 2)。何も起動せず、run dir も作らない。
before = run_dirs
other = File.join(tmp, "plain")
FileUtils.mkdir_p(File.join(REPO, "sub"))
FileUtils.mkdir_p(other)
empty = File.join(tmp, "empty.md")
File.write(empty, " \n")
big = File.join(tmp, "big.md")
File.write(big, "a" * (256 * 1024 + 1))
bad_utf8 = File.join(tmp, "bad.md")
File.binwrite(bad_utf8, "x\xff\n")
not_object = File.join(tmp, "arr.json")
File.write(not_object, "[]")
{
  "no subcommand" => [],
  "unknown subcommand" => ["run"],
  "unknown kind" => launch_args(kind: "audit"),
  "missing --label" => ["launch", "--kind", "review", "--repo", REPO, "--brief", BRIEF],
  "unknown option" => launch_args(extra: ["--model", "x"]),
  "duplicate option" => launch_args(extra: ["--label", "again"]),
  "option without a value" => launch_args(extra: ["--effort"]),
  "relative repo" => launch_args(repo: "."),
  "repo that is not a work tree" => launch_args(repo: other),
  "repo that is a subdirectory" => launch_args(repo: File.join(REPO, "sub")),
  "brief is a directory" => launch_args(brief: tmp),
  "brief is missing" => launch_args(brief: File.join(tmp, "nope.md")),
  "brief is blank" => launch_args(brief: empty),
  "brief is too large" => launch_args(brief: big),
  "brief is not UTF-8" => launch_args(brief: bad_utf8),
  "label with a slash" => launch_args(label: "a/b"),
  "label with a space" => launch_args(label: "a b"),
  "label too long" => launch_args(label: "a" * 41),
  "empty label" => launch_args(label: ""),
  "json without a schema" => launch_args(kind: "json"),
  "schema on a review" => launch_args(extra: ["--schema", SCHEMA]),
  "schema that is not an object" => launch_args(kind: "json", extra: ["--schema", not_object]),
  "schema that is missing" => launch_args(kind: "json", extra: ["--schema", File.join(tmp, "nope.json")]),
  "unknown effort" => launch_args(extra: ["--effort", "max"]),
  "relative run root" => ["launch", "--kind", "review", "--repo", REPO, "--brief", BRIEF, "--label", "x", "--run-root", "runs"],
  "run root inside the repo" => ["launch", "--kind", "review", "--repo", REPO, "--brief", BRIEF, "--label", "x", "--run-root", File.join(REPO, "sub")],
  "run root is the repo" => ["launch", "--kind", "review", "--repo", REPO, "--brief", BRIEF, "--label", "x", "--run-root", REPO],
  "run root that is missing" => ["launch", "--kind", "review", "--repo", REPO, "--brief", BRIEF, "--label", "x", "--run-root", File.join(tmp, "nope")],
  "target on a text kind" => launch_args(kind: "text", extra: ["--base-oid", BASE, "--head-oid", HEAD]),
  "head OID without a base OID" => launch_args(extra: ["--head-oid", HEAD]),
  "base ref without OIDs" => launch_args(extra: ["--base-ref", "main"]),
  "short OID" => launch_args(extra: ["--base-oid", BASE[0, 12], "--head-oid", HEAD]),
  "uppercase OID" => launch_args(extra: ["--base-oid", BASE.upcase, "--head-oid", HEAD]),
}.each do |label, args|
  o, e, s, herdr, codex, = run_cli(args)
  check "usage error (#{label}) exits 2 with one stderr line and no stdout", s == 2 && o.empty? && e.lines.size == 1 && e.start_with?("personal-codex-launch: ")
  check "usage error (#{label}) starts nothing", herdr.empty? && codex.empty?
end
check "usage errors leave no run dir", run_dirs == before
FileUtils.rm_rf(File.join(REPO, "sub"))

# ---- collect
# launch してから、done.txt と結果の file を置いて collect する。本物の launch は [kind, extra] ごとに 1 回だけ走らせ、その
# run dir を手を付けない雛形として残す (#910。launch の振る舞いは前の節が確かめている)。呼ぶたびに、雛形の中身を RUN_ROOT の
# 下の新しい dir (mode 700) へ丸ごと写し (json の collect は schema.json も読む)、run_dir と result を写しの側に差し替えて返す。
# 雛形を作るときに、launch が返す result が run dir の中にあることを確かめる (result を写しの dir で組み直すと、run dir の外を
# 指す取り違えを collect の DONE で見逃すため)。
require "tmpdir"
STARTED_TEMPLATES = {}
def started(kind: "review", extra: [])
  tpl = (STARTED_TEMPLATES[[kind, extra]] ||= begin
    o, = run_cli(launch_args(kind: kind, label: "c", extra: extra))
    t = one_json(o)
    check "started (#{kind}): launch reports the result inside its run dir", t && File.dirname(t["result"]) == t["run_dir"]
    t
  end)
  dir = Dir.mktmpdir("copy-", RUN_ROOT)
  FileUtils.cp_r(File.join(tpl["run_dir"], "."), dir)
  tpl.merge("run_dir" => dir, "result" => File.join(dir, File.basename(tpl["result"])))
end
# pane の生の出力 (制御文字を含む。JSON として読み直さずに保存されることを見る)。
RAW_PANE = "{\"result\":{\"text\":\"raw\u0001log \xE3\x81\x82\"}}\n"
collect_map = lambda do |fg: ["zsh", "codex"], read: RAW_PANE, extra: {}|
  { "pane wait-output" => { "status" => 0, "out" => JSON.generate("error" => { "code" => "timeout" }) },
    "pane process-info" => ok_out("result" => { "process_info" => { "foreground_processes" => fg.map { |n| { "name" => n } } } }),
    "pane read" => { "status" => 0, "out" => read }, "pane close" => { "status" => 0, "out" => "" } }.merge(extra)
end
finish = lambda do |j, exit_code: 0, result: "**Review process verdict: APPROVE**\n#{RESULT_CANARY}\n", nonce: nil|
  File.write(File.join(j["run_dir"], "done.txt"), "#{j['sentinel'].sub(/-[0-9a-f]{16}\z/, '')}-#{nonce || j['nonce']} exit=#{exit_code}\n")
  File.write(j["result"], result) unless result.nil?
end

j = started
finish.call(j)
o, e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
c = one_json(o)
check "collect DONE", s == 0 && c == { "status" => "DONE", "kind" => "review", "run_dir" => j["run_dir"], "result" => j["result"], "pane_closed" => true } && e.empty?
check "collect DONE saves the raw pane output before closing",
      File.binread(File.join(j["run_dir"], "pane.log")) == RAW_PANE.b &&
      herdr == [["pane", "read", "w1:pNEW", "--source", "recent-unwrapped", "--lines", "200"], ["pane", "close", "w1:pNEW"]]
check "collect does not echo the result", !o.include?(RESULT_CANARY)

j = started
finish.call(j)
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call(read: ""))
check "an empty pane read keeps the pane open but is still DONE", s == 0 && one_json(o)["pane_closed"] == false && herdr.none? { |a| a[0, 2] == %w[pane close] } && File.read(File.join(j["run_dir"], "pane.log")) == ""

# 待っている間に終わる (wait-output の後に done.txt が在る)。
j = started
done_line = "#{j['sentinel']} exit=0\n"
waiting = collect_map.call(extra: { "pane wait-output" => { "status" => 0, "out" => "matched", "write" => { File.join(j["run_dir"], "done.txt") => done_line, j["result"] => "Review process verdict: APPROVE\n" } } })
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--timeout-ms", "1000"], map: waiting)
check "collect waits for the sentinel on the pane", s == 0 && one_json(o)["status"] == "DONE" &&
                                                    herdr.first == ["pane", "wait-output", "w1:pNEW", "--match", j["sentinel"], "--timeout", "1000"] &&
                                                    herdr.count { |a| a[0, 2] == %w[pane wait-output] } == 1 && herdr.none? { |a| a[0, 2] == %w[pane process-info] }

# RUNNING: 待ちが尽きても done.txt が無く、codex が居る (または確かめられない)。
j = started
o, e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--waits", "2", "--timeout-ms", "1000"], map: collect_map.call)
c = one_json(o)
check "collect RUNNING exits 3", s == 3 && c["status"] == "RUNNING" && c["run_dir"] == j["run_dir"] && c["pane_id"] == "w1:pNEW" && c["nonce"] == j["nonce"] && e.empty?
check "RUNNING waits the given number of times and keeps the pane", herdr.count { |a| a[0, 2] == %w[pane wait-output] } == 2 && herdr.none? { |a| %w[read close].include?(a[1]) }
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--timeout-ms", "1000"], map: collect_map.call(extra: { "pane process-info" => { "status" => 1, "out" => "" } }))
check "an unreadable process list is not treated as gone (default 3 waits)", s == 3 && herdr.count { |a| a[0, 2] == %w[pane wait-output] } == 3
o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"], "--waits", "1", "--timeout-ms", "1000"], map: collect_map.call(extra: { "pane process-info" => { "status" => 0, "out" => "{}" } }))
check "an unparsable process list is not treated as gone", s == 3

# BLOCKED (executor-exit)
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--timeout-ms", "1000"], map: collect_map.call(fg: ["zsh"]))
c = one_json(o)
check "codex gone without done.txt", s == 1 && c["status"] == "BLOCKED" && c["blocked_at"] == "executor-exit" && herdr.count { |a| a[0, 2] == %w[pane wait-output] } == 1
check "a blocked collect keeps the pane", herdr.none? { |a| %w[read close].include?(a[1]) }
finish.call(j, exit_code: 1)
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
check "a non-zero codex exit", s == 1 && one_json(o)["blocked_at"] == "executor-exit" && one_json(o)["exit_code"] == 1 && herdr.empty?
# codex 自身が 91 で終わった run は、起動していない run と区別する。
finish.call(j, exit_code: 91)
o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"]])
check "a codex that ends with 91 did start", s == 1 && one_json(o)["exit_code"] == 91 && !one_json(o).key?("codex_started")
finish.call(j, nonce: "0" * 16)
o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
check "done.txt from another nonce", s == 1 && one_json(o)["blocked_at"] == "executor-exit"
File.write(File.join(j["run_dir"], "done.txt"), "#{j['sentinel']} exit=0 extra\n")
o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
check "done.txt with trailing text", s == 1 && one_json(o)["blocked_at"] == "executor-exit"

# BLOCKED (executor-result)
{
  "missing result" => [nil, true], "empty result" => ["", true], "blank result" => [" \n", true],
  "review without the verdict line" => ["指摘はありません。\n", false],
}.each do |label, (text, retryable)|
  j = started
  finish.call(j, result: text)
  o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
  c = one_json(o)
  check "executor-result (#{label})", s == 1 && c["blocked_at"] == "executor-result" && c["retryable"] == retryable && herdr.none? { |a| %w[read close].include?(a[1]) }
end
j = started(kind: "text")
finish.call(j, result: "本文だけ (verdict の行は要らない)\n")
o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
check "text kind is DONE without a verdict line", s == 0 && one_json(o)["status"] == "DONE"
{
  "not JSON" => "oops", "a JSON array" => "[]", "a missing required key" => JSON.generate("verdicts" => []),
}.each do |label, text|
  j = started(kind: "json", extra: ["--schema", SCHEMA])
  finish.call(j, result: text)
  o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
  check "executor-result for json (#{label})", s == 1 && one_json(o)["blocked_at"] == "executor-result" && one_json(o)["retryable"] == true
end
j = started(kind: "json", extra: ["--schema", SCHEMA])
finish.call(j, result: JSON.generate("verdicts" => [], "notes" => RESULT_CANARY))
o, _e, s, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
check "json kind is DONE with the required keys", s == 0 && one_json(o)["status"] == "DONE" && one_json(o)["result"].end_with?("/result.json") && !o.include?(RESULT_CANARY)

# launch-path で止まった run (pane が無い) は、人が run script を走らせた後に同じ条件で判定できる。
o, = run_cli(launch_args(label: "handoff"), map: herdr_map.merge("status" => { "status" => 1, "out" => "" }))
j = one_json(o)
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--timeout-ms", "1000"], map: collect_map.call)
check "a handed-off run without done.txt is RUNNING and calls no pane command", s == 3 && herdr.empty? && one_json(o)["pane_id"].nil?
record = JSON.parse(File.read(File.join(j["run_dir"], "launch.json")))
File.write(File.join(j["run_dir"], "done.txt"), "CODEX-REVIEW-DONE-#{record['nonce']} exit=0\n")
File.write(File.join(j["run_dir"], "result.md"), "Review process verdict: Warning\n")
o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"]], map: collect_map.call)
check "a handed-off run is DONE once done.txt and the result are there", s == 0 && one_json(o)["status"] == "DONE" && one_json(o)["pane_closed"] == false && herdr.empty?

# collect: 入力の誤り
j = started
broken = File.join(tmp, "broken-run")
FileUtils.mkdir_p(broken)
File.write(File.join(broken, "launch.json"), JSON.generate("kind" => "review", "nonce" => "xyz", "pane_id" => "w1:p1"))
nokind = File.join(tmp, "nokind-run")
FileUtils.mkdir_p(nokind)
File.write(File.join(nokind, "launch.json"), JSON.generate("kind" => "worker", "nonce" => "0" * 16, "pane_id" => "w1:p1"))
{
  "missing --run-dir" => ["collect"],
  "relative run dir" => ["collect", "--run-dir", "runs"],
  "run dir without launch.json" => ["collect", "--run-dir", tmp],
  "launch.json with a bad nonce" => ["collect", "--run-dir", broken],
  "launch.json with an unknown kind" => ["collect", "--run-dir", nokind],
  "waits out of range" => ["collect", "--run-dir", j["run_dir"], "--waits", "4"],
  "waits not a number" => ["collect", "--run-dir", j["run_dir"], "--waits", "x"],
  "timeout too small" => ["collect", "--run-dir", j["run_dir"], "--timeout-ms", "999"],
  "timeout too large" => ["collect", "--run-dir", j["run_dir"], "--timeout-ms", "600001"],
  "unknown option" => ["collect", "--run-dir", j["run_dir"], "--kill"],
}.each do |label, args|
  o, e, s, herdr, = run_cli(args, map: collect_map.call)
  check "collect usage error (#{label})", s == 2 && o.empty? && e.lines.size == 1 && herdr.empty?
end

# ---- review の round 1 の指摘 (#679) の回帰
# F1: 監査・反証・相談 (json・text) は、codex の process が見えなくても止めない (done.txt の有無だけで判定する)。
[["json", ["--schema", SCHEMA]], ["text", []]].each do |kind, extra|
  j = started(kind: kind, extra: extra)
  o, _e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--waits", "2", "--timeout-ms", "1000"], map: collect_map.call(fg: ["zsh"]))
  check "#{kind}: a missing codex process is RUNNING, not a stop", s == 3 && one_json(o)["status"] == "RUNNING" && herdr.count { |a| a[0, 2] == %w[pane wait-output] } == 2
  check "#{kind}: the process list is not consulted", herdr.none? { |a| a[0, 2] == %w[pane process-info] }
  check "#{kind}: the pane is kept while RUNNING", herdr.none? { |a| %w[read close].include?(a[1]) }
end

# F2: herdr の応答の型が外れても (配列・文字列・null)、例外にせず、決まった fallback に進む。
{ "an array" => "[]", "result is an array" => JSON.generate("result" => []), "result is a string" => JSON.generate("result" => "x"),
  "null" => "null", "a number" => "7" }.each do |label, out|
  odd = { "status" => 0, "out" => out }
  o, e, s, herdr, = run_cli(launch_args, map: herdr_map(panes: column).merge("pane list" => odd))
  check "pane list of an odd type (#{label}) falls back to the right split",
        s == 0 && e.empty? && herdr.find { |a| a[0, 2] == %w[pane split] } == right && one_json(o)["notes"].any? { |n| n.include?("列を確認できなかった") }
  o, e, s, herdr, = run_cli(launch_args, map: herdr_map(panes: column).merge("pane layout" => odd))
  check "pane layout of an odd type (#{label}) falls back to the right split",
        s == 0 && e.empty? && herdr.find { |a| a[0, 2] == %w[pane split] } == right && one_json(o)["notes"].any? { |n| n.include?("列を確認できなかった") }
  o, e, s, herdr, = run_cli(launch_args, map: herdr_map.merge("pane current" => odd))
  check "pane current of an odd type (#{label}) is a launch-path block",
        s == 1 && e.empty? && one_json(o)["blocked_at"] == "launch-path" && File.file?(one_json(o)["script"].to_s) && herdr.none? { |a| a[0, 2] == %w[pane split] }
  o, e, s, herdr, = run_cli(launch_args, map: herdr_map.merge("pane split" => odd))
  check "pane split of an odd type (#{label}) is a launch-path block",
        s == 1 && e.empty? && one_json(o)["blocked_at"] == "launch-path" && File.file?(one_json(o)["script"].to_s) && herdr.none? { |a| a[0, 2] == %w[pane run] }
  j = started
  o, e, s, herdr, = run_cli(["collect", "--run-dir", j["run_dir"], "--waits", "2", "--timeout-ms", "1000"], map: collect_map.call(extra: { "pane process-info" => odd }))
  check "process-info of an odd type (#{label}) keeps waiting", s == 3 && e.empty? && herdr.count { |a| a[0, 2] == %w[pane wait-output] } == 2
end

# F3: selector が引き継がなかった認証の command は、名前だけを notes に返す (値は無い。run.zsh にも渡さない)。
ignoring = SELECTION_OK.merge("provider" => { "model_provider" => "amazon-bedrock" }, "provider_ignored" => %w[aws.credential_export aws.auth_refresh])
o, _e, s, = run_cli(launch_args, selection: ignoring)
check "ignored auth commands are reported by name in the notes",
      s == 0 && one_json(o)["notes"].any? { |n| n.include?("aws.credential_export") && n.include?("aws.auth_refresh") && n.include?("引き継がない") }
check "ignored auth commands are not passed to codex", !File.read(File.join(one_json(o)["run_dir"], "run.zsh")).match?(/credential_export|auth_refresh/)
o, _e, s, = run_cli(launch_args, selection: ignoring, map: herdr_map(panes: column).merge("pane list" => { "status" => 1, "out" => "" }))
check "the note is kept next to a fallback note", s == 0 && one_json(o)["notes"].size == 2
o, _e, s, = run_cli(launch_args, selection: ignoring, map: herdr_map.merge("status" => { "status" => 1, "out" => "" }))
check "a launch-path block also carries the note", s == 1 && one_json(o)["blocked_at"] == "launch-path" && one_json(o)["notes"].any? { |n| n.include?("aws.credential_export") }
[["x y"], [5], "aws.auth_refresh", [""]].each do |bad|
  o, _e, s, = run_cli(launch_args, selection: SELECTION_OK.merge("provider_ignored" => bad))
  check "an ignored list outside the allowed form (#{bad.inspect}) is a capability block", s == 1 && one_json(o)["blocked_at"] == "capability-preflight"
end
o, _e, s, = run_cli(launch_args)
check "no note without ignored commands", s == 0 && one_json(o)["notes"].empty?

exit(@failed.zero? ? 0 : 1)
RUBY

echo "ok: codex-launch-test"
