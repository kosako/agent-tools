# frozen_string_literal: true
require_relative "codex-worker-run-fixture"
require "time"

# Collection uses the real packet, snapshot verifier and public safety gate.
FileUtils.cp(File.join(SOURCE, "shared/scripts/personal-public-safety-gate.rb"), File.join(DEPLOY, "gate-real.rb"))
write_exec(File.join(DEPLOY, "personal-public-safety-gate"), <<~'GATE')
  #!/usr/bin/env ruby
  require_relative "gate-real"
  # Temporary homes do not have the production /Users or /home prefix.
  # Inject only the home needle; use the real scanner, findings and exit codes.
  if ENV["FAKE_GATE_HOME"]
    def PublicSafetyGate.home_needle
      ENV.fetch("HOME")
    end
  end
  if ENV["FAKE_GATE_ERROR"]
    warn "PRIVATE-GATE"
    exit 2
  end
  File.write(ENV.fetch("FAKE_GATE_TRACE"), "called") if ENV["FAKE_GATE_TRACE"]
  exit PublicSafetyGate.run(ARGV)
GATE
# env の真偽は Ruby の ENV["X"] と同じく、空の値も設定ありとみなす (${X+set})。
write_exec(File.join(BIN, "pgrep"), "#!#{FAKE_SHELL}\n" + <<~'FAKE')
  [ -n "${FAKE_PGREP_FAIL+set}" ] && exit 2
  if [ -n "${FAKE_PGREP_FOUND+set}" ]; then
    echo 12345
    exit 0
  fi
  exit 1
FAKE
write_exec(File.join(BIN, "ps"), "#!/bin/sh\nprintf 'ruby\\n'\n")
# 本物の tar を呼ぶ前に、失敗させるか、FAKE_TAR_GO が出来るまで待つ (30 秒まで)。
ENV["FAKE_TAR_REAL"] = Open3.capture3("which", "tar").first.strip
write_exec(File.join(BIN, "tar"), "#!#{FAKE_SHELL}\n" + <<~'FAKE')
  [ -n "${FAKE_TAR_FAIL+set}" ] && exit 1
  if [ -n "${FAKE_TAR_READY+set}" ]; then
    echo $$ > "$FAKE_TAR_READY"
    i=0
    while [ ! -e "$FAKE_TAR_GO" ] && [ $i -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
  fi
  exec "$FAKE_TAR_REAL" "$@"
FAKE
RESULT = <<~TEXT.gsub(" なし。\n", " なし。 \n")
  ### 到達点
  PRIVATE-RESULT
  ### 判断
  確認済み。
  ### 未完
  なし。
  ### 停止理由 または 質問
   なし。
  ### commits
  なし。
  ### 次の 1 アクション
  なし (review 待ち)
TEXT

def invoke(subcommand, expected = 0, env = {}, extra = [])
  result = launch(expected, env, [], explicit: [subcommand, "--repo", MAIN, "--issue", "7", *extra]) do |out, err|
    %w[PRIVATE-RESULT PRIVATE-PANE PRIVATE-GATE PRIVATE-LOG].each do |secret|
      assert(!out.include?(secret) && !err.include?(secret), "collection must not disclose #{secret}")
    end
    assert(err.empty?, "collector stderr is empty")
  end
  result
end

def recorded(run)
  reset_packet("branch: feat/7-test\nrun: #{run.to_json}\ntab: \"#7\"\n")
end

def finish(run, nonce, text = RESULT, code = 0)
  recorded(run)
  File.write(File.join(run, "done.txt"), "CODEX-WORKER-DONE-#{nonce} exit=#{code}\n")
  File.write(File.join(run, "result.md"), text)
  File.write(File.join(run, "codex.log"), "PRIVATE-LOG\n")
end

# following が nil なら next を省いた JSON の大きさ (#1001。next を数えない判定との差を見る)。
def update_size(run, text, question: false, following: "なし (review 待ち)")
  input = { "schema" => 1, "operation" => question ? "stop" : "result",
            "expected_sha256" => Digest::SHA256.file(PACKET).hexdigest, "run" => run }
  input["role"] = "worker/codex" if question
  input["entry"] = text
  input["next"] = following if following
  JSON.generate(input).bytesize
end

def failure(subcommand, at, code, env = {}, extra = [], changed: false)
  before = File.binread(PACKET)
  result = invoke(subcommand, 1, env, extra)
  assert(result["blocked_at"] == at && result["reason_code"] == code, "failure classification #{result} at #{caller.first}")
  assert(result["packet"]["written"] == changed, "packet written contract")
  assert(File.binread(PACKET) == before, "failed collection preserves packet") unless changed
  result
end

# 停止の経路で本文を写すときも、注記と次の入口を含めた転記用 JSON で 64 KiB を判定する (#1001)。超えたら本文を写さず、
# 元の停止区分と理由を残した固定 entry を stop で記録する (packet-update の失敗に置き換えない)。
EXIT_NOTE = "(orchestrator 注: worker は exit 17 で終わった。完了を確かめていない結果)\n\n"
OVERSIZED_NEXT = "停止理由と退避した変更、run dir の result.md を確かめてから、再開を判断する。"
def stop_finish(run, nonce, code, text)
  finish(run, nonce, text, code == "done-invalid" ? 0 : 17)
  File.write(File.join(run, "codex.log"), "ERROR: You've hit your usage limit\n") if code == "limit"
  File.write(File.join(run, "done.txt"), "CODEX-WORKER-DONE-#{nonce} exit=\n") if code == "done-invalid"
end

def oversized_stop(run, code, category, exit_text, body)
  result = failure("collect", category, code, {}, [], changed: true)
  packet = File.read(PACKET)
  assert(result["retryable"] == false && result["packet"] == { "written" => true, "state" => "blocked", "record" => "run" } &&
         packet.include?("state: blocked") && packet.include?("run: #{run.to_json}") && packet.include?('tab: "#7"'),
         "#{code} oversized stop keeps its category and the blocked run")
  entry = packet.split("## 結果\n", 2).last.split("## 次の入口\n", 2).first
  assert(entry.include?("orchestrator/claude\n\n停止の区分: #{category}。理由: #{code}。done.txt の exit: #{exit_text}。\n" \
                        "最終 message の転記用 JSON が 64 KiB を超えたので、result.md は転記していない。\n" \
                        "退避: wip-status.txt、wip-staged.patch、wip-unstaged.patch、wip-untracked.tar。"),
         "#{code} oversized stop uses the fixed entry")
  assert(!packet.include?(body) && !packet.include?("完了を確かめていない結果") && !entry.include?(run),
         "#{code} oversized stop copies no worker body, note or path")
  assert(packet.end_with?("## 次の入口\n\n#{OVERSIZED_NEXT}\n\n"), "#{code} oversized stop uses the fixed next step")
end

def stop_size_probes(run, nonce)
  limit = 64 * 1024
  base = RESULT.sub("PRIVATE-RESULT", "")
  [["executor-exit", "executor-exit", EXIT_NOTE, "17"], ["limit", "limit", EXIT_NOTE, "17"],
   ["done-invalid", "executor-exit", "", "不明"]].each do |code, category, note, exit_text|
    stop_finish(run, nonce, code, base)
    at_limit = RESULT.sub("PRIVATE-RESULT", "a" * (limit - update_size(run, note + base, question: true)))
    assert(update_size(run, note + at_limit, question: true) == limit, "#{code} boundary stop JSON is exactly 64 KiB")
    stop_finish(run, nonce, code, at_limit)
    failure("collect", category, code, {}, [], changed: true)
    assert(File.read(PACKET).include?("worker/codex\n\n#{note}#{at_limit}"), "#{code} 64 KiB stop input is copied verbatim")
    over = at_limit.sub("確認済み。", "確認済み。a")
    stop_finish(run, nonce, code, over)
    oversized_stop(run, code, category, exit_text, "a" * 5_000)
  end
  # 最終 message は 32 KiB に収まり、次の入口を含めたときだけ上限を超える。次の入口も固定文に替える。
  # 次の 1 アクションの節は entry と next の両方に入るので、b の数を 1 つ増やすと JSON は 2 byte 増える。
  bulk = ->(count) { RESULT.sub("なし (review 待ち)", "b" * count) }
  stop_finish(run, nonce, "executor-exit", bulk.call(1))
  smallest = update_size(run, EXIT_NOTE + bulk.call(1), question: true, following: "b")
  count = 1 + (limit + 2 - smallest) / 2
  text = bulk.call(count)
  assert(text.bytesize <= 32 * 1024 && update_size(run, EXIT_NOTE + text, question: true, following: "b" * count) > limit &&
         update_size(run, EXIT_NOTE + text, question: true, following: nil) <= limit, "only the next step pushes the stop JSON over 64 KiB")
  stop_finish(run, nonce, "executor-exit", text)
  oversized_stop(run, "executor-exit", "executor-exit", "17", "b" * 5_000)
end

if ENV["RESULT_SIZE_ONLY"] == "1"
  reset_packet
  reset_herdr
  first = launch(0, {}, ["--branch", "feat/7-test"])
  run, nonce = first.values_at("run_dir", "nonce")
  source = File.read(File.join(SOURCE, "shared/scripts/personal-codex-worker-run.rb"))
  packet_source = File.read(File.join(SOURCE, "shared/scripts/personal-packet.rb"))
  assert(source[/^  WORKER_INPUT_LIMIT = (.+)$/, 1] == packet_source[/^  WORKER_INPUT_LIMIT = (.+)$/, 1], "R07 limit equality")
  finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "a" * 5_000))
  assert(invoke("collect")["status"] == "DONE" && File.read(PACKET).include?("a" * 5_000), "R02 ordinary transfer")
  base = RESULT.sub("PRIVATE-RESULT", "")
  finish(run, nonce, base)
  at_limit = RESULT.sub("PRIVATE-RESULT", "a" * (64 * 1024 - update_size(run, base)))
  finish(run, nonce, at_limit)
  assert(invoke("collect")["status"] == "DONE" && File.read(PACKET).include?(at_limit), "R03 exact boundary")
  too_large = at_limit.sub("確認済み。", "確認済み。a")
  finish(run, nonce, too_large)
  result = failure("collect", "executor-result", "result-too-large", {}, [], changed: true)
  text = File.read(PACKET)
  assert(result["retryable"] == false && result["packet"] == { "written" => true, "state" => "blocked", "record" => "run" } &&
         text.include?("state: blocked") && text.include?("run: #{run.to_json}") &&
         text.include?('tab: "#7"') && !text.include?("a" * 5_000), "R04 R08 fixed blocked stop")
  input = { "schema" => 1, "operation" => "round", "request" => "### 修正 round 2\n短く書き直す",
            "next" => "再開", "expected_sha256" => Digest::SHA256.file(PACKET).hexdigest }
  run_cmd(File.join(DEPLOY, "personal-packet"), "worker-update", "7", "--stdin", stdin_data: JSON.generate(input), chdir: MAIN)
  assert(launch(0, {}, ["--round", "2"])["status"] == "STARTED", "R09 blocked round reopens")
  finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "日" * 22_000))
  failure("collect", "executor-result", "result-too-large", {}, [], changed: true)
  question = RESULT.sub(" なし。 ", "確認が必要です。 ").sub("PRIVATE-RESULT", "a" * 66_000)
  finish(run, nonce, question)
  failure("collect", "executor-result", "result-too-large", {}, [], changed: true)
  stop_size_probes(run, nonce)
  puts "ok: result-size mutation probes (#{$count} checks)"
  exit
