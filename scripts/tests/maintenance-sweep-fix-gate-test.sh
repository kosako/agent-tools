#!/bin/sh
# personal-maintenance-sweep の fix モードの、push の前の public-safety の gate を検査する (#383)。
# - FIX.md の「## 検証 (累積差分に対して)」の節にある gate の command (sh の code block) が、累積差分・`base`
#   以降の全 commit の message (`git log --format=%B "$base".."$branch"`)・PR の題名と本文を gate の入力にしている。
#   git の command は cwd の HEAD ではなく fix の branch の ref を基準にする (#419。main の checkout から走らせても
#   累積差分が空にならない)。
#   gate は RECORD.md の Issue の gate と同じ deploy 先。review の修正で commit を足したときに、追加の push の
#   前に検証と gate をやり直すことが書いてある。
# - 入口経由: 切り出した command を temp repo で実際に走らせる。差分・commit の message (最後の commit でない
#   ものを含む)・題名・本文のどれか 1 つにだけある値で止まり (exit 1)、clean なら exit 0、材料の git が失敗
#   したら exit 0 にならない (fail-closed)。gate は偽の HOME に置いた repo の gate で、止める値は偽の HOME の
#   local pattern file に置く。
# - 色の設定によらず両方の差分を --no-color で渡し、入力が同じで行頭の token を検出することを見る。理由の文や別の段落は照合しない (#1104)。
# - 各 commit の追加 path を元の字で照合し、一覧の取得に失敗したら止まることを block の実行で見る (#1145)。
# - gate の前に範囲が直線の履歴であることを確かめる。merge commit があれば止まる (#522)。その列挙の前に
#   `git merge-base --is-ancestor` で base が branch の祖先であることを確かめ、祖先でないときと検査が失敗したときの
#   両方で、理由を分けて止まる (#991)。再開の節が、戻した base と branch の祖先関係をどこで確かめるかを書いている。
# - SKILL.md の fix モードの要約 (7b) と evals.json の verify-then-publish が commit の message を挙げている。
# 引数で sweep の skill の directory を差し替えられる (変異での確認用)。
# 実 HOME / 実 git config には触れない (gate の command は偽の HOME で走らせ、git は GIT_CONFIG_GLOBAL /
# GIT_CONFIG_SYSTEM を隔離する)。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

sweep_dir=${1:-"$repo_root/shared/skills/personal-maintenance-sweep"}
gate_src="$repo_root/shared/scripts/personal-public-safety-gate.rb"
[ -f "$gate_src" ] || fail "missing $gate_src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ---- 文書の検査と、gate の command の切り出し ------------------------------------
ruby -r"$script_dir/lib/markdown_units" - "$sweep_dir" "$tmp/gate-block.sh" <<'RUBY'
# encoding: UTF-8
require "json"

sweep_dir, out = ARGV.fetch(0), ARGV.fetch(1)
errors = []

# 節と sh の block は lib/markdown_units.rb で取る (#685。見出しの空白と fence の字下げに依らない)。走らせるのは、fence の字下げを
# 外した原文の block。
MU = MarkdownUnits

def section(markdown, heading)
  MU.section(markdown, heading)
end

def run_blocks(text)
  MU.blocks(text, dedent: true).select { |info, _| info == "sh" }.map(&:last)
end

# block の中の command の句は、行継続をつなぎ、空白を除いて比べる (整形に依らない)。走らせるのは原文の block のまま。
def flat(block)
  MU.squash(MU.sh_join(block))
end

# 文書に句がある (空白を除いて比べる。折り返しの位置に依らない)。
def mentions?(text, phrase)
  MU.squash(text).include?(MU.squash(phrase))
end

fix = File.read(File.join(sweep_dir, "FIX.md"), encoding: "UTF-8")
record = File.read(File.join(sweep_dir, "RECORD.md"), encoding: "UTF-8")
block = nil
verify = section(fix, "## 検証 (累積差分に対して)")
if verify.nil?
  errors << "FIX.md に「## 検証 (累積差分に対して)」の節が無い"
