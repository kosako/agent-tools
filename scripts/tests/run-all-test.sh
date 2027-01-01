#!/bin/sh
# scripts/tests/lib/run-all.rb (test を並べて走らせる runner。#726) の self-test。
# - T1: 引数と、走らせる test の拾い方 (直下の *.sh の file だけ、名前の順)。
# - T2: 終わり方 (成功、失敗、signal、起動できない) の 2 本の組の全部と、並べる数の全部で、exit code と出力の規則。
#   1 本が失敗しても残りを走らせること、走らせた数を数えることも、この組で見る。LANE の test の終わり方も、同じ規則で見る。
# - T3: 同時に走ること、並べても出力が混ざらないこと、stdin が空なこと。
# - T4: 単独で走らせる test の表 (ALONE。pool と LANE の test が全部終わった後に始まり、ALONE どうしは 2 本まで並べる。
#   表が 3 本で --jobs 4 でも、3 本目は先の 2 本の片方が終わってから始まる。--jobs 1 では 1 本ずつ。無い名前は exit 2、
#   --dir では使わない)。並べ方は、題材の印に加えて、runner 自身の行の順 (start: と --- L/) でも見る。誤った runner が
#   行の順の判定で落ちることも、この中で見る。
# - T5: INT と TERM で、走っている test の子まで止まること (LANE の test を含む位置の全部でも)。
# - T6: workflow が runner を呼び、job の名前と必要な check の一覧が合うこと。
# - T7: test に RUBYOPT の --disable-gems を足して渡し、先に設定された RUBYOPT を残すこと (#910)。
#   親の locale が UTF-8 でないときだけ、子の LC_ALL で UTF-8 を指定すること (#1086)。
# - T8: 並べる数に数えない test の表 (LANE。最初から pool の横で走る、pool は LANE の test が走る間も終わった後も
#   数を守る、ALONE は LANE の終わりを待つ、数える、止める、表の検査。#910)。数を守ることと、ALONE が待つことは、
#   題材の印に加えて、runner 自身の行の順 (start: と --- L/) でも見る。
# - T9: 先に起動する test の表 (ORDER。表の順に先に起動し、残りは名前の順、表の検査。#910)。
# - T10: test ごとの上限 (#1030)。本物の personal-safe-run と組み合わせ、memory と時間の上限を超えた test だけが止まって失敗に
#   なること、中断で test の process が残らないこと、safe-run の結果の読み方 (偽の safe-run で、report と exit code の組)、
#   包まない test の表 (UNGUARDED)、引数ごとの上限を見る。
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
# a と c が ALONE、b と d が pool、l が LANE。e は、ALONE の 3 本目を見る case でだけ表に入れる。
table = { "a-test.sh" => "why", "c-test.sh" => "why" }
table3 = table.merge("e-test.sh" => "why")
lane = { "l-test.sh" => "why" }
partner = { "a" => "c", "b" => "d", "c" => "a", "d" => "b" }
# 相手と同時に走るはずの組の待つ回数 (混んでいても、すれ違わない) と、同時に走らないことを見る対照の待つ回数。
# 誤った runner の対照は、待つ回数によらずに行の順で落ちるので、ほとんど待たせない。
long = 200
short = 16
quick = 1
# 題材は、走っている間だけ印 (run) を置き、相手の印を待ってから、見えた印を saw に書く。
# - b と d (pool) は、相手と l の印を長く待つ。a と c (ALONE) は、相手の印を ALONE_TRIES 回まで待つ。相手が見えたら、
#   見終わった印 (met) も待ち合わせる。先に終わった側の run の印が消えて、相手が見逃すのを防ぐ。
# - l (LANE) は、runner が b と d を回収した行 (--- L/b-test.sh と --- L/d-test.sh) が出るまで長く待ち、続けて ALONE の印を
#   ALONE_TRIES と short の小さい方の回数 (ALONE_LANE_TRIES) だけ待つ。pool より長く走ることを、題材の速さによらずに
#   保つ (ALONE が LANE の終わりを待たない runner は、l が走る間に ALONE を起動する)。runner の出力は、l が読めるように
#   file に出す。
# - e は待たずに終わる (相手を持たない。T4 を長くしないため)。
# 印の dir (ALONE_STATE)、待つ回数、runner の出力の file (ALONE_OUT) は、run ごとに env で渡す (前の run の印を使い
# 回さない)。script は 1 回だけ作り、run ごとの dir には hard link で置く (macOS は、新しい script の初回の起動に 0.1 秒
# 以上かける)。
scripts = Dir.mktmpdir("alone-scripts-", tmp)
until_mark = ->(cond, tries) { "i=0; until #{cond} || [ $i -ge #{tries} ]; do i=$((i + 1)); sleep 0.05; done\n" }
exists = ->(mark) { "[ -e \"$ALONE_STATE/#{mark}\" ]" }
saw_line = ->(n) { "ls \"$ALONE_STATE\" | grep run | grep -v '^#{n}' > \"$ALONE_STATE/#{n}.saw\"\n" }
%w[a b c d].each do |n|
  other = partner.fetch(n)
  tries = table.key?("#{n}-test.sh") ? '"$ALONE_TRIES"' : long
  seen = table.key?("#{n}-test.sh") ? exists.call("#{other}.run") : "{ #{exists.call("#{other}.run")} && #{exists.call('l.run')}; }"
  File.write(File.join(scripts, n), "#!/bin/sh\n: > \"$ALONE_STATE/#{n}.run\"\n#{until_mark.call(seen, tries)}#{saw_line.call(n)}" \
                                    "if #{exists.call("#{other}.run")}; then\n: > \"$ALONE_STATE/#{n}.met\"\n" \
                                    "#{until_mark.call(exists.call("#{other}.met"), tries)}fi\n" \
                                    "rm \"$ALONE_STATE/#{n}.run\"\nexit 0\n")
