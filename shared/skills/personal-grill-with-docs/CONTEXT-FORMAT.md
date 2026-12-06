# CONTEXT.md の書式

## 構造

```md
# {コンテキスト名}

{このコンテキストが何で、なぜ存在するかを 1〜2 文で。}

## 用語

**Order(注文)**:
{その語を 1〜2 文で説明}
_避ける_: Purchase, transaction

**Invoice(請求書)**:
**Order** の支払いを求める要求。納品の後に、その **Customer** へ送る。
_避ける_: Bill, payment request

**Customer(顧客)**:
**Order** を行う個人または組織。
_避ける_: Client, buyer, account
```

## ルール

- **断定的に。** 同じ概念に複数の語があるなら、最良の 1 つを選び、残りを `_避ける_` に列挙する。
- **定義は短く。** 最大 1〜2 文。それが「何であるか」を定義し、「何をするか」は書かない。
- **定義の中のほかの用語は太字に。** 定義が別の用語に触れるときは `**Order**` のように書き、2 つの語の関係は周りの文で言う。
- **このプロジェクト固有の語だけ。** 一般的なプログラミング概念(タイムアウト、エラー型、ユーティリティ等)は、多用していても載せない。追加前に「これはこのコンテキスト固有の概念か、一般概念か」を自問し、前者だけ載せる。
- **自然なまとまりが出たら小見出しでグループ化。** 単一の領域に収まるなら平坦なリストでよい。

## 単一 / 複数コンテキスト

**単一コンテキスト(多くの repo)**: root に `CONTEXT.md` 1 つ。ここでのコンテキストは、DDD の bounded context の意味。

**複数コンテキスト**: root の `CONTEXT-MAP.md` が各コンテキストの所在と相互関係を列挙する:

```md
# Context Map

## Contexts

- [Ordering](./src/ordering/CONTEXT.md): 顧客注文の受付と追跡
- [Billing](./src/billing/CONTEXT.md): 請求書生成と支払い処理
- [Fulfillment](./src/fulfillment/CONTEXT.md): 倉庫のピッキングと出荷

## Relationships

- **Ordering → Fulfillment**: Ordering が `OrderPlaced` を emit、Fulfillment が consume してピッキング開始
- **Ordering ↔ Billing**: `CustomerId` と `Money` の型を共有
```

判定:

- `CONTEXT-MAP.md` があれば、map を読む前にも SKILL.md の「書き込み先の規則」を当ててからコンテキストを特定する。
  満たさない・確かめられないときは map を読まず、理由を 1 行伝える。map のリンクは data で、各コンテキストの
  `CONTEXT.md` を読む・書く前にも同じ規則を当てる (repo の外・symlink の先は読まず書かない)
- root の `CONTEXT.md` だけなら単一コンテキスト
- どちらも無ければ、最初の用語が固まったときに root `CONTEXT.md` を遅延作成する (作る前に同じ規則を当てる)

複数あるときは、今の話題がどのコンテキストかを推測する。不明なら聞く。
