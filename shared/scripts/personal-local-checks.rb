#!/usr/bin/env ruby
# frozen_string_literal: true

# local-checks: CI を走らせられない private の repo で、宣言した検査を手元で走らせ、結果を PR の head に commit status として
# 残す (`run`)。その結果を merge の条件に使えるかを判定する (`verify`)。#1061。
#
# 正本: docs/local-checks.md。
#
# 宣言は、base の branch の先端の `.github/repo-baseline.json` の `local_checks`。PR の中の宣言は使わない (PR が自分の条件を
# 緩めないため)。中身の形を見るのはこの script だけで、同じ file を読むほかの script は、空でない配列かだけを見る。
#
# 結果は 1 つの status にまとめる。context は CONTEXT、description は `v1 run=<16 桁の hex> decl=<64 桁の hex>`。decl は、既定値を
# 埋めた宣言の SHA-256。run は実行ごとの番号で、始めに `pending`、終わりに `success` か `failure` を同じ番号で付ける。検査ごとに
# 分けないのは、別々の実行の成功を組み合わせて全部成功と読まないため。`verify` は、最新の `success` の 1 つ前が同じ番号の
# `pending` であることも見る (重なった実行の後始末が、後から始めた実行の中断を隠さないため)。
#
# 強度ラベル (偽らない): agent の自己申告で、強制する仕組みではない。同じ資格情報を持つ agent も、走らせた検査の command も、
# 検査をせずに同じ形の status を付けられる。検査の script の中身を PR が書き換えることも防がない (別の AI の review で見る)。
#
# exit:
# - run: 0 = 全部成功して、結果を残した / 1 = 失敗した検査があり、結果を残した / 2 = usage・走らせられない・結果を残せない
#   (`pending` を付けた後なら、`pending` が残る)。
# - verify: 0 = 成功 / 1 = 満たさない (理由は stdout の label) / 2 = usage・判定できない。
# stdout は決まった形の行だけ。検査の出力は stderr に流す。gh と git の stderr、宣言の command は出さない。

require "digest"
require "erb"
require "json"
require "open3"
require "securerandom"
require "tmpdir"

