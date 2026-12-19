#!/usr/bin/env ruby
# frozen_string_literal: true

# personal-usage-plan: 週ごとの tool の使い方 (tool ごとの使い切り・節約と、実装の寄せる先) を置く local の設定 file を
# 読み書きする script (#941)。割当を決める session と、組み込み先の skill が `show` で読む。書くのは、その session で
# user が頼んだときだけで (worker・review・相談・hook は書かない)、この規則は呼び出し側が守る (script は依頼の有無と
# session の種類を確かめられない)。契約の正本は docs/usage-plan.md。
#
# 置き場は `${XDG_STATE_HOME:-$HOME/.local/state}/agent-tools/usage-plan.json` に固定し、path を引数で受け取らない。
# XDG_STATE_HOME が空なら HOME/.local/state を使う。使う方の値が相対 path か、両方が空なら env の誤りで、読むと設定なし、
# 書くと拒む。同じ directory の `usage-plan.json.lock` を書き込みの lock に使う。
#
# 使い方:
#   personal-usage-plan show
#   personal-usage-plan set --tool <claude-code|codex> --mode <drain|save> [--until <ISO 8601>]
#   personal-usage-plan set --tool <claude-code|codex> --mode normal
#   personal-usage-plan set --lean <claude-code|codex> --scope <all|simple> [--until <ISO 8601>]
#   personal-usage-plan set --lean none
#   personal-usage-plan clear (--tool <claude-code|codex> [--lean] | --lean | --all)
#   personal-usage-plan --help
#
# exit:
# - show: 0 = 有効な entry がある (`{"status":"active",...}`) / 3 = 設定なし (`{"status":"none","reason":...}`)。
# - set・clear: 0 = 書いた (書いた後の内容を show と同じ形で出す) / 1 = 拒んだ (`{"status":"refused","reason":...}`。
#   file は変えない)。
# - 2: 引数の誤りと想定外の例外。理由を stderr に 1 行出し、stdout は空。
# 呼び出し側は、show の exit 0 以外をどれも設定なしとして扱う。
#
# 期限は、同じ directory の personal-usage-reader を引数なしで起動して読んだ、その tool の週の reset 時刻から決める。
# 時刻の比較は秒未満まで行い、秒に切り詰めるのは written_at と、そこから数える 7 日の上限だけ。
# 書き込みは、lock を取ってから今の時刻と file を読み直し、検査、変更、一時 file への書き込み、rename までを lock の中で
# 行う。symlink は lstat と NOFOLLOW で拒み、辿らない。読み書きは、lstat で見た agent-tools の directory に chdir で入り、
# device と inode を照合してから、その中の相対の名前で行う (入った後に path が差し替えられても、差し替えの先に行かない)。

require "json"
require "open3"
require "fileutils"
require "securerandom"
require "time"

