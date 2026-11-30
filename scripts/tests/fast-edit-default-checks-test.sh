#!/bin/sh
# personal-fast-edit-check の既定の check (#814) の self-test。宣言の無い repo でも、file を実行しない構文チェック
# (`.rb` に ruby -c、`.sh` に /bin/sh -n) が走ること、宣言と止める設定が既定より優先すること、repo の中の file・
# 設定・PATH が既定の command と interpreter を変えないことを確かめる。changed-scope-qa が新しい key で変わらない
# ことも見る。case の ID は Issue #814 の期待値の表 (E01〜E30) と、決めたことの追加 (X01〜X04)。
# 配備と同じ layout (hook と safe-run を同じ dir) を tmp に作る。safe-run は、起動の引数を log に書いてから本物を
# exec する wrapper にする (既定が走ったか、process を増やしていないかを見るため)。hook は PATH に依らないよう、
# 本物の Ruby で明示して起動する。設定と state は env で tmp に向け、実 HOME と実 config には触れない。
# 引数で hook の source を差し替えられる (変異での確認用): <fast-edit-check.rb>
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

edit_src=${1:-"$repo_root/shared/scripts/personal-fast-edit-check.rb"}
qa_src="$repo_root/shared/scripts/personal-changed-scope-qa.rb"
sr_src="$repo_root/shared/scripts/personal-safe-run.rb"
for f in "$edit_src" "$qa_src" "$sr_src"; do
  [ -f "$f" ] || fail "missing $f"
done
real_ruby=$(ruby -rrbconfig -e 'print RbConfig.ruby')

tmp=$(mktemp -d)
trap 'chmod -R u+rwx "$tmp" 2>/dev/null || true; rm -rf "$tmp"' EXIT

sr_log="$tmp/safe-run.log"
: > "$sr_log"
make_deploy() { # $1=dir  $2=yes|no (safe-run を置くか)
  mkdir -p "$1"
  cp "$edit_src" "$1/personal-fast-edit-check"
  cp "$qa_src" "$1/personal-changed-scope-qa"
  chmod +x "$1/personal-fast-edit-check" "$1/personal-changed-scope-qa"
  if [ "$2" = yes ]; then
    cp "$sr_src" "$1/personal-safe-run.real"
    {
      printf '#!/bin/sh\n'
      printf 'printf %%s\\\\n "$*" >> %s\n' "$(shq "$sr_log")"
      printf 'exec %s %s "$@"\n' "$(shq "$real_ruby")" "$(shq "$1/personal-safe-run.real")"
    } > "$1/personal-safe-run"
    chmod +x "$1/personal-safe-run"
  fi
}
deploy="$tmp/deploy"
make_deploy "$deploy" yes
hook="$deploy/personal-fast-edit-check"
qa_hook="$deploy/personal-changed-scope-qa"

GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_SYSTEM
GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_GLOBAL
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
mkdir -p "$tmp/home"

plain="$tmp/plain"
git init -q "$plain"
plain_real=$(ruby -e 'print File.realpath(ARGV[0])' "$plain")
no_config="$tmp/no-such-config.json"

printf 'puts 1\n' > "$plain/good.rb"
printf 'def broken(\n' > "$plain/bad.rb"
printf 'echo hi\n' > "$plain/good.sh"
printf 'if true; then\n' > "$plain/bad.sh"

# payload の値は "--" の後ろに置く (先頭が "-" の path を ruby が自分の option として読まないように)
edit_payload() { # $1=file_path
  ruby -rjson -e 'print JSON.generate({"hook_event_name" => "PostToolUse", "tool_name" => "Write",
                                       "tool_input" => {"file_path" => ARGV[0]}})' -- "$1"
}
patch_payload() { # $1=cwd  $2=patch の本文  $3=tool_response
  ruby -rjson -e 'print JSON.generate({"hook_event_name" => "PostToolUse", "tool_name" => "apply_patch", "cwd" => ARGV[0],
                                       "tool_input" => {"command" => ARGV[1]}, "tool_response" => ARGV[2]})' -- "$1" "$2" "$3"
}
# stdin の payload を hook に渡す。$1=設定の path。PATH は呼び出し元のまま (E27 だけ変える)
run_hook() {
  env AGENT_TOOLS_CHECKS_CONFIG="$1" HOME="$tmp/home" "$real_ruby" "$hook"
}
run_edit() { # $1=file_path  $2=設定の path
  edit_payload "$1" | run_hook "$2"
}
sr_count() {
  grep -c '' "$sr_log" || true
}
write_json() { # $1=出力の file  $2=Ruby の式 (ARGV[1..] を使える)。JSON にして書く
  out=$1
  expr=$2
  shift 2
  ruby -rjson -e "data = ($expr); File.write(ARGV[0], JSON.generate(data))" "$out" "$@"
}
assert_silent() { # $1=出力  $2=case
  [ -z "$1" ] || fail "$2: must be silent, got: $1"
}
assert_has() { # $1=出力  $2=含むべき文字列  $3=case
  case $1 in
    *"$2"*) ;;
    *) fail "$3: output must contain [$2], got: $1" ;;
  esac
}
assert_lacks() { # $1=出力  $2=含んではいけない文字列  $3=case
  case $1 in
    *"$2"*) fail "$3: output must not contain [$2], got: $1" ;;
  esac
}

# ---- 宣言の無い repo の既定 -----------------------------------------------------------

# E01: 宣言の無い repo の正しい .rb / .sh -> 既定が 1 回ずつ走り、何も出さない
before=$(sr_count)
out=$(run_edit "$plain/good.rb" "$no_config") || fail "E01: hook must exit 0"
assert_silent "$out" "E01 rb"
out=$(run_edit "$plain/good.sh" "$no_config") || fail "E01: hook must exit 0"
assert_silent "$out" "E01 sh"
[ "$(sr_count)" -eq $((before + 2)) ] || fail "E01: the defaults must run once per file: $(cat "$sr_log")"
tail -n 2 "$sr_log" | head -n 1 | grep -F -e "-- $real_ruby --disable=all -c $plain/good.rb" >/dev/null \
  || fail "E01: ruby-syntax must run the hook's own Ruby with --disable=all -c: $(cat "$sr_log")"
tail -n 1 "$sr_log" | grep -F -e "-- /bin/sh -n $plain/good.sh" >/dev/null \
  || fail "E01: sh-syntax must run /bin/sh -n: $(cat "$sr_log")"

# E02 / E03: 構文の誤りは既定の名前つきで model に届き、exit 0 (block しない)
out=$(run_edit "$plain/bad.rb" "$no_config") || fail "E02: hook must exit 0"
assert_has "$out" '"hookEventName":"PostToolUse"' "E02"
assert_has "$out" "[ruby-syntax (既定)] exit 1" "E02"
assert_has "$out" "bad.rb への編集が check に失敗しました" "E02"
out=$(run_edit "$plain/bad.sh" "$no_config") || fail "E03: hook must exit 0"
assert_has "$out" "[sh-syntax (既定)] exit" "E03"

