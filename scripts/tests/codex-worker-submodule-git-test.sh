#!/bin/sh
# personal-codex-worker-run が clone で走らせる git に付ける、submodule の中を見ない指定 (#1088) の self-test。
# 照合を通した後に登録が足された形を作り、起動・回収・退避・公開前の検査のどれでも、登録先の中で git が起動しないことを
# git の trace で見る。照合を効かせた形で、各入口が止まることも見る。
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$script_dir/lib/test-helpers.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
ruby "$script_dir/lib/codex-worker-submodule-git-test.rb" "$repo_root" "$tmp"
