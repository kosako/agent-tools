#!/bin/sh
# 8 entrypoint の CLI 引数処理の characterization test (#192)。
# Cli helper への共通化 (scripts/lib/cli.rb) が守るべき現行挙動を先に固定する:
#   1. 未知 option: stderr に "unknown option: <arg>" + usage を stdout + exit 2
#   2. value flag の値欠落 (argv 枯渇): unknown 行なしで usage を stdout + exit 2
#   3. -h / --help: usage を stdout + exit 0
#   4. --help の後の token は読まない (--help --bogus でも exit 0)
# いずれも repo 状態に依存しない parse 段の挙動なので、cwd は空 tmp で走らせる。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

# このループでは、Cli.parse で --root を受け取り、--help で usage を 1 行だけ出す次の 8 本を検査する。
# sync.sh、connect.sh、status.sh、doctor.sh、build.sh、register.sh、check-manifests.sh、check-injection.sh。
# expand-vendored-policy.sh は Cli.parse を使うが、usage が複数行なので対象外。
# setup.sh は shell で引数を解析し、引数エラー時に usage を stderr に出すため、このループから除く。
# setup.sh の 3 つの home 引数は、空文字と値の欠落を後段で検査する。
COMMANDS="sync connect status doctor build register check-manifests check-injection"

for cmd in $COMMANDS; do
  bin="$script_dir/../$cmd.sh"

  # --- 1: 未知 option → stderr に unknown option + stdout に usage + exit 2 ---
  status=0
  (cd "$tmp" && "$bin" --bogus-flag > "$tmp/out" 2> "$tmp/err") || status=$?
  [ "$status" -eq 2 ] || fail "$cmd: unknown option should exit 2, got $status"
  grep -q "unknown option: --bogus-flag" "$tmp/err" \
    || fail "$cmd: missing unknown-option line on stderr: $(cat "$tmp/err")"
  grep -q "^usage:" "$tmp/out" || fail "$cmd: usage should go to stdout: $(cat "$tmp/out")"

  # --- 2: value flag の値欠落 → unknown 行なしで usage + exit 2 ---
  status=0
  (cd "$tmp" && "$bin" --root > "$tmp/out" 2> "$tmp/err") || status=$?
  [ "$status" -eq 2 ] || fail "$cmd: missing value should exit 2, got $status"
  grep -q "^usage:" "$tmp/out" || fail "$cmd: missing-value usage should go to stdout"
  if grep -q "unknown option" "$tmp/err"; then
    fail "$cmd: missing value must not report unknown option: $(cat "$tmp/err")"
  fi

  # --- 3: -h / --help → usage + exit 0 ---
  for flag in -h --help; do
    status=0
    (cd "$tmp" && "$bin" "$flag" > "$tmp/out" 2> "$tmp/err") || status=$?
    [ "$status" -eq 0 ] || fail "$cmd: $flag should exit 0, got $status"
    grep -q "^usage:" "$tmp/out" || fail "$cmd: $flag should print usage to stdout"
  done

  # --- 4: --help は以降の token を読まない ---
  status=0
  (cd "$tmp" && "$bin" --help --bogus-flag > "$tmp/out" 2> "$tmp/err") || status=$?
  [ "$status" -eq 0 ] || fail "$cmd: --help must short-circuit before --bogus-flag, got $status"

  # --- 5: help 時は stderr 空・stdout は usage 1 行のみ ---
  status=0
  (cd "$tmp" && "$bin" --help > "$tmp/out" 2> "$tmp/err") || status=$?
  [ ! -s "$tmp/err" ] || fail "$cmd: --help must not write to stderr: $(cat "$tmp/err")"
  [ "$(wc -l < "$tmp/out" | tr -d ' ')" = "1" ] || fail "$cmd: --help stdout should be the usage line only"
  case "$(cat "$tmp/out")" in "usage: $cmd.sh "*) ;; *) fail "$cmd: usage line should name $cmd.sh: $(cat "$tmp/out")";; esac

  # --- 6: 位置引数は未知 option として拒否 ---
  status=0
  (cd "$tmp" && "$bin" positional > "$tmp/out" 2> "$tmp/err") || status=$?
  [ "$status" -eq 2 ] || fail "$cmd: positional arg should exit 2, got $status"
  grep -q "unknown option: positional" "$tmp/err" || fail "$cmd: positional arg should be reported as unknown option"

  # --- 7: 引数途中の -h でも usage + exit 0 (value flag を先に読んでから) ---
  status=0
  (cd "$tmp" && "$bin" --root "$tmp" -h > "$tmp/out" 2> "$tmp/err") || status=$?
  [ "$status" -eq 0 ] || fail "$cmd: mid-args -h should exit 0, got $status"
  grep -q "^usage:" "$tmp/out" || fail "$cmd: mid-args -h should print usage"
