#!/bin/sh
# personal-codex-worker-preflight.rb の self-test。
# 純粋ロジック (help marker / features table / model 選択の読み取り / launch argv) は check_helper の
# Ruby unit、codex / herdr 連携は PATH 上の fake command で integration 検証する (実 codex /
# herdr / network には触れない)。fail-closed の各分岐に独立した負例を置き、検査を 1 つ外すと
# 落ちる形にする (定義の一覧は test 側に固定値で持ち、実装の定数に依存させない。Codex の 3 command
# の「出力は正常だが exit が非ゼロ」も subcommand ごとに負例を持つ。herdr は任意の状態表示なので
# 非ゼロでも exit 0 のまま unavailable)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src="$repo_root/shared/scripts/personal-codex-worker-preflight.rb"
[ -f "$src" ] || fail "missing $src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ---- Ruby unit checks: 純粋ロジック ------------------------------------------
ruby -r"$script_dir/lib/check_helper" - "$src" <<'RUBY'
require ARGV[0]
P = CodexWorkerPreflight

# 定義を固定値で pin する (実装側から marker / feature / key を 1 つ削ると検知される)。
check("必須 marker の一覧",
      P::REQUIRED_HELP_MARKERS.keys.sort == ["config override", "extra writable dir", "feature disable",
                                              "result file", "rules ignore", "sandbox flag", "stdin prompt",
                                              "user config ignore", "workspace-write mode"])
check("必須 marker の文字列",
      P::REQUIRED_HELP_MARKERS.values.sort == ["--add-dir", "--config", "--disable", "--ignore-rules",
                                                "--ignore-user-config", "--output-last-message", "--sandbox",
                                                "`-`", "workspace-write"])
check("disable する feature の一覧", P::DISABLE_FEATURES == %w[apps computer_use browser_use])
check("再指定する key の一覧", P::MODEL_KEYS == { "--model" => "model", "--effort" => "model_reasoning_effort" })
check("git snapshot の変更 allowlist は branch への commit の領域に固定 (#493)",
      P::GIT_MUTABLE_DIRS == %w[objects objects/pack refs refs/heads logs logs/refs logs/refs/heads] &&
      P::GIT_MUTABLE_FILES == %w[HEAD index COMMIT_EDITMSG ORIG_HEAD AUTO_MERGE REBASE_HEAD])
hex40 = "0123456789abcdef0123456789abcdef01234567"
hex64 = "#{hex40}0123456789abcdef01234567"
allowed = ["HEAD", "index", "AUTO_MERGE", "REBASE_HEAD", "objects", "objects/ab", "objects/ab/#{hex40[2..]}", "objects/ab/#{hex64[2..]}",
           "objects/pack", "objects/pack/pack-#{hex40}.pack", "objects/pack/pack-#{hex40}.idx",
           "objects/pack/pack-#{hex64}.rev", "refs/heads", "refs/heads/main", "refs/heads/codex/issue-1",
           "logs/HEAD", "logs/refs/heads/main", "logs/refs/heads/codex/issue-1"]
denied = ["packed-refs", "config", "info/refs", "objects/info", "objects/info/alternates",
          "objects/info/http-alternates", "objects/info/packs", "objects/info/commit-graph",
          "objects/ab/not-an-object", "objects/pack/pack-#{hex40}.keep", "refs/replace/#{hex40}", "refs/tags/v1",
          "refs/stash", "refs/remotes/origin/main", "logs/refs/stash", "logs/refs/remotes/origin/main", "hooks/pre-commit"]
check("allowlist の path の形 (許すもの)", allowed.all? { |p| P.mutable_git_path?(p) })
check("allowlist の path の形 (許さないもの)", denied.none? { |p| P.mutable_git_path?(p) })

HELP_OK = <<~H
  Options:
    -c, --config <key=value>
        --add-dir <DIR>
        --disable <FEATURE>
    -s, --sandbox <SANDBOX_MODE>
            [possible values: read-only, workspace-write, danger-full-access]
        --ignore-user-config
        --ignore-rules
    -o, --output-last-message <FILE>
  Arguments:
    [PROMPT]  If not provided as an argument (or if `-` is used), instructions are read from stdin.
H
check("help に全 marker があれば missing なし", P.missing_help_markers(HELP_OK).empty?)
{ "--config" => "config override", "--disable" => "feature disable", "--sandbox" => "sandbox flag",
  "workspace-write" => "workspace-write mode", "--ignore-user-config" => "user config ignore",
  "--ignore-rules" => "rules ignore", "--output-last-message" => "result file", "--add-dir" => "extra writable dir",
  "`-`" => "stdin prompt" }.each do |text, name|
  check("#{text} が無いと #{name} が missing", P.missing_help_markers(HELP_OK.sub(text, "")) == [name])
end
check("nil help は 9 marker すべて missing", P.missing_help_markers(nil).size == 9)

check("version を読む", P.parse_version("codex-cli 0.154.0\n") == "0.154.0")
check("version 形でなければ nil", P.parse_version("something else").nil?)

FEATURES = <<~F
  apply_patch_preserve_line_endings        under development  false
  apps                                     stable             true
  browser_use                              stable             true
  computer_use                             stable             true
  js_repl                                  removed            false
F
feats = P.parse_features(FEATURES)
check("features table を name => {stage, enabled} に読む",
      feats["apps"] == { stage: "stable", enabled: true } &&
      feats["apply_patch_preserve_line_endings"] == { stage: "under development", enabled: false })
check("列が 2 空白未満の行は読まない", P.parse_features("apps stable true\n").empty?)
check("第 1 区切りだけが 1 空白の行は読まない", P.parse_features("apps stable  true\n").empty?)
check("第 2 区切りだけが 1 空白の行は読まない", P.parse_features("apps  stable true\n").empty?)
check("boolean 列が true / false 以外の行は読まない", P.parse_features("apps  stable  unknown\n").empty?)
check("先頭に空白がある行は読まない (\\A の除去を捕捉)", P.parse_features(" apps  stable  true\n").empty?)
check("boolean の後ろに余分な文字がある行は読まない (\\z の除去を捕捉)", P.parse_features("apps  stable  true-junk\n").empty?)

def sel(text)
  CodexWorkerPreflight.read_model_selection(text)
end

def sel_error?(text)
  CodexWorkerPreflight.read_model_selection(text)
  false
rescue ArgumentError
  true
end

# 検査ごとに理由文が違うことを固定する (exit code が同じ検査を 1 つ外しても捕捉できるように)。
def sel_error_msg(text)
  CodexWorkerPreflight.read_model_selection(text)
  nil
rescue ArgumentError => e
  e.message
end

check("top-level の model と effort を読む",
      sel("model = \"gpt-x\"\nmodel_reasoning_effort = \"xhigh\" # note\n") ==
      { "model" => "gpt-x", "model_reasoning_effort" => "xhigh" })
check("片方だけでも読む", sel("model = \"gpt-x\"\n") == { "model" => "gpt-x" })
check("無ければ空 (Codex の既定に委ねる)", sel("") == {} && sel("other = \"x\"\n") == {})
check("table header より後の model は読まない", sel("[profiles.a]\nmodel = \"other\"\n") == {})
check("comment 行は読まない", sel("# model = \"gpt-x\"\n") == {})
check("CRLF でも読める", sel("model = \"gpt-x\"\r\n") == { "model" => "gpt-x" })
check("1 行で閉じる配列・literal string・bare scalar の行は通る",
      sel("notify = [\"a\", \"b\"]\nx = 'lit'\nn = 12\nb = true\nmodel = \"gpt-x\"\n") == { "model" => "gpt-x" })
check("値の中の [ は header と誤認しない", sel("s = \"[not a header]\"\nmodel = \"gpt-x\"\n") == { "model" => "gpt-x" })
check("許可した文字だけの値は通る", sel("model = \"gpt-6.1_astra-x\"\n") == { "model" => "gpt-6.1_astra-x" })

check("複数行文字列の開始行は fail-closed (偽 key が 1 つでも拾わない)",
      sel_error?("developer_instructions = '''\nmodel = \"CANARY\"\n[example]\n'''\nmodel = \"gpt-x\"\n"))
check("複数行文字列 (basic) も fail-closed", sel_error?("note = \"\"\"\nmodel = \"b\"\n\"\"\"\n"))
check("1 行の三重引用符 (basic) は分類に落ちる (basic string の \" 除外を外すと通ってしまう)",
      sel_error?("note = \"\"\"x\"\"\"\n"))
check("basic 複数行文字列の中の偽 model と [example] は、閉じ行に依存せず拒否される",
      sel_error?("note = \"\"\"\nmodel = \"CANARY\"\n[example]\n\"\"\"\nmodel = \"gpt-x\"\n"))
check("複数行に跨る配列 (継続行) は fail-closed", sel_error?("notify = [\n  \"a\",\n]\nmodel = \"gpt-x\"\n"))
check("comment の ] で閉じたように見える配列 + [ 始まりの継続行は fail-closed (header と誤認しない)",
      sel_error?("matrix = [ # ]\n  [1, 2]\n]\nmodel = \"gpt-x\"\n"))
check("配列の要素に \"\"\" / ''' があれば fail-closed",
      sel_error?("note = [\"\"\"x\"\"\"]\n") && sel_error?("note = ['''x''']\n"))
check("配列の要素の文字列に ] / [ / # があれば fail-closed",
      sel_error?("a = [\"x]y\"]\n") && sel_error?("a = [\"x[y\"]\n") && sel_error?("a = [\"x#y\"]\n"))
check("入れ子の配列は fail-closed", sel_error?("a = [1, [2]]\n"))
check("配列の basic string 要素に \\ があれば fail-closed", sel_error?("a = [\"x\\\\y\"]\n"))
check("配列の literal string 要素に # / [ / ] があれば fail-closed (除外を個別に)",
      sel_error?("a = ['x#y']\n") && sel_error?("a = ['x[y']\n") && sel_error?("a = ['x]y']\n"))
check("配列の literal string 要素に \\ があるのは通る (literal に escape は無い)",
      sel("a = ['x\\\\y']\nmodel = \"gpt-x\"\n") == { "model" => "gpt-x" })
check("配列の要素に , や = を含む文字列は同じ行で閉じるので通る",
      sel("a = [\"a,b\", 'k=v']\nmodel = \"gpt-x\"\n") == { "model" => "gpt-x" })
# 理由文を固定 (検査の重複を除去したときに区別できるように)
check("分類に落ちる行の理由文", sel_error_msg("weird line\n").to_s.include?("解釈できない行"))
check("basic string の値に \\ があれば分類に落ちる (model 以外の key でも。charset 検査に依存しない)",
      sel_error_msg("note = \"x\\\\y\"\n").to_s.include?("解釈できない行"))
check("model が basic string 以外のときの理由文", sel_error_msg("model = 'lit'\n").to_s.include?("basic string 1 行"))
check("model の値の charset の理由文", sel_error_msg("model = \"a b\"\n").to_s.include?("安全に埋められない文字"))
check("model が重複のときの理由文", sel_error_msg("model = \"a\"\nmodel = \"b\"\n").to_s.include?("複数あり"))
check("平坦な配列 (空・末尾 comma・空白あり) は通る",
      sel("a = []\nb = [ ]\nc = [1, 2,]\nd = [ \"x\" , 'y' ]\nmodel = \"gpt-x\"\n") == { "model" => "gpt-x" })
check("inline table は fail-closed", sel_error?("t = { a = 1 }\n"))
check("quoted key は fail-closed", sel_error?("\"model\" = \"gpt-x\"\n") && sel_error?("'model_reasoning_effort' = \"x\"\n"))
check("dotted key は fail-closed", sel_error?("model.name = \"x\"\n"))
check("escape を含む文字列は fail-closed", sel_error?("model = \"a\\\"\"\n"))
check("model の値が basic string 以外は fail-closed", sel_error?("model = 'gpt-x'\n") && sel_error?("model = gpt\n"))
check("同じ key が複数なら fail-closed", sel_error?("model = \"a\"\nmodel = \"b\"\n"))
check("値に空白があれば fail-closed", sel_error?("model = \"a b\"\n"))
check("値が空なら fail-closed", sel_error?("model = \"\"\n"))
check("model と無関係な行でも分類できなければ fail-closed", sel_error?("weird line\nmodel = \"gpt-x\"\n"))

argv = P.launch_argv(%w[apps computer_use], { "model" => "gpt-x", "model_reasoning_effort" => "xhigh" },
                     "/tmp/clone/.git")
check("launch argv は --ignore-user-config + --ignore-rules + workspace-write + approval never を固定",
      argv[0, 8] == ["codex", "exec", "--ignore-user-config", "--ignore-rules", "-s", "workspace-write",
                     "-c", 'approval_policy="never"'])
check("launch argv に disable が並ぶ",
      argv.each_cons(2).include?(["--disable", "apps"]) && argv.each_cons(2).include?(["--disable", "computer_use"]))
check("launch argv に model / effort の再指定が並ぶ",
      argv.each_cons(2).include?(["-c", 'model="gpt-x"']) &&
      argv.each_cons(2).include?(["-c", 'model_reasoning_effort="xhigh"']))
