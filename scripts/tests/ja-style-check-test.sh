#!/bin/sh
# personal-ja-style-check.rb の self-test (#556)。
# 規則 (Document) は require して直接、CLI は ruby で起動して確かめる。長さの閾値は script の定数から fixture を
# 組み立てるので、閾値を変えても test は変えない。network access なし。何も書かないことは tree_snapshot で確かめる。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"
src="$repo_root/shared/scripts/personal-ja-style-check.rb"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

[ -f "$src" ] || fail "missing $src"
[ -x "$src" ] || fail "not executable: $src"

ruby -r"$script_dir/lib/check_helper" - "$src" "$tmp" <<'RUBY'
require "json"
require "open3"
src, tmp = ARGV
require src

doc = ->(text) { JaStyleCheck::Document.new(text) }
findings = ->(text) { doc.call(text).findings }
rules = ->(text) { findings.call(text).map(&:rule) }

l_min = JaStyleCheck::LONG_SENTENCE
run_n = JaStyleCheck::LONG_RUN
v_min = JaStyleCheck::VERY_LONG_SENTENCE
neg_n = JaStyleCheck::NEGATION_RUN
max_bytes = JaStyleCheck::MAX_INPUT_BYTES
check "thresholds are usable", l_min >= 2 && v_min > l_min && run_n >= 2 && neg_n >= 2

# 長さは文末の「。」を含む (空白は含まない)。"あ" * (l_min - 1) + "。" で長さ l_min。
long = "あ" * (l_min - 1) + "。"
short_edge = "あ" * (l_min - 2) + "。"

# --- em-dash
check "em-dash fires on U+2014", rules.call("前の文 — 後の文。") == ["em-dash"]
check "em-dash line number", findings.call("一行目。\n二行目 ― 続き。").first.line == 2
check "em-dash severity warn", findings.call("a — b。").first.severity == "warn"
check "U+2013 and U+2500 fire", rules.call("a – b。\nc ─ d。") == %w[em-dash em-dash]
check "consecutive dashes are one finding", rules.call("a —— b。") == ["em-dash"]
check "ASCII hyphen does not fire", rules.call("a - b。--json も見ない。").empty?
check "em-dash in inline code ignored", rules.call("`a — b` は見ない。").empty?
check "em-dash in html code ignored", rules.call("<code>a — b</code> は見ない。").empty?
check "em-dash in fenced code ignored", rules.call("```\n— x\n```\n").empty?
check "em-dash in tilde fence ignored", rules.call("~~~\n— x\n~~~\n").empty?
check "fence closes only with same char", rules.call("```\n~~~\n— x\n```\n").empty?
check "em-dash after fence fires", rules.call("```\nx\n```\na — b。").size == 1
check "em-dash in URL ignored", rules.call("http://example.com/a—b を見る。").empty?
check "URL ends at Japanese punctuation", rules.call("参照: http://x.example/a。" + ("できない。" * neg_n)) == ["negation-run"] && doc.call("参照: http://x.example/a。" + ("できない。" * neg_n)).stats["sentences"] == neg_n + 1
check "URL ends before an opening bracket", doc.call("http://x.example/a（補足）。").stats["masked_spans"] == 1 && doc.call("http://x.example/a（補足）。").stats["chars"] == 6
check "fullwidth space ends a URL", rules.call("http://x.example/a　前—後。") == ["em-dash"]
check "fullwidth space is not counted", rules.call(("あ" * (l_min - 2) + "　。") * run_n).empty? && doc.call("あ　い。").stats["chars"] == 3
check "fullwidth space around a sentence is stripped", doc.call("　短い。　").stats["chars"] == 3 && doc.call("　短い。　").stats["sentences"] == 1
check "fullwidth space before the period keeps negation", rules.call((["できない　。"] * neg_n).join) == ["negation-run"]
check "fullwidth-space-only line is blank", rules.call(([long] * (run_n - 1)).join("\n") + "\n　\n" + long).empty?
check "fenced code inside a quote is ignored", rules.call("> ```\n> a — b\n> ```\n").empty?
check "quoted fence ends with the quote", rules.call("> ```\n> code\n\n本文 — 続き。\n") == ["em-dash"]
check "quoted fence ends at an unquoted line", rules.call("> ```\n> code\n本文 — 続き。\n") == ["em-dash"]
check "quoted fence stays open on quoted lines", rules.call("> ```\n> code\n> a — b\n").empty?
check "html comment is not prose", rules.call("<!-- 注 — 釈 -->").empty? && doc.call("<!-- x -->").stats["sentences"] == 0
check "html comment inside a sentence is removed", doc.call("短い<!-- 注 -->。").stats["chars"] == 3
check "thematic break is not a sentence", rules.call("---\n* * *\n___").empty? && doc.call("---\n* * *\n___").stats["sentences"] == 0
check "thematic break resets the run", rules.call(([long] * (run_n - 1)).join("\n") + "\n---\n" + long).empty?
check "list item is not a thematic break", doc.call("- item").stats["sentences"] == 1
check "em-dash after a quoted fence fires", rules.call("> ```\n> x\n> ```\n> a — b。").size == 1
check "unquoted fence is not closed by a quoted fence line", rules.call("```\n> ```\n— x\n```\n").empty?
check "heading inside a quote is not a sentence", rules.call("> ## " + "あ" * (v_min + 1)).empty?
check "table inside a quote is not a sentence", rules.call("> | " + "あ" * (v_min + 1) + " |").empty?
check "em-dash in heading fires", rules.call("## 見出し — 続き") == ["em-dash"]
check "em-dash in table fires", rules.call("| a — b |") == ["em-dash"]

