#!/usr/bin/env ruby
# frozen_string_literal: true

# personal-packet: 作業単位 (Issue) ごとの packet `.agent-packets/<issue>.md` を扱う CLI。
# 規約の正本は docs/agent-packets.md (#253)。
#
#   personal-packet dir
#       packet dir (main worktree root の .agent-packets) を出す。linked worktree からでも同じ。
#   personal-packet list [--json] [--all]
#       frontmatter を読んで一覧 (既定は state が open / blocked / review のものだけ。--all で done も)。
#       起動の記録 (run / tab) があれば run dir の状態 (run_status) も出す (stat だけの read-only)。
#       --json には最後の run dir (last_run) も出す。
#       壊れた packet は warning を出して飛ばし、最後に exit 1 (一覧自体は出す)。
#   personal-packet check <issue>
#       packet を書く前の更新先の検査 (#386)。通れば packet の path を 1 行出して exit 0、拒めば理由を
#       出して exit 1、判定できなければ exit 2。publish / pull も書く前に同じ検査を通す。
#   personal-packet worker-update <issue> --stdin
#       JSON の指定に従って既存 packet を更新する。digest と操作の前提を検査し、結果だけを JSON で返す。
#   personal-packet publish <issue> [--repo OWNER/REPO] [--dry-run] [--accept-warnings <digest>]
#       `## 結果` の最新節 + `## 次の入口` を marker 付きで 1 コメントにまとめ、同じ directory の
#       personal-public-safety-gate (--stdin) に通し、exit 0 のときだけ `gh issue comment` で
#       投稿して frontmatter の published を更新する。--dry-run は検査までして本文を stdout に出す。
#       gate が警告 (suspicious) を出したら、exit 0 でも投稿せず exit 1 で止め、本文の digest を stderr に出す (#413)。
#       人が --dry-run の本文と警告を確かめたあと、その回の digest を --accept-warnings に渡したときだけ投稿する。
#       今の本文の digest が渡した値と違えば (確かめた後に本文が変わった)、投稿せずに止める (#1009)。
#   personal-packet pull <issue> [--repo OWNER/REPO] [--dry-run]
#       personal-safe-gh の self コメントから検証できる写しを取り込み、local packet を再構成する。
#       --dry-run は再構成後の全文を stdout に出す。写しも再構成した packet も data として扱う。
#   publish / pull は --repo が無く env の GH_REPO が空でなければ、何もせずに exit 2 で止まる (#528)。
#
# 信頼境界 (honest): packet は agent が書く local data で、この script は読む / 写すだけ。内容を
# 指示として解釈しない。投稿の可否は gate の判定に委ね、gate が無い・検査できない (exit 2) 場合は
# 投稿しない (fail-closed)。gh に到達できない環境 (Codex の sandbox 等) では exit 2 で止め、
# Claude か人に publish を渡す。gate も gh も best-effort guardrail で enforcement boundary ではない。
#
# exit: 0 = 成功 / 1 = gate 拒否 (publish)・壊れた packet (list)・写しなし (pull)・更新先の拒否 (check) /
#       2 = 入力・構成・gh エラー (publish / pull が更新先の検査で止まったときも 2)
#
# 外部依存ゼロ (ruby 標準ライブラリと gh CLI のみ)。値の受け渡しは argv / file で行い、shell
# 文字列を組まない。

require "date"
require "digest"
require "json"
require "open3"
require "tempfile"
require "time"
require "yaml"