end
reaped = "{ grep -qxF -- '--- L/b-test.sh' \"$ALONE_OUT\" && grep -qxF -- '--- L/d-test.sh' \"$ALONE_OUT\"; }"
File.write(File.join(scripts, "l"), "#!/bin/sh\n: > \"$ALONE_STATE/l.run\"\n#{until_mark.call(reaped, long)}#{reaped} || exit 9\n" \
                                    "#{until_mark.call("ls \"$ALONE_STATE\" | grep -q '^[ace][.]run$'", '"$ALONE_LANE_TRIES"')}#{saw_line.call('l')}" \
                                    "rm \"$ALONE_STATE/l.run\"\nexit 0\n")
File.write(File.join(scripts, "e"), "#!/bin/sh\nexit 0\n")
%w[a b c d e l].each { |n| File.chmod(0o755, File.join(scripts, n)) }
make = lambda do |names|
  dir = Dir.mktmpdir("alone-", tmp)
  names.each { |n| File.link(File.join(scripts, n), File.join(dir, "#{n}-test.sh")) }
  dir
end
# runner を走らせ、[exit code, runner の出力, test ごとに見えた相手の印] を返す。wrong は、誤った runner を作るために
# runner を書き換える (下の対照)。alone と lane は runner に渡す表。
run = lambda do |names, alone_tries, jobs, wrong = nil, alone: table, lane: {}|
  dir = make.call(names)
  state = Dir.mktmpdir("alone-state-", tmp)
  out = File.join(Dir.mktmpdir("alone-out-", tmp), "out")
  ENV["ALONE_STATE"] = state
  ENV["ALONE_TRIES"] = alone_tries.to_s
  ENV["ALONE_LANE_TRIES"] = [alone_tries, short].min.to_s
  ENV["ALONE_OUT"] = out
  code = File.open(out, "w") do |f|
    f.sync = true
    runner = RunAll.new(dir: dir, jobs: jobs, label: "L", alone: alone, lane: lane, out: f)
    wrong&.call(runner)
    runner.run
  end
  saw = names.map { |n| [n, File.file?(File.join(state, "#{n}.saw")) ? File.read(File.join(state, "#{n}.saw")).split : nil] }.to_h
  [code, File.read(out), saw]
end
# 始まりと終わりの行の順 ("start: b" と "--- b")。
events = ->(text) { text.scan(/^(start: |--- )L\/(\w)-test\.sh$/).map(&:join) }
# runner 自身の行の順から、ALONE の test を起動したときに走っていた test を数える (T8 の crowded と同じ読み方。#920)。
# runner は start: の行を起動の前に出してから @running に足し、@running から外してから --- L/<名前> の行を出す。なので
# start: の行の時点で、起動して --- がまだ出ていない test が、そのときに走っていた test になる。題材の速さに左右されない。
# 規則: ALONE の test は、走っている test が全部 ALONE で、limit 本より少ないときだけ起動する。
# 戻り値は [ALONE の test が同時に走った最大の本数, 規則に合わない起動の一覧]。
alone_lines = lambda do |text, alone, limit|
  running = []
  most = 0
  bad = []
  text.each_line do |line|
    if (name = line[%r{\Astart: L/(\S+)\n\z}, 1])
      if alone.key?(name)
        bad << [name, running.dup] unless running.all? { |n| alone.key?(n) } && running.length < limit
        most = [most, running.count { |n| alone.key?(n) } + 1].max
      end
      running << name
    elsif (name = line[%r{\A--- L/(\S+)\n\z}, 1])
      running.delete(name)
    end
  end
  [most, bad]
end
# 行の順の判定 (題材の速さによらない)。誤った runner の対照は、これだけで落ちることを見る。
# - together (l b d a c、--jobs 3。CI と同じ並べ数): l、b、d の順に始まり、b と d の後に l が終わる (この組が、pool より長く走る LANE を
#   見ていること)。その後に a と c が名前の順にそろって始まる。ALONE は 2 本が同時に走り、ほかの test とは重ならない。
together = lambda do |code, text|
  e = events.call(text)
  code == 0 && e.length == 10 && e.values_at(0, 1, 2) == ["start: l", "start: b", "start: d"] &&
    e.values_at(3, 4).sort == ["--- b", "--- d"] && e[5] == "--- l" && e.values_at(6, 7) == ["start: a", "start: c"] &&
    e.values_at(8, 9).sort == ["--- a", "--- c"] && alone_lines.call(text, table, 2) == [2, []]
end
# - apart (a c、--jobs 1): 表の test も 1 本ずつ走る。
apart = lambda do |code, text|
  code == 0 && events.call(text) == ["start: a", "--- a", "start: c", "--- c"] && alone_lines.call(text, table, 1) == [1, []]
end
# - capped (a c e、--jobs 4): 表が 3 本でも、並べるのは 2 本まで。a と c がそろって始まり、e は a か c の終わりの行の後に
#   始まる。
capped = lambda do |code, text|
  e = events.call(text)
  code == 0 && e.length == 6 && e.values_at(0, 1) == ["start: a", "start: c"] && ["--- a", "--- c"].include?(e[2]) &&
    e[3] == "start: e" && e.values_at(4, 5).sort == (["--- a", "--- c", "--- e"] - [e[2]]).sort &&
    alone_lines.call(text, table3, 2) == [2, []]
end
configs = {
  together: [%w[a b c d l], 3, table, lane, together],
  apart: [%w[a c], 1, table, {}, apart],
  capped: [%w[a c e], 4, table3, {}, capped],
}
run_config = lambda do |config, tries, wrong = nil|
  names, jobs, alone, lane_table, _ok = configs.fetch(config)
  run.call(names, tries, jobs, wrong, alone: alone, lane: lane_table)