# --- bold-label
check "bullet bold label with colon", rules.call("- **判断**: 中身。") == ["bold-label"]
check "numbered bold label", rules.call("1. **判断**: 中身。") == ["bold-label"]
check "task box bold label", rules.call("- [ ] **判断**: 中身。") == ["bold-label"]
check "fullwidth colon", rules.call("- **判断**： 中身。") == ["bold-label"]
check "line-start bold label with colon", rules.call("**判断**: 中身。") == ["bold-label"]
check "bullet bold lead without colon", rules.call("- **判断** 中身。") == ["bold-label"]
check "bullet that is only a bold label", rules.call("- **判断**") == ["bold-label"]
check "html bold counts as bold", rules.call("- <b>判断</b>: 中身。") == ["bold-label"]
check "whole-line bold with colon inside does not fire", rules.call("**Review process verdict: APPROVE**").empty?
check "bold inside a sentence does not fire", rules.call("これは **強調** を含む文。").empty?
check "line-start bold without colon does not fire", rules.call("**強調** から始まる文。").empty?
check "bold label in fenced code ignored", rules.call("```\n- **判断**: x\n```\n").empty?
check "bold label in heading does not fire", rules.call("## **判断**: x").empty?
check "bold-label line number", findings.call("文。\n\n- **判断**: 中身。").first.line == 3
check "bold-label severity warn", findings.call("- **判断**: 中身。").first.severity == "warn"

# --- sentences and long-run
check "long-run fires at run_n long sentences", rules.call(([long] * run_n).join) == ["long-run"]
check "long-run not at run_n - 1", rules.call(([long] * (run_n - 1)).join).empty?
check "sentence just below the threshold is short", rules.call(([short_edge] * run_n).join).empty?
check "long-run across lines in a paragraph", rules.call(([long] * run_n).join("\n")) == ["long-run"]
check "long-run across bullet lines", rules.call(([long] * run_n).map { |s| "- #{s}" }.join("\n")) == ["long-run"]
check "long-run resets at blank line", rules.call(([long] * (run_n - 1)).join("\n") + "\n\n" + long).empty?
check "long-run resets at heading", rules.call(([long] * (run_n - 1)).join("\n") + "\n## 見出し\n" + long).empty?
check "heading inside a quote resets the run", rules.call(([long] * (run_n - 1)).map { |s| "> #{s}" }.join("\n") + "\n> ## 見出し\n> " + long).empty?
check "quoted sentences still form a run", rules.call(([long] * run_n).map { |s| "> #{s}" }.join("\n")) == ["long-run"]
check "long-run resets at fenced code", rules.call(([long] * (run_n - 1)).join("\n") + "\n```\nx\n```\n" + long).empty?
check "short sentence breaks the run", rules.call(([long] * (run_n - 1)).join + "短い。" + long).empty?
check "long-run reports first sentence line", findings.call("短い。\n" + ([long] * run_n).join("\n")).first.line == 2
check "long-run message has the lengths", findings.call(([long] * run_n).join).first.message.include?(([l_min] * run_n).join(", "))
check "longer run is one finding", rules.call(([long] * (run_n + 2)).join) == ["long-run"]
check "long-run severity warn", findings.call(([long] * run_n).join).first.severity == "warn"
check "inline code counts as one char", rules.call(("`" + "x" * 300 + "`。") * run_n).empty?
check "placeholder counts as one char", doc.call("`abc`。").stats["chars"] == 2 && doc.call("<code>abc</code> と http://x.example/ 。").stats["chars"] == 4
check "placeholder counts toward the threshold", rules.call(("あ" * (l_min - 2) + "`xx`。") * run_n) == ["long-run"] && rules.call(("あ" * (l_min - 3) + "`xx`。") * run_n).empty?
check "list marker and bold marks are not counted", rules.call(("- **" + "あ" * (l_min - 2) + "**。\n") * run_n).empty?
check "quote marker is not counted", rules.call(("> " + short_edge + "\n") * run_n).empty?
check "whitespace is not counted", rules.call((("あ " * (l_min - 2)) + "。") * run_n).empty?
check "link text counts and url is masked", rules.call("[" + "あ" * (v_min + 1) + "](http://x.example/—)") == ["long-sentence"]
check "relative link keeps only the text", rules.call("[" + "あ" * (v_min - 1) + "](notes.md)").empty? && rules.call("[" + "あ" * (v_min - 1) + "](#section)").empty?
check "relative link text at the threshold fires", rules.call("[" + "あ" * v_min + "](notes.md)") == ["long-sentence"]
check "link destination with parentheses", rules.call("[" + "あ" * (v_min - 1) + "](notes(v2).md)").empty? && rules.call("[" + "あ" * v_min + "](notes(v2).md)") == ["long-sentence"]
check "image keeps alt text and no extra sentence", doc.call("![図](image.png)").stats["sentences"] == 1 && doc.call("![図](image.png)").stats["chars"] == 1
check "image source is not read", rules.call("![図](img—1.png)").empty?
check "relative link destination is not read", rules.call("[文書](docs—1.md)").empty?
check "link with a parenthesized URL destination", rules.call("[文書](https://example.com/notes(v2)—x.md)").empty? && doc.call("[文書](https://example.com/notes(v2)—x.md)").stats["chars"] == 2
check "code inside link text is masked", rules.call("[`—`](notes.md)").empty? && rules.call("[<code>—</code>](notes.md)").empty?
check "code inside link text counts as one char", doc.call("[`abc`](x.md)。").stats["chars"] == 2 && doc.call("[`abc`](x.md)。").stats["masked_spans"] == 1
check "URL inside link text is masked", rules.call("[http://x.example/a—b](x.md)").empty?
check "parenthesized URL destination at the threshold", rules.call("[" + "あ" * (v_min - 1) + "](https://x.example/a(b).md)").empty? && rules.call("[" + "あ" * v_min + "](https://x.example/a(b).md)") == ["long-sentence"]
check "comment markers inside code spans do not pair", rules.call("`<!--` 本文 — 続き `-->`") == ["em-dash"]
check "code span inside a comment is part of the comment", rules.call("<!-- `x` — y -->").empty? && doc.call("<!-- `x` — y -->").stats["masked_spans"] == 0
check "URL inside a code span is part of the code span", doc.call("`http://x.example/a` 。").stats["masked_spans"] == 1

