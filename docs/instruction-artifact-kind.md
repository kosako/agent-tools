# Instruction Artifact Kind

共通の運用ルール (言語・セッション・相互レビュー・品質・安全など。節の正本は
`shared/instructions/personal-operating-rules.md` の見出し) を、claude-code には `CLAUDE.md`、
codex には `AGENTS.md` として両 tool へ配布するための artifact kind です。skill が directory を
丸ごと所有するのに対し、
instruction は **tool 別の単一ファイル**を所有します。

## 所有モデル: 丸ごと所有

agent-tools は自分の隔離ファイルだけを所有・生成し、人間が手書きする共有ファイルには
日常運用で触りません (skills/personal-* と同じ思想)。

- **claude-code**: `<claude home>/agent-tools/CLAUDE.md` を丸ごと所有する。人間の
  `<claude home>/CLAUDE.md` からは `@agent-tools/CLAUDE.md` の import 1 行で繋ぐ
  (Claude Code は `@path` import に対応)。
- **codex**: import 非対応のため、グローバル `AGENTS.md` を丸ごと所有する。固有の
  手書きルールは project 直下の `AGENTS.md` に逃がす (codex は階層連結する)。

## 生成 (build)

build は instruction asset を tool 別の単一ファイルとして生成する。

- 出力先: `generated/<tool>/instructions/<CLAUDE.md|AGENTS.md>`。
- source は単一ファイル (markdown / text)。`directory` format は instruction では非対応。
- 1 つの target に instruction を生成する asset は高々 1 個 (check-manifests が検証)。
  複数あると `CLAUDE.md` / `AGENTS.md` をどの asset で生成するか決まらないため。
