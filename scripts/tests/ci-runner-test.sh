#!/bin/sh
# personal-ci-runner (#803 の PR 1) の self-test。偽の gh と docker を PATH の先頭に置き、本体を本物の Ruby で明示して起動する。
# 偽の gh は tmp の file で返事を切り替え、呼ばれた引数と stdin を記録する。偽の docker は、run の stdin と引数を記録し、
# 動いている間は印の file を置き、stop で止まる。case の ID は Issue #803 の PR 1 の期待値の表 (E01〜E30) と同じ番号。
# 実物の GitHub・docker・HOME には触れない。
# 引数で本体の source を差し替えられる (変異での確認用): <personal-ci-runner.rb>
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src=${1:-"$repo_root/shared/scripts/personal-ci-runner.rb"}
[ -f "$src" ] || fail "missing $src"
real_ruby=$(ruby -rrbconfig -e 'print RbConfig.ruby')
# 本体と偽の command は標準ライブラリだけを使う。各 process の RubyGems 起動を省く。
export RUBYOPT=--disable-gems

tmp=$(mktemp -d)
# once と serve は同時に起動しない。各 PID は wait の直後に消し、再利用された PID に signal を送らない。
bg=
holder=
first=
cleanup_test() {
  test_status=$?
  set +e
  for pid in "$bg" "$holder" "$first"; do
    [ -n "$pid" ] || continue
    # serve が子に TERM を送り、once が一時 directory を使って後片付けする時間を取る。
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
  chmod -R u+rwx "$tmp" 2>/dev/null
  rm -rf "$tmp"
  exit "$test_status"
}
trap cleanup_test EXIT
mkdir -m 700 "$tmp/conf" "$tmp/fake" "$tmp/gh" "$tmp/gh/runners" "$tmp/docker" "$tmp/home"
conf="$tmp/conf/ci-runner.json"
state="$tmp/state"
canary=Q0FOQVJZODAzSklUQ09ORklH
image="ghcr.io/actions/actions-runner@sha256:$(printf '%064d' 0 | tr 0 a)"

# ---- 偽の gh ----------------------------------------------------------------------------------------------------
# 呼び出しごとに結果を指定する (file の中身で選ぶ。無ければ ok):
#   mode-post: ok / fail (500・作られない) / fail-created (500 だが作られる) / hang (作ってから返らない) /
#              late (返らず、止められた後で作られる) / stall (何も作らず、返らない) / notfound (404)
#   post-body: normal / noid / runnerstring / otherid (返事の id が別の既存 runner を指す) / badcfg / bigcfg (pipe の容量を超える長さ)
#   list-lag: 回数。その回数だけ、一覧に agent-tools-ci- の runner を出さない (作った直後の一覧に出るのが遅れる形)
#   mode-list: ok / fail / hang      mode-delete: ok / notfound / notfound-gone / fail
#   list-delay・delete-delay: 一覧・DELETE の前に待つ秒      vis-seq の hang は 90 秒返らない
#   mode-delete の fail-once: 1 回だけ失敗する      ignore-term: TERM を無視する (KILL でだけ止まる)
#   mode-delete の hang-once: 1 回だけ返らない。入った目印に delete-hung を置く (test は時間でなく目印を待つ)
#   vis-seq: 呼び出しごとの公開範囲 (private / public / mixed / garbage / partial / notfound / public-renamed /
#            private-renamed / slow-fail (2 秒待ってから失敗) / fail / hang)。最後の行を繰り返す
#   chmod-state-on-post: POST の後に state の dir を書けなくする (記録を消せない形)
# 入った分岐を、時刻つきで events.log に書く (VIS <結果>・VIS-HANG・POST・POST-MODE <形>・POST-RESPONSE <返す返事の形>・LIST <形>・LIST-HANG・
# LIST-DELAY・LIST-LAG・DELETE <id>・DELETE-DELAY・DELETE-MODE <形>・DELETE-FAILED-ONCE・IGNORE-TERM・VIS-NAME <返事の full_name>)。
# 返らない分岐の印 (VIS-HANG・LIST-HANG) と、1 回だけ失敗する分岐の印 (DELETE-FAILED-ONCE) は、その分岐の中で、待ちに入る・
# 失敗を返す直前に書く。test は、障害を仕掛けた case が、その障害を実際に通ったことを、この記録で確かめる (reached)。
cat > "$tmp/fake/gh" <<EOF
#!$real_ruby
require "json"
dir = $(shq "$tmp/gh")
state = $(shq "$state")
mode = ->(name) { f = File.join(dir, name); File.exist?(f) ? File.read(f).strip : "ok" }
event = ->(text) { File.open(File.join(dir, "events.log"), "a") { |f| f.puts("#{Time.now.to_f} #{text}") } }
if File.exist?(File.join(dir, "ignore-term"))
  trap("TERM") {}
  event.call("IGNORE-TERM")
end
stdin = STDIN.read
File.open(File.join(dir, "argv.log"), "a") { |f| f.puts(JSON.generate(ARGV)) }
File.open(File.join(dir, "stdin.log"), "a") { |f| f.puts(stdin) } unless stdin.empty?
args = ARGV.dup
abort "fake gh: expected api" unless args.shift == "api"
abort "fake gh: expected --hostname github.com" unless args.shift(2) == ["--hostname", "github.com"]
method = "GET"
if args.first == "--method"
  args.shift
  method = args.shift
end
path = args.shift
def http_error(code, text)
  warn "gh: #{text} (HTTP #{code})"
  exit 1
end
runners = File.join(dir, "runners")
if method == "GET" && path.match?(%r{\Arepos/[^/]+/[^/]+\z})
  seq = File.join(dir, "vis-seq")
  kind = File.exist?(seq) ? File.readlines(seq, chomp: true) : ["private"]
  count_file = File.join(dir, "vis-count")
  n = File.exist?(count_file) ? File.read(count_file).to_i : 0
  File.write(count_file, (n + 1).to_s)
  k = kind[[n, kind.length - 1].min]
  event.call("VIS #{k}")
  full = File.exist?(File.join(dir, "full-name")) ? File.read(File.join(dir, "full-name")).strip : path.sub("repos/", "")
  event.call("VIS-NAME #{full}") # 返事に入れる full_name (差し替えた名前を実際に使ったことを、test が確かめる)
  case k
  when "private" then puts JSON.generate("full_name" => full, "private" => true, "visibility" => "private")
  when "public"
    event.call("VIS-ANSWER public") # 答えを返す時刻 (test が、答えから docker stop までを測る)
    puts JSON.generate("full_name" => full, "private" => false, "visibility" => "public")
  when "mixed"
    event.call("VIS-ANSWER mixed")
    puts JSON.generate("full_name" => full, "private" => true, "visibility" => "public")
  when "garbage" then puts "not json"
  # #824: 値の欠けた返事 (public を示す値が無い)、404、名前の違う public と private (rename の後の redirect の形)
  when "partial" then puts JSON.generate("full_name" => full, "private" => true)
  when "notfound" then http_error(404, "Not Found")
  when "slow-fail"
    sleep 2
    http_error(500, "Server Error")
  when "public-renamed"
    event.call("VIS-ANSWER public-renamed")
    puts JSON.generate("full_name" => "#{full}-renamed", "private" => false, "visibility" => "public")
  when "private-renamed" then puts JSON.generate("full_name" => "#{full}-renamed", "private" => true, "visibility" => "private")
  when "hang"
    event.call("VIS-HANG") # 返らない分岐に入った印 (test は、これを待ってから TERM を送る)
    sleep 90
  else http_error(500, "Server Error")
  end
elsif method == "POST" && path.match?(%r{/actions/runners/generate-jitconfig\z})
  name = JSON.parse(stdin)["name"]
  event.call("POST")
  # post-started は、test が TERM を送る目印。作ってから返らない形 (hang) と、後から作る子を起こす形 (late) では、その
  # 副作用を済ませてから置く (目印が見えた時点で、狙った状態に入っている)
  post_mode = mode.call("mode-post")
  event.call("POST-MODE #{post_mode}")
  started = -> { File.write(File.join(dir, "post-started"), "") }
  started.call unless %w[hang late].include?(post_mode)
  case post_mode
  when "fail" then http_error(500, "Server Error")
  when "notfound" then http_error(404, "Not Found")
  when "fail-created"
    File.write(File.join(runners, "4242"), name)
    http_error(500, "Server Error")
  when "stall"
    sleep 30
    exit 1
  when "late"
    child = fork { sleep 3; File.write(File.join(runners, "4242"), name) }
    Process.detach(child)
    started.call
    sleep 30
    exit 1
  when "hang"
    File.write(File.join(runners, "4242"), name)
    started.call
    sleep 30
    exit 1
  end
  File.write(File.join(runners, "4242"), name)
  File.chmod(0o500, state) if File.exist?(File.join(dir, "chmod-state-on-post"))
  body = { "runner" => { "id" => 4242, "name" => name }, "encoded_jit_config" => $(shq "$canary") }
  case mode.call("post-body")
  when "noid" then body["runner"].delete("id")
  when "runnerstring" then body["runner"] = "oops"
  when "badcfg" then body["encoded_jit_config"] = "bad!cfg"
  when "bigcfg" then body["encoded_jit_config"] = "A" * 65_536
  when "otherid"
    File.write(File.join(runners, "5555"), "someone-else")
    body["runner"]["id"] = 5555
  end
  # 返す返事の形を、変えた後の実物から記録する (test は、仕掛けた形の返事が実際に返ったことを、これで確かめる)
  runner = body["runner"]
  event.call("POST-RESPONSE runner=#{runner.class.name.downcase} id=#{runner.is_a?(Hash) ? runner["id"].inspect : "none"} " \
             "cfg=#{body["encoded_jit_config"].length} end")
  puts JSON.generate(body)
elsif method == "DELETE" && (m = path.match(%r{/actions/runners/(\d+)\z}))
  event.call("DELETE #{m[1]}")
  if File.exist?(File.join(dir, "delete-delay"))
    event.call("DELETE-DELAY")
    sleep File.read(File.join(dir, "delete-delay")).to_f
  end
  delete_mode = mode.call("mode-delete")
  event.call("DELETE-MODE #{delete_mode}")
  case delete_mode
  when "fail" then http_error(500, "Server Error")
  when "fail-once"
    File.write(File.join(dir, "mode-delete"), "ok")
    event.call("DELETE-FAILED-ONCE") # 1 回目の失敗を返す分岐に入った印 (失敗を返す直前に書く)
    http_error(500, "Server Error")
  when "hang-once"
    File.write(File.join(dir, "mode-delete"), "ok")
    File.write(File.join(dir, "delete-hung"), "")
    sleep 30
    exit 1
  when "notfound" then http_error(404, "Not Found")
  when "notfound-gone"
    File.delete(File.join(runners, m[1])) if File.exist?(File.join(runners, m[1]))
    http_error(404, "Not Found")
  end
  file = File.join(runners, m[1])
  http_error(404, "Not Found") unless File.exist?(file)
  File.delete(file)
elsif method == "GET" && path.match?(%r{/actions/runners\?per_page=100\z})
  list_mode = mode.call("mode-list")
  event.call("LIST #{list_mode}")
  http_error(500, "Server Error") if list_mode == "fail"
  if list_mode == "hang"
    event.call("LIST-HANG") # 返らない分岐に入った印
    sleep 30
  end
  if File.exist?(File.join(dir, "list-delay"))
    event.call("LIST-DELAY")
    sleep File.read(File.join(dir, "list-delay")).to_f
  end
  # leak: 孫の process が stdout を持ったまま残る (親が終わっても、出力の pipe が閉じない)
  Process.detach(fork { sleep 30 }) if list_mode == "leak"
  list = Dir.children(runners).sort.map { |id| { "id" => id.to_i, "name" => File.read(File.join(runners, id)) } }
  lag_file = File.join(dir, "list-lag")
  lag = File.exist?(lag_file) ? File.read(lag_file).to_i : 0
  if lag.positive?
    event.call("LIST-LAG")
    File.write(lag_file, (lag - 1).to_s)
    list = list.reject { |r| r["name"].start_with?("agent-tools-ci-") }
  end
  puts JSON.generate([{ "total_count" => list.length, "runners" => list }])
else
  abort "fake gh: unexpected #{method} #{path}"
end
EOF

# ---- 偽の docker ------------------------------------------------------------------------------------------------
# run は stdin と state の写しを残し、run-seconds の間 (stop が来るまで) 動く。run-exit が 125 なら起動できない形。
# stop と kill は stop-fail (と stop-fail-<名前>) の回数だけ失敗し、stop-hang があれば返らない。stop-delay があれば、その秒だけ
# 待ってから止める。ps は ps-seq があれば、その答えを順に返す。auto-remove があれば、終わったときに
# runner の登録を消す (job を終えた JIT の runner)。run の終わりの時刻と exit code (EXIT <code>)、client だけが終わる分岐
# (CLIENT-DROP)、返らない stop・kill の分岐 (STOP-HANG)、stop・kill を呼ばれた時刻 (STOP <名前>) を、その分岐の中で events.log に書く。動いている container の印は
# running-<名前> で、run が終わるときと stop・kill が成功したときに消える。run の client だけが終わると (KILL、client-drop)、
# 印は残る (container は動き続けている形)。
cat > "$tmp/fake/docker" <<EOF
#!$real_ruby
require "json"
require "fileutils"

# run、ps、stop が同じファイルを消すので、先に消えていても続ける。
def remove_running_file(running)
  File.delete(running)
rescue Errno::ENOENT
  nil
end

dir = $(shq "$tmp/docker")
event = ->(text) { File.open(File.join(dir, "events.log"), "a") { |f| f.puts("#{Time.now.to_f} #{text}") } }
File.open(File.join(dir, "argv.log"), "a") { |f| f.puts(JSON.generate(ARGV)) }
args = ARGV.dup
abort "fake docker: expected --context" unless args.shift == "--context"
args.shift
case args.shift
when "run"
  name = args[args.index("--name") + 1]
  # no-stdin: stdin を読まないまま動き続ける
  File.write(File.join(dir, "stdin-#{name}"), File.exist?(File.join(dir, "no-stdin")) ? "" : STDIN.read)
  state = $(shq "$state")
  FileUtils.cp_r(state, File.join(dir, "state-#{name}")) if File.directory?(state)
  code = File.exist?(File.join(dir, "run-exit")) ? File.read(File.join(dir, "run-exit")).to_i : 0
  exit code if code == 125
  running = File.join(dir, "running-#{name}")
  # run-delay: container が現れる (動いている印を置く) までの秒。入った印を RUN-DELAY で書く (client を KILL する case 用)
  if File.exist?(File.join(dir, "run-delay"))
    event.call("RUN-DELAY")
    sleep File.read(File.join(dir, "run-delay")).to_f
  end
  File.write(running, "")
  seconds = File.exist?(File.join(dir, "run-seconds")) ? File.read(File.join(dir, "run-seconds")).to_f : 0
  deadline = Time.now + seconds
  stop = File.join(dir, "stop-#{name}")
  # client-drop: 秒数の後に、client だけが signal でなく終わる (daemon との接続が切れた形)。動いている印は残す
  drop = File.join(dir, "client-drop")
  drop_at = File.exist?(drop) ? Time.now + File.read(drop).to_f : nil
  sleep 0.05 until Time.now >= deadline || File.exist?(stop) || (drop_at && Time.now >= drop_at)
  if drop_at && Time.now >= drop_at && !File.exist?(stop)
    event.call("CLIENT-DROP") # client だけが終わる分岐に入った印 (終わる直前に書く)
    exit 125
  end
  remove_running_file(running)
  final = File.exist?(stop) ? 143 : code
  event.call("EXIT #{final}") # 終わりの時刻と、返す exit code
  Dir.glob(File.join($(shq "$tmp/gh/runners"), "*")).each { |f| File.delete(f) } if File.exist?(File.join(dir, "auto-remove"))
  exit(final)
when "ps"
  filter = args[args.index("--filter") + 1]
  name = filter.sub("name=^/?", "").sub(/\\\$\z/, "")
  running = File.join(dir, "running-#{name}")
  # ps-seq: 呼び出しごとの答えの列 (running / stopped / fail / gone / hang。gone は動いている印を外して「動いていない」と答える =
  # container が自分で終わった形)。使った答えを PS <答え> で書く (hang は待ちに入る前)。尽きたら ps-fail と動いている印で答える
  seq = File.join(dir, "ps-seq")
  tokens = File.exist?(seq) ? File.read(seq).split : []
  unless tokens.empty?
    File.write(seq, tokens.drop(1).join(" "))
    event.call("PS #{tokens.first}")
    case tokens.first
    when "fail" then exit 1
    when "running" then puts "c0ffee"
    when "gone" then remove_running_file(running)
    when "hang" then sleep 30 # 返らない問い合わせ (30 秒たてば「動いていない」と答える)
    end
    exit 0
  end
  exit 1 if File.exist?(File.join(dir, "ps-fail"))
  puts "c0ffee" if File.exist?(running)
when "stop", "kill"
  event.call("STOP #{args.last}") # 呼ばれた時刻 (test が、public の答えからの間を測る)
  if File.exist?(File.join(dir, "stop-hang"))
    event.call("STOP-HANG") # 返らない分岐に入った印 (待ちに入る直前に書く)
    sleep 30
  end
  # stop-delay: 止める前に待つ秒 (2 つの cleanup が重なる case)。入った印を STOP-DELAY で書く
  delay = File.join(dir, "stop-delay")
  if File.exist?(delay)
    event.call("STOP-DELAY")
    sleep File.read(delay).to_f
  end
  # stop-fail は全部の名前、stop-fail-<名前> はその名前だけ。中身の回数だけ失敗する
  [File.join(dir, "stop-fail"), File.join(dir, "stop-fail-#{args.last}")].each do |fail_file|
    left = File.exist?(fail_file) ? File.read(fail_file).to_i : 0
    next unless left.positive?

    File.write(fail_file, (left - 1).to_s)
    warn "fake docker: cannot stop"
    exit 1
  end
  # 本物の docker stop は、container が止まってから返る。client (run) が居なくても、動いている印を外す
  File.write(File.join(dir, "stop-#{args.last}"), "")
  remove_running_file(File.join(dir, "running-#{args.last}"))
else
  abort "fake docker: unexpected"
end
EOF
chmod +x "$tmp/fake/gh" "$tmp/fake/docker"

