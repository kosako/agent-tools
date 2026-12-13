#!/bin/sh
# scripts/expand-vendored-policy.sh (takt の facet の include の展開, #622) の self-test。
# 一時 directory に upstream の形の fixture を作り、展開の規則 (takt の facet-includes と同じ) を固定する。
# 最後に、vendor した review.md に include の token が残っていないかを見る。network access なし。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
expand="$script_dir/../expand-vendored-policy.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

facets=builtins/ja/facets
root="$tmp/root"
mkdir -p "$root/$facets/policies" "$root/$facets/partials/policies" "$root/$facets/partials/knowledge"

# 展開して、stdout を $tmp/out、stderr を $tmp/err に残し、exit code を確かめる。
# 使い方: run_expand <label> <want-exit> <entry> [追加の引数]...
run_expand() {
  re_label=$1
  re_want=$2
  re_entry=$3
  shift 3
  re_status=0
  "$expand" --root "$root" --facets-root "$facets" --entry "$re_entry" "$@" > "$tmp/out" 2> "$tmp/err" || re_status=$?
  [ "$re_status" -eq "$re_want" ] \
    || fail "$re_label: expected exit $re_want, got $re_status: $(cat "$tmp/out" "$tmp/err")"
}

# --- 入れ子の展開。token だけを置き換え、token の外の文字と改行は残す ---
printf '# Review\n\n{{include:policies/common}}\nafter\n' > "$root/$facets/policies/review.md"
printf 'common head\n{{ include : policies/leaf }} tail\n' > "$root/$facets/partials/policies/common.md"
printf 'LEAF' > "$root/$facets/partials/policies/leaf.md"
run_expand "nested" 0 "$facets/policies/review.md"
printf '# Review\n\ncommon head\nLEAF tail\n\nafter\n' > "$tmp/want"
cmp -s "$tmp/out" "$tmp/want" || fail "nested expansion differs: $(od -c "$tmp/out" | head -5)"

# --- 同じ partial を 2 回 include するのは循環ではない。kind の違う partial も読める ---
printf 'A{{include:policies/leaf}}B{{include:policies/leaf}}C {{include:knowledge/k}}\n' > "$root/$facets/policies/twice.md"
printf 'K' > "$root/$facets/partials/knowledge/k.md"
run_expand "twice" 0 "$facets/policies/twice.md"
[ "$(cat "$tmp/out")" = "ALEAFBLEAFC K" ] || fail "repeated include: $(cat "$tmp/out")"

# --- 空白は JavaScript の \s と trim の集合。全角空白 (U+3000) と NBSP (U+00A0) を含む token も展開する ---
printf '{{\343\200\200include\302\240:\343\200\200policies/leaf\302\240}}\n' > "$root/$facets/policies/wide.md"
run_expand "unicode spaces" 0 "$facets/policies/wide.md"
[ "$(cat "$tmp/out")" = "LEAF" ] || fail "unicode spaces: $(od -c "$tmp/out" | head -3)"

# --- --check は一致で 0、違えば 1。どちらも stdout には出さない ---
printf '# Review\n\ncommon head\nLEAF tail\n\nafter\n' > "$tmp/vendored"
run_expand "check same" 0 "$facets/policies/review.md" --check "$tmp/vendored"
[ ! -s "$tmp/out" ] || fail "--check must not print the expansion"
printf 'stale\n' > "$tmp/stale"
run_expand "check differs" 1 "$facets/policies/review.md" --check "$tmp/stale"
grep -q "differs" "$tmp/err" || fail "check differs: missing message: $(cat "$tmp/err")"
run_expand "check missing file" 1 "$facets/policies/review.md" --check "$tmp/no-such-file"

# --- 循環は error (自分自身と、2 段の循環) ---
printf 'x{{include:policies/self}}\n' > "$root/$facets/partials/policies/self.md"
printf '{{include:policies/self}}\n' > "$root/$facets/policies/self-entry.md"
run_expand "self cycle" 2 "$facets/policies/self-entry.md"
grep -q "cyclic include" "$tmp/err" || fail "self cycle: $(cat "$tmp/err")"
printf '{{include:policies/b}}' > "$root/$facets/partials/policies/a.md"
printf '{{include:policies/a}}' > "$root/$facets/partials/policies/b.md"
printf '{{include:policies/a}}\n' > "$root/$facets/policies/ab.md"
run_expand "two-step cycle" 2 "$facets/policies/ab.md"
grep -q "cyclic include" "$tmp/err" || fail "two-step cycle: $(cat "$tmp/err")"

