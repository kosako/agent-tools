# Vendored policies — provenance & license

このディレクトリの policy 文書は第三者リポジトリから **import(一回限りの fetch)して vendor** したもの。
配備(sync)はオフラインで行い、実行時に外部取得はしない。更新は import を再実行し、injection gate +
human review を通したうえで commit pin を更新する。pin を上げたら、repo の `.github/upstream-pins.json` の pin と blob の
hash も同じ commit のものにする (参照元の更新は sweep が `personal-upstream-pin-check` で見る。`docs/upstream-pin-check.md`)。

出典・取得方法・license は共通 (下記)。pin はファイルごとに表の列に書く (#619 から。それまでは全ファイル共通の pin)。
各ファイルの追加経緯は記載 Issue 参照。

| ファイル | 取得元 (`nrslib/takt` 配下) | pin commit | 追加 Issue |
|---|---|---|---|
| `ai-antipattern.md` | `builtins/ja/facets/policies/ai-antipattern.md` (機械検査の印を説明で置き換えた写し。下記) | `26c5bec91ca4e1dc576776de8021c8052c7c87bc` | #93、#971 |
| `coding.md` | `builtins/ja/facets/policies/coding.md` | `26c5bec91ca4e1dc576776de8021c8052c7c87bc` | #97 |
| `review.md` | `builtins/ja/facets/policies/review.md` (include を展開した写し。下記) | `26c5bec91ca4e1dc576776de8021c8052c7c87bc` | #97 |
| `existing-system-respect.md` | `builtins/ja/facets/policies/existing-system-respect.md` | `26c5bec91ca4e1dc576776de8021c8052c7c87bc` | #97 |
| `design-planning.md` | `builtins/ja/facets/policies/design-planning.md` | `26c5bec91ca4e1dc576776de8021c8052c7c87bc` | #97 |

pin の commit の日付: `b71586640f5a…` は 2026-06-14、`7247bb81296569…` は 2026-11-01、`2726b3cc4a22…` は 2026-11-13、`b3990700bc5f…` は 2026-12-06、`26c5bec91ca4…` は 2026-12-12。

共通:

- 取得方法: GitHub Contents API(`?ref=<pin>`、verbatim、本文は無改変)。`review.md` は include を展開した写し、
  `ai-antipattern.md` は機械検査の印を説明で置き換えた写し (どちらも下記)
- license: MIT(下記。`7247bb8` と `2726b3c` と `b399070` と `26c5bec` の LICENSE も同一であることを確認した)
- 取得日: 初回は 5 本とも 2026-06-19。#619 で `review.md` 以外の 4 本を、#622 で `review.md` を 2026-11-02 に取り直した。
  #669 で `review.md` を 2026-11-14 に `2726b3c` で取り直した (partial の 2 file が変わったため)。ほかの 4 本は、`2726b3c` でも blob の hash が
  `7247bb8` と同じことを確かめて pin だけを進めた (本文は取り直していない)。
  #832 で `review.md` を 2026-12-06 に `b399070` で取り直した (partial の 2 file が変わり、`applicable-inputs.md` の本文が
  `partials/knowledge/applicable-inputs.md` に移ったため)。`coding.md`・`existing-system-respect.md`・`design-planning.md` は、
  `b399070` でも blob の hash が同じことを確かめて pin だけを進めた。`ai-antipattern.md` は取り込んでいない (下記)。
  #971 で `ai-antipattern.md` を 2026-12-13 に `26c5bec` で作り直した (機械検査の印の節の本文が check の定義に移ったため)。
  ほかの 4 本と `review.md` の展開の元の 7 file は、`26c5bec` でも blob の hash が同じことを確かめて pin だけを進めた。
