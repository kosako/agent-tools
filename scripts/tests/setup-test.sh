#!/bin/sh
# setup.sh の self-test。
# fake home でだけ検証し、実 tool homes には決して触れない。network access なし。
# fixture の root は配る元の照合 (#1094) を通らないので、--apply には --allow-unmerged を付ける。照合そのものは
# setup-source-test.sh が見る。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
setup="$script_dir/../setup.sh"

tmpbase=$(mktemp -d)
trap 'rm -rf "$tmpbase"' EXIT
# 手元の local の断片 (<XDG_CONFIG_HOME>/agent-tools/instructions.local.md。#689) を sync と doctor に読ませない。
XDG_CONFIG_HOME="$tmpbase/xdg-config"
export XDG_CONFIG_HOME


# root / home に空白を含めて、引数 forwarding の quoting を検証する
# ("Application Support" のような空白入り path での破綻を捕まえる)。
tmp="$tmpbase/with space"
mkdir -p "$tmp"

# fixture: single-file skill asset (build → register → connect(noop) → sync を通せる) と、
# opencode に配る approved plugin (sync だけが --opencode-home を受け、connect には渡らない, #295)
mkdir -p "$tmp/shared/skills" "$tmp/shared/plugins" "$tmp/codex" "$tmp/claude" "$tmp/opencode"
cat > "$tmp/shared/skills/personal-demo-skill.md" <<'EOF'
---
name: personal-demo-skill
description: demo personal-demo-skill
---

# demo skill

body for the demo skill.
EOF
WAM_EXTRA='summary: demo skill for setup-test'
write_asset_manifest "$tmp/shared/skills/personal-demo-skill.asset.yml" \
  personal-demo-skill skill public shared/skills/personal-demo-skill.md markdown \
  codex claude-code
printf 'export default { id: "personal-demo-plugin", server: async () => ({}) };\n' \
  > "$tmp/shared/plugins/personal-demo-plugin.js"
write_approved_plugin_manifest "$tmp" personal-demo-plugin personal

# 引数は quote して渡す (root/home に空白を含むため)。setup.sh 側の forwarding の
# quoting が壊れていれば、空白入り path の sub-script 呼び出しで失敗する。
# --- case 1: dry-run は全段を通すが実 home には書き込まない ---
out=$("$setup" --root "$tmp" --codex-home "$tmp/codex" --claude-home "$tmp/claude" --opencode-home "$tmp/opencode" 2>&1) \
  || fail "dry-run exited non-zero: $out"
echo "$out" | grep -q "==> build" || fail "dry-run: build step missing"
echo "$out" | grep -q "==> register" || fail "dry-run: register step missing"
echo "$out" | grep -q "==> connect" || fail "dry-run: connect step missing"
echo "$out" | grep -q "==> sync" || fail "dry-run: sync step missing"
[ -d "$tmp/codex/skills/personal-demo-skill" ] && fail "dry-run wrote to codex home"
[ -d "$tmp/claude/skills/personal-demo-skill" ] && fail "dry-run wrote to claude home"
[ -e "$tmp/opencode/plugins" ] && fail "dry-run wrote to opencode home"
echo "$out" | grep -q "dry-run のみ" || fail "dry-run: hint missing"

# --- case 2: --apply は skill を実 home (fake) に配置する ---
out=$("$setup" --apply --allow-unmerged --root "$tmp" --codex-home "$tmp/codex" --claude-home "$tmp/claude" --opencode-home "$tmp/opencode" 2>&1) \
  || fail "apply exited non-zero: $out"
[ -f "$tmp/codex/skills/personal-demo-skill/SKILL.md" ] || fail "apply did not place codex skill"
[ -f "$tmp/claude/skills/personal-demo-skill/SKILL.md" ] || fail "apply did not place claude skill"
[ -f "$tmp/opencode/plugins/personal-demo-plugin.js" ] || fail "apply did not place the plugin in the opencode home"
[ ! -e "$tmp/codex/plugins" ] && [ ! -e "$tmp/claude/plugins" ] || fail "plugin must land only in the opencode home"
# --apply では dry-run hint を出さない (setup.sh:76 の gate 反転を検出する negative coverage)
echo "$out" | grep -q "dry-run のみ" && fail "--apply must not print the dry-run hint: $out" || true

