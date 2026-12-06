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

# 中断の後片付けで止める、test が起動した process を「pid pgid 種別」の行で出す。目印は 2 つある。argv に $tmp の下の
# path を持つこと (node の pass、plugin が起動した題材の script、node の spawnSync の子) と、cwd が $tmp の下にある
# こと (題材の script が起動した sleep など。plugin は ctx の directory を cwd に渡す)。cwd で見つけたいのは、親も
# group の leader も先に終わった子 (P8 の猶予の間の、TERM を無視する子など。ppid は 1 になり、argv に目印が無い)。
# cwd は lsof で、この sh より後に起動した自分の process だけについて読む (test の process はすべてここに入る。
# 全部の process を読むと、混んだ machine では 1 回に 0.5 秒かかる)。目印のある process から、子 (ppid) と、同じ
# process group の member をたどって足す。自分の group はたどらない (node の pass と spawnSync の子は argv の目印と
# 親子で見つかる。group には親の process も居うる)。自分と祖先、zombie は出さない。$tmp は awk に環境で渡す (argv
# に置くと、走査する awk 自身が目印を持つ)。
# 種別は check か - にする。check は、safe-run が check を起動するときに作った process group の member。見つけた
# process のうち、実行した script (argv の 1 語目か 2 語目) の名前がちょうど personal-safe-run のものを safe-run と
# する。safe-run の子で、group が safe-run の group と違えば、その group を check の group とする (safe-run は check を
# 新しい group の leader として起動する)。この子は、回収前の zombie でもよい (leader が先に終わり、TERM を無視する子
# が group に残る形も止めるため)。check の名前は見ない。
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
      # zombie (回収前の check の leader) も、safe-run の子として group を見るので、親と group は持つ。
      zppid[$2 ""] = $3 ""; zpgid[$2 ""] = $4 ""
      if ($7 ~ /Z/) next
      p = $2 ""; ppid[p] = $3 ""; pgid[p] = $4 ""; order[++np] = p
      c = $0; sub(/^P[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[0-9]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]*/, "", c)
      if (index(c, t) || index(c, rs) || (p in cwd)) mark[p] = 1
      split(c, w, /[ \t]+/)
      if (w[1] ~ /(^|\/)personal-safe-run$/ || w[2] ~ /(^|\/)personal-safe-run$/) sr[p] = 1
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
      for (p in zppid) if ((zppid[p] in sr) && (zppid[p] in mark) && zpgid[p] != pgid[zppid[p]]) cg[zpgid[p]] = 1
      for (p in mark) print p, pgid[p], ((pgid[p] in cg) ? "check" : "-")
    }'
}

# leftover_processes の行 ($2) の process に signal ($1) を送る。自分の group 以外は group にも送る (走査の後に
# fork した子も止める)。自分の group が分からないときは、group には送らない。
signal_leftovers() {
  printf '%s\n' "$2" | while read -r sl_pid sl_pgid _; do
    [ -n "$sl_pid" ] || continue
    kill -s "$1" "$sl_pid" 2>/dev/null || :
    if [ -n "$self_pgid" ] && [ -n "$sl_pgid" ] && [ "$sl_pgid" != "$self_pgid" ] && [ "$sl_pgid" -gt 1 ]; then
      kill -s "$1" -- "-$sl_pgid" 2>/dev/null || :
    fi
  done
}

# leftover_processes の行 ($1) の process がすべて消えるか、$2 の pid (時計か猶予の sleep) が終わるまで、0.05 秒
# ごとに kill -0 で見る (走査より軽く、消えたらすぐ分かる)。node の pass は数えない (KILL してあり、回収するまで
# zombie で残る)。すべて消えたら 0、先に $2 が終わったら 1 を返す。
wait_leftovers() {
  wl_pids=$(printf '%s\n' "$1" | cut -d ' ' -f 1)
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
    kill -0 "$2" 2>/dev/null || return 1
    sleep 0.05
  done
}