done

# --- Cli.parse の直接 unit (外形から観測しにくい equivalence): 空文字列値 / 重複後勝ち /
#     value flag が直後の flag を値として食う / help は以降の argv を消費しない ---
ruby -r"$script_dir/../lib/cli" -e '
  def check(name, cond)
    return if cond
    warn "FAIL: #{name}"
    exit 1
  end
  # 空文字列は有効な値 (値欠落は argv 枯渇 = nil のみ)
  opts = Cli.parse(["--root", ""], usage: "usage: x", value_flags: ["--root"])
  check("empty string value accepted", opts["--root"] == "")
  # 同一 flag 重複は後勝ち
  opts = Cli.parse(["--root", "a", "--root", "b"], usage: "usage: x", value_flags: ["--root"])
  check("duplicate value flag: last wins", opts["--root"] == "b")
  # value flag は直後の token を無条件に値として食う (旧 loop と同じ)
  opts = Cli.parse(["--root", "--quiet"], usage: "usage: x",
                   bool_flags: ["--quiet"], value_flags: ["--root"])
  check("value flag eats following flag token", opts["--root"] == "--quiet" && !opts.key?("--quiet"))
  # help は :help を返し以降の argv を消費しない
  argv = ["--help", "--rest"]
  check("help returns :help", Cli.parse(argv, usage: "usage: x") == :help)
  check("help leaves rest of argv", argv == ["--rest"])
' > /dev/null || fail "Cli.parse direct unit checks failed"

# --- --opencode-home (#295): sync / status / doctor / setup は value flag として受け (値欠落は
#     exit 2)、connect は受けない (instruction を配らない tool の home。unknown option で exit 2) ---
for cmd in sync status doctor setup; do
  bin="$script_dir/../$cmd.sh"
  status=0
  (cd "$tmp" && "$bin" --opencode-home > "$tmp/out" 2> "$tmp/err") || status=$?
  [ "$status" -eq 2 ] || fail "$cmd: --opencode-home without value should exit 2, got $status"
  cat "$tmp/out" "$tmp/err" | grep -q "^usage:" || fail "$cmd: --opencode-home without value should print usage"
  if grep -q "unknown option" "$tmp/err"; then
    fail "$cmd: --opencode-home must be a known option: $(cat "$tmp/err")"
  fi
done
status=0
(cd "$tmp" && "$script_dir/../connect.sh" --opencode-home "$tmp" > "$tmp/out" 2> "$tmp/err") || status=$?
[ "$status" -eq 2 ] || fail "connect: --opencode-home should be rejected with exit 2, got $status"
grep -q "unknown option: --opencode-home" "$tmp/err" \
  || fail "connect: --opencode-home should be reported as unknown option: $(cat "$tmp/err")"

# setup.sh は空の home を省略と区別し、配る元の照合や build の前に拒む (#1131)。
setup="$script_dir/../setup.sh"
home="$tmp/home"
root="$tmp/root"
check_invalid_home() {
  label=$1
  shift
  mkdir "$home" "$root"
  status=0
  (cd "$tmp" && HOME="$home" XDG_CONFIG_HOME="$home/.config" \
    "$setup" --root "$root" "$@" > "$tmp/out" 2> "$tmp/err") || status=$? # no-opencode-home: 一時 HOME で引数エラーを検査する
  [ "$status" -eq 2 ] || fail "setup: $label should exit 2, got $status"
  case "$(cat "$tmp/err")" in
    "usage:"*) ;;
    *) fail "setup: $label should start stderr with usage" ;;
  esac
  [ ! -s "$tmp/out" ] || fail "setup: $label should leave stdout empty"
  rmdir "$home" "$root" || fail "setup: $label should leave HOME and root empty"
}

check_invalid_home "empty codex" --codex-home "" --claude-home "$home/claude" --opencode-home "$home/opencode"
check_invalid_home "empty claude" --codex-home "$home/codex" --claude-home "" --opencode-home "$home/opencode"
check_invalid_home "empty opencode" --codex-home "$home/codex" --claude-home "$home/claude" --opencode-home ""
for flag in --codex-home --claude-home --opencode-home; do
  check_invalid_home "empty then valid $flag" "$flag" "" "$flag" "$home/valid"
  check_invalid_home "missing $flag" "$flag"
done

echo "ok: cli-args characterization test passed"
