# personal-codex-worker の停止後の回復

`personal-codex-worker-run` が `BLOCKED` か `RUNNING` を返したときに読む。通常の手順は `SKILL.md` と `LAUNCH.md` に従う。
回復に要る手順と書式は、この skill の directory の file と、配備済みの script の `--help` と出力だけで読めるようにしてある。
契約の背景は agent-tools の `docs/codex-worker-run.md` にある。配備されない file なので、回復の手順からは指さない。

run directory (表の run dir) は、`${XDG_STATE_HOME:-$HOME/.local/state}/agent-tools/worker-runs/<issue>.<6 桁の hex>` にある。
`worker-runs` と run directory の mode は 0700 で、worker が書ける場所 (clone、`/tmp`、`$TMPDIR`) の外に置く。
packet の更新は、`LAUNCH.md` §4 の表の形で `personal-packet worker-update` に渡す。

## 停止後の state と回復 (正本)

この表は `BLOCKED` と `RUNNING` の全区分を扱います。
`phase` は止まった処理、`blocked_at` は停止区分です。`-` は JSON に key が無いことを示します。
通常は exit 1、`input` は exit 2、`RUNNING` は exit 3 です。
`io` は予期しない例外を、処理中の区分で返す共通の経路です。
同じ行に並べた subcommand は、それぞれ独立した区分として数えます。

「保持」は呼出し前の state と記録を変えない意味です。open とは限りません。
表の「同じ subcommand」は原因を直した後だけ使います。RUNNING では process を止めません。
packet の検査前に止まる場合は、state や記録の有無自体を確かめられていません。
`packet.written` には branch の保存を含みません。書込の成否が不明なら必ず再読込します。
表の回復は現在の依頼で許可された範囲だけで行います。許可や前提が足りなければ人に返します。