# --- 見つからない partial、形の外れた参照は error で、何も出さない ---
# `policies/../x` の行き先 (partials/x.md) には file を置き、名前の検査だけで止まることを見る。
printf 'escaped\n' > "$root/$facets/partials/x.md"
for ref in policies/none 'policies/../x' 'unknown/leaf' 'policies' 'policies/@owner/x' ''; do
  printf '{{include:%s}}\n' "$ref" > "$root/$facets/policies/bad.md"
  run_expand "bad ref '$ref'" 2 "$facets/policies/bad.md"
  [ ! -s "$tmp/out" ] || fail "bad ref '$ref' must not print a partial expansion"
done

# --- partial が symlink なら読まない (取得した tree の外を読まない) ---
printf 'outside\n' > "$tmp/outside.md"
ln -s "$tmp/outside.md" "$root/$facets/partials/policies/link.md"
printf '{{include:policies/link}}\n' > "$root/$facets/policies/link-entry.md"
run_expand "symlink partial" 2 "$facets/policies/link-entry.md"

# --- 途中の dir が symlink でも読まない (partial の kind の dir と、entry の dir) ---
mkdir -p "$tmp/outdir"
printf 'outside dir\n' > "$tmp/outdir/evil.md"
ln -s "$tmp/outdir" "$root/$facets/partials/instructions"
printf '{{include:instructions/evil}}\n' > "$root/$facets/policies/dir-link-entry.md"
run_expand "symlinked partial dir" 2 "$facets/policies/dir-link-entry.md"
grep -q "outside dir" "$tmp/out" && fail "symlinked partial dir: read outside the tree"
ln -s "$tmp/outdir" "$root/$facets/linked"
run_expand "symlinked entry dir" 2 "$facets/linked/evil.md"

# --- entry が無い、引数が足りない ---
run_expand "missing entry" 2 "$facets/policies/none.md"
st=0; "$expand" --root "$root" > "$tmp/out" 2> "$tmp/err" || st=$?
[ "$st" -eq 2 ] || fail "missing args: expected exit 2, got $st"

# ==== machine_check の行の置き換え (#971)。ID は #971 の期待値の表の行 ====
checks=builtins/checks
mc_entry="$facets/policies/mc.md"
mkdir -p "$root/$checks"

# check の定義を置く。使い方: mk_check <id> <check.yaml の本文>。id の dir を作り直す。
mk_check() {
  rm -rf "${root:?}/$checks/$1"
  mkdir -p "$root/$checks/$1/guidance/ja"
  printf '%s' "$2" > "$root/$checks/$1/check.yaml"
}
# 説明を置く。使い方: mk_guide <id> <check の dir からの path> <本文 (printf の書式)>
mk_guide() {
  mkdir -p "$(dirname "$root/$checks/$1/$2")"
  # shellcheck disable=SC2059
  printf "$3" > "$root/$checks/$1/$2"
}
COMMON_ONLY='guidance:
  ja:
    common: guidance/ja/common.md
