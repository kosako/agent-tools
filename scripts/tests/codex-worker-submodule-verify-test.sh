#!/bin/sh
# personal-codex-worker-preflight の、登録された submodule が無いことの照合 (#1088) の self-test。
# 起動前の検査 (validate_clone) と回収前の照合 (verify_git_snapshot) の関数を直接呼ぶ。登録は mode 160000 の entry で作る。
# 実 HOME と network には触れない。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
src="$repo_root/shared/scripts/personal-codex-worker-preflight.rb"
[ -f "$src" ] || fail "missing $src"

tmp=$(cd -P "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$tmp"' EXIT

ruby --disable-gems -r"$script_dir/lib/check_helper" "$script_dir/lib/codex-worker-submodule-verify-test.rb" "$src" "$tmp"