write_conf() { # $1=Ruby の式 (ARGV[0] は image)。設定を書いて 0600 にする
  ruby -rjson -e "File.write(ARGV[1], JSON.generate(($1)))" -- "$image" "$conf"
  chmod 600 "$conf"
}
good_conf='{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ["kosako/example-private"] }'
reset() {
  rm -rf "$state" "$tmp/gh" "$tmp/docker"
  mkdir -m 700 "$tmp/gh" "$tmp/gh/runners" "$tmp/docker"
  write_conf "$good_conf"
}
# 本体を起動する。stdout を $tmp/out、stderr を $tmp/err に書き、exit を $rc に入れる
run() {
  rc=0
  env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
    AGENT_TOOLS_CI_RUNNER_POLL_SECONDS="${poll:-40}" AGENT_TOOLS_CI_RUNNER_UNKNOWN_SECONDS="${unknown:-}" GH_REPO= GH_HOST= \
    "$real_ruby" "$src" "$@" > "$tmp/out" 2> "$tmp/err" < /dev/null || rc=$?
}
expect_rc() { # $1=期待する exit  $2=case
  [ "$rc" -eq "$1" ] || fail "$2: expected exit $1, got $rc (out: $(cat "$tmp/out"); err: $(cat "$tmp/err"))"
}
calls() { # $1=偽の gh か docker の dir。記録された呼び出しの数
  if [ -f "$1/argv.log" ]; then grep -c '' "$1/argv.log"; else echo 0; fi
}
gh_event() { # $1=偽の gh の記録 (events.log) にあるはずの語
  [ -f "$tmp/gh/events.log" ] && grep -F -e " $1" "$tmp/gh/events.log" >/dev/null
}
docker_called() { # $1=偽の docker の subcommand
  [ -f "$tmp/docker/argv.log" ] && grep -F -e "\"$1\"" "$tmp/docker/argv.log" >/dev/null
}
docker_event() { # $1=偽の docker の記録 (events.log) にあるはずの語
  [ -f "$tmp/docker/events.log" ] && grep -F -e " $1" "$tmp/docker/events.log" >/dev/null
}
# 障害を仕掛けた case が、その障害を実際に通ったことを確かめる (通っていなければ、検査が空振りで通ったことになる)。
# $1=case  残り=gh:<偽の gh の記録の語>・docker:<偽の docker の subcommand>・dockerlog:<偽の docker の記録の語>
reached() {
  reached_case=$1
  shift
  for item in "$@"; do
    case $item in
      gh:*) gh_event "${item#gh:}" || fail "$reached_case: the case did not reach its target state (no '${item#gh:}' in the fake gh events)" ;;
      docker:*) docker_called "${item#docker:}" || fail "$reached_case: the case did not reach its target state (docker ${item#docker:} was not called)" ;;
      dockerlog:*) docker_event "${item#dockerlog:}" || fail "$reached_case: the case did not reach its target state (no '${item#dockerlog:}' in the fake docker events)" ;;
      *) fail "$reached_case: bad reached item: $item" ;;
    esac
  done
}
posted() {
  [ -f "$tmp/gh/argv.log" ] && grep -F -e '"POST"' "$tmp/gh/argv.log" >/dev/null
}
docker_ran() {
  [ -f "$tmp/docker/argv.log" ] && grep -F -e '"run"' "$tmp/docker/argv.log" >/dev/null
}
no_canary_outside() { # $1=case。JIT の設定が、出力・docker の引数・state の写しに出ていない
  for f in "$tmp/out" "$tmp/err" "$tmp/docker/argv.log"; do
    if [ -f "$f" ] && grep -F -e "$canary" "$f" >/dev/null; then fail "$1: the JIT config leaked into $(basename "$f")"; fi
  done
  for d in "$tmp"/docker/state-*; do
    [ -d "$d" ] || continue
    if grep -rF -e "$canary" "$d" >/dev/null; then fail "$1: the JIT config leaked into the state"; fi
  done
}

# ---- E01: GH_REPO / GH_HOST ----------------------------------------------------------------------------------------
reset
for name in GH_REPO GH_HOST; do
  rc=0
  env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
    "$name=x" "$real_ruby" "$src" check > "$tmp/out" 2> "$tmp/err" < /dev/null || rc=$?
  expect_rc 2 "E01 $name"
  [ "$(calls "$tmp/gh")" -eq 0 ] || fail "E01 $name: gh must not be called"
done

# ---- 設定の検査 (E02〜E08 と決めたこと) ---------------------------------------------------------------------------
reset
rm -f "$conf"
run check
expect_rc 2 "E02"
case $(cat "$tmp/err") in *"設定がありません"*) ;; *) fail "E02: must say the config is missing" ;; esac

bad_conf() { # $1=Ruby の式  $2=case
  reset
  write_conf "$1"
  run check
  expect_rc 2 "$2"
  [ "$(calls "$tmp/gh")" -eq 0 ] || fail "$2: gh must not be called for a bad config"
}
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ["kosako/example-private"], "extra" => 1 }' "E03 unknown key"
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "repos" => ["kosako/example-private"] }' "missing key"
for v in '"2"' '2.0' 'true' '0' '17'; do
  bad_conf "{ \"docker_context\" => \"colima-ci\", \"image\" => ARGV[0], \"cpus\" => $v, \"memory_mb\" => 4096, \"pids\" => 1024, \"repos\" => [\"kosako/example-private\"] }" "E04/E05 cpus=$v"
done
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 511, "pids" => 1024, "repos" => ["kosako/example-private"] }' "E05 memory_mb=511"
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 65537, "repos" => ["kosako/example-private"] }' "E05 pids=65537"
bad_conf '{ "docker_context" => "colima-ci", "image" => "ghcr.io/actions/actions-runner:latest", "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ["kosako/example-private"] }' "E06 tag"
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0].sub("ghcr.io/actions", "ghcr.io/other"), "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ["kosako/example-private"] }' "E06 other image"
for r in '"example-private"' '"-x/example-private"' '"kosako/.."' '"kosako/example-private/extra"'; do
  bad_conf "{ \"docker_context\" => \"colima-ci\", \"image\" => ARGV[0], \"cpus\" => 2, \"memory_mb\" => 4096, \"pids\" => 1024, \"repos\" => [$r] }" "E07 repo=$r"
done
# 21 個の repos は誤り (上限は 20)
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => (1..21).map { |i| "kosako/r#{i}" } }' "21 repos"
bad_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ["kosako/example-private", "Kosako/Example-Private"] }' "duplicate repos"
bad_conf '{ "docker_context" => "-bad", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => ["kosako/example-private"] }' "bad context"
# 境界の値は受ける
reset
write_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 16, "memory_mb" => 512, "pids" => 64, "repos" => ["kosako/example-private"] }'
run check
expect_rc 0 "E05 boundaries"
# key の重なり
reset
printf '{"docker_context":"a","docker_context":"b","image":"%s","cpus":2,"memory_mb":4096,"pids":1024,"repos":["kosako/example-private"]}' "$image" > "$conf"
chmod 600 "$conf"
run check
expect_rc 2 "duplicate key"
# E08: symlink、group が書ける file、親の directory が group に書ける、大きすぎる
reset
mv "$conf" "$tmp/conf/real.json"
ln -s "$tmp/conf/real.json" "$conf"
run check
expect_rc 2 "E08 symlink"
rm -f "$conf"
mv "$tmp/conf/real.json" "$conf"
chmod 620 "$conf"
run check
expect_rc 2 "group-writable config"
chmod 600 "$conf"
chmod 770 "$tmp/conf"
run check
expect_rc 2 "group-writable parent"
chmod 700 "$tmp/conf"
# 正しい設定の後ろに空白を足して 64 KiB を超える (JSON としては読める。大きさの検査だけが止める)
ruby -e 'File.write(ARGV[0], File.read(ARGV[0]) + " " * (64 * 1024))' -- "$conf"
run check
expect_rc 2 "too large"
case $(cat "$tmp/err") in *"大きすぎます"*) ;; *) fail "too large: must be refused for its size: $(cat "$tmp/err")" ;; esac

# ---- check (E09〜E11) -----------------------------------------------------------------------------------------------
reset
run check
expect_rc 0 "E09"
[ "$(cat "$tmp/out")" = "kosako/example-private private" ] || fail "E09: unexpected output: $(cat "$tmp/out")"
[ "$(calls "$tmp/docker")" -eq 0 ] && ! posted || fail "E09: check must not create a runner"
for kind in public mixed garbage fail; do
  reset
  printf '%s\n' "$kind" > "$tmp/gh/vis-seq"
  run check
  expect_rc 1 "E10/E11 $kind"
  expected=unknown
  [ "$kind" = public ] && expected=public
  [ "$(cat "$tmp/out")" = "kosako/example-private $expected" ] || fail "E10/E11 $kind: unexpected output: $(cat "$tmp/out")"
  if grep -F -e "HTTP 500" "$tmp/out" "$tmp/err" >/dev/null; then fail "E11 $kind: the gh error body must not be printed"; fi
done

# ---- once が runner を作らない場合 (E12〜E15) ---------------------------------------------------------------------
reset
run once kosako/other
expect_rc 2 "E12"
[ "$(calls "$tmp/gh")" -eq 0 ] || fail "E12: gh must not be called for an unlisted repo"
for kind in public garbage fail; do
  reset
  printf '%s\n' "$kind" > "$tmp/gh/vis-seq"
  run once kosako/example-private
  expect_rc 1 "E13/E14 $kind"
  ! posted || fail "E13/E14 $kind: no JIT runner may be created"
  ! docker_ran || fail "E13/E14 $kind: no container may start"
done
# E15: API の full_name が設定の名前と違う (rename の後の redirect)
reset
printf 'kosako/example-private-renamed\n' > "$tmp/gh/full-name"
run once kosako/example-private
expect_rc 1 "E15"
! posted || fail "E15: a renamed repo must not get a runner"
# 大文字小文字だけの違いは同じ repo として扱う
reset
printf 'Kosako/Example-Private\n' > "$tmp/gh/full-name"
run check
expect_rc 0 "E15 case"
reached "E15 case" "gh:VIS-NAME Kosako/Example-Private"

# ---- 通常の once (E17・E19・E21・E23・E24) -------------------------------------------------------------------------
reset
run once kosako/example-private
expect_rc 0 "E17"
body=$(cat "$tmp/gh/stdin.log")
printf '%s' "$body" | ruby -rjson -e '
  b = JSON.parse(STDIN.read)
  abort "E17: bad body #{b}" unless b["runner_group_id"] == 1 && b["labels"] == %w[self-hosted linux arm64] && b["name"].match?(/\Aagent-tools-ci-[0-9a-f]{16}\z/)
' || fail "E17: the JIT request body"
name=$(printf '%s' "$body" | ruby -rjson -e 'print JSON.parse(STDIN.read)["name"]')
# E23: JIT の設定は container の stdin の 1 行で届く
[ "$(cat "$tmp/docker/stdin-$name")" = "$canary" ] || fail "E23: the JIT config must arrive on stdin"
# E21: docker の引数
ruby -rjson -e '
  line = File.readlines(ARGV[0]).map { |l| JSON.parse(l) }.find { |a| a[2] == "run" }
  need = [["--context", "colima-ci"], ["--rm"], ["-i"], ["--cpus", "2"], ["--memory", "4096m"], ["--memory-swap", "4096m"],
          ["--pids-limit", "1024"], ["--security-opt", "no-new-privileges"], ["--cap-drop", "ALL"],
          ["--label", "agent-tools.ci-runner=kosako/example-private"], [ARGV[1]]]
  need.each { |n| abort "E21: missing #{n.inspect}" unless line.each_cons(n.length).include?(n) }
  %w[-v --volume --mount --privileged --network --env -e --env-file].each { |f| abort "E21: forbidden #{f}" if line.include?(f) }
  abort "E21: docker.sock must not appear" if line.any? { |a| a.include?("docker.sock") }
  abort "E21: the inner shell must read stdin into the env" unless line.last.include?("ACTIONS_RUNNER_INPUT_JITCONFIG") && line.last.include?("exec ./run.sh")
  abort "E21: run.sh must not take --jitconfig" if line.any? { |a| a.include?("--jitconfig") }
' -- "$tmp/docker/argv.log" "$image" || fail "E21: docker arguments"
# E19: 記録は POST の前に 1 回だけ書く 4 つの key だけ。0600、dir は 0700
snap="$tmp/docker/state-$name"
ruby -rjson -e '
  f = File.join(ARGV[0], "#{ARGV[1]}.json")
  r = JSON.parse(File.read(f))
  abort "E19: keys #{r.keys.sort}" unless r.keys.sort == %w[container created_at name repo]
  abort "E19: created_at must be an integer" unless r["created_at"].is_a?(Integer)
  abort "E19: the record must be 0600" unless (File.stat(f).mode & 0o777) == 0o600
' -- "$snap" "$name" || fail "E19: the record shape"
[ "$(ruby -e 'printf("%o", File.stat(ARGV[0]).mode & 0o777)' -- "$state")" = 700 ] || fail "E19: the state dir must be 0700"
no_canary_outside "E24"
[ ! -e "$tmp/gh/runners/4242" ] || fail "E26: the registration must be deleted"
[ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "E26: the record must be removed"

# 形の違う JIT の設定は container に渡さない
reset
printf 'badcfg\n' > "$tmp/gh/post-body"
run once kosako/example-private
expect_rc 1 "bad jit"
! docker_ran || fail "bad jit: no container may start"
[ ! -e "$tmp/gh/runners/4242" ] || fail "bad jit: the registration must be deleted"
reached "bad jit" "gh:POST-RESPONSE runner=hash id=4242 cfg=7 end" "gh:DELETE 4242"

# E30: 同じ repo の once を 2 つ
# 検知の期限を 7 秒、あきらめを 3 秒、止め直しの間を 3 秒にして once を流す (load して定数を替える。時間の case 用)。
# 止め直しの間を期限の残り (7 - 3 = 4 秒) より短くし、名前で止め直す case (B-E29 ps) が、期限のうちに 2 回目を試せるようにする
short_main='load ARGV.shift
{ STOP_GIVE_UP_SECONDS: 7, ABANDON_SECONDS: 3, STOP_RETRY_SECONDS: 3 }.each { |k, v| CiRunner.send(:remove_const, k); CiRunner.const_set(k, v) }
exit CiRunner.main(ARGV)'
# 背景で once を起動する。$1=待つもの (running / post / none)。short=1 なら期限を短くする。main_script があれば、それを
# ruby -e で流す (helper を差し替える case 用。ARGV の先頭が本体の path)
start_once() {
  if [ -n "${main_script:-}" ]; then set -- "$1" -e "$main_script" -- "$src"
  elif [ "${short:-0}" = 1 ]; then set -- "$1" -e "$short_main" -- "$src"
  else set -- "$1" "$src"; fi
  wait_for=$1
  shift
  env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
    AGENT_TOOLS_CI_RUNNER_POLL_SECONDS="${poll:-40}" AGENT_TOOLS_CI_RUNNER_UNKNOWN_SECONDS="${unknown:-}" GH_REPO= GH_HOST= \
    TEST_MARKER="${test_marker:-}" \
    RAISE_MARKER="$tmp/gh/raised" \
    "$real_ruby" "$@" once kosako/example-private > "$tmp/out" 2> "$tmp/err" < /dev/null &
  bg=$!
  set -- "$wait_for"
  i=0
  while :; do
    case $1 in
      running) ls "$tmp/docker" | grep -q '^running-' && break ;;
      post) [ -e "$tmp/gh/post-started" ] && break ;;
      vishang) gh_event "VIS-HANG" && break ;;
      none) break ;;
    esac
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "the background once did not reach $1"
    sleep 0.05
  done
}
wait_bg() {
  rc=0
  wait "$bg" || rc=$?
  bg=
}
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
bg_first=$bg
run once kosako/example-private
expect_rc 3 "E30"
[ "$(grep -c '"POST"' "$tmp/gh/argv.log")" -eq 1 ] || fail "E30: the second once must not create a runner"
bg=$bg_first
kill -TERM "$bg"
wait_bg

# ---- 組の表 (呼び出し × 結果) ------------------------------------------------------------------------------------------
# どの case の後にも、遅れて効く偽の子を待ってから、同じ検査をかける:
# - 偽の GitHub に agent-tools-ci- の runner が残っていれば、その名前の記録も残っている
# - 偽の docker に動いている container が残っていれば、その名前の記録も残っている
# - 偽の gh と docker の process が残っていない
# - TERM を送った case では、once が期限のうちに戻った (検知 + 60 秒。期限を短くした case は 7 秒、T8 は 10 秒。余裕を 3 秒ほど)
# - そのあと、全部を成功にし、記録を 10 分より前に作ったことにして cleanup を流すと、runner も記録も container も残らない
#   (残った container は cleanup が止める。#803 の PR B)
invariant() { # $1=case
  ruby -rjson -e '
    runners = Dir.children(ARGV[0]).map { |id| File.read(File.join(ARGV[0], id)) }.select { |n| n.start_with?("agent-tools-ci-") }
    running = Dir.children(ARGV[3]).grep(/\Arunning-/).map { |f| f.sub(/\Arunning-/, "") }
    records = File.directory?(ARGV[1]) ? Dir.children(ARGV[1]).grep(/\.json\z/).map { |f| f.sub(/\.json\z/, "") } : []
    missing = runners - records
    abort "#{ARGV[2]}: a runner is left without a record: #{missing}" unless missing.empty?
    alive = running - records
    abort "#{ARGV[2]}: a container is left without a record: #{alive}" unless alive.empty?
  ' -- "$tmp/gh/runners" "$state" "$1" "$tmp/docker" || fail "$1: invariant"
  i=0
  while pgrep -f -- "$tmp/fake/" >/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 60 ] || fail "$1: fake gh or docker processes are left: $(pgrep -lf -- "$tmp/fake/" | tr '\n' ' ')"
    sleep 0.05
  done
}
converge() { # $1=case
  rm -f "$tmp/gh"/mode-* "$tmp/gh/post-body" "$tmp/gh/vis-seq" "$tmp/gh/chmod-state-on-post" "$tmp/gh/list-delay" \
    "$tmp/gh/delete-delay" "$tmp/gh/list-lag" "$tmp/docker/stop-fail" "$tmp/docker"/stop-fail-* "$tmp/docker/stop-hang" \
    "$tmp/docker/stop-delay" "$tmp/docker/run-delay" "$tmp/docker/ps-fail" "$tmp/docker/ps-seq"
  [ -d "$state" ] && chmod 700 "$state"
  for f in "$state"/agent-tools-ci-*.json; do
    [ -f "$f" ] || continue
    ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); r["created_at"] -= 3600; File.write(ARGV[0], JSON.generate(r))' -- "$f"
  done
  # 残った container (動いている印) は消さない。持ち主の居ない記録の container は、cleanup が止める (#803 の PR B)
  run cleanup
  expect_rc 0 "$1 converge"
  left=$(ls "$tmp/gh/runners" | while read -r id; do cat "$tmp/gh/runners/$id"; echo; done | grep -c '^agent-tools-ci-' || true)
  [ "$left" -eq 0 ] || fail "$1 converge: runners are left"
  [ -z "$(ls "$state" 2>/dev/null | grep '\.json$' || true)" ] || fail "$1 converge: records are left"
  ! ls "$tmp/docker" | grep -q '^running-' || fail "$1 converge: a container is left running"
}
now_s() { ruby -e 'print Process.clock_gettime(Process::CLOCK_MONOTONIC)'; }
# case を流す。$1=case 名  $2=TERM の時機 (none / post / running)  $3=遅れて効く偽の子を待つ秒
# short=1 なら期限を 7 秒にして流す。TERM を送った時刻を $sent に残す。late_list があれば、待つ所まで進んだ後に一覧の
# 結果をそれに替える (起動の前の一覧は成功させ、後片付けの一覧だけを返らなくする case 用)。short_limit があれば、short=1 の
# ときの TERM から戻るまでの上限をそれに替える (main_script で期限を別の値にした case 用。既定は 7 + 3.5 秒)
run_case() {
  case $2 in
    none) run once kosako/example-private ;;
    *)
      start_once "$2"
      if [ -n "${late_list:-}" ]; then printf '%s\n' "$late_list" > "$tmp/gh/mode-list"; fi
      sent=$(now_s)
      sent_wall=$(ruby -e "print Time.now.to_f")
      kill -TERM "$bg"
      wait_bg
      limit=63
      [ "${short:-0}" = 1 ] && limit=${short_limit:-10.5}
      ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
        abort "#{ARGV[2]}: once must return within the deadline after TERM (took #{took.round(1)}s)" unless took < ARGV[1].to_f' \
        -- "$sent" "$limit" "$1" || fail "$1: deadline"
      ;;
  esac
  case ${3:-} in
    late-runner)
      # 遅れて作られる登録が出るのを、期限付きで待つ (固定の待ちにしない)。後で中の runner 名を読むので、空のうちは待つ
      i=0
      until [ -s "$tmp/gh/runners/4242" ]; do
        i=$((i + 1))
        [ "$i" -lt 300 ] || fail "$1: the late registration did not appear (the case did not reach its target state)"
        sleep 0.05
      done
      ;;
  esac
  invariant "$1"
}