# E04: 拡張子は大文字小文字を区別し、途中の拡張子には当てない -> 何も起動しない
for name in X.RB X.SH x.rb.bak x.sh.orig; do
  printf 'def broken(\n' > "$plain/$name"
  before=$(sr_count)
  out=$(run_edit "$plain/$name" "$no_config") || fail "E04 $name: hook must exit 0"
  assert_silent "$out" "E04 $name"
  [ "$(sr_count)" -eq "$before" ] || fail "E04 $name: no check may start"
done

# E05: ruby -c は BEGIN を実行しない
ruby -e 'File.write(ARGV[0], "BEGIN { File.write(#{ARGV[1].dump}, %q(x)) }\nputs 1\n")' "$plain/begin.rb" "$tmp/begin-ran"
out=$(run_edit "$plain/begin.rb" "$no_config") || fail "E05: hook must exit 0"
assert_silent "$out" "E05"
[ ! -e "$tmp/begin-ran" ] || fail "E05: BEGIN must not run"

# E06: sh -n は command も here document の中の command substitution も実行しない
{
  printf 'touch %s\n' "$(shq "$tmp/sh-ran")"
  printf 'cat <<EOF\n$(touch %s)\nEOF\n' "$(shq "$tmp/heredoc-ran")"
} > "$plain/heredoc.sh"
out=$(run_edit "$plain/heredoc.sh" "$no_config") || fail "E06: hook must exit 0"
assert_silent "$out" "E06"
[ ! -e "$tmp/sh-ran" ] || fail "E06: a command must not run"
[ ! -e "$tmp/heredoc-ran" ] || fail "E06: a command substitution in a here document must not run"

# E07: __END__ の後ろは Ruby として読まない
printf 'puts 1\n__END__\ndef (((\n' > "$plain/data.rb"
out=$(run_edit "$plain/data.rb" "$no_config") || fail "E07: hook must exit 0"
assert_silent "$out" "E07"

# E08: git の repo の外の file には既定を走らせない
mkdir -p "$tmp/loose"
printf 'def broken(\n' > "$tmp/loose/bad.rb"
before=$(sr_count)
out=$(run_edit "$tmp/loose/bad.rb" "$no_config") || fail "E08: hook must exit 0"
assert_silent "$out" "E08"
[ "$(sr_count)" -eq "$before" ] || fail "E08: no check may start outside a repo"

# E09: repo の外を指す symlink には既定を走らせない。repo の中を指す symlink には走らせる
ln -s "$tmp/loose/bad.rb" "$plain/out-link.rb"
before=$(sr_count)
out=$(run_edit "$plain/out-link.rb" "$no_config") || fail "E09: hook must exit 0"
assert_silent "$out" "E09 outside"
[ "$(sr_count)" -eq "$before" ] || fail "E09: a link to outside the repo must not be checked"
mkdir -p "$plain/sub"
printf 'def broken(\n' > "$plain/sub/target.rb"
ln -s "$plain/sub/target.rb" "$plain/in-link.rb"
out=$(run_edit "$plain/in-link.rb" "$no_config") || fail "E09: hook must exit 0"
assert_has "$out" "[ruby-syntax (既定)]" "E09 inside"

# E10: 相対 path (先頭が "-" の名前を含む) には既定を当てない
printf 'def broken(\n' > "$plain/-x.rb"
for rel in bad.rb -x.rb; do
  edit_payload "$rel" | ruby -rjson -e 'exit(JSON.parse(STDIN.read).dig("tool_input", "file_path") == ARGV[0] ? 0 : 1)' -- "$rel" \
    || fail "E10 $rel: the payload must carry the relative path as is (fixture assumption)"
  before=$(sr_count)
  out=$(cd "$plain" && run_edit "$rel" "$no_config") || fail "E10 $rel: hook must exit 0"
  assert_silent "$out" "E10 $rel"
  [ "$(sr_count)" -eq "$before" ] || fail "E10 $rel: a relative path must not be checked"
done

# E11: 成功した apply_patch の Add -> 追加した file を既定で見る
printf 'def broken(\n' > "$plain/added.rb"
patch=$(printf '*** Begin Patch\n*** Add File: added.rb\n+def broken(\n*** End Patch\n')
out=$(patch_payload "$plain" "$patch" "$(printf 'Exit code: 0\nOutput:\nSuccess.')" | run_hook "$no_config") \
  || fail "E11: hook must exit 0"
assert_has "$out" "added.rb への編集が check に失敗しました" "E11"
assert_has "$out" "[ruby-syntax (既定)]" "E11"

# E12: apply_patch の Move -> 移動先だけを見る
printf 'if true; then\n' > "$plain/moved.sh"
patch=$(printf '*** Begin Patch\n*** Update File: old.sh\n*** Move to: moved.sh\n@@\n-echo hi\n+if true; then\n*** End Patch\n')
before=$(sr_count)
out=$(patch_payload "$plain" "$patch" "$(printf 'Exit code: 0\nOutput:\nSuccess.')" | run_hook "$no_config") \
  || fail "E12: hook must exit 0"
assert_has "$out" "moved.sh への編集が check に失敗しました" "E12"
[ "$(sr_count)" -eq $((before + 1)) ] || fail "E12: only the move target may be checked: $(cat "$sr_log")"
tail -n 1 "$sr_log" | grep -F -e "$plain/moved.sh" >/dev/null || fail "E12: the move target must be checked"

# E13: 失敗した apply_patch には check を起動しない
before=$(sr_count)
out=$(patch_payload "$plain" "$patch" "$(printf 'Exit code: 1\nOutput:\nfailed')" | run_hook "$no_config") \
  || fail "E13: hook must exit 0"
assert_silent "$out" "E13"
[ "$(sr_count)" -eq "$before" ] || fail "E13: a failed patch must not start a check"

# E15: 設定が無く、既定に当たらない file -> 何も起動しない
printf 'x\n' > "$plain/note.txt"
before=$(sr_count)
out=$(run_edit "$plain/note.txt" "$no_config") || fail "E15: hook must exit 0"
assert_silent "$out" "E15"
[ "$(sr_count)" -eq "$before" ] || fail "E15: a non-target file must not start a check"

# X01: .git の中の file は対象外 (git が work tree の外として扱う)
printf 'if true; then\n' > "$plain/.git/hooks/bad.sh"
before=$(sr_count)
out=$(run_edit "$plain/.git/hooks/bad.sh" "$no_config") || fail "X01: hook must exit 0"
assert_silent "$out" "X01"
[ "$(sr_count)" -eq "$before" ] || fail "X01: a file inside .git must not be checked"