else
  gated = run_blocks(verify).select { |b| flat(b).include?(MU.squash('"$gate" --stdin')) }
  if gated.size != 1
    errors << "検証の節に gate (\"$gate\" --stdin) の sh の block が 1 つでない (#{gated.size} 個)"
  else
    block = gated.first
    # 行は、行継続をつないでから空白を除いた形で比べる (fence の字下げ、行の前後の空白、行継続に依らない)。
    joined = MU.sh_join(block).lines
    # RECORD.md の deploy 先の行は、sh の block の中の gate=… の行。
    record_gate = run_blocks(record).flat_map { |b| MU.sh_join(b).lines }.map { |l| MU.squash(l) }.find { |l| l.start_with?("gate=") }
    if record_gate.nil?
      errors << "RECORD.md に gate の deploy 先の行 (gate=…) が無い"
    elsif !joined.map { |l| MU.squash(l) }.include?(record_gate)
      errors << "検証の節の gate が RECORD.md の Issue の gate と同じ deploy 先でない"
    end
    # gate に渡す入力は、block の "$gate" --stdin より前 (deploy 先の行を除く)。
    rest = MU.squash(joined.reject { |l| l.lstrip.start_with?("gate=") }.join)
    at = rest.index(MU.squash('"$gate" --stdin'))
    input = at ? rest[0...at] : ""
    errors << "公開前の gate に pipe で入力を渡していない" unless input.end_with?("|")
    # T07: 差分を作る command ごとに、次の && までを比べる (#1104、#1145)。
    diff = 'git -c core.quotepath=false diff "$base" "$branch"'
    [
      "#{diff} --text --no-textconv --no-ext-diff --no-color",
      'git -c core.quotepath=false log -p --format= "$base".."$branch" --text --no-textconv --no-ext-diff --no-color',
    ].each do |command|
      errors << "公開前の gate に渡す差分の指定が違う: #{command}" unless input.include?(MU.squash("#{command} &&"))
    end
    {
      diff => "累積差分",
      'git log --format=%B "$base".."$branch"' => "base 以降の全 commit の message",
      '"$title"' => "PR の題名",
      '"$body_file"' => "PR の本文",
    }.each do |needle, what|
      errors << "公開前の gate の入力が「#{what}」(#{needle}) を含まない" unless input.include?(MU.squash(needle))
    end
    errors << "gate の block が cwd の HEAD を基準にしている (main の checkout から走らせると累積差分が空になる。#419)" if MU.sh_join(block) =~ /\bHEAD\b/
    # 範囲が直線の履歴であることを gate の前に確かめる (#522)。
    merge_check = 'git rev-list --merges "$base".."$branch"'
    if !input.include?(MU.squash(merge_check)) || !input.include?(MU.squash(diff)) ||
       input.index(MU.squash(merge_check)) >= input.index(MU.squash(diff))
      errors << "公開前の gate の前に、範囲の merge commit を確かめていない (#{merge_check})"
    end
    # rev-list --merges は base が branch の祖先でなくても空で成功するので、merge commit の列挙の前に祖先関係を確かめる (#991)。
    ancestor_check = 'git merge-base --is-ancestor "$base" "$branch"'
    unless input.include?(MU.squash(ancestor_check)) && input.include?(MU.squash(merge_check)) &&
           input.index(MU.squash(ancestor_check)) < input.index(MU.squash(merge_check))
      errors << "公開前の gate の、merge commit の列挙の前に、base が branch の祖先であることを確かめていない (#{ancestor_check})"
    end
    # PR の作成は cwd の今の branch に頼らない (main の checkout から続けても fix の branch の PR にする。#419 F4)。
    errors << "FIX.md の PR の作成が --head \"$branch\" を明示していない" unless mentions?(fix, %q{gh pr create --head "$branch"})
    # review の preflight は cwd の local HEAD を PR の head と照合するので、worktree で走らせる (#419 F5)。
    errors << "FIX.md の review が worktree ($fixdir) での実行を指定していない" unless mentions?(fix, "review の依頼から executor の起動までは、worktree (`$fixdir`) を cwd にして")
    # 比べる側は保存した base に固定した worktree で走らせ、main の checkout を使わない (#419 F6)。
    errors << "FIX.md の比べる側が base に固定した worktree ($basedir) を作っていない" unless mentions?(fix, %q{--detach "$basedir" "$base"})
    errors << "FIX.md の比べる側が main の checkout を使っている (再開で main が進むと base からずれる)" if mentions?(fix, "main の checkout (`base`)")
    # fixdir と basedir は fixes.json に保存しないので、再開では run_id と Issue 番号から導出する (#419 F8)。
    errors << "FIX.md の再開が fixdir と basedir を run_id と Issue 番号から導出していない" unless mentions?(fix, "`fixdir` と `basedir` は保存せず、記録の `run_id` と Issue 番号から導出します")
    errors << "FIX.md の再開が保存していない fixdir を fixes.json から戻すと書いている" if mentions?(fix, "`fixdir` を `fixes.json` から戻して")
    # 再開で戻した base と branch の祖先関係は、push の前の gate の command が確かめる (#991)。
    resume = section(fix, "## 中断と再開")
    # 祖先の検査と、それを push の前に公開する内容の gate が行うことを、文の全体の一致で見る (後半だけを「push の後」などに
    # 変えた文を通さない。#1023 の review)。
    resume_sentences = [
      "戻した `base` が `branch` の祖先であることは、push の前に「検証」の公開する内容の gate の command が検査し、祖先でなければ止まります (#991)",
      "どの `status` から続けても、これからの push の前には検証をやり直す (追加の push を含む) ので、この command を通ります",
    ]
    resume_sentences.each do |want|
      next if resume && MU.sentences(resume).include?(MU.squash(want))
      errors << "FIX.md の再開に、戻した base が branch の祖先であることを push の前の gate が確かめる文が無い (#991): #{want}"
    end
    if MU.sh_join(block) =~ /\bgit\s+push\b|\bgh\s/
      errors << "gate の block に push / gh がある (test で走らせられない。push と PR は block の外に書く)"
      block = nil
    end
  end
  unless mentions?(verify, "追加の push の前")
    errors << "検証の節に、review の修正で commit を足したときの追加の push の前のやり直しが書かれていない"
  end
