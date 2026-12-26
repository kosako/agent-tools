#!/bin/sh
# 運用 instruction の本文の大きさが、下の RECORDED_BYTES と同じことを検査する (#1062)。
# この本文は、すべての project のすべての session が毎回読む。大きさが変わる PR では RECORDED_BYTES の行も変わるので、増えた量が
# 差分に数字で出る。上限ではない。増やしてよいかは、PR の本文に書いた理由を review で見る。
# 測るのは source の byte 数。配備した file は、管理用の行と手元の断片の分だけ大きい。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
source_md="$script_dir/../../shared/instructions/personal-operating-rules.md"

RECORDED_BYTES=32512

# $1 の file の大きさが RECORDED_BYTES と違えば、差と直し方を stderr に出して 1 を返す。
check_size() {
  actual=$(($(wc -c < "$1")))
  if [ "$actual" -eq "$RECORDED_BYTES" ]; then return 0; fi
  cat >&2 <<EOF
運用 instruction の大きさが、記録の $RECORDED_BYTES byte から $actual byte に変わった (差 $(printf '%+d' "$((actual - RECORDED_BYTES))") byte)。
1. 増えたときは、場面の限られる手順を skill か docs に置けないかを見る。
2. scripts/tests/instruction-size-test.sh の RECORDED_BYTES を $actual に直す。
3. 増えたときは、増やす理由を PR の本文に書く。
EOF
  return 1
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 検査そのものを、記録より 1 byte 大きい file と小さい file で確かめる。
for diff in +1 -1; do
  head -c "$((RECORDED_BYTES + diff))" /dev/zero > "$tmp/sample"
  if check_size "$tmp/sample" 2> "$tmp/err"; then
    echo "FAIL: 記録と $diff byte 違う file が通った" >&2
    exit 1
  fi
  grep -qF "差 $diff byte" "$tmp/err" || { echo "FAIL: 差 ($diff) が出ない: $(cat "$tmp/err")" >&2; exit 1; }
done

check_size "$source_md" || { echo "FAIL: instruction-size-test" >&2; exit 1; }

echo "ok: instruction-size-test ($RECORDED_BYTES byte)"
