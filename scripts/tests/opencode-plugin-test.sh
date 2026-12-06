#!/bin/sh
# shared/plugins/personal-agent-tools.js (OpenCode plugin, #295 PR 1 / PR 2) の self-test。
# build.sh で tmp の最小 fixture から生成した plugin (marker 行つき) を node で import し、
# server(fakeCtx, {timeoutMs, termGraceMs}) が返す hooks 経由で safe-gh の注記、品質ループ (fast-edit-check /
# changed-scope-qa)、fail-open、timeout の止め方 (#467。TERM → 猶予 → KILL)、init の目印の行 (#343) を確かめる
# (node 側: lib/opencode-plugin-test.mjs)。
# hook script は shared/scripts の実物を tmp の home に置いて呼ぶ。check は tmp の git repo と記録つきの
# fake を使う。目印の行の build_id の期待値は、生成物の 1 行目を実装の PluginMarker.owned で読んだ値。
# 実物の tool home も network も使わない。node が無ければ fail にする (skip にしない)。
# node の case は 2 つの pass (既定と、構文の自動判定の無い Node の再現) で走らせ、2 つを並べる (#910)。
# 生成物は ESM 構文の .js なので、隣に {"type":"module"} の package.json を置いてモジュール形式を明示し、
# Node の構文の自動判定と祖先の package.json に頼らない (#396)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
build="$script_dir/../build.sh"
node_cases="$script_dir/lib/opencode-plugin-test.mjs"
hook_source="$repo_root/shared/scripts/personal-safe-gh-hook.rb"
fast_edit_source="$repo_root/shared/scripts/personal-fast-edit-check.rb"
qa_source="$repo_root/shared/scripts/personal-changed-scope-qa.rb"
# 実物の hook は同じ dir の personal-safe-run の子として check を起動する (#467)
safe_run_source="$repo_root/shared/scripts/personal-safe-run.rb"
plugin_marker_lib="$repo_root/scripts/lib/plugin_marker.rb"

command -v node >/dev/null 2>&1 || fail "node is required (the plugin cases run with node)"
for source in "$hook_source" "$fast_edit_source" "$qa_source" "$safe_run_source"; do
  [ -f "$source" ] || fail "missing hook script source: $source"
done

tmp=$(mktemp -d)
default_pid=
no_detect_pid=
# 中断で抜けるとき (node の 2 つの pass を待ち終える前) だけ、まだ走っている pass を止め、そこまでの log を出す
# (どの case で止まったかを残すため)。fail で抜けるときは両方を待ち終えて pid を消してあるので、止めない。
cleanup() {
  if [ -n "$default_pid$no_detect_pid" ]; then
    for cl_pid in $default_pid $no_detect_pid; do kill "$cl_pid" 2>/dev/null || :; done
    for cl_log in "$tmp/node-default.log" "$tmp/node-no-detect.log"; do
      if [ -f "$cl_log" ]; then
        echo "interrupted; the output of ${cl_log##*/} so far:"
        cat "$cl_log"
      fi
    done
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# 回帰 (#396): fixture の祖先に {"type":"commonjs"} の package.json を置く。plugin の隣の宣言 (2.) が
# 無ければ、Node の版によらず import が SyntaxError で落ちる。
printf '{"type":"commonjs"}\n' > "$tmp/package.json"

# --- 1. 実 asset を最小 fixture に写して build し、marker 行つきの生成物を得る ---
fixture="$tmp/fixture"
mkdir -p "$fixture/shared/plugins"
cp "$repo_root/shared/plugins/personal-agent-tools.js" \
  "$repo_root/shared/plugins/personal-agent-tools.asset.yml" \
  "$fixture/shared/plugins/"

"$build" --root "$fixture" > "$tmp/build.out" 2>&1 \
  || fail "build of the plugin fixture should pass: $(cat "$tmp/build.out")"
grep -q "built: generated/opencode/plugins/personal-agent-tools.js" "$tmp/build.out" \
  || fail "build did not report the plugin artifact: $(cat "$tmp/build.out")"
generated="$fixture/generated/opencode/plugins/personal-agent-tools.js"
[ -f "$generated" ] || fail "missing generated plugin"
head -1 "$generated" | grep -q '^/\* agent-tools:managed v=1 repo=agent-tools name=personal-agent-tools target=opencode artifact_kind=plugin ' \
  || fail "generated plugin must start with the plugin marker: $(head -1 "$generated")"
# 目印の行 (#343) が載せるべき build_id。plugin の JS の解析ではなく、実装の Ruby の解析で読む。
build_id=$(ruby -r"$plugin_marker_lib" -e '
  marker = PluginMarker.owned(File.binread(ARGV[0]), target: "opencode", name: "personal-agent-tools")
  abort "the generated plugin has no marker of its own" if marker.nil?
  puts marker["build_id"]
' "$generated") || fail "cannot read the build_id of the generated plugin"
printf '%s\n' "$build_id" | grep -Eq '^sha256:[0-9a-f]{64}$' \
  || fail "the generated marker must carry a full sha256 build_id: $build_id"
echo "ok build fixture"

# --- 2. node の case (入口経由。HOME は node 側が case ごとに tmp へ向ける) ---
# import する生成物の隣に {"type":"module"} の package.json を置いて、モジュール形式を明示する (#396)。
printf '{"type":"module"}\n' > "$fixture/generated/opencode/plugins/package.json"
# 既定の pass と、構文の自動判定の無い Node の再現の pass (flag を受け付ける Node のときだけ) を並べて走らせる
# (#910)。どちらも待ちが主で、書き込みは pass ごとの work dir の中だけ (生成物は読むだけ)。出力は pass ごとの log
# に取り、両方を待ってから決まった順に出す。片方が落ちても、もう片方は止めずに最後まで走らせる (途中で止めると、
# node 側の題材の後片付けが飛ぶ)。止めるのは、待ち終える前に test が中断されたときだけ (下の trap)。
mkdir -p "$tmp/work"
node "$node_cases" "$generated" "$hook_source" "$fast_edit_source" "$qa_source" "$tmp/work" "$build_id" "$plugin_marker_lib" "$safe_run_source" \
  > "$tmp/node-default.log" 2>&1 &
default_pid=$!
if no_detect=$(node_options_without_detect_module); then
  mkdir -p "$tmp/work-no-detect"
  NODE_OPTIONS=$no_detect node "$node_cases" "$generated" "$hook_source" "$fast_edit_source" "$qa_source" "$tmp/work-no-detect" "$build_id" "$plugin_marker_lib" "$safe_run_source" \
    > "$tmp/node-no-detect.log" 2>&1 &
  no_detect_pid=$!
else
  no_detect=
fi
default_status=0
wait "$default_pid" || default_status=$?
default_pid=
no_detect_status=0
if [ -n "$no_detect" ]; then
  wait "$no_detect_pid" || no_detect_status=$?
  no_detect_pid=
fi
cat "$tmp/node-default.log"
[ -z "$no_detect" ] || cat "$tmp/node-no-detect.log"
[ "$default_status" -eq 0 ] || fail "node cases failed"
if [ -n "$no_detect" ]; then
  [ "$no_detect_status" -eq 0 ] || fail "node cases failed without the syntax detection (NODE_OPTIONS=$no_detect)"
  echo "ok node cases without the syntax detection"
else
  echo "skip: node cases without the syntax detection (this node does not accept --no-experimental-detect-module in NODE_OPTIONS)"
fi

echo "all opencode-plugin tests passed"