end

reset_packet
reset_herdr
failure("collect", "launch-record", "no-launch-record")
failure("retry-empty", "launch-record", "not-retryable")
["0", "121", "1.5", "bad"].each { |v| invoke("collect", 2, {}, ["--wait-minutes", v]) }
invoke("collect", 2, {}, ["--run-dir", ROOT])
invoke("retry-empty", 2, {}, ["--wait-minutes", "1"])

first = launch(0, {}, ["--branch", "feat/7-test", "--round", "2"])
run, nonce = first.values_at("run_dir", "nonce")
record_path = File.join(run, "launch.json")
record = JSON.parse(File.read(record_path))
assert(record == { "schema" => 1, "issue" => 7, "branch" => "feat/7-test", "clone_root" => File.realpath(CLONE),
  "nonce" => nonce, "tab_id" => "t1", "pane_id" => "p1", "pane_label" => "worker-7", "round" => 2,
  "previous_run" => nil, "created_at" => record["created_at"], "start_head" => BASE }, "launch record fields")
request_path = File.join(run, "request.sha256")
request_record = Digest::SHA256.hexdigest(REQUEST) + "\n"
assert(File.binread(request_path) == request_record, "request digest is recorded with the brief")
assert(Time.iso8601(record["created_at"]).utc?, "UTC creation time")
assert(!File.exist?(record_path + ".tmp"), "atomic launch record leaves no temp")
# Neither collector nor retry may parse this file.
File.write(File.join(run, "run.zsh"), "not a script PRIVATE-LOG\n")
File.rename(record_path, record_path + ".saved")
failure("collect", "launch-record", "no-launch-record")
File.rename(record_path + ".saved", record_path)
File.write(record_path, JSON.generate(record.merge("schema" => 2)))
failure("collect", "launch-record", "invalid-launch-record")
File.write(record_path, JSON.generate(record))

# Short path through the acceptance cases, also used for one mutation per N01-N09 row.
finish(run, nonce)
assert(invoke("collect")["status"] == "DONE" && !File.read(PACKET).include?("完了を確かめていない結果"), "N07 normal completion has no note")
unverified_result = RESULT.sub("なし (review 待ち)", "worker が指定した次の手")
%w[executor-exit limit].each do |category|
  finish(run, nonce, unverified_result, 17)
  File.write(File.join(run, "codex.log"), "ERROR: You've hit your usage limit\n") if category == "limit"
  failure("collect", category, category, {}, [], changed: true)
  packet = File.read(PACKET)
  note = "(orchestrator 注: worker は exit 17 で終わった。完了を確かめていない結果)"
  assert(packet.include?("worker/codex\n\n#{note}") && packet.include?(unverified_result), "N04 N05 full result has exit note")
  assert(packet.end_with?("## 次の入口\n\nworker が指定した次の手\n\n"), "N04 N05 next step follows worker")
  annotation = packet.split("worker/codex\n\n", 2)[1]&.split(unverified_result, 2)&.first
  assert(annotation && !annotation.include?("/") && !annotation.include?("PRIVATE-RESULT"), "N08 note contains no path or body")
  run_cmd(File.join(DEPLOY, "personal-public-safety-gate"), "--stdin", stdin_data: annotation)
end
finish(run, nonce, "PRIVATE-RESULT malformed", 17)
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
assert(File.read(PACKET).include?("orchestrator/claude") && !File.read(PACKET).include?("完了を確かめていない結果"), "N06 invalid result uses fixed entry")
gate_trace = File.join(ROOT, "n870-gate-trace")
[unverified_result, "PRIVATE-RESULT malformed", nil].each do |body|
  finish(run, "different-nonce", body || "")
  File.unlink(File.join(run, "result.md")) unless body
  File.unlink(gate_trace) if File.exist?(gate_trace)
  File.unlink(File.join(run, "gate.err")) if File.exist?(File.join(run, "gate.err"))
  failure("collect", "executor-exit", "nonce-mismatch", { "FAKE_GATE_TRACE" => gate_trace }, [], changed: true)
  packet = File.read(PACKET)
  assert(packet.include?("orchestrator/claude\n\n停止の区分: executor-exit。理由: nonce-mismatch。result.md は転記していない。") &&
         !packet.include?("PRIVATE-RESULT"), "N01 N02 nonce result is not copied")
  assert(packet.include?("wip-status.txt、wip-staged.patch、wip-unstaged.patch、wip-untracked.tar"), "N01 backup names appear")
  assert(packet.end_with?("## 次の入口\n\n完了記録と退避した変更を確かめてから、再開を判断する。\n\n"), "N03 fixed next step")
  assert(!File.exist?(gate_trace) && !File.exist?(File.join(run, "gate.err")), "N02 result gate is not called")
end
failure("retry-empty", "launch-record", "not-retryable") # N09
if ENV["N870_FAST"] == "1"
  puts "ok: N01-N09 fast acceptance (#{$count} checks)"
  exit
end

# Count from the launch HEAD even when main learns objects absent from the clone.
File.write(File.join(CLONE, "result.txt"), "implemented\n")
git(CLONE, "add", "result.txt")
git(CLONE, "commit", "-qm", "implementation")
head = git(CLONE, "rev-parse", "HEAD")
git(ORIGIN, "commit", "--allow-empty", "-qm", "advance origin")
git(MAIN, "fetch", "origin", "+refs/heads/main:refs/remotes/origin/main")
finish(run, nonce)
File.write(ENV.fetch("FAKE_GIT_LOG"), "")
result = invoke("collect")
assert(result["status"] == "DONE" && result["head_oid"] == head && result["commits_this_run"] == 1, "completed head and count")
assert(!result.key?("commits"), "old total count key is absent")
assert(result["packet"] == { "written" => true, "state" => "open", "record" => "last_run" }, "done packet shape")
assert(result["redacted"] == false && result["leftover"]["foreground"]["checked"], "result flags")
assert(result["request"] == "same" && File.read(PACKET).end_with?("## 次の入口\n\nなし (review 待ち)\n\n"), "unchanged request updates the next entry")
assert(!File.read(PACKET).include?("起動の後に依頼が変わった"), "unchanged request adds no note")
assert(File.read(PACKET).include?(RESULT) && File.read(PACKET).include?("last_run: #{run.to_json}"), "verbatim transcription and last_run")
assert(!File.read(PACKET).include?("完了を確かめていない結果"), "N07 completed result has no exit note")
assert(!File.read(PACKET).match?(/^run:/) && !File.read(PACKET).match?(/^tab:/), "record moved")
assert(File.read(File.join(run, "pane.log")) == "PRIVATE-PANE\n", "raw pane log retained")
assert(events.none? { |e| e.first(2) == %w[pane wait-output] }, "completed run does not wait")
trace = git_trace
assert(trace.none? { |a| a.include?("fetch") }, "collection never fetches")

