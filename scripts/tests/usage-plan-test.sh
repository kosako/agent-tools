#!/bin/sh
# personal-usage-plan.rb の self-test (#941)。
# 配備と同じ layout (拡張子なしの名前で 1 つの directory に置く) に copy し、同じ directory に偽の personal-usage-reader
# (reader-out.json の中身を出し、reader-rc の exit code で終わる。起動されたら reader-called を作る) を置いて CLI として
# 起動する。HOME と XDG_STATE_HOME は一時 dir に向け、実物の ~/.local/state には触れない。時刻の境目 (期限ちょうど、
# 24 時間ちょうど、7 日、5 分) は、配備した copy を library として読み込み、UsagePlan.now を差し替えて見る。
# case の名前の頭の [NN] は、#941 の期待値の表の行 (docs/usage-plan.md の「test」の対応表)。[x] は表の外の契約。
# 引数で script の source を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

src=${1:-"$repo_root/shared/scripts/personal-usage-plan.rb"}
[ -f "$src" ] || fail "missing $src"
umask 022

tmp=$(mktemp -d)
holder_pid=
waiter_pid=
# 止まらなかった holder と待つ側を止め、権限を落とした fixture も消せるように戻す。
cleanup() {
  for p in $holder_pid $waiter_pid; do kill -9 "$p" 2>/dev/null || :; done
  chmod -R u+rwx "$tmp" 2>/dev/null || :
  rm -rf "$tmp"
}
trap cleanup EXIT

deploy="$tmp/deploy"
mkdir -p "$deploy" "$tmp/cwd"
cp "$src" "$deploy/personal-usage-plan"
chmod +x "$deploy/personal-usage-plan"
plan="$deploy/personal-usage-plan"
cat > "$deploy/personal-usage-reader" <<'EOF'
#!/bin/sh
d=$(dirname "$0")
: > "$d/reader-called"
if [ -f "$d/reader-out.json" ]; then cat "$d/reader-out.json"; fi
rc=0
if [ -f "$d/reader-rc" ]; then rc=$(cat "$d/reader-rc"); fi
exit "$rc"
EOF
chmod +x "$deploy/personal-usage-reader"

home="$tmp/home"
state="$tmp/state"
dir="$state/agent-tools"
file="$dir/usage-plan.json"
lock="$dir/usage-plan.json.lock"
outside="$tmp/outside"
mkdir -p "$home" "$state" "$outside"
root_user=false
[ "$(id -u)" -ne 0 ] || root_user=true

# ---- helpers ----------------------------------------------------------------------

# tpl <file> <template>: template の @+N@ / @-N@ を、今から N 秒後 / 前の ISO 8601 に置き換えて書く。
tpl() {
  ruby -rtime -e 'now = Time.now; File.write(ARGV[0], ARGV[1].gsub(/@([+-]\d+)@/) { (now + Integer($1)).iso8601 })' "$1" "$2"
}

# plan_tpl <template>: 設定 file を書く。
plan_tpl() {
  mkdir -p "$dir"
  tpl "$file" "$1"
}

# reader_tpl <template>: 偽の reader の出力を決め、exit code を 0 に戻す。
reader_tpl() {
  tpl "$deploy/reader-out.json" "$1"
  rm -f "$deploy/reader-rc"
}

reader_rc() {
  printf '%s\n' "$1" > "$deploy/reader-rc"
}

# reader_weekly <codex の週の reset> <claude-code の週の reset>: 両方の tool に 5h (1 時間後) と週の window がある出力。
reader_weekly() {
  reader_tpl '{"tools":[{"tool":"claude-code","available":true,"stale":false,"limits":[{"window":"5h","resets_at":"@+3600@","observed_at":"@+0@"},{"window":"weekly","resets_at":"@'"$2"'@","observed_at":"@+0@"}]},{"tool":"codex","available":true,"stale":false,"limits":[{"window":"5h","resets_at":"@+3600@","observed_at":"@+0@"},{"window":"weekly","resets_at":"@'"$1"'@","observed_at":"@+0@"}]}]}'
}

# 一時 dir の設定と偽の reader の状態を空に戻す。
fresh() {
  chmod -R u+rwx "$state" "$outside" 2>/dev/null || :
  rm -rf "$state" "$outside"
  mkdir -p "$state" "$outside"
  rm -f "$deploy/reader-called" "$deploy/reader-rc" "$deploy/reader-out.json"
}

run_plan() {
  set +e
  env HOME="$home" XDG_STATE_HOME="$state" "$plan" "$@" </dev/null >"$tmp/out" 2>"$tmp/err"
  rc=$?
  set -e
  out=$(cat "$tmp/out")
  err=$(cat "$tmp/err")
}

# run_env <env の引数...> <command...>: env を替えて起動する (cwd は空の $tmp/cwd)。
run_env() {
  set +e
  (cd "$tmp/cwd" && env "$@" </dev/null >"$tmp/out" 2>"$tmp/err")
  rc=$?
  set -e
  out=$(cat "$tmp/out")
  err=$(cat "$tmp/err")
}

cat > "$tmp/assert.rb" <<'RUBY'
# expect の式を評価する。j = stdout の 1 行の JSON、f = 設定 file の JSON (無ければ nil)、r = 偽の reader の出力。
require "json"
require "time"
_label, expr, out_path, file_path, reader_path = ARGV
def parse(path)
  File.file?(path) ? JSON.parse(File.read(path)) : nil
rescue JSON::ParserError, SystemCallError
  :broken
end
lines = File.read(out_path).lines
j = lines.size == 1 && lines[0].end_with?("\n") ? JSON.parse(lines[0]) : :not_one_line
f = parse(file_path)
r = parse(reader_path)
weekly = ->(tool) { r["tools"].find { |x| x["tool"] == tool }["limits"].find { |l| l["window"] == "weekly" }["resets_at"] }
t = ->(s) { Time.iso8601(s) }
exit(eval(expr) ? 0 : 1)
RUBY

# expect <label> <exit> <Ruby の式>: exit code と、j・f・r・weekly・t への式 (assert.rb)。stderr は空。
expect() {
  [ "$rc" -eq "$2" ] || fail "$1: exit $rc, want $2: out=$out err=$err"
  [ ! -s "$tmp/err" ] || fail "$1: stderr must be empty: $err"
  ruby "$tmp/assert.rb" "$1" "$3" "$tmp/out" "$file" "$deploy/reader-out.json" ||
    fail "$1: ($3) does not hold: out=$out file=$(cat "$file" 2>/dev/null || echo absent)"
}

expect_none() {
  expect "$1" 3 'j == { "status" => "none", "reason" => "'"$2"'" }'
}

# dir_snapshot <dir> [<除く path>]: dir の下の path・mode・inode・大きさ・中身の sha256 (symlink は指す先) を 1 行ずつ出す。
# 除く path を渡したときは、その path と完全に一致する項目だけを出さない (名前が同じでも、ほかの場所の項目は出す)。権限を
# 落とした file も、inode と大きさで置き換えを見分ける (tree_snapshot は読めない file で止まるため、この test だけの形)。
dir_snapshot() {
  ruby -rdigest -e '
    root, skip = ARGV
    Dir.glob(File.join(root, "**", "*"), File::FNM_DOTMATCH).sort.each do |path|
      next if %w[. ..].include?(File.basename(path)) || path == skip
      st = File.lstat(path)
      body = if st.symlink?
               "-> #{File.readlink(path)}"
             elsif st.file?
               begin
                 Digest::SHA256.file(path).hexdigest
               rescue SystemCallError
                 "unreadable"
               end
             else
               "-"
             end
      puts [path[root.length..-1], st.mode.to_s(8), st.ino, st.file? ? st.size : "-", body].join(" ")
    end
  ' "$@"
}

# snap [lock]: state と outside の中を控える。same_state <label>: 控えと同じか (中身、mode、置き換え、増えた file を見る)。
# lock を渡したときは、控えの時点で無かった設定 directory 直下の lock file (書く操作が作ってよい) だけを、state の比較から
# 除く。控えの時点であった lock file と、outside の中は、除かずに比べる (#997)。
snap() {
  sn_skip=
  if [ "${1:-}" = lock ] && [ ! -e "$lock" ] && [ ! -L "$lock" ]; then
    sn_skip=$lock
  fi
  dir_snapshot "$state" ${sn_skip:+"$sn_skip"} > "$tmp/snap.before"
  dir_snapshot "$outside" > "$tmp/outside.before"
}
same_state() {
  dir_snapshot "$state" ${sn_skip:+"$sn_skip"} > "$tmp/snap.after"
  cmp -s "$tmp/snap.before" "$tmp/snap.after" ||
    fail "$1: the state dir changed: $(diff "$tmp/snap.before" "$tmp/snap.after" || :)"
  dir_snapshot "$outside" > "$tmp/outside.after"
  cmp -s "$tmp/outside.before" "$tmp/outside.after" ||
    fail "$1: files outside the state dir changed: $(diff "$tmp/outside.before" "$tmp/outside.after" || :)"
}

# refuse <label> <reason> <引数...>: 拒んで exit 1、設定 file を変えない (作ってよいのは、無かった lock file だけ)。
refuse() {
  rf_label=$1
  rf_reason=$2
  shift 2
  snap lock
  run_plan "$@"
  expect "$rf_label" 1 'j == { "status" => "refused", "reason" => "'"$rf_reason"'" }'
  same_state "$rf_label"
}

# usage_error <label> <引数...>: exit 2、stdout は空、理由は stderr に 1 行、state を変えず (lock file も作らない)、reader も
# 起動しない。
usage_error() {
  ue_label=$1
  shift
  snap
  rm -f "$deploy/reader-called"
  run_plan "$@"
  [ "$rc" -eq 2 ] || fail "$ue_label: exit $rc, want 2: out=$out err=$err"
  [ ! -s "$tmp/out" ] || fail "$ue_label: stdout must be empty: $out"
  [ "$(wc -l < "$tmp/err" | tr -d ' ')" = 1 ] || fail "$ue_label: want exactly one reason line on stderr: $err"
  [ ! -e "$deploy/reader-called" ] || fail "$ue_label: must not start the reader on a usage error"
  same_state "$ue_label"
}

mode_of() {
  ruby -e 'printf("%o", File.lstat(ARGV[0]).mode & 07777)' "$1"
}

# wait_for <path> <label>: path ができるまで待つ (20 秒まで)。
wait_for() {
  wf_i=0
  while [ ! -e "$1" ]; do
    wf_i=$((wf_i + 1))
    [ "$wf_i" -le 400 ] || fail "$2: timed out waiting for $1"
    sleep 0.05
  done
}

