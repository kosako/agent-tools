# frozen_string_literal: true

require "ripper"

class OpenCodeHomeCallsites
  attr_reader :checked, :exempt, :exempt_files, :offenders

  def initialize(paths)
    @checked = Hash.new(0)
    @exempt = []
    @exempt_files = []
    @offenders = []
    paths.each do |path|
      if File.extname(path) == ".rb"
        check_ruby(path)
      else
        check_shell(path)
      end
    end
  end

  private

  # 変数、file 名 (helper の引数も含む)、引用符で囲んだパスを拾う。
  # 開く引用符の直前に区切りを求め、sync="$dir/sync.sh" のような代入を除く。
  SHELL_SCRIPT = /(?:sync|status|doctor|setup)\.sh/
  SHELL_CALL = /
    (?:\A|[\s(;{&|])
    (?:
      "?\$\{?(?:sync|status_sh|doctor|setup)\}?"?
      | \S*? #{SHELL_SCRIPT}
      | (?<quote>["']) (?:[^"']*\/)? #{SHELL_SCRIPT} \k<quote>
    )
    (?=[\s)]|\z)
  /x

  # 継続行をつなぎ、行番号は元の file のもの (つないだ最初の行) で報告する。
  def check_shell(path)
    lines = File.readlines(path)
    i = 0
    while i < lines.size
      start = i + 1
      joined = lines[i].chomp
      while joined.end_with?("\\") && i + 1 < lines.size
        i += 1
        joined = joined.chomp("\\") + " " + lines[i].chomp.lstrip
      end
      i += 1
      next if joined =~ /\A\s*#/ || joined =~ /\A\s*for\s/
      next unless SHELL_CALL.match?(joined)

      if joined.include?("--opencode-home")
        checked[File.basename(path)] += 1
        next
      end
      if joined =~ /#\s*no-opencode-home:\s*\S/
        exempt << "#{path}:#{start}"
        next
      end
      offenders << "#{path}:#{start}: #{joined.strip}"
    end
  end

  def homes_splat?(tokens, i)
    # 掛け算の * を除く。引数の先頭か、括弧を省いた呼び出しの直後にある * を見る。
    state = tokens[i - 1][3].to_i
    return false if (state & (Ripper::EXPR_BEG | Ripper::EXPR_CMDARG)).zero?

    pos, kind, name = tokens[i + 1]
    [:on_ident, :on_const].include?(kind) && pos.first == tokens[i][0].first && name.match?(/\Ahomes/i)
  end

  def check_ruby(path)
    source = File.read(path, encoding: "UTF-8")
    tokens = Ripper.lex(source).reject { |_, type, _| type == :on_sp }
    annotations = {}
    calls = Hash.new(0)
    homes = Hash.new(0)
    stack = []
    words = false
    missing = []
    tokens.each_with_index do |((line, column), type, text), i|
      case type
      when :on_comment
        if column.zero? && text.match?(/\A#\s*no-opencode-home-file:\s*\S/)
          exempt_files << path
          return
        end
        annotations[line] = true if text.match?(/\A#\s*no-opencode-home:\s*\S/)
      when :on_lbracket, :on_lparen, :on_qwords_beg
        # %w の要素はそれぞれ 1 つの文字列。閉じ括弧は on_tstring_end になる。
        words = type == :on_qwords_beg
        stack << { home_lines: [] }
      when :on_rbracket, :on_rparen, :on_tstring_end
        next if type == :on_tstring_end && !words

        words = false
        # 内側の一覧のフラグは外側に引き継がない。
        flags = stack.pop
        missing.concat(flags[:home_lines]) unless flags[:opencode]
      when :on_op
        homes[line] += 1 if text == "*" && homes_splat?(tokens, i)
      when :on_tstring_content
        # 式展開を含む文字列の断片や正規表現は数えない。
        next unless words || (tokens[i - 1][1] == :on_tstring_beg && tokens[i + 1][1] == :on_tstring_end)

        case text
        when %r{\A(?:\S*/)?(?:sync|status|doctor|setup)\.sh\z}
          calls[line] += 1
        when "--opencode-home"
          homes[line] += 1
          stack.last[:opencode] = true unless stack.empty?
        when "--codex-home", "--claude-home"
          stack.last[:home_lines] << line unless stack.empty?
        end
      end
    end

    calls.each do |line, count|
      if homes[line] >= count
        checked[File.basename(path)] += count
      else
        missing << line
      end
    end
    lines = source.lines
    missing.uniq.sort.each do |line|
      if annotations[line]
        exempt << "#{path}:#{line}"
      else
        offenders << "#{path}:#{line}: #{lines.fetch(line - 1).strip}"
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  result = OpenCodeHomeCallsites.new(ARGV)
  # 注記で除外した呼び出しは数えない。検出が壊れて suite 全体を見逃したときも落とす。
  required = %w[sync-test.sh status-test.sh doctor-test.sh setup-test.sh root-default-test.sh
                state-display-test.rb doctor-body-test.rb revoke-test.rb]
  missing = required.reject { |name| result.checked[name] > 0 }
  unless missing.empty?
    warn "no flag-carrying call sites found in: #{missing.join(", ")} (is the detection broken?)"
  end
  unless result.offenders.empty?
    warn "sync / status / doctor / setup call sites or home lists without --opencode-home (add the flag, or `# no-opencode-home: <reason>` for a parse-only / fake-HOME case):"
    result.offenders.each { |o| warn "  #{o}" }
  end
  exit 1 unless missing.empty? && result.offenders.empty?

  puts "checked #{result.checked.values.sum} call site(s) in #{result.checked.size} file(s), " \
       "#{result.exempt.size} exempt by annotation, #{result.exempt_files.size} file(s) exempt by annotation"
end