# --- case 2b: shared/ から asset を消した後の setup --apply は、generated/ の残骸だけを消し、tool home の配置物は
# 残して status と doctor が orphan として出す (#424 の 4) ---
mkdir -p "$tmp/kept"
mv "$tmp/shared/skills/personal-demo-skill.md" "$tmp/shared/skills/personal-demo-skill.asset.yml" "$tmp/kept/"
# prune が触らない orphan (marker の無い dir と symlink) は orphans に出さない
mkdir -p "$tmp/codex/skills/personal-handmade" "$tmp/elsewhere"
echo "user-owned" > "$tmp/codex/skills/personal-handmade/SKILL.md"
ln -s "$tmp/elsewhere" "$tmp/claude/skills/personal-linked"
out=$("$setup" --apply --allow-unmerged --root "$tmp" --codex-home "$tmp/codex" --claude-home "$tmp/claude" --opencode-home "$tmp/opencode" 2>&1) \
  || fail "apply after removing an asset exited non-zero: $out"
[ ! -e "$tmp/generated/codex/skills/personal-demo-skill" ] || fail "setup should prune the removed asset from generated/ (codex): $out"
[ ! -e "$tmp/generated/claude-code/skills/personal-demo-skill" ] || fail "setup should prune the removed asset from generated/ (claude-code): $out"
[ -f "$tmp/codex/skills/personal-demo-skill/SKILL.md" ] || fail "setup must not remove the deployed skill from the tool home"
[ -f "$tmp/claude/skills/personal-demo-skill/SKILL.md" ] || fail "setup must not remove the deployed skill from the tool home"
"$script_dir/../status.sh" --root "$tmp" --codex-home "$tmp/codex" --claude-home "$tmp/claude" --opencode-home "$tmp/opencode" --json > "$tmp/st2b" 2>&1 \
  || fail "status after removing an asset should succeed: $(cat "$tmp/st2b")"
ruby -rjson -e '
  d = JSON.parse(File.read(ARGV[0]))
  got = d["orphans"].map { |o| [o["tool"], o["name"], o["kind"]] }.sort
  want = [["claude-code", "personal-demo-skill", "skill"], ["codex", "personal-demo-skill", "skill"]]
  abort "orphans should list the removed skill for both tools, got #{got.inspect}" unless got == want
  abort "generated.stale should be 0 after the prune, got #{d["generated"]["stale"]}" unless d["generated"]["stale"].zero?
  abort "contract_version must stay 3" unless d["contract_version"] == 3
' "$tmp/st2b" || fail "status orphans: $(cat "$tmp/st2b")"
status=0
"$script_dir/../doctor.sh" --root "$tmp" --codex-home "$tmp/codex" --claude-home "$tmp/claude" --opencode-home "$tmp/opencode" \
  --agents-home "$tmp/agents" > "$tmp/dr2b" 2>&1 || status=$?
grep -F -q "warn: target: [codex] personal-demo-skill orphan (not in catalog; remove with scripts/sync.sh --prune --apply)" "$tmp/dr2b" \
  || fail "doctor should warn about the orphan: $(cat "$tmp/dr2b")" # no-opencode-home: 期待する案内の文言にある sync.sh で、呼び出しではない
grep -q "generated: .* 0 stale" "$tmp/dr2b" || fail "doctor should not report stale generated after the prune: $(cat "$tmp/dr2b")"
[ "$status" -eq 0 ] || fail "doctor should exit 0, got $status: $(cat "$tmp/dr2b")"
rm -rf "$tmp/codex/skills/personal-handmade" "$tmp/claude/skills/personal-linked"
mv "$tmp/kept/personal-demo-skill.md" "$tmp/kept/personal-demo-skill.asset.yml" "$tmp/shared/skills/"   # 後の case が fixture を写す

