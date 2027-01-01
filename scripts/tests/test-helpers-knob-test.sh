#!/bin/sh
# test-helpers.sh が source のときに test の knob を外すことの self-test (#571)。
# 親の環境に test の knob (FAKE_*・INJECT_*・SAFE_RUN_INJECT*・STATE_INTERRUPT*・PACKET_*・AGENT_TOOLS_TEST_CHECK_*・
# WAM_EXTRA・REPORT_TZ・RECORD_DIR) と、実際の記録の場所を指す AGENT_TOOLS_TOOL_CALL_RECORD_DIR、GIT_ で始まる git の変数 (#1047)
# は、source の後の suite には残らない。それ以外の env (名前の似た製品の env を含む) は値ごと残す。値に改行や空白を含んでも壊れない。
# network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
helpers="$script_dir/lib/test-helpers.sh"
[ -f "$helpers" ] || { echo "FAIL: missing $helpers" >&2; exit 1; }

# 親の環境を作って、別の sh で helper を source し (helper の契約どおり script_dir を渡す)、残った knob と、
# 残すべき env の値を出す。knob は source の前に立てる。
# KNOB_TEST_MULTI の 2 行目と 3 行目は knob と git の変数の名前の形だが、別の env の値の一部 (その名前の env は無い)。
multi='line1
FAKE_NOT_A_VAR=1
GIT_NOT_A_VAR=1'
out=$(env FAKE_GH_RC=1 FAKE_CODEX_RC_VERSION=1 'FAKE_SPACED=a b' WAM_EXTRA='extra: 1' REPORT_TZ=EST5 RECORD_DIR=/tmp/x \
  INJECT_RMDIR_ERROR=Interrupt SAFE_RUN_INJECT=hang SAFE_RUN_INJECT_GO=/tmp/go STATE_INTERRUPT=before-rename \
  PACKET_ENVELOPE_NUMBER=07 PACKET_READER_ARGS=/tmp/args PACKET_COPY=copy AGENT_TOOLS_TEST_CHECK_FAIL=1 \
  PACKET_TEST_BODY=body PACKET_RENAME_LOG=/tmp/rename \
  AGENT_TOOLS_CHECKS_CONFIG=/tmp/checks AGENT_TOOLS_TOOL_CALL_RECORD_DIR=/tmp/records \
  GIT_DIR=/tmp/parent/.git GIT_WORK_TREE=/tmp/parent GIT_INDEX_FILE='/tmp/parent index' GIT_CONFIG_GLOBAL=/tmp/parent.gitconfig \
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=user.name GIT_CONFIG_VALUE_0=parent GIT_AUTHOR_NAME=parent GITHUB_TEST_KEEP=kept \
  KNOB_TEST_KEEP=kept KNOB_TEST_MULTI="$multi" script_dir="$script_dir" sh -c '
  set -eu
  . "$1"
  for v in FAKE_GH_RC FAKE_CODEX_RC_VERSION FAKE_SPACED WAM_EXTRA REPORT_TZ RECORD_DIR INJECT_RMDIR_ERROR SAFE_RUN_INJECT \
    SAFE_RUN_INJECT_GO STATE_INTERRUPT PACKET_ENVELOPE_NUMBER PACKET_READER_ARGS PACKET_COPY AGENT_TOOLS_TEST_CHECK_FAIL \
    PACKET_TEST_BODY PACKET_RENAME_LOG \
    AGENT_TOOLS_TOOL_CALL_RECORD_DIR _th_knob GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_CONFIG_GLOBAL GIT_CONFIG_COUNT \
    GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_AUTHOR_NAME uige_var uige_vars; do
    eval "[ -z \"\${$v+x}\" ]" || printf "left: %s\n" "$v"
  done
  printf "keep=%s %s\n" "${KNOB_TEST_KEEP-}" "${GITHUB_TEST_KEEP-}"
  printf "product=%s\n" "${AGENT_TOOLS_CHECKS_CONFIG-}"
  printf "multi=%s\n" "${KNOB_TEST_MULTI-}"
' sh "$helpers")

expected="keep=kept kept
product=/tmp/checks
multi=$multi"
if [ "$out" != "$expected" ]; then
  echo "FAIL: test-helpers.sh did not clear the test knobs (or changed other env). got:" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi

# git の変数の一覧を作れないとき (ruby が失敗する) は、source の時点で理由を出して止まる。後の行 (最初の git) へ進まない (#1047)。
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
printf '#!/bin/sh\nexit 3\n' > "$tmp/bin/ruby"
chmod 755 "$tmp/bin/ruby"
set +e
out=$(env PATH="$tmp/bin:$PATH" GIT_DIR=/tmp/parent/.git script_dir="$script_dir" sh -c '. "$1"; echo reached' sh "$helpers" 2>&1)
rc=$?
set -e
if [ "$rc" -ne 1 ] || [ "$out" != "FAIL: GIT_ で始まる環境変数の一覧を作れない" ]; then
  echo "FAIL: test-helpers.sh should stop when it cannot list the git variables (rc=$rc): $out" >&2
  exit 1
fi

echo "ok: test-helpers-knob"