# The reused branch does not fetch main's newly advanced tip on a correction round.
round = launch(0, {}, ["--round", "3"])
round_run = round.fetch("run_dir")
assert(JSON.parse(File.read(File.join(round_run, "launch.json")))["start_head"] == head, "round starts at existing clone HEAD")
git(CLONE, "commit", "--allow-empty", "-qm", "correction")
finish(round_run, round.fetch("nonce"))
File.write(ENV.fetch("FAKE_GIT_LOG"), "")
result = invoke("collect")
assert(result["status"] == "DONE" && result["commits_this_run"] == 1, "correction round collected after main advanced")
trace = git_trace
assert(trace.none? { |a| a.include?("fetch") }, "correction collection never fetches")
[record.reject { |k, _v| k == "start_head" }, record.merge("start_head" => "f" * 40)].each do |old_record|
  finish(run, nonce)
  File.write(record_path, JSON.generate(old_record))
  result = invoke("collect")
  assert(result["status"] == "DONE" && result.key?("commits_this_run") && result["commits_this_run"].nil?, "unknown start HEAD does not block transcription")
end
File.write(record_path, JSON.generate(record))

# The request is appended while the worker runs (#719). The result is kept and the appended entry survives.
def append_request
  packet = File.join(DEPLOY, "personal-packet")
  input = { "schema" => 1, "operation" => "round", "request" => "### 修正 round 9\nPRIVATE-REQUEST を足す", "next" => "足した依頼の入口",
            "expected_sha256" => Digest::SHA256.file(PACKET).hexdigest }
  run_cmd(packet, "worker-update", "7", "--stdin", stdin_data: JSON.generate(input), chdir: MAIN)
end
kept = "## 次の入口\n\n足した依頼の入口\n\n"
finish(run, nonce)
append_request
result = invoke("collect")
assert(result["status"] == "DONE" && result["request"] == "changed", "changed request is reported")
text = File.read(PACKET)
assert(text.end_with?(kept) && text.include?("worker/codex\n\n(orchestrator 注: 起動の後に依頼が変わった。") && text.include?(RESULT), "changed request keeps the entry and the result")
assert(text.include?("修正 round 9") && text.include?("last_run: #{run.to_json}"), "changed request keeps the request and moves the record")
finish(run, nonce, RESULT.sub(" なし。 ", "判断が必要です。"))
append_request
result = failure("collect", "executor-result", "worker-question", {}, [], changed: true)
assert(result["request"] == "changed" && File.read(PACKET).end_with?(kept), "question keeps the appended entry")
finish(run, nonce, "PRIVATE-RESULT malformed", 17)
append_request
result = failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
text = File.read(PACKET)
assert(result["request"] == "changed" && text.end_with?(kept), "stopped run keeps the appended entry")
assert(text.include?("orchestrator/claude\n\n(orchestrator 注: 起動の後に依頼が変わった。") && text.include?("\n次の手: 停止理由と退避した変更を確かめてから、再開を判断する。\n"), "fixed stop entry keeps its own next step")
finish(run, nonce)
append_request
failure("collect", "transcription", "pane-log", { "FAKE_PANE_OUTPUT" => "" })
# A run launched by an older version has no digest. It cannot be shown to match.
[nil, "", request_record.chomp, request_record.upcase].each do |recorded_request|
  finish(run, nonce)
  recorded_request ? File.write(request_path, recorded_request) : File.unlink(request_path)
  result = invoke("collect")
  text = File.read(PACKET)
  assert(result["status"] == "DONE" && result["request"] == "unrecorded" && text.end_with?("## 次の入口\n\nnext\n"), "unrecorded request keeps the entry")
  assert(text.include?("(orchestrator 注: 起動のときの依頼の記録が無く"), "unrecorded request adds its note")
end
File.write(request_path, request_record)

# A launch-path failure leaves a manual script even after creating a pane.
state = JSON.parse(File.read(ENV.fetch("FAKE_HERDR_FILE")))
[["launch", "tab create"], ["launch", "pane rename"], ["launch", "pane run"],
  ["retry-empty", "pane rename"], ["retry-empty", "pane run"]].each do |subcommand, failed_command|
  reset_herdr
  if subcommand == "retry-empty"
    initial = launch
    finish(initial.fetch("run_dir"), initial.fetch("nonce"), "")
  end
  manual = invoke(subcommand, 1, { "FAKE_HERDR_FAIL" => failed_command })
  assert(manual["blocked_at"] == "launch-path" && manual["reason_code"] == "herdr-response", "manual launch failure classification")
  assert(manual["packet"]["written"], "manual launch keeps run record")
  manual_run = manual.fetch("run_dir")
  manual_record = JSON.parse(File.read(File.join(manual_run, "launch.json")))
  assert(manual_record["pane_id"].nil?, "#{subcommand} #{failed_command} clears collection pane")
  assert(!File.exist?(File.join(manual_run, "launch.json.tmp")), "manual record replaced atomically")
  unless failed_command == "tab create"
    assert(!File.read(File.join(manual_run, "pane-id")).strip.empty?, "created pane evidence retained")
    assert(File.read(File.join(manual_run, "tab-id")).strip == manual_record["tab_id"], "created tab evidence retained")
  end
  assert(events.none? { |e| %w[close kill].include?(e[1]) }, "launch failure retains pane and tab")
  before = File.binread(PACKET)
  File.write(ENV.fetch("FAKE_HERDR_LOG"), "")
  pending = invoke("collect", 3, { "FAKE_HERDR_FAIL_ALL" => "1" })
  assert(pending["reason_code"] == "manual-completion-pending" && !pending.key?("blocked_at"), "manual completion wait is RUNNING without blocked_at")
  assert(!pending["packet"]["written"] && File.binread(PACKET) == before, "manual wait keeps packet")
  assert(events.empty? && Dir.glob(File.join(manual_run, "wip-*")).empty?, "manual wait does not inspect pane or back up active work")
  run_cmd("zsh", File.join(manual_run, "run.zsh"), chdir: ROOT)
  File.write(File.join(manual_run, "result.md"), "")
  if subcommand == "launch"
    failure("retry-empty", "launch-path", "tab-ownership")
  else
    failure("retry-empty", "launch-record", "not-retryable")
  end
  File.write(File.join(manual_run, "result.md"), RESULT)
  File.write(ENV.fetch("FAKE_HERDR_LOG"), "")
  result = invoke("collect", 0, { "FAKE_HERDR_FAIL_ALL" => "1" })
  assert(result["status"] == "DONE" && result["leftover"]["foreground"] == { "checked" => false }, "manual run collected without foreground")
  assert(!File.exist?(File.join(manual_run, "pane.log")) && events.empty?, "manual collection never reads herdr or saves pane log")
end
reset_herdr(state)

finish(run, nonce)
result = invoke("collect", 0, { "FAKE_PGREP_FAIL" => "1", "FAKE_HERDR_FAIL" => "pane process-info" })
assert(result["leftover"] == { "foreground" => { "checked" => false }, "clone_arguments" => { "checked" => false } }, "unknown leftovers do not block")
finish(run, nonce)
result = invoke("collect", 0, { "FAKE_PGREP_FOUND" => "1" })
assert(result["leftover"]["clone_arguments"]["processes"] == [{ "pid" => 12345, "name" => "ruby" }], "leftover IDs reported")
finish(run, nonce)
failure("collect", "transcription", "pane-log", { "FAKE_PANE_OUTPUT" => "" })
failure("collect", "transcription", "pane-log", { "FAKE_HERDR_FAIL" => "pane read" })

