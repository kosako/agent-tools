#!/usr/bin/env ruby
# frozen_string_literal: true

# public-safety-gate: 公開する内容を公開の前に検査する gate。pre-commit stage (引数ゼロ) では
# staged diff の追加行を scan し、public repo に入れてはならないもの (secret / 実 home path /
# 個人用 local file) を commit 前に block する。commit-msg stage (`--commit-msg`) と、投稿・push の
# 前の `--stdin` も同じ pattern で検査する (下記)。6 つの skill / instruction が繰り返し宣言してきた
# 「commit 前 public safety check」の機械判定可能な部分を決定的実行に出したもの (#202)。
#
# 正本: docs/git-hook-gates.md。#200 §4.1。
#
# 強度ラベル (偽らない): 通常経路 (git commit) に対する best-effort guardrail。
# `--no-verify` / hooksPath 差し替え / 別 client、`git commit` 以外で作る commit (競合の無い自動の merge (pull を含む)・rebase・cherry-pick・revert) で迂回できる
# (pre-commit が走らないので差分の検査を通らない。自動の merge では commit-msg の message の検査は走る。#414)。検出も列挙依存の
# regex なので網羅ではない (「秘密は書かない」判断そのものは人間 / skill の領分)。
# 公開する内容の検査は、差分は pre-commit (引数ゼロ)、commit message は commit-msg (`--commit-msg`)、
# Issue / PR / コメントの題名と本文は投稿の前の `--stdin`、push で公開される内容は push の前の `--stdin` で
# 行う (push の前は hook ではなく手順の側で、pre-push の stage には gate を置かない)。CI には置かない (push
# した時点で public なので、公開前の確認にならない。#413)。
#
# 検出クラス:
# - definite (exit 1 で block): private key block / 既知 token 形 / 実 HOME path の
#   literal 混入 / 個人用 local file (*.local / *.local.md / .agent-packets/ と .agent-session-progress/ 配下) の
#   staged 追加 / local pattern file の追加パターン一致
# - suspicious (警告のみ・block しない): 汎用 credential 代入ヒューリスティック。
#   「疑わしいだけの finding は block でなく明示確認に落とす」(#200 §4.1) の実装。
# 誤検知の escape: 該当行に `public-safety: allow` を含める (レビュー済みの明示)。効くのは pre-commit mode と commit-msg mode
# だけで、stdin mode では効かせない (公開する本文は worker の結果や監査の結果など、外から来た文を含みうるため。#1009)。
#
# 秘匿出力規律: finding の値そのものは出力しない (file:line と種別のみ)。
#
# 私物パターン (planning tool の domain 等、public repo に書けないもの) は tracked な
# 本体に持たず、untracked の local pattern file から読む:
#   ~/.config/agent-tools/public-safety-patterns.local (1 行 1 Ruby regex、# コメント可)
# 不在 (lstat が ENOENT) は「追加パターンなし」として扱う (設計上 optional)。在るのに使えない
# (stat できない・symlink の先が無い・regular file でない・読めない) と、parse できない regex は
# exit 2 で止める (私物パターンが黙って外れた状態で通さない。#430)。
#
# 副作用ゼロ・network なし。読むのは `git diff --cached` / staged file 一覧 /
# local pattern file のみ。diff は `--text --no-textconv` で取るので、binary とみなす file の中身も見て、
# textconv の変換 command は起動しない (#414)。
#
# stdin mode (`--stdin`): 引数ゼロの pre-commit mode と同じ pattern で stdin の text を
# 行単位に scan する (git には触らない。path 判定は対象外。例外の印は効かせない。#1009)。公開する text を公開の前に通す検査口で、
# Issue / PR / コメントの題名と本文を投稿する前と、push で公開される内容 (累積差分・各 commit の差分と
# message・branch 名・その push で作る PR の題名と本文) を push する前に使う (#413、docs/git-hook-gates.md)。
# packet の public 写しを Issue コメントへ投稿する前もここを通す (#253、docs/agent-packets.md)。exit 契約は同じ。
# path mode (`--paths`): stdin の NUL 区切り path を staged mode と同じ local-only の名前規則で
# 検査する。内容の pattern は見ない。公開する履歴の各 commit が作った path を push 前に通す (#845)。
#
# commit-msg mode (`--commit-msg <file>`): commit-msg stage の dispatcher から呼ばれ、commit message の
# file を同じ pattern で scan する (#413)。comment 行 (`#` 始まり) や scissors 行より後 (`git commit -v` の差分) も
# 除かずに file 全体を見る。commit に残る行は cleanup の mode (`-m` / `-F` の既定の whitespace、`--cleanup=verbatim`
# などでは `#` 行も残る) で変わり、CLI の `--cleanup` は hook から確かめられないため (過検出の側に倒す)。
# exit 契約は同じ。