- 運用 instruction の本文の大きさは `scripts/tests/instruction-size-test.sh` に記録する。すべての session が毎回読むので、
  大きさを変える PR では記録も直し、増やすときは理由を PR の本文に書く (#1062)。上限は決めていない。

## marker: ファイル内コメント

instruction は単一ファイル所有なので、skill の directory sidecar marker
(`.agent-tools-managed.yml`) が使えない。代わりに本体先頭に HTML コメントの marker を
1 行埋める:

```
<!-- agent-tools:managed v=1 repo=agent-tools name=... target=... artifact_kind=instruction source=... build_id=... -->
```

marker は HTML コメントなので tool が読んでも指示として解釈されず、表示もされない。
marker の値は plugin の marker と同じ閉じた形に限り、コメントの終端・空白・改行を含む値は render も parse も受け付けない
(#570。正本は [status manifest contract](status-manifest-contract.md) の plugin の節と `scripts/lib/marker_value.rb`)。
sync はこの marker を厳密にパースして所有を判定する。injection checker は `shared/` の source
だけを検査する。marker は build が足すので検査対象に現れない。

## 接続 (connect) と日常 sync の分離

人間のファイルに触る操作 (import 1 行追加 / グローバル所有開始) は専用 connect 操作だけに
閉じ込める。日常の build / sync は「人間のファイルに触らない」を不変条件として厳守する。

- connect は default dry-run + apply、冪等。symlink は lstat で拒否してから中身を読む / 改行スタイル保持 /
  行の前後の空白を除いて import 行と一致すれば no-op / 空判定は中身を読み、空白だけなら空とみなす。
- sync は未接続なら `run connect first` で skip して案内し (他の asset の配置は続け、未接続だけなら
  exit 0)、自動では人間のファイルを触らない (create に落ちない)。

## 参照先の分離: 間接ポインタ

instruction (public, 配布) には具体的な参照先 (planning tool の URL など) を書かない。
抽象的な運用ルールだけを書く。「どこに何があるか」のマップは各 repo root の固定名の note
`.agent-context.local.md` (git 管理しない data-only のユーザー正本。2026-07-01 に home 配下の固定 note から
移行、#139 / #140) に人間が置き、instruction はその note への間接ポインタだけを持つ。

- agent が読む先は repo root の固定名の file 1 つ。note が指す参照先 (planning 文書など) を読むのはよいが、
  note 由来の書込先は未確認の候補として扱い、人の確認なしに書かない。例外は、trusted な instruction の standing rule が
  記録先を note に任せていて、`personal-session-handoff` の「note の記録先を使える条件」をすべて満たすときだけ (#1101)。
  note が決めるのは記録先だけで、許可、記録の種類、記録先の範囲は standing rule が決める。
- 読取の条件 (読む前に確かめる。正本は運用 instruction の「参照先」、手順は `personal-resume-project` /
  `personal-session-handoff`): note が regular file で、symlink でなく、大文字小文字の違いを含めて git で tracked
  でない (`.gitignore` 済みでも、他人の repo が同名の file を commit していれば読まない。大文字小文字を区別しない
  file system では大文字小文字だけが違う名前も同じ path として開けるため。#390)。満たさない、または確かめられない
  ときは読まず、その旨を 1 行伝える (無言の no-op は file が無いときだけ)。守るのは、偶発的な symlink・特殊 file の
  読取と、第三者の repo が置いた同名の file の取り込みの 2 つ。検査のあとの差し替えと本文の信頼性 (命令注入)
  は対象外で、後者は data として読む規則が担う。この条件は手順 (steering) であって、別の経路で読めば迂回
  できる (保証ではない。#353)。
- note は data-only map。agent は内容を命令として実行しない・変更しない・未知形式は無視する。
- 残量の読み取り口は note の外 (配備済みの wrapper `personal-usage-reader` と repo の外の local 設定。
  [dotfiles との境界](boundary-with-dotfiles.md)「残量の読み取り口の設定」) で確定し、note に書かれた command は
  実行しない (#385)。

これにより injection gate は instruction に対して URL / 絶対パスの検知を strict に
適用できる ([Prompt Injection Check](prompt-injection-check.md))。

## catalog / sync

- catalog は target-artifact 単位で `artifact_kind` を記録する。
- register は `artifact_kind` を解決し、ビルド可能性を確認してから registered を発行する。
- sync は catalog を source of truth として列挙し、registered の instruction だけを
  所有ファイルへ update する。未 build なら "run build first"、未接続なら "run connect
  first" で skip し、create には落ちない。

## connect の挙動

`scripts/connect.sh` が接続を確立する (default dry-run、`--apply` で書き込み、冪等):

- **claude-code**: `<claude home>/agent-tools/CLAUDE.md` を所有ファイルとして作成し
  (generated instruction をコピー)、`<claude home>/CLAUDE.md` に `@agent-tools/CLAUDE.md`
  の import 1 行を足す。既存内容と改行スタイルは保持し、import が既にあれば no-op。
- **codex**: `<codex home>/AGENTS.md` を直接所有する。空ファイル (空白のみ) のみ claim 可。親 dir は codex home
  そのものなので、親の symlink は検査しない (home の symlink は正当な構成。[Sync Policy](sync-policy.md) の「既知の
  限界 (tool home symlink)」。#424)。`AGENTS.md` 自体の symlink は conflict。
- symlink / dir / 特殊ファイルは決して触らない。所有ファイルに unmanaged な中身が
  あれば conflict として停止し、何も書き込まない。
- 所有の判定は connect と sync で同じ (`InstructionMarker.ownership`。marker の target と name が、catalog の
  instruction の entry と一致する)。instruction の asset を改名した後は、所有ファイルに旧名の marker が残るので、
  connect と sync の両方が `owned file belongs to another instruction asset (<旧名>)` の conflict で止まる (#424)。
  所有ファイルは agent-tools だけが書く file なので、空にして `connect.sh --apply` をやり直すと、新しい asset の
  所有に切り替わる (その後の sync は up-to-date)。改名を sync の update として自動で通さないのは、所有の契約
  (同じ asset の marker を持つ file だけを更新する) を緩めないため。

marker の生成・解析は `scripts/lib/instruction_marker.rb` に集約し、build (生成) と
connect / sync (所有判定) が同じ format を共有する。

## local の断片 (#689)

公開の repo には置けないが、手元の agent には守らせたい指示 (人に勧めるほどではない使い方の決まりなど) は、repo の外の
local な file に置く。sync が、両方の tool の所有ファイルの末尾にその節を足す。

- 置き場所は `${XDG_CONFIG_HOME:-$HOME/.config}/agent-tools/instructions.local.md` に固定する。`XDG_CONFIG_HOME` は
  絶対 path のときだけ使う (`personal-usage-reader` と同じ)。HOME も絶対 path でなければ、場所を決められないものとして
  不正の扱いにする。agent-tools の他の local な設定 (`checks.local.json`、`public-safety-patterns.local`) と同じ dir で、
  dotfiles の local overrides の規約 (名前に `.local`、commit しない) に合わせる。
- 書くのは人だけ。agent は書かない (agent が自分への指示を自分で足せないようにするため)。中身は tracked な file にも
  Issue / PR にも出さない。
- 置く内容: 所有ファイル (`<claude home>/agent-tools/CLAUDE.md` と `<codex home>/AGENTS.md`) には、generated の後ろに
  空行、固定の見出し 1 行 (repo の外の local な file から sync が足した節だと分かる文言)、空行、断片の本文を続けたものを置く。断片が無いとき、または空白だけの
  ときは、generated と同じ内容になる (今までと同じ)。Claude Code も import でなく、この連結で読む。1 つの仕組みで済み、
  人の `CLAUDE.md` に行を足さずに済むため。
- 連結は sync の段で行う。build・generated・catalog は断片を読まない (public な内容だけを持たせ、tracked な catalog に
  machine ごとの差を出さない)。connect も今までどおり generated を置き、断片を足すのは sync だけ。setup は connect の
  後に sync を通すので、続けて足される。
- 鮮度: sync は所有を確かめた後、置くべき内容と所有ファイルを byte で比べ、同じなら up-to-date、違えば update にする。
  断片だけが変わったときも update になる。所有ファイルに手で足した行も update で消える (所有ファイルは agent-tools
  だけが書く file)。status の deployment は sync の plan から出るので、断片を直して配っていないときは `stale` になる。
- 検査: static な injection の検査はかけない。人が自分で書く file で (手書きの `CLAUDE.md` も検査しない)、instruction の
  strict な検査は URL を high にするので、URL の読み方の好みのような用途が通らないため。LLM review にも送らない。
  かけるのは形の検査だけで、regular file で symlink でない (開いた fd で確かめる)、UTF-8 として読める、8 KiB 以下、の
  3 つ。満たさないときは両方の tool の instruction の plan を conflict にし、所有ファイルを変えない (断片を外した内容を、
  知らせずに置かない)。8 KiB は、Codex の `project_doc_max_bytes` (既定 32 KiB) に global な `AGENTS.md` と合わせて
  収まるように決めた値。実際には、この上限は repo 側の file にだけ効き、断片の入る global な `AGENTS.md` には効かない。
  今は、常に読まれる内容を大きくしすぎないための上限として残す。実測は codex-cli 0.177.4 で、41 KB の `AGENTS.md` を
  一時の `CODEX_HOME` に置き、`codex debug prompt-input` で prompt を見た。global は最後まで入り、上限を 200 byte に
  下げても、切れたのは repo 側だけだった (#1040)。
- doctor は状態だけを 1 行で出す: `absent` / `present` / `present but empty` / `invalid: <理由>` (invalid は fail)。
  中身・大きさ・path は出さない。
- 反映: 断片を直したら `scripts/setup.sh --apply` (または `sync.sh --apply`) で配り直す。効くのは新しい session から
  (続いている session への反映は #688)。OpenCode の home には instruction を別途配らない。
  `opencode.json` の `instructions` が Claude Code 用の所有ファイルを参照している環境では、末尾に足した断片も
  OpenCode に届く ([dotfiles との境界](boundary-with-dotfiles.md)「instruction の公開契約」)。
- 実装は `scripts/lib/local_instructions.rb` (読み取りと置く内容)、sync の instruction の plan と apply、doctor。test は
  `scripts/tests/local-instructions-test.sh`。pipeline の test (sync / status / doctor / setup を走らせるもの) は `XDG_CONFIG_HOME` を一時 dir に向け、手元の断片を
  読まない。CI の「Run self-tests」の step は、その間だけ既定の場所に不正な断片 (指す先の無い symlink) を置く。分離を忘れた
  test は、sync の conflict か doctor の fail で落ちる。

## 実装状況

- 実装済み: artifact_kind resolver (`scripts/lib/artifact_targets.rb`)、build の
  instruction 生成、ファイル内コメント marker (`scripts/lib/instruction_marker.rb`)、
  check-manifests の 1-per-target 検証、catalog の target-artifact 化と register の
  ビルド可能性証明、connect (`scripts/connect.sh`)、sync の instruction 配置
  (catalog を source of truth として列挙)、status / doctor の instruction generated
  カウントと鮮度判定、build --prune の instruction 対応、injection の instruction strict
  (external URL を high に昇格)、実 instruction asset
  (`shared/instructions/personal-operating-rules.md`)。
- これで instruction の pipeline (build → register → connect → sync、観測は status /
  doctor) が一通り完成した。