finish(run, nonce)
failure("collect", "transcription", "gate", { "FAKE_GATE_ERROR" => "1" })
assert(File.read(File.join(run, "gate.err")) == "PRIVATE-GATE\n", "gate failure stderr retained without disclosure")
# Real scanner sees the injected fixture home needle for clone, run and other paths.
text = RESULT.sub("PRIVATE-RESULT", "PRIVATE-RESULT\n#{CLONE}/src/file.rb\n#{CLONE}\n#{run}\n#{ROOT}/elsewhere")
finish(run, nonce, text)
result = invoke("collect", 0, { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
redacted = File.read(File.join(run, "result.redacted.md"))
assert(result["redacted"] && redacted.include?("src/file.rb\n<clone>\n<run dir>\n<home>/elsewhere"), "home paths replaced in order")
assert(File.read(File.join(run, "result.md")) == text, "original result retained")
assert(File.read(PACKET).include?("orchestrator 注:") && File.read(PACKET).include?(redacted), "redaction note and text")
# 見出しの語だけの行も見出しとして受ける (#806)。#847 のように語の後ろに空白が付いても受け、転記は逐語 (packet にも
# 語だけの行がそのまま残る)。次の入口は節の中身から取る
bare = RESULT.gsub(/^### /, "").sub("判断\n", "判断  \n")
finish(run, nonce, bare)
result = invoke("collect")
assert(result["status"] == "DONE" && result["packet"]["written"], "bare headings are accepted")
assert(File.read(PACKET).include?(bare) && File.read(PACKET).end_with?("## 次の入口\n\nなし (review 待ち)\n\n"),
       "bare headings are transcribed verbatim with the next entry")
# gate の置き換えで本文の行が見出しの語だけになれば、2 回目の解析で見出しが増えて止まり、転記しない (#806)
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "PRIVATE-RESULT\n#{CLONE}/判断"))
failure("collect", "transcription", "result-format", { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
assert(File.read(File.join(run, "result.redacted.md")).include?("\n判断\n"), "the redacted line became a bare heading word")
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "x#{ROOT}/unchanged"))
failure("collect", "transcription", "gate", { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
# Other findings must not trigger replacement, even alongside home-path.
secret = ['-----BEGIN ', 'PRIVATE KEY-----'].join
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "#{secret}\n#{ROOT}/elsewhere"))
failure("collect", "transcription", "gate", { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
assert(File.read(File.join(run, "gate.err")).include?("private-key-block"), "gate evidence retained")
# Both findings disappear on replacement. No redaction attempt is permitted.
local_patterns = File.join(ROOT, ".config", "agent-tools", "public-safety-patterns.local")
FileUtils.mkdir_p(File.dirname(local_patterns))
File.write(local_patterns, Regexp.escape(ROOT) + "\n")
File.unlink(File.join(run, "result.redacted.md"))
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "#{ROOT}/elsewhere"))
failure("collect", "transcription", "gate", { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
assert(!File.exist?(File.join(run, "result.redacted.md")), "mixed findings must not create redacted result")
assert(File.read(File.join(run, "gate.err")).include?("local-pattern:1"), "mixed local finding exercised")
File.unlink(local_patterns)
# #1009: worker の結果では、例外の印 (public-safety: allow) のある行も検査する。印と private key が同じ行なら止める。
pragma = ["public-safety", "allow"].join(": ")
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "#{secret} # #{pragma}"))
failure("collect", "transcription", "gate", { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
assert(File.read(File.join(run, "gate.err")).include?("private-key-block"), "pragma line is scanned in the worker result")
# 印と home path が同じ行なら、home path だけの finding として置き換えてから転記する (元の行のまま転記しない)。
text = RESULT.sub("PRIVATE-RESULT", "PRIVATE-RESULT\n#{ROOT}/elsewhere # #{pragma}")
finish(run, nonce, text)
result = invoke("collect", 0, { "HOME" => ROOT, "FAKE_GATE_HOME" => "1" })
redacted = File.read(File.join(run, "result.redacted.md"))
assert(result["redacted"] && redacted.include?("<home>/elsewhere # #{pragma}") && !File.read(PACKET).include?("#{ROOT}/elsewhere") &&
       File.read(PACKET).include?(redacted),
       "pragma home path is replaced before transcription")

invalid = [RESULT.sub("### 判断", "### 未完"), RESULT.sub("### 判断", "## 判断"),
  RESULT + "<!-- hidden -->", RESULT + "-->", RESULT + "### 2026-01-01 worker/codex\n",
  RESULT.sub("### 到達点", "### 判断"), RESULT.sub("なし (review 待ち)", ""),
  RESULT + "\n  **次の入口**  ", RESULT.sub("### 判断\n", "### 判断\n### 到達点\n")]
invalid.each do |text|
  finish(run, nonce, text)
  failure("collect", "transcription", "result-format")
end
finish(run, nonce, RESULT.sub(" なし。 ", "判断が必要です。"))
result = failure("collect", "executor-result", "worker-question", {}, [], changed: true)
assert(result["retryable"] == false && File.read(PACKET).include?("state: blocked"), "worker question stops")
assert(File.read(PACKET).include?("worker/codex") && File.read(PACKET).include?("run: #{run.to_json}"), "question retains run")

# The serialized input includes the whole result and the next action. Probe both sides of 64 KiB.
worker_limit = File.read(File.join(SOURCE, "shared/scripts/personal-codex-worker-run.rb"))[/^  WORKER_INPUT_LIMIT = (.+)$/, 1]
packet_limit = File.read(File.join(SOURCE, "shared/scripts/personal-packet.rb"))[/^  WORKER_INPUT_LIMIT = (.+)$/, 1]
assert(worker_limit == packet_limit && worker_limit == "64 * 1024", "worker and packet input limits agree")
limit = 64 * 1024
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "a" * 5_000))
assert(invoke("collect")["status"] == "DONE" && File.read(PACKET).include?("a" * 5_000), "5 KB result is copied")

base = RESULT.sub("PRIVATE-RESULT", "")
finish(run, nonce, base)
at_limit = RESULT.sub("PRIVATE-RESULT", "a" * (limit - update_size(run, base)))
assert(update_size(run, at_limit) == limit, "boundary result JSON is exactly 64 KiB")
finish(run, nonce, at_limit)
assert(invoke("collect")["status"] == "DONE" && File.read(PACKET).include?(at_limit), "64 KiB input is copied verbatim")

too_large = at_limit.sub("確認済み。", "確認済み。a")
finish(run, nonce, too_large)
assert(update_size(run, too_large) == limit + 1, "overflow result JSON is one byte above limit")
result = failure("collect", "executor-result", "result-too-large", {}, [], changed: true)
packet_text = File.read(PACKET)
assert(result["retryable"] == false && result["packet"]["written"], "oversized result is nonretryable and recorded")
assert(packet_text.include?("state: blocked") && packet_text.include?("run: #{run.to_json}") && packet_text.include?('tab: "#7"'), "oversized result retains blocked run and tab")
assert(packet_text.include?("orchestrator/claude") && packet_text.include?("result-too-large") && !packet_text.include?("a" * 5_000), "fixed stop entry contains no worker body")
result_entry = packet_text.split("## 結果\n", 2).last.split("## 次の入口\n", 2).first
assert(!result_entry.include?(run) && !result_entry.include?("result.md"), "fixed stop entry contains no path")
append_request
restarted = launch(0, {}, ["--round", "10"])
assert(restarted["status"] == "STARTED" && File.read(PACKET).include?("state: open"), "round and launch reopen oversized result")

finish(run, nonce, RESULT.sub("PRIVATE-RESULT", "日" * 22_000))
result = failure("collect", "executor-result", "result-too-large", {}, [], changed: true)
assert(result["retryable"] == false && !File.read(PACKET).include?("日" * 100), "Japanese bytes trigger size stop")

question_base = RESULT.sub(" なし。 ", "確認が必要です。 ").sub("PRIVATE-RESULT", "")
finish(run, nonce, question_base)
question_large = question_base.sub("### 判断", "a" * (limit + 1 - update_size(run, question_base, question: true)) + "\n### 判断")
finish(run, nonce, question_large)
result = failure("collect", "executor-result", "result-too-large", {}, [], changed: true)
assert(result["retryable"] == false && !File.read(PACKET).include?("a" * 5_000), "oversized question uses size stop")
stop_size_probes(run, nonce)

# Snapshot failure must precede every git invocation in the clone.
config_path = File.join(CLONE, ".git", "config")
config = File.binread(config_path)
[0, 17].each do |code|
  finish(run, nonce, RESULT, code)
  File.binwrite(config_path, config + "\n# changed\n")
  File.write(ENV.fetch("FAKE_GIT_LOG"), "")
  failure("collect", "clone", "snapshot-mismatch")
  trace = git_trace
  assert(trace.none? { |a| a.include?(CLONE) }, "no clone git after mismatched snapshot")
  assert(!File.zero?(File.join(run, "snapshot-verify.txt")), "snapshot stderr saved")
  File.binwrite(config_path, config)
end

# 停止時の patch を HEAD から順に適用し、index と作業ツリーの内容をそれぞれ復元する (#1072)。
{ "ui" => ["staged\n", "unstaged\n"], "diff" => ["staged\0bytes", "unstaged\0bytes"] }.each do |key, (staged, unstaged)|
  restored = File.join(ROOT, "restore-#{key}")
  run_cmd(REAL_GIT, "clone", "-q", "--no-hardlinks", CLONE, restored)
  File.binwrite(File.join(CLONE, "base.txt"), staged)
  git(CLONE, "add", "base.txt")
  File.binwrite(File.join(CLONE, "base.txt"), unstaged)
  finish(run, nonce, RESULT, 17)
  File.write(ENV.fetch("FAKE_GIT_LOG"), "")
  with_git_color(key) { failure("collect", "executor-exit", "executor-exit", {}, [], changed: true) }
  diffs = git_trace.select { |a| a.first(3) == ["-C", CLONE, "diff"] && a.include?("--binary") }
  { "staged" => staged, "unstaged" => unstaged }.each do |step, bytes|
    patch = File.join(run, "wip-#{step}.patch")
    git(restored, "apply", "--check", patch)
    git(restored, "apply", patch)
    assert(File.binread(File.join(restored, "base.txt")) == bytes, "color.#{key}: restore #{step} bytes")
    assert(diffs.any? { |a| a.include?("--cached") == (step == "staged") && a.include?("--no-color") },
           "#{step} diff disables color")
  end
end

# Distinct staged, unstaged and untracked changes survive a stopped run.
File.write(File.join(CLONE, "base.txt"), "staged\n")
git(CLONE, "add", "base.txt")
File.write(File.join(CLONE, "base.txt"), "unstaged\n")
File.binwrite(File.join(CLONE, "untracked ' file"), "raw\0bytes")
[
  ["ERROR: You've hit your usage limit\nPRIVATE-LOG", "limit"],
  ["prefix ERROR: You've hit your usage limit\nPRIVATE-LOG", "executor-exit"]
].each do |log, category|
  stopped_result = RESULT.sub("なし (review 待ち)", "worker が指定した次の手")
  finish(run, nonce, stopped_result, 17)
  File.write(File.join(run, "codex.log"), log)
  failure("collect", category, category, {}, [], changed: true)
  packet = File.read(PACKET)
  note = "(orchestrator 注: worker は exit 17 で終わった。完了を確かめていない結果)"
  assert(packet.include?("state: blocked") && packet.include?("worker/codex\n\n#{note}\n\n#{stopped_result}"), "N04 N05 stopped result has exit note and full body")
  assert(packet.end_with?("## 次の入口\n\nworker が指定した次の手\n\n"), "N04 N05 same request keeps worker next step")
  assert(!note.match?(%r{/|PRIVATE-RESULT}), "N08 note has no local path or worker body")
  run_cmd(File.join(DEPLOY, "personal-public-safety-gate"), "--stdin", stdin_data: note)
  assert(File.read(File.join(run, "wip-status.txt")).include?("MM base.txt"), "status preserved")
  assert(File.read(File.join(run, "wip-staged.patch")).include?("+staged"), "staged patch preserved")
  assert(File.read(File.join(run, "wip-unstaged.patch")).include?("+unstaged"), "unstaged patch preserved")
  restored = File.join(ROOT, "restored")
  FileUtils.mkdir_p(restored)
  run_cmd("tar", "-C", restored, "-xf", File.join(run, "wip-untracked.tar"))
  assert(File.binread(File.join(restored, "untracked ' file")) == "raw\0bytes", "untracked restored byte for byte")
end
# 停止を記録した run への collect は、run directory を変えずに断る (#1034)。
BACKUPS = %w[wip-status.txt wip-staged.patch wip-unstaged.patch wip-untracked.tar].freeze
def run_tree(run)
  Dir.glob(File.join(run, "**", "*"), File::FNM_DOTMATCH).sort.map do |path|
    st = File.lstat(path)
    [path, st.ino, st.mtime.to_r, st.file? ? File.binread(path) : nil]
  end
end

def refuse_stopped(run, label, extra_env = {})
  before = run_tree(run)
  File.write(ENV.fetch("FAKE_HERDR_LOG"), "")
  result = failure("collect", "launch-record", "already-stopped", extra_env)
  assert(result["packet"] == { "written" => false, "state" => "blocked", "record" => "run" } && result["run_dir"] == run &&
         result["phase"] == "records" && result["reason"].include?("停止を記録済み") && result["reason"].include?("launch"),
         "#{label}: the refusal says it is stopped and what to do: #{result}")
  assert(run_tree(run) == before, "#{label}: the run directory does not change")
  assert(events.empty?, "#{label}: no pane is read")
end
untracked = File.join(CLONE, "untracked ' file")
clone_file = File.join(CLONE, "base.txt")
backups = -> { BACKUPS.map { |file| [file, File.binread(File.join(run, file))] }.to_h }
first_backup = backups.call
# clone を片付けた後の誤った再回収でも、最初の退避が byte 単位で残る。
File.write(clone_file, "changed after the stop\n")
File.unlink(untracked)
refuse_stopped(run, "stopped run")
assert(backups.call == first_backup, "stopped run: the first backup is kept byte for byte")
# 起動の記録や完了の記録が読めなくなっていても、停止済みとして断る。
%w[launch.json done.txt].each do |file|
  path = File.join(run, file)
  File.rename(path, "#{path}.away")
  refuse_stopped(run, "stopped run without #{file}")
  File.rename("#{path}.away", path)
end
# open のままの run (停止の記録の前に失敗した形) は回収し直せる。前の退避は番号つきの directory に残る。
kept = -> { Dir.children(run).grep(/\Awip-previous-/).sort_by { |name| name[/\d+\z/].to_i } }
numbered = kept.call.size
finish(run, nonce, RESULT, 17)
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
assert(kept.call.size == numbered + 1, "recollect: the previous backup moves to one directory: #{kept.call}")
moved = File.join(run, kept.call.last)
assert(kept.call.last == "wip-previous-#{numbered + 1}" && Dir.children(moved).sort == BACKUPS.sort &&
       BACKUPS.all? { |file| File.binread(File.join(moved, file)) == first_backup[file] }, "recollect: the previous backup is kept byte for byte")
assert(File.read(File.join(run, "wip-unstaged.patch")).include?("+changed after the stop") && !File.read(File.join(run, "wip-status.txt")).include?("untracked"),
       "recollect: the new backup has the present changes")
# 退避の途中で失敗した分も、次の回収で失わない (未追跡の一覧で失敗すると、tar の無い 3 つが残る)。
File.write(clone_file, "changed again\n")
second_backup = backups.call
finish(run, nonce, RESULT, 17)
partial = failure("collect", "clone", "backup", { "FAKE_GIT_FAIL" => "--others", "FAKE_GIT_FAIL_ROOT" => CLONE })
assert(partial["backup_step"] == "untracked" && File.read(File.join(run, "wip-unstaged.patch")).include?("+changed again"), "recollect: a failed backup leaves its parts")
File.write(clone_file, "changed a third time\n")
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
second, third = kept.call.last(2).map { |name| File.join(run, name) }
assert(kept.call.size == numbered + 3 && BACKUPS.all? { |file| File.binread(File.join(second, file)) == second_backup[file] },
       "recollect: the backup before the failed one is kept")
assert(Dir.children(third).sort == (BACKUPS - ["wip-untracked.tar"]).sort && File.read(File.join(third, "wip-unstaged.patch")).include?("+changed again"),
       "recollect: the parts of the failed backup are kept")
assert(File.read(File.join(run, "wip-unstaged.patch")).include?("+changed a third time"), "recollect: the last backup is the present one")
# 前の退避が在るかを確かめられないとき (ENOENT でない error) は、不在とみなさず、新しい退避を始めない。
stat_fault = File.join(ROOT, "stat-fault.rb")
File.write(stat_fault, <<~'CODE')
  # 本物の I/O error と同じく、lstat は例外、存在を聞く method は false にする。
  module StatFault
    def lstat(path)
      raise Errno.const_get(ENV.fetch("FAKE_STAT_ERROR", "EIO")) if File.basename(path.to_s) == ENV["FAKE_STAT_FAIL"]
      super
    end
    %w[exist? symlink?].each do |name|
      define_method(name) { |path| File.basename(path.to_s) == ENV["FAKE_STAT_FAIL"] ? false : super(path) }
    end
  end
  File.singleton_class.prepend(StatFault)
CODE
latest = backups.call
before = [kept.call, latest]
File.write(clone_file, "changed while a backup cannot be read\n")
BACKUPS.each do |file|
  finish(run, nonce, RESULT, 17)
  result = failure("collect", "clone", "io", { "RUBYOPT" => "--disable-gems -r#{stat_fault}", "FAKE_STAT_FAIL" => file })
  assert(result["backup_step"] == "previous" && [kept.call, backups.call] == before, "recollect: an unreadable #{file} is not taken as absent: #{result}")
end
# 番号の directory と同じ名前のものが在れば、形によらず次の番号を使う (先の無い symlink も数える)。
taken = File.join(run, "wip-previous-#{kept.call.size + 1}")
File.symlink(File.join(ROOT, "nowhere"), taken)
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
after_link = File.join(run, "wip-previous-#{kept.call.size}")
assert(File.symlink?(taken) && after_link != taken && BACKUPS.all? { |file| File.binread(File.join(after_link, file)) == latest[file] },
       "recollect: a taken number is skipped: #{kept.call}")
File.unlink(taken)
# 無いと確かめた後に退避の file が現れても、開いて上書きしない。lstat だけを ENOENT にして、その順序を作る。
appeared = File.join(run, "wip-untracked.tar")
appeared_bytes = File.binread(appeared)
File.binwrite(untracked, "a new untracked file")
finish(run, nonce, RESULT, 17)
result = failure("collect", "clone", "io", { "RUBYOPT" => "--disable-gems -r#{stat_fault}", "FAKE_STAT_FAIL" => File.basename(appeared), "FAKE_STAT_ERROR" => "ENOENT" })
assert(result["backup_step"] == "untracked" && File.binread(appeared) == appeared_bytes, "recollect: a backup that appears after the check is not overwritten: #{result}")
File.unlink(untracked)

# 同じ run の collect は 1 つだけ進む。flock の前と後で止める注入で、2 つの collect の順序を決める。
lock_hook = File.join(ROOT, "lock-hook.rb")
File.write(lock_hook, <<~'CODE')
  module LockHook
    def flock(*)
      hold("before")
      super.tap { hold("after") }
    end

    def hold(point)
      File.open(ENV.fetch("FAKE_LOCK_LOG"), "a") { |f| f.puts("#{point} #{path}") }
      return unless ENV["FAKE_LOCK_POINT"] == point && !@held
      @held = true
      1200.times { File.exist?(ENV.fetch("FAKE_LOCK_GO")) ? break : sleep(0.05) }
    end
  end
  File.prepend(LockHook)
CODE
lock_log = File.join(ROOT, "lock.log")
lock_go = File.join(ROOT, "lock.go")
# 待つ上限の 60 秒は、負荷の高い machine で、止まっている間の collect 1 回が終わる長さにする (短いと順番が入れ替わる)。
# point で止めた collect を裏で起動し、止まっている間に block を走らせてから進める。戻り値は、その collect の返却。
held_collect = lambda do |point, &work|
  [lock_log, lock_go].each { |path| FileUtils.rm_f(path) }
  env = { "RUBYOPT" => "--disable-gems -r#{lock_hook}", "FAKE_LOCK_LOG" => lock_log, "FAKE_LOCK_GO" => lock_go, "FAKE_LOCK_POINT" => point }
  held = Thread.new { Open3.capture3(env, [ENTRY, ENTRY], "collect", "--repo", MAIN, "--issue", "7", chdir: MAIN) }
  begin
    1200.times { File.exist?(lock_log) && File.read(lock_log).include?(point) ? break : sleep(0.05) }
    assert(held.alive? && File.read(lock_log).lines.last.start_with?(point), "the first collect waits #{point} the lock")
    work.call
  ensure
    File.write(lock_go, "")
    held.join # 途中で失敗しても、待たせた collect を残さない
  end
  JSON.parse(held.value.first)
end
# 1 つが lock を持つ間は、もう 1 つを断り、何も書かない。
finish(run, nonce, RESULT, 17)
result = held_collect.call("after") do
  tree = run_tree(run)
  File.write(ENV.fetch("FAKE_HERDR_LOG"), "")
  refused = failure("collect", "launch-record", "collect-running")
  assert(refused["run_dir"] == run && refused["phase"] == "records" && refused["packet"] == { "written" => false } && events.empty? && run_tree(run) == tree,
         "a second collect is refused and writes nothing: #{refused}")
end
assert(result["reason_code"] == "executor-exit" && result["packet"]["state"] == "blocked", "the first collect goes on: #{result}")
# packet を読んだ後、lock を取る前に、別の collect が停止を記録したら、読み直して断る。
finish(run, nonce, RESULT, 17)
tree = nil
result = held_collect.call("before") do
  File.write(clone_file, "changed before the other collect\n")
  failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
  tree = run_tree(run)
  File.write(clone_file, "cleaned after the stop\n")
end
assert(result["reason_code"] == "already-stopped" && result["packet"] == { "written" => false, "state" => "blocked", "record" => "run" } && run_tree(run) == tree,
       "a collect that read the packet before the stop does not touch the backup: #{result}")
# 同じ run のまま packet だけが変わったら (依頼の追記など)、読み直して回収を続ける。自分の lock とは競合しない。
finish(run, nonce, RESULT, 17)
result = held_collect.call("before") do
  text = File.read(PACKET)
  File.write(PACKET, text.sub("## 結果\n") { "追記した依頼\n\n## 結果\n" })
end
assert(result["reason_code"] == "executor-exit" && result["request"] == "changed" && result["packet"]["written"], "a changed packet is read again: #{result}")
# run directory が無い、directory でない、途中が file の記録は、起動の記録が無いものとして断る。
plain = File.join(ROOT, "plain-run")
File.write(plain, "")
[File.join(ROOT, "gone-run"), plain, File.join(plain, "run")].each do |path|
  recorded(path)
  failure("collect", "launch-record", "no-launch-record")
end
# run が FIFO を指していても、書き手を待たない。待つ版では、20 秒後の書き手が先に終わる。
fifo = File.join(ROOT, "fifo-run")
File.mkfifo(fifo)
recorded(fifo)
writer = Process.spawn("/bin/sh", "-c", "sleep 20; : > \"$1\"", "sh", fifo, pgroup: true)
ended = nil
begin
  failure("collect", "launch-record", "no-launch-record")
  ended = Process.wait(writer, Process::WNOHANG)
  assert(ended.nil?, "a run that is a FIFO is refused without waiting for a writer")
ensure
  unless ended
    Process.kill("KILL", -writer)
    Process.wait(writer)
  end
end
# lock のために開くときだけ run directory が無く、その後に現れても、lock を持たずに先へ進まない。
open_fault = File.join(ROOT, "open-fault.rb")
File.write(open_fault, <<~'CODE')
  module OpenFault
    def open(path, *args, &block)
      raise Errno::ENOENT if path == ENV["FAKE_OPEN_FAIL"]
      super
    end
  end
  File.singleton_class.prepend(OpenFault)
CODE
finish(run, nonce, RESULT, 17)
tree = run_tree(run)
failure("collect", "launch-record", "no-launch-record", { "RUBYOPT" => "--disable-gems -r#{open_fault}", "FAKE_OPEN_FAIL" => run })
assert(run_tree(run) == tree, "a run that cannot be locked is not touched")
# collect だけが kill されて tar が残り、次の collect が停止を記録した後に tar が動いても、記録済みの退避は変わらない。
tar_ready = File.join(ROOT, "tar.ready")
tar_go = File.join(ROOT, "tar.go")
File.write(clone_file, "changed before the kill\n")
File.binwrite(untracked, "first untracked")
finish(run, nonce, RESULT, 17)
# 途中で失敗したときに、残った tar ごと止められるよう、専用の process group で起動する。
group = Process.spawn({ "FAKE_TAR_READY" => tar_ready, "FAKE_TAR_GO" => tar_go }, [ENTRY, ENTRY], "collect", "--repo", MAIN, "--issue", "7",
                      chdir: MAIN, out: File::NULL, err: File::NULL, pgroup: true)
reaped = over = false
begin
  400.times { File.size?(tar_ready) ? break : sleep(0.05) }
  orphan = File.read(tar_ready).to_i
  Process.kill("KILL", group)
  Process.wait(group)
  reaped = true
  assert(orphan > 1 && Process.kill(0, orphan) == 1, "tar outlives the killed collect")
  File.binwrite(untracked, "second untracked, longer than the first")
  failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
  recorded_backup = backups.call
  assert(recorded_backup["wip-untracked.tar"].include?("second untracked"), "the next collect records its own backup")
  File.unlink(untracked)
  File.write(tar_go, "")
  over = 400.times.any? do
    begin
      Process.kill(0, orphan)
      sleep 0.05
      false
    rescue Errno::ESRCH
      true
    end
  end
  assert(over && backups.call == recorded_backup, "a tar left by a killed collect does not write the recorded backup")
ensure
  unless over
    begin
      Process.kill("KILL", -group)
    rescue Errno::ESRCH, Errno::EPERM
      nil # group はもう無い
    end
    Process.wait(group) unless reaped
  end
end
# その間に packet の run が別の run に替わったら、今の run の lock を取り直して回収する。
finish(run, nonce, RESULT, 17)
tree = run_tree(run)
next_run = File.join(ROOT, "next-run")
result = held_collect.call("before") do
  FileUtils.cp_r(run, next_run)
  finish(next_run, nonce, RESULT, 17)
end
assert(result["run_dir"] == next_run && result["reason_code"] == "executor-exit" && run_tree(run) == tree &&
       File.read(lock_log).lines.map(&:chomp) == ["before #{run}", "after #{run}", "before #{next_run}", "after #{next_run}"],
       "a replaced run is locked again before it is collected: #{result} #{File.read(lock_log)}")
# 質問で止めた run も、停止を記録済みなので断る。
finish(run, nonce, RESULT.sub(" なし。 ", "判断が必要です。"))
failure("collect", "executor-result", "worker-question", {}, [], changed: true)
refuse_stopped(run, "question")
File.write(clone_file, "unstaged\n")
File.binwrite(untracked, "raw\0bytes")

finish(run, nonce, RESULT)
File.write(File.join(run, "codex.log"), "ERROR: You've hit your usage limit\n")
assert(invoke("collect")["status"] == "DONE", "exit zero is not limit")
gate_trace = File.join(ROOT, "nonce-gate-trace")
nonce_result = RESULT.sub("なし (review 待ち)", "worker が指定した次の手")
[nonce_result, "PRIVATE-RESULT malformed", nil].each do |body|
  finish(run, "different-nonce", body || "")
  File.unlink(File.join(run, "result.md")) unless body
  File.unlink(gate_trace) if File.exist?(gate_trace)
  File.unlink(File.join(run, "gate.err")) if File.exist?(File.join(run, "gate.err"))
  failure("collect", "executor-exit", "nonce-mismatch", { "FAKE_GATE_TRACE" => gate_trace }, [], changed: true)
  packet = File.read(PACKET)
  assert(packet.include?("state: blocked") && packet.include?("orchestrator/claude\n\n停止の区分: executor-exit。理由: nonce-mismatch。result.md は転記していない。"), "N01 N02 nonce uses fixed entry")
  assert(packet.include?("wip-status.txt、wip-staged.patch、wip-unstaged.patch、wip-untracked.tar") && !packet.include?("PRIVATE-RESULT"), "N01 N02 nonce entry has backup names but no worker body")
  assert(packet.end_with?("## 次の入口\n\n完了記録と退避した変更を確かめてから、再開を判断する。\n\n"), "N03 nonce uses fixed next step")
  assert(!File.exist?(gate_trace) && !File.exist?(File.join(run, "gate.err")), "N02 nonce skips result gate")
end
failure("retry-empty", "launch-record", "not-retryable") # N09
finish(run, nonce, "PRIVATE-RESULT malformed", 17)
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
assert(File.read(PACKET).include?("orchestrator/claude") && !File.read(PACKET).include?("PRIVATE-RESULT"), "fixed stop entry for bad format")
assert(!File.read(PACKET).include?("完了を確かめていない結果"), "N06 bad format keeps fixed entry")
finish(run, nonce, RESULT.sub("PRIVATE-RESULT", secret), 17)
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)
assert(!File.read(PACKET).include?(secret), "gate rejected stop result uses fixed entry")
%w[status --cached --no-ext-diff --others].each do |arg|
  finish(run, nonce, RESULT, 17)
  result = failure("collect", "clone", "backup", { "FAKE_GIT_FAIL" => arg, "FAKE_GIT_FAIL_ROOT" => CLONE })
  assert(result["backup_step"], "backup failure reports step")
