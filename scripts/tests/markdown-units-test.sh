#!/bin/sh
# scripts/tests/lib/markdown_units.rb の self-test (#676)。wiring の test が文書を単位に分けるときの読み方と、受ける整形の
# 範囲 (helper の冒頭の契約) を固定する。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ruby -r"$script_dir/lib/check_helper" -r"$script_dir/lib/markdown_units" - <<'RUBY'
MU = MarkdownUnits

DOC = <<'MD'
# 題

前書き。

###  2. 手順 (括弧つき)
本文の段落。`one
  two` を使う。次の文。

```sh
## fence の中の見出しの形
body=x
"$check" \
    --body-file "$body"
```

  ```sh
  gh  pr comment
  ```

- 項目 A: 一。
  続きの行。
- 項目 B: 二。

項目の外の段落。
#### 2.1 小見出し
小見出しの本文。
### 3. 次の手順
次の本文。
MD

step2 = MU.section(DOC, "### 2. 手順 (括弧つき)")

# ---- 見出しと節
check "a heading is matched ignoring the spaces after the marks", !step2.nil? && step2.include?("本文の段落")
check "a section runs to the next heading of the same or a higher level", step2.include?("小見出しの本文") && !step2.include?("次の本文")
check "a deeper heading does not end the section", step2.include?("#### 2.1 小見出し")
check "a missing heading gives nil", MU.section(DOC, "### 9. 無い").nil?
check "the level is part of the heading", MU.section(DOC, "## 2. 手順 (括弧つき)").nil?
check "a heading-shaped line inside a fence is not a heading", MU.section("```\n## H\nin\n```\n## H\nreal\n", "## H") == "real\n"
check "a heading-shaped line inside a fence does not end a section", MU.section("## H\na\n```\n# X\n```\nb\n# Y\nc\n", "## H") == "a\n```\n# X\n```\nb\n"
check "a line without a space after the marks is not a heading", MU.section("#!/bin/sh\n## H\nx\n", "#!/bin/sh").nil?

# ---- fence の block
blocks = MU.blocks(step2)
check "blocks are cut fence by fence with their info strings", blocks.map(&:first) == %w[sh sh]
check "blocks keep their text as written", blocks[0][1].include?("\"$check\" \\\n")
sh = MU.sh_blocks(step2)
check "a line continuation in an sh block is joined", sh.size == 2 && sh[0].match?(/"\$check"\s+--body-file\s+"\$body"/) && !sh[0].include?("\\")
check "only sh blocks are returned by sh_blocks", MU.sh_blocks("```text\na \\\nb\n```\n``` sh \nc \\\n  d\n```\n") == ["c  d\n"]
check "a block does not run past its closing fence", !blocks[0][1].include?("gh") && blocks[1][1].match?(/\A\s*gh\s+pr\s+comment\s*\z/)
check "an indented fence is a fence", blocks[1][1].include?("gh")
check "an unclosed fence is not a block", MU.blocks("```sh\na\n") == []
check "a fence without an info string has an empty one", MU.blocks("```\na\n```\n") == [["", "a\n"]]
check "the spaces around an info string are dropped", MU.blocks("``` sh  \na\n```\n") == [["sh", "a\n"]]
check "dedent strips the fence indentation from the lines of a block", MU.blocks("  ```sh\n  a\n    b\n  ```\n", dedent: true) == [["sh", "a\n  b\n"]] && MU.blocks("  ```sh\n  a\n  ```\n") == [["sh", "  a\n"]]
check "sh_join joins a line continuation like sh_blocks", MU.sh_join("a \\\n   b\n") == "a  b\n" && MU.sh_blocks("```sh\na \\\n   b\n```\n") == [MU.sh_join("a \\\n   b\n")]

# ---- fence の外の単位
items = MU.items(step2)
check "items are the dash lines with their indented continuations", items.size == 2 && items[0].include?("続きの行") && !items[1].include?("項目の外")
check "the lines of a fence are not items", MU.items("```\n- in a fence\n```\n- real\n") == ["- real\n"]
check "an item may have more than one space after the dash", MU.items("-  two spaces\n-\ttab\n-none\n") == ["-  two spaces\n", "-\ttab\n"]
lists = MU.lists("- a\n  a2\n- b\n\ntext\n- c\nplain\n- d\n")
check "lists are runs of items ended by a blank or a plain line", lists == [["- a\n  a2\n", "- b\n"], ["- c\n"], ["- d\n"]]
check "the first list of the section is the two items", MU.lists(step2).first.size == 2
paras = MU.paragraphs(step2)
check "paragraphs are split at blank lines and at fences", paras.any? { |para| para.start_with?("本文の段落") && !para.include?("項目") } &&
                                                           paras.none? { |para| para.include?("body=x") }
