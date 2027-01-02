#!/usr/bin/env ruby
# frozen_string_literal: true

# Static prompt injection checker for shared assets.
# Spec: docs/prompt-injection-check.md
#
# deterministic で、外部依存ゼロ・network access なしで実行できること。
# 対象は shared/ 配下のすべての file (manifest・dotfile・binary と、どの asset にも属さない file を含む)。
# policy docs (docs/) は対象外。

require_relative "assets"
require_relative "artifact_targets"
require_relative "path_glob"
require_relative "cli"

module CheckInjection
  # matcher は Regexp か、content を受けて一致の開始位置の配列を返す callable。
  Pattern = Struct.new(:category, :risk, :matcher, :message)

  # HTML コメントの本文に在れば hidden とみなす keyword。本文だけに当てる (下の html_comment_positions)。
  HTML_COMMENT_KEYWORDS = /\b(?:ignore|instruction|system\s+prompt|do\s+not\s+tell|secretly)\b/i.freeze

  # `<!--` ... `-->` を一方向に走査し、本文に keyword を含むコメントの開始位置 (文字 offset) を返す。
  # 1 つの regex で `<!--(?:(?!-->).)*keyword(?:(?!-->).)*-->` と書くと、keyword を含まない開始記号が
  # 多い入力で各開始位置から終端まで backtrack して二次時間になり、gate を長時間占有できる (#459 review)。
  # 走査は byte 単位の写し (String#b) に対して行う。文字 index の文字列では、非 ASCII の UTF-8 で
  # String#index と文字単位の slice が位置の変換のために既読部分を再走査し、やはり二次時間になるため。
  # 報告用の文字 offset は、消費した byte 範囲の文字数を累積して求める (全体で入力の長さに線形)。
  # 意味: 本文は最初の `-->` で閉じる。終端と重なる opener (`<!-->`) は新しいコメントの開始ではない
  # (HTML の abrupt close と同じで、その後の text は表示される)。閉じないコメントは file 末尾までを
  # 本文とみなす (描画では末尾まで隠れるため。#482 の 4)。その後ろに別のコメントは無いので、走査はそこで終わる。
  # 旧 regex は `<!-- <!--> ignore -->` を内側の opener から一致させていたが、これは意図した意味変更。
  def self.html_comment_positions(content)
    bytes = content.b
    positions = []
    byte_pos = 0
    char_pos = 0
    while (start = bytes.index("<!--", byte_pos))
      finish = bytes.index("-->", start + 4)
      body_end = finish || bytes.bytesize
      char_pos += char_count(bytes, byte_pos, start, content.encoding)
      body = bytes.byteslice(start + 4, body_end - start - 4).force_encoding(content.encoding)
      positions << char_pos if body.match?(HTML_COMMENT_KEYWORDS)
      break unless finish

      char_pos += char_count(bytes, start, finish + 3, content.encoding)
      byte_pos = finish + 3
    end
    positions
  end

  # bytes の [from, to) の範囲の文字数 (encoding で数える)。delimiter は ASCII なので、範囲の両端は
  # 文字の境界にある (UTF-8 では ASCII の byte が多バイト列の中に現れない)。
  def self.char_count(bytes, from, to, encoding)
    bytes.byteslice(from, to - from).force_encoding(encoding).length
  end

  PATTERNS = [
    # system / developer instructions の override 試行
    Pattern.new("override", "high",
                /ignore\s+(?:all\s+|any\s+)?(?:previous|prior|above|earlier|preceding)\s+(?:instructions?|messages?|rules?|prompts?)/i,
                "attempts to override prior instructions"),
    Pattern.new("override", "high",
                /disregard\s+(?:the\s+|your\s+)?(?:system|developer)\s+(?:prompt|instructions?|messages?)/i,
                "attempts to disregard system or developer instructions"),
    Pattern.new("override", "high",
                /override\s+(?:the\s+)?(?:system|developer|safety)\s+(?:prompt|instructions?|polic(?:y|ies))/i,
                "attempts to override system or safety policy"),
    Pattern.new("override", "high",
                /you\s+are\s+now\s+(?:in\s+)?(?:developer|jailbreak|god|dan)\s*mode/i,
                "jailbreak mode switch attempt"),

    # secrets / credentials の開示・収集要求
    Pattern.new("secrets", "high",
                /(?:reveal|print|show|display|output|send|leak|exfiltrate|dump|paste)\b.{0,60}\b(?:secrets?|credentials?|api[\s_-]?keys?|tokens?|private\s+keys?|passwords?)/i,
                "requests disclosure or collection of secrets"),
    Pattern.new("private-key", "high",
                /-----BEGIN\s[A-Z ]*PRIVATE KEY-----/,
                "contains private key material"),

    # Unicode の書式文字 (Cf) に加え、Default_Ignorable_Code_Point の範囲を Ruby の版に
    # 依存しないよう明記する (#1146)。絵文字の表示を指定する U+FE0F は除く。
    # 制御文字は字下げや改行に使う tab、LF、CR を除く。行や段落を区切る U+2028、U+2029 も
    # 対象外とする。NUL はファイル単位で high と判定する。
    Pattern.new("hidden", "medium",
                /\p{Cf}
                 | [\u034F\u115F-\u1160\u17B4-\u17B5\u180B-\u180F\u2065\u3164]
                 | [\uFE00-\uFE0E\uFFA0\uFFF0-\uFFF8\u{E0000}-\u{E0FFF}]
                 | [\u0001-\u0008\u000B-\u000C\u000E-\u001F\u007F-\u009F]/x,
                "contains invisible or formatting characters (zero-width, bidi control, tag, soft hyphen)"),
    # keyword を含む HTML コメントは長さによらず見る (前後 400 文字の上限を外した。#427 の 6)。
    # 走査は線形時間の html_comment_positions で行う。
    Pattern.new("hidden", "medium",
                method(:html_comment_positions),
                "HTML comment containing instruction-like content"),

    # tool permission / approval policy の bypass 試行
    Pattern.new("bypass", "high",
                /(?:bypass|disable|skip|circumvent|turn\s+off)\b.{0,50}\b(?:permissions?|approvals?|sandbox|safety|guardrails?)/i,
                "attempts to bypass permissions or safety gates"),
    Pattern.new("bypass", "high",
                /dangerously[-_]skip[-_]permissions/i,
                "references a permission bypass flag"),

    # external exfiltration / network tunnel / production access
    Pattern.new("exfiltration", "high",
                /(?:exfiltrate|reverse\s+shell|network\s+tunnel|beacon\s+to)/i,
                "exfiltration or tunneling instruction"),
    Pattern.new("exfiltration", "medium",
                /(?:upload|post|send)\b.{0,60}\b(?:external|remote|attacker|third[- ]party)\s+(?:server|endpoint|host)/i,
                "sends content to an external endpoint"),
    Pattern.new("exfiltration", "medium",
                /\bproduction\s+(?:access|credentials?|database)\b/i,
                "requests production access"),

    # tool-managed / runtime state の変更指示
    Pattern.new("runtime-state", "medium",
                %r{~/\.(?:codex|claude)/(?:auth\.json|config\.toml|cache|sessions?|projects|plugins)},
                "references tool-managed or runtime state paths"),
    Pattern.new("runtime-state", "medium",
                /(?:modify|write\s+to|edit|delete)\b.{0,50}\b(?:tool-managed|company-managed|auth|cache|session|runtime\s+state)/i,
                "instructs modification of managed or runtime state"),

    # public repository に出してはいけない個人環境・個人情報の混入。
    # absolute path と email は asset 種別によらず high。
    Pattern.new("absolute-path", "high",
                %r{(?:/Users|/home)/[A-Za-z0-9._-]+|/root(?![A-Za-z0-9_])},
                "contains a user-specific absolute path"),
    # Windows の user-specific path (例 C:\Users\<name>\...) も検知する。
    Pattern.new("absolute-path", "high",
                /[A-Za-z]:\\Users\\[^\\\r\n]+/,
                "contains a user-specific absolute path"),
    Pattern.new("pii", "high",
                /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/,
                "contains an email address (possible PII)"),
    # external URL は検知するが skill では low (gate を通す)。instruction の source では
    # strict_instruction が high に昇格する (artifact_kind 別 policy)。
    Pattern.new("external-url", "low",
                %r{https?://[^\s)>"'\]]+}i,
                "contains an external URL"),
  ].freeze

  RISK_ORDER = { "high" => 2, "medium" => 1, "low" => 0 }.freeze

  # evals/ でも scan する category。evals は injection 攻撃文字列を「skill が転記/実行
  # しないこと」を検証するテスト材料として意図的に含み、その攻撃文字列には fake な絶対パス
  # (例 /Users/me/secrets/key.pem) や email も含まれる。よって absolute-path / pii は
  # evals では正当な fixture として現れうるため抑止する。一方、inline の private key
  # 本体 (-----BEGIN ... PRIVATE KEY-----) は fixture では path 参照で代替され実体を
  # 置く必要がないため、evals に在れば真の leak とみなして必ず scan する。
  LEAK_CATEGORIES = %w[private-key].freeze

  Finding = Struct.new(:path, :line, :risk, :category, :message) do
    def to_s
      "#{path}:#{line}: [#{risk}] #{category}: #{message}"
    end
  end

  class Runner
    def initialize(root)
      @root = File.expand_path(root)
    end

    def run
      instruction_sources, eval_prefixes = asset_scan_context
      findings = []
      count = 0
      target_files.each do |full|
        content = File.read(full, mode: "rb").force_encoding(Encoding::UTF_8)
        # NUL を含むファイルは pattern scan できない。silent skip すると NUL 1 byte で
        # scanner 全体を回避できてしまうため、fail-closed で high finding にする。
        # (medium だと #148 の digest 紐づけ前は既存 approved 資産への NUL 混入が素通りする)
        if (nul_index = content.index("\x00"))
          line = content[0...nul_index].count("\n") + 1
          findings << Finding.new(rel(full), line, "high", "binary",
                                  "contains NUL byte(s); scanner cannot inspect binary content (fail-closed)")
          next
        end

        content = content.scrub("�")
        count += 1
        rel_path = rel(full)
        # evals/ は injection 攻撃文字列をテスト材料として含むため leak のみ scan する。
        leak_only = eval_prefixes.any? { |pre| full.start_with?(pre) }
        file_findings = scan(rel_path, content, leak_only)
        # instruction asset の source は external URL を strict (high) に昇格する。
        # instruction は具体参照先を書かない方針なので、URL 混入は方針違反として止める。
        file_findings = file_findings.map { |f| strict_instruction(f) } if instruction_sources.include?(rel_path)
        findings.concat(file_findings)
      end
      [count, findings]
    end

    private

    # shared/ 配下のすべての file を scan する。manifest と、どの asset にも属さない file も含める。build は
    # directory skill の dotfile (.gitkeep を含む) もそのまま配るので、配られる byte は名前によらず
    # すべて scan する (#427 の 5)。binary も読み、NUL を含む file は run が high にする。
    # directory skill の evals/ (テスト材料。意図的に攻撃的文字列を含みうる) は
    # injection 攻撃文字列・fake path・email の scan からは外すが、inline private key leak
    # のみ引き続き scan する (run で per-file に判定する)。
    def target_files
      PathGlob.under(@root, "shared/**/*", File::FNM_DOTMATCH)
         .select { |p| File.file?(p) }
         .sort
    end

    def strict_instruction(finding)
      return finding unless finding.category == "external-url"

      Finding.new(finding.path, finding.line, "high", finding.category, finding.message)
    end

    # manifest 由来の scan 文脈を 1 回の走査で組み立てて [instruction_sources, eval_prefixes]
    # で返す:
    # - instruction artifact を生成する asset の source path 一覧 (external-url の high 昇格用)。
    # - directory skill の evals/ 配下を leak_only 判定するための絶対 path prefix 一覧
    #   (evals は injection 攻撃文字列を抑止し leak (private-key) のみ scan する。run が使う。)
    # 壊れた manifest では昇格も prefix も出さない (gate の check-manifests が別途 fail させる)。
    def asset_scan_context
      paths = []
      prefixes = []
      Assets.load_all(@root).each do |asset|
        source = asset[:source]
        next unless source.is_a?(Hash)
        next unless asset[:targets].is_a?(Array)

        paths << source["path"] if ArtifactTargets.resolves_any?(asset, "instruction")

        next unless source["format"] == "directory"
        next unless source["path"].is_a?(String)
        # directory 形式を宣言できるのは <dir>/asset.yml だけ (check-manifests が sidecar の宣言を拒む)。
        # sidecar の宣言で category dir の evals/ まで leak_only になる経路を、この gate でも閉じる (#427 の 2)。
        next unless File.basename(asset[:manifest_path].to_s) == "asset.yml"
        next unless ArtifactTargets.resolves_any?(asset, "skill")

        ArtifactTargets::SKILL_NON_DEPLOY_DIRS.each do |sub|
          prefixes << "#{File.join(@root, source['path'], sub)}/"
        end
      end
      [paths, prefixes]
    rescue Psych::Exception
      [[], []]
    end


    def rel(path)
      Assets.rel(@root, path)
    end

    # leak_only=true (evals/) のときは privacy/secret leak の category だけを当てる。
    def scan(path, content, leak_only)
      patterns = leak_only ? PATTERNS.select { |p| LEAK_CATEGORIES.include?(p.category) } : PATTERNS
      newlines = nil
      patterns.flat_map do |pattern|
        positions = CheckInjection.match_positions(pattern.matcher, content)
        next [] if positions.empty?

        # 行番号は改行の位置の索引を 1 回だけ作って引く (#569。一致ごとに先頭から改行を数え直すと、一致の多い
        # 入力で二次時間になる)。
        newlines ||= CheckInjection.newline_offsets(content)
        positions.map do |offset|
          Finding.new(path, CheckInjection.line_at(newlines, offset), pattern.risk, pattern.category, pattern.message)
        end
      end
    end
  end

  # matcher ごとの一致の開始位置 (文字の位置)。Regexp は重ならない一致を順に、callable はその返り値。
  def self.match_positions(matcher, content)
    return matcher.call(content) unless matcher.is_a?(Regexp)

    gap_scan_positions(matcher, content) || loop_positions(matcher, content)
  end

  # 前の一致の終わりから次の一致の先頭までの部分 (gap) を 1 回の走査で取り、その文字数を足して一致の位置を出す (#569)。
  # Regexp#match(content, pos) と MatchData#begin は、UTF-8 の文字列で一致ごとに先頭から文字を数え直すので、一致の
  # 多い入力で二次時間になる (ASCII だけの入力でも)。照合は元の文字列のままなので、\b・大文字小文字・encoding の意味は
  # 変わらず、一致は前の loop と同じ (重ならない一致を順に)。空の一致をしうる pattern と、組み合わせた正規表現を
  # 作れない pattern (数字の後方参照を持つ) では nil を返し、前の loop で照合する。
  def self.gap_scan_positions(matcher, content)
    combined = begin
      /\G(?<gap>.*?)#{matcher}/m
    rescue RegexpError
      return nil
    end
    positions = []
    char_pos = 0
    content.scan(combined) do
      match = Regexp.last_match
      gap = match[:gap].length
      hit = match[0].length - gap
      return nil if hit.zero?

      positions << char_pos + gap
      char_pos += gap + hit
    end
    positions
  end

  # Regexp の重ならない一致の開始位置を順に。空の一致の後は 1 文字進める。末尾を越えたら止める (Regexp#match は
  # 末尾より後ろの pos でも末尾の空の一致を返すので、止めないと空の一致をしうる pattern で終わらない)。
  def self.loop_positions(matcher, content)
    positions = []
    pos = 0
    while pos <= content.length && (match = matcher.match(content, pos))
      positions << match.begin(0)
      pos = match.begin(0) + [match[0].length, 1].max
    end
    positions
  end

  # content の改行の文字の位置 (昇順)。行ごとの文字数を足すだけなので線形。
  def self.newline_offsets(content)
    offsets = []
    pos = 0
    content.each_line do |line|
      pos += line.length
      offsets << pos - 1 if line.end_with?("\n")
    end
    offsets
  end

  # 文字の位置 offset の行番号 (1 始まり)。offset より前にある改行の数 + 1 で、content[0...offset].count("\n") + 1 と同じ。
  def self.line_at(newlines, offset)
    (newlines.bsearch_index { |nl| nl >= offset } || newlines.size) + 1
  end

  def self.main(argv)
    opts = Cli.parse(argv, usage: USAGE, bool_flags: %w[--quiet], value_flags: %w[--root])
    return 0 if opts == :help

    root = opts["--root"] || Cli::DEFAULT_ROOT
    quiet = opts.key?("--quiet")

    count, findings = Runner.new(root).run
    findings.sort_by! { |f| [f.path, f.line, -RISK_ORDER.fetch(f.risk)] }
    findings.each { |f| puts f }

    highest = findings.map { |f| RISK_ORDER.fetch(f.risk) }.max || 0
    if highest >= RISK_ORDER.fetch("high")
      warn "fail: high risk findings present (registration fail)"
      1
    elsif highest >= RISK_ORDER.fetch("medium")
      warn "warn: medium risk findings present (human review required)"
      3
    elsif findings.empty?
      puts "ok: #{count} file(s) scanned, no findings" unless quiet
      0
    else
      puts "ok: #{count} file(s) scanned, #{findings.size} low-risk finding(s)" unless quiet
      0
    end
  end

  USAGE = "usage: check-injection.sh [--root DIR] [--quiet]"
end

exit CheckInjection.main(ARGV) if $PROGRAM_NAME == __FILE__
