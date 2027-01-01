# herdr 前提の運用 (並列・tab / pane・dashboard・通知)

herdr (terminal workspace manager) の上で、複数の作業単位を同時に進めるときの運用規則です。umbrella
#251 で決めた運用形を、#256 で並列の範囲・tab / pane の命名・dashboard・通知まで詰めました。

この doc が持つのは運用の約束だけです。packet に現れる約束は [agent-packets](agent-packets.md)、worker
委譲の機械的な手順は `personal-codex-worker` skill、担当の振り分けは `personal-project-operating-loop`
の「割当」が持ちます。

## 単位 (前提)

#251 で決めた単位をそのまま使います。

- 1 project = 1 workspace、1 作業単位 (Issue / PR) = 1 tab、1 役割 = 1 pane。役割 (orchestrator /
  worker / reviewer / verifier) は agent の種類 (Claude / Codex) から切り離す。
- 1 PR = 1 author (途中で交代しない)。自動の委譲は Claude → Codex の一方通行。
- herdr の CLI と agent は server (machine) ごとに閉じる。machine をまたぐ受け渡しは packet の
  publish / pull で行う。

## 並列の範囲 (1 + 1)

同時に動く作業単位は、**workspace (= project) ごとに、agent の種類ごとに 1 つまで**です。orchestrator の
Claude が自分の担当の作業単位を進めている間に、Codex の worker が別の作業単位を進めます。