end

skill = File.read(File.join(sweep_dir, "SKILL.md"), encoding: "UTF-8")
summary = section(skill, "### 7b. 修正する (fix モードだけ)")
if summary.nil?
  errors << "SKILL.md に「### 7b. 修正する (fix モードだけ)」の節が無い"
elsif !mentions?(summary, "commit の message")
  errors << "SKILL.md の fix モードの要約が、public-safety の gate の対象に commit の message を挙げていない"
end

evals = JSON.parse(File.read(File.join(sweep_dir, "evals", "evals.json"), encoding: "UTF-8"))
assertion = evals.fetch("evals", []).flat_map { |e| e["assertions"] || [] }
  .find { |a| a["id"] == "verify-then-publish" }
if assertion.nil?
  errors << "evals.json に assertion verify-then-publish が無い"
elsif !assertion["text"].to_s.include?("commit の message")
  errors << "evals.json の verify-then-publish が commit の message を挙げていない"
end

abort "FAIL: maintenance-sweep-fix-gate\n  " + errors.join("\n  ") unless errors.empty?
File.write(out, block)
RUBY

# ---- 入口経由: 切り出した command を temp repo で走らせる --------------------------
GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_SYSTEM
GIT_CONFIG_GLOBAL="$tmp/gitconfig"
export GIT_CONFIG_GLOBAL
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.com
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch main
git config --file "$GIT_CONFIG_GLOBAL" core.excludesFile /dev/null
# repository を選ぶ環境変数が継承されていると、temp repo でなくそちらを読む。
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR

