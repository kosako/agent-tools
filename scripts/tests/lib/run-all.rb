# frozen_string_literal: true

# scripts/tests/*.sh を、決めた数ずつ並べて走らせる (#726)。CI の「Run self-tests」が呼ぶ。手元でも使える。
# 使い方: ruby scripts/tests/lib/run-all.rb [--jobs N] [--dir DIR] [--max-footprint-mb N] [--max-seconds N]
# tests/lib/ に置くのは、この file 自身が test として拾われないようにするため (拾うのは dir の直下の *.sh だけ)。
#
# 並べてよい前提: test は自分の一時 dir の中だけを書き換える。repo の作業ツリー、HOME、決まった path、決まった port は、
# ほかの test と共有なので書き換えない。実時間の上限に厳しく、並べると揺れる test は ALONE に理由と一緒に入れる。
#
# 起動の順 (#910): LANE の test は、並べる数 (--jobs) に数えずに最初から走らせる。待つ時間が大半で、CPU をほとんど
# 使わない test を、理由と一緒に入れる。ほかの test (pool) は、ORDER の表の test を表の順 (長い順) に先に起動し、
# 残りを名前の順に起動する。長い test が最後に 1 本だけ走る時間を減らすため。ALONE の test は、pool と LANE の test が
# 全部終わってから始め、ALONE の test どうしは ALONE_JOBS 本 (--jobs がそれより小さければ --jobs 本) まで並べる。
# --dir を渡したときは、3 つの表を使わない (名前の順に並べて走らせる)。
#
# 責務の境界:
#   - 1 本が失敗しても、残りを全部走らせる (1 回の CI で全失敗を見るため)。
#   - 出力は test ごとに file に取り、終わってからまとめて出す (並べても混ざらない)。止まった test が分かるように、
#     始まりの行 (start:) だけは先に出す。
#   - test の数は、この file が数える。走らせた数と見つけた数が違えば、失敗にする。
#
# test ごとの上限 (#1030): test を 1 本ずつ personal-safe-run (repo の shared/scripts/ にあるもの) で包み、memory と時間の
# 上限を付ける。safe-run は自分が起動した group だけを測るので、runner 全体を外から 1 回包む形では、別の group で走る test に
# 上限が届かない。値は LIMITS で、--max-footprint-mb と --max-seconds で変えられる。--dir を渡したときは、どちらかの option を
# 渡したときだけ包む。
#   - 包む test の成否は、safe-run の exit code だけで決めず、report も読む (上限で止めた 137 と、test 自身の SIGKILL を
#     区別するため)。report が無いか読めなければ、失敗にする。
#   - UNGUARDED の test は包まない。
#   - test が自分で別の group に移した process は、測定にも停止にも入らない (docs/safe-run.md の「限界」)。
#
# RubyGems の起動を省く (#910): test には RUBYOPT に --disable-gems を足して渡す (先に設定された値は前に残す)。
# test は Ruby を何度も起動し、起動ごとの RubyGems の読み込みが CI の時間を延ばしていた。test と、test が起動する
# product の script は、標準ライブラリだけを使うので省いてよい。RubyGems が先に読んでいた標準ライブラリ (RbConfig など)
# は、使う所で明示して読む。test が起動する product の script も、RubyGems を読まずに走る (#909 と同じ割り切り)。
# 配備した script の起動にはこの設定が付かないので、gems を読んで走る。
# CI の中にも、gems を読んで走る所が残る。この runner が起動する test の外 (workflow のほかの step。psych の床の確かめ、
# opencode home の canary、check-manifests・check-injection、build・register・status・doctor など) と、test の中で
# RUBYOPT を --disable-gems の無い値に差し替えるか外す所 (-r の注入、空の RUBYOPT、env -u RUBYOPT、unsetenv_others、
# plugin の子の env の allowlist など) がそう。
#
# exit: 0 全部が通った、1 失敗した test がある (INT と TERM で止められたときも)、2 使い方の誤り・test が無い。