later() {
  ruby -rtime -e 'puts (Time.now + Integer(ARGV[0])).iso8601' -- "$1"
}

# later_utc <秒> <offset>: 今から N 秒後の UTC の日付と時刻に、offset の文字列をそのまま付けて出す (offset の値の検査を見る)。
later_utc() {
  ruby -rtime -e 'puts (Time.now + Integer(ARGV[0])).getutc.strftime("%Y-%m-%dT%H:%M:%S") + ARGV[1]' -- "$1" "$2"
}

w='"schema":1,"written_at":"@+0@"'
cd_drain='"codex":{"mode":"drain","expires_at":"@+172800@","source":"reset"}'
cd_save='"codex":{"mode":"save","expires_at":"@+172800@","source":"reset"}'
cc_drain='"claude-code":{"mode":"drain","expires_at":"@+172800@","source":"reset"}'
cc_save='"claude-code":{"mode":"save","expires_at":"@+172800@","source":"reset"}'
lean_codex='"lean":{"tool":"codex","scope":"simple","expires_at":"@+172800@","source":"reset"}'
lean_cc='"lean":{"tool":"claude-code","scope":"all","expires_at":"@+172800@","source":"reset"}'

# ---- 定数を固定値で pin する ------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" - "$plan" <<'RUBY'
load ARGV[0]
U = UsagePlan
check("[x] the file is 4096 bytes at most", U::MAX_BYTES == 4096)
check("[x] the longest term is 7 days", U::MAX_TERM == 7 * 86_400)
check("[x] the clock skew is 5 minutes", U::CLOCK_SKEW == 300)
check("[x] near_reset is under 24 hours", U::NEAR_RESET == 86_400)
check("[x] the lock wait is 10 seconds", U::LOCK_TIMEOUT == 10)
check("[x] exit codes", [U::EXIT_OK, U::EXIT_REFUSED, U::EXIT_USAGE, U::EXIT_NONE] == [0, 1, 2, 3])
check("[x] the order of show reasons",
      U::NONE_REASONS == %w[env symlink not-regular unreadable invalid expired absent])
exit(@failed.zero? ? 0 : 1)
RUBY

# ---- [01] file が無い ---------------------------------------------------------------
fresh
run_plan show
expect_none "[01] show without the file" absent
[ ! -e "$dir" ] || fail "[01] show must not create the directory"
mkdir -p "$dir"
: > "$lock"
run_plan show
expect_none "[01] show with the directory and the lock file but no setting file" absent

# ---- [02] 形の違う file は全体を使わない --------------------------------------------
fresh
plan_tpl "{$w,\"tools\":{$cd_drain}}"
run_plan show
expect "[02] baseline: a valid file is active" 0 'j["status"] == "active" && j["tools"].keys == ["codex"]'

invalid_case() {
  plan_tpl "$2"
  run_plan show
  expect_none "$1" invalid
}
invalid_case "[02] broken JSON" '{'
invalid_case "[02] empty file" ''
invalid_case "[02] top-level array" '[]'
invalid_case "[02] unknown top-level key" "{$w,\"tools\":{$cd_drain},\"extra\":1}"
invalid_case "[02] unknown entry key" "{$w,\"tools\":{\"codex\":{\"mode\":\"drain\",\"expires_at\":\"@+172800@\",\"source\":\"reset\",\"x\":1}}}"
invalid_case "[02] missing entry key" "{$w,\"tools\":{\"codex\":{\"mode\":\"drain\",\"expires_at\":\"@+172800@\"}}}"
invalid_case "[02] unknown tool" "{$w,\"tools\":{\"opencode\":{\"mode\":\"drain\",\"expires_at\":\"@+172800@\",\"source\":\"reset\"}}}"
invalid_case "[02] mode of the wrong type" "{$w,\"tools\":{\"codex\":{\"mode\":1,\"expires_at\":\"@+172800@\",\"source\":\"reset\"}}}"
invalid_case "[02] mode normal is not stored" "{$w,\"tools\":{\"codex\":{\"mode\":\"normal\",\"expires_at\":\"@+172800@\",\"source\":\"reset\"}}}"
invalid_case "[02] unknown source" "{$w,\"tools\":{\"codex\":{\"mode\":\"drain\",\"expires_at\":\"@+172800@\",\"source\":\"guess\"}}}"
invalid_case "[02] schema as a string" "{\"schema\":\"1\",\"written_at\":\"@+0@\",\"tools\":{$cd_drain}}"
invalid_case "[02] schema as a float" "{\"schema\":1.0,\"written_at\":\"@+0@\",\"tools\":{$cd_drain}}"
invalid_case "[02] another schema" "{\"schema\":2,\"written_at\":\"@+0@\",\"tools\":{$cd_drain}}"
invalid_case "[02] missing written_at" "{\"schema\":1,\"tools\":{$cd_drain}}"
invalid_case "[02] missing tools" "{$w,$lean_codex}"
invalid_case "[02] tools as an array" "{$w,\"tools\":[]}"
invalid_case "[02] lean as null" "{$w,\"tools\":{$cd_drain},\"lean\":null}"
invalid_case "[02] lean with an unknown tool" "{$w,\"tools\":{},\"lean\":{\"tool\":\"opencode\",\"scope\":\"all\",\"expires_at\":\"@+172800@\",\"source\":\"reset\"}}"
invalid_case "[02] lean with an unknown scope" "{$w,\"tools\":{},\"lean\":{\"tool\":\"codex\",\"scope\":\"most\",\"expires_at\":\"@+172800@\",\"source\":\"reset\"}}"
invalid_case "[02] a time without an offset" "{$w,\"tools\":{\"codex\":{\"mode\":\"drain\",\"expires_at\":\"2026-12-12T00:00:00\",\"source\":\"reset\"}}}"
invalid_case "[02] no entries" "{$w,\"tools\":{}}"
invalid_case "[02] one bad entry spoils the whole file" "{$w,\"tools\":{$cd_drain,\"claude-code\":{\"mode\":\"bogus\",\"expires_at\":\"@+172800@\",\"source\":\"reset\"}}}"
invalid_case "[02] expires_at more than 7 days after written_at" "{$w,\"tools\":{\"codex\":{\"mode\":\"drain\",\"expires_at\":\"@+604801@\",\"source\":\"reset\"}}}"
invalid_case "[02] written_at in the future" "{\"schema\":1,\"written_at\":\"@+900@\",\"tools\":{$cd_drain}}"
invalid_case "[02] the lean tool is on save (conflict)" "{$w,\"tools\":{$cd_save},$lean_codex}"
plan_tpl "{$w,\"tools\":{\"codex\":{\"mode\":\"drain\",\"expires_at\":\"@+604800@\",\"source\":\"reset\"}}}"
run_plan show
expect "[02] expires_at exactly 7 days after written_at is accepted" 0 'j["status"] == "active"'
plan_tpl "{\"schema\":1,\"written_at\":\"@-120@\",\"tools\":{$cd_save},\"lean\":{\"tool\":\"codex\",\"scope\":\"all\",\"expires_at\":\"@-60@\",\"source\":\"reset\"}}"
run_plan show
expect "[02] an expired lean is not a conflict" 0 'j["tools"]["codex"]["mode"] == "save" && j["lean"].nil?'
mkdir -p "$dir"
printf '{"schema":1,"written_at":"\377","tools":{}}' > "$file"
run_plan show
expect_none "[02] invalid UTF-8" invalid
# 不正な byte の値を、同じ key の後ろの正しい値で隠す (JSON の parser によっては後ろの値だけを残す)。
plan_tpl "{\"schema\":1,\"written_at\":\"BADBYTE\",\"written_at\":\"@+0@\",\"tools\":{$cd_drain}}"
ruby -e 's = File.binread(ARGV[0]); File.binwrite(ARGV[0], s.sub("BADBYTE", "\xFF".b))' "$file"
run_plan show
expect_none "[02] invalid UTF-8 hidden behind a duplicate key" invalid
# 4096 byte ちょうどは受け、1 byte 超えたら全体を使わない (JSON の後ろの空白で大きさを合わせる)。
pad_to() {
  ruby -e 's = File.binread(ARGV[0]); File.binwrite(ARGV[0], s + " " * (Integer(ARGV[1]) - s.bytesize))' "$file" "$1"
}
plan_tpl "{$w,\"tools\":{$cd_drain}}"
pad_to 4096
run_plan show
expect "[02] exactly 4096 bytes is accepted" 0 'j["status"] == "active"'
plan_tpl "{$w,\"tools\":{$cd_drain}}"
pad_to 4097
run_plan show
expect_none "[02] 4097 bytes is invalid" invalid

# ---- [03] symlink、regular file でない、読めない -------------------------------------
fresh
plan_tpl "{$w,\"tools\":{$cd_drain}}"
mv "$file" "$outside/real.json"
ln -s "$outside/real.json" "$file"
run_plan show
expect_none "[03] the file is a symlink" symlink
reader_weekly +259200 +172800
refuse "[03] set refuses a symlinked file" symlink set --tool claude-code --mode drain
refuse "[03] clear refuses a symlinked file" symlink clear --all
rm "$file"
ln -s "$outside/missing.json" "$file"
run_plan show
expect_none "[03] the file is a dangling symlink" symlink
refuse "[03] set refuses a dangling symlink" symlink set --tool codex --mode drain
[ ! -e "$outside/missing.json" ] || fail "[03] set must not write through a dangling symlink"

fresh
mkdir -p "$outside/at"
tpl "$outside/at/usage-plan.json" "{$w,\"tools\":{$cd_drain}}"
ln -s "$outside/at" "$dir"
run_plan show
expect_none "[03] the agent-tools directory is a symlink" symlink
reader_weekly +259200 +172800
refuse "[03] set refuses a symlinked directory" symlink set --tool claude-code --mode drain
refuse "[03] clear refuses a symlinked directory" symlink clear --tool codex

fresh
mkdir -p "$file"
run_plan show
expect_none "[03] the file is a directory" not-regular
reader_weekly +259200 +172800
refuse "[03] set refuses a file that is a directory" not-regular set --tool codex --mode drain
refuse "[03] clear refuses a file that is a directory" not-regular clear --all

fresh
mkdir -p "$dir"
mkfifo "$file"
run_plan show
expect_none "[03] the file is a FIFO (show does not hang)" not-regular

