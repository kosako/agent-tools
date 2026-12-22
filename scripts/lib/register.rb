#!/usr/bin/env ruby
# frozen_string_literal: true

# register: shared assets を検証し、catalog に登録状態を記録する。
# Spec: docs/register-catalog.md (catalog_version 4)
#
# - 副作用は generated/catalog.json の書き込みのみ。
# - gate は build と同じ: manifest error / high finding で fail し、catalog を更新しない。
# - medium finding は manifest の review.human_review と asset 単位で突き合わせる。
# - 外部依存ゼロ、network access なし。

require "json"
require "fileutils"

require_relative "assets"
require_relative "gate"
require_relative "check_injection"
require_relative "build"
require_relative "artifact_targets"
require_relative "cli"

module Register
  class Error < StandardError; end

  class Runner
    def initialize(root)
      @root = File.expand_path(root)
    end

    # catalog hash を返す。gate violation は Error を raise し、catalog は書かない。
    def run
      # 致命 gate は build と共有する (docs/register-catalog.md)。gate が作った injection の finding と manifest の
      # 一覧を使い回し、同じ検査を走らせ直さない (#569)。
      gate = Gate.evaluate(@root)
      unless gate.pass?
        gate.errors.each { |line| warn line }
        raise Error, "fatal gate failed; catalog not updated"
      end

      findings = gate.findings
      assets = gate.assets.map { |a| a.merge(flagged: false) }
      mediums = findings.select { |f| f.risk == "medium" }
      assign_findings(assets, mediums)

      {
        "catalog_version" => ArtifactTargets::CATALOG_VERSION,
        "assets" => assets.flat_map { |a| catalog_entries(a) },
      }
    end

    # 出力の経路 (generated/ と catalog.json) に symlink があるか、catalog.json が regular file で
    # なければ、書かずに Build::OutputPathError で止める (build と同じ検査, #386)。
    def write(catalog)
      path = File.join(@root, ArtifactTargets::CATALOG_PATH)
      Build.guard_output_file!(@root, path)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate(catalog) + "\n")
    end

    private

    # medium finding の path を asset の source path / manifest path に対応づける。所有する asset が
    # 複数あれば、そのすべてに flag を付ける (fail-closed。check-manifests が重複所有を拒むので通常は 1 つ。
    # #427 の 3)。
    def assign_findings(assets, mediums)
      mediums.each do |finding|
        owners = assets.select { |a| owns_path?(a, finding.path) }
        if owners.empty?
          raise Error, "medium finding on #{finding.path}, which is not part of any asset; " \
                       "clean the file or move it out of shared/"
        end

        warn finding.to_s
        owners.each { |asset| asset[:flagged] = true }
      end
    end

    def owns_path?(asset, path)
      source = asset[:source]["path"]
      path == source ||
        path == asset[:manifest_path] ||
        path.start_with?("#{source.chomp('/')}/")
    end

    # asset を target ごとの catalog entry (target-artifact 単位) に展開する。
    # review 観点の registration は asset 単位で決まり、buildable でない
    # target-artifact は "unsupported" にして registered != buildable を防ぐ。
    def catalog_entries(asset)
      review_needed = review_needed?(asset)
      # source content の決定的 hash。target に依らない。doctor の鮮度判定に使う。
      build_id = Build.build_id_for(@root, asset[:source]["path"], asset[:source]["format"])
      warn_stale_approval(asset, build_id) if review_needed
      # 登録判断 (risk / review / targets) は manifest に依存する。manifest の digest を
      # entry に記録し、reader (sync / doctor) が register 後の manifest 変更を検出できる
      # ようにする (#148)。
      manifest_digest = Assets.manifest_digest(@root, asset[:manifest_path])

      (asset[:targets] || []).map do |tool|
        artifact_kind = ArtifactTargets.resolve(asset, tool)
        warn_kind_mismatch(asset, build_id, artifact_kind, tool) if review_needed
        review_registration =
          if !review_needed
            "registered"
          elsif approval_effective?(asset, build_id, artifact_kind)
            "registered"
          else
            "human_review_required"
          end
        registration = ArtifactTargets.buildable?(asset, tool) ? review_registration : "unsupported"
        entry_for(asset, tool, artifact_kind, build_id, manifest_digest, registration)
      end
    end

    # 宣言 risk の medium / unknown も human review 必須として扱う。
    # script artifact は実行コードの配布で、静的 gate が当てられるのは injection 文言の
    # regex のみ (コードの悪性は検査できない)。directory skill の scripts/ を #43 まで
    # fail-closed にしているのと対称に、risk によらず承認を要求する (承認の根拠は
    # docs/register-catalog.md の「承認の意味と根拠」)。plugin も同じ:
    # 置いた時点で OpenCode の process の中で動く実行コードになる (#295)。判定は manifest の
    # kind でなく resolve 後の artifact_kind で行う (compatibility override で任意 kind を
    # script 配布にできるため、kind 基準では迂回できてしまう)。
    def review_needed?(asset)
      asset[:flagged] ||
        ArtifactTargets.resolves_any?(asset, "script") ||
        ArtifactTargets.resolves_any?(asset, "plugin") ||
        asset[:declared_risks].any? { |r| %w[medium unknown].include?(r) }
    end

    # 承認 identity は (内容 = build_id, 配布形態 = artifact_kind) の対 (#148, #184)。
    # 内容のみの束縛だと、source 不変のまま kind を script に変えて「skill として承認した
    # source を実行ファイルとして配布」でき、再レビューなしで意味が変わる穴が残る。
    # artifact_kind は tool ごとに解決されるため、承認の有効性も tool 単位で判定する。
    def approval_effective?(asset, build_id, artifact_kind)
      asset[:human_review] == "approved" &&
        asset[:approved_build_id] == build_id &&
        asset[:approved_artifact_kind] == artifact_kind
    end

    # 内容 (build_id) が承認時と変わった asset への再レビュー案内 (asset 単位・target loop 外)。
    def warn_stale_approval(asset, build_id)
      return unless asset[:human_review] == "approved" && asset[:approved_build_id] != build_id

      warn "#{asset[:name]}: human_review is approved but review.approved_build_id does not " \
           "match current build_id #{build_id}; re-review the content and update approved_build_id"
    end

    # 配布形態 (artifact_kind) が承認時と違う target への再レビュー案内。build_id が一致する
    # ときだけ出す (両方不一致なら stale 警告が既に出ており、二重に案内しない)。
    def warn_kind_mismatch(asset, build_id, artifact_kind, tool)
      return unless asset[:human_review] == "approved" &&
                    asset[:approved_build_id] == build_id &&
                    asset[:approved_artifact_kind] != artifact_kind

      warn "#{asset[:name]}: human_review is approved but review.approved_artifact_kind " \
           "#{asset[:approved_artifact_kind].inspect} does not match resolved artifact_kind " \
           "#{artifact_kind.inspect} for #{tool}; re-review the distribution form and " \
           "update approved_artifact_kind"
    end

    # catalog entry の 1 行分。キー順は catalog.json の byte 表現に直結するため変えない。
    def entry_for(asset, tool, artifact_kind, build_id, manifest_digest, registration)
      {
        "name" => asset[:name],
        "target" => tool,
        "artifact_kind" => artifact_kind,
        "kind" => asset[:kind],
        "visibility" => asset[:visibility],
        "source" => asset[:source],
        "build_id" => build_id,
        "manifest_path" => asset[:manifest_path],
        "manifest_digest" => manifest_digest,
        "checks" => {
          "manifest_validation" => "pass",
          "prompt_injection_static" => asset[:flagged] ? "human_review" : "pass",
        },
        "registration" => registration,
      }
    end

  end

  def self.main(argv)
    opts = Cli.parse(argv, usage: USAGE, bool_flags: %w[--quiet], value_flags: %w[--root])
    return 0 if opts == :help

    root = opts["--root"] || Cli::DEFAULT_ROOT
    quiet = opts.key?("--quiet")

    runner = Runner.new(root)
    begin
      catalog = runner.run
    rescue Error => e
      warn "fail: #{e.message}"
      return 1
    end

    begin
      runner.write(catalog)
    rescue Build::OutputPathError => e
      warn "fail: #{e.message}"
      return 1
    end
    entries = catalog["assets"]
    registered = entries.count { |a| a["registration"] == "registered" }
    pending = entries.count { |a| a["registration"] == "human_review_required" }
    unsupported = entries.count { |a| a["registration"] == "unsupported" }
    unless quiet
      msg = "ok: catalog written (#{registered} registered, #{pending} human review required"
      msg += ", #{unsupported} unsupported" if unsupported.positive?
      puts "#{msg})"
    end
    pending.zero? ? 0 : 3
  end

  USAGE = "usage: register.sh [--root DIR] [--quiet]"
end

exit Register.main(ARGV) if $PROGRAM_NAME == __FILE__