check("選択が無ければ再指定を付けない",
      P.launch_argv(%w[apps], {}, "/tmp/clone/.git").none? { |a| a.start_with?("model") })
check("launch argv に clone の git dir を 1 つだけ --add-dir する",
      argv.each_cons(2).include?(["--add-dir", "/tmp/clone/.git"]) &&
      argv.count("--add-dir") == 1)
check("launch argv は result file と stdin prompt で終わる", argv.last(3) == ["-o", "<run dir>/result.md", "-"])
check("launch argv に --ephemeral や mcp_servers を付けない",
      !argv.include?("--ephemeral") && argv.none? { |a| a.include?("mcp_servers") })

# ---- provider の引き継ぎ (#543) ----
# 想定外の例外も test を止めずに、比べる値 (error の Hash) にして assertion で落とす。
def prov(text)
  P.read_provider_settings(text, "cfg")
rescue StandardError => e
  { error: "#{e.class}: #{e.message}" }
end

def prov_error(text)
  P.read_provider_settings(text, "cfg")
  nil
rescue ArgumentError => e
  e.message
rescue StandardError => e
  "unexpected #{e.class}"
end

BEDROCK = <<~TOML
  model = "gpt-x"
  model_provider = "amazon-bedrock"
  [model_providers.amazon-bedrock.aws]
  profile = "work"
  region = "us-west-2" # note
TOML
check("model_provider の文字列が無い file は読まない (解釈できない行があっても今と同じ)",
      prov("weird line\n[x\nmodel = \"gpt-x\"\n") == { provider: nil, aws: {}, unsupported: [], all_unsupported: false, ignorable: {} })
check("組み込みの amazon-bedrock の provider と aws の profile / region を読む",
      prov(BEDROCK) == { provider: "amazon-bedrock", aws: { "amazon-bedrock" => { "profile" => "work", "region" => "us-west-2" } },
                         unsupported: [], all_unsupported: false, ignorable: {} })
fake_header = "[model_providers.amazon-bedrock.aws]\nregion = \"CANARY\"\n[model_providers.amazon-bedrock]\nbase_url = \"CANARY\"\n"
check("複数行の basic string の中の偽の header と key を読まない",
      prov("model_provider = \"amazon-bedrock\"\nnote = \"\"\"\n#{fake_header}\"\"\"\n") ==
      { provider: "amazon-bedrock", aws: {}, unsupported: [], all_unsupported: false, ignorable: {} })
check("複数行の literal string の中も読まない",
      prov("model_provider = \"amazon-bedrock\"\nnote = '''\n#{fake_header}'''\n") ==
      { provider: "amazon-bedrock", aws: {}, unsupported: [], all_unsupported: false, ignorable: {} })
check("行を跨ぐ配列の中の [ ] を header と誤認しない",
      prov("model_provider = \"amazon-bedrock\"\n[mcp_servers.x]\nargs = [\n  \"a\",\n  \"[model_providers.amazon-bedrock]\",\n]\n" \
           "[model_providers.amazon-bedrock.aws]\nregion = \"r1\"\n")[:aws] == { "amazon-bedrock" => { "region" => "r1" } })
check("escape した引用符と、閉じの前に続く引用符を越えて次の header を読む",
      prov("model_provider = \"amazon-bedrock\"\nnote = \"\"\"a\\\"\"\"b\"\"\"\"\n[model_providers.amazon-bedrock.aws]\nregion = \"r2\"\n")[:aws] ==
      { "amazon-bedrock" => { "region" => "r2" } })
check("1 行の文字列の中の括弧と # は値の外として数えない",
      prov("model_provider = \"amazon-bedrock\"\nx = { a = \"[{#\" }\ny = '[#'\n[model_providers.amazon-bedrock.aws]\nregion = \"r3\"\n")[:aws] ==
      { "amazon-bedrock" => { "region" => "r3" } })
check("comment の中の括弧は値の外として数えない",
      prov("model_provider = \"amazon-bedrock\"\nx = [1] # ]]\ny = 2 # [\n[model_providers.amazon-bedrock.aws]\nregion = \"r6\"\n")[:aws] ==
      { "amazon-bedrock" => { "region" => "r6" } })
check("quoted key の escape した引用符は key の一部として読む",
      prov("model_provider = \"amazon-bedrock\"\n\"es\\\"c\" = 1\n[model_providers.amazon-bedrock.aws]\nregion = \"r8\"\n")[:aws] ==
      { "amazon-bedrock" => { "region" => "r8" } })
check("1 行の basic string の escape した引用符を越えて読む",
      prov("model_provider = \"amazon-bedrock\"\nx = \"a\\\"[b\"\n[model_providers.amazon-bedrock.aws]\nregion = \"r7\"\n")[:aws] ==
      { "amazon-bedrock" => { "region" => "r7" } })
check("quoted key の header と dotted key でも読む",
      prov("model_provider = \"amazon-bedrock\"\n[model_providers.\"amazon-bedrock\".aws]\nprofile = \"p\"\n")[:aws] ==
        { "amazon-bedrock" => { "profile" => "p" } } &&
      prov("model_provider = \"amazon-bedrock\"\n[model_providers.amazon-bedrock]\naws.region = \"r4\"\n")[:aws] ==
        { "amazon-bedrock" => { "region" => "r4" } })
check("header の後ろの comment は通る",
      prov("model_provider = \"amazon-bedrock\"\n[model_providers.amazon-bedrock.aws] # c\nregion = \"r5\"\n")[:aws] ==
      { "amazon-bedrock" => { "region" => "r5" } })
# quoted key の escape は戻して読む (unicode escape で綴った model_providers などで検査をすり抜けさせない)。
# fixture の escape は実行時に組む (\ と u005f を連結する)。
ESC_US = "\\" + "u005f"
check("escape で綴った table の header も読む",
      prov("model_provider = \"amazon-bedrock\"\n[\"model#{ESC_US}providers\".amazon-bedrock.aws]\nprofile = \"work\"\n")[:aws] ==
      { "amazon-bedrock" => { "profile" => "work" } })
check("escape で綴った model_provider だけの file も読む (model_provider の生の文字列が無くても)",
      prov("\"model#{ESC_US}provider\" = \"amazon-bedrock\"\n")[:provider] == "amazon-bedrock")
check("escape で綴った許可外の設定も「引き継げない」に記録する",
      prov("[\"model#{ESC_US}providers\".amazon-bedrock.http_headers]\nX = \"s\"\n")[:unsupported] == ["amazon-bedrock"])
check("値の中だけに unicode escape がある provider の無い file は、読んでも provider 無し",
      prov("note = \"caf#{"\\" + "u00e9"}\"\n[x]\ny = [\n  1,\n]\n") == { provider: nil, aws: {}, unsupported: [], all_unsupported: false, ignorable: {} })
check("model_provider の文字列も unicode escape も無い file は読まない (知らない escape の key があっても)",
      prov("[\"a#{"\\"}q\"]\nx = 1\n") == { provider: nil, aws: {}, unsupported: [], all_unsupported: false, ignorable: {} })
check("知らない escape の key は fail-closed",
      prov_error("model_provider = \"a\"\n[\"a#{"\\"}q\"]\nx = 1\n").to_s.include?("key の escape を解釈できません"))
check("surrogate の escape の key は fail-closed",
      prov_error("[\"a#{"\\" + "uD800"}\"]\nx = 1\n").to_s.include?("key の escape を解釈できません"))
check("profiles の下の model_provider は読まない (--ignore-user-config で効かない)",
      prov("[profiles.x]\nmodel_provider = \"amazon-bedrock\"\n")[:provider].nil?)
{
  "base_url" => "[model_providers.amazon-bedrock]\nbase_url = \"https://x\"\n",
  "env_key" => "[model_providers.amazon-bedrock]\nenv_key = \"K\"\n",
  "http_headers" => "[model_providers.amazon-bedrock.http_headers]\nX = \"CANARY\"\n",
  "aws の他の key" => "[model_providers.amazon-bedrock.aws]\nrole = \"r\"\n",
  "literal string の region" => "[model_providers.amazon-bedrock.aws]\nregion = 'r'\n",
  "形の違う profile" => "[model_providers.amazon-bedrock.aws]\nprofile = \"a b\"\n",
  "重なった region" => "[model_providers.amazon-bedrock.aws]\nregion = \"a\"\nregion = \"b\"\n",
  "inline table の aws" => "[model_providers.amazon-bedrock]\naws = { region = \"r\" }\n",
  "array of tables の aws (header だけで記録する)" => "[[model_providers.amazon-bedrock.aws]]\nregion = \"r\"\n",
  "aws 以外の table の profile" => "[model_providers.amazon-bedrock.other]\nprofile = \"p\"\n",
  "dotted key で aws 以外に書いた profile" => "[model_providers.amazon-bedrock]\nother.profile = \"p\"\n",
  "中身の無い http_headers の table (見出しだけで記録する)" => "[model_providers.amazon-bedrock.http_headers]\n",
  "中身の無い aws の下の table" => "[model_providers.amazon-bedrock.aws.extra]\n",
}.each do |name, body|
  check("選ばれたプロバイダの #{name} は「引き継げない」に記録する",
        prov("model_provider = \"amazon-bedrock\"\n#{body}")[:unsupported] == ["amazon-bedrock"])
end
check("許可した形の見出しだけ (中身なし) では記録しない",
      prov("model_provider = \"amazon-bedrock\"\n[model_providers]\n[model_providers.amazon-bedrock]\n[model_providers.amazon-bedrock.aws]\n") ==
      { provider: "amazon-bedrock", aws: {}, unsupported: [], all_unsupported: false, ignorable: {} })
check("model_providers の inline table は全部を「引き継げない」にする",
      prov("model_provider = \"amazon-bedrock\"\nmodel_providers = { x = 1 }\n")[:all_unsupported])
check("使われないプロバイダの base_url も記録だけする (止めるのは選ばれたときだけ)",
      prov("model_provider = \"amazon-bedrock\"\n[model_providers.other]\nbase_url = \"https://x\"\n")[:unsupported] == ["other"])
{
  "重なった model_provider" => ["model_provider = \"a\"\nmodel_provider = \"b\"\n", "複数あり"],
  "literal string の model_provider" => ["model_provider = 'a'\n", "basic string 1 行"],
  "dot を含む model_provider" => ["model_provider = \"a.b\"\n", "basic string 1 行"],
  "閉じない 1 行の文字列" => ["model_provider = \"a\"\nx = \"open\n", "行内で閉じていません"],
  "閉じない複数行の文字列" => ["model_provider = \"a\"\nx = \"\"\"\nopen\n", "値が閉じていません"],
  "合わない括弧" => ["model_provider = \"a\"\nx = ]\n", "括弧が合いません"],
  "解釈できない key" => ["model_provider = \"a\"\n= 1\n", "key を解釈できません"],
  "= の無い行" => ["model_provider = \"a\"\nweird line\n", "key = value の行を解釈できません"],
  "閉じない header" => ["model_provider = \"a\"\n[x\n", "table header を解釈できません"],
  "header の後ろの余分な文字" => ["model_provider = \"a\"\n[x] junk\n", "table header を解釈できません"],
}.each do |name, (text, reason)|
  check("#{name} は fail-closed で理由を出す", prov_error(text).to_s.include?(reason))
end
check("理由文に値を出さない", !prov_error("model_provider = \"CANARY bad\"\n").to_s.include?("CANARY"))

def layered(config, profile = nil)
  dir = Dir.mktmpdir
  File.write(File.join(dir, "config.toml"), config) if config
  File.write(File.join(dir, "agent-tools-worker.config.toml"), profile) if profile
  P.layered_provider_selection(dir, "agent-tools-worker")
ensure
  FileUtils.rm_rf(dir)
end

# 値を比べる check で使う。想定外の例外 (検査の漏れで止まるなど) も比べる値にして assertion で落とす。
def layered_ok(config, profile = nil)
  layered(config, profile)
rescue StandardError => e
  [:error, "#{e.class}: #{e.message}"]
end

def layered_error(config, profile = nil)
  layered(config, profile)
  nil
rescue ArgumentError => e
  e.message
end

require "tmpdir"
require "fileutils"
check("provider が無ければ空 (今と同じ起動)", layered_ok("model = \"gpt-x\"\n") == [{}, {}, []] && layered_ok(nil) == [{}, {}, []])
check("選ばれたプロバイダの -c を model_provider、aws.profile、aws.region の順で返す",
      layered_ok(BEDROCK) == [{ "model_provider" => "amazon-bedrock", "model_providers.amazon-bedrock.aws.profile" => "work",
                             "model_providers.amazon-bedrock.aws.region" => "us-west-2" },
                           { "model_provider" => "config", "model_providers.amazon-bedrock.aws.profile" => "config",
                             "model_providers.amazon-bedrock.aws.region" => "config" }, []])
check("profile の file が key ごとに重なる",
      layered_ok(BEDROCK, "[model_providers.amazon-bedrock.aws]\nregion = \"eu-west-1\"\n# model_provider\n") ==
      [{ "model_provider" => "amazon-bedrock", "model_providers.amazon-bedrock.aws.profile" => "work",
         "model_providers.amazon-bedrock.aws.region" => "eu-west-1" },
       { "model_provider" => "config", "model_providers.amazon-bedrock.aws.profile" => "config",
         "model_providers.amazon-bedrock.aws.region" => "profile" }, []])
