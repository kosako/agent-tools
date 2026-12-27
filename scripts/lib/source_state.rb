# frozen_string_literal: true

# 配る元の作業ツリーが、手元にある origin/main の先端と同じかを照合する (#1094)。setup.sh が build の前に呼ぶ。
# 使い方: ruby scripts/lib/source_state.rb STARTED ROOT (走らせている setup.sh の file と、配る元)
# stdout に 1 行だけ出す。exit: 0 = 同じ (commit の OID) / 1 = 違う (理由) / 2 = 判定できない (理由)。
#
# build が読むのは作業ツリーの file そのものなので、git の見立て (git status や git diff) を使わず、名前・種類・実行 bit・
# byte を直接読んで commit の tree と比べる。git の見立ては、時刻の記録、大文字小文字の設定、index のフラグ、filter で
# 実物と違うことがあり、filter は外の command も起動する。
#
# 読むだけで、file の中身を変えない (split index では、git が読むたびに共有の index の時刻を新しくする)。network にも出ない (fetch はせず、partial clone で足りない object も取りに行かない)。比べる
# 相手は手元の refs/remotes/origin/main なので、それが古いことは分からない。取り違えを見つけるためのもので、同じ OS user に
# よる改ざんと、照合の後の変更は扱わない。
# Spec: docs/install-and-usage.md「配る元の照合」

require "digest"
require "open3"