fresh
plan_tpl "{$w,\"tools\":{$cd_drain}}"
mkdir -p "$lock"
run_plan show
expect_none "[03] the lock file is a directory" not-regular
reader_weekly +259200 +172800
refuse "[03] set refuses a lock file that is a directory" not-regular set --tool claude-code --mode drain

fresh
printf 'x\n' > "$dir"
run_plan show
expect_none "[03] agent-tools is a regular file" not-regular
reader_weekly +259200 +172800
refuse "[03] set refuses when agent-tools is not a directory" not-regular set --tool codex --mode drain

if [ "$root_user" = false ]; then
  fresh
  plan_tpl "{$w,\"tools\":{$cd_drain}}"
  chmod 000 "$file"
  run_plan show
  expect_none "[03] the file is not readable" unreadable
  reader_weekly +259200 +172800
  refuse "[03] set refuses a file it cannot read (does not discard it)" unreadable set --tool claude-code --mode drain
  refuse "[03] clear refuses a file it cannot read" unreadable clear --all
  chmod 600 "$file"

  fresh
  plan_tpl "{$w,\"tools\":{$cd_drain}}"
  chmod 000 "$dir"
  run_plan show
  expect_none "[03] the directory is not searchable" unreadable
  reader_weekly +259200 +172800
  refuse "[03] set refuses a directory it cannot search" unreadable set --tool claude-code --mode drain
  refuse "[03] clear refuses a directory it cannot search" unreadable clear --all
  chmod 700 "$dir"

  # 理由の順: symlink > not-regular > unreadable > invalid。
  fresh
  plan_tpl '{'
  chmod 000 "$file"
  run_plan show
  expect_none "[03] order: unreadable comes before invalid" unreadable
  chmod 600 "$file"
  mkdir -p "$lock"
  chmod 000 "$file"
  run_plan show
  expect_none "[03] order: not-regular comes before unreadable" not-regular
  chmod 600 "$file"
else
  echo "skip: [03] unreadable cases (running as root)"
fi
fresh
plan_tpl "{$w,\"tools\":{$cd_drain}}"
mkdir -p "$lock"
mv "$file" "$outside/real.json"
ln -s "$outside/real.json" "$file"
run_plan show
expect_none "[03] order: symlink comes before not-regular" symlink
refuse "[03] clear gives the same order before taking the lock" symlink clear --all

# ---- [04] env -----------------------------------------------------------------------
fresh
reader_weekly +259200 +172800
home_file="$home/.local/state/agent-tools/usage-plan.json"
rm -rf "$home/.local"
run_env HOME="$home" XDG_STATE_HOME= "$plan" set --tool codex --mode drain
[ "$rc" -eq 0 ] || fail "[04] set with an empty XDG_STATE_HOME should use HOME/.local/state: rc=$rc out=$out err=$err"
[ -f "$home_file" ] || fail "[04] set with an empty XDG_STATE_HOME should write under HOME/.local/state"
[ ! -e "$file" ] || fail "[04] an empty XDG_STATE_HOME must not write to the XDG path"
run_env HOME="$home" XDG_STATE_HOME= "$plan" show
[ "$rc" -eq 0 ] || fail "[04] show with an empty XDG_STATE_HOME should read HOME/.local/state: rc=$rc out=$out"
run_env -u XDG_STATE_HOME HOME="$home" "$plan" show
[ "$rc" -eq 0 ] || fail "[04] show without XDG_STATE_HOME should read HOME/.local/state: rc=$rc out=$out"
run_plan show
expect_none "[04] an absolute XDG_STATE_HOME wins over HOME" absent

env_case() {
  ec_label=$1
  shift
  tree_snapshot "$home" > "$tmp/home.before"
  run_env "$@" "$plan" show
  expect "$ec_label: show" 3 'j == { "status" => "none", "reason" => "env" }'
  run_env "$@" "$plan" set --tool codex --mode drain
  expect "$ec_label: set" 1 'j == { "status" => "refused", "reason" => "env" }'
  run_env "$@" "$plan" clear --all
  expect "$ec_label: clear" 1 'j == { "status" => "refused", "reason" => "env" }'
  [ -z "$(ls -A "$tmp/cwd")" ] || fail "$ec_label: must not write under the cwd: $(ls -A "$tmp/cwd")"
  tree_snapshot "$home" > "$tmp/home.after"
  cmp -s "$tmp/home.before" "$tmp/home.after" || fail "$ec_label: must not fall back to HOME"
}
env_case "[04] a relative XDG_STATE_HOME" HOME="$home" XDG_STATE_HOME=rel/state
env_case "[04] an empty XDG_STATE_HOME and an empty HOME" HOME= XDG_STATE_HOME=
env_case "[04] an empty XDG_STATE_HOME and a relative HOME" HOME=rel/home XDG_STATE_HOME=
env_case "[04] no XDG_STATE_HOME and no HOME" -u XDG_STATE_HOME -u HOME

# ---- [06] 有効な entry の出力 --------------------------------------------------------
fresh
plan_tpl '{"schema":1,"written_at":"@-120@","tools":{"claude-code":{"mode":"save","expires_at":"@-60@","source":"reset"},"codex":{"mode":"drain","expires_at":"@+3600@","source":"reset"}},"lean":{"tool":"codex","scope":"simple","expires_at":"@+172800@","source":"user"}}'
run_plan show
expect "[06] show prints the active entries, near_reset and a one-line summary" 0 \
  'j.keys == %w[status tools lean near_reset summary] && j["status"] == "active" && j["tools"] == { "codex" => f["tools"]["codex"] } && j["lean"] == f["lean"] && j["near_reset"] == ["codex"] && j["summary"].is_a?(String) && !j["summary"].include?("\n") && j["summary"].start_with?("週の設定: codex は使い切り") && j["summary"].include?("実装は codex に寄せる (単純な作業だけ、") && !j["summary"].include?("claude-code")'

# ---- [07] 週の reset を期限にする ------------------------------------------------------
fresh
reader_weekly +259200 +172800
run_plan set --tool codex --mode drain
expect "[07] set stores the weekly reset of the tool, not the 5h one" 0 \
  'f.keys == %w[schema written_at tools] && f["tools"] == { "codex" => { "mode" => "drain", "expires_at" => weekly.("codex"), "source" => "reset" } } && j["status"] == "active" && j["tools"] == f["tools"] && j["lean"].nil?'
run_plan set --lean claude-code --scope simple
expect "[07] the lean entry takes the reset of the lean tool" 0 \
  'f["lean"] == { "tool" => "claude-code", "scope" => "simple", "expires_at" => weekly.("claude-code"), "source" => "reset" } && f["tools"].keys == ["codex"] && j["lean"] == f["lean"]'
run_plan set --tool codex --mode save
expect "[07] a second set replaces the entry of the same tool" 0 'f["tools"]["codex"]["mode"] == "save"'
# 相対 path で起動しても、同じ directory の reader を読む (CLI は起動の直後に / へ移るので、script の場所は先に決めておく)。
fresh
reader_weekly +259200 +172800
set +e
(cd "$deploy" && env HOME="$home" XDG_STATE_HOME="$state" ./personal-usage-plan set --tool codex --mode drain </dev/null >"$tmp/out" 2>"$tmp/err")
rc=$?
set -e
out=$(cat "$tmp/out")
err=$(cat "$tmp/err")
expect "[07] set started with a relative path still reads the reset from the reader next to it" 0 \
  'f["tools"]["codex"] == { "mode" => "drain", "expires_at" => weekly.("codex"), "source" => "reset" }'

# ---- [08] [09] --until ---------------------------------------------------------------
fresh
reader_weekly +259200 +172800
until_soon=$(later 86400)
run_plan set --tool codex --mode drain --until "$until_soon"
expect "[08] an --until before the reset is stored with source user" 0 \
  'f["tools"]["codex"] == { "mode" => "drain", "expires_at" => "'"$until_soon"'", "source" => "user" }'
until_late=$(later 432000)
run_plan set --lean codex --scope all --until "$until_late"
expect "[09] an --until after the reset keeps the reset (source reset)" 0 \
  'f["lean"]["expires_at"] == weekly.("codex") && f["lean"]["source"] == "reset"'
until_same=$(ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["tools"].find { |x| x["tool"] == "claude-code" }["limits"].find { |l| l["window"] == "weekly" }["resets_at"]' "$deploy/reader-out.json")
run_plan set --tool claude-code --mode drain --until "$until_same"
expect "[09] an --until equal to the reset is stored as the reset (source reset)" 0 \
  'f["tools"]["claude-code"]["source"] == "reset" && f["tools"]["claude-code"]["expires_at"] == weekly.("claude-code")'

# ---- [10] reset を読めないときの --until ------------------------------------------------
fresh
reader_rc 3
until_user=$(later 172800)
run_plan set --tool codex --mode save --until "$until_user"
expect "[10] without a reset (reader exit 3), the --until is stored with source user" 0 \
  'f["tools"]["codex"] == { "mode" => "save", "expires_at" => "'"$until_user"'", "source" => "user" }'
reader_weekly +259200 +172800
reader_rc 2
run_plan set --lean claude-code --scope all --until "$until_user"
expect "[10] a failed reader (exit 2) also falls back to the --until" 0 \
  'f["lean"]["source"] == "user" && f["lean"]["expires_at"] == "'"$until_user"'"'

# ---- [11] 過去か 7 日より先の --until -------------------------------------------------
fresh
reader_weekly +259200 +172800
run_plan set --tool claude-code --mode drain
rm -f "$deploy/reader-called"
refuse "[11] an --until in the past is refused" until-past set --tool codex --mode drain --until "$(later -3600)"
refuse "[11] an --until more than 7 days ahead is refused" until-too-far set --lean codex --scope all --until "$(later 691200)"
[ ! -e "$deploy/reader-called" ] || fail "[11] --until is checked on its own before the reader starts"

# ---- [12] reader が無い、失敗した -------------------------------------------------------
fresh
reader_weekly +259200 +172800
run_plan set --tool claude-code --mode drain
reader_rc 2
refuse "[12] a reader exiting 2 without --until is refused" reset-unavailable set --tool codex --mode drain
reader_rc 3
refuse "[12] a reader exiting 3 without --until is refused" reset-unavailable set --tool codex --mode drain
printf 'not json\n' > "$deploy/reader-out.json"
rm -f "$deploy/reader-rc"
refuse "[12] a reader printing non-JSON is refused" reset-unavailable set --tool codex --mode drain
: > "$deploy/reader-out.json"
refuse "[12] a reader printing nothing is refused" reset-unavailable set --tool codex --mode drain
mv "$deploy/personal-usage-reader" "$tmp/reader.saved"
refuse "[12] a missing reader is refused" reset-unavailable set --tool codex --mode drain
mv "$tmp/reader.saved" "$deploy/personal-usage-reader"

# ---- [13] available: false、週の window が無い、ほかの tool の値 ------------------------
fresh
reader_tpl '{"tools":[{"tool":"codex","available":false,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"}]}]}'
refuse "[13] available false is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"5h","resets_at":"@+3600@","observed_at":"@+0@"}]}]}'
refuse "[13] a 5h window alone is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"claude-code","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"}]},{"tool":"codex","available":true,"stale":false,"limits":[]}]}'
refuse "[13] the weekly reset of another tool is not used" reset-unavailable set --tool codex --mode drain
refuse "[13] a lean on codex does not borrow the claude-code reset" reset-unavailable set --lean codex --scope all
reader_tpl '{"tools":[{"tool":"claude-code","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"}]}]}'
refuse "[13] an output with only the other tool is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":null}]}'
refuse "[13] limits null is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[]}'
refuse "[13] a missing tool is not used" reset-unavailable set --tool codex --mode drain

