#!/bin/sh
# scripts/tests/lib/run-all.rb (test を並べて走らせる runner。#726) の self-test。
# - T1: 引数と、走らせる test の拾い方 (直下の *.sh の file だけ、名前の順)。
# - T2: 終わり方 (成功、失敗、signal、起動できない) の 2 本の組の全部と、並べる数の全部で、exit code と出力の規則。
#   1 本が失敗しても残りを走らせること、走らせた数を数えることも、この組で見る。LANE の test の終わり方も、同じ規則で見る。
# - T3: 同時に走ること、並べても出力が混ざらないこと、stdin が空なこと。
# - T4: 単独で走らせる test の表 (ほかが終わった後に 1 本ずつ、無い名前は exit 2、--dir では使わない)。
# - T5: INT と TERM で、走っている test の子まで止まること (LANE の test を含む位置の全部でも)。
# - T6: workflow が runner を呼び、job の名前と必要な check の一覧が合うこと。
# - T7: test に RUBYOPT の --disable-gems を足して渡し、先に設定された RUBYOPT を残すこと (#910)。
# - T8: 並べる数に数えない test の表 (LANE。最初から pool の横で走る、pool は LANE の test が走る間も終わった後も
#   数を守る、ALONE は LANE の終わりを待つ、数える、止める、表の検査。#910)。数を守ることと、ALONE が待つことは、
#   題材の印に加えて、runner 自身の行の順 (start: と --- L/) でも見る。
# - T9: 先に起動する test の表 (ORDER。表の順に先に起動し、残りは名前の順、表の検査。#910)。
# 3 つの表は --dir では使わない。使えば、表の名前が --dir の dir に無いので exit 2 になり、T1 が落ちる。
# 題材の test は、この test の一時 dir の中に作る。repo の test は走らせない。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

runner="$script_dir/lib/run-all.rb"
[ -f "$runner" ] || fail "missing $runner"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 題材の test を作る: mk <dir> <name> <本文>
mk() {
  printf '#!/bin/sh\n%s\n' "$3" > "$1/$2"
  chmod +x "$1/$2"
}
# runner を走らせ、exit code を確かめる。出力は out と err に残す。
run() {
  run_want=$1
  shift
  run_got=0
  ruby "$runner" "$@" > "$tmp/out" 2> "$tmp/err" || run_got=$?
  [ "$run_got" -eq "$run_want" ] || fail "run $*: expected exit $run_want, got $run_got: $(cat "$tmp/out" "$tmp/err")"
}

# --- T1: 引数と、拾い方 -------------------------------------------------------------------------
mkdir "$tmp/pick" "$tmp/pick/lib" "$tmp/pick/dir-test.sh" "$tmp/empty"
mk "$tmp/pick" b-test.sh 'echo b'
mk "$tmp/pick" "a test.sh" 'echo "a with a space"'
mk "$tmp/pick" c-test.txt 'echo not a test'
mk "$tmp/pick/lib" d-test.sh 'echo not reached'
run 0 --dir "$tmp/pick"
[ "$(grep -c '^start: ' "$tmp/out")" -eq 2 ] || fail "pick: expected two tests: $(cat "$tmp/out")"
[ "$(grep '^start: ' "$tmp/out" | head -n 1)" = "start: $tmp/pick/a test.sh" ] || fail "pick: not in name order: $(cat "$tmp/out")"
grep -qx "a with a space" "$tmp/out" && grep -qx "b" "$tmp/out" || fail "pick: missing output: $(cat "$tmp/out")"
grep -q '^total [0-9]* s over 2 tests, wall [0-9]* s, 1 jobs$' "$tmp/out" || fail "pick: missing the summary: $(cat "$tmp/out")"
run 0 --dir "$tmp/pick/"
grep -qx "start: $tmp/pick/b-test.sh" "$tmp/out" || fail "pick: a trailing slash changes the label: $(cat "$tmp/out")"
run 2 --dir "$tmp/empty"
grep -q 'no tests' "$tmp/err" || fail "empty: missing the reason: $(cat "$tmp/err")"
run 2 --dir "$tmp/no-such-dir"
run 2 --dir
for bad in 0 17 -1 1.5 x '' ' 3' 100 3x; do run 2 --dir "$tmp/pick" --jobs "$bad"; done
run 2 --jobs
run 2 --dir "$tmp/pick" extra
run 0 --help
for good in 1 3 16; do run 0 --dir "$tmp/pick" --jobs "$good"; done

# --- T2: 終わり方の組の全部 -----------------------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" - "$runner" "$tmp" <<'RUBY'
require "stringio"
require ARGV[0]
tmp = ARGV[1]
# 終わり方の名前から、[本文 (nil は起動できない file), FAIL の行の中身 (nil は成功), 出力]。
ENDINGS = {
  "pass" => ["echo hello", nil, "hello\n"],
  "silent" => ["exit 0", nil, ""],
  "nonl" => ["printf tail", nil, "tail\n"],
  "fail1" => ["echo why >&2; exit 1", "exit 1", "why\n"],
  "fail77" => ["exit 77", "exit 77", ""],
  "term" => ["kill -TERM $$", "signal 15", ""],
  "kill" => ["kill -KILL $$", "signal 9", ""],
  "noexec" => [nil, "cannot start", "EACCES\n"],
}.freeze
# 終わり方ごとの file は 1 つだけ作り、組には hard link で置く (macOS は、新しい script の初回の起動に約 0.1 秒かける)。
pool = Dir.mktmpdir("pool-", tmp)
ENDINGS.each do |ending, (body, _failure, _output)|
  File.write(File.join(pool, ending), "#!/bin/sh\n#{body}\n")
  File.chmod(body ? 0o755 : 0o644, File.join(pool, ending))
