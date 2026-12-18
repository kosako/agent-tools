# 採用した版の品質の要求を取る (personal-catalog-requirements)

今の directory の repo が [engineering-catalog](https://github.com/kosako/engineering-catalog) の CI の部品を呼んでいるとき、
採用した版の品質の要求の文書を local の directory に置く script です (#984)。
実体は `shared/scripts/personal-catalog-requirements.rb` で、配備先は `<tool home>/agent-tools/scripts/personal-catalog-requirements`。

AI を使わず、決まった規則だけで判定します。監査役や検証役が network を使えなくても同じ文書と比べられるように、先に文書を
取っておくための道具です。比べることはしません。

## 使い方

```text
personal-catalog-requirements --out <絶対 path の、まだ無い directory>
```

`--out` は、親の directory があり、repo の外を指す path にします。repo の作業ツリーと git の directory (linked worktree では共有の
`.git`) の中は使えません。もうある場所は、空の directory でも使いません。

## 採用した版の決め方

1. HEAD の commit の `.github/workflows/ci.yml` を読みます。作業ツリーの変更は読みません。
2. `jobs.<id>.steps[].uses` から、`kosako/engineering-catalog/actions/` の下を呼ぶものを集めます。owner と repo の名前は、GitHub と
   同じく大文字と小文字を区別しません。comment、job の段の `uses`、ほかの workflow の file は見ません。
3. どの呼び出しも `<部品>@<40 桁の小文字の SHA>` の形で、SHA がすべて同じことを確かめます。
4. engineering-catalog の tag の一覧を最後の page まで読み、SHA と同じ commit を指す `vX.Y.Z` の tag を探します。複数あれば、数で
   比べて一番新しい版を使います。

tag が指す commit は、GitHub の API の `repos/<repo>/tags` の `commit.sha` で読みます。注釈つき tag でも、たどった先の commit が返ります。
決められないときは、推測した版や最新の版に替えずに止めます。pin の後ろの comment と `.copier-answers.yml` の `_commit` は使いません。

`ci.yml` を workflow として読めないとき (構文の誤り、key の重なり、明示の tag、merge key、複数の文書、深い入れ子、形の崩れ) は、本文に
部品の名前があるかで分けます。名前があれば「比べられない」、無ければ「対象外」です。読めた所だけで版を決めると、別の呼び出しを
見落とすためです。

## 取る文書

採用した版の `docs/requirements/` の直下から、次を取ります。

- `README.md`。見送りを記録する file の形を読むために使います。
- 名前が `quality.` か `testing.` で始まる `.md`。

守りの要求 (`ci.` と `deps.`) は取りません。監査の結果は public な場所に載ることがあり、守りの抜けを公開することになるためです。

README が無い、要求が 1 つも無い、候補の名前が決まった形 (`quality.lint-format.md` のような小文字、数字、`-`) の外、通常の file でない、
大きさか数の上限を超える、のどれかなら、その file だけを飛ばさずに止めます。一部の要求だけで比べないためです。上限は、要求 32 件、
1 file 64 KiB、合計 512 KiB です。

中身は git の blob の hash が tree の値と同じことを確かめます。全部そろってから directory を 1 回で作るので、途中で失敗したときは
何も残りません。directory は自分だけが読める権限で作ります。

## 出力と exit

stdout は JSON 1 つです。同じものを、置いた directory の `manifest.json` にも書きます。

```json
{
  "schema_version": 1,
  "status": "ready",
  "reason": null,
  "catalog": { "repo": "kosako/engineering-catalog", "version": "v0.2.0", "commit": "<40 桁の SHA>" },
  "files": [ { "name": "README.md", "sha": "<blob の hash>", "size": 2812 } ]
}
```

| exit | `status` | 意味 |
| --- | --- | --- |
| 0 | `ready` | 文書を `--out` に置いた |
| 1 | `unavailable` | 部品を呼んでいるか、呼んでいる可能性があるが、比べられない。理由は `reason` |
| 2 | なし | 引数や `--out` の誤り、repo を選ぶ git の環境変数の継承、HEAD を読めない、想定外の失敗。stdout は空で、理由は stderr |
| 3 | `not_applicable` | 部品を呼んでいない |

`reason` は決まった文言だけです。`catalog` は、版が決まるまでに止まったときは `null`、版が決まった後に文書を取れなかったときは
版と commit を持ちます。

`reason` は守りの抜け (例: pin が SHA でない) を表すことがあるので、public な場所に写しません。

## GitHub の読み方

`gh api` の GET だけを、shell を通さずに `github.com` へ送ります。env の `GH_REPO` は渡しません。1 回の実行で、呼び出しは 60 回、時間は
120 秒、応答は 1 つ 8 MiB までです。超えた gh は process group ごと止め、exit 1 にします。
