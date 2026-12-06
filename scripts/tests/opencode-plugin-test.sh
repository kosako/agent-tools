#!/bin/sh
# shared/plugins/personal-agent-tools.js (OpenCode plugin, #295 PR 1 / PR 2) の self-test。
# build.sh で tmp の最小 fixture から生成した plugin (marker 行つき) を node で import し、
# server(fakeCtx, {timeoutMs, termGraceMs}) が返す hooks 経由で safe-gh の注記、品質ループ (fast-edit-check /
# changed-scope-qa)、fail-open、timeout の止め方 (#467。TERM → 猶予 → KILL)、init の目印の行 (#343) を確かめる
# (node 側: lib/opencode-plugin-test.mjs)。
# hook script は shared/scripts の実物を tmp の home に置いて呼ぶ。check は tmp の git repo と記録つきの
# fake を使う。目印の行の build_id の期待値は、生成物の 1 行目を実装の PluginMarker.owned で読んだ値。
# 実物の tool home も network も使わない。node が無ければ fail にする (skip にしない)。
# node の case は 2 つの pass (既定と、構文の自動判定の無い Node の再現) で走らせ、2 つを並べる (#910)。
# 生成物は ESM 構文の .js なので、隣に {"type":"module"} の package.json を置いてモジュール形式を明示し、
# Node の構文の自動判定と祖先の package.json に頼らない (#396)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
build="$script_dir/../build.sh"
node_cases="$script_dir/lib/opencode-plugin-test.mjs"
hook_source="$repo_root/shared/scripts/personal-safe-gh-hook.rb"
fast_edit_source="$repo_root/shared/scripts/personal-fast-edit-check.rb"
qa_source="$repo_root/shared/scripts/personal-changed-scope-qa.rb"
# 実物の hook は同じ dir の personal-safe-run の子として check を起動する (#467)
safe_run_source="$repo_root/shared/scripts/personal-safe-run.rb"
plugin_marker_lib="$repo_root/scripts/lib/plugin_marker.rb"

command -v node >/dev/null 2>&1 || fail "node is required (the plugin cases run with node)"
for source in "$hook_source" "$fast_edit_source" "$qa_source" "$safe_run_source"; do
  [ -f "$source" ] || fail "missing hook script source: $source"
done

tmp=$(mktemp -d)
tmp_real=
self_pgid=
self_uid=
default_pid=
no_detect_pid=