# --- case 3: 未知オプションは usage を出して exit 2 ---
rc=0
"$setup" --bogus >/dev/null 2>&1 || rc=$? # no-opencode-home: usage で止まる parse-only の case
[ "$rc" -eq 2 ] || fail "unknown option should exit 2, got $rc"

# --- case 4: register が exit 3 (承認が要るのに有効な承認が無い) を返しても止まらず、登録できる asset だけを配置する (#517) ---
# 登録できる skill (case 1 と同じ) と、宣言 risk が medium で未承認の skill (register は human_review_required) を混ぜる。
proot="$tmp/pending-root"
mkdir -p "$proot/shared/skills" "$tmp/p-codex" "$tmp/p-claude" "$tmp/p-opencode"
cp "$tmp/shared/skills/personal-demo-skill.md" "$tmp/shared/skills/personal-demo-skill.asset.yml" "$proot/shared/skills/"
cat > "$proot/shared/skills/personal-pending-skill.md" <<'EOF'
---
name: personal-pending-skill
description: demo personal-pending-skill
---
# pending skill
body for the pending skill.
EOF
WAM_EXTRA='summary: pending skill for setup-test'
write_asset_manifest "$proot/shared/skills/personal-pending-skill.asset.yml" \
  personal-pending-skill skill public shared/skills/personal-pending-skill.md markdown \
  codex claude-code
sed 's/prompt_injection: low/prompt_injection: medium/' "$proot/shared/skills/personal-pending-skill.asset.yml" \
  > "$tmp/pending.asset.yml"
mv "$tmp/pending.asset.yml" "$proot/shared/skills/personal-pending-skill.asset.yml"
out=$("$setup" --apply --allow-unmerged --root "$proot" --codex-home "$tmp/p-codex" --claude-home "$tmp/p-claude" \
  --opencode-home "$tmp/p-opencode" 2>&1) || fail "setup should continue past a pending registration: $out"
# 注記は register の exit 3 の分岐でだけ出る (exit 3 の経路を通ったことの確認)
echo "$out" | grep -q "note: human review 待ちの asset があります" || fail "setup should note the pending asset: $out"
echo "$out" | grep -q "==> sync" || fail "setup should reach sync after the pending registration: $out"
[ -f "$tmp/p-codex/skills/personal-demo-skill/SKILL.md" ] || fail "the registrable codex skill should be placed: $out"
[ -f "$tmp/p-claude/skills/personal-demo-skill/SKILL.md" ] || fail "the registrable claude skill should be placed: $out"
[ ! -e "$tmp/p-codex/skills/personal-pending-skill" ] || fail "the pending codex skill must not be placed"
[ ! -e "$tmp/p-claude/skills/personal-pending-skill" ] || fail "the pending claude skill must not be placed"

# --- case 5: instruction を持つ repo の初回の配備を setup だけで行う (#571) ---
# connect は setup の中だけで走らせる (個別の connect --apply は呼ばない)。setup が connect に --apply を渡さないと、
# 所有 file と Claude の import が作られない。dry-run は何も書かず、--apply は所有 file の本文と import を作り、人が
# 書いた CLAUDE.md の本文を残す。
iroot="$tmp/instruction-root"
make_demo_repo "$iroot" instructions personal-ops instruction '# 運用ルール' '' 'setup-test の instruction の本文。'
mkdir -p "$tmp/i-codex" "$tmp/i-claude" "$tmp/i-opencode"
printf '# 手書きの指示\n\n人が書いた行。\n' > "$tmp/i-claude/CLAUDE.md"
cp "$tmp/i-claude/CLAUDE.md" "$tmp/i-claude-before.md"
out=$("$setup" --root "$iroot" --codex-home "$tmp/i-codex" --claude-home "$tmp/i-claude" --opencode-home "$tmp/i-opencode" 2>&1) \
  || fail "instruction dry-run exited non-zero: $out"