# M01: POST 成功、すぐ終わる
reset
run_case M01 none
expect_rc 0 "M01"
converge M01
# M02・M03: POST が 500 で作られない / 404 -> container を起動しない。作られたか分からないので、記録は 10 分残る
for m in fail notfound; do
  reset
  printf '%s\n' "$m" > "$tmp/gh/mode-post"
  run_case "M02 $m" none
  expect_rc 1 "M02 $m"
  ! docker_ran || fail "M02 $m: no container may start"
  reached "M02 $m" "gh:POST-MODE $m"
  converge "M02 $m"
done
# M04: POST は 500 だが作られている -> 名前で見つけて消す
reset
printf 'fail-created\n' > "$tmp/gh/mode-post"
run_case M04 none
expect_rc 1 "M04"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M04: the created runner must be found by name and deleted"
reached M04 "gh:POST-MODE fail-created" "gh:DELETE 4242"
converge M04
# M05: POST が作ってから返らない -> TERM で止め、名前で見つけて消す。TERM は、偽の gh が登録を作った後に送る (目印)
reset
printf 'hang\n' > "$tmp/gh/mode-post"
run_case M05 post
[ "$rc" -eq 1 ] || fail "M05: expected exit 1, got $rc"
grep -F -e 'DELETE 4242' "$tmp/gh/events.log" >/dev/null || fail "M05: the created runner must be deleted by a DELETE call"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M05: the runner must be deleted"
reached M05 "gh:POST-MODE hang"
converge M05
# M06: POST が返らず、止められた後で作られる -> 記録が残り、後の cleanup が消す。TERM は、偽の gh が「後から作る子」を
# 起こした後に送る (目印)。once が戻ってから 6 秒待ち、登録が実際に後から出たことも確かめる (子は 3 秒後に作る)
reset
printf 'late\n' > "$tmp/gh/mode-post"
run_case M06 post late-runner
[ "$rc" -eq 1 ] || fail "M06: expected exit 1, got $rc"
[ -e "$tmp/gh/runners/4242" ] || fail "M06: the late registration must have appeared (the case did not reach its target state)"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M06: the record must be kept"
reached M06 "gh:POST-MODE late"
converge M06
# M07・M08: 返事の形 (id が無い・runner が object でない・id が別の既存 runner を指す) -> id は使わない。名前で消す
for b in noid runnerstring otherid; do
  reset
  printf '%s\n' "$b" > "$tmp/gh/post-body"
  run_case "M07 $b" none
  expect_rc 0 "M07 $b"
  [ ! -e "$tmp/gh/runners/4242" ] || fail "M07 $b: our runner must be deleted by name"
  if [ "$b" = otherid ]; then
    [ "$(cat "$tmp/gh/runners/5555")" = someone-else ] || fail "M07 otherid: another runner must be left alone"
    rm -f "$tmp/gh/runners/5555"
  fi
  case $b in
    noid) evidence='POST-RESPONSE runner=hash id=nil' ;;
    runnerstring) evidence='POST-RESPONSE runner=string id=none' ;;
    otherid) evidence='POST-RESPONSE runner=hash id=5555' ;;
  esac
  reached "M07 $b" "gh:$evidence" "gh:DELETE 4242"
  converge "M07 $b"
done
# M09: 一覧が失敗する -> 登録を消せないので記録を残す
reset
printf 'fail\n' > "$tmp/gh/mode-list"
run_case M09 none
expect_rc 1 "M09"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M09: the record must be kept"
reached M09 "gh:LIST fail"
converge M09
# M10: DELETE が失敗する -> 記録を残す
reset
printf "fail\n" > "$tmp/gh/mode-delete"
run_case M10 none
expect_rc 1 "M10"
reached M10 "gh:DELETE-MODE fail"
converge M10
# M11: DELETE が 404 で、引き直すと見つからない -> 消せたとはみなさず、10 分の規則に任せる (記録を残して exit 0)。
# 404 なのに一覧に残っている -> 失敗として記録を残す (exit 1)
reset
printf "notfound-gone\n" > "$tmp/gh/mode-delete"
run_case "M11 gone" none
expect_rc 0 "M11 gone"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M11 gone: a 404 is not a successful DELETE; the record must wait for the 10 minute rule"
reached "M11 gone" "gh:DELETE-MODE notfound-gone"
converge "M11 gone"
reset
printf "notfound\n" > "$tmp/gh/mode-delete"
run_case "M11 listed" none
expect_rc 1 "M11 listed"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M11 listed: the record must be kept while the runner is listed"
reached "M11 listed" "gh:DELETE-MODE notfound"
converge "M11 listed"
# M12: docker run が 125 (起動できない) -> 名前で見つけて消す
reset
printf '125\n' > "$tmp/docker/run-exit"
run_case M12 none
expect_rc 1 "M12"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M12: the registration must be deleted"
reached M12 docker:run docker:ps "gh:DELETE 4242"
converge M12
# M13: job を終えた runner は GitHub の側で消える -> 名前で見つからない。自分の DELETE で消したのではないので、記録は
# 10 分の規則に任せて残す。成功 (exit 0) で、後の cleanup が外す
reset
touch "$tmp/docker/auto-remove"
run_case M13 none
expect_rc 0 "M13"
case $(cat "$tmp/out") in *"作ってから 10 分たてば cleanup が外します"*) ;; *) fail "M13: unexpected output: $(cat "$tmp/out")" ;; esac
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M13: the record must be kept until the 10 minute rule"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M13: the fake GitHub must have removed the runner (the case did not reach its target state)"
! gh_event "DELETE 4242" || fail "M13: the runner was removed by GitHub, so no DELETE call is expected"
converge M13
# M14: 動いている間に TERM -> 止めて消す。登録を消すのは、container が終わる前に始まっている。docker stop と kill が
# 失敗しても 5 秒ごとに繰り返し、TERM から 30 秒のうちに止める (繰り返さなければ、55 秒であきらめるまで止まらない)
reset
printf '90\n' > "$tmp/docker/run-seconds"
printf '3\n' > "$tmp/docker/stop-fail"
run_case M14 running
[ "$rc" -eq 1 ] || fail "M14: expected exit 1, got $rc"
grep -F -e '"kill"' "$tmp/docker/argv.log" >/dev/null || fail "M14: docker kill must be tried after docker stop fails"
ruby -e '
  ev = File.readlines(ARGV[0]).map(&:split) + File.readlines(ARGV[1]).map(&:split)
  del = ev.select { |t, e| e == "DELETE" }.map { |t, _| t.to_f }.min
  ex = ev.select { |t, e| e == "EXIT" }.map { |t, _| t.to_f }.min
  abort "M14: DELETE #{del.inspect} must start before the container exits #{ex.inspect}" unless del && ex && del < ex
  abort "M14: the stop must be retried until the container exits (#{(ex - ARGV[2].to_f).round(1)}s)" unless ex - ARGV[2].to_f < 30
' -- "$tmp/gh/events.log" "$tmp/docker/events.log" "$sent_wall" || fail "M14: the registration removal must not wait for the container"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M14: the registration must be deleted"
[ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "M14: the record must be removed (this process deleted the registration)"
reached M14 docker:stop docker:kill "gh:DELETE 4242"
converge M14
# M15・M17: 動いている間の確かめが public / public を示す値のある形の違う返事 (mixed) -> 判定できない状態を許す秒を待たずに、
# すぐ止めて消す (#824 の Q1・F1)。失敗 (M16) は、#824 の case (V-E…) が見る
# (sh では `VAR=x 関数` の代入が関数の後も残るので、poll と short は代入してから戻す)
# public を示す答えを偽の gh が返した時刻から、once が docker stop を呼んだ時刻までが短いこと (答えの後に待たない)。
# 間は、once が答えを読み、止める処理に入り、偽の docker が起動するまでの時間だけ (2 秒未満)。$1=case  $2=偽の gh の公開範囲の形
public_stop_gap() {
  ruby -e '
    ans = File.readlines(ARGV[0]).map(&:split).find { |_, k, v| k == "VIS-ANSWER" && v == ARGV[2] } or abort "#{ARGV[3]}: no #{ARGV[2]} answer (the case did not reach its target state)"
    stop = File.readlines(ARGV[1]).map(&:split).find { |t, k| k == "STOP" && t.to_f > ans[0].to_f } or abort "#{ARGV[3]}: docker stop was not called after the answer"
    gap = stop[0].to_f - ans[0].to_f
    abort "#{ARGV[3]}: a public answer must stop at once (#{gap.round(2)}s from the answer to docker stop)" unless gap < 2
  ' -- "$tmp/gh/events.log" "$tmp/docker/events.log" "$2" "$1" || fail "$1: timing"
}
poll=1
for v in public mixed; do
  reset
  printf '30\n' > "$tmp/docker/run-seconds"
  printf 'private\nprivate\n%s\n' "$v" > "$tmp/gh/vis-seq"
  run_case "M15 $v" none
  public_stop_gap "M15 $v" "$v"
  expect_rc 1 "M15 $v"
  case $(cat "$tmp/out") in *"public を示す返事が返ったので container を止めました"*) ;; *) fail "M15 $v: unexpected output: $(cat "$tmp/out")" ;; esac
  ls "$tmp/docker" | grep -q '^stop-' || fail "M15 $v: the container must be stopped"
  reached "M15 $v" "gh:VIS $v" docker:stop
  converge "M15 $v"
done
# M22: 動いている間の確かめが返らない -> 1 回ずつ gh の期限で切る。1 回の期限切れでは止めず、2 回目の期限切れで止める。
# gh の期限 (本物は 20 秒) を process の中で 12 秒に縮める (ほかの 10 秒の定数を使う誤りと見分けられる値。本物の 20 秒は、
# 下の R1 の helper の検査が固定する)。判定できない状態を許す秒は 17 秒に縮める。数え始めは 1 回目の確かめを始めた時 (1 秒)
# なので、2 回目の答え (26 秒) で 17 秒を過ぎて止まる (答えを受けた時から数えると、3 回目の 39 秒まで止まらない)。60 秒の
# 期限ごとは待たない。下限の 25 秒は、期限どおりに 2 回切れば必ず過ぎる時刻のすぐ手前 (10 秒で切る誤りは 22 秒ほどで落ちる)
unknown=17
reset
printf '90\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nhang\n' > "$tmp/gh/vis-seq"
main_script='load ARGV.shift
CiRunner.send(:remove_const, :VISIBILITY_TIMEOUT_SECONDS)
CiRunner.const_set(:VISIBILITY_TIMEOUT_SECONDS, 12)
exit CiRunner.main(ARGV)'
t0=$(now_s)
start_once none
wait_bg
main_script=
invariant M22
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "M22: each hanging check must be cut at 12 seconds, and one timeout must not stop (took #{took.round(1)}s)" unless took > 25 && took < 36' \
  -- "$t0" || fail "M22: timing"
expect_rc 1 "M22"
[ "$(grep -c -F -e ' VIS-HANG' "$tmp/gh/events.log")" -eq 2 ] || fail "M22: the second hanging check must be the one that stops"
[ "$(grep -c -F -e '公開範囲を確かめられませんでした (gh が期限までに終わらない)' "$tmp/out")" -eq 2 ] ||
  fail "M22: each timeout must be reported once: $(cat "$tmp/out")"
case $(cat "$tmp/out") in *"公開範囲を 17 秒のあいだ確かめられなかったので container を止めました (最後は gh が期限までに終わらない)"*) ;;
  *) fail "M22: unexpected output: $(cat "$tmp/out")" ;; esac
reached M22 "gh:VIS-HANG" docker:stop
converge M22
unknown=
poll=
# M18: JIT を作った直後の確かめで public -> container を起動せず、名前で消す
reset
printf 'private\npublic\n' > "$tmp/gh/vis-seq"
run_case M18 none
expect_rc 1 "M18"
! docker_ran || fail "M18: no container may start"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M18: the registration must be deleted"
reached M18 "gh:VIS public" "gh:DELETE 4242"
converge M18
# M24: JIT を作った直後の確かめの途中で TERM -> signal として知らせ、container を起動せず、名前で消して記録を外す
reset
printf 'private\nhang\n' > "$tmp/gh/vis-seq"
run_case M24 vishang
[ "$rc" -eq 1 ] || fail "M24: expected exit 1, got $rc"
case $(cat "$tmp/out") in *"止める signal を受けました"*) ;; *) fail "M24: unexpected output: $(cat "$tmp/out")" ;; esac
! docker_ran || fail "M24: no container may start"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M24: the registration must be deleted"
[ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "M24: the record must be removed"
reached M24 "gh:VIS-HANG" "gh:DELETE 4242"
converge M24
# M19: 記録を書けない (POST の前) -> API を呼ばない
reset
mkdir -m 700 "$state"
lock_name=$(ruby -rdigest -e 'print "lock-" + Digest::SHA256.hexdigest("kosako/example-private")[0, 16]')
: > "$state/$lock_name"
chmod 600 "$state/$lock_name"
chmod 500 "$state"
run_case M19 none
chmod 700 "$state"
expect_rc 1 "M19"
case $(cat "$tmp/out") in *"state に記録できないので runner を作りません"*) ;; *) fail "M19: must stop at the record write: $(cat "$tmp/out")" ;; esac
! posted || fail "M19: the JIT runner must not be created without a record"
converge M19
# lock の file を用意できない -> runner を作らず exit 1。backtrace を出さない
reset
mkdir -m 700 "$state"
chmod 500 "$state"
run_case "lock unavailable" none
chmod 700 "$state"
expect_rc 1 "lock unavailable"
case $(cat "$tmp/out") in *"lock の file を用意できない"*) ;; *) fail "lock unavailable: unexpected output: $(cat "$tmp/out")" ;; esac
! posted || fail "lock unavailable: the JIT runner must not be created"
if grep -F -e ".rb:" "$tmp/err" >/dev/null; then fail "lock unavailable: no backtrace may be printed: $(cat "$tmp/err")"; fi
converge "lock unavailable"
# M20: 記録を消せない (state の dir を後で書けなくする) -> 登録は消し、記録は残る
reset
touch "$tmp/gh/chmod-state-on-post"
run_case M20 none
expect_rc 1 "M20"
[ ! -e "$tmp/gh/runners/4242" ] || fail "M20: the registration must still be deleted"
case $(cat "$tmp/out") in *"記録を消せませんでした"*) ;; *) fail "M20: unexpected output: $(cat "$tmp/out")" ;; esac
reached M20 "gh:DELETE 4242"
converge M20
# M21: 動いている間に TERM、DELETE が失敗する -> 記録を残す
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf 'fail\n' > "$tmp/gh/mode-delete"
run_case M21 running
[ "$rc" -eq 1 ] || fail "M21: expected exit 1, got $rc"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M21: the record must be kept"
reached M21 "gh:DELETE-MODE fail" docker:stop
converge M21

# 期限を 7 秒にした once (返らない gh と docker を、本物の偽の子で置く。helper は差し替えない。T8 だけは期限を 10 秒にする)
short=1
# T3: 動いている間に TERM、一覧が返らない -> container は登録の削除を待たずにすぐ止め、once は期限のうちに戻る
reset
printf '30\n' > "$tmp/docker/run-seconds"
late_list=hang
run_case T3 running
late_list=
[ "$rc" -eq 1 ] || fail "T3: expected exit 1, got $rc"
ruby -e '
  ex = File.readlines(ARGV[0]).map(&:split).select { |_, e| e == "EXIT" }.map { |t, _| t.to_f }.min
  abort "T3: the container must stop well before the deadline (exit at #{ex.inspect})" unless ex && ex - ARGV[1].to_f < 5