# --- long-sentence
check "long-sentence fires", rules.call("あ" * v_min + "。") == ["long-sentence"]
check "long-sentence fires at exactly the threshold", rules.call("あ" * (v_min - 1) + "。") == ["long-sentence"]
check "long-sentence not just below", rules.call("あ" * (v_min - 2) + "。").empty?
check "link syntax is not counted", rules.call("[" + "あ" * (v_min - 5) + "](http://x.example/—)").empty?
check "long-sentence message has the length", findings.call("あ" * v_min + "。").first.message.include?("(#{v_min + 1} 字)")
check "bullet without terminator is a sentence", rules.call("- " + "あ" * v_min) == ["long-sentence"]
check "exclamation and question terminate", doc.call("あ！い？う。え!お?").stats["sentences"] == 5
check "heading is not a sentence", rules.call("## " + "あ" * v_min).empty?
check "table row is not a sentence", rules.call("| " + "あ" * v_min + " |").empty?
check "long-sentence line number", findings.call("短い。\n\n" + "あ" * v_min + "。").first.line == 3

# --- negation-run
neg = "それは正しくない。"
check "negation-run fires", rules.call(([neg] * neg_n).join) == ["negation-run"]
check "negation-run not at neg_n - 1", rules.call(([neg] * (neg_n - 1)).join).empty?
check "ません counts", rules.call((["できません。"] * neg_n).join) == ["negation-run"]
check "ぬ counts", rules.call((["知らぬ。"] * neg_n).join) == ["negation-run"] && rules.call((["知らぬ。"] * (neg_n - 1)).join).empty?
check "closing bracket before the period is allowed", rules.call((["できない)。"] * neg_n).join) == ["negation-run"]
check "positive sentence breaks the run", rules.call(([neg] * (neg_n - 1)).join + "できる。" + neg).empty?
check "negation-run resets at blank line", rules.call(([neg] * (neg_n - 1)).join + "\n\n" + neg).empty?
check "negation-run reports first line", findings.call("肯定。\n" + ([neg] * neg_n).join("\n")).first.line == 2
check "negation-run message has the count", findings.call(([neg] * neg_n).join).first.message.include?("#{neg_n} 文")
check "負けない in the middle is not an ending", rules.call((["負けないで進む。"] * neg_n).join).empty?

# --- idiom
check "idiom 側に倒す", rules.call("安全側に倒す。") == ["idiom"]
check "idiom conjugation", rules.call("安全側に倒して進む。") == ["idiom"]
check "idiom severity info", findings.call("安全側に倒す。").first.severity == "info"
check "idiom message names the idiom", findings.call("安全側に倒す。").first.message.include?("「〜側に倒す」")
check "idiom 黙って無視", rules.call("黙って無視される。") == ["idiom"]
check "idiom 黙って捨てる", rules.call("黙って捨てる。") == ["idiom"]
check "idiom 前提が崩れる", rules.call("前提が崩れる。") == ["idiom"]
check "倒す alone is not an idiom", rules.call("木を倒す。").empty?
check "黙って alone is not an idiom", rules.call("黙って待つ。").empty?
check "idiom in inline code ignored", rules.call("`安全側に倒す` と書く。").empty?

