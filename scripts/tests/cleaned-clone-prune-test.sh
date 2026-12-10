#!/bin/sh
# shared/scripts/personal-cleaned-clone-prune.rb の self-test (#939)。一時 dir に置き場 (<名前>-clones と、main worktree の代わりの
# directory) を作り、期待値の表 (docs/cleaned-clone-prune.md の E01〜E30) の行ごとに、その行を見る case を置く。表に無い決めごと
# (device の違い、lstat できない entry、--days の両端など) は X の行として同じ docs に載せる。時刻は script を library として
# 読み込み、CleanedClonePrune.now を差し替えて固定する (now = 2026-12-10 12:00:00 UTC)。判定の後・削除の前の差し替え (E29) は、
# test の driver が remove_candidate などを差し替えて差し込む。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src="$repo_root/shared/scripts/personal-cleaned-clone-prune.rb"
doc="$repo_root/docs/cleaned-clone-prune.md"
[ -f "$src" ] || fail "missing $src"
[ -f "$doc" ] || fail "missing $doc"

tmp=$(mktemp -d)
# 権限を落とした fixture が残っても消せるように、権限を戻してから消す。
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

NOW=20261210T120000Z
USAGE='usage: personal-cleaned-clone-prune [--days N] [--apply] <clones dir>'
is_root=no
[ "$(id -u)" -ne 0 ] || is_root=yes