# 中断の後片付けで止める、test が起動した process を「pid pgid」の行で出す。目印は 2 つある。argv に $tmp の下の
# path を持つこと (node の pass、plugin が起動した題材の script、node の spawnSync の子) と、cwd が $tmp の下にある
# こと (題材の script が起動した sleep など。plugin は ctx の directory を cwd に渡す)。cwd で見つけたいのは、親も
# group の leader も先に終わった子 (P8 の猶予の間の、TERM を無視する子など。ppid は 1 になり、argv に目印が無い)。
# cwd は lsof で、この sh より後に起動した自分の process だけについて読む (test の process はすべてここに入る。
# 全部の process を読むと、混んだ machine では 1 回に 0.5 秒かかる)。目印のある process から、子 (ppid) と、同じ
# process group の member をたどって足す。自分の group はたどらない (node の pass と spawnSync の子は argv の目印と
# 親子で見つかる。group には親の process も居うる)。自分と祖先、zombie は出さない。$tmp は awk に環境で渡す (argv
# に置くと、走査する awk 自身が目印を持つ)。
leftover_processes() {
  lp_ps=$(ps -A -ww -o pid= -o ppid= -o pgid= -o uid= -o etime= -o stat= -o command= 2>/dev/null) || lp_ps=
  # etime は [[dd-]hh:]mm:ss で、秒に切り捨てた値。自分の値に 1 秒の余裕を足して比べる。
  lp_recent=$(printf '%s\n' "$lp_ps" | LP_SELF=$$ LP_UID=$self_uid awk '
    function secs(e,   n, a) {
      n = split(e, a, /[-:]/)
      if (n == 2) return a[1] * 60 + a[2]
      if (n == 3) return a[1] * 3600 + a[2] * 60 + a[3]
      if (n == 4) return a[1] * 86400 + a[2] * 3600 + a[3] * 60 + a[4]
      return -1
    }
    NF >= 6 { uid[$1 ""] = $4 ""; age[$1 ""] = secs($5) }
    END {
      self = ENVIRON["LP_SELF"] ""; me = ENVIRON["LP_UID"] ""
      if (!(self in age) || age[self] < 0 || me == "") exit
      lim = age[self] + 1
      for (p in uid) if (p != self && uid[p] == me && age[p] >= 0 && age[p] <= lim) list = list (list == "" ? "" : ",") p
      print list
    }') || lp_recent=
  lp_cwd=
  [ -z "$lp_recent" ] || lp_cwd=$(lsof -nP -a -d cwd -p "$lp_recent" -Fpn 2>/dev/null) || :
  { printf '%s\n' "$lp_cwd" | sed 's/^/C /'; printf '%s\n' "$lp_ps" | sed 's/^/P /'; } |
    LP_TMP=$tmp LP_TMP_REAL=$tmp_real LP_SELF=$$ LP_SELF_PGID=$self_pgid awk '
    BEGIN {
      t = ENVIRON["LP_TMP"] "/"; r = ENVIRON["LP_TMP_REAL"]; rs = r "/"
      self = ENVIRON["LP_SELF"] ""; spg = ENVIRON["LP_SELF_PGID"] ""
      # 目印の path が分からないまま比べると、すべての process に当たる。そのときは何も出さない。
      if (t !~ /^\/.+\/$/ || r !~ /^\/./) { bad = 1; exit }
    }
    $1 == "C" {
      v = substr($0, 3)
      if (substr(v, 1, 1) == "p") cpid = substr(v, 2)
      else if (substr(v, 1, 1) == "n") { n = substr(v, 2); if (n == r || index(n, rs) == 1) cwd[cpid] = 1 }
      next
    }
    $1 == "P" && NF >= 8 {
      if ($7 ~ /Z/) next
      p = $2 ""; ppid[p] = $3 ""; pgid[p] = $4 ""; order[++np] = p
      c = $0; sub(/^P[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]*/, "", c)
      if (index(c, t) || index(c, rs) || (p in cwd)) mark[p] = 1
    }
    END {
      if (bad) exit
      for (a = self; a != "" && !(a in anc); a = ppid[a]) anc[a] = 1
      for (p in anc) delete mark[p]
      do {
        added = 0
        if (spg != "") for (p in mark) if (pgid[p] != spg && pgid[p] + 0 > 1) grp[pgid[p]] = 1
        for (i = 1; i <= np; i++) {
          p = order[i]
          if ((p in mark) || (p in anc)) continue
          if ((ppid[p] in mark) || (pgid[p] in grp)) { mark[p] = 1; added = 1 }
        }
      } while (added)
      for (p in mark) print p, pgid[p]
    }'
}

# leftover_processes の行 ($2) の process に signal ($1) を送る。自分の group 以外は group にも送る (走査の後に
# fork した子も止める)。自分の group が分からないときは、group には送らない。
signal_leftovers() {
  printf '%s\n' "$2" | while read -r sl_pid sl_pgid; do
    [ -n "$sl_pid" ] || continue
    kill -s "$1" "$sl_pid" 2>/dev/null || :
    if [ -n "$self_pgid" ] && [ -n "$sl_pgid" ] && [ "$sl_pgid" != "$self_pgid" ] && [ "$sl_pgid" -gt 1 ]; then
      kill -s "$1" -- "-$sl_pgid" 2>/dev/null || :
    fi
  done
}

# leftover_processes の行 ($1) の process が消えるか、猶予が切れるまで、0.05 秒ごとに kill -0 で見る (走査より
# 軽く、消えたらすぐ分かる)。猶予は、猶予の時計 ($cl_timer) が終わるまで。ただし時計が先に終わっても、$2 回の
# 0.05 秒の待ちは待つ (下限)。node の pass は数えない (KILL してあり、回収するまで zombie で残る)。
# すべて消えたら 0、猶予が切れたら 1 を返す。
wait_leftovers() {
  wl_pids=$(printf '%s\n' "$1" | cut -d ' ' -f 1)
  wl_min=$2
  while :; do
    wl_alive=
    for wl_pid in $wl_pids; do
      case " $default_pid $no_detect_pid " in *" $wl_pid "*) continue ;; esac
      if kill -0 "$wl_pid" 2>/dev/null; then
        wl_alive=1
        break
      fi
    done
    [ -n "$wl_alive" ] || return 0
    [ "$wl_min" -gt 0 ] || kill -0 "$cl_timer" 2>/dev/null || return 1
    sleep 0.05
    wl_min=$((wl_min - 1))
  done
}

