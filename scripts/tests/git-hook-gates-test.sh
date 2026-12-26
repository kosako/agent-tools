#!/bin/sh
# personal-git-hook-dispatcher.rb / personal-public-safety-gate.rb /
# personal-git-identity-gate.rb / personal-ai-trailer-gate.rb の self-test。
# 純粋ロジック (scan / judge) は check_helper の Ruby unit check、git 連携 (staged diff /
# commit-msg / hooksPath 経由の dispatcher chain) は tmp repo での integration で検証する。
# 実 HOME / 実 git config には触れない (HOME / GIT_CONFIG_GLOBAL / GIT_CONFIG_SYSTEM を隔離)。
# secret 形の fixture は実行時に連結して作り、literal をこの file に置かない
# (この gate 自身の検査対象になるため)。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

dispatcher_src="$repo_root/shared/scripts/personal-git-hook-dispatcher.rb"
pubsafe_src="$repo_root/shared/scripts/personal-public-safety-gate.rb"
trailer_src="$repo_root/shared/scripts/personal-ai-trailer-gate.rb"
identity_src="$repo_root/shared/scripts/personal-git-identity-gate.rb"
for f in "$dispatcher_src" "$pubsafe_src" "$trailer_src" "$identity_src"; do
  [ -f "$f" ] || fail "missing $f"
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ---- git / env の隔離 --------------------------------------------------------
# 実環境の git config・HOME を読ませない。agent marker も明示制御する (この test 自体が
# Claude / Codex セッション下で走るため、継承 env を必ず落としてから足す)。
GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_SYSTEM
GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_GLOBAL
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
# Git の既定 excludes ($XDG_CONFIG_HOME/git/ignore) は HOME / XDG 由来で GIT_CONFIG_GLOBAL の隔離を
# 素通りする。`.agent-packets/` を global ignore に登録した machine (dotfiles 側の規約) では
# `git add -A` の fixture が stage されず、正常な gate が 0 を返して test が落ちる (R292-01)。
git config --file "$GIT_CONFIG_GLOBAL" core.excludesFile /dev/null

# 人間 (marker なし) として実行するための env 前置。
as_human() {
  env -u CLAUDECODE -u CODEX_THREAD_ID -u CODEX_SANDBOX -u AGENT_TOOLS_OPENCODE HOME="$tmp/home" "$@"
}
as_claude() {
  env -u CODEX_THREAD_ID -u CODEX_SANDBOX -u AGENT_TOOLS_OPENCODE CLAUDECODE=1 HOME="$tmp/home" "$@"
}
as_codex() {
  env -u CLAUDECODE -u AGENT_TOOLS_OPENCODE CODEX_THREAD_ID=test-thread HOME="$tmp/home" "$@"
}
as_opencode() {
  env -u CLAUDECODE -u CODEX_THREAD_ID -u CODEX_SANDBOX AGENT_TOOLS_OPENCODE=1 HOME="$tmp/home" "$@"
}
mkdir -p "$tmp/home"

# secret 形 fixture (実行時連結。literal を置かない)
gh_token=$(printf 'ghp'; printf '_'; printf 'aaaaaaaaaabbbbbbbbbbccccccccccdddddd')

# ---- Ruby unit checks: 純粋ロジック ------------------------------------------
as_human ruby -r"$script_dir/lib/check_helper" - "$pubsafe_src" "$trailer_src" "$identity_src" "$gh_token" <<'RUBY'
require "stringio"
require ARGV[0]
require ARGV[1]
require ARGV[2]
gh_token = ARGV[3]

# 負例ケースの想定内診断 (warn) で test 出力を汚さない。check_helper の FAIL は
# capture の外で出るよう、判定呼び出しだけを包む。
def quiet
  orig = $stderr
  $stderr = StringIO.new
  yield
ensure
  $stderr = orig
end

# 診断の文言を確かめるときは、判定の戻り値ではなく stderr の中身を返す。
def capture_stderr
  orig = $stderr
  $stderr = StringIO.new
  yield
  $stderr.string
ensure
  $stderr = orig
end

# public-safety: scan_line
def hits(content, extra: [], home: nil)
  PublicSafetyGate.scan_line(content, extra, home).map { |name, _| name }
end

check("token 形を検出", hits("x = '#{gh_token}'").include?("github-token"))
check("aws key を検出", hits("key: " + "AKIA" + "IOSFODNN7EXAMPLE").include?("aws-access-key"))
check("private key block を検出",
      hits("-----BEGIN " + "RSA PRIVATE KEY-----").include?("private-key-block"))
check("平文は検出しない", hits("plain text line").empty?)
# #430 の 1: PGP の armor と OpenAI の他の接頭辞・旧形式 (fixture は実行時連結)
check("PGP の armor を検出",
      hits("-----BEGIN " + "PGP PRIVATE KEY BLOCK-----").include?("private-key-block"))
check("OpenAI の service account key を検出",
      hits("k = " + "sk-svcacct-" + "a" * 24).include?("openai-key"))
check("OpenAI の admin key を検出",
      hits("k = " + "sk-admin-" + "b" * 24).include?("openai-key"))
check("OpenAI の旧形式 (sk- + 48 文字) を検出",
      hits("k = " + "sk-" + "c" * 48).include?("openai-key-legacy"))
check("sk- の短い値は検出しない",
      hits("k = " + "sk-" + "d" * 10).empty?)
# #1032: 既知の形式の前後の境界。値は実行時に組み、そのままの形で file に残さない。
# [検出名, 接頭辞, 続く文字, 長さ, 長さが決まっているか]
forms = [
  *%w[ghp gho ghu ghs ghr].map { |kind| ["github-token", "#{kind}_", "a1B2", 36, true] },
  ["github-token", "github" + "_pat_", "a1_B", 22, false],
  ["aws-access-key", "AK" + "IA", "A1B2", 16, true],
  *%w[b a p r s].map { |kind| ["slack-token", "xox#{kind}-", "a1-B", 10, false] },
  ["anthropic-key", "sk-" + "ant-", "a1_B", 20, false],
  *%w[proj svcacct admin].map { |kind| ["openai-key", "sk-#{kind}-", "a1_B", 20, false] },
  ["openai-key-legacy", "sk" + "-", "a1B2", 48, true],
  *%w[live test].map { |kind| ["stripe-key", "sk_#{kind}_", "a1B2", 16, false] },
]
check("境界の表が、接頭辞のある検出名をすべて持つ",
      forms.map(&:first).uniq.sort == (PublicSafetyGate::DEFINITE_PATTERNS.keys - ["private-key-block"]).sort)
around = ["", " ", "\t", "\"", "'", "=", "/", "-", "_", "。", "、", "「", "」", "(", ")", "あ", "ン", "ー", "漢", "é", "Ａ", "０"]
forms.each do |name, prefix, chars, size, fixed|
  value = ->(n) { prefix + (chars * n)[0, n] }
  token = value.call(size)
  missed = around.product(around).reject { |before, after| hits("#{before}#{token}#{after}").include?(name) }
  check("#{prefix} の値を、前後の文字によらず検出 (#1032): #{missed.first(5)}", missed.empty?)
  check("#{prefix} の値を、日本語の文の途中で検出 (#1032)", hits("設定に#{token}を書いた。").include?(name))
  # 英数字の列の途中にある同じ並びと、短い値は検出しない。
  %w[x Z 9].each { |c| check("#{prefix} の前に #{c} が続く列は検出しない (#1032)", !hits("#{c}#{token}").include?(name)) }
  check("#{prefix} の短い値は検出しない (#1032)", around.none? { |c| hits("あ#{value.call(size - 1)}#{c == '-' || c == '_' ? '' : c}").include?(name) })
  # 長さの決まった形式は長すぎる列を外し、下限だけの形式は長い値も検出する。
  [1, 40].each do |extra|
    check("#{prefix} の #{extra} 文字長い値 (#1032)", hits("あ#{value.call(size + extra)}い").include?(name) == !fixed)
  end
end
check("regex source 自身は検出しない (self-hosting)",
      hits("/\\bAKIA[0-9A-Z]{16}\\b/").empty?)
check("allow pragma で skip",
      hits("x = '#{gh_token}' # public-safety: allow").empty?)
check("home path literal を検出",
      hits("path: /Users/ghost-user/src", home: "/Users/ghost-user").include?("home-path"))
check("他人の /Users は検出しない",
      hits("path: /Users/someone-else/src", home: "/Users/ghost-user").empty?)
check("credential 代入は suspicious",
      PublicSafetyGate.scan_line("password = 'hunter2secret'", [], nil)
        .any? { |name, sev| name == "credential-assignment" && sev == :suspicious })
check("local pattern を definite で検出",
      PublicSafetyGate.scan_line("see internal-tool-x", [["local-pattern:1", /internal-tool-x/]], nil)
        .any? { |name, sev| name == "local-pattern:1" && sev == :definite })

# public-safety: scan_diff (file / line の帰属)
diff = <<~DIFF
  diff --git a/a.txt b/a.txt
  index 000..111 100644
  --- a/a.txt
  +++ b/a.txt
  @@ -0,0 +1,3 @@
  +clean line
  +x = '#{gh_token}'
  +tail line
DIFF
f = PublicSafetyGate.scan_diff(diff, [], nil)
check("scan_diff が file:line を帰属", f.size == 1 && f[0].file == "a.txt" && f[0].line == 2)
check("削除行は見ない",
      PublicSafetyGate.scan_diff("--- a/a.txt\n+++ b/a.txt\n@@ -1,1 +1,1 @@\n-x = '#{gh_token}'\n+clean\n", [], nil).empty?)

# H206-01 回帰: 追加行の内容が "++ " で始まっても header と誤認せず後続を取り逃さない
tricky = <<~DIFF
  diff --git a/a.txt b/a.txt
  --- a/a.txt
  +++ b/a.txt
  @@ -0,0 +1,3 @@
  +clean line
  +++ b/looks-like-header
  +x = '#{gh_token}'
DIFF
tf = PublicSafetyGate.scan_diff(tricky, [], nil)
check("hunk 内の '+++' 行で file を失わない (H206-01)",
      tf.size == 1 && tf[0].file == "a.txt" && tf[0].line == 3)

# should 回帰: quoted path の C-style escape を復号する
quoted = "diff --git \"a/ta\\tb.txt\" \"b/ta\\tb.txt\"\n--- \"a/ta\\tb.txt\"\n+++ \"b/ta\\tb.txt\"\n@@ -0,0 +1,1 @@\n+x = '#{gh_token}'\n"
qf = PublicSafetyGate.scan_diff(quoted, [], nil)
check("quoted path を復号して帰属 (tab)", qf.size == 1 && qf[0].file == "ta\tb.txt")

# local-only file 判定
check("*.local.md を検出",
      PublicSafetyGate.staged_local_only_files(["notes/x.local.md", "ok.md"]) == ["notes/x.local.md"])