# --- structure and encoding
check "html tags are stripped", rules.call("<p>" + "あ" * (v_min - 2) + "。</p>").empty?
check "CRLF line numbers", findings.call("一。\r\n二 — 三。\r\n").first.line == 2
check "CRLF thematic break is not a sentence", doc.call("---\r\n").stats["sentences"] == 0 && doc.call("---\r\n").stats["chars"] == 0
lf = "短い。\n長い文です。\n---\n> 引用。\n\n- **判断**: 中身\n"
check "LF and CRLF give the same stats and findings", doc.call(lf).stats == doc.call(lf.gsub("\n", "\r\n")).stats && doc.call(lf).findings == doc.call(lf.gsub("\n", "\r\n")).findings
check "findings sorted by line", findings.call("あ" * v_min + "。\na — b。").map(&:rule) == %w[long-sentence em-dash]
check "empty text has no findings", findings.call("").empty? && doc.call("").stats["sentences"] == 0

st = doc.call("短い。長い文です。").stats
check "stats sentences and chars", st["sentences"] == 2 && st["chars"] == 9
check "stats length values", st["mean_length"] == 4.5 && st["max_length"] == 6 && st["cv"] == 0.333
check "stats keys", %w[lines sentences chars mean_length max_length cv long_sentences negation_endings masked_spans scrubbed].all? { |k| st.key?(k) }
check "stats masked_spans", doc.call("`a` と <code>b</code> と http://x.example/ 。").stats["masked_spans"] == 3
check "stats long_sentences and negation_endings", doc.call(long + "できない。").stats.values_at("long_sentences", "negation_endings") == [1, 1]
check "stats lines", doc.call("a\nb\n").stats["lines"] == 3

# --- 参考の規則 (#925)。findings とは別の notes に入り、件数に数えない。行の ID は #925 の期待値の表。
notes = ->(text, title_line: false) { JaStyleCheck::Document.new(text, title_line: title_line).notes }
nrules = ->(text, title_line: false) { notes.call(text, title_line: title_line).map(&:rule) }
check "E01 plain text has no notes", nrules.call("問題ない文。").empty? && nrules.call("").empty?
check "E02 a note does not become a finding", nrules.call("写しを使う。") == ["coined-term"] && rules.call("写しを使う。").empty?
check "E02 note severity", notes.call("写しを使う。").first.severity == "note"
check "E03 idiom stays an info finding", findings.call("安全側に倒す。").map { |f| [f.rule, f.severity] } == [["idiom", "info"]] && nrules.call("安全側に倒す。").empty?
check "E04 findings are unchanged by notes", rules.call("写しを使う — 続き。") == ["em-dash"] && nrules.call("写しを使う — 続き。") == ["coined-term"]
check "notes do not change stats", doc.call("写しを使う。").stats == doc.call("複製を使う。").stats
check "E06 fenced code has no notes", nrules.call("```\n写しを使う。足す。足す。足す。（a。b）\n```\n").empty?
check "E07 headings and tables have no notes", nrules.call("## 写しを使う（a。b）\n| 写しを使う（a。b） |\n").empty?
check "E08 quoted text gets notes", nrules.call("> 写しを使う。") == ["coined-term"]
check "E09 inline code and URL have no notes", nrules.call("`写しを使う（a。b）` と http://x.example/写しを 。").empty?
check "E10 link text gets notes, destination and comment do not", nrules.call("[写しを見る](x.md)。") == ["coined-term"] &&
                                                                  nrules.call("[見る](写しを.md) <!-- 写しを（a。b） --> 本文。").empty?
# paren-stack は行に当てる。
p8 = "あいうえおかきく"
check "E11 a sentence inside parentheses", nrules.call("補足（ここで終わる。続く）本文。") == ["paren-stack"] && nrules.call("補足 (ここで終わる。続く) 本文。") == ["paren-stack"]
check "E12 two asides of 8 chars", nrules.call("前（#{p8}）中（#{p8}）後。") == ["paren-stack"]
check "E12 asides of 7 chars do not fire", nrules.call("前（#{p8[0, 7]}）中（#{p8[0, 7]}）後。").empty?
check "E12 asides 60 chars apart fire, 61 do not", nrules.call("前（#{p8}）#{'中' * 60}（#{p8}）後。") == ["paren-stack"] &&
                                                     nrules.call("前（#{p8}）#{'中' * 61}（#{p8}）後。").empty?