end
# Fail just unstaged diff and the tar process independently.
fault = File.join(ROOT, "backup-fault.rb")
File.write(fault, <<~'CODE')
  require "open3"
  module BackupFault
    def capture3(*args, **opts)
      argv = args.flatten
      if argv.include?("diff") && !argv.include?("--cached")
        return ["PRIVATE-RESULT", "PRIVATE-GATE", Struct.new(:exitstatus).new(1)]
      end
      super
    end
  end
  Open3.singleton_class.prepend(BackupFault)
CODE
# tar を起動できない、または一覧を渡し切れない。
popen_fault = File.join(ROOT, "popen-fault.rb")
File.write(popen_fault, <<~'CODE')
  module PopenFault
    def popen(*args, **opts, &block)
      raise Errno::EPIPE if args.flatten.include?("tar") # 回収前の照合も popen で git を呼ぶ (#1088)

      super
    end
  end
  IO.singleton_class.prepend(PopenFault)
CODE
[["unstaged", { "RUBYOPT" => "--disable-gems -r#{fault}" }], ["untracked", { "FAKE_TAR_FAIL" => "1" }],
 ["untracked", { "RUBYOPT" => "--disable-gems -r#{popen_fault}" }]].each do |step, faults|
  finish(run, nonce, RESULT, 17)
  result = failure("collect", "clone", "backup", faults)
  assert(result["backup_step"] == step, "specific backup step")