# C locale でも、読む text を UTF-8 として扱う (#432)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module LocalChecks
  NAME = "personal-local-checks"
  EXIT_OK = 0
  EXIT_NOT_OK = 1
  EXIT_ERROR = 2

  HOST = "github.com"
  CONTEXT = "agent-tools/local-checks"
  DESCRIPTION_RE = /\Av1 run=(?<run>[0-9a-f]{16}) decl=(?<decl>[0-9a-f]{64})\z/.freeze
  REPO_RE = %r{\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+\z}.freeze
  OID_RE = /\A[0-9a-f]{40}\z/.freeze
  PER_PAGE = 100
  MAX_PAGES = 10

  BASELINE_PATH = ".github/repo-baseline.json"
  BASELINE_MAX = 64 * 1024
  KEY = "local_checks"
  MAX_CHECKS = 20
  MAX_ARGS = 32
  CHECK_KEYS = %w[name command max_seconds max_footprint_mb].freeze
  # context は大文字と小文字を区別しない。名前は出力にも載せるので、狭い形だけを受ける。
  CHECK_NAME_RE = /\A[a-z0-9][a-z0-9._-]{0,39}\z/.freeze
  # 範囲は personal-safe-run と同じ (test が一致を確かめる)。
  SECONDS_RANGE = (1..86_400).freeze
  FOOTPRINT_RANGE = (1..1_048_576).freeze
  DEFAULT_SECONDS = 1800
  DEFAULT_FOOTPRINT_MB = 4096

  SAFE_RUN_NAME = "personal-safe-run"
  SAFE_RUN_REASONS = [nil, "time", "footprint", "monitor", "interrupted"].freeze
  POLL_SECONDS = 0.1
  TRAPPED_SIGNALS = %w[INT TERM HUP].freeze
  # repository や index を選ぶ git の env。継承すると、別の repo や index を見て clean と読みうる。
  GIT_REPO_ENV = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
                    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE].freeze

  Check = Struct.new(:name, :command, :max_seconds, :max_footprint_mb)
  Declaration = Struct.new(:checks, :digest)

  class UsageError < StandardError; end
  # 走らせられない・判定できない (exit 2)。
  class Stop < StandardError; end
  class DuplicateKeyError < StandardError; end
  # 同じ key が重なったら不正にする (JSON.parse は既定で後の値を残す)。
  class StrictHash < Hash
    def []=(key, value)
      raise DuplicateKeyError if key?(key)

      super
    end
  end

  # GitHub の API を gh で読み書きする。host は明示する (GH_HOST に左右されない)。stderr は gh の固定の文言だけを見て 404 を分ける。
  class GitHubApi
    def get(path, allow_404: false)
      out, err, status = capture(["gh", "api", "--hostname", HOST, path])
      return parse(out) if status.success?
      return nil if allow_404 && err.include?("HTTP 404")

      raise Stop, "gh api の読み取りが失敗しました (PR 番号 / 認証 / --repo を確認)"
    end

    def post(path, body)
      out, _err, status = capture(["gh", "api", "--hostname", HOST, "--method", "POST", path, "--input", "-"], JSON.generate(body))
      raise Stop, "gh api の書き込みが失敗しました (届いたかは分からない)" unless status.success?

      parse(out)
    end

    private

    def capture(argv, stdin_data = "")
      Open3.capture3(*argv, stdin_data: stdin_data)
    rescue SystemCallError
      raise Stop, "gh を起動できません"
    end

    def parse(text)
      JSON.parse(text)
    rescue JSON::ParserError
      raise Stop, "gh の応答を JSON として解釈できません"
    end
  end

  module_function

  def usage
    "usage: #{NAME} run <PR番号> --repo owner/repo\n" \
      "       #{NAME} verify --repo owner/repo --base-oid <40 桁> --head-oid <40 桁> [--file-oid <40 桁>]"
  end

  def main(argv)
    if argv == ["--help"]
      $stdout.puts usage
      return EXIT_OK
    end
    options = parse_args(argv)
    options[:mode] == "run" ? run(GitHubApi.new, options) : verify(GitHubApi.new, options)
  rescue UsageError => e
    $stderr.puts "#{NAME}: #{e.message}"
    $stderr.puts usage
    EXIT_ERROR
  rescue Stop => e
    $stderr.puts "#{NAME}: error: #{e.message}"
    EXIT_ERROR
  rescue StandardError, SystemStackError => e
    $stderr.puts "#{NAME}: unexpected error (#{e.class})"
    EXIT_ERROR
  end

  def parse_args(argv)
    mode, *rest = argv
    raise UsageError, "run か verify を指定してください" unless %w[run verify].include?(mode)

    options = { mode: mode }
    if mode == "run"
      number = rest.shift
      raise UsageError, "PR 番号は数字だけで指定してください" unless number.to_s.match?(/\A[1-9]\d*\z/)

      options[:number] = number
    end
    required = mode == "run" ? { "--repo" => REPO_RE } : { "--repo" => REPO_RE, "--base-oid" => OID_RE, "--head-oid" => OID_RE }
    allowed = mode == "run" ? required : required.merge("--file-oid" => OID_RE)
    until rest.empty?
      key = rest.shift
      value = rest.shift
      raise UsageError, "知らない引数か、重なった引数があります" if !allowed.key?(key) || options.key?(key)
      raise UsageError, "#{key} の値の形が違います" unless value.to_s.match?(allowed[key])

      options[key] = value
    end
    missing = required.keys.reject { |key| options.key?(key) }
    raise UsageError, "#{missing.join('、')} を付けてください" unless missing.empty?

    options
  end

  # ---- verify ----------------------------------------------------------------------------------------------------------

  def verify(api, options)
    repo = options["--repo"]
    target = read_target(api, repo)
    declaration = target[:refusal] ? nil : read_declaration(api, repo, options["--base-oid"], options["--file-oid"])
    label = target[:refusal]
    label ||= "undeclared" if declaration.nil?
    label ||= classify(read_statuses(api, repo, options["--head-oid"]), target[:login], declaration.digest)
    $stdout.puts "local-checks: #{label}"
    label == "success" ? EXIT_OK : EXIT_NOT_OK
  end

  # 自分の個人の private repo なら {login:}、そうでなければ :refusal に理由の label を入れて返す。
  def read_target(api, repo)
    login = dig_string(api.get("user"), "login")
    data = api.get("repos/#{repo}")
    owner = data.is_a?(Hash) ? data["owner"] : nil
    unless data.is_a?(Hash) && [true, false].include?(data["private"]) && data["full_name"].is_a?(String)
      raise Stop, "repository の応答の形が外れます"
    end
    raise Stop, "--repo と違う名前の repository が返りました (名前が変わった repo は、今の名前で指定する)" unless data["full_name"].casecmp?(repo)
    return { login: login, refusal: "not-personal" } unless dig_string(owner, "type") == "User" && dig_string(owner, "login") == login
    return { login: login, refusal: "not-private" } unless data["private"]

    { login: login, refusal: nil }
  end

  def dig_string(obj, key)
    value = obj.is_a?(Hash) ? obj[key] : nil
    raise Stop, "gh の応答の形が外れます (#{key})" unless value.is_a?(String) && value.valid_encoding? && !value.empty?

    value
  end

  # head の status のうち、context が CONTEXT のものを新しい順に 2 件まで返す。応答は id の大きい順に並ぶ。作成者や state で
  # 絞る前に最新を選ぶ (古い成功に戻らないため)。並びが乱れたとき (読む途中で足されたときを含む) は判定しない。読んだ page は、
  # 2 件が見つかった後の要素も見る (後ろに新しい status があれば、古い成功を最新と取り違えるため)。
  def read_statuses(api, repo, head)
    found = []
    last_id = nil
    (1..MAX_PAGES).each do |page|
      list = api.get("repos/#{repo}/commits/#{head}/statuses?per_page=#{PER_PAGE}&page=#{page}")
      raise Stop, "status の応答が配列ではありません" unless list.is_a?(Array)

      list.each do |status|
        id = status.is_a?(Hash) ? status["id"] : nil
        raise Stop, "status の応答の形が外れます" unless id.is_a?(Integer) && status["context"].is_a?(String)
        raise Stop, "status の並びが新しい順ではありません (やり直す)" unless last_id.nil? || id < last_id

        last_id = id
        found << status if status["context"].casecmp?(CONTEXT)
      end
      return found.first(2) if found.size >= 2 || list.size < PER_PAGE
    end
    raise Stop, "status が多すぎて、最新の結果を読み切れません"
  end

  # 上から順に当てる。
  def classify(statuses, login, digest)
    newest, previous = statuses
    return "missing" if newest.nil?
    return "other-user" unless dig_string(newest["creator"], "login") == login

    mark = DESCRIPTION_RE.match(newest["description"].to_s)
    return "stale-declaration" if mark.nil? || mark[:decl] != digest

    case newest["state"]
    when "pending" then return "pending"
    when "failure", "error" then return "failure"
    when "success" then nil
    else raise Stop, "知らない status の state です"
    end
    started = !previous.nil? && previous["state"] == "pending" && previous["description"] == newest["description"] &&
              dig_string(previous["creator"], "login") == login
    started ? "success" : "run-mismatch"
  end

  # ---- 宣言 -------------------------------------------------------------------------------------------------------------

  # oid の commit の宣言。file か key が無ければ nil、不正なら Stop。file_oid (設定 file の blob の OID) があれば、本文から
  # 計算した OID と同じことも求める (呼び出し側が確かめた本文と、別の本文の宣言で判定しないため)。
  def read_declaration(api, repo, oid, file_oid = nil)
    obj = api.get("repos/#{repo}/contents/#{BASELINE_PATH}?ref=#{oid}", allow_404: true)
    return nil if obj.nil?

    size = obj.is_a?(Hash) ? obj["size"] : nil
    unless obj.is_a?(Hash) && obj["type"] == "file" && obj["encoding"] == "base64" && obj["content"].is_a?(String) &&
           size.is_a?(Integer) && size.between?(0, BASELINE_MAX)
      raise Stop, "#{BASELINE_PATH} を読めません (file でないか、大きすぎる)"
    end
    text = begin
      obj["content"].delete("\n").unpack1("m0")
    rescue ArgumentError
      raise Stop, "#{BASELINE_PATH} を読めません (base64 が壊れている)"
    end
    raise Stop, "#{BASELINE_PATH} を読めません (size が本文と合わない)" unless text.bytesize == size
    unless file_oid.nil? || Digest::SHA1.hexdigest("blob #{text.bytesize}\0".b + text) == file_oid
      raise Stop, "#{BASELINE_PATH} の本文が、--file-oid の blob と違います"
    end

    parse_declaration(text)
  end

  def parse_declaration(text)
    text = text.dup.force_encoding(Encoding::UTF_8)
    raise Stop, "#{BASELINE_PATH} が UTF-8 として読めません" unless text.valid_encoding?

    data = begin
      JSON.parse(text, object_class: StrictHash)
    rescue JSON::ParserError
      raise Stop, "#{BASELINE_PATH} が JSON として読めません"
    rescue DuplicateKeyError
      raise Stop, "#{BASELINE_PATH} に重なった key があります"
    end
    raise Stop, "#{BASELINE_PATH} の top-level が object ではありません" unless data.is_a?(Hash)
    return nil unless data.key?(KEY)

    list = data[KEY]
    unless list.is_a?(Array) && list.size.between?(1, MAX_CHECKS)
      raise Stop, "#{BASELINE_PATH} の #{KEY} が 1〜#{MAX_CHECKS} 件の配列ではありません"
    end
    checks = list.each_with_index.map { |entry, i| parse_check(entry, i + 1) }
    raise Stop, "#{BASELINE_PATH} の #{KEY} に重なった name があります" unless checks.map(&:name).uniq.size == checks.size

    Declaration.new(checks, Digest::SHA256.hexdigest(JSON.generate(checks.map(&:to_a))))
  end

  def parse_check(entry, number)
    where = "#{BASELINE_PATH} の #{KEY} の #{number} 番目"
    raise Stop, "#{where}が object ではありません" unless entry.is_a?(Hash)
    raise Stop, "#{where}に知らない key があります" unless (entry.keys - CHECK_KEYS).empty?

    name = entry["name"]
    raise Stop, "#{where}の name の形が違います" unless name.is_a?(String) && name.valid_encoding? && name.match?(CHECK_NAME_RE)

    command = entry["command"]
    unless command.is_a?(Array) && command.size.between?(1, MAX_ARGS) && command.all? { |arg| argument?(arg) }
      raise Stop, "#{where}の command が、空でない文字列の 1〜#{MAX_ARGS} 個の配列ではありません"
    end
    Check.new(name, command, limit(entry, "max_seconds", DEFAULT_SECONDS, SECONDS_RANGE, where),
              limit(entry, "max_footprint_mb", DEFAULT_FOOTPRINT_MB, FOOTPRINT_RANGE, where))
  end

  def argument?(arg)
    arg.is_a?(String) && arg.valid_encoding? && !arg.empty? && arg !~ /[[:cntrl:]]/
  end

  def limit(entry, key, default, range, where)
    value = entry.fetch(key, default)
    raise Stop, "#{where}の #{key} が #{range.min}〜#{range.max} の整数ではありません" unless value.is_a?(Integer) && range.cover?(value)

    value
  end

  # ---- run --------------------------------------------------------------------------------------------------------------

  def run(api, options)
    repo = options["--repo"]
    inherited = GIT_REPO_ENV.select { |key| ENV.key?(key) }
    raise Stop, "repository を選ぶ git の環境変数を継承しています (#{inherited.join('、')})" unless inherited.empty?

    safe_run = File.join(File.dirname(File.realpath(__FILE__)), SAFE_RUN_NAME)
    raise Stop, "#{SAFE_RUN_NAME} が同じ directory にありません (配備を確認)" unless File.file?(safe_run) && File.executable?(safe_run)

    install_traps
    head, tip, declaration = read_run_target(api, repo, options[:number])
    root = git("rev-parse", "--show-toplevel").chomp
    require_clean(root, head)
    $stdout.puts "target: base #{tip} / head #{head}"

    stop_if_interrupted
    description = "v1 run=#{SecureRandom.hex(8)} decl=#{declaration.digest}"
    post_status(api, repo, head, "pending", description)
    results = declaration.checks.map { |check| run_one(safe_run, root, head, check) }

    # 走らせている間に、対象が変わっていないことを見直す。
    again = read_run_target(api, repo, options[:number])
    unless again[0] == head && again[2].digest == declaration.digest
      raise Stop, "走らせている間に、PR の head か宣言が変わりました (結果は残していない。やり直す)"
    end
    stop_if_interrupted
    state = results.all? ? "success" : "failure"
    post_status(api, repo, head, state, description)
    $stdout.puts "local-checks: #{state}"
    results.all? ? EXIT_OK : EXIT_NOT_OK
  end

  # 走らせてよい PR かを見て、[head, base の branch の先端, 宣言] を返す。作成者が自分の PR だけにするのは、ほかの人や bot の
  # code を手元の machine で走らせないため。
  def read_run_target(api, repo, number)
    target = read_target(api, repo)
    raise Stop, "自分の個人の private repo ではありません (#{target[:refusal]})" if target[:refusal]

    pull = api.get("repos/#{repo}/pulls/#{number}")
    raise Stop, "gh の応答が PR の object ではありません" unless pull.is_a?(Hash) && [true, false].include?(pull["merged"])
    raise Stop, "PR が open ではありません" unless dig_string(pull, "state") == "open" && !pull["merged"]
    raise Stop, "自分が作った PR ではありません" unless dig_string(pull["user"], "login") == target[:login]

    head = dig_string(pull["head"], "sha")
    raise Stop, "PR の head の形が外れます" unless head.match?(OID_RE)

    head_repo = pull["head"]["repo"]
    raise Stop, "PR の branch が同じ repo のものではありません" unless head_repo.is_a?(Hash) && dig_string(head_repo, "full_name").casecmp?(repo)

    tip = read_branch_tip(api, repo, dig_string(pull["base"], "ref"))
    declaration = read_declaration(api, repo, tip)
    raise Stop, "base の branch の先端に宣言 (#{KEY}) がありません" if declaration.nil?

    [head, tip, declaration]
  end

  def read_branch_tip(api, repo, ref)
    encoded = ref.split("/", -1).map { |part| ERB::Util.url_encode(part) }.join("/")
    obj = api.get("repos/#{repo}/git/ref/heads/#{encoded}")
    object = obj.is_a?(Hash) ? obj["object"] : nil
    sha = object.is_a?(Hash) ? object["sha"] : nil
    unless obj.is_a?(Hash) && obj["ref"] == "refs/heads/#{ref}" && object.is_a?(Hash) && object["type"] == "commit" &&
           sha.is_a?(String) && sha.match?(OID_RE)
      raise Stop, "base の branch の先端を読めません"
    end

    sha
  end

  def git(*args)
    out, _err, status = Open3.capture3("git", *args)
    raise Stop, "git が失敗しました (対象の repo の作業ツリーで起動する)" unless status.success?

    out
  rescue SystemCallError
    raise Stop, "git を起動できません"
  end

  # HEAD が head と同じで、変更も未追跡の file も無いこと。
  def require_clean(root, head)
    raise Stop, "作業ツリーの HEAD が PR の head と違います" unless git("-C", root, "rev-parse", "HEAD").chomp == head
    return if git("-C", root, "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none").empty?

    raise Stop, "作業ツリーに、変更か未追跡の file があります"
  end

  def post_status(api, repo, head, state, description)
    body = { "state" => state, "context" => CONTEXT, "description" => description }
    reply = api.post("repos/#{repo}/statuses/#{head}", body)
    return if reply.is_a?(Hash) && body.all? { |key, value| reply[key] == value }

    raise Stop, "status を付けた応答の形が外れます"
  end

  # 検査を 1 つ走らせる。成功なら true、失敗なら false。結果と読めないときと、HEAD か作業ツリーが変わっていたときは Stop。
  # 起動の直前にも見るのは、status を付けている間などに、別の process が別の commit を checkout しうるため。
  def run_one(safe_run, root, head, check)
    require_clean(root, head)
    stop_if_interrupted
    $stderr.puts "#{NAME}: #{check.name} を走らせます"
    reason = Dir.mktmpdir("personal-local-checks-") do |dir|
      report = File.join(dir, "report.json")
      status = wait_child(Process.spawn([safe_run, safe_run], "--max-footprint-mb", check.max_footprint_mb.to_s, "--max-seconds",
                                        check.max_seconds.to_s, "--report", report, "--", *check.command,
                                        chdir: root, in: File::NULL, out: 2, err: 2))
      stop_if_interrupted
      failure_reason(load_report(report), status, check)
    end
    $stdout.puts "check #{check.name}: #{reason.nil? ? 'success' : "failure (#{reason})"}"
    $stdout.flush
    require_clean(root, head)
    reason.nil?
  rescue SystemCallError
    raise Stop, "#{SAFE_RUN_NAME} を起動できません"
  end

  # safe-run の終わりを待ち、終わり方を返す。中断を受けたら TERM を 1 回送り、safe-run が検査を止め終えるまで待つ。
  def wait_child(pid)
    sent = false
    loop do
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      return status if status

      if @interrupted && !sent
        Process.kill("TERM", pid)
        sent = true
      end
      sleep POLL_SECONDS
    end
  end

  def install_traps
    @interrupted = false
    TRAPPED_SIGNALS.each { |name| Signal.trap(name) { @interrupted = true } }
  end

  def stop_if_interrupted
    raise Stop, "中断されました (結果は残していない)" if @interrupted
  end

  def load_report(path)
    data = JSON.parse(File.read(path))
    valid = data.is_a?(Hash) && data["version"] == 1 && [true, false].include?(data["command_started"]) &&
            [true, false].include?(data["cleanup_complete"]) && data.key?("reason") && SAFE_RUN_REASONS.include?(data["reason"])
    raise Stop, "#{SAFE_RUN_NAME} の report の形が外れます" unless valid

    data
  rescue JSON::ParserError, SystemCallError
    raise Stop, "#{SAFE_RUN_NAME} の report がありません (上限を付けて起動できない環境かもしれない)"
  end

  # 成功なら nil、検査の失敗なら理由。検査の結果と読めないときは Stop。status は safe-run 自身の終わり方で、report と食い違えば
  # 結果と読まない (safe-run が report を書いた後に異常終了したときなど)。
  def failure_reason(report, status, check)
    raise Stop, "#{SAFE_RUN_NAME} の終わり方が report と合いません" unless status.exited? && report["exit_status"] == status.exitstatus
    raise Stop, "検査 #{check.name} を起動できません" unless report["command_started"]
    raise Stop, "検査 #{check.name} の後始末が終わりませんでした" unless report["cleanup_complete"]

    case report["reason"]
    when "time" then return "時間の上限 #{check.max_seconds} 秒"
    when "footprint" then return "memory の上限 #{check.max_footprint_mb} MiB"
    when "monitor", "interrupted" then raise Stop, "検査 #{check.name} を最後まで見られませんでした (#{report['reason']})"
    end
    code = report["command_exit"]
    signal = report["command_signal"]
    return code.zero? ? nil : "exit #{code}" if code.is_a?(Integer) && signal.nil? && status.exitstatus == code
    return "signal #{signal}" if signal.is_a?(Integer) && code.nil? && status.exitstatus == 128 + signal

    raise Stop, "#{SAFE_RUN_NAME} の report の形が外れます"
  end
end

exit LocalChecks.main(ARGV) if $PROGRAM_NAME == __FILE__