module SourceState
  SAME = 0
  DIFFERENT = 1
  UNKNOWN = 2
  MAIN_REF = "refs/remotes/origin/main"
  # 配る file の置き場 (build が manifest を探すのも、source を置けるのも shared/ の下だけ。Assets.manifest_paths と check-manifests
  # の source.path) と、走らせる script の置き場。この下は、名前の集合も中身も tree と同じで、通常の file だけであることを求める
  # (symlink の先は照合できない)。ほかの場所では、git の無視する名前を見ない。
  EXACT = ["scripts".b, "shared".b].freeze
  # git の子 process に残す GIT_ の環境変数 (CheckManifests と同じ)。ほかは外し、root とその通常の index で判定する。
  KEPT_ENV = %w[GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM].freeze
  GIT = %w[git --no-lazy-fetch --no-replace-objects -c core.fsmonitor=false].freeze
  DIGESTS = { 40 => Digest::SHA1, 64 => Digest::SHA256 }.freeze
  OID_RE = /\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/.freeze
  TREE_RE = /\A(\d{6}) \w+ (\h+)\t(.+)\z/mn.freeze
  INDEX_RE = /\A(\d{6}) (\h+) ([0-3])\t(.+)\z/mn.freeze
  FILE_MODES = %w[100644 100755].freeze
  LINK_MODE = "120000"

  # 照合の結果。同じと確かめられなかった時点で上げる。
  class Result < StandardError
    attr_reader :code

    def initialize(code, message)
      super(message)
      @code = code
    end
  end

  module_function

  # [exit code, 1 行の説明] を返す。path は byte 列で扱う (作業ツリーの場所にも中身にも、ASCII でない名前がありうる)。
  def check(started, root)
    root = root.b
    # 各段は、走らせている setup.sh の隣から起動する。照合する scripts/ と同じ directory の、同じ file であることを求める。
    own = File.join(root, "scripts/setup.sh")
    same = File.identical?(started, own) && File.identical?(File.dirname(started), File.dirname(own))
    unknown("走らせている setup.sh が、配る元の scripts/setup.sh でない") unless same
    unknown("配る元が git の作業ツリーの root でない") unless File.identical?(git(root, "rev-parse", "--show-toplevel").chomp, root)

    head = oid(git(root, "rev-parse", "--verify", "HEAD^{commit}"))
    main = oid(git(root, "show-ref", "--verify", "--hash", MAIN_REF))
    unknown("commit の OID の形が揃わない") unless head.size == main.size
    different("HEAD (#{head[0, 12]}) が手元の origin/main (#{main[0, 12]}) と違う") unless head == main

    tree = entries(git(root, "ls-tree", "-r", "-z", "--full-tree", head), TREE_RE) { |mode, id, path| [path, [mode, id]] }
    check_index(root, tree)
    check_files(root, tree)
    check_untracked(root)
    [SAME, head]
  rescue Result => e
    [e.code, e.message]
  rescue SystemCallError => e
    [UNKNOWN, "作業ツリーを読めない (#{e.class.name.split('::').last})"]
  end

  def check_index(root, tree)
    index = entries(git(root, "ls-files", "-s", "-z"), INDEX_RE) do |mode, id, stage, path|
      different("解決していない merge がある: #{show(path)}") unless stage == "0"
      [path, [mode, id]]
    end
    path = (tree.keys | index.keys).find { |name| tree[name] != index[name] }
    different("index が HEAD と違う: #{show(path)}") if path
  end

  # tree の directory を 1 つずつ開き、実際にある名前と突き合わせる。tree の名前で開くだけだと、大文字小文字を区別しない
  # file system で、名前だけが違う file を同じものと読む。
  def check_files(root, tree)
    children = Hash.new { |all, dir| all[dir] = {} }
    tree.each do |path, entry|
      parts = path.split("/".b)
      unknown("通常の file でないものがある: #{show(path)}") if EXACT.include?(parts.first) && !FILE_MODES.include?(entry.first)
      parts.each_index { |i| children[parts[0, i].join("/")][parts[i]] ||= i + 1 == parts.size ? entry : :directory }
    end
    missing = EXACT.find { |dir| !children.key?(dir) && File.exist?(File.join(root, dir)) }
    different("HEAD に無い file か directory がある: #{missing}") if missing
    children.each do |dir, expected|
      actual = Dir.children(dir.empty? ? root : File.join(root, dir)).map(&:b)
      expected.each do |name, entry|
        path = dir.empty? ? name : "#{dir}/#{name}"
        different("HEAD の file が無い: #{show(path)}") unless actual.include?(name)
        different("HEAD と違う: #{show(path)}") unless same?(File.join(root, path), entry)
      end
      next unless EXACT.include?(dir.split("/".b).first)

      extra = (actual - expected.keys).min
      different("HEAD に無い file か directory がある: #{show("#{dir}/#{extra}")}") if extra
    end
  end

  def same?(full, entry)
    stat = File.lstat(full)
    return stat.directory? if entry == :directory

    mode, id = entry
    if FILE_MODES.include?(mode)
      stat.file? && (stat.mode & 0o100 != 0) == (mode == "100755") && blob_id(File.binread(full), id.size) == id
    elsif mode == LINK_MODE
      stat.symlink? && blob_id(File.readlink(full).b, id.size) == id
    else
      unknown("submodule は照合できない")
    end
  end

  def blob_id(bytes, size)
    DIGESTS.fetch(size).hexdigest("blob #{bytes.bytesize}\0".b + bytes)
  end

  def check_untracked(root)
    path = git(root, "ls-files", "--others", "--exclude-standard", "-z").split("\0".b).first
    different("追跡していない file がある: #{show(path)}") if path
  end

  # NUL 区切りの一覧を、path をキーにした表にする。1 つでも形が外れれば、判定できないとする。
  def entries(out, pattern)
    out.split("\0".b).map do |line|
      match = pattern.match(line) or unknown("git の一覧を読めない")
      yield(*match.captures)
    end.to_h
  end

  # git が失敗したときと、stderr に何か出したときは、判定できないとする。git の一覧は、読めない directory を警告だけで
  # 飛ばして exit 0 になることがあるため。
  def git(root, *args)
    env = ENV.keys.select { |key| key.start_with?("GIT_") && !KEPT_ENV.include?(key) }.map { |key| [key, nil] }.to_h
    env["LC_ALL"] = "C"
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
      ARGV.size == 2 ? SourceState.check(*ARGV) : [SourceState::UNKNOWN, "引数は走らせている setup.sh と配る元の 2 つ"]
    rescue StandardError => e
      [SourceState::UNKNOWN, "照合が止まった (#{e.class})"]
    end
  puts line
  exit code
end
