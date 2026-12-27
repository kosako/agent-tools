# Agent 向け指示

この repository は個人用 AI agent assets を管理します。
local development environment の control plane ではありません。

この repository は public です。tracked file はすべて publishable として扱ってください。

全体像・pipeline・各 script の役割・現在地・今後の予定は
[docs/onboarding.md](docs/onboarding.md) にまとまっています。作業を始める前に
このファイルと onboarding を読んでください。

## 境界

- `dotfiles` は別 repository / 別 project として扱う。
- project planning / management docs は `dotfiles` と分離して別管理する。
- 具体的な管理 tool や参照先は tracked files に書かず、local-only note を参照する。
- 実作業は GitHub Issue に切り、変更は PR で管理する。
- 基本 workflow は `shared/workflows/personal-project-operating-loop.md` を参照する。
- tokens、credentials、private endpoints、client data、work data を追加しない。
- private local paths、private planning URLs、internal hostnames、scratch handoff notes を
  tracked files に追加しない。
- 特定の secret store 実装を前提にした変更を入れない。
- `dotfiles` からこの repository を自動 clone / pull / sync しない。

## Asset ルール

- shared source assets は `shared/` に置く。
- tool-specific generation rules は `adapters/` に置く。
- generated artifacts は `generated/` に置き、Git では ignore する。
- generated asset names は `personal-` で始める。
- instruction artifact (`AGENTS.md` / `CLAUDE.md`) は build が生成し、connect が所有
  ファイルを確立して sync が更新する。人間が手書きする `CLAUDE.md` 自体は auto-sync せず、
  connect が import 1 行を足す (codex は空の `AGENTS.md` のみ claim) だけに留める。

## Sync ルール

- sync は default dry-run にする。
- tool directories へ書き込む場合は、明示的な `--apply` flag を必須にする。
- `setup.sh` の `--allow-unmerged` を実際の tool home に使うときは、先に人の確認を取る
  ([docs/install-and-usage.md](docs/install-and-usage.md) の「配る元の照合」)。
- sync が更新してよいのは agent-tools management marker を持つ target のみ。
- unmanaged な同名 target は上書きせず、conflict として停止する。
- tool-managed、company-managed、cache、auth、session、runtime state directories は触らない。

## Test ルール

- skill、instruction、docs の文を照合する test を書くときと、その PR を review するときは、
  [scripts/README.md](scripts/README.md) の「文言を照合する test の基準」に従う。

## Prompt Injection Gate

登録する asset はすべて prompt injection review を通す。

- static checks は必須。
- LLM review は補助 gate として置く方針で、未実装 (今動いているのは static checks だけ。
  [docs/prompt-injection-check.md](docs/prompt-injection-check.md))。
- LLM review に送ってよいのは public / personal assets のみ。
- work、client、secret、private-endpoint の疑いがある assets は LLM review に送らない。
- high risk findings は registration fail。
- medium risk findings か宣言 risk の `medium` がある asset は、承認が必須。初めて入れる、宣言 risk を変える、扱う範囲が
  広がる、などの PR は、merge の条件を満たしても agent は merge せず、人が見て merge する。条件は
  [docs/register-catalog.md](docs/register-catalog.md) の「medium の asset で、人が見て merge する変更」。
- 宣言 risk に `unknown` がある asset は、変更のたびに human review 必須。
- low risk findings は pass 可。

## 現在の phase

scaffold と policy documentation は完了し、pipeline の 10 script が一通り実装済みです。

- 実装済み: manifest validation (`scripts/check-manifests.sh`)、
  static prompt injection checks (`scripts/check-injection.sh`)、
  credential 隔離 acceptance 判定 (`scripts/check-credential-isolation.sh`)、
  build adapters (`scripts/build.sh`)、register (`scripts/register.sh`)、
  connect (`scripts/connect.sh`)、dry-run sync (`scripts/sync.sh`)、
  report-only status (`scripts/status.sh`)、doctor (`scripts/doctor.sh`)、
  一発 setup (`scripts/setup.sh`)。
- script の実装は、対応する GitHub Issue で明示的に scope された範囲だけで行う。
- 既存 script への機能追加も、新しい script の追加も、issue で scope された範囲だけで行う
  (先回りで広げない)。
