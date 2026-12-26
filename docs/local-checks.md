# 手元の検査の結果を PR に残す (personal-local-checks)

CI を走らせられない private の repo で、宣言した検査を手元で走らせ、結果を PR の head に commit status として残す script です
(#1061)。実体は `shared/scripts/personal-local-checks.rb` で、配備先は `<tool home>/agent-tools/scripts/personal-local-checks`。

対象は、Xcode の build のように、Linux の container で動く `personal-ci-runner` では走らない検査です。GitHub の macOS の runner は、
private の repo では有料の枠を使います。

宣言のある repo では、[`personal-merge-preflight`](merge-preflight.md) が、この結果を merge の条件に使います。

## 流れ

1. 宣言を `.github/repo-baseline.json` に書く PR を出します。宣言を足す PR と、宣言のある repo でこの file を変える PR は、人が
   merge します。何を手元で走らせれば merge してよいかを、agent が自分で決めないためです。
2. 宣言が base branch に入った後は、PR ごとに、base branch の先端を取り込んでから、head を checkout した作業ツリーで `run` を
   走らせます。head に commit を足したときと、base branch が進んだときは、取り込みからやり直します。
3. `personal-merge-preflight` が `verify` を呼びます。`required_checks` もある repo では、両方が success のときだけ通ります。先端を
   含まない head は通しません ([理由](merge-preflight.md#宣言のある-repo-で先端を含む-head-だけを通す理由))。

public の repo では使えません。宣言があると、`required_checks` が成功していても通らないので、公開に切り替える前に、宣言を
消して `required_checks` に移します。

Dependabot の PR では `run` が走らないので、人が merge します。

## 強度ラベル (偽らない)

結果は agent の自己申告で、強制する仕組みではありません。取り違えを防ぐためのもので、境界ではありません。

- 同じ資格情報を持つ agent は、検査を走らせずに同じ形の status を付けられます。走らせた検査の command も同じです。
- 検査の script の中身を、PR が書き換えることは防ぎません。別の AI の review で見ます。
- `.gitignore` に当たる file や、git が変更を見ない設定の file が検査に影響しても、分かりません。
- 検査は、作業ツリーを使って手元の machine で直接動きます。`personal-safe-run` は memory と時間の上限を付けるだけで、権限や network を
  制限しません。

## 宣言

base branch の先端にある `.github/repo-baseline.json` の `local_checks` です。PR の中の宣言は使いません。

```json
{
  "local_checks": [
    { "name": "unit", "command": ["scripts/check.sh", "unit"] },
    { "name": "ui", "command": ["scripts/check.sh", "ui"], "max_seconds": 3600, "max_footprint_mb": 8192 }
  ]
}
```

| key | 値 |
| --- | --- |
| `name` (必須) | `[a-z0-9][a-z0-9._-]*` の 40 字まで。重なりは不正 |
| `command` (必須) | 空でない文字列の 1〜32 個の配列。制御文字は不正。shell を通さず、repo の root で起動する |
| `max_seconds` | 時間の上限 (秒)。1〜86400 の整数で、既定は 1800 |
| `max_footprint_mb` | memory の上限 (MiB)。1〜1048576 の整数で、既定は 4096 |

検査は 1〜20 件です。知らない key、key の重なり、`null`、小数の上限は不正で、どちらの subcommand も exit 2 で止まります。
command が作る file は、`.gitignore` に入れておきます (`run` の 5 で止まるため)。

## 使い方

```text
usage: personal-local-checks run <PR番号> --repo owner/repo
       personal-local-checks verify --repo owner/repo --base-oid <40 桁> --head-oid <40 桁> [--file-oid <40 桁>]
```

### run (検査を走らせる)

PR の head を checkout した作業ツリーで起動します。順に、次を行います。

1. repo が自分の個人の private repo で、PR が open、作成者が自分、branch が同じ repo のもので、宣言があることを見ます。作成者を
   見るのは、ほかの人や bot の code を手元の machine で走らせないためです。Dependabot の PR も走らせません。
2. 作業ツリーの HEAD が PR の head と同じで、変更も未追跡の file も無いことを見ます。
3. `pending` を付けます。付けられなければ、検査を 1 つも走らせません。
4. 宣言の順に、同じ directory の `personal-safe-run` を通して全部走らせます。1 つ失敗しても、残りを走らせます。
5. 検査を 1 つ起動する直前と、終えた後に、2 を見直します。変わっていれば、残りを走らせずに止まります。
6. 1 と、head と宣言が変わっていないことを見直してから、全部成功なら `success`、1 つでも失敗なら `failure` を付けます。

| exit | 意味 |
| --- | --- |
| 0 | 全部成功して、結果を残した |
| 1 | 失敗した検査があり、結果を残した。時間と memory の上限で止まったものも、失敗に数える |
| 2 | 走らせられない、結果と読めない、結果を残せない。3 の後なら `pending` が残る |

command を起動できない、監視できない、後始末が終わらない、`personal-safe-run` の終わり方が report と合わない、中断された
(INT・TERM・HUP) ときは、失敗とせずに exit 2 です。
stdout には決まった形の行だけを出し、検査の出力は stderr に流します。

### verify (結果を判定する)

読み取りだけです。`--base-oid` の commit の宣言と、`--head-oid` の commit の status を読み、`local-checks: <label>` の 1 行を出します。
上から順に当て、`success` だけが exit 0 で、ほかの label は exit 1 です。

| label | 条件 |
| --- | --- |
| `not-personal` / `not-private` | 自分の個人の repo でない / private でない |
| `undeclared` | 宣言が無い |
| `missing` | 結果の status が無い |
| `other-user` | 最新の status を付けたのが自分でない |
| `stale-declaration` | description の形か、宣言の SHA-256 が合わない |
| `pending` / `failure` | 最新の state が `pending` / `failure` か `error` |
| `run-mismatch` | 最新が `success` だが、1 つ前が同じ番号の `pending` でない (下の「結果の形」) |
| `success` | 上のどれにも当たらない |

宣言が不正、gh の失敗、応答の形の外れ、知らない state、status の並びの乱れ、status が 1,000 件を超えて読み切れないときは、
判定できない (exit 2) とします。

`--file-oid` には、設定 file の blob の OID を渡します。読んだ本文から計算した OID と違えば、判定できない (exit 2) とします。
`personal-merge-preflight` は、自分で確かめた設定 file の OID を必ず渡します。別の本文の宣言で判定しないためです。

## 結果の形

全部の検査の結果を、1 つの commit status にまとめます。

- context は `agent-tools/local-checks`。
- description は `v1 run=<16 桁の hex> decl=<64 桁の hex>`。`run` は実行ごとの番号で、`pending` と終わりの結果に同じ番号を付けます。
  `decl` は、既定値を埋めた宣言の SHA-256 です。

検査ごとに分けると、別々の実行の成功を組み合わせて、全部成功と読めてしまいます。1 つ前の `pending` の番号を見るのは、2 つの
実行が重なったときに、後から始めた実行の中断を、先の実行の成功が隠さないためです。`run-mismatch` になったら、`run` をやり直します。

最新の status は、作成者で絞る前に選びます。context は、GitHub と同じく大文字と小文字を区別しません。

## 保証すること、しないこと

- 前の成功が使われなくなるのは、GitHub が新しい `pending` を記録した時点からです。`pending` を付けられなかった実行は、何も変えません。
- 結果は commit に付くので、同じ commit を head にした別の PR でも使えます。
- 宣言を変えてから元の内容に戻すと、前の結果をまた使えます。
- 見直してから検査を起動するまでの間、結果を付けるまでの間と、判定してから merge するまでの間の変更は防げません。

## test

`scripts/tests/local-checks-test.sh`。GitHub の応答は偽物で、git と `personal-safe-run` は本物を使います。
