#!/bin/sh
# personal-codex-worker の後始末の終わりにする、期限を過ぎた退避先の点検 (#1057) の test。LAUNCH.md の 11 節の sh の block を
# 読み出し、書いてあるとおりに、本物の personal-cleaned-clone-prune で走らせる。置き場は一時 dir に作る。network access なし。
# - 1 つ目の block (dry-run) では何も消えず、文書の書いた形の最後の行が出る。
# - 2 つ目の block (--apply) で、その repo の 14 日を過ぎた退避先だけが消える。使っている clone、14 日以内の退避先、
#   ほかの repo の置き場は残る。
# - 点検する置き場は、packet を読んだ repo のもの。linked worktree から走らせても、symlink を通って入っても同じ。
#   path を作れなければ、何も消さずに止まる。
# - block は 2 つだけで、--days を付けない。
# - SKILL.md・RESULT-FORMAT.md・docs が、同じ条件を書いている。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

skill="$repo_root/shared/skills/personal-codex-worker"
prune_src="$repo_root/shared/scripts/personal-cleaned-clone-prune.rb"
packet_src="$repo_root/shared/scripts/personal-packet.rb"
[ -f "$prune_src" ] || fail "missing $prune_src"
[ -f "$packet_src" ] || fail "missing $packet_src"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ---- 文書から block を読み出し、文を照合する ----
ruby -r"$script_dir/lib/markdown_units" - "$skill" "$repo_root/docs/cleaned-clone-prune.md" "$tmp" <<'RUBY' || fail "wiring"
MU = MarkdownUnits
skill, doc_path, out = ARGV
errors = []
read = ->(path) { File.read(path, encoding: "UTF-8") }
launch = read.call(File.join(skill, "LAUNCH.md"))
main_skill = read.call(File.join(skill, "SKILL.md"))
format = read.call(File.join(skill, "RESULT-FORMAT.md"))
doc = read.call(doc_path)

