#!/usr/bin/env ruby
# frozen_string_literal: true

# codex-worker-preflight: Claude が Codex を worker として委譲起動する前に行う、capability と
# 境界の決定的検査 (#254。規範の正本は personal-codex-worker skill の §2 preflight)。
#
# 何を守るか: worker の Codex に、GitHub connector (account 側の app)、MCP server (config.toml
# で定義したもの、ChatGPT app が Codex home に足す bootstrap のもの)、computer / browser 系の
# tool、execpolicy の allow rule (一致した command を追加承認なしに sandbox 外で実行しうる) を
# 持たせない。MCP server は Codex の command sandbox の外で動く process で、bootstrap の JS REPL
# は特に境界の穴になる。approval policy は「承認を求める操作は失敗する」側に固定するが、それで
# 止まるのは承認を求める操作だけで、connector tool ごとの承認設定が自動承認なら素通りする。
#
# 実測 (2026-09-22、codex 0.154.0) で唯一これらを全部外せた起動形:
#   codex exec --ignore-user-config --ignore-rules -s workspace-write -c approval_policy="never"
#     --disable apps --disable computer_use --disable browser_use
#     [-c model="<user config の model>"] [-c model_reasoning_effort="<同 effort>"] -o <result> -
# `--ignore-user-config` で config.toml と bootstrap の MCP server が読まれなくなり (AGENTS.md
# と skills は読まれる。worker は main の clone で動かし、その clone の git dir だけを `--add-dir` で
# 開ける (`workspace-write` は workdir の内側でも `.git` を保護するため。#307)、`--disable apps` で account 側の
# connector が消える。`-c mcp_servers.<name>.enabled=false` は config.toml に無い bootstrap の
# server に対して config load を落とす (invalid transport) ので使わない。`--ignore-rules` は
# user / project の execpolicy `.rules` を読まない指定 (`--ignore-user-config` とは別)。
# model / effort は user config が読まれなくなる分を再指定する。
# telemetry (#652): config.toml に [otel] があれば、許可した形 (environment と、loopback の送り先の exporter 3 つ) だけを
# `-c` で渡し、中身を出す key (log_user_prompt など) は false に、tool の出力の抜粋の上限 (tool_result.max_bytes) は 0 に
# 固定する (#655)。headers・loopback 以外の送り先・許可外の形は
# exit 2。外部への転送と項目の絞り込みは手前の Collector が持つ。
#
# model / effort の出所は 3 つで、上ほど優先する。`--model` / `--effort` で明示されればそれを使い、
# config も profile も読まない。無ければ config.toml の top-level (最初の table header より前) から
# `model` / `model_reasoning_effort` を読み、Codex home に worker 用 profile file
# (`agent-tools-worker.config.toml`。user が置く。無ければ読まない) があれば、その top-level の同じ key を
# config.toml の値より優先する (Codex の profile と同じく base の config の上に重ねる。#339)。profile を
# `-p` で渡さないのは、`--ignore-user-config` の起動に profile の他の key (MCP server 等) を持ち込まない
# ため。どちらの file も同じ規則で読む。無い file は読まないが、在るのに regular file でない・在るかを確かめ
# られない・読めない file は無いことにせず exit 2 にする。この重ね方 (`layered_model_selection`) は、review /
# sweep が使う `personal-codex-model-selection` (#364) が library として load して共有する。
# TOML parser は持たないので、top-level の各行を
# 「空行 / comment / `bare_key = <1 行で閉じる scalar か平坦な配列>`」だけに分類し、それ以外の行
# (複数行文字列、複数行の配列、入れ子や `#` `[` `]` を要素に含む配列、inline table、quoted /
# dotted key、escape を含む文字列) が 1 つでもあれば、model を「無し」に倒さず fail-closed
# (exit 2) にする。独立した検査は持たず、この分類 1 本で判定する (除去しても捕捉できない冗長な
# 検査を置かない)。remedy は `--model` / `--effort` の明示。model / effort の値は basic string
# 1 行で、charset は `[A-Za-z0-9._-]+` に限る。
#
# 判定:
# - exit 1 (BLOCKED): Codex の session 内 (CODEX_SANDBOX / CODEX_THREAD_ID が非空) から呼ばれた
#   (委譲は Claude → Codex の一方通行) / codex CLI が無い・版が読めない / `codex exec --help` に
#   要る flag が無い / `codex features list` に disable 対象の feature 行が無い。Codex の 3 command
#   (`--version` / `exec --help` / `features list`) は exit 0 のときだけ出力を信用する
# - exit 2 (検査できない): usage / user config の top-level を安全に解釈できない / model・effort の
#   値が不正 / [otel] が許可した形でない (#652)
# - exit 0: 起動可。stdout に検査結果と launch argv (`--json` なら JSON 1 個)
#
# herdr の状態 (`herdr status`) は起動経路 (herdr pane か直接か) を launcher が選ぶための任意の
# 表示で、herdr が無い・止まっていても BLOCKED にはしない (上の exit 非ゼロ規則の対象外)。
#
# 検査しないこと (honest): 実際の tool surface と、allow rule が本当に無効になるか。起動して
# 確かめるしかないので acceptance probe に置く。副作用ゼロ・network なし。通常の preflight は
# codex / herdr の help・status・feature 一覧と user config の top-level を読む。.git snapshot のため
# clone の `.git` 全体も walk し、regular file の SHA-256 を計算する。値は argv 配列で下位 command に
# 渡し、shell を介さない。出力に model / effort 以外の config の値は載せない。`--codex-home DIR`
# は config.toml の場所の上書き。
#
# `--verify-git-snapshot FILE --clone DIR` は、FILE 内の preflight JSON にある `.git` snapshot と、
# clone の `.git` 全体を git を使わず walk して照合する。entry の種類、symlink target、regular file
# の SHA-256 を比較し、commit 用 allowlist 以外の変更・追加・削除を検出すれば exit 2。snapshot の
# 読み取り / 形式 / walk が失敗して照合できない場合も exit 2 (どちらも clone を使わせない同じ
# fail-closed gate)。この照合が通った後にだけ git を呼び、登録された submodule が無いことを確かめる (#1088。
# あれば、または確かめられなければ exit 2)。成功は exit 0。

require "json"
require "digest"
require "uri"