# X02: linked worktree (.git が "gitdir: " の file) と、深い directory でも repo root を見つける。label は repo 相対
(cd "$plain" && git add good.rb && git commit -qm seed)
git -C "$plain" worktree add -q "$tmp/wt" 2>/dev/null
mkdir -p "$tmp/wt/deep/er"
printf 'def broken(\n' > "$tmp/wt/deep/er/bad.rb"
out=$(run_edit "$tmp/wt/deep/er/bad.rb" "$no_config") || fail "X02: hook must exit 0"
assert_has "$out" "fast-edit-check: deep/er/bad.rb への編集" "X02"

# X03: .git が "gitdir: " で始まらない file なら repo とみなさない
mkdir -p "$tmp/fake-repo"
printf 'not a gitdir\n' > "$tmp/fake-repo/.git"
printf 'def broken(\n' > "$tmp/fake-repo/bad.rb"
before=$(sr_count)
out=$(run_edit "$tmp/fake-repo/bad.rb" "$no_config") || fail "X03: hook must exit 0"
assert_silent "$out" "X03"
[ "$(sr_count)" -eq "$before" ] || fail "X03: a plain .git file must not make a repo"

# ---- default_edit_checks の組 (E16〜E20。top-level と entry の 4 値 × 4 値) -----------------
for top in none true false bad; do
  for ent in none true false bad; do
    conf="$tmp/flags-$top-$ent.json"
    write_json "$conf" '
      top, ent, root = ARGV[1], ARGV[2], ARGV[3]
      val = { "true" => true, "false" => false, "bad" => "no" }
      h = {}
      h["default_edit_checks"] = val[top] unless top == "none"
      h[root] = { "default_edit_checks" => val[ent] } unless ent == "none"
      h' "$top" "$ent" "$plain_real"
    out=$(run_edit "$plain/bad.rb" "$conf") || fail "flags $top/$ent: hook must exit 0"
    expect_run=yes
    case $top in false | bad) expect_run=no ;; esac
    case $ent in false | bad) expect_run=no ;; esac
    if [ "$expect_run" = yes ]; then
      assert_has "$out" "[ruby-syntax (既定)]" "flags $top/$ent"
    else
      assert_lacks "$out" "[ruby-syntax (既定)]" "flags $top/$ent"
    fi
    if [ "$top" = bad ]; then
      assert_has "$out" "top-level の default_edit_checks は true か false にしてください" "flags $top/$ent"
    else
      assert_lacks "$out" "top-level の default_edit_checks" "flags $top/$ent"
    fi
    if [ "$ent" = bad ]; then
      assert_has "$out" "$plain_real の default_edit_checks は true か false にしてください" "flags $top/$ent"
    else
      assert_lacks "$out" "$plain_real の default_edit_checks" "flags $top/$ent"
    fi
  done
done

# ---- 壊れた・読めない設定 (E21 と決めたこと) -------------------------------------------
printf '{broken' > "$tmp/broken.json"
printf '[]' > "$tmp/array.json"
mkdir -p "$tmp/dir.json"
ln -s "$tmp/no-such-target.json" "$tmp/dangling.json"
for conf in broken array dir dangling; do
  before=$(sr_count)
  out=$(run_edit "$plain/bad.rb" "$tmp/$conf.json") || fail "E21 $conf: hook must exit 0"
  assert_has "$out" "設定エラー" "E21 $conf"
  assert_lacks "$out" "ruby-syntax" "E21 $conf"
  [ "$(sr_count)" -eq "$before" ] || fail "E21 $conf: no check may start with an unreadable config"
done
if [ "$(id -u)" -ne 0 ]; then
  printf '{}' > "$tmp/noread.json"
  chmod 000 "$tmp/noread.json"
  out=$(run_edit "$plain/bad.rb" "$tmp/noread.json") || fail "E21 noread: hook must exit 0"
  assert_has "$out" "設定エラー: checks.local.json を読めません" "E21 noread"
  assert_lacks "$out" "ruby-syntax" "E21 noread"
  chmod 600 "$tmp/noread.json"
  # R1 (review の must): 設定の file の親の directory に権限が無い -> 無い扱いにせず、設定エラーで止める
  mkdir -p "$tmp/locked"
  printf '{}' > "$tmp/locked/checks.local.json"
  chmod 000 "$tmp/locked"
  before=$(sr_count)
  out=$(run_edit "$plain/bad.rb" "$tmp/locked/checks.local.json") || fail "R1: hook must exit 0"
  chmod 700 "$tmp/locked"
  assert_has "$out" "設定エラー: checks.local.json を読めません" "R1"
  assert_lacks "$out" "ruby-syntax" "R1"
  [ "$(sr_count)" -eq "$before" ] || fail "R1: no check may start when the config cannot be checked"
fi

# ---- 宣言との重ね方 (E22〜E26) ---------------------------------------------------------
cat > "$tmp/pass-check" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$tmp/pass-check"
decl() { # $1=出力の file  $2=edit_checks の JSON
  write_json "$1" '{ ARGV[1] => { "edit_checks" => JSON.parse(ARGV[2]) } }' "$plain_real" "$2"
}

# E22: file に一致する有効な宣言があれば、宣言だけが走る (既定は走らない)
decl "$tmp/d22.json" "[{\"name\":\"pass\",\"pattern\":\"\\\\.rb\$\",\"command\":[\"$tmp/pass-check\"]}]"
before=$(sr_count)
out=$(run_edit "$plain/bad.rb" "$tmp/d22.json") || fail "E22: hook must exit 0"
assert_silent "$out" "E22"
[ "$(sr_count)" -eq $((before + 1)) ] || fail "E22: exactly one check (the declared one) must run"
tail -n 1 "$sr_log" | grep -F -e "-- $tmp/pass-check $plain/bad.rb" >/dev/null || fail "E22: the declared check must run: $(tail -n 1 "$sr_log")"

# E23: repo に宣言があっても、その file に一致しなければ既定が走る
decl "$tmp/d23.json" "[{\"name\":\"txt\",\"pattern\":\"\\\\.txt\$\",\"command\":[\"$tmp/pass-check\"]}]"
out=$(run_edit "$plain/bad.rb" "$tmp/d23.json") || fail "E23: hook must exit 0"
assert_has "$out" "[ruby-syntax (既定)]" "E23"