check "E12 asides split by a period do not fire", nrules.call("前（#{p8}）。後（#{p8}）。").empty?
check "E13 nested parentheses", nrules.call("（説明（123））。") == ["paren-stack"] && nrules.call("（説明（12））。").empty?
check "paren-stack has no upper limit on the aside", nrules.call("前（#{'あ' * 100}。#{'い' * 100}）後。") == ["paren-stack"] &&
                                                       nrules.call("前（#{'あ' * 100}）中（#{'い' * 100}）後。") == ["paren-stack"]
check "nested parentheses right after the opening", nrules.call("前（（補足））後。") == ["paren-stack"] && nrules.call("前((補足))後。") == ["paren-stack"]
check "a numeric paren is part of the outer aside", nrules.call("（説明（12）その後。終わり）") == ["paren-stack"] &&
                                                     nrules.call("前（説明説明（12）説明）中（#{p8}）後。") == ["paren-stack"] &&
                                                     nrules.call("前（説明（12）いう）中（#{p8}）後。") == ["paren-stack"] &&
                                                     nrules.call("前（説明（12）い）中（#{p8}）後。").empty?
check "numeric parens alone do not fire", nrules.call("（説明（12））。").empty? && nrules.call("（（12））。").empty? && nrules.call("値（1）と（23）。").empty?
check "a short aside with a numeric paren stays short", nrules.call("前（説明（1））中（#{p8}）後。").empty?
check "unclosed nested parentheses fire", nrules.call("（a（12") == ["paren-stack"] && nrules.call("（a（b") == ["paren-stack"]
check "a stray closing paren is ignored", nrules.call("a）（#{p8}）b）（#{p8}）").include?("paren-stack") && nrules.call("a）b（c）。").empty?
# 数字の括弧を同じ長さの字に置き換えると、走査の判定は、上限も数字の例外も無い正規表現の判定と同じになる。無作為の行で突き合わせる。
oracle = /[(（](?=[^()（）]*。)(?>[^()（）]*)[)）]|[(（](?>[^()（）]{8,})[)）][^。]{0,60}?[(（](?>[^()（）]{8,})[)）]|[(（](?>[^()（）]*)[(（]/
alphabet = %w[（ ） ( ) 。 1 2] + (%w[あ い う] * 6) + [" "]
rng = Random.new(925)
mismatch = (1..4000).map { (0...rng.rand(0..90)).map { alphabet[rng.rand(alphabet.size)] }.join }.find do |line|
  expected = oracle.match?(line.gsub(/[(（]\d{1,2}[)）]/) { |m| "x" * m.size })
  nrules.call(line).include?("paren-stack") != expected
end
check "paren-stack agrees with the reference regex on random lines (#{mismatch.inspect})", mismatch.nil?
check "paren-stack is one note per line", notes.call("（a。b）（c。d）（e（f））").size == 1
check "paren-stack reports the line", notes.call("本文。\n補足（a。b）。").first.line == 2
check "paren-stack snippet is at the first hit", notes.call("（あ。い）" + "う" * 80 + "（え（お））").first.snippet.include?("（あ。い）")
# verb-repeat は入力全体で数える。
check "E14 two uses do not fire", nrules.call("値を足す。さらに足す。").empty?
check "E15 three uses in a short text fire once", nrules.call("値を足す。さらに足す。もう一度足す。") == ["verb-repeat"]
check "E15 message names the verb and the count", notes.call("値を足す。さらに足す。もう一度足す。").first.message.include?("「足す」が 3 回")
v3 = "足す。足す。足す。"
check "E16 rate boundary: 2 per 1,000 chars fires", doc.call(v3 + "あ" * 1490 + "。").stats["chars"] == 1500 && nrules.call(v3 + "あ" * 1490 + "。") == ["verb-repeat"]
check "E16 rate boundary: just below does not fire", doc.call(v3 + "あ" * 1491 + "。").stats["chars"] == 1501 && nrules.call(v3 + "あ" * 1491 + "。").empty?
check "E16 rate is shown with one decimal", notes.call(v3 + "あ" * 1490 + "。").first.message.include?("1,000 字あたり 2.0 回")
check "E17 three uses on one line give one note on that line", notes.call("本文。\n足す足す足す。").map { |n| [n.rule, n.line] } == [["verb-repeat", 2]] &&
                                                                 notes.call("本文。\n足す足す足す。").first.message.include?("行は 2。")
check "verb-repeat snippet shows the first use", notes.call("あ" * 60 + "足す。足す。足す。").first.snippet.include?("足す")
check "lines are listed once and up to 5", notes.call((1..7).map { "足す。" }.join("\n")).first.message.include?("行は 1, 2, 3, 4, 5。") &&
                                           notes.call("足す。足す。\n足す。").first.message.include?("行は 1, 2。")
check "E18 headings are not counted", nrules.call("## 足す足す足す\n").empty?
check "each verb is counted", %w[確かめた。確かめて。確かめる。 外した。外す。外さない。 当てる。当てた。当てて。 そろえる。揃えた。そろわない。].all? { |t| nrules.call(t) == ["verb-repeat"] }
check "one note per verb", nrules.call("足す。足す。足す。外す。外す。外す。") == %w[verb-repeat verb-repeat]
# 除く複合語は、それぞれ 3 回ずつ置く (1 回ずつだと、除外を外しても閾値に届かない)。
check "compounds are not counted", %w[補足 不足 満足 充足].all? { |w| nrules.call("#{w}する。#{w}した。#{w}して。").empty? } &&
                                   nrules.call("除外する。意外な。除外した。除外して。").empty? &&
                                   %w[割り当て 割当て].all? { |w| nrules.call("#{w}る。#{w}た。#{w}て。").empty? }
# 文に当てる規則。
check "E19 確かめ as a noun", nrules.call("確かめ直しを記録。") == ["verb-noun"] && nrules.call("確かめの結果。") == ["verb-noun"] && nrules.call("確かめます。").empty?
check "E20 three の in a chain", nrules.call("仕様の変更の理由の説明。") == ["no-chain"] && nrules.call("仕様の変更の理由。").empty?
check "no-chain with ascii words", nrules.call("main の squash の commit の上。") == ["no-chain"]
check "no-chain does not cross a sentence", nrules.call("仕様の変更。理由の説明の文。").empty?
check "no-chain snippet is the phrase", notes.call("これは仕様の変更の理由の説明です。").first.snippet == "仕様の変更の理由の説明"
check "E21 split compounds", nrules.call("merge の前の検査。") == ["split-compound"] && nrules.call("対象の外。") == ["split-compound"] && nrules.call("PR の後の作業。") == ["split-compound"]
check "E22 exclusions of split-compound", nrules.call("その前の検査。").empty? && nrules.call("対象の外国。").empty? && nrules.call("範囲の外側。").empty? && nrules.call("この後の作業。").empty?
check "E23 katachi", nrules.call("実行する形にした。") == ["katachi"] && nrules.call("止まらない形です。") == ["katachi"] && nrules.call("受ける形。").empty? && nrules.call("同じ形の行。").empty?
check "E24 coined-term boundaries", notes.call("写しを使う。書き写しを使う。引き写しを使う。転写しを使う。真偽の値。虚偽の値。").map(&:rule) == ["coined-term"]
check "coined terms", %w[検査の口を使う。 時間の窓に入る。 完了の印を付ける。 裏で動かす。 偽の値を渡す。 在否を見る。].all? { |t| nrules.call(t) == ["coined-term"] }
check "coined-term needs a particle after 口 窓 印", nrules.call("連絡の窓口を見る。").empty? && nrules.call("全体の印象が良い。").empty?
check "coined-term message names the word", notes.call("写しを使う。").first.message.include?("「写し」") && notes.call("写しを使う。").first.message.include?("コピー")
check "coined-term reports the first word in the sentence", notes.call("裏で写しを作る。").first.message.include?("「裏で」")
check "E25 aru-iru", nrules.call("在る。居ない。在り方。存在する。芝居。") == %w[aru-iru aru-iru]
check "same rule in one sentence is one note", notes.call("写しと写しを使う。").size == 1 && notes.call("仕様の変更の理由の説明と表の列の幅の値。").size == 1
check "sentence notes report the line", notes.call("本文。\n\n写しを使う。").first.line == 3
check "notes are sorted by line", nrules.call("写しを使う。\n仕様の変更の理由の説明。") == %w[coined-term no-chain] &&
                                  notes.call("写しを使う。\n足す。足す。足す。").map { |n| [n.line, n.rule] } == [[1, "coined-term"], [2, "verb-repeat"]]
# long-title は --title-line のときだけ、1 行目に当てる。
t50 = "あ" * 30 + "、" + "い" * 19
check "E26 a 50-char title with a comma", nrules.call(t50, title_line: true) == ["long-title"] && notes.call(t50, title_line: true).first.message.include?("50 字")
check "E26 a 49-char title does not fire", nrules.call(t50[0, 49], title_line: true).empty?
check "E26 a title without a comma does not fire", nrules.call("あ" * 50, title_line: true).empty?
check "E26 spaces are not counted", nrules.call(t50[0, 49] + " " * 5, title_line: true).empty?
check "without --title-line there is no long-title", nrules.call(t50).empty?
check "E27 only the first line is the title", nrules.call("短い題名\n\n" + t50, title_line: true).empty?
check "E27 a blank first line is not lifted", nrules.call("\n" + t50, title_line: true).empty?
check "E27 heading, table and fence first lines are not titles", ["# " + t50, "| " + t50 + " |", "```\n" + t50 + "\n```"].all? { |t| nrules.call(t, title_line: true).empty? }

# --- CLI
cli = ->(args, stdin = "", env = {}) { Open3.capture3(env, "ruby", src, *args, stdin_data: stdin) }

o, e, s = cli.call(["--stdin"], "- **判断**: 中身 — 続き。\n")
check "cli stdin exit 0 with findings", s.exitstatus == 0 && e.empty?
check "cli text has one line per finding and a summary", o.lines.size == 3 && o.lines.last == "ja-style-check: 2 finding(s) in 1 input(s)\n"
check "cli text format", o.lines.first.start_with?("-:1: [bold-label] ") && o.lines.first.include?(" | ")
o, e, s = cli.call(["--stdin"], "問題ない文。\n")
check "cli exit 0 without findings", s.exitstatus == 0 && o == "ja-style-check: 0 finding(s) in 1 input(s)\n"

o, e, s = cli.call(["--json", "--stdin"], "a — b。")
j = JSON.parse(o)
check "json top level", s.exitstatus == 0 && j["tool"] == "personal-ja-style-check" && j["version"] == JaStyleCheck::VERSION && j["inputs"].size == 1
check "json input name and finding keys", j["inputs"][0]["name"] == "-" && j["inputs"][0]["findings"][0].keys.sort == %w[line message rule severity snippet]
check "json stats", j["inputs"][0]["stats"]["sentences"] == 1
o2, _e2, _s2 = cli.call(["--json", "--stdin"], "問題ない。\n安全側に倒す。\n- **判断**: 中身\n")
fs = JSON.parse(o2)["inputs"][0]["findings"]
check "json finding values", fs.map { |f| f.values_at("rule", "line", "severity", "snippet") } == [["idiom", 2, "info", "安全側に倒す。"], ["bold-label", 3, "warn", "- **判断**: 中身"]]
check "json finding message", fs[1]["message"].include?("太字の見出し")
check "json is one line", o.lines.size == 1
check "json keeps non-ascii", o.include?("ダッシュ")
check "json version is 2", JaStyleCheck::VERSION == "2"

# 参考の行と件数の行 (#925)。最後の行は finding の件数の行のまま。
o, e, s = cli.call(["--stdin"], "写しを使う — 続き。\n")
check "E04 text puts findings first, then notes, then the note count, then the finding count",
      s.exitstatus == 0 && o.lines.size == 4 && o.lines[0].start_with?("-:1: [em-dash] ") &&
      o.lines[1].start_with?("-:1: [coined-term] (参考) ") && o.lines[1].include?(" | ") &&
      o.lines[2] == "ja-style-check: 1 note(s) (参考。finding の件数に数えない)\n" &&
      o.lines[3] == "ja-style-check: 1 finding(s) in 1 input(s)\n"
o, = cli.call(["--stdin"], "写しを使う。\n")
check "notes alone keep 0 findings on the last line", o.lines.last == "ja-style-check: 0 finding(s) in 1 input(s)\n" && o.lines.size == 3
j = JSON.parse(cli.call(["--json", "--stdin"], "問題ない文。")[0])
check "json notes is always present", j["inputs"][0]["notes"] == []
j = JSON.parse(cli.call(["--json", "--stdin"], "写しを使う。")[0])
ns = j["inputs"][0]["notes"]
check "E30 json notes only", j["version"] == "2" && j["inputs"][0]["findings"] == [] && ns.size == 1 &&
                            ns[0].keys.sort == %w[line message rule severity snippet] && ns[0].values_at("rule", "line", "severity") == ["coined-term", 1, "note"]
fn = File.join(tmp, "note.md")
File.write(fn, "写しを使う。\n足す。足す。\n")
ff = File.join(tmp, "find.md")
File.write(ff, "a — b。\n足す。\n")
o, = cli.call([fn, ff])
check "E05 counts per input and in total", o.lines.last == "ja-style-check: 1 finding(s) in 2 input(s)\n" &&
                                           o.lines[-2] == "ja-style-check: 1 note(s) (参考。finding の件数に数えない)\n" &&
                                           o.lines.first.start_with?("#{fn}:1: [coined-term] (参考) ") && !o.include?("[verb-repeat]")
t50 = "あ" * 30 + "、" + "い" * 19
o, e, s = cli.call(["--title-line", "--stdin"], t50 + "\n\n本文。\n")
check "cli --title-line", s.exitstatus == 0 && o.lines.first.start_with?("-:1: [long-title] (参考) ")
check "cli without --title-line", !cli.call(["--stdin"], t50 + "\n\n本文。\n")[0].include?("[long-title]")
ft = File.join(tmp, "title.md")
File.write(ft, t50 + "\n")
o, = cli.call(["--title-line", ft, fn])
check "cli --title-line looks at the first line of each input", o.include?("#{ft}:1: [long-title]") && !o.include?("#{fn}:1: [long-title]")
check "cli --title-line with --json", JSON.parse(cli.call(["--json", "--title-line", ft])[0])["inputs"][0]["notes"].map { |n| n["rule"] } == ["long-title"]
check "usage names --title-line", cli.call([])[1].include?("[--title-line]")

f1 = File.join(tmp, "a.md")
File.write(f1, "a — b。\n")
f2 = File.join(tmp, "b.md")
File.write(f2, "良い文。\n")
o, e, s = cli.call(["--json", f1, f2])
j = JSON.parse(o)
check "multiple files", s.exitstatus == 0 && j["inputs"].map { |i| i["name"] } == [f1, f2]
check "findings per file", j["inputs"][0]["findings"].size == 1 && j["inputs"][1]["findings"].empty?
check "text output names the file", cli.call([f1])[0].start_with?("#{f1}:1: [em-dash]")
check "option order does not matter", cli.call([f1, "--json"])[2].exitstatus == 0 && JSON.parse(cli.call([f1, "--json"])[0])["inputs"].size == 1

check "no args is usage (2)", cli.call([])[2].exitstatus == 2
check "usage text", cli.call([])[1].start_with?("usage: personal-ja-style-check")
check "stdin plus file is usage (2)", cli.call(["--stdin", f1])[2].exitstatus == 2
r = cli.call(["--foo", f1])
check "unknown option is usage (2)", r[2].exitstatus == 2 && r[1].start_with?("usage:")
r = cli.call(["-"])
check "bare dash is usage (2)", r[2].exitstatus == 2 && r[1].start_with?("usage:")
check "usage prints nothing on stdout", cli.call([])[0].empty?

o, e, s = cli.call([File.join(tmp, "none.md")])
check "missing file (2)", s.exitstatus == 2 && e.start_with?("ja-style-check: error:") && o.empty?
o, e, s = cli.call([tmp])
check "directory (2)", s.exitstatus == 2 && e.start_with?("ja-style-check: error:")
big = File.join(tmp, "big.md")
File.write(big, "a" * (max_bytes + 1))
check "over the size limit (2)", cli.call([big])[2].exitstatus == 2
edge = File.join(tmp, "max.md")
File.write(edge, "a" * max_bytes)
check "exactly the size limit is ok", cli.call([edge])[2].exitstatus == 0
check "stdin over the size limit (2)", cli.call(["--stdin"], "a" * (max_bytes + 1))[2].exitstatus == 2
check "one bad file stops the run (2)", cli.call([f1, File.join(tmp, "none.md")])[2].exitstatus == 2

bad = File.join(tmp, "bad.md")
File.binwrite(bad, "a \xff b — c。\n".b)
o, e, s = cli.call(["--json", bad])
j = JSON.parse(o)
check "invalid utf-8 is scrubbed and flagged", s.exitstatus == 0 && j["inputs"][0]["stats"]["scrubbed"] == true
check "invalid utf-8 still checks", j["inputs"][0]["findings"].map { |f| f["rule"] } == ["em-dash"]
check "valid utf-8 is not flagged", JSON.parse(cli.call(["--json", f1])[0])["inputs"][0]["stats"]["scrubbed"] == false

o, e, s = cli.call(["--stdin"], "a — b。", { "LC_ALL" => "C", "LANG" => "C" })
check "C locale works", s.exitstatus == 0 && o.include?("[em-dash]")
ja = File.join(tmp, "試験.md")
File.write(ja, "a — b。\n")
o, e, s = cli.call([ja], "", { "LC_ALL" => "C", "LANG" => "C" })
check "C locale with a non-ascii file name (text)", s.exitstatus == 0 && o.start_with?("#{ja}:1: [em-dash]")
o, e, s = cli.call(["--json", ja], "", { "LC_ALL" => "C", "LANG" => "C" })
check "C locale with a non-ascii file name (json)", s.exitstatus == 0 && JSON.parse(o)["inputs"][0]["name"] == ja
o, e, s = cli.call([File.join(tmp, "無い.md")], "", { "LC_ALL" => "C", "LANG" => "C" })
check "C locale error message for a non-ascii file name", s.exitstatus == 2 && e.start_with?("ja-style-check: error:")
o, e, s = cli.call(["\xff.md".b])
check "invalid utf-8 argv does not crash", s.exitstatus == 2 && e.start_with?("ja-style-check: error:")
o, e, s = cli.call(["-\xff".b])
check "invalid utf-8 option is usage (2)", s.exitstatus == 2 && e.start_with?("usage:")
check "display_name keeps valid utf-8", JaStyleCheck.display_name("試験.md") == "試験.md"
check "display_name replaces invalid bytes", JaStyleCheck.display_name("\xff.md".b.force_encoding(Encoding::UTF_8)) == "�.md"

exit(@failed.zero? ? 0 : 1)
RUBY

# 何も書かない: 入力の directory の中身 (mode と hash) が実行の前後で変わらない。
mkdir "$tmp/in"
printf 'a — b。\n- **x**: y\n' > "$tmp/in/t.md"
before=$(tree_snapshot "$tmp/in")
ruby "$src" "$tmp/in/t.md" > /dev/null
ruby "$src" --json "$tmp/in/t.md" > /dev/null
after=$(tree_snapshot "$tmp/in")
[ "$before" = "$after" ] || fail "script changed the input directory"

echo "ok: ja-style-check-test"