# 中断で抜けるとき (node の 2 つの pass を待ち終える前) だけ、pass と、pass が起動した process を止めてから、そこ
# までの log を出す (どの case で止まったかを残すため)。pass が起動した process には、plugin が別の process group
# で起動した題材の script とその子、hook、hook が起動した safe-run と check が入る。fail で抜けるときは両方を待ち
# 終えて pid を消してあるので、止めない。
#
# 保証すること。
# - 後片付けの後に、leftover_processes が見つける process は残らない。最後は KILL を送り、走査が何も見つけなく
#   なるまで繰り返す。KILL でも消えない process が 20 回の後も残るときは、その pid を stderr に出す。
# - $tmp は最後に消す。外の KILL で後片付けが途中で切れたときだけは消えない。
# - 外の runner (run-all と safe-run) は TERM から 2 秒で group に KILL を送るので、後片付けはその前に終える。
#   待ちは、時計 (後片付けの始めに起動する 1 秒の sleep) か猶予 (最初の TERM の後に起動する 0.3 秒の sleep) で
#   打ち切る。後片付けの長さは長くても、1 秒と「走査 2 回と猶予の和」の長い方に、時計の後の KILL の繰り返し
#   (普段は走査 2 回と 0.1 秒) と、log の出力と $tmp の削除を足したもの。猶予の内に全部が消える形はもっと短い
#   (TERM で終わる check への INT では約 0.3 秒)。走査の長さは machine の混み方で変わる。
#   手元では、走査は 1 回約 0.1 秒で、signal から sh が終わるまでは、時計まで待つ形 (P8 の TERM を無視する子)
#   でも約 1.4 秒だった。
# - hook の一時 dir (personal-hook-check-*) は、次の 3 つがそろえば消える。1 つ目は、hook が最初の走査で見つかる
#   こと (pass を STOP してから走査するので、それまでに起動した hook は見つかる)。2 つ目は、hook が TERM で後片付け
#   を始めること (実物の hook は TERM を捕まえ、safe-run に TERM を送り、safe-run が終わってから一時 dir を消す)。
#   3 つ目は、猶予の後に check を KILL してから、時計が終わるまでに hook が終わること。safe-run は check の group
#   が空になるとすぐ終わる。手元では、check が消えてから hook が消えるまで約 0.1 秒で、hook は signal から約
#   0.7 秒で消えた。
# 限界。hook 自身が TERM を無視するときと、走査が遅くて時計の内に hook が終わらないときは、hook を KILL するので、
# 一時 dir は残りうる (外の 2 秒を優先する)。中断では check に猶予の 0.3 秒しか渡さず、safe-run の 2 秒は待たない
# ので、check 自身の後片付けは途中で切れうる。KILL でも消えない process が残ると、5. の繰り返しは 2 秒を超える。
# そのときは外の KILL が後片付けを途中で切りうるので、残った pid の出力と $tmp の削除は行われないことがある。
#
# 手順。
# 1. 後片付けの間に届く signal は無視する (2 回目の INT で後片付けが途中で切れないように)。時計を起動する。時計と
#    猶予の sleep は、この sh の子で目印を持たないので、走査には入らない。
# 2. pass を STOP してから走査し (題材を新しく起動させず、親子のつながりを走査まで保つ)、pass を KILL する
#    (STOP のまま残すと、下の wait が終わらない)。
# 3. 見つけた process に TERM を送り、消えるのを猶予の間待つ。TERM で終わる check と、それを待つ hook は、ここで
#    消える (手元では、TERM から約 0.15 秒)。猶予の 0.3 秒は、これに余裕を足した長さ。走査 2 回と 4. の hook の
#    終わりを足しても、時計の 1 秒に収まる。
# 4. 残っていれば走査し直し、check を KILL する (最初の走査の後に起動した check も止めるため、走査し直す)。走査し
#    直して見つけた process (hook と safe-run、P8 の TERM を無視する子など) が消えるのを、時計が終わるまで待つ。
# 5. 走査して見つけた process に KILL を送ることを、走査が何も見つけなくなるまで繰り返す (20 回まで)。
# 6. 時計と猶予を止めて回収し、pass を回収し、log を出して、$tmp を消す。
cleanup() {
  if [ -n "$default_pid$no_detect_pid" ]; then
    trap '' HUP INT TERM
    sleep 1 &
    cl_clock=$!
    for cl_pid in $default_pid $no_detect_pid; do kill -STOP "$cl_pid" 2>/dev/null || :; done
    cl_found=$(leftover_processes) || cl_found=
    for cl_pid in $default_pid $no_detect_pid; do kill -KILL "$cl_pid" 2>/dev/null || :; done
    cl_grace=
    if [ -n "$cl_found" ]; then
      signal_leftovers TERM "$cl_found"
      sleep 0.3 &
      cl_grace=$!
      if ! wait_leftovers "$cl_found" "$cl_grace"; then
        cl_found=$(leftover_processes) || cl_found=
        signal_leftovers KILL "$(printf '%s\n' "$cl_found" | awk '$3 == "check"')"
        wait_leftovers "$cl_found" "$cl_clock" || :
      fi
    fi
    cl_round=0
    while :; do
      cl_found=$(leftover_processes) || cl_found=
      [ -n "$cl_found" ] || break
      cl_round=$((cl_round + 1))
      if [ "$cl_round" -gt 20 ]; then
        echo "interrupted; processes of the test are still running: $(printf '%s\n' "$cl_found" | cut -d ' ' -f 1 | tr '\n' ' ')" >&2
        break
      fi
      signal_leftovers KILL "$cl_found"
      sleep 0.1
    done
    # 時計と猶予は TERM を無視する (上の trap を継ぐ) ので KILL で止める。
    for cl_pid in $cl_clock $cl_grace; do
      kill -KILL "$cl_pid" 2>/dev/null || :
      wait "$cl_pid" 2>/dev/null || :
    done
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