# E24〜E26: 不正な宣言 (command が無い・壊れた regex・不正な上限) は警告して、既定は走る
decl "$tmp/d24.json" '[{"name":"nocmd","pattern":"\\.rb$"}]'
decl "$tmp/d25.json" "[{\"name\":\"re\",\"pattern\":\"(\",\"command\":[\"$tmp/pass-check\"]}]"
decl "$tmp/d26.json" "[{\"name\":\"limit\",\"pattern\":\"\\\\.rb\$\",\"command\":[\"$tmp/pass-check\"],\"max_seconds\":0}]"
for d in d24 d25 d26; do
  out=$(run_edit "$plain/bad.rb" "$tmp/$d.json") || fail "$d: hook must exit 0"
  assert_has "$out" "不正な check 宣言を無視しました" "$d"
  assert_has "$out" "[ruby-syntax (既定)]" "$d"
done

# R2 (review の should): edit_checks が配列でない (object・文字列・null) -> 不正な宣言として知らせ、既定は走る
for value in '{}' '"lint"' 'null'; do
  write_json "$tmp/r2.json" '{ ARGV[1] => { "edit_checks" => JSON.parse(ARGV[2]) } }' "$plain_real" "[$value]"
  ruby -rjson -e 'd = JSON.parse(File.read(ARGV[0])); k = d.keys.first; d[k]["edit_checks"] = d[k]["edit_checks"].first; File.write(ARGV[0], JSON.generate(d))' -- "$tmp/r2.json"
  out=$(run_edit "$plain/bad.rb" "$tmp/r2.json") || fail "R2 $value: hook must exit 0"
  assert_has "$out" "不正な check 宣言を無視しました: edit_checks" "R2 $value"
  assert_has "$out" "[ruby-syntax (既定)]" "R2 $value"
done

# R3 (review の should): 一致する宣言があっても、default_edit_checks の不正な値は知らせる (宣言は走る)
write_json "$tmp/r3.json" '{ "default_edit_checks" => "no",
  ARGV[1] => { "default_edit_checks" => 1, "edit_checks" => [{ "name" => "pass", "pattern" => "\\.rb$", "command" => [ARGV[2]] }] } }' \
  "$plain_real" "$tmp/pass-check"
before=$(sr_count)
out=$(run_edit "$plain/bad.rb" "$tmp/r3.json") || fail "R3: hook must exit 0"
assert_has "$out" "top-level の default_edit_checks は true か false にしてください" "R3"
assert_has "$out" "$plain_real の default_edit_checks は true か false にしてください" "R3"
assert_lacks "$out" "ruby-syntax" "R3"
[ "$(sr_count)" -eq $((before + 1)) ] || fail "R3: only the declared check must run"

# R4 (review の should): repo root が "/" でも、root の下の file を root の中と判定し、label に "/" を残さない
ruby -e '
  load ARGV[0]
  file = File.realpath(ARGV[1])
  abort "R4: root_prefix(\"/\") must be \"/\"" unless FastEditCheck.root_prefix("/") == "/"
  abort "R4: a file under / must be inside the root /" unless FastEditCheck.real_inside_root(file, "/") == file
  label = FastEditCheck.relative_label(file, "/")
  abort "R4: the label under / must not start with /: #{label}" if label.start_with?("/")
  abort "R4: a file must not be inside an unrelated root" unless FastEditCheck.real_inside_root(file, File.realpath(ARGV[2])).nil?
' -- "$edit_src" "$plain/good.rb" "$tmp/loose" || fail "R4: root / must be handled"

# ---- P1: PATH の git と ruby (E27) ------------------------------------------------------
fake_bin="$tmp/fake-bin"
mkdir -p "$fake_bin"
{
  printf '#!/bin/sh\n'
  printf 'printf %%s\\\\n "$*" >> %s\n' "$(shq "$tmp/fake-git.log")"
  printf 'exit 1\n'
} > "$fake_bin/git"
{
  printf '#!/bin/sh\n'
  printf 'printf %%s\\\\n "$*" >> %s\n' "$(shq "$tmp/fake-ruby.log")"
  printf 'exec %s "$@"\n' "$(shq "$real_ruby")"
} > "$fake_bin/ruby"
chmod +x "$fake_bin/git" "$fake_bin/ruby"
out=$(edit_payload "$plain/bad.rb" | env PATH="$fake_bin:$PATH" AGENT_TOOLS_CHECKS_CONFIG="$tmp/d23.json" HOME="$tmp/home" \
  "$real_ruby" "$hook") || fail "E27: hook must exit 0"
assert_has "$out" "[ruby-syntax (既定)] exit 1" "E27"
[ ! -s "$tmp/fake-git.log" ] || fail "E27: the hook must not run git from PATH: $(cat "$tmp/fake-git.log")"
if [ -f "$tmp/fake-ruby.log" ] && grep -F -e "--disable=all" "$tmp/fake-ruby.log" >/dev/null; then
  fail "E27: the default check must not run ruby from PATH: $(cat "$tmp/fake-ruby.log")"
fi

# E28: safe-run を使えなければ、既定も起動せず「実行できません」を知らせる (exit 0)
make_deploy "$tmp/deploy-nosr" no
out=$(edit_payload "$plain/bad.rb" | env AGENT_TOOLS_CHECKS_CONFIG="$no_config" HOME="$tmp/home" \
  "$real_ruby" "$tmp/deploy-nosr/personal-fast-edit-check") || fail "E28: hook must exit 0"
assert_has "$out" "[ruby-syntax (既定)] check を実行できません (safe-run を使えません" "E28"

# ---- E30: changed-scope-qa は新しい key で変わらない ------------------------------------
qa_repo="$tmp/qa"
git init -q "$qa_repo"
printf 'base\n' > "$qa_repo/base.txt"
(cd "$qa_repo" && git add base.txt && git commit -qm seed)
qa_real=$(ruby -e 'print File.realpath(ARGV[0])' "$qa_repo")
cat > "$tmp/qa-fail" <<'EOF'
#!/bin/sh
echo "suite failed"
exit 1
EOF
chmod +x "$tmp/qa-fail"
write_json "$tmp/qa.json" '{ "default_edit_checks" => false,
  ARGV[1] => { "default_edit_checks" => false, "qa_checks" => [{ "name" => "suite", "command" => [ARGV[2]] }] } }' \
  "$qa_real" "$tmp/qa-fail"
printf 'dirty\n' > "$qa_repo/new.txt"
set +e
err=$(cd "$qa_repo" && printf '{"hook_event_name":"Stop","stop_hook_active":false}' \
  | env AGENT_TOOLS_CHECKS_CONFIG="$tmp/qa.json" AGENT_TOOLS_QA_STATE_DIR="$tmp/qa-state" HOME="$tmp/home" \
      "$real_ruby" "$qa_hook" 2>&1 >/dev/null)
rc=$?
set -e
[ "$rc" -eq 2 ] || fail "E30: changed-scope-qa must still block a failing scope (rc=$rc): $err"
assert_has "$err" "suite failed" "E30"
[ -n "$(ls "$tmp/qa-state")" ] || fail "E30: changed-scope-qa must still write its state"