# ---- [14] 週の window が複数、時刻の形の誤り、tool の重複 -------------------------------
fresh
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"},{"window":"weekly","resets_at":"@+172800@","observed_at":"@+0@"}]}]}'
refuse "[14] two weekly windows are not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"2099-01-01T00:00:00","observed_at":"@+0@"}]}]}'
refuse "[14] a resets_at without an offset is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":null,"observed_at":"@+0@"}]}]}'
refuse "[14] a null resets_at is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"}]},{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+172800@","observed_at":"@+0@"}]}]}'
refuse "[14] two entries for the same tool are not used" reset-unavailable set --tool codex --mode drain
reader_tpl '[]'
refuse "[14] a top-level array is not used" reset-unavailable set --tool codex --mode drain

# ---- [15] stale と observed_at --------------------------------------------------------
fresh
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":true,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"}]}]}'
refuse "[15] stale true is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+0@"}]}]}'
refuse "[15] a missing stale is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@+3600@"}]}]}'
refuse "[15] an observed_at in the future is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"yesterday"}]}]}'
refuse "[15] an observed_at of the wrong form is not used" reset-unavailable set --tool codex --mode drain
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+259200@","observed_at":"@-259200@"}]}]}'
run_plan set --tool codex --mode drain
expect "[15] an old observed_at with stale false is used" 0 'f["tools"]["codex"]["expires_at"] == weekly.("codex") && f["tools"]["codex"]["source"] == "reset"'
reader_tpl '{"tools":[{"tool":"codex","available":true,"stale":false,"limits":[{"window":"weekly","resets_at":"@+172800@","observed_at":null}]}]}'
run_plan set --tool codex --mode save
expect "[15] a null observed_at is used" 0 'f["tools"]["codex"]["expires_at"] == weekly.("codex")'

# ---- [16] 過去か 7 日より先の reset -----------------------------------------------------
fresh
reader_weekly -3600 +172800
refuse "[16] a reset in the past is not used" reset-unavailable set --tool codex --mode drain
reader_weekly +691200 +172800
refuse "[16] a reset more than 7 days ahead is refused" reset-too-far set --tool codex --mode drain
until_ok=$(later 86400)
run_plan set --tool codex --mode drain --until "$until_ok"
expect "[16] an earlier --until makes a far reset usable (source user)" 0 \
  'f["tools"]["codex"] == { "mode" => "drain", "expires_at" => "'"$until_ok"'", "source" => "user" }'

# ---- [17] 消す操作は reset を読まない --------------------------------------------------
fresh
plan_tpl "{$w,\"tools\":{$cd_drain},$lean_cc}"
reader_rc 2
run_plan set --tool codex --mode normal
expect "[17] --mode normal removes the entry without a reset" 0 'f["tools"].empty? && f["lean"]["tool"] == "claude-code" && j["tools"] == {} && j["lean"] == f["lean"]'
run_plan set --lean none
expect "[17] --lean none removes the last entry and the file" 0 'f.nil? && j == { "status" => "none", "reason" => "absent" }'
[ ! -e "$deploy/reader-called" ] || fail "[17] removing must not start the reader"
usage_error "[17] --until with --mode normal is a usage error" set --tool codex --mode normal --until "$(later 3600)"
usage_error "[17] --until with --lean none is a usage error" set --lean none --until "$(later 3600)"
fresh
run_plan set --tool codex --mode normal
expect "[17] removing from no file succeeds and creates nothing" 0 'j == { "status" => "none", "reason" => "absent" }'
[ ! -e "$dir" ] || fail "[17] removing from no file must not create the directory"

# ---- [18] 期限の過ぎた entry を除いて書く ----------------------------------------------
fresh
plan_tpl '{"schema":1,"written_at":"@-200@","tools":{"claude-code":{"mode":"drain","expires_at":"@-100@","source":"reset"}},"lean":{"tool":"codex","scope":"all","expires_at":"@-100@","source":"reset"}}'
reader_weekly +259200 +172800
run_plan set --tool codex --mode save
expect "[18] set drops expired entries, and an expired lean does not block save" 0 \
  'f.keys == %w[schema written_at tools] && f["tools"].keys == ["codex"] && j["tools"].keys == ["codex"] && j["lean"].nil?'

# ---- [19] [20] 食い違い -----------------------------------------------------------------
fresh
reader_weekly +259200 +172800
run_plan set --lean codex --scope simple
refuse "[19] save on the lean tool is refused" conflict set --tool codex --mode save
run_plan set --tool claude-code --mode save
expect "[19] save on the other tool is fine" 0 'f["tools"]["claude-code"]["mode"] == "save"'
fresh
reader_weekly +259200 +172800
run_plan set --tool codex --mode save
refuse "[20] leaning on a tool on save is refused" conflict set --lean codex --scope all
run_plan set --tool claude-code --mode save
refuse "[20] the same holds for claude-code" conflict set --lean claude-code --scope simple

# ---- [21] 同時の set ---------------------------------------------------------------------
cat > "$tmp/holder.rb" <<'RUBY'
# lock を握り、go の file ができたら、渡された内容を設定 file に書いてから離す (別の session の書き込みの代わり)。
lock_path, ready, go, file, body = ARGV
lock = File.open(lock_path, File::RDWR | File::CREAT, 0o600)
lock.flock(File::LOCK_EX)
File.write(ready, "")
deadline = Time.now + 30
sleep 0.02 until File.exist?(go) || Time.now > deadline
File.binwrite(file, File.binread(body))
lock.flock(File::LOCK_UN)
lock.close
RUBY

cat > "$tmp/contend.rb" <<'RUBY'
# 待つ側の CLI に -r で読み込ませる probe (#995)。lock の取得 (LOCK_NB の flock) が最初に競合して false を返したとき、この
# file と同じ directory に contended を作る。待つ側が lock で待っていることを、待つ時間でなく観測で知るため。path は読み込んだ
# 時点で決める (CLI は起動の直後に / へ移る)。
module ContendedSignal
  MARK = File.join(File.expand_path(File.dirname(__FILE__)), "contended")

  def flock(operation)
    got = super
    if got == false && (operation & File::LOCK_NB) != 0 && !$contended_signaled
      $contended_signaled = true
      File.write(MARK, "")
    end
    got
  end
end
File.prepend(ContendedSignal)
RUBY

# start_holder <body file>: test が lock を握る。前の case の目印 (contended) も消す。
start_holder() {
  rm -f "$tmp/ready" "$tmp/go" "$tmp/contended"
  ruby "$tmp/holder.rb" "$lock" "$tmp/ready" "$tmp/go" "$file" "$1" &
  holder_pid=$!
  wait_for "$tmp/ready" "holder"
}

# start_waiter <引数...>: probe (contend.rb) を読み込ませた CLI を後ろで起動する。lock で競合したら $tmp/contended ができる。
start_waiter() {
  env HOME="$home" XDG_STATE_HOME="$state" ruby -r "$tmp/contend.rb" "$plan" "$@" </dev/null >"$tmp/out.waiter" 2>"$tmp/err.waiter" &
  waiter_pid=$!
}

# finish_waiter <label>: lock を離させ、待っていた command の結果を run_plan と同じ変数に入れる。
finish_waiter() {
  : > "$tmp/go"
  wait "$holder_pid" || fail "$1: the holder failed"
  holder_pid=
  set +e
  wait "$waiter_pid"
  rc=$?
  set -e
  waiter_pid=
  cp "$tmp/out.waiter" "$tmp/out"
  cp "$tmp/err.waiter" "$tmp/err"
  out=$(cat "$tmp/out")
  err=$(cat "$tmp/err")
}

fresh
reader_weekly +259200 +172800
mkdir -p "$dir"
tpl "$tmp/body.json" "{$w,\"tools\":{$cc_save}}"
start_holder "$tmp/body.json"
start_waiter set --tool codex --mode drain
# lock の取得が競合したのを見てから離す (待つ側が lock の手前にいる間に離すと、直列に動いただけでも通るため。#995)。
wait_for "$tmp/contended" "[21] set reaches the lock held by another session"
# reset は lock の外で読む (docs の「lock と書き込みの順」の 3)。lock で待っている時点で、reader はもう起動している。
[ -e "$deploy/reader-called" ] || fail "[21] set must read the reset before waiting for the lock"
kill -0 "$waiter_pid" 2>/dev/null || fail "[21] set must wait for the lock held by another session"
[ ! -e "$file" ] || fail "[21] set must not write while another session holds the lock"
finish_waiter "[21]"
expect "[21] the waiting set rereads the file and keeps the entry written while it waited" 0 \
  'f["tools"].keys == %w[claude-code codex] && f["tools"]["claude-code"]["mode"] == "save" && f["tools"]["codex"]["mode"] == "drain" && j["tools"] == f["tools"]'

# ---- [22] lock file の symlink、残った一時 file ------------------------------------------
fresh
reader_weekly +259200 +172800
plan_tpl "{$w,\"tools\":{$cd_drain}}"
ln -s "$outside/lock-target" "$lock"
run_plan show
expect_none "[22] a symlinked lock file makes show give no setting" symlink
refuse "[22] set refuses a symlinked lock file" symlink set --tool claude-code --mode drain
refuse "[22] clear refuses a symlinked lock file" symlink clear --all
[ ! -e "$outside/lock-target" ] || fail "[22] set must not create the target of a symlinked lock file"
rm "$lock"
printf 'keep\n' > "$outside/lock-real"
ln -s "$outside/lock-real" "$lock"
refuse "[22] set refuses a lock symlink to an existing file" symlink set --tool claude-code --mode drain