end
ok_lines = ->(config, result) { configs.fetch(config).last.call(*result.first(2)) }
code, text, saw = result = run_config.call(:together, long)
check "alone: after the pool and the LANE test, the two start together in name order, beside no other test: #{result.inspect}",
      ok_lines.call(:together, result)
check "alone: the two see only each other, and the pool and the LANE test see no ALONE test: #{code} #{saw.inspect} #{text}",
      saw == { "a" => ["c.run"], "b" => ["d.run", "l.run"], "c" => ["a.run"], "d" => ["b.run", "l.run"], "l" => [] }
code, text, saw = result = run_config.call(:apart, short)
check "alone: with --jobs 1, they run one at a time: #{result.inspect}", ok_lines.call(:apart, result)
check "alone: with --jobs 1, they do not see each other: #{code} #{saw.inspect} #{text}", saw == { "a" => [], "c" => [] }
result = run_config.call(:capped, quick)
check "alone: with three in the table and --jobs 4, the third starts after one of the first two ends: #{result.inspect}",
      ok_lines.call(:capped, result)
# 対照: 誤った runner は、行の順の判定で落ちる (待つ回数によらない)。
#   - ALONE を 1 本ずつ走らせる (a と c がそろって始まらない)。
#   - ALONE を 3 本まで並べる (a c e が 3 本そろって始まる)。上限を --jobs だけで決める、表の長さで決めるものも同じ。
#   - ALONE を、走っている LANE の test の終わりを待たずに始める (l が終わる前に a が始まる)。
#   - ALONE を、pool の test と 1 回で走らせる (b と d が走る間に a と c が始まる)。
#   - ALONE を並べる数に --jobs を効かせない (--jobs 1 でも a と c がそろって始まる)。
real_drain = RunAll.instance_method(:drain)
# queue が表の test だけか (書き換えた drain の中で、その run の runner の表 @alone を渡す)。
alone_queue = ->(queue, alone) { !queue.empty? && queue.all? { |n| alone.key?(n) } }
# ALONE の drain の上限を、cap が返す本数にする (cap は runner の中で評価する)。
alone_limit = lambda do |cap|
  lambda do |runner|
    runner.define_singleton_method(:drain) do |queue, limit|
      real_drain.bind(self).call(queue, alone_queue.call(queue, @alone) ? instance_exec(&cap) : limit)
    end
  end
end
# pool の drain が、走っている LANE の test を待たずに終わる。外した LANE の test は、ALONE の drain が待つ。
before_lane_ends = lambda do |runner|
  runner.define_singleton_method(:drain) do |queue, limit|
    next real_drain.bind(self).call(queue, limit) if alone_queue.call(queue, @alone)

    lanes = @running.select { |_pid, t| @lane.key?(t.name) }
    lanes.each_key { |pid| @running.delete(pid) }
    real_drain.bind(self).call(queue, limit).tap { @running.merge!(lanes) }
  end
end
# pool の drain に ALONE の test も入れ、ALONE の drain を空にする。
in_one_drain = lambda do |runner|
  runner.define_singleton_method(:drain) do |queue, limit|
    real_drain.bind(self).call(alone_queue.call(queue, @alone) ? [] : queue + (RunAll.names(@dir) & @alone.keys), limit)
  end
end
wrongs = [
  ["one at a time", :together, alone_limit.call(-> { 1 })],
  ["two only from --jobs 4", :together, alone_limit.call(-> { @jobs >= 4 ? RunAll::ALONE_JOBS : 1 })],
  ["three at once", :capped, alone_limit.call(-> { 3 })],
  ["with --jobs as the cap", :capped, alone_limit.call(-> { @jobs })],
  ["with the length of the table as the cap", :capped, alone_limit.call(-> { [@jobs, @alone.length].min })],
  ["before the LANE test ends", :together, before_lane_ends],
  ["in one drain with the pool", :together, in_one_drain],
  ["without the cap of --jobs", :apart, alone_limit.call(-> { RunAll::ALONE_JOBS })],
]
# 書き換えない runner は、同じ組と同じ待つ回数 (quick) で、判定を通る (対照が落ちるのは、待つ回数でなく runner の誤りのため)。
unpatched = configs.keys.map { |config| [config, run_config.call(config, quick)] }.reject { |config, result| ok_lines.call(config, result) }
check "alone: with quick waits, the runner passes the checks of the line order: #{unpatched.inspect}", unpatched.empty?
passed = wrongs.map { |name, config, wrong| [name, config, run_config.call(config, quick, wrong)] }
               .select { |_name, config, result| ok_lines.call(config, result) }