# ---- shebang が bash の .sh (#821) -----------------------------------------------------
# case の ID は、#821 の期待値の表 (T01〜T30) と同じ番号。shebang が bash の .sh には /bin/bash -O extglob -n を、ほかの
# .sh には今までどおり /bin/sh -n をかける。shebang は「bash か」の判定にだけ使い、interpreter の path は使わない。
bash_line() { printf '%s' "-- /bin/bash -O extglob -n $1"; }
sh_line() { printf '%s' "-- /bin/sh -n $1"; }
last_sr_has() { # $1=含むべき文字列  $2=case
  tail -n 1 "$sr_log" | grep -F -e "$1" >/dev/null || fail "$2: the default must run [$1]: $(tail -n 1 "$sr_log")"
}
# T01: bash の shebang で process substitution -> bash の既定が 1 回だけ走って通り、何も出さない (/bin/sh -n では落ちる形)
printf '#!/bin/bash\nwhile read -r l; do :; done < <(printf a)\n' > "$plain/procsub.sh"
if /bin/sh -n "$plain/procsub.sh" 2>/dev/null; then fail "T01: /bin/sh -n must reject the fixture (fixture assumption)"; fi
before=$(sr_count)
out=$(run_edit "$plain/procsub.sh" "$no_config") || fail "T01: hook must exit 0"
assert_silent "$out" "T01"
[ "$(sr_count)" -eq $((before + 1)) ] || fail "T01: exactly one default must run: $(cat "$sr_log")"
last_sr_has "$(bash_line "$plain/procsub.sh")" T01
# T01 (Q1): 実行の時に extglob を入れる script の extglob の形も、構文エラーにしない
printf '#!/usr/bin/env bash\nshopt -s extglob\ncase x in +(a|b)) :;; esac\n' > "$plain/extglob.sh"
out=$(run_edit "$plain/extglob.sh" "$no_config") || fail "T01 extglob: hook must exit 0"
assert_silent "$out" "T01 extglob"
last_sr_has "$(bash_line "$plain/extglob.sh")" "T01 extglob"
# T01 (Q1): bash の shebang の本物の構文エラーは、bash の既定の名前で model に届く
printf '#!/bin/bash\nif true; then\n' > "$plain/bad-bash.sh"
out=$(run_edit "$plain/bad-bash.sh" "$no_config") || fail "T01 bad: hook must exit 0"
assert_has "$out" "[bash-syntax (既定)] exit" "T01 bad"
assert_has "$out" "bad-bash.sh への編集が check に失敗しました" "T01 bad"
# T01 (Q4): bash の既定も中身を実行しない (here document の中の command substitution と、env の BASH_ENV の file)
printf '#!/usr/bin/env bash\ncat <<EOF\n$(touch %s)\nEOF\n' "$tmp/bash-heredoc-ran" > "$plain/heredoc-bash.sh"
printf 'touch %s\n' "$tmp/bash-env-ran" > "$tmp/bash-env.sh"
out=$(edit_payload "$plain/heredoc-bash.sh" | env BASH_ENV="$tmp/bash-env.sh" AGENT_TOOLS_CHECKS_CONFIG="$no_config" \
  HOME="$tmp/home" "$real_ruby" "$hook") || fail "T01 noexec: hook must exit 0"
assert_silent "$out" "T01 noexec"
last_sr_has "$(bash_line "$plain/heredoc-bash.sh")" "T01 noexec"
[ ! -e "$tmp/bash-heredoc-ran" ] || fail "T01 noexec: bash -n must not run the command substitution in a here document"
[ ! -e "$tmp/bash-env-ran" ] || fail "T01 noexec: bash -n must not run the BASH_ENV file"

# T02〜T17・T21: shebang の判定の境目。中身は通る 1 行にして、どちらの既定が走ったかだけを見る。env の形は、人の判断で
# `env bash` だけを bash と読む (#821 の review の round 4 と 5。T03 の -S、T04 の代入の形は sh の扱いに変えた)。interpreter は
# 決まった path の一覧 (/bin/bash・/usr/bin/bash・/usr/local/bin/bash・/opt/homebrew/bin/bash と、env の /usr/bin/env) と
# 照合する (review の round 6。T08 の相対の `bash` は sh の扱いに変えた)。t31〜t48 は review で足した組
ruby -e '
  dir = ARGV[0]
  # 256 byte ちょうどで /bin/bash が終わる行 (区切りの空白で詰める。interpreter は決まった path の一覧と照合するため)
  cut = "#!" + " " * (256 - 2 - 9) + "/bin/bash"
  {
    "t02" => "#!/usr/bin/env bash\n", "t03" => "#!/usr/bin/env -S bash -e\n", "t04" => "#!/usr/bin/env VAR=1 bash\n",
    "t05" => "#!/usr/bin/env -u NAME bash\n", "t06" => "#!/usr/bin/env -u bash zsh\n", "t07" => "#!/opt/homebrew/bin/bash\n",
    "t08" => "#!bash\n", "t09" => "#! /bin/bash\n", "t10" => "#!\t/bin/bash\n", "t10b" => "#!/usr/bin/env\tbash\n",
    "t11" => "#!/bin/bash\r\n",
    "t13" => "\xEF\xBB\xBF#!/bin/bash\n".b, "t14" => "#!/bin/bash5\n", "t15" => "#!/bin/Bash\n",
    "t16" => "#!/bin/bash " + "x" * 300 + "\n", "t17" => cut + "5\n", "t21" => "#!/bin/zsh\n",
    "t31" => "#!/bin/bash/\n", "t32" => "#!/usr/bin/env bash/\n", "t33" => "#!/usr/bin/env = bash\n",
    "t34" => "#!/usr/bin/env -i bash\n", "t35" => "#!/usr/bin/env -- A=1 bash\n", "t36" => "#!/usr/bin/env -S ${HOME}/bin/bash\n",
    "t37" => "#!/usr/bin/env -S /bin/bash -e\n", "t38" => "#!/usr/bin/env PATH= bash\n",
    "t39" => "#!/usr/bin/env FOO=/bin/bash\n", "t40" => "#!/usr/bin/env -i/bin/bash\n", "t41" => "#!/usr/bin/env /bin/bash\n",
    "t42" => "#!FOO=/bin/bash\n", "t43" => "#!/tmp/env bash\n", "t44" => "#!/tmp/bash\n", "t45" => "#!/usr/bin/bash\n",
    "t46" => "#!/usr/local/bin/bash -e\n", "t47" => "#!/tmp/a=/bash\n", "t48" => "#!/usr/bin/envx bash\n",
  }.each { |name, head| File.binwrite(File.join(dir, "#{name}.sh"), head + "echo ok\n") }
  # 改行の無い shebang だけの file と、256 byte ちょうどで終わる file (切れていない)
  File.binwrite(File.join(dir, "t12.sh"), "#!/bin/bash")
  File.binwrite(File.join(dir, "t17b.sh"), cut)
  abort "cut length" unless cut.bytesize == 256