fresh
mkdir -p "$dir"
stray="$dir/.usage-plan.json.tmp-999-abcd1234"
tpl "$stray" "{$w,\"tools\":{$cd_drain}}"
run_plan show
expect_none "[22] a stray temporary file is not read as the setting" absent
plan_tpl "{$w,\"tools\":{$cc_drain}}"
run_plan show
expect "[22] show reads only the setting file next to a stray temporary file" 0 'j["tools"].keys == ["claude-code"]'
reader_weekly +259200 +172800
run_plan set --lean claude-code --scope all
expect "[22] set does not take entries from a stray temporary file" 0 'f["tools"].keys == ["claude-code"] && f["lean"]["tool"] == "claude-code"'
[ -f "$stray" ] || fail "[22] set does not clean up a stray temporary file of another process"

# ---- [23] 最後の entry の clear と、同時の set ------------------------------------------------
fresh
plan_tpl "{$w,\"tools\":{$cc_save}}"
cp "$file" "$tmp/before23.json"
tpl "$tmp/body.json" "{$w,\"tools\":{$cc_save,$cd_drain}}"
start_holder "$tmp/body.json"
start_waiter clear --tool claude-code
wait_for "$tmp/contended" "[23] clear reaches the lock held by another session"
kill -0 "$waiter_pid" 2>/dev/null || fail "[23] clear must wait for the lock held by another session"
cmp -s "$file" "$tmp/before23.json" || fail "[23] clear must not change the file while another session holds the lock"
finish_waiter "[23]"
expect "[23] clear rereads the file in the lock and keeps the entry set while it waited" 0 \
  'f && f["tools"].keys == ["codex"] && j["tools"].keys == ["codex"]'

# ---- [x] file と directory の権限 ------------------------------------------------------
fresh
reader_weekly +259200 +172800
run_plan set --tool codex --mode drain
[ "$(mode_of "$dir")" = 700 ] || fail "[x] set creates the directory with 0700, got $(mode_of "$dir")"
[ "$(mode_of "$file")" = 600 ] || fail "[x] set writes the file with 0600, got $(mode_of "$file")"
[ "$(mode_of "$lock")" = 600 ] || fail "[x] set creates the lock file with 0600, got $(mode_of "$lock")"
chmod 644 "$file"
run_plan set --tool claude-code --mode drain
[ "$(mode_of "$file")" = 600 ] || fail "[x] a rewrite leaves the file at 0600, got $(mode_of "$file")"
deep="$tmp/deep/a/b"
run_env HOME="$home" XDG_STATE_HOME="$deep" "$plan" set --tool codex --mode drain
[ "$rc" -eq 0 ] || fail "[x] set creates missing parents: rc=$rc out=$out err=$err"
for d in "$tmp/deep" "$tmp/deep/a" "$deep" "$deep/agent-tools"; do
  [ "$(mode_of "$d")" = 700 ] || fail "[x] set creates the missing directory $d with 0700, got $(mode_of "$d")"
done
fresh
mkdir -p "$dir"
chmod 755 "$dir"
reader_weekly +259200 +172800
run_plan set --tool codex --mode drain
[ "$(mode_of "$dir")" = 755 ] || fail "[x] set leaves the mode of an existing directory alone, got $(mode_of "$dir")"

# ---- [x] 失敗した書き込みで file が変わらない --------------------------------------------
if [ "$root_user" = false ]; then
  fresh
  reader_weekly +259200 +172800
  run_plan set --tool codex --mode drain
  chmod 500 "$dir"
  refuse "[x] a write that cannot create the temporary file is refused (write-failed)" write-failed set --tool claude-code --mode drain
  chmod 700 "$dir"
else
  echo "skip: [x] write-failed (running as root)"
fi

# ---- [x] 形の違う file を書き換える -----------------------------------------------------
fresh
plan_tpl '{"broken"'
reader_weekly +259200 +172800
run_plan set --tool codex --mode drain
expect "[x] set over an invalid file starts from empty and says so" 0 \
  'j["replaced_invalid"] == true && j["status"] == "active" && f["tools"].keys == ["codex"]'
plan_tpl "{$w,\"tools\":{$cd_save},$lean_codex}"
run_plan set --tool claude-code --mode drain
expect "[x] set over a conflicting file starts from empty" 0 'j["replaced_invalid"] == true && f["tools"].keys == ["claude-code"] && !f.key?("lean")'
plan_tpl '{"broken"'
run_plan clear --all
expect "[x] clear over an invalid file removes it and says so" 0 \
  'j == { "status" => "none", "reason" => "absent", "replaced_invalid" => true } && f.nil?'
plan_tpl '[1]'
run_plan set --lean none
expect "[x] removing over an invalid file removes it" 0 'j["replaced_invalid"] == true && f.nil?'
run_plan set --tool codex --mode drain
expect "[x] a valid write has no replaced_invalid" 0 '!j.key?("replaced_invalid")'

# ---- [x] clear -------------------------------------------------------------------------
fresh
run_plan clear --all
expect "[x] clear with no file succeeds and creates nothing" 0 'j == { "status" => "none", "reason" => "absent" }'
[ ! -e "$dir" ] || fail "[x] clear with no file must not create the directory"
plan_tpl "{$w,\"tools\":{$cc_drain,$cd_drain},$lean_codex}"
run_plan clear --tool codex
expect "[x] clear --tool removes only that tool" 0 'f["tools"].keys == ["claude-code"] && f["lean"]["tool"] == "codex"'
run_plan clear --lean
expect "[x] clear --lean removes only the lean entry" 0 'f["tools"].keys == ["claude-code"] && !f.key?("lean")'
plan_tpl "{$w,\"tools\":{$cc_drain,$cd_drain},$lean_codex}"
run_plan clear --tool claude-code --lean
expect "[x] clear --tool with --lean removes both" 0 'f["tools"].keys == ["codex"] && !f.key?("lean")'
run_plan clear --all
expect "[x] clear --all removes the file" 0 'f.nil? && j == { "status" => "none", "reason" => "absent" }'
[ -f "$lock" ] || fail "[x] the lock file stays after the setting file is removed"
usage_error "[x] clear without arguments" clear
usage_error "[x] clear --all with --lean" clear --all --lean
usage_error "[x] clear --all with --tool" clear --tool codex --all
usage_error "[x] clear --tool without a value" clear --tool
usage_error "[x] clear --tool with an unknown tool" clear --tool opencode
usage_error "[x] clear --tool twice" clear --tool codex --tool claude-code
usage_error "[x] clear --lean twice" clear --lean --lean
usage_error "[x] clear with an unknown argument" clear --bogus

# ---- [x] 引数の誤り ----------------------------------------------------------------------
fresh
plan_tpl "{$w,\"tools\":{$cd_drain}}"
reader_weekly +259200 +172800
usage_error "[x] no subcommand"
usage_error "[x] an unknown subcommand" bogus
usage_error "[x] show with an argument" show --all
usage_error "[x] --help with an argument" --help show
usage_error "[x] set without arguments" set
usage_error "[x] set --tool without --mode" set --tool codex
usage_error "[x] set --mode without --tool" set --mode drain
usage_error "[x] set with an unknown mode" set --tool codex --mode full
usage_error "[x] set with an unknown tool" set --tool opencode --mode drain
usage_error "[x] set --tool with --lean" set --tool codex --mode drain --lean codex
usage_error "[x] set --tool with --scope" set --tool codex --mode drain --scope all
usage_error "[x] set --lean without --scope" set --lean codex
usage_error "[x] set --lean with an unknown scope" set --lean codex --scope most
usage_error "[x] set --lean with an unknown tool" set --lean opencode --scope all
usage_error "[x] set --lean with --mode" set --lean codex --scope all --mode drain
usage_error "[x] set --lean none with --scope" set --lean none --scope all
usage_error "[x] set with the same option twice" set --tool codex --tool codex --mode drain
usage_error "[x] set with an option without a value" set --tool codex --mode
usage_error "[x] set with --until alone" set --until "$(later 3600)"
usage_error "[x] set with an --until of the wrong form" set --tool codex --mode drain --until tomorrow
usage_error "[x] set with an --until without an offset" set --tool codex --mode drain --until 2026-12-11T00:00:00
# 分の欄を検査しない版では、2 日後の 1 時間前として受けて書く (#992)。
usage_error "[x] set with an --until whose offset has 60 minutes" set --tool codex --mode drain --until "$(later_utc 172800 +00:60)"
usage_error "[x] set with an unknown option" set --tool codex --mode drain --force
run_plan --help
[ "$rc" -eq 0 ] || fail "[x] --help should exit 0: rc=$rc err=$err"
case $(head -n 1 "$tmp/out") in
  "usage: personal-usage-plan "*) : ;;
  *) fail "[x] --help should start with the usage line: $out" ;;
esac

# ---- [x] 消えた cwd から起動しても読み書きできる (directory に入って戻る形が、元の cwd に依らない) -----------
fresh
reader_weekly +259200 +172800
plan_tpl "{$w,\"tools\":{$cd_drain}}"
mkdir "$tmp/gone"
set +e
(cd "$tmp/gone" && rmdir "$tmp/gone" && env HOME="$home" XDG_STATE_HOME="$state" "$plan" show </dev/null >"$tmp/out" 2>"$tmp/err")
rc=$?
set -e
out=$(cat "$tmp/out")
err=$(cat "$tmp/err")
# 消えた cwd では、起動した shell が getcwd の警告を stderr に出すことがあるので、stderr は script の行が無いことだけを見る。
expect_gone() {
  [ "$rc" -eq 0 ] || fail "$1: exit $rc, want 0: out=$out err=$err"
  case $err in *personal-usage-plan*) fail "$1: the script must not complain: $err" ;; esac
  ruby "$tmp/assert.rb" "$1" "$2" "$tmp/out" "$file" "$deploy/reader-out.json" || fail "$1: ($2) does not hold: out=$out"
}
expect_gone "[x] show works from a removed cwd" 'j["status"] == "active" && j["tools"].keys == ["codex"]'
mkdir "$tmp/gone"
set +e
(cd "$tmp/gone" && rmdir "$tmp/gone" && env HOME="$home" XDG_STATE_HOME="$state" "$plan" set --tool claude-code --mode drain </dev/null >"$tmp/out" 2>"$tmp/err")
rc=$?
set -e
out=$(cat "$tmp/out")
err=$(cat "$tmp/err")
expect_gone "[x] set works from a removed cwd" 'f["tools"].keys == %w[claude-code codex]'