end

# Empty first result leaves all bytes of the launch record and packet unchanged.
finish(run, nonce, "")
first_record = File.binread(record_path)
result = failure("collect", "executor-result", "empty-result")
assert(result["retryable"] && File.binread(record_path) == first_record, "first empty is retryable without mutation")
File.unlink(File.join(run, "result.md"))
assert(failure("collect", "executor-result", "empty-result")["retryable"], "missing result is empty")
# retry rejects changed snapshot, then restarts only the eligible first run.
state = JSON.parse(File.read(ENV.fetch("FAKE_HERDR_FILE")))
[[], [{ "tab_id" => "different", "label" => "#7" }]].each do |tabs|
  reset_herdr(state.merge("tabs" => tabs))
  failure("retry-empty", "launch-path", "tab-ownership")
  assert(events.none? { |e| %w[create split run].include?(e[1]) }, "bad retry tab makes no pane")
end
reset_herdr(state)
other_run = File.join(ROOT, "other-run")
FileUtils.mkdir_p(other_run)
File.write(File.join(other_run, "tab-id"), "t1\n")
other = File.join(MAIN, ".agent-packets", "8.md")
File.write(other, File.read(PACKET).sub("issue: 7", "issue: 8").sub(run.to_json, other_run.to_json).sub('#7', '#8'))
[true, false].each do |running|
  reset_herdr(state.merge("running" => running ? ["p1"] : []))
  result = failure("retry-empty", running ? "launch-path" : "launch-record", running ? "worker-running" : "run-unconfirmed")
  assert(result["phase"] == "records" && result["other_issue"] == 8 && result["other_run_dir"] == other_run, "retry shares other issue classification")
  assert(!result.key?("run_dir"), "other issue does not report retry run as the blocking run")
