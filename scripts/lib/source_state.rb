# frozen_string_literal: true

# 配る元の作業ツリーが、手元にある origin/main の先端と同じかを照合する (#1094)。setup.sh が build の前に呼ぶ。
# 使い方: ruby scripts/lib/source_state.rb ROOT
# stdout に 1 行だけ出す。exit: 0 = 同じ (commit の OID) / 1 = 違う (理由) / 2 = 判定できない (理由)。
#
# 読むだけで、何も書かない。index の情報も更新せず (GIT_OPTIONAL_LOCKS=0)、network にも出ない (fetch はせず、partial clone
# で足りない object も取りに行かない)。比べる相手は手元の refs/remotes/origin/main なので、それが古いことは分からない。
#
# git が失敗したときと、git が stderr に何か出したときは、判定できないとする。git の一覧は、読めない directory を警告だけで
# 飛ばして exit 0 になることがあるため。
# Spec: docs/install-and-usage.md「配る元の照合」

require "open3"
require_relative "assets"

module SourceState
  SAME = 0
  DIFFERENT = 1
  UNKNOWN = 2
  MAIN_REF = "refs/remotes/origin/main"
  # git の子 process に残す GIT_ の環境変数 (CheckManifests と同じ)。ほかは外し、root とその通常の index で判定する。
  KEPT_ENV = %w[GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM].freeze
  GIT = %w[git --no-lazy-fetch --no-replace-objects -c core.fsmonitor=false].freeze
  OID_RE = /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/.freeze

  # 照合の結果。同じと確かめられなかった時点で上げる。
  class Result < StandardError
    attr_reader :code

    def initialize(code, message)
      super(message)
      @code = code
    end
  end

  module_function

  # [exit code, 1 行の説明] を返す。
  def check(root, script_root: File.expand_path("../..", __dir__))
    root = real(root)
    unknown("script と配る元が別の checkout にある") unless root == real(script_root)
    unknown("配る元が git の作業ツリーの root でない") unless real(git(root, "rev-parse", "--show-toplevel").chomp) == root

    head = oid(git(root, "rev-parse", "--verify", "HEAD^{commit}"))
    main = oid(git(root, "show-ref", "--verify", "--hash", MAIN_REF))
    unknown("commit の OID の形が揃わない") unless head.size == main.size
    different("HEAD (#{head[0, 12]}) が手元の origin/main (#{main[0, 12]}) と違う") unless head == main

    check_flags(root)
    check_status(root)
    check_manifests(root)
    [SAME, head]
  rescue Result => e
    [e.code, e.message]
  end

  # status は、assume-unchanged と skip-worktree (sparse checkout を含む) のフラグが付いた file の違いを出さない。
  # フラグがすべて「追跡中」(H) のときだけ、status の空を「違いが無い」と読む。
  def check_flags(root)
    marked = git(root, "ls-files", "-v", "-z").split("\0").find { |entry| !entry.start_with?("H ") }
    unknown("index に、変更を隠すフラグか未解決の entry がある: #{show(marked[2..-1])}") if marked
  end

  def check_status(root)
    entry = git(root, "status", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=none").split("\0").first
    different("未 commit の変更か、追跡していない file がある: #{show(entry[3..-1])}") if entry
  end

  # build は作業ツリーから manifest を探すので、git の無視する manifest も配る対象になりうる。status には出ない。
  def check_manifests(root)
    tracked = git(root, "ls-files", "-z", "--", "shared").split("\0")
    extra = Assets.manifest_paths(root).map { |path| Assets.rel(root, path).b }.find { |path| !tracked.include?(path) }
    different("git の無視する manifest がある: #{show(extra)}") if extra
  end

  def git(root, *args)
    env = ENV.keys.select { |key| key.start_with?("GIT_") && !KEPT_ENV.include?(key) }.map { |key| [key, nil] }.to_h
    env.update("GIT_OPTIONAL_LOCKS" => "0", "LC_ALL" => "C")
    out, err, status = Open3.capture3(env, *GIT, "-C", root, *args, stdin_data: "", binmode: true)
    return out if status.success? && err.empty?

    unknown("git #{args.first} が失敗したか、警告を出した: #{show(err.lines.first.to_s.chomp)}")
  rescue SystemCallError => e
    unknown("git を起動できない (#{e.class.name.split('::').last})")
  end

  def oid(out)
    value = out.chomp
    unknown("commit の OID を読めない") unless OID_RE.match?(value)
    value
  end

  def real(path)
    File.realpath(path)
  rescue SystemCallError
    unknown("配る元の directory を読めない")
  end

  # 1 行の表示に入れる値。制御文字と不正な byte を置き換え、長さを抑える。
  def show(value)
    text = value.to_s.dup.force_encoding(Encoding::UTF_8).scrub("?").gsub(/[[:cntrl:]]/, "?")
    text.length > 160 ? "#{text[0, 160]}…" : text
  end

  def different(message)
    raise Result.new(DIFFERENT, message)
  end

  def unknown(message)
    raise Result.new(UNKNOWN, message)
  end
end

if $PROGRAM_NAME == __FILE__
  Encoding.default_external = Encoding::UTF_8
  code, line =
    begin
      ARGV.size == 1 ? SourceState.check(ARGV.first) : [SourceState::UNKNOWN, "引数は配る元の root 1 つ"]
    rescue StandardError => e
      [SourceState::UNKNOWN, "照合が止まった (#{e.class})"]
    end
  puts line
  exit code
end
