#!/bin/sh
# setup.sh が --apply の前に行う、配る元の照合 (#1094) の self-test。docs の「前の版へ戻す」の手順も、docs の sh の block を
# 読み出して走らせる。repo と tool home は一時 directory に作り、実際の tool home には触れない。network access なし。
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$script_dir/lib/test-helpers.sh"
tmp=$(mktemp -d)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
# 組ごとに別の directory を使うので、並べて走らせる。どれか 1 つでも落ちたら落とす。
pids=
for group in stop unknown go rollback; do
  ruby "$script_dir/lib/setup-source-test.rb" "$repo_root" "$tmp" "$group" &
  pids="$pids $!"
done
failed=0
for pid in $pids; do
  wait "$pid" || failed=1
done
[ "$failed" -eq 0 ] || fail "setup source self-test"
echo "ok: setup source self-test"
