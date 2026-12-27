#!/bin/sh
# build → register → connect → sync を一括実行する一発 setup。
# 既定は dry-run (connect/sync は plan 表示のみ・tool home に書き込まない。
# build/register は dry-run でも generated/ と catalog を更新する)。
# 実環境へ反映するには --apply を付ける。初回 install と更新の両方に使える
# (connect は冪等なので毎回通して無害)。
# --apply は、配る元の作業ツリーが手元の origin/main の先端と同じだと確かめてから始める (#1094)。違えば exit 1、判定
# できなければ exit 2 で、build を含めて何も書かずに止まる。--allow-unmerged を付けたときだけ、理由を出して続ける。
# Spec: docs/install-and-usage.md
# 依存: macOS 標準 Ruby と git。network access なし。
set -eu

script_dir=$(CDPATH= cd -P -- "$(dirname -- "$0")" && pwd -P)

usage() {
  echo "usage: setup.sh [--apply] [--allow-unmerged] [--root DIR] [--codex-home DIR] [--claude-home DIR] [--opencode-home DIR] [--quiet]"
  echo "  build → register → connect → sync を通しで実行する。"
  echo "  既定は dry-run (tool home には書き込まない。generated/ と catalog は毎回更新する)。"
  echo "  --apply で connect/sync を実環境 (tool home) に反映する。配る元が手元の origin/main と同じでなければ止まる。"
  echo "  --allow-unmerged で、同じでなくても続ける (前の版へ戻すときと、test 用の home に配るとき)。"
}

apply=""
allow_unmerged=""
root=""
quiet=""
codex_home=""
claude_home=""
opencode_home=""

while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=1 ;;
    --allow-unmerged) allow_unmerged=1 ;;
    --root) [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }; root=$2; shift ;;
    --quiet) quiet=1 ;;
    --codex-home) [ $# -ge 2 ] || { usage >&2; exit 2; }; codex_home=$2; shift ;;
    --claude-home) [ $# -ge 2 ] || { usage >&2; exit 2; }; claude_home=$2; shift ;;
    --opencode-home) [ $# -ge 2 ] || { usage >&2; exit 2; }; opencode_home=$2; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

# 照合と全部の段に、同じ root を渡す (symlink と .. の読み方の違いで、別の directory を指さないようにする)。省いたときも、
# この setup.sh のある checkout をここで決めて渡す。
script_root=$(CDPATH= cd -P -- "$script_dir/.." && pwd -P)
root=$(CDPATH= cd -P -- "${root:-$script_root}" 2>/dev/null && pwd -P) || { echo "setup.sh: --root の directory を読めません" >&2; exit 2; }

# 配る元の照合。exit 0 = 同じ / 1 = 違う / 2 = 判定できない。それ以外の終わり方と、理由の行が無い終わり方 (ruby は起動の
# 失敗や例外でも exit 1 になる) も、判定できないとする。
source_rc=0
source_line=$(ruby "$script_dir/lib/source_state.rb" "$script_root" "$root") || source_rc=$?
[ -n "$source_line" ] || source_rc=2
case $source_rc in
  0) echo "source: $source_line (手元の origin/main と同じ)" ;;
  1) source_line="配る元が手元の origin/main と同じでない: $source_line" ;;
  *) source_rc=2; source_line="配る元が手元の origin/main と同じかを判定できない: ${source_line:-理由なし}" ;;
esac
if [ "$source_rc" -ne 0 ]; then
  if [ -n "$allow_unmerged" ]; then
    echo "note: source: $source_line (--allow-unmerged で続けます)"
  elif [ -n "$apply" ]; then
    echo "setup.sh: $source_line" >&2
    echo "何も書かずに止まりました。main を pull した変更の無い checkout から実行し直してください (docs/install-and-usage.md の「配る元の照合」)。" >&2
    exit "$source_rc"
  else
    echo "note: source: $source_line (--apply は、このままでは止まります)"
  fi
fi

# 各 sub-script を、正しく quote された引数で呼ぶ。文字列連結 + 語分割は path に
# 空白 (例: "Application Support") や glob 文字が入ると壊れるため使わない。
# set -- で positional params を組み立て "$@" で渡す (POSIX sh で配列の代替)。
# with_opencode_home は sync だけ 1 にする: connect は instruction を配らない opencode の home を
# 受け取らない (--opencode-home を渡すと unknown option で exit 2, #295)。
# 5 番目の引数は、そのまま足す固定の flag (build の --prune)。runtime の値は渡さない。
#   run <script> <with_homes:0|1> <with_opencode_home:0|1> <with_apply:0|1> [flag]
run() {
  _script=$1
  _with_homes=$2
  _with_opencode_home=$3
  _with_apply=$4
  _flag=${5-}
  set -- --root "$root"
  [ -n "$quiet" ] && set -- "$@" --quiet
  if [ "$_with_homes" = 1 ]; then
    [ -n "$codex_home" ] && set -- "$@" --codex-home "$codex_home"
    [ -n "$claude_home" ] && set -- "$@" --claude-home "$claude_home"
  fi
  [ "$_with_opencode_home" = 1 ] && [ -n "$opencode_home" ] && set -- "$@" --opencode-home "$opencode_home"
  [ "$_with_apply" = 1 ] && [ -n "$apply" ] && set -- "$@" --apply
  [ -n "$_flag" ] && set -- "$@" "$_flag"
  "$script_dir/$_script" "$@"
}

echo "==> build"
# --prune で、shared/ から消えた asset の generated/ の残骸 (git ignore の生成物) を消す。消さないと status と doctor
# が stale と出し続ける (#424)。tool home の配置物は消さない (撤去は sync --prune の明示の操作。下の sync は prune
# しない)。残った配置物は status と doctor が orphan として出す。
run build.sh 0 0 0 --prune

echo "==> register"
# register は、承認が要るのに有効な承認が無い entry があると exit 3 を返す。これは致命ではない
# (catalog は書かれ、sync は registered のものだけ配置する) ので継続する。
# build の gate fail (1) や他の異常はそのまま伝播させる。
register_rc=0
run register.sh 0 0 0 || register_rc=$?
if [ "$register_rc" -ne 0 ] && [ "$register_rc" -ne 3 ]; then
  exit "$register_rc"
fi
[ "$register_rc" -eq 3 ] && echo "note: human review 待ちの asset があります (registered のものだけ配置されます)"

echo "==> connect${apply:+ (apply)}"
run connect.sh 1 0 1

echo "==> sync${apply:+ (apply)}"
run sync.sh 1 1 1

if [ -z "$apply" ]; then
  echo
  if [ "$source_rc" -eq 0 ]; then
    echo "dry-run のみ・実環境には書き込んでいません。反映するには --apply を付けて再実行してください。"
  elif [ -n "$allow_unmerged" ]; then
    echo "dry-run のみ・実環境には書き込んでいません。反映するには --apply と --allow-unmerged を付けて再実行してください。"
  else
    echo "dry-run のみ・実環境には書き込んでいません。--apply は、上の note: source: の理由が残っている間は止まります。"
  fi
fi