- import review: 静的 injection スキャン clean(絶対パス/URL/PII/injection 文言なし)を確認 (#619・#622・#669・#832・#971 の取り直しでも clean)。
  manifest の `review.human_review: not_needed`(medium finding が出たら register が `human_review_required` へ倒す方式。approved にしない理由は asset.yml 参照)。

### `review.md` は include を展開した写し (#622)

`7247bb8` から、`builtins/ja/facets/policies/review.md` は本文を持たず、`{{include:policies/review-common}}` の 1 行だけになった。
本文は partial に移り、partial がさらに partial を include する。この dir の他の file と同じく本文の文言は変えずに、
include の token だけを partial の本文で置き換えた写しを置く (takt の facet-includes と同じ規則。展開は
`scripts/expand-vendored-policy.sh`、規則の test は `scripts/tests/expand-vendored-policy-test.sh`)。

展開の元にした file (どれも `nrslib/takt` の `b399070`。#832。#971 で `26c5bec` でも同じ blob と確かめた) と sha256:

| file | sha256 |
|---|---|
| `builtins/ja/facets/policies/review.md` | `e9c0764d3e62b6c8b41d3ca4cd8f99c59e5ae0c17d5f2ce14da8d48f082878ef` |
| `builtins/ja/facets/partials/policies/review-common.md` | `bc615451fe92eeae9a06b0e2851aa79a98ff114236a2d2945ae749f99a3995c1` |
| `builtins/ja/facets/partials/policies/applicable-inputs.md` | `1de80e78c709ad877f3f6a4ed63ec0cde1f929baf7f0d8623b5959a366196db8` |
| `builtins/ja/facets/partials/knowledge/applicable-inputs.md` | `629b6d0ebad5a03fde020549b8724a4157301f575142a0e757d02cf10a344755` |
| `builtins/ja/facets/partials/policies/evidence-based-judgment.md` | `4c61d3655fa13eee35dc0ae3f0542cc341f98a9fa4255d7fbf03d05b48bd05c0` |
| `builtins/ja/facets/partials/policies/finding-validity.md` | `8047898544e516892c55766e921c63b38edfff9bcfc2a2922ad9986d4a85b3be` |
| `builtins/ja/facets/partials/policies/reviewer-evidence.md` | `f07e8d86b7062c85cd5412fd75dfb1788e05844642a4e2c4a82daff50c4b4ff7` |

作り直しと照合の手順: 上の file を Contents API (`?ref=<pin>`) で一時 dir に同じ相対 path で取得し、sha256 が上の表と
合うことを確かめてから、`scripts/expand-vendored-policy.sh --root <一時 dir> --facets-root builtins/ja/facets
--entry builtins/ja/facets/policies/review.md --check <この dir の review.md>` を実行する (exit 0 で一致)。pin を
上げるときは、新しい pin で include の先を取り直し、`--check` を外して出力を置き、この表を更新する。

### `ai-antipattern.md` は機械検査の印を説明で置き換えた写し (#971)

`b399070` から、`builtins/ja/facets/policies/ai-antipattern.md` に takt の機械検査の印
(`{{machine_check:ai-antipattern/redundant-optional-call}}`) が入り、`26c5bec` で「冗長な条件分岐パターン検出」の節の本文が
check の定義の側 (`builtins/checks/ai-antipattern/redundant-optional-call/`) の説明に移った。本文には印の 1 行だけが残る。
移すときに中身も変わり、前の版の OK の例 (引数に `undefined` を明示して渡す) は、引数の省略を保つ例に直った。

この dir の写しは、印の行を、check の定義 (`check.yaml`) の `guidance.ja` が指す説明 (common、続いて言語ごとの説明を出現順に、
同じ file は 1 回) の本文で置き換えたもの。本文の文言は変えていない。takt は説明を印の位置ではなく、作業 agent の instruction の
別の場所に渡し、言語の説明は差分に含まれる言語の分だけ渡す。印の位置にすべての言語の説明を置くのは、この repo の選択
(#971)。置き換えは `scripts/expand-vendored-policy.sh` の `--checks-root`、規則の test は
`scripts/tests/expand-vendored-policy-test.sh` (規則と期待値の表は #971)。

置き換えの元にした file (どれも `nrslib/takt` の `26c5bec`) と sha256:

| file | sha256 |
|---|---|
| `builtins/ja/facets/policies/ai-antipattern.md` | `adc855256f619882d31388e4a337cd71d4abbe7c36bee013be6ff1c839642710` |
| `builtins/checks/ai-antipattern/redundant-optional-call/check.yaml` | `ab78615f83fb4fd7957402ff858976c5fcb8ea8f4af1b87a7b0c72db1ec71caf` |
| `builtins/checks/ai-antipattern/redundant-optional-call/guidance/ja/common.md` | `e796376cd5ad29d5f26e7a9f79cdea0897f6a961cb99a276441b43a667d0a7d1` |
| `builtins/checks/ai-antipattern/redundant-optional-call/guidance/ja/js-ts.md` | `22ff957c8a8069efb38ff34b4b080ea80e5b4d65c1b7de9e8ef66881527c7d80` |
| `builtins/checks/ai-antipattern/redundant-optional-call/guidance/ja/python.md` | `3bd0d5128634cc402d506777209006e6764c90940900604c52d7fbc58ac02f48` |

作り直しと照合の手順: 上の file を Contents API (`?ref=<pin>`) で一時 dir に同じ相対 path で取得し、sha256 が上の表と
合うことを確かめてから、`scripts/expand-vendored-policy.sh --root <一時 dir> --facets-root builtins/ja/facets
--checks-root builtins/checks --entry builtins/ja/facets/policies/ai-antipattern.md --check <この dir の ai-antipattern.md>`
を実行する (exit 0 で一致)。pin を上げるときは、新しい pin で check の定義と説明を取り直す。`--check` を外して出力を置き、
この表を更新する。check の定義が指す file が変わったら、repo の `.github/upstream-pins.json` の一覧も合わせる。

### MIT License (takt)

```
MIT License

Copyright (c) 2026 Masanobu Naruse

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