check("profile の model_provider が勝ち、選ばれなかったプロバイダの aws は渡さない",
      layered_ok(BEDROCK, "model_provider = \"openai\"\n") == [{ "model_provider" => "openai" }, { "model_provider" => "profile" }, []])
check("選ばれたプロバイダに引き継げない設定があれば止める",
      layered_error("model_provider = \"amazon-bedrock\"\n[model_providers.amazon-bedrock]\nbase_url = \"https://CANARY\"\n").to_s
        .include?("user config の選ばれた provider に、引き継げない設定があります"))
check("profile の file にあっても止める",
      layered_error(BEDROCK, "[model_providers.amazon-bedrock]\nenv_key = \"K\"\n").to_s
        .include?("agent-tools-worker.config.toml の選ばれた provider に、引き継げない設定があります"))
check("model_providers の inline table があれば、どのプロバイダでも止める",
      layered_error("model_provider = \"amazon-bedrock\"\nmodel_providers = { x = 1 }\n").to_s.include?("引き継げない設定"))
check("使われないプロバイダの設定では止めない",
      layered_ok("model_provider = \"amazon-bedrock\"\n[model_providers.other]\nbase_url = \"https://x\"\n")[0] ==
      { "model_provider" => "amazon-bedrock" })
check("config の中身の無い許可外の table でも止める",
      layered_error("model_provider = \"amazon-bedrock\"\n[model_providers.amazon-bedrock.http_headers]\n").to_s
        .include?("user config の選ばれた provider に、引き継げない設定があります"))
check("profile の file の中身の無い許可外の table でも止める",
      layered_error(BEDROCK, "[model_providers.amazon-bedrock.http_headers]\n").to_s
        .include?("agent-tools-worker.config.toml の選ばれた provider に、引き継げない設定があります"))
# ---- command で資格情報を取る table (#548) ----
# 値には CANARY を置き、成功でも失敗でも出力に出ないことを見る。args の中の偽の header と key も読まない。
RUNTIME = "amazon-bedrock-runtime"
CMD_TABLES = <<~TOML
  model_provider = "#{RUNTIME}"
  [model_providers.#{RUNTIME}.aws]
  region = "r1"
  [model_providers.#{RUNTIME}.aws.credential_export]
  command = "CANARY-CMD"
  args = [
    "CANARY-ARG", "[model_providers.#{RUNTIME}]",
    "base_url = CANARY-URL",
  ]
  [model_providers.#{RUNTIME}.aws.auth_refresh]
  command = "CANARY-CMD2"
  args = ["CANARY-ARG2"]
  CANARY_CHILD = "x"
TOML
BOTH = %w[credential_export auth_refresh].freeze
check("command の table を「無視してよい」に分け、「引き継げない」にしない (args の中の偽の header も読まない)",
      prov(CMD_TABLES) == { provider: RUNTIME, aws: { RUNTIME => { "region" => "r1" } }, unsupported: [],
                            all_unsupported: false, ignorable: { RUNTIME => BOTH } })
{
  "credential_export だけ" => ["[model_providers.#{RUNTIME}.aws.credential_export]\ncommand = \"c\"\n", %w[credential_export]],
  "auth_refresh だけ" => ["[model_providers.#{RUNTIME}.aws.auth_refresh]\ncommand = \"c\"\n", %w[auth_refresh]],
  "中身の無い table" => ["[model_providers.#{RUNTIME}.aws.credential_export]\n", %w[credential_export]],
  "inline table" => ["[model_providers.#{RUNTIME}.aws]\ncredential_export = { command = \"c\", args = [\"a\"] }\n", %w[credential_export]],
  "dotted key" => ["[model_providers.#{RUNTIME}.aws]\nauth_refresh.command = \"c\"\n", %w[auth_refresh]],
  "aws の table からの dotted key" => ["[model_providers.#{RUNTIME}]\naws.credential_export.args = [\"a\"]\n", %w[credential_export]],
  "quoted key の header" => ["[model_providers.\"#{RUNTIME}\".aws.\"credential_export\"]\ncommand = \"c\"\n", %w[credential_export]],
  "escape で綴った header" => ["[model_providers.#{RUNTIME}.aws.\"credential#{ESC_US}export\"]\ncommand = \"c\"\n", %w[credential_export]],
}.each do |name, (body, names)|
  check("#{name}の command の table を「無視してよい」に分ける",
        prov("model_provider = \"#{RUNTIME}\"\n#{body}") ==
        { provider: RUNTIME, aws: {}, unsupported: [], all_unsupported: false, ignorable: { RUNTIME => names } })
end
{
  "似た名前の table" => "[model_providers.#{RUNTIME}.aws.credential_export_extra]\ncommand = \"c\"\n",
  "dot を含む quoted key" => "[model_providers.#{RUNTIME}.aws]\n\"credential_export.command\" = \"c\"\n",
  "aws と結んだ quoted key" => "[model_providers.#{RUNTIME}]\n\"aws.credential_export\" = { command = \"c\" }\n",
  "文字列の直接の代入" => "[model_providers.#{RUNTIME}.aws]\ncredential_export = \"aws\"\n",
  "配列の直接の代入" => "[model_providers.#{RUNTIME}.aws]\nauth_refresh = [\"aws\"]\n",
  "array of tables" => "[[model_providers.#{RUNTIME}.aws.credential_export]]\ncommand = \"c\"\n",
  "無視してよい table の下の array of tables" => "[[model_providers.#{RUNTIME}.aws.credential_export.extra]]\nx = \"y\"\n",
  "aws 以外の table の下の credential_export" => "[model_providers.#{RUNTIME}.other.credential_export]\ncommand = \"c\"\n",
  "aws 全体の inline table" => "[model_providers.#{RUNTIME}]\naws = { credential_export = { command = \"c\" } }\n",
}.each do |name, body|
  check("#{name}は「引き継げない」にする",
        prov("model_provider = \"#{RUNTIME}\"\n#{body}")[:unsupported] == [RUNTIME])
end
check("無視してよい table の後の sibling の許可外の table も読む",
      prov("#{CMD_TABLES}[model_providers.#{RUNTIME}.http_headers]\n")[:unsupported] == [RUNTIME])

def with_aws_profile_env(value)
  saved = ENV["AWS_PROFILE"]
  ENV["AWS_PROFILE"] = value
  yield
ensure
  saved.nil? ? ENV.delete("AWS_PROFILE") : ENV["AWS_PROFILE"] = saved
end
ok = layered_ok(CMD_TABLES, "[model_providers.#{RUNTIME}.aws]\nprofile = \"sso-dev\"\n")
check("command の table があっても、profile file の aws.profile で通り、無視した名前を返す",
      ok == [{ "model_provider" => RUNTIME, "model_providers.#{RUNTIME}.aws.profile" => "sso-dev",
               "model_providers.#{RUNTIME}.aws.region" => "r1" },
             { "model_provider" => "config", "model_providers.#{RUNTIME}.aws.profile" => "profile",
               "model_providers.#{RUNTIME}.aws.region" => "config" },
             %w[aws.credential_export aws.auth_refresh]])
check("通るときも command の値を返さない", !ok.inspect.include?("CANARY"))
check("config.toml の aws.profile でも通る",
      layered_ok(CMD_TABLES.sub("region = \"r1\"\n", "region = \"r1\"\nprofile = \"sso-cfg\"\n"))[0]["model_providers.#{RUNTIME}.aws.profile"] == "sso-cfg")
no_profile = layered_error(CMD_TABLES)
check("aws.profile がどこにも無ければ止める", no_profile.to_s.include?("代わりに使う aws.profile がありません"))
check("止める理由に command の値を出さない", !no_profile.to_s.include?("CANARY"))
check("AWS_PROFILE の env だけでは通さない",
      with_aws_profile_env("sso-env") { layered_error(CMD_TABLES) }.to_s.include?("代わりに使う aws.profile がありません"))
check("aws.profile があっても、他の許可外の設定 (base_url) があれば止める",
      layered_error("#{CMD_TABLES}[model_providers.#{RUNTIME}]\nbase_url = \"https://CANARY\"\n",
                    "[model_providers.#{RUNTIME}.aws]\nprofile = \"sso-dev\"\n").to_s.include?("引き継げない設定があります"))
check("aws.profile があっても、中身の無い許可外の table があれば止める",
      layered_error(CMD_TABLES, "[model_providers.#{RUNTIME}.aws]\nprofile = \"sso-dev\"\n[model_providers.#{RUNTIME}.http_headers]\n").to_s
        .include?("引き継げない設定があります"))
check("使われないプロバイダの command の table は無視した名前に出さない",
      layered_ok("model_provider = \"amazon-bedrock\"\n[model_providers.#{RUNTIME}.aws.credential_export]\ncommand = \"c\"\n") ==
      [{ "model_provider" => "amazon-bedrock" }, { "model_provider" => "config" }, []])
check("profile file でプロバイダを切り替えれば、元のプロバイダの command の table は関係しない",
      layered_ok(CMD_TABLES, "model_provider = \"amazon-bedrock\"\n")[2] == [])
check("profile file の command の table と config.toml の aws.profile でも通る",
      layered_ok("model_provider = \"#{RUNTIME}\"\n[model_providers.#{RUNTIME}.aws]\nprofile = \"p\"\n",
              "[model_providers.#{RUNTIME}.aws.auth_refresh]\ncommand = \"c\"\n")[2] == %w[aws.auth_refresh])
check("profile の file の escape で綴った table も重なる",
      layered_ok(BEDROCK, "[\"model#{ESC_US}providers\".amazon-bedrock.aws]\nprofile = \"other\"\n")[0]["model_providers.amazon-bedrock.aws.profile"] == "other")
check("profile の file の escape で綴った許可外の設定でも止める",
      layered_error(BEDROCK, "[\"model#{ESC_US}providers\".amazon-bedrock.http_headers]\nAuthorization = \"CANARY\"\n").to_s
        .include?("agent-tools-worker.config.toml の選ばれた provider に、引き継げない設定があります"))
check("止める理由に値を出さない",
      !layered_error("model_provider = \"amazon-bedrock\"\n[model_providers.amazon-bedrock]\nbase_url = \"https://CANARY\"\n").to_s.include?("CANARY"))

pargv = P.launch_argv(%w[apps], { "model" => "gpt-x" }, "/tmp/clone/.git",
                      { "model_provider" => "amazon-bedrock", "model_providers.amazon-bedrock.aws.region" => "us-west-2" })
check("launch argv に provider の -c が並び、result file と stdin prompt で終わる",
      pargv.each_cons(2).include?(["-c", 'model_provider="amazon-bedrock"']) &&
      pargv.each_cons(2).include?(["-c", 'model_providers.amazon-bedrock.aws.region="us-west-2"']) &&
      pargv.last(3) == ["-o", "<run dir>/result.md", "-"])
check("provider が無ければ provider の -c を付けない",
      P.launch_argv(%w[apps], {}, "/tmp/clone/.git").none? { |a| a.include?("model_provider") })

# ---- [otel] の引き継ぎ (#652) ----
def otel_read(text)
  P.read_otel_settings(text, "cfg")
rescue StandardError => e
  { error: "#{e.class}: #{e.message}" }
end

def otel_error(text)
  P.read_otel_settings(text, "cfg")
  nil
rescue ArgumentError => e
  e.message
end

def otel_args(config)
  dir = Dir.mktmpdir
  File.write(File.join(dir, "config.toml"), config) if config
  P.otel_overrides(dir)
rescue StandardError => e
  [:error, "#{e.class}: #{e.message}"]
ensure
  FileUtils.rm_rf(dir)
end

OTEL_HTTP = '{ otlp-http = { endpoint = "http://127.0.0.1:4318/v1/logs", protocol = "binary" } }'
OTEL_FIXED = %w[otel.log_user_prompt=false otel.log_agent_responses=false otel.log_guardian_assessments=false
                otel.tool_result.max_bytes=0].freeze
check("定義を pin する: 引き継ぐ exporter の key と、false に固定する key",
      P::OTEL_EXPORTER_KEYS == %w[exporter metrics_exporter trace_exporter] &&
      P::OTEL_CONTENT_KEYS == %w[log_user_prompt log_agent_responses log_guardian_assessments] &&
      P::OTEL_LOOPBACK_HOSTS == %w[127.0.0.1 localhost ::1])
check("otel の文字列も unicode escape も無い file は読まない (解釈できない行があっても今と同じ)",
      otel_read("weird line\n[x\n") == { present: false, environment: nil, exporters: {} })
check("[otel] が無ければ -c は空 (今と同じ起動)",
      otel_args("model = \"gpt-x\"\n[mcp_servers.x]\ncommand = \"c\"\n") == [] && otel_args(nil) == [])
check("environment と exporter 3 つを読み、inline table は dotted key に開き、中身の key は false に固定する",
      otel_args("[otel]\nenvironment = \"dev\"\nlog_user_prompt = true\nlog_agent_responses = true\n" \
                "exporter = #{OTEL_HTTP}\nmetrics_exporter = \"none\"\n" \
                "trace_exporter = { otlp-grpc = { endpoint = \"http://[::1]:4317\" } } # c\n") ==
      ['otel.environment="dev"', 'otel.exporter.otlp-http.endpoint="http://127.0.0.1:4318/v1/logs"',
       'otel.exporter.otlp-http.protocol="binary"', 'otel.metrics_exporter="none"',
       'otel.trace_exporter.otlp-grpc.endpoint="http://[::1]:4317"', *OTEL_FIXED])
check("[otel] の見出しだけでも、中身の key の false の固定を渡す", otel_args("[otel]\n") == OTEL_FIXED)
check("user の log_user_prompt = true は渡さず、false に固定する",
      otel_args("[otel]\nlog_user_prompt = true\n").count { |a| a.start_with?("otel.log_user_prompt") } == 1 &&
      otel_args("[otel]\nlog_user_prompt = true\n").include?("otel.log_user_prompt=false"))
check("user の tool_result.max_bytes は渡さず、0 に固定する (dotted key でも table でも)",
      otel_args("[otel]\ntool_result.max_bytes = 4096\n") == OTEL_FIXED &&
      otel_args("[otel]\n[otel.tool_result]\nmax_bytes = 4096\n") == OTEL_FIXED &&
      OTEL_FIXED.last == "otel.tool_result.max_bytes=0")
check("許可した key の外は渡さない (値の形も問わない)",
      otel_args("[otel]\nunknown = { a = \"{\" }\n[otel.other]\nx = 1\n") == OTEL_FIXED)
check("localhost と https も loopback として通す",
      otel_args("[otel]\nexporter = { otlp-http = { endpoint = \"https://LOCALHOST:4318/v1/logs\" } }\n")[0] ==
      'otel.exporter.otlp-http.endpoint="https://LOCALHOST:4318/v1/logs"')
check("行末の comment の中の headers では止めない (comment を除いてから検査する)",
      otel_args("[otel]\nexporter = { otlp-http = { endpoint = \"http://127.0.0.1:4318\" } } # headers = {}\n")[0] ==
      'otel.exporter.otlp-http.endpoint="http://127.0.0.1:4318"' &&
      otel_args("[otel]\nexporter = \"none\" # headers = {}\n")[0] == 'otel.exporter="none"')
check("comment を除くとき、文字列の中の # は値の一部として残す",
      P.strip_toml_comment('{ a = "x#y", b = \'#\' } # c', "cfg") == '{ a = "x#y", b = \'#\' }' &&
      P.strip_toml_comment('"none"', "cfg") == '"none"')
check("profiles の下の otel は読まない (--ignore-user-config で効かない)",
      otel_args("[profiles.x.otel]\nexporter = { otlp-http = { endpoint = \"https://example.com\" } }\n") == [])
check("escape で綴った otel の table も読む (otel の生の文字列が無くても)",
      otel_args("[\"o#{ESC_US.sub('5f', '74')}el\"]\nexporter = \"none\"\n") == ['otel.exporter="none"', *OTEL_FIXED])
{
  "loopback 以外の host" => ['exporter = { otlp-http = { endpoint = "https://CANARY.example.com/v1/logs" } }', "loopback"],
  "127.0.0.1 以外の 127/8" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.2:4318" } }', "loopback"],
  "userinfo つきの URL" => ['exporter = { otlp-http = { endpoint = "http://CANARY:x@127.0.0.1:4318" } }', "loopback"],
  "scheme の無い endpoint" => ['exporter = { otlp-grpc = { endpoint = "127.0.0.1:4317" } }', "loopback"],
  "http(s) 以外の scheme" => ['exporter = { otlp-grpc = { endpoint = "ftp://127.0.0.1:4317" } }', "loopback"],
  "endpoint の無い exporter" => ['exporter = { otlp-http = { protocol = "binary" } }', "loopback"],
  "headers のある exporter" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318", headers = { "x-token" = "CANARY" } } }', "headers"],
  "headers のある trace_exporter" => ['trace_exporter = { otlp-grpc = { endpoint = "http://127.0.0.1:4317", headers = {} } }', "headers"],
  "引用符で囲んだ headers の key" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318", "headers" = { a = "CANARY" } } }', "headers"],
  "知らない exporter の種類" => ['exporter = { otlp-CANARY = { endpoint = "http://127.0.0.1:4318" } }', "1 行の inline table"],
  "otlp-grpc の protocol" => ['exporter = { otlp-grpc = { endpoint = "http://127.0.0.1:4317", protocol = "binary" } }', "1 行の inline table"],
  "知らない key (tls)" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318", tls = "x" } }', "1 行の inline table"],
  "重なった endpoint" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.1:1", endpoint = "http://127.0.0.1:2" } }', "1 行の inline table"],
  "末尾の , のある inline table" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318", } }', "1 行の inline table"],
  "none 以外の文字列" => ['exporter = "otlp-http"', "1 行の inline table"],
  "literal string の none" => ["exporter = 'none'", "1 行の inline table"],
  "行を跨ぐ exporter" => ["exporter = {\n  otlp-http = { endpoint = \"http://127.0.0.1:4318\" } }", "1 行の inline table"],
  "知らない protocol" => ['exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318", protocol = "CANARY" } }', "binary か json"],
  "dotted key の exporter" => ['exporter.otlp-http.endpoint = "http://127.0.0.1:4318"', "dotted key"],
  "dotted key の environment" => ['environment.name = "CANARY"', "dotted key"],
  "重なった exporter" => ["exporter = \"none\"\nexporter = \"none\"", "複数あり"],
  "形の違う environment" => ['environment = "CANARY bad"', "otel.environment は"],
  "literal string の environment" => ["environment = 'dev'", "otel.environment は"],
  "重なった environment" => ["environment = \"a\"\nenvironment = \"b\"", "複数あり"],
}.each do |name, (body, reason)|
  message = otel_error("[otel]\n#{body}\n").to_s
  check("[otel] の #{name} は exit 2 で理由を出す", message.include?(reason))
  check("[otel] の #{name} の理由文に値を出さない", !message.include?("CANARY"))
end
{
  "exporter の table の形" => "[otel.exporter.otlp-http]\nendpoint = \"http://127.0.0.1:4318\"\n",
  "exporter の table の形 (中身なし)" => "[otel.exporter]\n",
  "environment の table の形" => "[otel.environment]\nname = \"x\"\n",
  "environment の table の形 (中身なし。見出しだけで止める)" => "[otel.environment]\n",
  "array of tables の otel" => "[[otel]]\nenvironment = \"x\"\n",
  "root の inline table の otel" => "otel = { environment = \"x\" }\n",
}.each do |name, text|
  check("#{name} は exit 2", !otel_error(text).nil?)
end

oargv = P.launch_argv(%w[apps], { "model" => "gpt-x" }, "/tmp/clone/.git", { "model_provider" => "amazon-bedrock" },
                      ['otel.exporter="none"', "otel.log_user_prompt=false"])
check("launch argv に otel の -c が provider の後に並び、result file と stdin prompt で終わる",
      oargv.each_cons(4).include?(["-c", 'model_provider="amazon-bedrock"', "-c", 'otel.exporter="none"']) &&
      oargv.each_cons(2).include?(["-c", "otel.log_user_prompt=false"]) &&
      oargv.last(3) == ["-o", "<run dir>/result.md", "-"])
check("otel が無ければ otel の -c を付けない",
      P.launch_argv(%w[apps], {}, "/tmp/clone/.git").none? { |a| a.start_with?("otel") })

exit(@failed.zero? ? 0 : 1)
RUBY

# ---- integration: fake codex / herdr 経由 ---------------------------------------
fakebin="$tmp/bin"
mkdir -p "$fakebin"
cat > "$tmp/exec-help.txt" <<'EOF'
Run Codex non-interactively
Options:
  -c, --config <key=value>
      --add-dir <DIR>
      --disable <FEATURE>
  -s, --sandbox <SANDBOX_MODE>
          [possible values: read-only, workspace-write, danger-full-access]
      --ignore-user-config
      --ignore-rules
  -o, --output-last-message <FILE>
Arguments:
  [PROMPT]  If not provided as an argument (or if `-` is used), instructions are read from stdin.
EOF
cat > "$tmp/features.txt" <<'EOF'
apps                                     stable             true
browser_use                              stable             true
computer_use                             stable             true
multi_agent                              stable             true
EOF
# 生成する fake の中へ runtime の path を埋めるときは shell literal 化した値を変数に 1 回だけ
# 入れ、以降は "\$var" で参照する (#272 の規則)。subcommand ごとに「出力は正常のまま exit だけ
# 非ゼロ」にできる (FAKE_CODEX_RC_*)。
cat > "$fakebin/codex" <<EOF
#!/bin/sh
argv_log=$(shq "$tmp/codex-argv.log")
help_default=$(shq "$tmp/exec-help.txt")
features_default=$(shq "$tmp/features.txt")
printf '%s\n' "\$*" >> "\$argv_log"
case "\$1 \$2" in
  "--version ") printf '%s\n' "\${FAKE_CODEX_VERSION:-codex-cli 0.154.0}"; exit "\${FAKE_CODEX_RC_VERSION:-0}" ;;
  "exec --help") cat "\${FAKE_CODEX_HELP:-\$help_default}"; exit "\${FAKE_CODEX_RC_HELP:-0}" ;;
  "features list") cat "\${FAKE_CODEX_FEATURES:-\$features_default}"; exit "\${FAKE_CODEX_RC_FEATURES:-0}" ;;
  *) echo "unexpected: \$*" >&2; exit 3 ;;
