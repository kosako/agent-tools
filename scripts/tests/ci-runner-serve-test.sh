#!/bin/sh
# personal-ci-runner の serve (#803 の PR 2) の self-test。serve が起こす子 (once と cleanup) を、偽の子に差し替えて流す。
# 偽の子は、計画の file のとおりに動いて終わり、起動・TERM・終わりを時刻つきで events.log に書く。serve の間と期限の定数は、
# load して短くする (子の process ではなく、serve の process の中の値なので効く)。本物の子 (once と cleanup) を起こす経路と、
# PR 1 の不変条件の検査は、ci-runner-test.sh の serve の case が見る。実物の GitHub・docker・HOME には触れない。
# 子を起こすまでの間隔は、起動の遅れを含めないように serve の中で記録した時刻で測る。
# 引数で本体の source を差し替えられる (変異での確認用): <personal-ci-runner.rb>
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src=${1:-"$repo_root/shared/scripts/personal-ci-runner.rb"}
[ -f "$src" ] || fail "missing $src"
real_ruby=$(ruby -rrbconfig -e 'print RbConfig.ruby')

tmp=$(mktemp -d)
# serve の引数には一時 directory がない。wait するまで PID を保持する (S22 では 2 つ)。
bg=
bg_first=
cleanup_test() {
  test_status=$?
  set +e
  for pid in "$bg" "$bg_first"; do
    [ -n "$pid" ] || continue
    # serve が子に TERM を送って回収するまで最大 5 秒待つ。
    if kill -TERM "$pid" 2>/dev/null; then
      retries=50
      while kill -0 "$pid" 2>/dev/null; do
        if [ "$retries" -eq 0 ]; then
          kill -KILL "$pid" 2>/dev/null
          break
        fi
        sleep 0.1
        retries=$((retries - 1))
      done
    fi
    wait "$pid" 2>/dev/null
  done
  pkill -KILL -f -- "$tmp/" 2>/dev/null
  chmod -R u+rwx "$tmp" 2>/dev/null
  rm -rf "$tmp"
  exit "$test_status"
}
trap cleanup_test EXIT
mkdir -m 700 "$tmp/conf" "$tmp/stub" "$tmp/home"
conf="$tmp/conf/ci-runner.json"
state="$tmp/state"
image="ghcr.io/actions/actions-runner@sha256:$(printf '%064d' 0 | tr 0 a)"

# ---- 偽の子 ------------------------------------------------------------------------------------------------------
# serve が `<ruby> <偽の子> once <repo>` か `<ruby> <偽の子> cleanup` で起こす。key は repo の / を _ にしたもの (cleanup は
# cleanup)。plan-<key> の行が、起動の回ごとの「秒 動き」(最後の行を繰り返す):
#   動き: <数> = その秒の後に、その exit code で終わる / kill = 自分に KILL を送る / ignore-term = TERM を無視して、秒の後に exit 0
# TERM と INT を受けたら (ignore-term でなければ) TERM と書いて exit 1 で終わる (once と同じく signal で止まる形)。
# stdout と stderr に 1 行ずつ出す (serve の出力に届くかを見る)。
cat > "$tmp/stub/child" <<'EOF'
dir = ENV.fetch("STUB_DIR")
kind = ARGV[0]
key = kind == "cleanup" ? "cleanup" : ARGV.fetch(1).tr("/", "_")
mono = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
log = ->(text) { File.open(File.join(dir, "events.log"), "a") { |f| f.puts("#{mono.call} #{Process.pid} #{key} #{text}") } }
count_file = File.join(dir, "count-#{key}")
n = File.exist?(count_file) ? File.read(count_file).to_i : 0
File.write(count_file, (n + 1).to_s)
delay_file = File.join(dir, "delay-#{key}-#{n}")
sleep File.read(delay_file).to_f if File.exist?(delay_file)
plan_file = File.join(dir, "plan-#{key}")
lines = File.exist?(plan_file) ? File.readlines(plan_file, chomp: true) : ["0.05 0"]
seconds, action = lines[[n, lines.length - 1].min].split(" ", 2)
if action == "ignore-term"
  %w[TERM INT].each { |s| trap(s) { log.call("TERM-IGNORED") } }
else
  %w[TERM INT].each { |s| trap(s) { log.call("TERM"); exit 1 } }
end
log.call("START")
begin
  $stdout.puts "stub-out #{key}"
  $stdout.flush
  warn "stub-err #{key}"
rescue IOError, SystemCallError
  nil # stdout が閉じている case
end
sleep seconds.to_f
case action
when "kill"
  log.call("KILL-SELF")
  Process.kill("KILL", Process.pid)
when "ignore-term"
  log.call("EXIT 0")
  exit 0
