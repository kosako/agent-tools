#!/usr/bin/env ruby
# frozen_string_literal: true

# personal-ci-runner: 個人 project の private の repo の CI を、手元の machine の self-hosted runner で走らせる本体 (#803)。
# 1 job ごとに GitHub の just-in-time (JIT) の runner を作り、新しい container で動かし、終わったら登録を消す。
#
# 正本: docs/ci-runner.md。
#
# 強度ラベル (偽らない): 手順の守りであって境界ではない。守るのは、public の repo に runner を登録しないこと (起動のたびに
# API で private を確かめる)、人が設定に書いた repo だけを扱うこと、container に host の mount・docker の socket・gh の token を
# 渡さないこと、JIT の設定を host の argv・env・log・state・`docker inspect`・`docker top` に残さないこと。同じ container の
# job は、runner の process の初めの env から JIT の設定を読みうる (その 1 job の runner の資格に限られる)。
#
# 使い方: personal-ci-runner check | once <owner/repo> | cleanup | serve
# - check: 設定を検査し、repo ごとに公開範囲 (private / public / unknown) を 1 行ずつ出す。runner は作らない。
# - once: 1 job の runner を 1 つ動かし、container が終わるまで待つ。終わったら、残った登録を消す。
# - cleanup: state に記録した runner のうち、記録を書いた once が終わったもの (記録の lock を取れる) を扱う。container が
#   動いていれば止め、止まったと確かめてから登録を消し、記録を外す (途中で止まった once の後片付けと、ふつうに終わった once
#   が残した記録の片付けを兼ねる)。
# - serve: 常駐の loop。repo ごとに once の子を 1 つ保ち、cleanup の子を定期的に起こす。記録と登録には触れない。
# exit: 0 = 成功 / 1 = private でない・判定できない・起動や後片付けの失敗 / 2 = 使い方・設定の誤り / 3 = 同じ repo の once か、
#       同じ state の serve が動いている

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "securerandom"

