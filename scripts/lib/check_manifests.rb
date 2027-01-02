#!/usr/bin/env ruby
# frozen_string_literal: true

# Static validator for sidecar asset manifests.
# Spec: docs/asset-manifest-schema.md (schema_version 1)
#
# 追加 gem なし、network access なしで実行できること。directory skill を持つ git の checkout (root の直下に .git が
# ある) では、git の無視する entry の検査 (#998) に git の実行 file を使い、起動できなければ検査を止める。

require "open3"
require "yaml"

require_relative "yaml_util"
require_relative "assets"
require_relative "artifact_targets"
require_relative "path_glob"
require_relative "plugin_marker"
require_relative "marker_value"
require_relative "cli"

module CheckManifests
  KINDS = %w[skill prompt workflow agent instruction script plugin].freeze
  TRACKED_VISIBILITIES = %w[public personal].freeze
  FORBIDDEN_VISIBILITIES = %w[private work client secret].freeze
  TARGETS = ArtifactTargets::TOOLS
  RISK_KEYS = %w[prompt_injection privacy].freeze
  RISK_LEVELS = %w[low medium high unknown].freeze
  SOURCE_FORMATS = %w[markdown yaml json toml text directory].freeze
  REQUIRED_FIELDS = %w[schema_version name kind visibility targets risk source].freeze
  OPTIONAL_FIELDS = %w[summary description review compatibility].freeze
  # review は変更の作者が宣言する承認 (human_review + approved_build_id / approved_artifact_kind) のみ。
  # 承認の根拠は docs/register-catalog.md の「承認の意味と根拠」。機械計測の結果は
  # catalog 側が真実 (docs/register-catalog.md)。旧 static_check / llm_review は消費者
  # 不在の informational だったため撤去 (#153。LLM review 層を作るときは #43 の設計で再導入)。
  REVIEW_VALUES = {
    "human_review" => %w[pending approved rejected not_needed],
  }.freeze
  # 承認を内容に紐づける build_id (#148)。build.rb の build_id 形式 (sha256: + full 64 hex,
  # #184 で 12-hex 切り詰めから変更)。human_review: approved と対で使う。
  APPROVED_BUILD_ID_KEY = "approved_build_id"
  APPROVED_BUILD_ID_PATTERN = /\Asha256:[0-9a-f]{64}\z/.freeze
  # 承認を配布形態に紐づける artifact_kind (#184)。内容 (build_id) が同じでも kind が
  # 変われば配布の意味が変わる (skill 承認の source を script = 実行ファイルとして配る等)
  # ため、承認 identity は (build_id, artifact_kind) の対。human_review: approved と対で使う。
  APPROVED_ARTIFACT_KIND_KEY = "approved_artifact_kind"
  NAME_PATTERN = ArtifactTargets::NAME_PATTERN
  ASSET_CATEGORIES = %w[skills prompts workflows agents instructions scripts plugins].freeze
  # compatibility.<tool>.artifact_kind で上書きできない kind。実行コードの配布形態 (script /
  # plugin) は manifest の kind でのみ宣言でき、その場合は既定導出されるので override に正当用途は
  # ない。skill 等として承認済みの source を override でこっそり実行コード配布に変える経路を
  # 構造的に塞ぐ (#184 の原則を plugin にも当てる, #295)。
  NON_OVERRIDABLE_KINDS = %w[script plugin].freeze
  # plugin source が持ってはいけない先頭 bytes。shebang は import される module に意味が無く、
  # marker の prefix は build が前置するもの (source 側にあると先頭行が二重になる)。
  PLUGIN_FORBIDDEN_PREFIXES = ["#!", PluginMarker::PREFIX].freeze
  NON_ASSET_BASENAMES = %w[README.md].freeze
  # shared の skill source が持ってよい frontmatter key (#217)。target metadata (model / context /
  # allowed-tools 等) は、所有と生成の仕組みが決まるまで shared source に置かない。
  SKILL_FRONTMATTER_KEYS = %w[name description].freeze
  # allowlist 外の key のうち、Claude Code に skill として配るときは #233 の診断で拒否するもの。
  CLAUDE_NATIVE_SKILL_FIELDS = %w[allowed-tools hooks].freeze
  # directory skill の top-level に置かせない target metadata の dir (Codex の agents/openai.yaml 等, #217)。
  SKILL_TARGET_METADATA_DIRS = %w[agents].freeze
  # JavaScript の whitespace / trim と同じ集合。Ruby の [:space:] は U+0085 等で異なる。
  CLAUDE_DYNAMIC_SPACE = /[\t\n\v\f\r \u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000\uFEFF]/.freeze
  # skill の source の始まり (#1095)。frontmatter があるなら 1 行目は `---` だけ、無いなら最初の 1 文字は見える文字
  # (文字・数字・記号) で `-` 以外。空白・制御文字・BOM から始まる形は、frontmatter があるとも無いとも読めるので拒む。
  SKILL_FRONTMATTER_OPENING = /\A---\r?\n/.freeze
  SKILL_PLAIN_START = /\A[[\p{L}\p{N}\p{P}\p{S}]&&[^-]]/.freeze
  # git の無視する entry の検査 (#998) で、git の子 process に残す環境変数。GIT_ で始まるほかの変数 (hook が渡す
  # GIT_DIR・GIT_INDEX_FILE、GIT_LITERAL_PATHSPECS、GIT_CONFIG_COUNT など) は外し、root と root の通常の index で
  # 判定する。user や test が選んだ設定の置き場だけを残す。
  GIT_KEPT_ENV = %w[GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_CONFIG_NOSYSTEM].freeze

  class Runner
    def initialize(root)
      @root = File.expand_path(root)
      @errors = []
      @declared_names = Hash.new { |h, k| h[k] = [] }
      @instruction_targets = Hash.new { |h, k| h[k] = [] }
      # source.path ごとの所有 manifest (重複所有の検査, #427 の 3) と、directory 形式の asset の
      # source dir (入れ子の検査の root, #427 の 2)。validate_source が記録する。
      @source_owners = Hash.new { |h, k| h[k] = [] }
      @directory_roots = []
    end

    def run
      manifests = discover_manifests
      manifests.each { |path| validate_manifest(path) }
      check_duplicate_names
      check_source_ownership
      check_nested_asset_sources(manifests)
      check_sources_have_manifests
      check_instruction_uniqueness
      [manifests.size, @errors]
    end

    private

    def error(path, message)
      @errors << "#{path}: #{message}"
    end

    def rel(path)
      Assets.rel(@root, path)
    end

    def discover_manifests
      Assets.manifest_paths(@root).map { |p| rel(p) }
    end


    def validate_manifest(path)
      content = File.read(File.join(@root, path))
      data = begin
        YamlUtil.load(content, path)
      rescue Psych::Exception => e
        error(path, "YAML parse error: #{e.message}")
        return
      end

      unless data.is_a?(Hash)
        error(path, "manifest must be a YAML mapping")
        return
      end

      (data.keys - REQUIRED_FIELDS - OPTIONAL_FIELDS).each do |key|
        error(path, "unknown field: #{key}")
      end
      REQUIRED_FIELDS.each do |key|
        error(path, "missing required field: #{key}") unless data.key?(key)
      end

      @declared_names[data["name"]] << path if data["name"].is_a?(String)
      collect_instruction_targets(data, path)
      check_approved_kind_uniformity(data, path)

      validate_schema_version(path, data["schema_version"]) if data.key?("schema_version")
      validate_name(path, data["name"]) if data.key?("name")
      validate_kind(path, data["kind"]) if data.key?("kind")
      validate_visibility(path, data["visibility"]) if data.key?("visibility")
      validate_targets(path, data["targets"]) if data.key?("targets")
      check_target_kinds(data, path) if data.key?("targets")
      validate_risk(path, data["risk"]) if data.key?("risk")
      if data.key?("source")
        # 内容の検査は、source の検証の結果 (SourceCheck) を受け取り、確かめた範囲だけを読む (#569)。
        # directory skill の中身は「自分の dir を指す directory」と確かめられれば、ほかの source の error が
        # あっても検査する (前と同じ診断の範囲)。entrypoint と plugin は source の error が無いときだけ。
        source = validate_source(path, data["source"])
        check_directory_skill_contents(data, path, source) if source&.owned_dir
        if source&.clean
          check_skill_entrypoint(data, path, source)
          check_plugin_source(data, path, source)
        end
      end
      validate_review(path, data["review"]) if data.key?("review")
      validate_compatibility(path, data["compatibility"]) if data.key?("compatibility")
      validate_text_field(path, "summary", data["summary"]) if data.key?("summary")
      validate_text_field(path, "description", data["description"]) if data.key?("description")
    end

    # compatibility は { <tool> => { "artifact_kind" => <kind> } }。無検証だと typo
    # (artifact_kind: skil など) が silent に unsupported へ落ち、配布されない原因に人間が
    # 気づけない (gate の fail-closed 方針に反する)。キーと値を厳密に検証する。
    def validate_compatibility(path, value)
      unless value.is_a?(Hash)
        error(path, "compatibility must be a mapping")
        return
      end
      value.each do |tool, entry|
        error(path, "compatibility has unknown tool: #{tool}") unless TARGETS.include?(tool)
        unless entry.is_a?(Hash)
          error(path, "compatibility.#{tool} must be a mapping")
          next
        end
        (entry.keys - %w[artifact_kind]).each do |key|
          error(path, "compatibility.#{tool} has unknown key: #{key}")
        end
        next unless entry.key?("artifact_kind")

        kind = entry["artifact_kind"]
        unless ArtifactTargets.supported?(kind)
          error(path, "compatibility.#{tool}.artifact_kind must be one of " \
                      "#{ArtifactTargets::SUPPORTED_KINDS.join(', ')}, got #{kind.inspect}")
        end
        # 実行コード配布 (script / plugin) への override は禁止 (NON_OVERRIDABLE_KINDS)。
        # 既定どおりの値は書かない方針 (#153) とも整合する。
        if NON_OVERRIDABLE_KINDS.include?(kind)
          error(path, "compatibility.#{tool}.artifact_kind: #{kind} is not allowed; " \
                      "declare kind: #{kind} in the manifest instead (#184)")
        end
      end
    end

    # targets の各 tool が、その asset の resolve 後の artifact_kind を受け取れるか (TOOL_KINDS)。
    # supported な kind が tool の表に無い組 (plugin → codex、skill → opencode 等) だけを error に
    # する。unsupported な kind (agent 等) は従来どおり error にしない (register が unsupported に
    # する契約, docs/asset-manifest-schema.md)。未知の tool は validate_targets が別途 error にする。
    # schema の型検証と混ざる位置で呼ばれるため、resolve に必要な値だけを安全に読む。
    def check_target_kinds(data, path)
      targets = data["targets"]
      return unless targets.is_a?(Array)

      asset = { kind: data["kind"], compatibility: data["compatibility"] }
      targets.each do |tool|
        next unless tool.is_a?(String) && TARGETS.include?(tool)

        kind = ArtifactTargets.resolve(asset, tool)
        next unless ArtifactTargets.supported?(kind)
        next if ArtifactTargets.tool_supports?(tool, kind)

        error(path, "artifact_kind #{kind} cannot be distributed to #{tool} " \
                    "(#{tool} accepts: #{ArtifactTargets::TOOL_KINDS.fetch(tool).join(', ')})")
      end
    end

    def validate_schema_version(path, value)
      return if value == 1

      error(path, "schema_version must be 1, got #{value.inspect}")
    end

    def validate_name(path, value)
      unless value.is_a?(String) && value.match?(NAME_PATTERN)
        error(path, "name must be lower kebab-case, got #{value.inspect}")
        return
      end
      error(path, "name must start with personal-") unless value.start_with?("personal-")

      expected = expected_name_for(path)
      if expected && value != expected
        error(path, "name #{value.inspect} does not match asset base name #{expected.inspect}")
      end
    end

    # sidecar manifest なら source file の base name、directory manifest なら
    # directory name が asset name の期待値になる。
    def expected_name_for(path)
      base = File.basename(path)
      if base == "asset.yml"
        File.basename(File.dirname(path))
      else
        base.sub(/\.asset\.yml\z/, "")
      end
    end

    def validate_kind(path, value)
      return if KINDS.include?(value)

      error(path, "kind must be one of #{KINDS.join(', ')}, got #{value.inspect}")
    end

    def validate_visibility(path, value)
      return if TRACKED_VISIBILITIES.include?(value)

      if FORBIDDEN_VISIBILITIES.include?(value)
        error(path, "visibility #{value.inspect} must not be tracked in this public repository")
      else
        error(path, "visibility must be one of #{TRACKED_VISIBILITIES.join(', ')}, got #{value.inspect}")
      end
    end

    def validate_targets(path, value)
      unless value.is_a?(Array) && !value.empty?
        error(path, "targets must be a non-empty list")
        return
      end
      value.each do |target|
        unless TARGETS.include?(target)
          error(path, "targets must be one of #{TARGETS.join(', ')}, got #{target.inspect}")
        end
      end
      error(path, "targets must not contain duplicates") if value.uniq.size != value.size
    end

    def validate_risk(path, value)
      unless value.is_a?(Hash)
        error(path, "risk must be a mapping with keys #{RISK_KEYS.join(', ')}")
        return
      end
      (value.keys - RISK_KEYS).each { |key| error(path, "unknown risk key: #{key}") }
      RISK_KEYS.each do |key|
        unless value.key?(key)
          error(path, "missing risk key: #{key}")
          next
        end
        unless RISK_LEVELS.include?(value[key])
          error(path, "risk.#{key} must be one of #{RISK_LEVELS.join(', ')}, got #{value[key].inspect}")
        end
      end
    end

    # source の検証の結果。path / format は検証した値。owned_dir は directory 形式で、自分の dir (manifest の
    # dir) を指し、それが directory であること。clean は、この検証が error を足さなかったこと (#569)。
    SourceCheck = Struct.new(:path, :format, :owned_dir, :clean, keyword_init: true)

    # source を検証し、内容の検査に渡す SourceCheck を返す。path を使えない (mapping でない・path が無い・
    # 絶対 path・'..' を含む) ときは nil で、内容の検査は走らない。
    def validate_source(path, value)
      unless value.is_a?(Hash)
        error(path, "source must be a mapping with keys path, format")
        return nil
      end
      error_count = @errors.size
      (value.keys - %w[path format]).each { |key| error(path, "unknown source key: #{key}") }

      source_path = value["path"]
      format = value["format"]

      unless SOURCE_FORMATS.include?(format)
        error(path, "source.format must be one of #{SOURCE_FORMATS.join(', ')}, got #{format.inspect}")
      end

      unless source_path.is_a?(String) && !source_path.empty?
        error(path, "missing source key: path")
        return nil
      end
      if source_path.start_with?("/")
        error(path, "source.path must be relative, got #{source_path.inspect}")
        return nil
      end
      if source_path.split("/").include?("..")
        error(path, "source.path must not contain '..'")
        return nil
      end
      owned_dir = false
      unless source_path.start_with?("shared/")
        error(path, "source.path must be under shared/, got #{source_path.inspect}")
      end
      # source.path は生成物の管理 marker (コメントの中) にそのまま埋め込まれるので、marker の値の形 (英数字と . _ - / の
      # 相対 path。. と .. の segment は不可) に限る (#570)。directory の asset は末尾の / を外して当てる。
      # 形が外れた path は file の API に渡さず、この manifest の source の検査をここで打ち切る。NUL を含む path は
      # File.join などが ArgumentError を出し、ほかの manifest の診断を集める前に止まるため (#605)。
      @source_owners[source_path.chomp("/")] << path
      unless MarkerValue.source?(source_path.chomp("/"))
        error(path, "source.path may only use letters, digits, ., _, - and / between segments, got #{source_path.inspect}")
        return nil
      end

      full = File.join(@root, source_path)
      if format == "directory"
        # directory 形式を宣言できるのは <dir>/asset.yml だけ (「asset.yml は directory を要する」と
        # 対称)。sidecar が自分の category dir を directory asset として所有すると、その下の独立 asset が
        # 入れ子の検査を通り、evals/ の抑止も及んでしまう (#427 の 2)。
        unless File.basename(path) == "asset.yml"
          error(path, "sidecar manifest must not declare source.format: directory " \
                      "(a directory asset's manifest is <dir>/asset.yml)")
        end
        if File.directory?(full)
          check_directory_no_symlinks(path, full)
        else
          error(path, "source.path #{source_path.inspect} is not a directory")
        end
        expected_dir = File.dirname(path)
        if source_path.chomp("/") == expected_dir
          @directory_roots << expected_dir
          owned_dir = File.directory?(full)
        else
          error(path, "directory manifest must point at its own directory #{expected_dir.inspect}")
        end
      else
        # single-file source も symlink を fail-closed で reject する (directory asset の
        # check_directory_no_symlinks と同じ境界)。symlink を許すと build の FileUtils.cp /
        # build_id_for が shared/ の外を読み、特に script は byte 保持の実行ファイルとして
        # 配布されるため、任意ファイルの内容を配布物に取り込めてしまう。
        if File.symlink?(full)
          error(path, "source.path must not be a symlink: #{source_path.inspect}")
        elsif !File.file?(full)
          error(path, "source.path #{source_path.inspect} does not exist")
        end
        if File.basename(path) == "asset.yml"
          error(path, "directory manifest requires source.format: directory")
        elsif File.dirname(source_path) != File.dirname(path)
          error(path, "sidecar manifest must sit next to its source file")
        elsif File.basename(path) != "#{sidecar_stem(File.basename(source_path))}.asset.yml"
          # sidecar は source の拡張子を除いた名前で対応づく (check_sources_have_manifests と同じ規則)。
          # 別名の sidecar を許すと、1 つの source を 2 つの manifest が所有できる (#427 の 3)。
          error(path, "sidecar manifest must be named after its source file " \
                      "(expected #{sidecar_stem(File.basename(source_path))}.asset.yml)")
        end
      end
      SourceCheck.new(path: source_path, format: format, owned_dir: owned_dir, clean: @errors.size == error_count)
    end

    # source file の名前から sidecar manifest の stem (拡張子を除いた名前) を得る。
    # 対応づけの規則はここ 1 か所に置く (validate_source と check_sources_have_manifests が使う)。
    def sidecar_stem(basename)
      basename.sub(/\.[^.]+\z/, "")
    end

    # 1 つの source.path を所有する manifest は repository 全体で 1 つ (#427 の 3)。sidecar の名前の規則と
    # 「自分の dir を指す」規則で通常は起きないが、register の finding の帰属 (docs/register-catalog.md) と
    # #177 の重複所有の禁止が前提にするので、全体でも検査する。
    def check_source_ownership
      @source_owners.each do |source_path, paths|
        next if paths.size < 2

        paths.sort.each do |path|
          others = (paths - [path]).sort.join(", ")
          error(path, "source.path #{source_path.inspect} is also declared by #{others}; " \
                      "one source must be owned by exactly one manifest")
        end
      end
    end

    # directory asset 内に symlink / 特殊ファイルがあると build の cp_r が dereference し、
    # build_id 計算 (File.file?) も symlink 先を読むため、shared/ の外へ脱出しうる。
    # regular file / directory 以外を reject して fail-closed にする (gate 経由で build /
    # register が止まる)。
    def check_directory_no_symlinks(path, dir)
      PathGlob.under(dir, "**/*", File::FNM_DOTMATCH).sort.each do |entry|
        base = File.basename(entry)
        next if base == "." || base == ".."

        rel = entry.sub("#{@root}/", "")
        if File.symlink?(entry)
          error(path, "directory asset must not contain symlinks: #{rel}")
        elsif !File.file?(entry) && !File.directory?(entry)
          error(path, "directory asset must not contain special files: #{rel}")
        end
      end
    end

    # 承認は (build_id, artifact_kind) の対で asset 単位に 1 つ (#184)。targets が複数の
    # artifact_kind に解決される asset は、scalar の approved_artifact_kind では全 target の
    # 承認を満たせず、必ずどれかが human_review_required に落ちる。register で silent に
    # 片側 pending へ落とすのでなく、manifest error で「kind ごとに asset を分割する」ことを
    # 明示的に要求する (#191 レビュー should)。
    def check_approved_kind_uniformity(data, path)
      return unless data["review"].is_a?(Hash) && data["review"]["human_review"] == "approved"
      return unless data["targets"].is_a?(Array)

      asset = { kind: data["kind"], compatibility: data["compatibility"] }
      kinds = data["targets"].map { |tool| ArtifactTargets.resolve(asset, tool) }.uniq
      return if kinds.size <= 1

      error(path, "human_review: approved requires all targets to resolve to a single " \
                  "artifact_kind (got #{kinds.join(', ')}); split the asset per kind (#184)")
    end

    def validate_review(path, value)
      unless value.is_a?(Hash)
        error(path, "review must be a mapping")
        return
      end
      (value.keys - REVIEW_VALUES.keys - [APPROVED_BUILD_ID_KEY, APPROVED_ARTIFACT_KIND_KEY])
        .each { |key| error(path, "unknown review key: #{key}") }
      REVIEW_VALUES.each do |key, allowed|
        next unless value.key?(key)

        unless allowed.include?(value[key])
          error(path, "review.#{key} must be one of #{allowed.join(', ')}, got #{value[key].inspect}")
        end
      end
      if value.key?(APPROVED_BUILD_ID_KEY)
        unless value[APPROVED_BUILD_ID_KEY].is_a?(String) && value[APPROVED_BUILD_ID_KEY] =~ APPROVED_BUILD_ID_PATTERN
          error(path, "review.#{APPROVED_BUILD_ID_KEY} must be a build_id (sha256: + 64 hex chars)")
        end
        unless value["human_review"] == "approved"
          error(path, "review.#{APPROVED_BUILD_ID_KEY} requires review.human_review: approved")
        end
      end
      if value.key?(APPROVED_ARTIFACT_KIND_KEY)
        unless ArtifactTargets.supported?(value[APPROVED_ARTIFACT_KIND_KEY])
          error(path, "review.#{APPROVED_ARTIFACT_KIND_KEY} must be one of " \
                      "#{ArtifactTargets::SUPPORTED_KINDS.join(', ')}, " \
                      "got #{value[APPROVED_ARTIFACT_KIND_KEY].inspect}")
        end
        unless value["human_review"] == "approved"
          error(path, "review.#{APPROVED_ARTIFACT_KIND_KEY} requires review.human_review: approved")
        end
      end
    end

    def validate_text_field(path, field, value)
      return if value.is_a?(String) && !value.strip.empty?

      error(path, "#{field} must be a non-empty string")
    end

    # asset name は generated artifact の path になるため、repository 全体で一意でなければ
    # ならない。重複すると build が後勝ちで上書きしてしまう。
    def check_duplicate_names
      @declared_names.each do |name, paths|
        next if paths.size < 2

        paths.each do |path|
          others = (paths - [path]).join(", ")
          error(path, "duplicate asset name #{name.inspect} (also declared in #{others})")
        end
      end
    end

    # instruction artifact を生成する asset を target 別に集める。schema の型検証が
    # 終わる前に呼ばれるため、Assets.from_manifest (risk/review の型を仮定する) は
    # 使わず、resolve に必要な kind / compatibility / source.format だけを安全に読む
    # (valid YAML だが型不正な manifest でもクラッシュしない)。directory format の
    # instruction はここで reject する。
    def collect_instruction_targets(data, path)
      targets = data["targets"]
      return unless targets.is_a?(Array)

      asset = { kind: data["kind"], compatibility: data["compatibility"] }
      instruction_tools = targets.select do |tool|
        tool.is_a?(String) && ArtifactTargets.resolve(asset, tool) == "instruction"
      end
      return if instruction_tools.empty?

      instruction_tools.each { |tool| @instruction_targets[tool] << path }

      source = data["source"]
      format = source.is_a?(Hash) ? source["format"] : nil
      if format == "directory"
        error(path, "instruction asset must be a single file, not a directory format")
      end
    end

    # directory 形式の skill asset の中身を Phase 1 制約で検証する。
    # scripts/ (実行コード) は配る前の安全検査能力が無い (#43 待ち) ため fail-closed
    # で止める。黙ってスキップせず、理由を出して gate を止める。
    # 型不正 manifest でもクラッシュしないよう、resolve に必要な値だけを安全に読む。
    # source は validate_source が「自分の dir を指す directory」と確かめたもの (owned_dir) だけを受け取る。
    # 未検証の source.path で走査すると shared/../ 脱出・repo 外走査 (大量走査 DoS 含む) が起きる
    # (CM-181-01。外部由来 manifest が起点なので脅威モデル内) ので、走査の範囲はその確認に依存する。
    def check_directory_skill_contents(data, path, source)
      targets = data["targets"]
      return unless targets.is_a?(Array)

      asset = { kind: data["kind"], compatibility: data["compatibility"], source: data["source"] }
      is_skill = targets.any? do |tool|
        tool.is_a?(String) && ArtifactTargets.resolve(asset, tool) == "skill"
      end
      return unless is_skill

      dir = File.join(@root, source.path)
      skill_md = File.join(dir, "SKILL.md")

      # 実行コード (配る前の安全検査能力が無い; #43 external scanner 待ち) を fail-closed で
      # 止める。top-level の scripts/ 名だけを見ると bin/payload.rb やネストした evals/scripts/
      # で回避できる (#178) ため、任意の深さを再帰し (1) SKILL_FORBIDDEN_DIRS 名の dir と
      # (2) 実行ビットの立った regular file を拒否する。evals/ (非配置 fixture) も除外しない:
      # 配布されないが、実行コードの持ち込み自体を gate で止める fail-closed 方針を保つ。
      # symlink / 特殊ファイルは validate_source の check_directory_no_symlinks が別途 reject。
      PathGlob.under(dir, "**/*", File::FNM_DOTMATCH).sort.each do |entry|
        base = File.basename(entry)
        next if base == "." || base == ".."
        next if File.symlink?(entry)

        entry_rel = entry.sub("#{@root}/", "")
        if base.valid_encoding? && base.casecmp?("SKILL.md") && entry != skill_md
          error(path, "only the top-level SKILL.md may be a skill entrypoint (#{display_path(entry_rel)}, see #1144)")
        end
        if File.directory?(entry) && ArtifactTargets::SKILL_FORBIDDEN_DIRS.include?(base)
          error(path, "directory skill must not contain #{base}/ (#{entry_rel}) " \
                      "(executable code is not supported yet; blocked on external scanner, see #43)")
        elsif File.file?(entry) && File.executable?(entry)
          error(path, "directory skill must not contain an executable file (#{entry_rel}) " \
                      "(executable code is not supported yet; blocked on external scanner, see #43)")
        end
      end

      # directory skill は SKILL.md を entrypoint として必ず持つ (M-01)。build は directory
      # skill の SKILL.md を生成しない (copy_directory_asset が verbatim コピー) ため、無いと
      # entrypoint 欠落の inert skill が配布される。frontmatter は validate_source が成功した
      # 後に target 別の共通入口で検証する。
      unless File.file?(skill_md)
        error(path, "directory skill must contain a SKILL.md entrypoint")
      end

      check_git_ignored_entries(path, source)
    end

    # directory skill の配る範囲 (copy と build_id が見る範囲) に、git が無視する entry を置かせない (#998)。copy と
    # build_id は git を見ずに source の dir を写すので、無視される file (.DS_Store や *.log) を置いたまま build すると、
    # clean な checkout とは違う配布物と build_id ができる。黙って除かずに止め、置いた file に気づけるようにする。
    # tracked な file と、未追跡で無視されない file (開発中の新しい file) は今どおり配る。root の直下に .git が無い
    # (git の外の root や fixture) ときは git を起動せずに飛ばし、.git があるのに判定できないときは止める。
    # 上の既存の検査 (symlink・特殊 file・実行ビット・scripts/) は、この検査が中へ進まない dir でも省かない。
    def check_git_ignored_entries(path, source)
      failure = git_root_failure
      return if failure == :outside

      found, failure = failure ? [nil, failure] : git_ignored_entries(source.path.chomp("/").b)
      if failure
        error(path, "could not check git ignore rules for #{source.path} (#{failure})")
        return
      end
      found.each do |rel, type|
        error(path, "directory skill must not contain #{type == :directory ? 'a directory' : 'a file'} ignored by git " \
                    "(#{display_path(rel)}); remove it or stop ignoring it, it would be distributed")
      end
    end

    # source の dir (root からの相対、binary) の下で git が無視する entry を、[[相対 path, :file か :directory], ...] で
    # path の byte 順に返す。判定できないときは [nil, 理由]。深さごとに entry を集めて git に判定させ、次の深さへは、
    # 無視されない dir と、tracked な file を中に持つ dir だけで進む。無視される dir は 1 つで出し、中は読まない (中に
    # 読めない dir があっても、その dir の診断とほかの entry の診断を出すため)。
    def git_ignored_entries(dir_rel)
      tracked, failure = git_tracked_paths(dir_rel)
      return [nil, failure] if failure

      tracked_dirs = git_tracked_dirs(dir_rel, tracked)
      found = []
      level = [dir_rel]
      top = true
      until level.empty?
        candidates, subdirs, failure = git_ignore_level(level, top, tracked, tracked_dirs)
        return [nil, failure] if failure

        ignored = {}
        unless candidates.empty?
          ignored, failure = git_ignored_paths(candidates.map(&:first))
          return [nil, failure] if failure
        end
        found.concat(candidates.select { |rel, _type| ignored.key?(rel) })
        level = subdirs.reject { |rel| ignored.key?(rel) }
        top = false
      end
      [found.sort_by(&:first), nil]
    end

    # root が git の work tree の toplevel かを、Runner ごとに 1 回だけ調べる。:outside (root の直下に .git が無い)、
    # nil (toplevel)、判定できない理由の文字列のどれかを返す。toplevel と root は path の文字列でなく、stat の device と
    # inode で比べる (linked worktree、symlink を挟んだ相対の --root、大文字小文字を区別しない file system で、同じ場所を
    # 別と見ないため)。
    def git_root_failure
      return @git_root_failure if defined?(@git_root_failure)

      @git_root_failure = find_git_root_failure
    end

    def find_git_root_failure
      dot_git = File.join(@root, ".git")
      # .git は file (linked worktree) でも directory でもよい。壊れた symlink も「ある」と数え、判定できないとして止める。
      return :outside unless File.exist?(dot_git) || File.symlink?(dot_git)

      out, _code, failure = run_git("rev-parse --show-toplevel", ["-C", @root, "rev-parse", "--show-toplevel"])
      return failure if failure

      toplevel = out.delete_suffix("\n")
      return "git rev-parse --show-toplevel printed no path" if toplevel.empty?

      top = File.stat(toplevel)
      root = File.stat(@root)
      return nil if top.dev == root.dev && top.ino == root.ino

      "the git toplevel #{display_path(toplevel)} is not the root"
    rescue SystemCallError => e
      "could not stat the git toplevel or the root (#{e.class.name})"
    end

    # source の dir の下の tracked な path (root からの相対、binary) を集合 (Hash) で返す。名前は glob として読ませず
    # (--literal-pathspecs)、元の byte 列のまま完全一致で照合する。
    def git_tracked_paths(dir_rel)
      out, _code, failure = run_git("ls-files", ["--literal-pathspecs", "-C", @root, "ls-files", "-z", "--", dir_rel])
      return [nil, failure] if failure

      records = nul_records(out)
      return [nil, "git ls-files printed malformed output"] unless records

      [records.each_with_object({}) { |rel, set| set[rel] = true }, nil]
    end

    # tracked な file を中に持つ dir (source の dir より下。root からの相対、binary) の集合 (Hash)。
    def git_tracked_dirs(dir_rel, tracked)
      tracked_dirs = {}
      tracked.each_key do |rel|
        parent = rel
        while (slash = parent.rindex("/".b)) && slash > dir_rel.bytesize
          parent = parent.byteslice(0, slash)
          tracked_dirs[parent] = true
        end
      end
      tracked_dirs
    end

    # level の dir の直下から、git に判定させる entry を集める。[[root からの相対 path (binary), :file か :directory], ...] と、
    # 直下の dir の一覧と、判定できない理由 (読めないとき) を返す。top-level の asset.yml と予約の名前 (evals) は、種類に
    # よらず先頭の名前で除く (copy と build_id に合わせる)。tracked な file は渡さない。dir は、tracked な file を中に持つ
    # ときだけ渡さない。index に同じ名前の file があることは、dir を除く理由にしない (file を dir に置き換えたときに、中の
    # 無視される entry を見逃さないため)。symlink と特殊 file は辿らずに飛ばす (check_directory_no_symlinks が拒む)。
    def git_ignore_level(level, top, tracked, tracked_dirs)
      root = @root.b
      candidates = []
      subdirs = []
      level.each do |rel|
        Dir.children(File.join(root, rel)).map(&:b).sort.each do |name|
          next if top && (name == "asset.yml".b || ArtifactTargets::SKILL_NON_DEPLOY_DIRS.any? { |dir| name == dir.b })

          child = rel + "/".b + name
          stat = File.lstat(File.join(root, child))
          if stat.directory?
            candidates << [child, :directory] unless tracked_dirs.key?(child)
            subdirs << child
          elsif stat.file?
            candidates << [child, :file] unless tracked.key?(child)
          end
        end
      end
      [candidates, subdirs, nil]
    rescue SystemCallError => e
      [nil, nil, "could not read the source directory (#{e.class.name})"]
    end

    # 未追跡の entry を git check-ignore --no-index に渡し、ignore の規則に当たる path の集合 (Hash) を返す。index を見ない
    # ので、名前の ? や * を tracked な path との照合に使わない。dir は末尾の / を付けずに渡す (foo/* と !foo/keep.txt の
    # 組で、foo を無視されたと見ないため)。受けるのは、exit 1 で出力が空のときと、exit 0 で出力が渡した entry だけの
    # NUL で終わる列 (1 つ以上、空の要素なし) のときだけ。ほかは途中までの結果を捨てて判定できないとする。
    def git_ignored_paths(paths)
      out, code, failure = run_git("check-ignore", ["-C", @root, "check-ignore", "--no-index", "-z", "--stdin"],
                                   stdin_data: paths.map { |rel| rel + "\0".b }.join, ok_codes: [0, 1])
      return [nil, failure] if failure

      sent = paths.each_with_object({}) { |rel, set| set[rel] = true }
      records = code.zero? ? nul_records(out) : []
      well_formed = code.zero? ? records && !records.empty? && records.all? { |rel| sent.key?(rel) } : out.empty?
      return [nil, "git check-ignore printed malformed output (exit #{code})"] unless well_formed

      [records.each_with_object({}) { |rel, set| set[rel] = true }, nil]
    end

    # git の -z の出力 (NUL で終わる record の列) を分ける。空の出力は []。最後が NUL でない、空の record がある
    # (NUL が続く、NUL だけ) ときは nil。終端の NUL を 1 つだけ除いてから、空の要素も残して分ける (split は既定で末尾の
    # 空の要素を捨てるため)。
    def nul_records(out)
      return [] if out.empty?
      return nil unless out.end_with?("\0".b)

      body = out.byteslice(0, out.bytesize - 1)
      records = body.empty? ? ["".b] : body.split("\0".b, -1)
      records.any?(&:empty?) ? nil : records
    end

    # git を argv の配列で起動し (shell を通さない)、[stdout (binary), exit code, nil] か [nil, nil, 判定できない理由] を
    # 返す。子 process の環境からは GIT_KEPT_ENV 以外の GIT_ で始まる変数を外す。stderr は 1 行の契約に収まらないので
    # 出さない。
    def run_git(label, args, stdin_data: "", ok_codes: [0])
      env = ENV.keys.grep(/\AGIT_/).reject { |key| GIT_KEPT_ENV.include?(key) }.map { |key| [key, nil] }.to_h
      out, _err, status = Open3.capture3(env, "git", *args, stdin_data: stdin_data, binmode: true)
      return [nil, nil, "git #{label} was terminated by signal #{status.termsig}"] if status.signaled?
      return [nil, nil, "git #{label} did not exit normally"] unless status.exited?
      return [nil, nil, "git #{label} exited #{status.exitstatus}"] unless ok_codes.include?(status.exitstatus)

      [out, status.exitstatus, nil]
    rescue SystemCallError => e
      [nil, nil, "git could not be started (#{e.class.name})"]
    end

    # 名前は元の byte 列で照合し、表示だけを変える。UTF-8 として読めない名前と、制御文字 (改行など) を含む名前は
    # String#dump の形にして 1 行に収め、表示の変換で落ちないようにする。
    def display_path(bytes)
      text = bytes.dup.force_encoding(Encoding::UTF_8)
      return text if text.valid_encoding? && !text.match?(/[[:cntrl:]]/)

      text.dump
    end

    # plugin artifact になる asset の source を検証する。validate_source が error 無しで通した source (clean) だけを受け取り、
    # 未検証 path や symlink の先を読まない。plugin は OpenCode が import する単一の .js に限る
    # (.ts と directory は扱わない)。先頭が shebang か marker の prefix なら拒否し、build が
    # 前置する marker 行と合わせて file 全体が UTF-8 として正しいことをここで確かめる
    # (PluginMarker.parse は先頭行しか見ない, #295)。
    def check_plugin_source(data, path, source)
      targets = data["targets"]
      return unless targets.is_a?(Array)

      asset = { kind: data["kind"], compatibility: data["compatibility"] }
      plugin = targets.any? do |tool|
        tool.is_a?(String) && ArtifactTargets.resolve(asset, tool) == "plugin"
      end
      return unless plugin

      source_path = source.path
      if source.format == "directory"
        error(path, "plugin asset must be a single .js file, not a directory format")
        return
      end
      unless source_path.end_with?(".js")
        error(path, "plugin source must be a .js file, got #{source_path.inspect}")
        return
      end

      content = File.binread(File.join(@root, source_path))
      unless content.dup.force_encoding(Encoding::UTF_8).valid_encoding?
        error(path, "plugin source must be valid UTF-8: #{source_path}")
      end
      PLUGIN_FORBIDDEN_PREFIXES.each do |prefix|
        next unless content.start_with?(prefix.b)

        error(path, "plugin source must not start with #{prefix.inspect}: #{source_path}")
      end
    end

    # validate_source が error 無しで通した source (clean) だけを受け取り、未検証 path や symlink の先を読まない。
    # kind ではなく生成先で判定し、Codex の instruction には skill の必須項目を課さない。
    def check_skill_entrypoint(data, path, source)
      targets = data["targets"]
      return unless targets.is_a?(Array)

      asset = { kind: data["kind"], compatibility: data["compatibility"] }
      skill_targets = targets.select do |tool|
        TARGETS.include?(tool) && ArtifactTargets.resolve(asset, tool) == "skill"
      end
      return if skill_targets.empty?

      directory = source.format == "directory"
      skill_md = File.join(@root, source.path)
      check_skill_target_metadata_dirs(path, skill_md) if directory
      skill_md = File.join(skill_md, "SKILL.md") if directory
      return unless File.file?(skill_md)

      codex = skill_targets.include?("codex")
      validate_skill_entrypoint(path, skill_md, data["name"], required: codex,
                                require_description: codex, claude_skill: skill_targets.include?("claude-code"))
    end

    # 両 source 形式とも source を無改変で配る (build は frontmatter を生成しない。#376) ため、
    # 同じ境界で検証する (範囲の決め方は split_skill_source)。Codex に配る skill は
    # frontmatter (name と description) が必須で、Claude-only は省略できる。
    # frontmatter 不在は source による identity 主張が無く、Claude-only の skill は
    # loader が directory 名へ fallback するため name 照合を行わない。
    # frontmatter で別 identity を宣言すると「レビューされた identity ≠ 実配備 identity」に
    # なるため、manifest name との一致を必須にする (#43 の外部 skill 配布で効く供給側ギャップ)。
    # YAML を読めない場合は target parser との identity 解釈差を fail-closed で止める。
    def validate_skill_entrypoint(path, skill_md, manifest_name, required:, require_description:, claude_skill:)
      source_path = rel(skill_md)
      content = File.read(skill_md, encoding: Encoding::UTF_8)
      unless content.valid_encoding?
        error(path, "#{source_path} must be valid UTF-8")
        return
      end
      # 範囲の判定に依らず、file の全体に当てる (#1095)。
      check_claude_skill_features(path, source_path, content) if claude_skill
      frontmatter, problem = split_skill_source(content)
      if problem
        error(path, "#{source_path} #{problem}")
        return
      end
      if frontmatter.nil?
        error(path, "Codex #{source_path} must contain YAML frontmatter with name and description") if required
        return
      end
      fm = begin
        # 1 文書・明示の marker なし・重複 key なし (YamlUtil.load_frontmatter, #427 の 4)
        YamlUtil.load_frontmatter(frontmatter, skill_md)
      rescue Psych::Exception => e
        error(path, "#{source_path} frontmatter has a YAML error: #{e.message}")
        return
      end
      unless fm.is_a?(Hash)
        error(path, "#{source_path} frontmatter must be a YAML mapping")
        return
      end
      check_skill_frontmatter_keys(path, source_path, fm, claude_skill: claude_skill)
      fm_name = fm["name"]
      unless fm_name.is_a?(String) && !fm_name.strip.empty?
        error(path, "#{source_path} frontmatter must declare a non-empty string name")
        return
      end
      if manifest_name.is_a?(String) && fm_name != manifest_name
        error(path, "#{source_path} frontmatter name #{fm_name.inspect} does not match manifest name #{manifest_name.inspect}")
      end
      if require_description && !(fm["description"].is_a?(String) && !fm["description"].strip.empty?)
        error(path, "Codex #{source_path} frontmatter must declare a non-empty string description")
      end
    end

    # source の frontmatter の範囲を決め、[frontmatter の中身, 問題の説明] を返す。frontmatter が無ければ中身は nil。
    # 始まりと終わりの形を 1 つに限り、それ以外は、読む側によって範囲が変わりうるので問題として返す (#1095)。
    # 終わりは、最初に現れる `---` が LF の直後から始まる 1 行であること。値やコメントの中の `---` も拒む
    # (先に現れたほうを終わりと読む側がありうる)。本文の `---` は、終わりより後なので見ない。
    def split_skill_source(content)
      opening = content[SKILL_FRONTMATTER_OPENING]
      if opening.nil?
        return [nil, nil] if content.match?(SKILL_PLAIN_START)

        return [nil, "must start with a line that is exactly --- or with visible text " \
                     "(no empty file, blank line, indentation, BOM, or leading hyphen)"]
      end

      rest = content[opening.length..-1]
      close = rest.index("---")
      return [nil, "frontmatter is missing its closing --- marker"] if close.nil?
      unless (close.zero? || rest[close - 1] == "\n") && rest[(close + 3)..-1].match?(/\A\r?\n/)
        return [nil, "frontmatter must end at the first --- after its opening, alone on a line that ends with a " \
                     "line break (no indentation, trailing text, or --- inside a value or comment)"]
      end
      [rest[0...close], nil]
    end

    # shared の skill source は target metadata を所有しない (#217)。frontmatter の key は
    # SKILL_FRONTMATTER_KEYS だけを許し、それ以外は target によらず fail-closed で拒否する。
    # Claude Code に配る skill の allowed-tools / hooks は native の事前許可と実行面なので、
    # #233 の診断で報告する (同じ key を allowlist の診断と二重にしない)。
    def check_skill_frontmatter_keys(path, source_path, frontmatter, claude_skill:)
      (frontmatter.keys - SKILL_FRONTMATTER_KEYS).each do |key|
        if claude_skill && CLAUDE_NATIVE_SKILL_FIELDS.include?(key)
          error(path, "#{source_path}: unsupported Claude Code skill feature: #{key} (see #233)")
        else
          error(path, "#{source_path}: unsupported skill frontmatter key: #{key.inspect} " \
                      "(allowed: #{SKILL_FRONTMATTER_KEYS.join(', ')}; see #217)")
        end
      end
    end

    # directory skill の top-level の target metadata dir (Codex の agents/openai.yaml 等) も
    # frontmatter と同じく shared source に置かせない (#217)。下の階層には skill の入口がないため (#1144)、
    # host が metadata を読む場所もない。大文字小文字を区別しない file system に配ると
    # 同じ dir として読まれるため、名前は大文字小文字を無視して比べる。
    def check_skill_target_metadata_dirs(path, dir)
      Dir.children(dir).sort.each do |entry|
        next unless entry.valid_encoding? && SKILL_TARGET_METADATA_DIRS.any? { |name| entry.casecmp?(name) }

        full = File.join(dir, entry)
        next unless File.directory?(full)

        error(path, "#{rel(full)}/: unsupported skill target metadata directory " \
                    "(shared source does not own target metadata; see #217)")
      end
    end

    # native の shell 実行は prose ではない。未対応なので承認で迂回させない (#233)。
    # 事前許可 (allowed-tools) と hooks は check_skill_frontmatter_keys が拒否する。
    def check_claude_skill_features(path, source_path, content)
      if claude_dynamic_command?(content)
        error(path, "#{source_path}: unsupported Claude Code skill feature: dynamic shell command (see #233)")
      end
    end

    # Claude は通常の inline-code span を除いて inline command を探すが、code fence 全体は
    # 除外しない。fenced command には改行無しの形もある (2.1.259 の parser と公式 docs を照合)。
    def claude_dynamic_command?(body)
      fenced = body.scan(/```!(.*?)```/m)
      inline_body = body.gsub(/`[^`\n]+`/) do |span|
        offset = Regexp.last_match.begin(0)
        previous = offset.zero? ? nil : body[offset - 1]
        %w[! `].include?(previous) ? span : "`#{' ' * (span.length - 2)}`"
      end
      inline = inline_body.scan(/(?:\A|#{CLAUDE_DYNAMIC_SPACE})!`([^`]+)`/)
      (fenced + inline).any? { |match| !match.first.match?(/\A#{CLAUDE_DYNAMIC_SPACE}*\z/) }
    end

    # asset source の入れ子・重複所有を fail-closed で禁止する (#177 / H-01)。
    # directory asset の source dir 配下に、その asset 自身の root manifest 以外の manifest が
    # あると、子 manifest が独立 asset として発見・build・register される一方、injection scan
    # では親の evals/ prefix で leak_only 扱いになり攻撃文字列が無検査で通る。medium finding の
    # 所有も最初にマッチした親 asset に誤帰属する。source の包含関係を禁じてこの前提ごと断つ。
    def check_nested_asset_sources(manifests)
      # directory asset の source dir = その manifest (asset.yml) の置かれた dir
      # (validate_source が「directory manifest は自分の dir を指す」ことを保証する)。
      # asset.yml 以外で directory 形式を宣言した manifest (validate_source が拒む) も root に数え、
      # その下の manifest を入れ子として出す (#427 の 2)。
      dir_roots = (manifests.select { |m| File.basename(m) == "asset.yml" }.map { |m| File.dirname(m) } +
                   @directory_roots).uniq
      manifests.each do |m|
        dir_roots.each do |root_dir|
          # root_dir 自身の root manifest (root_dir/asset.yml) は自己なので除外する。
          next if File.dirname(m) == root_dir && File.basename(m) == "asset.yml"
          next unless m.start_with?("#{root_dir}/")

          error(m, "asset manifest is nested inside directory asset #{root_dir.inspect}; " \
                   "nested or overlapping asset sources are not allowed")
        end
      end
    end

    # 1 つの target に instruction artifact を生成する asset は高々 1 個。
    # 複数あると CLAUDE.md / AGENTS.md をどの asset で生成するか決まらない
    # (後勝ち上書きを防ぐ)。
    def check_instruction_uniqueness
      @instruction_targets.each do |tool, paths|
        next if paths.size < 2

        paths.sort.each do |path|
          others = (paths - [path]).sort.join(", ")
          error(path, "multiple instruction assets target #{tool} (also: #{others}); only one allowed")
        end
      end
    end

    # shared/<category>/ 直下の asset source に manifest が無いものを検出する。
    # sidecar は「拡張子を除いた同名」で対応づくため、拡張子違いの同名 source が同じ
    # sidecar に相乗りして manifest 欠落検出を逃れられる。相乗りは error にする (#149)。
    def check_sources_have_manifests
      ASSET_CATEGORIES.each do |category|
        dir = File.join(@root, "shared", category)
        next unless File.directory?(dir)

        sidecar_sources = Hash.new { |h, k| h[k] = [] }
        Dir.children(dir).sort.each do |entry|
          next if entry.start_with?(".")
          next if NON_ASSET_BASENAMES.include?(entry)
          next if entry.end_with?(".asset.yml")

          full = File.join(dir, entry)
          if File.directory?(full)
            unless File.file?(File.join(full, "asset.yml"))
              error(rel(full), "directory asset is missing asset.yml")
            end
          else
            sidecar = File.join(dir, "#{sidecar_stem(entry)}.asset.yml")
            if File.file?(sidecar)
              sidecar_sources[sidecar] << full
            else
              error(rel(full), "asset source is missing sidecar manifest #{File.basename(sidecar)}")
            end
          end
        end

        sidecar_sources.each do |sidecar, sources|
          next if sources.size < 2

          sources.each do |source|
            others = (sources - [source]).map { |s| File.basename(s) }.join(", ")
            error(rel(source),
                  "multiple asset sources share sidecar manifest #{File.basename(sidecar)} (also: #{others})")
          end
        end
      end
    end
  end

  def self.main(argv)
    opts = Cli.parse(argv, usage: USAGE, bool_flags: %w[--quiet], value_flags: %w[--root])
    return 0 if opts == :help

    root = opts["--root"] || Cli::DEFAULT_ROOT
    quiet = opts.key?("--quiet")

    count, errors = Runner.new(root).run
    errors.each { |line| puts line }
    if errors.empty?
      puts "ok: #{count} manifest(s) validated" unless quiet
      0
    else
      warn "#{errors.size} error(s) in #{count} manifest(s)"
      1
    end
  end

  USAGE = "usage: check-manifests.sh [--root DIR] [--quiet]"
end

exit CheckManifests.main(ARGV) if $PROGRAM_NAME == __FILE__