esac
EOF
chmod +x "$fakebin/codex"
cat > "$fakebin/herdr" <<'EOF'
#!/bin/sh
[ "${FAKE_HERDR_RC:-0}" -eq 0 ] || exit "$FAKE_HERDR_RC"
case "${FAKE_HERDR_OUT:-running}" in
  running) printf 'server:\n  status: running\n' ;;
  stopped) printf 'server:\n  status: stopped\n' ;;
  empty) : ;;
esac
EOF
chmod +x "$fakebin/herdr"

home="$tmp/codex-home"
mkdir -p "$home"
cat > "$home/config.toml" <<'EOF'
model = "gpt-x"
model_reasoning_effort = "xhigh"
approval_policy = "CANARY-POLICY-do-not-print"
sandbox_mode = "workspace-write"
notify = ["python3", "/opt/CANARY-NOTIFY/notify.py"]
[mcp_servers.node_repl]
command = "/opt/CANARY-PATH/node"
[profiles.other]
model = "CANARY-PROFILE-model"
EOF

# fixture 用の git 環境を隔離する (実環境の hook / identity を継承しない。commit は fixture の
# 都合であって gate の検証ではないため)。**GIT_CONFIG_* は使わない**: preflight がそれらを
# 「repository を選ぶ環境変数」として拒否するので、隔離は HOME の差し替えで行う。XDG_CONFIG_HOME も一緒に差し替える。継承した
# 先に git/config があると、`git config --global` はそちらへ書く (#1047)。
HOME="$tmp/git-home"
XDG_CONFIG_HOME="$HOME/.config"
export HOME XDG_CONFIG_HOME
mkdir -p "$HOME"
git config --global user.name test
git config --global user.email test@example.com
git config --global init.defaultBranch main
git config --global core.hooksPath /dev/null
git config --global protocol.file.allow always

# 呼出し元の cwd に依存せず、一時 directory の repository を指揮役にする。
orchestrator_root="$tmp/orchestrator"
git init -q "$orchestrator_root"
cd "$orchestrator_root"

# worker 用 clone の代わり (git dir が directory の普通の repository)。orchestrator 自身の
# repository ではないので検査を通る。
clone="$tmp/clone"
git init -q "$clone"
# 照合は HEAD を commit に解決する (#1088)。HEAD を別の branch に向ける case のために、branch も作っておく。
# commit の後に動く自動 maintenance は、`.git` の snapshot に一時 file を残しうるので止める。
git -C "$clone" -c maintenance.auto=false -c gc.auto=0 commit -q --allow-empty -m base
git -C "$clone" branch test

# 検査対象の env marker は両方とも外してから呼ぶ (片方が残って別の検査を隠さないように)。
run_pf() {
  env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" \
    --clone "$clone" "$@"
}
run_pf_env() {
  env -u CODEX_SANDBOX -u CODEX_THREAD_ID "$@" PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" \
    --clone "$clone"
}

clone_git_dir=$(cd -P "$clone/.git" && pwd -P)
launch_expected="launch: codex exec --ignore-user-config --ignore-rules -s workspace-write -c approval_policy=\"never\" --disable apps --disable computer_use --disable browser_use --add-dir $clone_git_dir -c model=\"gpt-x\" -c model_reasoning_effort=\"xhigh\" -o <run dir>/result.md -"