# ---- library: 時刻の境目と、書き込みの失敗 ------------------------------------------------
fresh
ruby -r"$script_dir/lib/check_helper" - "$plan" "$state" "$home" <<'RUBY'
require "json"
require "time"
require "fileutils"
require "stringio"
load ARGV[0]
U = UsagePlan
DEPLOY = File.dirname(ARGV[0])
STATE = ARGV[1]
ENVH = { "HOME" => ARGV[2], "XDG_STATE_HOME" => STATE }.freeze
DIR = File.join(STATE, "agent-tools")
FILE_P = File.join(DIR, "usage-plan.json")
NOW = Time.at(Time.iso8601("2026-12-10T12:00:00+09:00").to_i)
DAY = 86_400
$now = NOW
U.define_singleton_method(:now) { $now }

def fresh
  FileUtils.chmod_R("u+rwx", STATE, force: true) if File.exist?(STATE)
  FileUtils.rm_rf(STATE)
  FileUtils.mkdir_p(STATE)
  %w[reader-out.json reader-rc reader-called].each { |n| FileUtils.rm_f(File.join(DEPLOY, n)) }
  $now = NOW
end

def call(*argv)
  buf = StringIO.new
  old = $stdout
  $stdout = buf
  rc = U.run(argv, ENVH)
  [rc, buf.string.empty? ? nil : JSON.parse(buf.string)]
ensure
  $stdout = old
end

def write_plan(doc)
  FileUtils.mkdir_p(DIR)
  File.write(FILE_P, JSON.generate(doc))
end

def entry(mode, expires, source = "reset")
  { "mode" => mode, "expires_at" => expires.iso8601, "source" => source }
end

def doc(written, tools, lean = nil)
  d = { "schema" => 1, "written_at" => written.iso8601, "tools" => tools }
  d["lean"] = lean if lean
  d
end

def reader_weekly(tool, reset, observed: NOW, digits: 0)
  limit = { "window" => "weekly", "resets_at" => reset.iso8601(digits), "observed_at" => observed && observed.iso8601 }
  tools = [{ "tool" => tool, "available" => true, "stale" => false, "limits" => [limit] }]
  File.write(File.join(DEPLOY, "reader-out.json"), JSON.generate("tools" => tools))
  FileUtils.rm_f(File.join(DEPLOY, "reader-rc"))
end

def reader_absent
  FileUtils.rm_f(File.join(DEPLOY, "reader-out.json"))
  File.write(File.join(DEPLOY, "reader-rc"), "3\n")
end

def stored(tool)
  JSON.parse(File.read(FILE_P))["tools"][tool]
end

def refused(reason)
  { "status" => "refused", "reason" => reason }
end

# [02] 5 分と 7 日の境目、範囲の外の日付。
fresh
write_plan(doc(NOW + 300, "codex" => entry("drain", NOW + DAY)))
check("[02] written_at exactly 5 minutes ahead is accepted", call("show")[0] == 0)
write_plan(doc(NOW + 301, "codex" => entry("drain", NOW + DAY)))
check("[02] written_at 5 minutes and 1 second ahead is invalid", call("show") == [3, { "status" => "none", "reason" => "invalid" }])
write_plan(doc(NOW, "codex" => entry("drain", NOW + 7 * DAY)))
check("[02] expires_at exactly 7 days after written_at is accepted", call("show")[0] == 0)
write_plan(doc(NOW, "codex" => entry("drain", NOW + 7 * DAY + 1)))
check("[02] expires_at 7 days and 1 second after written_at is invalid", call("show")[1]["reason"] == "invalid")
write_plan(doc(NOW, "codex" => { "mode" => "drain", "expires_at" => "2026-12-11T24:00:00+09:00", "source" => "reset" }))
check("[02] an hour out of range is invalid (not rolled over to the next day)", call("show")[1]["reason"] == "invalid")

# [02] [14] [15] offset の分は 00〜59 だけを受ける (#992。Time.iso8601 は +00:60 を +01:00 に直して受ける)。分の欄を検査しない
# 版でも、ほかの検査を全部通る値にするため、壁時計の時刻は UTC で書いて +00:60 を付ける (その時刻の 1 時間前になる)。
def wall_utc(time, offset)
  time.getutc.strftime("%Y-%m-%dT%H:%M:%S") + offset
end

def reader_texts(tool, resets_at, observed_at)
  limit = { "window" => "weekly", "resets_at" => resets_at, "observed_at" => observed_at }
  tools = [{ "tool" => tool, "available" => true, "stale" => false, "limits" => [limit] }]
  File.write(File.join(DEPLOY, "reader-out.json"), JSON.generate("tools" => tools))
  FileUtils.rm_f(File.join(DEPLOY, "reader-rc"))
end

check("[02] time_of takes offsets with 59 minutes",
      %w[+05:59 -09:59 +23:59].all? { |o| U.time_of("2026-12-20T10:00:00#{o}") })
%w[+00:60 -00:60 +00:90 +05:99 +24:00].each do |o|
  check("[02] time_of rejects the offset #{o}", U.time_of("2026-12-20T10:00:00#{o}").nil?)
end
fresh
write_plan(doc(NOW, "codex" => { "mode" => "drain", "expires_at" => (NOW + DAY).getlocal("+05:59").iso8601, "source" => "reset" }))
check("[02] an expires_at with an offset of 59 minutes is accepted", call("show")[0] == 0)
write_plan(doc(NOW, "codex" => { "mode" => "drain", "expires_at" => wall_utc(NOW + DAY, "+00:60"), "source" => "reset" }))
check("[02] an expires_at whose offset has 60 minutes is invalid",
      call("show") == [3, { "status" => "none", "reason" => "invalid" }])
write_plan("schema" => 1, "written_at" => wall_utc(NOW, "+00:60"), "tools" => { "codex" => entry("drain", NOW + DAY) })
check("[02] a written_at whose offset has 60 minutes is invalid",
      call("show") == [3, { "status" => "none", "reason" => "invalid" }])
fresh
reader_texts("codex", wall_utc(NOW + 3 * DAY, "+00:60"), NOW.iso8601)
check("[14] a resets_at whose offset has 60 minutes is not used",
      call("set", "--tool", "codex", "--mode", "drain") == [1, refused("reset-unavailable")])
reader_texts("codex", (NOW + 3 * DAY).iso8601, wall_utc(NOW, "+00:60"))
check("[15] an observed_at whose offset has 60 minutes is not used",
      call("set", "--tool", "codex", "--mode", "drain") == [1, refused("reset-unavailable")])

# [05] 期限ちょうどは期限切れ。
fresh
write_plan(doc(NOW - 60, { "codex" => entry("drain", NOW + 3600) },
               "tool" => "codex", "scope" => "all", "expires_at" => (NOW + 1800).iso8601, "source" => "user"))
$now = NOW + 3599
rc, j = call("show")
check("[05] one second before the deadline is active", rc == 0 && j["tools"].key?("codex"))
$now = NOW + 3600
check("[05] the deadline itself is expired (now >= expires_at)", call("show") == [3, { "status" => "none", "reason" => "expired" }])
$now = NOW + 1799
rc, j = call("show")
check("[05] lean one second before its deadline stays", rc == 0 && j["lean"] && j["lean"]["tool"] == "codex")
$now = NOW + 1800
rc, j = call("show")
check("[05] lean at its deadline is dropped while the tool entry stays", rc == 0 && j["lean"].nil? && j["tools"].key?("codex"))
$now = NOW + 1800
reader_weekly("claude-code", NOW + 3 * DAY)
rc, = call("set", "--tool", "claude-code", "--mode", "save")
check("[05] set drops the entry at its deadline", rc == 0 && !JSON.parse(File.read(FILE_P)).key?("lean"))

# [09] reset と同じ --until は reset。
fresh
reader_weekly("codex", NOW + 3 * DAY)
rc, = call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 3 * DAY).iso8601)
check("[09] an --until equal to the reset is stored as the reset", rc == 0 && stored("codex")["source"] == "reset")
rc, = call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 3 * DAY - 1).iso8601)
check("[09] an --until one second before the reset is stored as the user's",
      rc == 0 && stored("codex") == entry("drain", NOW + 3 * DAY - 1, "user"))

# [11] --until の境目。
fresh
reader_weekly("codex", NOW + 3 * DAY)
check("[11] an --until equal to now is refused", call("set", "--tool", "codex", "--mode", "drain", "--until", NOW.iso8601) == [1, refused("until-past")])
rc, = call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 1).iso8601)
check("[11] an --until one second ahead is accepted", rc == 0 && stored("codex") == entry("drain", NOW + 1, "user"))
fresh
reader_absent
rc, = call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 7 * DAY).iso8601)
check("[11] an --until exactly 7 days ahead is accepted", rc == 0 && stored("codex") == entry("drain", NOW + 7 * DAY, "user"))
check("[11] an --until 7 days and 1 second ahead is refused",
      call("set", "--tool", "codex", "--mode", "save", "--until", (NOW + 7 * DAY + 1).iso8601) == [1, refused("until-too-far")])

# [15] observed_at の 5 分。
fresh
reader_weekly("codex", NOW + 3 * DAY, observed: NOW + 300)
rc, = call("set", "--tool", "codex", "--mode", "drain")
check("[15] an observed_at exactly 5 minutes ahead is used", rc == 0 && stored("codex") == entry("drain", NOW + 3 * DAY))
reader_weekly("codex", NOW + 3 * DAY, observed: NOW + 301)
check("[15] an observed_at 5 minutes and 1 second ahead is not used",
      call("set", "--tool", "codex", "--mode", "save") == [1, refused("reset-unavailable")])

# [16] reset の境目。
fresh
reader_weekly("codex", NOW)
check("[16] a reset equal to now is not used", call("set", "--tool", "codex", "--mode", "drain") == [1, refused("reset-unavailable")])
reader_weekly("codex", NOW + 1)
rc, = call("set", "--tool", "codex", "--mode", "drain")
check("[16] a reset one second ahead is used", rc == 0 && stored("codex") == entry("drain", NOW + 1))
reader_weekly("codex", NOW + 7 * DAY)
rc, = call("set", "--tool", "codex", "--mode", "drain")
check("[16] a reset exactly 7 days ahead is used", rc == 0 && stored("codex") == entry("drain", NOW + 7 * DAY))
reader_weekly("codex", NOW + 7 * DAY + 1)
check("[16] a reset 7 days and 1 second ahead is refused", call("set", "--tool", "codex", "--mode", "save") == [1, refused("reset-too-far")])