echo "$out" | grep -q "create: \[claude-code\] owned" || fail "instruction dry-run: claude owned create plan missing: $out"
echo "$out" | grep -q "add-import: \[claude-code\] import" || fail "instruction dry-run: claude import plan missing: $out"
echo "$out" | grep -q "create: \[codex\] owned" || fail "instruction dry-run: codex owned create plan missing: $out"
[ ! -e "$tmp/i-claude/agent-tools/CLAUDE.md" ] || fail "instruction dry-run wrote the claude owned file"
[ ! -e "$tmp/i-codex/AGENTS.md" ] || fail "instruction dry-run wrote the codex owned file"
cmp -s "$tmp/i-claude/CLAUDE.md" "$tmp/i-claude-before.md" || fail "instruction dry-run changed the hand-written CLAUDE.md"
out=$("$setup" --apply --allow-unmerged --root "$iroot" --codex-home "$tmp/i-codex" --claude-home "$tmp/i-claude" \
  --opencode-home "$tmp/i-opencode" 2>&1) || fail "instruction apply exited non-zero: $out"
[ -f "$tmp/i-claude/agent-tools/CLAUDE.md" ] || fail "setup --apply did not create the claude owned file: $out"
head -1 "$tmp/i-claude/agent-tools/CLAUDE.md" | grep -q "agent-tools:managed" || fail "the claude owned file has no marker"
grep -qF "setup-test の instruction の本文。" "$tmp/i-claude/agent-tools/CLAUDE.md" || fail "the claude owned file has no body"
grep -qx '@agent-tools/CLAUDE.md' "$tmp/i-claude/CLAUDE.md" || fail "setup --apply did not add the claude import: $out"
grep -qxF "人が書いた行。" "$tmp/i-claude/CLAUDE.md" || fail "setup --apply must keep the hand-written CLAUDE.md body"
[ -f "$tmp/i-codex/AGENTS.md" ] || fail "setup --apply did not create the codex owned file: $out"
head -1 "$tmp/i-codex/AGENTS.md" | grep -q "target=codex" || fail "the codex owned file has no marker"
grep -qF "setup-test の instruction の本文。" "$tmp/i-codex/AGENTS.md" || fail "the codex owned file has no body"

# --- case 6: #998 の E33。directory skill に git の無視する file があれば、setup は build で exit 1 になり、register・connect・
# sync に進まない。fixture の root は git init した独立の repo で、git は親の GIT_ の変数と user の設定を読まない ---
isolate_git_fixture_env "$tmpbase/gi-env"
groot="$tmp/gi-setup"
init_git_skill_repo "$groot"
printf '*.log\n' > "$groot/.gitignore"
echo log > "$groot/shared/skills/personal-demo/debug.log"
mkdir -p "$tmp/g-codex" "$tmp/g-claude" "$tmp/g-opencode"
rc=0
out=$("$setup" --apply --allow-unmerged --root "$groot" --codex-home "$tmp/g-codex" --claude-home "$tmp/g-claude" \
  --opencode-home "$tmp/g-opencode" 2>&1) || rc=$?
[ "$rc" -eq 1 ] || fail "E33: setup must exit 1 on an ignored file, got $rc: $out"
echo "$out" | grep -q "==> build" || fail "E33: setup should run build: $out"
echo "$out" | grep -qF "shared/skills/personal-demo/asset.yml: directory skill must not contain a file ignored by git" \
  || fail "E33: missing the ignored file error: $out"
for step in register connect sync; do
  echo "$out" | grep -q "==> $step" && fail "E33: setup must stop before $step: $out"
done
[ ! -e "$groot/generated" ] || fail "E33: nothing should be generated"
for home in "$tmp/g-codex" "$tmp/g-claude" "$tmp/g-opencode"; do
  [ -z "$(ls -A "$home")" ] || fail "E33: the tool home must stay empty: $home"
done

echo "ok: setup-test passed"