else
  log.call("EXIT #{action}")
  exit Integer(action, 10)
end
EOF

write_conf() { # 残り=repos
  ruby -rjson -e 'File.write(ARGV[0], JSON.generate("docker_context" => "colima-ci", "image" => ARGV[1], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ARGV[2..-1]))' -- "$conf" "$image" "$@"
  chmod 600 "$conf"
}
reset() { # 残り=repos
  pkill -KILL -f -- "$tmp/stub/child" 2>/dev/null || true
  rm -rf "$state" "$tmp/stub/events.log" "$tmp/stub/parent.log" "$tmp/stub/spawned.log" \
    "$tmp/stub"/plan-* "$tmp/stub"/count-* "$tmp/stub"/delay-* "$tmp/out" "$tmp/err"
  write_conf "$@"
  extra=
}
plan() { # $1=key  残り=行
  key=$1
  shift
  printf '%s\n' "$@" > "$tmp/stub/plan-$key"
}
# serve を短い定数で起こす。extra は serve の process の中で評価する Ruby (helper の差し替え用)
serve_main='load ARGV.shift
{ SERVE_TICK_SECONDS: 0.05, SERVE_GAP_SECONDS: 2, SERVE_QUICK_SECONDS: 1, SERVE_BACKOFF_SECONDS: 1, SERVE_BACKOFF_MAX_SECONDS: 4,
  SERVE_CONFIG_RETRY_SECONDS: 3, SERVE_BUSY_RETRY_SECONDS: 0.5, SERVE_CLEANUP_SECONDS: 3, SERVE_STOP_SECONDS: 3 }.each do |k, v|
  CiRunner.send(:remove_const, k)
  CiRunner.const_set(k, v)
end
stub = ENV.fetch("STUB_CHILD")
CiRunner.define_singleton_method(:serve_child_command) { |*a| [RbConfig.ruby, stub, *a] }
eval(ENV.fetch("SERVE_EXTRA"))
# 子の START/EXIT は exec と scheduling の遅れを含む。serve が使った時刻を親側で記録する。
trace_file = File.join(ENV.fetch("STUB_DIR"), "parent.log")
trace = ->(repo, event, *values) { File.open(trace_file, "a") { |f| f.puts(([repo, event] + values).join(" ")) } }
original_now = CiRunner.method(:now)
original_run = CiRunner.method(:run_serve)
CiRunner.define_singleton_method(:run_serve) do |repos, output|
  delay = ENV["CI_RUNNER_TEST_DELAY_SERVE"].to_s
  sleep Float(delay) unless delay.empty?
  trace.call("serve", "LOOP", original_now.call)
  original_run.call(repos, output)
end
record_finish = false
finished_at = nil
CiRunner.define_singleton_method(:now) do
  value = original_now.call
  finished_at ||= value if record_finish
  value
end
original_spawn = CiRunner.method(:spawn_serve_child)
CiRunner.define_singleton_method(:spawn_serve_child) do |children, child, output|
  trace.call("cleanup", "ATTEMPT", original_now.call) if child[:kind] == :cleanup
  started = original_spawn.call(children, child, output)
  trace.call(child[:repo].tr("/", "_"), "START", children.values.last[:started]) if started && child[:repo]
  started
end
original_finished = CiRunner.method(:once_finished)
CiRunner.define_singleton_method(:once_finished) do |slot, child, status, output|
  finished_at = nil
  record_finish = true
  begin
    original_finished.call(slot, child, status, output)
  ensure
    record_finish = false
  end
  trace.call(child[:repo].tr("/", "_"), "NEXT", finished_at, slot[:next_at])
end
# SERVE_BROKEN_OUT があれば、書くと IOError になる出力を渡す (serve が書けなくても止める処理を続けるかを見る)
out = $stdout
unless ENV["SERVE_BROKEN_OUT"].to_s.empty?
  out = Object.new
  def out.puts(*)
    File.write(ENV.fetch("SERVE_BROKEN_OUT"), "") # 書こうとした印
    raise IOError, "closed stream"
  end
  def out.flush; end