# [24] near_reset は 24 時間未満の reset だけ。
fresh
write_plan(doc(NOW, "codex" => entry("drain", NOW + DAY), "claude-code" => entry("drain", NOW + 3600, "user")))
rc, j = call("show")
check("[24] exactly 24 hours to the reset is not near, nor a user deadline", rc == 0 && j["near_reset"] == [])
write_plan(doc(NOW, "codex" => entry("drain", NOW + DAY - 1), "claude-code" => entry("save", NOW + 3600, "user")))
rc, j = call("show")
check("[24] under 24 hours to the reset is near", rc == 0 && j["near_reset"] == ["codex"])
check("[24] the summary marks only the near tool",
      j["summary"].include?("codex は使い切り (#{(NOW + DAY - 1).iso8601} まで、reset まで 24 時間未満)") &&
        j["summary"].include?("claude-code は節約 (#{(NOW + 3600).iso8601} まで)"))

# [x] 書く内容が読む側の検査を通らないなら書かない (既存の entry の期限が今から 7 日より先)。
fresh
write_plan(doc(NOW + 240, "claude-code" => entry("drain", NOW + 240 + 7 * DAY)))
before = File.binread(FILE_P)
reader_weekly("codex", NOW + 3 * DAY)
check("[x] a write the reader would reject is refused (invalid-result)",
      call("set", "--tool", "codex", "--mode", "drain") == [1, refused("invalid-result")] && File.binread(FILE_P) == before)

# [x] lock を取れなければ拒む。
fresh
U.send(:remove_const, :LOCK_TIMEOUT)
U.const_set(:LOCK_TIMEOUT, 0.3)
reader_weekly("codex", NOW + 3 * DAY)
call("set", "--tool", "codex", "--mode", "drain")
before = File.binread(FILE_P)
holder = File.open(File.join(DIR, "usage-plan.json.lock"), File::RDWR)
holder.flock(File::LOCK_EX)
check("[x] set refuses when the lock stays held (lock)",
      call("set", "--tool", "codex", "--mode", "save") == [1, refused("lock")] && File.binread(FILE_P) == before)
check("[x] clear refuses when the lock stays held (lock)", call("clear", "--all") == [1, refused("lock")] && File.binread(FILE_P) == before)
holder.close
rc, = call("clear", "--all")
check("[x] clear goes through once the lock is free", rc == 0 && !File.exist?(FILE_P))

# [x] rename に失敗したら、自分の一時 file を消し、設定 file を変えない。
module FailRename
  def rename(from, to)
    raise Errno::EIO if $fail_rename

    super
  end
end
File.singleton_class.prepend(FailRename)
fresh
reader_weekly("codex", NOW + 3 * DAY)
call("set", "--tool", "codex", "--mode", "drain")
before = File.binread(FILE_P)
$fail_rename = true
result = call("set", "--lean", "codex", "--scope", "all")
$fail_rename = false
check("[x] a failed rename is refused (write-failed) and leaves the file as it was",
      result == [1, refused("write-failed")] && File.binread(FILE_P) == before)
check("[x] a failed rename removes its own temporary file", Dir.children(DIR).grep(/tmp/).empty?)

# [03] [22] lstat の後に差し替えられた path も辿らない (lstat の検査を外して、open の NOFOLLOW と NONBLOCK だけで見る)。
# 子 process で動かし、FIFO で止まったら 5 秒で止める。
def in_child(limit = 5)
  reader, writer = IO.pipe
  pid = fork do
    reader.close
    writer.write(Marshal.dump(yield))
    writer.close
    exit!(0)
  end
  writer.close
  deadline = Time.now + limit
  until Process.waitpid(pid, Process::WNOHANG)
    if Time.now > deadline
      Process.kill(:KILL, pid)
      Process.waitpid(pid)
      return :timeout
    end
    sleep 0.05
  end
  Marshal.load(reader.read)
ensure
  reader.close unless reader.closed?
end

# stubbed(name, impl) { ... }: module の method を、元の method と引数を受ける impl に差し替えて block を動かし、戻す。
def stubbed(name, impl)
  original = U.method(name)
  U.define_singleton_method(name) { |*args| impl.call(original, *args) }
  yield
ensure
  U.define_singleton_method(name, original)
end

OUT = File.join(File.dirname(STATE), "lib-outside")
no_entry_check = ->(_original) { nil }
fresh
FileUtils.rm_rf(OUT)
FileUtils.mkdir_p(OUT)
File.write(File.join(OUT, "real.json"), JSON.generate(doc(NOW, "codex" => entry("drain", NOW + DAY))))
FileUtils.mkdir_p(DIR)
File.symlink(File.join(OUT, "real.json"), FILE_P)
stubbed(:entry_problem, no_entry_check) do
  check("[03] a symlink missed by lstat is still not followed when reading (NOFOLLOW)",
        in_child { call("show") } == [3, { "status" => "none", "reason" => "symlink" }])
end
fresh
FileUtils.mkdir_p(DIR)
File.mkfifo(FILE_P)
stubbed(:entry_problem, no_entry_check) do
  check("[03] a FIFO missed by lstat does not hang the read (NONBLOCK)",
        in_child { call("show") } == [3, { "status" => "none", "reason" => "not-regular" }])
end
fresh
FileUtils.mkdir_p(DIR)
target = File.join(OUT, "lock-target")
File.symlink(target, File.join(DIR, "usage-plan.json.lock"))
reader_weekly("codex", NOW + 3 * DAY)
stubbed(:entry_problem, no_entry_check) do
  check("[22] a lock symlink missed by lstat is not followed (NOFOLLOW)",
        in_child { call("set", "--tool", "codex", "--mode", "drain") } == [1, refused("symlink")] && !File.exist?(target))
end

# [x] lock を取る間に lock file が差し替えられたら書かない。
fresh
reader_weekly("codex", NOW + 3 * DAY)
call("set", "--tool", "codex", "--mode", "drain")
before = File.binread(FILE_P)
other = File.join(DIR, "other-lock")
File.write(other, "")
swap_lock = lambda do |original, lock|
  File.rename(other, File.join(DIR, "usage-plan.json.lock"))
  original.call(lock)
end
result = stubbed(:acquire, swap_lock) { call("set", "--tool", "codex", "--mode", "save") }
check("[x] a lock file swapped while taking the lock is refused (lock)",
      result == [1, refused("lock")] && File.binread(FILE_P) == before)

# [03] [22] agent-tools の directory が検査の後に差し替えられても、読み書きは検査した directory に固定される。
# 差し替えは、本物の directory を MOVED に移し、同じ path に OUT への symlink を置く (1 回だけ)。OUT には別の設定を置く。
MOVED = "#{DIR}.moved"
def tree_of(dir)
  Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH).sort.map do |p|
    next if %w[. ..].include?(File.basename(p))

    [p[dir.length..-1], File.lstat(p).ino, File.file?(p) ? File.binread(p) : nil]
  end.compact
end

def fresh_outside
  FileUtils.rm_rf(OUT)
  FileUtils.mkdir_p(OUT)
  File.write(File.join(OUT, "usage-plan.json"), JSON.generate(doc(NOW, "claude-code" => entry("save", NOW + DAY))))
  $swapped = false
end

def swap_dir_once
  return if $swapped

  $swapped = true
  File.rename(DIR, MOVED)
  File.symlink(OUT, DIR)
end

swap_then = lambda do |original, *args|
  swap_dir_once
  original.call(*args)
end

fresh
fresh_outside
write_plan(doc(NOW, "codex" => entry("drain", NOW + DAY)))
rc, j = stubbed(:entry_problem, swap_then) { call("show") }
check("[03] a directory swapped to a symlink after the check is not followed (show reads the checked directory)",
      rc == 0 && j["tools"].keys == ["codex"])

# 入った directory の中で lstat が失敗した設定 file は、読めるかに関わらず unreadable (show は設定なし、set は拒む)。
fresh
write_plan(doc(NOW, "codex" => entry("drain", NOW + DAY)))
before = File.binread(FILE_P)
lstat_fails = ->(original, path) { path == "usage-plan.json" ? :error : original.call(path) }
result = stubbed(:lstat_of, lstat_fails) { call("show") }
check("[03] a setting file that lstat cannot check is unreadable (show)",
      result == [3, { "status" => "none", "reason" => "unreadable" }])
reader_weekly("codex", NOW + 3 * DAY)
result = stubbed(:lstat_of, lstat_fails) { call("set", "--tool", "codex", "--mode", "save") }
check("[03] a setting file that lstat cannot check is refused (set, unreadable)",
      result == [1, refused("unreadable")] && File.binread(FILE_P) == before)

fresh
fresh_outside
write_plan(doc(NOW, "codex" => entry("drain", NOW + DAY)))
real = File.lstat(DIR)
other_dir = File.lstat(OUT)
swap_stat = ->(original, path) { path == DIR ? other_dir : original.call(path) }
result = stubbed(:lstat_of, swap_stat) { call("show") }
check("[03] a directory swapped between lstat and chdir is refused as a symlink (show)",
      result == [3, { "status" => "none", "reason" => "symlink" }] && File.lstat(DIR).ino == real.ino)
reader_weekly("codex", NOW + 3 * DAY)
before = File.binread(FILE_P)
outside_before = tree_of(OUT)
result = stubbed(:lstat_of, swap_stat) { call("set", "--tool", "codex", "--mode", "save") }
check("[22] a directory swapped between lstat and chdir is refused as a symlink (set)",
      result == [1, refused("symlink")] && File.binread(FILE_P) == before && tree_of(OUT) == outside_before)

fresh
fresh_outside
reader_weekly("codex", NOW + 3 * DAY)
call("set", "--tool", "codex", "--mode", "drain")
outside_before = tree_of(OUT)
rc, j = stubbed(:load_for_write, swap_then) { call("set", "--lean", "codex", "--scope", "all") }
moved = JSON.parse(File.read(File.join(MOVED, "usage-plan.json")))
check("[22] a directory swapped to a symlink after the lock checks gets no read or write (the checked directory does)",
      rc == 0 && j["tools"].keys == ["codex"] && j["lean"]["tool"] == "codex" && tree_of(OUT) == outside_before &&
        moved["tools"].keys == ["codex"] && moved["lean"]["tool"] == "codex")