# 中断で抜けるとき (node の 2 つの pass を待ち終える前) だけ、pass と、pass が起動した process (plugin が別の
# process group で起動した題材の script とその子を含む) を止め、消えるのを待ってから、そこまでの log を出す (どの
# case で止まったかを残すため)。fail で抜けるときは両方を待ち終えて pid を消してあるので、止めない。
# 外の runner (run-all と safe-run) は TERM から 2 秒で group に KILL を送るので、その前に終える。
# 1. 後片付けの間に届く signal は無視する (2 回目の INT で後片付けが途中で切れないように)。猶予の時計として
#    1 秒の sleep を起動する (この sh の子で目印を持たないので、走査には入らない)。
# 2. pass を STOP する (題材を新しく起動させず、親子のつながりを走査まで保つ)。
# 3. 走査して見つけた process を止めることを、走査が何も見つけなくなるまで繰り返す (上限つき)。時計が動いている
#    間は TERM を送り、送った process が消えるのを待つ (実物の hook は TERM で check を止め、自分の一時 dir を消して
#    から終わる)。最初の走査で見つけた process には、時計が終わっていても TERM を送る。このときは、時計が先に
#    終わっても、0.05 秒の待ちを 4 回 (約 0.2 秒) は待つ。待っても残る process には KILL を送る。時計が終わった
#    後の走査で初めて見つけた process には、TERM を送らずに KILL を送る。pass 自身は、1 回目の走査の結果によらず
#    KILL する (STOP のまま残すと、下の wait が終わらない)。
#    時計を後片付けの始めから数えるのは、後片付け全体を外の runner の 2 秒に収めるため。そのため、最初の走査が
#    遅いほど hook の猶予は縮む。最初の TERM が後片付けの始めから 0.8 秒より後になると、猶予は下限の約 0.2 秒に
#    なる。手元の計測 (走査は 1 回約 0.1 秒) では、猶予は最初の TERM から約 0.9 秒で、hook は TERM から 0.2 秒
#    以内に消えた。猶予が切れた後の KILL、確認の走査、log と $tmp の削除は約 0.3 秒で、signal から sh が終わる
#    までは長くて約 1.5 秒だった。後片付けが猶予より長い hook (TERM を無視する check を safe-run が 2 秒待つ
#    ときなど) は、外の 2 秒に収めるために KILL する。
# 4. 時計を止めて回収し、pass を回収し、log を出して、$tmp を消す。
cleanup() {
  if [ -n "$default_pid$no_detect_pid" ]; then
    trap '' HUP INT TERM
    sleep 1 &
    cl_timer=$!
    for cl_pid in $default_pid $no_detect_pid; do kill -STOP "$cl_pid" 2>/dev/null || :; done
    cl_round=0
    # 最初の TERM の後に、時計が終わっていても待つ回数 (wait_leftovers の下限)。2 回目からの TERM には付けない。
    cl_floor=4
    while :; do
      cl_found=$(leftover_processes) || cl_found=
      if [ "$cl_round" -eq 0 ]; then
        for cl_pid in $default_pid $no_detect_pid; do kill -KILL "$cl_pid" 2>/dev/null || :; done
      fi
      [ -n "$cl_found" ] || break
      cl_round=$((cl_round + 1))
      if [ "$cl_round" -gt 20 ]; then
        echo "interrupted; processes of the test are still running: $(printf '%s\n' "$cl_found" | cut -d ' ' -f 1 | tr '\n' ' ')" >&2
        break
      fi
      if [ "$cl_floor" -gt 0 ] || kill -0 "$cl_timer" 2>/dev/null; then
        signal_leftovers TERM "$cl_found"
        cl_min=$cl_floor
        cl_floor=0
        if wait_leftovers "$cl_found" "$cl_min"; then continue; fi
      fi
      signal_leftovers KILL "$cl_found"
      sleep 0.1
    done
    # 時計は TERM を無視する (上の trap を継ぐ) ので KILL で止める。
    kill -KILL "$cl_timer" 2>/dev/null || :
    wait "$cl_timer" 2>/dev/null || :
    for cl_pid in $default_pid $no_detect_pid; do wait "$cl_pid" 2>/dev/null || :; done
    for cl_log in "$tmp/node-default.log" "$tmp/node-no-detect.log"; do
      if [ -f "$cl_log" ]; then
        echo "interrupted; the output of ${cl_log##*/} so far:"
        cat "$cl_log"
      fi
    done
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# lsof は cwd を symlink を解いた path で返す (macOS の /var は /private/var) ので、比べる側も解いておく。
tmp_real=$(CDPATH= cd -- "$tmp" && pwd -P)
# 中断の後片付けで、この group を丸ごとは止めない (node の pass と spawnSync の子のほかに、親の process が居うる)。
self_pgid=$(ps -o pgid= -p "$$" 2>/dev/null | tr -d ' ') || self_pgid=
self_uid=$(id -u)
# 回帰 (#396): fixture の祖先に {"type":"commonjs"} の package.json を置く。plugin の隣の宣言 (2.) が
# 無ければ、Node の版によらず import が SyntaxError で落ちる。
printf '{"type":"commonjs"}\n' > "$tmp/package.json"

# --- 1. 実 asset を最小 fixture に写して build し、marker 行つきの生成物を得る ---
fixture="$tmp/fixture"
mkdir -p "$fixture/shared/plugins"
cp "$repo_root/shared/plugins/personal-agent-tools.js" \
  "$repo_root/shared/plugins/personal-agent-tools.asset.yml" \
  "$fixture/shared/plugins/"

"$build" --root "$fixture" > "$tmp/build.out" 2>&1 \
  || fail "build of the plugin fixture should pass: $(cat "$tmp/build.out")"
grep -q "built: generated/opencode/plugins/personal-agent-tools.js" "$tmp/build.out" \
  || fail "build did not report the plugin artifact: $(cat "$tmp/build.out")"
generated="$fixture/generated/opencode/plugins/personal-agent-tools.js"
[ -f "$generated" ] || fail "missing generated plugin"
head -1 "$generated" | grep -q '^/\* agent-tools:managed v=1 repo=agent-tools name=personal-agent-tools target=opencode artifact_kind=plugin ' \
  || fail "generated plugin must start with the plugin marker: $(head -1 "$generated")"
# 目印の行 (#343) が載せるべき build_id。plugin の JS の解析ではなく、実装の Ruby の解析で読む。
build_id=$(ruby -r"$plugin_marker_lib" -e '
  marker = PluginMarker.owned(File.binread(ARGV[0]), target: "opencode", name: "personal-agent-tools")
  abort "the generated plugin has no marker of its own" if marker.nil?
  puts marker["build_id"]
' "$generated") || fail "cannot read the build_id of the generated plugin"
printf '%s\n' "$build_id" | grep -Eq '^sha256:[0-9a-f]{64}$' \
  || fail "the generated marker must carry a full sha256 build_id: $build_id"
echo "ok build fixture"

# --- 2. node の case (入口経由。HOME は node 側が case ごとに tmp へ向ける) ---
# import する生成物の隣に {"type":"module"} の package.json を置いて、モジュール形式を明示する (#396)。
printf '{"type":"module"}\n' > "$fixture/generated/opencode/plugins/package.json"
# 既定の pass と、構文の自動判定の無い Node の再現の pass (flag を受け付ける Node のときだけ) を並べて走らせる
# (#910)。どちらも待ちが主で、書き込みは pass ごとの work dir の中だけ (生成物は読むだけ)。出力は pass ごとの log
# に取り、両方を待ってから決まった順に出す。片方が落ちても、もう片方は止めずに最後まで走らせる (途中で止めると、
# node 側の題材の後片付けが飛ぶ)。止めるのは、待ち終える前に test が中断されたときだけ (上の cleanup。pass が
# 起動した題材の script も止める)。
mkdir -p "$tmp/work"
node "$node_cases" "$generated" "$hook_source" "$fast_edit_source" "$qa_source" "$tmp/work" "$build_id" "$plugin_marker_lib" "$safe_run_source" \
  > "$tmp/node-default.log" 2>&1 &
default_pid=$!
if no_detect=$(node_options_without_detect_module); then
  mkdir -p "$tmp/work-no-detect"
  NODE_OPTIONS=$no_detect node "$node_cases" "$generated" "$hook_source" "$fast_edit_source" "$qa_source" "$tmp/work-no-detect" "$build_id" "$plugin_marker_lib" "$safe_run_source" \
    > "$tmp/node-no-detect.log" 2>&1 &
  no_detect_pid=$!
else
  no_detect=
fi
default_status=0
wait "$default_pid" || default_status=$?
default_pid=
no_detect_status=0
if [ -n "$no_detect" ]; then
  wait "$no_detect_pid" || no_detect_status=$?
  no_detect_pid=
fi
cat "$tmp/node-default.log"
[ -z "$no_detect" ] || cat "$tmp/node-no-detect.log"
[ "$default_status" -eq 0 ] || fail "node cases failed"
if [ -n "$no_detect" ]; then
  [ "$no_detect_status" -eq 0 ] || fail "node cases failed without the syntax detection (NODE_OPTIONS=$no_detect)"
  echo "ok node cases without the syntax detection"
else
  echo "skip: node cases without the syntax detection (this node does not accept --no-experimental-detect-module in NODE_OPTIONS)"
fi

echo "all opencode-plugin tests passed"