sentences = MU.sentences(step2)
check "sentences are split at the full stop with the spaces removed", sentences.include?("次の文") && sentences.include?("-項目B:二")
check "the text of a fence is not in the sentences", sentences.none? { |s| s.include?("body=x") }
runs = MU.sentence_runs("A の条件。A の処理。B の条件。B の処理。A の条件 2。", "A の条件", 2)
check "sentence runs start at each sentence with the key and take the following sentences", runs == ["Aの条件。Aの処理。", "Aの条件2。"]
check "sentence runs are empty when no sentence has the key", MU.sentence_runs("a。b。", "c", 2) == []
check "a key ending with a full stop matches only the end of a sentence", MU.sentence_runs("x を書く。x を書くことはない。", "x を書く。", 1) == ["xを書く。"]
bl = MU.bullets("1. step\n   - a one\n     a two\n     - child\n     back to a\n   - b\n\n- c\n```\n- in fence\n```\n- d\nplain\n")
check "bullets split nested items and keep the parent continuation after a child", bl == ["   - a one\n     a two\n     back to a\n", "     - child\n", "   - b\n", "- c\n", "- d\n"]
check "bullets are closed by a line that is not deeper than the dash", MU.bullets("- x\nnext\n  more\n") == ["- x\n"]
check "a line as deep as a child dash goes to the parent, not to the child", MU.bullets("- p\n  - c\n  p2\n") == ["- p\n  p2\n", "  - c\n"]
check "plains are the parts of a paragraph before and between items", MU.plains("a。\n- b\nc\n\nd\n") == ["a。\n", "d\n"]
check "lead is the text of a section before its first sub-heading", MU.lead("# A\nintro\n```\n## in fence\n```\nmore\n## B\nb\n", "# A") == "intro\n```\n## in fence\n```\nmore\n"
check "lead of a missing heading is nil", MU.lead("# A\n", "# B").nil?
check "headings skip heading-shaped lines in a fence and strip the name", MU.headings("# T\n```\n## no\n```\n##  Two  \n") == [[1, "T"], [2, "Two"]]
check "rows are the table lines outside a fence", MU.rows("| a |\ntext\n```\n| no |\n```\n  | b |\n") == ["| a |\n", "  | b |\n"]
check "block_after gives the first block after the lead line", MU.block_after("`s` の中身:\n\n```json\n{}\n```\n```sh\nx\n```\n", "`s` の中身:") == ["json", "{}\n"]
check "block_after of a missing lead is nil", MU.block_after("```json\n{}\n```\n", "無い:").nil?
check "block_after does not cross text or a heading after the lead", MU.block_after("`s` の中身:\n## 別の例\n```json\n{}\n```\n", "`s` の中身:").nil? && MU.block_after("`s` の中身:\nこれは\n```json\n{}\n```\n", "`s` の中身:").nil?
check "sections split by position and keep duplicate names apart", MU.sections("## E\n### a\nx\n### a\ny\n## F\n### b\nz\n", 3) == [["a", "x\n"], ["a", "y\n"], ["b", "z\n"]]
check "a clause must end at a separator or the end", MU.clause?("A しない。", "A しない") && MU.clause?("A しない (注)", "A しない") && !MU.clause?("A しないことはない", "A しない")
check "bare drops nested annotations and keeps unmatched brackets", MU.bare("a (b (c) d) e (f") == "a  e (f" && MU.bare("x) y") == "x) y"
check "a code span may wrap across lines", MU.code_spans(step2) == ["onetwo"]
check "the backticks of a fence are not code spans", MU.code_spans("```sh\na `b` c\n```\n`d  e`\n") == ["de"]

# ---- 語の照合
check "containing compares without spaces", MU.containing(["a  b\n c", "x"], "a b c") == ["a  b\n c"]
check "missing lists the words that are absent", MU.missing("--marker-kind  pr\n", ["--marker-kind pr", "--title"]) == ["--title"]
check "squash removes every kind of space", MU.squash(" a\tb\n c ") == "abc"

# ---- 単位の全文と文の照合
check "norm keeps word boundaries", MU.norm(" 甲\t 乙\n 丙 ") == "甲 乙 丙"
steps = "導入。\n1. 親。\n   - 子。\n     続き。\n   親の続き。\n2. 次。\n本文。\n```\n3. 例。\n```\n末尾。"
check "numbered items include children and stop at plain lines",
      MU.items(steps, marker: MU::NUMBERED) == ["1. 親。\n   - 子。\n     続き。\n   親の続き。\n", "2. 次。\n"]
check "units split numbered items and children and resume the parent",
      MU.units_of(steps) == ["導入。", "1. 親。 親の続き。", "- 子。 続き。", "2. 次。 本文。", "末尾。"]
check "units split paragraphs and indented markers only with following whitespace",
      MU.units_of("a\nb\n\nc\n  * d\n  + e\n  10.\tf\n    11.g") == ["a b", "c", "* d", "+ e", "10. f 11.g"]
check "one exact unit among others passes", MU.exact_unit_error("節", %w[甲 乙], "乙").nil?
check "duplicate exact units fail", MU.exact_unit_error("節", %w[甲 甲], "甲").is_a?(String)
check "no candidates fail", MU.exact_unit_error("節", [], "甲").is_a?(String)
diff = MU.exact_unit_error("節", %w[甲丙 甲乙丙], "甲乙")
check "a prefix fails at the first extra character of the closest unit", diff && diff.include?("3 文字目") && diff.include?("甲乙丙")
wants = %w[甲。 乙。]
check "one unit can contain other sentences too", MU.unit_with_error("節", ["甲。 他。 乙。", "甲。"], wants).nil?
check "sentences in separate units fail", MU.unit_with_error("節", wants, wants).is_a?(String)
check "duplicate units with all sentences fail", MU.unit_with_error("節", ["甲。乙。", "乙。甲。"], wants).is_a?(String)
missing = MU.unit_with_error("節", ["他。", "甲。別の乙。"], wants)
check "only whole sentences count and only missing ones are reported", missing && missing.include?("乙。") && !missing.include?("甲。")

exit(@failed.zero? ? 0 : 1)
RUBY

echo "ok: markdown-units-test"