上限は workspace ごとに数え、machine 上の別の workspace の作業単位とは合算しません。orchestrator の
session は workspace ごとにあり、`personal-codex-worker` の「orchestrator の session あたり worker 1 つ」も
その単位です。別の workspace で同時に進めている分の残量の減りは、割当 (#255 / #344) で読む週 / 5h の
残量に表れるので (枠のある tool のとき)、枯渇の確認 (割当の規則 2) で吸収します。

この範囲にする理由:

- 割当 (#344) では実装の既定が Claude で、Codex の worker は人が明示したときと Claude の枠が枯渇した
  ときだけ。同じ種類の worker を 2 本走らせると、その系統の枠だけが倍の速さで減る。
- 個人 project では、条件を満たした PR を agent が merge する (運用 instruction の「個人 project の GitHub の操作と merge」。#563)。
  許可の規則そのものを変える PR の merge は人が行うので、その PR の流量は人の側で詰まる。
- 実績は worker 1 本の委譲だけで、それを超える運用は検証できていない。

数え方:

- 数えるのは **branch / PR を持つ単位**。session の中の subagent、workflow / ultracode の fan-out、
  Codex 内部の multi_agent は、親の作業単位の一部として数えない。
- subagent であっても、自分の branch と PR を作るなら 1 つの作業単位として数える。実装を複数の PR に
  分ける fan-out は、1 枠の中で順番に出す (前の PR が review に入ってから次を出す)。
- review・監査・調査のような read-only の fan-out は、何本走らせても数えない。
- subagent と ultracode は親と同じ枠を使う。割当では予定の消費を差し引かず、枠が実際に枯渇したときだけ
  割当の規則 2 で扱う。

**未検証**: 同じ種類の worker を複数同時に走らせる N 並列は、この doc の範囲に入れていません。1 + 1 は、
#309 (Codex の worker の初めての PR) で初めて回し、#310 (PR #323) で、tab の起動と起動の記録を含む通常の起動と
回収の経路を実地で確かめました。その後も worker の委譲を回しています。orchestrator が終わった後の再開と、二重の
起動の防止は、まだ実機で通していません (下の「dashboard」の節の「起動の記録」と、受け入れの記録の `resume`)。N 並列は、必要に
なったら別の Issue にします。

## tab と pane

- **worker**: orchestrator が起動時に `#<Issue 番号>` の tab を作り、応答の `.result.root_pane` の pane を
  `worker-<Issue 番号>[-r<round>]` と名付けて、そこで worker を動かす (ID は応答の JSON から読み、推測しない。
  command の契約は `docs/codex-worker-run.md`、flag の境界は `personal-codex-worker` の SKILL.md §2)。worker は 10 分以上動くので、orchestrator が
  別の作業単位を進める tab と分ける。同じ Issue の
  2 回目以降の起動 (review の修正 round、停止からの再開) は、残っている `#<Issue 番号>` の tab に
  `-r<round>` の pane を足す (作業単位ごとに tab は 1 つ)。
- review の pane は、呼び出し元 (orchestrator) の tab の右の列に置きます (1 役割 = 1 pane)。
  監査・反証・相談も同じ列に置きます。置き場は呼び出し元で決まるので、orchestrator の tab になります。
  reviewer は PR の author で決まります
  (正本は `personal-review-request` の「レビュアーの決定」)。
  - Claude が書いた PR と、OpenCode が Anthropic 系の model で書いた PR (`opencode(anthropic)`) は、Codex
    が review します。呼び出し元の tab の右の列の pane で Codex を動かします。
  - Codex が書いた PR と、OpenCode が OpenAI 系・その他の model で書いた PR (`opencode(openai)` /
    `opencode(other)`) は、orchestrator の Claude が自分の pane で review します。pane は増えません。

  OpenCode の PR は人が起動した OpenCode の作業単位で、orchestrator の作業単位とは限りませんが、置き場は
  同じく orchestrator の tab です。review は短時間 (1〜5 分) で終わるので、列の pane で動かし、成功
  したら閉じます (`personal-codex-review`)。明示的な second opinion (Codex の PR を Codex が見る) も同じく
  呼び出し元の tab の右の列に置き、1 + 1 の枠の外の補助として扱います。

  列の候補は、呼び出し元と同じ tab の `review-` / `audit-` で始まる label の pane です。
  候補が無ければ呼び出し元を右に分割し、元の横幅の 60% を保ちます。
  候補があれば高さが最大のものを下に分割します。同じ高さなら pane list の順で最初を選びます。
  command と JSON の読み方は `personal-codex-review` の `LAUNCH.md` と
  `personal-repo-audit` の `CODEX-LAUNCH.md` に従います。`pane list` / `pane layout` の失敗や
  応答の形が違う場合は呼び出し元を右に分割し、そのことと理由を結果に 1 行書きます。
  同時起動や探索の失敗では列が 2 つできる場合があります。列の pane がすべて閉じると元の幅に戻ります。
  user が自分の pane に `review-` / `audit-` で始まる名前を付けた場合も、列の候補とみなします。
- **命名** (正本はこの表。review の pane の名前は `personal-codex-review` の LAUNCH にも同じ形で書く):

  | 対象 | 名前 | 例 |
  | --- | --- | --- |
  | worker の tab | `#<Issue 番号>` | `#291` |
  | worker の pane | `worker-<Issue 番号>[-r<round>]` | `worker-291-r2` |
  | review の pane (PR の review) | `review-<PR 番号>` | `review-312` |
  | review の pane (PR の無い対象) | mode ごとに、base は `review-<head の OID の先頭 7 文字>`、commit は `review-<対象 commit の OID の先頭 7 文字>`、uncommitted は `review-uncommitted` | `review-f6765af` / `review-uncommitted` |

- 名前を付けたり閉じたりするのは、**自分が作った tab と pane だけ**です。人の tab (orchestrator 自身が
  いる tab も含む) の名前は変えません。自分が作った tab かどうかは、tab を作ったときに記録した tab ID
  (応答から取って run dir に置く) と一致し、かつ pane がすべて `worker-<Issue 番号>[-r<round>]` の名前で
  あることの両方で確かめます (命名だけでは人が同じ名前を付けた tab と区別できない)。記録を辿れない
  (別の session で run dir が分からない) ときや、確かめられないときは触らず人に渡します。session を
  またいで記録を辿る口は、packet の起動の記録 (`run`、#315) と、転記の後に残す最後の run dir
  (`last_run`、#325) です。
- worker の tab を閉じるのは、packet が `done` になった後に、人が後始末を明示したときだけです (clone を退避先へ
  移すのと同じ時点。`personal-codex-worker` の後始末モードで、確認の手順は同 skill の `LAUNCH.md` §11)。`done`
  になっただけでは閉じません。止まっている間 (`blocked`) と、上限時間を超えて走っている間 (RUNNING) は、調べられる
  ように残します。worker が成功した後も pane は閉じず (出力は `pane.log` に保存)、後始末で tab ごと閉じます。

## dashboard (毎回導出する)

- 「今どの作業単位がどの状態で、誰が動いているか」の正本は、packet と herdr の状態です。
  `personal-resume-project` の workspace 節が、毎回この 2 つを突き合わせて出します (#253 で決めた
  「workspace 単位の索引 file を作らない」のまま)。herdr の状態は agent 一覧 (cwd がこの repo) で見ますが、
  委譲した worker は repo の外の clone を cwd にして動くので、下の命名の tab / pane と、その pane の
  foreground に `codex` がいるかで見ます (#423)。
- herdr 側で常に見えるのは、agent panel (`agent_panel_sort = "priority"` なら注意が必要な順に並ぶ) と、
  上の命名による tab / pane の名前です。1 + 1 の規模なら、どの pane が何の作業単位かはこれで分かります。
- herdr の sidebar に状態を送る仕組み (pane / workspace の metadata token を report して表示する) は
  入れません。理由:
  - 状態が変わるたびに report が要り、1 回漏れると表示と packet がずれる (索引 file を作らないのと
    同じ理由)。
  - token の表示は最大 24 時間で消える。
  - 何をどの行に出すかを決める herdr の config は dotfiles の管轄で、agent-tools からは触らない。
- **起動の記録** (実装は #315): orchestrator は worker を起動する**前に** (run dir と run script が
  そろった時点で)、packet の frontmatter に `run` (run dir) と `tab` (tab の名前 `#<Issue 番号>`) を
  書きます。
  - 起動に失敗して人に渡す (`launch-path`) ときも消しません。人がその run script を実行するためです。
  - 転記が済んだら `run` の値を `last_run` に移し、`run` と `tab` を消します (#325)。
    worker の停止を記録して blocked にした間は run を残します。退避物の有無は file で確かめます。
    照合失敗などの state と回復の順は、`personal-codex-worker` の `RECOVERY.md` の表に従います。
  - 人が pane と process を確かめ、起動記録の破棄を決めたら、指揮役は理由を entry に書きます。
    `worker-update stop` で blocked にし、run を残します。`launch` の `run-start` が open に戻し、新しい run に置き換えます。
    対象は、生存していないと人が確かめた RUNNING の run、未起動の hand-off、終了後の snapshot 照合で止まった run、
    人手実行の1回目で結果が空だった run です。
    詳細は `personal-codex-worker` の `LAUNCH.md` §3。frontmatter や clone の変更を手で消しません。
  - `last_run` は起動の記録ではなく、前の run の成果物 (clone の `.git` の snapshot、tab の `tab-id`) を別の
    session からも辿るための口です。次の起動で `run` を書くときに消し、`done` の後も残します (tab を閉じる
    ときに使う)。`run` と同時には置きません。
  - resume は `run` を見て「起動済み・未回収」(`state: blocked` なら「停止中」) と出し、orchestrator は新しく
    起動する前に `run` を確かめます (`last_run` は未回収の印ではありません)。
  - `run` があるのに、その run の `done.txt` も、生きている worker の process も確認できないとき (起動の
    直前に止まった、落ちた、判定できない) は、自動で起動し直さず人に確認します。

  これで、orchestrator の session が起動の前後や worker の途中で終わっても、二重に起動せず、次の
  session が回収できる設計です。この流れを実機で通したかは、受け入れの記録 ([acceptance-records](acceptance-records.md)
  の `resume`) で追います (2026-11-28 の時点では未記録)。`personal-packet` は `run` / `tab` を解析し、`list` に run dir の状態
  (`run_status`: `finished` / `unfinished` / `missing`) を出し、publish / pull で保持します (書式は
  [agent-packets](agent-packets.md))。worker の起動手順 (`personal-codex-worker`) が起動の前に書いて
  起動の前に確かめ、resume (`personal-resume-project`) が「起動済み・未回収」(`state: blocked` なら「停止中」) を
  出します。

## 通知

- 独自の通知 (`herdr notification show`) は入れず、herdr の組み込み通知に任せます。組み込み通知は、
  agent の状態変化を toast / OS の通知で知らせます。background の workspace では音も鳴らす想定です (音は実機で
  確かめていない。確かめたのは、下の前提の OS の通知が届くことだけ)。
- 根拠: orchestrator (Claude) が人を必要とするとき (merge の確認、停止の報告、質問) は、必ず turn を
  終えて返答を待ちます。これは Claude の pane の状態変化なので、組み込み通知が出ます。worker の完了は
  orchestrator が待っていて自動で続けるので、人に知らせる必要はありません。
- **前提**: Claude の pane が turn を終えたときに、OS の通知が実際に届くこと。組み込み通知の配信は herdr の
  config (`[ui.toast]` の `delivery`) 次第で、既定は `off` です (config は dotfiles の管轄)。2026-11-28 に、
  `delivery = "system"` の設定で、Claude Code 2.1.332・herdr 0.9.5 で届くことを人が確かめました。版が変わったら
  確かめ直します (受け入れの記録 [acceptance-records](acceptance-records.md) の `notify`。doctor が版の変化を知らせる)。
- 通知は気づくきっかけで、記録ではありません。見逃しても、agent panel、packet の `state`、PR の状態、
  残った tab / pane、packet の `run` から後で検知できます。
- 組み込み通知で拾えない event が実際に見つかったら、そのときに `notification show` を足します (どの
  event にどの sound を当てるかも、そのときに決める)。

## 関連

- #251 (umbrella: herdr 前提の運用形) / #256 (この設計) / #315 (起動の記録) / #316 (worker を tab で
  起動)
- [agent-packets](agent-packets.md) (packet の規約、worker 委譲との関係) /
  [codex-review-launch](codex-review-launch.md) (review の herdr 経由起動)、[codex-launch](codex-launch.md) (起動と回収の script)