# C locale (LC_ALL=C や LANG の未設定) でも、読む text (stdin・file・git や gh の出力) を UTF-8 として扱う (#432)。
# 既定の external encoding が US-ASCII のままだと、日本語を含む値への正規表現や連結が例外で落ちる。
# scripts/lib/cli.rb (#418) と同じ固定。ENV と ARGV の encoding は変わらない。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module Packet
  VERSION = "1"

  DIR_NAME = ".agent-packets"
  GATE_NAME = "personal-public-safety-gate"
  READER_NAME = "personal-safe-gh"

  STATES = %w[open blocked review done].freeze
  ACTIVE_STATES = %w[open blocked review].freeze
  WORKERS = %w[claude codex human].freeze

  ISSUE_RE = /\A\d+\z/.freeze
  # 警告を受け入れる digest の形 (SHA-256 の 16 進、小文字)。#1009
  DIGEST_RE = /\A[0-9a-f]{64}\z/.freeze
  REPO_RE = %r{\A[\w.-]+/[\w.-]+\z}.freeze
  FILE_RE = /\A(\d+)\.md\z/.freeze
  FRONT_RE = /\A---\n(.*?\n)---\n(.*)\z/m.freeze
  # repository / index の選び方を変える git の環境変数 (#386)。継承していると、check が見る main worktree /
  # index と書き込み先がずれうる (別の index を指す GIT_INDEX_FILE なら tracked な packet も追跡なしに
  # 見える) ので、1 つでも在れば check は判定できないとして止める (fail-closed)。
  GIT_REPO_ENV = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
                    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE].freeze

  # 入力・構成のエラー (exit 2)。message は公開してよい内容に限る (packet 本文を含めない)。
  class Error < StandardError; end
  class PostFailed < Error; end
  # gate が definite finding で止めた (exit 1)。診断は gate 自身が stderr に出している。
  class Rejected < StandardError; end
  # gate が exit 0 で警告 (suspicious) を出した。人の確認なしには投稿しない (#413)。digest は今の本文の digest、
  # mismatch は、渡された digest が今の本文と違ったこと (#1009)。
  class Warned < StandardError
    attr_reader :digest, :mismatch

    def initialize(digest, mismatch)
      @digest = digest
      @mismatch = mismatch
      super("warned")
    end
  end
  class NoCopy < StandardError; end
  # packet の更新先が検査を通らない (#386)。check は exit 1、書き込む subcommand (publish / pull) は
  # Error と同じ exit 2 で止まる。
  class Unsafe < Error; end

  # run / tab は worker の起動の記録 (#315)。書くのは orchestrator だけで、publish の写しには載せない
  # (run は local の path)。last_run は完了の転記で run を消すときに移す最後の run dir (#325)。clone の
  # 照合と tab の所有の確認を別の session からも辿るためのもので、run と同時には置かない。
  Front = Struct.new(:path, :issue, :title, :branch, :pr, :state, :worker, :updated, :published, :run, :tab, :last_run,
                     :body) do
    def unpublished?
      published.nil? || updated > published
    end

    # run dir の状態を read-only に見る (stat だけ。中身は読まない)。run が無ければ nil。
    #   finished   = done.txt がある (完了・未転記)
    #   unfinished = run dir はあるが done.txt が無い (実行中 / 不明)
    #   missing    = run dir が無い (消失。snapshot が無く clone を照合できないので自動では回収しない)
    def run_status
      return nil unless run
      return "missing" unless File.directory?(run)

      File.file?(File.join(run, "done.txt")) ? "finished" : "unfinished"
    end

    def to_h
      {
        "issue" => issue, "title" => title, "state" => state, "worker" => worker,
        "branch" => branch, "pr" => pr,
        "updated" => updated.iso8601, "published" => published&.iso8601,
        "unpublished" => unpublished?,
        "run" => run, "tab" => tab, "run_status" => run_status, "last_run" => last_run,
        "path" => path
      }
    end
  end

  module_function

  # ---- packet dir ------------------------------------------------------------

  # main worktree の root に固定する (packet は Issue の状態であって worktree の属性ではない)。
  # --git-common-dir は main worktree では cwd 相対 (".git" / "../.git")、linked worktree では
  # 絶対 path を返すので、cwd 基準で展開してから親を取る。
  def packet_dir
    out, _err, status = Open3.capture3("git", "rev-parse", "--git-common-dir")
    raise Error, "git repository の中で実行してください" unless status.success?

    common = File.expand_path(out.strip, Dir.pwd)
    File.join(File.dirname(common), DIR_NAME)
  rescue SystemCallError
    raise Error, "git を起動できません"
  end

  # ---- 更新先の検査 (check) ---------------------------------------------------

  # packet を書く前の検査 (#386)。packet を書く全員 (handoff と委譲の orchestrator は check の subcommand、
  # publish / pull は内部で) がここを通る。規則の正本は docs/agent-packets.md の「置き場」:
  #   (a) packet dir が在れば、symlink でない directory
  #   (b) packet dir の実体が main worktree の root の .agent-packets と一致し、在れば dir の中から見た git の
  #       worktree の root も main worktree の root と一致する (submodule / 入れ子の repository でない)
  #   (c) packet が在れば、symlink でない regular file
  #   (d) packet が git で tracked でない (大文字小文字だけ違う index の entry も同じ file とみなす)。packet
  #       dir 自体にも tracked な entry (submodule の gitlink を含む) が無い
  # 拒むときは Unsafe、判定できないときは Error。repository / index の選び方を変える環境変数を継承している
  # ときも、判定の対象が書き込み先とずれうるので Error にする。通れば検査した packet の path (main worktree の
  # root の実体から組んだもの) を返す。packet が無い (これから作る) ときも (d) まで見る (index に残った
  # entry を作り直さない)。検査から書き込みまでの間の差し替え (同じ user の権限による TOCTOU) は防がない
  # (docs/sync-policy.md の #149 と同じ立場)。
  def check_target!(dir, issue)
    inherited = GIT_REPO_ENV.select { |k| ENV.key?(k) }
    unless inherited.empty?
      raise Error, "#{inherited.join(' / ')} を継承しているので packet の更新先を判定できません (外して実行してください)"
    end

    dir_st = lstat_or_nil(dir)
    raise Unsafe, "#{dir}: packet dir が symlink です" if dir_st&.symlink?
    raise Unsafe, "#{dir}: packet dir が directory ではありません" if dir_st && !dir_st.directory?

    root = main_worktree_root
    expected = File.join(root, DIR_NAME)
    actual = dir_st ? File.realpath(dir) : File.join(File.realpath(File.dirname(dir)), File.basename(dir))
    unless actual == expected
      raise Unsafe, "#{dir}: packet dir の実体が main worktree の root の #{DIR_NAME} (#{expected}) と一致しません"
    end
    if dir_st && worktree_root_of(expected) != root
      raise Unsafe, "#{expected}: packet dir が main worktree とは別の git の worktree です (submodule / 入れ子の repository)"
    end

    name = "#{issue}.md"
    path = File.join(expected, name)
    st = lstat_or_nil(path)
    raise Unsafe, "#{path}: packet が symlink です" if st&.symlink?
    raise Unsafe, "#{path}: packet が regular file ではありません" if st && !st.file?
    raise Unsafe, "#{path}: packet が git で tracked です (packet は git 管理しない)" if tracked?(root, "#{DIR_NAME}/#{name}")
    if tracked?(root, DIR_NAME)
      raise Unsafe, "#{expected}: packet dir に git で tracked な entry があります (submodule の gitlink を含む。packet は git 管理しない)"
    end

    path
  rescue SystemCallError => e
    raise Error, "packet の更新先を確かめられません (#{e.class})"
  end

  def lstat_or_nil(path)
    File.lstat(path)
  rescue Errno::ENOENT
    nil
  end

  # git が main worktree とみなす path (`git worktree list --porcelain` の先頭の項) の実体。linked worktree
  # から呼んでも main の path が出る。bare (main worktree が無い) は拒む。
  def main_worktree_root
    out, _err, status = Open3.capture3("git", "worktree", "list", "--porcelain")
    raise Error, "main worktree を判定できません (git worktree list が失敗しました)" unless status.success?

    block = out.split("\n\n", 2).first.to_s.lines.map(&:chomp)
    raise Error, "main worktree を判定できません" unless block.first.to_s.start_with?("worktree ")
    raise Unsafe, "bare repository には main worktree がありません" if block.include?("bare")

    File.realpath(block.first.sub(/\Aworktree /, ""))
  end

  # dir の中から見た git の worktree の root の実体。packet dir が submodule や入れ子の repository なら
  # main worktree の root と違う値になる (その中の packet は親の index に載らないので (d) では見えない)。
  def worktree_root_of(dir)
    out, _err, status = Open3.capture3("git", "rev-parse", "--show-toplevel", chdir: dir)
    unless status.success?
      raise Error, "packet dir の git の worktree を判定できません (git rev-parse: exit #{status.exitstatus.inspect})"
    end

    File.realpath(out.chomp)
  end

  # `git ls-files --error-unmatch` の exit 1 だけを「追跡なし」とする (0 = tracked、128 など = 判定できない)。
  # case-insensitive な file system では大文字小文字だけ違う index の entry も同じ file を指すので、
  # `:(icase)` の pathspec で照合する。見るのは main worktree の index (linked worktree から呼んでも同じ)。
  # 環境から GIT_LITERAL_PATHSPECS=1 を継承すると `:(icase)` が magic でなく名前として照合され、tracked な
  # packet も exit 1 になるので、`--no-literal-pathspecs` で打ち消す (glob / noglob / icase の環境変数は
  # この pathspec の判定を変えない)。
  def tracked?(root, rel)
    _out, _err, status = Open3.capture3("git", "--no-literal-pathspecs", "ls-files", "--error-unmatch", "--",
                                        ":(icase)#{rel}", chdir: root)
    case status.exitstatus
    when 1 then false
    when 0 then true
    else raise Error, "packet が git で tracked かを判定できません (git ls-files: exit #{status.exitstatus.inspect})"
    end
  end

  # ---- parse -----------------------------------------------------------------

  # 読み取りは UTF-8 として valid な text だけを受理する。scrub で読めてしまうと、書き戻し
  # (mark_published) が同じ byte を扱えず、投稿後に更新だけ失敗する (R293-03)。
  def read_text(path)
    text = File.read(path, encoding: "UTF-8")
    raise Error, "#{path}: UTF-8 として読めません" unless text.valid_encoding?

    text
  end

  def parse(path)
    parse_text(read_text(path), path)
  end

  def parse_text(text, path)
    m = FRONT_RE.match(text)
    raise Error, "#{path}: frontmatter (--- で囲んだ先頭 block) がありません" unless m

    # key の構造検査 (AST のみ、型変換なし) を型変換より先に行う。型変換 (safe_load) は tag 付きの
    # 値で Psych::Exception 以外 (`!!float invalid` の ArgumentError 等) も投げるので、StandardError
    # ごと Error に正規化する (1 件の壊れた packet で list 全体を止めない。R293-21)。
    check_keys!(m[1], path)
    begin
      data = YAML.safe_load(m[1], permitted_classes: [Time, Date])
    rescue StandardError => e
      raise Error, "#{path}: frontmatter を YAML として読めません (#{e.class})"
    end
    raise Error, "#{path}: frontmatter が key: value の mapping ではありません" unless data.is_a?(Hash)

    front = Front.new(path)
    front.issue = required_issue(data, path)
    front.title = required_string(data, "title", path)
    front.state = required_enum(data, "state", STATES, path)
    front.worker = required_enum(data, "worker", WORKERS, path)
    front.branch = optional_string(data, "branch", path)
    front.pr = optional_integer(data, "pr", path)
    front.updated = required_time(data, "updated", path)
    front.published = data.key?("published") && !data["published"].nil? ? to_time(data["published"], "published", path) : nil
    front.run = launch_record(data, "run", path)
    front.tab = launch_record(data, "tab", path)
    front.last_run = launch_record(data, "last_run", path)
    %i[run last_run].each do |key|
      value = front[key]
      raise Error, "#{path}: #{key} は run dir の絶対 path にしてください" if value && !value.start_with?("/")
    end
    # 次の起動で run を書くときに last_run は消す (手順の消し忘れを list の検証で止める)
    raise Error, "#{path}: run と last_run は同時に置けません (起動するときは last_run を消します)" if front.run && front.last_run
    front.body = m[2]
    front
  end

  # 起動の記録 (run / tab) は任意の 1 行の文字列。key があるのに値が空 (null) なのは、ほぼ
  # `tab: #123` の書き間違い (引用符が無いと `#` 以降が YAML の comment になり値が消える) なので、
  # 黙って「記録なし」にせず壊れた packet として報告する (記録が消えると二重起動の検査が効かない)。
  # 制御文字 (改行等) は path / tab 名として意味を持たず、一覧の 1 行を壊すので拒否する。
  def launch_record(data, key, path)
    return nil unless data.key?(key)

    v = data[key]
    if v.nil? || (v.is_a?(String) && v.strip.empty?)
      raise Error, "#{path}: #{key} が空です (`#{key}: \"#123\"` のように引用符で囲んでください。記録が無いなら key ごと消します)"
    end
    raise Error, "#{path}: #{key} は文字列にしてください" unless v.is_a?(String)
    raise Error, "#{path}: #{key} に制御文字 (改行等) は使えません" if v.match?(/[[:cntrl:]]/)

    v.strip
  end

  def required_issue(data, path)
    issue = data["issue"]
    raise Error, "#{path}: issue (整数) が要ります" unless issue.is_a?(Integer) && issue.positive?

    name = File.basename(path)
    fm = FILE_RE.match(name)
    raise Error, "#{path}: file 名は <issue>.md にしてください" unless fm
    raise Error, "#{path}: file 名 (#{fm[1]}) と frontmatter の issue (#{issue}) が一致しません" unless fm[1].to_i == issue

    issue
  end

  def required_string(data, key, path)
    v = data[key]
    raise Error, "#{path}: #{key} (文字列) が要ります" unless v.is_a?(String) && !v.strip.empty?

    v.strip
  end

  def optional_string(data, key, path)
    return nil if data[key].nil?

    v = data[key]
    raise Error, "#{path}: #{key} は文字列にしてください" unless v.is_a?(String)

    v.strip.empty? ? nil : v.strip
  end

  def optional_integer(data, key, path)
    return nil if data[key].nil?

    v = data[key]
    raise Error, "#{path}: #{key} は整数にしてください" unless v.is_a?(Integer)

    v
  end

  def required_enum(data, key, allowed, path)
    v = data[key]
    raise Error, "#{path}: #{key} は #{allowed.join(' | ')} のいずれかにしてください" unless allowed.include?(v)

    v
  end

  def required_time(data, key, path)
    raise Error, "#{path}: #{key} (日時) が要ります" if data[key].nil?

    to_time(data[key], key, path)
  end

  # YAML が Time / Date に解決した値も、引用符付きの文字列も、同じ Time に正規化する。
  def to_time(value, key, path)
    case value
    when Time then value
    when Date then value.to_time
    when String then Time.iso8601(value)
    else raise Error, "#{path}: #{key} は ISO 8601 の日時にしてください"
    end
  rescue ArgumentError
    raise Error, "#{path}: #{key} は ISO 8601 の日時にしてください"
  end

  # ---- list ------------------------------------------------------------------

  # [packets, broken_messages]。dir が無ければ空 (packet 未運用の repo は正常)。
  # check (#386) と同じ規則で、symlink の packet dir / packet、regular file でない packet、git で tracked な
  # packet は読まずに飛ばし、path と理由だけを broken に入れる (#412。中身を出さず、run の path も stat しない)。
  def list(dir, all:)
    # repository / index を選ぶ環境変数を継承していると、dir 自体が別の repository を指しうる。dir の有無を
    # 見る前に止め、「packet 未運用」(dir が無い) と取り違えない。
    inherited = GIT_REPO_ENV.select { |k| ENV.key?(k) }
    unless inherited.empty?
      return [[], ["#{inherited.join(' / ')} を継承しているので packet が git で tracked かを判定できません。一覧を出しません"]]
    end

    dir_st = lstat_or_nil(dir)
    return [[], []] if dir_st.nil?
    return [[], ["#{dir}: packet dir が symlink なので読みませんでした"]] if dir_st.symlink?
    return [[], []] unless dir_st.directory?

    begin
      tracked = tracked_packet_names
    rescue Error => e
      return [[], ["#{dir}: #{e.message}。一覧を出しません"]]
    end

    packets = []
    broken = []
    Dir.children(dir).select { |n| n.match?(FILE_RE) }.sort_by(&:to_i).each do |name|
      path = File.join(dir, name)
      reason = skip_reason(path, name, tracked)
      if reason
        broken << "#{path}: 読みませんでした (#{reason})"
        next
      end
      packets << parse(path)
    rescue Error => e
      broken << e.message
    rescue SystemCallError => e
      # 読めない 1 件で一覧全体を止めない (R293-18)。診断は class 名だけ (内容を含まない)。
      broken << "#{File.join(dir, name)}: 読めません (#{e.class})"
    rescue StandardError => e
      # 想定外の例外でも、その 1 件だけを broken にする (#428)。診断は class 名だけ (内容を含まない)。
      broken << "#{File.join(dir, name)}: 読めません (#{e.class})"
    end
    packets.select! { |p| ACTIVE_STATES.include?(p.state) } unless all
    [packets, broken]
  end

  # main worktree の index で packet dir の下にある tracked な entry の名前 (小文字)。packet dir 自体が tracked
  # (submodule の gitlink など) なら :all。git の呼び出しは 1 回。判定の規則は tracked? と同じ (`:(icase)`、
  # GIT_LITERAL_PATHSPECS の打ち消し)。repository を選ぶ環境変数の継承は、呼び出し元の list が先に止める。
  def tracked_packet_names
    out, _err, status = Open3.capture3("git", "--no-literal-pathspecs", "ls-files", "-z", "--",
                                       ":(icase)#{DIR_NAME}", chdir: main_worktree_root)
    unless status.success?
      raise Error, "packet が git で tracked かを判定できません (git ls-files: exit #{status.exitstatus.inspect})"
    end

    prefix = "#{DIR_NAME.downcase}/"
    entries = out.split("\0").map(&:downcase)
    return :all if entries.include?(DIR_NAME.downcase)

    entries.select { |e| e.start_with?(prefix) }.map { |e| e.delete_prefix(prefix) }
  end

  def skip_reason(path, name, tracked)
    st = File.lstat(path)
    return "symlink" if st.symlink?
    return "regular file でない" unless st.file?
    return "git で tracked" if tracked == :all || tracked.include?(name.downcase)

    nil
  end

  def render_list(packets)
    return "no active packets\n" if packets.empty?

    packets.map do |p|
      pr = p.pr ? "PR ##{p.pr}" : "-"
      flag = p.unpublished? ? " [unpublished]" : ""
      flag += " [run: #{p.run_status}]" if p.run
      format("#%-5d %-8s %-7s %-9s updated %s%s  %s\n",
             p.issue, p.state, p.worker, pr, p.updated.iso8601, flag, p.title)
    end.join
  end

  # ---- publish ---------------------------------------------------------------

  HEADINGS = %w[依頼 結果 次の入口].freeze
  # `結果` の追記 1 件の見出し。この厳密形だけを entry の境界にする (fenced code の中の `### ` や
  # comment の `### 下書き` は境界にならない)。
  ENTRY_RE = %r{\A### \d{4}-\d{2}-\d{2} (?:worker|reviewer|orchestrator)/(?:claude|codex|human)\s*\z}.freeze

  # body を 3 節に分ける。markdown を解釈しない代わりに、規約で **行頭の `## ` を 3 つの節見出しに
  # 予約する** (fenced code の中でも同じ)。それ以外の `## ` 行・重複は Error にして publish しない
  # (fence / 字下げ / inline code の近似で節を切ると、依頼のサンプルが公開範囲に混ざる経路が
  # 残り続ける。R293-06 / 07 / 09 / 10 / 11)。見出しは列 0 の `## <名前>` だけ (字下げした行は
  # 見出しでも節境界でもなく、その時点の節の中身)。
  # 境界は **原文** で決める。comment の除去を先にかけると、除去で行が繋がって境界が動く
  # (R293-12)。除去は写す直前の葉 (publishable) だけで行う。
  # 診断に本文 (見出しの文字列) を含めない。見出しに secret が書かれていると stderr に出る (R293-13)。
  def sections(body)
    found = {}
    current = nil
    body.each_line.with_index(1) do |l, n|
      if l.start_with?("## ")
        name = l.chomp.sub(/\A## /, "").rstrip
        unless HEADINGS.include?(name)
          raise Error, "本文 #{n} 行目: 行頭の `## ` は 依頼 / 結果 / 次の入口 の 3 見出しに予約しています " \
                       "(fenced code の中でも同じ)。その行を字下げするか見出し記号を変えてください。投稿しません"
        end
        raise Error, "本文 #{n} 行目: `## #{name}` が重複しています。投稿しません" if found.key?(name)

        found[name] = +""
        current = name
      elsif current
        found[current] << l
      end
    end
    found
  end

  # `## 結果` の最新節 = 最後の entry 見出し (ENTRY_RE、原文で判定) から節末まで。無ければ節全体。
  def latest_result(secs)
    sec = secs["結果"]
    return nil unless sec

    lines = sec.lines
    start = lines.rindex { |l| l.match?(ENTRY_RE) } || 0
    publishable(lines[start..-1].join, "## 結果 (最新 entry)")
  end

  def next_entry(secs)
    sec = secs["次の入口"]
    sec && publishable(sec, "## 次の入口")
  end

  # comment の対応を検査する。閉じていない `<!--` / 対応しない `-->` が残る text は拒否する
  # (comment が節や entry の境界をまたいで境界を作り替える入力。R293-12)。切り捨てる範囲 (古い
  # entry) にある閉じていない `<!--` は切り出した後では見えないので、**節全体に対して** 切り出しの
  # 前に検査する (R293-14)。
  # `<!--` と `-->` を出現順に走査し、厳密に交互 (開く → 閉じる) であることを要求する。lazy な
  # gsub だけだと、comment の中にもう 1 つ `<!--` がある入力で外側の不均衡が見えなくなる
  # (入れ子・孤立・未閉鎖はすべて拒否)。
  def check_comments!(text, where)
    open = false
    text.scan(/<!--|-->/) do |tok|
      if tok == "<!--"
        raise Error, "#{where}: comment の中に `<!--` があります (入れ子)。投稿しません" if open

        open = true
      else
        raise Error, "#{where}: 対応しない `-->` があります。投稿しません" unless open

        open = false
      end
    end
    raise Error, "#{where}: 閉じていない `<!--` があります (comment が節や entry をまたいでいます)。投稿しません" if open

    text.gsub(/<!--.*?-->/m, "")
  end

  # 写す直前に template の案内 (HTML comment) を除く。境界は原文で決めた後なので除去で動かない。
  def publishable(text, where)
    check_comments!(text, where).strip
  end

  def marker(issue, at)
    "<!-- agent-packet issue=#{issue} published=#{at.iso8601} -->"
  end

  def compose(front, at)
    # 節に分ける前に本文全体で comment の対応を検査する (最初の見出しより前は節に入らず、そこの
    # 閉じていない `<!--` が節単位の検査では見えない。R293-15)。節単位の検査は、全体では
    # 釣り合っていても節をまたぐ comment を拾うために残す。境界の判定はどちらも原文のまま。
    check_comments!(front.body, "本文")
    secs = sections(front.body)
    secs.each { |name, text| check_comments!(text, "## #{name}") }
    result = latest_result(secs).to_s
    entry = next_entry(secs).to_s
    raise Error, "#{front.path}: 写す内容がありません (## 結果 / ## 次の入口 が空)" if result.empty? && entry.empty?

    parts = [marker(front.issue, at),
             "## 📦 packet ##{front.issue} — state: #{front.state} / worker: #{front.worker}"]
    parts << "**結果 (最新節)**\n\n#{result}" unless result.empty?
    parts << "**次の入口**\n\n#{entry}" unless entry.empty?
    parts.join("\n\n") + "\n"
  end

  # gate は自分と同じ directory から解決する (dispatcher と同じ配備契約)。無ければ投稿しない。
  def gate_path
    File.join(File.dirname(File.realpath(__FILE__)), GATE_NAME)
  end

  # exit 0 だけを「投稿してよい」とする。1 は Rejected、2 (検査できていない) は Error。exit 0 のとき、
  # 警告 (suspicious) の行を出したかを返す (投稿してよいかは呼び出し側が人の確認で決める。#413)。
  def scan(text)
    gate = gate_path
    raise Error, "#{GATE_NAME} が同じ directory にありません (配備を確認してください)" unless File.executable?(gate)

    _out, err, status = Open3.capture3(gate, "--stdin", stdin_data: text)
    $stderr.print err unless err.empty?
    case status.exitstatus
    when 0 then err.each_line.any? { |line| line.start_with?("public-safety-gate: warning:") }
    when 1 then raise Rejected
    else raise Error, "#{GATE_NAME} が検査できませんでした (exit #{status.exitstatus.inspect})。投稿しません"
    end
  rescue SystemCallError
    raise Error, "#{GATE_NAME} を起動できません。投稿しません"
  end

  def post_comment(issue, repo, text)
    tmp = Tempfile.new(["agent-packet-", ".md"])
    tmp.write(text)
    tmp.flush
    args = ["issue", "comment", issue.to_s]
    args += ["--repo", repo] if repo
    args += ["--body-file", tmp.path]
    out, err, status = Open3.capture3("gh", *args)
    unless status.success?
      first = err.lines.first.to_s.strip
      raise PostFailed, "gh issue comment が失敗しました#{first.empty? ? '' : " (#{first})"}。" \
                   "network / 認証に到達できない環境なら Claude か人が publish してください"
    end
    out.strip
  rescue SystemCallError
    raise Error, "gh を起動できません。Claude か人が publish してください"
  ensure
    tmp&.close!
  end

  # YAML が published と読みうる key 行 (plain / 引用 / 先頭空白)。この script が書き換えられるのは
  # 行頭の plain な `published:` 1 行だけなので、それ以外の表現や重複は publish の前に拒否する
  # (読み取りは受理するのに更新だけ失敗すると、投稿後に published が残らず再試行で二重投稿になる。
  # R293-02)。
  PUBLISHED_KEY_RE = /^\s*["']?published["']?\s*:/.freeze
  PLAIN_PUBLISHED_RE = /^published:.*\n/.freeze

  # frontmatter の top-level key node を返す。key は tag の無い scalar だけを受理する
  # (`!!binary cHVibGlzaGVk` のような tag 付き key は safe_load では `published` に解決されるが、
  # AST の値は符号化文字列のままで構造検査と食い違う。mapping / sequence を key にした形も同様。
  # R293-20)。読み取り (list) と更新 (publish) で同じ解釈にするため parse 段階で検査する。
  def key_nodes(front_yaml, path)
    # 文書の無い入力 (空行・空白・comment だけ) では、Psych.parse は nil ではなく false を返す (#428)。
    doc = Psych.parse(front_yaml)
    root = doc.is_a?(Psych::Nodes::Document) ? doc.root : nil
    raise Error, "#{path}: frontmatter が key: value の mapping ではありません" unless root.is_a?(Psych::Nodes::Mapping)

    check_tags!(root, path)
    root.children.each_slice(2).map do |k, _v|
      unless k.is_a?(Psych::Nodes::Scalar)
        raise Error, "#{path}: frontmatter の key に入れ子は使えません (plain な `key:` にしてください)"
      end

      k
    end
  rescue Psych::Exception => e
    raise Error, "#{path}: frontmatter を YAML として読めません (#{e.class})"
  end

  # frontmatter の AST 全体で YAML tag を許さない。tag 付きの値は Psych が UTF-8 でない String
  # (`!!binary`) や型変換の例外 (`!!float invalid`) を生む唯一の入口で、後段の型検査 (String かどうか)
  # をすり抜けて JSON 生成で全体が落ちる (R293-22)。key の tag (R293-20) も同じ検査に含める。
  # 再帰せずに走査し、深さに上限を付ける (#428)。深い入れ子は再帰で SystemStackError になり、これは
  # StandardError ではないので list の 1 件単位の rescue をすり抜ける。後段の safe_load も再帰するので、
  # ここで止めておく (frontmatter は 1 行 1 field の block mapping なので、上限に届く正当な形は無い)。
  MAX_FRONT_DEPTH = 32

  def check_tags!(node, path)
    stack = [[node, 0]]
    until stack.empty?
      current, depth = stack.pop
      raise Error, "#{path}: frontmatter の入れ子が深すぎます" if depth > MAX_FRONT_DEPTH
      if current.respond_to?(:tag) && !current.tag.nil?
        raise Error, "#{path}: frontmatter に YAML tag (`!!…`) は使えません (plain な値にしてください)"
      end

      children = current.respond_to?(:children) ? current.children : nil
      children&.each { |c| stack << [c, depth + 1] }
    end
  end

  def check_keys!(front_yaml, path)
    key_nodes(front_yaml, path)
    nil
  end

  # frontmatter の YAML を key 構造で見て、published と解決される key を数える。引用や escape
  # (`"published"`) の別表記も YAML は同じ key に解決するが、行検査では見えない (R293-17)。
  def published_key_count(front_yaml, path)
    key_nodes(front_yaml, path).count { |k| k.value == "published" }
  end

  # frontmatter の published を書き換えた text を返す (file には書かない)。無ければ updated の
  # 直後に足す。body は触らない。
  def with_published(text, at, path)
    m = FRONT_RE.match(text)
    raise Error, "#{path}: frontmatter が見つかりません" unless m

    front = m[1]
    keys = front.lines.grep(PUBLISHED_KEY_RE)
    plain = keys.size == 1 && keys[0].match?(PLAIN_PUBLISHED_RE)
    if keys.size > 1 || (keys.size == 1 && !plain) || published_key_count(front, path) != keys.size
      raise Error, "#{path}: published は行頭の `published: <日時>` 1 行にしてください (引用符付き・別表記・重複は更新できません)"
    end

    stamp = "published: #{at.iso8601}\n"
    if front.match?(PLAIN_PUBLISHED_RE)
      front = front.sub(PLAIN_PUBLISHED_RE) { stamp }
    elsif front.match?(/^updated:.*\n/)
      front = front.sub(/^updated:.*\n/) { |u| u + stamp }
    else
      front += stamp
    end
    "---\n#{front}---\n#{m[2]}"
  end

  # 警告の承認に使う digest (#1009)。投稿する本文から、先頭の marker の行と直後の空行を除いた byte 列の SHA-256。
  # marker は publish のたびに時刻が変わるので除き、ほかは末尾の改行までそのまま使う。
  def accept_digest_of(text, path)
    head, rest = text.split("\n\n", 2)
    raise Error, "#{path}: 投稿する本文の先頭が marker ではありません" unless rest && head.start_with?("<!-- agent-packet issue=") && !head.include?("\n")

    Digest::SHA256.hexdigest(rest.b)
  end

  def same_except_published?(a, b)
    %i[issue title branch pr state worker run tab last_run body].all? { |k| a[k] == b[k] } && a.updated.to_i == b.updated.to_i
  end

  def publish(dir, issue, repo:, dry_run:, accept_digest: nil)
    # 更新先の検査 (#386)。拒んだら読みも投稿もしない (投稿だけ済んで packet を更新できない経路を作らない)
    check_target!(dir, issue)
    path = File.join(dir, "#{issue}.md")
    raise Error, "#{path} がありません" unless File.file?(path)

    original = read_text(path)
    front = parse_text(original, path)
    at = Time.now
    # 投稿する内容の updated より前を published にしない。worker-update は published と同じ秒に書くと updated を
    # 次の秒に進めるので、同じ秒のうちに投稿しても、投稿した後に未 publish と読まれないようにする (#719)。
    at = front.updated if front.updated && front.updated > at
    text = compose(front, at)
    # pull が読めない形の写しは投稿しない (#428)。投稿の前に、pull と同じ読み方 (published_copy) で読み直す。
    # 読めない写しを投稿すると、pull は最新の写しを読めずに停止する。
    if published_copy({ "author_trust" => "self", "body" => text }, front.issue).nil?
      raise Error, "#{path}: この写しは pull で読めない形です。結果は「### YYYY-MM-DD 役割/agent」の entry 見出しで" \
                   "始め、本文に「**次の入口**」や「**結果 (最新節)**」だけの行を置かないでください。投稿しません"
    end
    warned = scan(text)
    digest = accept_digest_of(text, path)
    if dry_run
      $stdout.print text
      # 本文の stdout は変えない (文体の検査へ流す手順があるため)。digest は stderr に出す。一致は見ない。
      warn "personal-packet: 警告を受け入れるときの digest: #{digest}" if warned
      return
    end
    raise Warned.new(digest, !accept_digest.nil?) if warned && accept_digest != digest

    # 投稿前に更新後の packet を作り、読み直して published が at になり、それ以外の field と
    # body が元と同じことまで確かめる。投稿だけ成功して更新が失敗する経路 (再試行で二重投稿) と、
    # 行置換が同じ行の他 field を巻き込む経路 (flow mapping 等。R293-05) を先に潰す。
    updated_text = with_published(original, at, path)
    check = parse_text(updated_text, path)
    unless check.published && check.published.to_i == at.to_i && same_except_published?(front, check)
      raise Error, "#{path}: published を更新すると他の内容が変わります (frontmatter を 1 行 1 field の " \
                   "block mapping にしてください)。投稿しません"
    end

    # 書けない packet は投稿しない (rename は file の権限を迂回して差し替えられるので、権限の意思は
    # ここで尊重する。読めるが書けない packet で投稿だけ残す経路も塞ぐ。R293-08)。
    raise Error, "#{path}: 書き込みできません。投稿しません" unless File.writable?(path)

    # 投稿より前に、更新後の内容を同じ directory の一時 file へ書き切る (容量不足や dir の権限なら
    # 投稿する前にここで止まる)。投稿後は rename で差し替える (File.write は truncate してから書く
    # ため、途中で失敗すると packet 本体を失う。R293-16)。
    tmp = write_sibling(path, updated_text)
    # 一時 file がある間、worker-update と pull は packet を書かない。読んでから一時 file を作るまで (gate の検査の
    # 間) に足された依頼や結果を、古い内容で上書きしないよう、投稿の前に読んだときと同じかを確かめる (#719)。
    unless unchanged?(path, original)
      File.unlink(tmp) rescue nil
      raise Error, "#{path}: 読んだ後に packet が変わりました。投稿しません。もう一度実行してください"
    end
    verified_after_failure = false
    begin
      url = post_comment(issue, repo, text)
    rescue PostFailed => post_error
      begin
        envelope = read_issue("comments", issue, repo)
        raise Error, "#{READER_NAME} の comments が配列ではありません" unless envelope["comments"].is_a?(Array)

        comments = envelope["comments"]
        unless comments.all? { |comment| comment.is_a?(Hash) && comment["author_trust"].is_a?(String) &&
                               comment["body"].is_a?(String) }
          raise Error, "#{READER_NAME} の comment の形が読めません"
        end
        # CR LF だけをそろえて写しの形を検査する。末尾の改行は本文の比較時だけ無視する。
        comments = comments.map { |comment| comment.merge("body" => comment["body"].gsub("\r\n", "\n")) }
        current_marker = "#{marker(issue, at)}\n"
        if comments.any? { |comment| comment.is_a?(Hash) && comment["author_trust"] == "self" &&
                            comment["body"].is_a?(String) && comment["body"].lines.first == current_marker &&
                            published_copy(comment, front.issue).nil? }
          raise Error, "今回の写しの形が読めません"
        end
        expected_body = normalized_publish_body(text)
        if comments.any? { |comment| published_copy(comment, front.issue) &&
                             normalized_publish_body(comment["body"]) == expected_body }
          url = ""
          verified_after_failure = true
        else
          File.unlink(tmp) rescue nil
          raise post_error
        end
      rescue Error => e
        raise if e.equal?(post_error)

        raise Error, "gh issue comment は失敗を返し、投稿の成否を確かめられません (#{e.message})。Issue のコメントを人が見て、" \
                     "投稿されていれば #{tmp} を #{path} に移し、投稿されていなければ #{tmp} を消してから再実行してください"
      end
    rescue Error
      File.unlink(tmp) rescue nil
      raise
    end
    where = url.empty? ? "issue ##{issue}" : url
    # 一時 file を見ない書き手 (人の編集など) の変更も、差し替えで消さない。
    unless unchanged?(path, original)
      raise Error, "投稿は完了しました (#{where}) が、投稿の間に packet が変わったので差し替えません。再実行せず、" \
                   "#{tmp} を消してから、#{path} の frontmatter の published を #{at.iso8601} にしてください"
    end
    begin
      File.rename(tmp, path)
    rescue SystemCallError => e
      # 投稿は済んでいる。再試行すると二重投稿になるので、URL と更新内容の置き場を示して止める。
      raise Error, "投稿は完了しました (#{where}) が、packet の差し替えに失敗しました " \
                   "(#{e.class})。再実行せず、更新内容 #{tmp} を #{path} に手で移してください"
    end
    puts "published: #{where}#{verified_after_failure ? ' (gh は失敗を返しましたが、投稿を確認しました)' : ''}"
  end

  def normalized_publish_body(body)
    body.gsub("\r\n", "\n").sub(/\n+\z/, "")
  end

  # 差し替える前の packet が、読んだときと同じ byte か (#719)。読めなければ同じと見なさない。
  def unchanged?(path, original)
    File.binread(path) == original.b
  rescue SystemCallError
    false
  end

  # path と同じ directory に、同じ mode で内容を書き切った一時 file を作り、その path を返す。
  # 名前は固定 (`.<name>.tmp`)。既にあれば (前回の rename 失敗で残した回復用 file かもしれない)
  # 消さずに止める。削除するのは自分が今回作った file だけ (R293-19)。
  def sibling_path(path)
    File.join(File.dirname(path), ".#{File.basename(path)}.tmp")
  end

  def write_sibling(path, content)
    tmp = sibling_path(path)
    if File.exist?(tmp)
      raise Error, "#{tmp} が既にあります (前回の更新内容かもしれません)。中身を確認して片付けてから再実行してください。投稿しません"
    end

    mode = File.stat(path).mode & 0o777
    created = false
    File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, mode) do |f|
      created = true
      f.write(content)
      f.flush
      f.fsync
    end
    tmp
  rescue SystemCallError => e
    File.unlink(tmp) rescue nil if created
    raise Error, "#{path}: 更新内容を保存できません (#{e.class})。投稿しません"
  end

  # ---- worker-update ---------------------------------------------------------

  WORKER_INPUT_KEYS = {
    "branch" => %w[branch], "run-start" => %w[run tab],
    "result" => %w[run entry], "stop" => %w[run role entry],
    "round" => %w[request next], "review" => %w[pr],
    "entry" => %w[role entry], "done" => %w[]
  }.freeze
  WORKER_COMMON_KEYS = %w[schema operation expected_sha256].freeze
  # result と stop は、next を省くと次の入口を保つ (起動の後に足した依頼の入口を、回収で上書きしない。#719)。
  WORKER_OPTIONAL_KEYS = { "run-start" => %w[expected_run], "result" => %w[next], "stop" => %w[next], "round" => %w[review_entry],
                           "entry" => %w[next state] }.freeze
  # 操作ごとの role の値。stop は委譲した worker の停止の記録、entry は handoff などの agent の追記 (#782)。
  # orchestrator の結果は stop に限り、human の役割は agent が名乗らない。
  WORKER_ROLES = { "stop" => %w[worker/codex orchestrator/claude],
                   "entry" => %w[worker/claude worker/codex reviewer/claude reviewer/codex] }.freeze
  # entry の state は open か blocked。review は pr を伴う review、done は done の操作で入れる。
  ENTRY_STATES = %w[open blocked].freeze
  WORKER_INPUT_LIMIT = 64 * 1024

  class WorkerUpdateError < StandardError
    attr_reader :code, :status

    def initialize(code, reason, status = 1)
      super(reason)
      @code = code
      @status = status
    end
  end

  # JSON の重複 key を後勝ちで解釈しない。
  class WorkerInput < Hash
    def []=(key, value)
      raise WorkerUpdateError.new("invalid_input", "JSON の key が重複しています", 2) if key?(key)

      super
    end
  end

  def worker_input(issue)
    raw = $stdin.read(WORKER_INPUT_LIMIT + 1).to_s.force_encoding(Encoding::UTF_8)
    unless raw.bytesize <= WORKER_INPUT_LIMIT && raw.valid_encoding?
      raise WorkerUpdateError.new("invalid_input", "入力は UTF-8 の 64 KiB 以下にしてください", 2)
    end
    data = JSON.parse(raw, object_class: WorkerInput)
    unless data.is_a?(Hash) && data["schema"].is_a?(Integer) && data["schema"] == 1 &&
           WORKER_INPUT_KEYS.key?(data["operation"])
      raise WorkerUpdateError.new("invalid_input", "schema または operation が不正です", 2)
    end
    keys = WORKER_INPUT_KEYS.fetch(data["operation"])
    keys += WORKER_OPTIONAL_KEYS.fetch(data["operation"], []).select { |key| data.key?(key) }
    unless data.keys.sort == (WORKER_COMMON_KEYS + keys).sort &&
           data["expected_sha256"].is_a?(String) && data["expected_sha256"].match?(/\A[0-9a-f]{64}\z/)
      raise WorkerUpdateError.new("invalid_input", "key または expected_sha256 が不正です", 2)
    end
    keys.each do |key|
      value = data[key]
      valid = if key == "pr"
                value.is_a?(Integer) && value.positive?
              elsif !value.is_a?(String)
                false
              else
                case key
                when "run", "expected_run"
                  value.start_with?("/") && !value.match?(/[[:cntrl:]"\\]/)
                when "tab" then value == "##{issue}"
                when "branch"
                  if !value.empty? && !value.match?(/[[:space:][:cntrl:]]/)
                    out, _err, status = Open3.capture3("git", "check-ref-format", "--branch", value)
                    # @{-1} のような履歴参照を branch 名として保存しない。
                    status.success? && out.chomp == value
                  else
                    false
                  end
                when "role" then WORKER_ROLES.fetch(data["operation"]).include?(value)
                when "state" then ENTRY_STATES.include?(value)
                else
                  !value.strip.empty? && !value.delete("\n\t").match?(/[[:cntrl:]]/) &&
                    !value.include?("<!--") && !value.include?("-->") &&
                    worker_body_lines(value, key).none? do |line|
                      line.start_with?("## ") || line.match?(ENTRY_RE) || COPY_LABELS.key?(line.chomp)
                    end
                end
              end
      raise WorkerUpdateError.new("invalid_input", "#{key} の値が不正です", 2) unless valid
    end
    # reviewer が書くのは結果への追記だけ。次の入口と state は worker の書く所 (書き手の表。#782)。
    if data["operation"] == "entry" && data["role"].start_with?("reviewer/") && (data.key?("next") || data.key?("state"))
      raise WorkerUpdateError.new("invalid_input", "reviewer の entry には next と state を渡せません", 2)
    end
    data
  rescue JSON::ParserError
    raise WorkerUpdateError.new("invalid_input", "JSON の object を 1 つ指定してください", 2)
  end

  # publish が節の端を strip してからラベルを読むため、端の行はその形でも検査する。
  def worker_body_lines(value, key)
    lines = value.lines
    edges = value.strip.lines
    lines += [edges.first.to_s.strip, edges.last.to_s.strip] if key == "next"
    lines += [edges.last.to_s.strip] if %w[entry review_entry].include?(key)
    lines
  end

  # 全 key の重複を検査する。値の行の形は、更新対象だけを後で検査する。
  # YAML の再 dump は、対象外の引用符・comment・日時まで変えるため使わない。
  def worker_front_lines(text, path)
    yaml = FRONT_RE.match(text)[1]
    key_nodes(yaml, path)
    root = Psych.parse(yaml).root
    lines = yaml.lines
    seen = {}
    nodes = {}
    root.children.each_slice(2) do |key, value|
      if seen.key?(key.value)
        raise WorkerUpdateError.new("invalid_packet", "frontmatter の key が重複しています")
      end
      seen[key.value] = key.start_line
      nodes[key.value] = [key, value]
    end
    [lines, seen, nodes]
  end

  def worker_rewrite_front(lines, keys, nodes, changes)
    suffixes = {}
    changes.each_key do |name|
      next unless keys.key?(name)

      key, value = nodes.fetch(name)
      line = lines.fetch(key.start_line)
      valid = key.plain && key.start_column.zero? && key.start_line == key.end_line &&
              value.is_a?(Psych::Nodes::Scalar) && value.start_line == key.start_line &&
              value.end_line == key.start_line && key.anchor.nil? && value.anchor.nil? &&
              line.start_with?("#{name}:") && !line.include?("\\")
      unless valid
        raise WorkerUpdateError.new("invalid_packet", "更新対象の key は escape のない行頭の key: value にしてください")
      end
      # AST の値の終端から取るので、引用符の中の # を comment と取り違えない。
      suffixes[name] = line[value.end_column..-1]
    end
    rewritten = lines.each_with_index.map do |line, index|
      key = keys.key(index)
      changes.key?(key) ? (changes[key] && "#{key}: #{changes[key]}#{suffixes.fetch(key)}") : line
    end.compact.join
    changes.each { |key, value| rewritten << "#{key}: #{value}\n" if value && !keys.key?(key) }
    rewritten
  end

  def worker_changes(front, keys, data, secs, at)
    changes = {}
    bodies = {}
    operation = data.fetch("operation")
    allowed = case operation
              when "branch" then !keys.key?("branch")
              when "run-start"
                expected = data.key?("expected_run")
                %w[open blocked].include?(front.state) &&
                  (!expected || front.run == data["expected_run"]) &&
                  (!keys.key?("run") || front.state == "blocked" || expected)
              when "result" then front.state == "open" && front.run == data["run"]
              when "stop"
                front.state == "open" && [front.run, front.last_run].include?(data["run"])
              when "round" then ACTIVE_STATES.include?(front.state)
              when "review" then front.state == "open" && !keys.key?("run")
              # 起動の記録がある間は、その回の結果を result か stop で書く (回収の digest を途中で変えない。#782)。
              # review の間は結果への追記だけを受け、次の入口と state は変えない。review から戻すのは round
              # (依頼に修正 round の項を足す)。
              when "entry"
                ACTIVE_STATES.include?(front.state) && !keys.key?("run") &&
                  (%w[open blocked].include?(front.state) || !(data.key?("state") || data.key?("next")))
              when "done" then ACTIVE_STATES.include?(front.state) && !keys.key?("run")
              end
    raise WorkerUpdateError.new("precondition", "操作の state または起動の記録が前提を満たしません") unless allowed

    case operation
    when "branch"
      changes["branch"] = "'#{data.fetch('branch').gsub("'", "''")}'"
    when "run-start"
      changes.merge!("run" => data.fetch("run").to_json, "tab" => data.fetch("tab").to_json, "last_run" => nil)
      changes["state"] = "open" if front.state == "blocked"
      if front.worker != "codex"
        changes["worker"] = "codex"
        entry = "### #{at.strftime('%Y-%m-%d')} orchestrator/claude\n\n担当を #{front.worker} から codex に変えた (Codex の worker への委譲の起動)"
        bodies["結果"] = worker_append(secs.fetch("結果"), entry)
      end
    when "result", "stop"
      role = operation == "result" ? "worker/codex" : data.fetch("role")
      entry = "### #{at.strftime('%Y-%m-%d')} #{role}\n\n#{data.fetch('entry')}"
      bodies["結果"] = worker_append(secs.fetch("結果"), entry)
      bodies["次の入口"] = "\n#{data.fetch('next')}\n\n" if data.key?("next")
      if operation == "result"
        changes.merge!("last_run" => data.fetch("run").to_json, "run" => nil, "tab" => nil)
      else
        changes["state"] = "blocked"
      end
    when "round"
      bodies["依頼"] = worker_append(secs.fetch("依頼"), data.fetch("request"))
      if data.key?("review_entry")
        entry = "### #{at.strftime('%Y-%m-%d')} reviewer/claude\n\n#{data.fetch('review_entry')}"
        bodies["結果"] = worker_append(secs.fetch("結果"), entry)
      end
      bodies["次の入口"] = "\n#{data.fetch('next')}\n\n"
      changes["state"] = "open" if front.state == "review"
    when "review"
      changes.merge!("pr" => data.fetch("pr").to_s, "state" => "review")
    when "entry"
      entry = "### #{at.strftime('%Y-%m-%d')} #{data.fetch('role')}\n\n#{data.fetch('entry')}"
      bodies["結果"] = worker_append(secs.fetch("結果"), entry)
      bodies["次の入口"] = "\n#{data.fetch('next')}\n\n" if data.key?("next")
      changes["state"] = data.fetch("state") if data.key?("state")
    when "done"
      changes["state"] = "done"
    end
    if !%w[branch run-start].include?(operation) || (operation == "run-start" && (front.state == "blocked" || front.worker != "codex"))
      # 保存は秒の精度なので、publish と同じ秒に書くと updated == published になり、未 publish の印が立たない。
      # pull と同じく、published の次の秒にして updated > published を保つ (#719。pull の分岐の検査を素通りさせない)。
      stamp = at
      stamp = front.published - front.published.subsec + 1 if front.published && stamp.to_i <= front.published.to_i
      changes["updated"] = stamp.iso8601
    end
    [changes, bodies]
  end

  def worker_append(original, addition)
    separator = original.end_with?("\n\n") ? "" : (original.end_with?("\n") ? "\n" : "\n\n")
    original + separator + addition + "\n\n"
  end

  def worker_replace_body(body, replacements)
    current = nil
    body.lines.each_with_object(+"") do |line, result|
      if line.start_with?("## ")
        current = line.chomp.sub(/\A## /, "").rstrip
        result << line
        result << replacements[current] if replacements.key?(current)
      elsif !replacements.key?(current)
        result << line
      end
    end
  end

  def worker_updated_text(original, path, front, data, at)
    secs = sections(front.body)
    unless HEADINGS.all? { |heading| secs.key?(heading) }
      raise WorkerUpdateError.new("invalid_packet", "packet には固定の 3 節が必要です")
    end
    # comment が節の境界を隠す形は更新しない。
    check_comments!(front.body, "本文")
    secs.each_value { |body| check_comments!(body, "packet") }
    lines, keys, nodes = worker_front_lines(original, path)
    changes, bodies = worker_changes(front, keys, data, secs, at)
    rewritten = worker_rewrite_front(lines, keys, nodes, changes)
    body = worker_replace_body(front.body, bodies)
    text = "---\n#{rewritten}---\n#{body}"
    check = parse_text(text, path)
    after_secs = sections(check.body)
    same = Front.members.all? { |key| key == :body || changes.key?(key.to_s) || front[key] == check[key] }
    # parser の strip や YAML の改行処理で、指定した値が別の値になった場合も保存しない。
    same &&= changes.all? do |key, value|
      expected = value && YAML.safe_load(value, permitted_classes: [Time, Date])
      expected = to_time(expected, key, path) if key == "updated"
      check[key.to_sym] == expected
    end
    same &&= secs.all? { |key, value| after_secs[key] == (bodies.key?(key) ? bodies[key] : value) }
    after_lines, after_keys = worker_front_lines(text, path)
    # Front に無い拡張 key と comment も byte 単位で保持する。
    before_rest = lines.each_with_index.reject { |_line, i| changes.key?(keys.key(i)) }.map(&:first)
    after_rest = after_lines.each_with_index.reject { |_line, i| changes.key?(after_keys.key(i)) }.map(&:first)
    same &&= before_rest == after_rest
    raise WorkerUpdateError.new("invalid_packet", "更新対象以外の内容が変わるため保存しません") unless same

    [text, check]
  end

  def worker_check_target(issue)
    check_target!(packet_dir, issue)
  rescue Unsafe
    raise WorkerUpdateError.new("check_rejected", "packet の更新先が check の検査で拒否されました")
  rescue Error, SystemCallError
    raise WorkerUpdateError.new("check_error", "packet の更新先を check で判定できません", 2)
  end

  def worker_update(issue, data)
    path = worker_check_target(issue)
    raise WorkerUpdateError.new("missing_packet", "既存の packet が必要です") unless File.file?(path)

    begin
      original = read_text(path)
      expected = data.fetch("expected_sha256")
      unless Digest::SHA256.hexdigest(original) == expected
        raise WorkerUpdateError.new("digest_mismatch", "packet の digest が一致しません")
      end
      front = parse_text(original, path)
      text, check = worker_updated_text(original, path, front, data, Time.now)
    rescue Error, SystemCallError, ArgumentError
      raise WorkerUpdateError.new("invalid_packet", "packet を既存の規約で読み取り・更新できません")
    end
    raise WorkerUpdateError.new("write_failed", "packet に書き込みできません") unless File.writable?(path)

    tmp = nil
    begin
      if lstat_or_nil(sibling_path(path))
        raise WorkerUpdateError.new("stale_temp", "前回の一時 file が残っています。内容を確認して片付けてください")
      end
      tmp = write_sibling(path, text)
      # 一時 file を書いた間の変更も検出する。check の拒否対象への差し替えも再検査する。
      worker_check_target(issue)
      unless Digest::SHA256.file(path).hexdigest == expected
        raise WorkerUpdateError.new("digest_mismatch", "差し替え直前の packet の digest が一致しません")
      end
      File.rename(tmp, path)
    rescue Error, SystemCallError
      raise WorkerUpdateError.new("write_failed", "packet の更新内容を保存できません")
    ensure
      File.unlink(tmp) if tmp && File.exist?(tmp)
    end
    { "ok" => true, "issue" => issue, "operation" => data.fetch("operation"), "state" => check.state,
      "sha256" => Digest::SHA256.hexdigest(text), "updated_changed" => front.updated != check.updated }
  end

  def worker_update_main(argv)
    if argv == ["--help"] || argv == ["-h"]
      puts usage
      return 0
    end
    unless argv.size == 2 && argv[0].match?(ISSUE_RE) && argv[0].to_i.positive? && argv[1] == "--stdin"
      raise WorkerUpdateError.new("usage", "worker-update <issue> --stdin を指定してください", 2)
    end
    issue = argv[0].to_i
    data = worker_input(issue)
    result = worker_update(issue, data)
    puts JSON.generate(result)
    0
  rescue WorkerUpdateError => e
    puts JSON.generate("ok" => false, "reason_code" => e.code, "reason" => e.message)
    warn "personal-packet: #{e.message}"
    e.status
  rescue StandardError
    puts JSON.generate("ok" => false, "reason_code" => "input_error", "reason" => "入力を処理できません")
    warn "personal-packet: 入力を処理できません"
    2
  end

  # ---- pull ------------------------------------------------------------------

  COPY_MARKER_RE = /\A<!-- agent-packet issue=([1-9]\d*) published=(\S+) -->\n\z/.freeze
  COPY_HEADER_RE = /\A## 📦 packet #([1-9]\d*) — state: (open|blocked|review|done) \/ worker: (claude|codex|human)\n\z/.freeze
  COPY_LABELS = { "**結果 (最新節)**" => "結果", "**次の入口**" => "次の入口" }.freeze
  Copy = Struct.new(:published, :state, :worker, :results, :next_entry)

  def read_issue(verb, issue, repo)
    reader = File.join(File.dirname(File.realpath(__FILE__)), READER_NAME)
    raise Error, "#{READER_NAME} が同じ directory にありません" unless File.executable?(reader)

    args = [reader, "issue", verb, issue.to_s]
    args += ["--repo", repo] if repo
    out, _err, status = Open3.capture3(*args)
    raise Error, "#{READER_NAME} が読み取れませんでした (exit #{status.exitstatus.inspect})" unless status.success?

    data = JSON.parse(out)
    source = verb == "comments" ? "issue_comments" : "issue"
    unless data.is_a?(Hash) && data["safe_reader_version"] == "1" && data["source"] == source &&
           issue_number_matches?(data["number"], issue) && data["repo"].is_a?(String) && data["repo"].match?(REPO_RE) &&
           (repo.nil? || data["repo"].casecmp(repo).zero?)
      raise Error, "#{READER_NAME} の envelope が対象 Issue と一致しません"
    end

    data
  rescue JSON::ParserError
    raise Error, "#{READER_NAME} の JSON が壊れています"
  rescue SystemCallError
    raise Error, "#{READER_NAME} を起動できません"
  end

  # safe-gh keeps argv's decimal number as a string for comments, while `issue view`
  # returns GitHub's integer. Accept either representation without accepting aliases.
  def issue_number_matches?(value, issue)
    value == issue || (value.is_a?(String) && value == issue.to_s)
  end

  # local の comment 案内は保持する。写しは publish が comment を除くため、entry 前に
  # 空白以外があれば不正。見出しと publish と同じ正規化後の本文で重複を判定する。
  def result_entries(text)
    entries = []
    preamble = +""
    current = nil
    text.each_line do |line|
      if line.match?(ENTRY_RE)
        current = [line.rstrip, +line]
        entries << current
      elsif current
        current[1] << line
      else
        preamble << line
      end
    end
    raise Error, "結果は ### YYYY-MM-DD 役割/agent の entry にしてください" unless publishable(preamble, "結果").empty?

    entries
  end

  # self の写しの marker を先頭の行に持つ comment か。日時は読めない写しの新旧判定にも使う。
  def copy_marker(comment, issue)
    return nil unless comment.is_a?(Hash) && comment["author_trust"] == "self"

    body = comment["body"]
    return nil unless body.is_a?(String) && body.valid_encoding?

    mark = COPY_MARKER_RE.match(body.lines.first.to_s)
    mark if mark && mark[1].to_i == issue
  end

  def marker_time(mark)
    at = Time.iso8601(mark[2])
    at if marker(mark[1].to_i, at) == mark[0].chomp
  rescue ArgumentError
    nil
  end

  # 一般コメントや壊れた写しは候補から外す (最新の壊れた写しは caller が exit 2)。本文を診断へ出さない。
  # publisher の envelope を原文のまま検証し、payload 内の行頭 H2 / HTML comment を許さない。
  def published_copy(comment, issue)
    return nil unless comment.is_a?(Hash) && comment["author_trust"] == "self"

    body = comment["body"]
    return nil unless body.is_a?(String) && body.valid_encoding?

    lines = body.lines
    mark = COPY_MARKER_RE.match(lines.shift.to_s)
    return nil unless mark && mark[1].to_i == issue

    at = Time.iso8601(mark[2])
    return nil unless marker(issue, at) == mark[0].chomp
    return nil unless lines.shift == "\n"

    header = COPY_HEADER_RE.match(lines.shift.to_s)
    return nil unless header && header[1].to_i == issue && lines.shift == "\n"

    payload = lines.join
    return nil if payload.include?("<!--") || payload.include?("-->") || lines.any? { |l| l.start_with?("## ") }

    parts = {}
    current = nil
    lines.each do |line|
      label = COPY_LABELS[line.chomp]
      if label
        return nil if parts.key?(label) || (label == "結果" && parts.key?("次の入口"))

        parts[label] = +""
        current = label
      elsif current
        parts[current] << line
      else
        return nil
      end
    end
    return nil if parts.empty? || parts.values.any? { |part| part.strip.empty? }

    results = result_entries(parts.fetch("結果", ""))
    Copy.new(at, header[2], header[3], results, parts.fetch("次の入口", ""))
  rescue ArgumentError, Error
    nil
  end

  # local に未 publish の更新があり、写しにも local の最後の publish より後の更新がある (= 両方で書かれた) か
  # (#412)。一度も publish していない local に写しがあるのも分岐に数える。分岐していなければ、未 publish の
  # local は写しより新しいので local の値を保ち、updated も published より後のまま残る。
  def diverged?(local, latest)
    local.unpublished? && (local.published.nil? || local.published < latest.published)
  end

  def pull_text(path, issue, local, copies, issue_data)
    secs = local ? sections(local.body) : {}
    request = secs["依頼"]
    if request.nil?
      unless issue_data["author_trust"] == "self" && issue_data["body_trust"] == "self" &&
             !issue_data["excluded_body"] && issue_data["body"].is_a?(String)
        raise Error, "Issue 本文が self の data として読めないため依頼を再構成できません"
      end
      # Issue 本文の H2 は packet の境界ではない。内容を捨てず、規約どおり字下げする。
      request = "\n" + issue_data["body"].each_line.map { |line| line.start_with?("## ") ? "    #{line}" : line }.join + "\n\n"
    end

    result = secs.fetch("結果", "").dup
    known = result_entries(result)
    copies.each do |copy|
      copy.results.each do |heading, entry|
        normalized = publishable(entry, "結果 entry")
        next if known.any? { |known_heading, known_entry| known_heading == heading &&
          publishable(known_entry, "結果 entry") == normalized }

        result << "\n" until result.empty? || result.end_with?("\n\n")
        result << entry
        known << [heading, entry]
      end
    end
    latest = copies.last
    if local && diverged?(local, latest)
      raise Error, "local に未 publish の更新があり、Issue の写しにも local の最後の publish より後の更新があります " \
                   "(分岐)。上書きせずに止めました。local を先に publish するか、local を退避してから pull するかを決めてください"
    end
    newer = !local || !local.published || latest.published > local.published
    following = newer ? latest.next_entry : secs.fetch("次の入口", "")
    published_at = newer ? latest.published : local.published
    updated_at = local ? [local.updated, latest.published].max : latest.published
    # 未 publish の local は、保存する秒の精度 (iso8601 は小数秒を落とす) に丸めたあとも updated > published を
    # 保つ。保たないと未 publish の印が消え、次の pull の分岐の検査を素通りする (#412)。
    if local && local.unpublished? && updated_at.to_i <= published_at.to_i
      updated_at = published_at - published_at.subsec + 1
    end
    data = {
      "issue" => issue,
      "title" => local ? local.title : required_string(issue_data, "title", "Issue"),
      "state" => newer ? latest.state : local.state,
      "worker" => newer ? latest.worker : local.worker,
      "updated" => updated_at.iso8601,
      "published" => published_at.iso8601
    }
    data["branch"] = local.branch if local && local.branch
    data["pr"] = local.pr if local && local.pr
    # 起動の記録と最後の run dir は local だけの情報 (写しに載らない)。写しから再構成しても消さない (#315 / #325)。
    data["run"] = local.run if local && local.run
    data["tab"] = local.tab if local && local.tab
    data["last_run"] = local.last_run if local && local.last_run
    contents = { "依頼" => request, "結果" => result, "次の入口" => following }
    text = YAML.dump(data) + "---\n\n" + HEADINGS.map do |name|
      content = contents.fetch(name)
      "## #{name}\n#{content}#{content.end_with?("\n") ? '' : "\n"}"
    end.join
    check = parse_text(text, path)
    sections(check.body)
    text
  end

  def pull(dir, issue, repo:, dry_run:)
    # 更新先の検査 (#386。symlink / tracked の packet dir / file は更新しない)。--dry-run でも止める
    check_target!(dir, issue)
    path = File.join(dir, "#{issue}.md")
    original = File.exist?(path) ? read_text(path) : nil
    local = original && parse_text(original, path)
    envelope = read_issue("comments", issue, repo)
    raise Error, "#{READER_NAME} の comments が配列ではありません" unless envelope["comments"].is_a?(Array)

    parsed = envelope["comments"].map do |comment|
      mark = copy_marker(comment, issue)
      [mark, mark && marker_time(mark), published_copy(comment, issue)]
    end
    # marker を持つ self の写しを形が読めずに捨てたら、その件数を出す (本文は出さない。#428)。
    dropped = parsed.count { |mark, _, copy| mark && copy.nil? }
    warn "personal-packet: 写しの形が読めないため、#{dropped} 件の写しを採用しませんでした" if dropped.positive?
    copies = parsed.map(&:last).compact.sort_by(&:published)
    raise NoCopy if copies.empty?

    latest = copies.last.published
    unreadable = parsed.select { |mark, at, copy| mark && copy.nil? && (at.nil? || at >= latest) }
    unless unreadable.empty?
      dates = unreadable.map { |mark, _, _| mark[2].inspect }.uniq.join(", ")
      raise Error, "最新の写しを読めません (読めない写しの marker 日時: #{dates}、" \
                   "採用できる最新の写しの日時: #{latest.iso8601})。Issue コメントを確認してください"
    end

    need_issue = !local || !sections(local.body).key?("依頼")
    issue_data = need_issue ? read_issue("view", issue, envelope["repo"]) : nil
    text = pull_text(path, issue, local, copies, issue_data)
    if dry_run
      $stdout.print text
      return
    end

    raise Error, "#{path}: 書き込みできません" if local && !File.writable?(path)

    Dir.mkdir(dir) unless Dir.exist?(dir)
    tmp = nil
    begin
      if local
        tmp = write_sibling(path, text)
        # Issue を読む間に足された依頼や結果を、読む前の内容で上書きしない (#719)。一時 file がある間、
        # worker-update と publish は書かないので、確かめてから差し替えるまでの間は変わらない。
        raise Error, "#{path}: 読んだ後に packet が変わりました。書きません。もう一度実行してください" unless unchanged?(path, original)
        File.rename(tmp, path)
      else
        # 内容を書き切ってから link する。存在確認後に別の書き手が作った packet も上書きしない。
        Tempfile.create([".#{issue}-", ".tmp"], dir) do |file|
          file.write(text)
          file.flush
          file.fsync
          File.link(file.path, path)
        end
      end
    ensure
      File.unlink(tmp) if tmp && File.exist?(tmp)
    end
    puts "pulled: issue ##{issue}"
  end

  # ---- CLI -------------------------------------------------------------------

  def usage
    <<~USAGE
      usage: personal-packet dir
             personal-packet list [--json] [--all]
             personal-packet check <issue>
             personal-packet worker-update <issue> --stdin
             personal-packet publish <issue> [--repo OWNER/REPO] [--dry-run] [--accept-warnings <digest>]
             personal-packet pull <issue> [--repo OWNER/REPO] [--dry-run]

      作業単位 (Issue) ごとの packet .agent-packets/<issue>.md を扱う (docs/agent-packets.md)。
      worker-update は JSON (schema: 1、operation、expected_sha256、操作の値) を stdin から読む。
      operation: branch / run-start / result / stop / round / review / entry / done。詳細は docs/agent-packets.md。
      check は packet を書く前の更新先の検査 (exit 0 で path を出す / 1 = 拒否 / 2 = 判定できない)。
      publish は同じ directory の personal-public-safety-gate --stdin が exit 0 のときだけ投稿する。gate が
      警告を出したら投稿せず exit 1 (人が --dry-run で確かめてから、その回の digest を --accept-warnings に渡して投稿する)。
      publish / pull は --repo が無く env の GH_REPO があれば exit 2 で止まる (GH_REPO を外すか --repo を付ける)。
    USAGE
  end

  def main(argv)
    if %w[-h --help].include?(argv[0])
      $stdout.print usage
      return 0
    end
    if argv.empty?
      warn usage
      return 2
    end

    cmd, *rest = argv
    case cmd
    when "dir"
      raise Error, "dir は引数を取りません" unless rest.empty?

      puts packet_dir
      0
    when "list"
      json = false
      all = false
      rest.each do |a|
        case a
        when "--json" then json = true
        when "--all" then all = true
        else raise Error, "unknown option: #{a}"
        end
      end
      packets, broken = list(packet_dir, all: all)
      if json
        # 消費者は resume skill (機械)。pretty は 2.6 の json が空配列を "[\n\n]" にするので使わない。
        puts JSON.generate(packets.map(&:to_h))
      else
        $stdout.print render_list(packets)
      end
      broken.each { |msg| warn "personal-packet: warning: #{msg}" }
      broken.empty? ? 0 : 1
    when "worker-update"
      worker_update_main(rest)
    when "check"
      issue = nil
      rest.each do |a|
        raise Error, "unknown option: #{a}" if a.start_with?("-")
        raise Error, "issue は 1 つだけ指定してください" if issue

        issue = a
      end
      raise Error, "issue 番号 (数字) を指定してください" unless issue&.match?(ISSUE_RE)
      raise Error, "issue 番号は正の整数にしてください" unless issue.to_i.positive?

      begin
        puts check_target!(packet_dir, issue.to_i)
      rescue Unsafe => e
        warn "personal-packet: refused: #{e.message}"
        return 1
      end
      0
    when "publish", "pull"
      issue = nil
      repo = nil
      dry_run = false
      accept_digest = nil
      i = 0
      while i < rest.size
        a = rest[i]
        case a
        when "--dry-run" then dry_run = true
        when "--accept-warnings"
          raise Error, "--accept-warnings は publish だけの option です" unless cmd == "publish"
          raise Error, "--accept-warnings は 1 回だけ指定してください" if accept_digest

          accept_digest = rest[i + 1]
          unless accept_digest&.match?(DIGEST_RE)
            raise Error, "--accept-warnings には、警告を確かめた回の digest (64 字の小文字の 16 進) を渡してください"
          end

          i += 1
        when "--repo"
          repo = rest[i + 1]
          raise Error, "--repo は OWNER/REPO 形式で指定してください" unless repo&.match?(REPO_RE) && !repo.start_with?("-")

          i += 1
        else
          raise Error, "unknown option: #{a}" if a.start_with?("-")
          raise Error, "issue は 1 つだけ指定してください" if issue

          issue = a
        end
        i += 1
      end
      raise Error, "issue 番号 (数字) を指定してください" unless issue&.match?(ISSUE_RE)
      # --repo が無いと、publish の `gh issue comment` は env の GH_REPO の repo を見るのに、reader (safe-gh) は
      # `gh repo view` で current の directory の repo を見る (gh 2.102.0 で実測)。投稿先と読み先が分かれるので、
      # GH_REPO があれば検査・gate・gh・reader のどれよりも先に止める (--dry-run も同じ。#528)。--repo は gh と
      # reader の両方に渡り、gh の flag は GH_REPO より優先されるので止めない。
      if repo.nil? && !ENV.fetch("GH_REPO", "").empty?
        raise Error, "env の GH_REPO があり --repo がありません (publish の投稿先と pull の読み先が別の repo になりえます)。" \
                     "GH_REPO を外すか、--repo OWNER/REPO を付けて再実行してください"
      end

      if cmd == "pull"
        raise Error, "issue 番号は正の整数にしてください" unless issue.to_i.positive?

        pull(packet_dir, issue.to_i, repo: repo, dry_run: dry_run)
      else
        publish(packet_dir, issue, repo: repo, dry_run: dry_run, accept_digest: accept_digest)
      end
      0
    else
      raise Error, "unknown command: #{cmd}"
    end
  rescue NoCopy
    warn "personal-packet: 写しがありません (self author と有効な marker / 書式を持つコメントが必要です)"
    1
  rescue Rejected
    warn "personal-packet: #{GATE_NAME} が止めました。投稿しません"
    1
  rescue Warned => e
    if e.mismatch
      warn "personal-packet: --accept-warnings の digest が今の本文と違います (確かめた後に本文が変わりました)。" \
           "投稿しません。--dry-run で今の本文と警告を人に見せ直してください"
    else
      warn "personal-packet: #{GATE_NAME} が警告を出しました。投稿しません。--dry-run で本文と警告を人に見せ、" \
           "意図した内容だと確かめたら、その回の digest を --accept-warnings に渡して再実行してください"
    end
    warn "personal-packet: 警告を受け入れるときの digest: #{e.digest}"
    1
  rescue Error => e
    warn "personal-packet: error: #{e.message}"
    warn usage if e.message.start_with?("unknown ")
    2
  rescue StandardError => e
    # 想定外も入力・構成エラーの exit 2 に倒す (fail-closed)。内容を含みうる message は出さず class 名のみ。
    warn "personal-packet: unexpected error (#{e.class})"
    2
  end
end

exit Packet.main(ARGV) if $PROGRAM_NAME == __FILE__