end
File.unlink(other)
reset_herdr(state)
File.binwrite(config_path, config + "\n# changed\n")
File.write(ENV.fetch("FAKE_GIT_LOG"), "")
failure("retry-empty", "clone", "snapshot-mismatch")
trace = git_trace
assert(trace.none? { |a| a.include?(CLONE) }, "retry verifies before clone git")
File.binwrite(config_path, config)
failure("retry-empty", "preflight", "preflight", { "FAKE_CODEX_NO_HELP" => "1" })
# The request changes before the retry. The retry runs the old brief, so it keeps the old digest (#719).
append_request
retry_result = invoke("retry-empty")
retry_run = retry_result.fetch("run_dir")
assert(File.binread(File.join(retry_run, "request.sha256")) == request_record, "retry keeps the digest of the copied brief")
retry_record = JSON.parse(File.read(File.join(retry_run, "launch.json")))
assert(retry_run != run && retry_result["nonce"] != nonce && retry_result["tab_id"] == first["tab_id"], "fresh run in same tab")
assert(retry_record["retry_of"] == run && retry_record["previous_run"] == run && retry_record["round"] == 2, "retry lineage")
assert(retry_record["start_head"] == git(CLONE, "rev-parse", "HEAD"), "retry starts at current clone HEAD")
assert(File.binread(File.join(retry_run, "brief.md")) == File.binread(File.join(run, "brief.md")), "retry brief identical")
assert(File.read(PACKET).include?("run: #{retry_run.to_json}") && !File.read(PACKET).include?("last_run:"), "retry updates existing run")
assert(events.any? { |e| e.first(2) == %w[pane split] }, "retry adds pane")
run_cmd("zsh", File.join(retry_run, "run.zsh"), chdir: ROOT)
observed = JSON.parse(File.read(ENV.fetch("FAKE_CODEX_FILE")))
assert(observed["stdin"].b == File.binread(File.join(run, "brief.md")), "retry executor receives identical brief")
assert(File.read(File.join(retry_run, "done.txt")).include?(retry_result["nonce"]), "retry script uses new nonce")
finish(retry_run, retry_result["nonce"], "")
failure("retry-empty", "launch-record", "not-retryable")
result = failure("collect", "executor-result", "empty-result", {}, [], changed: true)
assert(!result["retryable"] && File.read(PACKET).include?("state: blocked"), "second empty blocks")
failure("retry-empty", "launch-record", "not-retryable")
finish(run, nonce, RESULT)
failure("retry-empty", "launch-record", "not-retryable")
finish(run, nonce, "", 17)
failure("retry-empty", "launch-record", "not-retryable")
finish(run, "wrong", "")
failure("retry-empty", "launch-record", "not-retryable")

# Wait wake-up rechecks done, while definite exit without done records a stop.
finish(run, nonce)
File.unlink(File.join(run, "done.txt"))
assert(invoke("collect", 0, { "FAKE_WAIT_DONE" => run })["status"] == "DONE", "wait wake-up reads done")
wait_event = events.reverse.find { |e| e.first(2) == %w[pane wait-output] }
assert(wait_event == ["pane", "wait-output", "p1", "--match", "CODEX-WORKER-DONE-#{nonce}", "--timeout", "300000"], "wait argv")
["", "CODEX-WORKER-DONE-#{nonce} exit=0"].each do |partial|
  finish(run, nonce)
  File.write(File.join(run, "done.txt"), partial)
  assert(invoke("collect", 0, { "FAKE_WAIT_DONE" => run })["status"] == "DONE", "partial done waits for newline")