# C locale (LC_ALL=C や LANG の未設定) でも、読む text (stdin・file・git や gh の出力) を UTF-8 として扱う (#432)。
# 既定の external encoding が US-ASCII のままだと、日本語を含む値への正規表現や連結が例外で落ちる。
# scripts/lib/cli.rb (#418) と同じ固定。ENV と ARGV の encoding は変わらない。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module PublicSafetyGate
  VERSION = "1"

  ALLOW_PRAGMA = "public-safety: allow"

  LOCAL_PATTERNS_PATH = File.join(ENV["HOME"].to_s, ".config", "agent-tools",
                                  "public-safety-patterns.local")

  # token の前後の境界 (#1032)。どの形式も使える文字は ASCII だけなので、ASCII の英数字が続くかで見る。正規表現の `\b` は
  # Unicode の文字も単語の文字とみなすので使わない。
  # BEFORE は、長い英数字の列の途中に接頭辞と同じ並びがあるだけの行を外す。AFTER は、長さの決まった形式にだけ付け、
  # 決まった長さより長い列を外す。長さの下限だけの形式は、下限に届けば検出するので、後ろの境界を持たない。
  BEFORE = /(?<![A-Za-z0-9])/.freeze
  AFTER = /(?![A-Za-z0-9])/.freeze

  # 既知の token 形。誤検知が実質出ない精度の高いものだけを definite に置く。
  # 汎用の「それっぽい代入」は SUSPICIOUS_PATTERN (警告どまり) 側。
  DEFINITE_PATTERNS = {
    # PGP の armor は `PRIVATE KEY BLOCK` (#430)。
    "private-key-block" => /-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----/,
    "github-token" => /#{BEFORE}(?:(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{36}#{AFTER}|github_pat_[A-Za-z0-9_]{22,})/,
    "aws-access-key" => /#{BEFORE}AKIA[0-9A-Z]{16}#{AFTER}/,
    "slack-token" => /#{BEFORE}xox[baprs]-[0-9A-Za-z-]{10,}/,
    "anthropic-key" => /#{BEFORE}sk-ant-[A-Za-z0-9_-]{20,}/,
    # OpenAI は project / service account / admin の接頭辞と、旧形式 (sk- + 英数字 48 文字) (#430)。
    "openai-key" => /#{BEFORE}sk-(?:proj|svcacct|admin)-[A-Za-z0-9_-]{20,}/,
    "openai-key-legacy" => /#{BEFORE}sk-[A-Za-z0-9]{48}#{AFTER}/,
    "stripe-key" => /#{BEFORE}sk_(?:live|test)_[A-Za-z0-9]{16,}/,
  }.freeze

  # 「credential らしき代入」ヒューリスティック。過検出しうるので suspicious (警告のみ)。
  SUSPICIOUS_PATTERN =
    /(?:password|passwd|secret|api[_-]?key|token)["']?\s*[:=]\s*["'][^"'\s]{8,}["']/i

  # ユーザー正本・個人メモの命名規約 (このリポジトリ群のローカル慣行)。
  # .gitignore が第一防衛だが、`git add -f` の事故をここで止める。
  # `.agent-packets/` (作業単位の packet、docs/agent-packets.md) は global gitignore が
  # 第一防衛で、未設定の repo での `git add -A` をここで止める。
  # session の自己申告も local-only として同じ検査で止める (#682)。
  LOCAL_ONLY_FILE = %r{(?:\.local|\.local\.md)\z|(?:\A|/)\.agent-(?:packets|session-progress)/}

  Finding = Struct.new(:file, :line, :name, :severity)

  module_function

  # 個人 home directory の親 (この下 1 段が個人名になる)。regex は実行時に組む
  # (静的 literal だと check-injection の absolute-path 検査自身にかかるため)。
  HOME_PARENTS = %w[Users home].freeze

  # 実 home path の literal 混入だけを見る (汎用の例示 path は文書として正当)。
  # HOME が個人 home の形をしていないとき (CI 等) は対象外。
  def home_needle
    home = ENV["HOME"].to_s
    home if home.match?(%r{\A/(?:#{HOME_PARENTS.join('|')})/[^/]+})
  end

  # 不在だけを「追加パターンなし」にする。stat できない (親 dir が検索不可など)・symlink の先が無い・
  # regular file でないときは、私物パターンが外れたまま通さず exit 2 にする (#430)。
  def load_local_patterns(path)
    begin
      stat = File.lstat(path)
    rescue Errno::ENOENT
      return []
    rescue SystemCallError => e
      raise ArgumentError, "#{path}: local pattern file を stat できません (#{e.class})"
    end
    if stat.symlink?
      begin
        stat = File.stat(path)
      rescue SystemCallError => e
        raise ArgumentError, "#{path}: local pattern file の symlink の先を読めません (#{e.class})"
      end
    end
    raise ArgumentError, "#{path}: local pattern file が regular file ではありません" unless stat.file?

    patterns = []
    File.readlines(path).each_with_index do |raw, i|
      line = raw.chomp.strip
      next if line.empty? || line.start_with?("#")

      begin
        patterns << [format("local-pattern:%d", i + 1), Regexp.new(line)]
      rescue RegexpError
        # RegexpError#message は regex 本文を含む。private パターン置き場の内容を
        # 出力しない契約 (H206-03) のため、位置情報だけを出す。
        raise ArgumentError, "#{path}:#{i + 1}: invalid regex (パターン内容は表示しません)"
      end
    end
    patterns
  end

  # allow_pragma が false なら、例外の印のある行も他の行と同じく検査する (stdin mode。#1009)。
  def scan_line(content, extra_patterns, home, allow_pragma: true)
    return [] if allow_pragma && content.include?(ALLOW_PRAGMA)

    names = []
    DEFINITE_PATTERNS.each { |name, re| names << [name, :definite] if content.match?(re) }
    extra_patterns.each { |name, re| names << [name, :definite] if content.match?(re) }
    names << ["home-path", :definite] if home && content.include?(home)
    names << ["credential-assignment", :suspicious] if content.match?(SUSPICIOUS_PATTERN)
    names
  end

  # git の quoted path ("b/na\tme" 形式) を復号する。quote されていなければそのまま。
  def unquote_path(target)
    return target unless target.start_with?('"') && target.end_with?('"') && target.size >= 2

    target[1..-2].gsub(/\\(?:[abfnrtv\\"]|\d{1,3})/) do |esc|
      body = esc[1..-1]
      case body
      when "\\" then "\\"
      when '"' then '"'
      when "n" then "\n"
      when "t" then "\t"
      when "a" then "\a"
      when "b" then "\b"
      when "f" then "\f"
      when "r" then "\r"
      when "v" then "\v"
      else body.to_i(8).chr
      end
    end
  end

  # unified diff の追加行を (file, 新 line 番号, 内容) で走査する。
  # hunk 内の行 (+ / - / 空白 / "\" 始まり) を先に処理し、ヘッダー解釈 (--- / +++) は
  # hunk 外に限定する。追加行の内容が "++ " で始まると "+++ " に見えるため (H206-01)。
  def scan_diff(diff_text, extra_patterns, home)
    findings = []
    file = nil
    lineno = nil
    in_hunk = false
    expect_new_path = false
    diff_text.each_line do |raw|
      line = raw.chomp
      if in_hunk
        case line[0]
        when "+"
          if file && lineno
            scan_line(line[1..-1].to_s, extra_patterns, home).each do |name, severity|
              findings << Finding.new(file, lineno, name, severity)
            end
            lineno += 1
          end
          next
        when "-", "\\" then next
        when " ", nil
          lineno += 1 if lineno
          next
        end
        in_hunk = false # hunk の終端 (次の header 類) — fall through して header を解釈する
      end
      if line.start_with?("diff --git ")
        file = nil
        lineno = nil
        expect_new_path = false
      elsif line.start_with?("--- ")
        expect_new_path = true
      elsif expect_new_path && line.start_with?("+++ ")
        target = unquote_path(line[4..-1])
        file = target == "/dev/null" ? nil : target.sub(%r{\Ab/}, "")
        expect_new_path = false
      elsif (m = /\A@@ -[^ ]+ \+(\d+)/.match(line))
        lineno = Integer(m[1])
        in_hunk = true
      end
    end
    findings
  end

  def staged_local_only_files(added_paths)
    added_paths.select { |p| p.match?(LOCAL_ONLY_FILE) }
  end

  # 出力形式を pin した diff 用の共通 flag (parser の前提を git 設定から独立させる)。
  # --no-color / --no-ext-diff: scan_diff は行頭の `+` と hunk header を読むので、`color.ui=always` や
  # `diff.external` の設定下では pin が無いと検出が黙って効かなくなる (test で固定。#430)。
  # --text / --no-textconv: binary とみなす file (`-diff` / `binary` 属性、NUL を含む内容) も中身の追加行として出し、
  # textconv の変換 command を起動せずに元の内容を見る (#414)。
  GIT_DIFF_PIN = %w[git -c diff.noprefix=false -c diff.mnemonicprefix=false
                    -c core.quotepath=true diff --cached --no-color --no-ext-diff --text --no-textconv].freeze

  def git_read(argv)
    out = IO.popen(argv, &:read)
    raise ArgumentError, "#{argv.join(' ')} failed" unless $?.success?

    # 非 UTF-8 の混入 (binary 混じりの text 等) で regex が例外にならないよう scrub する
    # (#149 と同じ方式)。判定用のみで書き込み経路はない。
    out.force_encoding(Encoding::UTF_8)
    out.valid_encoding? ? out : out.scrub("�")
  end

  # stdin の text を行単位に scan する (path 判定は無い)。
  def scan_text(text, extra_patterns, home, label = "stdin", allow_pragma: true)
    findings = []
    text.each_line.with_index(1) do |raw, lineno|
      scan_line(raw.chomp, extra_patterns, home, allow_pragma: allow_pragma).each do |name, severity|
        findings << Finding.new(label, lineno, name, severity)
      end
    end
    findings
  end

  def commit_msg_findings(path, extra)
    raise ArgumentError, "commit message の file を読めません" unless File.file?(path)

    text = File.read(path).force_encoding(Encoding::UTF_8)
    text = text.scrub("�") unless text.valid_encoding?
    scan_text(text, extra, home_needle, "commit-msg")
  end

  def staged_findings(extra)
    diff = git_read(GIT_DIFF_PIN)
    # rename / copy でも新 path を検査対象にする (A のみだと git mv で素通り。H206-06)。
    added = git_read(GIT_DIFF_PIN + %w[--name-only --diff-filter=ACR -z]).split("\0")

    findings = scan_diff(diff, extra, home_needle)
    staged_local_only_files(added).each do |path|
      findings << Finding.new(path, 0, "local-only-file", :definite)
    end
    findings
  end

  def stdin_findings(extra)
    text = $stdin.read.to_s.force_encoding(Encoding::UTF_8)
    scan_text(text.valid_encoding? ? text : text.scrub("�"), extra, home_needle, allow_pragma: false)
  end

  def path_findings
    paths = $stdin.binmode.read.split("\0").map do |path|
      text = path.force_encoding(Encoding::UTF_8)
      text.valid_encoding? ? text : text.scrub("�")
    end
    staged_local_only_files(paths).map { |path| Finding.new(path, 0, "local-only-file", :definite) }
  end

  # 診断は $stderr へ直接書く。Kernel#warn は、Ruby の警告を止める設定 (-W0) の環境では何も出さない。警告の行は、呼び出し側が
  # 公開を止めるかを決めるのに読む出力なので、設定で消えてはいけない (#1046)。
  def diag(line)
    $stderr.puts(line)
  end

  # 判定と診断の共通部。retry_hint は mode ごとの再実行手順の文言。
  def report(findings, retry_hint, paths: false, pragma: true)
    blocked = findings.select { |f| f.severity == :definite }
    warned = findings.select { |f| f.severity == :suspicious }

    warned.each do |f|
      diag "public-safety-gate: warning: #{f.file}:#{f.line}: [#{f.name}] " \
           "credential らしき代入があります。意図した内容か確認してください (block はしません)。"
    end
    unless blocked.empty?
      blocked.each do |f|
        diag "public-safety-gate: blocked: #{f.file}:#{f.line}: [#{f.name}]"
      end
      if paths
        diag "public-safety-gate: #{blocked.size} finding(s)。file 名を直して#{retry_hint}。"
      elsif !pragma
        diag "public-safety-gate: #{blocked.size} finding(s)。値は表示しません。該当行を直して#{retry_hint} " \
             "(公開する本文では `#{ALLOW_PRAGMA}` は効きません)。"
      else
        diag "public-safety-gate: #{blocked.size} finding(s)。値は表示しません。該当行を直すか、" \
             "レビュー済みの誤検知なら該当行に `#{ALLOW_PRAGMA}` を書いて#{retry_hint}。"
      end
      return 1
    end
    0
  end

  def run(argv)
    # 未知の引数で黙って staged mode に倒さない (dispatcher は pre-commit に引数を渡さない)。
    # 引数の判定は local pattern の読み込みより前に置く (壊れた regex があっても usage を出す)。
    unless [[], ["--stdin"], ["--paths"]].include?(argv) || (argv.size == 2 && argv[0] == "--commit-msg")
      diag "usage: personal-public-safety-gate [--stdin | --paths | --commit-msg <file>]"
      return 2
    end

    return report(path_findings, "再実行してください", paths: true) if argv == ["--paths"]

    extra = load_local_patterns(LOCAL_PATTERNS_PATH)
    if argv.empty?
      report(staged_findings(extra), "再 commit してください")
    elsif argv[0] == "--commit-msg"
      report(commit_msg_findings(argv[1], extra), "commit message を直して再 commit してください")
    else
      report(stdin_findings(extra), "再実行してください", pragma: false)
    end
  rescue ArgumentError => e
    diag "public-safety-gate: error: #{e.message}"
    2
  rescue StandardError => e
    # 想定外も入力・構成エラーの exit 2 に倒す (fail-closed)。内容を含みうる message は
    # 出さず class 名のみ。
    diag "public-safety-gate: unexpected error (#{e.class})"
    2
  end
end

exit PublicSafetyGate.run(ARGV) if $PROGRAM_NAME == __FILE__