# C locale でも、読む text を UTF-8 として扱う (#432)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module CiRunner
  NAME = "personal-ci-runner"
  USAGE = "usage: #{NAME} check | once <owner/repo> | cleanup | serve"
  EXIT_OK = 0
  EXIT_NOT_OK = 1
  EXIT_USAGE = 2
  EXIT_BUSY = 3

  HOST = "github.com"
  CONFIG_ENV = "AGENT_TOOLS_CI_RUNNER_CONFIG"
  STATE_ENV = "AGENT_TOOLS_CI_RUNNER_STATE_DIR"
  POLL_ENV = "AGENT_TOOLS_CI_RUNNER_POLL_SECONDS"
  CONFIG_KEYS = %w[docker_context image cpus memory_mb pids repos].freeze
  RANGES = { "cpus" => 1..16, "memory_mb" => 512..65_536, "pids" => 64..65_536 }.freeze
  MAX_REPOS = 20
  MAX_CONFIG_BYTES = 64 * 1024
  IMAGE_RE = %r{\Aghcr\.io/actions/actions-runner@sha256:[0-9a-f]{64}\z}.freeze
  CONTEXT_RE = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,62}\z/.freeze
  REPO_RE = %r{\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+\z}.freeze
  # JIT の設定は base64 の 1 行 (64 KiB まで)。外れたら container に渡さない。
  JIT_RE = %r{\A[A-Za-z0-9+/=]{1,65536}\z}.freeze
  RUNNER_PREFIX = "agent-tools-ci-"
  RUNNER_NAME_RE = /\Aagent-tools-ci-[0-9a-f]{16}\z/.freeze
  LABELS = %w[self-hosted linux arm64].freeze
  # repo の runner の既定の group
  RUNNER_GROUP_ID = 1
  CONTAINER_LABEL = "agent-tools.ci-runner"
  # 動いている間の private の確かめは 40 秒ごとで、その gh の期限は 20 秒 (公開範囲の変化を検知するまで最大 60 秒)
  DEFAULT_POLL_SECONDS = 40
  POLL_RANGE = (1..40).freeze
  VISIBILITY_TIMEOUT_SECONDS = 20
  # 動いている間の確かめで公開範囲を判定できないとき (#824): 確かめ直すまでの秒と、止めるまで許す秒。許す秒は env の
  # AGENT_TOOLS_CI_RUNNER_UNKNOWN_SECONDS で縮められる (延ばせない)
  UNKNOWN_ENV = "AGENT_TOOLS_CI_RUNNER_UNKNOWN_SECONDS"
  UNKNOWN_RETRY_SECONDS = 10
  UNKNOWN_GIVE_UP_SECONDS = 120
  UNKNOWN_RANGE = (1..120).freeze
  STOP_SECONDS = 10
  # 検知から戻るまでの期限 (秒)。docker stop (失敗したら docker kill) を STOP_RETRY_SECONDS ごとに繰り返し、期限の
  # ABANDON_SECONDS 前になっても container が終わらなければ docker の client を止める
  STOP_GIVE_UP_SECONDS = 60
  STOP_RETRY_SECONDS = 5
  ABANDON_SECONDS = 5
  # gh と docker の子 process を待つ期限 (秒)。検知の後は、検知の期限までの残りで切る
  CHILD_TIMEOUT_SECONDS = 60
  # 子が終わった後、その出力を読み切るのを待つ時間 (秒)
  READ_GRACE_SECONDS = 2
  # 名前で見つからない記録を、外してよくなるまでの時間 (秒)。docs の「前提と不変条件」の根拠 3
  RECORD_GRACE_SECONDS = 600
  # 記録は POST の前に 1 回だけ書く。この 4 つの key だけを持つ
  RECORD_KEYS = %w[repo name container created_at].freeze
  # container の中の shell。stdin の 1 行を env に入れて、run.sh を引数なしで起動する (argv に JIT の設定を載せない)。
  INNER = 'IFS= read -r c || exit 90; export ACTIONS_RUNNER_INPUT_JITCONFIG="$c"; unset c; exec ./run.sh'
  TRAPPED_SIGNALS = %w[INT TERM HUP].freeze
  # serve が子として起こす、この script の path (once と cleanup をこの path で起こす)
  SCRIPT_PATH = File.expand_path(__FILE__)
  SERVE_LOCK = "lock-serve"
  SERVE_TICK_SECONDS = 0.5
  # exit 0 の次は、前の子を起こしてから 20 秒たってから起こす (すぐ終わる誤りで JIT の runner を作り続けない上限)
  SERVE_GAP_SECONDS = 20
  # exit 0 でも、これより短く終わった子は失敗と同じに扱う (壊れた JIT の設定の runner は 1 秒ほどで exit 0 で終わる)
  SERVE_QUICK_SECONDS = 10
  SERVE_BACKOFF_SECONDS = 30
  SERVE_BACKOFF_MAX_SECONDS = 600
  SERVE_BACKOFF_MAX_COUNT = 6
  SERVE_CONFIG_RETRY_SECONDS = 600
  SERVE_BUSY_RETRY_SECONDS = 10
  SERVE_CLEANUP_SECONDS = 600
  # signal から、子が終わるのを待つ上限 (once は TERM から約 60 秒で戻る)
  SERVE_STOP_SECONDS = 75

  class UsageError < StandardError; end
  class ConfigError < StandardError; end

  # JSON の key の重なりを誤りにする object (JSON.parse の object_class)。
  class StrictObject < Hash
    def []=(key, value)
      raise ConfigError, "JSON の key が重なっています" if key?(key)

      super
    end
  end

  module_function

  def main(argv, out: $stdout, err: $stderr)
    unless ENV["GH_REPO"].to_s.empty? && ENV["GH_HOST"].to_s.empty?
      err.puts "#{NAME}: GH_REPO か GH_HOST が立っているので止めます (gh が別の repo や host を見るため)"
      return EXIT_USAGE
    end

    command, *rest = argv
    case command
    when "check"
      raise UsageError, "check は引数を取りません" unless rest.empty?

      check(load_config, out)
    when "once"
      raise UsageError, "once には repo を 1 つ渡します" unless rest.length == 1

      once(load_config, rest.first, out)
    when "cleanup"
      raise UsageError, "cleanup は引数を取りません" unless rest.empty?

      cleanup(load_config, out)
    when "serve"
      raise UsageError, "serve は引数を取りません" unless rest.empty?

      serve(load_config, out)
    else
      raise UsageError, "subcommand は check / once / cleanup / serve です"
    end
  rescue UsageError => e
    err.puts "#{NAME}: #{e.message}"
    err.puts USAGE
    EXIT_USAGE
  rescue ConfigError => e
    err.puts "#{NAME}: 設定の誤り: #{e.message}"
    EXIT_USAGE
  rescue StandardError => e
    # 想定外の例外。message には外の値が入りうるので、class の名前だけを出す
    err.puts "#{NAME}: 想定外の失敗で止めました (#{e.class})"
    EXIT_NOT_OK
  end

  # ---- 設定 ------------------------------------------------------------------------------------------------------

  def config_path
    value = ENV[CONFIG_ENV].to_s
    value.empty? ? File.join(Dir.home, ".config", "agent-tools", "ci-runner.json") : value
  end

  # 設定を読む。人が手で書く file なので、symlink・regular file でないもの・自分の持ち物でないもの・group か other が書ける
  # もの (親の directory も) は誤りにする。「無い」は ENOENT だけ (#814 の review と同じ)。
  def load_config
    path = config_path
    raise ConfigError, "設定の path は絶対 path にします" unless path.start_with?(File::SEPARATOR)

    begin
      File.lstat(path)
    rescue Errno::ENOENT
      raise ConfigError, "設定がありません"
    end
    parent = File.lstat(File.dirname(path))
    raise ConfigError, "設定の親の directory を group か other が書けます" if (parent.mode & 0o022).positive?

    text = File.open(path, File::RDONLY | File::NOFOLLOW) do |f|
      st = f.stat
      raise ConfigError, "設定が regular file ではありません" unless st.file?
      raise ConfigError, "設定が自分の持ち物ではありません" unless st.uid == Process.uid
      raise ConfigError, "設定を group か other が書けます" if (st.mode & 0o022).positive?
      raise ConfigError, "設定が大きすぎます" if st.size > MAX_CONFIG_BYTES

      f.read
    end
    validate_config(JSON.parse(text, object_class: StrictObject))
  rescue Errno::ELOOP
    raise ConfigError, "設定が symlink です"
  rescue JSON::ParserError
    raise ConfigError, "設定を JSON として読めません"
  rescue SystemCallError
    raise ConfigError, "設定を読めません"
  end

  def validate_config(data)
    raise ConfigError, "top-level が object ではありません" unless data.is_a?(Hash)

    unknown = data.keys - CONFIG_KEYS
    raise ConfigError, "知らない key があります: #{unknown.map(&:to_s).sort.join(', ')}" unless unknown.empty?

    missing = CONFIG_KEYS - data.keys
    raise ConfigError, "足りない key があります: #{missing.join(', ')}" unless missing.empty?

    raise ConfigError, "docker_context の形が違います" unless data["docker_context"].is_a?(String) &&
                                                         data["docker_context"].match?(CONTEXT_RE)
    raise ConfigError, "image は ghcr.io/actions/actions-runner@sha256:<64 桁> の形にします" unless
      data["image"].is_a?(String) && data["image"].match?(IMAGE_RE)

    RANGES.each do |key, range|
      value = data[key]
      raise ConfigError, "#{key} は #{range.min}〜#{range.max} の整数にします" unless value.is_a?(Integer) && range.cover?(value)
    end
    validate_repos(data["repos"])
    data
  end

  def validate_repos(repos)
    # 空を許す: repo が 1 つの設定でも、公開に切り替えるときに外してから cleanup で片付けられるように
    unless repos.is_a?(Array) && (0..MAX_REPOS).cover?(repos.length)
      raise ConfigError, "repos は 0〜#{MAX_REPOS} 個の配列にします"
    end
    repos.each do |repo|
      raise ConfigError, "repos に owner/name の形でない値があります" unless valid_repo?(repo)
    end
    raise ConfigError, "repos に同じ repo が重なっています" unless repos.map(&:downcase).uniq.length == repos.length
  end

  def valid_repo?(repo)
    return false unless repo.is_a?(String) && repo.match?(REPO_RE)

    !%w[. ..].include?(repo.split("/", 2).last)
  end

  # ---- check -----------------------------------------------------------------------------------------------------

  def check(config, out)
    results = config["repos"].map do |repo|
      vis = visibility(repo)
      out.puts "#{repo} #{vis}"
      vis
    end
    results.all?("private") ? EXIT_OK : EXIT_NOT_OK
  end

  # ---- once ------------------------------------------------------------------------------------------------------

  def once(config, repo, out)
    raise UsageError, "repo の形が違います" unless valid_repo?(repo)

    listed = config["repos"].find { |r| r.casecmp?(repo) }
    raise UsageError, "#{repo} は設定の repos にありません" if listed.nil?

    state = state_dir
    with_lock(state, listed) do |locked|
      case locked
      when :unavailable
        out.puts "once: #{listed}: lock の file を用意できないので runner を作りません"
        next EXIT_NOT_OK
      when false
        out.puts "once: #{listed}: 同じ repo の once が動いています"
        next EXIT_BUSY
      end
      run_once(config, listed, state, out)
    end
  end

  # 記録は POST の前に 1 回だけ書き、以後は書き換えない。runner の同一性は名前だけで決める。不変条件 (docs の「前提と
  # 不変条件」): runner の登録か container が残りうるなら、記録が残る。
  def run_once(config, repo, state, out)
    install_traps
    vis, failure, hint = check_visibility(repo, interruptible: true)
    unless vis == "private"
      out.puts "once: #{repo}: #{visibility_phrase(vis, failure, hint)} なので runner を作りません"
      return EXIT_NOT_OK
    end

    if interrupted?
      out.puts "once: #{repo}: 止める signal を受けたので runner を作りません"
      return EXIT_NOT_OK
    end

    name = RUNNER_PREFIX + SecureRandom.hex(8)
    record = { "repo" => repo, "name" => name, "container" => name, "created_at" => Time.now.to_i }
    # 記録の lock は、この once が終わるまで持つ (記録を書いた once が動いている印。cleanup はこれを見る)
    owner = write_record(state, record)
    unless owner
      out.puts "once: #{repo}: state に記録できないので runner を作りません"
      return EXIT_NOT_OK
    end

    # pid: docker の client。alive: container が動いているかもしれない (起動した時点で立て、docker ps で止まったと確かめた
    # ときだけ下ろす)。deleted: この process の DELETE が成功した
    ctx = { record: record, pid: nil, alive: false, deleted: false }
    begin
      launch_and_wait(config, repo, ctx, state, out)
    rescue StandardError => e
      # 想定外の例外でも、container が動いているかもしれなければ止め、後片付けをする。出力は止めた後 (出力の失敗で止めを
      # 飛ばさない)
      stop_after_failure(config, ctx)
      result = begin
        settle(record, state, alive: ctx[:alive], deleted: ctx[:deleted])
      rescue StandardError
        :kept_failed
      end
      begin
        out.puts "once: #{repo}: 想定外の失敗で止めました (#{e.class})"
        report_settle(result, record, out)
      rescue StandardError
        nil
      end
      EXIT_NOT_OK
    ensure
      reap_children
      # 記録の lock は最後に外す (記録を外すのは、この前の後片付け)
      close_quietly(owner)
    end
  end

  def launch_and_wait(config, repo, ctx, state, out)
    record = ctx[:record]
    jit = create_jit(repo, record["name"])
    if jit == :not_started
      # gh の POST を起動していないので、登録は無い。記録だけ外す (記録を外す根拠の 2 つ目)
      out.puts "once: #{repo}: 止める signal を受けたので runner を作りません"
      out.puts "once: #{repo}: 記録を消せませんでした" unless remove_record(state, record)
      return EXIT_NOT_OK
    end

    reason = launch_refusal(repo, jit)
    if reason
      out.puts "once: #{repo}: #{reason}"
      report_settle(settle(record, state), record, out)
      return EXIT_NOT_OK
    end

    out.puts "once: #{repo}: runner を起動します (#{record['name']})"
    status = run_container(config, repo, ctx, jit, out)
    out.puts "once: #{repo}: #{status_label(status, record, ctx)}"
    result = settle(record, state, alive: ctx[:alive], deleted: ctx[:deleted])
    report_settle(result, record, out)
    # job を終えた JIT の runner は GitHub の側で消えるので、名前で見つからずに記録を残した場合 (10 分後に cleanup が外す) も成功
    status == :started && %i[removed removed_absent kept_pending].include?(result) ? EXIT_OK : EXIT_NOT_OK
  end

  # JIT の設定を作った後で、container を起動しない理由 (無ければ nil)。
  def launch_refusal(repo, jit)
    return "止める signal を受けました" if interrupted?
    return "runner を作れませんでした" if jit.nil?
    return "JIT の設定の形が違います" unless jit.match?(JIT_RE)

    vis, failure, hint = check_visibility(repo, interruptible: true)
    return "止める signal を受けました" if interrupted?
    return "作った直後の確かめで #{visibility_phrase(vis, failure, hint)} だったので止めます" unless vis == "private"

    nil
  end

  # 起動の前の確かめで private でなかったときの言い方。public を示す返事と、判定できないを分ける (#824 の Q5)。
  def visibility_phrase(vis, failure, hint)
    return "public" if vis == "public"
    return "public を示す返事 (#{failure})" if hint

    "unknown (#{failure})"
  end

  def status_label(status, record, ctx = {})
    { started: "container が終わりました", start_failed: "container を起動できませんでした",
      made_public: "public を示す返事が返ったので container を止めました",
      visibility_unknown: "公開範囲を #{unknown_give_up_seconds} 秒のあいだ確かめられなかったので container を止めました " \
                          "(最後は #{ctx[:last_failure]})",
      interrupted: "signal を受けたので container を止めました",
      client_lost: "docker の client だけが終わったので container を止めました",
      stop_failed: "container が止まったと確かめられませんでした (後の cleanup が止め直します。止まらなければ docker で " \
                   "手で止めてください: #{record['container']})" }.fetch(status)
  end

  # container を起動し、終わるまで待つ。JIT の設定は stdin で渡す。戻り値: :started / :start_failed / :made_public /
  # :visibility_unknown / :interrupted / :client_lost (どれも container は終わっている) / :stop_failed (止まったと確かめられ
  # ない)。docker を起動できなかったときだけ :start_failed にする (起動の後の失敗は例外の受け口に任せ、container を止めてから
  # 後片付けをする)。
  def run_container(config, repo, ctx, jit, out = nil)
    reader, writer = IO.pipe
    record = ctx[:record]
    begin
      ctx[:pid] = Process.spawn(*docker(config), "run", "--rm", "-i", "--name", record["container"],
                                "--label", "#{CONTAINER_LABEL}=#{repo}",
                                "--cpus", config["cpus"].to_s, "--memory", "#{config['memory_mb']}m",
                                "--memory-swap", "#{config['memory_mb']}m", "--pids-limit", config["pids"].to_s,
                                "--security-opt", "no-new-privileges", "--cap-drop", "ALL",
                                config["image"], "sh", "-c", INNER,
                                in: reader, out: File::NULL, err: File::NULL)
    rescue SystemCallError
      reader.close
      writer.close
      return :start_failed
    end
    # 起動した時点から、docker ps で止まったと確かめるまでは、container が動いているかもしれないものとして扱う
    # (この後のどこで失敗しても、印が残る)
    ctx[:alive] = true
    reader.close
    # 書き込みは別の thread で行う。docker の client が stdin を読まないまま動き続けても、container を待つ loop (signal と
    # 公開範囲の確かめ) を止めない。thread の例外は外に出さない (message に JIT の設定を載せない)
    feeder = Thread.new do
      Thread.current.report_on_exception = false
      begin
        writer.write("#{jit}\n")
      rescue IOError, SystemCallError
        nil
      ensure
        writer.close unless writer.closed?
      end
    end
    begin
      wait_container(config, repo, ctx, out: out)
    ensure
      # client が読まないまま終わったときは、書き込みで止まった thread を終わらせる
      unless feeder.join(1)
        feeder.kill
        feeder.join(1)
      end
    end
  end

  # container が終わるまで待つ。検知 (signal を受けた、public を示す返事が返った、公開範囲を判定できない状態が続いた、docker
  # の client だけが終わった) があれば、止める (docs の「止めるときの時間」): 検知の時点で期限を決め (detect!)、登録を消すのを
  # 別の thread で、container を止めるのを同時に始める。
  # 判定できない答え (#824): 1 回では止めず、答えを受けてから確かめ直しの間で確かめ直す。止めるのは、判定できない答えが 2 回
  # 以上続き、続いた最初の確かめを始めてから許す秒がたった後の、判定できない答えを受けたとき。間に private が返れば数え直す。
  def wait_container(config, repo, ctx, out: nil)
    pid = ctx[:pid]
    next_poll = now + poll_seconds
    # 判定できない答えが続いているとき、その最初の確かめを始めた時刻と、続いた数
    unknown_since = nil
    unknown_count = 0
    loop do
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      if status
        return exit_kind(status) if container_gone?(config, ctx)

        # client だけが終わった: container は残りうるのに、もう見張れない。検知として止める
        return stop_on_detection(config, ctx, :client_lost)
      end

      reason = nil
      if interrupted?
        reason = :interrupted
      elsif now >= next_poll
        started = now
        vis, failure, hint = check_visibility(repo, interruptible: true, timeout: VISIBILITY_TIMEOUT_SECONDS)
        if interrupted?
          reason = :interrupted
        elsif vis == "private"
          unknown_since = nil
          unknown_count = 0
          next_poll = now + poll_seconds
        elsif vis == "public" || hint
          reason = :made_public
        else
          unknown_since ||= started
          unknown_count += 1
          ctx[:last_failure] = failure
          line = "once: #{repo}: 公開範囲を確かめられませんでした (#{failure})"
          if unknown_count >= 2 && now - unknown_since >= unknown_give_up_seconds
            # 止めると決めた答えも、確かめごとの 1 行を出す
            say_quietly(out, line)
            reason = :visibility_unknown
          else
            wait = unknown_retry_seconds
            say_quietly(out, "#{line}。#{wait} 秒後に確かめ直します")
            next_poll = now + wait
          end
        end
      end
      return stop_on_detection(config, ctx, reason) if reason

      sleep 0.2
    end
  end

  def stop_on_detection(config, ctx, reason)
    detect!
    remover = Thread.new do
      Thread.current.report_on_exception = false
      ctx[:deleted] = true if delete_by_name(ctx[:record]) == :deleted
    end
    result = ctx[:pid] ? stop_until_exit(config, ctx) : stop_until_gone(config, ctx)
    # 登録の削除は期限まで待つ。期限で切った gh は、TERM から KILL までの猶予 (1 秒ほど) のうちに終わる。済まなかった分は、
    # 後の settle が名前で確かめ直す
    remover.join([remaining, 0].max + 2)
    result == :exited ? reason : :stop_failed
  end

  # docker の client が終わった後、container が動いていないと docker ps で確かめる。client だけが終わることがある (signal で
  # 終わった、daemon との接続が切れた) ので、client の終わり方では決めない。確かめられたときだけ ctx[:alive] を下ろして
  # true。動いている、問い合わせられない、途中で例外が出たときは、ctx[:alive] は立ったまま (起動の時点で立ててある)。
  def container_gone?(config, ctx)
    ctx[:pid] = nil
    return false if container_running?(config, ctx[:record])

    ctx[:alive] = false
    true
  end

  # 想定外の例外の後: container が動いているかもしれなければ (ctx[:alive])、同じ形で止める。docker の client が残って
  # いれば client ごと、無ければ名前で止める。止まったと確かめられなければ、ctx[:alive] は立ったまま。
  def stop_after_failure(config, ctx)
    return unless ctx[:pid] || ctx[:alive]

    detect!
    ctx[:pid] ? stop_until_exit(config, ctx) : stop_until_gone(config, ctx)
  rescue StandardError
    nil
  end

  # docker stop (失敗したら docker kill) を、container が終わるまで STOP_RETRY_SECONDS ごとに繰り返す。期限の
  # ABANDON_SECONDS 前になっても終わらなければ、docker の client を止める。戻り値: :exited (止まったと確かめた) / :abandoned
  # (確かめられないままあきらめた。ctx[:alive] は立ったままで、記録が残る)。client が終わっても container が止まったと
  # 確かめられなければ、client なしで止め続ける (stop_until_gone)。
  def stop_until_exit(config, ctx)
    pid = ctx[:pid]
    next_stop = now
    loop do
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      if status
        return :exited if container_gone?(config, ctx)

        return stop_until_gone(config, ctx)
      end
      left = remaining
      if left <= ABANDON_SECONDS
        abandon(pid, left)
        ctx[:pid] = nil
        return :abandoned
      end
      if now >= next_stop
        stop_container(config, ctx[:record], left - ABANDON_SECONDS)
        next_stop = now + STOP_RETRY_SECONDS
      end
      sleep 0.2
    end
  rescue Errno::ECHILD
    container_gone?(config, ctx) ? :exited : stop_until_gone(config, ctx)
  end

  # docker の client が無い container を止める (client だけが終わった後)。docker ps で止まったと確かめられるまで、
  # docker stop (失敗したら docker kill) を STOP_RETRY_SECONDS ごとに繰り返す。確かめられれば ctx[:alive] を下ろして
  # :exited。期限の ABANDON_SECONDS 前までに確かめられなければ、ctx[:alive] は立ったままで :abandoned。
  def stop_until_gone(config, ctx)
    return :abandoned unless stop_by_name(config, ctx[:record], now + remaining - ABANDON_SECONDS)

    ctx[:alive] = false
    :exited
  end

  # 名前で docker stop (失敗したら docker kill) を、止まったと docker ps で確かめられるまで STOP_RETRY_SECONDS ごとに
  # 繰り返す。until_time は単調な時計の絶対の期限 (once は検知の期限の ABANDON_SECONDS 前、cleanup は記録ごとに止め始めて
  # から STOP_GIVE_UP_SECONDS)。docker ps も期限までの残りで切る (下限 1 秒)。問い合わせの失敗は「止まったと確かめられない」
  # として、期限まで確かめ直す。止まったと確かめられれば true、期限までに確かめられなければ false。
  def stop_by_name(config, record, until_time)
    loop do
      left = until_time - now
      return false if left <= 0

      stop_container(config, record, left)
      return true if container_state(config, record, timeout: [[until_time - now, 1].max, CHILD_TIMEOUT_SECONDS].min) ==
                     :stopped

      sleep [STOP_RETRY_SECONDS, [until_time - now, 0].max].min
    end
  end

  # docker run の exit 125・126・127 は、container を起動できなかった印。ほかは runner の終わり方で、job の成否は GitHub の側。
  def exit_kind(status)
    [125, 126, 127].include?(status.exitstatus) ? :start_failed : :started
  end

  # docker stop で止め、失敗したら docker kill を試す。どちらかが成功すれば true。left 秒のうちに収める (猶予と期限)。
  def stop_container(config, record, left)
    until_time = now + left
    grace = [STOP_SECONDS, left.floor - 1].min
    if grace >= 1
      _out, _err, status = run_child([*docker(config), "stop", "--time", grace.to_s, record["container"]],
                                     timeout: [left, STOP_SECONDS + 20].min)
      return true if status&.success?
    end

    rest = until_time - now
    return false if rest <= 0

    _out, _err, status = run_child([*docker(config), "kill", record["container"]], timeout: [rest, 20].min)
    status&.success? || false
  end

  # 止められない container の docker の client を止める (TERM、left のうちに KILL)。container そのものは残りうる。
  def abandon(pid, left)
    signal_child(pid, "TERM")
    until_time = now + [[left - 1, 1].max, ABANDON_SECONDS].min
    until Process.waitpid(pid, Process::WNOHANG)
      if now >= until_time
        signal_child(pid, "KILL")
        Process.waitpid(pid)
        break
      end
      sleep 0.1
    end
  rescue Errno::ECHILD
    nil
  end

  def signal_child(pid, signal)
    Process.kill(signal, pid)
  rescue Errno::ESRCH
    nil
  end

  # ---- 後片付け: 記録を外してよいとき ----------------------------------------------------------------------------

  # 登録を名前で引いて消し、記録を外してよいときだけ外す。once と cleanup が共有する。戻り値:
  # :removed (登録を消し、記録を外した) / :removed_absent (名前で見つからず、10 分たっていたので記録を外した) / :kept_failed
  # (一覧や DELETE の失敗、名前で 1 つに決まらない) / :kept_pending (名前で見つからないが、まだ外さない) /
  # :kept_alive (container が動いているかもしれない) / :kept_record (登録は消したか名前で見つからないが、記録を消せない)。
  # 不変条件: 登録か container が残りうるなら、記録を残す。ここで記録を外す根拠は 2 つだけ (3 つ目の「gh の POST を起動して
  # いない」は launch_and_wait):
  # - この process の DELETE が成功した (deleted: once の途中で消せたとき。そうでなければ、ここで名前で引いて消す)。
  # - 名前で見つからず、作ってから RECORD_GRACE_SECONDS たっている。
  # alive (container が動いているかもしれない) なら外さない。
  def settle(record, state, alive: false, deleted: false)
    result = deleted ? :deleted : delete_by_name(record)
    return :kept_failed if result == :failed
    return :kept_alive if alive
    return :kept_pending if result == :absent && !aged?(record)
    return :kept_record unless remove_record(state, record)

    result == :absent ? :removed_absent : :removed
  end

  def report_settle(result, record, out)
    message = {
      kept_failed: "runner の登録を消せませんでした (記録を残します。cleanup で消します)",
      kept_pending: "runner が名前で見つからないので、記録を残します (作ってから 10 分たてば cleanup が外します)",
      kept_alive: "container が動いているかもしれないので、記録を残します",
      kept_record: "runner の登録は、消したか、名前で見つからないが、記録を消せませんでした",
    }[result]
    out.puts "once: #{record['repo']}: #{message}" if message
  end

  def aged?(record)
    Time.now.to_i - record["created_at"] >= RECORD_GRACE_SECONDS
  end

  # 一覧を名前で引き、見つかった runner を DELETE する。戻り値: :deleted (DELETE が成功した) / :absent (名前で見つからない) /
  # :failed (一覧か DELETE の失敗・期限切れ)。DELETE が 404 なら、消せたとはみなさず、名前で一覧を引き直す: 見つからなければ
  # :absent (10 分の規則に任せる)、まだ見つかれば :failed。
  def delete_by_name(record)
    repo = record["repo"]
    id = find_runner_id(repo, record["name"])
    return :failed if id.nil?
    return :absent if id == :none

    _out, code = gh_call("--method", "DELETE", "repos/#{repo}/actions/runners/#{id}")
    return :deleted if code == :ok
    return :failed unless code == :not_found

    find_runner_id(repo, record["name"]) == :none ? :absent : :failed
  end

  # ---- cleanup ---------------------------------------------------------------------------------------------------

  # 記録ごとに、その記録の lock を取れたものだけを扱う (記録を書いた once が終わった後だけ。docs の「cleanup」)。repo の
  # lock は取らない (serve の下では、同じ repo の次の once がいつも持つため)。lock を取れた記録の container が動いていれば、
  # 止めてから後片付けをする (#803 の PR B)。container が動いていなくても、記録を作ってから 10 分たつまでは記録を残す。
  def cleanup(config, out)
    state = state_dir
    ok = true
    record_paths(state).each do |path|
      container = nil
      result, record = with_record(path) do |held|
        container = stop_orphan_container(config, held)
        # 記録を作ってから 10 分たつまでは、「動いていない」を信じない (KILL された once の docker の client が、後から
        # container を作りうる。docs の「前提と不変条件」)。登録は消すのを試み、記録は残す
        container = :not_running_young if container == :not_running && !aged?(held)
        settle(held, state, alive: !%i[not_running stopped].include?(container))
      end
      next if result == :gone

      if result == :unreadable
        out.puts "cleanup: 読めない記録があります (#{File.basename(path)})"
        ok = false
        next
      end
      label = "cleanup: #{record['repo']}: #{record['name']}"
      case container
      when :stopped then out.puts "#{label} は記録を書いた once が居ないのに container が動いていたので、止めるのを試み、" \
                                  "止まったと確かめました"
      when :stop_failed then out.puts "#{label} の container が止まったと確かめられませんでした"
      when :unknown then out.puts "#{label} は docker に container を問い合わせられませんでした"
      end
      case result
      when :removed then out.puts "#{label} の後片付けを済ませました (runner の登録を消し、記録を外した)"
      when :removed_absent then out.puts "#{label} は名前で見つからず、作ってから 10 分たっているので、記録を外しました"
      when :busy then out.puts "#{label} は once か別の cleanup が扱っているので残します"
      when :kept_pending then out.puts "#{label} は名前で見つからないので、作ってから 10 分たつまで残します"
      when :kept_alive
        if container == :not_running_young
          out.puts "#{label} は container が動いていませんが、後から現れうるので、作ってから 10 分たつまで残します"
        else
          out.puts "#{label} は container が動いているかもしれないので、記録を残します (後の cleanup が続きをします)"
          ok = false
        end
      when :kept_failed
        out.puts "#{label} は runner の登録を消せませんでした (一覧で確かめられないか、DELETE の失敗。記録を残します)"
        ok = false
      when :kept_record
        out.puts "#{label} の記録を外せませんでした (runner の登録は、消したか、名前で見つからない)"
        ok = false
      when :lock_failed
        out.puts "#{label} は記録の lock を確かめられないので残します"
        ok = false
      else
        out.puts "#{label} の後片付けができませんでした"
        ok = false
      end
    end
    ok ? EXIT_OK : EXIT_NOT_OK
  end

  # 持ち主の居ない記録 (lock を取れた記録) の container を確かめ、動いていれば止める。戻り値: :not_running (動いていない) /
  # :stopped (止めて、止まったと確かめた) / :stop_failed (止め始めてから STOP_GIVE_UP_SECONDS のうちに確かめられない) /
  # :unknown (docker に問い合わせられない。止めるのを試さない: container の有無が分からないまま stop と kill を重ねない)。
  def stop_orphan_container(config, record)
    case container_state(config, record)
    when :stopped then :not_running
    when :unknown then :unknown
    else stop_by_name(config, record, now + STOP_GIVE_UP_SECONDS) ? :stopped : :stop_failed
    end
  end

  # 記録を 1 回だけ開き (symlink は開かない)、その descriptor で中身を読んで、lock を待たずに試す。lock を取れたら、path が
  # まだ同じ file を指すかを確かめてから block を呼ぶ (記録は置いた後に書き換えないので、読んだ中身はその file のもの)。
  # 戻り値: [結果, 記録]。結果は :gone (開く前に無くなった・別の file に替わった) / :unreadable (開けない・形の違う記録) /
  # :busy (持ち主の once か別の cleanup が lock を持つ) / :lock_failed (lock を確かめられない) / block の値。
  def with_record(path)
    file = begin
      File.open(path, File::RDONLY | File::NOFOLLOW)
    rescue Errno::ENOENT
      return [:gone, nil]
    rescue SystemCallError
      return [:unreadable, nil]
    end
    begin
      record = parse_record(file, path)
      return [:unreadable, nil] if record.nil?

      locked = begin
        file.flock(File::LOCK_EX | File::LOCK_NB)
      rescue SystemCallError
        return [:lock_failed, record]
      end
      return [:busy, record] unless locked

      same = begin
        same_file?(file, path)
      rescue SystemCallError
        return [:lock_failed, record]
      end
      return [:gone, record] unless same

      [yield(record), record]
    ensure
      close_quietly(file)
    end
  end

  # 開いた file と、path が今指す file が同じか (dev と inode)。path が無ければ false。
  def same_file?(file, path)
    opened = file.stat
    now_at = File.lstat(path)
    opened.dev == now_at.dev && opened.ino == now_at.ino
  rescue Errno::ENOENT
    false
  end

  # container が動いているかもしれないか。docker に問い合わせられないときは、動いているかもしれないので true (消さない)。
  def container_running?(config, record)
    container_state(config, record) != :stopped
  end

  # 名前と label で container を探す。戻り値: :running / :stopped (docker ps が成功し、出さなかった) / :unknown (問い合わせ
  # られない)。
  def container_state(config, record, timeout: CHILD_TIMEOUT_SECONDS)
    stdout, _err, status = run_child([*docker(config), "ps", "--quiet", "--filter", "name=^/?#{record['container']}$",
                                      "--filter", "label=#{CONTAINER_LABEL}"], timeout: timeout)
    return :unknown unless status&.success?

    stdout.strip.empty? ? :stopped : :running
  end

  # 名前で runner を探す。見つかれば id、無ければ :none、判定できなければ nil (一覧の失敗、形の違い、同じ名前が 2 つ)。
  def find_runner_id(repo, name)
    pages, code = gh_get("repos/#{repo}/actions/runners?per_page=100", paginate: true)
    return nil unless code == :ok && pages.is_a?(Array)

    runners = pages.flat_map { |page| page.is_a?(Hash) && page["runners"].is_a?(Array) ? page["runners"] : [nil] }
    return nil if runners.any? { |r| !r.is_a?(Hash) }

    found = runners.select { |r| r["name"] == name }
    return :none if found.empty?
    return nil unless found.length == 1

    id = found.first["id"]
    id.is_a?(Integer) && id.positive? ? id : nil
  end

  # ---- GitHub の API ---------------------------------------------------------------------------------------------

  # 公開範囲。private と public は、private・visibility・full_name の 3 つがそろったときだけ。ほかは unknown。
  # interruptible なら、signal を受けた時点で gh を止める (unknown になる)。
  def visibility(repo, interruptible: false, timeout: CHILD_TIMEOUT_SECONDS)
    check_visibility(repo, interruptible: interruptible, timeout: timeout).first
  end

  # 公開範囲と、判定の補い。戻り値: [private / public / unknown, 失敗の種類 (unknown のときだけ), public を示す値があるか]。
  # public を示す値は、返事の private が false か visibility が public のこと (名前や組がそろわなくても見る。#824 の F1)。
  def check_visibility(repo, interruptible: false, timeout: CHILD_TIMEOUT_SECONDS)
    data, code, failure = gh_get("repos/#{repo}", interruptible: interruptible, timeout: timeout)
    return ["unknown", failure || "返事の形が違う", false] unless code == :ok && data.is_a?(Hash)

    hint = data["private"] == false || data["visibility"] == "public"
    return ["unknown", "返事の名前が違う", hint] unless data["full_name"].is_a?(String) && data["full_name"].casecmp?(repo)

    if data["private"] == true && data["visibility"] == "private"
      ["private", nil, false]
    elsif data["private"] == false && data["visibility"] == "public"
      ["public", nil, true]
    else
      ["unknown", "返事の形が違う", hint]
    end
  end

  # JIT の runner を作り、JIT の設定 (無ければ nil) を返す。返事からは JIT の設定だけを使い、runner の id は使わない
  # (同一性は名前だけ)。作られたかどうかは、後片付けが名前で一覧を引いて決める。返事の本文は外に出さない。
  # signal を受けたと確かめられたら、gh を起動せずに :not_started を返す (登録は無いと言える)。signal は任意の時点に届くので、
  # この確かめの後に届いた分は、gh を起動した後に止めることになる。そのときは nil を返し、作られたかどうかは分からない
  # ものとして扱う (記録を残し、後片付けは名前で引く)。
  def create_jit(repo, name)
    return :not_started if interrupted?

    body = JSON.generate("name" => name, "runner_group_id" => RUNNER_GROUP_ID, "labels" => LABELS)
    data, code = gh_call("--method", "POST", "repos/#{repo}/actions/runners/generate-jitconfig", "--input", "-",
                         stdin: body, interruptible: true)
    return nil unless code == :ok && data.is_a?(Hash)

    jit = data["encoded_jit_config"]
    jit.is_a?(String) ? jit : nil
  end

  def gh_get(path, paginate: false, interruptible: false, timeout: CHILD_TIMEOUT_SECONDS)
    args = paginate ? [path, "--paginate", "--slurp"] : [path]
    gh_call(*args, interruptible: interruptible, timeout: timeout)
  end

  # run_child が status を返さなかった理由の、出力に載せる言い方 (#824)
  CHILD_FAILURES = { timeout: "gh が期限までに終わらない", interrupted: "signal で gh を止めた",
                     start: "gh を起動できない", unread: "gh の出力が閉じない" }.freeze

  # gh api を呼ぶ。戻り値: [JSON か nil, :ok / :not_found / :failed / :aborted (止めた・期限切れ・起動できない), 失敗の種類]。
  # 失敗の種類は、出力に載せてよい決まった言い方 (gh の exit code・HTTP 404・期限切れなど。成功なら nil)。gh の出力と error
  # の本文は外に出さない。
  def gh_call(*args, stdin: "", interruptible: false, timeout: CHILD_TIMEOUT_SECONDS)
    stdout, stderr, status, why = run_child(["gh", "api", "--hostname", HOST, *args], stdin: stdin,
                                                                                    interruptible: interruptible, timeout: timeout)
    return [nil, :aborted, CHILD_FAILURES.fetch(why)] if status.nil?
    unless status.success?
      exited = status.exitstatus ? "gh の exit #{status.exitstatus}" : "gh が signal で終わった"
      return [nil, :not_found, "#{exited} (HTTP 404)"] if stderr.include?("(HTTP 404)")

      return [nil, :failed, exited]
    end
    return [nil, :ok, nil] if stdout.strip.empty?

    [JSON.parse(stdout.scrub), :ok, nil]
  rescue JSON::ParserError
    [nil, :failed, "返事が JSON でない"]
  end

  # 子 process を起動し、stdout・stderr・status と、status が nil のときの理由を返す。timeout 秒を過ぎたとき、または
  # interruptible で signal を受けたときは、子を止めて (TERM → 5 秒 → KILL。検知の後は、この猶予も期限までの残りで切る)
  # status を nil にする。起動できない、子が終わった後も出力が閉じない (READ_GRACE_SECONDS) ときも、status は nil。
  # 理由は :timeout (期限切れ) / :interrupted (signal で止めた) / :start (起動できない・入出力の失敗) / :unread (出力が
  # 閉じない)。検知の後は、timeout を検知の期限までの残りで切る。残りが無ければ起動しない (:timeout)。
  def run_child(cmd, stdin: "", timeout: CHILD_TIMEOUT_SECONDS, interruptible: false)
    timeout = [timeout, remaining].min if @deadline
    return ["", "", nil, :timeout] if timeout <= 0

    Open3.popen3(*cmd) do |input, output, error, thread|
      track_child(thread.pid, true)
      feeder = Thread.new do
        input.write(stdin)
      rescue IOError, SystemCallError
        nil
      ensure
        input.close unless input.closed?
      end
      # 子を止めた後に stream が閉じられても、thread の例外を stderr に出さない
      readers = [output, error].map do |stream|
        Thread.new do
          Thread.current.report_on_exception = false
          stream.read
        end
      end
      begin
        deadline = now + timeout
        until thread.join(0.1)
          next unless now >= deadline || (interruptible && interrupted?)

          why = interruptible && interrupted? ? :interrupted : :timeout
          stop_child(thread)
          feeder.join(1)
          readers.each { |r| r.join(1) }
          return ["", "", nil, why]
        end
        feeder.join(1)
        # 子が終わった後も出力が閉じない (孫が pipe を持ち続ける) ときは、待ち続けずに失敗として扱う
        until_time = now + READ_GRACE_SECONDS
        return ["", "", nil, :unread] unless readers.all? { |r| r.join([until_time - now, 0].max) }

        [readers[0].value.to_s, readers[1].value.to_s, thread.value, nil]
      ensure
        track_child(thread.pid, false)
      end
    end
  rescue SystemCallError, IOError
    ["", "", nil, :start]
  end

  # TERM から KILL までは 5 秒。検知の後は期限までの残りで切る (下限 1 秒。検知の期限を延ばさない)。
  def stop_child(thread)
    signal_child(thread.pid, "TERM")
    grace = @deadline ? [[remaining, 1].max, 5].min : 5
    return if thread.join(grace)

    signal_child(thread.pid, "KILL")
    thread.join
  end

  # run_child が起動して、まだ終わっていない子の pid を覚える (別の thread からも呼ばれる)。
  def track_child(pid, alive)
    @children_lock ||= Mutex.new
    @children_lock.synchronize do
      @children ||= {}
      alive ? @children[pid] = true : @children.delete(pid)
    end
  end

  # 残っている子を止める (TERM、1 秒で KILL)。登録を消す thread が起動した gh を、once の終わりに残さない (例外で先に抜けたとき)。
  def reap_children
    pids = (@children_lock ||= Mutex.new).synchronize { (@children || {}).keys }
    return if pids.empty?

    pids.each { |pid| signal_child(pid, "TERM") }
    until_time = now + 1
    sleep 0.05 while now < until_time && pids.any? { |pid| child_alive?(pid) }
    pids.each { |pid| signal_child(pid, "KILL") if child_alive?(pid) }
  end

  def child_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH, Errno::EPERM
    false
  end

  # ---- state -----------------------------------------------------------------------------------------------------

  def state_dir
    value = ENV[STATE_ENV].to_s
    base = ENV["XDG_STATE_HOME"].to_s
    dir = if !value.empty? then value
          elsif base.start_with?(File::SEPARATOR) then File.join(base, "agent-tools", "ci-runner")
          else File.join(Dir.home, ".local", "state", "agent-tools", "ci-runner")
          end
    raise ConfigError, "state の dir は絶対 path にします" unless dir.start_with?(File::SEPARATOR)

    FileUtils.mkdir_p(dir, mode: 0o700)
    st = File.lstat(dir)
    raise ConfigError, "state の dir が directory ではありません" unless st.directory?
    raise ConfigError, "state の dir が自分の持ち物ではありません" unless st.uid == Process.uid
    raise ConfigError, "state の dir を group か other が使えます" if (st.mode & 0o077).positive?

    dir
  rescue SystemCallError
    raise ConfigError, "state の dir を用意できません"
  end

  def record_path(state, record)
    File.join(state, "#{record['name']}.json")
  end

  # 記録を置き、その file の lock (flock の排他) を持った descriptor を返す。置けなければ nil。
  # 一時 file を作り、lock を取ってから書き、link で記録の名前を付けて、一時 file の名前を外す。記録は、lock が付いてから
  # 見える (書きかけの記録も見えない)。link は同じ名前の記録を上書きしない (rename は上書きし、上書きされた記録の持ち主の
  # lock が新しい path から外れる)。一時 file は、自分で作れたときだけ消す。descriptor は close-on-exec なので、子が exec
  # した後は子に残らない。
  def write_record(state, record)
    path = record_path(state, record)
    tmp = "#{path}.tmp-#{Process.pid}"
    file = begin
      File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600)
    rescue SystemCallError
      return nil
    end
    begin
      raise IOError, "lock" unless file.flock(File::LOCK_EX | File::LOCK_NB)

      file.write(JSON.generate(record))
      file.flush
      File.link(tmp, path)
    rescue SystemCallError, IOError
      close_quietly(file)
      unlink_quietly(tmp)
      return nil
    end
    # 外せなくても、記録は置けている (一時 file の名前は record_paths の対象の外で、同じ file を指す)
    unlink_quietly(tmp)
    file
  end

  def unlink_quietly(path)
    File.delete(path)
  rescue SystemCallError
    nil
  end

  def close_quietly(file)
    file&.close
  rescue IOError, SystemCallError
    nil
  end

  # 記録を消す。消せた (もう無かった) ら true、消せなければ false。
  def remove_record(state, record)
    File.delete(record_path(state, record))
    true
  rescue Errno::ENOENT
    true
  rescue SystemCallError
    false
  end

  # 記録の path の一覧 (一時 file は名前の形で外れる)。
  def record_paths(state)
    Dir.children(state).sort.select { |n| n.match?(/\Aagent-tools-ci-[0-9a-f]{16}\.json\z/) }.map { |n| File.join(state, n) }
  end

  # 開いた記録の中身を読む。regular file でない、形の違う記録は nil (読めない記録として知らせる)。
  def parse_record(file, path)
    return nil unless file.stat.file?

    data = JSON.parse(file.read)
    return nil unless data.is_a?(Hash) && data.keys.sort == RECORD_KEYS.sort && valid_repo?(data["repo"]) &&
                      data["name"].is_a?(String) && data["name"].match?(RUNNER_NAME_RE) &&
                      data["container"] == data["name"] && data["created_at"].is_a?(Integer)
    return nil unless File.basename(path) == "#{data['name']}.json"

    data
  rescue JSON::ParserError, SystemCallError, IOError
    nil
  end

  # repo ごとの lock (once だけが取る。同じ repo の once を 2 つ動かさない)。取れれば true、ほかの process が持っていれば
  # false、lock の file を用意できなければ :unavailable を block に渡す。
  def with_lock(state, repo, &block)
    with_lock_file(File.join(state, "lock-#{Digest::SHA256.hexdigest(repo.downcase)[0, 16]}"), &block)
  end

  # lock の file を開いて flock を試す。block には true (取れた) / false (他が持つ) / :unavailable (開けない) を渡す。Ruby が
  # 開く file は close-on-exec なので、子 (gh・docker・serve の子) には渡らない。
  def with_lock_file(path)
    file = begin
      File.open(path, File::RDWR | File::CREAT | File::NOFOLLOW, 0o600)
    rescue SystemCallError
      nil
    end
    return yield(:unavailable) if file.nil?

    begin
      yield(file.flock(File::LOCK_EX | File::LOCK_NB) ? true : false)
    ensure
      file.close
    end
  end

  # ---- serve -----------------------------------------------------------------------------------------------------
  # 常駐の loop。repo ごとに once の子を 1 つ保ち、cleanup の子を定期的に起こす。記録と登録には触れない (PR 1 の不変条件は
  # once と cleanup が守る)。約束 (docs の「serve」):
  # 1. signal を確かめた (main の loop が flag を読んだ) 後は、新しい子を起こさない。
  # 2. 子への TERM は、trap の中でなく共通の出口から、追っている子の全部に送る。子は起こした直後に追う一覧に入れる。
  # 3. 戻るとき、直接起こした子は全部終わっているか、終わっていない子を出している (孫の gh・docker は残りうる)。
  # 4. 子は serve の lock を継がない (close-on-exec)。

  def serve(config, out)
    with_lock_file(File.join(state_dir, SERVE_LOCK)) do |locked|
      case locked
      when :unavailable
        serve_say(out, "serve: lock の file を用意できないので止めます")
        next EXIT_NOT_OK
      when false
        serve_say(out, "serve: 同じ state の serve が動いています")
        next EXIT_BUSY
      end
      install_serve_traps
      run_serve(config["repos"], out)
    end
  end

  def run_serve(repos, out)
    children = {}
    slots = repos.map { |repo| [repo, { next_at: now, failures: 0 }] }.to_h
    cleanup = { next_at: now }
    serve_say(out, "serve: 始めます (repo #{repos.length} 個)")
    left = []
    begin
      until serve_interrupted?
        reap_serve_children(children, slots, out)
        start_due_children(children, slots, cleanup, out)
        sleep SERVE_TICK_SECONDS
      end
    ensure
      # ふつうの終わり・signal・例外の共通の出口。追っている子の全部に TERM を送り、期限まで待つ
      left = stop_serve_children(children, out)
    end
    serve_say(out, "serve: signal を受けたので止めました")
    left.empty? ? EXIT_OK : EXIT_NOT_OK
  end

  # 期限の来た子を起こす。signal を確かめた後は起こさない (約束 1)。
  def start_due_children(children, slots, cleanup, out)
    if !serve_interrupted? && children.none? { |_, c| c[:kind] == :cleanup } && now >= cleanup[:next_at]
      # 起こせたときだけ 10 分後。起こせなければ、失敗の間の初め (30 秒) で起こし直す
      started = spawn_serve_child(children, { kind: :cleanup, repo: nil }, out)
      cleanup[:next_at] = now + (started ? SERVE_CLEANUP_SECONDS : SERVE_BACKOFF_SECONDS)
    end
    slots.each do |repo, slot|
      return if serve_interrupted?
      next if now < slot[:next_at] || children.any? { |_, c| c[:repo] == repo }
      next if spawn_serve_child(children, { kind: :once, repo: repo }, out)

      wait = serve_backoff!(slot)
      slot[:next_at] = now + wait
      serve_say(out, "serve: #{repo}: 次は #{wait.round} 秒後に起こします")
    end
  end

  # 子を起こし、直後に追う一覧に入れる (約束 2)。起こせなければ false。
  def spawn_serve_child(children, child, out)
    args = child[:kind] == :cleanup ? ["cleanup"] : ["once", child[:repo]]
    pid = Process.spawn(*serve_child_command(*args), in: File::NULL)
    children[pid] = child.merge(started: now)
    true
  rescue SystemCallError => e
    serve_say(out, "serve: #{serve_child_label(child)} を起こせませんでした (#{e.class})")
    false
  end

  # 子の command。test が差し替える (load して替えた定数は、子の process に届かないため)。
  def serve_child_command(*args)
    [RbConfig.ruby, SCRIPT_PATH, *args]
  end

  def reap_serve_children(children, slots, out)
    children.keys.each do |pid|
      status = begin
        result = Process.wait2(pid, Process::WNOHANG)
        next if result.nil?

        result[1]
      rescue Errno::ECHILD
        nil
      end
      child = children.delete(pid)
      if child[:kind] == :cleanup
        code = serve_exit_code(status)
        serve_say(out, "serve: cleanup が #{serve_how(status)} で終わりました") unless code&.zero?
      else
        once_finished(slots.fetch(child[:repo]), child, status, out)
      end
    end
  end

  # once の子の終わり方から、次を起こす時刻を決める (docs の「serve」の間の表)。
  def once_finished(slot, child, status, out)
    ended = now
    code = serve_exit_code(status)
    if code&.zero? && ended - child[:started] >= SERVE_QUICK_SECONDS
      slot[:failures] = 0
      slot[:next_at] = child[:started] + SERVE_GAP_SECONDS
    elsif code == EXIT_USAGE
      slot[:next_at] = ended + SERVE_CONFIG_RETRY_SECONDS
    elsif code == EXIT_BUSY
      slot[:next_at] = ended + SERVE_BUSY_RETRY_SECONDS
    else
      slot[:next_at] = ended + serve_backoff!(slot)
    end
    wait = [slot[:next_at] - ended, 0].max
    serve_say(out, "serve: #{child[:repo]}: once が #{serve_how(status)} で終わりました (次は #{wait.round} 秒後)")
  end

  # 失敗の数を 1 つ増やし (上限 SERVE_BACKOFF_MAX_COUNT)、次までの秒を返す。
  def serve_backoff!(slot)
    slot[:failures] = [slot[:failures] + 1, SERVE_BACKOFF_MAX_COUNT].min
    [SERVE_BACKOFF_SECONDS * (2**(slot[:failures] - 1)), SERVE_BACKOFF_MAX_SECONDS].min
  end

  # signal で終わった子と、終わり方が分からない子は nil (失敗として扱う)。
  def serve_exit_code(status)
    return nil if status.nil? || status.signaled?

    status.exitstatus
  end

  def serve_how(status)
    return "終わり方が分からない形" if status.nil?
    return "signal (#{Signal.signame(status.termsig)})" if status.signaled?

    "exit #{status.exitstatus}"
  end

  def serve_child_label(child)
    child[:kind] == :cleanup ? "cleanup" : "#{child[:repo]} の once"
  end

  # 追っている子の全部に TERM を送り、期限 (最初の signal から SERVE_STOP_SECONDS。signal でなければ今から) まで待つ。
  # 終わらなかった子を出して返す。KILL は送らない (container を止めず、見張りを外すだけなので)。
  def stop_serve_children(children, out)
    deadline = @serve_stop_at || now + SERVE_STOP_SECONDS
    children.each_key { |pid| signal_child(pid, "TERM") }
    until children.empty? || now >= deadline
      children.keys.each do |pid|
        children.delete(pid) if Process.waitpid(pid, Process::WNOHANG)
      rescue Errno::ECHILD
        children.delete(pid)
      end
      sleep [0.1, [deadline - now, 0].max].min unless children.empty?
    end
    children.each do |pid, child|
      serve_say(out, "serve: #{serve_child_label(child)} (pid #{pid}) が #{SERVE_STOP_SECONDS} 秒で終わりませんでした (止めずに残します)")
    end
    children.values
  end

  # trap は flag と最初の signal の時刻を記録するだけ (子への TERM は共通の出口から送る)。2 回目の signal で期限を延ばさない。
  def install_serve_traps
    @serve_interrupted = false
    @serve_stop_at = nil
    TRAPPED_SIGNALS.each do |name|
      Signal.trap(name) do
        @serve_interrupted = true
        @serve_stop_at ||= now + SERVE_STOP_SECONDS
      end
    end
  end

  def serve_interrupted?
    @serve_interrupted == true
  end

  # 1 行出す。書けなくても止める処理を続ける。
  def serve_say(out, line)
    out.puts line
    out.flush
  rescue IOError, SystemCallError
    nil
  end

  # ---- そのほか --------------------------------------------------------------------------------------------------

  def docker(config)
    ["docker", "--context", config["docker_context"]]
  end

  def poll_seconds
    value = ENV[POLL_ENV].to_s
    return DEFAULT_POLL_SECONDS if value.empty?

    seconds = Integer(value, 10)
    POLL_RANGE.cover?(seconds) ? seconds : DEFAULT_POLL_SECONDS
  rescue ArgumentError
    DEFAULT_POLL_SECONDS
  end

  # 判定できない状態を許す秒 (#824)。env で 1〜120 秒に縮められる。空・数でない・範囲の外は 120 秒 (延ばせない)。
  def unknown_give_up_seconds
    value = ENV[UNKNOWN_ENV].to_s
    return UNKNOWN_GIVE_UP_SECONDS if value.empty?

    seconds = Integer(value, 10)
    UNKNOWN_RANGE.cover?(seconds) ? seconds : UNKNOWN_GIVE_UP_SECONDS
  rescue ArgumentError
    UNKNOWN_GIVE_UP_SECONDS
  end

  # 判定できない答えを受けてから、次の確かめを始めるまでの秒。確かめの間隔を縮めたときは、短い方。
  def unknown_retry_seconds
    [UNKNOWN_RETRY_SECONDS, poll_seconds].min
  end

  # 見張りの途中の 1 行。書けなくても見張りを続ける (出力の失敗で job を止めない)。
  def say_quietly(out, line)
    return if out.nil?

    out.puts line
    out.flush if out.respond_to?(:flush)
  rescue IOError, SystemCallError
    nil
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # signal は flag を立て、検知の期限を決める。
  def install_traps
    @interrupted = false
    @deadline = nil
    TRAPPED_SIGNALS.each do |name|
      Signal.trap(name) do
        @interrupted = true
        @deadline ||= now + STOP_GIVE_UP_SECONDS
      end
    end
  end

  def interrupted?
    @interrupted == true
  end

  # 検知 (signal か、private と確かめられない) の時点で、戻るまでの期限を決める。すでに決まっていれば変えない。
  def detect!
    @deadline ||= now + STOP_GIVE_UP_SECONDS
  end

  # 検知の期限までの残り (秒)。期限が無ければ CHILD_TIMEOUT_SECONDS。
  def remaining
    @deadline ? @deadline - now : CHILD_TIMEOUT_SECONDS
  end
end

exit CiRunner.main(ARGV) if $PROGRAM_NAME == __FILE__