# C locale でも外部 encoding を UTF-8 に固定する (#432。配布する script の共通の決まりで、c-locale-test が確かめる)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module UsagePlan
  NAME = "personal-usage-plan"
  READER_NAME = "personal-usage-reader"
  FILE_NAME = "usage-plan.json"
  LOCK_NAME = "usage-plan.json.lock"
  TMP_PREFIX = ".usage-plan.json.tmp-"
  SCHEMA = 1
  MAX_BYTES = 4096
  TOOLS = %w[claude-code codex].freeze
  MODES = %w[drain save].freeze
  SET_MODES = %w[drain normal save].freeze
  SCOPES = %w[all simple].freeze
  SOURCES = %w[reset user].freeze
  TOP_KEYS = %w[schema written_at tools lean].freeze
  REQUIRED_TOP_KEYS = %w[schema written_at tools].freeze
  TOOL_KEYS = %w[mode expires_at source].freeze
  LEAN_KEYS = %w[tool scope expires_at source].freeze
  MAX_TERM = 7 * 24 * 60 * 60
  CLOCK_SKEW = 5 * 60
  NEAR_RESET = 24 * 60 * 60
  LOCK_TIMEOUT = 10
  LOCK_POLL = 0.05
  # offset 付きの ISO 8601 (小数秒は可)。Time.iso8601 は offset の無い形も受けるので、先にこの形で絞る。offset の分は
  # 00〜59 に限る (Time.iso8601 は +00:90 を +01:30 に直して受けるため)。時が 24 以上の offset は Time.iso8601 が拒む。
  ISO = /\A(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d{1,9})?(?:Z|[+-]\d{2}:[0-5]\d)\z/.freeze
  EXIT_OK = 0
  EXIT_REFUSED = 1
  EXIT_USAGE = 2
  EXIT_NONE = 3
  # show の reason。この順に見て、先に当たったものを返す。
  NONE_REASONS = %w[env symlink not-regular unreadable invalid expired absent].freeze
  # set と clear が拒む理由。
  REFUSE_REASONS = %w[env symlink not-regular unreadable until-past until-too-far reset-unavailable reset-too-far lock
                      conflict invalid-result write-failed].freeze
  MODE_WORDS = { "drain" => "使い切り", "save" => "節約" }.freeze
  SCOPE_WORDS = { "all" => "全部", "simple" => "単純な作業だけ" }.freeze
  # この script の directory の絶対 path。読み込んだ時点の cwd で決める (CLI は起動の直後に / へ移るので、相対 path で
  # 起動されたときに後から __FILE__ を解決すると外れる)。決められなければ nil (reset を読めないものとして扱う)。
  SCRIPT_DIR = begin
    File.dirname(File.realpath(__FILE__)).freeze
  rescue SystemCallError
    nil
  end

  # 引数の誤り (exit 2)。
  class Usage < StandardError; end

  # 設定なし (show) か、拒む (set・clear) 理由。
  class Stop < StandardError
    attr_reader :reason

    def initialize(reason)
      @reason = reason
      super(reason)
    end
  end

  # file の形の違い。
  class Invalid < StandardError; end

  Paths = Struct.new(:dir)

  module_function

  def usage
    "usage: personal-usage-plan show | set (--tool <claude-code|codex> --mode <drain|save> | " \
      "--lean <claude-code|codex> --scope <all|simple>) [--until <ISO 8601>] | " \
      "set (--tool <claude-code|codex> --mode normal | --lean none) | " \
      "clear (--tool <claude-code|codex> [--lean] | --lean | --all) | --help"
  end

  def help
    <<~TEXT
      #{usage}
      ${XDG_STATE_HOME:-$HOME/.local/state}/agent-tools/usage-plan.json を読み書きする (#941。契約は docs/usage-plan.md)。
      show: 期限の過ぎた entry を除いて 1 行の JSON を出す。exit 0 = 有効な entry がある / 3 = 設定なし。
      set: 1 回に 1 つの変更を書く。期限は同じ directory の personal-usage-reader が読んだ週の reset 時刻
        (--until があれば早い方)。exit 0 = 書いた / 1 = 拒んだ。
        --mode normal と --lean none は entry を消す操作で、--until は付けられない (付けると引数の誤り)。
      clear: entry を消す。残らなければ file を消す。exit 0 = 消した / 1 = 拒んだ。
      exit 2 = 引数の誤り (理由を stderr に 1 行)。
    TEXT
  end

  def now
    Time.now
  end

  # 今の時刻を読む所 (読む時点ごとに 1 回)。期限との比較には秒未満を切り捨てずに使う。秒に切り詰めるのは、written_at に
  # 書く値 (iso8601 が秒までにする) と、そこから数える 7 日の上限 (term_limit) だけ。update の中では局所変数 now が method
  # の now を隠すので、この名前で読む。
  def current_time
    now
  end

  # 7 日の上限。書く written_at (秒に切り詰めた時刻) から数える。今から数えると、秒未満の分だけ written_at から 7 日を超えて、
  # 書いた直後の file が読む側の検査で外れるため。
  def term_limit(now)
    Time.at(now.to_i) + MAX_TERM
  end

  # offset 付きの ISO 8601 の文字列を Time にする。形が違う、日付や時刻や offset の値が範囲の外 (2 月 30 日、offset の分が
  # 60 以上など) なら nil。
  def time_of(value)
    return nil unless value.is_a?(String) && value.valid_encoding?

    m = ISO.match(value)
    return nil unless m

    t = Time.iso8601(value)
    t.strftime("%Y-%m-%dT%H:%M:%S") == m[1] ? t : nil
  rescue ArgumentError
    nil
  end

  # 置き場を env から決める。決められなければ nil (env の誤り)。
  def paths(env)
    base = env["XDG_STATE_HOME"].to_s
    if base.empty?
      home = env["HOME"].to_s
      return nil if home.empty?

      base = File.join(home, ".local", "state")
    end
    return nil unless base.start_with?("/")

    dir = File.join(base, "agent-tools")
    Paths.new(dir)
  end

  # lstat の結果。無ければ :missing、確かめられなければ :error。
  def lstat_of(path)
    File.lstat(path)
  rescue Errno::ENOENT, Errno::ENOTDIR
    :missing
  rescue SystemCallError
    :error
  end

  # agent-tools の directory を lstat で見る。無ければ nil。確かめられない、symlink、directory でないものは Stop。
  def dir_stat(dir)
    st = lstat_of(dir)
    return nil if st == :missing
    raise Stop, "unreadable" if st == :error
    raise Stop, "symlink" if st.symlink?
    raise Stop, "not-regular" unless st.directory?

    st
  end

  # lstat で見た directory に入り (Dir.chdir の block 形)、入った先が同じ device と inode かを見てから block を動かす。
  # block の中では、設定 file・lock file・一時 file を相対の名前で扱う。入った後に path が差し替えられても、cwd は見た
  # directory のままなので、読み書きは差し替えの先に行かない。lstat と chdir の間に差し替えられて違う directory に入ったら、
  # symlink として扱う。入れなければ (権限が無いなど) unreadable。
  def in_dir(dir, st)
    inside = false
    Dir.chdir(dir) do
      inside = true
      here = File.stat(".")
      raise Stop, "symlink" unless here.dev == st.dev && here.ino == st.ino

      yield
    end
  rescue SystemCallError
    raise if inside

    raise Stop, "unreadable"
  end

  # 入った directory の中で、設定 file と lock file を lstat で見て、理由を NONE_REASONS の順で返す。問題が無ければ nil。
  # file が無いことは、ここでは理由にしない (読む段で absent にする)。
  def entry_problem
    found = [lstat_of(FILE_NAME), lstat_of(LOCK_NAME)]
    stats = found.select { |s| s.is_a?(File::Stat) }
    return "symlink" if stats.any?(&:symlink?)
    return "not-regular" unless stats.all?(&:file?)
    return "unreadable" if found.include?(:error)

    nil
  end

  # 書く前の検査 (reader を起動する前と、lock を取る前)。理由は show と同じ順。directory が無ければ何もしない。
  def precheck(paths)
    raise Stop, "env" if paths.nil?

    st = dir_stat(paths.dir)
    return if st.nil?

    in_dir(paths.dir, st) do
      problem = entry_problem
      raise Stop, problem if problem
    end
  end

  # 入った directory の中の設定 file を読む。symlink は開かず (NOFOLLOW)、FIFO で止まらない (NONBLOCK)。上限より
  # 1 byte 多く読む。無ければ :missing。
  def read_bytes(name)
    File.open(name, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |f|
      raise Stop, "not-regular" unless f.stat.file?

      f.read(MAX_BYTES + 1) || +""
    end
  rescue Errno::ENOENT, Errno::ENOTDIR
    :missing
  rescue Errno::ELOOP
    raise Stop, "symlink"
  rescue SystemCallError, IOError
    raise Stop, "unreadable"
  end

  # file の中身を検査して state ({"tools" => {...}, "lean" => {...} | nil}) にする。形が違えば Invalid。
  def parse_plan(bytes, now)
    raise Invalid if bytes.bytesize > MAX_BYTES

    text = bytes.dup.force_encoding(Encoding::UTF_8)
    raise Invalid unless text.valid_encoding?

    doc = JSON.parse(text)
    raise Invalid unless doc.is_a?(Hash)
    raise Invalid unless (doc.keys - TOP_KEYS).empty? && (REQUIRED_TOP_KEYS - doc.keys).empty?
    raise Invalid unless doc["schema"].is_a?(Integer) && doc["schema"] == SCHEMA

    written = time_of(doc["written_at"])
    raise Invalid if written.nil? || written > now + CLOCK_SKEW

    raw_tools = doc["tools"]
    raise Invalid unless raw_tools.is_a?(Hash) && (raw_tools.keys - TOOLS).empty?

    tools = {}
    TOOLS.each do |name|
      next unless raw_tools.key?(name)

      entry = check_entry(raw_tools[name], TOOL_KEYS, written)
      raise Invalid unless MODES.include?(entry["mode"])

      tools[name] = entry
    end
    lean = nil
    if doc.key?("lean")
      lean = check_entry(doc["lean"], LEAN_KEYS, written)
      raise Invalid unless TOOLS.include?(lean["tool"]) && SCOPES.include?(lean["scope"])
    end
    raise Invalid if tools.empty? && lean.nil?

    { "tools" => tools, "lean" => lean }
  rescue JSON::ParserError
    raise Invalid
  end

  # entry の key と source と期限を見て、key を決まった順に並べ直した entry を返す。
  def check_entry(entry, keys, written)
    raise Invalid unless entry.is_a?(Hash) && entry.keys.sort == keys.sort
    raise Invalid unless SOURCES.include?(entry["source"])

    expires = time_of(entry["expires_at"])
    raise Invalid if expires.nil? || expires > written + MAX_TERM

    keys.each_with_object({}) { |k, h| h[k] = entry[k] }
  end

  def empty_state
    { "tools" => {}, "lean" => nil }
  end

  def empty_state?(state)
    state["tools"].empty? && state["lean"].nil?
  end

  # 期限の過ぎた entry を除く。期限ちょうど (now >= expires_at) は過ぎたものとする。
  def active(state, now)
    tools = {}
    state["tools"].each { |name, entry| tools[name] = entry if time_of(entry["expires_at"]) > now }
    lean = state["lean"]
    lean = nil if lean && time_of(lean["expires_at"]) <= now
    { "tools" => tools, "lean" => lean }
  end

  # 寄せる先の tool が節約になっている組 (食い違い)。
  def conflict?(state)
    lean = state["lean"]
    return false if lean.nil?

    entry = state["tools"][lean["tool"]]
    !entry.nil? && entry["mode"] == "save"
  end

  # 読む側。有効な state を返し、設定なしなら Stop (reason は NONE_REASONS の順で先に当たったもの)。
  # lock は取らない (書く側が rename で置き換えるので、途中の内容は見えない)。検査と読み取りは、入った directory の中で行う。
  def load(paths, now)
    raise Stop, "env" if paths.nil?

    st = dir_stat(paths.dir)
    raise Stop, "absent" if st.nil?

    in_dir(paths.dir, st) do
      problem = entry_problem
      raise Stop, problem if problem

      bytes = read_bytes(FILE_NAME)
      raise Stop, "absent" if bytes == :missing

      current = begin
        active(parse_plan(bytes, now), now)
      rescue Invalid
        raise Stop, "invalid"
      end
      raise Stop, "invalid" if conflict?(current)
      raise Stop, "expired" if empty_state?(current)

      current
    end
  end

  # tool の entry のうち、期限の出所が reset で、reset まで 24 時間未満のもの。
  def near_reset(state, now)
    TOOLS.select do |name|
      entry = state["tools"][name]
      entry && entry["source"] == "reset" && time_of(entry["expires_at"]) - now < NEAR_RESET
    end
  end

  def summary(state, near)
    parts = []
    TOOLS.each do |name|
      entry = state["tools"][name]
      next if entry.nil?

      note = near.include?(name) ? "、reset まで 24 時間未満" : ""
      parts << "#{name} は#{MODE_WORDS[entry["mode"]]} (#{entry["expires_at"]} まで#{note})"
    end
    lean = state["lean"]
    parts << "実装は #{lean["tool"]} に寄せる (#{SCOPE_WORDS[lean["scope"]]}、#{lean["expires_at"]} まで)" if lean
    "週の設定: #{parts.join("、")}"
  end

  def render(state, now)
    near = near_reset(state, now)
    tools = {}
    TOOLS.each { |name| tools[name] = state["tools"][name] if state["tools"][name] }
    { "status" => "active", "tools" => tools, "lean" => state["lean"], "near_reset" => near,
      "summary" => summary(state, near) }
  end

  # set と clear の出力。entry が残らなければ show の absent と同じ形。
  def result(state, now, replaced)
    out = empty_state?(state) ? { "status" => "none", "reason" => "absent" } : render(state, now)
    out["replaced_invalid"] = true if replaced
    out
  end

  # ---- reset 時刻

  # 同じ directory の personal-usage-reader の絶対 path。script の directory は読み込んだ時点で決めてある (SCRIPT_DIR)。
  # 決められなかったときは nil。
  def reader_path
    SCRIPT_DIR && File.join(SCRIPT_DIR, READER_NAME)
  end

  # 同じ directory の personal-usage-reader を引数なしで起動し、tool の週の reset 時刻を [Time, 文字列] で返す。
  # 使えなければ nil。
  def read_reset(tool, now)
    reader = reader_path
    return nil if reader.nil?

    out, _err, status = Open3.capture3([reader, reader], stdin_data: "", binmode: true, chdir: "/")
    return nil unless status.success?

    weekly_reset(out, tool, now)
  rescue SystemCallError, IOError
    nil
  end

  # usage-reader の出力から、tool の週の reset 時刻を取り出す。受ける形は docs/usage-plan.md の「usage-reader の出力の受け方」。
  def weekly_reset(out, tool, now)
    text = out.dup.force_encoding(Encoding::UTF_8)
    return nil unless text.valid_encoding?

    doc = JSON.parse(text)
    return nil unless doc.is_a?(Hash) && doc["tools"].is_a?(Array)

    matches = doc["tools"].select { |t| t.is_a?(Hash) && t["tool"] == tool }
    return nil unless matches.size == 1

    entry = matches.first
    return nil unless entry["available"] == true && entry["stale"] == false
    return nil unless entry["limits"].is_a?(Array)

    weekly = entry["limits"].select { |l| l.is_a?(Hash) && l["window"] == "weekly" }
    return nil unless weekly.size == 1

    limit = weekly.first
    unless limit["observed_at"].nil?
      seen = time_of(limit["observed_at"])
      return nil if seen.nil? || seen > now + CLOCK_SKEW
    end
    reset = time_of(limit["resets_at"])
    return nil if reset.nil?

    [reset, limit["resets_at"]]
  rescue JSON::ParserError
    nil
  end

  # --until を単独で見る。過去 (今と同じを含む。秒未満まで比べる) か、7 日の上限 (term_limit) より先なら拒む。
  # --until が無ければ nil。
  def check_until(until_text, now)
    until_time = until_text && time_of(until_text)
    return nil if until_time.nil?
    raise Stop, "until-past" if until_time <= now
    raise Stop, "until-too-far" if until_time > term_limit(now)

    until_time
  end

  # 読んだ reset ([Time, 文字列] か nil) と --until から、期限と出所を決める。過ぎた reset (今と同じを含む) は使わない。
  # lock を取る前と、lock を取った後に読み直した時刻で 2 回当てる (待つ間に reset か --until を過ぎたら、取った後の判定で
  # 拒むか、もう一方に替える)。reset は読み直さない。
  def choose_expiry(reset, until_text, now)
    until_time = check_until(until_text, now)
    reset = nil if reset && reset[0] <= now
    if reset.nil?
      raise Stop, "reset-unavailable" if until_time.nil?

      return [until_text, "user"]
    end
    reset_time, reset_text = reset
    return [until_text, "user"] if until_time && until_time < reset_time
    raise Stop, "reset-too-far" if reset_time > term_limit(now)

    [reset_text, "reset"]
  end

  # ---- 書き込み

  # agent-tools の directory を確かめ、lstat の結果を返す。無ければ、create のときだけ 0700 で作る (途中の directory も
  # 0700)。作らずに無いときは nil。
  def ensure_dir(dir, create)
    if lstat_of(dir) == :missing
      return nil unless create

      begin
        FileUtils.mkdir_p(File.dirname(dir), mode: 0o700)
        Dir.mkdir(dir, 0o700)
      rescue Errno::EEXIST
        nil
      rescue SystemCallError
        raise Stop, "write-failed"
      end
    end
    st = dir_stat(dir)
    raise Stop, "write-failed" if st.nil?

    st
  end

  # 入った directory の中で lock file を開いて lock を取り、block を動かす。
  def with_lock(paths)
    lock = begin
      File.open(LOCK_NAME, File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK, 0o600)
    rescue Errno::ELOOP
      raise Stop, "symlink"
    rescue Errno::EISDIR
      raise Stop, "not-regular"
    rescue SystemCallError
      raise Stop, "lock"
    end
    begin
      raise Stop, "not-regular" unless lock.stat.file?

      acquire(lock)
      check_held(paths, lock)
      yield
    ensure
      lock.close
    end
  end

  # 排他の lock を、LOCK_TIMEOUT 秒まで待って取る。取れなければ拒む。
  def acquire(lock)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LOCK_TIMEOUT
    loop do
      return if lock.flock(File::LOCK_EX | File::LOCK_NB)
      raise Stop, "lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep LOCK_POLL
    end
  rescue SystemCallError
    raise Stop, "lock"
  end

  # lock を取った後に見直す。path の directory が、symlink でない directory で、入った directory (cwd) と同じ device と
  # inode のままであること (違えば symlink。symlink や別の directory への差し替え)。lock file が、開いた fd と同じ regular
  # file のままであること (違えば lock。symlink への差し替えを含む)。
  def check_held(paths, lock)
    dir = lstat_of(paths.dir)
    here = File.stat(".")
    same_dir = dir.is_a?(File::Stat) && dir.directory? && dir.dev == here.dev && dir.ino == here.ino
    raise Stop, "symlink" unless same_dir

    path = lstat_of(LOCK_NAME)
    held = lock.stat
    same_lock = path.is_a?(File::Stat) && path.file? && path.dev == held.dev && path.ino == held.ino
    raise Stop, "lock" unless same_lock
  end

  # lock の中で読み直す。[期限切れを除いた state, 形の違う file を捨てたか]。symlink (NOFOLLOW で開かない)、regular file
  # でない (開いた fd で見る)、読めない file は拒む。
  def load_for_write(now)
    bytes = read_bytes(FILE_NAME)
    return [empty_state, false] if bytes == :missing

    begin
      current = active(parse_plan(bytes, now), now)
    rescue Invalid
      return [empty_state, true]
    end
    return [empty_state, true] if conflict?(current)

    [current, false]
  end

  def serialize(state, now)
    tools = {}
    TOOLS.each { |name| tools[name] = state["tools"][name] if state["tools"][name] }
    doc = { "schema" => SCHEMA, "written_at" => now.iso8601, "tools" => tools }
    doc["lean"] = state["lean"] if state["lean"]
    "#{JSON.pretty_generate(doc)}\n"
  end

  # 入った directory の中で state を書く。entry が残らなければ file を消す。書く bytes は読む側と同じ検査に通してから、
  # 一時 file に書いて rename する。
  def store(state, now)
    if empty_state?(state)
      File.unlink(FILE_NAME) if lstat_of(FILE_NAME).is_a?(File::Stat)
      return
    end
    bytes = serialize(state, now)
    begin
      parse_plan(bytes, now)
    rescue Invalid
      raise Stop, "invalid-result"
    end
    tmp = "#{TMP_PREFIX}#{Process.pid}-#{SecureRandom.hex(4)}"
    created = false
    begin
      File.open(tmp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |f|
        created = true
        f.write(bytes)
        f.flush
        f.fsync
      end
      File.rename(tmp, FILE_NAME)
    rescue SystemCallError, IOError
      begin
        File.unlink(tmp) if created
      rescue SystemCallError
        nil
      end
      raise Stop, "write-failed"
    end
  rescue SystemCallError
    raise Stop, "write-failed"
  end

  # 入った directory の中で lock を取り、今の時刻を読み直してから、file を読み直し、変更し (block に state と時刻を渡す)、
  # 検査して書く。戻り値は [書いた state, 形の違う file を捨てたか, 読み直した時刻]。create が偽 (消すだけの操作) で
  # directory が無ければ、何も作らず空の state を返す。
  def update(paths, create:)
    precheck(paths)
    st = ensure_dir(paths.dir, create)
    return [empty_state, false, current_time] if st.nil?

    in_dir(paths.dir, st) do
      with_lock(paths) do
        now = current_time
        state, replaced = load_for_write(now)
        yield state, now
        raise Stop, "conflict" if conflict?(state)

        store(state, now)
        [state, replaced, now]
      end
    end
  end

  # ---- 引数

  def parse_pairs(args, allowed)
    opts = {}
    until args.empty?
      key = args.shift
      raise Usage, "知らない引数です: #{key}" unless allowed.include?(key)
      raise Usage, "#{key} が 2 回あります" if opts.key?(key)
      raise Usage, "#{key} に値がありません" if args.empty?

      opts[key] = args.shift
    end
    opts
  end

  # set の引数を 1 つの変更にする。
  def parse_set(args)
    opts = parse_pairs(args.dup, %w[--tool --mode --lean --scope --until])
    until_text = opts["--until"]
    raise Usage, "--until は offset 付きの ISO 8601 で書きます" if until_text && time_of(until_text).nil?

    if opts.key?("--tool")
      raise Usage, "--tool と --lean は同時に使えません" if opts.key?("--lean") || opts.key?("--scope")
      raise Usage, "--tool の値は #{TOOLS.join(" か ")} です" unless TOOLS.include?(opts["--tool"])
      raise Usage, "--mode の値は #{SET_MODES.join("・")} のどれかです" unless SET_MODES.include?(opts["--mode"])

      delete = opts["--mode"] == "normal"
      raise Usage, "消す操作 (--mode normal) に --until は付けられません" if delete && until_text

      { kind: :tool, tool: opts["--tool"], mode: opts["--mode"], delete: delete, until: until_text }
    elsif opts.key?("--lean")
      raise Usage, "--mode は --tool と使います" if opts.key?("--mode")

      if opts["--lean"] == "none"
        raise Usage, "--lean none に --scope は付けられません" if opts.key?("--scope")
        raise Usage, "消す操作 (--lean none) に --until は付けられません" if until_text

        { kind: :lean, delete: true }
      else
        raise Usage, "--lean の値は #{TOOLS.join(" か ")} か none です" unless TOOLS.include?(opts["--lean"])
        raise Usage, "--scope の値は #{SCOPES.join(" か ")} です" unless SCOPES.include?(opts["--scope"])

        { kind: :lean, tool: opts["--lean"], scope: opts["--scope"], delete: false, until: until_text }
      end
    else
      raise Usage, "set には --tool か --lean が要ります"
    end
  end

  # clear の引数。[消す tool の一覧, lean を消すか]。
  def parse_clear(args)
    rest = args.dup
    tools = []
    lean = false
    all = false
    until rest.empty?
      key = rest.shift
      case key
      when "--tool"
        raise Usage, "--tool が 2 回あります" unless tools.empty?
        raise Usage, "--tool の値は #{TOOLS.join(" か ")} です" unless TOOLS.include?(rest.first)

        tools << rest.shift
      when "--lean"
        raise Usage, "--lean が 2 回あります" if lean

        lean = true
      when "--all"
        raise Usage, "--all が 2 回あります" if all

        all = true
      else
        raise Usage, "知らない引数です: #{key}"
      end
    end
    raise Usage, "--all はほかの引数と使えません" if all && (lean || !tools.empty?)
    raise Usage, "clear には --tool・--lean・--all のどれかが要ります" unless all || lean || !tools.empty?

    all ? [TOOLS.dup, true] : [tools, lean]
  end

  # ---- subcommand

  def emit(obj)
    $stdout.write("#{JSON.generate(obj)}\n")
  end

  def cmd_show(args, env)
    raise Usage, "show は引数を取りません" unless args.empty?

    now = current_time
    begin
      emit(render(load(paths(env), now), now))
      EXIT_OK
    rescue Stop => e
      emit("status" => "none", "reason" => e.reason)
      EXIT_NONE
    end
  end

  def cmd_set(args, env)
    req = parse_set(args)
    target = paths(env)
    if req[:delete]
      state, replaced, now = update(target, create: false) do |s, _held_now|
        if req[:kind] == :tool
          s["tools"].delete(req[:tool])
        else
          s["lean"] = nil
        end
      end
    else
      started = current_time
      precheck(target)
      check_until(req[:until], started)
      reset = read_reset(req[:tool], started)
      # lock を取る前に一度決めて、拒むときは lock を取らずに拒む。lock を取った後に、読み直した時刻で決め直す。
      choose_expiry(reset, req[:until], started)
      state, replaced, now = update(target, create: true) do |s, held_now|
        expires, source = choose_expiry(reset, req[:until], held_now)
        if req[:kind] == :tool
          s["tools"][req[:tool]] = { "mode" => req[:mode], "expires_at" => expires, "source" => source }
        else
          s["lean"] = { "tool" => req[:tool], "scope" => req[:scope], "expires_at" => expires, "source" => source }
        end
      end
    end
    emit(result(state, now, replaced))
    EXIT_OK
  rescue Stop => e
    emit("status" => "refused", "reason" => e.reason)
    EXIT_REFUSED
  end

  def cmd_clear(args, env)
    tools, lean = parse_clear(args)
    state, replaced, now = update(paths(env), create: false) do |s, _held_now|
      tools.each { |name| s["tools"].delete(name) }
      s["lean"] = nil if lean
    end
    emit(result(state, now, replaced))
    EXIT_OK
  rescue Stop => e
    emit("status" => "refused", "reason" => e.reason)
    EXIT_REFUSED
  end

  def run(argv, env = ENV)
    command, *rest = argv
    case command
    when "--help"
      raise Usage, "--help は引数を取りません" unless rest.empty?

      $stdout.write(help)
      EXIT_OK
    when "show" then cmd_show(rest, env)
    when "set" then cmd_set(rest, env)
    when "clear" then cmd_clear(rest, env)
    else
      raise Usage, "subcommand は show・set・clear のどれかです"
    end
  rescue Usage => e
    warn "#{NAME}: #{e.message} (--help で使い方を出します)"
    EXIT_USAGE
  rescue StandardError => e
    warn "#{NAME}: unexpected error (#{e.class})"
    EXIT_USAGE
  end
end

if $PROGRAM_NAME == __FILE__
  # cwd に依らない (path は env の絶対 path だけを使う)。Dir.chdir の block 形は元の cwd に戻るので、元の cwd が消えていても
  # 戻れる / に先に移る。
  Dir.chdir("/")
  exit UsagePlan.run(ARGV)
end