| subcommand | status | blocked_at | reason_code | 停止後の state・記録・書込 | 次に誰が何をするか | 回復の手順 |
| --- | --- | --- | --- | --- | --- | --- |
| `check` | `BLOCKED` | `authorization` | `input` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | 引数を直して同じ subcommand。exit 2、packet の書込なし |
| `check` | `BLOCKED` | `authorization` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `check` | `BLOCKED` | `fetch` | `clone-command` | open または review / last_run を保持。書込なし | 人が git の失敗と clone の状態を確認 | 照合済みの clone の原因を直して check。clone を作り直すなら snapshot の回復手順 |
| `check` | `BLOCKED` | `fetch` | `clone-dirty` | open または review / last_run を保持。書込なし。clone の変更は保つ | 指揮役が残った変更の内容を確認。push を止め、add も commit もしない | 続ける変更なら、許可された修正 round で worker に commit させ、launch、collect、check。無関係な file なら、人が確かめて片付けてから、同じ last_run で check |
| `check` | `BLOCKED` | `fetch` | `clone-head` | open または review / last_run を保持。書込なし。clone は保つ | 人が clone の HEAD と branch の先端を確認。指揮役は push を止める | 作業を branch に載せるなら、許可された修正 round で worker に branch へ戻して commit させ、launch、collect、check。状態を読んだ後に branch が動いたなら、由来を確かめて check |
| `check` | `BLOCKED` | `fetch` | `fetch` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `fetch` | `io` | open または review / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `check` | `BLOCKED` | `fetch` | `snapshot-mismatch` | open または review / last_run を保持。書込なし | 人が snapshot の由来と保存すべき変更を確認。clone に git を実行しない | state と last_run を保つ。由来を確認して照合可能なら check。clone を退避して作り直すなら、許可された round、launch、collect、check |
| `check` | `BLOCKED` | `launch-record` | `check-record` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。`collected-head` が無い run (古い版で回収した) は、許可された依頼で launch、collect をやり直す。前提が揃うまで人に返す |
| `check` | `BLOCKED` | `launch-record` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `check` | `BLOCKED` | `launch-record` | `packet-check` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `check` | `BLOCKED` | `launch-record` | `packet-list` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `check` | `BLOCKED` | `launch-record` | `request-changed` | 状態・run / last_run を保持。書込なし | 指揮役が、変わった依頼を読む | 許可された依頼なら launch、collect をやり直して check。起動のときの文面に戻せるなら、戻して check |
| `check` | `BLOCKED` | `launch-record` | `request-unrecorded` | 状態・run / last_run を保持。書込なし | 人が last_run の由来を確認 | 古い版で起動した run なら、許可された依頼で launch、collect をやり直して check。記録を手で作らない |
| `check` | `BLOCKED` | `preflight` | `gh-repo` | 状態・run / last_run を保持。書込なし | 人が GH_REPO を確認 | 人が env を直し、同じ subcommand |
| `check` | `BLOCKED` | `preflight` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `check` | `BLOCKED` | `public-safety` | `destination` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `public-safety` | `gate-warning` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 人が gate-publish.err と gate-publish.stdin を確かめて公開を認めたときだけ、その回の digest を --accept-warnings に渡して check。stop は記録しない |
| `check` | `BLOCKED` | `public-safety` | `io` | open または review / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `check` | `BLOCKED` | `public-safety` | `marker` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `public-safety` | `merge-commit` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `public-safety` | `publish-gate` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `public-safety` | `publish-material` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `public-safety` | `style` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `check` | `BLOCKED` | `trailer` | `io` | open または review / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `check` | `BLOCKED` | `trailer` | `trailer` | open または review / last_run を保持。書込なし | 人が診断と公開内容を確認。指揮役は push を止める | 「check の回復」の順で原因を直して check。題名と本文を変えたら personal-post-check から再実行 |
| `collect` | `BLOCKED` | `authorization` | `input` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | 引数を直して同じ subcommand。exit 2、packet の書込なし |
| `collect` | `BLOCKED` | `authorization` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `authorization` | `packet-missing` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `collect` | `BLOCKED` | `authorization` | `packet-state` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `collect` | `BLOCKED` | `authorization` | `request-empty` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `collect` | `BLOCKED` | `clone` | `backup` | 状態・run / last_run を保持。書込なし | 人が backup_step と保存できた変更を確認 | 原因を直して collect。回収を断念するなら必要な変更を保存・退避し、人が破棄を決めた後に stop、launch |
| `collect` | `BLOCKED` | `clone` | `clone-command` | 状態・run / last_run を保持。書込なし | 人が git の失敗と clone の保存状態を確認 | 照合済みの clone の原因を直し、同じ subcommand を再実行。clone を作り直す場合は snapshot の回復手順 |
| `collect` | `BLOCKED` | `clone` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `clone` | `snapshot-mismatch` | 状態・run / last_run を保持。書込なし | 人が snapshot の由来と保存すべき変更を確認。clone に git を実行しない | 「snapshot 不一致からの回復」に従う。未回収の open / run は退避し、人が破棄を決めた後に stop、launch。blocked や run 無しは前提を確認して launch |
| `collect` | `BLOCKED` | `executor-exit` | `done-invalid` | blocked / run を保持。stop を書込済み。最終 message が書式と gate を通れば worker/codex の結果を転記。転記用 JSON が 64 KiB を超えれば、本文を写さず区分と理由の固定 entry を記録 | 人が停止理由と変更を確認して再開を判断 | 人が原因と保存した変更を確認し、許可後に launch。修正依頼を足す場合は先に worker-update round |
| `collect` | `BLOCKED` | `executor-exit` | `executor-exit` | blocked / run を保持。stop を書込済み。exit が 0 以外で最終 message が書式と gate を通れば、完了未確認と exit 値を注記して worker/codex の結果を転記。注記を含む転記用 JSON が 64 KiB を超えれば、本文を写さず区分と理由の固定 entry を記録 | 人が停止理由と変更を確認して再開を判断 | 人が原因と保存した変更を確認し、許可後に launch。修正依頼を足す場合は先に worker-update round |
| `collect` | `BLOCKED` | `executor-exit` | `io` | wait 中は元の状態 / run。completion では stop 後の blocked / run の場合あり。再読込必須 | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `executor-exit` | `nonce-mismatch` | blocked / run を保持。stop を書込済み。result.md は読まず、orchestrator/claude の固定 entry に理由と退避 file 名を記録 | 人が停止理由と変更を確認して再開を判断 | 人が原因と保存した変更を確認し、許可後に launch。修正依頼を足す場合は先に worker-update round |
| `collect` | `BLOCKED` | `executor-result` | `empty-result` | 初回: 元の状態 / run、書込なし。2回目: blocked / run、stop 書込済み | 指揮役が retryable を確認 | true のときだけ retry-empty。false は人に返し、自動再試行しない |
| `collect` | `BLOCKED` | `executor-result` | `io` | 初回の空の結果では元の状態 / run。stop 後なら blocked / run。書込は再読込で確認 | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `executor-result` | `result-too-large` | blocked / run と tab を保持。短い固定 entry を stop で書込済み。retryable は false | 指揮役が run dir の result.md を確認 | 最終 message を短く書き直す修正 round を worker-update round で記録し、launch。run-start が open に戻す |
| `collect` | `BLOCKED` | `executor-result` | `worker-question` | blocked / run を保持。stop を書込済み | 人が停止理由と変更を確認して再開を判断 | 人が回答を決め、許可された worker-update round で依頼に追記。launch の run-start が open に戻す |
| `collect` | `BLOCKED` | `launch-record` | `already-stopped` | 停止を記録済みの blocked / run を保持。書込なし。run directory にも書かない | 指揮役が packet の停止の記録と退避を確認 | collect を重ねない。再開が許可されたら launch。修正依頼を足す場合は先に worker-update round |
| `collect` | `BLOCKED` | `launch-record` | `collect-running` | 状態・run / last_run を保持。書込なし。run directory にも書かない | 指揮役が、先に起動した collect の返却を確認 | 先の collect の返却を待ち、その結果に従う。返却を受け取れなかったら、process が終わった後に collect |
| `collect` | `BLOCKED` | `launch-record` | `invalid-launch-record` | 状態・run / last_run を保持。書込なし | 人が対象 run の由来と生存を確認 | 回収可能なら collect。復旧できない記録は人が破棄を決めた後に「記録の破棄」の順で stop、launch。other_issue があれば先にその Issue を解決 |
| `collect` | `BLOCKED` | `launch-record` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `launch-record` | `no-launch-record` | 状態・run / last_run を保持。書込なし | 人が対象 run の由来と生存を確認 | last_run へ転記済みなら受け入れ後 check。記録無しなら許可後 launch。run があるが破損している場合は人が破棄を決めた後に stop、launch |
| `collect` | `BLOCKED` | `launch-record` | `packet-check` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `collect` | `BLOCKED` | `launch-record` | `packet-list` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `collect` | `BLOCKED` | `limit` | `io` | stop 後の blocked / run。書込済みの内容を再読込 | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `limit` | `limit` | blocked / run を保持。stop を書込済み。exit が 0 以外で最終 message が書式と gate を通れば、完了未確認と exit 値を注記して worker/codex の結果を転記。注記を含む転記用 JSON が 64 KiB を超えれば、本文を写さず区分と理由の固定 entry を記録 | 人が停止理由と変更を確認して再開を判断 | reset を待ち、人が再開を許可してから launch。依頼を変えるなら先に worker-update round |
| `collect` | `BLOCKED` | `preflight` | `gh-repo` | 状態・run / last_run を保持。書込なし | 人が GH_REPO を確認 | 人が env を直し、同じ subcommand |
| `collect` | `BLOCKED` | `preflight` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `transcription` | `gate` | 状態・run / last_run を保持。書込なし | 人が pane.log / result.md / gate.err の失敗を確認 | 原因を直して collect。原文を保存し、直す内容は人が判断。断念するときは人が破棄を決めた後に記録の破棄。本文を停止の返却に写さない |
| `collect` | `BLOCKED` | `transcription` | `io` | 更新前は元の状態 / run。result 後は open / last_run、stop 後は blocked / run。応答失敗でも再読込必須 | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `collect` | `BLOCKED` | `transcription` | `packet-list` | open / last_run に result 書込済み (並行更新は再読込で確認) | 指揮役が入力と依存先を確認 | packet を再読込。result の転記済みを確認し、受け入れ後 check。collect を重ねない |
| `collect` | `BLOCKED` | `transcription` | `packet-update` | 更新前は元の状態 / run。result 後は open / last_run、stop 後は blocked / run。応答失敗でも再読込必須 | 指揮役が packet と digest を読み直す | 未適用なら前提を再確認して再試行。run-start 済みなら collect、または人が破棄を決めた後に stop、launch。result 済みなら受け入れ後 check、stop 済みなら許可後 launch。二重転記しない |
| `collect` | `BLOCKED` | `transcription` | `pane-log` | 状態・run / last_run を保持。書込なし | 人が pane.log / result.md / gate.err の失敗を確認 | 原因を直して collect。原文を保存し、直す内容は人が判断。断念するときは人が破棄を決めた後に記録の破棄。本文を停止の返却に写さない |
| `collect` | `BLOCKED` | `transcription` | `result-format` | 状態・run / last_run を保持。書込なし | 人が pane.log / result.md / gate.err の失敗を確認 | 原因を直して collect。原文を保存し、直す内容は人が判断。断念するときは人が破棄を決めた後に記録の破棄。本文を停止の返却に写さない |
| `collect` | `BLOCKED` | `transcription` | `run-record` | result 書込済み。期待値は open / last_run、run 無し。並行更新も含め再読込 | 指揮役が packet と digest を読み直す | packet を再読込し転記済みの内容を確認。受け入れ後に check。collect を重ねない |
| `collect` | `RUNNING` | `-` | `manual-completion-pending` | 状態・run / last_run を保持。書込なし | 人が pane と process、手渡しした実行を確認 | 実行済みなら collect を続ける。未実行なら LAUNCH §10。消滅を確認し、人が破棄を決めた後に stop、launch |
| `collect` | `RUNNING` | `-` | `wait-limit` | 状態・run / last_run を保持。書込なし | 人が pane と process、手渡しした実行を確認 | 実行済みなら collect を続ける。未実行なら LAUNCH §10。消滅を確認し、人が破棄を決めた後に stop、launch |
| `launch` / `retry-empty` | `BLOCKED` | `authorization` | `branch` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet の branch と引数を確認して再実行。未指定なら許可された branch を launch に渡す |
| `launch` / `retry-empty` | `BLOCKED` | `authorization` | `input` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | 引数を直して同じ subcommand。exit 2、packet の書込なし |
| `launch` / `retry-empty` | `BLOCKED` | `authorization` | `io` | 状態・run / last_run を保持。書込なし | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `launch` / `retry-empty` | `BLOCKED` | `authorization` | `packet-missing` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `launch` / `retry-empty` | `BLOCKED` | `authorization` | `packet-state` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `launch` / `retry-empty` | `BLOCKED` | `authorization` | `request-empty` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `launch` / `retry-empty` | `BLOCKED` | `clone` | `clone-command` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 人が git の失敗と clone の保存状態を確認 | 照合済みの clone の原因を直し、同じ subcommand を再実行。clone を作り直す場合は snapshot の回復手順 |
| `launch` / `retry-empty` | `BLOCKED` | `clone` | `commit-prerequisite` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 人が identity と hook 設定の出所を確認 | clone の hook を指揮役が書き換えない。配線の原因を直し、残る clone は snapshot の回復手順を経て launch |
| `launch` / `retry-empty` | `BLOCKED` | `clone` | `io` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `launch` / `retry-empty` | `BLOCKED` | `clone` | `snapshot-mismatch` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 人が snapshot の由来と保存すべき変更を確認。clone に git を実行しない | 「snapshot 不一致からの回復」に従う。未回収の open / run は退避し、人が破棄を決めた後に stop、launch。blocked や run 無しは前提を確認して launch |
| `launch` | `BLOCKED` | `clone` | `snapshot-untraceable` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 人が snapshot の由来と保存すべき変更を確認。clone に git を実行しない | 「snapshot 不一致からの回復」に従う。未回収の open / run は退避し、人が破棄を決めた後に stop、launch。blocked や run 無しは前提を確認して launch |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `herdr-response` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 人が workspace・tab の所有・起動済みかを確認 | 記録前なら原因を直して再実行。記録後は collect、未起動 hand-off、または人が破棄を決めた後に stop → launch。残る tab は「記録の破棄」に従う |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `io` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `run-directory` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 指揮役が入力と依存先を確認 | 人が配備・起動境界・置き場を直し、記録前なら同じ subcommand。clone の照合が通らなければ snapshot の回復手順 |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `tab-ownership` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 人が workspace・tab の所有・起動済みかを確認 | 記録前なら原因を直して再実行。記録後は collect、未起動 hand-off、または人が破棄を決めた後に stop → launch。残る tab は「記録の破棄」に従う。retry-empty の手渡しは「人手実行だけの空の結果の回復」へ |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `worker-running` | records / packet / workspace では元の状態と記録。run-start 後なら open / 新 run。phase と再読込で確認 | 人が該当 worker の続行か中断を判断 | 他の worker の完了後にその Issue を collect。自分の未起動 run が残れば、未起動 hand-off または人が破棄を決めた後に stop、launch |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `workspace` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 人が workspace・tab の所有・起動済みかを確認 | 記録前なら原因を直して再実行。記録後は collect、未起動 hand-off、または人が破棄を決めた後に stop → launch。残る tab は「記録の破棄」に従う |
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `writable-run` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 指揮役が入力と依存先を確認 | 人が配備・起動境界・置き場を直し、記録前なら同じ subcommand。clone の照合が通らなければ snapshot の回復手順 |
| `launch` | `BLOCKED` | `launch-record` | `collect-required` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | 既存 run を collect。DONE 後に必要なら round、launch |
| `launch` / `retry-empty` | `BLOCKED` | `launch-record` | `io` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `launch` / `retry-empty` | `BLOCKED` | `launch-record` | `packet-check` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `launch` / `retry-empty` | `BLOCKED` | `launch-record` | `packet-list` | records / packet / workspace では元の状態と記録。run-start 後なら open / 新 run。phase と再読込で確認 | 指揮役が入力と依存先を確認 | packet check / list で確認。run が未回収なら collect、許可された修正依頼なら worker-update round。前提が揃うまで人に返す |
| `launch` / `retry-empty` | `BLOCKED` | `launch-record` | `packet-update` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 指揮役が packet と digest を読み直す | 未適用なら前提を再確認して再試行。run-start 済みなら collect、または人が破棄を決めた後に stop、launch。result 済みなら受け入れ後 check、stop 済みなら許可後 launch。二重転記しない |
| `launch` | `BLOCKED` | `launch-record` | `run-missing` | 状態・run / last_run を保持。書込なし | 人が対象 run の由来と生存を確認 | 回収可能なら collect。復旧できない記録は人が破棄を決めた後に「記録の破棄」の順で stop、launch。other_issue があれば先にその Issue を解決 |
| `launch` / `retry-empty` | `BLOCKED` | `launch-record` | `run-record` | run-start 書込済み。期待値は open / 新 run、last_run 無し。並行更新も含め再読込 | 指揮役が packet と digest を読み直す | 未適用なら前提を再確認して再試行。run-start 済みなら collect、または人が破棄を決めた後に stop、launch。result 済みなら受け入れ後 check、stop 済みなら許可後 launch。二重転記しない |
| `launch` / `retry-empty` | `BLOCKED` | `launch-record` | `run-unconfirmed` | 状態・run / last_run を保持。書込なし | 人が対象 run の由来と生存を確認 | 回収可能なら collect。復旧できない記録は人が破棄を決めた後に「記録の破棄」の順で stop、launch。other_issue があれば先にその Issue を解決 |
| `launch` / `retry-empty` | `BLOCKED` | `preflight` | `gh-repo` | 状態・run / last_run を保持。書込なし | 人が GH_REPO を確認 | 人が env を直し、同じ subcommand |
| `launch` / `retry-empty` | `BLOCKED` | `preflight` | `io` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 人が phase と診断 file を確認 | I/O の原因を直し、下の「更新後の失敗」で適用済みの操作を確認。同じ処理を無条件で繰り返さない |
| `launch` / `retry-empty` | `BLOCKED` | `preflight` | `launch-argv` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 指揮役が入力と依存先を確認 | 人が配備・起動境界・置き場を直し、記録前なら同じ subcommand。clone の照合が通らなければ snapshot の回復手順 |
| `launch` / `retry-empty` | `BLOCKED` | `preflight` | `preflight` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 指揮役が入力と依存先を確認 | 人が配備・起動境界・置き場を直し、記録前なら同じ subcommand。clone の照合が通らなければ snapshot の回復手順 |
| `launch` | `RUNNING` | `-` | `worker-running` | 状態・run / last_run を保持。書込なし | 人が該当 worker の続行か中断を判断 | 再起動しない。完了後に対象 Issue を collect、必要なら launch。生存不明のまま記録を破棄しない |
| `retry-empty` | `BLOCKED` | `launch-record` | `not-retryable` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | 空の結果の初回という前提を確認。結果があれば collect。対象外を retry-empty で再試行しない |