end
finish(run, nonce)
File.unlink(File.join(run, "done.txt"))
failure("collect", "executor-exit", "executor-exit", {}, [], changed: true)

# Advance fake time by actual requested sleeps, so a missing backoff cannot pass.
clock = File.join(ROOT, "clock.rb")
File.write(clock, <<~'CODE')
  module FastClock
    def clock_gettime(clock, *args)
      return super unless clock == Process::CLOCK_MONOTONIC
      @ticks ||= 0.0
      @ticks += 0.01
    end
    def advance(seconds)
      @ticks = (@ticks || 0.0) + seconds
    end
  end
  Process.singleton_class.prepend(FastClock)
  module FastSleep
    def sleep(seconds)
      Process.advance(seconds)
      if ENV["FAKE_SLEEP_DONE"]
        record = JSON.parse(File.read(File.join(ENV.fetch("FAKE_SLEEP_DONE"), "launch.json")))
        File.write(File.join(ENV.fetch("FAKE_SLEEP_DONE"), "done.txt"), "CODEX-WORKER-DONE-#{record.fetch('nonce')} exit=0\n")
      end
      File.open(ENV.fetch("FAKE_SLEEP_LOG"), "a") { |f| f.puts seconds } if ENV["FAKE_SLEEP_LOG"]
      0
    end
  end
  Object.prepend(FastSleep)
CODE
finish(run, nonce)
File.unlink(File.join(run, "done.txt"))
result = invoke("collect", 0, { "RUBYOPT" => "--disable-gems -r#{clock}", "FAKE_SLEEP_DONE" => run })
assert(result["status"] == "DONE", "exit observation allows done publication before stopping")
state = JSON.parse(File.read(ENV.fetch("FAKE_HERDR_FILE")))
state["running"] = ["p1"]
reset_herdr(state)
[{}, { "FAKE_HERDR_FAIL" => "pane process-info" }, { "FAKE_HERDR_BAD" => "pane process-info" },
 { "FAKE_HERDR_FAIL_ALL" => "1" }].each do |env|
  finish(run, nonce)
  File.unlink(File.join(run, "done.txt"))
  before = File.binread(PACKET)
  reset_herdr(state)
  sleep_log = File.join(ROOT, "sleep.log")
  File.write(sleep_log, "")
  result = invoke("collect", 3, { "RUBYOPT" => "--disable-gems -r#{clock}", "FAKE_SLEEP_LOG" => sleep_log }.merge(env), ["--wait-minutes", "1"])
  assert(result["status"] == "RUNNING" && result["elapsed_minutes"] >= 1 && result["pane_id"] == "p1", "running cap")
  assert(!result["packet"]["written"] && File.binread(PACKET) == before, "running retains packet")
  assert(!result.key?("blocked_at"), "RUNNING has no blocked_at")
  %w[wait-output process-info].each do |verb|
    calls = events.count { |e| e.first(2) == ["pane", verb] }
    assert((1..4).cover?(calls), "at most four #{verb} calls per minute even on immediate failure: #{calls}")
  end
  assert(File.readlines(sleep_log).map(&:to_f).sum > 59, "waiting uses sleep rather than spinning")
end
assert(events.none? { |e| %w[close kill].include?(e[1]) }, "never closes or kills")
# clone の状態 (#718)。collect は止まらずに転記し、clone の項目で、未 commit の数と HEAD が branch を指すかを返す。
# 各 case は新しい clone で起動し、worker の commit の後に手を加える。
clone_case = lambda do |label, expected, work|
  FileUtils.rm_rf(CLONE)
  reset_packet
  reset_herdr
  started = launch(0, {}, ["--branch", "feat/7-test"])
  git(CLONE, "commit", "--allow-empty", "-qm", "implementation")
  work.call
  finish(started.fetch("run_dir"), started.fetch("nonce"))
  result = invoke("collect")
  assert(result["status"] == "DONE" && result["clone"] == expected, "#{label}: #{result['clone'].inspect} #{result['reason_code']}")
  assert(result["head_oid"] == git(CLONE, "rev-parse", "HEAD"), "#{label}: head_oid is the clone HEAD")
  assert(File.read(File.join(started.fetch("run_dir"), "collected-head")) == result["head_oid"] + "\n", "#{label}: collect records the HEAD")
  assert(File.read(PACKET).include?(RESULT), "#{label}: the result is transcribed")
  result
end
counts = ->(on, staged, unstaged, untracked) { { "head_on_branch" => on, "staged" => staged, "unstaged" => unstaged, "untracked" => untracked } }
write = ->(name, text) { File.write(File.join(CLONE, name), text) }
rebase_conflict = lambda do
  write.call("base.txt", "worker\n")
  git(CLONE, "commit", "-qam", "worker change")
  git(CLONE, "switch", "-qc", "side", BASE)
  write.call("base.txt", "side\n")
  git(CLONE, "commit", "-qam", "side change")
  git(CLONE, "switch", "-q", "feat/7-test")
  _out, status = Open3.capture2e(REAL_GIT, "-C", CLONE, "rebase", "-q", "side")
  assert(!status.success? && File.exist?(File.join(CLONE, ".git/REBASE_HEAD")), "fixture: the last commit conflicts")
  write.call("base.txt", "resolved\n")
  git(CLONE, "add", "base.txt")
end
clone_case.call("C1 clean", counts.call(true, 0, 0, 0), -> {})
clone_case.call("C12 staged", counts.call(true, 1, 0, 0), -> { write.call("new.txt", "new\n"); git(CLONE, "add", "new.txt") })
clone_case.call("C13 unstaged", counts.call(true, 0, 1, 0), -> { write.call("base.txt", "changed\n") })
clone_case.call("C14 untracked", counts.call(true, 0, 0, 1), -> { write.call("left.txt", "left\n") })
clone_case.call("C15 three", counts.call(true, 1, 1, 1), lambda {
  write.call("new.txt", "new\n")
  git(CLONE, "add", "new.txt")
  write.call("base.txt", "changed\n")
  write.call("left.txt", "left\n")
})
clone_case.call("same file staged and unstaged", counts.call(true, 1, 1, 0), lambda {
  write.call("base.txt", "staged\n")
  git(CLONE, "add", "base.txt")
  write.call("base.txt", "unstaged\n")
})
clone_case.call("C16 ignored", counts.call(true, 0, 0, 0), lambda {
  write.call(".gitignore", "*.out\n")
  git(CLONE, "add", ".gitignore")
  git(CLONE, "commit", "-qm", "ignore")
  write.call("test.out", "generated\n")
})
clone_case.call("C17 rename", counts.call(true, 1, 0, 0), -> { git(CLONE, "mv", "base.txt", "moved.txt") })
clone_case.call("C18 staged deletion", counts.call(true, 1, 0, 0), -> { git(CLONE, "rm", "-q", "base.txt") })
clone_case.call("C19 unstaged deletion", counts.call(true, 0, 1, 0), -> { File.unlink(File.join(CLONE, "base.txt")) })
clone_case.call("C20 names", counts.call(true, 0, 0, 3), lambda {
  write.call("with space.txt", "a\n")
  write.call("with\nnewline.txt", "b\n")
  write.call("名前.txt", "c\n")
})
clone_case.call("C21 empty directory", counts.call(true, 0, 0, 0), -> { Dir.mkdir(File.join(CLONE, "empty-dir")) })
clone_case.call("C9 detached HEAD", counts.call(false, 0, 0, 0), lambda {
  git(CLONE, "switch", "-q", "--detach")
  git(CLONE, "commit", "--allow-empty", "-qm", "detached")
})
clone_case.call("C10 other branch", counts.call(false, 0, 0, 0), lambda {
  git(CLONE, "switch", "-qc", "other")
  git(CLONE, "commit", "--allow-empty", "-qm", "other")
})
clone_case.call("C11 back to the branch", counts.call(true, 0, 0, 0), lambda {
  git(CLONE, "switch", "-qc", "other")
  git(CLONE, "commit", "--allow-empty", "-qm", "other")
  git(CLONE, "switch", "-q", "feat/7-test")
})
clone_case.call("C2 finished rebase", counts.call(true, 0, 0, 0), lambda {
  rebase_conflict.call
  out, status = Open3.capture2e({ "GIT_EDITOR" => "true" }, REAL_GIT, "-C", CLONE, "rebase", "--continue")
  assert(status.success? && File.exist?(File.join(CLONE, ".git/REBASE_HEAD")), "fixture: the finished rebase leaves REBASE_HEAD: #{out}")
})
clone_case.call("C6 rebase --quit", counts.call(false, 0, 0, 0), lambda {
  rebase_conflict.call
  git(CLONE, "commit", "-qm", "half")
  git(CLONE, "rebase", "--quit")
})
puts "ok: codex-worker collect/retry self-test (#{$count} checks)"
