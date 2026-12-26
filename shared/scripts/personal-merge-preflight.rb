#!/usr/bin/env ruby
# frozen_string_literal: true

# personal-merge-preflight: 個人 project の PR を agent が merge してよいかを、運用 instruction の「個人 project の GitHub の
# 操作と merge」(#563) の条件で確かめる (#662)。判定だけで、merge も書き込みもしない。確かめるのは次のとおり。
#
# 1. 対象: repo の owner の type が User で、その login が gh で認証している user の login と一致する。外れたら、ほかの
#    条件は見ない (agent が merge してよい repo ではない)。
# 2. PR の状態: open で、merge されていない。label `merge-hold` が付いていない (仮決めの規則で人の確認を待つ PR の目印。
#    #1031)。
#    作者 (#1091): PR の作者が gh で認証している user 自身か、routing が答えた bot の account で、head が base と同じ repository に
#    ある。routing の結果に頼らず、ここで読んだ PR の応答で見る。外れる PR は人が review して merge する。
# 3. routing: 同じ directory の personal-review-routing-preflight を、PR の今の base / head に固定して起動し
#    (`--expect-base` / `--expect-head`)、exit 0 (author を単一の AI か表の bot と判定した) と reviewer を読む。bot という
#    答えと PR の作者が食い違えば、routing は確定していないとする。
# 4. review の結果: gh で認証している user のコメントのうち、最後の結果コメントの候補 (決まった 3 行のどれかに近い行を持つ
#    もの。RESULT_NEAR) を読む。
#    同じ directory の personal-work-marker-check --kind review-result で形が合い (exit 0)、見出しの reviewer が routing の
#    reviewer と合い (bot(dependabot) の PR では personal-dependabot-pin-check も可)、verdict が APPROVE で、Target の行が
#    今の PR と合う。合うとは、base ref と head が同じで、review の base OID と head の merge-base が、base の branch の今の
#    先端と head の merge-base と同じこと (base を付け替えた・親の branch を rebase した・commit を足したときは合わない)。
#    さらに、Independence の行が routing と合う (#668)。見出しが personal-dependabot-pin-check の結果は
#    `deterministic check (dependabot pin)`、それ以外は `cross-review verified (author=<routing の author>)` のときだけ合う。
#    second-opinion only・human review・not-established・別の author の cross-review verified は、独立した承認として
#    扱わない (review-output-contract)。
# 5. CI: base の branch の今の先端の `.github/repo-baseline.json` の `required_checks` を必要な集合とし、head の check-runs で
#    各 check が completed かつ success (file か key が無ければ not ok。file が不正なら判定できない。読み方は
#    personal-repo-baseline と personal-dependabot-pin-check と同じで、test で一致を固定する)。
#    同じ file に `local_checks` があれば、同じ directory の personal-local-checks verify も success であることを求める
#    (#1061)。両方あれば両方を求め、`local_checks` だけなら `required_checks` は無くてよい。宣言のある repo では、
#    head が base の branch の先端を含まない PR と、この file を変える PR は not ok。宣言を足す PR も not ok (file を変える PR と
#    宣言を足す PR は、人が merge する)。中身の形は personal-local-checks だけが見る。
# 6. merge state: 最後に読んだ `pulls/<n>` の mergeable_state が clean。unknown (GitHub がまだ計算していない) は判定できない。
# 7. snapshot: 最初と最後に `pulls/<n>` と base の branch の先端を読み、head・base (repository を含む)・作者・コメントの数・
#    label `merge-hold` の有無が動いていないこと。
#
# 結果コメントは agent が gh で認証した user として投稿したものだけを読み、本文は出力に載せない (コメントの id・閉じた表の
# label・規則の形に合う check の名前と OID だけを出す)。他の author のコメントは、同じ形でも読まない (運用 instruction の
# 「外部入力の信頼境界」)。
#
# 使い方: personal-merge-preflight <PR番号> --repo owner/repo (--repo は必須。merge の command にも同じ値を渡す)
# 出力: 条件ごとの label の行 (stdout)。merge してよいときは、最後の 2 行が `head: <full の OID>` と
# `merge-preflight: ok`。merge の `--match-head-commit` には、この head を渡す。
# 依存: gh (認証済み)。読み取りは REST の GET だけ (user、repos/<r>、pulls/<n>、issues/<n>/comments、git/ref/heads/<ref>、
# compare、git/commits、git/trees、contents、commits/<sha>/check-runs)。API の呼び出しは 1 回の実行で 88 回まで (隣の script の分は数えない)。
# exit: 0 = merge してよい / 1 = 条件を満たさない (理由は stdout の label。merge しない) / 2 = usage・gh の失敗・判定できない
# (応答の形が外れる、検査の途中で PR が動いた、mergeable_state が unknown、隣の script が無いか判定できない)。

require "digest"
require "erb"
require "json"
require "open3"
require "uri"