### 更新後の失敗

`run-start` は blocked を open に戻し、新しい run を保存して last_run を消します。
`result` は open の run を last_run に移します。`stop` は open を blocked にし、記録を保持します。
`packet-update` では、更新の拒否と、成功応答を解釈できない失敗の両方があります。
`packet.written: true` でも、返すまでに別の更新が入る可能性があります。
packet を再読込し、適用済みの操作を繰り返さず、上の表から次の手を選びます。

### 記録の破棄

対象は、実行が消滅した RUNNING、未起動の hand-off、終了後の snapshot 照合失敗などです。
人が pane と process を確かめ、必要な変更を保存して、記録を破棄すると決めたときだけ進めます。
open で run が一致する packet を読み直し、その digest で `worker-update stop` を呼びます。
entry には判断の理由、next には再開の入口を書きます。blocked になり、run は残ります。
既に blocked なら重ねて stop を書かず、再開の許可を確認します。
次の `launch` の `run-start` が open に戻し、run を置き換えます。
frontmatter を手で書き換えず、clone の commit と未 commit の変更を消しません。

手渡しの run に tab-id が無く、前の round の tab が残ると、所有を確かめられません。
`launch` は run-start 後に `launch-path` / `tab-ownership` で止まります。
人が tab を確認して不要なら閉じ、その未起動 run も stop で記録してから launch し直します。
tab を閉じないなら、生成済みの記録と未起動を確認して LAUNCH §10 の hand-off を使います。

