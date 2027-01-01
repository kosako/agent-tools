# personal-codex-worker の停止後の回復

`personal-codex-worker-run` が `BLOCKED` か `RUNNING` を返したときに読む。通常の手順は `SKILL.md` と `LAUNCH.md` に従う。
回復に要る手順と書式は、この skill の directory の file と、配備済みの script の `--help` と出力だけで読めるようにしてある。
契約の背景は、配備されない agent-tools の `docs/codex-worker-run.md` にある。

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
| `collect` | `BLOCKED` | `executor-result` | `empty-result` | 初回: 元の状態 / run、書込なし。2回目: blocked / run、stop 書込済み | 指揮役が retryable を確認 | true で pane があれば retry-empty。true で pane が無ければ「人手実行だけの空の結果の回復」へ。false は人に返し、自動再試行しない |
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
| `launch` / `retry-empty` | `BLOCKED` | `launch-path` | `tab-ownership` | 記録前は元の状態。run-start 後は open / 新 run (last_run 削除)。書込は phase と再読込で確認 | 人が workspace・tab の所有・起動済みかを確認 | 記録前なら原因を直して再実行。記録後は collect、未起動 hand-off、または人が破棄を決めた後に stop → launch。残る tab は「記録の破棄」に従う。pane が無い初回の run に retry-empty を呼んだ場合は、元の記録を保ち「人手実行だけの空の結果の回復」へ |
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
| `launch` / `retry-empty` | `BLOCKED` | `preflight` | `preflight` | 状態・run / last_run を保持。branch だけ保存済みの場合あり | 指揮役がrun directory の `preflight.err` と `preflight.json`、依存先を確認 | 人が配備・起動境界・置き場を直し、記録前なら同じ subcommand。clone の照合が通らなければ snapshot の回復手順 |
| `launch` | `RUNNING` | `-` | `worker-running` | 状態・run / last_run を保持。書込なし | 人が該当 worker の続行か中断を判断 | 再起動しない。完了後に対象 Issue を collect、必要なら launch。生存不明のまま記録を破棄しない |
| `retry-empty` | `BLOCKED` | `launch-record` | `not-retryable` | 状態・run / last_run を保持。書込なし | 指揮役が入力と依存先を確認 | 空の結果の初回という前提を確認。結果があれば collect。対象外を retry-empty で再試行しない |

### 更新後の失敗

`run-start` は blocked を open に戻し、新しい run を保存して last_run を消します。
`result` は open の run を last_run に移します。`stop` は open を blocked にし、記録を保持します。
`packet-update` では、更新の拒否と、成功応答を解釈できない失敗の両方があります。
`packet.written: true` でも、返すまでに別の更新が入る可能性があります。
packet を再読込し、適用済みの操作を繰り返さず、上の表から次の手を選びます。

### 記録の破棄

対象は、実行が消滅した RUNNING、未起動の hand-off、終了後の snapshot 照合失敗、
人手実行の1回目で結果が空だった run です。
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

`snapshot-verify.txt` が「登録された submodule があります」のときも、この順を使います (#1088)。
worker が入れ子の repository を commit に入れたときに起こります。続きの依頼には、入れ子の repository を commit に
入れないことを書きます。main に submodule が登録されていれば、作り直しても起動前の検査で止まるので、委譲をやめます。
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

`collect` は、終了失敗、limit、完了記録の不正や nonce の不一致、2回目の空の結果、`result-too-large` の停止を記録するとき、clone の変更を
run directory に退避します。file は `wip-status.txt` (一覧)、`wip-staged.patch`、`wip-unstaged.patch`、`wip-untracked.tar` の
4つです。`worker-question` の停止と、人が破棄を決めて `stop` で記録した停止では、退避を作りません。

記録の前に失敗した run を回収し直すと、残っていた退避は `wip-previous-<番号>/` へ移り、今の変更が新しく退避されます。
番号は空いている最小のものを使うので、途中の番号を消していなければ、小さい方が古い退避です。
`backup_step` が `previous` の停止では、移す途中で止まり、1回分の退避が run directory と `wip-previous-<番号>/` に
分かれていることがあります。復元するときは、続く番号の directory も見ます。

## 人手実行だけの空の結果の回復

1. run directory の `launch.json` で `pane_id` が null かつ、`collect` が `empty-result` と `retryable: true` を返した場合に限ります。
   `retry-empty` は呼ばず、元の run script も再実行しません。`retry-empty` を呼んでも `tab-ownership` などで止まり、packet は変わりません。
2. 人に判断を返します。人は、渡した run script の process が残っていないこと、clone に残った変更、`#<issue>` の tab を確認します。
   不要な tab はここで閉じます。残したままだと、次の起動が `tab-ownership` で止まることがあります。
3. 人が記録の破棄とやり直しを決めたときだけ、指揮役は `stop` で記録します。
   上の「記録の破棄」と `LAUNCH.md` §4 に従い、`worker-update` の `entry` に結果が空だったことと人の判断を書きます。
   この操作では変更の退避を作りません。
4. `launch` で起動し直します。今の依頼から新しい brief を作り、clone に残った commit と未 commit の変更を引き継ぎます。
   また pane を作れずに止まったら、`LAUNCH.md` §10 に従い、未起動を確認してから新しい run の script を人に渡します。
5. `collect` で新しい run の結果を回収します。起動と回収の呼び出し例は `LAUNCH.md` §1 にあります。
6. やり直した run の `launch.json` には `retry_of` が無く、1回目として扱われます。script はやり直した回数を数えません。
   また結果が空なら、毎回人に判断を返します。指揮役は自分の判断で `stop` と `launch` を繰り返しません。