check("*.local を検出",
      PublicSafetyGate.staged_local_only_files(["conf/app.local"]) == ["conf/app.local"])
# #253: packet dir は root でも nested でも local-only。名前が似ているだけの file は対象外
check(".agent-packets/ 配下を検出 (root / nested)",
      PublicSafetyGate.staged_local_only_files(
        [".agent-packets/253.md", "sub/.agent-packets/1.md", "docs/agent-packets.md", "agent-packets/x.md"]
      ) == [".agent-packets/253.md", "sub/.agent-packets/1.md"])

# #682: session の記録も root / nested の両方を拒否し、似た名前は除く。
check(".agent-session-progress/ 配下を検出 (root / nested)",
      PublicSafetyGate.staged_local_only_files(
        [".agent-session-progress/codex-s.json", "sub/.agent-session-progress/claude-code-s.json",
         "docs/session-progress.md", "agent-session-progress/x.json", ".agent-session-progress-other/x.json"]
      ) == [".agent-session-progress/codex-s.json", "sub/.agent-session-progress/claude-code-s.json"])

# #253: stdin mode の scan_text (行番号の帰属 / allow pragma / home / local pattern)
st = PublicSafetyGate.scan_text("clean\nx = '#{gh_token}'\nsee /Users/ghost-user/x\n",
                                [], "/Users/ghost-user")
check("scan_text が stdin:line を帰属",
      st.map { |f| [f.file, f.line, f.name] } == [["stdin", 2, "github-token"], ["stdin", 3, "home-path"]])
check("scan_text の既定は allow pragma を尊重 (commit-msg mode)",
      PublicSafetyGate.scan_text("x = '#{gh_token}' # public-safety: allow\n", [], nil).empty?)
# #1009: stdin mode は allow pragma を効かせない。印の行も他の行と同じく検査し、行番号も変えない
check("allow_pragma: false では印のある行も検出 (行番号つき)",
      PublicSafetyGate.scan_text("public-safety: allow\nx = '#{gh_token}' # public-safety: allow\n", [], nil, allow_pragma: false)
        .map { |f| [f.line, f.name] } == [[2, "github-token"]])
check("allow_pragma: false で印だけの行は finding なし",
      PublicSafetyGate.scan_text("see public-safety: allow\n", [], nil, allow_pragma: false).empty?)
check("allow_pragma: false でも local pattern と home を検出",
      PublicSafetyGate.scan_text("internal-tool-x /Users/ghost-user/a # public-safety: allow\n", [["local-pattern:1", /internal-tool-x/]],
                                 "/Users/ghost-user", allow_pragma: false).map(&:name) == ["local-pattern:1", "home-path"])
check("scan_text が local pattern を definite で検出",
      PublicSafetyGate.scan_text("see internal-tool-x\n", [["local-pattern:1", /internal-tool-x/]], nil)
        .map { |f| [f.line, f.name, f.severity] } == [[1, "local-pattern:1", :definite]])
check("scan_text の空入力は finding なし", PublicSafetyGate.scan_text("", [], nil).empty?)

# trailer: message_lines (comment / scissors 除去)
lines = AiTrailerGate.message_lines("subject\n# comment\nCo-Authored-By: Claude X <noreply@anthropic.com>\n# ------------------------ >8 ------------------------\nCo-Authored-By: Codex <bot@no-reply.example>\n")
check("comment 行を除く", !lines.include?("# comment"))
check("scissors 以降を除く", lines.none? { |l| l.include?("Codex") })

# trailer: judge
def msg(*trailers)
  ["subject", ""] + trailers
end
claude_tr = "Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>"
codex_tr = "Co-Authored-By: Codex <codex@no-reply.example.com>"
human_tr = "Co-Authored-By: Alice <alice@example.com>"
bad_email = "Co-Authored-By: Claude Fable 5 <claude@example.com>"

check("人間 (marker なし) は無言 pass", quiet { AiTrailerGate.judge([], msg()) } == 0)
check("claude: トレーラ欠落は fail", quiet { AiTrailerGate.judge([:claude], msg()) } == 1)
check("claude: 正しいトレーラで pass", quiet { AiTrailerGate.judge([:claude], msg(claude_tr)) } == 0)
check("claude: 非 no-reply email は fail", quiet { AiTrailerGate.judge([:claude], msg(bad_email)) } == 1)
check("claude: Codex トレーラのみは fail", quiet { AiTrailerGate.judge([:claude], msg(codex_tr)) } == 1)
check("codex: 正しいトレーラで pass", quiet { AiTrailerGate.judge([:codex], msg(codex_tr)) } == 0)
check("混在は fail-closed", quiet { AiTrailerGate.judge([:claude], msg(claude_tr, codex_tr)) } == 1)
check("nested (両 marker): どちらかで pass",
      quiet { AiTrailerGate.judge([:claude, :codex], msg(codex_tr)) } == 0)
check("nested: トレーラなしは fail", quiet { AiTrailerGate.judge([:claude, :codex], msg()) } == 1)
check("人間 co-author は AI トレーラに数えない", quiet { AiTrailerGate.judge([:claude], msg(human_tr)) } == 1)
check("人間 co-author 併記は妨げない",
      quiet { AiTrailerGate.judge([:claude], msg(claude_tr, human_tr)) } == 0)
# H206-02 回帰: 本文中 (末尾 trailer block 外) のトレーラ行は数えない
check("本文中のトレーラ行では pass しない (H206-02)",
      quiet { AiTrailerGate.judge([:claude], ["subject", "", claude_tr, "", "more prose"]) } == 1)
check("trailer_block は末尾段落のみ返す",
      AiTrailerGate.trailer_block(["subject", "", "body", "", claude_tr, human_tr]) == [claude_tr, human_tr])
# H206-02 R2 回帰: 末尾段落に散文が混在すると git は trailer と認めない → gate も認めない
check("散文混在の末尾段落では pass しない (H206-02 R2)",
      quiet { AiTrailerGate.judge([:claude], ["subject", "", claude_tr, "more prose"]) } == 1)
check("散文混在段落は trailer_block にならない",
      AiTrailerGate.trailer_block(["subject", "", claude_tr, "more prose"]) == [])

# OpenCode (#295 PR 3a): name は「OpenCode (<provider>/<model>)」、email は no-reply。
oc_email = "noreply@opencode.invalid"
oc = ->(name, email = oc_email) { "Co-Authored-By: #{name} <#{email}>" }
[
  ["anthropic", "OpenCode (anthropic/claude-sonnet-4-5)"],
  ["model に / を含む", "OpenCode (openrouter/anthropic/claude-sonnet-4.5)"],
  ["M12 の実物", "OpenCode (opencode-go/kimi-k3)"],
  ["mock (claude 系)", "OpenCode (probe/claude-probe)"],
  ["mock (gpt 系)", "OpenCode (probe/gpt-5-probe)"],
  ["provider に大文字", "OpenCode (MyCustom-Provider/model-1)"],
].each do |label, name|
  check("opencode: #{label} で pass", quiet { AiTrailerGate.judge([:opencode], msg(oc.call(name))) } == 0)
end
check("opencode: 人間 co-author 併記は妨げない",
      quiet { AiTrailerGate.judge([:opencode], msg(oc.call("OpenCode (opencode-go/kimi-k3)"), human_tr)) } == 0)
check("opencode: トレーラ欠落は fail", quiet { AiTrailerGate.judge([:opencode], msg()) } == 1)
["OpenCode", "OpenCode (anthropic)", "OpenCode ()", "OpenCode (/model)", "OpenCodeX (a/b)"].each do |name|
  check("opencode: 形が不正な #{name.inspect} は fail", quiet { AiTrailerGate.judge([:opencode], msg(oc.call(name))) } == 1)
end
check("opencode: 非 no-reply email は fail",
      quiet { AiTrailerGate.judge([:opencode], msg(oc.call("OpenCode (a/b)", "bot@example.com"))) } == 1)
check("opencode: Claude トレーラだけは fail", quiet { AiTrailerGate.judge([:opencode], msg(claude_tr)) } == 1)
check("opencode: Claude との併記は混在で fail",
      quiet { AiTrailerGate.judge([:opencode], msg(oc.call("OpenCode (a/b)"), claude_tr)) } == 1)
check("opencode: 形が不正でも混在の検出にかかる",
      quiet { AiTrailerGate.judge([:claude], msg(claude_tr, oc.call("OpenCode"))) } == 1)
check("opencode: 1 commit に model の異なる 2 本は fail",
      quiet { AiTrailerGate.judge([:opencode], msg(oc.call("OpenCode (anthropic/claude-a)"), oc.call("OpenCode (anthropic/claude-b)"))) } == 1)
check("opencode: 同じ model の 2 本は pass",
      quiet { AiTrailerGate.judge([:opencode], msg(oc.call("OpenCode (a/b)"), oc.call("OpenCode (a/b)"))) } == 0)
check("claude: OpenCode トレーラだけは fail", quiet { AiTrailerGate.judge([:claude], msg(oc.call("OpenCode (a/b)"))) } == 1)
check("nested [:claude, :opencode]: OpenCode トレーラで pass",
      quiet { AiTrailerGate.judge([:claude, :opencode], msg(oc.call("OpenCode (a/b)"))) } == 0)
check("nested [:claude, :opencode]: Codex トレーラは fail (env に無い agent)",
      quiet { AiTrailerGate.judge([:claude, :opencode], msg(codex_tr)) } == 1)
missing_oc = capture_stderr { AiTrailerGate.judge([:opencode], msg()) }
check("opencode: 欠落の文言に OpenCode の例が出る", missing_oc.include?("OpenCode (<provider>/<model>)"))
check("opencode: 例の email は no-reply", missing_oc.include?(oc_email))
mixed_oc = capture_stderr { AiTrailerGate.judge([:opencode], msg(oc.call("OpenCode (a/b)"), claude_tr)) }
check("混在の文言は 3 種類に一般化 (名前を出す)", mixed_oc.include?("Claude と OpenCode"))

# env marker の解釈
check("CLAUDECODE で claude", AiTrailerGate.agents_from_env({ "CLAUDECODE" => "1" }) == [:claude])
check("CODEX_THREAD_ID で codex",
      AiTrailerGate.agents_from_env({ "CODEX_THREAD_ID" => "t" }) == [:codex])
check("両方で nested", AiTrailerGate.agents_from_env({ "CLAUDECODE" => "1", "CODEX_SANDBOX" => "x" }) == [:claude, :codex])
check("空値は marker にしない", AiTrailerGate.agents_from_env({ "CLAUDECODE" => "" }) == [])
check("AGENT_TOOLS_OPENCODE で opencode", AiTrailerGate.agents_from_env({ "AGENT_TOOLS_OPENCODE" => "1" }) == [:opencode])
check("OpenCode の目印も空値は marker にしない", AiTrailerGate.agents_from_env({ "AGENT_TOOLS_OPENCODE" => "" }) == [])
check("CLAUDECODE と併存で nested (既存の順の後ろ)",
      AiTrailerGate.agents_from_env({ "CLAUDECODE" => "1", "AGENT_TOOLS_OPENCODE" => "1" }) == [:claude, :opencode])