# happy path (1 行配列を含む実 config 相当): exit 0、model / effort は config から、他の値は出ない
set +e
out=$(run_pf 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "happy path should exit 0 (rc=$rc): $out"
echo "$out" | grep -q "^codex: 0.154.0" || fail "should print codex version: $out"
echo "$out" | grep -q "^model: gpt-x (config)$" || fail "should print the model from config: $out"
echo "$out" | grep -q "^model_reasoning_effort: xhigh (config)$" || fail "should print the effort from config: $out"
echo "$out" | grep -q "^herdr: running" || fail "should report herdr running: $out"
echo "$out" | grep -q -F "$launch_expected" || fail "launch line mismatch: $out"
case "$out" in *"CANARY"*) fail "output must not echo other config values: $out" ;; esac
case "$out" in *"--ephemeral"*|*"mcp_servers"*) fail "launch must not add --ephemeral or mcp flags: $out" ;; esac
grep -q "^exec --help$" "$tmp/codex-argv.log" || fail "should call codex exec --help"
grep -q "^features list$" "$tmp/codex-argv.log" || fail "should call codex features list"

# --json: 1 個の JSON で同じ内容
out=$(run_pf --json)
case "$out" in *"CANARY"*) fail "--json must not echo other config values: $out" ;; esac
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
abort "json status" unless j["status"] == "ok"
abort "json model" unless j["model"] == "gpt-x" && j["model_reasoning_effort"] == "xhigh" && j["model_source"] == "config"
abort "json launch_argv" unless j["launch_argv"].first(6) == %w[codex exec --ignore-user-config --ignore-rules -s workspace-write]
abort "json disable_features" unless j["disable_features"] == %w[apps computer_use browser_use]
abort "git snapshot schema" unless j.dig("git_snapshot", "schema") == 1 && j.dig("git_snapshot", "entries").is_a?(Hash)
' || fail "--json shape mismatch: $out"

# clone の git dir snapshot は Git を呼ばず照合する。Git が書く allowlist 内の更新は許可し、
# allowlist 外の内容変更 / 追加 / 削除 / allowlist 内の固定 file の型変更を拒否する。
touch "$clone/.git/index"
printf '%s' "$out" > "$tmp/preflight.json"
verify_snapshot() { ruby "$src" --verify-git-snapshot "$tmp/preflight.json" --clone "$clone"; }
verify_snapshot >/dev/null || fail "unchanged git dir snapshot should pass"
printf 'ref: refs/heads/test\n' > "$clone/.git/HEAD"
# loose object は実際の名前の形 (2 桁の dir と残りの 38 桁) でだけ許す (#493)。
mkdir -p "$clone/.git/objects/aa"
printf 'object\n' > "$clone/.git/objects/aa/0123456789abcdef0123456789abcdef012345"
verify_snapshot >/dev/null || fail "HEAD and object writes should be allowed"
printf '\n[worker-test]\n\tmarker = tampered\n' >> "$clone/.git/config"
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "config content change must fail closed (rc=$rc): $out"
case "$out" in *'"config"'*) : ;; *) fail "diagnostic must name config safely: $out" ;; esac
# 直前の preflight snapshot を作り直して、許可外の新規 entry を検出する。
out=$(run_pf --json)
printf '%s' "$out" > "$tmp/preflight.json"
touch "$clone/.git/unexpected-entry"
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "new unallowlisted entry must fail closed (rc=$rc): $out"
case "$out" in *'"unexpected-entry"'*) : ;; *) fail "diagnostic must name new entry: $out" ;; esac
rm "$clone/.git/unexpected-entry"
# allowlist 外 entry の削除も検出し、名前を診断する。
out=$(run_pf --json)
printf '%s' "$out" > "$tmp/preflight.json"
rm "$clone/.git/description"
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "deleted unallowlisted entry must fail closed (rc=$rc): $out"
case "$out" in *'"description"'*) : ;; *) fail "diagnostic must name deleted entry: $out" ;; esac
printf 'Unnamed repository; edit this file to name it.\n' > "$clone/.git/description"
# entry 名は inspect で escape して表示し、報告数に上限を設ける。
out=$(run_pf --json)
printf '%s' "$out" > "$tmp/preflight.json"
odd_name=$(printf 'odd\nname')
touch "$clone/.git/$odd_name"
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "escaped entry diagnostic must fail closed (rc=$rc): $out"
case "$out" in *'"odd\nname"'*) : ;; *) fail "diagnostic must escape entry name: $out" ;; esac
rm "$clone/.git/$odd_name"
out=$(run_pf --json)
printf '%s' "$out" > "$tmp/preflight.json"
i=0
while [ "$i" -lt 25 ]; do touch "$clone/.git/unexpected-$i"; i=$((i + 1)); done
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "many changed entries must fail closed (rc=$rc): $out"
case "$out" in *'(ほか 5 件)'*) : ;; *) fail "diagnostic must cap entry count: $out" ;; esac
rm "$clone/.git"/unexpected-*
# 固定可変 file は内容変更を許すが、symlink / directory への型変更は拒否する。
for entry in HEAD index; do
  out=$(run_pf --json)
  printf '%s' "$out" > "$tmp/preflight.json"
  cp "$clone/.git/$entry" "$tmp/$entry.saved"
  rm "$clone/.git/$entry"
  ln -s "$tmp/$entry.saved" "$clone/.git/$entry"
  set +e
  out=$(verify_snapshot 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$entry symlink replacement must fail closed (rc=$rc): $out"
  case "$out" in *"\"$entry\""*) : ;; *) fail "diagnostic must name $entry symlink replacement: $out" ;; esac
  rm "$clone/.git/$entry"
  mkdir "$clone/.git/$entry"
  set +e
  out=$(verify_snapshot 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$entry directory replacement must fail closed (rc=$rc): $out"
  case "$out" in *"\"$entry\""*) : ;; *) fail "diagnostic must name $entry directory replacement: $out" ;; esac
  rmdir "$clone/.git/$entry"
  cp "$tmp/$entry.saved" "$clone/.git/$entry"
done
# allowlist の内部でも symlink entry は許可しない。
out=$(run_pf --json)
printf '%s' "$out" > "$tmp/preflight.json"
mkdir -p "$clone/.git/refs/heads"
ln -s ../../config "$clone/.git/refs/heads/unexpected-link"
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "symlink under mutable refs/heads must fail closed (rc=$rc): $out"
rm "$clone/.git/refs/heads/unexpected-link"
# clone の `.git` 自体も real directory でなければ拒否する。
mv "$clone/.git" "$clone/.git-real"
ln -s .git-real "$clone/.git"
set +e
out=$(verify_snapshot 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail ".git symlink must fail closed (rc=$rc): $out"
rm "$clone/.git"
mv "$clone/.git-real" "$clone/.git"
# 固定 directory (objects / refs / logs) 自体の型変更も拒否する (#431): clone の外を指す symlink への
# 差し替えと、regular file への差し替え。regular file への差し替えは dir 型の検査だけが捕捉する
# (symlink は allowlist 内の symlink 拒否でも落ちる)。logs は commit するまで無いので先に作る。
mkdir -p "$clone/.git/logs"
outside_dirs="$tmp/outside-git-dirs"
for dir in objects refs logs; do
  mkdir -p "$outside_dirs/$dir"
  out=$(run_pf --json)
  printf '%s' "$out" > "$tmp/preflight.json"
  mv "$clone/.git/$dir" "$tmp/$dir.saved"
  ln -s "$outside_dirs/$dir" "$clone/.git/$dir"
  set +e
  out=$(verify_snapshot 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$dir symlink replacement must fail closed (rc=$rc): $out"
  case "$out" in *"\"$dir\""*) : ;; *) fail "diagnostic must name $dir symlink replacement: $out" ;; esac
  rm "$clone/.git/$dir"
  printf 'not a directory\n' > "$clone/.git/$dir"
  set +e
  out=$(verify_snapshot 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$dir regular file replacement must fail closed (rc=$rc): $out"
  case "$out" in *"\"$dir\""*) : ;; *) fail "diagnostic must name $dir regular file replacement: $out" ;; esac
  rm "$clone/.git/$dir"
  mv "$tmp/$dir.saved" "$clone/.git/$dir"
done
# 実際の流れ (#493): docs/codex-worker-run.md の launch の契約と同じく clone の直後に自動 maintenance を止め、worker の branch を切ってから
# snapshot を取る。worker の branch への commit は照合を通り、allowlist の外 (git の読み方を変える file や branch 以外の
# ref、packed-refs、maintenance が書く info/refs) を書けば止まる。
flow_main="$tmp/flow-main"
git init -q "$flow_main"
printf 'a\n' > "$flow_main/f"
git -C "$flow_main" add f
git -C "$flow_main" commit -q -m a
flow_clone="$tmp/flow-clone"
git clone -q --no-hardlinks -- "$flow_main" "$flow_clone"
git -C "$flow_clone" config maintenance.auto false
git -C "$flow_clone" config gc.auto 0
git -C "$flow_clone" switch -q -c codex/issue-1
flow_snapshot() {
  env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" \
    --clone "$flow_clone" --json > "$tmp/flow-preflight.json" || fail "preflight of the flow clone failed"
}
flow_verify() {
  set +e
  out=$(ruby "$src" --verify-git-snapshot "$tmp/flow-preflight.json" --clone "$flow_clone" 2>&1)
  rc=$?
  set -e
}
flow_snapshot
for i in 1 2 3; do
  printf 'w%s\n' "$i" >> "$flow_clone/f"
  git -C "$flow_clone" commit -q -a -m "w$i"
done
flow_verify
[ "$rc" -eq 0 ] || fail "commits on the worker branch must pass the snapshot check (rc=$rc): $out"
# worker が自分の branch でする他の操作 (amend・reset・別の branch の作成と切り替え・rebase・branch の削除) も通る
# (rebase の後に git は AUTO_MERGE を残す。#525 の実測)。
flow_snapshot
git -C "$flow_clone" commit -q --amend -m "w3 amended"
git -C "$flow_clone" reset -q --hard HEAD~1
printf 'w4\n' >> "$flow_clone/f"
git -C "$flow_clone" commit -q -a -m w4
git -C "$flow_clone" switch -q -c codex/issue-1-b
printf 'b1\n' > "$flow_clone/g"
git -C "$flow_clone" add g
git -C "$flow_clone" commit -q -m b1
git -C "$flow_clone" switch -q codex/issue-1
printf 'w5\n' >> "$flow_clone/f"
git -C "$flow_clone" commit -q -a -m w5
git -C "$flow_clone" rebase -q codex/issue-1-b
git -C "$flow_clone" branch -q -D codex/issue-1-b
flow_verify
[ "$rc" -eq 0 ] || fail "amend, reset, switch, rebase and branch -D on the worker branch must pass (rc=$rc): $out"
# 最後の commit が conflict した rebase は、途中では止め、終えた後に残る REBASE_HEAD は通す (#775)。
flow_snapshot
git -C "$flow_clone" switch -q -c codex/issue-1-c HEAD~1
printf 'side\n' >> "$flow_clone/f"
git -C "$flow_clone" commit -q -a -m side
git -C "$flow_clone" switch -q codex/issue-1
set +e
git -C "$flow_clone" rebase -q codex/issue-1-c > /dev/null 2>&1
set -e
[ -f "$flow_clone/.git/REBASE_HEAD" ] && [ -d "$flow_clone/.git/rebase-merge" ] || fail "fixture: the rebase must stop at a conflict"
flow_verify
[ "$rc" -eq 2 ] || fail "a rebase stopped at a conflict must fail closed (rc=$rc): $out"
case "$out" in *rebase-merge*) : ;; *) fail "diagnostic must name rebase-merge: $out" ;; esac
printf 'resolved\n' > "$flow_clone/f"
git -C "$flow_clone" add f
GIT_EDITOR=true git -C "$flow_clone" rebase --continue > /dev/null 2>&1 || fail "fixture: rebase --continue failed"
[ -f "$flow_clone/.git/REBASE_HEAD" ] && [ ! -d "$flow_clone/.git/rebase-merge" ] || fail "fixture: a finished rebase leaves REBASE_HEAD alone"
flow_verify
[ "$rc" -eq 0 ] || fail "a finished rebase that leaves REBASE_HEAD must pass (rc=$rc): $out"
git -C "$flow_clone" branch -q -D codex/issue-1-c
flow_oid=$(git -C "$flow_clone" rev-parse HEAD)
# 1 つ書くごとに snapshot を取り直し、止まることと、診断が書いた entry を名指すことを確かめてから戻す。
flow_expect_stop() {
  flow_verify
  [ "$rc" -eq 2 ] || fail "$1 must fail closed (rc=$rc): $out"
  case "$out" in *"\"$2\""*) : ;; *) fail "diagnostic must name $2 for $1: $out" ;; esac
}
mkdir -p "$flow_clone/.git/objects/info"
flow_snapshot
printf '%s\n' "$tmp/flow-main/.git/objects" > "$flow_clone/.git/objects/info/alternates"
flow_expect_stop "an alternates file" objects/info/alternates
rm "$flow_clone/.git/objects/info/alternates"
flow_snapshot
mkdir -p "$flow_clone/.git/refs/replace"
printf '%s\n' "$flow_oid" > "$flow_clone/.git/refs/replace/$flow_oid"
flow_expect_stop "a replace ref" "refs/replace"
rm -r "$flow_clone/.git/refs/replace"
flow_snapshot
cp "$flow_clone/.git/packed-refs" "$tmp/flow-packed-refs.saved"
printf '%s refs/heads/packed-branch\n' "$flow_oid" >> "$flow_clone/.git/packed-refs"
flow_expect_stop "a packed-refs change" packed-refs
cp "$tmp/flow-packed-refs.saved" "$flow_clone/.git/packed-refs"
flow_snapshot
printf '%s\trefs/heads/codex/issue-1\n' "$flow_oid" > "$flow_clone/.git/info/refs"
flow_expect_stop "info/refs written by maintenance" info/refs
rm "$flow_clone/.git/info/refs"
flow_snapshot
git -C "$flow_clone" tag v1
flow_expect_stop "a tag" "refs/tags/v1"
git -C "$flow_clone" tag -d v1 > /dev/null
flow_snapshot
printf 'stash me\n' >> "$flow_clone/f"
git -C "$flow_clone" stash -q
flow_expect_stop "a stash" "refs/stash"
# 別の clone の snapshot を渡したら、entry の比較に入る前に git_dir の不一致で拒否する (#431)。
other_clone="$tmp/clone-other"
git init -q "$other_clone"
git -C "$other_clone" -c maintenance.auto=false -c gc.auto=0 commit -q --allow-empty -m base
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" \
  --clone "$other_clone" --json)
