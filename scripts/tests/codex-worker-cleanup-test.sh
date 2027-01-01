#!/bin/sh
# #1070。LAUNCH.md の公開先の確認から片付けまでを同じ sh で走らせる。引数で LAUNCH.md を差し替えられる。
# 文で指示された tab の件数判定と ID の保存、各 pane の process-info の確認は test が補う。
# その指示自体の変更は検出しない。gh、packet の読み取り、herdr と時計は代役を使い、git と退避は一時 dir で実行する。
set -eu
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
launch=${1:-"$repo_root/shared/skills/personal-codex-worker/LAUNCH.md"}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=$(CDPATH='' cd -- "$tmp" && pwd -P)
isolate_git_fixture_env "$base/git-env"
export GIT_ALLOW_PROTOCOL='' GH_REPO='' HERDR_WORKSPACE_ID=ws

ruby -r"$script_dir/lib/markdown_units" - "$launch" "$base" <<'RUBY'
MU = MarkdownUnits
path, out = ARGV
launch = File.read(path, encoding: "UTF-8")
cleanup = MU.section(launch, "## 11. 後始末 (packet が done になったとき。後始末モード)") or abort "後始末の節が無い"
blocks = lambda do |doc, heading|
  body = MU.section(doc, heading) or abort "#{heading} が無い"
  MU.blocks(body).select { |info, _| info == "sh" }.map(&:last)
end
publish = blocks.call(launch, "## 9. 回収 (fetch) と trailer 検査と PR").fetch(-1)
File.write(File.join(out, "publish.sh"), publish)
steps = {
  "### 前提 (done と merge)" => %w[premise],
  "### tab の確認 (まだ閉じない)" => %w[tabs owner],
  "### clone の確認 (まだ移さない)" => %w[clone],
  "### 片付ける (確認がすべて通った後)" => %w[finish]
}
order = MU.sections(cleanup, 3).map { |title, _| MU.squash("### #{title}") }
expected = steps.keys.map { |heading| MU.squash(heading) }
abort "後始末の段が欠けているか順序が違う" unless order.select { |h| expected.include?(h) } == expected
steps.each do |heading, names|
  parts = blocks.call(cleanup, heading)
  abort "#{heading} の sh の数が違う" unless parts.size == names.size
  names.zip(parts).each do |name, body|
    body.sub!("label=<'#<issue>' の shell literal>", "label='#12'") if name == "tabs"
    if name == "clone"
      body.sub!("clone=<SKILL.md §3 の置き場 (<main worktree>-clones/<issue>) の path の shell literal>",
                'clone="$main-clones/$issue"')
    end
    File.write(File.join(out, "#{name}.sh"), body)
  end
end
RUBY

cat > "$base/run.sh" <<'SH'
unset slug prev_run panes tab clone_root cleaned dest
issue=12
stage=publish
trap 'echo "$stage" > "$fixture/stage"' EXIT
. "$base/publish.sh"
stage=premise
. "$base/premise.sh"
stage=tabs
. "$base/tabs.sh" > "$fixture/ids" || exit 1
tab=$(cat "$fixture/ids") || exit 1
[ "$(wc -l < "$fixture/ids")" -le 1 ] || exit 1

check_processes() {
  while IFS= read -r pane; do
    info=$(herdr pane process-info --pane "$pane") || exit 1
    printf '%s' "$info" | jq -e '.result.process_info.foreground_processes |
      type == "array" and all(.[]; (.name | type == "string") and .name != "codex")' >/dev/null || exit 1
  done < "$fixture/pane-ids"
}
if [ -n "$tab" ]; then
  stage=owner
  . "$base/owner.sh"
  printf '%s' "$panes" | jq -er --arg tab "$tab" '.result.panes[] | select(.tab_id == $tab) | .pane_id' > "$fixture/pane-ids" || exit 1
  check_processes
fi
stage=clone
. "$base/clone.sh"
if [ -n "$clone_root" ]; then
  printf '%s' "$panes" | jq -r --arg issue "$issue" '
    .result.panes[] | select((.label // "") | test("^worker-" + $issue + "(-r[0-9]+)?$")) | .pane_id
  ' > "$fixture/pane-ids" || exit 1
  check_processes
fi
stage=finish
. "$base/finish.sh"
SH

mkdir "$base/bin"
cat > "$base/bin/gh" <<'SH'
#!/bin/sh
[ "$PWD" = "$main" ] || exit 9
case "$*" in
  'repo view --json nameWithOwner --jq .nameWithOwner') echo owner/repo ;;
  'pr view 34 --repo owner/repo --json state,headRefName') echo '{"state":"MERGED","headRefName":"feat/12-x"}' ;;
  *) exit 9 ;;
esac
SH
cat > "$base/bin/packet" <<'SH'
#!/bin/sh
case "$*" in
  'list --json --all') jq -n --arg run "$fixture/run" '[{issue:12,state:"done",run:null,last_run:$run,pr:34,branch:"feat/12-x"}]' ;;
  dir) echo "$PWD/.agent-packets" ;;
  *) exit 9 ;;