' -- "$plain" || fail "T02: fixtures"
for spec in t02:bash t03:sh t04:sh t05:sh t06:sh t07:bash t08:sh t09:bash t10:bash t10b:bash t11:bash t12:bash t13:sh t14:sh \
  t15:sh t16:bash t17:sh t17b:bash t21:sh t31:sh t32:sh t33:sh t34:sh t35:sh t36:sh t37:sh t38:sh t39:sh t40:sh t41:sh \
  t42:sh t43:sh t44:sh t45:bash t46:bash t47:sh t48:sh; do
  name=${spec%%:*}
  kind=${spec#*:}
  before=$(sr_count)
  out=$(run_edit "$plain/$name.sh" "$no_config") || fail "$name: hook must exit 0"
  assert_silent "$out" "$name"
  [ "$(sr_count)" -eq $((before + 1)) ] || fail "$name: exactly one default must run"
  if [ "$kind" = bash ]; then
    last_sr_has "$(bash_line "$plain/$name.sh")" "$name"
  else
    last_sr_has "$(sh_line "$plain/$name.sh")" "$name"
  fi
done

# near (review の round 8): interpreter の path は、一覧と完全に一致するときだけ受ける。一覧の path ごと (と env の後の
# `bash` の語) に、近いが違う形 (末尾を 1 字削る、1 字足す、前に足す、大文字を混ぜる、末尾に / を付ける) を作り、どれも
# bash としないことを確かめる (前方一致・逆向きの前方一致・後方一致・大文字小文字を無視する照合を落とす)
ruby -e '
  load ARGV[0]
  # 許す path は test の側で固定する (実装の一覧に path を足す変更を通さない。review の round 9)
  bash_paths = %w[/bin/bash /usr/bin/bash /usr/local/bin/bash /opt/homebrew/bin/bash]
  abort "near: BASH_PATHS must be exactly #{bash_paths}" unless FastEditCheck::BASH_PATHS == bash_paths
  abort "near: ENV_PATH must be /usr/bin/env" unless FastEditCheck::ENV_PATH == "/usr/bin/env"
  near = ->(p) { [p[0...-1], "#{p}x", "/x#{p}", p.sub(/[a-z](?=[^a-z]*\z)/) { |c| c.upcase }, "#{p}/"] }
  bash_paths.each do |path|
    abort "near: #{path} must count as bash" unless FastEditCheck.shebang_names_bash?("#!#{path}\n", false)
    near.call(path).each do |other|
      abort "near: #{other} must not count as bash" if FastEditCheck.shebang_names_bash?("#!#{other}\n", false)
    end
  end
  env = FastEditCheck::ENV_PATH
  abort "near: #{env} bash must count as bash" unless FastEditCheck.shebang_names_bash?("#!#{env} bash\n", false)
  near.call(env).each do |other|
    abort "near: #{other} bash must not count as bash" if FastEditCheck.shebang_names_bash?("#!#{other} bash\n", false)
  end
  near.call("bash").each do |word|
    abort "near: #{env} #{word} must not count as bash" if FastEditCheck.shebang_names_bash?("#!#{env} #{word}\n", false)
  end
' -- "$edit_src" || fail "near: the interpreter must match the list exactly"

# T18: 空の .sh -> sh の既定で見て、何も出さない
: > "$plain/empty.sh"
out=$(run_edit "$plain/empty.sh" "$no_config") || fail "T18: hook must exit 0"
assert_silent "$out" "T18"
last_sr_has "$(sh_line "$plain/empty.sh")" T18
# T19: shebang が sh の構文エラー -> sh の既定の名前で model に届く (bash へ切り替えない)
printf '#!/bin/sh\nif true; then\n' > "$plain/bad-sh-shebang.sh"
out=$(run_edit "$plain/bad-sh-shebang.sh" "$no_config") || fail "T19: hook must exit 0"
assert_has "$out" "[sh-syntax (既定)] exit" "T19"
last_sr_has "$(sh_line "$plain/bad-sh-shebang.sh")" T19
# T22: repo の中を指す symlink -> 参照先の shebang で判定し、payload の path で bash の既定を走らせる
ln -s procsub.sh "$plain/link-bash.sh"
out=$(run_edit "$plain/link-bash.sh" "$no_config") || fail "T22: hook must exit 0"
assert_silent "$out" "T22"
last_sr_has "$(bash_line "$plain/link-bash.sh")" T22
# T25: 読めない regular file (先頭を読めない) -> sh の扱い。check も読めないので、失敗が model に届く
printf '#!/bin/bash\nwhile read -r l; do :; done < <(printf a)\n' > "$plain/noread.sh"
chmod 000 "$plain/noread.sh"
out=$(run_edit "$plain/noread.sh" "$no_config") || fail "T25: hook must exit 0"
chmod 644 "$plain/noread.sh"
assert_has "$out" "[sh-syntax (既定)] exit" "T25"
last_sr_has "$(sh_line "$plain/noread.sh")" T25
# T26: その file に一致する有効な宣言 -> 宣言だけが走る (bash の既定は走らない)
write_json "$tmp/d821-decl.json" '{ ARGV[1] => { "edit_checks" => [{ "name" => "pass", "pattern" => "\\.sh$", "command" => [ARGV[2]] }] } }' \
  "$plain_real" "$tmp/pass-check"
before=$(sr_count)
out=$(run_edit "$plain/procsub.sh" "$tmp/d821-decl.json") || fail "T26: hook must exit 0"
assert_silent "$out" "T26"
[ "$(sr_count)" -eq $((before + 1)) ] || fail "T26: exactly one check (the declared one) must run"
last_sr_has "-- $tmp/pass-check $plain/procsub.sh" T26
# T27: 既定を止めた repo -> bash の既定も走らない
write_json "$tmp/d821-off.json" '{ ARGV[1] => { "default_edit_checks" => false } }' "$plain_real"
before=$(sr_count)
out=$(run_edit "$plain/bad-bash.sh" "$tmp/d821-off.json") || fail "T27: hook must exit 0"
assert_silent "$out" "T27"
[ "$(sr_count)" -eq "$before" ] || fail "T27: no default may run when the defaults are off"
# T28: 一致するのが不正な宣言だけ -> 設定エラーを知らせ、shebang に応じた既定 (bash) を走らせる
write_json "$tmp/d821-bad.json" '{ ARGV[1] => { "edit_checks" => [{ "name" => "broken", "pattern" => "\\.sh$" }] } }' "$plain_real"
out=$(run_edit "$plain/bad-bash.sh" "$tmp/d821-bad.json") || fail "T28: hook must exit 0"
assert_has "$out" "設定エラー" "T28"
assert_has "$out" "[bash-syntax (既定)] exit" "T28"
last_sr_has "$(bash_line "$plain/bad-bash.sh")" T28
# T29: /bin/bash が無い machine -> bash の既定を選んだうえで「実行できません」を知らせ、PATH の bash にも /bin/sh にも
# 切り替えない (hook の写しの固定の path を、無い path に替えて流す)
make_deploy "$tmp/deploy-nobash" yes
ruby -e 'f = ARGV[0]; s = File.read(f); n = s.sub!(%q("/bin/bash", "-O"), %Q("#{ARGV[1]}", "-O")); abort "T29: no fixed bash path" unless n
  File.write(f, s)' -- "$tmp/deploy-nobash/personal-fast-edit-check" "$tmp/no-such-dir/bash"
before=$(sr_count)
out=$(edit_payload "$plain/procsub.sh" | env AGENT_TOOLS_CHECKS_CONFIG="$no_config" HOME="$tmp/home" \
  "$real_ruby" "$tmp/deploy-nobash/personal-fast-edit-check") || fail "T29: hook must exit 0"
assert_has "$out" "[bash-syntax (既定)] check を実行できません" "T29"
[ "$(sr_count)" -eq $((before + 1)) ] || fail "T29: exactly one start must be tried"
last_sr_has "-- $tmp/no-such-dir/bash -O extglob -n $plain/procsub.sh" T29
# T30: PATH の bash を使わない (固定の /bin/bash だけ)
{
  printf '#!/bin/sh\n'
  printf 'printf %%s\\\\n "$*" >> %s\n' "$(shq "$tmp/fake-bash.log")"
  printf 'exit 1\n'
} > "$fake_bin/bash"
chmod +x "$fake_bin/bash"
out=$(edit_payload "$plain/procsub.sh" | env PATH="$fake_bin:$PATH" AGENT_TOOLS_CHECKS_CONFIG="$no_config" HOME="$tmp/home" \
  "$real_ruby" "$hook") || fail "T30: hook must exit 0"
assert_silent "$out" "T30"
last_sr_has "$(bash_line "$plain/procsub.sh")" T30
[ ! -e "$tmp/fake-bash.log" ] || fail "T30: the default must not run bash from PATH: $(cat "$tmp/fake-bash.log")"
# D5: 先頭は、確かめた実 path を引き直さずに開き、止まらない形で、regular file と確かめてから読む (FIFO・directory は bash と
# しない。symlink は呼ぶ側が渡す実 path で読み、link の path を渡されても辿らない)
mkfifo "$tmp/fifo.sh"
ruby -e '
  load ARGV[0]
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  abort "D5: a FIFO must not count as bash" if FastEditCheck.bash_shebang?(ARGV[1])
  abort "D5: reading a FIFO must not block" if Process.clock_gettime(Process::CLOCK_MONOTONIC) - t > 2
  abort "D5: a directory must not count as bash" if FastEditCheck.bash_shebang?(ARGV[2])
  abort "D5: the real path of a bash file must count as bash" unless FastEditCheck.bash_shebang?(File.realpath(ARGV[3]))
  abort "D5: a link path must not be followed (the caller passes the checked real path)" if FastEditCheck.bash_shebang?(ARGV[3])
  abort "D5: a missing file must not count as bash" if FastEditCheck.bash_shebang?(ARGV[4])
  # 書き手が bash の shebang を書き込んだ FIFO も、regular file でないので bash としない (読めば bash に見える形)
  hold = File.open(ARGV[1], File::RDONLY | File::NONBLOCK)
  writer = File.open(ARGV[1], File::WRONLY)
  writer.write("#!/bin/bash\n")
  writer.flush
  abort "D5: a FIFO holding a bash shebang must not count as bash" if FastEditCheck.bash_shebang?(ARGV[1])
  writer.close
  hold.close
' -- "$edit_src" "$tmp/fifo.sh" "$tmp" "$plain/link-bash.sh" "$tmp/no-such.sh" || fail "D5: how the head is read"
# D5 (review の round 1): 読むのは 256 byte まで (先が続くかは descriptor の size で知る)
ruby -e '
  load ARGV[0]
  path = ARGV[1]
  File.binwrite(path, "#!/bin/bash " + "x" * 2000 + "\n")
  sizes = []
  File.singleton_class.send(:alias_method, :orig_open, :open)
  File.define_singleton_method(:open) do |*a, &blk|
    orig_open(*a) do |io|
      io.define_singleton_method(:read) { |n = nil, *rest| sizes << n; super(n, *rest) }
      blk.call(io)
    end
  end
  abort "D5 size: a long bash shebang line must count as bash" unless FastEditCheck.bash_shebang?(File.realpath(path))
  abort "D5 size: must read at most 256 bytes, read #{sizes.inspect}" unless sizes == [256]
' -- "$edit_src" "$plain/long-bash.sh" || fail "D5 size: the head is read up to 256 bytes"

# must (review の round 1): shebang の語に NUL byte があっても例外を出さず、sh の扱いにして検査を続ける。同じ apply_patch
# の後ろの file も検査する
ruby -e '
  load ARGV[0]
  ["#!/bin/ba\0sh\n", "#!/usr/bin/env ba\0sh\n", "#!\0\n", "#!/usr/bin/env -S\0 bash\n", "#!/usr/bin/env A=\0 bash\n",
   "#!/bin/bash \0\n"].each do |head|
    got = FastEditCheck.shebang_names_bash?(head, false)
    abort "NUL: #{head.inspect} must not count as bash" unless got == false
  end
' -- "$edit_src" || fail "NUL: the classifier must not raise on NUL"
printf '#!/bin/ba\000sh\necho ok\n' > "$plain/nul.sh"
printf 'def broken(\n' > "$plain/after-nul.rb"
patch=$(printf '*** Begin Patch\n*** Add File: nul.sh\n+echo ok\n*** Add File: after-nul.rb\n+def broken(\n*** End Patch\n')
before=$(sr_count)
out=$(patch_payload "$plain" "$patch" "$(printf 'Exit code: 0\nOutput:\nSuccess.')" | run_hook "$no_config") \
  || fail "NUL: hook must exit 0"
[ "$(sr_count)" -eq $((before + 2)) ] || fail "NUL: both files must be checked: $(tail -n 3 "$sr_log")"
grep -F -e "$(sh_line "$plain/nul.sh")" "$sr_log" >/dev/null || fail "NUL: the file with NUL must be checked with /bin/sh -n"
assert_has "$out" "after-nul.rb への編集が check に失敗しました" "NUL"

# env (review の round 3〜5): env の後の語の並びを、本物の /usr/bin/env と突き合わせる。13 個の語 (代入、空の PATH、escape と
# 引用、${X}、basename が bash の代入と option を含む) の 1〜3 個の並び (2379 通り) で、
# kernel が「#!/usr/bin/env <並び>」の file に対して行う起動 (/usr/bin/env <並び> <file>。macOS の kernel は shebang の引数を
# 空白で分けて渡す。2026-11-30 に測った) を、probe の file で直接行う。PATH の先頭に、引数に関わらず IS-BASH と出す偽の
# bash を置く。bash と判定した並びは、本当に env が bash を起動することを確かめる。逆向き (bash で動くのに sh の扱い) は、今の /bin/sh -n のままなので許し、数だけを
# 出す。probe の shebang は zsh にして、env が command を受け取らずに probe を起動しても回らず、bash とも出ないようにする
mkdir -p "$tmp/oracle"
printf '#!/bin/zsh\n[ -n "$BASH_VERSION" ] && echo IS-BASH\n' > "$tmp/oracle/probe"
mkdir -p "$tmp/oracle/bin"
printf '#!/bin/sh\necho IS-BASH\n' > "$tmp/oracle/bin/bash"
chmod 700 "$tmp/oracle/probe" "$tmp/oracle/bin/bash"
ruby -rtimeout -e '
  load ARGV[0]
  probe = ARGV[1]
  # path の語は偽の bash の絶対 path (本物の /bin/bash は、後ろの語を script として読み、probe を読まないため)
  fake = "#{File.dirname(probe)}/bin/bash"
  tokens = ["bash", fake, "zsh", "A=1", "PATH=", "-i", "-S", "--", "A=1\\", "\x27x", "${X}bash", "FOO=#{fake}", "-i#{fake}"]
  seqs = tokens.map { |t| [t] } + tokens.product(tokens) + tokens.product(tokens, tokens)
  wrong = []
  missed = 0
  seqs.each do |seq|
    said = FastEditCheck.shebang_names_bash?("#!/usr/bin/env #{seq.join(" ")}\n", false)
    reader, writer = IO.pipe
    pid = Process.spawn({ "PATH" => "#{File.dirname(probe)}/bin:/usr/bin:/bin" }, "/usr/bin/env", *seq, probe,
                        in: File::NULL, out: writer, err: File::NULL)
    writer.close
    ran = begin
      Timeout.timeout(5) { Process.wait(pid) }
      reader.read.include?("IS-BASH")
    rescue Timeout::Error
      Process.kill("KILL", pid)
      Process.wait(pid)
      false
    ensure
      reader.close
    end
    wrong << seq.join(" ") if said && !ran
    missed += 1 if ran && !said
  end
  abort "env: classified as bash but env does not run bash: #{wrong.first(5).inspect} (#{wrong.size})" unless wrong.empty?
  warn "env: #{seqs.size} sequences checked, #{missed} run bash but are left to /bin/sh -n"
' -- "$edit_src" "$tmp/oracle/probe" || fail "env: the bash classification must agree with the real env"

# T24 (review の round 1): .sh という名前の FIFO は、今の対象の選び方で対象外 (先頭も読まず、check も起動しない)
mkfifo "$plain/fifo.sh"
before=$(sr_count)
out=$(run_edit "$plain/fifo.sh" "$no_config") || fail "T24: hook must exit 0"
assert_silent "$out" "T24"
[ "$(sr_count)" -eq "$before" ] || fail "T24: a FIFO must not start a check"
rm -f "$plain/fifo.sh"
# T23 (review の round 1): repo の外を指す .sh の symlink -> 既定を起動しない
printf '#!/bin/bash\nif true; then\n' > "$tmp/outside-bash.sh"
ln -s "$tmp/outside-bash.sh" "$plain/out-link.sh"
before=$(sr_count)
out=$(run_edit "$plain/out-link.sh" "$no_config") || fail "T23: hook must exit 0"
assert_silent "$out" "T23"
[ "$(sr_count)" -eq "$before" ] || fail "T23: a link out of the repo must not start a check"
# T23・T26・T27 (review の round 1): 先頭を読むのは、既定を走らせると決めた後だけ。hook を同じ process で動かし、先頭を読む
# helper の呼び出しを記録する (配備の写しを load して、同じ dir の safe-run を使う)。正しい .sh では 1 回、確かめた実 path で
# 呼ぶ (対照)。repo の外を指す link、宣言が一致する file、既定を止めた repo、.rb では呼ばない
ruby -rjson -rstringio -e '
  load ARGV[0]
  calls = []
  FastEditCheck.define_singleton_method(:bash_shebang?) { |real| calls << real; false }
  edit = lambda do |file, conf|
    calls.clear
    ENV["AGENT_TOOLS_CHECKS_CONFIG"] = conf
    $stdin = StringIO.new(JSON.generate("hook_event_name" => "PostToolUse", "tool_name" => "Write",
                                        "tool_input" => { "file_path" => file }))
    saved = $stdout
    $stdout = StringIO.new
    FastEditCheck.run
    $stdout = saved
    calls.dup
  end
  procsub, no_config, out_link, decl, off, good_rb, procsub_real = ARGV[1..]
  got = edit.call(procsub, no_config)
  abort "read: the head must be read once with the checked real path, got #{got.inspect}" unless got == [procsub_real]
  { "T23" => [out_link, no_config], "T26" => [procsub, decl], "T27" => [procsub, off], "rb" => [good_rb, no_config] }.each do |id, (file, conf)|
    got = edit.call(file, conf)
    abort "#{id}: the head must not be read, got #{got.inspect}" unless got.empty?
  end
' -- "$hook" "$plain/procsub.sh" "$no_config" "$plain/out-link.sh" "$tmp/d821-decl.json" "$tmp/d821-off.json" \
  "$plain/good.rb" "$plain_real/procsub.sh" || fail "read: when the head is read"

# X04: 設定はあるが、どの repo の entry にも当たらない .txt -> 何も起動しない (repo root の探索は process を使わない)
write_json "$tmp/other.json" '{ ARGV[1] => { "edit_checks" => [{ "name" => "any", "pattern" => ".", "command" => [ARGV[2]] }] } }' \
  "$tmp/elsewhere" "$tmp/pass-check"
before=$(sr_count)
out=$(run_edit "$plain/note.txt" "$tmp/other.json") || fail "X04: hook must exit 0"
assert_silent "$out" "X04"
[ "$(sr_count)" -eq "$before" ] || fail "X04: a non-target file must not start a check"

echo "ok: fast-edit-default-checks self-test"