printf '%s' "$out" > "$tmp/preflight-other.json"
set +e
out=$(ruby "$src" --verify-git-snapshot "$tmp/preflight-other.json" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "snapshot of another clone must fail closed (rc=$rc): $out"
case "$out" in *"clone の .git path が一致しません"*) : ;; *) fail "diagnostic must report the git_dir mismatch: $out" ;; esac
# schema が 1 以外の snapshot は照合せず拒否する (#431)。
out=$(run_pf --json)
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
j["git_snapshot"]["schema"] = 2
File.write(ARGV[0], JSON.generate(j))
' "$tmp/preflight-schema2.json"
set +e
out=$(ruby "$src" --verify-git-snapshot "$tmp/preflight-schema2.json" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "snapshot with another schema must fail closed (rc=$rc): $out"
case "$out" in *"形式が不正"*) : ;; *) fail "diagnostic must report the invalid snapshot format: $out" ;; esac

# --model / --effort の明示: config を読まない (解釈できない config でも exit 0)
home2="$tmp/codex-home-bad"
mkdir -p "$home2"
printf 'developer_instructions = """\nmodel = "CANARY-STRING"\n"""\n' > "$home2/config.toml"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home2" --clone "$clone" --model gpt-y --effort high 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "explicit --model/--effort should bypass config (rc=$rc): $out"
echo "$out" | grep -q "^model: gpt-y (explicit)$" || fail "explicit model should be used: $out"
echo "$out" | grep -q -- '-c model="gpt-y" -c model_reasoning_effort="high"' || fail "explicit values must reach launch: $out"
case "$out" in *"CANARY"*) fail "config must not be read when explicit: $out" ;; esac
# 明示の値が不正 -> exit 2
set +e
run_pf --model "gpt y" >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "unsafe explicit model must be exit 2 (rc=$rc)"

