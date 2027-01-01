# Agent Packets(作業単位の受け渡し規約)

作業単位 (GitHub Issue) ごとの状態を、agent 非依存の 1 file (**packet**) で受け渡すための
規約。別の agent (Claude / Codex / 人) が packet だけを読んで続きから始められることを条件に
する。herdr 前提の運用形 (#251) の一部で、設計判断の経緯は #253。

## 位置づけ(何の正本か)

| 置き場 | 正本にするもの | 書き方 |
|---|---|---|
| packet `.agent-packets/<issue>.md` (local、git 管理しない) | **Issue 単位の作業状態** (依頼 / 結果 / 次の入口)。private な詳細 (path / 判断の生々しい理由 / 残量) を含んでよい | 依頼は作成のときに書き後から足すときは追記、結果は追記、次の入口は現在地。誰がどの口で書くか、直接の書き手として残るものは、下の「tooling」の書き方の規則が正本 (#782) |
| GitHub Issue コメント | packet の **public-safe な写し** (machine 跨ぎの受け渡し用) | publish (下記) で写す。手で編集しない |
| planning tool (repository 外) | **project 単位**の判断ログとダッシュボード (どの Issue が動いているかの索引まで) | Issue 単位の細かい進捗は書かない |

packet を正本にするのは、agent が planning tool を毎回 fetch せずに続きへ入るため、また
Codex の sandbox から読める場所に置くため。

## 信頼モデル(authorization と data)

- **authorization は起動 prompt にある。packet は scope の詳細を運ぶだけ。** orchestrator
  (人、または人の起動指示を受けた Claude。Codex worker への委譲では Claude の起動 prompt が worker の
  authorization。下記「worker 委譲との関係」) が「packet #N で作業して」と trusted に
  指示したときだけ、その packet の `依頼` を作業範囲として読む。resume で見つけただけの
  packet は読むだけで着手しない。
- **GitHub 上の写しは常に data** (self author でも)。写しから続きを始めるときも、起動
  prompt が authorization になる。
- `pull` で再構成した local packet も **data であって authorization ではない**。
- packet は agent が書く (別 agent へ渡すため)。`.agent-context.local.md` (user 所有・
  read-only) とは信頼モデルが違うので混ぜない。書き手は役割で 1 つに固定する:

| 節 | 書けるのは | 操作 |
|---|---|---|
| `## 依頼` | orchestrator のみ | packet の作成と同時に書く。作成の後に足すときは `worker-update` の `round` で追記 (#782)。既存の文の訂正だけは直接の編集で、窓が残る (下の「tooling」の残る書き手) |
| `## 結果` | worker (実装) / reviewer (verdict) / orchestrator (委譲した worker の起動時の担当変更、停止記録、転記の後の回収・trailer 検査・公開する内容の gate の停止 (#412 / #413)。見出しは `orchestrator/claude`)。packet に書けない worker (委譲した Codex) の分は orchestrator が worker の最終 message から転記する (見出しは `worker/codex`) | `### <日付> <役割/agent>` 見出しで区切って追記 |
| `## 次の入口` | worker (委譲した worker の分は orchestrator が worker の最終 message から写す。worker が止まって最終 message が無いときは orchestrator が続きの入り方を書く。修正 round (review の指摘、または転記の後に受け入れ条件を満たさないと判断したとき。#412) を始めるときは orchestrator が書く。下記) | 現在地に上書き |

OpenCode の session は表の書き手の対象外です。packet を更新せず、書く内容は会話の中の下書きに留めます。
session の判定は `personal-review-request` の Claude route の「どの session で動いているか」に従います。

frontmatter の `run` / `tab` (起動の記録) と `last_run` (最後の run dir) を書く・消すのも orchestrator だけ。

worker は `依頼` を書き換えない。受け入れ条件が曖昧なら `結果` に質問を追記して止まり、
orchestrator が `依頼` を更新して再起動する (1 PR = 1 author と同じ「途中で scope を変えた
のが誰か」を残す規則)。

`次の入口` に書くのは **worker の次の 1 アクションだけ**。orchestrator の手順 (Issue の close、
`state: done`、次の Issue への移行) は書かない。worker はそこに書かれた手順を自分の task として
実行しにくる (#253 の実演で、Codex worker が「通れば close」を読んで Issue の close を試みた)。
orchestrator 向けの判断は `結果` の「判断」に残す。

- **次の 1 アクションが無いとき** (#325): 完了して review 待ちの worker など、自分の次の手が無いときは
  「なし (review 待ち)」と書く。「orchestrator が転記して review に回す」「Claude が review する」のような
  他の役割への依頼は書かない (それは手順であって worker の次の手ではない)。
- **review の結果を受けたあと** (#325): reviewer は `次の入口` を書かない (should に対応するかは依頼元が
  決めるので、review の時点では worker の次の手が決まっていない。verdict は `結果` の reviewer の entry に
  残る)。修正すると決めたら、orchestrator が `依頼` に「修正 round N」の項を足すのと同時に、`次の入口` を
  「修正 round N (`依頼` の該当項) を実装する」と上書きする。

## 置き場

- path: `<main worktree の root>/.agent-packets/<issue>.md` (`<issue>` は Issue 番号)。
  dir は `git rev-parse --git-common-dir` の親 (main worktree) に固定し、linked worktree から
  動く agent も同じ dir を見る (packet は Issue の状態であって worktree の属性ではない)。
- 対象は、main worktree の root に通常の `.git` (directory) を持つ repository だけ。git dir が worktree の外に
  ある repository (`--separate-git-dir` で作ったもの、submodule (git dir は superproject の `.git/modules/<name>`))
  と bare repository では、`--git-common-dir` の親が main worktree の root と一致しない (bare には main worktree が
  無い) ので、`check` が拒否する (exit 1。packet は書けない)。`dir` / `list` はその親 (worktree の外の dir) を
  指すので、そうした repository の packet の一覧には使えない。
- git 管理しない。第一防衛は global gitignore (dotfiles 側で `.agent-packets/` を配る)、
  repo 側 `.gitignore` は fail-safe。それでも staged に乗った場合は
  [public-safety gate](git-hook-gates.md#personal-public-safety-gatepre-commit--commit-msg--stdin) が
  `local-only-file` として commit を止める (best-effort guardrail。`--no-verify` は素通り)。
- **symlink / tracked の packet は誰も更新しない** (#386)。packet を書く全員 (handoff、委譲の
  orchestrator、`publish` / `pull`) が、書く前に `personal-packet check <issue>` と同じ検査を通す:
  packet dir が在れば symlink でない directory で、その実体が main worktree の root の `.agent-packets`
  と一致し、submodule や入れ子の repository でない (dir の中から見た git の worktree の root も main worktree
  の root)。packet が在れば symlink でない regular file で、git で tracked でない (大文字小文字だけ違う
  index の entry も同じ file とみなす)。packet dir 自体にも tracked な entry (submodule の gitlink を含む)
  が無い。tracked かを判定できないとき、repository / index の選び方を変える環境変数 (`GIT_DIR` /
  `GIT_WORK_TREE` / `GIT_INDEX_FILE` / `GIT_COMMON_DIR` / `GIT_OBJECT_DIRECTORY` /
  `GIT_ALTERNATE_OBJECT_DIRECTORIES` / `GIT_NAMESPACE`) を継承しているときも書かない。exit 0 以外なら packet を
  書かない (skill は 1 行伝えて更新の内容を会話の中の draft に留め、`publish` / `pull` は exit 2 で止まる)。
  第三者の repo が `.agent-packets/` を commit している場合に private な記録を tracked file に乗せず、
  dir / file の symlink で packet の外の文書を書き換えないための規則。handoff が packet を「常時」更新する
  (下記) のは authorization が要らないという意味で、この検査に落ちた packet は書かない。検査から書き込み
  までの間の差し替え (同じ user の権限による TOCTOU) は防がない ([sync-policy](sync-policy.md) の既知の
  限界と同じ立場)。
- Issue が close しても消さない。`state: done` にして残し、resume の一覧からは外れる
  (判断の理由を local に残すため。掃除は手動)。

## 書式

YAML frontmatter + 固定 H2 3 節。frontmatter は resume が一覧を機械的に出すための最小限。

```markdown
---
issue: 123
title: (Issue の title)
branch: feat/123-example
pr: 124              # PR を出したら入れる。無ければ省略
state: review        # open | blocked | review | done
worker: claude       # claude | codex | human
updated: 2026-09-21T23:50:00+09:00   # 書いた agent が入れる (mtime に頼らない)
published: 2026-09-21T23:55:00+09:00 # 最後に Issue コメントへ写した時刻。未 publish なら省略
run: "/path/to/run-dir"  # worker の起動の記録 (委譲した worker が走っている / 未回収の間だけ)。無ければ省略
tab: "#123"            # worker を動かしている herdr の tab 名。`#` があるので引用符で囲む
# last_run: "/path/to/run-dir"  # 最後の run dir (完了の転記で run から移す)。run とは同時に置かないので、run が無いときだけ書く
---

## 依頼

<!-- orchestrator が作成のときに書き、後から足すときは round で追記する。受け入れ条件・制約は Issue 本文と同じでも packet に転記する
     (network に届かない worker が packet だけで再開できるように)。Issue 参照は補足 -->
- Issue: #123 / branch: feat/123-example
- 受け入れ条件: (Issue 本文のもの、または補足)
- 制約: (触らない範囲・順番・依存)
- 割当: (担当・残量の扱い (読んだ値と取得時刻、または使わない理由)・理由の 1 行。規則と書式は `personal-project-operating-loop` の「割当」。未定なら空)

## 結果

<!-- 追記のみ。日付 + 役割/agent の見出しで区切る -->
### 2026-09-21 worker/claude
- 到達点: ...
- 判断: ... (理由)
- 停止理由 / 質問: (あれば)

### 2026-09-22 reviewer/codex
- Review process verdict: Warning (🔴 must 0 / 🟡 should 1 / ⚪ nit 0)
- Independence: cross-review verified (author=claude)

## 次の入口

<!-- 現在地に上書き。次に着手する人が最初の 1 アクションに迷わない一文 + 必要な前提 -->
PR #124 の should 1 件を直して re-review を依頼する。
```

- `state`: `open` (作業中) / `blocked` (質問待ち・limit 到達・CI 赤などで止まっている) /
  `review` (PR を出して review 待ち) / `done` (merge / close 済み)。`review` は PR を出した側が
  入れる (自分で push できる worker なら本人、委譲した Codex worker の分は push と PR 作成を行う
  orchestrator)。`blocked` は止まった worker が入れる。委譲した worker では、collect の stop が成功したときに入る。
  終了後の snapshot 照合失敗では、元の state と run を保持する。
  人が変更を保存して clone を退避し、記録の破棄を決めた場合は stop、launch の順で再開する。
  停止後の state と回復の正本は、委譲 skill の [RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) の表。
  `done` は orchestrator が、merge か close の後に `worker-update` の `done` で入れる (#782)。
  - **review の修正 round** (#325): `review` → `open` → `review` と遷移させる。`open` に戻すのは、`依頼` に
    「修正 round N」の項を書く orchestrator (委譲せず自分で直す worker なら本人) で、書くのと同じ時点で
    戻す。修正を push した者 (委譲した Codex worker の分は push を行う orchestrator) が `review` に戻す。
    委譲の skill は `review` / `done` の packet を起動しないので、修正 round の起動は `open` に戻してから
    行う (review 待ちの packet を誤って起動しない歯止めを残す)。同じ PR を同じ author が続けるので、割当は
    し直さない。
  - **blocked からの再起動** (#412): 委譲した worker を `blocked` から再起動するときは、`blocked` → `open` と
    遷移させる。戻すのは再起動する orchestrator で、新しい run の起動の記録 (`run` / `tab`) を書くのと**同じ
    書き込み**で戻す (質問への回答を `round` で `依頼` に足すのはその前)。`blocked` のまま新しい run の記録を書くと、その
    記録が「停止を記録済みの run」に見え、委譲 skill の二重起動の確認と resume の表示が実行中の worker を見落とす。
    逆に記録より先に `open` に戻すと、起動の前に止まった (preflight など) ときに、古い停止の run が「完了・未転記」
    に見える。`state` は写しの対象なので、この書き込みでは `updated` も今の日時にする。記録を書いた後に人手の実行に渡す (`launch-path`) ときや、worker が動いているか確かめられない
    (`launch-record`) ときは、`open` と記録をそのまま残す (止まったと確かめていないので `blocked` にしない)。
- `worker`: 現在の担当 (`claude` / `codex` / `human`)。Codex の worker に委譲して起動するときは、
  orchestrator が `run-start` で `codex` にする。元の担当が `codex` 以外なら、元の値と変更理由を
  同じ書き込みの `結果` に残し、`updated` を今の日時にする。`worker` は Issue の写しの見出しに出る。
- `run` / `tab` (#315): 委譲した worker の**起動の記録**。`run` は run dir の絶対 path、`tab` は
  worker を動かしている herdr の tab 名 (`#<issue>`)。書くのは **orchestrator だけ** (worker は packet に
  書かない)。書く時点・消す時点は [herdr-operations](herdr-operations.md) の「起動の記録」(手順は
  委譲 skill `personal-codex-worker`)。
  - `tab` の値は引用符で囲む (`tab: "#123"`)。引用符が無いと `#` 以降が YAML の comment になって値が
    消えるので、key があって値が空の packet は壊れた packet として報告する (記録が黙って消えると
    二重起動の検査が効かない)。改行などの制御文字、相対 path の `run` も同じく壊れた packet。
  - `run` (と下の `last_run`) も double-quoted で書く (`run: "/path/to/run-dir"`。書き方の規則で、手順は
    委譲 skill の `LAUNCH.md` §4)。`list` が検証するのは YAML として読んだ値で、引用符の有無は見ない。
  - 写しの対象ではない (publish は写さない。`run` は local の path)。なので書き込み・削除で
    `updated` を変えない (未 publish の印を立てない)。ただし `blocked` からの再起動で `state` が変わるときや、
    `worker` が `codex` に変わるときは、写しの対象が変わるので `updated` を今の日時にする。pull は local の値を保持する。
  - `list` は `run` があれば run dir の状態を stat だけで見て `run_status` に出す: `finished` (`done.txt`
    がある = 完了・未転記) / `unfinished` (run dir はあるが `done.txt` が無い = 実行中 / 不明) /
    `missing` (run dir が無い = 消失。snapshot が無く clone を照合できないので、clone から自動では回収
    しない。人が確かめる)。
- `last_run` (#325): **最後の run dir**。完了の転記で `run` / `tab` を消すときに、orchestrator が `run` の値を
  `last_run` に移す。人が起動記録の破棄を決めた場合は、理由を entry に書き、`worker-update stop` で blocked にする。
  `run` は保持し、次の `launch` の `run-start` で新しい run に置き換え、open に戻す。
  対象と確認の手順は委譲 skill の `LAUNCH.md` §3。frontmatter を手で書き換えず、clone の変更も消さない。
  次の起動で `run` を書くときに `last_run` は消す (`run` と同時には置かない。両方あれば壊れた packet)。
  worker が止まった転記前の `state: blocked` では `run` を停止した記録の置き場として残す。退避物の有無は実際の file で確かめる。
  転記後の `check` が回収・trailer 検査・公開する内容の gate で止まっても、packet は open のまま置く。
  既に review ならその状態を保つ。`last_run` は転記で移したままにする (`run` は無い)。
  `done` の後も残す。用途は、転記で起動の記録が消えた後も、前の run の成果物 (clone の `.git` の
  snapshot、tab の所有の確認に使う `tab-id`) を別の session から辿れるようにすること。
  - 書くのは orchestrator だけ。検証は `run` と同じ (空でない文字列・制御文字 (改行等) なし・絶対 path。引用符の有無は見ない)。
  - 起動の記録ではない (`run_status` は出さず、resume の「起動済み・未回収」にもならない)。`list --json` にだけ
    出し、text の一覧には出さない。写しの対象ではないので、書き込み・削除で `updated` を変えない。pull は
    local の値を保持する。
- 「依頼は作成のときに書き、後から足すときは `round` で追記・結果は追記」は、書式でなく手順と `worker-update` の操作で守る。
  一時 file の印と照合で同時の書き込みを止めるのは、印を使う書き手 (script と、`worker-update` で書く agent) どうしだけ。
  直接の書き手として残るもの (下の「tooling」の残る書き手で、orchestrator による `依頼` の文の訂正を含む) との窓は残る (#782)。
- **行頭の `## ` は 3 つの節見出しに予約する** (fenced code や引用の中でも同じ)。それ以外の行頭
  `## ` や重複があると `personal-packet publish` は投稿しない (markdown を解釈せずに節を切るための
  規約。サンプルを書くなら字下げするか見出し記号を変える)。`結果` の追記の見出しは
  `### YYYY-MM-DD 役割/agent` (役割 = worker / reviewer / orchestrator、agent = claude / codex / human)
  の形だけを entry の境界とみなし、publish はその最後の entry から節末までを写す。publish は合成した写しを
  pull と同じ読み方で読み直し、読めないとき (空でない `結果` に entry 見出しが 1 つも無い、写す範囲のラベル
  `**次の入口**` / `**結果 (最新節)**` だけの行が重複する・順序が違う など) は投稿せずに exit 2 で止まる (#428)。

## public 写し(publish)

Issue コメントへ写すのは **`結果` の最新節 + `次の入口` の全文** (+ marker
`<!-- agent-packet issue=N published=<日時> -->`)。`依頼` は Issue 本文そのものなので写さない。

- 写す前に `personal-public-safety-gate --stdin` に本文を通し、**exit 0 のときだけ投稿へ進む**。
  exit 1 (definite: secret / 実 home path / local pattern が 1 件でもある) と exit 2 (検査エラー:
  local pattern file の regex 壊れ等。本文を検査できていない) はどちらも投稿しない。suspicious (gate は
  exit 0 のまま警告を出す) でも、`publish` は投稿せず exit 1 で止まる (#413)。`--dry-run` で本文と警告を
  人に見せ、人が意図した内容だと確かめたときだけ、その回に stderr へ出た digest を `--accept-warnings <digest>` に
  渡して投稿する (agent が自分の判断で付けない。#1009)。digest は、投稿する本文から先頭の marker の行と直後の空行を
  除いた byte 列の SHA-256 で、確かめた後に本文が変わると一致せず、投稿せずに止まる。`--dry-run` は digest の一致を見ない。
  警告が消える書き換えは照合しない (受け入れる警告が無いため)。
  公開する本文では、誤検知でも `public-safety: allow` (allow pragma) は効かない。gate の stdin mode の決まりで (#1009)、
  該当行を直してから publish し直す。
  **planning tool の URL は local pattern file (`~/.config/agent-tools/public-safety-patterns.local`)
  に domain を置いてはじめて止まる** (gate 本体は public repo なので持たない。不在なら外部 URL は
  素通りする)。packet を運用する machine には先に置く。
- publish は **Claude / 人の操作**。Codex の sandbox からは shell 経由 (`gh` / `curl`) で network に
  届かないので、Codex が自分で packet に書ける立場 (人が Codex の session で作業している等) なら
  packet を書くまで (local で完結) とし、委譲された Codex worker は packet に書かず orchestrator が
  転記する (下記「worker 委譲との関係」)。publish はどちらの場合も Claude か人が行う。ただし
  MCP connector (GitHub app 等) は sandbox の外から GitHub に届きうるので、「network に届かない」を
  write 境界として当てにしない。委譲した worker の write は、起動側が固定の起動形で connector・MCP・rules を
  外して止める (同節)。
- 投稿後に frontmatter の `published` を更新する。resume は `updated > published` を
  「未 publish の追記あり」として表示する。時刻は秒の精度で保存するので、`worker-update` は `published` と同じ秒か
  それより前の時計で書くとき、`updated` を `published` の次の秒にする (pull と同じ。同じ秒だと未 publish の印が
  立たず、pull が写しの古い次の入口を取り込む。#719)。publish は、投稿する内容の `updated` より前の時刻を `published` に
  しない (写しの marker も同じ時刻。前にすると、投稿した後も未 publish と読まれ、後の pull が分岐で止まる)。
- `gh issue comment` が失敗したら、Issue のコメントを読み、今回投稿した本文と同じ self の写しを確かめる。
  比較時は CR LF を LF にそろえ、末尾の改行の数は無視する。読める写しで本文が一致すれば、
  投稿済みとして `published` を更新し、出力に確認した旨を添える。読めて該当する写しが
  無ければ、一時 file を消して投稿失敗として止まる。この場合は再実行できる。
  コメントを読めない場合や、今回の marker を持つ self の写しの形が読めない場合は、成否が分からないため
  一時 file を残して止まる。人が Issue のコメントを見て、投稿されていれば一時 file を packet に移す。
  投稿されていなければ一時 file を消してから再実行する。一時 file が残る間は再実行を止める。

## 写しの取り込み(pull)

`personal-packet pull <issue> [--repo OWNER/REPO] [--dry-run]` は同じ directory の
`personal-safe-gh issue comments` で写しを読み、local packet を新規作成または更新する。
`--dry-run` は同じ検証・merge を行って再構成後の全文を stdout に出し、directory / file を作らない。
worker 委譲時の `pull` は orchestrator が main repository 側で行い、復元した `依頼` を起動 prompt
に写す。委譲された worker は clone 内だけで作業し、packet の編集権限は持たない (下記「worker 委譲との関係」)。

- 採用するのは `author_trust: self` のコメントだけ。先頭の marker の Issue 番号と日時、
  publish が出す packet 見出し (Issue / state / worker)、結果・次の入口のラベルを検証する。
  他 author、marker 無し・破損、別 Issue の写しは採用しない。payload に行頭 `## ` や HTML
  comment がある写し、結果の entry 見出しが規約の形でない写しも除外する。採用できる写しが
  1 件もなければ「写しがありません」で exit 1、packet は変更しない。marker を持つ self の写しを、形が
  読めずに採用しなかったときは、その件数を stderr に出す (本文は出さない。#428)。
- marker の日時で比べ、いちばん新しい self の写しが読めないときは exit 2 で止める。
  同じ最新日時に読める写しがあっても止める。日時自体が読めない marker も新旧を決められないため止める。
  packet は変更せず、`--dry-run` の stdout も空にする。stderr には読めない写しの marker 日時と、
  採用できる最新の写しの日時を出す。本文は出さない。古い読めない写しだけなら件数を出して除外し、続ける。
  Issue コメントを見て、写しを直すか古い写しを使うかは人が決める。
- `結果` は採用した全コメントを `published` の古い順に追記する。entry は見出しと本文で
  識別する。見出しが同じでも本文が異なれば別 entry として追記し、local に同じ見出しの
  複数 entry があっても保持する。見出し・本文が一致する entry は、HTML comment 除去と
  前後空白の strip をした本文が一致するときだけ重複として追記しない。
- **分岐したら止める** (#412): local に未 publish の更新 (`published` 無し、または `updated > published`) があり、
  最新の写しの `published` が local の `published` より新しい (local に `published` が無いときは写しがあれば)
  ときは、両方で書かれているので上書きせず exit 2 で止める (`--dry-run` も同じ)。local を先に publish するか、
  local を退避してから pull するかは人が決める。
- `次の入口` は最新の写しの `published` が local より新しければ上書きする。同時刻・古い写しでは
  local を保つ。state / worker も同じ判断で更新する。最新の写しに次の入口がない場合は空にする。
- `依頼` は既存 local の節を保持し、節が無い場合だけ `personal-safe-gh issue view` の self
  本文から起こす。Issue 本文の行頭 `## ` は 4 空白で字下げし、packet の節境界と区別する。
  本文が withhold されていれば exit 2 で止める。
- title / branch / pr / run / tab / last_run は既存 local を保持する (run / tab / last_run は写しに載らない)。新規 title は Issue の title、state / worker は
  最新の写しから取る。`updated` は local の `updated` と最新写しの `published` の大きい方、
  `published` は採用した最新写しの日時 (同時刻・古い写しなら local の日時) にする。新規 packet
  は両方とも写しの日時にする。未 publish の local は、分岐していなければ写しより新しいので、pull 後も
  未 publish のまま残る。
- 書き込み前に frontmatter と 3 節を読み直して検証する。壊れた local packet、reader 不在・失敗、
  不正な envelope は exit 2。既存 file は一時 file を書き切ってから差し替え、新規 file は
  内容を確定してから作成する。更新先の検査 (置き場の「symlink / tracked の packet は誰も更新しない」)
  に落ちる packet dir / file は更新しない (exit 2。`--dry-run` でも止める)。

self-test は `scripts/tests/packet-pull-test.sh`。`--mutations` を付けると author / marker /
envelope (number / source / repo) / reader への `--repo` 伝達 / `--repo` が無いときの `GH_REPO` の検査 (#528) / merge / 分岐の検出 (#412) / 起動の記録 (`run` / `tab`) と `last_run` の保持 / H2 / frontmatter / 更新先の検査を壊した source に同じ assertions を当て、退行を検出できるか確かめる。
`--latest-mutations` は、最新の読めない写しに関する L01〜L10 の規則を 1 つずつ壊して確かめる。

## tooling(`personal-packet`)

script asset `personal-packet` (配備先は `<tool home>/agent-tools/scripts/personal-packet`、
両 tool に同一 byte) が規約の機械的な部分を持つ。値の受け渡し (Issue 番号 / 本文) は argv /
file で行い、command 文字列へ inline 展開しない。

| command | すること | exit |
|---|---|---|
| `dir` | packet dir を出す (main worktree root に固定。linked worktree からでも同じ) | 0 / 2 (git 外) |
| `list [--json] [--all]` | frontmatter を読んで一覧。既定は open / blocked / review だけ、`--all` で done も。`updated > published` (または未 publish) を `unpublished` で示す。起動の記録があれば `run` / `tab` と `run_status` を出す (text は `[run: <status>]`)。`--json` には `last_run` も出す。`check` が拒む packet (symlink / regular file でない / git で tracked) は中身を読まずに飛ばし、path と理由だけを warning に出す (#412。packet dir が symlink、または tracked かを判定できないときは 1 件も出さない) | 0 / 1 (壊れた packet か、読まなかった packet がある。warning を出し、健全な行は出す) / 2 |
| `check <issue>` | packet を書く前の更新先の検査 (置き場の「symlink / tracked の packet は誰も更新しない」)。通れば packet の path (main worktree の root の実体から組んだもの) を 1 行出す。packet が無い (これから作る) ときも、dir と index を見て通れば出す (file も dir も作らない) | 0 / 1 (拒否。理由を stderr に出す) / 2 (判定できない: git の外・git の失敗・repository / index を選ぶ環境変数の継承・usage) |
| `worker-update <issue> --stdin` | JSON で指定した操作を既存 packet に適用する。digest と前提を検査し、結果を JSON 1 行で返す | 0 / 1 (packet・前提・保存の拒否) / 2 (入力・usage の誤り、check が判定できない) |
| `publish <issue> [--repo OWNER/REPO] [--dry-run] [--accept-warnings <digest>]` | `結果` の最新節 + `次の入口` を marker 付きで合成 → 同じ directory の `personal-public-safety-gate --stdin` に通す → **exit 0 で警告が無いとき** (警告があれば、人が確かめた回の digest を `--accept-warnings` に渡したときだけ。今の本文の digest と違えば投稿しない) `gh issue comment` で投稿 → frontmatter の `published` を更新 | 0 / 1 (gate が止めた、または警告を出した。#413) / 2 (検査できない・gate 不在・gh 不在 / 失敗・入力エラー・更新先の検査に落ちた・`--repo` が無く `GH_REPO` がある) |
| `pull <issue> [--repo OWNER/REPO] [--dry-run]` | self コメントの有効な写しを取り込んで packet を再構成。`--dry-run` は全文を stdout に出す | 0 / 1 (採用できる写しなし) / 2 (最新の写しや marker 日時が読めない・reader / 入力 / 保存エラー・更新先の検査に落ちた・`--repo` が無く `GH_REPO` がある) |

- publish / pull は読む前に `check` と同じ検査を通し、落ちたら読みも投稿も書き込みもせず exit 2 で止まる
  (`--dry-run` でも同じ)。
- publish / pull は `--repo` が無く env の `GH_REPO` が空でなければ、更新先の検査・gate・gh・reader のどれよりも先に
  exit 2 で止まる (`--dry-run` でも同じ。#528)。`--repo` が無いと、publish の `gh issue comment` は `GH_REPO` の
  repo に投稿し、reader (`personal-safe-gh`) は `gh repo view` で current の directory の repo を読む (gh 2.102.0 で
  実測) ので、投稿先と読み先が分かれるため。`GH_REPO` を外すか、`--repo OWNER/REPO` を付けて再実行する
  (`--repo` は gh と reader の両方に渡り、gh の flag は `GH_REPO` より優先される)。
- publish の `--dry-run` は検査までして本文を stdout に出す (投稿も `published` 更新もしない)。
- publish は投稿の前に、合成した写しを pull と同じ読み方で読み直し、読めない形なら投稿せずに exit 2 で
  止まる (`--dry-run` でも同じ。#428)。
- gate が無い・検査できない (exit 2) ときは投稿しない (fail-closed)。gh に到達できない
  (Codex の sandbox 等) ときは exit 2 で止め、Claude か人に publish を渡す。
- frontmatter の `title` に ` #` を含めるときは YAML の comment と区別するため引用符で囲む
  (`title: "Issue #253 の …"`)。
- `published` は行頭の plain な `published: <日時>` 1 行だけを script が書き換える (引用符付き・
  escape・tag 付きの key や重複は投稿前に拒否)。frontmatter に YAML tag (`!!…`) は key にも値にも使わず、key は
  plain scalar だけ (tag 付き・入れ子の key は list で壊れた packet として報告)。packet は UTF-8 で書く (不正 byte が
  あれば list は壊れた packet として報告し、publish は投稿しない)。
- publish は投稿前に更新内容を同じ dir の `.<issue>.md.tmp` へ書き切り、投稿後に rename で差し替える。
  差し替えに失敗したら投稿済み URL とこの一時 file を示して止まる (再実行しない。中身を手で移す)。
  一時 file が既に残っていれば消さずに止まる (片付けてから再実行)。
- packet を書く script は 3 つ (`worker-update`・publish・pull) で、どれも同じ取り決めで書く (#719)。一時 file を
  作り (既にあれば書かずに止まる)、packet が読んだときと同じ byte かを確かめ、違えば書かずに止まり、同じなら rename で
  差し替える。一時 file がある間は、ほかの script は書かない。publish は投稿の前と、投稿の後の差し替えの前の 2 回確かめ、
  投稿の後に変わっていたら、差し替えずに投稿済みの URL を示して止まる (再実行しない。一時 file を消し、`published` を
  手で更新する)。
- agent の書き手は、既存の packet を `worker-update` の操作で書く (#782。下の残る書き手に挙げた、orchestrator による
  `依頼` の文の訂正を除く)。`personal-session-handoff` の追記は `entry`、
  委譲の orchestrator の転記・停止・round・起動の記録・review は、それぞれの操作を使う。`done` も操作で入れる。
  CLI に拒まれたときは直接の編集に戻らず、書く予定だった内容を会話の中の draft に留める (handoff の手順 1.5)。
- この取り決めを使わない書き手とは、最後に確かめてから rename するまでの間 (system call の 2 つの間) が重なりうる。
  この間の直接の編集は、差し替えで消える。ふつうの file の操作では、印を見ない書き手を止められないため。
  この窓は残る (閉じていない)。残る書き手は次のとおりで、どれも script が動いていない間に行う。
  - 人の直接の編集。書き手として残すと決めた (人の判断、2026-11-27。#782)。
  - orchestrator の `依頼` の既存の文の訂正 (足すだけなら `round` を使う)。
  - 回復の手直し: publish の差し替えに失敗した後の `published` の更新と、一時 file の中身の移し替え。人が行う。
  - packet の新規の作成 (下の「resume / handoff との関係」)。

self-test は `scripts/tests/packet-test.sh` (dir / list / check / publish) と `scripts/tests/packet-pull-test.sh`
(pull。上の「写しの取り込み」)。

### worker-update の入力と保存 (#706)

`worker-update <issue> --stdin` は既存 packet の更新だけを行う。
委譲の skill と `personal-codex-worker-run` は、この口で packet を更新する。
`entry` は、委譲していない worker と reviewer の `結果` への追記 (`personal-session-handoff` の手順 1.5) に使い、`done` は、
merge か close の後に orchestrator が入れる (#782)。
呼び出しの許可範囲は従来どおりで、この command の追加で worker の権限は広がらない。

stdin は UTF-8 の JSON object 1 つで、上限は 64 KiB (65,536 byte)。
共通 key は `schema` (整数の `1`)、`operation`、`expected_sha256` の 3 つ。
`expected_sha256` には、更新前の packet の byte 列を SHA-256 で計算した値を渡す。
表記は 64 桁の小文字の hex とする。
未知・重複・不足の key、未知の操作、型の違いは exit 2 で拒否する。

```json
{"schema":1,"operation":"review","expected_sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","pr":123}
```

委譲で使う 5 操作の抜粋を、委譲の skill の `LAUNCH.md` §4 にも置く。`docs/` は配備先に届かないため (#1052)。
抜粋の key と role は、`scripts/tests/codex-worker-wiring-test.sh` が実装と照合する。
上の digest は入力の形を示す例。実際の呼び出しでは現在の byte 列から計算する。
各操作では、共通 key に加えて次の key をすべて渡す。

| operation | 追加の key | 前提 | 更新内容 |
| --- | --- | --- | --- |
| `branch` | `branch` | frontmatter に `branch` が無い | `branch` を追加。`updated` は保持 |
| `run-start` | `run`、`tab`。省略可: `expected_run` | state が open か blocked。run が無いか state が blocked。expected_run があれば現在の run との一致が必須で、open の run も差し替え可 | run と tab を保存し、last_run を削除。blocked なら open にする。worker は codex にする。元が codex 以外なら、結果に今日の `orchestrator/claude` entry で「担当を <元の値> から codex に変えた (Codex の worker への委譲の起動)」と追記する。blocked または担当変更があれば updated を更新し、それ以外は保持 |
| `result` | `run`、`entry`。省略可: `next` | state が open で run が一致 | 結果に今日の worker/codex entry を追記。next があれば次の入口を置換し、無ければ保持。run を last_run に移して tab を削除し、updated を更新 |
| `stop` | `run`、`role`、`entry`。省略可: `next` | state が open で run または last_run が一致 | 結果に今日の role の entry を追記。next があれば次の入口を置換し、無ければ保持。state を blocked にして updated を更新。run、tab、last_run は保持 |
| `round` | `request`、`next`。省略可: `review_entry` | state が open、review、blocked のいずれか | 依頼に request を追記し、次の入口を next に置換。review なら open にし、open と blocked は保持。updated を更新 |
| `review` | `pr` | state が open で run が無い | pr を保存し、state を review にして updated を更新 |
| `entry` | `role`、`entry`。省略可: `next`、`state` | state が open、blocked、review のいずれかで run が無い。`next` か `state` を渡すのは、今の state が open か blocked のときだけ | 結果に今日の role の entry を追記。next があれば次の入口を置換し、無ければ保持。state があればその値にする。updated を更新。run、tab、last_run、pr、branch は保持 |
| `done` | なし | state が open、blocked、review のいずれかで run が無い | state を done にして updated を更新。last_run と pr は保持 |

上の表の「前提」と「更新内容」は、`scripts/tests/exhaustive-decisions-test.sh` が、操作、state、run、last_run、tab、branch、pr、
`expected_run`、`next`、`role`、`state` の値の全部の組で実装と照らします (#762・#782)。壊れた packet (run・last_run・tab が空や文字列でない、制御文字を含む、run と last_run が絶対 path でない、両方がある) は、どの操作でも
`invalid_packet` で拒みます。表を変えるときは、この test の期待値も変えます。

`run-start` の `expected_run` は、空の結果の再実行で使う前提です。
不一致なら `precondition` (exit 1) で保存しません。省略時の条件は変わりません。
空の結果かどうかは caller が検査します。

`result` と `stop` の `next` は、起動の後に依頼が変わった結果を転記するときに省きます。
回収した結果は起動のときの依頼の分だけを満たすので、足した依頼の次の入口を残すためです (#719)。
`personal-codex-worker-run collect` が、依頼を比べて省きます ([codex-worker-run](codex-worker-run.md) の「依頼の照合」)。

`round` の `review_entry` があれば、結果の末尾に当日の日付と `reviewer/claude` の entry を足します。
本文の検査は `entry` と同じです。省略時は結果の節を保持します。

`entry` と `done` は、委譲した worker の起動の記録 (`run`) がある間は拒みます (`precondition`)。その回の結果は `result` か
`stop` で書き、回収が持つ digest を途中で変えないためです (#782)。
`entry` で書けるのは `結果`、`次の入口`、`state`、`updated` だけです。reviewer の role では `結果` への追記だけで、`next` か
`state` を渡すと `invalid_input` (exit 2) で拒みます (上の書き手の表)。
review の packet には結果への追記だけを受け、`next` と `state` を渡すと `precondition` で拒みます。review から open に戻すのは
`round` で、PR を出して review にするのは `review` です。PR を出した worker は、open のうちに `entry` で結果と次の入口を書いてから、
`review` で review にします。
`entry` の `state: open` は、自分で作業する worker が blocked から戻すときに使います。委譲した worker の再開は、今までどおり
`run-start` で戻します (上の「blocked からの再起動」)。
CLI が確かめるのは、role の値と state と起動の記録までです。呼んだ agent が本当にその役割か、`done` の前に merge か close を
したかは確かめません。それは呼ぶ側の手順の責任です。

`pr` は正の整数。それ以外の追加の値は文字列とし、次の検査を通す。

- `run` は絶対 path で、制御文字、`"`、`\` を含めない。
- `tab` は `#<issue>` と一致させる。
- `branch` は空白と制御文字を含めず、`git check-ref-format --branch` を通る branch 名にする。
  履歴を展開する `@{-1}` などの表記は使わない。
- `role` は、`stop` では `worker/codex` か `orchestrator/claude`。`entry` では `worker/claude`、`worker/codex`、
  `reviewer/claude`、`reviewer/codex` のどれか。orchestrator の結果は `stop` に限り、human の役割は agent が名乗らない。
- `entry` の `state` は `open` か `blocked`。
- `entry`、`request`、`next` は空でない本文とする。
  改行と tab 以外の制御文字、行頭の `## `、`<!--`、`-->` を含めない。
  `### YYYY-MM-DD 役割/agent` の entry 見出し行も含めない。
  publish と pull が区切りに使う `**次の入口**`、`**結果 (最新節)**` だけの行も拒否する。
  判定は改行を除いた行の完全一致とする。

保存前に `check` と同じ検査を行う。packet が存在し、digest が一致することも確かめる。
frontmatter は `list` の parser、本文は既存の節の切り方で読み、固定の 3 節を要求する。
frontmatter は行頭の plain な `key: value` の 1 行単位で更新する。
key の重複は全 key で拒否する。既存 parser が拒む tag などの形も引き続き拒否する。
更新・削除する key では、引用された key、escape、anchor、入れ子、複数行の値を拒否する。
更新しない値の複数行や plain な値の `\` は保持する。
そのため、`pull` の `YAML.dump` が長い title を折り返した packet も更新できる。
本文の comment の対応は最初の見出しより前も含め、全体と各節で検査する。
対象外の key、comment、節は byte 単位で保持する。
更新する値の後ろの空白と行末 comment も byte 単位で保持する。key を削除するときは行ごと消す。
`run`、`last_run`、`tab` は double-quoted で保存する。
`updated` は local の ISO 8601 (秒まで、offset 付き)、entry の日付は local の日付を使う。

更新後の内容を同じ parser で読み直し、対象外の key と節が変わっていないことを検査する。
`write_sibling` で同じ directory の一時 file に書き切る。
rename の直前に更新先と digest を再検査してから差し替える。
失敗したときは今回作った一時 file を片付け、既存 packet を上書きしない。
先に一時 file があった場合は、それも変更せずに止まる。
直前の検査から rename までの間の変更を排他する仕組みではない。

stdout は JSON 1 行。成功時は exit 0 で次の形を返す。
`updated_changed` は読み取った更新前後の `updated` が異なるかを示す。
同じ秒に更新した場合は `false` になることがある。

```json
{"ok":true,"issue":7,"operation":"review","state":"review","sha256":"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef","updated_changed":true}
```

失敗時は `{"ok":false,"reason_code":"…","reason":"…"}` を stdout に出す。
stderr にも人向けの診断を 1 行出す。本文の `entry`、`request`、`next` はどちらにも出さない。
`reason` は失敗の種別ごとの固定文とし、入力の key 名を含むことがある。
`reason_code` と exit は次のとおり。

| reason_code | exit | 意味 |
| --- | --- | --- |
| `usage` | 2 | command の引数が不正 |
| `invalid_input` | 2 | JSON の形、key、型、値が不正 |
| `input_error` | 2 | 入力処理などで想定外の例外が発生 |
| `check_rejected` | 1 | 更新先を `check` が拒否 (symlink、tracked など) |
| `check_error` | 2 | 更新先を `check` で判定できない |
| `missing_packet` | 1 | 既存 packet が無い |
| `digest_mismatch` | 1 | 保存前か差し替え直前の digest が不一致 |
| `precondition` | 1 | 操作の state や起動記録の前提が不成立 |
| `invalid_packet` | 1 | 既存 parser、節、comment、更新対象の行、更新後の保持の検査で拒否 |
| `stale_temp` | 1 | 前回の一時 file が残っている |
| `write_failed` | 1 | 一時 file の保存や rename などに失敗 |

新規 packet は作らない。self-test は `scripts/tests/packet-worker-update-test.sh`。

## resume / handoff との関係

- `personal-resume-project`: cwd が repo と一致する herdr agent (種別 / 状態) と、この repo の
  packet 一覧 (open / blocked / review) を workspace 節として出す。起動の記録 (`run`) のある packet は
  `run_status` で分けて「起動済み・未回収」と出す (`state: blocked` なら「停止中」)。委譲した worker は repo の
  外の clone を cwd にして動くので herdr agent の一覧には出ない。`unfinished` の packet の worker は、
  `#<Issue 番号>` の tab の worker の pane の foreground に `codex` がいるかで見る (#423。手順は resume skill)。
  herdr が無い / server が止まっていれば packet 一覧だけに縮退する。tab ↔ Issue の対応規約 (worker の tab は
  `#<Issue 番号>`) は [herdr-operations](herdr-operations.md)。
- `personal-session-handoff`: workspace 単位の索引 file は作らない (packet から導出)。役割は
  packet の `結果` / `次の入口` を `worker-update` の `entry` で更新 (常時。local で agent 所有なので authorization は要らない。
  ただし `check` に落ちる packet と、CLI に拒まれた更新は書かず、更新の内容を会話の中の draft に留める。置き場の規則と #782) →
  publish (write-authorized のとき) → planning tool (write-authorized のとき、project 単位の判断だけ)。
- 既存の open Issue は packet 化しない。着手する Issue から orchestrator が起こす。新規の作成は `worker-update` を通らない
  (既存の packet だけを更新する)。pull の新規の作成は link を使い、既にある file を上書きしないが、orchestrator が後から
  同じ path に直接作ると、pull が取り込んだ内容が消える。作るときは、既にあれば書かない形 (shell の noclobber など) で
  作る (#782)。`依頼` の初めの記述と割当の記録 (`personal-project-operating-loop` の「記録」) は、作成と同時に書く。

## worker 委譲との関係(#254)

orchestrator (Claude) が packet を Codex の worker に委譲するときの、packet 側の規約。起動の
機械的な手順は `personal-codex-worker-run` が持ち、委譲 skill `personal-codex-worker` が呼び出す。
後始末は skill に残す。ここには packet に現れる約束だけを置く。
以下の更新は `worker-update` の検査を通った場合に行う。
照合・退避・転記の更新前の失敗なら、state と起動記録を保持する。
更新後の再読込で失敗する場合もあるため、packet を読み直して適用済みの操作を確かめる。
停止後の state と回復は、委譲 skill の [RECOVERY.md](../shared/skills/personal-codex-worker/RECOVERY.md) の表に従う。

- **authorization と scope**: 起動 prompt が authorization、packet の `依頼` が scope (上の信頼
  モデルと同じ)。brief には `依頼` を要約せず verbatim で写す (orchestrator 著なので trusted。
  要約は drift の元)。
- **作業場所**: Issue ごとの **local clone** (orchestrator が main から `git clone --no-hardlinks` して
  branch を切る。`--no-hardlinks` は必須で、既定の local clone は object を main と hardlink で共有するので
  分離が成り立たない)。packet dir は main worktree の root のまま (置き場の規則どおり) で、gitignore されているので
  clone には含まれない。worker の書込先は **その clone の中だけ** (一時 file を置く `$TMPDIR` の下を除く) で、main の Git 管理領域も packet dir
  も含めない。worker の commit は orchestrator が main へ `git fetch <clone> <branch>:<branch>` で
  回収する (network 不要)。起動側は **その clone の git dir (`<clone>/.git`) だけ**を sandbox の
  writable roots に足す (`workspace-write` は workdir の内側でも `.git` を保護するため。実測)。
  main の Git 管理領域は足さない (preflight が orchestrator 自身の repository と linked worktree、`.git` の中に
  hardlink で共有された file がある clone (#431) を拒否する)。
  linked worktree を使わないのは、worktree の git dir が main 側 (`<main>/.git/worktrees/<n>`) にあり、
  `workspace-write` の sandbox の writable roots に入らないため (codex 0.154.0 で実測。`git add` が
  index と objects の両方で `Operation not permitted` になる)。`--add-dir <main>/.git` で通るが、
  それは main の objects / refs / 他 worktree の index / config を worker に開けるので採らない。
  clone は identity が効く場所 (置き場で identity を切り替える設定を使っているなら、その context の
  中) に切る。外に切ると user.email が空になり commit が fail-closed で落ちる。
- **worker の権限境界**: packet の編集、GitHub への write (Issue / PR の操作、push)、別 agent の
  起動、clone の外への書込 (一時 file を置く `$TMPDIR` の下を除く) は worker がしない。起動側は Codex の approval policy を「承認を求める
  操作は失敗する」側に固定する。これで止まるのは承認を求める操作だけなので、起動側は固定の起動形
  (launch argv。`--ignore-user-config --ignore-rules --disable apps` など) で user config・account 側の
  connector・MCP server・rules を外して起動する。委譲 skill の preflight が起動前に確かめるのは、その起動形に
  要る CLI の flag と feature 行が在ることまでで、承認設定は読まない。外した結果の実際の tool surface は、
  起動の実測 (acceptance probe) で確かめる (正本は `personal-codex-worker` の §2 と preflight)。worker は作業単位ごとに
  commit し、自分を示す `Co-Authored-By: Codex …` trailer を付ける (commit-msg の gate が検査する)。
- **結果の転記**: worker は最終 message に到達点 / 判断 / 未完 / 停止理由 / commit 一覧 /
  次の 1 アクション (`次の入口` の転記元) を書き、orchestrator がそれを `結果` に
  `### <日付> worker/codex` として転記し、`次の入口` を最終 message の「次の 1 アクション」から
  写す (転記前に `personal-public-safety-gate --stdin` を通す。止めた finding が `home-path` だけなら、
  orchestrator が local の path を repo 相対や `<home>` などに置き換えた版を通し直して転記し、その旨を
  注記する。それ以外は転記せず人に見せる。手順は委譲 skill の §6、#326)。worker が止まっている (質問・失敗・
  limit) なら、必要な検査を通した collect の stop が `state: blocked` にする。
  質問は検査した本文を転記し、失敗と limit は snapshot 照合後に変更を退避する。有無で変わる
  のは記録の出所だけで、最終 message があればこの転記 (`worker/codex`)、無ければ下の「停止」の手順で
  orchestrator が書く (`orchestrator/claude`)。
- **起動の記録** (`run` / `tab`、#315): orchestrator は worker を起動する前に packet の frontmatter へ
  書き、起動する前に確かめる (同じ Issue に記録があれば、その run を回収するか人に確かめる。別の Issue の
  未回収の記録も「worker 1 つ」のために見る)。完了の転記が済んだら `run` を `last_run` に移して `tab` を消し
  (#325)、`state: blocked` の間は停止した記録として残す。書く時点・消す時点の正本は [herdr-operations](herdr-operations.md) の「起動の
  記録」、手順は委譲 skill。
- **PR**: orchestrator が PR に含まれる追加 commit (base OID から head までの
  `git log <base-oid>..<head-oid>`。共有祖先は含めない) の trailer がすべて Codex のみであることを
  確認し、続けて公開する内容 (累積差分・各 commit の差分・全 commit の message・各 commit の author と committer・branch 名・
  PR の題名と本文) を
  public-safety の gate に通して、exit 0 で警告が無いときだけ push し、PR を作る (#413。警告が出たら人に見せて
  判断を仰ぐ。手順は委譲 skill の §7 と `LAUNCH.md` §9)。gate が無い・exit 0 でないとき
  (`Blocked at: public-safety`) は push も PR 作成もせず、packet は open のまま置く (既に review なら保持)。
  `stop` は記録せず、区分と理由と人の次の手を返却の Next step に書く。直した後に `check` をやり直す。
  packet に `pr:` と `state: review` を入れるのは orchestrator (PR を出した側)。
- **停止 (limit / 途中終了 / 質問)**: 最終 message が無い停止では worker の記録が残らないので、
  `collect` が `### <日付> orchestrator/claude` で固定の停止区分、exit、退避 file 名を書く。
  最終 message が書式と gate を通る場合は、上の転記を使う。
  質問は検査した本文の stop、終了失敗と limit は照合・退避後の stop が成功したときに `state: blocked` にし、
  `次の入口` に続きの入り方 (下記) を書く。終了失敗と limit の uncommitted な変更は
  staged / unstaged / untracked をすべて run directory に退避し (staged と unstaged は patch、
  untracked は file の写し)、その path を記録する。復元を確認するまで clone を消さない。
  orchestrator が代わりに commit しない (trailer が Claude になり author が混ざる)。自動で再起動
  しない (limit の reset を待つ。残量の扱いは `personal-project-operating-loop` の「割当」)。続きは同じ branch を
  Codex が続ける (同 author なので同じ PR)。
  Claude が続けるなら新しい branch + 新しい PR (author の交代)。
- **非対称**: 委譲は Claude → Codex の一方通行 (運用規則)。根拠として実測しているのは、Codex の
  sandbox から herdr の socket に届かないこと (#251) までで、Codex 側から Claude を起動する経路は
  持たない。Codex が worker のとき、review や次の worker の起動は Claude か人が行う。同時に
  走らせる worker は orchestrator session あたり 1 つ (並列の範囲は
  [herdr-operations](herdr-operations.md) の「1 + 1」)。

### 1 つの Issue を複数の PR に分けるとき (#983)

Issue 1 件につき packet は 1 つで、`branch` と `pr` はそれぞれ 1 つだけ記録する。
merge 後に `done` にした packet は開き直せないので、worker に渡す PR 1 本ごとに Issue 1 件と packet 1 つを用意する。

- 着手前に分けるなら、元の Issue を親として残し、PR ごとに子の Issue を作る。
  子の番号で packet を作り、親の番号では worker を起動しない。
- 元の Issue の packet で 1 本目を進めてから分けるなら、その packet で review、merge、`done` まで進め、残りを子の Issue に分ける。
  1 本目は途中の PR なので、本文に親を閉じる `Closes` は書かない。既に書いていれば merge 前に削除する
  ([work-markers](work-markers.md) の「2. Issue との紐付け」)。

子の Issue には、親の番号、受け持つ範囲、受け入れ条件、先に PR を merge する必要がある Issue の番号を書く。
worker は GitHub も親の packet も読めないので、作業に必要な情報は子の packet の `依頼` にすべて書く。
子の Issue や packet を作っても、起動の許可にはならない (委譲 skill の §1)。

同時に動かす worker は session あたり 1 つ ([herdr-operations](herdr-operations.md) の「数え方」)。
前の PR の変更を使う子や同じ file を変える子は、前の PR が merge されてから `launch` する。
子ごとに新しい branch 名を使う。`launch` が main worktree で `origin/main` を取り直し、その先端から branch を作るので、前の変更が入る。

1 本目の clone を使い回すと、squash merge 前の commit に次の変更を積むことになり、main と履歴が食い違う。
子は Issue 番号が違うため、clone も tab も別に作られる。前の packet が `done` になり、人が後始末を明示したときだけ、
前の tab を閉じて clone を退避する (委譲 skill の §9)。後始末を待たずに次の子を起動してよい。

子の Issue がすべて閉じたら、親の受け入れ条件を満たしたことを確認してから親を閉じる。

## 関連

- #251 (umbrella: herdr 前提の運用形) / #253 (この規約) / #291 (pull) / #254 (委譲 skill) /
  #255 (割当規則) / #256 (並列運用と pane / tab)
- [git-hook-gates](git-hook-gates.md) (public-safety gate の stdin mode) /
  [publication-safety](publication-safety.md) / [herdr-operations](herdr-operations.md) (並列・tab /
  pane・dashboard・通知)