check("CLAUDECODE が空文字なら opencode だけ",
      AiTrailerGate.agents_from_env({ "CLAUDECODE" => "", "AGENT_TOOLS_OPENCODE" => "1" }) == [:opencode])

# git-identity: parse / findings / judge (#281)。値は診断に出ないことも見る。
full = GitIdentityGate.parse("CANARY-NAME <canary@example.com> 1700000000 +0900")
check("ident 行を name / email に分解", full == { name: "CANARY-NAME", email: "canary@example.com" })
partial = GitIdentityGate.parse("CANARY-NAME <> 1700000000 +0900")
check("空 email の ident 行も形として受ける", partial == { name: "CANARY-NAME", email: "" })
check("形が合わなければ nil", GitIdentityGate.parse("fatal: something").nil?)
check("完全なら finding なし",
      GitIdentityGate.findings({ "AUTHOR" => full, "COMMITTER" => full }).empty?)
check("空 email は author / committer 別に key 名で報告",
      GitIdentityGate.findings({ "AUTHOR" => partial, "COMMITTER" => full }) == ["author email is empty"])
check("解決不能 (nil) は unresolved として報告",
      GitIdentityGate.findings({ "AUTHOR" => nil, "COMMITTER" => full }) ==
        ["author identity could not be resolved by git (name or email missing)"])
check("空白だけの name も空扱い",
      GitIdentityGate.findings({ "AUTHOR" => { name: "  ", email: "a@b" }, "COMMITTER" => full }) == ["author name is empty"])
check("judge: 完全なら 0", quiet { GitIdentityGate.judge({ "AUTHOR" => full, "COMMITTER" => full }) } == 0)
check("judge: partial なら 1", quiet { GitIdentityGate.judge({ "AUTHOR" => partial, "COMMITTER" => partial }) } == 1)
diag = StringIO.new
orig = $stderr
$stderr = diag
GitIdentityGate.judge({ "AUTHOR" => partial, "COMMITTER" => partial })
$stderr = orig
check("judge の診断に identity の値が出ない", !diag.string.include?("CANARY-NAME"))
check("judge の診断に key 名は出る", diag.string.include?("author email is empty"))

exit(@failed.zero? ? 0 : 1)
RUBY

# ---- integration: public-safety-gate を staged diff で -----------------------
repo="$tmp/repo1"
git init -q "$repo"

echo "hello" > "$repo/ok.txt"
(cd "$repo" && git add ok.txt)
(cd "$repo" && as_human ruby "$pubsafe_src") || fail "clean staged diff should pass (unborn HEAD)"

printf 'token = "%s"\n' "$gh_token" > "$repo/leak.txt"
(cd "$repo" && git add leak.txt)
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "staged token should block (rc=$rc)"
echo "$out" | grep -q "leak.txt:1" || fail "finding should name file:line: $out"
echo "$out" | grep -q "github-token" || fail "finding should name pattern: $out"
echo "$out" | grep -q "$gh_token" && fail "finding must not echo the secret value"
echo "$out" | grep -q "を書いて" || fail "pre-commit hint should still offer the pragma (#1009): $out"
(cd "$repo" && git rm -q --cached leak.txt && rm leak.txt)
# #1009: pre-commit mode は今のまま allow pragma を効かせる (人が commit の前に見る行の escape)
printf 'token = "%s" # public-safety: allow\n' "$gh_token" > "$repo/leak.txt"
(cd "$repo" && git add leak.txt)
(cd "$repo" && as_human ruby "$pubsafe_src" >/dev/null 2>&1) || fail "pre-commit: allow pragma should still exempt the line"
(cd "$repo" && git rm -q --cached leak.txt && rm leak.txt)

# #414: binary とみなす file (`-diff` 属性 / NUL を含む内容) と textconv を設定した file も、元の中身の追加行を見る。
# textconv の変換 command は起動しない (起動されたら印の file を作る driver で確かめる)。
printf '#!/bin/sh\n: > %s\ntr a-z A-Z < "$1"\n' "$(shq "$tmp/textconv-ran")" > "$tmp/textconv-probe"
chmod +x "$tmp/textconv-probe"
printf '*.lock -diff\n*.tc diff=probe\n' > "$repo/.gitattributes"
(cd "$repo" && git config diff.probe.textconv "$(shq "$tmp/textconv-probe")" && git add .gitattributes)
printf 'x = "%s"\n' "$gh_token" > "$repo/pkg.lock"
printf 'x\000 = "%s"\n' "$gh_token" > "$repo/blob.bin"
printf 'x = "%s"\n' "$gh_token" > "$repo/conv.tc"
for f in pkg.lock blob.bin conv.tc; do
  (cd "$repo" && git add "$f")
  set +e
  out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "#414: a token in $f should block (binary / textconv content must be scanned, rc=$rc): $out"
  echo "$out" | grep -q "$f:1: \[github-token\]" || fail "#414: the finding should name $f: $out"
  (cd "$repo" && git rm -q --cached "$f")
done
[ ! -e "$tmp/textconv-ran" ] || fail "#414: the gate must not run the textconv command"
(cd "$repo" && git rm -q --cached .gitattributes && git config --unset diff.probe.textconv)
rm -f "$repo/pkg.lock" "$repo/blob.bin" "$repo/conv.tc" "$repo/.gitattributes"

# local-only file の forced add
echo "private note" > "$repo/x.local.md"
(cd "$repo" && git add -f x.local.md)
set +e
(cd "$repo" && as_human ruby "$pubsafe_src" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "*.local.md staged add should block (rc=$rc)"
(cd "$repo" && git rm -q --cached x.local.md && rm x.local.md)

# H206-06 回帰: 既存 tracked file の rename でも local-only 検査にかかる
(cd "$repo" && as_human git commit -qm "seed for rename")
(cd "$repo" && git mv ok.txt renamed.local && git add -A)
set +e
(cd "$repo" && as_human ruby "$pubsafe_src" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "rename onto *.local should block (rc=$rc, H206-06)"
(cd "$repo" && git mv renamed.local ok.txt)

# local pattern file (HOME 配下) / invalid regex は exit 2
mkdir -p "$tmp/home/.config/agent-tools"
echo "secret-project-zeta" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
echo "mentions secret-project-zeta here" > "$repo/doc.md"
(cd "$repo" && git add doc.md)
set +e
(cd "$repo" && as_human ruby "$pubsafe_src" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "local pattern should block (rc=$rc)"
echo "([" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "invalid local pattern regex should be a loud config error (rc=$rc)"
# H206-03 回帰: 診断に regex 本文を含めない (private パターン置き場のため)
case "$out" in
  *"(["*) fail "invalid-regex diagnostic must not echo the pattern body: $out" ;;
esac
echo "$out" | grep -q "public-safety-patterns.local:1" || fail "diagnostic should carry file:line: $out"
rm "$tmp/home/.config/agent-tools/public-safety-patterns.local"
(cd "$repo" && git rm -q --cached doc.md && rm doc.md)

# suspicious は警告のみで pass
printf 'password = "hunter2secret"\n' > "$repo/warn.txt"
(cd "$repo" && git add warn.txt)
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "suspicious finding should not block (rc=$rc)"
echo "$out" | grep -q "credential-assignment" || fail "suspicious finding should warn: $out"
(cd "$repo" && git rm -q --cached warn.txt && rm warn.txt)

# #253: .agent-packets/ 配下の staged 追加は local-only として block。gitignore 未設定の repo で
# `git add -A` に拾われる場面 (global gitignore が第一防衛、gate は fail-safe) を再現する。
mkdir -p "$repo/.agent-packets"
printf -- '---\nissue: 1\n---\nclean packet body\n' > "$repo/.agent-packets/1.md"
(cd "$repo" && git add -A)
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail ".agent-packets/ staged add should block (rc=$rc)"
echo "$out" | grep -q "\.agent-packets/1\.md:0: \[local-only-file\]" || \
  fail "packet finding should name path and class: $out"
(cd "$repo" && git rm -rq --cached .agent-packets && rm -r .agent-packets)

# #682: 記録の本文が安全でも staged path の規則で拒否する。
mkdir -p "$repo/.agent-session-progress" "$repo/sub/.agent-session-progress"
printf '{}\n' > "$repo/.agent-session-progress/codex-s.json"
printf '{}\n' > "$repo/sub/.agent-session-progress/claude-code-s.json"
(cd "$repo" && git add -f .agent-session-progress sub/.agent-session-progress)
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "session progress staged add should block (rc=$rc)"
echo "$out" | grep -q '\.agent-session-progress/codex-s.json:0: \[local-only-file\]' || fail "root progress finding missing"
echo "$out" | grep -q 'sub/\.agent-session-progress/claude-code-s.json:0: \[local-only-file\]' || fail "nested progress finding missing"
(cd "$repo" && git rm -rq --cached .agent-session-progress sub/.agent-session-progress && rm -r .agent-session-progress sub/.agent-session-progress)

# ---- #845: NUL 区切りの path 検査 ---------------------------------------------
mkdir -p "$tmp/nogit"
as_human ruby -r"$script_dir/lib/check_helper" - "$pubsafe_src" "$tmp/nogit" <<'RUBY'
require "open3"
require "rbconfig"

gate, outside_git = ARGV
def paths(gate, dir, input, *args)
  Open3.capture3(RbConfig.ruby, gate, "--paths", *args, stdin_data: input, chdir: dir)
end

[["notes.local", 1], ["docs/a.local.md", 1],
 ["README.md\0docs/local.md\0a.locale\0agent-packets/x", 0], ["", 0],
 ["a\nb.local", 1], ["\xff.local".b, 1], ["ghp_" + "a" * 36, 0]].each do |input, expected|
  out, err, status = paths(gate, outside_git, input + (input.empty? ? "" : "\0"))
  check("path mode の結果 #{input.inspect}", status.exitstatus == expected)
  check("path mode の stdout は空 #{input.inspect}", out.empty?)
  check("path mode の予期しない例外なし #{input.inspect}", !err.include?("unexpected error"))
end
out, err, status = paths(gate, outside_git, ".agent-packets/1.md\0sub/.agent-session-progress/s.json\0")
check("2 path とも拒否", status.exitstatus == 1 && err.scan(/blocked:.*\[local-only-file\]/).size == 2)
newline_err = paths(gate, outside_git, "a\nb.local\0")[1]
check("改行 path を 1 件として報告", newline_err.scan(/\[local-only-file\]/).size == 1 &&
      newline_err.include?("blocked: a\nb.local:0"))
check("非 UTF-8 path を拒否", paths(gate, outside_git, "\xff.local\0".b)[1].include?("local-only-file"))
check("名前の規則は一つ", File.read(gate).scan(/LOCAL_ONLY_FILE\s*=/).size == 1)
[["extra"], ["--stdin"], ["--commit-msg", "x"]].each do |args|
  _out, err, status = paths(gate, outside_git, "", *args)
  check("path mode の余分な引数を拒否 #{args.inspect}", status.exitstatus == 2 && err.include?("usage:") && err.include?("--paths"))
end
exit(@failed.zero? ? 0 : 1)
RUBY

# ---- #253 / #413: stdin mode (公開する text を公開の前に通す検査口) ------------------
# git を要らない: repo 外の空 dir から走らせる。
mkdir -p "$tmp/nogit"
printf 'clean line\n' | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin) || \
  fail "stdin mode: clean text should pass outside a git repo"

set +e
out=$(printf 'clean\ntoken = "%s"\n' "$gh_token" | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin 2>&1))
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "stdin mode: token should block (rc=$rc)"
echo "$out" | grep -q "stdin:2: \[github-token\]" || fail "stdin finding should carry stdin:line: $out"
echo "$out" | grep -q "$gh_token" && fail "stdin mode must not echo the secret value"
echo "$out" | grep -q "再実行" || fail "stdin mode hint should say re-run, not re-commit: $out"

