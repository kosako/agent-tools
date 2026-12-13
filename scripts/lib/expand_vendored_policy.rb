# frozen_string_literal: true

# vendor する takt の facet の `{{include:<kind>/<name>}}` を展開する (#622)。
# 展開の規則は takt の faceted-prompting の facet-includes に合わせる: token を partial の本文でそのまま置き換え
# (token の前後の文字と改行は残す)、partial の中の include も同じ規則で展開し、循環と見つからない partial は
# error にする。partial は <facets root>/partials/<kind>/<name>.md。scope の参照 (`@…`) は扱わず error にする。
# 取得は呼び出し側が行い (pin を指定した Contents API。docs は policies/NOTICE.md)、この script は network に
# 触れない。
#
# include の展開の後に、独立した 1 行の `{{machine_check:<namespace>/<name>}}` を、takt の check の定義
# (<checks root>/<id>/check.yaml) の guidance.ja が指す説明の本文で置き換える (#971)。takt は説明を印の位置ではなく
# instruction の別の場所に渡すので、印の位置に置くのはこの repo の選択 (policies/NOTICE.md)。規則と期待値の表は #971。
require_relative "cli"
require_relative "yaml_util"

module ExpandVendoredPolicy
  USAGE = <<~TEXT
    usage: expand-vendored-policy.sh --root DIR --facets-root PATH --entry PATH [--checks-root PATH] [--check FILE]
      --root DIR          取得した upstream の tree の root
      --facets-root PATH  root からの facets の dir (例: builtins/ja/facets)
      --entry PATH        root からの展開する file (例: builtins/ja/facets/policies/review.md)
      --checks-root PATH  root からの check の定義の dir (例: builtins/checks)。machine_check の印があるときに要る
      --check FILE        展開の結果を FILE と比べる (一致で exit 0、違えば exit 1)。無ければ stdout に出す
    exit: 0 = ok / 1 = --check の不一致 / 2 = 引数・include や印の誤り・file を読めない
  TEXT

  # 空白は JavaScript の `\s` と `String#trim` の集合 (WhiteSpace と LineTerminator) に合わせる。Ruby の `\s` は
  # ASCII の空白だけで、全角空白などを含む token を取りこぼす。
  JS_SPACE = "[\\t\\n\\v\\f\\r \\u00a0\\u1680\\u2000-\\u200a\\u2028\\u2029\\u202f\\u205f\\u3000\\ufeff]"
  TOKEN = /\{\{#{JS_SPACE}*include#{JS_SPACE}*:#{JS_SPACE}*([^}]*)\}\}/.freeze
  JS_TRIM = /\A#{JS_SPACE}+|#{JS_SPACE}+\z/.freeze
  KINDS = %w[instructions policies knowledge output-contracts].freeze
  NAME = /\A[A-Za-z0-9._-]+\z/.freeze
  # 印の行は、改行を除いた行の全体がこの形の行だけ。id は namespace/name で、ASCII の小文字・数字・ハイフン (先頭は
  # 英数字)。`{{` の後に空白を挟んで machine_check が来る行は印の候補で、行の全体が印の形でなければ error にする。
  MACHINE_CHECK_LINE = %r{\A\{\{machine_check:([a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*)\}\}\z}.freeze
  MACHINE_CHECK_HINT = /\{\{#{JS_SPACE}*machine_check/.freeze

  class IncludeError < StandardError; end

  # loader は (kind, name) から [本文, 識別子] を返す。識別子は循環の検出に使う。
  def self.expand(body, loader, stack = [])
    out = +""
    cursor = 0
    body.to_enum(:scan, TOKEN).each do
      m = Regexp.last_match
      kind, name = parse_ref(m[1])
      partial, id = loader.call(kind, name)
      if stack.include?(id)
        raise IncludeError, "cyclic include: #{(stack + [id]).join(' -> ')}"
      end

      out << body[cursor...m.begin(0)] << expand(partial, loader, stack + [id])
      cursor = m.end(0)
    end
    out << body[cursor..]
  end

  def self.parse_ref(raw)
    ref = raw.gsub(JS_TRIM, "")
    kind, sep, name = ref.partition("/")
    unless !sep.empty? && KINDS.include?(kind) && name.match?(NAME)
      raise IncludeError, "invalid include #{ref.inspect}: expected {{include:<kind>/<name>}}"
    end

    [kind, name]
  end

  # root の下の rel が、途中の dir も含めて symlink を通らない regular file か。root そのものは見ない
  # (macOS の一時 dir は /var → /private/var の symlink の下にある)。空・. ・.. の segment も拒む。
  def self.plain_file?(root, rel)
    parts = rel.split("/", -1)
    return false if parts.empty? || parts.any? { |s| s.empty? || s == "." || s == ".." }

    path = root
    parts.each do |s|
      path = File.join(path, s)
      return false if File.symlink?(path)
    end
    File.file?(path)
  end

  # 相対 path の形: 空でなく、/ で始まらず、空・. ・.. の segment が無い。
  def self.relative_path?(rel)
    return false unless rel.is_a?(String) && !rel.empty? && !rel.start_with?("/")

    rel.split("/", -1).none? { |seg| seg.empty? || seg == "." || seg == ".." }
  end

  # 印の行を、loader が返す本文で置き換える。印の行の改行の有無は保ち、ほかの行は byte のまま残す。印が無ければ
  # loader を呼ばない (checks の tree を読まない)。
  def self.replace_machine_checks(text, loader)
    text.split(/(?<=\n)/).map do |line|
      body = line.end_with?("\n") ? line[0...-1] : line
      next line unless body.match?(MACHINE_CHECK_HINT)

      m = MACHINE_CHECK_LINE.match(body)
      unless m
        raise IncludeError, "invalid machine_check line #{body.inspect}: expected a whole line of {{machine_check:<namespace>/<name>}}"
      end

      loader.call(m[1]) + (line.end_with?("\n") ? "\n" : "")
    end.join
  end

  # check の定義の guidance.ja が指す説明を、common、languages の出現順に、同じ path は 1 回だけ読み、末尾の改行を
  # 除いて空行 1 つでつなぐ。check.yaml と説明は --root から全部の segment を見て、symlink を通らない regular file に限る。
  def self.check_loader(root, checks_root)
    lambda do |id|
      raise IncludeError, "machine_check #{id} needs --checks-root" if checks_root.nil?

      dir = File.join(checks_root, id)
      def_rel = File.join(dir, "check.yaml")
      raise IncludeError, "missing check definition #{id}: #{def_rel}" unless plain_file?(root, def_rel)

      paths = guidance_paths(load_check(root, def_rel), def_rel)
      paths.map { |rel| guidance_body(root, dir, rel, id) }.join("\n\n")
    end
  end

  def self.load_check(root, def_rel)
    content = File.read(File.join(root, def_rel), encoding: "UTF-8")
    raise IncludeError, "#{def_rel}: not valid UTF-8" unless content.valid_encoding?

    begin
      YamlUtil.load(content, def_rel)
    # YAML を読む間に起きた例外は、種類によらず展開の error (exit 2) にして、--check の不一致 (exit 1) と分ける。safe_load は
    # 明示の tag を見る前に型を変えるので、Psych の版によって TypeError や NoMethodError が出る (Psych 3 の `!!float true`、
    # `!!omap [x]`)。深い入れ子の SystemStackError は StandardError ではないので、別に挙げる。
    rescue StandardError, SystemStackError => e
      raise IncludeError, "#{def_rel}: cannot read the check definition (#{e.class}): #{e.message}"
    end
  end

  def self.guidance_paths(data, def_rel)
    ja = data.is_a?(Hash) && data["guidance"].is_a?(Hash) ? data["guidance"]["ja"] : nil
    unless ja.is_a?(Hash) && ja["common"].is_a?(String) && !ja["common"].empty?
      raise IncludeError, "#{def_rel}: guidance.ja.common must be a non-empty string"
    end

    languages = ja.key?("languages") ? ja["languages"] : {}
    unless languages.is_a?(Hash) && languages.all? { |k, v| [k, v].all? { |x| x.is_a?(String) && !x.empty? } }
      raise IncludeError, "#{def_rel}: guidance.ja.languages must map non-empty language names to non-empty paths"
    end

    ([ja["common"]] + languages.values).uniq
  end

  def self.guidance_body(root, dir, rel, id)
    raise IncludeError, "invalid guidance path #{rel.inspect} in #{id}" unless relative_path?(rel)

    full = File.join(dir, rel)
    raise IncludeError, "missing guidance for #{id}: #{full}" unless plain_file?(root, full)

    body = File.read(File.join(root, full), encoding: "UTF-8")
    raise IncludeError, "#{full}: not valid UTF-8" unless body.valid_encoding?

    body = body.sub(/(?:\r?\n)+\z/, "")
    raise IncludeError, "#{full}: guidance is empty" if body.empty?
    if body.match?(TOKEN) || body.match?(MACHINE_CHECK_HINT)
      raise IncludeError, "#{full}: guidance must not contain include or machine_check tokens"
    end

    body
  end

  def self.file_loader(root, facets_root)
    lambda do |kind, name|
      rel = File.join(facets_root, "partials", kind, "#{name}.md")
      raise IncludeError, "missing include #{kind}/#{name}: #{rel}" unless plain_file?(root, rel)

      [File.read(File.join(root, rel), encoding: "UTF-8"), rel]
    end
  end

  def self.main(argv)
    opts = Cli.parse(argv, usage: USAGE, value_flags: %w[--root --facets-root --entry --checks-root --check])
    return 0 if opts == :help

    root, facets_root, entry = opts.values_at("--root", "--facets-root", "--entry")
    if [root, facets_root, entry].any?(&:nil?)
      warn USAGE
      return 2
    end
    entry_path = File.join(root, entry)
    unless plain_file?(root, entry)
      warn "expand-vendored-policy: entry is not a regular file: #{entry}"
      return 2
    end

    checks_root = opts["--checks-root"]
    if checks_root && !relative_path?(checks_root)
      warn "expand-vendored-policy: --checks-root must be a relative path without empty, . or .. segments: #{checks_root.inspect}"
      return 2
    end

    result = expand(File.read(entry_path, encoding: "UTF-8"), file_loader(root, facets_root), [entry])
    if result.match?(TOKEN)
      warn "expand-vendored-policy: include tokens remain after expansion"
      return 2
    end
    result = replace_machine_checks(result, check_loader(root, checks_root))
    if result.match?(TOKEN) || result.match?(MACHINE_CHECK_HINT)
      warn "expand-vendored-policy: include or machine_check tokens remain after replacing machine checks"
      return 2
    end

    if (check = opts["--check"])
      same = File.file?(check) && File.binread(check) == result.b
      warn(same ? "expand-vendored-policy: ok: #{check} matches" : "expand-vendored-policy: #{check} differs from the expansion")
      return same ? 0 : 1
    end
    $stdout.write(result)
    0
  rescue IncludeError, SystemCallError, ArgumentError, Psych::Exception => e
    warn "expand-vendored-policy: #{e.message}"
    2
  end
end

exit ExpandVendoredPolicy.main(ARGV) if $PROGRAM_NAME == __FILE__