end
exit CiRunner.main(ARGV, out: out)'
start_serve() { # 残り=serve の引数 (既定は serve)
  [ "$#" -gt 0 ] || set -- serve
  env PATH="$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
    GH_REPO= GH_HOST= STUB_DIR="$tmp/stub" STUB_CHILD="$tmp/stub/child" SERVE_EXTRA="${extra:-}" \
    "$real_ruby" -e "$serve_main" -- "$src" "$@" > "$tmp/out" 2> "$tmp/err" < /dev/null &
  bg=$!
}
# serve が戻るのを、最大 20 秒待つ ($1=case)。戻らなければ KILL して、その case で落とす (待ち続けて時間切れにしない)。
# 終わった子は wait するまで zombie で残るので、kill -0 でなく ps の状態で見る
running() {
  st=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
  case $st in Z*) return 1 ;; esac
  return 0
}
wait_bg() {
  i=0
  while running "$bg"; do
    i=$((i + 1))
    if [ "$i" -ge 400 ]; then
      kill -KILL "$bg" 2>/dev/null || true
      wait "$bg" 2>/dev/null || true
      bg=
      fail "${1:-serve}: serve did not return within 20 seconds"
    fi
    sleep 0.05
  done
  rc=0
  wait "$bg" || rc=$?
  bg=
}
mono() { ruby -e 'print Process.clock_gettime(Process::CLOCK_MONOTONIC)'; }
count() { # $1=key  $2=語 (START・EXIT・TERM など)。events.log の行の数
  if [ -f "$tmp/stub/events.log" ]; then grep -c -e " $1 $2" "$tmp/stub/events.log" || true; else echo 0; fi
}
wait_count() { # $1=key  $2=語  $3=数  $4=case。数に届くまで待つ (最大 30 秒)
  i=0
  until [ "$(count "$1" "$2")" -ge "$3" ]; do
    i=$((i + 1))
    [ "$i" -lt 600 ] || fail "$4: $1 did not reach $3 x $2 (the case did not reach its target state): $(cat "$tmp/stub/events.log" 2>/dev/null | tr '\n' ';')"
    sleep 0.05
  done
}
# cleanup を起こそうとした時刻の差。初回は loop に入ってから、再試行は前の試行から測る。
cleanup_gap() { # $1=試行の回数 (1 から)
  ruby -e '
    n = ARGV[1].to_i
    rows = File.readlines(ARGV[0]).map(&:split)
    loop_start = rows.find { |key, event, _| key == "serve" && event == "LOOP" }
    attempts = rows.select { |key, event, _| key == "cleanup" && event == "ATTEMPT" }
    previous = n == 1 ? loop_start : attempts[n - 2]
    abort "missing cleanup timing for attempt #{n}" unless previous && attempts[n - 1]
    print Float(attempts[n - 1][2]) - Float(previous[2])
  ' -- "$tmp/stub/parent.log" "$1"
}
gap_start_start() { # $1=key  $2=n (1 から)。親が保存した n 回目と n+1 回目の起動の間の秒
  ruby -e '
    key, n = ARGV[1], ARGV[2].to_i
    starts = File.readlines(ARGV[0]).map(&:split).select { |k, event, _| k == key && event == "START" }.map { |e| e[2].to_f }
    abort "no data" unless starts[n]
    printf("%.2f", starts[n] - starts[n - 1])
  ' -- "$tmp/stub/parent.log" "$1" "$2"
}
scheduled_interval() { # $1=key  $2=n (1 から)  $3=START または NEXT。親の次回予定までの秒
  ruby -e '
    key, n, basis = ARGV[1], ARGV[2].to_i, ARGV[3]
    rows = File.readlines(ARGV[0]).map(&:split).select { |row| row[0] == key }
    next_at = rows.select { |row| row[1] == "NEXT" }[n - 1]
    source = rows.select { |row| row[1] == basis }[n - 1]
    abort "no data" unless next_at && source
    printf("%.2f", next_at[3].to_f - source[2].to_f)
  ' -- "$tmp/stub/parent.log" "$1" "$2" "$3"
}
# key の n 回目の終わりから n+1 回目の起動までの秒を、親が保存した時刻で測る (once_finished の時刻と、serve が起動に使った
# 時刻)。次の子が START を書くまでの遅れを含めず、serve が予定どおりに起こしたかを見る。
gap_finish_start() { # $1=key  $2=n (1 から)
  ruby -e '
    key, n = ARGV[1], ARGV[2].to_i
    rows = File.readlines(ARGV[0]).map(&:split).select { |row| row[0] == key }
    finished = rows.select { |row| row[1] == "NEXT" }[n - 1]
    started = rows.select { |row| row[1] == "START" }[n]
    abort "no data" unless finished && started
    printf("%.2f", started[2].to_f - finished[2].to_f)
  ' -- "$tmp/stub/parent.log" "$1" "$2"
}
between() { # $1=値  $2=下限  $3=上限  $4=説明
  ruby -e 'v, lo, hi = ARGV[0..2].map(&:to_f); abort "#{ARGV[3]}: #{v} is not in [#{lo}, #{hi})" unless v >= lo && v < hi' -- "$1" "$2" "$3" "$4" ||
    fail "$4"
}
stop_serve() { # $1=case。TERM を送り、戻るまで待つ。exit を rc に、TERM の時刻を sent に残す
  sent=$(mono)
  kill -TERM "$bg"
  wait_bg "$1"
}
took_since() { # $1=始めの時刻
  ruby -e 'printf("%.2f", Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f)' -- "$1"
}
out_has() { # $1=語  $2=case
  grep -F -e "$1" "$tmp/out" >/dev/null || fail "$2: '$1' is not in the serve output: $(cat "$tmp/out")"
}
no_stub_left() { # $1=case
  i=0
  while pgrep -f -- "$tmp/stub/child" >/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 60 ] || fail "$1: stub children are left"
    sleep 0.05
  done
}