' -- "$tmp/docker/events.log" "$sent_wall" || fail "T3: the container stop must not wait for the registration removal"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "T3: the record must be kept"
reached T3 "gh:LIST-HANG" docker:stop
converge T3
# T4: 作る段で TERM、一覧が遅く DELETE が返らない -> TERM の時点の期限で、後の呼び出しも切る
reset
printf 'hang\n' > "$tmp/gh/mode-post"
printf '3\n' > "$tmp/gh/list-delay"
printf '30\n' > "$tmp/gh/delete-delay"
run_case T4 post
[ "$rc" -eq 1 ] || fail "T4: expected exit 1, got $rc"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "T4: the record must be kept"
reached T4 "gh:POST-MODE hang" "gh:LIST-DELAY" "gh:DELETE-DELAY"
converge T4
# T5: 動いている間に TERM、docker stop も kill も返らない -> docker の client をあきらめ、container の名前を出し、記録を残す
reset
printf '30\n' > "$tmp/docker/run-seconds"
touch "$tmp/docker/stop-hang"
run_case T5 running
[ "$rc" -eq 1 ] || fail "T5: expected exit 1, got $rc"
case $(cat "$tmp/out") in *"手で止めてください"*) ;; *) fail "T5: unexpected output: $(cat "$tmp/out")" ;; esac
ls "$tmp/docker" | grep -q '^running-' || fail "T5: the fake container must still look alive"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "T5: the record must be kept while the container may be alive"
reached T5 docker:stop
converge T5
# T6: T5 に加えて、登録の削除が 1 回目だけ失敗する -> 後片付けで登録は消せても、container が動いているかもしれないので記録を残す
reset
printf '30\n' > "$tmp/docker/run-seconds"
touch "$tmp/docker/stop-hang"
printf 'fail-once\n' > "$tmp/gh/mode-delete"
run_case T6 running
[ "$rc" -eq 1 ] || fail "T6: expected exit 1, got $rc"
[ ! -e "$tmp/gh/runners/4242" ] || fail "T6: the registration must be deleted on the second try"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "T6: the record must be kept while the container may be alive"
reached T6 docker:stop "gh:DELETE-FAILED-ONCE"
converge T6
# T7: 動いている間に TERM、一覧が返らず、gh が TERM を無視する -> 期限で残った gh を止め (KILL)、期限のうちに戻る
reset
printf '30\n' > "$tmp/docker/run-seconds"
touch "$tmp/gh/ignore-term"
late_list=hang
run_case T7 running
late_list=
[ "$rc" -eq 1 ] || fail "T7: expected exit 1, got $rc"
rm -f "$tmp/gh/ignore-term"
reached T7 "gh:LIST-HANG" "gh:IGNORE-TERM" docker:stop
converge T7
# T8: 作る段で TERM、一覧が返らず、gh が TERM を無視する -> TERM から KILL までの猶予も期限の残りで切り、期限のうちに戻る。
# T8 だけは、期限を 10 秒・あきらめを 4 秒にして流す (#910 の前の値。container を起動しないので、あきらめと止め直しの間は
# 使わない)。止めた POST の gh は TERM を無視するので、KILL までの猶予 (5 秒) を使い切る。その後の一覧の gh が、期限の残りの
# うちに起動して返らない所 (LIST-HANG) まで進むには、期限 7 秒では約 2 秒しか残らず、CI の負荷で起動が遅れると届かない。
# 期限 10 秒なら約 5 秒残る。戻るまでの上限は、ほかと同じく期限 + 3.5 秒 (一覧の gh の猶予を期限の残りで切らないと、
# 期限 + 5 秒の後まで戻らないので落ちる)
reset
printf 'hang\n' > "$tmp/gh/mode-post"
printf 'hang\n' > "$tmp/gh/mode-list"
touch "$tmp/gh/ignore-term"
main_script='load ARGV.shift
{ STOP_GIVE_UP_SECONDS: 10, ABANDON_SECONDS: 4 }.each { |k, v| CiRunner.send(:remove_const, k); CiRunner.const_set(k, v) }
exit CiRunner.main(ARGV)'
short_limit=13.5
run_case T8 post
main_script=
short_limit=
[ "$rc" -eq 1 ] || fail "T8: expected exit 1, got $rc"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "T8: the record must be kept"
rm -f "$tmp/gh/ignore-term"
reached T8 "gh:POST-MODE hang" "gh:LIST-HANG" "gh:IGNORE-TERM"
converge T8
# 偽の docker の client (run) を KILL する。pattern に $tmp を入れ、並べて流したほかの test の偽の docker に当てない。
# 止めた client が無ければ非ゼロを返す (呼ぶ側が、狙った状態に入っていないとして落とす)
kill_client() {
  pkill -KILL -f -- "$tmp/fake/docker --context colima-ci run"
}
# client だけが終わり、止まったと確かめられない case (T10・T12・T13)。登録の削除は 1 回目だけ失敗させる (fail-once)。
# 後片付けが登録を見つけて消せる形にすると、記録を残す理由が「container が動いているかもしれない」だけになる
kept_alive_checks() { # $1=case
  [ "$rc" -eq 1 ] || fail "$1: expected exit 1, got $rc"
  invariant "$1"
  case $(cat "$tmp/out") in *"手で止めてください"*) ;; *) fail "$1: unexpected output: $(cat "$tmp/out")" ;; esac
  ls "$tmp/docker" | grep -q '^running-' || fail "$1: the fake container must still look alive"
  [ ! -e "$tmp/gh/runners/4242" ] || fail "$1: the registration must be deleted on the second try"
  [ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "$1: the record must be kept while the container may be alive"
  reached "$1" docker:stop "gh:DELETE-FAILED-ONCE"
  converge "$1"
}
within_short_deadline() { # $1=case  $2=始めの時刻
  ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
    abort "#{ARGV[1]}: once must return within the deadline (took #{took.round(1)}s)" unless took < 10.5' -- "$2" "$1" || fail "$1: deadline"
}
# T10: 止めている途中で docker の client が KILL される (docker stop も返らない)
reset
printf '30\n' > "$tmp/docker/run-seconds"
touch "$tmp/docker/stop-hang"
printf 'fail-once\n' > "$tmp/gh/mode-delete"
start_once running
kill -TERM "$bg"
# 返らない docker stop に入ったことを、偽の docker の呼び出しの記録で確かめてから、client を止める (時間では決めない)
i=0
until grep -F -e '"stop"' "$tmp/docker/argv.log" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -lt 200 ] || fail "T10: docker stop was not called (the case did not reach its target state)"
  sleep 0.05
done
kill_client || fail "T10: no docker client was running to be killed (the case did not reach its target state)"
wait_bg
kept_alive_checks T10
# T12: 動いている間に docker の client が KILL され、docker stop も返らない
reset
printf '30\n' > "$tmp/docker/run-seconds"
touch "$tmp/docker/stop-hang"
printf 'fail-once\n' > "$tmp/gh/mode-delete"
start_once running
t0=$(now_s)
kill_client || fail "T12: no docker client was running to be killed (the case did not reach its target state)"
wait_bg
within_short_deadline T12 "$t0"
kept_alive_checks T12
# T13: 動いている間に docker の client だけが signal でなく終わり (daemon との接続が切れた形)、docker stop も返らない
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf '1\n' > "$tmp/docker/client-drop"
touch "$tmp/docker/stop-hang"
printf 'fail-once\n' > "$tmp/gh/mode-delete"
start_once running
t0=$(now_s)
wait_bg
within_short_deadline T13 "$t0"
kept_alive_checks T13
short=
# client だけが終わり、名前で止められる case (M23・M25) -> container を止め、止まったと確かめて、登録と記録を片付ける
stopped_by_name_checks() { # $1=case
  [ "$rc" -eq 1 ] || fail "$1: expected exit 1, got $rc"
  invariant "$1"
  case $(cat "$tmp/out") in *"docker の client だけが終わったので container を止めました"*) ;; *) fail "$1: unexpected output: $(cat "$tmp/out")" ;; esac
  ls "$tmp/docker" | grep -q '^stop-' || fail "$1: the container must be stopped by name"
  ! ls "$tmp/docker" | grep -q '^running-' || fail "$1: the fake container must not look alive"
  [ ! -e "$tmp/gh/runners/4242" ] || fail "$1: the registration must be deleted"
  [ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "$1: the record must be removed once the container is confirmed gone"
  reached "$1" docker:stop docker:ps "gh:DELETE 4242"
  converge "$1"
}
# M23: 動いている間に docker の client が KILL される
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
kill_client || fail "M23: no docker client was running to be killed (the case did not reach its target state)"
wait_bg
stopped_by_name_checks M23
# M25: 動いている間に docker の client だけが signal でなく終わる (exit 125。起動の失敗と同じ exit code でも、container が
# 動いていれば止める)
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf '1\n' > "$tmp/docker/client-drop"
start_once running
wait_bg
stopped_by_name_checks M25
# B-E29 ps (#803 の PR B の変異で見つけた穴): client だけが signal でなく終わり、docker ps も失敗し続ける -> 問い合わせの失敗を
# 「止まった」と読まず、名前で止め続け、確かめられないまま期限で戻る。登録は消し、記録を残す (container が動いているかもしれない)
reset
short=1
printf '30\n' > "$tmp/docker/run-seconds"
printf '1\n' > "$tmp/docker/client-drop"
touch "$tmp/docker/ps-fail"
start_once running
t0=$(now_s)
wait_bg
within_short_deadline "B-E29 ps" "$t0"
short=
[ "$rc" -eq 1 ] || fail "B-E29 ps: expected exit 1, got $rc ($(cat "$tmp/out"))"
case $(cat "$tmp/out") in *"container が止まったと確かめられませんでした"*) ;; *) fail "B-E29 ps: unexpected output: $(cat "$tmp/out")" ;; esac
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "B-E29 ps: the record must be kept while docker ps fails"
[ ! -e "$tmp/gh/runners/4242" ] || fail "B-E29 ps: the registration must be deleted"
reached "B-E29 ps" dockerlog:CLIENT-DROP docker:stop
invariant "B-E29 ps"
converge "B-E29 ps"
# T11: 止める段が 1 回目だけ例外を出し、登録を消す thread の DELETE が返らない -> 例外の受け口が container を止めて後片付けを
# し、once の終わりに、残った gh を止める (process を残さない)
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf 'hang-once\n' > "$tmp/gh/mode-delete"
main_script='load ARGV.shift
first = true
original = CiRunner.method(:stop_until_exit)
CiRunner.define_singleton_method(:stop_until_exit) do |*a|
  if first
    first = false
    # 登録を消す thread が、返らない DELETE に入るのを待つ (偽の gh が置く目印。時間では決めない)。目印を確かめられ
    # なければ、別の exit code で止めて、この case を落とす
    200.times { break if File.exist?(ENV.fetch("TEST_MARKER")); sleep 0.05 }
    unless File.exist?(ENV.fetch("TEST_MARKER"))
      warn "T11: the hung DELETE marker was not seen"
      exit!(97)
    end
    File.write(ENV.fetch("RAISE_MARKER"), "") # 例外を出した印 (test が確かめる)
    raise "boom"
  end
  original.call(*a)
end
exit CiRunner.main(ARGV)'
test_marker="$tmp/gh/delete-hung"
run_case T11 running
main_script=
test_marker=
[ "$rc" -eq 1 ] || fail "T11: expected exit 1, got $rc"
ls "$tmp/docker" | grep -q '^stop-' || fail "T11: the container must be stopped"
[ ! -e "$tmp/gh/runners/4242" ] || fail "T11: the registration must be deleted by the settle"
[ -e "$tmp/gh/raised" ] || fail "T11: the injected exception was not raised (the case did not reach its target state)"
case $(cat "$tmp/out") in *"想定外の失敗で止めました (RuntimeError)"*) ;; *) fail "T11: the failure path was not taken: $(cat "$tmp/out")" ;; esac
reached T11 "gh:DELETE-MODE hang-once" docker:stop
converge T11
# T14 (must 1): JIT の設定が pipe の容量を超え、docker の client が stdin を読まない -> 書き込みで止まらず、TERM で止められる
reset
short=1
printf '30\n' > "$tmp/docker/run-seconds"
printf 'bigcfg\n' > "$tmp/gh/post-body"
touch "$tmp/docker/no-stdin"
run_case T14 running
short=
[ "$rc" -eq 1 ] || fail "T14: expected exit 1, got $rc"
ls "$tmp/docker" | grep -q '^stop-' || fail "T14: the container must be stopped"
[ ! -e "$tmp/gh/runners/4242" ] || fail "T14: the registration must be deleted"
[ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "T14: the record must be removed"
rm -f "$tmp/docker/no-stdin"
reached T14 "gh:POST-RESPONSE runner=hash id=4242 cfg=65536 end" docker:stop
for f in "$tmp"/docker/stdin-agent-tools-ci-*; do
  [ ! -s "$f" ] || fail "T14: the fake docker must not have read stdin (the case did not reach its target state)"
done
converge T14
# M26: 作った runner が一覧に出るのが遅れ、container は job を走らせずにすぐ終わる (exit 90) -> 名前で見つからなくても、
# 記録を残す (10 分の規則)。後から出た登録は cleanup が消す
reset
printf '90\n' > "$tmp/docker/run-exit"
printf '2\n' > "$tmp/gh/list-lag"
run_case M26 none
expect_rc 0 "M26"
[ -e "$tmp/gh/runners/4242" ] || fail "M26: the fake registration must still exist"
[ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "M26: the record must be kept while the runner is not found by name"
reached M26 "gh:LIST-LAG" "dockerlog:EXIT 90"
converge M26
# M27: 記録を書いた直後に TERM -> signal を受けたと確かめられるので、gh の POST を起動せず、記録だけ外す
reset
main_script='load ARGV.shift
original = CiRunner.method(:write_record)
CiRunner.define_singleton_method(:write_record) do |*a|
  ok = original.call(*a)
  Process.kill("TERM", Process.pid)
  sleep 0.3 # trap の handler が走るのを待つ
  ok
end
exit CiRunner.main(ARGV)'
start_once none
wait_bg
main_script=
[ "$rc" -eq 1 ] || fail "M27: expected exit 1, got $rc"
invariant M27
case $(cat "$tmp/out") in *"止める signal を受けたので runner を作りません"*) ;; *) fail "M27: unexpected output: $(cat "$tmp/out")" ;; esac
! posted || fail "M27: the POST must not be started after the signal"
[ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "M27: the record must be removed (nothing was created)"
converge M27
# M28: signal を確かめた後、gh の POST を起動する前に TERM が届く。gh は起動された後に止まる -> 作られたか分からないので、
# 記録を残す。止めた POST が後から効いた形 (記録の名前の登録が、後から一覧に出る) でも、記録があるので cleanup が消す
# (signal は任意の時点に届く。確かめた後の分は防げない)。偽の gh がどこまで進んだかに頼らないよう、偽の POST は何も
# 作らず、後から出る登録は test が置く
reset
printf 'stall\n' > "$tmp/gh/mode-post"
main_script='load ARGV.shift
original = CiRunner.method(:gh_call)
CiRunner.define_singleton_method(:gh_call) do |*a, **k|
  if a.include?("POST")
    Process.kill("TERM", Process.pid)
    sleep 0.3 # trap の handler が走るのを待つ
  end
  original.call(*a, **k)
end
exit CiRunner.main(ARGV)'
start_once none
wait_bg
main_script=
[ "$rc" -eq 1 ] || fail "M28: expected exit 1, got $rc"
case $(cat "$tmp/out") in *"止める signal を受けました"*) ;; *) fail "M28: unexpected output: $(cat "$tmp/out")" ;; esac
! docker_ran || fail "M28: no container may start"
rec=$(ls "$state" | grep '\.json$' || true)
[ -n "$rec" ] || fail "M28: the record must be kept (the registration may have been created)"
printf '%s' "${rec%.json}" > "$tmp/gh/runners/4242"
invariant M28
converge M28
# T16: docker の client だけが終わった直後、docker ps の呼び出しが 1 回目だけ例外を出す -> container が動いているかも
# しれないままなので、例外の受け口が名前で止める (印は起動の時点で立っている)
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf '1\n' > "$tmp/docker/client-drop"
main_script='load ARGV.shift
first = true
original = CiRunner.method(:container_running?)
CiRunner.define_singleton_method(:container_running?) do |*a|
  if first
    first = false
    File.write(ENV.fetch("RAISE_MARKER"), "") # 例外を出した印 (test が確かめる)
    raise "boom"
  end
  original.call(*a)
end
exit CiRunner.main(ARGV)'
start_once running
wait_bg
main_script=
[ "$rc" -eq 1 ] || fail "T16: expected exit 1, got $rc"
invariant T16
ls "$tmp/docker" | grep -q '^stop-' || fail "T16: the container must be stopped by name after the failure"
! ls "$tmp/docker" | grep -q '^running-' || fail "T16: the fake container must not look alive"
[ ! -e "$tmp/gh/runners/4242" ] || fail "T16: the registration must be deleted"
[ -e "$tmp/gh/raised" ] || fail "T16: the injected exception was not raised (the case did not reach its target state)"
case $(cat "$tmp/out") in *"想定外の失敗で止めました (RuntimeError)"*) ;; *) fail "T16: the failure path was not taken: $(cat "$tmp/out")" ;; esac
reached T16 docker:stop docker:ps dockerlog:CLIENT-DROP
converge T16
# T15 (should 1): docker の client だけが終わった後、名前で止める段が 1 回目だけ例外を出す -> 例外の受け口が名前で止める
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf '1\n' > "$tmp/docker/client-drop"
main_script='load ARGV.shift
first = true
original = CiRunner.method(:stop_until_gone)
CiRunner.define_singleton_method(:stop_until_gone) do |*a|
  if first
    first = false
    File.write(ENV.fetch("RAISE_MARKER"), "") # 例外を出した印 (test が確かめる)
    raise "boom"
  end
  original.call(*a)
end
exit CiRunner.main(ARGV)'
start_once running
wait_bg
main_script=
[ "$rc" -eq 1 ] || fail "T15: expected exit 1, got $rc"
invariant T15
ls "$tmp/docker" | grep -q '^stop-' || fail "T15: the container must be stopped by name after the failure"
! ls "$tmp/docker" | grep -q '^running-' || fail "T15: the fake container must not look alive"
[ -e "$tmp/gh/raised" ] || fail "T15: the injected exception was not raised (the case did not reach its target state)"
case $(cat "$tmp/out") in *"想定外の失敗で止めました (RuntimeError)"*) ;; *) fail "T15: the failure path was not taken: $(cat "$tmp/out")" ;; esac
reached T15 docker:stop docker:ps dockerlog:CLIENT-DROP
converge T15

# ---- serve を本物の子で流す (PR 2) -----------------------------------------------------------------------------------
# 間と期限の表は ci-runner-serve-test.sh が偽の子で見る。ここでは、子の command を差し替えずに、serve が本物の once と cleanup を
# 起こすことと、PR 1 の不変条件が serve の下でも保たれることを見る。
# RS1: container がすぐ終わる間は once を起こし直す。container が動いている間に serve に TERM を送ると、serve は once に TERM を
# 送り、once が container を止めて登録を消してから、serve が exit 0 で戻る
reset
printf '0.5\n' > "$tmp/docker/run-seconds"
serve_real_main='load ARGV.shift
{ SERVE_TICK_SECONDS: 0.05, SERVE_GAP_SECONDS: 1, SERVE_QUICK_SECONDS: 0.1, SERVE_CLEANUP_SECONDS: 2 }.each do |k, v|
  CiRunner.send(:remove_const, k)
  CiRunner.const_set(k, v)