# C locale (LC_ALL=C や LANG の未設定) でも、読む text (stdin・file・git や gh の出力) を UTF-8 として扱う (#432)。
# 既定の external encoding が US-ASCII のままだと、日本語を含む値への正規表現や連結が例外で落ちる。
# scripts/lib/cli.rb (#418) と同じ固定。ENV と ARGV の encoding は変わらない。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module CodexWorkerPreflight
  VERSION = "9"
  # snapshot の照合で変化を許す entry (#493)。worker が自分の branch に commit するときに Git が書くものだけで、
  # それ以外 (packed-refs、objects/info/ の下、branch 以外の ref、config、hooks など) は不変を求める。
  # 固定の file: 中身の変化を許す。型は regular file のまま。AUTO_MERGE は rebase の後に git (2.42 以降) が残す (#525 の
  # 実測)。REBASE_HEAD は、最後の commit が conflict した rebase を終えた後に残る (git 2.54 で実測。#775)。rebase を途中で
  # 抜けた (--quit) clone にも残るが、HEAD が branch を指すかは check が見る (#718)。中身は見ない。
  GIT_MUTABLE_FILES = %w[HEAD index COMMIT_EDITMSG ORIG_HEAD AUTO_MERGE REBASE_HEAD].freeze
  # 途中の directory: 作られてよいが、型は directory のまま。
  GIT_MUTABLE_DIRS = %w[objects objects/pack refs refs/heads logs logs/refs logs/refs/heads].freeze
  # path の形で許す entry: loose object (dir と file。SHA-1 と SHA-256)、objects/pack の pack・index・reverse
  # index、branch の ref と reflog。
  GIT_MUTABLE_PATTERNS = [
    %r{\Aobjects/[0-9a-f]{2}\z},
    %r{\Aobjects/[0-9a-f]{2}/(?:[0-9a-f]{38}|[0-9a-f]{62})\z},
    %r{\Aobjects/pack/pack-(?:[0-9a-f]{40}|[0-9a-f]{64})\.(?:pack|idx|rev)\z},
    %r{\Arefs/heads/.+\z},
    %r{\Alogs/HEAD\z},
    %r{\Alogs/refs/heads/.+\z},
  ].freeze
  MAX_CHANGED_PATHS = 20

  # Codex の session の目印。非空なら立っていると読む (空の値は無い扱い。repo 全体の契約は
  # docs/git-hook-gates.md)。OpenCode の plugin は model の bash で他の agent の目印を空文字にして
  # 消した扱いにするので、key の有無で見ると OpenCode の session を Codex の session と誤判定する (#431)。
  CODEX_MARKERS = %w[CODEX_SANDBOX CODEX_THREAD_ID].freeze

  # 起動時に `--disable` で外す feature。`codex features list` に行が無ければ BLOCKED
  # (存在しない feature を disable しようとして CLI が止まる形へ倒さない)。
  DISABLE_FEATURES = %w[apps computer_use browser_use].freeze

  # `codex exec --help` に無ければ BLOCKED にする marker (名前 => help 本文に現れる文字列)。
  REQUIRED_HELP_MARKERS = {
    "sandbox flag" => "--sandbox",
    "workspace-write mode" => "workspace-write",
    "config override" => "--config",
    "feature disable" => "--disable",
    "user config ignore" => "--ignore-user-config",
    "rules ignore" => "--ignore-rules",
    "result file" => "--output-last-message",
    "extra writable dir" => "--add-dir",
    "stdin prompt" => "`-`",
  }.freeze

  # user config から再指定する key (option 名 => TOML / config key)。
  MODEL_KEYS = { "--model" => "model", "--effort" => "model_reasoning_effort" }.freeze
  # worker 用 profile の名前。Codex home の `<name>.config.toml` を読む (#339)。
  WORKER_PROFILE = "agent-tools-worker"
  # `-c key="value"` の value は TOML の basic string として解釈されるので、引用符や escape を
  # 含まない文字だけを通す。
  MODEL_VALUE_RE = /\A[A-Za-z0-9._-]+\z/

  # provider の引き継ぎ (#543)。`--ignore-user-config` は config.toml の provider の設定 (と、それに付く認証) も
  # 外すので、許可した key だけを読んで `-c` で渡す。扱うのは組み込みの amazon-bedrock の形 (top-level の
  # model_provider と、そのプロバイダの [model_providers.<id>.aws] の profile / region) だけ。base_url・env_key・
  # http_headers (秘密を書きうる) などは読まず、選ばれたプロバイダにあれば起動しない (fail-closed)。
  PROVIDER_KEY = "model_provider"
  PROVIDER_AWS_KEYS = %w[profile region].freeze
  # 選ばれたプロバイダの aws の下の、command で資格情報を取る table (#548)。引き継がず、重ねた後の aws.profile が
  # あれば無視して通す (aws.profile をこの起動の認証の正本にする。command の args から profile を推測しない)。
  # aws.profile が無ければ exit 2。
  IGNORABLE_AWS_TABLES = %w[credential_export auth_refresh].freeze
  # id は `-c model_providers.<id>.aws.<key>` の dotted path に入るので、TOML の bare key の文字だけ。
  PROVIDER_ID_RE = /\A[A-Za-z0-9_-]+\z/
  PROVIDER_VALUE_RE = /\A[A-Za-z0-9._@+-]+\z/
  # 1 行で閉じる basic string (escape なし) の値と、行末の comment。
  BASIC_VALUE_RE = /\A"(?<value>[^"\\]*)"\s*(?:#.*)?\z/
  BARE_KEY_RE = /\A[A-Za-z0-9_-]+/

  # [otel] の引き継ぎ (#652)。`--ignore-user-config` は config.toml の [otel] も外すので、user の config.toml の
  # [otel] から許可した形だけを読み、`-c` で渡す。送り先は loopback (手前の Collector) だけにし、中身を出す key は
  # user の値に関係なく false に、tool の出力の抜粋の上限は 0 に固定する。外部への転送と項目の絞り込みは Collector が
  # 持つ (この repo の外)。
  OTEL_TABLE = "otel"
  OTEL_ENVIRONMENT_KEY = "environment"
  OTEL_EXPORTER_KEYS = %w[exporter metrics_exporter trace_exporter].freeze
  # 値を読んで渡す key。1 行の値 (environment は basic string、exporter は "none" か 1 行の inline table) だけを受け付け、
  # table や dotted key で書いた形は exit 2 (黙って落とさない)。
  OTEL_READ_KEYS = [OTEL_ENVIRONMENT_KEY, *OTEL_EXPORTER_KEYS].freeze
  # 中身 (prompt の本文・最終回答・自動承認の判定) を出す key。user の値は読まず、常に false を渡す。
  OTEL_CONTENT_KEYS = %w[log_user_prompt log_agent_responses log_guardian_assessments].freeze
  # codex.tool_result の output (実行結果の抜粋。既定は 2048 バイトまで) の上限。user の値は読まず、常に 0 を渡す
  # (review では diff や file の断片が入るため。#655)。0 なら output は「[... telemetry preview truncated ...]」だけに
  # なる (Codex 0.165.0 と 0.166.0 で実測)。実行した command (arguments) はこの設定では止まらない。
  OTEL_TOOL_RESULT_MAX_BYTES_KEY = "tool_result.max_bytes"
  # exporter の種類 => inline table の中で受け付ける key。endpoint は必須で、headers などそれ以外は exit 2。
  OTEL_EXPORTER_KINDS = { "otlp-http" => %w[endpoint protocol], "otlp-grpc" => %w[endpoint] }.freeze
  OTEL_HTTP_PROTOCOLS = %w[binary json].freeze
  OTEL_LOOPBACK_HOSTS = %w[127.0.0.1 localhost ::1].freeze
  # `-c key="value"` の basic string に入れる endpoint の文字。引用符・escape・空白・comment 文字・`,` と、
  # userinfo を作る `@` を含まない。
  OTEL_ENDPOINT_RE = %r{\A[A-Za-z0-9._~:/\[\]%-]+\z}
  # 1 行の inline table `{ <kind> = { <key> = "<value>", … } }` (行末の comment は先に除く)。
  OTEL_EXPORTER_INLINE_RE = /\A\{\s*(?<kind>[A-Za-z0-9_-]+)\s*=\s*\{(?<body>[^{}]*)\}\s*\}\z/
  # headers の key (bare key と、引用符で囲んだ key)。comment を除いた値の中だけを見る。
  OTEL_HEADERS_KEY_RE = /(?:\A|[\s{,])["']?headers["']?\s*=/
  OTEL_INLINE_PAIR_RE = /\A\s*(?<key>[A-Za-z0-9_-]+)\s*=\s*"(?<value>[^"\\]*)"\s*\z/

  # 配列の要素として受け入れる形: `#` / `[` / `]` / escape を含まない basic string、literal
  # string、bare scalar。入れ子や、comment 文字・括弧を含む文字列は受け入れない (その行で配列が
  # 閉じたかを文脈なしに判定できないため。fail-closed)。
  ARRAY_ITEM = /(?:"[^"\\#\[\]]*"|'[^'#\[\]]*'|[A-Za-z0-9._:+-]+)/

  # top-level の行として受け入れる形 (これ以外は fail-closed)。value は 1 行で閉じる
  # basic string / literal string / bare scalar / 平坦な配列のどれか。
  TOP_LEVEL_LINE_RE = %r{
    \A\s*(?<key>[A-Za-z0-9_-]+)\s*=\s*
    (?:"(?<basic>[^"\\]*)"|'[^']*'|[A-Za-z0-9._:+-]+
      |\[\s*(?:#{ARRAY_ITEM}(?:\s*,\s*#{ARRAY_ITEM})*\s*,?)?\s*\])
    \s*(?:\#.*)?\z
  }x

  # repository の選択を変える env。preflight の検査と、起動する worker の実行環境がずれるので、
  # 1 つでも立っていたら検査自体を信じない (exit 2)。
  REPO_SELECTING_ENV = %w[
    GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
    GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CEILING_DIRECTORIES GIT_NAMESPACE
    GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM
    GIT_CONFIG_NOSYSTEM GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
  ].freeze
  # `GIT_CONFIG_KEY_<n>` / `GIT_CONFIG_VALUE_<n>` は個数が動くので prefix で見る。
  REPO_SELECTING_ENV_PREFIX = %w[GIT_CONFIG_KEY_ GIT_CONFIG_VALUE_].freeze

  # 登録された submodule (gitlink) の mode と、照合が読む git の一覧の 1 件の形 (#1088)。`ls-files -s -z`、`ls-tree -r -z`、
  # HEAD の `rev-parse`、`refs/heads` の `for-each-ref`。
  # path は最初のタブの後ろのすべて (タブ・改行・UTF-8 でない byte を含みうる)。mode は git が file・symlink・submodule に使う
  # ものだけ、OID は 0 だけでないものにする (途中で切れた index では、git が mode や OID が 0 の件を exit 0 で返す)。
  SUBMODULE_MODE = "160000"
  GIT_OID = /(?!0+\b)(?:[0-9a-f]{40}|[0-9a-f]{64})/.freeze
  ENTRY_MODE = /100[0-7]{3}|120000|160000/.freeze
  INDEX_ENTRY = /\A(#{ENTRY_MODE}) #{GIT_OID} [0-3]\t(.+)\z/m.freeze
  TREE_ENTRY = /\A(#{ENTRY_MODE}) (?:blob|commit) #{GIT_OID}\t(.+)\z/m.freeze
  HEAD_ENTRY = /\A(#{GIT_OID})\z/.freeze
  BRANCH_ENTRY = %r{\A(#{GIT_OID}) refs/heads/(.+)\z}.freeze

  Blocked = Class.new(StandardError)

  module_function

  def usage
    "usage: personal-codex-worker-preflight --clone DIR [--codex-home DIR] [--model NAME] " \
      "[--effort LEVEL] [--json] | --verify-git-snapshot FILE --clone DIR"
  end

  # 違反した path の先頭の数件と、残りの件数。
  def shown_paths(paths)
    more = paths.size - MAX_CHANGED_PATHS
    paths.first(MAX_CHANGED_PATHS).map(&:inspect).join(", ") + (more.positive? ? " (ほか #{more} 件)" : "")
  end

  # 登録された submodule が 1 つも無いことを求める (#1088)。登録があると、作業ツリーを読む git や branch を移る git が、
  # 登録先の repository の中でも git を起動する。登録先は、上の `.git` の照合の対象に入っていない。
  # 見るのは、照合が変化を許す entry のうち登録を持てる 3 つ (index、HEAD、refs/heads の branch) のすべて。
  # HEAD は commit に解決できることを求める。確かめられないときは、登録が無いとは読まずに止める。
  def reject_submodules(root, label)
    head = git_records(clone_git(root, label, "rev-parse", "--verify", "--quiet", "HEAD^{commit}"), "\n", HEAD_ENTRY, label)
    unreadable_submodules(label) unless head.size == 1
    found = submodule_paths(clone_git(root, label, "ls-files", "-s", "-z"), INDEX_ENTRY, label)
    (head.map { |entry| entry[1] } + branch_oids(root, label)).uniq.each do |oid|
      found |= submodule_paths(clone_git(root, label, "ls-tree", "-r", "-z", "--full-tree", oid), TREE_ENTRY, label)
    end
    return if found.empty?

    raise ArgumentError, "#{label}: 登録された submodule があります (worker の clone では使えません): #{shown_paths(found)}"
  end

  # 照合した `.git` を明示して git を呼ぶ (HEAD などが欠けても、親の directory の repository を探さない)。
  # stderr は出力に混ぜず、値を byte 列で返す。
  def clone_git(root, label, *args)
    out = IO.popen(["git", "-C", root, "--git-dir=#{File.join(root, '.git')}", *args], "rb", err: File::NULL, &:read)
    $?.success? ? out : unreadable_submodules(label)
  rescue SystemCallError
    unreadable_submodules(label)
  end

  # refs/heads の branch の先端の OID。`for-each-ref` は、解決できない ref や名前の不正な ref を飛ばして exit 0 で終わる
  # (先の無い symref では警告も出ない) ので、refs/heads の下の file と名前を突き合わせ、一覧に無い file があれば止める。
  # `.` で始まる名前と `.lock` で終わる名前は、git が ref として扱わないので除く。
  def branch_oids(root, label)
    out = clone_git(root, label, "for-each-ref", "--format=%(objectname) %(refname)", "refs/heads")
    listed = git_records(out, "\n", BRANCH_ENTRY, label)
    names = listed.map { |entry| entry[2] }
    each_git_entry(File.join(root, ".git", "refs", "heads")) do |path, _full, stat|
      next if stat.directory? || path.split("/").any? { |part| part.start_with?(".") || part.end_with?(".lock") }

      unreadable_submodules(label) unless names.include?(path.b)
    end
    listed.map { |entry| entry[1] }
  rescue SystemCallError
    unreadable_submodules(label)
  end

  # 一覧から、登録された submodule の path を重複なしで返す。
  def submodule_paths(out, form, label)
    git_records(out, "\0", form, label).select { |entry| entry[1] == SUBMODULE_MODE }.map { |entry| entry[2] }.uniq
  end

  # git の出力を、件ごとの MatchData にする。空の出力は 0 件。決まった形に合わない件が 1 つでもあれば
  # (末尾の区切りの欠けを含む)、読み飛ばさずに止める。
  def git_records(out, separator, form, label)
    return [] if out.empty?

    fields = out.split(separator, -1)
    unreadable_submodules(label) unless fields.pop.empty?
    fields.map { |field| form.match(field) || unreadable_submodules(label) }
  end

  def unreadable_submodules(label)
    raise ArgumentError, "#{label}: 登録された submodule の有無を確かめられません"
  end

  # repository を選ぶ環境変数が立っていれば止める (検査する repository と、後で使う repository がずれる)。
  def reject_repo_selecting_env(label)
    set_env = REPO_SELECTING_ENV.select { |v| ENV.key?(v) } +
              ENV.keys.select { |k| REPO_SELECTING_ENV_PREFIX.any? { |pre| k.start_with?(pre) } }
    return if set_env.empty?

    raise ArgumentError, "#{label}: repository を選ぶ環境変数が立っています (検査と起動がずれる): " \
      "#{set_env.uniq.sort.join(', ')}"
  end

  # `.git` snapshot の allowlist は Git が自分の branch への commit に書く entry だけ (#493)。
  # file type も記録し、許可領域内でも既存の固定 file / directory の型変更は許可しない。
  def mutable_git_path?(path)
    GIT_MUTABLE_FILES.include?(path) || GIT_MUTABLE_DIRS.include?(path) ||
      GIT_MUTABLE_PATTERNS.any? { |pattern| pattern.match?(path) }
  end

  def valid_mutable_entry?(path, entry)
    return true unless entry
    return entry["type"] == "file" if GIT_MUTABLE_FILES.include?(path)
    return entry["type"] == "dir" if GIT_MUTABLE_DIRS.include?(path)

    return false if entry["type"] == "symlink" || entry["type"] == "other"

    true
  end

  # `.git` 配下を名前順に lstat で走査する (symlink は辿らない)。block には相対 path、実 path、lstat の
  # 結果を渡す。snapshot と hardlink 共有の検査が同じ走査を使う。
  def each_git_entry(root)
    walk = lambda do |dir, prefix|
      Dir.children(dir).sort.each do |name|
        path = [prefix, name].reject(&:empty?).join("/")
        full = File.join(dir, name)
        stat = File.lstat(full)
        yield path, full, stat
        walk.call(full, path) if stat.directory?
      end
    end
    walk.call(root, "")
  end

  def git_snapshot(root)
    entries = {}
    each_git_entry(root) do |path, full, stat|
      entries[path] = if stat.symlink?
                        { "type" => "symlink", "target" => File.readlink(full) }
                      elsif stat.directory?
                        { "type" => "dir" }
                      elsif stat.file?
                        { "type" => "file", "sha256" => Digest::SHA256.file(full).hexdigest }
                      else
                        { "type" => "other" }
                      end
    end
    entries
  end

  # link 数が 2 以上の regular file (他の path と inode を共有している) の相対 path。既定の local
  # `git clone` は object / pack を元の repository と hardlink で共有する (実測: link 数 2。
  # `--no-hardlinks` なら 1) ので、その clone の `.git` を `--add-dir` で開けると main の object の
  # 実体を worker に書かせることになる。
  def hardlinked_git_files(git_dir)
    shared = []
    each_git_entry(git_dir) { |path, _full, stat| shared << path if stat.file? && stat.nlink > 1 }
    shared
  end

  def snapshot_git_dir(path)
    raise ArgumentError, "snapshot: .git が directory ではありません" unless File.directory?(path) && !File.symlink?(path)

    entries = git_snapshot(path)
    { "schema" => 1, "git_dir" => File.realpath(path), "entries" => entries }
  end

  def verify_git_snapshot(snapshot_path, clone_path)
    reject_repo_selecting_env("snapshot")
    document = JSON.parse(File.read(snapshot_path, encoding: "UTF-8"))
    snapshot = document.is_a?(Hash) ? (document["git_snapshot"] || document) : nil
    unless snapshot.is_a?(Hash) && snapshot["schema"] == 1 && snapshot["entries"].is_a?(Hash)
      raise ArgumentError, "snapshot: 形式が不正です"
    end
    root = File.realpath(clone_path)
    git_dir = File.join(root, ".git")
    unless snapshot["git_dir"] == git_dir
      raise ArgumentError, "snapshot: clone の .git path が一致しません"
    end
    unless File.directory?(git_dir) && !File.symlink?(git_dir) && File.realpath(git_dir) == git_dir
      raise ArgumentError, "snapshot: .git が directory ではありません"
    end
    current = git_snapshot(git_dir)
    before = snapshot["entries"]
    paths = (before.keys | current.keys).sort
    changed = paths.select do |path|
      if mutable_git_path?(path)
        !valid_mutable_entry?(path, before[path]) || !valid_mutable_entry?(path, current[path])
      else
        before[path] != current[path]
      end
    end
    raise ArgumentError, "snapshot: allowlist 外の .git entry が変化しました: #{shown_paths(changed)}" unless changed.empty?

    # git を呼ぶのは、設定と hook が変わっていないと分かった後だけ。
    reject_submodules(root, "snapshot")
    true
  rescue JSON::ParserError, Errno::ENOENT, Errno::EACCES, Errno::ENOTDIR => e
    raise ArgumentError, "snapshot: 読み取りまたは照合に失敗しました (#{e.class})"
  end

  # 下位 command を argv 配列で起動して stdout + stderr を読む。exit 0 以外と不在は nil。
  def run_capture(argv)
    out = IO.popen(argv, err: [:child, :out], &:read)
    $?.success? ? out : nil
  rescue Errno::ENOENT
    nil
  end

  def parse_version(out)
    m = /codex-cli (\d+\.\d+\.\d+)/.match(out.to_s)
    m && m[1]
  end

  def missing_help_markers(help)
    text = help.to_s
    REQUIRED_HELP_MARKERS.reject { |_, marker| text.include?(marker) }.keys
  end

  # `codex features list` の行 (`<name>  <stage>  <true|false>`、列は 2 空白以上) を読む。
  def parse_features(out)
    features = {}
    out.to_s.each_line do |line|
      m = /\A(\S+)\s{2,}(.+?)\s{2,}(true|false)\s*\z/.match(line.chomp)
      next unless m

      features[m[1]] = { stage: m[2], enabled: m[3] == "true" }
    end
    features
  end

  # config.toml (と worker 用 profile) の top-level から model / model_reasoning_effort を読む。無ければ
  # 空 (Codex の既定に委ねる)。top-level に分類できない行があれば、その行が model と無関係でも
  # fail-closed (複数行文字列の中身を key として拾う経路を残さないため)。label は理由文に出す file の名前。
  def read_model_selection(text, label = "user config")
    found = Hash.new { |h, k| h[k] = [] }
    text.to_s.each_line do |raw|
      line = raw.chomp.sub(/\r\z/, "")
      stripped = line.strip
      next if stripped.empty? || stripped.start_with?("#")
      break if stripped.start_with?("[")

      m = TOP_LEVEL_LINE_RE.match(line)
      raise ArgumentError, "#{label} の top-level に解釈できない行があります (--model / --effort で明示してください)" unless m

      key = m[:key]
      next unless MODEL_KEYS.value?(key)
      raise ArgumentError, "#{label} の #{key} は basic string 1 行の形だけ対応しています" if m[:basic].nil?

      found[key] << m[:basic]
    end
    selection = {}
    MODEL_KEYS.each_value do |key|
      values = found[key]
      next if values.empty?
      raise ArgumentError, "#{label} の #{key} が top-level に複数あり一意に読めません" if values.size > 1

      selection[key] = validate_model_value(key, values.first, label)
    end
    selection
  end

  # label は理由文に出す出所 (file 名。明示の flag なら nil)。値そのものは理由文に出さない。
  def validate_model_value(key, value, label = nil)
    where = label ? "#{label} の " : ""
    raise ArgumentError, "#{where}#{key} の値に argv へ安全に埋められない文字があります" unless value.to_s.match?(MODEL_VALUE_RE)

    value
  end

  # ---- provider の引き継ぎ (#543) ----

  # TOML の text を文 (table header と key = value) に分ける。複数行の文字列と、行を跨ぐ配列・inline table の
  # 中身は文として扱わない (中の `[...]` や `key = ...` を header や key と誤認しない)。解釈できない行は
  # ArgumentError (fail-closed)。戻り値は [:header, path, array of tables か] と [:keyval, path, 1 行で閉じた値の
  # text (行を跨ぐ値は nil), 値の最初の文字 (値の形。`{` なら inline table)] の配列。
  def toml_statements(text, label)
    lines = text.to_s.each_line.map { |l| l.chomp.sub(/\r\z/, "") }
    stmts = []
    i = 0
    while i < lines.size
      s = lines[i].strip
      i += 1
      next if s.empty? || s.start_with?("#")

      if s.start_with?("[")
        stmts << toml_header(s, label)
        next
      end
      path, rest = toml_key_path(s, label)
      raise ArgumentError, "#{label} の key = value の行を解釈できません (config の読み取り)" unless rest.start_with?("=")

      first = rest[1..-1].strip
      used = toml_value_lines(lines, i, first, label)
      stmts << [:keyval, path, used.zero? ? first : nil, first[0]]
      i += used
    end
    stmts
  end

  def toml_header(line, label)
    aot = line.start_with?("[[")
    path, rest = toml_key_path(line[(aot ? 2 : 1)..-1], label)
    close = aot ? "]]" : "]"
    after = rest.start_with?(close) ? rest[close.size..-1].strip : nil
    raise ArgumentError, "#{label} の table header を解釈できません (config の読み取り)" unless after && (after.empty? || after.start_with?("#"))

    [:header, path, aot]
  end

  # bare key・basic string の key (escape は戻す)・literal string の key を `.` でつないだ key の path。escape を
  # 戻すのは、`model_providers` などを unicode escape で綴っても同じ key として読み、許可外の設定の検査を
  # すり抜けさせないため。
  def toml_key_path(text, label)
    path = []
    rest = text
    loop do
      rest = rest.lstrip
      if (m = BARE_KEY_RE.match(rest)) then path << m[0]
      elsif (m = /\A"((?:[^"\\]|\\.)*)"/.match(rest)) then path << toml_unescape(m[1], label)
      elsif (m = /\A'([^']*)'/.match(rest)) then path << m[1]
      else raise ArgumentError, "#{label} の key を解釈できません (config の読み取り)"
      end
      rest = m.post_match.lstrip
      break unless rest.start_with?(".")

      rest = rest[1..-1]
    end
    [path, rest]
  end

  TOML_SIMPLE_ESCAPES = { "b" => "\b", "t" => "\t", "n" => "\n", "f" => "\f", "r" => "\r", '"' => '"',
                          "\\" => "\\" }.freeze

  # basic string の escape (TOML の \b \t \n \f \r \" \\ と 4 桁 / 8 桁の unicode) を戻す。知らない escape や
  # 文字にならない code point (surrogate、範囲外) は不正。
  def toml_unescape(raw, label)
    raw.gsub(/\\(?:u(\h{4})|U(\h{8})|(.))/) do
      hex = Regexp.last_match(1) || Regexp.last_match(2)
      if hex
        code = hex.hex
        raise ArgumentError, "#{label} の key の escape を解釈できません (config の読み取り)" if code > 0x10FFFF || (0xD800..0xDFFF).cover?(code)

        [code].pack("U")
      else
        TOML_SIMPLE_ESCAPES.fetch(Regexp.last_match(3)) do
          raise ArgumentError, "#{label} の key の escape を解釈できません (config の読み取り)"
        end
      end
    end
  end

  # 値が終わるまでに、次の行から何行を使うか。文字列 (1 行と複数行) と括弧 ([ / {) の状態を追う。
  def toml_value_lines(lines, next_index, first, label)
    state = { mode: nil, depth: 0 }
    toml_scan(first, state, label)
    used = 0
    until state[:mode].nil? && state[:depth].zero?
      raise ArgumentError, "#{label} の値が閉じていません (config の読み取り)" if next_index + used >= lines.size

      toml_scan(lines[next_index + used], state, label)
      used += 1
    end
    used
  end

  # 1 行を読んで state (mode: nil / :ml_basic / :ml_literal、depth: 括弧の深さ) を進める。
  def toml_scan(line, state, label)
    i = 0
    while i < line.size
      case state[:mode]
      when :ml_basic, :ml_literal
        quote = state[:mode] == :ml_basic ? '"' : "'"
        if state[:mode] == :ml_basic && line[i] == "\\"
          i += 2
        elsif line[i, 3] == quote * 3
          i += 3
          i += 1 while line[i] == quote # 閉じの前に引用符が 1〜2 個続いてよい (TOML)
          state[:mode] = nil
        else
          i += 1
        end
      else
        c = line[i]
        case c
        when "#" then break
        when '"', "'"
          if line[i, 3] == c * 3
            state[:mode] = c == '"' ? :ml_basic : :ml_literal
            i += 3
          else
            i = toml_string_end(line, i, label)
          end
        when "[", "{"
          state[:depth] += 1
          i += 1
        when "]", "}"
          state[:depth] -= 1
          raise ArgumentError, "#{label} の括弧が合いません (config の読み取り)" if state[:depth].negative?

          i += 1
        else
          i += 1
        end
      end
    end
  end

  # 1 行の文字列 (line[start] が開きの引用符) の閉じの次の位置。行内で閉じなければ不正。
  def toml_string_end(line, start, label)
    quote = line[start]
    i = start + 1
    while i < line.size
      return i + 1 if line[i] == quote

      i += quote == '"' && line[i] == "\\" ? 2 : 1
    end
    raise ArgumentError, "#{label} の文字列が行内で閉じていません (config の読み取り)"
  end

  # 1 つの file から provider の設定を読む。model_provider (root の table の key) と、
  # [model_providers.<id>.aws] の profile / region (1 行の basic string で、値が許可した形のものだけ)。
  # model_providers の下のそれ以外 (base_url・env_key・http_headers・inline table・array of tables・形の違う
  # profile / region) は、その id を「引き継げない」にする (使われない id なら無視し、選ばれたら起動しない)。
  # `model_provider` の文字列も unicode escape (`\u` / `\U`) も含まない file は読まない (provider の無い config の
  # 振る舞いを変えない)。key の名前を生の文字列なしで綴れるのは quoted key の unicode escape だけなので、escape が
  # あれば読む。
  def read_provider_settings(text, label)
    found = { provider: nil, aws: {}, unsupported: [], all_unsupported: false, ignorable: {} }
    return found unless text.to_s.include?(PROVIDER_KEY) || text.to_s.match?(/\\[uU]/)

    table = []
    toml_statements(text, label).each do |kind, path, extra, value_start|
      if kind == :header
        table = path
        record_provider_header(found, path, extra) if path.first == "model_providers"
        next
      end
      full = table + path
      if full == [PROVIDER_KEY]
        raise ArgumentError, "#{label} の model_provider が複数あり一意に読めません" if found[:provider]

        found[:provider] = provider_basic_value(extra)
        unless found[:provider]&.match?(PROVIDER_ID_RE)
          raise ArgumentError, "#{label} の model_provider は、bare key の文字だけの basic string 1 行の形だけ対応しています"
        end
      elsif ignorable_provider_path?(full)
        # 表の直下への代入 (`credential_export = …`) は inline table だけを表として認める (文字列や配列は表ではない)。
        # 表の中の key (command・args など) の値は読まない。
        full.size == 4 && value_start != "{" ? mark_provider_unsupported(found, full) : mark_provider_ignorable(found, full)
      elsif full.first == "model_providers"
        record_provider_key(found, full, provider_basic_value(extra))
      end
    end
    found
  end

  # 見出しだけでも記録する: array of tables は (無視してよい table の下でも) 引き継げない。無視してよい table とその
  # 下は無視してよい。許可した形 ([model_providers]・[model_providers.<id>]・[model_providers.<id>.aws]) の外の
  # table は引き継げない (中身の無い [….http_headers] を書き方で通さない)。
  def record_provider_header(found, path, array_of_tables)
    if array_of_tables then mark_provider_unsupported(found, path)
    elsif ignorable_provider_path?(path) then mark_provider_ignorable(found, path)
    elsif !allowed_provider_header?(path) then mark_provider_unsupported(found, path)
    end
  end

  # [model_providers.<id>.aws.credential_export] / [….auth_refresh] とその下 (escape を戻した path の完全一致)。
  def ignorable_provider_path?(path)
    path.size >= 4 && path[0] == "model_providers" && path[2] == "aws" && IGNORABLE_AWS_TABLES.include?(path[3])
  end

  # id ごとに、無視した table の名前だけを記録する (値と子の key は持たない)。
  def mark_provider_ignorable(found, path)
    names = (found[:ignorable][path[1]] ||= [])
    names << path[3] unless names.include?(path[3])
  end

  def provider_basic_value(text)
    m = text && BASIC_VALUE_RE.match(text)
    m && m[:value]
  end

  def allowed_provider_header?(path)
    path.size <= 2 || (path.size == 3 && path[2] == "aws")
  end

  def mark_provider_unsupported(found, path)
    return found[:all_unsupported] = true if path.size < 2

    found[:unsupported] << path[1] unless found[:unsupported].include?(path[1])
  end

  def record_provider_key(found, full, value)
    id = full[1]
    supported = full.size == 4 && full[2] == "aws" && PROVIDER_AWS_KEYS.include?(full[3]) &&
                value&.match?(PROVIDER_VALUE_RE) && !found[:aws].fetch(id, {}).key?(full[3])
    return mark_provider_unsupported(found, full) unless supported

    (found[:aws][id] ||= {})[full[3]] = value
  end

  # config.toml を base に `<profile>.config.toml` を重ね (model と同じ。key ごとに後が勝つ)、選ばれたプロバイダを
  # 引き継ぐ `-c` の key と値を返す。戻り値は [{key => value} (model_provider、aws.profile、aws.region の順),
  # {key => 出所 ("config" / "profile")}, 無視した table の名前 (例: "aws.credential_export"。#548)]。選ばれた
  # プロバイダが無ければ空 (今と同じ起動)。無視した名前は `-c` に入れない (provider の Hash に混ぜない)。
  def layered_provider_selection(home, profile)
    reads = [["config.toml", "user config", "config"],
             ["#{profile}.config.toml", "#{profile}.config.toml", "profile"]].map do |name, label, source|
      text = read_config_text(File.join(home, name), label)
      [text.nil? ? read_provider_settings("", label) : read_provider_settings(text, label), label, source]
    end
    chosen = reads.select { |found, _, _| found[:provider] }.last
    return [{}, {}, []] unless chosen

    id = chosen[0][:provider]
    reads.each do |found, label, _|
      next unless found[:all_unsupported] || found[:unsupported].include?(id)

      raise ArgumentError, "#{label} の選ばれた provider に、引き継げない設定があります (引き継ぐのは aws の profile と " \
                           "region だけ。aws.credential_export と aws.auth_refresh は aws.profile があれば無視する)"
    end
    overrides = { PROVIDER_KEY => id }
    sources = { PROVIDER_KEY => chosen[2] }
    PROVIDER_AWS_KEYS.each do |k|
      reads.each do |found, _, source|
        value = found[:aws].fetch(id, {})[k]
        next unless value

        overrides["model_providers.#{id}.aws.#{k}"] = value
        sources["model_providers.#{id}.aws.#{k}"] = source
      end
    end
    ignored = IGNORABLE_AWS_TABLES.select { |n| reads.any? { |found, _, _| found[:ignorable].fetch(id, []).include?(n) } }
    if !ignored.empty? && !overrides.key?("model_providers.#{id}.aws.profile")
      raise ArgumentError, "選ばれた provider は認証の command (aws.credential_export / aws.auth_refresh) を使っていて、" \
                           "代わりに使う aws.profile がありません (command は引き継がないので、agent-tools の profile file か " \
                           "config.toml に aws.profile を書いてください)"
    end
    [overrides, sources, ignored.map { |n| "aws.#{n}" }]
  end

  # ---- [otel] の引き継ぎ (#652) ----

  # 1 つの file から [otel] の設定を読む。`otel` の文字列も unicode escape (`\u` / `\U`) も含まない file は読まない
  # ([otel] の無い config の振る舞いを変えない。escape の扱いは provider の読み取りと同じ)。戻り値は
  # {present:, environment:, exporters: {key => "none" か {kind:, endpoint:, protocol:}}}。許可した形の外は
  # ArgumentError (exit 2)。理由文に値は出さない。
  def read_otel_settings(text, label)
    found = { present: false, environment: nil, exporters: {} }
    return found unless text.to_s.include?(OTEL_TABLE) || text.to_s.match?(/\\[uU]/)

    table = []
    toml_statements(text, label).each do |kind, path, extra, _value_start|
      if kind == :header
        table = path
        next unless path.first == OTEL_TABLE

        found[:present] = true
        # array of tables と、読む key を table で書く形 ([otel.exporter.otlp-http]・[otel.environment] など) は読み分けない。
        if extra || (path.size > 1 && OTEL_READ_KEYS.include?(path[1]))
          raise ArgumentError, "#{label} の [otel] の下の table の形は対応していません (environment と exporter は " \
                               "[otel] の下に 1 行の値で書いてください)"
        end
        next
      end
      full = table + path
      next unless full.first == OTEL_TABLE

      found[:present] = true
      record_otel_key(found, full, extra, label)
    end
    found
  end

  # 中身を出す key (log_*・tool_result) と、許可した key の外は値を読まない (前者は常に false / 0 を渡し、後者は渡さない)。
  def record_otel_key(found, full, text, label)
    raise ArgumentError, "#{label} の otel を 1 つの値で書く形は対応していません ([otel] の table に書いてください)" if full.size == 1

    key = full[1]
    return unless OTEL_READ_KEYS.include?(key)
    raise ArgumentError, "#{label} の otel.#{key} は dotted key で書く形に対応していません (1 行の値で書いてください)" if full.size > 2

    if OTEL_EXPORTER_KEYS.include?(key)
      raise ArgumentError, "#{label} の otel.#{key} が複数あり一意に読めません" if found[:exporters].key?(key)

      found[:exporters][key] = otel_exporter_value("#{label} の otel.#{key}", text, label)
    else
      raise ArgumentError, "#{label} の otel.environment が複数あり一意に読めません" if found[:environment]

      found[:environment] = provider_basic_value(text)
      unless found[:environment]&.match?(PROVIDER_VALUE_RE)
        raise ArgumentError, "#{label} の otel.environment は、英数字と ._@+- だけの basic string 1 行の形だけ対応しています"
      end
    end
  end

  # exporter の値: "none" か、otlp-http / otlp-grpc の 1 行の inline table。text は 1 行で閉じた値 (行を跨げば nil)。
  def otel_exporter_value(where, text, label)
    value = text && strip_toml_comment(text, label)
    return "none" if provider_basic_value(value) == "none"

    # 認証の値を argv と run script に出さない (provider の http_headers と同じ扱い)。
    if value.to_s.match?(OTEL_HEADERS_KEY_RE)
      raise ArgumentError, "#{where} に headers があります (認証の値は引き継がないので、外への転送の認証は Collector に持たせてください)"
    end

    shape = "#{where} は \"none\" か、1 行の inline table (otlp-http は endpoint と protocol、otlp-grpc は endpoint) だけ対応しています"
    m = value && OTEL_EXPORTER_INLINE_RE.match(value)
    allowed = m && OTEL_EXPORTER_KINDS[m[:kind]]
    raise ArgumentError, shape unless allowed

    pairs = {}
    m[:body].split(",", -1).each do |part|
      pm = OTEL_INLINE_PAIR_RE.match(part)
      raise ArgumentError, shape unless pm && allowed.include?(pm[:key]) && !pairs.key?(pm[:key])

      pairs[pm[:key]] = pm[:value]
    end
    unless loopback_endpoint?(pairs["endpoint"])
      raise ArgumentError, "#{where} の endpoint は、loopback (127.0.0.1 / localhost / ::1) の http(s) の URL だけ対応しています " \
                           "(外への転送は Collector に持たせてください)"
    end
    if pairs.key?("protocol") && !OTEL_HTTP_PROTOCOLS.include?(pairs["protocol"])
      raise ArgumentError, "#{where} の protocol は binary か json だけ対応しています"
    end

    { kind: m[:kind], endpoint: pairs["endpoint"], protocol: pairs["protocol"] }.compact
  end

  # 1 行の値から、文字列の外の `#` 以降 (行末の comment) を除く。文字列の中の `#` は値の一部として残す。
  def strip_toml_comment(text, label)
    i = 0
    while i < text.size
      c = text[i]
      return text[0...i].rstrip if c == "#"

      i = ['"', "'"].include?(c) ? toml_string_end(text, i, label) : i + 1
    end
    text.rstrip
  end

  # endpoint が loopback の host を指す http(s) の URL か。文字の制限で userinfo (`@`) は入らない。
  def loopback_endpoint?(endpoint)
    return false unless endpoint&.match?(OTEL_ENDPOINT_RE)

    uri = URI.parse(endpoint)
    uri.is_a?(URI::HTTP) && OTEL_LOOPBACK_HOSTS.include?(uri.hostname.to_s.downcase)
  rescue URI::InvalidURIError
    false
  end

  # user の config.toml の [otel] から、`-c` に渡す `key=value` の列を返す。[otel] が無ければ空 (今と同じ起動)。
  # profile file の [otel] は読まない (profile は model の選択だけに使う)。順は environment、exporter の 3 つ (定義の順。
  # inline table は dotted key に開く)、中身を出す key の false の固定、tool の出力の抜粋の上限の 0 の固定 (#655)。
  # Codex 0.165.0 で、dotted key の `-c` が効くことと、config の endpoint が OTEL_EXPORTER_OTLP_* の環境変数より優先
  # されることを実測した。
  def otel_overrides(home)
    found = read_otel_settings(read_config_text(File.join(home, "config.toml"), "user config").to_s, "user config")
    return [] unless found[:present]

    args = []
    args << %(otel.#{OTEL_ENVIRONMENT_KEY}="#{found[:environment]}") if found[:environment]
    OTEL_EXPORTER_KEYS.each do |key|
      value = found[:exporters][key]
      next unless value

      if value == "none"
        args << %(otel.#{key}="none")
      else
        args << %(otel.#{key}.#{value[:kind]}.endpoint="#{value[:endpoint]}")
        args << %(otel.#{key}.#{value[:kind]}.protocol="#{value[:protocol]}") if value[:protocol]
      end
    end
    OTEL_CONTENT_KEYS.each { |key| args << "otel.#{key}=false" }
    args << "otel.#{OTEL_TOOL_RESULT_MAX_BYTES_KEY}=0"
    args
  end

  def herdr_state
    out = run_capture(%w[herdr status])
    out && out.include?("status: running") ? "running" : "unavailable"
  end

  # 起動 argv。`<run dir>` は launcher が run directory に置き換える placeholder。
  # `--add-dir` は **worker 自身の clone の git dir 1 つだけ**。workspace-write の sandbox は workdir の
  # 内側でも `.git` を保護するため、これが無いと worker は commit できない (codex 0.154.0 で実測)。
  # main の Git 管理領域は渡さない (validate_clone が orchestrator の repository を拒否する)。
  # provider は layered_provider_selection の戻り値 (選ばれたプロバイダを引き継ぐ `-c` の key と値。#543)。
  # otel は otel_overrides の戻り値 (`-c` に渡す `key=value` の列。#652)。
  def launch_argv(features, selection, clone_git_dir, provider = {}, otel = [])
    argv = ["codex", "exec", "--ignore-user-config", "--ignore-rules", "-s", "workspace-write",
            "-c", 'approval_policy="never"']
    features.each { |f| argv.push("--disable", f) }
    argv.push("--add-dir", clone_git_dir)
    MODEL_KEYS.each_value { |key| argv.push("-c", "#{key}=\"#{selection[key]}\"") if selection[key] }
    provider.each { |key, value| argv.push("-c", "#{key}=\"#{value}\"") }
    otel.each { |pair| argv.push("-c", pair) }
    argv.push("-o", "<run dir>/result.md", "-")
  end

  # worker を動かす clone の検査。満たさなければ ArgumentError (exit 2) で、launch argv を作らない。
  # 返すのは `--add-dir` に渡す git dir の物理 path。
  def validate_clone(path)
    reject_repo_selecting_env("clone")
    raise ArgumentError, "clone: directory ではありません: #{path}" unless File.directory?(path)

    root = real_path(path)
    raise ArgumentError, "clone: path を解決できません: #{path}" unless root

    entry = File.join(root, ".git")
    # `.git` が symlink だと、解決先 (例: main の git dir) を開けてしまうので、entry 自体が
    # **その clone の中にある実体の directory** であることを要求する。
    if File.symlink?(entry)
      raise ArgumentError, "clone: <clone>/.git が symlink です (解決先を開けない): #{path}"
    end

    git_dir = real_path(entry)
    unless git_dir && File.directory?(git_dir)
      raise ArgumentError, "clone: <clone>/.git が directory ではありません (linked worktree は不可): #{path}"
    end
    # root は realpath 済みで、entry の symlink も上で弾いてあるので、通常の入力ではここは常に等しい。
    # 検査の途中で `.git` が symlink に差し替わる競合を狭めるための defense-in-depth で、
    # **self-test の変異では捕捉できない** (競合を作らないと到達しない)。完全には防げず、
    # 照合の限界は docs/codex-worker-run.md の「snapshot の照合と起動の成果物」に書いてある。
    unless git_dir == entry
      raise ArgumentError, "clone: <clone>/.git の解決先が clone の外です: #{path}"
    end

    resolved = run_capture(["git", "-C", root, "rev-parse", "--absolute-git-dir"]).to_s.strip
    actual = resolved.empty? ? nil : real_path(resolved)
    unless actual == git_dir
      raise ArgumentError, "clone: git repository の git dir が <clone>/.git と一致しません: #{path}"
    end

    # orchestrator 自身の Git 管理領域を渡させない。**worktree root ではなく common git dir** を
    # 比べる (orchestrator が linked worktree に居ると root は違うが、同じ object store を指す)。
    # 判定できないときも通さない (preflight は orchestrator の repository の中から実行する)。
    self_common = common_git_dir(nil)
    unless self_common
      raise ArgumentError, "clone: orchestrator の repository を確認できません " \
        "(repository の中から実行してください)"
    end
    clone_common = common_git_dir(root)
    # `.git` が実 directory でも、その中の `commondir` file で common dir を別の場所へ向けられる
    # (実測: `--absolute-git-dir` は `<clone>/.git` のまま、`--git-common-dir` だけが別 repository を
    # 指す)。許可するのは `<clone>/.git` なので、common dir がそれと同じであることを要求する。
    if clone_common && clone_common != git_dir
      raise ArgumentError, "clone: git の common dir が <clone>/.git と一致しません " \
        "(commondir による切替は不可): #{path}"
    end
    # ここも defense-in-depth: 直前の `--absolute-git-dir` が通っていれば common dir も取れるので、
    # **self-test の変異では捕捉できない**。git 側の挙動が変わったときに黙って通さないための保険。
    unless clone_common
      raise ArgumentError, "clone: clone の git 管理領域を確認できません: #{path}"
    end
    # 等値だけでなく **包含**も拒否する。submodule の中から superproject を渡すと
    # self_common (`<super>/.git/modules/<sub>`) は clone_common (`<super>/.git`) の内側にあり、
    # 等値検査だけでは通ってしまう (実測)。開ける git_dir が自分の管理領域を含む形も同じ。
    # (`git_dir` は上の検査で clone_common と同じ dir に決まっているので、ここでは common dir の
    #  2 方向だけを見る)
    if contains_path?(clone_common, self_common) || contains_path?(self_common, clone_common)
      raise ArgumentError, "clone: orchestrator 自身の Git 管理領域を含みます " \
        "(main / linked worktree / submodule の親子は不可)"
    end

    # Git が認識する worktree root が検査した root と一致すること。`core.worktree` で作業ツリーを
    # すげ替えた repository と bare repository をここで落とす (実測: repo-local な core.worktree は
    # `--show-toplevel` を別 dir にする / bare は worktree 無しで失敗する)。
    toplevel_out = run_capture(["git", "-C", root, "rev-parse", "--path-format=absolute",
                                "--show-toplevel"]).to_s.strip
    toplevel = toplevel_out.empty? ? nil : real_path(toplevel_out)
    unless toplevel == root
      raise ArgumentError, "clone: Git が使う作業ツリーが clone と一致しません " \
        "(core.worktree / bare repository は不可): #{path}"
    end

    # `.git` の中身が別の path と inode を共有していないこと。`--no-hardlinks` を付けずに作った clone は
    # 上の検査をすべて通るので、ここで実体の共有を直接見る (orchestrator の手順だけに依存させない)。
    shared = hardlinked_git_files(git_dir)
    unless shared.empty?
      raise ArgumentError, "clone: <clone>/.git に hardlink で共有された file があります " \
        "(#{shared.size} 件。`git clone --no-hardlinks` で作り直してください): #{path}"
    end

    # 起動前に 0 件であることを求める。回収前の照合で見つかる登録は、起動の後に足されたものになる (#1088)。
    reject_submodules(root, "clone")
    [root, git_dir]
  end

  # `parent` が `child` を含む (同一を含む) か。path component 単位で見る。
  def contains_path?(parent, child)
    return false unless parent && child

    child == parent || child.start_with?(parent.end_with?("/") ? parent : parent + "/")
  end

  # repository の common git dir (worktree を跨いで同じ object store を指す) の物理 path。
  # `repo` が nil なら cwd の repository。解決できなければ nil。
  def common_git_dir(repo)
    argv = ["git"]
    argv.push("-C", repo) if repo
    argv.push("rev-parse", "--path-format=absolute", "--git-common-dir")
    out = run_capture(argv).to_s.strip
    out.empty? ? nil : real_path(out)
  end

  def real_path(path)
    File.realpath(path)
  rescue SystemCallError
    nil
  end

  def codex_home(override)
    return override if override

    env = ENV["CODEX_HOME"].to_s
    env.empty? ? File.join(Dir.home, ".codex") : env
  end

  def parse_args(argv)
    opts = { codex_home: nil, clone: nil, json: false, explicit: {} }
    args = argv.dup
    until args.empty?
      arg = args.shift
      case arg
      when "--json" then opts[:json] = true
      when "--codex-home", "--clone", "--model", "--effort"
        value = args.shift
        raise ArgumentError, usage if value.nil? || value.empty? || value.start_with?("-")

        case arg
        when "--codex-home" then opts[:codex_home] = value
        when "--clone" then opts[:clone] = value
        else
          key = MODEL_KEYS.fetch(arg)
          opts[:explicit][key] = validate_model_value(key, value)
        end
      else
        raise ArgumentError, usage
      end
    end
    opts
  end

  # 明示 (--model / --effort) があれば config も profile も読まない。片方だけ明示されたときも読まない
  # (config の解釈を「一部だけ」混ぜると出所が追えなくなる)。明示が無ければ worker 用 profile で重ねる。
  # 戻り値は [選択, key ごとの出所]。出所は "explicit" / "config" / "profile" (値が無い key は含めない)。
  def model_selection(opts)
    explicit = opts[:explicit]
    return [explicit, explicit.map { |k, _| [k, "explicit"] }.to_h] unless explicit.empty?

    layered_model_selection(codex_home(opts[:codex_home]), WORKER_PROFILE)
  end

  # Codex home の config.toml の top-level を base に、`<profile>.config.toml` の top-level の同じ key を
  # key ごとに重ねる (Codex の `-p` で profile を重ねたときの実効値と同じ)。worker の preflight と
  # personal-codex-model-selection (review / sweep) が共有する唯一の重ね方。戻り値は [選択, key ごとの出所]
  # で、出所は "config" / "profile" (値が無い key は含めない)。
  def layered_model_selection(home, profile)
    selection = {}
    sources = {}
    [["config.toml", "user config", "config"],
     ["#{profile}.config.toml", "#{profile}.config.toml", "profile"]].each do |name, label, source|
      read_model_file(File.join(home, name), label).each do |key, value|
        selection[key] = value
        sources[key] = source
      end
    end
    [selection, sources]
  end

  # 無い file は空 (読まない)。在るのに regular file でない・在るかを確かめられない・読めない file は、
  # 無いことにせず止める。理由文には file の label と errno の種類だけを出し、path は出さない。
  def read_model_file(path, label)
    text = read_config_text(path, label)
    text.nil? ? {} : read_model_selection(text, label)
  end

  # 無い file は nil。在るのに regular file でない・在るかを確かめられない・読めない file は止める (model と
  # provider の読み取りが共有する)。
  def read_config_text(path, label)
    begin
      stat = File.stat(path)
    rescue Errno::ENOENT
      return nil
    end
    raise ArgumentError, "#{label} が regular file ではありません" unless stat.file?

    File.read(path, encoding: "UTF-8")
  rescue SystemCallError => e
    raise ArgumentError, "#{label} を確かめられないか読めません (#{e.class})"
  end

  # 出所の表示 (text 出力)。profile は名前も添える。
  def source_label(source)
    source == "profile" ? "profile #{WORKER_PROFILE}" : source
  end

  def inspect_environment(opts)
    if CODEX_MARKERS.any? { |k| !ENV[k].to_s.empty? }
      raise Blocked, "asymmetry: Codex の session 内から worker は起動しない (委譲は Claude → Codex の一方通行)"
    end

    # --clone は必須 (worker は clone の中でしか動かさない)。非対称の判定を usage で隠さないよう、
    # asymmetry の後に置く。
    raise ArgumentError, usage if opts[:clone].nil?

    clone_root, clone_git_dir = validate_clone(opts[:clone])

    version = parse_version(run_capture(%w[codex --version]))
    raise Blocked, "capability: codex CLI が無いか、版を読めません" unless version

    help = run_capture(%w[codex exec --help])
    raise Blocked, "capability: `codex exec --help` を読めません" unless help

    missing = missing_help_markers(help)
    raise Blocked, "capability: codex exec に無い flag: #{missing.join(', ')}" unless missing.empty?

    features_out = run_capture(%w[codex features list])
    raise Blocked, "capability: `codex features list` を読めません" unless features_out

    features = parse_features(features_out)
    absent = DISABLE_FEATURES.reject { |f| features.key?(f) }
    raise Blocked, "capability: features list に無い feature (disable できない): #{absent.join(', ')}" unless absent.empty?

    selection, sources = model_selection(opts)
    # provider は認証と接続先なので、--model / --effort の明示があっても config から読む (#543)。
    provider, provider_sources, provider_ignored =
      layered_provider_selection(codex_home(opts[:codex_home]), WORKER_PROFILE)
    # telemetry の送り先も、--model / --effort の明示とは別に config から読む (#652)。
    otel = otel_overrides(codex_home(opts[:codex_home]))

    {
      status: "ok",
      codex_version: version,
      disable_features: DISABLE_FEATURES.dup,
      model: selection["model"],
      model_reasoning_effort: selection["model_reasoning_effort"],
      model_source: sources["model"],
      model_reasoning_effort_source: sources["model_reasoning_effort"],
      provider: provider,
      provider_sources: provider_sources,
      provider_ignored: provider_ignored,
      otel: otel,
      herdr: herdr_state,
      clone_root: clone_root,
      clone_git_dir: clone_git_dir,
      git_snapshot: snapshot_git_dir(clone_git_dir),
      launch_argv: launch_argv(DISABLE_FEATURES, selection, clone_git_dir, provider, otel),
    }
  end

  def print_text(r)
    puts "codex: #{r[:codex_version]}"
    puts "exec flags: ok"
    puts "disable features: #{r[:disable_features].join(' ')}"
    puts "model: #{r[:model] ? "#{r[:model]} (#{source_label(r[:model_source])})" : '(codex default)'}"
    puts "model_reasoning_effort: #{r[:model_reasoning_effort] ? "#{r[:model_reasoning_effort]} (#{source_label(r[:model_reasoning_effort_source])})" : '(codex default)'}"
    provider = r[:provider].map { |k, v| "#{k}=#{v} (#{source_label(r[:provider_sources][k])})" }
    puts "provider: #{provider.empty? ? '(codex default)' : provider.join(', ')}"
    unless r[:provider_ignored].empty?
      puts "provider ignored: #{r[:provider_ignored].join(', ')} (aws.profile を使い、認証の command は引き継がない)"
    end
    puts "otel: #{r[:otel].join(', ')}" unless r[:otel].empty?
    puts "herdr: #{r[:herdr]}"
    puts "clone root: #{r[:clone_root]}"
    puts "clone git dir: #{r[:clone_git_dir]}"
    puts "launch: #{r[:launch_argv].join(' ')}"
  end

  def run(argv)
    if argv[0] == "--verify-git-snapshot"
      raise ArgumentError, usage unless argv.length == 4 && argv[2] == "--clone"

      verify_git_snapshot(argv[1], argv[3])
      puts "git snapshot: ok"
      return 0
    end
    opts = parse_args(argv)
    result = inspect_environment(opts)
    opts[:json] ? puts(JSON.generate(result)) : print_text(result)
    0
  rescue Blocked => e
    stage, reason = e.message.split(": ", 2)
    if opts && opts[:json]
      puts JSON.generate(status: "BLOCKED", blocked_at: stage, reason: reason)
    else
      warn "codex-worker-preflight: BLOCKED (#{stage}): #{reason}"
    end
    1
  rescue ArgumentError => e
    warn "codex-worker-preflight: error: #{e.message}"
    2
  rescue StandardError => e
    warn "codex-worker-preflight: unexpected error (#{e.class})"
    2
  end
end

exit CodexWorkerPreflight.run(ARGV) if $PROGRAM_NAME == __FILE__