check "alone: the checks of the line order reject a wrong runner: #{passed.inspect}", passed.empty?
missing = begin
  RunAll.new(dir: make.call(%w[a c]), jobs: 1, label: "L", alone: { "gone-test.sh" => "why" }, out: StringIO.new).run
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
# 題材の test は、最初に自分の pid を hang.groups に足す。runner は test を新しい group の leader として起動するので、
# この pid が題材の group になる。runner が題材を止めたかは、後片付けの前に、題材の group が残っていないかでも見る
# (同じ test を 2 回起動して片方だけを止める runner も落とす)。runner が題材を止めないときも、準備が期限までに
# 終わらないときも、下の後片付けが題材の group を止める (#994)。
# 題材が残らないことは、続けてよい印の hang.go で保つ。不変条件は次の 3 つ。
# - harness は、signal ごとの iteration で runner を起動する前に hang.go を作る。後片付け (ensure) は、最初に
#   hang.go を消し、それから runner を止めて記録を読む。
# - 題材は、pid を記録した後、hang.go があるときだけ先へ進む。題材の shell は set -e で動き、記録や印の書き込みに
#   失敗したら終わる。
# - 題材の loop (b-test の loop と、a-test が起動する子の loop) は、各回で hang.go を見て、無ければ終わる。
# これで、記録の前後や印を見る前のどこで止まっても、再開した題材は hang.go が無いので終わる。後片付けが消した
# ときも、一時 dir ごと消えたときも同じ。後片付けが記録した group を KILL するのは、題材が自分で終わるのを待たない
# ためで、題材が残らないことは KILL に頼らない。
mkdir "$tmp/hang"
mk "$tmp/hang" a-test.sh "set -e; echo \$\$ >> '$tmp/hang.groups'; [ -e '$tmp/hang.go' ] || exit 0; echo 'a started'; ( while [ -e '$tmp/hang.go' ]; do sleep 0.1; done ) & echo \$! > '$tmp/hang.child'; : > '$tmp/hang.ready'; wait"
mk "$tmp/hang" b-test.sh "set -e; echo \$\$ >> '$tmp/hang.groups'; [ -e '$tmp/hang.go' ] || exit 0; trap '' TERM; echo \$\$ > '$tmp/hang.stubborn'; while [ -e '$tmp/hang.go' ]; do sleep 0.1; done"
mk "$tmp/hang" c-test.sh 'echo never'
for sig in TERM INT; do
  rm -f "$tmp/hang.ready" "$tmp/hang.stubborn" "$tmp/hang.child" "$tmp/hang.groups"
  # sh は、後ろで走らせる command の INT を無視に設定する。runner に届くように、Ruby から起動して送る。
  ruby - "$runner" "$tmp" "$sig" <<'RUBY' || fail "hang: $sig: see above"