cleanup = MU.section(launch, "## 11. 後始末 (packet が done になったとき。後始末モード)").to_s
heading = "### 期限を過ぎた退避先の点検 (片付けた後)"
step = MU.section(launch, heading).to_s
errors << "点検の節が無い" if step.empty?
titles = MU.headings(cleanup).map { |h| MU.squash(h.is_a?(Array) ? h.last.to_s : h.to_s) }
errors << "点検は後始末の最後の節" unless titles.last.to_s.end_with?(MU.squash(heading.sub(/\A#+ /, "")))

blocks = MU.sh_blocks(step)
errors << "点検の sh の block は 2 つ (#{blocks.size})" unless blocks.size == 2
errors << "block に --days を付けない" if blocks.any? { |b| b.include?("--days") }
errors << "1 つ目は dry-run" if blocks[0].to_s.include?("--apply")
errors << "2 つ目は --apply" unless blocks[1].to_s.include?("--apply")
blocks.each_with_index { |b, i| File.write(File.join(out, "block#{i + 1}.sh"), b) }

has = lambda do |where, text, phrase|
  errors << "#{where} に無い: #{phrase}" unless MU.squash(text).include?(MU.squash(phrase))
end
has.call("LAUNCH", step, "「片付ける」までがすべて済んだとき (`CLEANED`) だけ行う")
has.call("LAUNCH", step, "どこかで止まったとき (`BLOCKED`) と、人が消さないよう頼んだときは行わない")
has.call("LAUNCH", step, "渡すのは、後始末をした repo の置き場だけにする")
has.call("LAUNCH", step, "で N が 1 以上のときだけ、別の呼び出しで消す")
has.call("LAUNCH", step, "置き場の path を作れないとき、dry-run の exit が 0 以外のとき、script が無い・動かないときは、`--apply` を走らせず")
has.call("LAUNCH", step, "点検がどう終わっても、後始末の `CLEANED` は変えない")
section9 = MU.section(main_skill, "## 9. 後始末 (後始末モード)").to_s
has.call("SKILL", section9, "exit 0 で候補があるときだけ、`--apply` を別の呼び出しで走らせます")
has.call("SKILL", section9, "`BLOCKED` で終わったときと、人が消さないよう頼んだときは、点検しません")
errors << "RESULT-FORMAT に Expired の行が無い" unless format.lines.any? { |l| l.start_with?("Expired: ") }
has.call("docs", doc, "走らせる時点は、`personal-codex-worker` の後始末が `CLEANED` で終わったところです")
abort "FAIL: codex-worker-cleanup-prune\n  #{errors.join("\n  ")}" unless errors.empty?
RUBY

# ---- 文書の block を、書いてあるとおりに走らせる ----
# 日付は実行した日から作る (script は本物の時計を使う)。
stamp() { ruby -e 'puts (Time.now.utc - ARGV[0].to_f * 86_400).strftime("%Y%m%dT%H%M%SZ")' "$1"; }
old=$(stamp 20)
edge=$(stamp 13.5)
fresh=$(stamp 0)

base=$(CDPATH= cd -- "$tmp" && pwd -P)
main="$base/my repo"
other="$base/other"
mkdir -p "$main" "$other"
isolate_git_fixture_env "$tmp/git-env"
git init -q --template="$git_template_dir" "$main"
git init -q --template="$git_template_dir" "$other"
echo x > "$main/file"
git -C "$main" add file
commit_git_fixture "$main" init
git -C "$main" worktree add -q "$base/linked"
ln -s "$base" "$base/via"
mkdir "$base/outside"
mkdir -p "$main-clones/12/.git" "$other-clones/.cleaned/9-$old"
for d in "10-$old" "11-$edge" "12-$fresh"; do
  mkdir -p "$main-clones/.cleaned/$d/.git"
  echo x > "$main-clones/.cleaned/$d/file"
done

prune_cli="$base/personal-cleaned-clone-prune"
cp "$prune_src" "$prune_cli"
packet_cli="$base/personal-packet"
cp "$packet_src" "$packet_cli"
chmod +x "$prune_cli" "$packet_cli"

# run_block <block の番号> [走らせる directory。無ければ $main]。main には別の repo を渡し、block が頼らないことも見る。
run_block() {
  (cd "${2-$main}" && packet_cli="$packet_cli" prune_cli="$prune_cli" main="$other" sh -u "$tmp/block$1.sh") \
    > "$tmp/out$1" 2> "$tmp/err$1"
}

# repo の外では置き場の path を作れないので、どちらの block も script を走らせずに止まる。
for n in 1 2; do
  if GIT_CEILING_DIRECTORIES="$base" run_block "$n" "$base/outside"; then fail "repo の外で block $n が通った: $(cat "$tmp/out$n")"; fi
  [ ! -s "$tmp/out$n" ] || fail "repo の外で block $n が script を走らせた: $(cat "$tmp/out$n")"
done

# linked worktree からも、親が symlink の path からも、同じ repo の置き場を見る。
for from in "$base/linked" "$base/via/my repo"; do
  run_block 1 "$from" || fail "$from からの dry-run が失敗した: $(cat "$tmp/out1" "$tmp/err1")"
  grep -q "^would-delete: 10-$old " "$tmp/out1" || fail "$from からの dry-run が別の置き場を見た: $(cat "$tmp/out1")"
done

run_block 1 || fail "dry-run の block が失敗した: $(cat "$tmp/out1" "$tmp/err1")"
[ "$(tail -n 1 "$tmp/out1")" = "prune: dry-run (消す候補 1、残す 2)" ] || fail "dry-run の最後の行: $(cat "$tmp/out1")"
grep -q "^would-delete: 10-$old " "$tmp/out1" || fail "期限を過ぎた退避先が候補に無い: $(cat "$tmp/out1")"
[ -d "$main-clones/.cleaned/10-$old" ] || fail "dry-run で消えた"

run_block 2 || fail "--apply の block が失敗した: $(cat "$tmp/out2" "$tmp/err2")"
[ "$(tail -n 1 "$tmp/out2")" = "prune: applied (消した 1、残した 2、失敗 0)" ] || fail "--apply の最後の行: $(cat "$tmp/out2")"
[ ! -e "$main-clones/.cleaned/10-$old" ] || fail "期限を過ぎた退避先が残っている"
for kept in "$main-clones/.cleaned/11-$edge/file" "$main-clones/.cleaned/12-$fresh/file" "$main-clones/12/.git" "$other-clones/.cleaned/9-$old" "$main"; do
  [ -e "$kept" ] || fail "残すはずのものが消えた: $kept"
done

# 退避先がまだ無い repo では、候補が 0 件で終わる (点検を足しても、後始末は止まらない)。
rm -rf "$main-clones/.cleaned"
run_block 1 || fail "退避先が無いと dry-run が失敗する: $(cat "$tmp/out1" "$tmp/err1")"
[ "$(tail -n 1 "$tmp/out1")" = "prune: dry-run (消す候補 0、残す 0)" ] || fail "退避先が無いときの最後の行: $(cat "$tmp/out1")"

echo "ok: codex-worker-cleanup-prune"
