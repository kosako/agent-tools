#!/usr/bin/env ruby
# frozen_string_literal: true

# catalog-requirements: 今の directory の repo が採用した版の、engineering-catalog の品質の要求の文書を取る (#984)。
# AI を使わず、決まった規則だけで判定する。運用と規則の正本は docs/catalog-requirements.md。
#
# 採用した版: HEAD の commit の `.github/workflows/ci.yml` が呼ぶ engineering-catalog の部品の pin (40 桁の SHA) が指す、
# 版の tag。作業ツリーの変更、pin の後ろの comment、`.copier-answers.yml` は使わない。決められなければ、推測した版や
# 最新の版に替えずに止める。
#
# 取る文書: その版の `docs/requirements/` の直下の README.md と、名前が `quality.` か `testing.` で始まる `.md`。git の
# blob の hash を確かめ、全部そろったときだけ `--out` の directory を作る (途中で失敗したら何も残さない)。
#
# GitHub の API は `gh api` の GET だけ (shell を通さず、env の GH_REPO は渡さず、host は github.com に固定する)。
#
# exit:
# - 0: ready。文書を --out に置いた。
# - 1: unavailable。部品を呼んでいる (か、呼んでいる可能性がある) が、比べられない。
# - 2: usage / --out の不正 / repo を選ぶ git の環境変数を継承している / repo や HEAD を読めない / --out か stdout に
#   書けない / 想定外の失敗。
# - 3: not_applicable。部品を呼んでいない。
# 0・1・3 では stdout に JSON を 1 つ出す。2 では stderr に 1 行 (usage の誤りは usage も同じ行に) を出し、stdout には
# 何も出さない。ただし stdout への書き込みの途中で失敗したときは、書いた分が残りうる (exit 2 の stdout は使わない)。
# stdout に書けなかったときは、作った --out を消してから exit 2 にする。

require "date"
require "digest/sha1"
require "fileutils"
require "json"
require "open3"
require "psych"
require "tmpdir"
require "yaml"