### snapshot 不一致からの回復

照合の失敗では packet を変更しません。終了後でも open / run が残り得ます。
人が由来と診断を調べ、必要な変更を保存して clone 全体を退避し、元の path を空けます。
未照合の clone に git を実行しません。保存内容をどう新しい作業へ戻すかも人が判断します。
未回収の open / run なら、人が破棄を決めた後に上の stop、launch の順を使います。
`launch` だけでは collect-required などで止まるためです。
blocked / run なら、再開の許可を確認して launch します。
run の無い open / last_run (記録前の失敗では記録無しも含む) なら、launch で新規 clone を用意します。
retry-empty の途中で照合が止まった場合も、clone 退避後は retry-empty を繰り返さず、この順を使います。
前の tab の所有は記録の tab-id と pane 名で確かめます。確かめられなければ上の破棄の手順に従います。

check の照合失敗も packet を変えません。由来を調べ、照合可能になれば check をやり直します。
退避して新規 clone で再開する必要があるなら、許可された `worker-update round` で依頼を記録します。
review は round で open に戻し、launch、collect、受け入れ後の check へ進みます。
退避前の変更は消さず、復元が済むまで新規 clone の結果を受け入れません。

### check の回復

`check` が BLOCKED を返したときは `worker-update` の `stop` を記録しない。
open または review と last_run を保持し、停止区分・理由・人の次の手を Next step に書きます。
入力や記録が不正だった場合も、その状態を自動で open に変えません。
原因を直して check をやり直します。worker が直すなら許可された round、launch、collect を先に行います。
履歴を書き換える場合は、下の順を守ります。
人が `gate-publish.err` と `gate-publish.stdin` を確かめて公開を認めたときだけ、その回の digest を `--accept-warnings` に渡して
`check` をやり直します。