# C locale でも、読む text を UTF-8 として扱う (#432)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module MergePreflight
  NAME = "personal-merge-preflight"
  EXIT_OK = 0
  EXIT_NOT_OK = 1
  EXIT_ERROR = 2

  ROUTING_NAME = "personal-review-routing-preflight"
  MARKER_NAME = "personal-work-marker-check"
  LOCAL_CHECKS_NAME = "personal-local-checks"
  # PR の応答の url の先頭。github.com の API から読んだことを見る。
  GITHUB_API_URL = "https://api.github.com/"
  # personal-local-checks verify の stdout の全体と、label の閉じた表 (exit 0 は success だけ、ほかは exit 1)。
  LOCAL_CHECKS_LINE = /\Alocal-checks: (?<label>[a-z-]+)\n\z/.freeze
  LOCAL_CHECKS_LABELS = %w[not-personal not-private undeclared missing other-user stale-declaration pending failure
                           run-mismatch success].freeze

  REPO_RE = %r{\A[\w.-]+/[\w.-]+\z}.freeze
  SHA_RE = /\A[0-9a-f]{40}\z/.freeze
  # 出力にそのまま載せてよい base の branch の名前 (外れる名前も受け付けるが、出力では名前を出さない。URL には
  # percent-encode して埋める)。
  SAFE_BRANCH_RE = %r{\A[A-Za-z0-9_][A-Za-z0-9_./-]{0,99}\z}.freeze
  MAX_API_CALLS = 88
  PER_PAGE = 100
  MAX_COMMENT_BODY = 1024 * 1024

  # 結果コメントの決まった行 (docs/work-markers.md の v4)。personal-work-marker-check の形と同じで、ここでは値を取り出す
  # ために名前つきの group を持つ (test で同じ形であることを固定する)。
  RESULT_HEADING = /\A## 📋 レビュー結果（by (?<reviewer>Codex|Claude|personal-dependabot-pin-check)）/
  VERDICT_LINE = /\A\*\*Review process verdict: (?<verdict>REJECT|Warning|APPROVE)\*\*[ \t]*\z/
  TARGET_LINE = %r{\A\*\*Target: base (?<ref>\S+) (?<base>[0-9a-f]{40}) / head (?<head>[0-9a-f]{40})\*\*[ \t]*\z}
  # 独立性の行 (v4、#668)。行の先頭からの `**Independence:` で始まる行がちょうど 1 つあり、値が表のどれかであることは
  # personal-work-marker-check が確かめる。ここでも同じ形 (INDEPENDENCE_SHAPE) で行を選び、ちょうど 1 つのときだけ値を取り出す
  # (2 つの script が別の行を読まないため。#678 の review の F1)。
  INDEPENDENCE_SHAPE = /\A\*\*Independence:/
  INDEPENDENCE_LINE = /\A\*\*Independence: (?<value>.+?)\*\*[ \t]*\z/
  PIN_CHECK_HEADING = "personal-dependabot-pin-check"
  PIN_CHECK_INDEPENDENCE = "deterministic check (dependabot pin)"
  # 結果コメントの候補を見分ける形 (#665 の review の F1・F4・F7)。候補は「決まった 3 行 (見出し・verdict・Finding summary)
  # のどれかに近い行を持つコメント」で、近い行とは、行の頭 (空白・引用・list・番号・太字や code の印の後) に、見出しの印 `#`
  # に続く `レビュー結果`、または `Review process verdict` か `Finding summary` の label とコロンがある行。行は NFKC にし、
  # 書式文字 (BOM・ゼロ幅の文字など) と異体字の選択子を除いてから見る (絵文字・空白・括弧・全角・太字・list・字下げの揺れを
  # 問わない)。崩れた結果を読み飛ばして前の結果を使わないため、検査が受け付ける形はすべて候補になる。一方、普通の文の中の
  # 言及 (「レビュー結果を確認した」など) は行の形が違うので候補にせず、merge してよい PR を規則に無い理由で止めない。
  LINE_HEAD = %q{[\s>*_`+\-\d.)]*}
  RESULT_NEAR = [
    /\A#{LINE_HEAD}#+[^\p{L}]*レビュー結果/,                       # 見出し
    /\A#{LINE_HEAD}review\s*process\s*verdict[\s*_`]*:/i,          # verdict の行
    /\A#{LINE_HEAD}finding\s*summary[\s*_`]*:/i,                   # Finding summary の行
  ].freeze
  IGNORABLE = /[\p{Cf}\u{FE00}-\u{FE0F}]/.freeze

  # routing preflight の最後の行。author と reviewer は閉じた表 ROUTES の組で、commit は 1 つ以上 (外れたら判定できない)。
  ROUTING_LINE = /\Areviewer: (?<reviewer>codex|claude) \(author=(?<author>[a-z]+(?:\([a-z]+\))?), (?<count>\d+) commit\(s\)\)\z/
  # author の label と reviewer の閉じた表 (personal-review-request の「レビュアーの決定」の表。正本は routing preflight)。
  ROUTES = {
    "claude" => "codex", "codex" => "claude", "opencode(anthropic)" => "codex", "opencode(openai)" => "claude",
    "opencode(other)" => "claude", "bot(dependabot)" => "claude",
  }.freeze
  # routing の bot の label と、その account (login・数値の id・type)。正本は routing preflight の BOTS (test で一致を固定する)。
  BOT_ACCOUNTS = { "bot(dependabot)" => ["dependabot[bot]", 49_699_333, "Bot"] }.freeze
  # routing の reviewer と、結果の見出しの reviewer の対応。bot(dependabot) の PR では pin-check の結果も使える (#553 の C)。
  HEADING_FOR = { "codex" => %w[Codex], "claude" => %w[Claude] }.freeze
  BOT_EXTRA_HEADINGS = { "bot(dependabot)" => %w[personal-dependabot-pin-check] }.freeze

  # 仮決めの規則で review で止めた PR に付ける label (運用 instruction の「待ちと判断の伝え方」。#1031)。外すのは、人が
  # merge してよいと伝えた後だけ。GitHub の label の名前は大文字と小文字を区別しないので、比べるときもそろえる。
  HOLD_LABEL = "merge-hold"

  # GitHub の mergeable_state の閉じた表 (clean 以外は merge しない)。表に無い値は other と出す。
  MERGE_STATES = %w[clean unknown blocked behind dirty draft unstable has_hooks].freeze

  # base の repo-baseline.json の読み方は personal-repo-baseline と personal-dependabot-pin-check と同じ (#573)。script は
  # 1 file ずつ配備されるので code は共有せず、同じ本文の組を当てる test で一致を固定する。
  BASELINE_PATH = ".github/repo-baseline.json"
  BASELINE_MAX = 64 * 1024
  # Git の tree の項目のうち、通常の file の mode。
  REGULAR_MODES = %w[100644 100755].freeze
  # Git の tree の項目の mode (GitHub の 6 桁の書き方)。設定 file とその directory で、ほかの mode は受け付けない。
  DIRECTORY_MODE = "040000"
  TREE_MODES = [*REGULAR_MODES, "120000", DIRECTORY_MODE, "160000"].freeze
  MODE_RE = /\A[0-7]{6}\z/.freeze
  BASELINE_KEYS = %w[skip required_checks local_checks].freeze
  BASELINE_SKIPPABLE = %w[dependabot_yml].freeze
  # 出力にそのまま載せてよい check の名前 (personal-dependabot-pin-check と同じ形)。外れる名前も、baseline が受け付けるなら
  # 確かめる (受け付ける条件は baseline の規則のまま。規則を狭めない)。出力では名前の代わりに番号を出す。
  SAFE_CHECK_NAME_RE = %r{\A[A-Za-z0-9_][A-Za-z0-9 _.()/,:+-]{0,99}\z}.freeze

  class UsageError < StandardError; end
  # gh の失敗・応答の形の外れ・途中の変化・隣の script の失敗 (判定できない。exit 2)。
  class RunError < StandardError; end
  # repo-baseline.json の形や中身が不正 (gh の失敗は含まない)。
  class BaselineError < RunError; end
  class BaselineDuplicateKeyError < StandardError; end
  # 同じ key が重なったら、後の値で前の値を消さずに不正にする (JSON.parse は既定で後の値を残す)。
  class BaselineStrictHash < Hash
    def []=(key, value)
      raise BaselineDuplicateKeyError if key?(key)

      super
    end
  end

  # GitHub の API を gh で読む (GET だけ)。回数に上限を置く。stderr は gh の固定の文言だけを見て 404 を分ける。
  class GitHubApi
    attr_reader :calls

    def initialize
      @calls = 0
    end

    def get(path, allow_404: false)
      raise RunError, "API の呼び出しが上限の #{MAX_API_CALLS} 回を超える" if @calls >= MAX_API_CALLS

      @calls += 1
      out, err, status = begin
        Open3.capture3("gh", "api", path, in: File::NULL)
      rescue SystemCallError
        raise RunError, "gh を起動できません"
      end
      unless status.success?
        return nil if allow_404 && err.include?("HTTP 404")

        raise RunError, "gh api が失敗しました (PR 番号 / 認証 / --repo を確認)"
      end
      obj = begin
        JSON.parse(out)
      rescue JSON::ParserError
        raise RunError, "gh の応答を JSON として解釈できません"
      end
      raise RunError, "gh の応答の形が外れます (成功の応答の本文が null)" if obj.nil?

      obj
    end
  end

  # 条件ごとの結果を集める。ok でない label が 1 つでもあれば not ok。
  class Report
    attr_reader :lines

    def initialize
      @lines = []
      @ok = true
    end

    def add(ok, text)
      @ok &&= ok
      @lines << text
    end

    def ok?
      @ok
    end
  end

  module_function

  def usage
    "usage: #{NAME} <PR番号> --repo owner/repo"
  end

  def run(argv)
    pr_number, repo = parse_args(argv)
    report = check(GitHubApi.new, repo, pr_number, script_dir)
    report.lines.each { |line| $stdout.puts line }
    if report.ok?
      $stdout.puts "merge-preflight: ok"
      EXIT_OK
    else
      $stdout.puts "merge-preflight: not ok"
      EXIT_NOT_OK
    end
  rescue UsageError => e
    $stderr.puts "#{NAME}: #{e.message}"
    $stderr.puts usage
    EXIT_ERROR
  rescue RunError => e
    $stderr.puts "#{NAME}: error: #{e.message}"
    EXIT_ERROR
  rescue StandardError, SystemStackError => e
    $stderr.puts "#{NAME}: unexpected error (#{e.class})"
    EXIT_ERROR
  end

  def parse_args(argv)
    args = argv.dup
    i = args.index("--repo")
    raise UsageError, "--repo owner/repo を付けてください (merge の command にも同じ値を渡す)" if i.nil?

    repo = args[i + 1]
    raise UsageError, "--repo は owner/repo 形式で指定してください" if repo.nil? || !repo.match?(REPO_RE) || repo.start_with?("-")

    args.slice!(i, 2)
    raise UsageError, "PR 番号は数字だけで指定してください" unless args.size == 1 && args[0].match?(/\A\d+\z/)

    [args[0], repo]
  end

  def script_dir
    File.dirname(File.realpath(__FILE__))
  end

  # 検査の本体。Report を返す。判定できないときは RunError。
  def check(api, repo, pr_number, dir)
    base_path = "repos/#{repo}"
    report = Report.new

    login, own_id = read_self(api)
    owner = read_owner(api, base_path)
    unless owner[:type] == "User" && owner[:login] == login
      report.add(false, "owner: not-personal (owner が gh で認証している user の個人の account ではない。merge は人に確認する)")
      return report
    end
    report.add(true, "owner: ok")

    pull = read_pull(api, base_path, pr_number)
    tip = read_branch_tip(api, base_path, pull[:base_ref])
    report.add(true, "target: base #{display_branch(pull[:base_ref])} #{tip} / head #{pull[:head_sha]}")
    unless pull[:state] == "open" && !pull[:merged]
      report.add(false, "pr: not-open")
      return report
    end
    report.add(!pull[:held], pull[:held] ? "hold: labeled (label #{HOLD_LABEL} が付いている。人が merge するか、merge してよいと伝えるまで待つ)" : "hold: none")

    author = author_label(pull, own_id)
    check_author(report, author, pull)

    routing = run_routing(dir, repo, pr_number, pull)
    if routing[:ok] && bot_label(routing[:author]) != bot_label(author)
      routing = { ok: false, text: "routing: author-mismatch (bot の PR かどうかが、routing の author と PR の作者で食い違う。人が review する)" }
    end
    report.add(routing[:ok], routing[:text])

    if routing[:ok]
      comments = read_result_candidate(api, base_path, pr_number, pull[:comments], login)
      check_review(api, base_path, dir, report, comments, routing, pull, tip)
    else
      report.add(false, "review: skipped (routing が確定していない)")
    end

    entry = baseline_entry(api, base_path, tip)
    baseline = parse_baseline(baseline_text(api, base_path, tip, entry))
    check_ci(api, base_path, report, baseline, pull[:head_sha])
    check_local(api, base_path, dir, report, repo, entry, baseline, tip, pull)

    after = read_pull(api, base_path, pr_number)
    after_tip = read_branch_tip(api, base_path, pull[:base_ref])
    unless snapshot(after) == snapshot(pull) && after_tip == tip
      raise RunError, "検査の途中で PR か base の branch が動きました (やり直す)"
    end

    state = after[:mergeable_state]
    raise RunError, "mergeable_state が unknown です (GitHub が計算中。数秒おいてやり直す)" if state == "unknown"

    label = MERGE_STATES.include?(state) ? state : "other"
    report.add(state == "clean", "merge-state: #{label}")
    report.add(true, "head: #{pull[:head_sha]}") if report.ok?
    report
  end

  # GitHub の数値の id (account と repository) として受け付ける値か。文字列や小数を数に直さない (routing preflight と同じ)。
  def github_id?(value)
    value.is_a?(Integer) && value.positive?
  end

  # GitHub の login・type・repository の名前・url として読める文字列か。どれも空白の無い ASCII なので、その文字だけの 1 文字以上を
  # 受け付ける (除く文字を並べると、Unicode の空白などが残る)。
  def text?(value)
    value.is_a?(String) && value.ascii_only? && value.match?(/\A[!-~]+\z/)
  end

  # gh で認証している user の [login, 数値の id]。login は owner と結果コメントの照合に、id は PR の作者の照合に使う。
  def read_self(api)
    user = api.get("user")
    login, id = user.is_a?(Hash) ? user.values_at("login", "id") : nil
    raise RunError, "gh で認証している user の login を読めません" unless text?(login)
    raise RunError, "gh で認証している user の id を読めません" unless github_id?(id)

    [login, id]
  end

  def read_owner(api, base_path)
    obj = api.get(base_path)
    owner = obj.is_a?(Hash) ? obj["owner"] : nil
    raise RunError, "repository の owner を読めません" unless owner.is_a?(Hash) && owner["login"].is_a?(String) && owner["type"].is_a?(String)

    { login: owner["login"], type: owner["type"] }
  end

  # pulls/<n> から、判定に使う値を読む。形が外れれば RunError。
  def read_pull(api, base_path, pr_number)
    pull = api.get("#{base_path}/pulls/#{pr_number}")
    raise RunError, "gh の応答が PR の object ではありません" unless pull.is_a?(Hash)

    head = pull["head"]
    base = pull["base"]
    raise RunError, "PR の head / base を読めません" unless head.is_a?(Hash) && base.is_a?(Hash)

    head_sha = head["sha"]
    base_sha = base["sha"]
    base_ref = base["ref"]
    raise RunError, "PR の head / base の sha の形が外れます" unless head_sha.is_a?(String) && head_sha.match?(SHA_RE) &&
                                                                     base_sha.is_a?(String) && base_sha.match?(SHA_RE)
    # 名前は git の規則のまま受け付ける (文字の種類で狭めない)。空・制御文字・不正な UTF-8 だけを判定できないとする。
    unless base_ref.is_a?(String) && !base_ref.empty? && base_ref.valid_encoding? && base_ref !~ /[[:cntrl:]]/
      raise RunError, "PR の base の branch の名前を読めません"
    end
    raise RunError, "PR の state を読めません" unless pull["state"].is_a?(String) && [true, false].include?(pull["merged"])
    raise RunError, "PR のコメントの数を読めません" unless pull["comments"].is_a?(Integer) && pull["comments"] >= 0

    state = pull["mergeable_state"]
    raise RunError, "PR の mergeable_state を読めません" unless state.is_a?(String)
    # どの host から読んだかを見る値。bot の表と、手元の検査の結果を使えるかの判定が使う。
    raise RunError, "PR の url を読めません" unless text?(pull["url"])

    { head_sha: head_sha, base_sha: base_sha, base_ref: base_ref, state: pull["state"], merged: pull["merged"],
      comments: pull["comments"], mergeable_state: state, held: held?(pull["labels"]), url: pull["url"],
      author: read_author(pull["user"]), head_repo: repo_identity(head),
      base_repo: repo_identity(base) || raise(RunError, "PR の base の repository を読めません") }
  end

  # PR の作者の [login, 数値の id, type]。
  def read_author(user)
    author = user.is_a?(Hash) ? user.values_at("login", "id", "type") : []
    return author if text?(author[0]) && github_id?(author[1]) && text?(author[2])

    raise RunError, "PR の作者を読めません"
  end

  # head / base の repository の [数値の id, full_name]。無い (消えた fork) か形が外れれば nil (routing preflight と同じ)。
  def repo_identity(side)
    repo = side["repo"]
    return nil unless repo.is_a?(Hash) && github_id?(repo["id"]) && text?(repo["full_name"])

    [repo["id"], repo["full_name"]]
  end

  # PR の作者の label。gh で認証している user 自身なら self、BOT_ACCOUNTS の bot ならその label、ほかは nil。routing preflight と
  # 同じ順番で、bot かどうか (type か login の末尾) を先に見る。表に無い bot は、id が何でも self にしない。表は github.com の
  # account のものなので、別の host から読んだ PR には当てない。
  def author_label(pull, own_id)
    login, id, type = pull[:author]
    return (id == own_id ? "self" : nil) unless type == "Bot" || login.end_with?("[bot]")

    pull[:url].start_with?(GITHUB_API_URL) ? BOT_ACCOUNTS.key(pull[:author]) : nil
  end

  # label が bot のものならその label、ほかは nil。
  def bot_label(label)
    BOT_ACCOUNTS.key?(label) ? label : nil
  end

  # PR の作者と、head の repository を report に足す (#1091)。base の repository は読めている (read_pull)。
  def check_author(report, author, pull)
    if author.nil?
      report.add(false, "author: other (PR の作者が gh で認証している user でも表の bot でもない。人が review して merge する)")
    elsif pull[:head_repo] != pull[:base_repo]
      report.add(false, "author: other-repository (head が base と別の repository にある。人が review して merge する)")
    else
      report.add(true, "author: #{author}")
    end
  end

  # PR の labels に HOLD_LABEL があるか。形が外れるときは「付いていない」とせず、判定できないとする。
  def held?(labels)
    unless labels.is_a?(Array) && labels.all? { |l| l.is_a?(Hash) && l["name"].is_a?(String) && l["name"].valid_encoding? }
      raise RunError, "PR の label を読めません"
    end

    labels.any? { |l| l["name"].casecmp?(HOLD_LABEL) }
  end

  def snapshot(pull)
    pull.values_at(:head_sha, :base_sha, :base_ref, :state, :merged, :comments, :held, :author, :head_repo, :base_repo, :url)
  end

  # 出力に載せる base の branch の名前 (規則の形の外なら名前を出さない)。
  def display_branch(ref)
    ref.match?(SAFE_BRANCH_RE) ? ref : "(規則の形の外の名前)"
  end

  # base の branch の今の先端の OID。名前は "/" で分けた各部分を percent-encode して path に埋める。
  def read_branch_tip(api, base_path, ref)
    encoded = ref.split("/", -1).map { |part| ERB::Util.url_encode(part) }.join("/")
    obj = api.get("#{base_path}/git/ref/heads/#{encoded}")
    object = obj.is_a?(Hash) ? obj["object"] : nil
    unless obj.is_a?(Hash) && obj["ref"] == "refs/heads/#{ref}" && object.is_a?(Hash) && object["type"] == "commit" &&
           object["sha"].is_a?(String) && object["sha"].match?(SHA_RE)
      raise RunError, "base の branch の先端を読めません"
    end

    object["sha"]
  end

  # 隣の script の path。無い・実行できないときは判定できない。
  def sibling(dir, name)
    path = File.join(dir, name)
    raise RunError, "#{name} が同じ directory にありません (配備を確認してください)" unless File.file?(path) && File.executable?(path)

    path
  end

  def capture(argv, stdin_data: "")
    Open3.capture3(*argv, stdin_data: stdin_data, binmode: true)
  rescue SystemCallError
    raise RunError, "#{File.basename(argv.first)} を起動できません"
  end

  # routing preflight を PR の今の base / head に固定して起動し、{ok:, text:, reviewer:, author:} を返す。
  def run_routing(dir, repo, pr_number, pull)
    argv = [sibling(dir, ROUTING_NAME), pr_number, "--repo", repo, "--expect-base", pull[:base_sha], "--expect-head", pull[:head_sha]]
    out, _err, status = capture(argv)
    case status.exitstatus
    when 0
      last = out.force_encoding(Encoding::UTF_8).scrub.lines.map(&:chomp).last.to_s
      m = ROUTING_LINE.match(last)
      raise RunError, "#{ROUTING_NAME} の出力の形が外れます" if m.nil?
      unless ROUTES[m[:author]] == m[:reviewer] && m[:count].to_i.positive?
        raise RunError, "#{ROUTING_NAME} の author と reviewer の組が表に無いか、commit が 0 です"
      end

      { ok: true, text: "routing: ok (author=#{m[:author]}, reviewer=#{m[:reviewer]})", reviewer: m[:reviewer], author: m[:author] }
    when 1
      { ok: false, text: "routing: fail-closed (#{ROUTING_NAME} が exit 1。人が review する)" }
    else
      raise RunError, "#{ROUTING_NAME} が判定できませんでした (exit #{status.exitstatus.inspect})"
    end
  end

  # gh で認証している user のコメントのうち、最後の結果コメントの候補 ({id:, body:}) を返す (無ければ nil)。コメントは
  # page ごとに読み、数が PR のコメントの数と合わなければ判定しない。
  def read_result_candidate(api, base_path, pr_number, count, login)
    comments = []
    page = 1
    loop do
      obj = api.get("#{base_path}/issues/#{pr_number}/comments?per_page=#{PER_PAGE}&page=#{page}")
      raise RunError, "コメントの応答が配列ではありません" unless obj.is_a?(Array)

      comments.concat(obj)
      break if obj.size < PER_PAGE

      page += 1
    end
    raise RunError, "コメントの数が PR のコメントの数と合いません (全件を読めない)" unless comments.size == count

    comments.each do |c|
      user = c.is_a?(Hash) ? c["user"] : nil
      unless c.is_a?(Hash) && c["id"].is_a?(Integer) && user.is_a?(Hash) && user["login"].is_a?(String) && c["body"].is_a?(String)
        raise RunError, "コメントの応答の形が外れます"
      end
    end
    # 全コメントの id が重なりなく増える (page の境界の重なりや並びの乱れで、最後の結果を取り違えないため)。
    ids = comments.map { |c| c["id"] }
    raise RunError, "コメントの id が重なりなく増える順になっていません" unless ids.each_cons(2).all? { |a, b| a < b }

    mine = comments.select { |c| c["user"]["login"] == login }.map { |c| { id: c["id"], body: c["body"] } }
    mine.reverse.find { |c| result_candidate?(c[:body]) }
  end

  # 結果コメントの候補か (RESULT_NEAR の注を参照)。UTF-8 として読めない本文は候補にする (形の検査で止める)。
  def result_candidate?(body)
    return true unless body.valid_encoding?

    marker_lines(body).any? do |line|
      loose = line.unicode_normalize(:nfkc).gsub(IGNORABLE, "")
      RESULT_NEAR.any? { |re| re.match?(loose) }
    end
  end

  # 最後の結果コメントを確かめ、report に足す。
  def check_review(api, base_path, dir, report, candidate, routing, pull, tip)
    if candidate.nil?
      report.add(false, "review: no-result (gh で認証している user の結果コメントが無い)")
      return
    end
    body = candidate[:body]
    raise RunError, "結果コメントが大きすぎます" if body.bytesize > MAX_COMMENT_BODY

    where = "comment #{candidate[:id]}"
    _out, _err, status = capture([sibling(dir, MARKER_NAME), "--kind", "review-result", "--stdin"], stdin_data: body)
    case status.exitstatus
    when 0 then nil
    when 1
      report.add(false, "review: result-form-broken (#{where}。#{MARKER_NAME} が exit 1)")
      return
    else
      raise RunError, "#{MARKER_NAME} が判定できませんでした (exit #{status.exitstatus.inspect})"
    end

    lines = marker_lines(body)
    heading = lines.map { |l| RESULT_HEADING.match(l) }.compact.first
    verdict = lines.map { |l| VERDICT_LINE.match(l) }.compact.first
    target = lines.map { |l| TARGET_LINE.match(l) }.compact.first
    shaped = lines.select { |l| INDEPENDENCE_SHAPE.match?(l) }
    independence = shaped.size == 1 ? INDEPENDENCE_LINE.match(shaped.first) : nil
    raise RunError, "結果コメントの決まった行を読めません" if heading.nil? || verdict.nil? || target.nil? || independence.nil?

    allowed = HEADING_FOR.fetch(routing[:reviewer]) + BOT_EXTRA_HEADINGS.fetch(routing[:author], [])
    unless allowed.include?(heading[:reviewer])
      report.add(false, "review: reviewer-mismatch (#{where}。結果の reviewer が #{heading[:reviewer]}、routing は #{routing[:reviewer]})")
      return
    end
    # 独立した承認として使える結果だけを受け付ける (#668)。値そのものは出力に載せない (閉じた表の外の文字を出さないため)。
    expected = heading[:reviewer] == PIN_CHECK_HEADING ? PIN_CHECK_INDEPENDENCE : "cross-review verified (author=#{routing[:author]})"
    unless independence[:value] == expected
      report.add(false, "review: independence-mismatch (#{where}。Independence の行が routing の author=#{routing[:author]} の独立した review を示していない)")
      return
    end
    unless verdict[:verdict] == "APPROVE"
      report.add(false, "review: not-approved (#{where}。最後の verdict が #{verdict[:verdict]})")
      return
    end
    unless target[:ref] == pull[:base_ref]
      report.add(false, "review: target-base-ref-mismatch (#{where}。review をやり直す)")
      return
    end
    unless target[:head] == pull[:head_sha]
      report.add(false, "review: target-head-mismatch (#{where}。review の後に head が変わった。review をやり直す)")
      return
    end
    reviewed = merge_base(api, base_path, target[:base], pull[:head_sha])
    if reviewed.nil?
      report.add(false, "review: target-base-unknown (#{where}。review の base OID を読めない。review をやり直す)")
      return
    end
    now = merge_base(api, base_path, tip, pull[:head_sha])
    raise RunError, "base の branch の先端と head の merge-base を読めません" if now.nil?

    unless reviewed == now
      report.add(false, "review: target-base-mismatch (#{where}。差分の基点が変わった。review をやり直す)")
      return
    end
    report.add(true, "review: ok (APPROVE by #{heading[:reviewer]}、#{where})")
  end

  # 結果コメントの本文を行に分ける。personal-work-marker-check と同じ (先頭の BOM を除き、CRLF と LF で分ける)。候補の
  # 見分けと決まった行の読み取りの両方で使い、読み方をずらさない。
  def marker_lines(body)
    body.sub(/\A\u{FEFF}/, "").split(/\r?\n/, -1)
  end

  # base と head の merge-base の OID。base を読めない (404) なら nil。
  def merge_base(api, base_path, base, head)
    obj = api.get("#{base_path}/compare/#{base}...#{head}?per_page=1", allow_404: true)
    return nil if obj.nil?

    commit = obj.is_a?(Hash) ? obj["merge_base_commit"] : nil
    raise RunError, "compare の応答の形が外れます" unless commit.is_a?(Hash) && commit["sha"].is_a?(String) && commit["sha"].match?(SHA_RE)

    commit["sha"]
  end

  # base の branch の今の先端の required_checks を、head の check-runs で確かめて report に足す。
  def check_ci(api, base_path, report, baseline, head_sha)
    names = baseline[:required_checks]
    if names.nil?
      report.add(false, "ci: ci-undefined (#{BASELINE_PATH} か、その required_checks が無い)") if baseline[:local_checks].nil?
      return
    end
    names.each_with_index do |name, i|
      state = check_run_state(api, base_path, head_sha, name)
      shown = name.match?(SAFE_CHECK_NAME_RE) ? name : "required_checks の #{i + 1} 番目 (規則の形の外の名前)"
      report.add(state == "success", "ci #{shown}: #{state}")
    end
  end

  # 手元の検査 (#1061)。PR が宣言を変えるなら not ok にし、base の branch の先端に宣言があれば結果を確かめる。
  def check_local(api, base_path, dir, report, repo, entry, baseline, tip, pull)
    declared = !baseline[:local_checks].nil?
    problem = declaration_problem(api, base_path, entry, declared, tip, pull[:head_sha])
    report.add(false, "local-checks-declaration: #{problem}") unless problem.nil?
    return unless declared

    # personal-local-checks は github.com だけを読む。別の host の同じ名前の repo の PR に、その結果を使わない。
    unless pull[:url].is_a?(String) && pull[:url].start_with?(GITHUB_API_URL)
      raise RunError, "手元の検査は github.com の repo でだけ使えます (GH_HOST を確認)"
    end

    label = run_local_checks(dir, repo, tip, entry.last, pull[:head_sha])
    report.add(label == "success", "local-checks: #{label}")
  end

  # 手元の検査の宣言について、agent が merge しない理由 (出力の文)。無ければ nil。
  #
  # 先端に宣言があれば、head が先端を含むことを求める。含んでいれば、merge の結果は head の tree と同じになり、file の項目を
  # 比べるだけで宣言が変わるかが分かる。含まない head では、file を見比べても merge の結果は分からない。Git は行ごとに混ぜ、
  # 移した file を追うので、両側が同じ file でも結果が変わることがある (docs/merge-preflight.md)。
  #
  # 先端に宣言が無ければ、先端を含むことは求めず、head の file に宣言が無いことを求める。head が merge-base と同じでも通さない。
  # merge-base が複数あるときは、同じでも PR が宣言を戻していることがある。
  def declaration_problem(api, base_path, entry, declared, tip, head_sha)
    if declared
      base = merge_base(api, base_path, tip, head_sha)
      raise RunError, "base の branch の先端と head の merge-base を読めません" if base.nil?
      return "behind-base (head が base の branch の先端を含まない。取り込んでから、手元の検査と review をやり直す)" if base != tip
    end

    head_entry = baseline_entry(api, base_path, head_sha)
    return nil if head_entry == entry
    return "changed (宣言のある #{BASELINE_PATH} を PR が変えている。人が merge する)" if declared

    # head の file が不正なら判定できない (merge すると、後の PR がすべて判定できなくなることがある)。
    return nil if parse_baseline(baseline_text(api, base_path, head_sha, head_entry))[:local_checks].nil?

    "changed (head の #{BASELINE_PATH} に、base の branch に無い local_checks がある。PR が足したなら人が merge する。" \
      "base の branch で外したものなら、取り込んでやり直す)"
  end

  # personal-local-checks verify を起動し、label を返す。出力の全体と exit が決まった組でなければ判定できない。verify は宣言を
  # 読み直すので、ここで確かめた設定 file の OID を渡し、同じ本文で判定させる。
  def run_local_checks(dir, repo, tip, file_oid, head_sha)
    out, _err, status = capture([sibling(dir, LOCAL_CHECKS_NAME), "verify", "--repo", repo, "--base-oid", tip, "--head-oid", head_sha,
                                 "--file-oid", file_oid])
    label = LOCAL_CHECKS_LINE.match(out) { |m| m[:label] }
    unless LOCAL_CHECKS_LABELS.include?(label) && status.exitstatus == (label == "success" ? 0 : 1)
      raise RunError, "#{LOCAL_CHECKS_NAME} が判定できませんでした (exit #{status.exitstatus.inspect})"
    end

    label
  end

  # sha の commit の Git の tree にある BASELINE_PATH の項目 [mode, OID]。無ければ nil。contents API は symlink も file と
  # 返す (2026-12-26 に実測) ので、有無と種類は tree で見る。
  def baseline_entry(api, base_path, sha)
    dir, name = BASELINE_PATH.split("/")
    parent = tree_entry(api, base_path, commit_tree(api, base_path, sha), dir)
    return nil if parent.nil? || parent["mode"] != DIRECTORY_MODE

    entry = tree_entry(api, base_path, parent["sha"], name)
    entry.nil? ? nil : entry.values_at("mode", "sha")
  end

  # sha の commit の、いちばん上の tree の OID。
  def commit_tree(api, base_path, sha)
    obj = api.get("#{base_path}/git/commits/#{sha}")
    oid = obj.is_a?(Hash) && obj["sha"] == sha && obj["tree"].is_a?(Hash) ? obj["tree"]["sha"] : nil
    raise RunError, "git/commits の応答の形が外れます" unless oid.is_a?(String) && oid.match?(SHA_RE)

    oid
  end

  # OID が oid の tree の直下にある name の項目。無ければ nil。一覧の欠けや名前の違いを「項目が無い」と読むと、宣言が無いことに
  # なる。欄ごとに形を見ても残るので、一覧から tree の OID を計算し、読んだ tree と同じことを確かめる。
  def tree_entry(api, base_path, oid, name)
    obj = api.get("#{base_path}/git/trees/#{oid}")
    entries = obj.is_a?(Hash) ? obj["tree"] : nil
    raise RunError, "git/trees の一覧が、tree の OID と合いません" unless entries.is_a?(Array) && tree_oid(entries) == oid

    found = entries.select { |e| e["path"] == name }
    return found.first if found.empty? || (found.size == 1 && TREE_MODES.include?(found.first["mode"]))

    raise RunError, "tree の #{name} が重なるか、mode が想定外です"
  end

  # git/trees の一覧 (Git の tree の順に並ぶ) から計算した tree の OID。形の外れた項目があれば nil。mode が 6 桁で、名前に NUL が
  # 無く、OID が 40 桁なら、一覧と Git の tree の中身は 1 対 1 になり、別の一覧から同じ OID はできない。
  def tree_oid(entries)
    items = entries.map { |e| e.is_a?(Hash) ? e.values_at("mode", "path", "sha") : [] }
    return nil unless items.all? do |mode, path, sha|
      [mode, path, sha].all?(String) && mode.match?(MODE_RE) && !path.include?("\0") && sha.match?(SHA_RE)
    end

    body = items.map { |mode, path, sha| "#{mode.delete_prefix("0")} #{path}\0".b + [sha].pack("H*") }.join
    Digest::SHA1.hexdigest("tree #{body.bytesize}\0".b + body)
  end

  # sha の commit の BASELINE_PATH の本文。file が無ければ (entry が nil) nil。通常の file でなければ BaselineError。
  def baseline_text(api, base_path, sha, entry)
    return nil if entry.nil?

    mode, oid = entry
    raise BaselineError, "#{BASELINE_PATH} が通常の file ではありません (symlink など)" unless REGULAR_MODES.include?(mode)

    obj = api.get("#{base_path}/contents/#{BASELINE_PATH}?ref=#{sha}")
    size = obj.is_a?(Hash) ? obj["size"] : nil
    unless obj.is_a?(Hash) && obj["type"] == "file" && obj["encoding"] == "base64" && obj["content"].is_a?(String) &&
           size.is_a?(Integer) && size >= 0
      raise BaselineError, "#{BASELINE_PATH} を読めません (応答の形が想定外)"
    end
    raise BaselineError, "#{BASELINE_PATH} が大きすぎます" if size > BASELINE_MAX

    text = decode_baseline(obj["content"], size)
    # 応答の sha でなく、本文から計算した blob の OID を見る。本文だけが違う応答で、宣言を見落とさないため。
    return text if Digest::SHA1.hexdigest("blob #{text.bytesize}\0".b + text.b) == oid

    raise BaselineError, "#{BASELINE_PATH} の本文が、tree の項目の OID と合いません"
  end

  # contents API の base64 (60 文字ごとに改行が入る) を厳密に decode し、本文の byte 数が size と合うことを求める。
  def decode_baseline(content, size)
    text = begin
      content.delete("\n").unpack1("m0")
    rescue ArgumentError
      raise BaselineError, "#{BASELINE_PATH} を読めません (base64 が壊れている)"
    end
    raise BaselineError, "#{BASELINE_PATH} を読めません (size が本文と合わない)" unless text.bytesize == size

    text
  end

  # 本文 (JSON の text。file が無ければ nil) から required_checks と local_checks を返す (key が無ければ nil)。file が不正なら
  # RunError (判定できない)。規則は personal-repo-baseline と同じ。check の名前は受け付けたものをそのまま使う (出力の形は
  # check_ci が決める)。
  def parse_baseline(text)
    return { required_checks: nil, local_checks: nil } if text.nil?

    text = text.dup.force_encoding(Encoding::UTF_8)
    raise BaselineError, "#{BASELINE_PATH} が UTF-8 として読めません" unless text.valid_encoding?

    data = begin
      JSON.parse(text, object_class: BaselineStrictHash)
    rescue JSON::ParserError
      raise BaselineError, "#{BASELINE_PATH} が JSON として読めません"
    rescue BaselineDuplicateKeyError
      raise BaselineError, "#{BASELINE_PATH} に重なった key があります"
    end
    raise BaselineError, "#{BASELINE_PATH} の top-level が object ではありません" unless data.is_a?(Hash)
    raise BaselineError, "#{BASELINE_PATH} に知らない key があります" unless (data.keys - BASELINE_KEYS).empty?

    if data.key?("skip")
      skip = data["skip"]
      unless skip.is_a?(Array) && !skip.empty? && skip.all? { |item| BASELINE_SKIPPABLE.include?(item) }
        raise BaselineError, "#{BASELINE_PATH} の skip が外せる項目の空でない配列ではありません"
      end
      raise BaselineError, "#{BASELINE_PATH} の skip に重なった値があります" if skip.uniq.size != skip.size
    end
    local = data["local_checks"]
    unless !data.key?("local_checks") || (local.is_a?(Array) && !local.empty?)
      raise BaselineError, "#{BASELINE_PATH} の local_checks が空でない配列ではありません"
    end
    return { required_checks: nil, local_checks: local } unless data.key?("required_checks")

    checks = data["required_checks"]
    unless checks.is_a?(Array) && !checks.empty? && checks.all? { |c| baseline_check_name?(c) }
      raise BaselineError, "#{BASELINE_PATH} の required_checks が空でない check の名前の配列ではありません"
    end
    raise BaselineError, "#{BASELINE_PATH} の required_checks に重なった値があります" if checks.uniq.size != checks.size

    { required_checks: checks, local_checks: local }
  end

  def baseline_check_name?(name)
    name.is_a?(String) && name.valid_encoding? && !name.strip.empty? && name !~ /[[:cntrl:]]/
  end

  # head の check-runs のうち名前が一致するもの (最新の attempt) を page ごとに読む (personal-dependabot-pin-check と同じ)。
  # check_name の絞り込みは完全一致なので、要素の name が文字列でない・名前が違うときは応答の形の外れ (判定できない)。
  # 黙って除いて、残りだけで success にしない。無ければ missing、1 つでも終わっていなければ pending、1 つでも success で
  # なければ failure。
  def check_run_state(api, base_path, head_sha, name)
    runs = []
    total = nil
    page = 1
    loop do
      query = URI.encode_www_form("check_name" => name, "per_page" => PER_PAGE, "page" => page)
      obj = api.get("#{base_path}/commits/#{head_sha}/check-runs?#{query}")
      unless obj.is_a?(Hash) && obj["check_runs"].is_a?(Array) && obj["total_count"].is_a?(Integer) && obj["check_runs"].all? { |r| r.is_a?(Hash) }
        raise RunError, "check-runs の応答の形が外れます"
      end

      total ||= obj["total_count"]
      raise RunError, "check-runs の total_count が page で変わりました (やり直す)" unless obj["total_count"] == total

      runs.concat(obj["check_runs"])
      break if runs.size >= total || obj["check_runs"].empty?

      page += 1
    end
    raise RunError, "check-runs の件数が total_count と一致しません (全件を読めない)" unless runs.size == total
    raise RunError, "check-runs の要素の名前が問い合わせた名前と合いません" unless runs.all? { |r| r["name"] == name }

    return "missing" if runs.empty?
    return "pending" unless runs.all? { |r| r["status"] == "completed" }
    return "failure" unless runs.all? { |r| r["conclusion"] == "success" }

    "success"
  end
end

exit MergePreflight.run(ARGV) if $PROGRAM_NAME == __FILE__