end
exit CiRunner.main(ARGV)'
env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
  AGENT_TOOLS_CI_RUNNER_POLL_SECONDS=1 GH_REPO= GH_HOST= "$real_ruby" -e "$serve_real_main" -- "$src" serve > "$tmp/out" 2> "$tmp/err" < /dev/null &
bg=$!
# 最初の once が exit 0 で終わり、serve が次を起こすのを待つ
i=0
until grep -F -e "serve: kosako/example-private: once が exit 0 で終わりました" "$tmp/out" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -lt 400 ] || fail "RS1: the first once did not end with exit 0 (the case did not reach its target state): $(cat "$tmp/out")"
  sleep 0.05
done
# 次からの container は動き続ける。1 秒たっても同じ container が動いている (0.5 秒の container ではない) のを待つ
printf '30\n' > "$tmp/docker/run-seconds"
i=0
while :; do
  r=$(ls "$tmp/docker" | grep '^running-' | head -n 1 || true)
  if [ -n "$r" ]; then
    sleep 1
    [ -e "$tmp/docker/$r" ] && break
  fi
  i=$((i + 1))
  [ "$i" -lt 100 ] || fail "RS1: no long running container under serve (the case did not reach its target state): $(cat "$tmp/out")"
  sleep 0.1
done
sent=$(now_s)
kill -TERM "$bg"
wait_bg
[ "$rc" -eq 0 ] || fail "RS1: expected exit 0, got $rc ($(cat "$tmp/out"))"
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "RS1: serve must return soon after the once stops (took #{took.round(1)}s)" unless took < 15' -- "$sent" || fail "RS1: timing"
case $(cat "$tmp/out") in *"serve: kosako/example-private: once が exit 0 で終わりました"*) ;; *) fail "RS1: serve must restart the once after exit 0: $(cat "$tmp/out")" ;; esac
case $(cat "$tmp/out") in *"signal を受けたので container を止めました"*) ;; *) fail "RS1: the once must stop its container: $(cat "$tmp/out")" ;; esac
ls "$tmp/docker" | grep -q '^stop-' || fail "RS1: the container must be stopped"
[ ! -e "$tmp/gh/runners/4242" ] || fail "RS1: the registration must be deleted"
[ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "RS1: the records must be removed"
invariant RS1
converge RS1
# RS2: once を KILL で落とし、docker の client だけが残る -> 次の once は repo の lock を取れる (client は lock を継いでいない)
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
kill -KILL "$bg"
wait_bg 2>/dev/null
pgrep -f -- "$tmp/fake/docker --context colima-ci run" >/dev/null ||
  fail "RS2: the docker client must still be running (the case did not reach its target state)"
printf '0.5\n' > "$tmp/docker/run-seconds"
run once kosako/example-private
[ "$rc" -ne 3 ] || fail "RS2: the docker client of the killed once must not hold the repo lock"
expect_rc 0 RS2
kill_client || fail "RS2: the orphaned docker client must still be running"
invariant RS2
converge RS2

# ---- cleanup の個別の case ---------------------------------------------------------------------------------------
put_record() { # $1=名前  $2=何秒前に作ったか
  mkdir -p -m 700 "$state"
  ruby -rjson -e '
    r = { "repo" => "kosako/example-private", "name" => ARGV[1], "container" => ARGV[1], "created_at" => Time.now.to_i - ARGV[2].to_i }
    File.write(File.join(ARGV[0], "#{ARGV[1]}.json"), JSON.generate(r))
  ' -- "$state" "$1" "$2"
}
n1=agent-tools-ci-0000000000000001
# E27: 動いていない container の記録 (作ってから 10 分より後) -> 名前で見つけて消す
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
run cleanup
expect_rc 0 "E27"
[ ! -e "$tmp/gh/runners/7" ] && [ ! -e "$state/$n1.json" ] || fail "E27: the leftover must be cleaned"
reached E27 docker:ps "gh:DELETE 7"
# E28・B-E10: 持ち主の居ない記録 (lock を持つ once が無い) で container が動いている -> 止め、止まったと docker ps で確かめて
# から、登録を消して記録を外す (#803 の PR B。PR A までは残していた)
reset
put_record "$n1" 0
printf '%s' "$n1" > "$tmp/gh/runners/7"
touch "$tmp/docker/running-$n1"
run cleanup
expect_rc 0 "E28"
case $(cat "$tmp/out") in *"$n1 は記録を書いた once が居ないのに container が動いていたので、止めるのを試み、止まったと確かめました"*) ;; *) fail "E28: unexpected output: $(cat "$tmp/out")" ;; esac
grep -F -x -e "cleanup: kosako/example-private: $n1 の後片付けを済ませました (runner の登録を消し、記録を外した)" "$tmp/out" >/dev/null ||
  fail "E28: unexpected output: $(cat "$tmp/out")"
[ ! -e "$tmp/docker/running-$n1" ] && [ ! -e "$tmp/gh/runners/7" ] && [ ! -e "$state/$n1.json" ] ||
  fail "E28: the container must be stopped, then the registration and the record removed"
# 止めた後の docker ps (止まったと確かめる) が、DELETE より前にある
ruby -rjson -e '
  docker = File.readlines(ARGV[0]).map { |l| JSON.parse(l) }
  abort "E28: expected ps, stop, ps, got #{docker.map { |a| a[2] }}" unless docker.map { |a| a[2] } == %w[ps stop ps]
' -- "$tmp/docker/argv.log" || fail "E28: the order of the docker calls"
# 登録の DELETE は、止めた後 (stop の呼び出しより後の時刻)
ruby -e '
  at = ->(file, word) { File.readlines(file, chomp: true).grep(/ #{Regexp.escape(word)}\z/).map { |l| l.split(" ").first.to_f } }
  stop = at.call(ARGV[0], "STOP " + ARGV[2])
  delete = at.call(ARGV[1], "DELETE 7")
  abort "E28: expected one stop and one DELETE (#{stop.length}, #{delete.length})" unless stop.length == 1 && delete.length == 1
  abort "E28: the registration must be deleted after the stop" unless delete.first > stop.first
' -- "$tmp/docker/events.log" "$tmp/gh/events.log" "$n1" || fail "E28: the order of the stop and the DELETE"
reached E28 docker:stop "gh:DELETE 7"
# 空の repos は受ける (repo が 1 つの設定で、公開に切り替えるときに外した形)。check は何も出さず exit 0。gh を呼ばない
reset
write_conf '{ "docker_context" => "colima-ci", "image" => ARGV[0], "cpus" => 2, "memory_mb" => 4096, "pids" => 1024, "repos" => [] }'
run check
expect_rc 0 "empty repos check"
[ ! -s "$tmp/out" ] || fail "empty repos check: nothing may be printed: $(cat "$tmp/out")"
[ "$(calls "$tmp/gh")" -eq 0 ] || fail "empty repos check: gh must not be called"
run once kosako/example-private
expect_rc 2 "empty repos once"
! posted || fail "empty repos once: no runner may be created"
# 外した repo の残った記録は、空の repos のままの cleanup で片付く
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
run cleanup
expect_rc 0 "empty repos cleanup"
[ ! -e "$tmp/gh/runners/7" ] && [ ! -e "$state/$n1.json" ] || fail "empty repos cleanup: the leftover of the removed repo must be cleaned"
reached "empty repos cleanup" docker:ps "gh:DELETE 7"
# 名前で見つからない記録: 作ってから 10 分たつまで残し、たったら外す。ほかの名前の runner には触れない
reset
put_record "$n1" 0
printf 'someone-else' > "$tmp/gh/runners/9"
run cleanup
expect_rc 0 "young absent"
[ -e "$state/$n1.json" ] && [ -e "$tmp/gh/runners/9" ] || fail "young absent: the record and the other runner must be kept"
case $(cat "$tmp/out") in *"$n1 は container が動いていませんが、後から現れうるので、作ってから 10 分たつまで残します"*) ;; *) fail "young absent: unexpected output: $(cat "$tmp/out")" ;; esac
# B-E22: container が動いていない記録は、止めない
! docker_called stop && ! docker_called kill || fail "B-E22: a container that is not running must not be stopped"
reset
put_record "$n1" 3600
run cleanup
expect_rc 0 "old absent"
[ ! -e "$state/$n1.json" ] || fail "old absent: the record must be removed"
! docker_called stop && ! docker_called kill || fail "B-E23: a container that is not running must not be stopped"
# 同じ名前の runner が 2 つ・id が 0 -> どれも消さず、記録を残して知らせる
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
printf '%s' "$n1" > "$tmp/gh/runners/8"
run cleanup
expect_rc 1 "duplicate names"
[ -e "$tmp/gh/runners/7" ] && [ -e "$tmp/gh/runners/8" ] && [ -e "$state/$n1.json" ] || fail "duplicate names: nothing may be deleted"
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/0"
run cleanup
expect_rc 1 "zero id"
[ -e "$tmp/gh/runners/0" ] && [ -e "$state/$n1.json" ] || fail "zero id: nothing may be deleted"
# B-E08: docker に問い合わせられない -> 止めるのを試さず、動いているかもしれないものとして、登録は消し、記録を残して exit 1
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
touch "$tmp/docker/ps-fail"
run cleanup
expect_rc 1 "ps fails"
case $(cat "$tmp/out") in *"$n1 は docker に container を問い合わせられませんでした"*) ;; *) fail "ps fails: unexpected output: $(cat "$tmp/out")" ;; esac
case $(cat "$tmp/out") in *"$n1 は container が動いているかもしれないので、記録を残します"*) ;; *) fail "ps fails: unexpected output: $(cat "$tmp/out")" ;; esac
[ ! -e "$tmp/gh/runners/7" ] && [ -e "$state/$n1.json" ] || fail "ps fails: the registration must be deleted and the record kept"
! docker_called stop && ! docker_called kill || fail "ps fails: cleanup must not try to stop a container it cannot query"
reached "ps fails" docker:ps "gh:DELETE 7"
# B-E09: 問い合わせられず、登録も名前で見つからず、記録は 10 分より古い -> 古さで記録を外さない (container が残りうる)
reset
put_record "$n1" 3600
touch "$tmp/docker/ps-fail"
run cleanup
expect_rc 1 B-E09
[ -e "$state/$n1.json" ] || fail "B-E09: the record must be kept while the container may be running"
reached B-E09 docker:ps gh:LIST
# 一覧の gh が終わっても、孫の process が出力の pipe を持ち続ける -> 読み切りを待ち続けず、失敗として記録を残す
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
printf 'leak\n' > "$tmp/gh/mode-list"
t0=$(now_s)
run cleanup
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "leaked pipe: must not wait for the grandchild (took #{took.round(1)}s)" unless took < 15' -- "$t0" || fail "leaked pipe: timing"
expect_rc 1 "leaked pipe"
[ -e "$tmp/gh/runners/7" ] && [ -e "$state/$n1.json" ] || fail "leaked pipe: the runner and record must be kept"
reached "leaked pipe" "gh:LIST leak"
pkill -f -- "$tmp/fake/gh" || true
# 壊れた記録と、知らない key を持つ記録 -> 消さずに知らせる
reset
mkdir -p -m 700 "$state"
printf 'not json' > "$state/$n1.json"
run cleanup
expect_rc 1 "broken record"
# B-E06: 形の違う記録の値は、docker に渡らない
[ "$(calls "$tmp/docker")" -eq 0 ] || fail "B-E06: a broken record must not reach docker"
reset
put_record "$n1" 0
ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); r["id"] = 7; File.write(ARGV[0], JSON.generate(r))' -- "$state/$n1.json"
run cleanup
expect_rc 1 "record with an unknown key"
[ "$(calls "$tmp/docker")" -eq 0 ] || fail "B-E06: a record with an unknown key must not reach docker"
# B-E06: container の値が名前と違う記録 (形は正しい名前) -> 読めない記録として残し、その値を docker に渡さない
reset
put_record "$n1" 3600
ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); r["container"] = "victim"; File.write(ARGV[0], JSON.generate(r))' -- "$state/$n1.json"
touch "$tmp/docker/running-victim"
run cleanup
expect_rc 1 "B-E06 container"
[ "$(calls "$tmp/docker")" -eq 0 ] && [ -e "$state/$n1.json" ] || fail "B-E06: a record whose container differs from its name must not reach docker"

# ---- 記録ごとの lock (#803 の PR A) ----------------------------------------------------------------------------------
# case の ID は、#803 の PR A の期待値の表 (A-E01〜A-E30) と同じ番号。once は記録を置く前にその file の lock を取り、終わるまで
# 持つ。cleanup は、記録の lock を取れたもの (記録を書いた once が終わったもの) だけを扱い、repo の lock は取らない。
n2=agent-tools-ci-0000000000000002
busy_line() { printf '%s は once か別の cleanup が扱っているので残します' "$1"; }
stopped_line() { printf '%s は記録を書いた once が居ないのに container が動いていたので、止めるのを試み、止まったと確かめました' "$1"; }
out_has() { # $1=case  $2=出力にあるはずの語
  case $(cat "$tmp/out") in *"$2"*) ;; *) fail "$1: expected '$2' in the output: $(cat "$tmp/out")" ;; esac
}
# 偽の gh の一覧の呼び出しの数と、偽の docker の subcommand の呼び出しの数
gh_list_count() {
  if [ -f "$tmp/gh/events.log" ]; then grep -c -F -e ' LIST' "$tmp/gh/events.log" || true; else echo 0; fi
}
docker_count() { # $1=subcommand
  if [ -f "$tmp/docker/argv.log" ]; then grep -c -F -e "\"$1\"" "$tmp/docker/argv.log" || true; else echo 0; fi
}
# 背景の once が置いた記録の名前 (記録が 1 つのとき)
bg_record() {
  ls "$state" | grep '^agent-tools-ci-[0-9a-f]*\.json$' | sed 's/\.json$//'
}
wait_file() { # $1=file  $2=case
  i=0
  until [ -e "$1" ]; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "$2: $(basename "$1") did not appear (the case did not reach its target state)"
    sleep 0.05
  done
}
# A-E01: 記録を置いた後、POST の前で once が止まっている (持ち主が動いている) -> cleanup は lock を取れず、一覧も docker も
# 見ずに残す。A-E08: その once を KILL で落とす -> lock が外れ、cleanup は 10 分の規則で扱う
reset
test_marker="$tmp/placed"
main_script='load ARGV.shift
original = CiRunner.method(:write_record)
CiRunner.define_singleton_method(:write_record) do |*a|
  owner = original.call(*a)
  File.write(ENV.fetch("TEST_MARKER"), "") if owner
  sleep 30
  owner
end
exit CiRunner.main(ARGV)'
start_once none
wait_file "$tmp/placed" A-E01
main_script=
test_marker=
rec=$(bg_record)
[ -n "$rec" ] || fail "A-E01: the record must be visible"
lists=$(gh_list_count)
run cleanup
expect_rc 0 A-E01
out_has A-E01 "$(busy_line "$rec")"
[ -e "$state/$rec.json" ] || fail "A-E01: the record must be kept"
[ "$(gh_list_count)" -eq "$lists" ] && [ "$(docker_count ps)" -eq 0 ] ||
  fail "A-E01: cleanup must not look up the runner or the container of a record whose once is alive"
# A-E31 (review で足した組): 持ち主が動いたまま、記録が 10 分より古く、登録も一覧に無い -> 古さで lock を飛ばさず残す。
# 作った時刻は同じ file の中で書き換える (inode が変わらないので、once の lock は付いたまま)
ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); r["created_at"] -= 3600; File.write(ARGV[0], JSON.generate(r))' -- "$state/$rec.json"
run cleanup
expect_rc 0 A-E31
out_has A-E31 "$(busy_line "$rec")"
[ -e "$state/$rec.json" ] || fail "A-E31: an old record whose once is alive must be kept"
[ "$(gh_list_count)" -eq "$lists" ] && [ "$(docker_count ps)" -eq 0 ] ||
  fail "A-E31: cleanup must not look at an old record whose once is alive"
kill -KILL "$bg"
wait_bg 2>/dev/null
run cleanup
expect_rc 0 A-E08
# A-E31 で作った時刻を 10 分より前にしてあるので、lock が外れれば、名前で見つからない記録として外す
out_has A-E08 "$rec は名前で見つからず、作ってから 10 分たっているので、記録を外しました"
[ ! -e "$state/$rec.json" ] || fail "A-E08: the old record must be removed once its once is gone"
reached A-E08 "gh:LIST"
invariant A-E08
converge A-E08
# A-E02: POST の途中 (偽の gh が返らない) -> cleanup は lock を取れない。once を KILL で落とすと、POST の gh が動いたままでも
# lock は外れる (gh は lock を継いでいない。後から登録が出る形 A-E09 は、10 分の前提に任せる)
reset
printf 'stall\n' > "$tmp/gh/mode-post"
start_once post
rec=$(bg_record)
lists=$(gh_list_count)
run cleanup
expect_rc 0 A-E02
out_has A-E02 "$(busy_line "$rec")"
[ "$(gh_list_count)" -eq "$lists" ] || fail "A-E02: cleanup must not look up the runner of a record whose once is alive"
kill -KILL "$bg"
wait_bg 2>/dev/null
pgrep -f -- "$tmp/fake/gh" >/dev/null || fail "A-E02: the POST of the killed once must still be running (the case did not reach its target state)"
run cleanup
expect_rc 0 "A-E02 after KILL"
out_has "A-E02 after KILL" "$rec は container が動いていませんが、後から現れうるので、作ってから 10 分たつまで残します"
pkill -f -- "$tmp/fake/gh" || true
invariant A-E02
converge A-E02
# A-E03: container が動き、once が見張っている -> lock の取り合いとして残し、docker も一覧も見ない
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
rec=$(bg_record)
ps_before=$(docker_count ps)
lists=$(gh_list_count)
run cleanup
expect_rc 0 A-E03
out_has A-E03 "$(busy_line "$rec")"
[ "$(docker_count ps)" -eq "$ps_before" ] && [ "$(gh_list_count)" -eq "$lists" ] ||
  fail "A-E03: cleanup must not look at a record whose once is alive"
kill -TERM "$bg"
wait_bg
invariant A-E03
converge A-E03
# A-E04: once が自分の後片付け (DELETE) の途中 -> cleanup は lock を取れず、同じ登録を並べて消さない
reset
printf '0.3\n' > "$tmp/docker/run-seconds"
printf '3\n' > "$tmp/gh/delete-delay"
start_once none
i=0
until gh_event "DELETE-DELAY"; do
  i=$((i + 1))
  [ "$i" -lt 400 ] || fail "A-E04: the once did not reach its DELETE (the case did not reach its target state)"
  sleep 0.05