# #1032: 日本語の文の途中にある値を、入口ごとに止める (stdin / commit message / staged diff)
set +e
out=$(printf 'clean\n設定に%sを書いた。\n' "$gh_token" | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin 2>&1))
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "stdin mode: a token inside Japanese text should block (rc=$rc)"
echo "$out" | grep -q "stdin:2: \[github-token\]" || fail "stdin mode: Japanese line should carry stdin:line: $out"
echo "$out" | grep -q "$gh_token" && fail "stdin mode must not echo the secret value in Japanese text"
printf '題名\n\n設定に%sを書いた。\n' "$gh_token" > "$tmp/ja-message"
set +e
(cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$tmp/ja-message" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "commit-msg mode: a token inside Japanese text should block (rc=$rc)"
printf '設定に%sを書いた。\n' "$gh_token" > "$repo/ja.txt"
(cd "$repo" && git add ja.txt)
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "pre-commit mode: a token inside Japanese text should block (rc=$rc)"
echo "$out" | grep -q "ja.txt:1: \[github-token\]" || fail "pre-commit mode: Japanese line should name file:line: $out"
(cd "$repo" && git rm -q --cached ja.txt && rm ja.txt)

# #1009: stdin mode では allow pragma が効かない。印と token が同じ行なら止め、案内は印を勧めない
set +e
out=$(printf 'clean\nx = "%s" # public-safety: allow\n' "$gh_token" | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin 2>&1))
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "stdin mode: allow pragma must not exempt a token (rc=$rc)"
echo "$out" | grep -q "stdin:2: \[github-token\]" || fail "stdin mode: pragma line should carry stdin:line: $out"
echo "$out" | grep -q "$gh_token" && fail "stdin mode must not echo the secret value on a pragma line"
echo "$out" | grep -q "を書いて" && fail "stdin mode hint must not suggest the pragma: $out"
echo "$out" | grep -q "public-safety: allow\` は効きません" || fail "stdin mode hint should say the pragma does not apply: $out"
set +e
out=$(printf 'see public-safety: allow here\n' | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin 2>&1))
rc=$?
set -e
[ "$rc" -eq 0 ] && [ -z "$out" ] || fail "stdin mode: a pragma-only line should pass quietly (rc=$rc): $out"
set +e
out=$(printf 'password = "%s" # public-safety: allow\n' hunter2secret | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin 2>&1))
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "stdin mode: suspicious on a pragma line should not block (rc=$rc)"
echo "$out" | grep -q "^public-safety-gate: warning: stdin:1: \[credential-assignment\]" || fail "stdin mode: suspicious on a pragma line should warn: $out"

# local pattern file は stdin でも効く / 壊れていれば exit 2
echo "secret-project-zeta" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
set +e
printf 'mentions secret-project-zeta\n' | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "stdin mode: local pattern should block (rc=$rc)"
echo "([" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
set +e
printf 'anything\n' | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "stdin mode: invalid local pattern regex should be exit 2 (rc=$rc)"
rm "$tmp/home/.config/agent-tools/public-safety-patterns.local"

# suspicious は stdin でも警告のみ
set +e
out=$(printf 'password = "hunter2secret"\n' | (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --stdin 2>&1))
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "stdin mode: suspicious should not block (rc=$rc)"
echo "$out" | grep -q "credential-assignment" || fail "stdin mode: suspicious should warn: $out"