require "fileutils"
require "json"
require "rbconfig"
require "tmpdir"

class RunAll
  class Usage < StandardError; end

  TESTS_DIR = File.expand_path("..", __dir__)
  JOBS = (1..16).freeze
  SLOWEST = 10
  # pool と LANE の test が全部終わった後に走らせる test と、その理由。pool と LANE の test とは重ねない。ALONE の test
  # どうしは、ALONE_JOBS 本まで並べる (--jobs がそれより小さければ --jobs 本まで。--jobs 1 では 1 本ずつ)。表の test は
  # どれも待つ時間が大半で、揺れたのは pool と重ねて混んだときなので、互いには並べてよい (#910)。
  ALONE = {
    "opencode-plugin-test.sh" => "短い時間の上限 (500 ms) で題材の script を止める。pool と重なって混むと、script が pid を書く前に止まる。" \
                                 "手元で core の 2 倍に並べると揺れた。題材は先に 1 回起動して温め、node の 2 つの pass は test の中で並べる",
    "safe-run-test.sh" => "続けて届く signal の順序と、止めるまでの実時間を見る。pool と重ねると揺れる (手元で core の 2 倍に並べると揺れた)",
  }.freeze
  # ALONE の test を並べる上限 (#910)。表の長さを上限にしないのは、表に 3 本目を足したときに、意図せず並べないため。
  ALONE_JOBS = 2
  # 並べる数に数えずに、最初から走らせる test と、その理由 (#910)。止める対象、終わりの記録、走らせた数の照合には入れる。
  LANE = {
    "ci-runner-test.sh" => "期限と子の終わりを待つ時間が大半で、CPU は手元で約 15% (270 秒のうち約 40 秒) しか使わない。" \
                           "一番長い test (手元で約 270 秒) で、pool の枠を 1 つ占めると、その間の枠の CPU が余っていた",
  }.freeze
  # pool で先に起動する test と、CI の system 行での目安の秒 (#910)。長い順に並べる。表に無い test は、表の後に名前の順に起動する。
  # 秒は目安で、古くなっても結果は変わらず、詰め方が悪くなるだけ。test の時間が大きく変わったら、log の末尾の秒を見て直す。
  ORDER = {
    "codex-worker-collect-test.sh" => 165,
    "codex-worker-check-test.sh" => 110,
    "skill-behavior-classifier-tools-test.sh" => 75,
    "codex-worker-run-test.sh" => 70,
    "ci-runner-serve-test.sh" => 65,
    "fast-edit-default-checks-test.sh" => 60,
    "probe-skill-routing-test.sh" => 50,
    "probe-classifier-invariants-test.sh" => 47,
    "packet-worker-update-test.sh" => 46,
    "opencode-home-canary-test.sh" => 43,
    "worker-request-order-test.sh" => 40,
    "session-progress-test.sh" => 33,
    "quality-loop-hooks-test.sh" => 33,
    "sync-test.sh" => 32,
    "merge-preflight-test.sh" => 31,
  }.freeze
  # test を包む safe-run と、test 1 本の上限 (#1030)。129 本を手元 (system の Ruby 2.6、4 本ずつ) で測った最大は、memory が 216 MiB、
  # 時間が 289 秒だった (2026-12-24)。どちらにも約 4 倍の余裕を取っている。
  SAFE_RUN = File.expand_path("../../../shared/scripts/personal-safe-run.rb", __dir__)
  LIMITS = { footprint_mb: 1024, seconds: 1200 }.freeze
  # 上限の値の範囲 (safe-run の引数の範囲と同じ)。
  LIMIT_RANGES = { footprint_mb: 1..1_048_576, seconds: 1..86_400 }.freeze
  # safe-run で包まない test と、その理由。
  UNGUARDED = {
    "safe-run-test.sh" => "包む側の safe-run を検査する test。safe-run が壊れて常に成功を返すと、包んだ test はどれも成功に見えるので、" \
                          "この test の成否だけは safe-run を通さずに読む",
  }.freeze
  # 止めるときに、TERM から KILL までに待つ秒。
  GRACE = 2
  # 包んだ test を止めるときに、TERM から KILL までに待つ秒。TERM と KILL が届くのは safe-run だけで、safe-run を KILL すると
  # test の group が残る。safe-run が test の group を止め切って report を書くまでの最長 (後始末の 4 段が 2 秒ずつと、診断の
  # 1 秒) より長くする。
  GUARD_GRACE = 15
  # 残っている safe-run に TERM を送り直す間隔の秒。safe-run は、起動してすぐ handler を置く前に、TERM を一瞬だけ無視する。その間に
  # 届いた TERM は失われ、safe-run が後から test を起動する。送り直しても、safe-run の後始末は 1 回だけ走る。
  RESEND = 1
  # 正常に終わった test の report の値。1 つでも違うか欠けていれば、成功にしない。
  CLEAN = { "command_started" => true, "reason" => nil, "signal" => nil, "command_exit" => 0, "command_signal" => nil,
            "exit_status" => 0 }.freeze
  # 止めるときに、test の group が消えたかを見る間隔の秒。KILL までに待つ長さは GRACE が決める。
  POLL = 0.01

  # report は、safe-run に渡した report の path (包まない test では nil)。
  Test = Struct.new(:name, :label, :log, :report, :pid, :started, :seconds, :failure, keyword_init: true)

  # out は出力先。alone、lane、order は ALONE、LANE、ORDER の表 (--dir を渡したときは、どれも空)。limits は test 1 本の上限
  # (LIMITS の形。nil なら包まない)。unguarded は UNGUARDED の表。safe_run と guard_grace は、test が差し替える。
  def initialize(dir:, jobs:, label:, alone: {}, lane: {}, order: {}, limits: nil, unguarded: {}, safe_run: SAFE_RUN,
                 guard_grace: GUARD_GRACE, out: $stdout)
    @dir = dir
    @jobs = jobs
    @label = label
    @alone = alone
    @lane = lane
    @order = order
    @limits = limits
    @unguarded = unguarded
    @safe_run = safe_run
    @guard_grace = guard_grace
    @out = out
    @running = {}
    @done = []
    @stop_requested = false
    @stopped = false
    @active = false
  end

  # 走らせる test の名前 (dir の直下の *.sh の file を、名前の順に)。
  def self.names(dir)
    Dir.children(dir).select { |n| n.end_with?(".sh") && File.file?(File.join(dir, n)) }.sort
  end

  def run
    names = self.class.names(@dir)
    raise Usage, "no tests (*.sh) in the directory" if names.empty?

    tables = { "ALONE" => @alone, "LANE" => @lane, "ORDER" => @order }
    tables.merge("UNGUARDED" => @unguarded).each do |table, entries|
      unknown = entries.keys - names
      raise Usage, "#{table} names a test that does not exist: #{unknown.join(', ')}" unless unknown.empty?
    end
    # 1 本の test は、表の 1 つにだけ入れる (2 つにあると、2 回走るか、どちらの扱いか決まらない)。
    twice = tables.values.flat_map(&:keys).group_by(&:itself).select { |_, v| v.length > 1 }.keys
    raise Usage, "a test is in more than one of ALONE, LANE and ORDER: #{twice.join(', ')}" unless twice.empty?

    with_signals { run_names(names) }
  end

  private

  def run_names(names)
    started = now
    pool = names - @alone.keys - @lane.keys
    finished = Dir.mktmpdir("run-all-") do |logs|
      @logs = logs
      # LANE の test を最初に起動する。ALONE は、pool と LANE の test が全部終わった後に始まる (drain は @running が
      # 空になるまで待つ)。ALONE の test どうしは、ALONE_JOBS 本と --jobs 本の小さい方まで並べる。
      (names & @lane.keys).each { |name| start(name) unless @stop_requested }
      drain((@order.keys & pool) + (pool - @order.keys), @jobs) && drain(names & @alone.keys, [@jobs, ALONE_JOBS].min)
    end
    return 1 unless finished

    summary(names.length, now - started)
    @done.length == names.length && @done.none?(&:failure) ? 0 : 1
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def say(line)
    @out.write("#{line}\n")
  end

  # queue の test を、limit 本まで並べて走らせ切る。走っている LANE の test は、limit に数えないが、終わるまで待つ。
  # 止められたら false。
  # INT と TERM の印は、待っている間だけでなく、1 本ごとと、走らせ切った後にも見る (子の終わりと重なって届くことがある)。
  def drain(queue, limit)
    queue = queue.dup
    until queue.empty? && @running.empty?
      return stop if @stop_requested

      start(queue.shift) while !@stop_requested && !queue.empty? && pooled < limit
      # どれも起動できなかったとき。子が無いと wait2 は例外を上げる。
      next if @running.empty?

      pid, status = Process.wait2(-1, Process::WNOHANG)
      if pid
        finish(@running.delete(pid), status) if @running.key?(pid)
      else
        wait_for_signal
      end
    end
    @stop_requested ? stop : true
  end

  # 走っている test のうち、LANE でないものの数。
  def pooled
    @running.each_value.count { |t| !@lane.key?(t.name) }
  end

  # 子が終わるか、INT か TERM が届くまで待つ。
  # signal は、wait2 と select の間に届いても pipe に残るので、取りこぼさない。1 秒の期限は、その念のため。
  def wait_for_signal
    @signal_reader.read_nonblock(4096) if IO.select([@signal_reader], nil, nil, 1)
  rescue IO::WaitReadable
    nil
  end

  def start(name)
    test = Test.new(name: name, label: "#{@label}/#{name}", log: File.join(@logs, "#{name}.log"), started: now)
    say "start: #{test.label}"
    test.report = File.join(@logs, "#{name}.report.json") if @limits && !@unguarded.key?(name)
    # group を分けるのは、止めるときに test の子まで届かせるため (包む test では、safe-run が test の group を別に作って止める)。
    test.pid = Process.spawn(child_env, *command(test), in: File::NULL, out: [test.log, "w"], err: %i[child out], pgroup: true)
    @running[test.pid] = test
  rescue SystemCallError => e
    File.write(test.log, "#{e.class.name.split('::').last}\n")
    complete(test, "cannot start")
  end

  # 起動する argv。名前を shell に解釈させない (包まないときは [path, argv0] の形)。
  def command(test)
    path = File.join(@dir, test.name)
    return [[path, path]] unless test.report

    [RbConfig.ruby, @safe_run, "--max-footprint-mb", @limits.fetch(:footprint_mb).to_s, "--max-seconds", @limits.fetch(:seconds).to_s,
     "--report", test.report, "--", path]
  end

  # Ruby が標準入力の日本語の heredoc を読めるよう、親の locale が UTF-8 でないときだけ子で変える。
  def child_env
    env = { "RUBYOPT" => [ENV["RUBYOPT"], "--disable-gems"].compact.join(" ").strip }
    env["LC_ALL"] = "en_US.UTF-8" unless Encoding.find("locale") == Encoding::UTF_8
    env
  end

  def finish(test, status)
    ended = if status.signaled? then "signal #{status.termsig}"
            elsif !status.success? then "exit #{status.exitstatus}"
            end
    return complete(test, ended) unless test.report

    report = read_report(test)
    complete(test, guarded_failure(report, ended))
    warn_leftover(test) if report && report["cleanup_complete"] != true
  end

  # 包んだ test の失敗の理由 (成功なら nil)。ended は safe-run 自身の終わり方 (exit 0 なら nil)。
  def guarded_failure(report, ended)
    return "no result from safe-run (#{ended || 'exit 0'})" unless report

    case report["reason"]
    when nil
      if report["command_started"] == false then "cannot start"
      elsif report["command_signal"] then "signal #{report['command_signal']}"
      elsif report["command_exit"] != 0 then "exit #{report['command_exit'].inspect}"
      elsif ended then "safe-run ended with #{ended}"
      elsif CLEAN.any? { |key, value| !report.key?(key) || report[key] != value } then "the report of safe-run does not agree with exit 0"
      end
    when "footprint" then "over the memory limit: #{report['peak_footprint_mib']} MiB, limit #{@limits.fetch(:footprint_mb)} MiB"
    when "time" then "over the time limit: #{@limits.fetch(:seconds)} s"
    else "stopped by safe-run: #{report['reason']}"
    end
  end

  # safe-run の report。無いか、読めないか、知らない版なら nil。
  def read_report(test)
    report = JSON.parse(File.read(test.report, encoding: "UTF-8"))
    report if report.is_a?(Hash) && report["version"] == 1
  rescue SystemCallError, JSON::ParserError
    nil
  end

  def warn_leftover(test)
    say "warning: processes of #{test.label} may be left (safe-run did not finish its cleanup)"
  end

  def complete(test, failure)
    test.seconds = now - test.started
    test.failure = failure
    @done << test
    print_log(test)
    say "FAIL: #{test.label} (#{failure})" if failure
  end

  def print_log(test)
    say "--- #{test.label}"
    text = File.file?(test.log) ? File.binread(test.log) : ""
    @out.write(text)
    @out.write("\n") unless text.empty? || text.end_with?("\n")
  end

  def summary(found, wall)
    say "--- slowest tests (seconds)"
    @done.sort_by { |t| [-t.seconds, t.name] }.first(SLOWEST).each { |t| say "#{t.seconds.round}\t#{t.label}" }
    total = @done.map(&:seconds).sum.round
    say "total #{total} s over #{@done.length} tests, wall #{wall.round} s, #{@jobs} jobs"
    say "FAIL: ran #{@done.length} of #{found} tests" unless @done.length == found
    failed = @done.select(&:failure)
    say "failed: #{failed.length} (#{failed.map(&:label).join(', ')})" unless failed.empty?
  end

  # --- 止める -------------------------------------------------------------------------------
  # block (走らせる全体。後片付けと集計を含む) の間の INT と TERM を、中断にする。戻り値は exit code。
  # handler は @active で 2 つに分かれる。block の間は印を残すだけで、その後は exit 1 で終わる。印を見るのは、@active を
  # 閉じた後の 1 か所。閉じる前に届けば印が見え、閉じた後に届けば handler が終わらせるので、0 を返す隙間が無い。
  # signal の handler では記録だけをする (handler の中で例外を上げたり待ったりしない)。
  # 走っている子は多くて 16 本なので、読む前に pipe が埋まることはない。
  def with_signals
    @signal_reader, writer = IO.pipe
    wake = -> { writer.write_nonblock("x") rescue nil }
    @active = true
    previous = [["CHLD", trap("CHLD") { wake.call }]]
    previous += %w[INT TERM].map do |name|
      [name, trap(name) do
        exit!(1) unless @active
        @stop_requested = true
        wake.call
      end]
    end
    code = yield
    @active = false
    return code unless @stop_requested

    stop unless @stopped
    1
  ensure
    @active = false
    previous&.each { |name, handler| trap(name, handler || "DEFAULT") }
    [@signal_reader, writer].compact.each(&:close)
  end

  # 走っている test の group を止め、それまでの出力を出す (止まっていた test を調べられるように)。戻り値は false。
  # leader (直接の子) は、最後の signal を送るまで回収しない。先に回収すると、ほかの test を待つ間に pid が使い回され、
  # 無関係な group に signal が届きうる。
  def stop
    @stopped = true
    tests = @running.values
    say "interrupted; running: #{tests.map(&:label).join(', ')}"
    guarded, bare = tests.partition(&:report)
    started = now
    tests.each { |t| signal_group("TERM", t.pid) }
    left = wait_groups(tests, started + GRACE)
    (left & bare).each { |t| signal_group("KILL", t.pid) }
    unfinished = wait_groups(left & guarded, started + @guard_grace)
    unfinished.each { |t| signal_group("KILL", t.pid) }
    tests.each do |t|
      begin
        Process.wait(t.pid)
      rescue Errno::ECHILD
        nil
      end
      print_log(t)
      # report が無いのは、safe-run が test を起動する前に TERM で終わったとき (残る process は無い) か、KILL したとき。
      report = t.report && read_report(t)
      warn_leftover(t) if unfinished.include?(t) || (report && report["cleanup_complete"] != true)
    end
    @running.clear
    false
  end

  # tests の group が全部消えるか、deadline を過ぎるまで待つ。戻り値は、まだ残っている test。待つ間、包んだ test には TERM を
  # 送り直す。包まない test には送り直さない (test の trap が、後始末の途中でもう一度走らないように)。
  def wait_groups(tests, deadline)
    left = tests
    again = now + RESEND
    loop do
      left = left.select { |t| group_alive?(t.pid) }
      return left if left.empty? || now >= deadline

      if now >= again
        left.each { |t| signal_group("TERM", t.pid) if t.report }
        again = now + RESEND
      end
      sleep POLL
    end
  end

  def signal_group(signal, pid)
    Process.kill(signal, -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  # leader を回収せずに、group に生きている process が残っているかを見る (macOS では、zombie だけの group への kill は EPERM)。
  def group_alive?(pid)
    Process.kill(0, -pid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  # --- 入口 -------------------------------------------------------------------------------
  USAGE = "usage: run-all.rb [--jobs N] [--dir DIR] [--max-footprint-mb N] [--max-seconds N]"
  LIMIT_OPTIONS = { "--max-footprint-mb" => :footprint_mb, "--max-seconds" => :seconds }.freeze

  public

  def self.parse(argv)
    opts = { jobs: 1 }
    until argv.empty?
      case (key = argv.shift)
      when "--jobs"
        value = argv.shift.to_s
        raise Usage, "--jobs must be an integer from #{JOBS.min} to #{JOBS.max}" unless value.match?(/\A[0-9]{1,2}\z/) && JOBS.cover?(value.to_i)

        opts[:jobs] = value.to_i
      when *LIMIT_OPTIONS.keys
        value = argv.shift.to_s
        range = LIMIT_RANGES.fetch(LIMIT_OPTIONS.fetch(key))
        raise Usage, "#{key} must be an integer from #{range.min} to #{range.max}" unless value.match?(/\A[0-9]{1,7}\z/) && range.cover?(value.to_i)

        (opts[:limits] ||= LIMITS.dup)[LIMIT_OPTIONS.fetch(key)] = value.to_i
      when "--dir"
        opts[:dir] = argv.shift
        raise Usage, "--dir must be a directory" unless opts[:dir] && File.directory?(opts[:dir])
      else
        raise Usage, "unknown argument: #{key}"
      end
    end
    opts
  end

  def self.main(argv)
    # run の外 (引数を読む間と、run が終わってから exit するまで) に届いた INT と TERM も、exit 1 にする。
    %w[INT TERM].each { |name| trap(name) { exit!(1) } }
    $stdout.sync = true
    $stdout.binmode
    if argv == ["--help"] || argv == ["-h"]
      puts USAGE
      return 0
    end
    opts = parse(argv.dup)
    given = opts[:dir]
    new(dir: given ? File.expand_path(given) : TESTS_DIR, jobs: opts[:jobs], label: given ? given.chomp("/") : "scripts/tests",
        alone: given ? {} : ALONE, lane: given ? {} : LANE, order: given ? {} : ORDER,
        limits: opts[:limits] || (given ? nil : LIMITS), unguarded: given ? {} : UNGUARDED).run
  rescue Usage => e
    warn "error: #{e.message}"
    warn USAGE
    2
  end
end

exit RunAll.main(ARGV) if $PROGRAM_NAME == __FILE__