runner, tmp, sig = ARGV
out = File.join(tmp, "hang.out")
hang = File.join(tmp, "hang")
# 題材が先へ進んでよい印 (上の不変条件)。
go = File.join(tmp, "hang.go")
# 準備 (2 本の題材が印を書くまで) と停止 (signal から runner の終わりまで) は、別々の期限で待つ。
READY_SECONDS = 20
STOP_SECONDS = 20
ready = -> { File.exist?("#{tmp}/hang.ready") && File.size?("#{tmp}/hang.stubborn") }
pid = nil
done = nil
runner_reaped = false
# runner の group を KILL して回収する。
kill_runner = lambda do
  begin
    Process.kill("KILL", -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end
  begin
    Process.wait(pid)
  rescue Errno::ECHILD
    nil
  end
  runner_reaped = true
end
# signal 0 が届けば生きている。EPERM は、zombie だけの group か、別の user の process で、どちらも生きた題材でない。
alive = lambda do |target|
  Process.kill(0, target)
  true
rescue Errno::ESRCH, Errno::EPERM
  false
end
# 題材が記録した group (leader の pid)。止める対象は、これだけにする (argv の目印では探さない)。
recorded_groups = lambda do
  File.read(File.join(tmp, "hang.groups")).split.map(&:to_i).uniq.select { |g| g > 1 }
rescue Errno::ENOENT
  []
end
# 生きた member の居る題材の group。止めた group の member が消えきるのを、seconds 秒まで待つ。
left_groups = lambda do |seconds|
  limit = Time.now + seconds
  loop do
    left = recorded_groups.call.select { |g| alive.call(-g) }
    break left if left.empty? || Time.now > limit

    sleep 0.05
  end
end
begin
  File.write(go, "")
  pid = Process.spawn("ruby", runner, "--dir", hang, "--jobs", "2", out: [out, "w"], err: %i[child out], pgroup: true)
  ready_limit = Time.now + READY_SECONDS
  sleep 0.05 until ready.call || Time.now > ready_limit
  unless ready.call
    so_far = File.exist?(out) ? File.read(out) : ""
    warn "the fixture did not get ready within #{READY_SECONDS} s; the runner output so far: #{so_far.inspect}"
    exit 1
  end
  Process.kill(sig, pid)
  stop_limit = Time.now + STOP_SECONDS
  sleep 0.05 until (done = Process.wait2(pid, Process::WNOHANG)) || Time.now > stop_limit
  kill_runner.call unless done
  child = File.read("#{tmp}/hang.child").to_i
  stubborn = File.read("#{tmp}/hang.stubborn").to_i
  gone = [child, stubborn].all? do |p|
    begin
      Process.kill(0, p)
      false
    rescue Errno::ESRCH
      true
    end
  end
  # 後片付けの前に、題材の group が残っていないかを見る (gone が見る 2 つの pid のほかの題材も含めて)。
  left = left_groups.call(1)
  text = File.read(out)
  ok = done && done[1].exitstatus == 1 && gone && left.empty? &&
       text.include?("interrupted; running: #{tmp}/hang/a-test.sh, #{tmp}/hang/b-test.sh") &&
       text.include?("a started") && !text.include?("c-test.sh") && !text.include?("total ")
  unless ok
    warn "done=#{done.inspect} gone=#{gone} left=#{left.inspect} text=#{text}"
    exit 1
  end
ensure
  # runner が止めなかった題材を残さない (test が落ちるとき、準備が終わらないとき、例外のときも)。最初に hang.go を
  # 消す (上の不変条件)。この後の題材は、どこにいても自分で終わる。それから runner を止めて回収し、記録した group を
  # KILL して、消えるのを待つ (後ろの確認と食い違わないように)。a-test の子は a-test の group に居るので、group と
  # 一緒に止まる。
  begin
    File.delete(go)
  rescue Errno::ENOENT
    nil
  rescue SystemCallError => e
    warn "hang: cannot remove #{go} (#{e.class}); the fixture may keep running"
  end
  kill_runner.call if pid && !done && !runner_reaped
  settle_limit = Time.now + 5
  loop do
    groups = recorded_groups.call
    groups.each do |g|
      begin
        Process.kill("KILL", -g)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
    end
    break if groups.none? { |g| alive.call(-g) } || Time.now > settle_limit

    sleep 0.05
  end
end
RUBY
done
# 題材の script を実行している process が無いこと。一時 dir の名前を正規表現として読まないように、process の一覧を file
# に書いてから、題材の dir の path を文字列として探す (pipe でつなぐと、grep 自身の command が一覧に入りうる)。
ps -A -ww -o command= > "$tmp/hang.ps" 2>/dev/null || fail "hang: cannot list the processes"
grep -F -- "$tmp/hang/" "$tmp/hang.ps" >/dev/null && fail "hang: a process of the fixture is still running: $(grep -F -- "$tmp/hang/" "$tmp/hang.ps")"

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

# 同じ heredoc を C と UTF-8 の親から走らせる。UTF-8 は LC_CTYPE で指定し、LC_ALL の追加も検出する。
mkdir "$tmp/locale"
cat > "$tmp/locale/a-test.sh" <<'SH'
#!/bin/sh
ruby - <<'RUBY'
puts "日本語 #{ENV.fetch('LC_ALL', 'unset')}"
RUBY
SH
chmod +x "$tmp/locale/a-test.sh"
(LC_ALL=C run 0 --dir "$tmp/locale")
grep -qxF '日本語 en_US.UTF-8' "$tmp/out" || fail "locale: expected UTF-8 under C: $(cat "$tmp/out")"
(
  unset LC_ALL
  LC_CTYPE=en_US.UTF-8 LANG=C run 0 --dir "$tmp/locale"
)
grep -qxF '日本語 unset' "$tmp/out" || fail "locale: expected no LC_ALL under UTF-8: $(cat "$tmp/out")"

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
# 走っていないときだけ起動する (この組の ALONE は 1 本で、jobs は 1。ALONE どうしを並べる規則は T4 が見る)。
# 戻り値は [pool の test を起動した回数, 規則に合わない起動の一覧]。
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

# --- T10: test ごとの上限 (#1030) ------------------------------------------------------------------------
# 本物の personal-safe-run と組み合わせて見る。題材の loop は、印の file (go) が無くなるか、300 回 (30 秒あまり) 待つと
# 自分で終わる (runner が止めなくても、残らない)。
ruby -r"$script_dir/lib/check_helper" - "$runner" "$tmp" "$script_dir" <<'RUBY'
require "json"
require "stringio"
require "timeout"
require ARGV[0]
tmp = ARGV[1]
go = File.join(tmp, "guard.go")
File.write(go, "")
at_exit { File.delete(go) if File.exist?(go) }
mkdir = -> { Dir.mktmpdir("guard-", tmp) }
mk = lambda do |dir, name, body|
  File.write(File.join(dir, name), "#!/bin/sh\n#{body}\n")
  File.chmod(0o755, File.join(dir, name))
end
# 広い上限 (止めない case 用)。
wide = { footprint_mb: 4096, seconds: 120 }
run = lambda do |dir, limits, **rest|
  out = StringIO.new
  code = RunAll.new(dir: dir, jobs: 2, label: "L", limits: limits, out: out, **rest).run
  [code, out.string]
end
# pid の process が消えるまで、3 秒まで待つ。
gone = lambda do |pid|
  limit = Time.now + 3
  begin
    loop do
      Process.kill(0, pid)
      return false if Time.now > limit

      sleep 0.05
    end
  rescue Errno::ESRCH
    true
  end
end
pid_in = ->(path) { File.file?(path) ? File.read(path).to_i : 0 }
hold = "i=0; while [ -e '#{go}' ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done"

# memory: test の子が上限を超えたら、その test だけが止まり、失敗として出る。横の test と、後の test は成功する。
dir = mkdir.call
grow = "ruby --disable-gems -e 'File.write(ARGV[0], Process.pid.to_s); s = \"x\" * (400 * 1024 * 1024); 300.times { sleep 0.1 if File.exist?(ARGV[1]) && s }' '#{tmp}/guard.grow' '#{go}'"
mk.call(dir, "a-test.sh", "echo 'a started'; #{grow} & wait")
mk.call(dir, "b-test.sh", "echo b")
mk.call(dir, "c-test.sh", "echo c")
code, text = run.call(dir, wide.merge(footprint_mb: 200))
grown = pid_in.call("#{tmp}/guard.grow")
peak = text[/^FAIL: L\/a-test\.sh \(over the memory limit: ([0-9.]+) MiB, limit 200 MiB\)$/, 1]
check "guard: a test over the memory limit is stopped and reported, and the others pass: #{code} #{text}",
      code == 1 && peak.to_f > 200 && text.include?("a started") && text.include?("failed: 1 (L/a-test.sh)") &&
      text.scan(/^FAIL: /).length == 1 && text.include?("over 3 tests") && !text.include?("may be left")
check "guard: the process over the memory limit is gone: #{grown}", grown > 1 && gone.call(grown)

# 時間: 上限を過ぎた test が、TERM を無視しても止まり、失敗として出る。上限は、machine が混んでいても、すぐ終わる b が届かない長さにする。
dir = mkdir.call
mk.call(dir, "a-test.sh", "trap '' TERM; echo $$ > '#{tmp}/guard.slow'; #{hold}")
mk.call(dir, "b-test.sh", "echo b")
code, text = run.call(dir, wide.merge(seconds: 6))
check "guard: a test over the time limit is stopped and reported: #{code} #{text}",
      code == 1 && text.include?("FAIL: L/a-test.sh (over the time limit: 6 s)\n") && text.scan(/^FAIL: /).length == 1
check "guard: the process over the time limit is gone", pid_in.call("#{tmp}/guard.slow") > 1 && gone.call(pid_in.call("#{tmp}/guard.slow"))

# 上限に当たらない test の終わり方は、包まないときと同じ行になる (T2 の ENDINGS と同じ種類)。
dir = mkdir.call
endings = { "pass" => ["echo hello", nil], "fail1" => ["echo why >&2; exit 1", "exit 1"], "fail2" => ["exit 2", "exit 2"],
            "e137" => ["exit 137", "exit 137"], "term" => ["kill -TERM $$", "signal 15"], "kill" => ["kill -KILL $$", "signal 9"],
            "noexec" => ["exit 0", "cannot start"] }
endings.each { |name, (body, _)| mk.call(dir, "#{name}.sh", body) }
File.chmod(0o644, File.join(dir, "noexec.sh"))
code, text = run.call(dir, wide)
want = endings.map { |name, (_, failure)| failure && "FAIL: L/#{name}.sh (#{failure})" }.compact
check "guard: the endings of a guarded test are reported as those of a bare test: #{code} #{text}",
      code == 1 && text.scan(/^FAIL: .*$/).sort == want.sort && text.include?("--- L/pass.sh\nhello\n") && text.include?("why\n")

# 中断: TERM を無視する test と、その子まで止まってから、runner が終わる (runner が終わった時点で見る)。
%w[TERM INT].each do |sig|
  dir = mkdir.call
  marks = %w[leader child other].map { |n| [n, File.join(tmp, "guard.#{sig}.#{n}")] }.to_h
  mk.call(dir, "a-test.sh", "trap '' TERM INT; ( #{hold} ) & echo $! > '#{marks['child']}'; echo 'a started'; echo $$ > '#{marks['leader']}'; #{hold}")
  mk.call(dir, "b-test.sh", "echo $$ > '#{marks['other']}'; #{hold}")
  mk.call(dir, "c-test.sh", "echo never")
  out = StringIO.new
  runner = RunAll.new(dir: dir, jobs: 2, label: "L", limits: wide, out: out)
  sender = Thread.new do
    limit = Time.now + 20
    sleep 0.05 until marks.values.all? { |m| File.size?(m) } || Time.now > limit
    Process.kill(sig, Process.pid)
  end
  code = runner.run
  sender.join
  pids = marks.values.map { |m| pid_in.call(m) }
  left = pids.select do |pid|
    begin
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    end
  end
  text = out.string
  check "guard: #{sig} stops the guarded tests and their children before the runner ends: #{code} pids=#{pids.inspect} left=#{left.inspect} #{text}",
        code == 1 && pids.all? { |pid| pid > 1 } && left.empty? && text.include?("interrupted; running: L/a-test.sh, L/b-test.sh") &&
        text.include?("a started") && !text.include?("start: L/c-test.sh") && !text.include?("total ") && !text.include?("may be left")
end

# safe-run の結果を、exit code だけで成功にしない。偽の safe-run が書く report と exit code の組で見る。
# 偽の safe-run は test を起動しない。GUARD_FAKE の JSON を report に書き (空なら書かない)、GUARD_EXIT で終わる。
fake = File.join(tmp, "guard-fake.rb")
File.write(fake, <<'FAKE')
at = ARGV.index("--report")
File.write(ARGV[at + 1], ENV["GUARD_FAKE"]) unless ENV["GUARD_FAKE"].empty?
exit ENV["GUARD_EXIT"].to_i
FAKE
good = { "version" => 1, "command_started" => true, "reason" => nil, "signal" => nil, "command_exit" => 0, "command_signal" => nil,
         "exit_status" => 0, "peak_footprint_mib" => 5.0, "cleanup_complete" => true }
odd = "the report of safe-run does not agree with exit 0"
left = "warning: processes of L/a-test.sh may be left (safe-run did not finish its cleanup)"
# [report (文字列はそのまま書く), safe-run の exit code, FAIL の行の中身 (nil は成功), 残りうるという行の有無]
table = [
  [good, 0, nil, false],
  ["", 0, "no result from safe-run (exit 0)", false],
  ["", 2, "no result from safe-run (exit 2)", false],
  ["{", 0, "no result from safe-run (exit 0)", false],
  ["[1]", 0, "no result from safe-run (exit 0)", false],
  [good.merge("version" => 2), 0, "no result from safe-run (exit 0)", false],
  [good.merge("command_exit" => 1), 0, "exit 1", false],
  [good.merge("command_exit" => nil), 0, "exit nil", false],
  [good.merge("command_exit" => nil, "command_signal" => 9), 0, "signal 9", false],
  [good.merge("command_started" => false), 0, "cannot start", false],
  [good, 3, "safe-run ended with exit 3", false],
  # 値どうしが食い違う report と、項目の欠けた report は、safe-run が exit 0 でも成功にしない。
  [good.merge("exit_status" => 137), 0, odd, false],
  [good.merge("exit_status" => nil), 0, odd, false],
  [good.merge("command_started" => nil), 0, odd, false],
  [good.merge("command_started" => "true"), 0, odd, false],
  [good.merge("signal" => "TERM"), 0, odd, false],
  *%w[command_started reason signal command_signal exit_status].map { |key| [good.reject { |k, _| k == key }, 0, odd, false] },
  [good.reject { |k, _| k == "command_exit" }, 0, "exit nil", false],
  [good.merge("reason" => "footprint"), 0, "over the memory limit: 5.0 MiB, limit 4096 MiB", false],
  [good.merge("reason" => "time"), 0, "over the time limit: 120 s", false],
  [good.merge("reason" => "monitor"), 137, "stopped by safe-run: monitor", false],
  [good.merge("reason" => "interrupted", "signal" => "TERM"), 143, "stopped by safe-run: interrupted", false],
  [good.merge("reason" => "time", "cleanup_complete" => false), 137, "over the time limit: 120 s", true],
  [good.merge("cleanup_complete" => false), 0, nil, true],
]
dir = mkdir.call
mk.call(dir, "a-test.sh", "exit 0")
wrong = table.reject do |report, status, failure, warned|
  ENV["GUARD_FAKE"] = report.is_a?(String) ? report : JSON.generate(report)
  ENV["GUARD_EXIT"] = status.to_s
  code, text = run.call(dir, wide, safe_run: fake)
  code == (failure ? 1 : 0) && text.scan(/^FAIL: .*$/) == (failure ? ["FAIL: L/a-test.sh (#{failure})"] : []) &&
    text.lines.map(&:chomp).include?(left) == warned
end
check "guard: only a report of a clean end is a pass (#{table.length}): #{wrong.first.inspect}", wrong.empty?
%w[GUARD_FAKE GUARD_EXIT].each { |k| ENV.delete(k) }

# 中断で safe-run が終わらないときは、待つ上限の後に KILL し、残りうることを書く。上限の間は待つ。
stuck = File.join(tmp, "guard-stuck.rb")
File.write(stuck, "trap('TERM', 'IGNORE'); File.write(ENV['GUARD_READY'], Process.pid.to_s); 300.times { sleep 0.1 if File.exist?(ENV['GUARD_GO']) }\n")
ENV["GUARD_READY"] = File.join(tmp, "guard.stuck")
ENV["GUARD_GO"] = go
out = StringIO.new
runner = RunAll.new(dir: dir, jobs: 1, label: "L", limits: wide, safe_run: stuck, guard_grace: 3, out: out)
sent = nil
sender = Thread.new do
  limit = Time.now + 20
  sleep 0.05 until File.size?(ENV["GUARD_READY"]) || Time.now > limit
  sent = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  Process.kill("TERM", Process.pid)
end
code = runner.run
waited = Process.clock_gettime(Process::CLOCK_MONOTONIC) - sent
sender.join
check "guard: a safe-run that does not end is killed after its own grace, with a warning: #{code} #{waited} #{out.string}",
      code == 1 && waited >= 2.9 && waited < 15 && out.string.lines.map(&:chomp).include?(left) && gone.call(pid_in.call(ENV["GUARD_READY"]))
%w[GUARD_READY GUARD_GO].each { |k| ENV.delete(k) }

# safe-run が最初の TERM を取りこぼしても、送り直した TERM で test の group まで止まる。偽の safe-run は、safe-run と同じく別の
# group で子を走らせ、最初の TERM を数えるだけにする。2 回目で子を止めて終わる。
deaf = File.join(tmp, "guard-deaf.rb")
File.write(deaf, <<'FAKE')
count = 0
trap("TERM") { count += 1 }
child = Process.spawn("i=0; while [ -e \"$GUARD_GO\" ] && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done", pgroup: true)
File.write(ENV["GUARD_READY"], child.to_s)
300.times { sleep 0.1 if count < 2 && File.exist?(ENV["GUARD_GO"]) }
exit 1 if count < 2
Process.kill("KILL", -child)
Process.wait(child)
exit 143
FAKE
ENV["GUARD_READY"] = File.join(tmp, "guard.deaf")
ENV["GUARD_GO"] = go
out = StringIO.new
runner = RunAll.new(dir: dir, jobs: 1, label: "L", limits: wide, safe_run: deaf, guard_grace: 10, out: out)
sender = Thread.new do
  limit = Time.now + 20
  sleep 0.05 until File.size?(ENV["GUARD_READY"]) || Time.now > limit
  Process.kill("TERM", Process.pid)
end
code = runner.run
sender.join
check "guard: a safe-run that misses the first TERM gets another one, and its test is stopped: #{code} #{out.string}",
      code == 1 && !out.string.include?("may be left") && pid_in.call(ENV["GUARD_READY"]) > 1 && gone.call(pid_in.call(ENV["GUARD_READY"]))
%w[GUARD_READY GUARD_GO].each { |k| ENV.delete(k) }

# 先に終わった test の group には、回収した後に signal を送らない (pid が使い回されると、無関係な group に届く)。すぐ終わる test と
# 猶予を使い切る test を、包む形と包まない形で混ぜ、回収と signal の順を記録する。split は、leader だけが TERM で終わり、TERM を無視する
# 子が残る test (group への KILL が要る)。
module SignalOrder
  EVENTS = []
  def kill(signal, *pids)
    pids.each { |pid| EVENTS << [:kill, signal, pid.abs] unless signal == 0 }
    super
  end

  def wait(*args)
    super.tap { |pid| EVENTS << [:reap, nil, pid] if pid }
  end

  def wait2(*args)
    super.tap { |pid, _| EVENTS << [:reap, nil, pid] if pid }
  end
end
Process.singleton_class.prepend(SignalOrder)
mixed = File.join(tmp, "guard-mixed.rb")
File.write(mixed, <<'FAKE')
name = File.basename(ARGV.last, ".sh")
trap("TERM", name.start_with?("slow") ? "IGNORE" : "DEFAULT")
File.write(File.join(ENV["GUARD_READY"], name), Process.pid.to_s)
300.times { sleep 0.1 if File.exist?(ENV["GUARD_GO"]) }
FAKE
dir = mkdir.call
ready = mkdir.call
names = %w[fast-guarded slow-guarded fast-bare slow-bare split-bare]
# split の子は、trap を置いてから自分の準備を記録する。親の記録だけを待つと、trap の前に TERM が届いて、子も終わりうる。
waits = names + %w[split-child]
(names - %w[split-bare]).each do |name|
  mk.call(dir, "#{name}.sh", "#{"trap '' TERM; " if name.start_with?('slow')}echo $$ > '#{ready}/#{name}'; #{hold}")
end
mk.call(dir, "split-bare.sh", "( trap '' TERM; echo ready > '#{ready}/split-child'; #{hold} ) & echo $$ > '#{ready}/split-bare'; #{hold}")
ENV["GUARD_READY"] = ready
ENV["GUARD_GO"] = go
out = StringIO.new
runner = RunAll.new(dir: dir, jobs: 5, label: "L", limits: wide, safe_run: mixed, guard_grace: 4, out: out,
                    unguarded: { "fast-bare.sh" => "why", "slow-bare.sh" => "why", "split-bare.sh" => "why" })
sender = Thread.new do
  limit = Time.now + 20
  sleep 0.05 until waits.all? { |name| File.size?(File.join(ready, name)) } || Time.now > limit
  Process.kill("TERM", Process.pid)
end
SignalOrder::EVENTS.clear
code = runner.run
sender.join
%w[GUARD_READY GUARD_GO].each { |k| ENV.delete(k) }
events = SignalOrder::EVENTS.dup
orders = names.map { |name| [name, events.select { |e| e[2] == pid_in.call("#{ready}/#{name}") }.map { |e| e[1] || e[0] }] }.to_h
check "guard: a group gets no signal after its leader is reaped: #{code} #{orders.inspect} #{out.string}",
      code == 1 && orders == { "fast-guarded" => ["TERM", :reap], "slow-guarded" => ["TERM"] * orders["slow-guarded"].count("TERM") + ["KILL", :reap],
                               "fast-bare" => ["TERM", :reap], "slow-bare" => ["TERM", "KILL", :reap], "split-bare" => ["TERM", "KILL", :reap] } &&
      orders["slow-guarded"].count("TERM") >= 2
# safe-run の後始末の最長 (4 段と、診断) より長く待つ。safe-run の値が変わったら、ここで落ちる。
# (safe-run は macOS の外でも読めるので、定数だけを使う。)
load RunAll::SAFE_RUN
longest = SafeRun::GRACE_SECONDS * 4 + SafeRun::DIAG_TOTAL_SECONDS
# TERM を取りこぼしたときは、送り直すまでの分も待つ。
longest += RunAll::RESEND
check "guard: the wait is longer than the cleanup of safe-run: #{RunAll::GUARD_GRACE} > #{longest}", RunAll::GUARD_GRACE > longest

# 包まない test は、safe-run を通らない (偽の safe-run は test を起動しないので、通れば b の出力が無い)。
dir = mkdir.call
%w[a b].each { |n| mk.call(dir, "#{n}-test.sh", "echo ran-#{n}") }
ENV["GUARD_FAKE"] = JSON.generate(good)
ENV["GUARD_EXIT"] = "0"
code, text = run.call(dir, wide, safe_run: fake, unguarded: { "b-test.sh" => "why" })
check "guard: a test of the UNGUARDED table does not go through safe-run: #{code} #{text}", code == 0 && text.include?("ran-b") && !text.include?("ran-a")
%w[GUARD_FAKE GUARD_EXIT].each { |k| ENV.delete(k) }
message = begin
  run.call(dir, wide, unguarded: { "gone-test.sh" => "why" })
  nil
rescue RunAll::Usage => e
  e.message
end
check "guard: a name of the UNGUARDED table that does not exist is a usage error: #{message.inspect}", message.to_s.include?("UNGUARDED names a test that does not exist: gone-test.sh")
check "guard: the test of safe-run is not guarded, and every entry has a reason: #{RunAll::UNGUARDED.inspect}",
      RunAll::UNGUARDED.key?("safe-run-test.sh") && (RunAll::UNGUARDED.keys - RunAll.names(ARGV[2])).empty? &&
      RunAll::UNGUARDED.values.all? { |why| why.to_s.length >= 10 }

# 入口: 引数ごとに、runner に渡る上限と表。repo の test では既定で包み、--dir では option を渡したときだけ包む。
seen = nil
RunAll.define_singleton_method(:new) do |**kw|
  seen = kw
  Struct.new(:run).new(0)
end
both = RunAll::LIMITS
cases = {
  [] => [both, RunAll::UNGUARDED],
  ["--jobs", "4"] => [both, RunAll::UNGUARDED],
  ["--max-footprint-mb", "300"] => [both.merge(footprint_mb: 300), RunAll::UNGUARDED],
  ["--max-seconds", "7"] => [both.merge(seconds: 7), RunAll::UNGUARDED],
  ["--dir", dir] => [nil, {}],
  ["--dir", dir, "--max-seconds", "7"] => [both.merge(seconds: 7), {}],
  ["--max-footprint-mb", "300", "--max-seconds", "7", "--dir", dir] => [{ footprint_mb: 300, seconds: 7 }, {}],
}
wrong = cases.reject { |argv, want| RunAll.main(argv) == 0 && seen.values_at(:limits, :unguarded) == want }
check "guard: the limits and the table that each command line gives: #{wrong.inspect}", wrong.empty?
check "guard: the default limits are in the range of safe-run: #{both.inspect}",
      SafeRun::FOOTPRINT_RANGE.cover?(both[:footprint_mb]) && SafeRun::SECONDS_RANGE.cover?(both[:seconds]) &&
      RunAll::LIMIT_RANGES == { footprint_mb: SafeRun::FOOTPRINT_RANGE, seconds: SafeRun::SECONDS_RANGE }
exit(@failed.zero? ? 0 : 1)
RUBY
for bad in 0 -1 1.5 x '' 1048577 99999999; do run 2 --dir "$tmp/pick" --max-footprint-mb "$bad"; done
for bad in 0 -1 1.5 x '' 86401; do run 2 --dir "$tmp/pick" --max-seconds "$bad"; done
run 2 --dir "$tmp/pick" --max-seconds
run 0 --dir "$tmp/pick" --max-footprint-mb 1048576 --max-seconds 86400

echo "run-all-test: ok"