'
# entry を書いて展開し、exit と stdout を確かめる。使い方: mc_case <label> <want-exit> <entry の本文 (printf の書式)>
# [want の本文 (printf の書式)]。want を渡せば stdout と byte で比べ、exit 2 なら stdout が空であることを見る。
mc_case() {
  mc_label=$1
  mc_want=$2
  # shellcheck disable=SC2059
  printf "$3" > "$root/$mc_entry"
  shift 3
  run_expand "$mc_label" "$mc_want" "$mc_entry" --checks-root "$checks"
  if [ "$mc_want" -eq 2 ]; then
    [ ! -s "$tmp/out" ] || fail "$mc_label: an error must not print anything: $(od -c "$tmp/out" | head -3)"
  fi
  if [ $# -gt 0 ]; then
    # shellcheck disable=SC2059
    printf "$1" > "$tmp/want"
    cmp -s "$tmp/out" "$tmp/want" || fail "$mc_label: output differs: $(od -c "$tmp/out" | head -5)"
  fi
}

# どの検査で止まったかを stderr の文言で見る (別の検査が同じ exit 2 で止める形と分けるため)。
err_has() { # 使い方: err_has <label> <文言>
  grep -qF -- "$2" "$tmp/err" || fail "$1: stderr must mention '$2': $(cat "$tmp/err")"
}

mk_check a/b "$COMMON_ONLY"
mk_guide a/b guidance/ja/common.md 'C\n'

# M01: 独立した印の行だけを置き換え、前後の行と末尾の空行は残す
mc_case "M01 marker line" 0 'before\n{{machine_check:a/b}}\nafter\n\n' 'before\nC\nafter\n\n'
# M02: file の最後の行で改行が無い印も置き換え、改行を足さない。説明の末尾の改行は除く
mk_guide a/b guidance/ja/common.md 'C\n\n'
mc_case "M02 last line without newline" 0 'before\n{{machine_check:a/b}}' 'before\nC'
mk_guide a/b guidance/ja/common.md 'C\n'
# M03: CRLF の印の行は印の形でない (\r が残る) ので error
mc_case "M03 CRLF marker" 2 'before\r\n{{machine_check:a/b}}\r\nafter\r\n'
# M04: 独立していない印は error (前後の文字、前後の空白、tab、同じ行に 2 つ)
for line in 'x{{machine_check:a/b}}y' ' {{machine_check:a/b}}' '{{machine_check:a/b}} ' '\t{{machine_check:a/b}}' \
  '{{machine_check:a/b}}{{machine_check:a/b}}'; do
  mc_case "M04 not a whole line '$line'" 2 "$line\\n"
  err_has "M04 '$line'" "invalid machine_check line"
done
# M05: id の境目 (先頭の数字、末尾のハイフン、数字とハイフンの組) は受け入れる
for id in 0/a a-/b-- a1/2-b; do
  mk_check "$id" "$COMMON_ONLY"
  mk_guide "$id" guidance/ja/common.md 'C\n'
  mc_case "M05 id '$id'" 0 "{{machine_check:$id}}\\n" 'C\n'
done
# M06: 範囲の外の id は error。path に組める id には定義の file を置き、id の規則だけで止まることを見る
for id in a -a/b a/b_c a/b/c; do
  mk_check "$id" "$COMMON_ONLY"
  mk_guide "$id" guidance/ja/common.md 'C\n'
done
mk_check a/b "$COMMON_ONLY"
mk_guide a/b guidance/ja/common.md 'C\n'
mk_check a/b/c "$COMMON_ONLY"
mk_guide a/b/c guidance/ja/common.md 'C\n'
for id in a /b a/ -a/b a/B a/b_c a/.. a/b/c; do
  mc_case "M06 id '$id'" 2 "{{machine_check:$id}}\\n"
  err_has "M06 '$id'" "invalid machine_check line"
done
# M07: 印に似た書き方 ({{ の後や : の前の空白) も error
mc_case "M07 space after braces" 2 '{{ machine_check:a/b}}\n'
mc_case "M07 space before colon" 2 '{{machine_check :a/b}}\n'
# M08: include を展開した結果に入った印も置き換える (入れ子の partial。外側の partial と entry の改行は残る)
printf '{{include:policies/mc-inner}}\n' > "$root/$facets/partials/policies/mc-outer.md"
printf '{{machine_check:a/b}}' > "$root/$facets/partials/policies/mc-inner.md"
mc_case "M08 marker from include" 0 '{{include:policies/mc-outer}}\n' 'C\n\n'
# M09: include の呼び出し元の文字で、印が独立した行でなくなれば error
mc_case "M09 marker inside a line after include" 2 'x{{include:policies/mc-inner}}y\n'
# M10: code block の中の行にも同じ規則を当てる
mc_case "M10 marker in a code block" 0 '```\n{{machine_check:a/b}}\n```\n' '```\nC\n```\n'

# O01: 印があるのに --checks-root が無ければ error
printf '{{machine_check:a/b}}\n' > "$root/$mc_entry"
run_expand "O01 no checks root" 2 "$mc_entry"
[ ! -s "$tmp/out" ] || fail "O01: an error must not print anything"
# 印が無ければ、--checks-root の先が無くても今までどおり展開する (checks の tree を読まない)
printf 'plain\n' > "$root/$mc_entry"
run_expand "no marker, missing checks root" 0 "$mc_entry" --checks-root no/such/dir
[ "$(cat "$tmp/out")" = "plain" ] || fail "no marker: output changed: $(cat "$tmp/out")"
# F05: --checks-root の形が外れれば error
for cr in ../checks '' builtins//checks ./builtins/checks /abs; do
  printf '{{machine_check:a/b}}\n' > "$root/$mc_entry"
  run_expand "F05 checks root '$cr'" 2 "$mc_entry" --checks-root "$cr"
  err_has "F05 '$cr'" "--checks-root must be a relative path"
  [ ! -s "$tmp/out" ] || fail "F05 '$cr': an error must not print anything"
done

# Y01〜Y08: check.yaml の形
yaml_case() { # 使い方: yaml_case <label> <want-exit> <check.yaml の本文> [want の本文]
  mk_check y/c "$3"
  mk_guide y/c guidance/ja/common.md 'C\n'
  mk_guide y/c guidance/ja/j.md 'J\n'
  mk_guide y/c guidance/ja/p.md 'P\n'
  yc_label=$1
  yc_want=$2
  shift 3
  mc_case "$yc_label" "$yc_want" '{{machine_check:y/c}}\n' "$@"
}
yaml_case "Y01 two documents" 2 "${COMMON_ONLY}---
guidance:
  ja:
    common: guidance/ja/common.md
"
yaml_case "Y02 alias" 2 'guidance:
  ja:
    common: &c guidance/ja/common.md
    languages:
      javascript: *c
'
yaml_case "Y03 explicit tag" 2 'guidance:
  ja:
    common: !!str guidance/ja/common.md
'
yaml_case "Y04 duplicate key" 2 'guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      javascript: guidance/ja/j.md
      javascript: guidance/ja/p.md
'
yaml_case "Y05 boolean language key" 2 'guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      true: guidance/ja/j.md
'
yaml_case "Y05 integer language key" 2 'guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      1: guidance/ja/j.md
'
yaml_case "Y06 no guidance" 2 'name: y/c
'
err_has "Y06 no guidance" "guidance.ja.common must be a non-empty string"
yaml_case "Y06 no ja" 2 'guidance:
  en:
    common: guidance/ja/common.md
'
err_has "Y06 no ja" "guidance.ja.common must be a non-empty string"
yaml_case "Y06 ja is null" 2 'guidance:
  ja:
'
err_has "Y06 ja is null" "guidance.ja.common must be a non-empty string"
yaml_case "Y06 no common" 2 'guidance:
  ja:
    languages:
      javascript: guidance/ja/j.md
'
err_has "Y06 no common" "guidance.ja.common must be a non-empty string"
yaml_case "Y06 common is a list" 2 'guidance:
  ja:
    common: [guidance/ja/common.md]
'
err_has "Y06 common is a list" "guidance.ja.common must be a non-empty string"
yaml_case "Y07 languages omitted" 0 "$COMMON_ONLY" 'C\n'
yaml_case "Y07 languages empty" 0 'guidance:
  ja:
    common: guidance/ja/common.md
    languages: {}
' 'C\n'
for langs in 'languages:' 'languages: [guidance/ja/j.md]' 'languages: guidance/ja/j.md' 'languages: {javascript: 1}' \
  "languages: {javascript: ''}" "languages: {'': guidance/ja/j.md}"; do
  yaml_case "Y08 $langs" 2 "guidance:
  ja:
    common: guidance/ja/common.md
    $langs
"
  err_has "Y08 $langs" "guidance.ja.languages must map"
done
# Y09: 参照元の形。javascript と typescript が同じ file を指し、common の後に出現順で 1 回ずつ並ぶ。en と script は読まない
yaml_case "Y09 upstream shape" 0 'name: y/c
implementations:
  - languages: [python]
    executor:
      type: command
      script: scripts/python/check.py
guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      javascript: guidance/ja/j.md
      typescript: guidance/ja/j.md
      python: guidance/ja/p.md
  en:
    common: guidance/en/common.md
' 'C\n\nJ\n\nP\n'
# Y10: 並びは言語名の順でなく YAML の出現順
yaml_case "Y10 order of appearance" 0 'guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      z: guidance/ja/p.md
      a: guidance/ja/j.md
' 'C\n\nP\n\nJ\n'
# common と同じ path を言語が指しても 1 回だけ
yaml_case "common repeated by a language" 0 'guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      javascript: guidance/ja/common.md
' 'C\n'

# F01: 決めた場所の regular file が要る。<id>.yaml の形は、説明が読める場所にあっても定義として読まない
rm -rf "${root:?}/$checks/f"
mkdir -p "$root/$checks/f/guidance/ja" "$root/$checks/f/b/guidance/ja"
printf '%s' "$COMMON_ONLY" > "$root/$checks/f/b.yaml"
printf 'C\n' > "$root/$checks/f/guidance/ja/common.md"
printf 'C\n' > "$root/$checks/f/b/guidance/ja/common.md"
mc_case "F01 only <id>.yaml" 2 '{{machine_check:f/b}}\n'
err_has "F01 only <id>.yaml" "missing check definition"
mk_check f/b "$COMMON_ONLY"
mc_case "F01 missing guidance" 2 '{{machine_check:f/b}}\n'
err_has "F01 missing guidance" "missing guidance"
mkdir -p "$root/$checks/f/b/guidance/ja/common.md"
mc_case "F01 guidance is a dir" 2 '{{machine_check:f/b}}\n'
err_has "F01 guidance is a dir" "missing guidance"
# F02: 説明の path の形 (結合の前に見る。行き先に file があっても読まない)
for p in "$root/$checks/f/b/x.md" "''" ../b/x.md guidance/../x.md guidance//ja/common.md ./x.md guidance/; do
  mk_check f/b "guidance:
  ja:
    common: $p
"
  mk_guide f/b x.md 'X\n'
  mk_guide f/b guidance/ja/common.md 'C\n'
  mc_case "F02 guidance path '$p'" 2 '{{machine_check:f/b}}\n'
  if [ "$p" = "''" ]; then err_has "F02 empty" "guidance.ja.common must be a non-empty string"; else err_has "F02 '$p'" "invalid guidance path"; fi
done
# F03: check の定義までの symlink (checks の途中の dir、namespace、check の dir、check.yaml)
mkdir -p "$tmp/real/n/c/guidance/ja"
printf '%s' "$COMMON_ONLY" > "$tmp/real/n/c/check.yaml"
printf 'OUT\n' > "$tmp/real/n/c/guidance/ja/common.md"
mkdir -p "$root/linkchecks"
ln -s "$tmp/real/n" "$root/linkchecks/n"
printf '{{machine_check:n/c}}\n' > "$root/$mc_entry"
run_expand "F03 symlinked namespace" 2 "$mc_entry" --checks-root linkchecks
err_has "F03 symlinked namespace" "missing check definition"
grep -q OUT "$tmp/out" && fail "F03: read outside the tree through a symlinked namespace"
ln -s "$tmp/real" "$root/linkroot"
run_expand "F03 symlinked checks root" 2 "$mc_entry" --checks-root linkroot
err_has "F03 symlinked checks root" "missing check definition"
mkdir -p "$root/$checks/n"
ln -s "$tmp/real/n/c" "$root/$checks/n/c"
mc_case "F03 symlinked check dir" 2 '{{machine_check:n/c}}\n'
err_has "F03 symlinked check dir" "missing check definition"
rm -f "$root/$checks/n/c"
mkdir -p "$root/$checks/n/c/guidance/ja"
printf 'C\n' > "$root/$checks/n/c/guidance/ja/common.md"
ln -s "$tmp/real/n/c/check.yaml" "$root/$checks/n/c/check.yaml"
mc_case "F03 symlinked check.yaml" 2 '{{machine_check:n/c}}\n'
# F04: 説明までの symlink (途中の dir と、説明そのもの)
mk_check f/s "$COMMON_ONLY"
rm -rf "$root/$checks/f/s/guidance/ja"
ln -s "$tmp/real/n/c/guidance/ja" "$root/$checks/f/s/guidance/ja"
mc_case "F04 symlinked guidance dir" 2 '{{machine_check:f/s}}\n'
mk_check f/s "$COMMON_ONLY"
ln -s "$tmp/real/n/c/guidance/ja/common.md" "$root/$checks/f/s/guidance/ja/common.md"
mc_case "F04 symlinked guidance file" 2 '{{machine_check:f/s}}\n'

# B01: 末尾の改行を除いて空になる説明は error
mk_check e/b 'guidance:
  ja:
    common: guidance/ja/common.md
    languages:
      javascript: guidance/ja/j.md
'
mk_guide e/b guidance/ja/common.md 'C\n'
for body in '' '\n' '\r\n\n'; do
  mk_guide e/b guidance/ja/j.md "$body"
  mc_case "B01 empty guidance '$body'" 2 '{{machine_check:e/b}}\n'
done
# 先頭の改行と末尾の空白は保ち、除くのは末尾の改行だけ。本文の間は LF 2 個
mk_guide e/b guidance/ja/j.md '\nJ  \r\n\n'
mc_case "body keeps leading newline and trailing spaces" 0 '{{machine_check:e/b}}\n' 'C\n\n\nJ  \n'
# B02: 説明の中の include と印は展開せず error
for body in '{{include:policies/leaf}}\n' '{{ include : policies/leaf }}\n' '{{machine_check:a/b}}\n'; do
  mk_guide e/b guidance/ja/j.md "$body"
  mc_case "B02 token in guidance '$body'" 2 '{{machine_check:e/b}}\n'
  err_has "B02 '$body'" "guidance must not contain include or machine_check tokens"
done
# 本文をつないで初めてできる include の token も error (置き換えた後の全文を見る)
mk_guide e/b guidance/ja/common.md 'C {{include:\n'
mk_guide e/b guidance/ja/j.md 'policies/leaf}}\n'
mc_case "token across guidance bodies" 2 '{{machine_check:e/b}}\n'

# R02: --check は印を置き換えた結果と比べ、不一致は exit 1 で stdout は空
printf 'x\n{{machine_check:a/b}}\n' > "$root/$mc_entry"
printf 'x\nC\n' > "$tmp/mc-vendored"
run_expand "R02 check same" 0 "$mc_entry" --checks-root "$checks" --check "$tmp/mc-vendored"
[ ! -s "$tmp/out" ] || fail "R02: --check must not print the expansion"
printf 'x\nC' > "$tmp/mc-stale"
run_expand "R02 check differs" 1 "$mc_entry" --checks-root "$checks" --check "$tmp/mc-stale"
[ ! -s "$tmp/out" ] || fail "R02: --check must not print the expansion"
# R03: 2 つ目の印の説明を読めなければ、1 つ目を置き換えていても何も出さずに exit 2。--check でも不一致より先に exit 2
# 2 つ目の定義は正しく、説明だけが無い (説明を読む段まで進んで止まる)。
mk_check r/missing "$COMMON_ONLY"
printf '{{machine_check:a/b}}\n{{machine_check:r/missing}}\n' > "$root/$mc_entry"
run_expand "R03 second marker fails" 2 "$mc_entry" --checks-root "$checks"
[ ! -s "$tmp/out" ] || fail "R03: an error must not print a partial expansion"
err_has "R03 second marker fails" "missing guidance"
run_expand "R03 second marker fails with --check" 2 "$mc_entry" --checks-root "$checks" --check "$tmp/mc-stale"
[ ! -s "$tmp/out" ] || fail "R03 with --check: an error must not print anything"
err_has "R03 second marker fails with --check" "missing guidance"

# YAML の型の変換の失敗と深い入れ子も、展開の error (exit 2、stdout は空) で、--check の不一致 (exit 1) にしない
yaml_case "YAML tag that fails to convert" 2 'guidance:
  ja:
    common: !!float true
'
err_has "YAML tag that fails to convert" "cannot read the check definition"
deep=$(ruby -e 'print "[" * 20000, "]" * 20000')
yaml_case "YAML deep nesting" 2 "guidance: $deep
"
err_has "YAML deep nesting" "cannot read the check definition"
printf '{{machine_check:y/c}}\n' > "$root/$mc_entry"
run_expand "YAML deep nesting with --check" 2 "$mc_entry" --checks-root "$checks" --check "$tmp/mc-stale"
[ ! -s "$tmp/out" ] || fail "YAML deep nesting with --check: an error must not print anything"
err_has "YAML deep nesting with --check" "cannot read the check definition"
# 型の変換で Psych の中の例外になる明示の tag も同じ (Psych 3 の !!omap は NoMethodError。版によっては tag の検査で止まる)。
# どちらでも exit 2 で、YAML を読む段で止まる
for tagged in '!!omap [x]' '!!float true' '!!set [x]' '!!binary "%"'; do
  yaml_case "YAML tag '$tagged'" 2 "guidance:
  ja:
    common: $tagged
"
  err_has "YAML tag '$tagged'" "cannot read the check definition"
done

# --- vendor した review.md に include の token が残っていない ---
vendored="$script_dir/../../shared/skills/personal-production-rail/references/policies/review.md"
grep -q '{{[[:space:]]*include' "$vendored" && fail "vendored review.md still has include tokens"
# --- vendor した ai-antipattern.md に machine_check の印が残っていない (#971) ---
vendored_ai="$script_dir/../../shared/skills/personal-production-rail/references/policies/ai-antipattern.md"
grep -q '{{[[:space:]]*machine_check' "$vendored_ai" && fail "vendored ai-antipattern.md still has machine_check tokens"

echo "ok: expand-vendored-policy"
