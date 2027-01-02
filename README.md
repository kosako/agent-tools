# agent-tools

`agent-tools` は、再利用可能な skills、prompts、workflows、agent definitions、
instruction templates、scripts、OpenCode plugins を管理するための個人用 AI agent asset
repository です。

> 全体像・設計・現在地を一度に把握したい場合は
> [docs/onboarding.md](docs/onboarding.md) から読んでください。
> 新しい環境に入れて使う手順は [docs/install-and-usage.md](docs/install-and-usage.md)。

## インストール / クイックスタート

pipeline の各 script は macOS 標準の Ruby だけで動きます(追加依存なし・ネットワーク不要)。
例外は `scripts/probe-credential-isolation.sh` (`gh` / `git` / `curl` と network に依存)、
`scripts/probe-skill-routing.sh` (`claude` / `codex` CLI と network に依存)、
`scripts/probe-skill-behavior.sh` (`claude` / `codex` CLI と network に依存)、
`scripts/probe-opencode-plugin.sh` (`opencode` CLI と起動時の npm install の network に依存)、
`scripts/probe-classifier-invariants.sh` (macOS の `sandbox-exec` と `git` に依存。network は使わない) と、
`personal-safe-gh` など一部の配布 script (`gh` / `codex` CLI や、`personal-usage-reader` の設定した実行ファイルに依存)。

clone / pull には git を使います。`setup.sh --apply` で配る元を手元の `origin/main` と照合するには、
`--no-lazy-fetch` に対応した `git` が必要です ([前提条件](docs/install-and-usage.md#前提条件))。
directory skill を持つ git の checkout では、check-manifests・build・register (と、それらを呼ぶ setup) も
`git` を使って無視される entry を検査します (#998)。`git` を起動できないと止まり、doctor も fail になります。

```sh
# 推奨 clone 先は ~/src/agent/agent-tools(理由は下記)。任意のパスでも動きます。
git clone <this-repo> ~/src/agent/agent-tools && cd ~/src/agent/agent-tools
./scripts/setup.sh           # dry-run: plan を表示(tool home には書き込まない)
./scripts/setup.sh --apply   # build → register → connect → sync を通しで実環境に反映
```

配置先は `~/src/agent/agent-tools` を推奨します(`dotfiles` の directory convention と
doctor の既定期待パスに一致)。任意のパスでも動作しますが、`dotfiles` 連携を使うなら
このパスに合わせるか `AGENT_TOOLS` env で実際の場所を指定してください。配置先の正本は
[docs/boundary-with-dotfiles.md](docs/boundary-with-dotfiles.md) で定義します。

`setup.sh` は初回 install と更新の両方に使えます(`git pull` 後に再実行するだけ)。
既定は dry-run で、`--apply` のときだけ実環境 (tool home) へ書き込みます。`--apply` は、手元の
`origin/main` と同じ内容の checkout からでなければ止まります。dry-run でも
build / register は実行するので、repo 内の `generated/` と catalog は更新されます
(どちらも gitignore 済み)。build / register /
connect / sync を1つずつ個別に実行することもできます。前提条件・配置先・
トラブルシュートを含む詳細は [docs/install-and-usage.md](docs/install-and-usage.md) を参照してください。

この repository は `dotfiles` とは意図的に分離します。
public repository として公開する前提なので、追跡する内容はすべて公開可能なものに限定します。

```text
dotfiles
  policy / capabilities / directory convention / safety gates

agent-tools
  skills / prompts / AGENTS.md templates / agent definitions / scripts / evals

secret store / local private config
  tokens / credentials / private endpoints
```

## 原則

- Codex と Claude Code の資産は、ひとつの共通 source repository で管理する。
- 共通 source asset から tool 別 artifact を生成する。
- 生成 artifact の反映は明示 sync とし、v1 では symlink に依存しない。
- sync は default dry-run にする。
- tool directory へ書き込む場合は、明示的な `--apply` flag を必須にする。
- 管理対象は `personal-` で始まる生成 asset のみとする。
- agent-tools 管理 marker を持つ target だけを更新する。
- 同名 target が unmanaged の場合は、上書きせず conflict として停止する。
- 安全判定 (致命 gate) は build と register で一本化し、両者の合否を一致させる。
- sync は catalog を見て、register で `registered` になった asset だけ配置する。
- secrets、credentials、private endpoints、client/work material は保存しない。
- project planning / management docs は `dotfiles` と分離して別管理する。
- 実作業は GitHub Issue / PR で管理する。
- 基本 workflow は [personal-project-operating-loop](shared/workflows/personal-project-operating-loop.md) で管理する。
- shared asset metadata は [Asset Manifest Schema](docs/asset-manifest-schema.md) に従う。
- dotfiles 連携と management marker は
  [Status / Manifest Contract](docs/status-manifest-contract.md) に従う。

## 公開 repository の安全方針

secrets、credentials、private endpoints、work/client material、private local
paths、runtime state、private input から生成した artifacts は commit しません。
詳細は [SECURITY.md](SECURITY.md) と
[docs/publication-safety.md](docs/publication-safety.md) を参照してください。

## Repository 構成

```text
shared/
  skills/         共通 source skills
  workflows/      共通 reusable workflows
  instructions/   共通 instruction templates
  scripts/        共通 source scripts (配布される wrapper / hook body)
  plugins/        OpenCode 向け plugin source (単一の .js)
                  (prompts / agents などの category は asset 追加時に作成する)

adapters/
  codex/          Codex 向け build adapter specs
  claude-code/    Claude Code 向け build adapter specs
  opencode/       OpenCode 向け build adapter specs (plugin だけ)

generated/
  codex/          生成された Codex artifacts。README と .gitkeep 以外は ignored。
  claude-code/    生成された Claude Code artifacts。README と .gitkeep 以外は ignored。
  opencode/       生成された OpenCode artifacts。build 時に作られ、すべて ignored。

scripts/          check-manifests / check-injection / check-credential-isolation /
                  check-skill-routing / check-skill-behavior / build / register /
                  connect / sync / status / doctor / setup scripts と、実機観測の
                  probe-credential-isolation / probe-skill-routing / probe-skill-behavior /
                  probe-opencode-plugin harness、分類器の不変条件を隔離の中で確かめる
                  probe-classifier-invariants、vendored な policy の include を展開する
                  expand-vendored-policy。usage は scripts/README.md を参照。
docs/             boundary と policy documents。
```

`shared/` 配下のサブディレクトリは整理のための置き場所で、asset の種類は manifest の
`kind` で決まります。各 `kind` (`skill` / `prompt` / `workflow` / `instruction` /
`script` / `plugin` / `agent`) の意味・使い分け・配置のされ方は
[Asset Manifest Schema の「kind」](docs/asset-manifest-schema.md#kind) を参照してください。

## 現在の scope

scaffold と policy documentation、および check-manifests / check-injection /
check-credential-isolation / build / register / connect / sync / status / doctor / setup
の各 script は実装済みです。
安全判定 (致命 gate) は build と register で一本化され、sync は catalog を
尊重して `registered` の asset だけ配置します。self-tests は CI で PR ごとに実行されます。

session の途中の自己申告を保存・表示する配布 script は
[personal-session-progress](docs/session-progress.md) を参照してください。

pipeline 全体と各 script の役割は [docs/onboarding.md](docs/onboarding.md) を参照してください。

残作業は GitHub Issues で管理します。script の実装は、対応する issue で
scope された範囲だけで行います。

## License

MIT. 詳細は [LICENSE](LICENSE) を参照してください。