end
# lane は、LANE に入れる test の番号。
run = lambda do |endings, jobs, lane = []|
  dir = Dir.mktmpdir("pair-", tmp)
  endings.each_with_index { |ending, i| File.link(File.join(pool, ending), File.join(dir, "#{i}-#{ending}.sh")) }
  out = StringIO.new
  code = RunAll.new(dir: dir, jobs: jobs, label: "L", lane: lane.map { |i| ["#{i}-#{endings[i]}.sh", "why"] }.to_h, out: out).run
  [code, out.string]
end
# 組の exit code と出力が、規則どおりか。
judge = lambda do |pair, jobs, code, text|
  failures = pair.map { |e| ENDINGS.fetch(e)[1] }
  blocks = pair.each_with_index.map do |ending, i|
    _, failure, output = ENDINGS.fetch(ending)
    "--- L/#{i}-#{ending}.sh\n#{output}" + (failure ? "FAIL: L/#{i}-#{ending}.sh (#{failure})\n" : "")
  end
  code == (failures.compact.empty? ? 0 : 1) && blocks.all? { |b| text.include?(b) } &&
    text.scan(/^start: /).length == 2 && text.scan(/^--- L\//).length == 2 &&
    text.scan(/^FAIL: /).length == failures.compact.length && text.match?(/^total \d+ s over 2 tests, wall \d+ s, #{jobs} jobs$/) &&
    (text[/^failed: (\d+)/, 1] || "0").to_i == failures.compact.length
end
wrong = []
count = 0
ENDINGS.keys.product(ENDINGS.keys).each do |pair|
  [1, 2].each do |jobs|
    count += 1
    code, text = run.call(pair, jobs)
    wrong << [pair, jobs, code, text] unless judge.call(pair, jobs, code, text)
  end
end
check "endings: every pair of endings, with 1 and 2 jobs (#{count}): #{wrong.first.inspect}", wrong.empty? && count == ENDINGS.length**2 * 2
# LANE の test の終わり方も、同じ規則で出す (横の pool の test は成功する)。
wrong = []
ENDINGS.each_key do |ending|
  code, text = run.call([ending, "pass"], 1, [0])
  wrong << [ending, code, text] unless judge.call([ending, "pass"], 1, code, text)
end
check "endings: every ending of a LANE test (#{ENDINGS.length}): #{wrong.first.inspect}", wrong.empty?
# 遅い順の 10 本まで。
code, text = run.call(["silent"] * 12, 4)
slowest = text.split("--- slowest tests (seconds)\n").last.lines.take_while { |l| l.match?(/\A\d+\tL\//) }
check "summary: at most ten slowest tests: #{slowest.length}", code == 0 && slowest.length == 10
# 走らせた数と見つけた数が違えば、失敗にする。
dir = Dir.mktmpdir("lost-", tmp)
%w[a b].each { |n| File.write(File.join(dir, "#{n}-test.sh"), "#!/bin/sh\nexit 0\n"); File.chmod(0o755, File.join(dir, "#{n}-test.sh")) }
out = StringIO.new
lossy = RunAll.new(dir: dir, jobs: 1, label: "L", out: out)
lossy.define_singleton_method(:drain) { |queue, limit| RunAll.instance_method(:drain).bind(self).call(queue.first(1), limit) }
check "summary: a run that loses a test is a failure: #{out.string}", lossy.run == 1 && out.string.include?("FAIL: ran 1 of 2 tests")
exit(@failed.zero? ? 0 : 1)
RUBY

# --- T3: 同時に走る、混ざらない、stdin が空 -------------------------------------------------------------
mkdir "$tmp/par" "$tmp/marks"
# 3 本とも、ほかの 2 本の印を見るまで終わらない。3 本が同時に走れば通り、順に走れば時間切れで落ちる。
for n in a b c; do
  mk "$tmp/par" "$n-test.sh" "echo '$n 1'; : > '$tmp/marks/$n'; i=0
while [ ! -e '$tmp/marks/a' ] || [ ! -e '$tmp/marks/b' ] || [ ! -e '$tmp/marks/c' ]; do
  i=\$((i + 1)); [ \"\$i\" -le \"\${PAR_TRIES:-200}\" ] || exit 9; sleep 0.05
done
for k in 2 3 4; do echo '$n '\$k; sleep 0.05; done"
done
run 0 --dir "$tmp/par" --jobs 3
for n in a b c; do
  grep -A 4 -x -- "--- $tmp/par/$n-test.sh" "$tmp/out" > "$tmp/block" || fail "par: no block for $n: $(cat "$tmp/out")"
  printf -- '--- %s\n%s 1\n%s 2\n%s 3\n%s 4\n' "$tmp/par/$n-test.sh" "$n" "$n" "$n" "$n" | cmp -s - "$tmp/block" \
    || fail "par: the output of $n is mixed with another: $(cat "$tmp/out")"
done
# 対照: 2 本までなら、3 本目の印が出ないので落ちる (同時に走る数の上限が効いている)。
rm -f "$tmp/marks"/*
PAR_TRIES=8 run 1 --dir "$tmp/par" --jobs 2
[ "$(grep -c '^FAIL: .* (exit 9)$' "$tmp/out")" -ge 1 ] || fail "par: the control with two jobs did not time out: $(cat "$tmp/out")"
mkdir "$tmp/stdin"
mk "$tmp/stdin" a-test.sh 'if read x; then echo "got $x"; exit 1; fi; echo "stdin is empty"'
echo "from the caller" | ruby "$runner" --dir "$tmp/stdin" > "$tmp/out" || fail "stdin: $(cat "$tmp/out")"
grep -qx 'stdin is empty' "$tmp/out" || fail "stdin: $(cat "$tmp/out")"

# --- T4: 単独で走らせる test の表 -----------------------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" - "$runner" "$tmp" "$script_dir" <<'RUBY'
require "stringio"
require ARGV[0]
tmp = ARGV[1]
dir = Dir.mktmpdir("alone-", tmp)
state = File.join(tmp, "alone-state")
Dir.mkdir(state)
# 走っている間だけ印を置き、相手の印を待つ。b と d (並べる test) は、互いの印を見るまで長く待つ (混んでいてもすれ違わない)。
# a と c (単独の test) は、相手の印が出ないことを見るために、短く待つ。並べて走らせれば、相手の印が見える。
%w[a b c d].each do |n|
  path = File.join(dir, "#{n}-test.sh")
  other = { "a" => "c", "b" => "d", "c" => "a", "d" => "b" }.fetch(n)
  tries = %w[b d].include?(n) ? 200 : 16
  wait = ->(mark) { "i=0; until [ -e '#{state}/#{other}.#{mark}' ] || [ $i -ge #{tries} ]; do i=$((i + 1)); sleep 0.05; done\n" }
  # 見終わった印 (met) も待ち合わせる。先に終わった側の run の印が消えて、相手が見逃すのを防ぐ。
  meet = %w[b d].include?(n) ? ": > '#{state}/#{n}.met'\n#{wait.call('met')}" : ""
  File.write(path, "#!/bin/sh\n: > '#{state}/#{n}.run'\n#{wait.call('run')}ls '#{state}' | grep run | grep -v '^#{n}' > '#{state}/#{n}.saw'\n" \
                   "#{meet}rm '#{state}/#{n}.run'\nexit 0\n")
  File.chmod(0o755, path)
end
out = StringIO.new
code = RunAll.new(dir: dir, jobs: 4, label: "L", alone: { "a-test.sh" => "why", "c-test.sh" => "why" }, out: out).run
saw = %w[a b c d].map { |n| [n, File.read(File.join(state, "#{n}.saw")).split] }.to_h
started = out.string.scan(/^start: L\/(\w)/).flatten
check "alone: they run after the others, one at a time, in name order: #{started.inspect} #{saw.inspect}",
      code == 0 && started == %w[b d a c] && saw["a"].empty? && saw["c"].empty? && saw["b"] == ["d.run"] && saw["d"] == ["b.run"]
missing = begin
  RunAll.new(dir: dir, jobs: 1, label: "L", alone: { "gone-test.sh" => "why" }, out: StringIO.new).run
  nil
rescue RunAll::Usage => e
  e.message
end
check "alone: a name that does not exist is a usage error: #{missing.inspect}", missing.to_s.include?("gone-test.sh")
check "alone: every entry of the table is a test of this repository, with a reason: #{RunAll::ALONE.inspect}",
      (RunAll::ALONE.keys - RunAll.names(ARGV[2])).empty? && RunAll::ALONE.values.all? { |why| why.to_s.length >= 10 }
check "alone: --dir does not use the table, and the default dir does", RunAll::TESTS_DIR == File.realpath(ARGV[2])
check "this repository has tests to run: #{RunAll.names(RunAll::TESTS_DIR).length}",
      RunAll.names(RunAll::TESTS_DIR).include?("run-all-test.sh") && RunAll.names(RunAll::TESTS_DIR).length >= 90
exit(@failed.zero? ? 0 : 1)
RUBY

# --- T5: INT と TERM ---------------------------------------------------------------------------------
mkdir "$tmp/hang"
mk "$tmp/hang" a-test.sh "echo 'a started'; sleep 60 & echo \$! > '$tmp/hang.child'; : > '$tmp/hang.ready'; wait"
mk "$tmp/hang" b-test.sh "trap '' TERM; echo \$\$ > '$tmp/hang.stubborn'; while :; do sleep 0.1; done"
mk "$tmp/hang" c-test.sh 'echo never'
for sig in TERM INT; do
  rm -f "$tmp/hang.ready" "$tmp/hang.stubborn" "$tmp/hang.child"
  # sh は、後ろで走らせる command の INT を無視に設定する。runner に届くように、Ruby から起動して送る。
  ruby - "$runner" "$tmp" "$sig" <<'RUBY' || fail "hang: $sig: see above"
runner, tmp, sig = ARGV
out = File.join(tmp, "hang.out")
pid = Process.spawn("ruby", runner, "--dir", File.join(tmp, "hang"), "--jobs", "2", out: [out, "w"], err: %i[child out], pgroup: true)
limit = Time.now + 20
sleep 0.05 until (File.exist?("#{tmp}/hang.ready") && File.size?("#{tmp}/hang.stubborn")) || Time.now > limit
Process.kill(sig, pid)
done = nil
sleep 0.05 until (done = Process.wait2(pid, Process::WNOHANG)) || Time.now > limit
Process.kill("KILL", -pid) unless done
child = File.read("#{tmp}/hang.child").to_i
gone = [child, File.read("#{tmp}/hang.stubborn").to_i].all? do |p|
  begin
    Process.kill(0, p)
    false
  rescue Errno::ESRCH
    true
  end
end
stubborn = File.read("#{tmp}/hang.stubborn").to_i
# runner が止めなかった題材を残さない (test が落ちるときも)。
[child, stubborn].each do |p|
  begin
    Process.kill("KILL", p) if p > 1
  rescue Errno::ESRCH
    nil
  end
end
text = File.read(out)
ok = done && done[1].exitstatus == 1 && gone && text.include?("interrupted; running: #{tmp}/hang/a-test.sh, #{tmp}/hang/b-test.sh") &&
     text.include?("a started") && !text.include?("c-test.sh") && !text.include?("total ")
unless ok
  warn "done=#{done.inspect} gone=#{gone} text=#{text}"
  exit 1
end
RUBY
done
pgrep -f "$tmp/hang" >/dev/null 2>&1 && fail "hang: a process of the fixture is still running"

# INT と TERM が届く位置の全部。位置は、k 本目を始めた直後、終わりを数えた直後 (最後の 1 本を含む)、集計の直後。
# どこで届いても exit 1 で、届いた後に新しい test を始めない。test の間に届けば、集計を出さない。
ruby -r"$script_dir/lib/check_helper" - "$runner" "$tmp" <<'RUBY'
require "stringio"
require ARGV[0]
tmp = ARGV[1]
pool = File.join(tmp, "quick.sh")
File.write(pool, "#!/bin/sh\nexit 0\n")
File.chmod(0o755, pool)
dir = Dir.mktmpdir("sig-", tmp)
3.times { |i| File.link(pool, File.join(dir, "#{i}-test.sh")) }
alone = { "2-test.sh" => "why" }
# [ALONE, LANE] の組。LANE が 2 本の組は、LANE の test を起動する間に届いた signal も見る。
tables = [[{}, {}], [alone, {}], [alone, { "0-test.sh" => "why" }], [{}, { "0-test.sh" => "why", "1-test.sh" => "why" }]]
wrong = []
cases = %i[start finish].product([1, 2, 3], %w[INT TERM], [1, 2, 3], tables) +
        [:summary].product([1], %w[INT TERM], [1, 2, 3], tables)
cases.each do |point, nth, sig, jobs, (table, lane)|
  out = StringIO.new
  runner = RunAll.new(dir: dir, jobs: jobs, label: "L", alone: table, lane: lane, out: out)
  calls = 0
  at = nil
  runner.define_singleton_method(point) do |*args|
    super(*args)
    calls += 1
    next unless calls == nth

    at = out.string.scan(/^start: /).length
    Process.kill(sig, Process.pid)
    sleep 0.02
  end
  code = runner.run
  text = out.string
  ok = code == 1 && text.include?("total ") == (point == :summary) && text.include?("interrupted; running:") && text.scan(/^start: /).length == at
  wrong << [point, nth, sig, jobs, table.keys, lane.keys, code, text] unless ok
end
check "signals: at every point, INT and TERM end as exit 1, without starting another test (#{cases.length}): #{wrong.first.inspect}",
      wrong.empty? && cases.length == 168
# 入口 (main) の全部の行。fork した子で、runner の n 行目を実行する直前に signal を送る。n を 1 から、送る行が無くなるまで
# 進める。送った回は、どの行でも exit 1 で終わる (0 でも、signal での終わりでもない)。位置を選んで試す形では、
# handler を戻す間などの隙間を漏らした (#726 の review)。INT と TERM は、行ごとに交互に送る。
# 数えるのは、main が handler を置いた後の行 (置く前の signal は、既定の動きになる)。
source = File.realpath(ARGV[0])
first = File.readlines(source).index { |l| l.include?("trap(name) { exit!(1) }") } + 1
at_line = lambda do |nth, sig|
  reader, writer = IO.pipe
  pid = fork do
    reader.close
    $stdout.reopen(File::NULL)
    $stderr.reopen(File::NULL)
    count = 0
    armed = false
    trace = TracePoint.new(:line) do |tp|
      next unless tp.path == source

      armed ||= tp.lineno != first && tp.method_id == :main
      next unless armed

      count += 1
      next unless count == nth

      writer.write("x")
      Process.kill(sig, Process.pid)
    end
    code = trace.enable { RunAll.main(["--dir", dir, "--jobs", "2"]) }
    exit!(code)
  end
  writer.close
  sent = !reader.read.empty?
  _, status = Process.wait2(pid)
  [sent, status.exitstatus, status.termsig]
end
bad = []
lines = 0
(1..2000).each do |nth|
  sent, code, termsig = at_line.call(nth, nth.odd? ? "INT" : "TERM")
  unless sent
    bad << [nth, "not sent", code, termsig] unless code == 0
    break
  end
  lines += 1
  bad << [nth, code, termsig] unless code == 1
end
check "signals: before every line of the entry (#{lines} lines), the run ends as exit 1: #{bad.first(5).inspect}", bad.empty? && lines >= 100 && lines < 2000
# 対照: 届かなければ、同じ dir は exit 0 で、集計を出す。
out = StringIO.new
check "signals: the same tests pass without a signal", RunAll.new(dir: dir, jobs: 2, label: "L", out: out).run == 0 && out.string.include?("over 3 tests")
exit(@failed.zero? ? 0 : 1)
RUBY

# --- T6: workflow ------------------------------------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" -ryaml -rjson - "$repo_root/.github/workflows/test.yml" "$repo_root/.github/repo-baseline.json" <<'RUBY'
text = File.read(ARGV[0], encoding: "UTF-8")
job = YAML.load(text).fetch("jobs").fetch("self-tests")
step = job.fetch("steps").find { |s| s["name"] == "Run self-tests" }
required = JSON.parse(File.read(ARGV[1])).fetch("required_checks")
names = job.fetch("strategy").fetch("matrix").fetch("ruby").map { |r| "self-tests (#{r})" }
check "workflow: the job names are the required checks: #{names.inspect}", names.sort == required.sort && !job.key?("name")
script = step.fetch("run").lines.reject { |l| l.strip.start_with?("#") }
calls = script.select { |l| l.include?("run-all.rb") }
check "workflow: the step calls the runner once, as its last command: #{calls.inspect}",
      calls.length == 1 && script.last.strip == "ruby scripts/tests/lib/run-all.rb --jobs 3"
check "workflow: nothing hides a failure of the step", !step.key?("continue-on-error") && !job.key?("continue-on-error") && !step.key?("if")
check "workflow: no other loop runs the tests", text.lines.reject { |l| l.strip.start_with?("#") }.none? { |l| l.include?("scripts/tests/*.sh") }
exit(@failed.zero? ? 0 : 1)
RUBY

# --- T7: test の RUBYOPT -------------------------------------------------------------------------------
# この test も runner の下で走り、RUBYOPT を受け取っている。runner を起動するときの RUBYOPT は、case ごとに決めて渡す。
# 題材は、受け取った RUBYOPT と、その下で起動した Ruby が RubyGems を読んだか、-w が効いたかを出す。
mkdir "$tmp/gems"
cat > "$tmp/gems/a-test.sh" <<'SH'
#!/bin/sh
echo "RUBYOPT=[${RUBYOPT-unset}]"
ruby -e 'puts "Gem=#{defined?(Gem).inspect} verbose=#{$VERBOSE.inspect}"'
SH
chmod +x "$tmp/gems/a-test.sh"
# 対照: runner を通さず、RUBYOPT も無ければ、RubyGems を読む (下の判定は、--disable-gems が届かなければ落ちる)。
env -u RUBYOPT "$tmp/gems/a-test.sh" > "$tmp/out" 2>&1 || fail "gems: the control did not run: $(cat "$tmp/out")"
grep -qxF 'Gem="constant" verbose=false' "$tmp/out" || fail "gems: without the runner, Ruby should load RubyGems: $(cat "$tmp/out")"
# 使い方: gems_case <runner に渡す RUBYOPT (unset なら外す)> <test が受け取る RUBYOPT> <test の Ruby の $VERBOSE>
gems_case() {
  gems_got=0
  if [ "$1" = unset ]; then
    env -u RUBYOPT ruby "$runner" --dir "$tmp/gems" > "$tmp/out" 2> "$tmp/err" || gems_got=$?
  else
    env RUBYOPT="$1" ruby "$runner" --dir "$tmp/gems" > "$tmp/out" 2> "$tmp/err" || gems_got=$?
  fi
  [ "$gems_got" -eq 0 ] || fail "gems ($1): expected exit 0, got $gems_got: $(cat "$tmp/out" "$tmp/err")"
  grep -qxF "RUBYOPT=[$2]" "$tmp/out" || fail "gems ($1): the test should get RUBYOPT=[$2]: $(cat "$tmp/out")"
  grep -qxF "Gem=nil verbose=$3" "$tmp/out" || fail "gems ($1): the test should run Ruby without RubyGems: $(cat "$tmp/out")"
}
gems_case unset --disable-gems false
gems_case '' --disable-gems false
gems_case -w '-w --disable-gems' true

# --- T8: 並べる数に数えない test の表 (LANE) --------------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" - "$runner" "$tmp" "$script_dir" <<'RUBY'
require "stringio"
require ARGV[0]
tmp = ARGV[1]
dir = Dir.mktmpdir("lane-", tmp)
state = File.join(tmp, "lane-state")
Dir.mkdir(state)
# c は LANE、b と d は pool (1 本ずつ)、a は ALONE。走っている間だけ <名前>.run の印を置く。
# - b と d は、c の印を長く待つ (c が pool の数の外で走っていなければ、時間切れで落ちる)。続けて、もう一方の印を
#   短く待つ (pool を 1 本ずつ走らせていれば、見えない)。
# - c は、d が終わった印を長く待ち (pool より長く走る)、続けて a の印を短く待つ。a は、ほかの印を短く待つ。
#   ALONE が c の終わりを待てば、互いに見えない。
until_mark = ->(cond, tries) { "i=0; until #{cond} || [ $i -ge #{tries} ]; do i=$((i + 1)); sleep 0.05; done\n" }
exists = ->(mark) { "[ -e '#{state}/#{mark}' ]" }
others = ->(n, quiet = "") { "ls '#{state}' | grep '[.]run$' | grep -v#{quiet} '^#{n}[.]'" }
# runner 自身の行の順から、test を起動したときに走っていた test を数える (#920 の review)。印を短く待つ形は、題材の
# 起動が遅れると相手の印を見逃して通る。runner は start: の行を起動の前に出してから @running に足し、@running から
# 外してから --- L/<名前> の行を出す (1 本の thread で、間に別の出し入れが無い)。なので start: の行の時点で、起動して
# --- がまだ出ていない test が、runner がその起動を決めたときに走っていた test になる。題材の速さに左右されない。
# 規則: pool の test は、走っている LANE でない test が jobs 本より少ないときだけ起動する。ALONE の test は、何も
# 走っていないときだけ起動する。戻り値は [pool の test を起動した回数, 規則に合わない起動の一覧]。
crowded = lambda do |text, jobs, lane, alone|
  running = []
  starts = 0
  bad = []
  text.each_line do |line|
    if (name = line[%r{\Astart: L/(\S+)\n\z}, 1])
      if alone.include?(name)
        bad << [name, running.dup] unless running.empty?
      elsif !lane.include?(name)
        starts += 1
        bad << [name, running - lane] unless (running - lane).length < jobs
      end
      running << name
    elsif (name = line[%r{\A--- L/(\S+)\n\z}, 1])
      running.delete(name)
    end
  end
  [starts, bad]
end
# 対照: pool の 2 本が重なる順と、LANE が走る間に ALONE を起動する順は、規則に合わないと数える。
check "lane: the count of the runner's lines finds two pool tests at once",
      crowded.call("start: L/b-test.sh\nstart: L/d-test.sh\n--- L/b-test.sh\n--- L/d-test.sh\n", 1, [], []) ==
      [2, [["d-test.sh", ["b-test.sh"]]]]
check "lane: the count of the runner's lines finds ALONE started beside a LANE test",
      crowded.call("start: L/c-test.sh\nstart: L/a-test.sh\n--- L/a-test.sh\n--- L/c-test.sh\n", 1, ["c-test.sh"], ["a-test.sh"]) ==
      [0, [["a-test.sh", ["c-test.sh"]]]]
check "lane: the count of the runner's lines passes one pool test at a time beside a LANE test",
      crowded.call("start: L/c-test.sh\nstart: L/b-test.sh\n--- L/b-test.sh\nstart: L/d-test.sh\n--- L/c-test.sh\n--- L/d-test.sh\n",
                   1, ["c-test.sh"], []) == [2, []]
bodies = {
  "a" => until_mark.call(others.call("a", "q"), 6),
  "b" => until_mark.call(exists.call("c.run"), 200) + "#{exists.call('c.run')} || exit 9\n" + until_mark.call(exists.call("d.run"), 6),
  "c" => until_mark.call(exists.call("d.done"), 200) + "#{exists.call('d.done')} || exit 9\n" + until_mark.call(exists.call("a.run"), 12),
  "d" => until_mark.call(exists.call("c.run"), 200) + "#{exists.call('c.run')} || exit 9\n" + until_mark.call(exists.call("b.run"), 6),
}
bodies.each do |n, body|
  path = File.join(dir, "#{n}-test.sh")
  File.write(path, "#!/bin/sh\n: > '#{state}/#{n}.run'\n#{body}#{others.call(n)} > '#{state}/#{n}.saw'\n" \
                   "rm '#{state}/#{n}.run'\n: > '#{state}/#{n}.done'\nexit 0\n")
  File.chmod(0o755, path)
end
out = StringIO.new
code = RunAll.new(dir: dir, jobs: 1, label: "L", alone: { "a-test.sh" => "why" }, lane: { "c-test.sh" => "why" }, out: out).run
saw = %w[a b c d].map { |n| [n, File.file?(File.join(state, "#{n}.saw")) ? File.read(File.join(state, "#{n}.saw")).split : nil] }.to_h
started = out.string.scan(/^start: L\/(\w)/).flatten
check "lane: the LANE test starts first and runs beside the pool, and the pool runs one test at a time while it runs: #{code} #{started.inspect} #{saw.inspect}",
      code == 0 && started == %w[c b d a] && saw["b"] == ["c.run"] && saw["d"] == ["c.run"]
check "lane: ALONE starts after the LANE test has ended: #{saw.inspect}", saw["c"] == [] && saw["a"] == []
starts, bad = crowded.call(out.string, 1, ["c-test.sh"], ["a-test.sh"])
# d (pool の 2 本目) の起動は c の回収の前 (この組が、LANE の test が走る間の pool を見ていること)。
d_start = out.string.index("start: L/d-test.sh\n")
c_end = out.string.index("--- L/c-test.sh\n")
check "lane: by the runner's lines, the pool starts one test at a time beside the LANE test, and ALONE with nothing running: " \
      "#{starts} #{bad.inspect} #{out.string}", starts == 2 && bad.empty? && d_start && c_end && d_start < c_end
check "lane: the LANE test is counted with the others: #{out.string}",
      out.string.match?(/^total \d+ s over 4 tests, wall \d+ s, 1 jobs$/) && out.string.scan(/^--- L\//).length == 4 && !out.string.include?("FAIL")
# LANE の test が先に終わった後も、pool は数を守る。上の組では c が pool より長く走るので、ここは見ていない。
# c (LANE) はすぐ終わる。b と d (pool、1 本ずつ) は、c が終わった印を長く待ち、runner が c を回収した行
# (--- L/c-test.sh) が出るまでも長く待ち、続けて、もう一方の印を約 1 秒待つ。runner の出力は、題材が読めるように file に出す。
# 走っている LANE の test でなく、表の LANE の数を引いて数えると、c の後に b と d が並んで走り、互いの印が見える。
# b が c の回収まで走り続けるので、その数え方の runner は、c を回収した直後に、b を回収する前に d を起動する。
# 行の順の検査 (crowded) は、これを題材の速さに依らずに見る。
early = Dir.mktmpdir("lane-early-", tmp)
early_state = File.join(tmp, "lane-early-state")
Dir.mkdir(early_state)
early_out = File.join(tmp, "lane-early.out")
early_exists = ->(mark) { "[ -e '#{early_state}/#{mark}' ]" }
early_reaped = "grep -qxF -- '--- L/c-test.sh' '#{early_out}'"
File.write(File.join(early, "c-test.sh"), "#!/bin/sh\n: > '#{early_state}/c.done'\nexit 0\n")
{ "b" => "d", "d" => "b" }.each do |n, other|
  File.write(File.join(early, "#{n}-test.sh"),
             "#!/bin/sh\n: > '#{early_state}/#{n}.run'\n" + until_mark.call(early_exists.call("c.done"), 200) +
             "#{early_exists.call('c.done')} || exit 9\n" + until_mark.call(early_reaped, 200) + "#{early_reaped} || exit 9\n" +
             until_mark.call(early_exists.call("#{other}.run"), 20) +
             "ls '#{early_state}' | grep '[.]run$' | grep -v '^#{n}[.]' > '#{early_state}/#{n}.saw'\n" \
             "rm '#{early_state}/#{n}.run'\nexit 0\n")
end
%w[b c d].each { |n| File.chmod(0o755, File.join(early, "#{n}-test.sh")) }
code = File.open(early_out, "w") do |f|
  f.sync = true
  RunAll.new(dir: early, jobs: 1, label: "L", lane: { "c-test.sh" => "why" }, out: f).run
end
text = File.read(early_out)
saw = %w[b d].map { |n| [n, File.file?(File.join(early_state, "#{n}.saw")) ? File.read(File.join(early_state, "#{n}.saw")).split : nil] }.to_h
started = text.scan(/^start: L\/(\w)/).flatten
check "lane: after the LANE test has ended, the pool still runs one test at a time: #{code} #{started.inspect} #{saw.inspect}",
      code == 0 && started == %w[c b d] && saw["b"] == [] && saw["d"] == []
starts, bad = crowded.call(text, 1, ["c-test.sh"], [])
# d の起動は c の回収の後 (この組が、LANE の test が先に終わった後を見ていること)。
c_end = text.index("--- L/c-test.sh\n")
d_start = text.index("start: L/d-test.sh\n")
check "lane: by the runner's lines, the pool starts one test at a time after the LANE test has ended: #{starts} #{bad.inspect} #{text}",
      starts == 2 && bad.empty? && c_end && d_start && c_end < d_start
# 止める: LANE の test の group も止め、それまでの出力を出す。c (LANE) と b (pool) は、子を残して待つ。
hang = Dir.mktmpdir("lane-hang-", tmp)
File.write(File.join(hang, "c-test.sh"), "#!/bin/sh\necho 'c started'\nsleep 60 & echo $! > '#{tmp}/lane-hang.child'\n: > '#{tmp}/lane-hang.ready'\nwait\n")
File.write(File.join(hang, "b-test.sh"), "#!/bin/sh\nsleep 60 & echo $! > '#{tmp}/lane-hang.pool'\nwait\n")
%w[b c].each { |n| File.chmod(0o755, File.join(hang, "#{n}-test.sh")) }
out = StringIO.new
runner = RunAll.new(dir: hang, jobs: 1, label: "L", lane: { "c-test.sh" => "why" }, out: out)
calls = 0
runner.define_singleton_method(:start) do |*args|
  super(*args)
  calls += 1
  next unless calls == 2

  limit = Time.now + 20
  sleep 0.05 until File.exist?("#{tmp}/lane-hang.ready") || Time.now > limit
  Process.kill("TERM", Process.pid)
  sleep 0.02
end
code = runner.run
child = File.file?("#{tmp}/lane-hang.child") ? File.read("#{tmp}/lane-hang.child").to_i : 0
# 止められた子は、親の sh が先に消えると launchd が回収する。回収を待つ間だけ見直す (止めなければ 60 秒残る)。
alive = child > 1
limit = Time.now + 3
while alive && Time.now < limit
  begin
    Process.kill(0, child)
    sleep 0.05
  rescue Errno::ESRCH
    alive = false
  end
end
# runner が止めなかった子を残さない (test が落ちるときも)。
[child, File.file?("#{tmp}/lane-hang.pool") ? File.read("#{tmp}/lane-hang.pool").to_i : 0].each do |p|
  begin
    Process.kill("KILL", p) if p > 1
  rescue Errno::ESRCH
    nil
  end
end
check "lane: TERM stops the group of the LANE test and prints its output: #{code} alive=#{alive} #{out.string}",
      code == 1 && child > 1 && !alive && out.string.include?("interrupted; running: L/c-test.sh, L/b-test.sh") && out.string.include?("c started")
# 表の誤りは、使い方の誤り。無い名前と、2 つの表に入った名前。
usage = lambda do |tables|
  RunAll.new(dir: dir, jobs: 1, label: "L", out: StringIO.new, **tables).run
  nil
rescue RunAll::Usage => e
  e.message
end
bad = {
  "LANE names a test that does not exist: gone-test.sh" => { lane: { "gone-test.sh" => "why" } },
  "ORDER names a test that does not exist: gone-test.sh" => { order: { "gone-test.sh" => 1 } },
  "in more than one of ALONE, LANE and ORDER: a-test.sh" => { alone: { "a-test.sh" => "why" }, lane: { "a-test.sh" => "why" } },
  "in more than one of ALONE, LANE and ORDER: b-test.sh" => { alone: { "b-test.sh" => "why" }, order: { "b-test.sh" => 1 } },
  "in more than one of ALONE, LANE and ORDER: c-test.sh" => { lane: { "c-test.sh" => "why" }, order: { "c-test.sh" => 1 } },
}
wrong = bad.map { |want, tables| [want, usage.call(tables)] }.reject { |want, got| got.to_s.include?(want) }
check "lane: a name that does not exist, or a name in two tables, is a usage error: #{wrong.inspect}", wrong.empty?
names = RunAll.names(ARGV[2])
check "lane: every entry of the table is a test of this repository, with a reason, and not ALONE: #{RunAll::LANE.inspect}",
      !RunAll::LANE.empty? && (RunAll::LANE.keys - names).empty? && (RunAll::LANE.keys & RunAll::ALONE.keys).empty? &&
      RunAll::LANE.values.all? { |why| why.to_s.length >= 10 }
exit(@failed.zero? ? 0 : 1)
RUBY

# --- T9: 先に起動する test の表 (ORDER) -------------------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" - "$runner" "$tmp" "$script_dir" <<'RUBY'
require "stringio"
require ARGV[0]
tmp = ARGV[1]
quick = File.join(tmp, "order-quick.sh")
File.write(quick, "#!/bin/sh\nexit 0\n")
File.chmod(0o755, quick)
dir = Dir.mktmpdir("order-", tmp)
%w[a b c d k m z].each { |n| File.link(quick, File.join(dir, "#{n}-test.sh")) }
# 1 本ずつ走らせると、起動の順が並べた順になる。表の順は、名前の順でも、その逆でもない。c は LANE、d は ALONE。
out = StringIO.new
code = RunAll.new(dir: dir, jobs: 1, label: "L", alone: { "d-test.sh" => "why" }, lane: { "c-test.sh" => "why" },
                  order: { "m-test.sh" => 30, "a-test.sh" => 20, "z-test.sh" => 10 }, out: out).run
started = out.string.scan(/^start: L\/(\w)/).flatten
check "order: the pool starts the tests of the table in its order, then the rest in name order: #{code} #{started.inspect}",
      code == 0 && started == %w[c m a z b k d]
names = RunAll.names(ARGV[2])
check "order: every entry of the table is a pool test of this repository, with seconds from the longest: #{RunAll::ORDER.inspect}",
      RunAll::ORDER.length >= 10 && (RunAll::ORDER.keys - names).empty? &&
      (RunAll::ORDER.keys & (RunAll::ALONE.keys + RunAll::LANE.keys)).empty? &&
      RunAll::ORDER.values.all? { |s| s.is_a?(Integer) && s > 0 } && RunAll::ORDER.values.each_cons(2).all? { |x, y| x >= y }
exit(@failed.zero? ? 0 : 1)
RUBY

echo "run-all-test: ok"