# config を安全に解釈できない -> exit 2 (複数行文字列 / 継続行 / quoted key / 重複 / 不正な値)
i=0
for bad in 'developer_instructions = """
model = "CANARY"
"""
model = "gpt-x"' 'notify = [
  "a",
]
model = "gpt-x"' 'matrix = [ # ]
  [1, 2]
]
model = "gpt-x"' 'note = ["""CANARY"""]
model = "gpt-x"' '"model" = "gpt-x"' 'model = "a"
model = "b"' 'model = "a b"' 'model_reasoning_effort = ""'; do
  i=$((i + 1))
  printf '%s\n' "$bad" > "$home2/config.toml"
  set +e
  out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home2" \
    --clone "$clone" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "unsafe config #$i must be exit 2 (rc=$rc): $out"
  # 必須引数不足 (usage) で早期に落ちると config 検査を迂回するので、理由が config 由来であることまで見る
  case "$out" in *"usage:"*) fail "unsafe config #$i must fail on the config check, not usage: $out" ;; esac
  case "$out" in *"CANARY"*) fail "error output must not echo config content: $out" ;; esac
done

# config が無い -> exit 0、model は codex default、再指定を付けない
home3="$tmp/codex-home-empty"
mkdir -p "$home3"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home3" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "missing config should still exit 0 (rc=$rc): $out"
echo "$out" | grep -q "^model: (codex default)" || fail "missing config should leave the model to codex: $out"
case "$out" in *"-c model"*) fail "no model flags without config: $out" ;; esac

# 在るのに regular file でない config / worker profile は、無いことにせず exit 2 (#364。review / sweep と
# 同じ layered_model_selection で読む)。理由に file の label を出し、usage には落ちない
for name in config.toml agent-tools-worker.config.toml; do
  mkdir "$home3/$name"
  set +e
  out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home3" --clone "$clone" 2>&1)
  rc=$?
  set -e
  rmdir "$home3/$name"
  [ "$rc" -eq 2 ] || fail "non-regular $name must be exit 2 (rc=$rc): $out"
  case "$name" in config.toml) label="user config" ;; *) label="$name" ;; esac
  case "$out" in *"$label が regular file ではありません"*) : ;; *) fail "non-regular $name should be named: $out" ;; esac
done

# worker 用 profile (Codex home の agent-tools-worker.config.toml、#339): top-level の model / effort を config.toml より
# 優先する。profile の他の値は出さない。明示 (--model / --effort) は profile より優先し、そのときは profile も読まない。
profile="$home/agent-tools-worker.config.toml"
cat > "$profile" <<'EOF'
model_reasoning_effort = "high"
approval_policy = "CANARY-PROFILE-POLICY"
[mcp_servers.CANARY_PROFILE]
command = "/opt/CANARY-PROFILE/bin"
EOF
set +e
out=$(run_pf 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "worker profile should exit 0 (rc=$rc): $out"
echo "$out" | grep -q "^model: gpt-x (config)$" || fail "model without a profile value should stay from config: $out"
echo "$out" | grep -q "^model_reasoning_effort: high (profile agent-tools-worker)$" || fail "profile effort should win over config: $out"
echo "$out" | grep -q -- '-c model="gpt-x" -c model_reasoning_effort="high"' || fail "profile effort must reach launch: $out"
case "$out" in *"CANARY"*) fail "output must not echo other profile values: $out" ;; esac
out=$(run_pf --json)
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
abort "json sources" unless j["model_source"] == "config" && j["model_reasoning_effort_source"] == "profile"
abort "json values" unless j["model"] == "gpt-x" && j["model_reasoning_effort"] == "high"
' || fail "--json should report per-key sources: $out"
# profile が両方を持てば両方とも profile
printf 'model = "gpt-y-mini"\nmodel_reasoning_effort = "medium"\n' > "$profile"
out=$(run_pf 2>&1)
echo "$out" | grep -q "^model: gpt-y-mini (profile agent-tools-worker)$" || fail "profile model should win: $out"
echo "$out" | grep -q -- '-c model="gpt-y-mini" -c model_reasoning_effort="medium"' || fail "profile values must reach launch: $out"
# 明示は profile より優先し、profile を読まない (解釈できない profile でも exit 0)
printf 'developer_instructions = """\nmodel = "CANARY-STRING"\n"""\n' > "$profile"
set +e
out=$(run_pf --effort low 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "explicit flags should bypass the profile (rc=$rc): $out"
echo "$out" | grep -q "^model_reasoning_effort: low (explicit)$" || fail "explicit effort should win over the profile: $out"
case "$out" in *"CANARY"*|*'-c model="'*) fail "explicit run must not read the profile or config: $out" ;; esac
# 明示が無ければ、解釈できない profile は exit 2 (profile の名前を理由に出し、中身は出さない)
set +e
out=$(run_pf 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "unsafe worker profile must be exit 2 (rc=$rc): $out"
case "$out" in *"agent-tools-worker.config.toml"*) : ;; *) fail "error should name the profile file: $out" ;; esac
case "$out" in *"CANARY"*|*"usage:"*) fail "profile error must not echo content or fall to usage: $out" ;; esac
# profile の値が不正 (charset) でも、理由文に profile の file 名が出て、値そのものは出ない (#340 review)
printf "model = \"CANARY bad\"\n" > "$profile"
set +e
out=$(run_pf 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "unsafe profile value must be exit 2 (rc=$rc): $out"
case "$out" in *"agent-tools-worker.config.toml の model の値"*) : ;; *) fail "value error should name the profile file: $out" ;; esac
case "$out" in *"CANARY"*) fail "value error must not echo the value: $out" ;; esac
rm "$profile"

# 非対称: env marker のどちらか 1 つだけで BLOCKED exit 1 (もう片方は外す)
set +e
out=$(env -u CODEX_THREAD_ID CODEX_SANDBOX=workspace-write PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "CODEX_SANDBOX must be BLOCKED (rc=$rc): $out"
echo "$out" | grep -q "BLOCKED (asymmetry)" || fail "should name asymmetry: $out"
set +e
out=$(env -u CODEX_SANDBOX CODEX_THREAD_ID=t PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "CODEX_THREAD_ID must be BLOCKED (rc=$rc): $out"
echo "$out" | grep -q "BLOCKED (asymmetry)" || fail "should name asymmetry for CODEX_THREAD_ID: $out"

# 目印は非空で読む (#431): 空の値 (OpenCode の plugin が消した扱いにした目印) では asymmetry で止めない
set +e
out=$(env CODEX_SANDBOX= CODEX_THREAD_ID= PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "empty markers must not be BLOCKED as asymmetry (rc=$rc): $out"

# --json でも BLOCKED は JSON で返る (exit 1 のまま、reason も載る)
set +e
out=$(env -u CODEX_THREAD_ID CODEX_SANDBOX=1 PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" --json 2>/dev/null)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "--json BLOCKED must still exit 1 (rc=$rc): $out"
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
abort "status" unless j["status"] == "BLOCKED" && j["blocked_at"] == "asymmetry"
abort "reason" unless j["reason"].is_a?(String) && j["reason"].include?("一方通行")
' || fail "--json BLOCKED shape: $out"

# codex が PATH に無い (実際の command 不在) -> BLOCKED exit 1
emptybin="$tmp/emptybin"
mkdir -p "$emptybin"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$emptybin:/usr/bin:/bin" "$(command -v ruby)" "$src" --codex-home "$home" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "missing codex must be BLOCKED (rc=$rc): $out"
echo "$out" | grep -q "BLOCKED (capability)" || fail "should name capability for missing codex: $out"

# 版が読めない -> BLOCKED exit 1
set +e
out=$(run_pf_env FAKE_CODEX_VERSION="not a version" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "unparseable version must be BLOCKED (rc=$rc): $out"
echo "$out" | grep -q "BLOCKED (capability)" || fail "should name capability for bad version: $out"

# Codex の 3 command が「正常な出力のまま exit 非ゼロ」-> それぞれ BLOCKED exit 1。理由文は
# 「読めません / 版を読めません」で、marker / feature 欠落の理由文とは別 (exit 非ゼロの検査を
# 外すと後段の欠落判定が同じ exit 1 を返すため、理由文で区別する)
for pair in "FAKE_CODEX_RC_VERSION|版を読めません" "FAKE_CODEX_RC_HELP|exec --help\` を読めません" "FAKE_CODEX_RC_FEATURES|features list\` を読めません"; do
  var=${pair%%|*}
  reason=${pair#*|}
  set +e
  out=$(run_pf_env "$var=1" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "$var=1 (normal output, non-zero exit) must be BLOCKED (rc=$rc): $out"
  echo "$out" | grep -q "BLOCKED (capability)" || fail "$var=1 should name capability: $out"
  echo "$out" | grep -q -F "$reason" || fail "$var=1 should give the command-failure reason ($reason), not a later check: $out"
done

# help の marker を 1 つずつ欠く -> それぞれ BLOCKED exit 1 で、欠けた marker の名前が出る
i=0
for pair in "--config|config override" "--disable <FEATURE>|feature disable" "--sandbox|sandbox flag" \
            "workspace-write|workspace-write mode" "--ignore-user-config|user config ignore" \
            "--ignore-rules|rules ignore" "--output-last-message|result file" \
            "--add-dir|extra writable dir" "\`-\`|stdin prompt"; do
  i=$((i + 1))
  text=${pair%%|*}
  name=${pair#*|}
  ruby -e 'File.write(ARGV[2], File.read(ARGV[0]).sub(ARGV[1], ""))' "$tmp/exec-help.txt" "$text" "$tmp/help-missing-$i.txt"
  set +e
  out=$(run_pf_env FAKE_CODEX_HELP="$tmp/help-missing-$i.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "help without '$text' must be BLOCKED (rc=$rc): $out"
  echo "$out" | grep -q "$name" || fail "should name the missing marker '$name': $out"
  echo "$out" | grep -q "無い flag" || fail "missing marker must be reported by the marker check: $out"
done

# features list の行を 1 つずつ欠く -> それぞれ BLOCKED exit 1 で、欠けた feature の名前が出る
for feature in apps computer_use browser_use; do
  grep -v "^$feature " "$tmp/features.txt" > "$tmp/features-no-$feature.txt"
  set +e
  out=$(run_pf_env FAKE_CODEX_FEATURES="$tmp/features-no-$feature.txt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "features without $feature must be BLOCKED (rc=$rc): $out"
  echo "$out" | grep -q "$feature" || fail "should name the absent feature $feature: $out"
  echo "$out" | grep -q "無い feature" || fail "absent feature must be reported by the feature check: $out"
done

# herdr は任意の状態表示: 無い / 止まっていても exit 0 のまま unavailable。exit 0 でも出力が
# running でなければ unavailable (出力の判定を外すと捕捉される)
set +e
out=$(run_pf_env FAKE_HERDR_RC=1 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "herdr down should not block (rc=$rc): $out"
echo "$out" | grep -q "^herdr: unavailable" || fail "should report herdr unavailable: $out"
for state in stopped empty; do
  set +e
  out=$(run_pf_env FAKE_HERDR_OUT="$state" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "herdr $state should not block (rc=$rc): $out"
  echo "$out" | grep -q "^herdr: unavailable" || fail "herdr exit 0 with '$state' output must be unavailable: $out"
done

# config の探索順: --codex-home > CODEX_HOME > 既定 (HOME 配下の .codex)。各段を隔離した fixture で
goodhome="$tmp/env-home"
mkdir -p "$goodhome"
printf 'model = "gpt-env"\n' > "$goodhome/config.toml"
defhome="$tmp/default-home/.codex"
mkdir -p "$defhome"
printf 'model = "gpt-default"\n' > "$defhome/config.toml"
badhome="$tmp/bad-home"
mkdir -p "$badhome"
printf 'model = "a"\nmodel = "b"\n' > "$badhome/config.toml"
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID CODEX_HOME="$goodhome" PATH="$fakebin:$PATH" ruby "$src" --clone "$clone")
echo "$out" | grep -q "^model: gpt-env (config)$" || fail "CODEX_HOME should be used when --codex-home is absent: $out"
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID -u CODEX_HOME HOME="$tmp/default-home" PATH="$fakebin:$PATH" ruby "$src" --clone "$clone")
echo "$out" | grep -q "^model: gpt-default (config)$" || fail "default home (.codex under HOME) should be used: $out"
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID CODEX_HOME="$badhome" PATH="$fakebin:$PATH" ruby "$src" --clone "$clone" --codex-home "$goodhome")
echo "$out" | grep -q "^model: gpt-env (config)$" || fail "--codex-home must win over CODEX_HOME: $out"
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID CODEX_HOME="$goodhome" HOME="$tmp/default-home" PATH="$fakebin:$PATH" ruby "$src" --clone "$clone")
echo "$out" | grep -q "^model: gpt-env (config)$" || fail "CODEX_HOME must win over the default home: $out"
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID CODEX_HOME="" HOME="$tmp/default-home" PATH="$fakebin:$PATH" ruby "$src" --clone "$clone")
echo "$out" | grep -q "^model: gpt-default (config)$" || fail "empty CODEX_HOME must fall back to the default home: $out"

# usage エラー -> exit 2 で、理由文は usage (値の検査を 1 つ外すと NoMethodError 等の別の理由文に
# なるので、usage の文言まで固定する)
set +e
out=$(ruby "$src" --bogus 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "unknown option should be exit 2 (rc=$rc)"
echo "$out" | grep -q "usage:" || fail "unknown option should print usage: $out"
for opt in --codex-home --clone --model --effort; do
  # 値の省略 / 空文字 / option 形の値 をそれぞれ独立に
  set +e
  out=$(ruby "$src" "$opt" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$opt without value should be exit 2 (rc=$rc)"
  echo "$out" | grep -q "usage:" || fail "$opt without value should print usage, not another error: $out"
  set +e
  out=$(ruby "$src" "$opt" "" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$opt with empty value should be exit 2 (rc=$rc)"
  echo "$out" | grep -q "usage:" || fail "$opt with empty value should print usage: $out"
  set +e
  out=$(ruby "$src" "$opt" --json 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$opt with an option-shaped value should be exit 2 (rc=$rc)"
  echo "$out" | grep -q "usage:" || fail "$opt with an option-shaped value should print usage: $out"
done
# --clone の検査: 満たさない形は exit 2 で、launch argv を作らない (worker を起動できる形を
# 作らせない)。各負例を独立に置き、検査を 1 つ外すと落ちる形にする。
clone_cases_dir="$tmp/clone-cases"
mkdir -p "$clone_cases_dir"

pf_clone_rc() {  # $1 = --clone に渡す値。stdout に出力、戻り値は rc
  set +e
  out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" \
    --codex-home "$home" --clone "$1" 2>&1)
  rc=$?
  set -e
  printf '%s' "$out"
  return "$rc"
}

# (a) --clone 自体が無い: 起動できる argv を作らない
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "--clone なしは exit 2 (rc=$rc): $out"
echo "$out" | grep -q "usage:" || fail "--clone なしは usage を出す: $out"
case "$out" in *"launch:"*|*"--add-dir"*) fail "--clone なしで launch argv を出してはいけない: $out" ;; esac

# (b) 存在しない path
set +e
out=$(pf_clone_rc "$clone_cases_dir/missing")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "存在しない clone は exit 2 (rc=$rc): $out"
case "$out" in *"--add-dir"*) fail "不正な clone で launch argv を出してはいけない: $out" ;; esac

# (c) git repository でない directory
mkdir -p "$clone_cases_dir/plain"
set +e
out=$(pf_clone_rc "$clone_cases_dir/plain")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "git repository でない clone は exit 2 (rc=$rc): $out"

# (d) linked worktree (.git が file): git dir が別の repository 側にあるので渡せない
wt_main="$clone_cases_dir/wt-main"
git init -q "$wt_main"
git -C "$wt_main" commit -q --allow-empty -m base
rm -rf "$clone_cases_dir/wt-linked"
git -C "$wt_main" worktree add -q --detach "$clone_cases_dir/wt-linked"
[ -f "$clone_cases_dir/wt-linked/.git" ] || fail "fixture: linked worktree の .git は file のはず"
set +e
out=$(pf_clone_rc "$clone_cases_dir/wt-linked")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "linked worktree は exit 2 (rc=$rc): $out"
case "$out" in *"--add-dir"*) fail "linked worktree で launch argv を出してはいけない: $out" ;; esac

# (e) orchestrator 自身の repository は渡せない = main の Git 管理領域を開けない。
#     実 repository は checkout 形態 (linked worktree 等) で前段の検査に引っかかりうるので、
#     通常 repository の独立 fixture を使い、拒否理由が「自身の repository」であることまで見る。
selfrepo="$clone_cases_dir/self"
git init -q "$selfrepo"
set +e
out=$(cd "$selfrepo" && env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" \
  --codex-home "$home" --clone "$selfrepo" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "orchestrator 自身の repository は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "自身の Git 管理領域" || fail "自身の Git 管理領域の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "自身の repository で launch argv を出してはいけない: $out" ;; esac

# (g) `<clone>/.git` が symlink: 解決先 (例: 別 repository の git dir) を開けない
symrepo="$clone_cases_dir/symlinked"
mkdir -p "$symrepo"
ln -s "$clone/.git" "$symrepo/.git"
set +e
out=$(pf_clone_rc "$symrepo")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail ".git が symlink の clone は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "が symlink です" || fail "symlink 固有の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "symlink の .git で launch argv を出してはいけない: $out" ;; esac

# (i) `.git` は directory だが git repository ではない: git dir の一致検査で落ちる
#     (前段の directory / symlink 検査は通るので、一致検査だけを外した変異を捕捉できる)
emptygit="$clone_cases_dir/empty-git"
mkdir -p "$emptygit/.git"
set +e
out=$(pf_clone_rc "$emptygit")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "空の .git は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "git dir が <clone>/.git と一致しません" || fail "git dir 一致検査の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "空の .git で launch argv を出してはいけない: $out" ;; esac

# (j) repository を選ぶ環境変数が立っていたら、検査と起動がずれるので通さない
for var in GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR; do
  set +e
  out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID "$var=$clone" PATH="$fakebin:$PATH" ruby "$src" \
    --codex-home "$home" --clone "$clone" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$var が立っていたら exit 2 (rc=$rc): $out"
  echo "$out" | grep -q "repository を選ぶ環境変数" || fail "$var 固有の理由で落ちるべき: $out"
  case "$out" in *"--add-dir"*) fail "$var が立っている状態で launch argv を出してはいけない: $out" ;; esac
done

# (k) orchestrator が linked worktree に居るとき、その main worktree は渡せない
#     (worktree root は違うが Git 管理領域は同じ)
selfwt="$clone_cases_dir/self-wt"
rm -rf "$selfwt"
git -C "$selfrepo" commit -q --allow-empty -m base
git -C "$selfrepo" worktree add -q --detach "$selfwt"
set +e
out=$(cd "$selfwt" && env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" \
  --codex-home "$home" --clone "$selfrepo" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "linked worktree から main を渡したら exit 2 (rc=$rc): $out"
echo "$out" | grep -q "自身の Git 管理領域" || fail "共有 Git 管理領域の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "同じ Git 管理領域で launch argv を出してはいけない: $out" ;; esac

# (h) orchestrator の repository を確認できない (repository の外から実行) 場合は通さない
outside="$tmp/outside"
mkdir -p "$outside"
set +e
out=$(cd "$outside" && env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" \
  --codex-home "$home" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "repository の外からの実行は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "orchestrator の repository を確認できません" || fail "確認不能の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "確認不能で launch argv を出してはいけない: $out" ;; esac

# (l) submodule の中から superproject を渡す: common dir は等値でないが **包含**している
submain="$clone_cases_dir/super"
git init -q "$submain"
git -C "$submain" commit -q --allow-empty -m base
subsrc="$clone_cases_dir/subsrc"
git init -q "$subsrc"
git -C "$subsrc" commit -q --allow-empty -m s
git -C "$submain" submodule add -q "$subsrc" sub 2>/dev/null
set +e
out=$(cd "$submain/sub" && env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" \
  --codex-home "$home" --clone "$submain" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "submodule から superproject は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "自身の Git 管理領域を含みます" || fail "包含の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "包含する形で launch argv を出してはいけない: $out" ;; esac

# (l2) 逆向きの包含: orchestrator の Git 管理領域の **内側** に作られた repository も渡せない
nested="$selfrepo/.git/nested-clone"
git init -q "$nested"
git -C "$nested" commit -q --allow-empty -m n
set +e
out=$(cd "$selfrepo" && env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" \
  --codex-home "$home" --clone "$nested" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "自分の Git 管理領域の内側の repository は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "自身の Git 管理領域を含みます" || fail "包含の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "内側の repository で launch argv を出してはいけない: $out" ;; esac

# (l3) `.git` は実 directory だが `commondir` で common dir を別 repository へ向けた形
commondir_case="$clone_cases_dir/commondir"
other_repo="$clone_cases_dir/commondir-other"
git init -q "$commondir_case"
git init -q "$other_repo"
git -C "$other_repo" commit -q --allow-empty -m o
printf '%s\n' "$other_repo/.git" > "$commondir_case/.git/commondir"
set +e
out=$(pf_clone_rc "$commondir_case")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "commondir で切り替えた clone は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "common dir が <clone>/.git と一致しません" || fail "commondir の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "commondir 切替で launch argv を出してはいけない: $out" ;; esac

# (m) core.worktree で作業ツリーをすげ替えた repository は渡せない (bare もここで落ちる)
wtswap="$clone_cases_dir/worktree-swapped"
git init -q "$wtswap"
git -C "$wtswap" commit -q --allow-empty -m c
git -C "$wtswap" config core.worktree "$submain"
set +e
out=$(pf_clone_rc "$wtswap")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "core.worktree をすげ替えた clone は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "作業ツリーが clone と一致しません" || fail "worktree 不一致の理由で落ちるべき: $out"
case "$out" in *"--add-dir"*) fail "worktree 不一致で launch argv を出してはいけない: $out" ;; esac
git -C "$wtswap" config --unset core.worktree

# (n) config を注入する env は **1 つずつ独立に** 拒否する (複合だと prefix を片方外した変異を
#     捕捉できない)。固定名と動的名 (KEY_<n> / VALUE_<n>) の両方を見る。
for cfgenv in "GIT_CONFIG_COUNT=1" "GIT_CONFIG_KEY_0=core.worktree" "GIT_CONFIG_VALUE_0=/tmp" \
  "GIT_CONFIG_PARAMETERS='core.worktree'='/tmp'" "GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_NOSYSTEM=1"; do
  name=${cfgenv%%=*}
  set +e
  out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID "$cfgenv" PATH="$fakebin:$PATH" ruby "$src" \
    --codex-home "$home" --clone "$clone" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "$name は exit 2 (rc=$rc): $out"
  echo "$out" | grep -q "$name" || fail "$name を名指しで落とすべき: $out"
  case "$out" in *"--add-dir"*) fail "$name が立っている状態で launch argv を出してはいけない: $out" ;; esac
done

# (o) clone_root は **物理 path** を返す (symlink と .. を含む入力を canonical 化する)
# symlink と `..` を組み合わせ、**物理解決と論理解決で到達先が変わる**入力を渡す
#   <linkdir>/link -> <clone> なので、<linkdir>/link/.. は物理では <clone> の親、論理では <linkdir>。
#   そこから clone の basename を辿ると、物理解決した場合だけ clone に着く。
linkdir="$clone_cases_dir/linkdir"
mkdir -p "$linkdir"
ln -s "$clone" "$linkdir/link"
clone_base=$(basename "$clone")
tricky="$linkdir/link/../$clone_base"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$home" \
  --clone "$tricky" --json 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "symlink + .. の clone は物理解決で通るべき (rc=$rc): $out"
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
root = ARGV[0]
abort "clone_root は物理 path" unless j["clone_root"] == root
abort "clone_git_dir は clone_root の直下" unless j["clone_git_dir"] == File.join(root, ".git")
' "$(cd -P "$clone" && pwd -P)" || fail "clone_root が canonical でない: $out"

# (p) 既定の local `git clone` は object を元の repository と hardlink で共有する (link 数 2) ので
#     拒否し、`--no-hardlinks` の clone は通す (#431)。fixture の前提 (既定の clone に link 数 2 以上の
#     file がある / --no-hardlinks の clone には無い) は先に確かめ、崩れていれば理由を出して落とす。
hl_src="$clone_cases_dir/hardlink-src"
git init -q "$hl_src"
git -C "$hl_src" commit -q --allow-empty -m base
hl_default="$clone_cases_dir/hardlink-default"
hl_nohl="$clone_cases_dir/hardlink-none"
git clone -q -- "$hl_src" "$hl_default"
git clone -q --no-hardlinks -- "$hl_src" "$hl_nohl"
[ -n "$(find "$hl_default/.git" -type f -links +1)" ] \
  || fail "fixture: 既定の git clone に link 数 2 以上の file が無い (hardlink 共有の前提が成り立たない)"
[ -z "$(find "$hl_nohl/.git" -type f -links +1)" ] \
  || fail "fixture: --no-hardlinks の clone に link 数 2 以上の file がある"
set +e
out=$(pf_clone_rc "$hl_default")
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "hardlink 共有の clone は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "hardlink で共有" || fail "hardlink 共有の理由で落ちるべき: $out"
echo "$out" | grep -q -- "--no-hardlinks" || fail "作り直し方 (--no-hardlinks) を理由に出すべき: $out"
case "$out" in *"--add-dir"*) fail "hardlink 共有の clone で launch argv を出してはいけない: $out" ;; esac
set +e
out=$(pf_clone_rc "$hl_nohl")
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "--no-hardlinks の clone は通るべき (rc=$rc): $out"
echo "$out" | grep -q "^launch: " || fail "--no-hardlinks の clone には launch argv を出すべき: $out"

# (f) 正しい clone: --add-dir はその clone の git dir 1 つだけで、main の path が現れない
out=$(run_pf --json)
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
clone_git = ARGV[0]
main_root = ARGV[1]
argv = j["launch_argv"]
abort "clone_git_dir" unless j["clone_git_dir"] == clone_git
abort "add-dir は 1 つ" unless argv.count("--add-dir") == 1
i = argv.index("--add-dir")
abort "add-dir の値" unless argv[i + 1] == clone_git
abort "main の path が argv に現れてはいけない" if argv.any? { |a| a.include?(main_root) }
' "$clone_git_dir" "$orchestrator_root" || fail "--clone の launch argv が契約どおりでない: $out"

# (q) provider の引き継ぎ (#543): config.toml の組み込みの amazon-bedrock を -c で launch argv に渡す。
#     provider は認証と接続先なので、--model / --effort の明示があっても config から読む。
phome="$tmp/provider-home"
mkdir -p "$phome"
cat > "$phome/config.toml" <<'EOF'
model = "gpt-x"
model_provider = "amazon-bedrock"
approval_policy = "CANARY-POLICY"
[mcp_servers.CANARY]
command = "/opt/CANARY/bin"
[model_providers.amazon-bedrock.aws]
profile = "work"
region = "us-west-2"
EOF
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$phome" --clone "$clone" \
  --model gpt-explicit 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "provider の config で exit 0 (rc=$rc): $out"
echo "$out" | grep -q "^provider: model_provider=amazon-bedrock (config), model_providers.amazon-bedrock.aws.profile=work (config), model_providers.amazon-bedrock.aws.region=us-west-2 (config)$" ||
  fail "provider の行が出ていない: $out"
echo "$out" | grep -q -- ' -c model="gpt-explicit" -c model_provider="amazon-bedrock" -c model_providers.amazon-bedrock.aws.profile="work" -c model_providers.amazon-bedrock.aws.region="us-west-2" -o ' ||
  fail "明示の model と provider の -c が launch に並んでいない: $out"
case "$out" in *CANARY*) fail "provider の出力に他の config の値を出してはいけない: $out" ;; esac
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$phome" --clone "$clone" --json)
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
abort "provider" unless j["provider"] == { "model_provider" => "amazon-bedrock",
  "model_providers.amazon-bedrock.aws.profile" => "work", "model_providers.amazon-bedrock.aws.region" => "us-west-2" }
abort "provider_sources" unless j["provider_sources"].values.uniq == ["config"]
abort "argv" unless j["launch_argv"].each_cons(2).include?(["-c", %q{model_provider="amazon-bedrock"}])
' || fail "--json の provider が契約どおりでない: $out"
# provider の無い config は今と同じ (provider は空、表示は codex default)
out=$(run_pf 2>&1)
echo "$out" | grep -q "^provider: (codex default)$" || fail "provider の無い config では codex default と出すべき: $out"
case "$out" in *model_provider*) fail "provider の無い config で provider の -c を付けてはいけない: $out" ;; esac
# escape で綴った model_provider だけの config でも、--model の明示のときに provider を引き継ぐ
ehome="$tmp/escaped-provider-home"
mkdir -p "$ehome"
ruby -e 'File.write(ARGV[0], "\"model" + "\\" + "u005fprovider\" = \"amazon-bedrock\"\n")' "$ehome/config.toml"
grep -q 'model_provider' "$ehome/config.toml" && fail "fixture: escape で綴った config に model_provider の生の文字列があってはいけない"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$ehome" --clone "$clone" \
  --model gpt-explicit 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "escape で綴った provider の config で exit 0 (rc=$rc): $out"
echo "$out" | grep -q -- ' -c model="gpt-explicit" -c model_provider="amazon-bedrock" -o ' ||
  fail "escape で綴った model_provider を明示の --model のときも引き継ぐべき: $out"
# command で資格情報を取る table (#548): worker の profile file の aws.profile で通り、command を argv に持ち込まない
chome="$tmp/command-provider-home"
mkdir -p "$chome"
cat > "$chome/config.toml" <<'EOF'
model = "gpt-x"
model_provider = "amazon-bedrock-runtime"
[model_providers.amazon-bedrock-runtime.aws]
region = "r1"
[model_providers.amazon-bedrock-runtime.aws.credential_export]
command = "CANARY-CMD"
args = ["CANARY-ARG"]
[model_providers.amazon-bedrock-runtime.aws.auth_refresh]
command = "CANARY-CMD2"
EOF
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$chome" --clone "$clone" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "command の table だけで aws.profile が無ければ exit 2 (rc=$rc): $out"
echo "$out" | grep -q "代わりに使う aws.profile がありません" || fail "aws.profile が無い理由を出すべき: $out"
case "$out" in *CANARY*|*"--add-dir"*) fail "aws.profile が無いとき、command の値や launch argv を出してはいけない: $out" ;; esac
printf '[model_providers.amazon-bedrock-runtime.aws]\nprofile = "sso-dev"\n' > "$chome/agent-tools-worker.config.toml"
for explicit in "" "--model gpt-explicit"; do
  set +e
  # shellcheck disable=SC2086
  out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$chome" --clone "$clone" $explicit 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "worker profile の aws.profile で通るべき ($explicit) (rc=$rc): $out"
  echo "$out" | grep -q "^provider ignored: aws.credential_export, aws.auth_refresh (aws.profile を使い、認証の command は引き継がない)$" ||
    fail "無視した table の名前を出すべき ($explicit): $out"
  echo "$out" | grep -q -- ' -c model_provider="amazon-bedrock-runtime" -c model_providers.amazon-bedrock-runtime.aws.profile="sso-dev" -c model_providers.amazon-bedrock-runtime.aws.region="r1" -o ' ||
    fail "provider の -c が launch に並ぶべき ($explicit): $out"
  case "$out" in *CANARY*|*credential_export=*|*auth_refresh=*) fail "command の table を argv や出力に持ち込んではいけない ($explicit): $out" ;; esac
done
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$chome" --clone "$clone" --json)
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
abort "provider_ignored" unless j["provider_ignored"] == %w[aws.credential_export aws.auth_refresh]
abort "argv" if j["launch_argv"].any? { |a| a.include?("credential_export") || a.include?("auth_refresh") || a.include?("CANARY") }
abort "fixed flags" unless j["launch_argv"].first(8) == ["codex", "exec", "--ignore-user-config", "--ignore-rules", "-s", "workspace-write", "-c", %q{approval_policy="never"}]
' || fail "--json の provider_ignored と launch argv が契約どおりでない: $out"
# 選ばれたプロバイダに引き継げない設定 (base_url) があれば、--model の明示があっても launch argv を出さずに exit 2
printf '[model_providers.amazon-bedrock]\nbase_url = "https://CANARY"\n' >> "$phome/config.toml"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$phome" --clone "$clone" \
  --model gpt-explicit 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "引き継げない provider の設定は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "user config の選ばれた provider に、引き継げない設定があります" || fail "引き継げない理由を出すべき: $out"
case "$out" in *"--add-dir"*|*CANARY*) fail "引き継げない provider で launch argv や値を出してはいけない: $out" ;; esac

# (r) [otel] の引き継ぎ (#652): config.toml の [otel] を -c で launch argv に渡す。--model の明示があっても読み、
#     中身を出す key は false に固定する。profile file の [otel] は読まない。
ohome="$tmp/otel-home"
mkdir -p "$ohome"
cat > "$ohome/config.toml" <<'EOF'
model = "gpt-x"
[otel]
environment = "dev"
log_user_prompt = true
exporter = { otlp-http = { endpoint = "http://127.0.0.1:4318/v1/logs", protocol = "binary" } }
[mcp_servers.CANARY]
command = "/opt/CANARY/bin"
EOF
printf '[otel]\nexporter = { otlp-http = { endpoint = "https://CANARY.example.com" } }\n' > "$ohome/agent-tools-worker.config.toml"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$ohome" --clone "$clone" \
  --model gpt-explicit 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "[otel] の config で exit 0 (rc=$rc): $out"
echo "$out" | grep -q '^otel: otel.environment="dev", otel.exporter.otlp-http.endpoint="http://127.0.0.1:4318/v1/logs", otel.exporter.otlp-http.protocol="binary", otel.log_user_prompt=false, otel.log_agent_responses=false, otel.log_guardian_assessments=false, otel.tool_result.max_bytes=0$' ||
  fail "otel の行が出ていない: $out"
echo "$out" | grep -q -- ' -c model="gpt-explicit" -c otel.environment="dev" -c otel.exporter.otlp-http.endpoint="http://127.0.0.1:4318/v1/logs" -c otel.exporter.otlp-http.protocol="binary" -c otel.log_user_prompt=false -c otel.log_agent_responses=false -c otel.log_guardian_assessments=false -c otel.tool_result.max_bytes=0 -o ' ||
  fail "明示の model と otel の -c が launch に並んでいない: $out"
case "$out" in *CANARY*|*log_user_prompt=true*) fail "otel の出力に他の config の値や user の中身の設定を出してはいけない: $out" ;; esac
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$ohome" --clone "$clone" --json)
printf '%s' "$out" | ruby -rjson -e '
j = JSON.parse(STDIN.read)
abort "otel" unless j["otel"].first == %q{otel.environment="dev"} && j["otel"].last == "otel.tool_result.max_bytes=0"
abort "argv" unless j["launch_argv"].each_cons(2).include?(["-c", "otel.log_user_prompt=false"])
' || fail "--json の otel が契約どおりでない: $out"
# [otel] の無い config は今と同じ (otel の行も -c も無い)
out=$(run_pf 2>&1)
case "$out" in *"otel:"*|*"-c otel."*) fail "[otel] の無い config で otel を出してはいけない: $out" ;; esac
# 送り先が loopback でなければ、--model の明示があっても launch argv を出さずに exit 2
printf '[otel]\nexporter = { otlp-http = { endpoint = "https://CANARY.example.com/v1/logs" } }\n' > "$ohome/config.toml"
set +e
out=$(env -u CODEX_SANDBOX -u CODEX_THREAD_ID PATH="$fakebin:$PATH" ruby "$src" --codex-home "$ohome" --clone "$clone" \
  --model gpt-explicit 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "loopback でない otel の送り先は exit 2 (rc=$rc): $out"
echo "$out" | grep -q "user config の otel.exporter の endpoint は、loopback" || fail "loopback でない理由を出すべき: $out"
case "$out" in *"--add-dir"*|*CANARY*) fail "loopback でない otel で launch argv や値を出してはいけない: $out" ;; esac


echo "ok: codex-worker-preflight self-test"
