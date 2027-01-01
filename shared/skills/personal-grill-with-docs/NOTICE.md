# 出典 / Provenance & License

この skill は [mattpocock/skills](https://github.com/mattpocock/skills) の
`grill-with-docs`(= `grilling` + `domain-modeling`)を土台に、日本語化・運用ルール整合・
repo ローカル方針で翻案した derivative work(書式 CONTEXT-FORMAT.md / ADR-FORMAT.md も
同 upstream 由来)。upstream は MIT License であり、下記の copyright notice と
permission notice を保持する。

- 参照 commit: `558baad362af1352fb24c7998d758ba15ed8d581`(2026-12-28)。同じコンテキストで広い語が 2 つの意味を持つときに、概念名を付けて区別する `domain-modeling` の規則に追随した。
- 前の参照 commit: `8497ce434abe59d36dc159ef47d46b4f84912c4f`(2026-12-12。`grilling` の終わる条件に、調べられる fact をすべて調べることを足した変更に追随。ほかの file は前の参照 commit から変わっていない)
- その前の参照 commit: `f72828b1963140a33111a18bb3c4c64ebac305bc`(2026-12-05。`grilling` の調査を待たずに質問を出す規則の削除、`domain-modeling` の用語集の定義の中の用語を太字にする規則と bounded context の注に追随)
- さらに前の参照 commit: `4ae2317ddb22b046e26455e4f9c9b3aaaf62212d`(2026-10-31。`grilling` の問い方と fact の調査に追随)
- それ以前の参照 commit(`grilling` v1.2.0 round-by-round frontier 追随時): `6654f6b60cd9d5be8b54c6fafe44346dabeb3b76`(2026-08-24)
- 未追随: `domain-modeling` の CONTEXT.md → GLOSSARY.md (と CONTEXT-MAP.md、CONTEXT-FORMAT.md) の改名。利用者の repo に既にある CONTEXT.md と用語集が割れないよう、名前を維持する (#619)
- 未追随: `domain-modeling` の ADR の書式の変更 (任意の節の Status を外し、決定が変わったら古い ADR を消す)。追随すると、この skill が利用者の repo の file を消すことになり、書き込みの範囲 (作るか書き足すだけ) が広がるので、Status の節を残す (#833)
- 追随 Issue: #226、#619、#833、#894、#973、#1076
- 参照元の更新の検査: repo の `.github/upstream-pins.json` (`grill-with-docs`)。参照 commit を上げたら、その pin と blob の hash も更新する (#623)

## MIT License (mattpocock/skills)

```
MIT License

Copyright (c) 2026 Matt Pocock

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
