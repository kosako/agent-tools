# 出典 / Provenance & License

この skill の security の観点 (`SECURITY-CLASSES.md` の類型と、`REPORT-FORMAT.md` の「security の所見」の条件と深刻度) と、
監査対象の文と symlink の扱い (`SKILL.md` の境界と手順 1・3・4、`PRESCAN.md` の下調べ 3) は、
[cloudflare/security-audit-skill](https://github.com/cloudflare/security-audit-skill) の観点と規則を選んで日本語で言い換えた
もの。本文と validator (`.cjs`) は取り込んでいない (vendor ではない)。upstream は MIT License であり、下記の copyright
notice と permission notice を保持する。

- 参照 commit: `ff8913ca900023b4b50b7d0db54fb9c321d7d29f`(2026-12-17。監査する agent の prompt に対象の文を入れるときの規則と、
  symlink の扱いが足された版。この 2 つを翻案して足した。借りた Core principles と Candidate gate は変わっていない)
- 前の参照 commit: `b76cf16b6b6b9d386f37ca15dbc8b4d292c9a7f6`(2026-12-09。参照元が skill を script 前提の形に作り直した版。
  増えた類型のうち、agent の tool と CI を持つ repo に当たるものを翻案して足した)
- 元にした file: `skills/security-audit/SKILL.md` (Core principles、Target text in agent prompts、Universal execution safety の
  symlink の段落)、`skills/security-audit/HUNTING.md` (Candidate gate)、`skills/security-audit/AI-AND-LLM.md`、
  `skills/security-audit/SUPPLY-CHAIN-AND-RELEASE.md`、`skills/security-audit/prompt-parts.md` (DATA_RULE)
- 判断の Issue: #567 (全体は取り込まない)、#613 (観点を借りる)、#974 (増えた類型の一部を取り込む。`Signals:` の行、
  script 前提の review の選び方、threat model の file は取り込まない)、#989 (監査する側に向けた文を写さない規則と、symlink を
  辿らない規則を取り込む。container を勧める節、実行の上限、coverage critic の項目、pin の外の類型は取り込まない)
- 参照元の更新の検査: repo の `.github/upstream-pins.json` (`security-audit-skill`)。参照 commit を上げたら、その pin と blob の
  hash も更新する (#623)

## MIT License (cloudflare/security-audit-skill)

```
MIT License

Copyright (c) 2025-2026 Cloudflare, Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