# 偽の HOME の deploy 先に repo の gate を置き、止める値を local pattern file に置く。
home="$tmp/home"
gate_bin="$home/.claude/agent-tools/scripts/personal-public-safety-gate"
mkdir -p "$(dirname "$gate_bin")" "$home/.config/agent-tools"
cp "$gate_src" "$gate_bin.rb"
cat > "$gate_bin" <<'SH'
#!/bin/sh
cat > "$HOME/gate.stdin" || exit 2
exec ruby "$0.rb" "$@" < "$HOME/gate.stdin"
SH
chmod +x "$gate_bin"
marker=sweep-fix-gate-marker
printf '%s\n' "$marker" '^検査対象$' '^quoted"name$' > "$home/.config/agent-tools/public-safety-patterns.local"
# 一覧を取る git だけを失敗させる。
mkdir "$tmp/fail-bin"
real_git=$(command -v git)
export real_git
cat > "$tmp/fail-bin/git" <<'SH'
#!/bin/sh
for arg in "$@"; do
  [ "$arg" != --name-only ] || exit 42
done
exec "$real_git" "$@"
SH
chmod +x "$tmp/fail-bin/git"
# local pattern は色が付いても一致するので、直前の英数字を区別する既定の token を組み立てる。
line_token=$(ruby -e 'print "ghp_" + "a" * 36')

repo="$tmp/repo"
git init -q "$repo"
printf 'base\n' > "$repo/doc.md"
git -C "$repo" add doc.md
git -C "$repo" commit -q -m base
base=$(git -C "$repo" rev-parse HEAD)
# base の後に main が進んだ commit (#991)。これを base として渡すと、base から作った fix の branch の祖先でない。
git -C "$repo" commit -q --allow-empty -m 'main advanced'
advanced=$(git -C "$repo" rev-parse HEAD)

title_clean='docs: clean (sweep #1)'
title_dirty="docs: $marker (sweep #1)"
printf 'clean body\n' > "$tmp/body-clean.md"
printf 'body %s\n' "$marker" > "$tmp/body-dirty.md"

# base の上に fix の commit を作り直す。$1 = doc.md に足す行、残りの引数 = commit ごとの message の本文の行
# (1 つ目が最初の commit。2 つ目以降は空の commit を重ねる)。
make_fix() {
  git -C "$repo" checkout -q -B sweep/fix-1 "$base"
  printf '%s\n' "$1" >> "$repo/doc.md"
  shift
  git -C "$repo" commit -q -a -m 'docs: fix (sweep #1)' -m "$1"
  shift
  for mf_msg in "$@"; do
    git -C "$repo" commit -q --allow-empty -m 'docs: review (sweep #1)' -m "$mf_msg"
  done
}

# base の上に、merge commit を含む fix の branch を作る (#522)。$1 が空でなければ、1 つ目の merge の解決でだけ
# doc.md にその行を足し、2 つ目の merge の解決で消す (累積差分にも merge でない commit の差分にも残らない)。
make_merge_fix() {
  git -C "$repo" checkout -q -B side-1 "$base"
  printf 'side one\n' > "$repo/side1.md"
  git -C "$repo" add side1.md
  git -C "$repo" commit -q -m 'docs: side one'
  git -C "$repo" checkout -q -B side-2 "$base"
  printf 'side two\n' > "$repo/side2.md"
  git -C "$repo" add side2.md
  git -C "$repo" commit -q -m 'docs: side two'
  git -C "$repo" checkout -q -B sweep/fix-1 "$base"
  printf 'clean line\n' >> "$repo/doc.md"
  git -C "$repo" commit -q -a -m 'docs: fix (sweep #1)' -m 'clean message'
  git -C "$repo" merge -q --no-ff --no-commit side-1 > /dev/null 2>&1
  [ -z "$1" ] || printf '%s\n' "$1" >> "$repo/doc.md"
  git -C "$repo" commit -q -a -m 'docs: merge side one (sweep #1)'
  if [ -n "$1" ]; then
    git -C "$repo" merge -q --no-ff --no-commit side-2 > /dev/null 2>&1
    grep -v -F -x -- "$1" "$repo/doc.md" > "$tmp/doc.md.new"
    mv "$tmp/doc.md.new" "$repo/doc.md"
    git -C "$repo" commit -q -a -m 'docs: merge side two (sweep #1)'
  fi
}