# ---- 起動と止め方 ------------------------------------------------------------------------------------------------
# S12・S18・S29・S30: 最初に cleanup を起こし、repo ごとに once を 1 つ。TERM で子に TERM を送り、全部終われば exit 0。子の出力は
# serve の出力に届く。serve は state に lock の file だけを書き、記録に触れない
reset kosako/a
plan kosako_a "300 0"
plan cleanup "0.05 0"
mkdir -m 700 "$state"
printf '{"repo":"kosako/a","name":"agent-tools-ci-0000000000000009","container":"agent-tools-ci-0000000000000009","created_at":1}' > "$state/agent-tools-ci-0000000000000009.json"
chmod 600 "$state/agent-tools-ci-0000000000000009.json"
before=$(shasum -a 256 "$state/agent-tools-ci-0000000000000009.json")
[ -z "${CI_RUNNER_TEST_DELAY_S12:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S12" > "$tmp/stub/delay-cleanup-0"
start_serve
wait_count kosako_a START 1 S12
wait_count cleanup EXIT 1 S12
first_gap=$(cleanup_gap 1)
between "$first_gap" 0 0.6 "S12: serve must attempt the first cleanup as soon as the loop starts"
stop_serve S18
[ "$rc" -eq 0 ] || fail "S18: expected exit 0, got $rc ($(cat "$tmp/out"))"
between "$(took_since "$sent")" 0 2 "S18: serve must return as soon as the children end"
[ "$(count kosako_a TERM)" -eq 1 ] || fail "S18: the once child must get TERM"
[ "$(count kosako_a START)" -eq 1 ] || fail "S12: one once per repo"
out_has "stub-out kosako_a" S29
grep -F -e "stub-err kosako_a" "$tmp/err" >/dev/null || fail "S29: the child stderr must reach the serve stderr"
[ "$(shasum -a 256 "$state/agent-tools-ci-0000000000000009.json")" = "$before" ] || fail "S30: serve must not touch the records"
[ "$(ls "$state" | sort | tr '\n' ' ')" = "agent-tools-ci-0000000000000009.json lock-serve " ] ||
  fail "S30: serve may write only its lock: $(ls "$state" | tr '\n' ' ')"
no_stub_left S18

# S13・S11: cleanup は重ねない (前のものが 10 分の間を過ぎても動いていれば、終わってから次を起こす)。exit 1 は出して続ける
reset kosako/a
plan kosako_a "300 0"
plan cleanup "4 1" "0.05 0"
start_serve
wait_count cleanup START 2 S13
stop_serve S13
ruby -e '
  ev = File.readlines(ARGV[0]).map(&:split).select { |_, _, k, _| k == "cleanup" }
  first_exit = ev.find { |e| e[3] == "EXIT" }
  second_start = ev.select { |e| e[3] == "START" }[1]
  first_start = ev.find { |e| e[3] == "START" }
  abort "S13: the first cleanup did not outlive the interval (the case did not reach its target state)" unless first_start && first_exit && first_exit[0].to_f - first_start[0].to_f >= 3
  abort "S13: the second cleanup started before the first ended" unless first_exit && second_start && second_start[0].to_f >= first_exit[0].to_f
' -- "$tmp/stub/events.log" || fail "S13: cleanup must not overlap"
out_has "cleanup が exit 1 で終わりました" S11
[ "$(count kosako_a START)" -eq 1 ] || fail "S11: a failed cleanup must not disturb the once"

# ---- 間の表 ------------------------------------------------------------------------------------------------------
# S02: exit 0 で QUICK (1 秒) 以上動いた -> 前の起動から GAP (2 秒) で次を起こす (終わりからさらに待たない)
reset kosako/a
plan kosako_a "1.5 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S02:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S02" > "$tmp/stub/delay-kosako_a-0"
start_serve
wait_count kosako_a START 3 S02
stop_serve S02
between "$(scheduled_interval kosako_a 1 START)" 1.99 2.01 "S02: the next once is scheduled GAP seconds after the previous start"
between "$(scheduled_interval kosako_a 2 START)" 1.99 2.01 "S02: the third once is scheduled GAP seconds after the previous start"
between "$(gap_start_start kosako_a 1)" 1.9 2.6 "S02: the next once starts GAP seconds after the previous start"
between "$(gap_finish_start kosako_a 2)" 0 1 "S02: no extra wait after a long enough exit 0"

# S01: exit 0 でも QUICK より短い -> 失敗と同じ倍の間 (1・2 秒)
reset kosako/a
plan kosako_a "0.1 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S01:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S01" > "$tmp/stub/delay-kosako_a-1"
start_serve
wait_count kosako_a START 3 S01
stop_serve S01
between "$(scheduled_interval kosako_a 1 NEXT)" 0.99 1.01 "S01: a quick exit 0 waits like a failure"
between "$(scheduled_interval kosako_a 2 NEXT)" 1.99 2.01 "S01: the wait doubles"
between "$(gap_finish_start kosako_a 1)" 0.99 1.6 "S01: the next once starts when the wait ends"
between "$(gap_finish_start kosako_a 2)" 1.99 2.6 "S01: the third once starts when the doubled wait ends"

# S03・S08・S09: exit 1 は倍 (1・2・4)、上限 4 秒、20 秒以上でない exit 0 では戻さない。長い exit 0 で 0 に戻す
reset kosako/a
plan kosako_a "0.1 1" "0.1 1" "0.1 1" "0.1 1" "1.5 0" "0.1 1" "300 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S03:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S03" > "$tmp/stub/delay-kosako_a-1"
start_serve
wait_count kosako_a START 7 S03
stop_serve S03
between "$(scheduled_interval kosako_a 1 NEXT)" 0.99 1.01 "S03: first failure wait"
between "$(scheduled_interval kosako_a 2 NEXT)" 1.99 2.01 "S03: the wait doubles"
between "$(scheduled_interval kosako_a 3 NEXT)" 3.99 4.01 "S03: the wait doubles again"
between "$(scheduled_interval kosako_a 4 NEXT)" 3.99 4.01 "S08: the wait is capped"
between "$(scheduled_interval kosako_a 6 NEXT)" 0.99 1.01 "S09: a long exit 0 resets the failures"
between "$(gap_finish_start kosako_a 1)" 0.99 1.6 "S03: the second once starts when the first wait ends"
between "$(gap_finish_start kosako_a 2)" 1.99 2.6 "S03: the third once starts when the doubled wait ends"
between "$(gap_finish_start kosako_a 3)" 3.99 4.6 "S03: the fourth once starts when the wait ends"
between "$(gap_finish_start kosako_a 4)" 3.99 4.6 "S08: the fifth once starts when the capped wait ends"
between "$(gap_finish_start kosako_a 6)" 0.99 1.6 "S09: the seventh once starts when the reset wait ends"
out_has "once が exit 1 で終わりました" S03

# S04: signal で終わった子は失敗 (exitstatus の nil を exit 0 と読まない)。QUICK より長く動かし、exit 0 なら待たない形にする
reset kosako/a
plan kosako_a "1.5 kill" "300 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S04:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S04" > "$tmp/stub/delay-kosako_a-1"
start_serve
wait_count kosako_a START 2 S04
stop_serve S04
between "$(scheduled_interval kosako_a 1 NEXT)" 0.99 1.01 "S04: a signaled child is a failure"
between "$(gap_finish_start kosako_a 1)" 0.99 1.6 "S04: the next once starts when the wait ends"
out_has "once が signal (KILL) で終わりました" S04

# S05: 表に無い code (exit 4) は失敗
reset kosako/a
plan kosako_a "1.5 4" "300 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S05:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S05" > "$tmp/stub/delay-kosako_a-1"
start_serve
wait_count kosako_a START 2 S05
stop_serve S05
between "$(scheduled_interval kosako_a 1 NEXT)" 0.99 1.01 "S05: an unknown code is a failure"
between "$(gap_finish_start kosako_a 1)" 0.99 1.6 "S05: the next once starts when the wait ends"

# S06: exit 2 は 3 秒 (CONFIG_RETRY) の後に起こし直す。倍にしない。repo は外さない
reset kosako/a
plan kosako_a "0.1 2" "0.1 2" "300 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S06:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S06" > "$tmp/stub/delay-kosako_a-1"
start_serve
wait_count kosako_a START 3 S06
stop_serve S06
between "$(scheduled_interval kosako_a 1 NEXT)" 2.99 3.01 "S06: exit 2 waits CONFIG_RETRY"
between "$(scheduled_interval kosako_a 2 NEXT)" 2.99 3.01 "S06: exit 2 does not double"
between "$(gap_finish_start kosako_a 1)" 2.99 3.6 "S06: the second once starts when CONFIG_RETRY ends"
between "$(gap_finish_start kosako_a 2)" 2.99 3.6 "S06: the third once starts when CONFIG_RETRY ends"

# S07: exit 3 は 0.5 秒 (BUSY_RETRY)。失敗の倍を使わない
reset kosako/a
plan kosako_a "0.1 3" "0.1 3" "300 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_S07:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_S07" > "$tmp/stub/delay-kosako_a-1"
start_serve
wait_count kosako_a START 3 S07
stop_serve S07
between "$(scheduled_interval kosako_a 1 NEXT)" 0.49 0.51 "S07: exit 3 waits BUSY_RETRY"
between "$(scheduled_interval kosako_a 2 NEXT)" 0.49 0.51 "S07: exit 3 does not double"

# S10: 子を起こせない -> 失敗の間を空けて起こし直し、serve は落ちない。ほかの repo は動く
reset kosako/a kosako/b
plan kosako_a "300 0"
plan cleanup "0.05 0"
extra='CiRunner.define_singleton_method(:serve_child_command) { |*a| a.include?("kosako/b") ? [File.join(ENV.fetch("STUB_DIR"), "missing")] : [RbConfig.ruby, ENV.fetch("STUB_CHILD"), *a] }'
start_serve
wait_count kosako_a START 1 S10
i=0
until [ "$(grep -c 'kosako/b の once を起こせませんでした' "$tmp/out" || true)" -ge 2 ]; do
  i=$((i + 1))
  [ "$i" -lt 200 ] || fail "S10: the failed start must be retried: $(cat "$tmp/out")"
  sleep 0.05
done
kill -0 "$bg" 2>/dev/null || fail "S10: serve must keep running"
stop_serve S10
[ "$rc" -eq 0 ] || fail "S10: expected exit 0, got $rc"
out_has "Errno::ENOENT" S10

# 出力: serve の出力に書けなくても (IOError)、止める処理を続けて exit 0 で戻る
reset kosako/a
plan kosako_a "300 0"
plan cleanup "0.05 0"
env HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" GH_REPO= GH_HOST= \
  STUB_DIR="$tmp/stub" STUB_CHILD="$tmp/stub/child" SERVE_EXTRA= SERVE_BROKEN_OUT="$tmp/stub/broken-out" \
  "$real_ruby" -e "$serve_main" -- "$src" serve > "$tmp/out" 2> "$tmp/err" < /dev/null &
bg=$!
wait_count kosako_a START 1 "broken out"
stop_serve "broken out"
[ "$rc" -eq 0 ] || fail "broken out: serve must keep stopping when it cannot write (exit $rc: $(cat "$tmp/err"))"
[ -e "$tmp/stub/broken-out" ] || fail "broken out: serve did not try to write (the case did not reach its target state)"
[ "$(count kosako_a TERM)" -eq 1 ] || fail "broken out: the once child must get TERM"

# S10b: cleanup を起こせない -> 失敗の間の初め (1 秒) で起こし直す (cleanup の間の 3 秒を待たない)。最初の 2 回だけ失敗させる
reset kosako/a
plan kosako_a "300 0"
plan cleanup "0.05 0"
extra='fails = 0
CiRunner.define_singleton_method(:serve_child_command) do |*a|
  if a == ["cleanup"] && fails < 2
    fails += 1
    [File.join(ENV.fetch("STUB_DIR"), "missing")]
  else
    [RbConfig.ruby, ENV.fetch("STUB_CHILD"), *a]
  end
end'
start_serve
wait_count cleanup START 1 S10b
stop_serve S10b
[ "$(grep -c 'cleanup を起こせませんでした' "$tmp/out" || true)" -eq 2 ] ||
  fail "S10b: the cleanup start must fail twice (the case did not reach its target state): $(cat "$tmp/out")"
between "$(cleanup_gap 2)" 0.99 1.6 "S10b: retry cleanup one second after the first failure"
between "$(cleanup_gap 3)" 0.99 1.6 "S10b: retry cleanup one second after the second failure"

# ---- signal の時機 -------------------------------------------------------------------------------------------------
# S14・S15: 子を起こした直後に signal -> その子にも TERM が届く (届かなければ 300 秒の子が残り、期限で exit 1 になる)。
# signal を確かめた後は、次の repo の子を起こさない。起こそうとした子は、serve の側で spawned.log に記録する (TERM が早く届くと、
# 偽の子は自分の記録を書く前に終わるため)
reset kosako/a kosako/b
plan kosako_a "300 0"
plan kosako_b "300 0"
plan cleanup "300 0"
extra='original = CiRunner.method(:spawn_serve_child)
CiRunner.define_singleton_method(:spawn_serve_child) do |children, child, out|
  File.open(File.join(ENV.fetch("STUB_DIR"), "spawned.log"), "a") { |f| f.puts(child[:repo] || "cleanup") }
  ok = original.call(children, child, out)
  if child[:repo] == "kosako/a"
    Process.kill("TERM", Process.pid)
    sleep 0.3 # trap の handler が走るのを待つ
  end
  ok
end'
start_serve
wait_bg S15
[ "$rc" -eq 0 ] || fail "S15: the child started just before the signal must get TERM and end (exit $rc: $(cat "$tmp/out"))"
grep -qx kosako/a "$tmp/stub/spawned.log" || fail "S15: the first once was not started (the case did not reach its target state)"
! grep -qx kosako/b "$tmp/stub/spawned.log" || fail "S14: no child may start after the signal was confirmed"
no_stub_left S15

# S16: 次を起こすまでの待ちの途中で signal -> 待ちを打ち切って戻る。新しい子を起こさない
reset kosako/a
plan kosako_a "0.1 1"
plan cleanup "0.05 0"
extra='CiRunner.send(:remove_const, :SERVE_BACKOFF_SECONDS); CiRunner.const_set(:SERVE_BACKOFF_SECONDS, 30)'
start_serve
wait_count kosako_a EXIT 1 S16
# 既定の間 (1 秒) より長く待つ。間が 30 秒のうちは、次の子は起きない
sleep 1.5
stop_serve S16
[ "$rc" -eq 0 ] || fail "S16: expected exit 0, got $rc"
between "$(took_since "$sent")" 0 1.5 "S16: the wait must be cut by the signal"
[ "$(count kosako_a START)" -eq 1 ] || fail "S16: no child may start after the signal"

# S17: cleanup の子が動いている間の signal -> cleanup にも TERM を送る
reset kosako/a
plan kosako_a "300 0"
plan cleanup "300 0"
start_serve
wait_count cleanup START 1 S17
wait_count kosako_a START 1 S17
stop_serve S17
[ "$rc" -eq 0 ] || fail "S17: expected exit 0, got $rc"
[ "$(count cleanup TERM)" -eq 1 ] || fail "S17: the cleanup child must get TERM"

# S19: 期限 (3 秒) を過ぎても終わらない子 -> repo と種類を出して exit 1。KILL は送らず、子は残る。2 回目の signal で期限を
# 延ばさない
reset kosako/a
plan kosako_a "300 ignore-term"
plan cleanup "0.05 0"
start_serve
wait_count kosako_a START 1 S19
sent=$(mono)
kill -TERM "$bg"
sleep 2
kill -TERM "$bg" 2>/dev/null || true
wait_bg S19
[ "$rc" -eq 1 ] || fail "S19: expected exit 1, got $rc"
between "$(took_since "$sent")" 2.9 4.2 "S19: serve must give up at the deadline from the first signal"
out_has "kosako/a の once (pid" S19
out_has "止めずに残します" S19
pgrep -f -- "$tmp/stub/child" >/dev/null || fail "S19: serve must not KILL the child"
pkill -KILL -f -- "$tmp/stub/child" || true

# X: serve の中の例外 -> 共通の出口で子に TERM を送ってから、exit 1 で戻る
# 例外は、子が START を書いた後に起こす。偽の子は count を書いてから TERM の trap を入れるので、count を見て起こすと、
# 起動の遅い runner では trap の前に TERM が届き、子が TERM を書かずに終わる (#965)。CI_RUNNER_TEST_DELAY_X で count と
# trap の間に待ちを入れると、その形を作れる。
reset kosako/a
plan kosako_a "300 0"
plan cleanup "0.05 0"
[ -z "${CI_RUNNER_TEST_DELAY_X:-}" ] || printf '%s\n' "$CI_RUNNER_TEST_DELAY_X" > "$tmp/stub/delay-kosako_a-0"
extra='calls = 0
events = File.join(ENV.fetch("STUB_DIR"), "events.log")
original = CiRunner.method(:start_due_children)
CiRunner.define_singleton_method(:start_due_children) do |*a|
  calls += 1
  raise "boom" if calls > 3 && File.exist?(events) && File.read(events).include?(" kosako_a START")
  original.call(*a)
end'
start_serve
wait_bg X
[ "$rc" -eq 1 ] || fail "X: expected exit 1, got $rc"
grep -F -e "想定外の失敗で止めました (RuntimeError)" "$tmp/err" >/dev/null || fail "X: unexpected stderr: $(cat "$tmp/err")"
wait_count kosako_a TERM 1 X
no_stub_left X

# ---- lock --------------------------------------------------------------------------------------------------------
# S22: 同じ state の 2 つ目の serve は、子を起こさずに exit 3
reset kosako/a
plan kosako_a "300 0"
plan cleanup "0.05 0"
start_serve
wait_count kosako_a START 1 S22
bg_first=$bg
bg=
out_first=$(cat "$tmp/out")
env HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" GH_REPO= GH_HOST= \
  STUB_DIR="$tmp/stub" STUB_CHILD="$tmp/stub/child" SERVE_EXTRA= "$real_ruby" -e "$serve_main" -- "$src" serve > "$tmp/out2" 2>&1 < /dev/null &
bg=$!
wait_bg S22
[ "$rc" -eq 3 ] || fail "S22: expected exit 3, got $rc ($(cat "$tmp/out2"))"
grep -F -e "同じ state の serve が動いています" "$tmp/out2" >/dev/null || fail "S22: unexpected output: $(cat "$tmp/out2")"
[ "$(count kosako_a START)" -eq 1 ] || fail "S22: the second serve must not start children"
bg=$bg_first
bg_first=
stop_serve S22

# S23: serve を KILL で落とし、子が残ったまま 2 つ目の serve を起こす -> lock を取れる (子は lock を継いでいない)
reset kosako/a
plan kosako_a "300 0"
plan cleanup "0.05 0"
start_serve
wait_count kosako_a START 1 S23
kill -KILL "$bg"
wait "$bg" 2>/dev/null || true
bg=
pgrep -f -- "$tmp/stub/child" >/dev/null || fail "S23: the once child must still be running (the case did not reach its target state)"
start_serve
wait_count kosako_a START 2 S23
grep -F -e "serve: 始めます" "$tmp/out" >/dev/null || fail "S23: the second serve must get the lock: $(cat "$tmp/out")"
stop_serve S23
[ "$rc" -eq 0 ] || fail "S23: expected exit 0, got $rc"
pkill -KILL -f -- "$tmp/stub/child" || true

# lock の file を開けない -> exit 1 (3 と分ける)
reset kosako/a
mkdir -m 700 "$state"
chmod 500 "$state"
start_serve
wait_bg "lock unavailable"
chmod 700 "$state"
[ "$rc" -eq 1 ] || fail "lock unavailable: expected exit 1, got $rc ($(cat "$tmp/out"))"
out_has "lock の file を用意できないので止めます" "lock unavailable"
[ ! -e "$tmp/stub/count-kosako_a" ] && [ ! -e "$tmp/stub/count-cleanup" ] || fail "lock unavailable: no child may start"

# ---- 設定 --------------------------------------------------------------------------------------------------------
# S26: GH_REPO が立っている・設定の誤り -> 子を起こさずに exit 2
reset kosako/a
env HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" GH_REPO=x GH_HOST= \
  STUB_DIR="$tmp/stub" STUB_CHILD="$tmp/stub/child" SERVE_EXTRA= "$real_ruby" -e "$serve_main" -- "$src" serve > "$tmp/out" 2>&1 < /dev/null &
bg=$!
wait_bg "S26 GH_REPO"
[ "$rc" -eq 2 ] || fail "S26 GH_REPO: expected exit 2, got $rc"
ruby -rjson -e 'c = JSON.parse(File.read(ARGV[0])); c.delete("pids"); File.write(ARGV[0], JSON.generate(c))' -- "$conf"
start_serve
wait_bg "S26 config"
[ "$rc" -eq 2 ] || fail "S26 config: expected exit 2, got $rc"
[ ! -e "$tmp/stub/count-kosako_a" ] && [ ! -e "$tmp/stub/count-cleanup" ] || fail "S26: no child may start"
# serve は引数を取らない
reset kosako/a
start_serve serve extra
i=0
while kill -0 "$bg" 2>/dev/null; do
  i=$((i + 1))
  if [ "$i" -ge 100 ]; then
    kill -KILL "$bg" 2>/dev/null || true
    wait "$bg" 2>/dev/null || true
    bg=
    fail "usage: serve extra must exit at once (it kept running)"
  fi
  sleep 0.05
done
wait_bg usage
[ "$rc" -eq 2 ] || fail "usage: serve extra must be exit 2, got $rc"

# S27: 起動の後に repos に足した repo は、起動し直すまで扱わない
reset kosako/a
plan kosako_a "0.3 0"
plan cleanup "0.05 0"
start_serve
wait_count kosako_a START 1 S27
write_conf kosako/a kosako/c
wait_count kosako_a START 3 S27
stop_serve S27
[ ! -e "$tmp/stub/count-kosako_c" ] || fail "S27: a repo added after the start must not be served until a restart"

# 空の repos -> once は起こさず、cleanup だけを続ける
reset
plan cleanup "0.05 0"
start_serve
wait_count cleanup START 2 "empty repos"
stop_serve "empty repos"
[ "$rc" -eq 0 ] || fail "empty repos: expected exit 0, got $rc"
[ -z "$(ls "$tmp/stub" | grep '^count-kosako' || true)" ] || fail "empty repos: no once may start"
out_has "repo 0 個" "empty repos"

echo "ok: ci-runner serve self-test"