# 未知の引数は黙って staged mode に倒さず usage + exit 2 (staged に secret が無くても 2)
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" --bogus 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "unknown argument should be usage error (rc=$rc)"
echo "$out" | grep -q "^usage:" || fail "unknown argument should print usage: $out"
set +e
(cd "$repo" && as_human ruby "$pubsafe_src" --stdin --bogus </dev/null >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "--stdin with extra argument should be usage error (rc=$rc)"
# 壊れた local pattern file があっても、未知引数は usage で止まる (argv 判定が pattern 読み込みより先)
echo "([" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
set +e
out=$(cd "$repo" && as_human ruby "$pubsafe_src" --bogus 2>&1)
rc=$?
set -e
rm "$tmp/home/.config/agent-tools/public-safety-patterns.local"
[ "$rc" -eq 2 ] || fail "unknown argument with broken local pattern should still be exit 2 (rc=$rc)"
echo "$out" | grep -q "^usage:" || fail "unknown argument should print usage even with broken local pattern: $out"

# ---- #1046: Ruby の警告を止める設定 (-W0) でも、診断の行と exit は変わらない -------------
# mode ごとに、RUBYOPT に -W0 を足した起動と足さない起動の、stdout・stderr・exit を比べる。比べる前に、足さない起動が期待した
# 接頭辞の行を出していることを見る (両方とも空、を一致と読まない)。
w0_case() { # $1=名前 $2=期待する exit $3=stderr の行の接頭辞 $4=cwd $5=stdin の file、残り=gate の引数
  w0_name=$1 w0_rc=$2 w0_mark=$3 w0_cwd=$4 w0_in=$5
  shift 5
  for w0_opt in "" "-W0"; do
    set +e
    (cd "$w0_cwd" && as_human env RUBYOPT="${RUBYOPT-} $w0_opt" ruby "$pubsafe_src" "$@" < "$w0_in" \
      > "$tmp/w0.out$w0_opt" 2> "$tmp/w0.err$w0_opt")
    rc=$?
    set -e
    [ "$rc" -eq "$w0_rc" ] || fail "-W0 $w0_name ($w0_opt): exit $rc, expected $w0_rc: $(cat "$tmp/w0.err$w0_opt")"
  done
  grep -q "^$w0_mark" "$tmp/w0.err" || fail "-W0 $w0_name: fixture should print a line starting with $w0_mark: $(cat "$tmp/w0.err")"
  cmp -s "$tmp/w0.err" "$tmp/w0.err-W0" || fail "-W0 $w0_name: stderr should not change: $(cat "$tmp/w0.err-W0")"
  cmp -s "$tmp/w0.out" "$tmp/w0.out-W0" || fail "-W0 $w0_name: stdout should not change"
}
printf 'password = "%s"\n' hunter2secret > "$tmp/w0.warned"
printf 'x = "%s"\n' "$gh_token" > "$tmp/w0.token"
printf '.agent-packets/1.md\0' > "$tmp/w0.path"
w0_case "stdin mode の警告" 0 "public-safety-gate: warning: stdin:1: " "$tmp/nogit" "$tmp/w0.warned" --stdin
w0_case "stdin mode の停止" 1 "public-safety-gate: blocked: stdin:1: " "$tmp/nogit" "$tmp/w0.token" --stdin
w0_case "commit-msg mode の警告" 0 "public-safety-gate: warning: commit-msg:1: " "$tmp/nogit" /dev/null --commit-msg "$tmp/w0.warned"
w0_case "path mode の停止" 1 "public-safety-gate: blocked: " "$tmp/nogit" "$tmp/w0.path" --paths
w0_case "未知の引数" 2 "usage: " "$tmp/nogit" /dev/null --bogus
w0_case "git の外の pre-commit mode" 2 "public-safety-gate: error: " "$tmp/nogit" /dev/null
cp "$tmp/w0.warned" "$repo/w0.txt"
(cd "$repo" && git add w0.txt)
w0_case "pre-commit mode の警告" 0 "public-safety-gate: warning: w0.txt:1: " "$repo" /dev/null
(cd "$repo" && git rm -q --cached w0.txt && rm w0.txt)

# ---- #413: commit-msg mode (commit message の本文の検査口) ---------------------------
# message の file 全体を見る。comment 行や scissors 行より後も除かない (cleanup の mode によっては commit に残るため)。
msgf="$tmp/commit-msg.txt"
printf 'subject\n\nbody line\n' > "$msgf"
(cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$msgf") || fail "commit-msg mode: clean message should pass"
printf 'subject\n\nsee x = "%s"\n' "$gh_token" > "$msgf"
set +e
out=$(cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$msgf" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "commit-msg mode: token in the body should block (rc=$rc)"
echo "$out" | grep -q "commit-msg:3: \[github-token\]" || fail "commit-msg finding should carry commit-msg:line: $out"
echo "$out" | grep -q "$gh_token" && fail "commit-msg mode must not echo the secret value"
echo "$out" | grep -q "commit message を直して" || fail "commit-msg mode hint should mention the commit message: $out"
echo "$out" | grep -q "を書いて" || fail "commit-msg mode hint should still offer the pragma (#1009): $out"
# #1009: commit-msg mode は今のまま allow pragma を効かせる (人が commit の前に見る行の escape)
printf 'subject\n\nsee x = "%s" # public-safety: allow\n' "$gh_token" > "$msgf"
(cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$msgf" >/dev/null 2>&1) || \
  fail "commit-msg mode: allow pragma should still exempt the line"
# local pattern (私物の語) も block する。comment 行、scissors に似た行、正規の scissors 行より後も見る
echo "secret-project-zeta" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
printf 'subject\n\nabout secret-project-zeta\n' > "$msgf"
set +e
(cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$msgf" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "commit-msg mode: a local pattern in the body should block (rc=$rc)"
for variant in "comment" "scissors-like" "scissors"; do
  case $variant in
    comment) printf 'subject\n\nbody\n# comment mentions secret-project-zeta\n' > "$msgf" ;;
    scissors-like) printf 'subject\n\n# - >8 -\nx = "%s"\n' "$gh_token" > "$msgf" ;;
    scissors) printf 'subject\r\n\r\n# ------------------------ >8 ------------------------\r\nx = "%s"\r\n' "$gh_token" > "$msgf" ;;
  esac
  set +e
  (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$msgf" >/dev/null 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "commit-msg mode: the whole message file should be scanned ($variant, rc=$rc)"
done
rm "$tmp/home/.config/agent-tools/public-safety-patterns.local"
printf 'subject\n\npassword = "hunter2secret"\n' > "$msgf"
set +e
out=$(cd "$tmp/nogit" && as_human ruby "$pubsafe_src" --commit-msg "$msgf" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "commit-msg mode: suspicious should not block (rc=$rc)"
echo "$out" | grep -q "credential-assignment" || fail "commit-msg mode: suspicious should warn: $out"
for bad in "--commit-msg" "--commit-msg $tmp/no-such-msg" "--commit-msg $msgf --stdin"; do
  set +e
  # shellcheck disable=SC2086
  (cd "$tmp/nogit" && as_human ruby "$pubsafe_src" $bad </dev/null >/dev/null 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "commit-msg mode: '$bad' should be exit 2 (rc=$rc)"
done

# ---- integration: dispatcher (配備形) + core.hooksPath 経由の git commit ------
deploy="$tmp/deploy"
mkdir -p "$deploy"
for pair in "personal-git-hook-dispatcher:$dispatcher_src" \
            "personal-public-safety-gate:$pubsafe_src" \
            "personal-ai-trailer-gate:$trailer_src" \
            "personal-git-identity-gate:$identity_src"; do
  name=${pair%%:*}
  src=${pair#*:}
  cp "$src" "$deploy/$name"
  chmod +x "$deploy/$name"
done

hooksdir="$tmp/hooks"
mkdir -p "$hooksdir"
for stage in pre-commit commit-msg; do
  printf '#!/bin/sh\nexec %s %s "$@"\n' "$(shq "$deploy/personal-git-hook-dispatcher")" "$stage" > "$hooksdir/$stage"
  chmod +x "$hooksdir/$stage"
done

repo2="$tmp/repo2"
git init -q "$repo2"
(cd "$repo2" && git config core.hooksPath "$hooksdir")

# 人間: clean commit が通る
echo one > "$repo2/f.txt"
(cd "$repo2" && git add f.txt && as_human git commit -qm "human commit") \
  || fail "human clean commit should pass through dispatcher"

# 人間: secret は pre-commit stage で block される
printf 'x = "%s"\n' "$gh_token" > "$repo2/leak.txt"
(cd "$repo2" && git add leak.txt)
set +e
(cd "$repo2" && as_human git commit -qm "leak" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "secret commit should be blocked via hooksPath dispatcher"
(cd "$repo2" && git rm -q --cached leak.txt && rm leak.txt)

# claude: trailer なしは commit-msg stage で block、trailer ありは通る
echo two > "$repo2/g.txt"
(cd "$repo2" && git add g.txt)
set +e
(cd "$repo2" && as_claude git commit -qm "agent commit without trailer" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "claude commit without trailer should be blocked"
(cd "$repo2" && as_claude git commit -qm "agent commit

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>") \
  || fail "claude commit with trailer should pass"

# #413: commit-msg stage は message の本文も public-safety で検査する。有効な trailer があっても、
# 差分が clean でも、本文の token / home path は block する
echo msgleak > "$repo2/m.txt"
(cd "$repo2" && git add m.txt)
set +e
out=$(cd "$repo2" && as_claude git commit -qm "agent commit mentions x = \"$gh_token\"

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "a token in the commit message should be blocked at commit-msg even with a valid trailer"
echo "$out" | grep -q "commit-msg:1: \[github-token\]" || fail "the commit-msg block should name the message line: $out"
echo "secret-project-zeta" > "$tmp/home/.config/agent-tools/public-safety-patterns.local"
set +e
(cd "$repo2" && as_human git commit -qm "notes about secret-project-zeta" >/dev/null 2>&1)
rc=$?
set -e
rm "$tmp/home/.config/agent-tools/public-safety-patterns.local"
[ "$rc" -ne 0 ] || fail "a local pattern in a human commit message should be blocked at commit-msg"
# `-m` の既定の cleanup (whitespace) では `#` 始まりの行も commit に残るので、その行の token も止める
set +e
(cd "$repo2" && as_human git commit -qm "subject for m

# x = \"$gh_token\"" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "a token on a #-line kept by -m should be blocked at commit-msg"
(cd "$repo2" && as_human git commit -qm "clean message for m") || fail "a clean message should pass after the blocked attempts"

# codex marker + Codex trailer
echo three > "$repo2/h.txt"
(cd "$repo2" && git add h.txt)
(cd "$repo2" && as_codex git commit -qm "codex commit

Co-Authored-By: Codex <codex@no-reply.example.com>") \
  || fail "codex commit with trailer should pass"

# OpenCode marker (#295 PR 3a): trailer なしは block (文言に OpenCode の例)、trailer ありは通る
echo four > "$repo2/i.txt"
(cd "$repo2" && git add i.txt)
set +e
out=$(cd "$repo2" && as_opencode git commit -qm "opencode commit without trailer" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "opencode commit without trailer should be blocked"
case "$out" in
  *"OpenCode (<provider>/<model>)"*) ;;
  *) fail "the block message should show the OpenCode trailer example: $out" ;;
esac
(cd "$repo2" && as_opencode git commit -qm "opencode commit

Co-Authored-By: OpenCode (opencode-go/kimi-k3) <noreply@opencode.invalid>") \
  || fail "opencode commit with trailer should pass"

# merge commit (MERGE_HEAD) も agent の session なら trailer が要る (#415)。人間の merge は今までどおり対象外
(cd "$repo2" && git checkout -q -b feature && echo m > m.txt && git add m.txt \
  && as_claude git commit -qm "feature work

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>" \
  && git checkout -q main)
(cd "$repo2" && echo base > base.txt && git add base.txt \
  && as_claude git commit -qm "base work

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>")
set +e
(cd "$repo2" && as_claude git merge --no-ff -q -m "merge feature (no trailer)" feature >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "#415: a claude merge commit without trailer should be blocked"
(cd "$repo2" && git merge --abort)
(cd "$repo2" && as_claude git merge --no-ff -q -m "merge feature

Co-Authored-By: Claude Fable 5 <noreply@anthropic.com>" feature) \
  || fail "#415: a claude merge commit with trailer should pass"
(cd "$repo2" && git checkout -q -b feature2 && echo h2 > h2.txt && git add h2.txt \
  && as_human git commit -qm "human feature work" && git checkout -q main)
(cd "$repo2" && as_human git merge --no-ff -q -m "human merge (no trailer)" feature2) \
  || fail "#415: a human merge commit without trailer should still pass"

# repo 自身の hook への chain: 実行される + 失敗が伝播する
repo3="$tmp/repo3"
git init -q "$repo3"
(cd "$repo3" && git config core.hooksPath "$hooksdir")
mkdir -p "$repo3/.git/hooks"
printf '#!/bin/sh\ntouch %s\nexit 0\n' "$(shq "$tmp/chained")" > "$repo3/.git/hooks/pre-commit"
chmod +x "$repo3/.git/hooks/pre-commit"
echo c > "$repo3/c.txt"
(cd "$repo3" && git add c.txt && as_human git commit -qm "chain ok") \
  || fail "commit with passing chained hook should succeed"
[ -f "$tmp/chained" ] || fail "repo's own pre-commit hook should be chained after gates"

printf '#!/bin/sh\nexit 7\n' > "$repo3/.git/hooks/pre-commit"
echo d > "$repo3/d.txt"
(cd "$repo3" && git add d.txt)
set +e
(cd "$repo3" && as_human git commit -qm "chain fail" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "failing chained hook should block the commit"

# chain 先の exit code が等値で伝播する (dispatcher 直接呼び出しで pin)
set +e
(cd "$repo3" && as_human "$deploy/personal-git-hook-dispatcher" pre-commit >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 7 ] || fail "chained hook exit code should propagate verbatim (rc=$rc, want 7)"

# chain 先が dispatcher 自身 (誤設定) なら skip して成功する
ln -sf "$deploy/personal-git-hook-dispatcher" "$repo3/.git/hooks/pre-commit"
set +e
out=$(cd "$repo3" && as_human git commit -qm "self chain" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "self-referential chain should be skipped, not looped (rc=$rc): $out"

# H206-04 回帰: chain 先が shim (間接的に dispatcher へ戻る) でも再入 sentinel で loop しない。
# 回帰時は無限再帰になるため timeout で保護する。
# 直前の test が残した symlink を必ず消してから書く (redirect は symlink を辿り、
# deploy の dispatcher 本体を上書きしてしまう)。
rm -f "$repo3/.git/hooks/pre-commit"
printf '#!/bin/sh\nexec %s pre-commit "$@"\n' "$(shq "$deploy/personal-git-hook-dispatcher")" \
  > "$repo3/.git/hooks/pre-commit"
chmod +x "$repo3/.git/hooks/pre-commit"
echo e > "$repo3/e.txt"
(cd "$repo3" && git add e.txt)
set +e
out=$(cd "$repo3" && as_human ruby -rtimeout -e \
  'Timeout.timeout(30) { ok = system(*ARGV); exit(ok ? 0 : (($?.exitstatus || 1))) }' \
  -- git commit -qm "shim loop" 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "shim-indirect chain should be loop-guarded (rc=$rc, H206-04): $out"
echo "$out" | grep -q "re-entrant" || fail "loop guard should be visible in output: $out"

# ---- dispatcher の usage / fail-closed ---------------------------------------
set +e
as_human ruby "$dispatcher_src" unknown-stage >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "unknown stage should exit 2 (rc=$rc)"

sparse="$tmp/sparse"
mkdir -p "$sparse"
cp "$dispatcher_src" "$sparse/personal-git-hook-dispatcher"
chmod +x "$sparse/personal-git-hook-dispatcher"
set +e
out=$(cd "$repo2" && as_human "$sparse/personal-git-hook-dispatcher" pre-commit 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "missing gate should fail closed with exit 2 (rc=$rc)"
echo "$out" | grep -q "fail-closed" || fail "missing gate message should say fail-closed: $out"

# 再入 sentinel の単体挙動: guard env が立っていれば gate 解決前に即 0 で返る
# (sparse dir = gate 欠損でも 0 になることで、guard が先に効くと分かる)
set +e
(cd "$repo2" && as_human env AGENT_TOOLS_GIT_HOOK_ACTIVE_PRE_COMMIT=1 \
  "$sparse/personal-git-hook-dispatcher" pre-commit >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 0 ] || fail "guard env should short-circuit before gate resolution (rc=$rc)"

# ---- #267 回帰: 引数ゼロの gate 起動 / chain が shell を経由しない ------------
# git の pre-commit hook は引数を取らないので dispatcher の args が空になる。Ruby は
# 引数 1 個の system / exec を単一 command 文字列として扱い (判定は引数の「個数」であって
# 中身ではない)、空白で分割するか metacharacter を /bin/sh に渡す。
# fixture の path は引用を balanced に保つ: 不均衡だと sh が parse 時点で死に、canary が
# 作られないまま「何も実行されなかった」ように見えて assertion の意味が消える。
# canary は相対名だけを使う (絶対 path を入れると slash が directory 名に入り、
# mkdir -p が 1 つの directory ではなく入れ子を作る)。
# canary の不在は exit code より先に確認する (fail は fail-fast なので、rc を先に見ると
# 「黙って実行された」という #267 本来の failure mode が隠れる)。
canary267=CANARY267

copy_deploy267() {
  for pair in "personal-git-hook-dispatcher:$dispatcher_src" \
              "personal-public-safety-gate:$pubsafe_src" \
              "personal-ai-trailer-gate:$trailer_src" \
              "personal-git-identity-gate:$identity_src"; do
    name=${pair%%:*}
    src=${pair#*:}
    cp "$src" "$1/$name"
    chmod +x "$1/$name"
  done
}

repo267="$tmp/repo267"
git init -q "$repo267"
printf 'x = "%s"\n' "$gh_token" > "$repo267/leak.txt"
(cd "$repo267" && git add leak.txt)

# (1) gate 起動側 (dispatcher の system): deploy path に空白と $( ) を含める。
weird_deploy="$tmp/de ploy \$(touch $canary267)"
mkdir -p "$weird_deploy"
copy_deploy267 "$weird_deploy"
set +e
out=$(cd "$repo267" && as_human "$weird_deploy/personal-git-hook-dispatcher" pre-commit 2>&1)
rc=$?
set -e
[ ! -f "$repo267/$canary267" ] || \
  fail "#267 回帰: gate 起動で command substitution が実行された (deploy path の \$( ) が評価された)"
[ "$rc" -eq 1 ] || \
  fail "#267 回帰: metachar を含む deploy path でも gate が起動し secret を block すべき (rc=$rc): $out"
echo "$out" | grep -q "public-safety-gate: blocked" || \
  fail "#267 回帰: gate 自身の診断が出ていない (gate が起動していない疑い): $out"

# (2) 空白だけの deploy path。metacharacter が無いと /bin/sh には渡らず word split される
# 別分岐なので、(1) とは独立に pin する。
space_deploy="$tmp/de ploy2"
mkdir -p "$space_deploy"
copy_deploy267 "$space_deploy"
set +e
out=$(cd "$repo267" && as_human "$space_deploy/personal-git-hook-dispatcher" pre-commit 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || \
  fail "#267 回帰: 空白を含む deploy path でも gate が起動すべき (rc=$rc): $out"
(cd "$repo267" && git rm -q --cached leak.txt && rm leak.txt)

# (3) chain 側 (dispatcher の exec): metacharacter は repo 側の path に置き、gate は clean な
# $deploy から解決させる。chain path が clean だと未修正でも chain は成功するため、deploy 側に
# metachar を置いた case では exec の site を pin できない。
weird_repo="$tmp/re po \$(touch $canary267)"
git init -q "$weird_repo"
printf '#!/bin/sh\nprintf %%s "argc=$# guard=${AGENT_TOOLS_GIT_HOOK_ACTIVE_PRE_COMMIT:-unset}" > CHAINED267\nexit 7\n' \
  > "$weird_repo/.git/hooks/pre-commit"
chmod +x "$weird_repo/.git/hooks/pre-commit"
set +e
(cd "$weird_repo" && as_human "$deploy/personal-git-hook-dispatcher" pre-commit >/dev/null 2>&1)
rc=$?
set -e
[ ! -f "$weird_repo/$canary267" ] || \
  fail "#267 回帰: chain 起動で command substitution が実行された (repo path の \$( ) が評価された)"
[ "$rc" -eq 7 ] || \
  fail "#267 回帰: metachar を含む repo path でも chain 先の exit code が等値で伝播すべき (rc=$rc)"
chained267=$(cat "$weird_repo/CHAINED267" 2>/dev/null || true)
[ "$chained267" = "argc=0 guard=1" ] || \
  fail "#267 回帰: chain 先に引数ゼロと stage guard が渡っていない (got: $chained267)"

# (4) source lint: 再発を形で止める。system( / exec( の command 位置は必ず配列 literal。
# 行のどこかに [ があれば良い、という緩い検査にしない (`system(gate_path, *args[0..-1])` の
# ような書き換えを見逃す)。env Hash が先頭にある exec 形だけを例外として許す。
# 引数が 2 個以上あって実際には安全な String 形も、ここでは意図的に落とす: 安全性が
# 「たまたま引数が 2 個ある」ことに依存する形をこの file に残さないため。
hazard267=$(grep -nE '(^|[^_[:alnum:]])(system|exec)\(' "$dispatcher_src" \
  | grep -vE '^[0-9]+:[[:space:]]*#' \
  | grep -vE '(system|exec)\((\{[^}]*\}, *)?\[' || true)
[ -z "$hazard267" ] || \
  fail "#267 回帰: dispatcher の system/exec の command 位置が配列 literal でない: $hazard267"

# (5) chain へ引数が渡る契約を commit-msg stage で pin する。pre-commit (引数ゼロ) だけを
# 見ていると、[chain, chain, *args] のような「配列形の自然な整理」で commit-msg の chain が
# 壊れても suite が気づけない (3 要素以上は [cmdname, argv0] 形ではない)。
repo267b="$tmp/repo267b"
git init -q "$repo267b"
(cd "$repo267b" && git config core.hooksPath "$hooksdir")
printf '#!/bin/sh\nprintf %%s "argc=$# base=$(basename "$1")" > CHAINED267MSG\nexit 0\n' \
  > "$repo267b/.git/hooks/commit-msg"
chmod +x "$repo267b/.git/hooks/commit-msg"
echo x267 > "$repo267b/x.txt"
(cd "$repo267b" && git add x.txt && as_human git commit -qm "chain msg") \
  || fail "#267 回帰: commit-msg stage の chain 込みで clean commit が通るべき"
chained267msg=$(cat "$repo267b/CHAINED267MSG" 2>/dev/null || true)
[ "$chained267msg" = "argc=1 base=COMMIT_EDITMSG" ] || \
  fail "#267 回帰: commit-msg の chain 先へ message file が 1 引数で渡っていない (got: $chained267msg)"

# ---- #274 回帰: 例外 / gate 起動失敗が exit code 契約 (0/1/2) の外へ抜けない ------
# run に rescue が無いと、途中の例外は Ruby 既定の exit 1 + backtrace で抜け、gate の
# finding による block (1) と区別がつかない。gate の spawn 失敗は system が nil を返し
# $?.exitstatus は 127 (nil ではない) なので、signal 死用の nil guard では拾えない。
# 3 経路とも「exit 2 / backtrace なし / 原因が 1 行」で pin する。
# gate は常に pass する stub に差し替え、dispatcher 自身の経路だけを見る (実 gate は git に
# 依存するため、git 不在 case で gate 側が先に落ちて dispatcher の経路を pin できない)。
# chain / gate の消失 (TOCTOU) は競合を実機で作れないので、File.executable? を stub して
# 「確認は通るが実体が無い」状態を固定する。
no_backtrace274() {
  # Ruby の backtrace 形 ("\tfrom ..." / "file:NN:in `method'") が 1 行も無いこと
  if printf '%s\n' "$1" | grep -qE '^[[:space:]]+from |:[0-9]+:in `'; then
    fail "#274 回帰: backtrace が stderr に出ている ($2): $1"
  fi
}

deploy274="$tmp/deploy274"
mkdir -p "$deploy274"
cp "$dispatcher_src" "$deploy274/personal-git-hook-dispatcher"
for g in personal-public-safety-gate personal-git-identity-gate; do
  printf '#!/bin/sh\nexit 0\n' > "$deploy274/$g"
  chmod +x "$deploy274/$g"
done
chmod +x "$deploy274/personal-git-hook-dispatcher"
repo274="$tmp/repo274"
git init -q "$repo274"

# (1) git が PATH に無い: repo_hook_path の IO.popen が Errno::ENOENT を投げる経路。
# PATH を空にしても絶対 path の stub gate (#!/bin/sh) は起動できるので、落ちるのは popen だけ。
set +e
out=$(cd "$repo274" && as_human ruby -e \
  'load ARGV[0]; ENV["PATH"] = ""; exit GitHookDispatcher.run(["pre-commit"])' \
  "$deploy274/personal-git-hook-dispatcher" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "#274 回帰: git 不在は exit 2 (構成エラー) に正規化すべき (rc=$rc): $out"
no_backtrace274 "$out" "git 不在"
printf '%s\n' "$out" | grep -q "failing closed" || \
  fail "#274 回帰: git 不在の原因が 1 行 warn されていない: $out"

# (2) chain 先の消失: File.executable? は true (stub) だが File.realpath が ENOENT。
set +e
out=$(cd "$repo274" && as_human ruby -e '
  load ARGV[0]
  chain = File.join(Dir.pwd, ".git", "hooks", "pre-commit")
  File.singleton_class.prepend(Module.new { define_method(:executable?) { |p| p == chain || super(p) } })
  exit GitHookDispatcher.run(["pre-commit"])
' "$deploy274/personal-git-hook-dispatcher" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "#274 回帰: chain 先消失は exit 2 に正規化すべき (rc=$rc): $out"
no_backtrace274 "$out" "chain 消失"

# (2b) chain 先の実行 bit 喪失: realpath は通るが exec が EACCES。
printf '#!/bin/sh\nexit 0\n' > "$repo274/.git/hooks/pre-commit"
chmod 0644 "$repo274/.git/hooks/pre-commit"
set +e
out=$(cd "$repo274" && as_human ruby -e '
  load ARGV[0]
  chain = File.join(Dir.pwd, ".git", "hooks", "pre-commit")
  File.singleton_class.prepend(Module.new { define_method(:executable?) { |p| p == chain || super(p) } })
  exit GitHookDispatcher.run(["pre-commit"])
' "$deploy274/personal-git-hook-dispatcher" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "#274 回帰: chain 先の exec 失敗は exit 2 に正規化すべき (rc=$rc): $out"
no_backtrace274 "$out" "chain exec 失敗"
rm -f "$repo274/.git/hooks/pre-commit"

# (3) gate の起動失敗: executable? は true (stub) だが gate が無い ($sparse は dispatcher のみ)。
# system は nil を返し $?.exitstatus は 127 になる。127 を素通しさせず 2 にする。
set +e
out=$(cd "$repo274" && as_human ruby -e '
  load ARGV[0]
  gate = File.join(File.dirname(File.realpath(ARGV[0])), "personal-public-safety-gate")
  File.singleton_class.prepend(Module.new { define_method(:executable?) { |p| p == gate || super(p) } })
  exit GitHookDispatcher.run(["pre-commit"])
' "$sparse/personal-git-hook-dispatcher" 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "#274 回帰: gate の起動失敗は exit 2 に正規化すべき (rc=$rc, 127 は契約外): $out"
no_backtrace274 "$out" "gate 起動失敗"
printf '%s\n' "$out" | grep -q "could not be started" || \
  fail "#274 回帰: gate 起動失敗の原因が warn されていない: $out"

# ---- #272 回帰: test が生成する shim に埋めた path が実行時に再解釈されない ------
# 生成側 (この suite) の printf / heredoc の引用は、生成物 (shim) が実行される時点の解釈を
# 決めない。path を "%s" のまま埋めると shim の中で二重引用になり、$( ) が評価される。
# 埋め込みは shq (shell literal 化) に統一し、(1) helper の round-trip と (2) hooksPath shim の
# 生成→git commit の end-to-end を、特殊文字を含む deploy path で pin する。
# canary は #267 と同じ相対名。deploy path は #267 の weird_deploy を再利用する (空白 + $( ))。
# (1) helper: ' / 空白 / $( ) / バッククォート / " / \ を含む値が literal として往復する。
shq_probe="a b'c\$(touch $canary267)\`id\` \"q\" \\bs"
# 引用が崩れると sh -c は syntax error (非ゼロ) になる。set -e で診断なしに死なないよう包む。
set +e
shq_back=$(cd "$tmp" && sh -c "printf %s $(shq "$shq_probe")" 2>&1)
set -e
[ "$shq_back" = "$shq_probe" ] || \
  fail "#272 回帰: shq の round-trip が崩れた (got: $shq_back)"
[ ! -f "$tmp/$canary267" ] || fail "#272 回帰: shq の round-trip で command substitution が実行された"

# (2) hooksPath shim: 生成した shim 経由で git commit し、deploy path の $( ) が評価されず、
# gate が起動して secret を block することを確認する。
weird_hooks="$tmp/weird-hooks"
mkdir -p "$weird_hooks"
printf '#!/bin/sh\nexec %s pre-commit "$@"\n' "$(shq "$weird_deploy/personal-git-hook-dispatcher")" \
  > "$weird_hooks/pre-commit"
chmod +x "$weird_hooks/pre-commit"
repo272="$tmp/repo272"
git init -q "$repo272"
(cd "$repo272" && git config core.hooksPath "$weird_hooks")
printf 'x = "%s"\n' "$gh_token" > "$repo272/leak.txt"
(cd "$repo272" && git add leak.txt)
set +e
out=$(cd "$repo272" && as_human git commit -qm "leak via weird shim" 2>&1)
rc=$?
set -e
[ ! -f "$repo272/$canary267" ] || \
  fail "#272 回帰: 生成した shim の中で deploy path の \$( ) が評価された"
[ "$rc" -ne 0 ] || fail "#272 回帰: 特殊文字を含む deploy path の shim 経由でも secret は block されるべき: $out"
echo "$out" | grep -q "public-safety-gate: blocked" || \
  fail "#272 回帰: shim 経由で gate が起動していない (path が壊れている疑い): $out"

# ---- integration: git-identity-gate (#281) を hooksPath 経由の git commit で -------
# dotfiles の identity reset と同じ形 (user.useConfigOnly + 明示的な空値) を repo local
# config で再現する。Git は空 name を拒否するが空 email は受理して `Name <>` の commit を
# 作る (実測 2.50.1) ので、gate が無いと name-only は通ってしまう。
# 診断に identity の値が出ないことを canary (name / email) で pin する。
repo281="$tmp/repo281"
git init -q "$repo281"
(cd "$repo281" && git config core.hooksPath "$hooksdir" && git config user.useConfigOnly true)
name281="CANARY-NAME-281"
email281="canary281@example.com"

# 完全な identity は通る (gate 追加で既存の clean commit が壊れていない)
(cd "$repo281" && git config user.name "$name281" && git config user.email "$email281")
echo one > "$repo281/a.txt"
(cd "$repo281" && git add a.txt && as_human git commit -qm "complete identity") \
  || fail "#281: 完全な identity の commit は通るべき"

# name-only (空 email): Git 単体では `Name <>` で通る形。gate が block する。
(cd "$repo281" && git config user.email "")
echo two > "$repo281/b.txt"
(cd "$repo281" && git add b.txt)
set +e
out=$(cd "$repo281" && as_human git commit -qm "partial: name only" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "#281: 空 email (name-only) の commit は block されるべき: $out"
echo "$out" | grep -q "git-identity-gate: blocked" || fail "#281: identity gate の診断が出ていない: $out"
echo "$out" | grep -q "author email is empty" || fail "#281: 空の key 名 (author email) が報告されていない: $out"
echo "$out" | grep -q "$name281" && fail "#281: 診断に name の値が漏れている: $out"
count=$(cd "$repo281" && git rev-list --count HEAD)
[ "$count" -eq 1 ] || fail "#281: block されたはずの commit が作られている (count=$count)"

# email-only (空 name): Git 自身が pre-commit より前に拒否する (実測 2.50.1: hook は走らない)。
# ここでは commit が通らないことだけ見て、gate の unresolved 分岐は直接呼び出しで pin する。
(cd "$repo281" && git config user.name "" && git config user.email "$email281")
set +e
(cd "$repo281" && as_human git commit -qm "partial: email only" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "#281: 空 name (email-only) の commit は通らないはず (git 自身が拒否)"
set +e
out=$(cd "$repo281" && as_human "$deploy/personal-git-identity-gate" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "#281: 空 name で gate 単体は unresolved として exit 1 (rc=$rc): $out"
echo "$out" | grep -q "could not be resolved by git" || fail "#281: unresolved の診断が出ていない: $out"
echo "$out" | grep -q "$email281" && fail "#281: 診断に email の値が漏れている (git の stderr が素通り): $out"

# gate の順序: secret が staged で identity も partial なら、先に走る public-safety が
# block し、identity gate には到達しない (最初に fail した gate で止まる契約)。
(cd "$repo281" && git config user.name "$name281" && git config user.email "")
printf 'x = "%s"\n' "$gh_token" > "$repo281/leak.txt"
(cd "$repo281" && git add leak.txt)
set +e
out=$(cd "$repo281" && as_human git commit -qm "leak + partial" 2>&1)
rc=$?
set -e
[ "$rc" -ne 0 ] || fail "#281: secret + partial identity は block されるべき"
echo "$out" | grep -q "public-safety-gate: blocked" || fail "#281: public-safety が先に block すべき: $out"
echo "$out" | grep -q "git-identity-gate" && fail "#281: 先の gate が fail したのに identity gate まで走っている: $out"

# 直接呼び出し: 引数ゼロで exit code が契約 (0 / 1) どおり
(cd "$repo281" && git rm -q --cached leak.txt && rm leak.txt)
set +e
(cd "$repo281" && as_human "$deploy/personal-git-identity-gate" >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "#281: partial identity で gate 単体は exit 1 (rc=$rc)"
(cd "$repo281" && git config user.email "$email281")
(cd "$repo281" && as_human "$deploy/personal-git-identity-gate" >/dev/null 2>&1) \
  || fail "#281: 完全な identity で gate 単体は exit 0"

# ---- #430 の 2: local pattern file は不在だけを「追加パターンなし」にし、使えないときは exit 2 ----
pat_text=$(printf 'see %s\n' "internal-tool-x")
for variant in dangling-symlink unsearchable-parent; do
  h="$tmp/home-$variant"
  mkdir -p "$h/.config/agent-tools"
  case $variant in
    dangling-symlink) ln -s "$h/.config/agent-tools/missing.local" "$h/.config/agent-tools/public-safety-patterns.local" ;;
    unsearchable-parent)
      if [ "$(id -u)" -eq 0 ]; then echo "skip: unsearchable-parent (root)"; continue; fi
      printf 'internal-tool-x\n' > "$h/.config/agent-tools/public-safety-patterns.local"
      chmod 000 "$h/.config/agent-tools" ;;
  esac
  set +e
  out=$(printf '%s' "$pat_text" | env HOME="$h" ruby "$pubsafe_src" --stdin 2>&1)
  rc=$?
  set -e
  [ "$variant" != unsearchable-parent ] || chmod 755 "$h/.config/agent-tools"
  [ "$rc" -eq 2 ] || fail "#430: unusable local pattern file ($variant) must exit 2, got $rc: $out"
  echo "$out" | grep -q "local pattern file" || fail "#430: missing diagnosis for $variant: $out"
done
# 不在は今までどおり追加パターンなし (exit 0)、regular file なら一致で exit 1
h="$tmp/home-absent"; mkdir -p "$h"
printf '%s' "$pat_text" | env HOME="$h" ruby "$pubsafe_src" --stdin >/dev/null 2>&1 \
  || fail "#430: absent local pattern file must still pass"
h="$tmp/home-present"; mkdir -p "$h/.config/agent-tools"
printf 'internal-tool-x\n' > "$h/.config/agent-tools/public-safety-patterns.local"
set +e
printf '%s' "$pat_text" | env HOME="$h" ruby "$pubsafe_src" --stdin >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "#430: regular local pattern file must still block (rc=$rc)"

# ---- #430 の 6: home_needle は HOME が個人 home の形のときだけ needle を立てる ----
ghost_home=$(printf '/%s/%s' Users ghost-no-such-user-430)
set +e
out=$(printf 'see %s/src/x\n' "$ghost_home" | env HOME="$ghost_home" ruby "$pubsafe_src" --stdin 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "#430: HOME shaped like a personal home must be detected via home_needle (rc=$rc): $out"
echo "$out" | grep -q 'stdin:1: \[home-path\]' || fail "#430: home-path finding missing: $out"
# 負例の入力には環境の HOME ($tmp/home) の path も含める。形の制限を外して常に HOME を返す実装なら
# $tmp/home が home-path として exit 1 になる (個人 home 形以外は対象外、という契約の検証)。
printf 'see %s/src/x and %s/y\n' "$ghost_home" "$tmp/home" | env HOME="$tmp/home" ruby "$pubsafe_src" --stdin >/dev/null 2>&1 \
  || fail "#430: HOME outside the personal-home shape must not derive a needle"

# ---- #430 の 5: diff の pin (--no-color / --no-ext-diff) は git 設定から独立させるために要る ----
pins_cfg="$tmp/gitconfig-pins"
cp "$GIT_CONFIG_GLOBAL" "$pins_cfg"
git config --file "$pins_cfg" color.ui always
extdiff="$tmp/extdiff"
printf '#!/bin/sh\nprintf %%s "diff --git a/x b/x\\n--- a/x\\n+++ b/x\\n@@ -0,0 +1,1 @@\\n+external diff hides the content\\n"\n' > "$extdiff"
chmod +x "$extdiff"
git config --file "$pins_cfg" diff.external "$extdiff"
repo430="$tmp/repo430"
git init -q "$repo430"
printf 'x = "%s"\n' "$gh_token" > "$repo430/leak.txt"
(cd "$repo430" && git add leak.txt)
set +e
out=$(cd "$repo430" && env GIT_CONFIG_GLOBAL="$pins_cfg" HOME="$tmp/home" ruby "$pubsafe_src" 2>&1)
rc=$?
set -e
[ "$rc" -eq 1 ] || fail "#430: staged secret must be blocked under color.ui=always + diff.external (rc=$rc): $out"
echo "$out" | grep -q 'leak.txt:1: \[github-token\]' || fail "#430: github-token finding missing under pinned diff: $out"

# ---- #430 の 3: gate の無い stage は repo hook への chain だけを行い、未知の名前は exit 2 ----
repo430b="$tmp/repo430b"
git init -q "$repo430b"
printf '#!/bin/sh\nprintf post-commit-ran > %s\n' "$(shq "$repo430b/marker.post-commit")" > "$repo430b/.git/hooks/post-commit"
printf '#!/bin/sh\ncat > %s\nprintf %%s "$*" > %s\n' "$(shq "$repo430b/marker.pre-push.in")" "$(shq "$repo430b/marker.pre-push.args")" > "$repo430b/.git/hooks/pre-push"
chmod +x "$repo430b/.git/hooks/post-commit" "$repo430b/.git/hooks/pre-push"
(cd "$repo430b" && as_human "$deploy/personal-git-hook-dispatcher" post-commit) \
  || fail "#430: a gate-less stage must chain to the repo hook and pass"
[ "$(cat "$repo430b/marker.post-commit")" = "post-commit-ran" ] || fail "#430: repo post-commit hook must run through the dispatcher"
(cd "$repo430b" && printf 'refs/heads/x 0000 refs/heads/x 0000\n' | as_human "$deploy/personal-git-hook-dispatcher" pre-push origin git@example.invalid:x.git) \
  || fail "#430: pre-push must chain with args and stdin"
[ "$(cat "$repo430b/marker.pre-push.in")" = "refs/heads/x 0000 refs/heads/x 0000" ] || fail "#430: stdin must reach the chained pre-push hook"
[ "$(cat "$repo430b/marker.pre-push.args")" = "origin git@example.invalid:x.git" ] || fail "#430: args must reach the chained pre-push hook"
(cd "$repo430b" && as_human "$deploy/personal-git-hook-dispatcher" post-checkout 0 0 1) \
  || fail "#430: a gate-less stage without a repo hook must exit 0"
set +e
(cd "$repo430b" && as_human "$deploy/personal-git-hook-dispatcher" post-commmit >/dev/null 2>&1)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "#430: a misspelled stage must still exit 2 (rc=$rc)"
# 「hook が在って exit 0」が「hook が無い」と同義でない stage は素通しに使えず、repo hook の有無によらず exit 2
for stage in push-to-checkout proc-receive fsmonitor-watchman; do
  set +e
  out=$(cd "$repo430b" && as_human "$deploy/personal-git-hook-dispatcher" "$stage" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "#430: $stage must not be passed through (rc=$rc): $out"
  echo "$out" | grep -q "cannot be passed through" || fail "#430: $stage must say why it is refused: $out"
done
# 再入 sentinel は gate の無い stage でも効く
(cd "$repo430b" && rm -f marker.post-commit && as_human env AGENT_TOOLS_GIT_HOOK_ACTIVE_POST_COMMIT=1 "$deploy/personal-git-hook-dispatcher" post-commit 2>/dev/null) \
  || fail "#430: loop guard must short-circuit gate-less stages"
[ ! -e "$repo430b/marker.post-commit" ] || fail "#430: loop guard must not chain again"

# ---- #449: git-identity を pre-merge-commit と prepare-commit-msg にもつなぎ、git commit 以外で作る commit でも止める ----
# stage ごとに shim を 1 つだけ置いた hooks dir で、その stage の配線だけで止まることを見る (pmc = pre-merge-commit、
# pcm = prepare-commit-msg、both = 両方)。
dispatcher_lit=$(shq "$deploy/personal-git-hook-dispatcher")
for d in pmc pcm both; do mkdir -p "$tmp/hooks449-$d"; done
printf '#!/bin/sh\nexec %s pre-merge-commit "$@"\n' "$dispatcher_lit" > "$tmp/hooks449-pmc/pre-merge-commit"
printf '#!/bin/sh\nexec %s prepare-commit-msg "$@"\n' "$dispatcher_lit" > "$tmp/hooks449-pcm/prepare-commit-msg"
cp "$tmp/hooks449-pmc/pre-merge-commit" "$tmp/hooks449-pcm/prepare-commit-msg" "$tmp/hooks449-both/"
chmod +x "$tmp"/hooks449-*/*
name449="CANARY-NAME-449"
email449="canary449@example.com"
# repo を作る: main に base と c.txt、topic に b.txt (競合なし)。準備の commit は hook を通さない
# (hooksPath はその後に設定する)。identity は repo local に置き、useConfigOnly は dotfiles の identity reset と同じ形。
new449() {
  r="$tmp/repo449-$1"
  git init -q "$r"
  (cd "$r" && git config user.useConfigOnly true && git config user.name "$name449" && git config user.email "$email449" \
    && echo one > a.txt && git add a.txt && git commit -qm base \
    && git switch -q -c topic && echo b > b.txt && git add b.txt && git commit -qm topic-b \
    && git switch -q main && echo c > c.txt && git add c.txt && git commit -qm main-c \
    && git config core.hooksPath "$tmp/hooks449-$2") || fail "#449: fixture repo $1"
  printf '%s' "$r"
}
# partial な identity (空 email) で、経路の command が止まり、commit が増えず、identity の値を出さないことを見る。
# 引数: label repo 期待する途中の状態の path (.git からの相対。無ければ -) command...
blocked449() {
  label=$1 repo=$2 state=$3
  shift 3
  before=$(cd "$repo" && git rev-list --count HEAD)
  set +e
  out=$(cd "$repo" && as_human "$@" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "#449: $label は partial な identity で止まるべき: $out"
  echo "$out" | grep -q "git-identity-gate: blocked" || fail "#449: $label で identity gate の診断が出ていない: $out"
  echo "$out" | grep -q "$name449" && fail "#449: $label の診断に name の値が漏れている: $out"
  after=$(cd "$repo" && git rev-list --count HEAD)
  [ "$before" = "$after" ] || fail "#449: $label で止まったはずの commit が作られている ($before -> $after)"
  if [ "$state" != "-" ]; then
    [ -e "$repo/.git/$state" ] || fail "#449: $label の途中の状態 ($state) が残っていない"
  fi
}
# pre-merge-commit だけの配線で、競合の無い自動の merge が止まる
r=$(new449 pmc-merge pmc); (cd "$r" && git config user.email "")
blocked449 "pre-merge-commit: merge --no-ff" "$r" MERGE_HEAD git merge --no-ff -q -m merge topic
# prepare-commit-msg だけの配線で、merge・cherry-pick・revert・rebase と git commit --no-verify が止まる
r=$(new449 pcm-merge pcm); (cd "$r" && git config user.email "")
blocked449 "prepare-commit-msg: merge --no-ff" "$r" MERGE_HEAD git merge --no-ff -q -m merge topic
r=$(new449 pcm-merge-noverify pcm); (cd "$r" && git config user.email "")
blocked449 "prepare-commit-msg: merge --no-ff --no-verify" "$r" MERGE_HEAD git merge --no-ff --no-verify -q -m merge topic
r=$(new449 pcm-cherry-pick pcm); (cd "$r" && git config user.email "")
blocked449 "prepare-commit-msg: cherry-pick" "$r" CHERRY_PICK_HEAD git cherry-pick topic
r=$(new449 pcm-revert pcm); (cd "$r" && git config user.email "")
blocked449 "prepare-commit-msg: revert" "$r" - git revert --no-edit HEAD
r=$(new449 pcm-rebase pcm); (cd "$r" && git switch -q topic && git config user.email "")
blocked449 "prepare-commit-msg: rebase" "$r" rebase-merge git rebase main
(cd "$r" && git rebase --abort)
r=$(new449 pcm-commit-noverify pcm); (cd "$r" && git config user.email "" && echo d > d.txt && git add d.txt)
blocked449 "prepare-commit-msg: commit --no-verify" "$r" - git commit --no-verify -qm no-verify
# 完全な identity では、両方を配線しても merge・cherry-pick・revert・rebase が通る。gate の後の repo hook への chain に
# git の引数が届く (prepare-commit-msg の gate は git の引数を受けても止めない)。
r=$(new449 ok-merge both)
printf '#!/bin/sh\nprintf %%s "$*" > %s\n' "$(shq "$r/marker.pcm")" > "$r/.git/hooks/prepare-commit-msg"
chmod +x "$r/.git/hooks/prepare-commit-msg"
(cd "$r" && as_human git merge --no-ff -q -m merge topic) || fail "#449: 完全な identity の merge は通るべき"
case $(cat "$r/marker.pcm") in .git/MERGE_MSG\ merge) ;; *) fail "#449: repo の prepare-commit-msg に git の引数が届いていない: $(cat "$r/marker.pcm")" ;; esac
r=$(new449 ok-cherry-pick both)
(cd "$r" && as_human git cherry-pick topic >/dev/null) || fail "#449: 完全な identity の cherry-pick は通るべき"
(cd "$r" && as_human git revert --no-edit HEAD >/dev/null) || fail "#449: 完全な identity の revert は通るべき"
r=$(new449 ok-rebase both)
(cd "$r" && git switch -q topic && as_human git rebase -q main) || fail "#449: 完全な identity の rebase は通るべき"
# 差分の public-safety は pre-merge-commit と prepare-commit-msg に広げない: secret を含む commit の merge と
# cherry-pick は止めない
r=$(new449 no-pubsafe both)
(cd "$r" && git switch -q topic && printf 'x = "%s"\n' "$gh_token" > leak.txt && git add leak.txt \
  && git -c core.hooksPath=/dev/null commit -qm leak && git switch -q main) || fail "#449: secret の fixture"
(cd "$r" && as_human git merge --no-ff -q -m merge topic >/dev/null 2>&1) || fail "#449: pre-merge-commit で差分の public-safety を走らせない"
(cd "$r" && git reset -q --hard HEAD~1 && as_human git cherry-pick topic >/dev/null 2>&1) \
  || fail "#449: prepare-commit-msg で差分の public-safety を走らせない"

echo "ok: git-hook-gates self-test"