done
rec=$(bg_record)
[ -n "$rec" ] || fail "A-E04: the record must still be there during the DELETE of the once"
run cleanup
expect_rc 0 A-E04
out_has A-E04 "$(busy_line "$rec")"
wait_bg
expect_rc 0 "A-E04 once"
[ "$(grep -c -E ' DELETE [0-9]+$' "$tmp/gh/events.log")" -eq 1 ] || fail "A-E04: only the once may delete the registration"
[ ! -e "$state/$rec.json" ] || fail "A-E04: the once must remove its record"
invariant A-E04
converge A-E04
# A-E10・B-E03: once を KILL で落とし、docker の client と container が残る -> cleanup は lock を取れ (client は lock を継いで
# いない)、持ち主の居ない container を止め、止まったと確かめてから登録を消して記録を外す (#803 の PR B。PR A までは残していた)
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
rec=$(bg_record)
kill -KILL "$bg"
wait_bg 2>/dev/null
pgrep -f -- "$tmp/fake/docker --context colima-ci run" >/dev/null ||
  fail "A-E10: the docker client must still be running (the case did not reach its target state)"
run cleanup
expect_rc 0 A-E10
out_has A-E10 "$(stopped_line "$rec")"
out_has A-E10 "$rec の後片付けを済ませました"
[ ! -e "$state/$rec.json" ] && [ ! -e "$tmp/gh/runners/4242" ] || fail "A-E10: the registration and the record must be removed"
! ls "$tmp/docker" | grep -q '^running-' || fail "A-E10: the orphaned container must be stopped"
reached A-E10 docker:stop "gh:DELETE 4242"
invariant A-E10
# 止めた container の docker の client (偽の docker run) は、止まって終わる (invariant が、偽の process が残らないことを見る)
docker_event "EXIT 143" || fail "A-E10: the orphaned docker client must end after the container is stopped"
converge A-E10
# A-E12: KILL の後、container がもう止まっている -> 止めず (stop を呼ばない)、登録を消して記録を外す
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
rec=$(bg_record)
kill -KILL "$bg"
wait_bg 2>/dev/null
kill_client || fail "A-E12: the orphaned docker client must still be running (the case did not reach its target state)"
rm -f "$tmp/docker/running-$rec"
# 若い記録は、container が後から現れうるので残す (B-E31)。ここでは作った時刻を 10 分より前にする
ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); r["created_at"] -= 3600; File.write(ARGV[0], JSON.generate(r))' -- "$state/$rec.json"
run cleanup
expect_rc 0 A-E12
out_has A-E12 "$rec の後片付けを済ませました"
[ ! -e "$state/$rec.json" ] && [ ! -e "$tmp/gh/runners/4242" ] || fail "A-E12: the registration and the record must be removed"
[ "$(docker_count stop)" -eq 0 ] && [ "$(docker_count kill)" -eq 0 ] || fail "A-E12: a stopped container must not be stopped again"
case $(cat "$tmp/out") in *"$(stopped_line "$rec")"*) fail "A-E12: no stop may be reported for a stopped container" ;; esac
reached A-E12 "gh:DELETE 4242"
invariant A-E12
converge A-E12
# A-E20・A-E23・B-E25: 同じ repo の once が動いている間 (serve の起動の直後の形) に、持ち主の居ない古い記録が 2 つある。n1 は
# container も登録も無く、n2 は container が動いている -> 動いている once の記録と container には触れず、古い記録は repo の lock に
# 止められずに扱う (n2 の container は止めて片付ける。#803 の PR B)
reset
printf '30\n' > "$tmp/docker/run-seconds"
start_once running
rec=$(bg_record)
put_record "$n1" 3600
put_record "$n2" 3600
printf '%s' "$n2" > "$tmp/gh/runners/7"
touch "$tmp/docker/running-$n2"
run cleanup
expect_rc 0 A-E20
out_has A-E20 "$n1 は名前で見つからず、作ってから 10 分たっているので、記録を外しました"
out_has B-E25 "$(stopped_line "$n2")"
out_has B-E25 "$n2 の後片付けを済ませました"
out_has A-E23 "$(busy_line "$rec")"
[ ! -e "$state/$n1.json" ] && [ ! -e "$state/$n2.json" ] && [ -e "$state/$rec.json" ] ||
  fail "A-E20: the old records must be removed and the record of the running once kept"
[ -e "$tmp/docker/running-$rec" ] && [ ! -e "$tmp/docker/running-$n2" ] ||
  fail "B-E25: only the orphaned container may be stopped, not the one of the running once"
[ "$(grep -c -F -e " STOP $rec" "$tmp/docker/events.log" || true)" -eq 0 ] || fail "B-E25: the container of the running once must not be stopped"
kill -TERM "$bg"
wait_bg
invariant A-E20
converge A-E20
# A-E21・A-E22: 別の process (別の cleanup の形) が記録 n1 の lock を持つ -> n1 は扱わずに残し、n2 は扱う
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
put_record "$n2" 3600
rm -f "$tmp/held"
"$real_ruby" -e 'f = File.open(ARGV[0], File::RDONLY)
abort "A-E21: the holder could not lock" unless f.flock(File::LOCK_EX | File::LOCK_NB)
File.write(ARGV[1], "")
sleep 30' -- "$state/$n1.json" "$tmp/held" &
holder=$!
wait_file "$tmp/held" A-E21
run cleanup
kill "$holder" 2>/dev/null || true
wait "$holder" 2>/dev/null || true
holder=
expect_rc 0 A-E21
out_has A-E21 "$(busy_line "$n1")"
out_has A-E22 "$n2 は名前で見つからず、作ってから 10 分たっているので、記録を外しました"
[ -e "$state/$n1.json" ] && [ -e "$tmp/gh/runners/7" ] && [ ! -e "$state/$n2.json" ] ||
  fail "A-E21: the locked record and its registration must be kept, the other record removed"
! gh_event "DELETE 7" || fail "A-E21: the registration of a locked record must not be deleted"
converge A-E21
# A-E32 (review で足した組): 2 つの cleanup が同時に動く。1 つ目が同じ記録の DELETE の途中 (遅い DELETE) に 2 つ目を流す ->
# 2 つ目は lock を取れずに残し、DELETE は 1 回だけ
reset
put_record "$n1" 3600
printf '%s' "$n1" > "$tmp/gh/runners/7"
printf '3\n' > "$tmp/gh/delete-delay"
env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
  GH_REPO= GH_HOST= "$real_ruby" "$src" cleanup > "$tmp/out-first" 2> "$tmp/err-first" < /dev/null &
first=$!
i=0
until gh_event "DELETE-DELAY"; do
  i=$((i + 1))
  [ "$i" -lt 400 ] || fail "A-E32: the first cleanup did not reach its DELETE (the case did not reach its target state)"
  sleep 0.05
done
run cleanup
expect_rc 0 "A-E32 second"
out_has A-E32 "$(busy_line "$n1")"
first_rc=0
wait "$first" || first_rc=$?
first=
[ "$first_rc" -eq 0 ] || fail "A-E32: the first cleanup must succeed, got $first_rc ($(cat "$tmp/out-first"))"
grep -F -e "$n1 の後片付けを済ませました" "$tmp/out-first" >/dev/null || fail "A-E32: the first cleanup must clean the record: $(cat "$tmp/out-first")"
[ "$(grep -c -E ' DELETE [0-9]+$' "$tmp/gh/events.log")" -eq 1 ] || fail "A-E32: the registration must be deleted only once"
[ ! -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "A-E32: the record and the registration must be removed"
converge A-E32
# A-E25: 記録の path が symlink -> 開かずに、読めない記録として知らせて残す (先の file も残す)
reset
put_record "$n1" 3600
mv "$state/$n1.json" "$state/target.json"
ln -s target.json "$state/$n1.json"
run cleanup
expect_rc 1 A-E25
out_has A-E25 "読めない記録があります ($n1.json)"
[ -L "$state/$n1.json" ] && [ -f "$state/target.json" ] || fail "A-E25: the symlink and its target must be kept"
# A-E27: link の前に落ちた once の一時 file -> 記録として扱わない
reset
put_record "$n1" 3600
mv "$state/$n1.json" "$state/$n1.json.tmp-12345"
run cleanup
expect_rc 0 A-E27
[ ! -s "$tmp/out" ] || fail "A-E27: a temporary file must not be treated as a record: $(cat "$tmp/out")"
[ -e "$state/$n1.json.tmp-12345" ] || fail "A-E27: the temporary file must be kept"
# A-E28: once の一時 file と同じ名前の file がすでにある。D1: 記録と同じ名前の file がすでにある -> どちらも、その file を
# 消さず書き換えず、POST の前に exit 1 で止まる (link は上書きしない)
main_script='load ARGV.shift
original = CiRunner.method(:write_record)
CiRunner.define_singleton_method(:write_record) do |state, record|
  path = CiRunner.record_path(state, record)
  File.write(ENV.fetch("TEST_MARKER") == "tmp" ? "#{path}.tmp-#{Process.pid}" : path, "someone else\n")
  original.call(state, record)
end
exit CiRunner.main(ARGV)'
for form in tmp record; do
  reset
  test_marker=$form
  start_once none
  wait_bg
  [ "$rc" -eq 1 ] || fail "A-E28 $form: expected exit 1, got $rc ($(cat "$tmp/out"))"
  out_has "A-E28 $form" "state に記録できないので runner を作りません"
  ! posted || fail "A-E28 $form: no runner may be created"
  left=$(ls "$state" | grep '^agent-tools-ci-' || true)
  case $form in
    tmp) case $left in *.json.tmp-*) ;; *) fail "A-E28 tmp: the existing temporary file must be kept: $left" ;; esac ;;
    record) case $left in *.json) ;; *) fail "A-E28 record: the existing record must be kept: $left" ;; esac ;;
  esac
  [ "$(printf '%s\n' "$left" | grep -c '')" -eq 1 ] || fail "A-E28 $form: nothing else may be left: $left"
  [ "$(cat "$state/$left")" = "someone else" ] || fail "A-E28 $form: the existing file must not be rewritten"
done
main_script=
test_marker=
# A-E29: cleanup が記録を開いた後、lock を取る前に、path が別の file に替わる・消える -> 古い descriptor を根拠に扱わない
reset
put_record "$n1" 3600
ruby -e '
  load ARGV[0]
  path = File.join(ARGV[1], "#{ARGV[2]}.json")
  body = File.read(path)
  original = CiRunner.method(:parse_record)
  %w[replaced removed].each do |form|
    File.write(path, body) unless File.exist?(path)
    CiRunner.define_singleton_method(:parse_record) do |file, p|
      record = original.call(file, p)
      File.delete(p)
      File.write(p, body) if form == "replaced"
      record
    end
    called = false
    result, = CiRunner.with_record(path) { called = true; :removed }
    abort "A-E29 #{form}: expected :gone, got #{result.inspect}" unless result == :gone
    abort "A-E29 #{form}: the block must not be called" if called
    abort "A-E29 #{form}: the new file must be kept" if form == "replaced" && File.read(path) != body
  end
' -- "$src" "$state" "$n1" || fail "A-E29: a record replaced or removed before the lock"

# ---- 持ち主の居ない記録の container を止める (#803 の PR B) ------------------------------------------------------------
# case の ID は、#803 の PR B の期待値の表 (B-E01〜B-E30) と同じ番号。cleanup は、lock を取れた記録 (記録を書いた once が居ない)
# の container が動いていれば止め、止まったと docker ps で確かめてから後片付けをする。止める期限は、記録ごとに止め始めてから
# 60 秒。ここでは 5 秒、確かめ直しの間を 1 秒に縮めた cleanup を流す (load して定数を替える)。cleanup_give_up があれば、
# 止める期限をそれに替える (B-E13 は 6 秒)。
n3=agent-tools-ci-0000000000000003
short_cleanup='load ARGV.shift
give_up = Integer(ARGV.shift)
{ STOP_GIVE_UP_SECONDS: give_up, STOP_RETRY_SECONDS: 1 }.each { |k, v| CiRunner.send(:remove_const, k); CiRunner.const_set(k, v) }
exit CiRunner.main(ARGV)'
run_short_cleanup() {
  rc=0
  env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
    GH_REPO= GH_HOST= "$real_ruby" -e "$short_cleanup" -- "$src" "${cleanup_give_up:-5}" cleanup \
    > "$tmp/out" 2> "$tmp/err" < /dev/null || rc=$?
}
# 背景で cleanup を流す (本物の定数)。出力は $tmp/out-first、pid は $first
start_cleanup() {
  env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
    GH_REPO= GH_HOST= "$real_ruby" "$src" cleanup > "$tmp/out-first" 2> "$tmp/err-first" < /dev/null &
  first=$!
}
orphan() { # $1=名前  $2=runner の id。持ち主の居ない古い記録と、動いている container と、登録を置く
  put_record "$1" 3600
  printf '%s' "$1" > "$tmp/gh/runners/$2"
  touch "$tmp/docker/running-$1"
}
stop_calls() { # $1=名前。その container への stop と kill の呼び出しの数
  if [ -f "$tmp/docker/events.log" ]; then grep -c -E " STOP $1\$" "$tmp/docker/events.log" || true; else echo 0; fi
}
unconfirmed_line() { printf '%s の container が止まったと確かめられませんでした' "$1"; }
maybe_alive_line() { printf '%s は container が動いているかもしれないので、記録を残します' "$1"; }
took_under() { # $1=case  $2=始めの時刻  $3=上限の秒
  ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
    abort "#{ARGV[1]}: took #{took.round(1)}s (limit #{ARGV[2]}s)" unless took < ARGV[2].to_f' -- "$2" "$1" "$3" || fail "$1: timing"
}
wait_docker_event() { # $1=偽の docker の記録の語  $2=case
  i=0
  until docker_event "$1"; do
    i=$((i + 1))
    [ "$i" -lt 400 ] || fail "$2: no '$1' in the fake docker events (the case did not reach its target state)"
    sleep 0.05
  done
}
# B-E31 (review の round 1 で足した組): once が docker run の client を起動した後、container が現れる前に KILL される -> client は
# 残って、後から container を作る。cleanup は、作ってから 10 分たつまでは「動いていない」を信じず、登録は消し、記録を残す
# (exit 0)。後から現れた container は、10 分たった後の cleanup が止めて片付ける
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf '3\n' > "$tmp/docker/run-delay"
start_once none
wait_docker_event RUN-DELAY B-E31
rec=$(bg_record)
[ -n "$rec" ] || fail "B-E31: the record must be visible"
kill -KILL "$bg"
wait_bg 2>/dev/null
pgrep -f -- "$tmp/fake/docker --context colima-ci run" >/dev/null ||
  fail "B-E31: the docker client must still be running (the case did not reach its target state)"