# C locale (LC_ALL=C や LANG の未設定) でも、読む text を UTF-8 として扱う (#432)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module CatalogRequirements
  NAME = "personal-catalog-requirements"
  CATALOG_REPO = "kosako/engineering-catalog"
  CI_FILE = ".github/workflows/ci.yml"
  REQUIREMENTS_DIR = "docs/requirements"
  README = "README.md"
  MANIFEST = "manifest.json"

  EXIT_READY = 0
  EXIT_UNAVAILABLE = 1
  EXIT_ERROR = 2
  EXIT_NOT_APPLICABLE = 3

  # repository / index の選び方を変える git の環境変数 (personal-ci-check と同じ集合)。
  GIT_REPO_ENV = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
                    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE].freeze
  TREE_ENTRY_RE = /\A(\d{6}) (blob|tree|commit) ([0-9a-f]{40}|[0-9a-f]{64}) +(\d+|-)\t(.+)\z/m.freeze
  REGULAR_MODES = %w[100644 100755].freeze
  SHA_RE = /\A[0-9a-f]{40}\z/.freeze

  # 部品を呼ぶ `uses` の先頭。GitHub は owner と repo の大文字と小文字を区別しない。path は区別する。
  CALL_PREFIX = %r{(?i:kosako/engineering-catalog)/actions/}.freeze
  CALL_RE = %r{\A#{CALL_PREFIX}(?<component>[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*)@(?<pin>[0-9a-f]{40})\z}.freeze
  # 版の tag (頭に 0 を付けない。桁数に上限を置かず、数で比べる)。
  VERSION_RE = /\Av(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)\z/.freeze
  # 要求の文書の候補 (この接頭辞で始まり `.md` で終わる名前) と、その名前の形。候補なのに形が外れれば、飛ばさずに止める
  # (一部の要求だけで比べないため)。
  CANDIDATE_PREFIXES = %w[quality. testing.].freeze
  CANDIDATE_SUFFIX = ".md"
  REQUIREMENT_RE = /\A(?:quality|testing)\.[a-z0-9]+(?:-[a-z0-9]+)*\.md\z/.freeze

  MAX_CI_BYTES = 1024 * 1024
  MAX_DEPTH = 64
  MAX_REQUIREMENTS = 32
  MAX_DOC_BYTES = 64 * 1024
  MAX_TOTAL_BYTES = 512 * 1024
  PER_PAGE = 100
  MAX_TAG_PAGES = 10
  TREE_TYPES = %w[blob tree commit].freeze
  MAX_API_CALLS = 60
  MAX_API_SECONDS = 120
  MAX_RESPONSE_BYTES = 8 * 1024 * 1024
  READER_GRACE_SECONDS = 1

  class UsageError < StandardError; end
  # run 全体の失敗 (exit 2)。
  class RunError < StandardError; end
  # ci.yml を YAML の workflow として読めない。本文の文字列で、対象外か比べられないかを分ける。
  class UnreadableError < StandardError; end
  # 部品を呼んでいない (exit 3)。
  class NotApplicable < StandardError; end
  # 比べられない (exit 1)。message は決まった文言だけにする。
  class Unavailable < StandardError; end

  # AST を作る前に、parse の event で入れ子の深さを数えて打ち切る (personal-ci-check と同じ)。
  class DepthGuard < Psych::Handler
    def initialize
      super
      @depth = 0
    end

    def start_sequence(*)
      enter
    end

    def start_mapping(*)
      enter
    end

    def end_sequence
      @depth -= 1
    end

    def end_mapping
      @depth -= 1
    end

    private

    def enter
      @depth += 1
      raise UnreadableError if @depth > MAX_DEPTH
    end
  end

  # GitHub の API を gh で読む (GET だけ)。回数・時間・応答の大きさに上限を置く。process の止め方は personal-ci-check と
  # 同じで、gh は自分の process group で起動し、pipe を読み終えてから回収する。
  class GitHubApi
    attr_reader :calls

    def initialize(dir, seconds: MAX_API_SECONDS, max_bytes: MAX_RESPONSE_BYTES)
      @dir = dir
      @deadline = now + seconds
      @max_bytes = max_bytes
      @calls = 0
    end

    # what は、読めなかったときの理由に使う決まった文言。
    def json(path, what)
      raise Unavailable, "#{what} (API の呼び出しの上限)" if @calls >= MAX_API_CALLS
      raise Unavailable, "#{what} (時間の上限)" if now >= @deadline

      @calls += 1
      out, status = run_gh(["api", "--hostname", "github.com", "--method", "GET", path], what)
      raise Unavailable, "#{what} (gh の失敗)" unless status.success?

      text = out.force_encoding(Encoding::UTF_8)
      raise Unavailable, "#{what} (応答の形)" unless text.valid_encoding?

      JSON.parse(text)
    rescue JSON::ParserError
      raise Unavailable, "#{what} (応答の形)"
    end

    private

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # 上限は、pipe を読む間と、gh の本体の終わりを待つ間の両方で見る。reader が上限で読むのをやめて終わっても、回収の前に
    # 見るので、group の子が残っていれば止める。起動した後に例外が出たときも、回収していない gh と group を止めて回収する。
    # 全部の reader が終わり、上限に当たらず、gh が終わって回収できたら、期限の直後でも結果を使う (読み終えているため)。
    def run_gh(args, what)
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      [out_r, err_r].each(&:binmode)
      @live = nil # 起動して、まだ回収していない gh の PID
      readers = []
      begin
        # 起動と PID の記録の間で割り込まれると、起動した gh を見失うので、その間は thread の割り込みを保留する (best effort。
        # 非同期の割り込みは前提の外)。
        Thread.handle_interrupt(Object => :never) do
          @live = Process.spawn({ "GH_REPO" => nil }, "gh", *args, chdir: @dir, in: File::NULL, out: out_w, err: err_w,
                                                                        pgroup: true)
        end
      rescue SystemCallError
        raise Unavailable, "#{what} (gh を起動できない)"
      end
      out_w.close
      err_w.close
      readers << reader(out_r)
      readers << reader(err_r)
      # reader の生死を先に見てから上限を確かめる。全部の reader が終わっていれば、:over はもう変わらないので、この確かめで
      # 決まる (確かめの後に上限を超えて終わった reader を見落とさない)。
      loop do
        done = readers.none?(&:alive?)
        stop_at_limit(readers, what)
        break if done

        sleep 0.02
      end
      # 回収 (wait2) の前には、毎回上限を確かめる。回収した後の PID には signal を送らない (回収と @live を消すことの間は
      # 割り込みを保留する)。
      status = nil
      loop do
        stop_at_limit(readers, what)
        Thread.handle_interrupt(Object => :never) do
          status = Process.wait2(@live, Process::WNOHANG)&.last
          @live = nil if status
        end
        break if status

        sleep 0.02
      end
      [readers[0].value, status]
    ensure
      begin
        stop(readers) if @live
      ensure
        [out_r, out_w, err_r, err_w].each { |io| io&.close unless io&.closed? }
      end
    end

    # 上限に当たっていれば、gh と group を止めて回収し、Unavailable にする。
    def stop_at_limit(readers, what)
      reason = if readers.any? { |t| t[:over] }
                 "応答の大きさの上限"
               elsif now >= @deadline
                 "時間の上限"
               end
      return if reason.nil?

      stop(readers)
      raise Unavailable, "#{what} (#{reason})"
    end

    # pipe を上限まで読む thread。届いた分だけを読み (readpartial)、上限を超えたら :over を立てて読むのを止める。
    def reader(io)
      limit = @max_bytes
      thread = Thread.new do
        buffer = String.new(encoding: Encoding::BINARY)
        loop do
          chunk = io.readpartial(64 * 1024)
          if buffer.bytesize + chunk.bytesize > limit
            Thread.current[:over] = true
            break
          end
          buffer << chunk
        rescue EOFError
          break
        end
        buffer
      end
      thread.report_on_exception = false
      thread
    end

    # 回収していない gh の本体と group を止めて回収し、pipe の EOF (group の外へ移った子の終わり) を待たずに reader を止める。
    # signal を送るのは、回収する前の PID (@live) だけ。回収したら @live を消すので、同じ PID に 2 回は送らない。
    def stop(readers)
      Thread.handle_interrupt(Object => :never) do # 止めて回収し @live を消すまでは、割り込みを保留する
        pid = @live
        if pid
          [-pid, pid].each do |target|
            Process.kill("KILL", target)
          rescue Errno::ESRCH, Errno::EPERM
            nil # 自分で終わって zombie になった gh だけの group への kill は、macOS では EPERM になる
          end
          begin
            Process.wait(pid)
          rescue Errno::ECHILD
            nil
          end
          @live = nil
        end
      end
      readers.each do |thread|
        thread.kill unless thread.join(READER_GRACE_SECONDS)
        thread.join
      rescue StandardError
        nil # 読みかけで止めた thread の例外は使わない
      end
    end
  end

  module_function

  def usage
    "usage: #{NAME} --out <絶対 path の、まだ無い directory> | --help"
  end

  def help
    <<~TEXT
      #{usage}
      今の directory の git repo が、HEAD の commit の #{CI_FILE} で engineering-catalog の部品
      (#{CATALOG_REPO}/actions/ の下) を呼んでいれば、その pin が指す版の品質の要求の文書を --out に置く。
      置くのは #{REQUIREMENTS_DIR}/ の直下の README.md と、quality. か testing. で始まる .md と、#{MANIFEST}。
      全部そろったときだけ --out を作る。GitHub の API は GET だけ。
      stdout は JSON 1 つ (schema_version / status / reason / catalog / files)。
      exit: 0 = ready / 1 = unavailable (比べられない) / 2 = usage・repo を読めない・想定外の失敗 /
            3 = not_applicable (部品を呼んでいない)
    TEXT
  end

  def main(argv)
    if argv == ["--help"] || argv == ["-h"]
      $stdout.puts help
      return EXIT_READY
    end
    raise UsageError, "--out <絶対 path> だけを渡してください" unless argv.size == 2 && argv[0] == "--out"

    inherited = GIT_REPO_ENV.select { |k| ENV.key?(k) }
    unless inherited.empty?
      raise RunError, "#{inherited.join(' / ')} を継承しているので、今の directory の repo を確かめられません (外して実行してください)"
    end

    report, code, pending = run(Dir.pwd, argv[1])
    if pending
      write_out(pending, report) { emit(report) }
    else
      emit(report)
    end
    code
  rescue UsageError => e
    $stderr.puts "#{NAME}: #{e.message}。#{usage}"
    EXIT_ERROR
  rescue RunError => e
    $stderr.puts "#{NAME}: #{e.message}"
    EXIT_ERROR
  rescue StandardError, SystemStackError => e
    # 想定外の例外を Ruby の既定 (exit 1 = unavailable と同じ値) で終わらせない。
    $stderr.puts "#{NAME}: 想定外の失敗です (#{e.class})"
    EXIT_ERROR
  end

  # stdout に JSON を書く。書けなければ (読み手が pipe を閉じた、など) RunError にする。--out を作った実行では、write_out が
  # --out の親の中でこれを呼び、失敗したら作った --out を消す。syswrite で書くので、終了の時に残りを flush して失敗する
  # ことは無い。Ruby 3.x の stdout の EPIPE も、rescue すれば signal の終了にならない (例外の SIGPIPE の印は、捕まえずに
  # 終わったときだけ使われる)。途中まで書いた後に失敗したときは、書いた分は取り消せない (exit 2 の stdout は使わない)。
  def emit(report)
    data = "#{JSON.pretty_generate(report)}\n".b
    until data.empty?
      written = $stdout.syswrite(data)
      data = data.byteslice(written..-1)
    end
  rescue SystemCallError, IOError => e
    raise RunError, "stdout に書けません (#{e.class})"
  end

  # [report, exit, 書く物 (exit 0 のときだけ。write_out に渡す)] を返す。
  def run(dir, out)
    commit = git(dir, "rev-parse", "--verify", "--end-of-options", "HEAD^{commit}").strip
    target = check_out!(dir, out)
    catalog = nil
    begin
      pin = adopted_pin(dir, commit)
      api = GitHubApi.new(dir)
      catalog = { "repo" => CATALOG_REPO, "version" => version_of(api, pin), "commit" => pin }
      docs = fetch_documents(api, pin)
    rescue NotApplicable => e
      return [report("not_applicable", e.message, nil, []), EXIT_NOT_APPLICABLE, nil]
    rescue Unavailable => e
      return [report("unavailable", e.message, catalog, []), EXIT_UNAVAILABLE, nil]
    end

    files = docs.map { |d| { "name" => d[:name], "sha" => d[:sha], "size" => d[:content].bytesize } }
    ready = report("ready", nil, catalog, files)
    [ready, EXIT_READY, { target: target, docs: docs }]
  end

  def report(status, reason, catalog, files)
    { "schema_version" => 1, "status" => status, "reason" => reason, "catalog" => catalog, "files" => files }
  end

  # ---- --out ---------------------------------------------------------------------------------------

  # 書く先。given は渡された --out の親の path (書くときはここから入る)、stat は検査した時の親の実体 (dev と ino)、name は
  # --out の最後の名前、roots は repo の作業ツリーと git の directory の実体の path。
  Target = Struct.new(:given, :stat, :name, :roots)

  # --out の形を確かめ、書く先を返す。
  def check_out!(dir, out)
    raise UsageError, "--out は絶対 path で渡してください" unless out.start_with?("/") && !out.include?("\0")
    raise UsageError, "--out の最後の名前が使えません" if [".", "..", "/"].include?(File.basename(out)) || out.end_with?("/")
    raise UsageError, "--out がもうあります (まだ無い directory を渡してください)" if entry?(out)

    parent = begin
      File.realpath(File.dirname(out))
    rescue SystemCallError
      raise UsageError, "--out の親の directory がありません"
    end
    raise UsageError, "--out の親が directory ではありません" unless File.directory?(parent)

    roots = [git(dir, "rev-parse", "--show-toplevel"), git(dir, "rev-parse", "--git-common-dir")].map do |raw|
      # git が付けた LF だけを外す (chomp は CR も外すので、名前が CR で終わる作業ツリーを別の path に読み違える)。
      File.realpath(raw.delete_suffix("\n").force_encoding(Encoding::UTF_8), dir)
    end
    raise UsageError, "--out は repo の外に置いてください" if roots.any? { |root| inside?(parent, root) }

    Target.new(File.dirname(out), File.stat(parent), File.basename(out), roots)
  end

  def entry?(path)
    File.lstat(path)
    true
  rescue Errno::ENOENT, Errno::ENOTDIR
    false
  end

  # path が root か、その下か。大文字小文字を区別しない file system でも判定できるよう、名前ではなく実体で比べる。
  def inside?(path, root)
    loop do
      return true if File.identical?(path, root)

      up = File.dirname(path)
      return false if up == path

      path = up
    end
  end

  # --out を書き、stdout に結果を出す (block)。前提: 実行の間、ほかの process が --out の親の directory と --out の名前を
  # 変えない。非同期の割り込み (signal の SIGINT や SIGTERM、Thread#raise、Timeout.timeout) で止めたときの後片付けと報告は
  # 守らない (作った物が残ることがある。保留の形は best effort)。前提の外の変更のうち、次は見つけて止める: 親の path が
  # 検査の後に別の directory を指すようになった (symlink の張り替えを含む)、親が repo の中へ動いた、書く前に --out の名前が
  # 現れた。
  #
  # 渡された親の path から 1 回だけ入り (chdir)、検査した実体と同じで、repo の外にあることを確かめ直す。その後の、書き込み、
  # 名前の取得、rename、stdout への出力、失敗したときの後片付けは、すべてその中で相対の名前で行う (path から入り直さない)。
  # 文書は一時の directory にそろえ、--out の名前を mkdir (0700) で先に取ってから (もうあれば止める。空の directory も置き
  # 換えない)、一時の directory をその名前へ rename する。
  #
  # | 物 | 作る所 | 消す所 |
  # | 一時の directory | mktmpdir | rename で --out になる。それより前に失敗したら消す |
  # | 取った名前 (空の directory) | mkdir が返った時 | rename で一時の directory に置き換わる。それより前に失敗したら、同じ
  # |   |   | 実体 (控えを取れなければ directory) で空のときだけ消す |
  # | --out | rename が返った時 | stdout に書けなければ、rename の前に控えた一時の directory の実体と同じときだけ消す |
  #
  # 後片付けは best effort で、消せなかった物は stderr の 1 行に書く。
  def write_out(pending, manifest, &block)
    target = pending[:target]
    Dir.chdir(target.given) do
      raise RunError, "--out の親が途中で変わりました" unless same_file?(File.stat("."), target.stat)
      raise RunError, "--out は repo の外に置いてください" if target.roots.any? { |root| inside?(File.realpath("."), root) }

      publish(target.name, pending[:docs], manifest, &block)
    end
  rescue SystemCallError => e # 親に入れない (途中で消された、など)
    raise RunError, "--out に書けません (#{e.class})"
  end

  # 今の directory (--out の親) の中で、name に文書を置いてから block を呼ぶ。物を作る操作と、作ったことの印 (tmp、
  # claimed、renamed) を付けることの間と、後片付けの間は、thread の割り込みを保留する (best effort。非同期の割り込みは前提の
  # 外で、既定の SIGINT や Timeout の throw はこの保留を通らない)。権限は umask によらずそろえる
  # (directory は 0700、文書は 0600)。
  def publish(name, docs, manifest)
    tmp = nil
    claimed = false
    claimed_stat = nil
    renamed = false
    published = nil
    begin
      Thread.handle_interrupt(Object => :never) { tmp = Dir.mktmpdir(".#{NAME}-", ".") }
      File.chmod(0o700, tmp)
      docs.each { |d| write_file(File.join(tmp, d[:name]), d[:content]) }
      write_file(File.join(tmp, MANIFEST), "#{JSON.pretty_generate(manifest)}\n")
      published = File.lstat(tmp) # rename の後も同じ実体
      begin
        Thread.handle_interrupt(Object => :never) do
          Dir.mkdir(name, 0o700)
          claimed = true
        end
      rescue Errno::EEXIST
        raise RunError, "--out が途中で現れました"
      end
      claimed_stat = File.lstat(name)
      Thread.handle_interrupt(Object => :never) do
        File.rename(tmp, name)
        renamed = true
        tmp = nil
        claimed = false
      end
      yield
    rescue Exception => e # 中断でも後片付けをする
      Thread.handle_interrupt(Object => :never) do # 後片付けと報告の途中で、thread の割り込みに切られない
        left = []
        if renamed
          left << "作った --out" unless unpublish(name, published)
        else
          left << "一時の directory" if tmp && !remove_tree(tmp)
          left << "取った --out の名前" if claimed && !release(name, claimed_stat)
        end
        fail_with(e, left, renamed ? "stdout に書けません" : "--out に書けません")
      end
    end
  end

  # file を書き、umask によらず 0600 にする。
  def write_file(path, content)
    File.binwrite(path, content)
    File.chmod(0o600, path)
  end

  # 後片付けの後に、例外を投げ直す。StandardError と SystemStackError (main が想定外として exit 2 にするもの) は、消せなかった
  # 物を添えた RunError にする (exit 2 の stderr の 1 行に載る)。ほかの例外 (中断など) は、消せなかった物があれば stderr に
  # 書いてから、そのまま投げ直す。
  def fail_with(error, left, what)
    note = left.empty? ? "" : "。消せなかった物: #{left.join('、')}"
    unless error.is_a?(StandardError) || error.is_a?(SystemStackError)
      $stderr.puts "#{NAME}: 中断しました#{note}" unless left.empty?
      raise error
    end

    message = if error.is_a?(RunError)
                error.message
              elsif error.is_a?(SystemCallError)
                "#{what} (#{error.class})"
              else
                "#{what} (想定外の #{error.class})"
              end
    raise RunError, message + note
  end

  # 一時の directory を消す。消えたと確かめられたら true (状態を読めないときは false)。
  def remove_tree(path)
    FileUtils.rm_rf(path)
    File.lstat(path)
    false
  rescue Errno::ENOENT
    true
  rescue SystemCallError
    false
  end

  # 取った名前が、まだ自分の作った空の directory なら消す。自分の物が残っていなければ true。実体の控えが無い (mkdir の
  # 直後の lstat に失敗した) ときは、directory であれば自分の物とみなす (rmdir は空でなければ消さない)。
  def release(name, stat)
    current = File.lstat(name)
    return true unless stat ? same_file?(current, stat) : current.directory?

    Dir.rmdir(name)
    true
  rescue Errno::ENOENT
    true
  rescue SystemCallError
    false
  end

  # 作った --out を、rename の前に控えた実体と同じときだけ消す。自分の物が残っていなければ true。
  def unpublish(name, stat)
    return true unless same_file?(File.lstat(name), stat)

    remove_tree(name)
  rescue Errno::ENOENT
    true
  rescue SystemCallError
    false
  end

  def same_file?(stat, other)
    stat.dev == other.dev && stat.ino == other.ino
  end

  # ---- 採用した版 ------------------------------------------------------------------------------------

  # HEAD の ci.yml が呼ぶ部品の pin を返す。
  def adopted_pin(dir, commit)
    content = read_ci(dir, commit)
    calls = begin
      component_calls(content)
    rescue UnreadableError
      # 読めた所だけで決めない。部品の名前があれば、呼んでいる可能性があるとして止める。
      raise Unavailable, "ci.yml を読めない (部品を呼んでいる可能性がある)" if content.scrub.match?(CALL_PREFIX)

      raise NotApplicable, "ci.yml を読めないが、部品の名前は無い"
    end
    raise NotApplicable, "部品を呼んでいない" if calls.empty?

    pins = calls.map do |uses|
      m = CALL_RE.match(uses)
      if m.nil? || m[:component].split("/").any? { |s| [".", ".."].include?(s) }
        raise Unavailable, "部品の呼び出しが、40 桁の SHA で pin した形でない"
      end

      m[:pin]
    end
    raise Unavailable, "部品の pin が 1 つに決まらない" unless pins.uniq.size == 1

    pins.first
  end

  def read_ci(dir, commit)
    tree = commit
    *parents, name = CI_FILE.split("/")
    parents.each do |segment|
      entry = tree_entries(dir, tree).find { |e| e[:name] == segment }
      raise NotApplicable, "ci.yml が無い" if entry.nil? || entry[:type] != "tree"

      tree = entry[:oid]
    end
    entry = tree_entries(dir, tree).find { |e| e[:name] == name }
    raise NotApplicable, "ci.yml が無い" if entry.nil?
    unless entry[:type] == "blob" && REGULAR_MODES.include?(entry[:mode])
      raise Unavailable, "ci.yml が通常の file でない"
    end
    raise Unavailable, "ci.yml が大きすぎる" if entry[:size] > MAX_CI_BYTES

    git(dir, "cat-file", "blob", entry[:oid]).force_encoding(Encoding::UTF_8)
  end

  # steps の uses のうち、部品を呼ぶものを書かれたまま返す。前後の空白は候補の判定でだけ無視し、形の検査で落とす。
  def component_calls(content)
    doc = load_yaml(content)
    jobs = doc.is_a?(Hash) ? doc["jobs"] : nil
    raise UnreadableError unless jobs.is_a?(Hash) && !jobs.empty?

    lists = jobs.values.map do |job|
      raise UnreadableError unless job.is_a?(Hash)
      # steps の無い job (別の workflow を呼ぶ job など) は数えない。書いてあるのに配列でない (null を含む) なら崩れている。
      next unless job.key?("steps")

      steps = job["steps"]
      raise UnreadableError unless steps.is_a?(Array)

      steps
    end
    # alias で同じ list、同じ step、同じ uses の文字列を何度も指せるので、同じ実体は 1 回だけ見る (alias の数だけ長い文字列を
    # 読み直さない)。
    steps = lists.compact.uniq(&:object_id).flatten(1).uniq(&:object_id)
    uses_list = steps.map do |step|
      raise UnreadableError unless step.is_a?(Hash)
      next unless step.key?("uses")

      uses = step["uses"]
      raise UnreadableError unless uses.is_a?(String)

      uses
    end
    uses_list.compact.uniq(&:object_id).select { |uses| uses.strip.match?(/\A#{CALL_PREFIX}/) }
  end

  # personal-ci-check の load_yaml と同じ読み方 (文書は 1 つ、明示の tag・merge key・key の重なり・深い入れ子は読まない。
  # anchor と alias は許す)。
  def load_yaml(content)
    raise UnreadableError unless content.valid_encoding?

    Psych::Parser.new(DepthGuard.new).parse(content)
    documents = Psych.parse_stream(content).children
    raise UnreadableError unless documents.size == 1

    root = documents.first.root
    check_ast!(root)
    doc = if Psych::VERSION.split(".").first.to_i >= 4
            YAML.safe_load(content, permitted_classes: [Date, Time], aliases: true)
          else
            YAML.safe_load(content, [Date, Time], [], true)
          end
    check_keys!(root, doc)
    doc
  rescue Psych::Exception, ArgumentError
    raise UnreadableError
  end

  def check_ast!(root)
    stack = [root]
    until stack.empty?
      node = stack.pop
      raise UnreadableError if node.respond_to?(:tag) && node.tag

      if node.is_a?(Psych::Nodes::Mapping)
        node.children.each_slice(2) do |key, _child|
          raise UnreadableError if !key.is_a?(Psych::Nodes::Scalar) || key.value == "<<"
        end
      end
      node.children&.each { |child| stack.push(child) }
    end
  end

  def check_keys!(node, value)
    case node
    when Psych::Nodes::Mapping
      pairs = node.children.each_slice(2).to_a
      raise UnreadableError unless pairs.map { |key, _child| key.value }.uniq.size == pairs.size
      raise UnreadableError unless value.is_a?(Hash) && value.size == pairs.size

      values = value.values
      pairs.each_with_index { |(_key, child), i| check_keys!(child, values[i]) }
    when Psych::Nodes::Sequence
      raise UnreadableError unless value.is_a?(Array) && value.size == node.children.size

      node.children.each_with_index { |child, i| check_keys!(child, value[i]) }
    end
  end

  # pin を指す版の tag のうち、一番新しいもの。一覧は最後の page まで読む。commit.sha は、注釈つき tag でも、たどった先の
  # commit を返す。
  def version_of(api, pin)
    what = "版の tag の一覧を読めない"
    matched = []
    (1..MAX_TAG_PAGES + 1).each do |page|
      raise Unavailable, "#{what} (page の上限)" if page > MAX_TAG_PAGES

      tags = api.json("repos/#{CATALOG_REPO}/tags?per_page=#{PER_PAGE}&page=#{page}", what)
      raise Unavailable, "#{what} (応答の形)" unless tags.is_a?(Array) && tags.size <= PER_PAGE

      tags.each do |tag|
        sha = tag.is_a?(Hash) && tag["commit"].is_a?(Hash) ? tag["commit"]["sha"] : nil
        unless sha.is_a?(String) && sha.match?(SHA_RE) && tag["name"].is_a?(String)
          raise Unavailable, "#{what} (応答の形)"
        end

        version = VERSION_RE.match(tag["name"])
        matched << [version.captures.map(&:to_i), tag["name"]] if version && sha == pin
      end
      break if tags.size < PER_PAGE
    end
    raise Unavailable, "pin に当たる版の tag が無い" if matched.empty?

    matched.max.last
  end

  # ---- 文書 ----------------------------------------------------------------------------------------

  # 採用した版の README と品質の要求を、{name:, sha:, content:} の配列で返す。1 つでも欠ければ Unavailable。
  def fetch_documents(api, commit)
    selected = select_documents(read_tree(api, commit))
    selected.map do |entry|
      { name: File.basename(entry["path"]), sha: entry["sha"], content: read_document(api, entry) }
    end
  end

  def read_tree(api, commit)
    what = "採用した版の file の一覧を読めない"
    tree = api.json("repos/#{CATALOG_REPO}/git/trees/#{commit}?recursive=1", what)
    unless tree.is_a?(Hash) && tree["tree"].is_a?(Array) && tree["truncated"] == false
      raise Unavailable, "#{what} (応答の形か、途中で切れている)"
    end

    paths = {}
    tree["tree"].each do |e|
      ok = e.is_a?(Hash) && tree_path?(e["path"]) && TREE_TYPES.include?(e["type"]) &&
           e["sha"].is_a?(String) && e["sha"].match?(SHA_RE) && !paths.key?(e["path"])
      raise Unavailable, "#{what} (応答の形か、途中で切れている)" unless ok

      paths[e["path"]] = true
    end
    tree["tree"]
  end

  # git の tree の path の形 (空の区間、`.` と `..`、NUL、前後の `/` が無い)。違う文字列が同じ file を指さないようにする。
  def tree_path?(path)
    path.is_a?(String) && !path.empty? && !path.include?("\0") &&
      path.split("/", -1).none? { |segment| segment.empty? || segment == "." || segment == ".." }
  end

  def select_documents(entries)
    direct = entries.select { |e| File.dirname(e["path"]) == REQUIREMENTS_DIR }
    readme = direct.find { |e| File.basename(e["path"]) == README }
    requirements = direct.select do |e|
      name = File.basename(e["path"])
      name.start_with?(*CANDIDATE_PREFIXES) && name.end_with?(CANDIDATE_SUFFIX)
    end
    if readme.nil? || requirements.empty? || requirements.size > MAX_REQUIREMENTS
      raise Unavailable, "採用した版の要求の文書がそろっていない"
    end

    selected = [readme] + requirements.sort_by { |e| e["path"] }
    ok = selected.all? do |e|
      name = File.basename(e["path"])
      e["type"] == "blob" && REGULAR_MODES.include?(e["mode"]) && e["size"].is_a?(Integer) &&
        e["size"].between?(1, MAX_DOC_BYTES) && (name == README || name.match?(REQUIREMENT_RE))
    end
    names = selected.map { |e| File.basename(e["path"]) }
    unless ok && names.uniq.size == names.size && selected.sum { |e| e["size"] } <= MAX_TOTAL_BYTES
      raise Unavailable, "採用した版の要求の文書の、名前か種類か大きさが決まりの外"
    end

    selected
  end

  def read_document(api, entry)
    what = "採用した版の要求の文書を読めない"
    blob = api.json("repos/#{CATALOG_REPO}/git/blobs/#{entry['sha']}", what)
    unless blob.is_a?(Hash) && blob["encoding"] == "base64" && blob["content"].is_a?(String)
      raise Unavailable, "#{what} (応答の形)"
    end

    content = begin
      blob["content"].delete("\n").unpack1("m0")
    rescue ArgumentError
      raise Unavailable, "#{what} (応答の形)"
    end
    # 大きさを含む git の blob の hash が tree の値と同じなら、その版の file そのもの。
    unless content.bytesize == entry["size"] &&
           Digest::SHA1.hexdigest("blob #{content.bytesize}\0".b + content) == entry["sha"]
      raise Unavailable, "#{what} (hash が違う)"
    end
    raise Unavailable, "#{what} (UTF-8 でない)" unless content.dup.force_encoding(Encoding::UTF_8).valid_encoding?

    content
  end

  # ---- git -----------------------------------------------------------------------------------------

  # `--full-tree`: subdirectory で起動しても、tree の直下を出させる。
  def tree_entries(dir, treeish)
    git(dir, "ls-tree", "--full-tree", "-z", "-l", "--end-of-options", treeish).split("\0").map do |raw|
      m = TREE_ENTRY_RE.match(raw)
      raise RunError, "git ls-tree の出力を解釈できません" if m.nil?

      { mode: m[1], type: m[2], oid: m[3], size: m[4] == "-" ? nil : m[4].to_i, name: m[5] }
    end
  end

  # `--no-lazy-fetch` と `--no-replace-objects` は personal-ci-check と同じ理由 (network に触れず、HEAD の実体を読む)。
  def git(dir, *args)
    out, _err, status = Open3.capture3("git", "--no-lazy-fetch", "--no-replace-objects", *args, chdir: dir, binmode: true)
    unless status.success?
      raise RunError, "git #{args.first} が失敗しました (今の directory が作業ツリーのある git repo で、HEAD に commit があるか確かめてください)"
    end

    out
  rescue SystemCallError => e
    raise RunError, "git を起動できません (#{e.class})"
  end
end

exit CatalogRequirements.main(ARGV) if $PROGRAM_NAME == __FILE__