# 切り出した command を $shell_argv で走らせ、exit code を rc に、出力を $tmp/out に入れる。
# $1 = base、$2 = 題名、$3 = 本文の file。
run_block() {
  rc=0
  rm -f "$home/gate.stdin"
  # shell_argv は下の case で決めた定数 (sh / zsh -f) なので、分割して渡す。
  # shellcheck disable=SC2086
  (cd "$repo" && env -u BASH_ENV -u ENV HOME="$home" base="$1" branch=sweep/fix-1 title="$2" body_file="$3" \
    $shell_argv "$tmp/gate-block.sh") > "$tmp/out" 2>&1 || rc=$?
}

# 色の設定は切り出した block の実行中だけ有効にする。
run_colored_block() {
  git config --file "$GIT_CONFIG_GLOBAL" "$1" always
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  git config --file "$GIT_CONFIG_GLOBAL" --unset "$1"
}

blocked() {
  [ "$rc" -eq 1 ] && grep -q '^public-safety-gate: blocked: stdin:' "$tmp/out"
}

ran=0
for shell in sh zsh; do
  command -v "$shell" > /dev/null 2>&1 || continue
  case $shell in
    zsh) shell_argv='zsh -f' ;;
    *) shell_argv=sh ;;
  esac
  ran=$((ran + 1))

  for filename in '検査対象' 'quoted"name'; do
    git -C "$repo" checkout -q -B sweep/fix-1 "$base"
    printf 'clean\n' > "$repo/$filename"
    git -C "$repo" add -- "$filename"
    git -C "$repo" commit -q -m 'docs: add file'
    run_block "$base" "$title_clean" "$tmp/body-clean.md"
    blocked || fail "[$shell] 追加した path の照合で止まらない (rc=$rc)"
  done
  git -C "$repo" rm -q -- "$filename"
  git -C "$repo" commit -q -m 'docs: remove file'
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] 途中の commit の path で止まらない (rc=$rc)"

  make_fix 'clean line' 'clean message'
  (
    PATH="$tmp/fail-bin:$PATH"
    run_block "$base" "$title_clean" "$tmp/body-clean.md"
    [ "$rc" -eq 42 ] || fail "[$shell] path 一覧の取得失敗を返さない (rc=$rc)"
  )

  # T01・T02: 最後の commit が行頭に足した token を、どちらの色設定でも検出する。
  make_fix "$line_token" 'clean message'
  for key in color.ui color.diff; do
    run_colored_block "$key"
    blocked || fail "[$shell] $key=always で行頭の token を止めない (rc=$rc)"
  done

  # T05: 後で消した token は各 commit の差分だけに残る。削除行でも検出するので、色の有無は T03 で見る。
  git -C "$repo" show "$base:doc.md" > "$repo/doc.md"
  git -C "$repo" commit -q -a -m 'docs: remove line'
  git -C "$repo" diff --quiet "$base" sweep/fix-1 || fail "[$shell] T05 の累積差分が空でない"
  for key in color.ui color.diff; do
    run_colored_block "$key"
    blocked || fail "[$shell] $key=always で途中の commit の token を止めない (rc=$rc)"
  done

  # (a) どこにも値が無ければ通る。
  make_fix 'clean line' 'clean message'
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  [ "$rc" -eq 0 ] || fail "[$shell] clean な入力で gate の command が exit 0 でない (rc=$rc): $(cat "$tmp/out")"

  # T03・T04・T06: 同じ branch で比較する。commit の message の前が累積差分、後が各 commit の差分。
  mv "$home/gate.stdin" "$tmp/plain.stdin"
  ruby - "$tmp/plain.stdin" "$shell" <<'RUBY'