esac
SH
cat > "$base/bin/date" <<'SH'
#!/bin/sh
[ "$*" = '-u +%Y%m%dT%H%M%SZ' ] || exit 9
echo 20261231T235959Z
SH
cat > "$base/bin/herdr" <<'SH'
#!/bin/sh
case "$*" in
  'tab list --workspace ws') cat "$fixture/tabs" ;;
  'pane list --workspace ws') cat "$fixture/panes" ;;
  'pane process-info --pane p1'|'pane process-info --pane p2')
    echo "$4" >> "$fixture/checked"
    echo '{"result":{"process_info":{"foreground_processes":[{"name":"sh"}]}}}' ;;
  'tab close '*)
    echo "$*" >> "$fixture/closed"
    [ "$*" = 'tab close t1' ] && [ -f "$fixture/open" ] || exit 9
    [ ! -e "$main-clones/.cleaned/12-20261231T235959Z/file" ] || exit 9
    rm "$fixture/open" ;;
  *) exit 9 ;;
esac
SH
chmod +x "$base/bin/"*
export base fixture main
packet_cli="$base/bin/packet"
export packet_cli

# 第 2 引数は止まる段。finish まで進む場合だけ exit 0 を求める。
run_case() {
  name=$1
  fixture="$base/$name"
  main="$fixture/my repo"
  clone="$main-clones/12"
  cleaned="$main-clones/.cleaned"
  dest="$cleaned/12-20261231T235959Z"
  mkdir -p "$fixture/run" "$main-clones"
  git init -q --template="$git_template_dir" "$main"
  git -C "$main" remote add origin https://github.com/owner/repo.git
  echo t1 > "$fixture/run/tab-id"
  root=$clone
  label=worker-12-r2
  tabs='{"tab_id":"t1","label":"#12"}'
  case "$name" in
    push-url) git -C "$main" remote set-url --push origin https://github.com/other/repo.git ;;
    tab-id) echo t2 > "$fixture/run/tab-id" ;;
    duplicate) tabs="$tabs,"'{"tab_id":"t2","label":"#12"}' ;;
    pane-label) label=unrelated ;;
    clone-root) root="$fixture/other" ;;
    clone-link) root="$fixture/real"; mkdir "$root"; ln -s "$root" "$clone" ;;
    cleaned-link) mkdir "$fixture/other"; ln -s "$fixture/other" "$cleaned" ;;
    collision) mkdir -p "$dest" ;;
    no-tab) tabs='' ;;
  esac
  jq -n --arg root "$root" '{clone_root:$root}' > "$fixture/run/preflight.json"
  if [ "$name" != no-clone ]; then
    mkdir -p "$clone/.git"
    echo index > "$clone/.git/index"
    echo uncommitted > "$clone/file"
  fi
  printf '{"result":{"tabs":[%s]}}\n' "$tabs" > "$fixture/tabs"
  if [ "$name" = no-tab ]; then
    echo '{"result":{"panes":[]}}' > "$fixture/panes"
  else
    touch "$fixture/open"
    jq -n --arg label "$label" '{result:{panes:[
      {tab_id:"t1",pane_id:"p1",label:"worker-12"},{tab_id:"t1",pane_id:"p2",label:$label}
    ]}}' > "$fixture/panes"
  fi
  case "$name" in
    bad-tabs) echo '{' > "$fixture/tabs" ;;
    bad-panes) echo '{' > "$fixture/panes" ;;
  esac

  rc=0
  (cd "$main" && PATH="$base/bin:$PATH" sh -u "$base/run.sh") > "$fixture/log" 2>&1 || rc=$?
  stage=$(cat "$fixture/stage")
  expected=1
  if [ "$2" = finish ]; then expected=0; fi
  [ "$stage" = "$2" ] && [ "$rc" = "$expected" ] || fail "$name: $stage exit $rc (期待 $2 exit $expected) $(cat "$fixture/log")"
  kept=$clone
  if [ "$expected" = 1 ] || [ "$name" = no-tab ]; then
    [ ! -e "$fixture/closed" ] || fail "$name: tab を閉じようとした"
    [ "$name" = no-tab ] || [ -f "$fixture/open" ] || fail "$name: tab が消えた"
  else
    [ ! -e "$fixture/open" ] && [ "$(cat "$fixture/closed")" = 'tab close t1' ] || fail "$name: 対象の tab を閉じていない"
    for pane in p1 p2; do
      grep -qx "$pane" "$fixture/checked" || fail "$name: $pane の process-info を読んでいない"
    done
  fi
  if [ "$expected" = 0 ]; then
    [ ! -e "$clone" ] || fail "$name: clone が残った"
    kept=$dest
  fi
  if [ "$name" != no-clone ]; then
    [ "$(cat "$kept/.git/index")" = index ] && [ "$(cat "$kept/file")" = uncommitted ] || fail "$name: clone の中身が違う"
  fi
  if [ "$expected" = 1 ] && [ "$name" != collision ] && [ "$name" != cleaned-link ]; then
    [ ! -e "$cleaned" ] || fail "$name: 確認中に退避先を作った"
  fi
  case "$name" in
    no-clone) [ ! -e "$cleaned" ] || fail "$name: clone が無いのに退避先を作った" ;;
    clone-link) [ -L "$clone" ] || fail "$name: clone の symlink が消えた" ;;
    cleaned-link) [ -L "$cleaned" ] && [ ! -e "$dest" ] || fail "$name: .cleaned の symlink かリンク先が変わった" ;;
    collision) [ -d "$dest" ] && [ -z "$(ls -A "$dest")" ] || fail "$name: 既存の退避先が変わった" ;;
  esac
}

run_case normal finish
run_case push-url publish
run_case tab-id owner
run_case duplicate tabs
run_case pane-label owner
run_case clone-root clone
run_case clone-link clone
run_case cleaned-link clone
run_case collision clone
run_case bad-tabs tabs
run_case bad-panes tabs
run_case no-tab finish
run_case no-clone finish
echo "ok: codex-worker-cleanup"