[ ! -e "$tmp/docker/running-$rec" ] || fail "B-E31: the container must not be there yet (the case did not reach its target state)"
run cleanup
expect_rc 0 B-E31
out_has B-E31 "$rec は container が動いていませんが、後から現れうるので、作ってから 10 分たつまで残します"
[ -e "$state/$rec.json" ] && [ ! -e "$tmp/gh/runners/4242" ] || fail "B-E31: the registration must be deleted and the record kept"
! docker_called stop && ! docker_called kill || fail "B-E31: nothing may be stopped yet"
wait_file "$tmp/docker/running-$rec" B-E31
[ -e "$state/$rec.json" ] || fail "B-E31: the record must still be there when the container appears"
ruby -rjson -e 'r = JSON.parse(File.read(ARGV[0])); r["created_at"] -= 3600; File.write(ARGV[0], JSON.generate(r))' -- "$state/$rec.json"
run cleanup
expect_rc 0 "B-E31 later"
out_has "B-E31 later" "$(stopped_line "$rec")"
out_has "B-E31 later" "$rec は名前で見つからず、作ってから 10 分たっているので、記録を外しました"
[ ! -e "$state/$rec.json" ] && [ ! -e "$tmp/docker/running-$rec" ] || fail "B-E31: the late container must be stopped and the record removed"
reached B-E31 dockerlog:RUN-DELAY "gh:DELETE 4242" docker:stop
invariant B-E31
converge B-E31
# long job (review の round 5 で足した組): 10 分より長く動いた once。登録は job の後に GitHub の側で消え (auto-remove)、名前で
# 見つからず、作ってから 10 分たっている -> 記録を外して exit 0 (ふつうの成功)。10 分を 2 秒に縮め、container を 3 秒動かす
# (once は自分の記録の時刻を memory に持つので、file を書き換えても効かない)
reset
printf '3\n' > "$tmp/docker/run-seconds"
touch "$tmp/docker/auto-remove"
main_script='load ARGV.shift
CiRunner.send(:remove_const, :RECORD_GRACE_SECONDS)
CiRunner.const_set(:RECORD_GRACE_SECONDS, 2)
exit CiRunner.main(ARGV)'
start_once running
main_script=
rec=$(bg_record)
wait_bg
expect_rc 0 "long job"
[ ! -e "$state/$rec.json" ] || fail "long job: the record must be removed"
reached "long job" "gh:LIST"
invariant "long job"
# B-E11: docker stop は成功するが、次の docker ps はまだ動いていると返す -> 止まったと確かめるまで止め直す
reset
orphan "$n1" 7
printf 'running running' > "$tmp/docker/ps-seq"
run_short_cleanup
expect_rc 0 B-E11
out_has B-E11 "$(stopped_line "$n1")"
[ "$(stop_calls "$n1")" -eq 2 ] || fail "B-E11: cleanup must stop again while docker ps still shows the container (stops: $(stop_calls "$n1"))"
[ ! -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E11: the registration and the record must be removed"
reached B-E11 "dockerlog:PS running" "gh:DELETE 7"
invariant B-E11
# B-E12: docker stop が失敗し、docker kill が効く -> 止まったと確かめて後片付け
reset
orphan "$n1" 7
printf '1\n' > "$tmp/docker/stop-fail"
run_short_cleanup
expect_rc 0 B-E12
out_has B-E12 "$(stopped_line "$n1")"
[ ! -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E12: the registration and the record must be removed"
reached B-E12 docker:stop docker:kill
invariant B-E12
# B-E13: stop も kill も効かない -> 期限で止めるのをやめ、登録は消し、記録を残して exit 1。期限まで止め直す。
# 期限の残りが 2 秒を切った試しは、docker stop の猶予が 1 秒未満になるので kill だけになる。stop と kill の 4 回に届くには、
# 2 回目の試しを残り 2 秒以上のうちに始める。B-E13 だけは止める期限を 6 秒 (#910 の前の値) にし、1 回目の試しの偽の docker の
# 3 つの起動 (stop・kill・ps) に、1 秒の間を除いて約 3 秒を残す (期限 5 秒では約 2 秒で、CI の負荷で起動が遅れると 4 回に
# 届かない)。上限は、ほかの cleanup の case と同じく期限 + 4 秒
reset
orphan "$n1" 7
printf '99\n' > "$tmp/docker/stop-fail"
t0=$(now_s)
cleanup_give_up=6
run_short_cleanup
cleanup_give_up=
took_under B-E13 "$t0" 10
expect_rc 1 B-E13
out_has B-E13 "$(unconfirmed_line "$n1")"
out_has B-E13 "$(maybe_alive_line "$n1")"
[ -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] && [ -e "$tmp/docker/running-$n1" ] ||
  fail "B-E13: the record must be kept and the registration deleted while the container runs"
[ "$(stop_calls "$n1")" -ge 4 ] || fail "B-E13: cleanup must keep trying until the deadline (stops: $(stop_calls "$n1"))"
reached B-E13 docker:kill "gh:DELETE 7"
invariant B-E13
converge B-E13
# B-E13 delete (review の round 2 で足した組): 止まったと確かめられず、登録の DELETE も失敗する -> 2 つを別の行で出し (D7)、
# 登録と記録を残して exit 1
reset
orphan "$n1" 7
printf '99\n' > "$tmp/docker/stop-fail"
printf 'fail\n' > "$tmp/gh/mode-delete"
run_short_cleanup
expect_rc 1 "B-E13 delete"
# 2 つは別の行 (行の全体で照合する)
grep -F -x -e "cleanup: kosako/example-private: $(unconfirmed_line "$n1")" "$tmp/out" >/dev/null ||
  fail "B-E13 delete: the stop must be reported on its own line: $(cat "$tmp/out")"
grep -F -x -e "cleanup: kosako/example-private: $n1 は runner の登録を消せませんでした (一覧で確かめられないか、DELETE の失敗。記録を残します)" "$tmp/out" >/dev/null ||
  fail "B-E13 delete: the failed DELETE must be reported on its own line: $(cat "$tmp/out")"
[ -e "$state/$n1.json" ] && [ -e "$tmp/gh/runners/7" ] || fail "B-E13 delete: the record and the registration must be kept"
reached "B-E13 delete" docker:kill "gh:DELETE-MODE fail"
invariant "B-E13 delete"
converge "B-E13 delete"
# kept record (review の round 3 で足した組): 登録は無い (消せた・名前で見つからない古い記録) が、記録を外せない -> 登録を消した
# とは断定せず、記録を外せなかったと出して exit 1
for form in deleted absent; do
  reset
  put_record "$n1" 3600
  if [ "$form" = deleted ]; then printf '%s' "$n1" > "$tmp/gh/runners/7"; fi
  chmod 500 "$state"
  run cleanup
  chmod 700 "$state"
  expect_rc 1 "kept record $form"
  grep -F -x -e "cleanup: kosako/example-private: $n1 の記録を外せませんでした (runner の登録は、消したか、名前で見つからない)" "$tmp/out" >/dev/null ||
    fail "kept record $form: unexpected output: $(cat "$tmp/out")"
  [ -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "kept record $form: the record must be kept and no registration left"
  reached "kept record $form" gh:LIST
  if [ "$form" = deleted ]; then reached "kept record $form" "gh:DELETE 7"; fi
done
# lock fails (review の round 2 で足した組): 記録の lock を確かめられない (flock が失敗する) -> 扱わずに残し、そう出して exit 1。
# docker と gh は呼ばない
reset
orphan "$n1" 7
rc=0
env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
  GH_REPO= GH_HOST= "$real_ruby" -e '
  load ARGV[0]
  File.prepend(Module.new do
    def flock(*)
      raise Errno::ENOLCK
    end
  end)
  exit CiRunner.main(["cleanup"])
' -- "$src" > "$tmp/out" 2> "$tmp/err" < /dev/null || rc=$?
expect_rc 1 "lock fails"
out_has "lock fails" "$n1 は記録の lock を確かめられないので残します"
[ -e "$state/$n1.json" ] && [ -e "$tmp/gh/runners/7" ] || fail "lock fails: the record and the registration must be kept"
[ "$(calls "$tmp/docker")" -eq 0 ] && [ "$(calls "$tmp/gh")" -eq 0 ] || fail "lock fails: docker and gh must not be called"
# B-E14: docker stop が返らない -> 子の期限で切り、止める期限のうちに exit 1 で戻る
reset
orphan "$n1" 7
touch "$tmp/docker/stop-hang"
t0=$(now_s)
run_short_cleanup
# 上限は、期限 5 秒 + 期限の直前の docker ps の 1 秒 + 期限を過ぎた子を止める猶予 5 秒 + 起動の分 (docs の「約 66 秒」の縮めた形)
took_under B-E14 "$t0" 13
expect_rc 1 B-E14
out_has B-E14 "$(unconfirmed_line "$n1")"
[ -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E14: the record must be kept and the registration deleted"
reached B-E14 dockerlog:STOP-HANG
invariant B-E14
converge B-E14
# B-E14 (D5): 止める間の docker ps が返らない -> docker ps も止める期限までの残りで切り、期限のうちに exit 1 で戻る
reset
orphan "$n1" 7
printf 'running hang' > "$tmp/docker/ps-seq"
t0=$(now_s)
run_short_cleanup
took_under "B-E14 ps" "$t0" 13
expect_rc 1 "B-E14 ps"
out_has "B-E14 ps" "$(unconfirmed_line "$n1")"
[ -e "$state/$n1.json" ] || fail "B-E14 ps: the record must be kept"
reached "B-E14 ps" "dockerlog:PS hang"
invariant "B-E14 ps"
converge "B-E14 ps"
# B-E15: 止めるのが失敗する間に、container が自分で終わる -> docker ps で止まったと確かめ、後片付けに進む
reset
orphan "$n1" 7
printf '99\n' > "$tmp/docker/stop-fail"
printf 'running gone' > "$tmp/docker/ps-seq"
run_short_cleanup
expect_rc 0 B-E15
# 止めるのが失敗し、container が自分で終わった形でも、確かめた事実だけを出す (止めたとは断定しない。review の round 4)
grep -F -x -e "cleanup: kosako/example-private: $(stopped_line "$n1")" "$tmp/out" >/dev/null || fail "B-E15: unexpected output: $(cat "$tmp/out")"
[ ! -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E15: the registration and the record must be removed"
reached B-E15 "dockerlog:PS gone"
invariant B-E15
# B-E16 (D4): 止め始めた後の docker ps が 1 回失敗し、次は止まったと返す -> 失敗を「止まった」と読まず、確かめ直してから
# 後片付け
reset
orphan "$n1" 7
printf 'running fail' > "$tmp/docker/ps-seq"
run_short_cleanup
expect_rc 0 B-E16
out_has B-E16 "$(stopped_line "$n1")"
[ "$(stop_calls "$n1")" -eq 2 ] || fail "B-E16: a failed docker ps must not count as stopped (stops: $(stop_calls "$n1"))"
[ ! -e "$state/$n1.json" ] || fail "B-E16: the record must be removed after the container is confirmed gone"
reached B-E16 "dockerlog:PS fail"
invariant B-E16
# B-E17: 止め始めた後の docker ps が失敗し続ける -> 止まったと確かめられず、登録は消し、記録を残して exit 1
reset
orphan "$n1" 7
printf 'running' > "$tmp/docker/ps-seq"
touch "$tmp/docker/ps-fail"
t0=$(now_s)
run_short_cleanup
took_under B-E17 "$t0" 9
expect_rc 1 B-E17
out_has B-E17 "$(unconfirmed_line "$n1")"
[ -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E17: the record must be kept and the registration deleted"
reached B-E17 "dockerlog:PS running" docker:stop
invariant B-E17
converge B-E17
# B-E18・B-E24: 持ち主の居ない記録が 3 つ。n1 は止められず、n2 は止められ、n3 は container が無い -> n1 で期限を使い切っても、
# n2 は自分の期限で止める。n2 と n3 は片付け、cleanup 全体は exit 1
reset
orphan "$n1" 7
orphan "$n2" 8
put_record "$n3" 3600
printf '99\n' > "$tmp/docker/stop-fail-$n1"
t0=$(now_s)
run_short_cleanup
took_under B-E18 "$t0" 11
expect_rc 1 B-E18
out_has B-E18 "$(unconfirmed_line "$n1")"
out_has B-E18 "$(stopped_line "$n2")"
out_has B-E18 "$n2 の後片付けを済ませました"
out_has B-E24 "$n3 は名前で見つからず、作ってから 10 分たっているので、記録を外しました"
[ -e "$state/$n1.json" ] && [ ! -e "$state/$n2.json" ] && [ ! -e "$state/$n3.json" ] ||
  fail "B-E18: only the record of the container that could not be stopped may be kept"
[ -e "$tmp/docker/running-$n1" ] && [ ! -e "$tmp/docker/running-$n2" ] || fail "B-E18: n2 must be stopped even after n1 used up its deadline"
invariant B-E18
converge B-E18
# B-E19: 止まったと確かめた後、登録の DELETE が失敗する -> 記録を残して exit 1
reset
orphan "$n1" 7
printf 'fail\n' > "$tmp/gh/mode-delete"
run_short_cleanup
expect_rc 1 B-E19
out_has B-E19 "$(stopped_line "$n1")"
out_has B-E19 "$n1 は runner の登録を消せませんでした"
[ -e "$state/$n1.json" ] && [ -e "$tmp/gh/runners/7" ] && [ ! -e "$tmp/docker/running-$n1" ] ||
  fail "B-E19: the record and the registration must be kept after a failed DELETE"
invariant B-E19
converge B-E19
# B-E20・B-E21: 止めた後、登録が名前で見つからない -> 作ってから 10 分たつまでは残し (exit 0)、たっていれば外す
reset
put_record "$n1" 0
touch "$tmp/docker/running-$n1"
run_short_cleanup
expect_rc 0 B-E20
out_has B-E20 "$(stopped_line "$n1")"
out_has B-E20 "$n1 は名前で見つからないので、作ってから 10 分たつまで残します"
[ -e "$state/$n1.json" ] && [ ! -e "$tmp/docker/running-$n1" ] || fail "B-E20: a young record must be kept after the stop"
reset
put_record "$n1" 3600
touch "$tmp/docker/running-$n1"
run_short_cleanup
expect_rc 0 B-E21
out_has B-E21 "$(stopped_line "$n1")"
[ ! -e "$state/$n1.json" ] || fail "B-E21: an old record must be removed after the stop"
# B-E04: 2 つの cleanup が同時に動く。1 つ目が止めている途中 (遅い docker stop) に 2 つ目を流す -> 2 つ目は lock を取れずに
# 残し、止めるのは 1 つ目だけ
reset
orphan "$n1" 7
printf '2\n' > "$tmp/docker/stop-delay"
start_cleanup
wait_docker_event STOP-DELAY B-E04
run cleanup
expect_rc 0 "B-E04 second"
out_has B-E04 "$(busy_line "$n1")"
first_rc=0
wait "$first" || first_rc=$?
first=
[ "$first_rc" -eq 0 ] || fail "B-E04: the first cleanup must succeed, got $first_rc ($(cat "$tmp/out-first"))"
grep -F -e "$(stopped_line "$n1")" "$tmp/out-first" >/dev/null || fail "B-E04: the first cleanup must stop the container: $(cat "$tmp/out-first")"
[ "$(stop_calls "$n1")" -eq 1 ] || fail "B-E04: only one cleanup may stop the container (stops: $(stop_calls "$n1"))"
[ ! -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E04: the record and the registration must be removed"
invariant B-E04
# B-E26 (D2): TERM では、cleanup は動いている docker stop が終わるまで残り、lock も持ったまま -> 2 つ目は扱わない
reset
orphan "$n1" 7
printf '2\n' > "$tmp/docker/stop-delay"
start_cleanup
wait_docker_event STOP-DELAY "B-E26 TERM"
kill -TERM "$first"
run cleanup
expect_rc 0 "B-E26 TERM second"
out_has "B-E26 TERM" "$(busy_line "$n1")"
wait "$first" 2>/dev/null || true
first=
[ -e "$state/$n1.json" ] || fail "B-E26 TERM: the record must be kept when the cleanup is stopped"
invariant "B-E26 TERM"
converge "B-E26 TERM"
# B-E26 (D2): KILL で cleanup が止める途中で終わり、docker stop の子が残る -> lock は外れ、次の cleanup の止めと重なっても、
# 止まったと確かめてから後片付けをする
reset
orphan "$n1" 7
printf '3\n' > "$tmp/docker/stop-delay"
start_cleanup
wait_docker_event STOP-DELAY "B-E26 KILL"
kill -KILL "$first"
wait "$first" 2>/dev/null || true
first=
pgrep -f -- "$tmp/fake/docker --context colima-ci stop" >/dev/null ||
  fail "B-E26 KILL: the docker stop of the killed cleanup must still be running (the case did not reach its target state)"
[ -e "$state/$n1.json" ] || fail "B-E26 KILL: the record must be kept when the cleanup is killed"
run cleanup
expect_rc 0 "B-E26 KILL"
out_has "B-E26 KILL" "$(stopped_line "$n1")"
out_has "B-E26 KILL" "$n1 の後片付けを済ませました"
[ "$(stop_calls "$n1")" -eq 2 ] || fail "B-E26 KILL: the second cleanup must stop the container again (stops: $(stop_calls "$n1"))"
[ ! -e "$state/$n1.json" ] && [ ! -e "$tmp/gh/runners/7" ] || fail "B-E26 KILL: the record and the registration must be removed"
invariant "B-E26 KILL"

# ---- 公開範囲を判定できないとき (#824) ----------------------------------------------------------------------------------
# case の ID は、#824 の期待値の表 (V-E01〜V-E30) と同じ番号。動いている間の確かめで判定できない答えは、1 回では止めず、
# 確かめ直す。判定できない答えが 2 回以上続き、続いた最初の確かめを始めてから許す秒がたったら止める。public を示す返事は
# すぐ止める。確かめの間隔は 1 秒に縮める (判定できないときの確かめ直しも 1 秒になる)。V-E16・V-E14・V-E08 は、half_poll で
# poll_seconds を 0.5 秒に替えて流す (確かめ直しも 0.5 秒になる)
poll=1
out_count() { # $1=出力にあるはずの語。その行の数
  grep -c -F -e "$1" "$tmp/out" || true
}
no_stop_line() { # $1=case。container を止めた行が無い
  if grep -F -e "container を止めました" "$tmp/out" >/dev/null; then fail "$1: the container must not be stopped: $(cat "$tmp/out")"; fi
}
# 確かめの間隔を 0.5 秒にして once を流す。env は整数の秒だけを受けるので、load して poll_seconds を替える (判定できないときの
# 確かめ直しの間も、確かめの間隔との短い方なので 0.5 秒になる)。env の読み方は、R1 と V-E19 の helper の表と、poll=1 のままの
# case (V-E17・V-E15・F1・V-E23・V-E28) が見る
half_poll='load ARGV.shift
CiRunner.define_singleton_method(:poll_seconds) { 0.5 }
exit CiRunner.main(ARGV)'
run_half_poll() {
  main_script=$half_poll
  start_once none
  wait_bg
  main_script=
}
# 最後の判定できない答えの後に、private の確かめがある (container が、失敗の後の確かめまで動いていた)。$1=case
private_after_failure() {
  ruby -e '
    ev = File.readlines(ARGV[0]).map(&:split).select { |_, w| w == "VIS" }.map { |e| e[2] }
    i = ev.rindex { |v| v != "private" } or abort "#{ARGV[1]}: no failed check"
    abort "#{ARGV[1]}: no private check after the last failure (the case did not reach its target state)" unless ev[(i + 1)..-1].include?("private")
  ' -- "$tmp/gh/events.log" "$1" || fail "$1: reached"
}
# V-E16・V-E25: 判定できない答えが 1 回だけで、次に private -> 止めずに続け、container が自分で終わって exit 0
reset
printf '2.5\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nfail\nprivate\n' > "$tmp/gh/vis-seq"
run_half_poll
expect_rc 0 V-E16
[ "$(out_count '公開範囲を確かめられませんでした (gh の exit 1)。0.5 秒後に確かめ直します')" -eq 1 ] ||
  fail "V-E16: one failed check must be reported once: $(cat "$tmp/out")"
no_stop_line V-E16
reached V-E16 "gh:VIS fail" "dockerlog:EXIT 0"
private_after_failure V-E16
converge V-E16
# V-E16 (#824 の D3): 許す秒 (1 秒) より長くかかった (2 秒) 1 回の判定できない答えでも、1 回では止めない
unknown=1
reset
printf '5\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nslow-fail\nprivate\n' > "$tmp/gh/vis-seq"
run_half_poll
expect_rc 0 "V-E16 slow"
[ "$(out_count '公開範囲を確かめられませんでした (gh の exit 1)')" -eq 1 ] || fail "V-E16 slow: one failed check must be reported once: $(cat "$tmp/out")"
no_stop_line "V-E16 slow"
reached "V-E16 slow" "gh:VIS slow-fail"
private_after_failure "V-E16 slow"
converge "V-E16 slow"
unknown=
# V-E14・V-E06: 判定できないと private が交互に来る -> private で数え直すので、許す秒 (1 秒) を超えて続いても止めない
unknown=1
reset
printf '5.5\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nfail\nprivate\nfail\nprivate\nfail\nprivate\n' > "$tmp/gh/vis-seq"
run_half_poll
expect_rc 0 V-E14
[ "$(out_count '公開範囲を確かめられませんでした')" -eq 3 ] || fail "V-E14: three failed checks must be reported: $(cat "$tmp/out")"
no_stop_line V-E14
[ "$(grep -c -F -e ' VIS private' "$tmp/gh/events.log")" -ge 5 ] || fail "V-E14: the private answers between the failures must be reached"
converge V-E14
# V-E17・V-E18・V-E27: 判定できない答えが続く -> 許す秒 (3 秒) を過ぎた後の判定できない答えで止め、登録を消して記録を外す
unknown=3
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nfail\n' > "$tmp/gh/vis-seq"
t0=$(now_s)
run once kosako/example-private
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "V-E17: must wait the allowed seconds, then stop (took #{took.round(1)}s)" unless took > 4 && took < 15' -- "$t0" || fail "V-E17: timing"
expect_rc 1 V-E17
out_has V-E17 "公開範囲を 3 秒のあいだ確かめられなかったので container を止めました (最後は gh の exit 1)"
[ "$(out_count '公開範囲を確かめられませんでした (gh の exit 1)')" -ge 2 ] || fail "V-E17: each failed check must be reported: $(cat "$tmp/out")"
[ ! -e "$tmp/gh/runners/4242" ] && [ -z "$(ls "$state" | grep '\.json$' || true)" ] ||
  fail "V-E27: the registration and the record must be removed"
reached V-E17 docker:stop "gh:DELETE 4242"
invariant V-E17
converge V-E17
# V-E15: 判定できない答えの後に public -> 許す秒 (30 秒) を待たずに、すぐ止める
unknown=30
reset
printf '60\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nfail\npublic\n' > "$tmp/gh/vis-seq"
t0=$(now_s)
run once kosako/example-private
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "V-E15: a public answer must stop at once (took #{took.round(1)}s)" unless took < 15' -- "$t0" || fail "V-E15: timing"
expect_rc 1 V-E15
out_has V-E15 "public を示す返事が返ったので container を止めました"
public_stop_gap V-E15 public
reached V-E15 "gh:VIS fail" "gh:VIS public" docker:stop
converge V-E15
# F1: 名前の違う返事 (rename の後の redirect の形) でも、public を示す値があれば、許す秒を待たずにすぐ止める
reset
printf '60\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\npublic-renamed\n' > "$tmp/gh/vis-seq"
t0=$(now_s)
run once kosako/example-private
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "F1: a public-looking answer must stop at once (took #{took.round(1)}s)" unless took < 15' -- "$t0" || fail "F1: timing"
expect_rc 1 F1
out_has F1 "public を示す返事が返ったので container を止めました"
public_stop_gap F1 public-renamed
reached F1 "gh:VIS public-renamed" docker:stop
converge F1
unknown=
# V-E08・V-E12・V-E13: 失敗の種類 (404、JSON でない、値の欠けた返事、名前の違う private) を 1 行ずつ出し、gh の error の
# 本文は出さない。どれも public を示す値が無いので、1 回では止めない
for pair in 'notfound:gh の exit 1 (HTTP 404)' 'garbage:返事が JSON でない' 'partial:返事の形が違う' 'private-renamed:返事の名前が違う'; do
  kind=${pair%%:*}
  label=${pair#*:}
  reset
  printf '2.5\n' > "$tmp/docker/run-seconds"
  printf 'private\nprivate\n%s\nprivate\n' "$kind" > "$tmp/gh/vis-seq"
  run_half_poll
  expect_rc 0 "V-E08 $kind"
  [ "$(out_count "公開範囲を確かめられませんでした ($label)。")" -eq 1 ] || fail "V-E08 $kind: unexpected output: $(cat "$tmp/out")"
  no_stop_line "V-E08 $kind"
  if grep -F -e "Not Found" -e "Server Error" -e "not json" "$tmp/out" "$tmp/err" >/dev/null; then fail "V-E08 $kind: the gh body must not be printed"; fi
  reached "V-E08 $kind" "gh:VIS $kind"
  private_after_failure "V-E08 $kind"
  converge "V-E08 $kind"
done
# V-E23: 判定できない答えの後の確かめ直しを待つ間に TERM -> 許す秒を待たずに、signal として止める
reset
printf '60\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nfail\n' > "$tmp/gh/vis-seq"
start_once running
i=0
until grep -F -e "公開範囲を確かめられませんでした (gh の exit 1)。" "$tmp/out" >/dev/null 2>&1; do
  i=$((i + 1))
  [ "$i" -lt 400 ] || fail "V-E23: the failed answer was not received (the case did not reach its target state)"
  sleep 0.05
done
t0=$(now_s)
kill -TERM "$bg"
wait_bg
ruby -e 'took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - ARGV[0].to_f
  abort "V-E23: a signal must stop at once (took #{took.round(1)}s)" unless took < 15' -- "$t0" || fail "V-E23: timing"
[ "$rc" -eq 1 ] || fail "V-E23: expected exit 1, got $rc"
out_has V-E23 "signal を受けたので container を止めました"
invariant V-E23
converge V-E23
# V-E28: 判定できない状態で止め、同じ途切れで一覧も失敗する -> 登録を消せないので記録を残して exit 1。後の cleanup が消す
unknown=3
reset
printf '30\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nfail\n' > "$tmp/gh/vis-seq"
printf 'fail\n' > "$tmp/gh/mode-list"
run once kosako/example-private
expect_rc 1 V-E28
out_has V-E28 "公開範囲を 3 秒のあいだ確かめられなかったので container を止めました"
out_has V-E28 "runner の登録を消せませんでした (記録を残します。cleanup で消します)"
[ -e "$tmp/gh/runners/4242" ] && [ -n "$(ls "$state" | grep '\.json$' || true)" ] || fail "V-E28: the registration and the record must be kept"
reached V-E28 docker:stop "gh:LIST fail"
invariant V-E28
converge V-E28
unknown=
# V-E03・V-E05: 起動の前の確かめで判定できない -> 確かめ直さずに起動しない (今のまま)。出力に失敗の種類を足す
reset
printf 'fail\n' > "$tmp/gh/vis-seq"
run once kosako/example-private
expect_rc 1 V-E03
out_has V-E03 "unknown (gh の exit 1) なので runner を作りません"
! posted || fail "V-E03: no runner may be created"
reset
printf 'private\nfail\n' > "$tmp/gh/vis-seq"
run once kosako/example-private
expect_rc 1 V-E05
out_has V-E05 "作った直後の確かめで unknown (gh の exit 1) だったので止めます"
! docker_ran || fail "V-E05: no container may start"
converge V-E05
reset
printf 'private\npublic\n' > "$tmp/gh/vis-seq"
run once kosako/example-private
expect_rc 1 "V-E05 public"
out_has "V-E05 public" "作った直後の確かめで public だったので止めます"
converge "V-E05 public"
# V-E03・V-E05 (#825 の review): 起動の前の確かめで、名前の違う public の返事 -> 判定できないでなく、public を示す返事と出す
reset
printf 'public-renamed\n' > "$tmp/gh/vis-seq"
run once kosako/example-private
expect_rc 1 "V-E03 hint"
out_has "V-E03 hint" "public を示す返事 (返事の名前が違う) なので runner を作りません"
! posted || fail "V-E03 hint: no runner may be created"
reset
printf 'private\npublic-renamed\n' > "$tmp/gh/vis-seq"
run once kosako/example-private
expect_rc 1 "V-E05 hint"
out_has "V-E05 hint" "作った直後の確かめで public を示す返事 (返事の名前が違う) だったので止めます"
! docker_ran || fail "V-E05 hint: no container may start"
converge "V-E05 hint"
# V-E23 (作る前): 作る前の確かめの最中に TERM -> 確かめを止め、種類を「signal で gh を止めた」として出し、runner を作らない
reset
printf 'hang\n' > "$tmp/gh/vis-seq"
start_once vishang
kill -TERM "$bg"
wait_bg
[ "$rc" -eq 1 ] || fail "V-E23 before: expected exit 1, got $rc"
out_has "V-E23 before" "unknown (signal で gh を止めた) なので runner を作りません"
! posted || fail "V-E23 before: no runner may be created"
# V-E19: 判定できない答えの後は、確かめの間隔 (6 秒に縮める) より短い確かめ直しの間で確かめ直す。確かめ直しの間 (本物は
# 10 秒) は process の中で 4 秒に縮める。本物の 10 秒と、確かめの間隔との短い方を取ることは、下の unknown_retry_seconds の
# helper の表が固定する。間は、判定できない答えを受けた時から数える。偽の gh は 2 秒かかって失敗するので、gh を起動した時刻の
# 差は約 6 秒になる (確かめを始めた時から数えると約 4 秒、確かめの間隔で確かめ直すと約 8 秒)
poll=6
reset
printf '16\n' > "$tmp/docker/run-seconds"
printf 'private\nprivate\nslow-fail\nprivate\n' > "$tmp/gh/vis-seq"
main_script='load ARGV.shift
CiRunner.send(:remove_const, :UNKNOWN_RETRY_SECONDS)
CiRunner.const_set(:UNKNOWN_RETRY_SECONDS, 4)
exit CiRunner.main(ARGV)'
start_once none
wait_bg
main_script=
expect_rc 0 V-E19
out_has V-E19 "公開範囲を確かめられませんでした (gh の exit 1)。4 秒後に確かめ直します"
ruby -e '
  ev = File.readlines(ARGV[0]).map(&:split).select { |_, k, _| k == "VIS" }
  at = ev.index { |e| e[2] == "slow-fail" } or abort "V-E19: no failed check (the case did not reach its target state)"
  abort "V-E19: no retry after the failed check" unless ev[at + 1]
  gap = ev[at + 1][0].to_f - ev[at][0].to_f
  abort "V-E19: the retry must start about 4 seconds after the failed answer (gap #{gap.round(1)}s)" unless gap > 5.5 && gap < 7.5
' -- "$tmp/gh/events.log" || fail "V-E19: the retry interval"
converge V-E19
poll=
# V-E08〜V-E13・V-E21・V-E22: 失敗の種類の決まった言い方 (本文を出さない)、公開範囲の分け方、env の読み方を、helper を直接呼んで見る
ruby -rrbconfig -e '
  load ARGV[0]
  status = ->(code) { Process.wait2(Process.spawn(RbConfig.ruby, "-e", "exit #{code}"))[1] }
  signaled = Process.wait2(Process.spawn(RbConfig.ruby, "-e", "Process.kill(%q(KILL), Process.pid); sleep 5"))[1]
  { ["", "SECRET (HTTP 404)", status.call(1), nil] => [:not_found, "gh の exit 1 (HTTP 404)"],
    ["", "SECRET", status.call(3), nil] => [:failed, "gh の exit 3"],
    ["", "SECRET", signaled, nil] => [:failed, "gh が signal で終わった"],
    ["", "", nil, :timeout] => [:aborted, "gh が期限までに終わらない"],
    ["", "", nil, :interrupted] => [:aborted, "signal で gh を止めた"],
    ["", "", nil, :start] => [:aborted, "gh を起動できない"],
    ["", "", nil, :unread] => [:aborted, "gh の出力が閉じない"],
    ["SECRET not json", "", status.call(0), nil] => [:failed, "返事が JSON でない"],
    ["{}", "", status.call(0), nil] => [:ok, nil] }.each do |child, (code, failure)|
    CiRunner.define_singleton_method(:run_child) { |*_a, **_k| child }
    _data, got_code, got_failure = CiRunner.gh_call("repos/kosako/example-private")
    abort "V-E08: #{child.inspect} must be #{[code, failure].inspect}, got #{[got_code, got_failure].inspect}" unless [got_code, got_failure] == [code, failure]
  end
  name = "kosako/example-private"
  { { "full_name" => name, "private" => true, "visibility" => "private" } => ["private", nil, false],
    { "full_name" => name, "private" => false, "visibility" => "public" } => ["public", nil, true],
    { "full_name" => name, "private" => true, "visibility" => "public" } => ["unknown", "返事の形が違う", true],
    { "full_name" => name, "private" => false } => ["unknown", "返事の形が違う", true],
    { "full_name" => name, "private" => true } => ["unknown", "返事の形が違う", false],
    { "full_name" => "#{name}-renamed", "private" => false, "visibility" => "public" } => ["unknown", "返事の名前が違う", true],
    { "full_name" => "#{name}-renamed", "private" => true, "visibility" => "private" } => ["unknown", "返事の名前が違う", false],
    [] => ["unknown", "返事の形が違う", false] }.each do |body, want|
    CiRunner.define_singleton_method(:run_child) { |*_a, **_k| [JSON.generate(body), "", status.call(0), nil] }
    got = CiRunner.check_visibility(name)
    abort "V-E13: #{body.inspect} must be #{want.inspect}, got #{got.inspect}" unless got == want
  end
  { "" => 120, "1" => 1, "7" => 7, "120" => 120, "121" => 120, "0" => 120, "-1" => 120, "x" => 120, "3.5" => 120 }.each do |value, want|
    ENV["AGENT_TOOLS_CI_RUNNER_UNKNOWN_SECONDS"] = value
    got = CiRunner.unknown_give_up_seconds
    abort "V-E21: unknown_give_up_seconds for #{value.inspect} must be #{want}, got #{got}" unless got == want
  end
  { "" => 10, "1" => 1, "10" => 10, "40" => 10 }.each do |value, want|
    ENV["AGENT_TOOLS_CI_RUNNER_POLL_SECONDS"] = value
    got = CiRunner.unknown_retry_seconds
    abort "V-E19: unknown_retry_seconds for poll #{value.inspect} must be #{want}, got #{got}" unless got == want
  end
' -- "$src" || fail "V-E08: the failure kinds, the visibility split and the env"

# ---- helper を直接呼ぶ case ----------------------------------------------------------------------------------------
# R1: 動いている間の確かめの間隔は 40 秒が上限。確かめの gh の期限は 20 秒 (M22 は process の中で縮めて流すので、本物の値を
# ここで固定する)
ruby -e '
  load ARGV[0]
  abort "M22: the visibility check timeout must be 20 seconds" unless CiRunner::VISIBILITY_TIMEOUT_SECONDS == 20
  { "3600" => 40, "41" => 40, "40" => 40, "1" => 1, "0" => 40, "x" => 40 }.each do |value, want|
    ENV["AGENT_TOOLS_CI_RUNNER_POLL_SECONDS"] = value
    got = CiRunner.poll_seconds
    abort "R1: poll_seconds for #{value} must be #{want}, got #{got}" unless got == want
  end
' -- "$src" || fail "R1: the poll interval must be capped at 40 seconds, and the visibility check timeout must be 20 seconds"
# 子の待ちには期限がある
ruby -e '
  load ARGV[0]
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  _o, _e, status = CiRunner.run_child(["sleep", "30"], timeout: 1)
  took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
  abort "R4: a timed-out child must give a nil status" unless status.nil?
  abort "R4: the timeout must stop the child promptly (#{took})" unless took < 10
' -- "$src" || fail "R4: run_child must time out"
# T1: 検知の期限は、返らない gh と返らない docker が同時にあっても効く (上限を 6 秒・あきらめを 2 秒にして呼ぶ。docker stop は
# 猶予 2 秒で呼ばれる)
reset
touch "$tmp/docker/stop-hang"
printf 'hang\n' > "$tmp/gh/mode-list"
env PATH="$tmp/fake:$PATH" GH_REPO= GH_HOST= ruby -e '
  load ARGV[0]
  { STOP_GIVE_UP_SECONDS: 6, ABANDON_SECONDS: 2 }.each { |k, v| CiRunner.send(:remove_const, k); CiRunner.const_set(k, v) }
  CiRunner.instance_variable_set(:@interrupted, true)
  pid = Process.spawn("sleep", "60")
  record = { "repo" => "kosako/example-private", "name" => "agent-tools-ci-0000000000000002", "container" => "agent-tools-ci-0000000000000002" }
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  result = CiRunner.wait_container({ "docker_context" => "colima-ci" }, "kosako/example-private", { record: record, pid: pid })
  took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t
  abort "T1: expected :stop_failed, got #{result}" unless result == :stop_failed
  abort "T1: the detection deadline must bound everything (took #{took.round(1)}s)" unless took < 10
' -- "$src" || fail "T1: the detection deadline must apply to gh and docker together"
reached T1 "gh:LIST-HANG" docker:stop dockerlog:STOP-HANG
rm -f "$tmp/docker/stop-hang" "$tmp/gh/mode-list"
# T2: 想定外の例外 (動いている間の確かめで raise) -> container を止め、名前で消して記録を外す
reset
printf '30\n' > "$tmp/docker/run-seconds"
rc=0
env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
  AGENT_TOOLS_CI_RUNNER_POLL_SECONDS=1 GH_REPO= GH_HOST= RAISE_MARKER="$tmp/gh/raised" "$real_ruby" -e '
  load ARGV[0]
  calls = 0
  original = CiRunner.method(:check_visibility)
  CiRunner.define_singleton_method(:check_visibility) do |*a, **k|
    calls += 1
    if calls == 3
      File.write(ENV.fetch("RAISE_MARKER"), "") # 例外を出した印 (test が確かめる)
      raise "boom"
    end
    original.call(*a, **k)
  end
  exit CiRunner.main(["once", "kosako/example-private"])
' -- "$src" > "$tmp/out" 2> "$tmp/err" || rc=$?
[ "$rc" -eq 1 ] || fail "T2: expected exit 1, got $rc ($(cat "$tmp/out"))"
case $(cat "$tmp/out") in *"想定外の失敗で止めました (RuntimeError)"*) ;; *) fail "T2: unexpected output: $(cat "$tmp/out")" ;; esac
ls "$tmp/docker" | grep -q '^stop-' || fail "T2: the container must be stopped"
[ ! -e "$tmp/gh/runners/4242" ] && [ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "T2: the runner and record must be cleaned up"
[ -e "$tmp/gh/raised" ] || fail "T2: the injected exception was not raised (the case did not reach its target state)"
reached T2 docker:stop "gh:DELETE 4242"
invariant T2
# T9: T2 に加えて、例外の後は出力も失敗する -> 出力より先に container を止めて後片付けをする
reset
printf '30\n' > "$tmp/docker/run-seconds"
rc=0
env PATH="$tmp/fake:$PATH" HOME="$tmp/home" AGENT_TOOLS_CI_RUNNER_CONFIG="$conf" AGENT_TOOLS_CI_RUNNER_STATE_DIR="$state" \
  AGENT_TOOLS_CI_RUNNER_POLL_SECONDS=1 GH_REPO= GH_HOST= RAISE_MARKER="$tmp/gh/raised" "$real_ruby" -e '
  load ARGV[0]
  broken = Object.new
  def broken.puts(*args)
    raise IOError, "closed stream" if $broken
    STDOUT.puts(*args)
  end
  calls = 0
  original = CiRunner.method(:check_visibility)
  CiRunner.define_singleton_method(:check_visibility) do |*a, **k|
    calls += 1
    if calls == 3
      $broken = true
      File.write(ENV.fetch("RAISE_MARKER"), "") # 例外を出した印 (test が確かめる)
      raise "boom"
    end
    original.call(*a, **k)
  end
  exit CiRunner.main(["once", "kosako/example-private"], out: broken)
' -- "$src" > "$tmp/out" 2> "$tmp/err" || rc=$?
[ "$rc" -eq 1 ] || fail "T9: expected exit 1, got $rc ($(cat "$tmp/out"))"
ls "$tmp/docker" | grep -q '^stop-' || fail "T9: the container must be stopped before any output"
[ ! -e "$tmp/gh/runners/4242" ] && [ -z "$(ls "$state" | grep '\.json$' || true)" ] || fail "T9: the runner and record must be cleaned up"
[ -e "$tmp/gh/raised" ] || fail "T9: the injected exception was not raised (the case did not reach its target state)"
reached T9 docker:stop "gh:DELETE 4242"
invariant T9

# ---- 使い方の誤り --------------------------------------------------------------------------------------------------
reset
for args in "" "bogus" "check extra" "once" "once a/b c/d" "cleanup extra"; do
  # shellcheck disable=SC2086 # args は空白で分けて渡す
  run $args
  expect_rc 2 "usage [$args]"
done

echo "ok: ci-runner self-test"