題名と本文に修正が必要な場合は、その内容を直して `personal-post-check` からやり直します。
その検査を通してから `check` をやり直します。
commit の差分や message、author と committer に修正が必要な場合は、履歴を書き換える必要があります。
各 commit の差分も検査するので、後続の commit で削除するだけでは警告は消えません。
書き換えた branch をそのまま取り込むと、main に取り込み済みの tip に対して non-fast-forward になります。
その場合、`check` は `fetch` で止まります。
書き換えは、許可された修正 round で worker に頼みます (launch、collect、check)。
`check` は、公開する先端が collect の記録 (`collected-head`) と同じときだけ通すので、collect の後に人が clone の中で
書き換えると、`clone-head` で止まります (#718)。人が書き換えたときも、修正 round で worker に書き換え後の branch を
確かめさせ、collect し直してから `check` します。
main の ref は、取り込み済みの tip に対して non-fast-forward になるので、人が対象と履歴を確認して付け替えます。
objects を取り込む前に、clone だけにある OID へ main の ref を付け替えません。

## 残った clone の確認

照合 command が失敗すると、stderr を今回の `run_dir` の `snapshot-verify.txt` に保存します。
stdout の JSON には、その内容を載せません。人が照合をやり直す command は次のとおりです。

```text
personal-codex-worker-preflight --verify-git-snapshot <前の run>/preflight.json --clone <clone>
```

clone を作った後、起動の記録の前に止まると、その run が packet に残らない場合があります。
原因を直して再実行しても、残った clone の照合で止まります。
packet が前の run を指していなければ、`snapshot-untraceable` になります。
前の run を指していれば、その snapshot と新しい clone が異なるため `snapshot-mismatch` になります。
参照する記録は `last_run`、または `state: blocked` の `run` です。
参照先の `preflight.json` を辿れない場合は、`snapshot-untraceable` になります。
人は次の順に確認して回復します。

1. 停止時の `phase`、`reason_code`、`run_dir` を確認し、元の停止原因を直します。
2. packet の起動記録と herdr を調べ、該当 clone の worker が動いていないことを確かめます。
3. 残った clone の由来と、未回収の変更や commit の有無を確認します。
   snapshot が無い clone では、確認のために無条件で git を実行しません。
   判断できない内容は保持し、人が調査します。
4. 必要な内容を失わないよう、clone 全体を元の path の外へ退避します。
5. 元の clone path が空いたら、上の表で packet の状態を確かめます。
   未回収の open / run は人の判断後に stop、launch の順を使います。
   run 無し、または blocked なら再開の許可を確認し、launch で新規 clone を作ります。

script は clone の削除や作り直しを行いません。

## 退避した変更

停止を記録するとき、`collect` は clone の変更を run directory に退避します。file は `wip-status.txt` (一覧)、
`wip-staged.patch`、`wip-unstaged.patch`、`wip-untracked.tar` の 4 つです。
記録の前に失敗した run を回収し直すと、残っていた退避は `wip-previous-<番号>/` へ移り、今の変更が新しく退避されます。
番号の小さい方が古い退避です。`backup_step` が `previous` の停止では、移す途中で止まり、1 回分の退避が run directory と
`wip-previous-<番号>/` に分かれていることがあります。復元するときは、続く番号の directory も見ます。

## 人手実行だけの空の結果の回復

pane が無い手渡しの1回目が、nonce 一致・exit 0・結果なしで終わった場合に限ります。
新しい run directory と nonce の run script を用意し、人に1回だけ渡します。
元の script の再実行では代えません。この手順用の subcommand はありません。

1. 元の起動記録と完了記録を確かめます。worker がまだ動いていれば再実行しません。
2. 元の run directory と同じ親に、新しい run directory を mode 0700 で作ります。
   元の `preflight.json` で snapshot を照合してから (command は「残った clone の確認」)、preflight をやり直します。
   `personal-codex-worker-preflight --clone <clone> --json` の stdout を、新しい run directory の `preflight.json` に保存します。
   照合か preflight が exit 0 以外なら、clone に git を実行せず、元の記録を残して人に返します。
3. 元の `brief.md` と `request.sha256` (在れば) を byte のまま写します。新しい preflight の `launch_argv` から run script を作ります。
   `<run dir>/result.md` だけを置き換え、flag を足し引きしません。
   path、nonce、argv は要素ごとに shell literal 化します (`'` で囲み、中の `'` は `'\''` にする)。nonce は新しい 16 桁の小文字の hex です。

   ```text
   #!/bin/zsh
   cd -P <clone> || exit 90
   <launch_argv の全要素> < <run dir>/brief.md 2>&1 | tee <run dir>/codex.log
   rc=${pipestatus[1]}
   printf 'CODEX-WORKER-DONE-%s exit=%s\n' <nonce> "$rc" | tee <run dir>/done.txt
   exit "$rc"
   ```

4. `worker-update` の `run-start` で、元の run を `expected_run` に指定します。
   新しい run を記録して読み直した後だけ、人に run script を渡します。
5. この手作りの run には `launch.json` がありません。`collect` は `no-launch-record` で止まるので、下の「手作業で回収する順」で
   回収します。
   pane が無いため pane.log の保存は省きます。
6. 2回目も空なら `executor-result` で停止します。終了失敗や limit も再実行しません。
   snapshot の照合後、変更を新しい run directory に退避します。`$clone` と `$run` は shell literal 化した変数です。

   ```sh
   set -eu -o pipefail
   git -C "$clone" status --porcelain=v1 --untracked-files=all > "$run/wip-status.txt"
   git -C "$clone" diff --cached --binary --no-textconv --no-ext-diff > "$run/wip-staged.patch"
   git -C "$clone" diff --binary --no-textconv --no-ext-diff > "$run/wip-unstaged.patch"
   git -C "$clone" ls-files --others --exclude-standard -z | tar -C "$clone" --null -T - -cf "$run/wip-untracked.tar"
   ```

   退避が通ったら `worker-update` の `stop` を使います。`role` は `orchestrator/claude` にし、停止の理由と退避した file 名を
   `entry` に書きます。`next` を省くかは、下の順の7と同じです。失敗なら記録を保持して人に返します。

原文、前の run directory、clone を残します。caller が代わりに commit しません。

### 手作業で回収する順

caller が次の順で確かめます。通らない所があれば、packet を書かずに人に返します。

1. 新しい `done.txt` が、改行で終わる `CODEX-WORKER-DONE-<新しい nonce> exit=0` の1行であることを見ます。
2. 新しい `preflight.json` で snapshot を照合します。照合が通るまで、clone に git を実行しません。
3. clone の状態を読みます。

   ```sh
   git -C "$clone" --no-optional-locks status --porcelain=v1 -z --untracked-files=all
   git -C "$clone" symbolic-ref -q HEAD
   git -C "$clone" rev-parse --verify HEAD
   ```

   未 commit の変更が無ければ1つ目の出力は空で、branch の上にいれば2つ目は `refs/heads/<packet の branch>` です。
   どちらかが違えば報告に書き、結果を受け入れません (`SKILL.md` の 6 節)。公開前の `check` も同じ規則で止めます。
4. 3つ目の出力 (40 桁か 64 桁の小文字の hex と、末尾の改行1つ) を、新しい run directory の `collected-head` にそのまま書きます。
   書かないか、改行が無いと、`check` は `check-record` で止まります。
5. `result.md` の見出しが、次の6つで、この順に1回ずつあることを見ます。
   `到達点`、`判断`、`未完`、`停止理由 または 質問`、`commits`、`次の 1 アクション`。
   `### ` の付いた行と、語だけの行の、どちらも見出しとして数えます。
   `LAUNCH.md` §4 の、本文に含められない行が無いことも見ます。
6. `result.md` を `personal-public-safety-gate --stdin` に通し、stderr を `gate.err` に保存します。exit 0 なら、そのまま転記します。
   exit 1 で、`blocked:` の行がすべて `[home-path]` のときだけ、次の順で path を置き換えた `result.redacted.md` を作ります。
   path の区切りで一致した所だけを置き換えます (`<clone>-old` のような別の path は変えません)。
   - clone の中の path から、`<clone の path>/` を除いて repo 相対にする
   - clone 自体は `<clone>`、run directory は `<run dir>`、残った home は `<home>` にする

   置き換えた本文で5と gate をやり直し、通ったものだけを使います。`entry` の先頭に、path を置き換えて転記したことを注記します。
   ほかの指摘があるときは転記しません。`result.md` は残します。
7. 本文を要約せずに `entry` に入れ、`worker-update` で転記します。JSON 全体が 64 KiB を超えるなら、本文を写さずに人に返します。
   - `停止理由 または 質問` が、空白と句点を除いて「なし」なら `result`、そうでなければ `stop` (`role` は `worker/codex`) を使います。
   - 依頼が、写した `request.sha256` と同じなら、`次の 1 アクション` の本文を `next` に入れます。同じと確かめられなければ `next` を
     省いて次の入口を保ち、起動のときの依頼の分の結果で、次の入口は更新していないことを `entry` の先頭に注記します。
   - 比べる値は、packet の `## 依頼` の次の行から、次の `## ` の行の前までの byte 列の SHA-256 です。