fresh
fresh_outside
reader_weekly("codex", NOW + 3 * DAY)
call("set", "--tool", "codex", "--mode", "drain")
outside_before = tree_of(OUT)
before = File.binread(FILE_P)
result = stubbed(:acquire, swap_then) { call("set", "--tool", "codex", "--mode", "save") }
check("[22] a directory swapped to a symlink while taking the lock is refused (symlink)",
      result == [1, refused("symlink")] && tree_of(OUT) == outside_before &&
        File.binread(File.join(MOVED, "usage-plan.json")) == before)

# 別の本物の directory に差し替える (symlink でない)。
fresh
fresh_outside
reader_weekly("codex", NOW + 3 * DAY)
call("set", "--tool", "codex", "--mode", "drain")
before = File.binread(FILE_P)
swap_real = lambda do |original, lock|
  File.rename(DIR, MOVED)
  File.rename(OUT, DIR)
  original.call(lock)
end
result = stubbed(:acquire, swap_real) { call("set", "--tool", "codex", "--mode", "save") }
check("[22] a directory swapped to another real directory while taking the lock is refused (symlink)",
      result == [1, refused("symlink")] && File.binread(File.join(MOVED, "usage-plan.json")) == before &&
        JSON.parse(File.read(File.join(DIR, "usage-plan.json")))["tools"].keys == ["claude-code"])

# [05] [11] [16] [18] lock を待つ間に時刻が進んだら、取った後に読み直した時刻で決め直す。
advance = lambda do |to|
  lambda do |original, lock|
    $now = to
    original.call(lock)
  end
end
fresh
reader_weekly("codex", NOW + 3 * DAY)
result = stubbed(:acquire, advance.call(NOW + 60)) do
  call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 60).iso8601)
end
check("[11] an --until passed while waiting for the lock is refused (until-past)",
      result == [1, refused("until-past")] && !File.exist?(FILE_P))
fresh
reader_weekly("codex", NOW + 60)
result = stubbed(:acquire, advance.call(NOW + 60)) { call("set", "--tool", "codex", "--mode", "drain") }
check("[16] a reset passed while waiting for the lock is refused (reset-unavailable)",
      result == [1, refused("reset-unavailable")] && !File.exist?(FILE_P))
fresh
reader_weekly("codex", NOW + 60)
rc, j = stubbed(:acquire, advance.call(NOW + 60)) do
  call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 3600).iso8601)
end
check("[16] a reset passed while waiting falls back to a later --until (source user)",
      rc == 0 && stored("codex") == entry("drain", NOW + 3600, "user") && j["tools"]["codex"]["source"] == "user")
fresh
write_plan(doc(NOW - 60, "claude-code" => entry("drain", NOW + 30)))
reader_weekly("codex", NOW + 3 * DAY)
rc, j = stubbed(:acquire, advance.call(NOW + 30)) { call("set", "--tool", "codex", "--mode", "drain") }
written = JSON.parse(File.read(FILE_P))
check("[18] an entry that expired while waiting for the lock is dropped",
      rc == 0 && written["tools"].keys == ["codex"] && j["tools"].keys == ["codex"])
check("[05] written_at is the time read after taking the lock", Time.iso8601(written["written_at"]) == NOW + 30)

# [05] [11] [16] [24] 時刻の比較は秒未満まで行う。秒に切り詰めるのは written_at と、そこから数える 7 日の上限だけ。
# reset・--until・期限に小数の秒 (.250) を付け、今をその少し後 (.500) か少し前 (.125) に置く。
quarter = NOW + 0.25
fresh
write_plan("schema" => 1, "written_at" => (NOW - 60).iso8601,
           "tools" => { "codex" => { "mode" => "drain", "expires_at" => quarter.iso8601(3), "source" => "reset" } })
$now = NOW + 0.125
check("[05] an entry is active until its sub-second deadline", call("show")[0] == 0)
$now = NOW + 0.5
check("[05] an entry is expired just after its sub-second deadline",
      call("show") == [3, { "status" => "none", "reason" => "expired" }])

fresh
write_plan(doc(NOW, "codex" => { "mode" => "drain", "expires_at" => (NOW + DAY + 0.25).iso8601(3), "source" => "reset" }))
$now = NOW + 0.125
rc, j = call("show")
check("[24] a reset 24 hours and a fraction ahead is not near", rc == 0 && j["near_reset"] == [])
$now = NOW + 0.5
rc, j = call("show")
check("[24] a reset a fraction under 24 hours ahead is near", rc == 0 && j["near_reset"] == ["codex"])

fresh
reader_weekly("codex", NOW + 3 * DAY)
$now = NOW + 0.5
check("[11] an --until a fraction of a second in the past is refused (until-past)",
      call("set", "--tool", "codex", "--mode", "drain", "--until", quarter.iso8601(3)) == [1, refused("until-past")])
$now = NOW
result = stubbed(:acquire, advance.call(NOW + 0.5)) do
  call("set", "--tool", "codex", "--mode", "drain", "--until", quarter.iso8601(3))
end
check("[11] an --until passed by a fraction of a second while waiting for the lock is refused (until-past)",
      result == [1, refused("until-past")] && !File.exist?(FILE_P))

fresh
reader_weekly("codex", quarter, digits: 3)
$now = NOW + 0.5
check("[16] a reset a fraction of a second in the past is not used",
      call("set", "--tool", "codex", "--mode", "drain") == [1, refused("reset-unavailable")])
$now = NOW
result = stubbed(:acquire, advance.call(NOW + 0.5)) { call("set", "--tool", "codex", "--mode", "drain") }
check("[16] a reset passed by a fraction of a second while waiting for the lock is refused (reset-unavailable)",
      result == [1, refused("reset-unavailable")] && !File.exist?(FILE_P))

# 7 日の上限は、秒に切り詰めた written_at から数える (今の秒未満の分だけ先を受けると、書いた直後の file が外れる)。
fresh
reader_absent
$now = NOW + 0.5
check("[11] an --until a fraction past 7 days from the truncated now is refused (until-too-far)",
      call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 7 * DAY + 0.25).iso8601(3)) ==
        [1, refused("until-too-far")])
rc, = call("set", "--tool", "codex", "--mode", "drain", "--until", (NOW + 7 * DAY).iso8601)
written = JSON.parse(File.read(FILE_P))
check("[11] an --until exactly 7 days from the truncated now is accepted, and written_at is truncated to the second",
      rc == 0 && written["written_at"] == NOW.iso8601 && call("show")[0] == 0)
fresh
reader_weekly("codex", NOW + 7 * DAY + 0.25, digits: 3)
$now = NOW + 0.5
check("[16] a reset a fraction past 7 days from the truncated now is refused (reset-too-far)",
      call("set", "--tool", "codex", "--mode", "drain") == [1, refused("reset-too-far")])
exit(@failed.zero? ? 0 : 1)
RUBY

# ---- docs: 理由の一覧と対応表 -----------------------------------------------------------
ruby -r"$script_dir/lib/check_helper" -r"$script_dir/lib/markdown_units" - "$plan" "$repo_root/docs/usage-plan.md" "$0" <<'RUBY'
load ARGV[0]
MU = MarkdownUnits
doc = File.read(ARGV[1])
show = MU.section(doc, "### show").to_s
listed = show.lines.map { |l| l[/\A\d+\. `([a-z-]+)`/, 1] }.compact
check("[x] docs list the show reasons in the script's order: #{listed.inspect}", listed == UsagePlan::NONE_REASONS)
refusals = MU.rows(MU.section(doc, "### 拒む理由").to_s).map { |r| r[/\A\|\s*`([a-z-]+)`\s*\|/, 1] }.compact
check("[x] docs list the refusal reasons of the script: #{refusals.inspect}", refusals == UsagePlan::REFUSE_REASONS)
ids = MU.rows(MU.section(doc, "## test").to_s).map { |r| r[/\A\|\s*(\d\d)\s*\|/, 1] }.compact
check("[x] docs map the table rows 01-24: #{ids.inspect}", ids == ("01".."24").to_a)
test_src = File.read(ARGV[2])
missing = ids.reject { |id| test_src.include?("\"[#{id}]") }
check("[x] every table row has a case in this test: missing #{missing.inspect}", missing.empty?)

# 消す操作 (--mode normal と --lean none) は --until を取らない (#1007)。usage の行、script の頭の使い方、docs の CLI の一覧の
# どれでも、--until を付けられる set の形に normal と none を含めない。usage の行は、括弧の外の " | " で形に分ける。
def top_forms(line)
  forms = [+""]
  depth = 0
  i = 0
  while i < line.size
    if depth.zero? && line[i, 3] == " | "
      forms << +""
      i += 3
      next
    end
    depth += 1 if "([<".include?(line[i])
    depth -= 1 if ")]>".include?(line[i])
    forms.last << line[i]
    i += 1
  end
  forms
end
cli = MU.blocks(MU.lead(doc, "## CLI").to_s).find { |info, _| info == "text" }
sources = {
  "the usage line" => top_forms(UsagePlan.usage.delete_prefix("usage: personal-usage-plan ")),
  "the script header" => File.read(ARGV[0]).lines.map { |l| l[/\A#   personal-usage-plan (.*)$/, 1] }.compact,
  "the docs CLI list" => (cli ? cli[1].lines.map { |l| l.chomp.delete_prefix("personal-usage-plan ") } : [])
}
sources.each do |name, forms|
  sets = forms.select { |f| f.start_with?("set ") }
  bad = sets.select { |f| f.include?("--until") && f =~ /\b(normal|none)\b/ }
  check("[x] #{name}: no set form with --until takes normal or none: #{bad.inspect}", !sets.empty? && bad.empty?)
  check("[x] #{name}: lists --mode normal and --lean none as set forms",
        sets.any? { |f| f.include?("--mode normal") } && sets.any? { |f| f.include?("--lean none") })
  # 期限を付けられる set の形 (--mode <drain|save> と、--lean の tool と --scope) が、--until と一緒に載っている。
  check("[x] #{name}: lists --mode <drain|save> with --until",
        sets.any? { |f| f.include?("--mode <drain|save>") && f.include?("[--until <ISO 8601>]") })
  check("[x] #{name}: lists --lean <tool> --scope with --until",
        sets.any? { |f| f.include?("--lean <claude-code|codex> --scope <all|simple>") && f.include?("[--until <ISO 8601>]") })
end
check("[x] the help says that the delete operations take no --until",
      UsagePlan.help.lines.drop(1).any? { |l| l.include?("--mode normal") && l.include?("--lean none") && l.include?("--until は付けられない") })
exit(@failed.zero? ? 0 : 1)
RUBY

echo "ok: usage-plan"