plain = File.binread(ARGV[0])
abort "FAIL: [#{ARGV[1]}] 既定の入力に ESC がある" if plain.include?("\x1b")
before, _, after = plain.partition("clean message\n")
unless [before, after].all? { |part| part.lines.include?("+clean line\n") }
  abort "FAIL: [#{ARGV[1]}] 累積差分か各 commit の差分に追加行が無い"
end
RUBY
  for key in color.ui color.diff; do
    run_colored_block "$key"
    [ "$rc" -eq 0 ] || fail "[$shell] $key=always で clean な入力を止めた (rc=$rc)"
    cmp -s "$tmp/plain.stdin" "$home/gate.stdin" || fail "[$shell] $key=always で gate の入力が変わった"
  done

  # (b) commit の message にだけ値がある。
  make_fix 'clean line' "worktree: $marker"
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] commit の message にだけある値で止まらない (公開前の gate が commit の message を含まない。rc=$rc)"

  # (c) 最後でない commit の message にだけ値がある (base 以降の全 commit を見る)。
  make_fix 'clean line' "worktree: $marker" 'clean review message'
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] 最後でない commit の message にある値で止まらない (公開前の gate が base 以降の全 commit の message を含まない。rc=$rc)"

  # (d) 累積差分にだけ値がある (最後の commit でない差分を含む)。
  make_fix "line $marker" 'clean message' 'clean review message'
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] 累積差分にだけある値で止まらない (rc=$rc)"

  # (e) PR の題名にだけ値がある。
  make_fix 'clean line' 'clean message'
  run_block "$base" "$title_dirty" "$tmp/body-clean.md"
  blocked || fail "[$shell] PR の題名にだけある値で止まらない (rc=$rc)"

  # (f) PR の本文にだけ値がある。
  run_block "$base" "$title_clean" "$tmp/body-dirty.md"
  blocked || fail "[$shell] PR の本文にだけある値で止まらない (rc=$rc)"

  # (h) main の checkout (HEAD = base) から走らせても、fix の branch の差分と message で止まる (#419)。
  make_fix 'clean line' "message $marker"
  git -C "$repo" checkout -q --detach "$base"
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] HEAD が base の checkout から走らせると、branch の commit の message にある値で止まらない (rc=$rc)"

  # (g) 材料の git が失敗したら (base が無い)、gate が残りだけを読んで exit 0 にならない。
  run_block 0000000000000000000000000000000000000001 "$title_clean" "$tmp/body-clean.md"
  [ "$rc" -ne 0 ] || fail "[$shell] 材料の git が失敗しても gate の command が exit 0 になる (fail-open)"

  # (i) 途中の commit で足して後の commit で消した値でも止まる (累積差分には残らないが、commit ごと push で公開される。#413)
  git -C "$repo" checkout -q -B sweep/fix-1 "$base"
  printf 'line %s\n' "$marker" >> "$repo/doc.md"
  git -C "$repo" commit -q -a -m 'docs: fix (sweep #1)' -m 'clean message'
  git -C "$repo" checkout -q "$base" -- doc.md
  git -C "$repo" commit -q -a -m 'docs: review (sweep #1)' -m 'clean review message'
  [ -z "$(git -C "$repo" diff "$base" sweep/fix-1)" ] || fail "[$shell] (i) の前提が崩れた: 累積差分が空でない"
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] 途中の commit で足して後で消した値で止まらない (各 commit の差分を見ていない。rc=$rc)"

  # (k) binary とみなす file (`-diff` 属性) にある値でも止まる (差分を --text --no-textconv で取る。#414)
  git -C "$repo" checkout -q -B sweep/fix-1 "$base"
  printf '*.bin -diff\n' > "$repo/.gitattributes"
  printf 'data %s\n' "$marker" > "$repo/data.bin"
  git -C "$repo" add .gitattributes data.bin
  git -C "$repo" commit -q -m 'docs: fix (sweep #1)' -m 'clean message'
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  blocked || fail "[$shell] binary とみなす file にある値で止まらない (差分に --text が無い。rc=$rc)"

  # (j) gate が警告 (suspicious) だけを出したら exit 3 で止まり、警告を出す (exit 0 で push に進まない。#413)
  make_fix 'clean line' 'clean message'
  printf 'password = "hunter2secret"\n' > "$tmp/body-warn.md"
  run_block "$base" "$title_clean" "$tmp/body-warn.md"
  [ "$rc" -eq 3 ] || fail "[$shell] gate の警告で exit 3 にならない (rc=$rc): $(cat "$tmp/out")"
  grep -q '^public-safety-gate: warning:' "$tmp/out" || fail "[$shell] 警告で止まったのに gate の出力を出していない: $(cat "$tmp/out")"

  # (l) 範囲に merge commit があれば、値が無くても gate に通さずに exit 2 で止まり、理由を出す (#522)。
  make_merge_fix ''
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  [ "$rc" -eq 2 ] || fail "[$shell] merge commit を含む範囲で exit 2 にならない (rc=$rc): $(cat "$tmp/out")"
  grep -q '公開する範囲に merge commit がある' "$tmp/out" || fail "[$shell] merge commit で止めた理由を出していない: $(cat "$tmp/out")"

  # (m) merge の解決でだけ足して後の merge の解決で消した値の場面も、merge commit として止まる (#522)。
  make_merge_fix "line $marker"
  if git -C "$repo" diff "$base" sweep/fix-1 | grep -q -F -- "$marker"; then
    fail "[$shell] (m) の前提が崩れた: 累積差分に値がある"
  fi
  run_block "$base" "$title_clean" "$tmp/body-clean.md"
  [ "$rc" -eq 2 ] || fail "[$shell] merge の解決にだけある値の場面で止まらない (rc=$rc): $(cat "$tmp/out")"

  # (n) base が branch の祖先でなければ、merge commit が無く値も無くても、gate に通さずに exit 2 で止まり、理由を出す (#991)。
  # 保存した base より古い commit から branch を作った形 (中断のあいだに branch の基点が変わった場面)。
  make_fix 'clean line' 'clean message'
  [ -z "$(git -C "$repo" rev-list --merges "$advanced"..sweep/fix-1)" ] || fail "[$shell] (n) の前提が崩れた: 範囲に merge commit がある"
  if git -C "$repo" merge-base --is-ancestor "$advanced" sweep/fix-1; then
    fail "[$shell] (n) の前提が崩れた: base が branch の祖先になっている"
  fi
  run_block "$advanced" "$title_clean" "$tmp/body-clean.md"
  [ "$rc" -eq 2 ] || fail "[$shell] base が branch の祖先でない範囲で exit 2 にならない (rc=$rc): $(cat "$tmp/out")"
  grep -q 'base が branch の祖先でない' "$tmp/out" || fail "[$shell] base が branch の祖先でないことを止めた理由に出していない: $(cat "$tmp/out")"

  # (o) 祖先関係の検査そのものが失敗したら (base の commit が無い)、exit 1 だけを止める形で素通りせずに、
  # 検査できない理由を出して exit 2 で止まる (#991)。merge commit の列挙も失敗する入力なので、理由の行で分ける。
  run_block 0000000000000000000000000000000000000001 "$title_clean" "$tmp/body-clean.md"
  [ "$rc" -eq 2 ] || fail "[$shell] 祖先関係を判定できない base で exit 2 にならない (rc=$rc): $(cat "$tmp/out")"
  grep -q 'base が branch の祖先かを判定できない' "$tmp/out" || fail "[$shell] 祖先関係の検査の失敗で止めた理由を出していない: $(cat "$tmp/out")"
  if grep -q 'base が branch の祖先でない' "$tmp/out"; then
    fail "[$shell] 祖先関係の検査の失敗を、祖先でないと取り違えている: $(cat "$tmp/out")"
  fi
done
[ "$ran" -gt 0 ] || fail "gate の command を走らせる shell (sh / zsh) が無い"

echo "ok: maintenance-sweep-fix-gate"
