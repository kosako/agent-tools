#!/bin/sh
# personal-changed-scope-qa が指紋の材料を読む git に付ける、submodule の中を見ない指定 (#1093) の self-test。
# 登録された submodule の中で git が起動しないことを、git の trace で見る。登録された commit の変更は、今までどおり scope に
# 数えることと、submodule の無い repository の指紋が指定の有無で変わらないことも見る。
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$script_dir/lib/test-helpers.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
# 大半が hook と git の待ちなので、組ごとに並べて走らせる。どれか 1 つでも落ちたら落とす。
pids=
for group in inner head moved unborn commits before registered plain; do
  ruby "$script_dir/lib/changed-scope-qa-submodule-test.rb" "$repo_root" "$tmp" "$group" &
  pids="$pids $!"
done
failed=0
for pid in $pids; do
  wait "$pid" || failed=1
done
[ "$failed" -eq 0 ] || fail "changed-scope-qa submodule self-test"
echo "ok: changed-scope-qa submodule self-test"