# driver: script を library として読み込み、now を固定し、seam に応じて差し込みを作ってから main を呼ぶ。
# 使い方: ruby driver.rb <script> <now> <seam> <seam の entry> <seam の外の dir> -- <script の引数>...
cat > "$tmp/driver.rb" <<'EOF'
require "delegate"
script, stamp, seam, seam_entry, seam_outside, sep, *args = ARGV
abort "driver: missing --" unless sep == "--"
require script
m = /\A(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z\z/.match(stamp) or abort "driver: bad now"
fixed = Time.utc(*m.captures.map(&:to_i))
CleanedClonePrune.define_singleton_method(:now) { fixed }

# 判定の後・削除の前に path を差し替える。差し替えは 1 回だけ。
module Swap
  def self.run(kind, cleaned, name, outside, original)
    clones = File.dirname(cleaned)
    entry = File.join(cleaned, name)
    case kind
    when "swap-cleaned-link"
      File.rename(cleaned, File.join(clones, ".cleaned-moved"))
      File.symlink(outside, cleaned)
    when "swap-cleaned-dir"
      moved = File.join(clones, ".cleaned-moved")
      File.rename(cleaned, moved)
      Dir.mkdir(cleaned)
      File.rename(File.join(moved, name), entry)
    when "swap-entry-dir"
      File.rename(entry, File.join(clones, "moved-away"))
      Dir.mkdir(entry)
      File.write(File.join(entry, "marker"), "new\n")
    when "swap-entry-link"
      File.rename(entry, File.join(clones, "moved-away"))
      File.symlink(outside, entry)
    when "swap-entry-reused-inode"
      # symlink に差し替え、その lstat が控えた device と inode を返すようにする (inode の番号の再利用の代わり)。
      File.rename(entry, File.join(clones, "moved-away"))
      File.symlink(outside, entry)
      hook = Module.new do
        define_method(:lstat) do |path|
          stat = super(path)
          path == entry ? ReusedInode.new(stat, original) : stat
        end
      end
      File.singleton_class.prepend(hook)
    when "swap-clones-moved"
      Swap.move_clones(clones, outside)
    else
      abort "driver: unknown swap #{kind}"
    end
  end

  # <clones dir> を同じ親の moved-clones へ移し、元の path に target への symlink を置く。target が moved-clones なら、
  # 同じ置き場 (.cleaned と entry の inode は変わらない) を symlink 越しに指す。
  def self.move_clones(clones, target)
    File.rename(clones, File.join(File.dirname(clones), "moved-clones"))
    File.symlink(target, clones)
  end
end

# lstat の dev を 1 つ足して返す stat (mount point の代わり)。
class OtherDev < SimpleDelegator
  def dev
    __getobj__.dev + 1
  end
end

# lstat の device と inode を、控えた stat の値にして返す stat。
class ReusedInode < SimpleDelegator
  def initialize(stat, original)
    super(stat)
    @original = original
  end

  def dev
    @original.dev
  end

  def ino
    @original.ino
  end
end

case seam
when "none"
  nil
when /\Aswap-/
  swapped = false
  hook = Module.new do
    define_method(:remove_candidate) do |place, entry|
      if !swapped && entry.name == seam_entry.b
        swapped = true
        Swap.run(seam, place.cleaned, entry.name, seam_outside, entry.stat)
      end
      super(place, entry)
    end
  end
  CleanedClonePrune.singleton_class.prepend(hook)
when "clones-before-cleaned"
  # <clones dir> の最初の lstat の後、.cleaned の検査の前に、置き場を symlink に差し替える。
  hook = Module.new do
    define_method(:check_cleaned) do |clones, cleaned|
      Swap.move_clones(clones, seam_outside)
      super(clones, cleaned)
    end
  end
  CleanedClonePrune.singleton_class.prepend(hook)
when "clones-during-list"
  # .cleaned の一覧を読んだ直後に、置き場を symlink に差し替える。
  swapped = false
  hook = Module.new do
    define_method(:children) do |path, *rest|
      names = super(path, *rest)
      if !swapped && File.basename(path) == ".cleaned"
        swapped = true
        Swap.move_clones(File.dirname(path), seam_outside)
      end
      names
    end
  end
  Dir.singleton_class.prepend(hook)
when "list-swap"
  # .cleaned の一覧を読んだ直後に、.cleaned を別の directory に差し替える。
  swapped = false
  hook = Module.new do
    define_method(:children) do |path, *rest|
      names = super(path, *rest)
      if !swapped && File.basename(path) == ".cleaned"
        swapped = true
        File.rename(path, File.join(File.dirname(path), ".cleaned-moved"))
        Dir.mkdir(path)
      end
      names
    end
  end
  Dir.singleton_class.prepend(hook)
when "ticking-now"
  # now を呼ぶたびに 1 日進める (始めに 1 回だけ取るなら、どの entry も固定の now で判定される)。
  calls = 0
  CleanedClonePrune.define_singleton_method(:now) do
    value = fixed + calls * 86_400
    calls += 1
    value
  end
when "other-dev"
  hook = Module.new do
    define_method(:lstat) do |path|
      stat = super(path)
      File.basename(path) == seam_entry ? OtherDev.new(stat) : stat
    end
  end
  File.singleton_class.prepend(hook)
else
  abort "driver: unknown seam #{seam}"
end
exit CleanedClonePrune.main(args)
EOF

# 1 case ごとに新しい置き場を作る。$root・$main・$clones・$cleaned・$outside を設定する。
n=0
fresh() {
  n=$((n + 1))
  root="$tmp/c$n"
  main="$root/proj"
  clones="$root/proj-clones"
  cleaned="$clones/.cleaned"
  outside="$root/outside"
  mkdir -p "$main" "$cleaned" "$outside"
  printf 'outside\n' > "$outside/keep-me"
}
# 退避先の entry (中に file を 1 つ持つ directory) を作る。
mkentry() { # $1=名前
  mkdir "$cleaned/$1"
  printf 'x\n' > "$cleaned/$1/file"
}
# driver で走らせる。exit code を $rc に、stdout を $tmp/out に、stderr を $tmp/err に残す。
# 使い方: run_seam <seam> <seam の entry> <seam の外の dir> <script の引数>...
run_seam() {
  rs_seam=$1
  rs_entry=$2
  rs_outside=$3
  shift 3
  rc=0
  ruby "$tmp/driver.rb" "$src" "$NOW" "$rs_seam" "$rs_entry" "$rs_outside" -- "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
}
# now を固定し、差し込みなしで走らせる。
run() {
  run_seam none - - "$@"
}
# 入口 (`ruby <script>`) から実時刻で走らせる。$PROGRAM_NAME の分岐と exit code の受け渡しも通る。
direct() {
  rc=0
  ruby "$src" "$@" > "$tmp/out" 2> "$tmp/err" || rc=$?
}
# exit code と stdout の全行 (この順で、これだけ) を確かめる。stderr は exit 2 なら usage の 1 行、ほかは空。
# 使い方: expect_out <label> <exit> <stdout の行>...
expect_out() {
  eo_label=$1
  eo_rc=$2
  shift 2
  [ "$rc" = "$eo_rc" ] || fail "$eo_label: expected exit $eo_rc, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"
  printf '%s\n' "$@" > "$tmp/want"
  cmp -s "$tmp/want" "$tmp/out" || fail "$eo_label: stdout differs: $(diff "$tmp/want" "$tmp/out" || true)"
  if [ "$eo_rc" = 2 ]; then
    printf '%s\n' "$USAGE" > "$tmp/want-err"
    cmp -s "$tmp/want-err" "$tmp/err" || fail "$eo_label: stderr must be the usage line: $(cat "$tmp/err")"
  else
    [ ! -s "$tmp/err" ] || fail "$eo_label: stderr must be empty: $(cat "$tmp/err")"
  fi
}
must_exist() { # $1=label $2=path
  [ -e "$2" ] || [ -L "$2" ] || fail "$1: $2 must remain"
}
must_be_gone() { # $1=label $2=path
  if [ -e "$2" ] || [ -L "$2" ]; then fail "$1: $2 must be gone"; fi
}
# 引数の誤りで止まり、置き場の古い entry が残ることを確かめる (--apply を付けて走らせる)。
# 使い方: expect_usage <label> <理由> <script の引数>...
expect_usage() {
  eu_label=$1
  eu_reason=$2
  shift 2
  direct "$@"
  expect_out "$eu_label" 2 "prune: stopped (引数の誤り: $eu_reason)"
}

OLD=123-20261125T120000Z      # 15 日前
OLD2=124-20261125T120000Z     # 15 日前

# ---- E01: 既定は dry-run。消す候補を出すだけで、何も消さない -------------------------------------
fresh
mkentry "$OLD"
tree_snapshot "$clones" > "$tmp/before"
run "$clones"
expect_out "E01 dry-run" 0 "would-delete: $OLD (15 日)" "prune: dry-run (消す候補 1、残す 0)"
tree_snapshot "$clones" > "$tmp/after"
cmp -s "$tmp/before" "$tmp/after" || fail "E01 dry-run: nothing may change: $(diff "$tmp/before" "$tmp/after" || true)"

# ---- E02: --apply で対象だけを消す ---------------------------------------------------------------
fresh
mkentry "$OLD"
run --apply "$clones"
expect_out "E02 apply" 0 "deleted: $OLD (15 日)" "prune: applied (消した 1、残した 0、失敗 0)"
must_be_gone "E02 apply" "$cleaned/$OLD"
must_exist "E02 apply" "$cleaned"
must_exist "E02 apply" "$main"

# E02 の続き: 残す entry と並んでいても、消すのは候補だけ。option の順は問わない。
fresh
mkentry "$OLD"
mkentry 125-20261209T120000Z
mkentry notes
run "$clones" --apply
expect_out "E02 apply among others" 0 \
  "deleted: $OLD (15 日)" \
  "keep: 125-20261209T120000Z (14 日以内)" \
  "keep: notes (名前の形が違う)" \
  "prune: applied (消した 1、残した 2、失敗 0)"
must_be_gone "E02 apply among others" "$cleaned/$OLD"
must_exist "E02 apply among others" "$cleaned/125-20261209T120000Z/file"
must_exist "E02 apply among others" "$cleaned/notes/file"

# ---- E03: 末尾に改行のある名前は形が違う。1 行に escape して出す ----------------------------------
fresh
# 行の頭に合う形 (`^` や `$`) では通ってしまう名前を 2 つ置く (末尾の改行と、先頭の行)。
ruby -e 'Dir.mkdir(File.join(ARGV[0], ARGV[1] + "\n")); Dir.mkdir(File.join(ARGV[0], "x\n" + ARGV[1]))' "$cleaned" "$OLD"
run --apply "$clones"
expect_out "E03 newline name" 0 \
  'keep: "123-20261125T120000Z\n" (名前の形が違う)' \
  'keep: "x\n123-20261125T120000Z" (名前の形が違う)' \
  "prune: applied (消した 0、残した 2、失敗 0)"
ruby -e 'exit(File.directory?(File.join(ARGV[0], ARGV[1] + "\n")) && File.directory?(File.join(ARGV[0], "x\n" + ARGV[1])) ? 0 : 1)' \
  "$cleaned" "$OLD" || fail "E03 newline name: the entries must remain"

# ---- E04 / E05 / X03: 暦として在りえない時刻は残す ------------------------------------------------
fresh
mkentry 123-20260230T120000Z
run --apply "$clones"
expect_out "E04 Feb 30" 0 "keep: 123-20260230T120000Z (名前の時刻が暦として正しくない)" "prune: applied (消した 0、残した 1、失敗 0)"
must_exist "E04 Feb 30" "$cleaned/123-20260230T120000Z/file"

fresh
mkentry 123-20261125T120060Z
run --apply "$clones"
expect_out "E05 leap second" 0 "keep: 123-20261125T120060Z (名前の時刻が暦として正しくない)" "prune: applied (消した 0、残した 1、失敗 0)"
must_exist "E05 leap second" "$cleaned/123-20261125T120060Z/file"

fresh
mkentry 123-20261325T120000Z
mkentry 124-20261125T240000Z
run --apply "$clones"
expect_out "X03 month 13 and hour 24" 0 \
  "keep: 123-20261325T120000Z (名前の時刻が暦として正しくない)" \
  "keep: 124-20261125T240000Z (名前の時刻が暦として正しくない)" \
  "prune: applied (消した 0、残した 2、失敗 0)"

# ---- E06 / E07 / E08: issue は先頭が 0 でない 9 桁までの正の整数 ----------------------------------
fresh
mkentry 0-20261125T120000Z
run --apply "$clones"
expect_out "E06 issue 0" 0 "keep: 0-20261125T120000Z (名前の形が違う)" "prune: applied (消した 0、残した 1、失敗 0)"
must_exist "E06 issue 0" "$cleaned/0-20261125T120000Z/file"

fresh
mkentry 001-20261125T120000Z
run --apply "$clones"
expect_out "E07 leading zero" 0 "keep: 001-20261125T120000Z (名前の形が違う)" "prune: applied (消した 0、残した 1、失敗 0)"
must_exist "E07 leading zero" "$cleaned/001-20261125T120000Z/file"

fresh
mkentry 1234567890-20261125T120000Z
mkentry 123456789-20261125T120000Z
run --apply "$clones"
expect_out "E08 issue digits" 0 \
  "deleted: 123456789-20261125T120000Z (15 日)" \
  "keep: 1234567890-20261125T120000Z (名前の形が違う)" \
  "prune: applied (消した 1、残した 1、失敗 0)"
must_exist "E08 issue digits" "$cleaned/1234567890-20261125T120000Z/file"

# ---- E09 / E10: 未来の時刻は 5 分を超えたら理由を分ける ---------------------------------------------
fresh
mkentry 123-20261210T120500Z
mkentry 124-20261210T120501Z
run "$clones"
expect_out "E09/E10 future" 0 \
  "keep: 123-20261210T120500Z (14 日以内)" \
  "keep: 124-20261210T120501Z (名前の時刻が 5 分を超えて未来)" \
  "prune: dry-run (消す候補 0、残す 2)"

# ---- E11 / E12 / E13: N × 24 時間の境目。ちょうどは残し、1 秒過ぎたら消す ---------------------------
fresh
mkentry 123-20261126T120000Z
run --apply "$clones"
expect_out "E11 exactly 14 days" 0 "keep: 123-20261126T120000Z (14 日以内)" "prune: applied (消した 0、残した 1、失敗 0)"
must_exist "E11 exactly 14 days" "$cleaned/123-20261126T120000Z/file"

fresh
mkentry 123-20261126T120001Z
run --apply "$clones"
expect_out "E12 one second short" 0 "keep: 123-20261126T120001Z (14 日以内)" "prune: applied (消した 0、残した 1、失敗 0)"

fresh
mkentry 123-20261126T115959Z
run --apply "$clones"
expect_out "E13 one second over" 0 "deleted: 123-20261126T115959Z (14 日)" "prune: applied (消した 1、残した 0、失敗 0)"
must_be_gone "E13 one second over" "$cleaned/123-20261126T115959Z"

# ---- E14: 経った日数は名前の時刻だけで決め、mtime は見ない -----------------------------------------
fresh
mkentry "$OLD"
mkentry 125-20261209T120000Z
ruby -e 't = Time.utc(2026, 12, 10, 12); File.utime(t, t, ARGV[0])' "$cleaned/$OLD"
ruby -e 't = Time.utc(2000, 1, 1); File.utime(t, t, ARGV[0])' "$cleaned/125-20261209T120000Z"
run "$clones"
expect_out "E14 mtime" 0 \
  "would-delete: $OLD (15 日)" \
  "keep: 125-20261209T120000Z (14 日以内)" \
  "prune: dry-run (消す候補 1、残す 1)"

# ---- E15: symlink の entry は残し、指す先も消さない ------------------------------------------------
fresh
mkdir "$outside/target"
printf 'x\n' > "$outside/target/file"
ln -s "$outside/target" "$cleaned/$OLD"
run --apply "$clones"
expect_out "E15 symlink entry" 0 "keep: $OLD (symlink)" "prune: applied (消した 0、残した 1、失敗 0)"
[ -L "$cleaned/$OLD" ] || fail "E15 symlink entry: the link must remain"
must_exist "E15 symlink entry" "$outside/target/file"

# ---- E16 / E17: directory でない entry は残す -----------------------------------------------------
fresh
printf 'x\n' > "$cleaned/$OLD"
run --apply "$clones"
expect_out "E16 regular file" 0 "keep: $OLD (directory でない)" "prune: applied (消した 0、残した 1、失敗 0)"
[ -f "$cleaned/$OLD" ] || fail "E16 regular file: the file must remain"

fresh
mkfifo "$cleaned/$OLD"
run --apply "$clones"
expect_out "E17 fifo" 0 "keep: $OLD (directory でない)" "prune: applied (消した 0、残した 1、失敗 0)"
[ -p "$cleaned/$OLD" ] || fail "E17 fifo: the fifo must remain"

# ---- E18: entry の中の symlink は link として消し、指す先は残す ------------------------------------
fresh
mkentry "$OLD"
ln -s "$outside" "$cleaned/$OLD/link-out"
mkdir "$cleaned/$OLD/sub"
ln -s "$outside/keep-me" "$cleaned/$OLD/sub/link-file"
run --apply "$clones"
expect_out "E18 inner symlink" 0 "deleted: $OLD (15 日)" "prune: applied (消した 1、残した 0、失敗 0)"
must_be_gone "E18 inner symlink" "$cleaned/$OLD"
must_exist "E18 inner symlink" "$outside/keep-me"
[ "$(cat "$outside/keep-me")" = outside ] || fail "E18 inner symlink: the target must not change"

# ---- E19: .cleaned が無ければ、消すものは無い ---------------------------------------------------
fresh
rmdir "$cleaned"
direct "$clones"
expect_out "E19 no .cleaned (dry-run)" 0 "prune: dry-run (消す候補 0、残す 0)"
direct --apply "$clones"
expect_out "E19 no .cleaned (apply)" 0 "prune: applied (消した 0、残した 0、失敗 0)"
must_be_gone "E19 no .cleaned" "$cleaned"

# ---- E20 / E21 / E22: .cleaned を検査できなければ、何も消さずに止まる --------------------------------
fresh
rmdir "$cleaned"
mkdir "$outside/$OLD"
ln -s "$outside" "$cleaned"
direct --apply "$clones"
expect_out "E20 .cleaned symlink" 1 "prune: stopped (.cleaned が symlink)"
must_exist "E20 .cleaned symlink" "$outside/$OLD"

fresh
rmdir "$cleaned"
printf 'x\n' > "$cleaned"
direct --apply "$clones"
expect_out "E21 .cleaned file" 1 "prune: stopped (.cleaned が directory でない)"
[ -f "$cleaned" ] || fail "E21 .cleaned file: the file must remain"

if [ "$is_root" = no ]; then
  fresh
  mkentry "$OLD"
  chmod 300 "$cleaned"
  direct --apply "$clones"
  chmod 700 "$cleaned"
  expect_out "E22 unreadable .cleaned" 1 "prune: stopped (.cleaned を列挙できない (Errno::EACCES))"
  must_exist "E22 unreadable .cleaned" "$cleaned/$OLD/file"
else
  echo "skip: E22 unreadable .cleaned (root)"
fi

# ---- E23〜E28 / X07: 引数の誤り。何も見ずに exit 2 -------------------------------------------------
fresh
mkentry "$OLD"
rc=0
(cd "$root" && ruby "$src" --apply proj-clones) > "$tmp/out" 2> "$tmp/err" || rc=$?
expect_out "E23 relative path" 2 "prune: stopped (引数の誤り: <clones dir> が絶対 path でない)"
must_exist "E23 relative path" "$cleaned/$OLD/file"

expect_usage "E24 missing path" "<clones dir> が symlink でない directory でない" --apply "$root/missing-clones"

mkdir "$root/link"
ln -s "$clones" "$root/link-clones"
expect_usage "E25 symlink clones dir" "<clones dir> が symlink でない directory でない" --apply "$root/link-clones"
must_exist "E25 symlink clones dir" "$cleaned/$OLD/file"

expect_usage "E26 .cleaned given" "<clones dir> の名前が <名前>-clones の形でない" --apply "$cleaned"
expect_usage "E26 main worktree given" "<clones dir> の名前が <名前>-clones の形でない" --apply "$main"
mkdir "$root/-clones"
expect_usage "E26 bare -clones" "<clones dir> の名前が <名前>-clones の形でない" --apply "$root/-clones"
must_exist "E26" "$cleaned/$OLD/file"

for bad in 0 366 -1 014 +14 1_4 ' 14' 14x; do
  expect_usage "E27 --days '$bad'" "--days は 1〜365 の整数" --days "$bad" --apply "$clones"
done
expect_usage "E27 --days without a value" "--days は 1〜365 の整数" --apply "$clones" --days
must_exist "E27" "$cleaned/$OLD/file"

expect_usage "E28 trailing slash" "<clones dir> の末尾に / がある" --apply "$clones/"
expect_usage "E28 dot element" "<clones dir> に空・.・.. の要素がある" --apply "$root/./proj-clones"
expect_usage "E28 dot-dot element" "<clones dir> に空・.・.. の要素がある" --apply "$root/c/../proj-clones"
expect_usage "E28 empty element" "<clones dir> に空・.・.. の要素がある" --apply "$root//proj-clones"
must_exist "E28" "$cleaned/$OLD/file"

mkdir -p "$root/orphan-clones/.cleaned/$OLD"
expect_usage "X07 no main worktree" "<clones dir> から -clones を除いた main worktree が symlink でない directory でない" \
  --apply "$root/orphan-clones"
must_exist "X07 no main worktree" "$root/orphan-clones/.cleaned/$OLD"
printf 'x\n' > "$root/filemain"
mkdir -p "$root/filemain-clones/.cleaned/$OLD"
expect_usage "X07 main worktree is a file" "<clones dir> から -clones を除いた main worktree が symlink でない directory でない" \
  --apply "$root/filemain-clones"

expect_usage "X12 unknown option" "知らない option" --force "$clones"
expect_usage "X12 no clones dir" "<clones dir> を 1 つだけ渡す" --apply
expect_usage "X12 two clones dirs" "<clones dir> を 1 つだけ渡す" "$clones" "$clones"
expect_usage "X12 --apply twice" "--apply が 2 回ある" --apply --apply "$clones"
expect_usage "X12 --days twice" "--days が 2 回ある" --days 3 --days 4 "$clones"
must_exist "X12" "$cleaned/$OLD/file"

# ---- E29: 判定の後・削除の前の差し替えは failed にして、外を消さない ---------------------------------
# .cleaned を外への symlink に差し替える (外にも同じ名前の entry を置く)
fresh
mkentry "$OLD"
mkdir "$outside/$OLD"
printf 'outside\n' > "$outside/$OLD/file"
run_seam swap-cleaned-link "$OLD" "$outside" --apply "$clones"
expect_out "E29 .cleaned to symlink" 1 "failed: $OLD (.cleaned が判定の後に差し替わった)" "prune: applied (消した 0、残した 0、失敗 1)"
must_exist "E29 .cleaned to symlink" "$outside/$OLD/file"
must_exist "E29 .cleaned to symlink" "$clones/.cleaned-moved/$OLD/file"

# .cleaned を別の directory に差し替え、entry はそのまま移す (entry の inode は同じ)
fresh
mkentry "$OLD"
run_seam swap-cleaned-dir "$OLD" - --apply "$clones"
expect_out "E29 .cleaned to another dir" 1 "failed: $OLD (.cleaned が判定の後に差し替わった)" "prune: applied (消した 0、残した 0、失敗 1)"
must_exist "E29 .cleaned to another dir" "$cleaned/$OLD/file"

# entry を別の directory に差し替える
fresh
mkentry "$OLD"
run_seam swap-entry-dir "$OLD" - --apply "$clones"
expect_out "E29 entry to another dir" 1 "failed: $OLD (判定の後に差し替わった)" "prune: applied (消した 0、残した 0、失敗 1)"
must_exist "E29 entry to another dir" "$cleaned/$OLD/marker"
must_exist "E29 entry to another dir" "$clones/moved-away/file"

# entry を外への symlink に差し替える
fresh
mkentry "$OLD"
run_seam swap-entry-link "$OLD" "$outside" --apply "$clones"
expect_out "E29 entry to symlink" 1 "failed: $OLD (判定の後に差し替わった)" "prune: applied (消した 0、残した 0、失敗 1)"
[ -L "$cleaned/$OLD" ] || fail "E29 entry to symlink: the link must remain"
must_exist "E29 entry to symlink" "$outside/keep-me"

# 差し替えは 1 つ目の entry だけで、2 つ目は消す (差し替えの後も続ける)
fresh
mkentry "$OLD"
mkentry "$OLD2"
run_seam swap-entry-dir "$OLD" - --apply "$clones"
expect_out "E29 continue after a swap" 1 \
  "failed: $OLD (判定の後に差し替わった)" \
  "deleted: $OLD2 (15 日)" \
  "prune: applied (消した 1、残した 0、失敗 1)"
must_be_gone "E29 continue after a swap" "$cleaned/$OLD2"

# <clones dir> の最初の lstat の後、.cleaned の検査の前に、置き場を別の置き場への symlink に差し替える (review の must の場面)
fresh
mkentry "$OLD"
mkdir -p "$root/other-clones/.cleaned/$OLD"
printf 'other\n' > "$root/other-clones/.cleaned/$OLD/file"
run_seam clones-before-cleaned - "$root/other-clones" --apply "$clones"
expect_out "E29 clones dir to another place before the .cleaned check" 1 \
  "prune: stopped (<clones dir> が .cleaned の検査の間に差し替わった)"
must_exist "E29 clones dir to another place before the .cleaned check" "$root/other-clones/.cleaned/$OLD/file"
must_exist "E29 clones dir to another place before the .cleaned check" "$root/moved-clones/.cleaned/$OLD/file"

# 列挙の直後に、置き場を移して元の path に symlink を置く (.cleaned と entry の inode は変わらないので、置き場の照合だけが気づく)
fresh
mkentry "$OLD"
run_seam clones-during-list - "$root/moved-clones" --apply "$clones"
expect_out "E29 clones dir moved during listing" 1 "prune: stopped (<clones dir> が列挙の間に差し替わった)"
must_exist "E29 clones dir moved during listing" "$root/moved-clones/.cleaned/$OLD/file"

# 消す直前に、置き場を移して元の path に symlink を置く。残りの entry も同じ照合で failed になる
fresh
mkentry "$OLD"
mkentry "$OLD2"
run_seam swap-clones-moved "$OLD" "$root/moved-clones" --apply "$clones"
expect_out "E29 clones dir moved before deletion" 1 \
  "failed: $OLD (<clones dir> が判定の後に差し替わった)" \
  "failed: $OLD2 (<clones dir> が判定の後に差し替わった)" \
  "prune: applied (消した 0、残した 0、失敗 2)"
must_exist "E29 clones dir moved before deletion" "$root/moved-clones/.cleaned/$OLD/file"
must_exist "E29 clones dir moved before deletion" "$root/moved-clones/.cleaned/$OLD2/file"

# ---- E30: 途中で消せなくても戻さず、failed にして残りを続ける ----------------------------------------
if [ "$is_root" = no ]; then
  fresh
  mkentry 100-20261101T000000Z
  mkdir "$cleaned/100-20261101T000000Z/locked"
  printf 'x\n' > "$cleaned/100-20261101T000000Z/locked/file"
  chmod 500 "$cleaned/100-20261101T000000Z/locked"
  mkentry 200-20261101T000000Z
  run --apply "$clones"
  chmod 700 "$cleaned/100-20261101T000000Z/locked"
  # 失敗の errno は Ruby の版で違いうる。2.6 では ENOTEMPTY になることを測った (FileUtils が子の unlink の失敗の後に親の
  # rmdir を試し、その失敗で例外を置き換える)。子の失敗をそのまま上げる版では EACCES になるので、どちらも同じ失敗として
  # 1 つの形にそろえてから比べる。
  sed 's/^\(failed: 100-20261101T000000Z (消せない (Errno::\)ENOTEMPTY))$/\1EACCES))/' "$tmp/out" > "$tmp/out.norm"
  mv "$tmp/out.norm" "$tmp/out"
  expect_out "E30 partial failure" 1 \
    "failed: 100-20261101T000000Z (消せない (Errno::EACCES))" \
    "deleted: 200-20261101T000000Z (39 日)" \
    "prune: applied (消した 1、残した 0、失敗 1)"
  must_exist "E30 partial failure" "$cleaned/100-20261101T000000Z/locked/file"
  must_be_gone "E30 partial failure" "$cleaned/200-20261101T000000Z"
  # 次の実行では、残った entry を名前と種類からもう一度判定して消す
  run --apply "$clones"
  expect_out "E30 next run" 0 "deleted: 100-20261101T000000Z (39 日)" "prune: applied (消した 1、残した 0、失敗 0)"
  must_be_gone "E30 next run" "$cleaned/100-20261101T000000Z"
else
  echo "skip: E30 partial failure (root)"
fi

# ---- X01: device が .cleaned と違う entry (mount point) は残す ---------------------------------------
fresh
mkentry "$OLD"
mkentry "$OLD2"
run_seam other-dev "$OLD" - --apply "$clones"
expect_out "X01 other device" 0 \
  "keep: $OLD (device が .cleaned と違う (mount point))" \
  "deleted: $OLD2 (15 日)" \
  "prune: applied (消した 1、残した 1、失敗 0)"
must_exist "X01 other device" "$cleaned/$OLD/file"

# ---- X02: lstat できない entry は残す ------------------------------------------------------------
if [ "$is_root" = no ]; then
  fresh
  mkentry "$OLD"
  mkentry 125-20261209T120000Z
  chmod 600 "$cleaned"
  run --apply "$clones"
  chmod 700 "$cleaned"
  expect_out "X02 lstat fails" 0 \
    "keep: $OLD (lstat できない (Errno::EACCES))" \
    "keep: 125-20261209T120000Z (14 日以内)" \
    "prune: applied (消した 0、残した 2、失敗 0)"
  must_exist "X02 lstat fails" "$cleaned/$OLD/file"
else
  echo "skip: X02 lstat fails (root)"
fi

# ---- X04: 大文字小文字だけ違う .CLEANED は .cleaned として扱わない ------------------------------------
fresh
rmdir "$cleaned"
mkdir "$clones/.CLEANED"
mkdir "$clones/.CLEANED/$OLD"
direct --apply "$clones"
if [ -d "$cleaned" ]; then
  # 大文字小文字を区別しない file system では lstat が通るので、一覧の名前で止まる
  expect_out "X04 .CLEANED (case-insensitive)" 1 "prune: stopped (<clones dir> の一覧に .cleaned という名前が無い)"
else
  expect_out "X04 .CLEANED (case-sensitive)" 0 "prune: applied (消した 0、残した 0、失敗 0)"
fi
must_exist "X04 .CLEANED" "$clones/.CLEANED/$OLD"

# ---- X05 / X06: --days の両端 ---------------------------------------------------------------------
fresh
mkentry 1-20261209T120000Z
mkentry 2-20261209T115959Z
run --days 1 "$clones"
expect_out "X05 --days 1" 0 \
  "keep: 1-20261209T120000Z (1 日以内)" \
  "would-delete: 2-20261209T115959Z (1 日)" \
  "prune: dry-run (消す候補 1、残す 1)"

fresh
mkentry 1-20251210T120000Z
mkentry 2-20251210T115959Z
run --days 365 "$clones"
expect_out "X06 --days 365" 0 \
  "keep: 1-20251210T120000Z (365 日以内)" \
  "would-delete: 2-20251210T115959Z (365 日)" \
  "prune: dry-run (消す候補 1、残す 1)"

# ---- X08: 入口から実時刻で走らせる (dry-run と --apply) ----------------------------------------------
fresh
mkentry 1-20000101T000000Z
direct "$clones"
[ "$rc" = 0 ] || fail "X08 entrypoint: expected exit 0, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"
[ "$(sed -n '1s/ ([0-9]* 日)$//p' "$tmp/out")" = "would-delete: 1-20000101T000000Z" ] || fail "X08 entrypoint: $(cat "$tmp/out")"
[ "$(sed -n '2p' "$tmp/out")" = "prune: dry-run (消す候補 1、残す 0)" ] || fail "X08 entrypoint: $(cat "$tmp/out")"
[ ! -s "$tmp/err" ] || fail "X08 entrypoint: stderr must be empty: $(cat "$tmp/err")"
must_exist "X08 entrypoint" "$cleaned/1-20000101T000000Z/file"
direct --apply "$clones"
[ "$rc" = 0 ] || fail "X08 entrypoint apply: expected exit 0, got $rc: $(cat "$tmp/out")"
must_be_gone "X08 entrypoint apply" "$cleaned/1-20000101T000000Z"

# ---- X09: C locale と、日本語を含む path と名前 ------------------------------------------------------
jp="$tmp/日本語の置き場"
mkdir -p "$jp/proj" "$jp/proj-clones/.cleaned/1-20000101T000000Z" "$jp/proj-clones/.cleaned/日本語"
rc=0
LC_ALL=C LANG=C LC_CTYPE=C ruby "$src" --apply "$jp/proj-clones" > "$tmp/out" 2> "$tmp/err" || rc=$?
[ "$rc" = 0 ] || fail "X09 C locale: expected exit 0, got $rc: $(cat "$tmp/out") $(cat "$tmp/err")"
[ "$(sed -n '1s/ ([0-9]* 日)$//p' "$tmp/out")" = "deleted: 1-20000101T000000Z" ] || fail "X09 C locale: $(cat "$tmp/out")"
[ "$(sed -n '2p' "$tmp/out")" = "keep: 日本語 (名前の形が違う)" ] || fail "X09 C locale: $(cat "$tmp/out")"
[ ! -s "$tmp/err" ] || fail "X09 C locale: stderr must be empty: $(cat "$tmp/err")"
must_exist "X09 C locale" "$jp/proj-clones/.cleaned/日本語"

# ---- X10 / X11: 表示できない文字・" ・\ を含む名前と、UTF-8 として読めない名前は dump で 1 行に出す --------
fresh
ruby -e 'd = ARGV[0]; ["a\"b", "a\\b", "a\tb", "a\u{202E}b"].each { |n| Dir.mkdir(File.join(d, n)) }' "$cleaned"
run "$clones"
# 名前の byte の順 (tab < " < \ < U+202E)。期待の \ は変数で組む。
bs='\'
expect_out "X10 escaped names" 0 \
  'keep: "a\tb" (名前の形が違う)' \
  'keep: "a\"b" (名前の形が違う)' \
  'keep: "a\\b" (名前の形が違う)' \
  "keep: \"a${bs}u202Eb\" (名前の形が違う)" \
  "prune: dry-run (消す候補 0、残す 4)"

fresh
if ruby -e 'Dir.mkdir(File.join(ARGV[0], "a\xFFb".b))' "$cleaned" 2> /dev/null; then
  run "$clones"
  expect_out "X11 invalid UTF-8 name" 0 'keep: "a\xFFb" (名前の形が違う)' "prune: dry-run (消す候補 0、残す 1)"
else
  # APFS のように名前を作れない file system では、表示の処理だけを library で見る。
  shown=$(ruby -e 'require ARGV[0]; puts CleanedClonePrune.display("a\xFFb".b)' "$src")
  [ "$shown" = '"a\xFFb"' ] || fail "X11 invalid UTF-8 name (library): got $shown"
fi

# ---- X13: 列挙の間に .cleaned が差し替わったら、何も消さずに止まる -------------------------------------
fresh
mkentry "$OLD"
run_seam list-swap - - --apply "$clones"
expect_out "X13 swap during listing" 1 "prune: stopped (.cleaned が列挙の間に差し替わった)"
must_exist "X13 swap during listing" "$clones/.cleaned-moved/$OLD/file"

# ---- X14: entry は名前の byte の順に出す ----------------------------------------------------------
fresh
i=20
while [ "$i" -ge 1 ]; do
  mkentry "$i-20261209T120000Z"
  i=$((i - 1))
done
run "$clones"
i=1
while [ "$i" -le 20 ]; do
  printf 'keep: %s-20261209T120000Z (14 日以内)\n' "$i"
  i=$((i + 1))
done | LC_ALL=C sort > "$tmp/want-order"
printf 'prune: dry-run (消す候補 0、残す 20)\n' >> "$tmp/want-order"
[ "$rc" = 0 ] || fail "X14 byte order: expected exit 0, got $rc"
cmp -s "$tmp/want-order" "$tmp/out" || fail "X14 byte order: $(diff "$tmp/want-order" "$tmp/out" || true)"

# ---- X15: 今は始めに 1 回だけ取る ------------------------------------------------------------------
fresh
mkentry 1-20261127T000000Z
mkentry 2-20261127T000000Z
run_seam ticking-now - - "$clones"
expect_out "X15 now is read once" 0 \
  "keep: 1-20261127T000000Z (14 日以内)" \
  "keep: 2-20261127T000000Z (14 日以内)" \
  "prune: dry-run (消す候補 0、残す 2)"

# ---- X16 / X17: <clones dir> を列挙できない、.cleaned を lstat できないときは止まる ---------------------
if [ "$is_root" = no ]; then
  fresh
  mkentry "$OLD"
  chmod 300 "$clones"
  direct --apply "$clones"
  chmod 700 "$clones"
  expect_out "X16 unreadable clones dir" 1 "prune: stopped (<clones dir> を列挙できない (Errno::EACCES))"
  must_exist "X16 unreadable clones dir" "$cleaned/$OLD/file"

  fresh
  mkentry "$OLD"
  chmod 600 "$clones"
  direct --apply "$clones"
  chmod 700 "$clones"
  expect_out "X17 .cleaned lstat fails" 1 "prune: stopped (.cleaned を lstat できない (Errno::EACCES))"
  must_exist "X17 .cleaned lstat fails" "$cleaned/$OLD/file"
else
  echo "skip: X16 / X17 unreadable clones dir (root)"
fi

# ---- X18: device と inode が同じでも、symlink に変わった entry は消さない -----------------------------
# inode の番号が再利用された場合の代わりに、差し替えた symlink の lstat が控えた device と inode を返すようにする。
fresh
mkentry "$OLD"
run_seam swap-entry-reused-inode "$OLD" "$outside" --apply "$clones"
expect_out "X18 reused inode" 1 "failed: $OLD (判定の後に差し替わった)" "prune: applied (消した 0、残した 0、失敗 1)"
[ -L "$cleaned/$OLD" ] || fail "X18 reused inode: the link must remain"
must_exist "X18 reused inode" "$outside/keep-me"
must_exist "X18 reused inode" "$clones/moved-away/file"

# ---- X19: 誰でも書ける .cleaned。sticky bit が無ければ消さずに failed、あれば消す --------------------------
fresh
mkentry "$OLD"
chmod 777 "$cleaned"
run --apply "$clones"
expect_out "X19 world-writable .cleaned" 1 "failed: $OLD (消せない (ArgumentError))" "prune: applied (消した 0、残した 0、失敗 1)"
must_exist "X19 world-writable .cleaned" "$cleaned/$OLD/file"
chmod 1777 "$cleaned"
run --apply "$clones"
expect_out "X19 sticky .cleaned" 0 "deleted: $OLD (15 日)" "prune: applied (消した 1、残した 0、失敗 0)"
must_be_gone "X19 sticky .cleaned" "$cleaned/$OLD"
chmod 700 "$cleaned"

# ---- docs: 表の行と test の case の対応表に、全部の行がある ----------------------------------------------
for id in E01 E02 E03 E04 E05 E06 E07 E08 E09 E10 E11 E12 E13 E14 E15 E16 E17 E18 E19 E20 \
  E21 E22 E23 E24 E25 E26 E27 E28 E29 E30 X01 X02 X03 X04 X05 X06 X07 X08 X09 X10 X11 X12 X13 X14 X15 X16 X17 X18 X19; do
  grep -q "^| $id |" "$doc" || fail "docs: the mapping table has no row for $id"
done

echo "ok: cleaned-clone-prune self-test passed"
