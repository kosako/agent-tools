# private の repo の CI を手元で走らせる (personal-ci-runner)

個人 project の private の repo では、GitHub の runner の Actions に費用がかかります。`personal-ci-runner` は、その CI を手元の
machine の self-hosted runner で走らせる本体です (#803)。1 job ごとに GitHub の just-in-time (JIT) の runner を作り、新しい
container で動かし、終わったら登録を消します。実体は `shared/scripts/personal-ci-runner.rb` で、配備先は
`<tool home>/agent-tools/scripts/personal-ci-runner` です。

置き場所は、hook と同じく分けています。本体は agent-tools、runner 専用の colima の profile と login のときの自動起動は dotfiles
(dotfiles#656)、各 repo の workflow の `runs-on` はその repo です。public の repo には使いません (公開に切り替えたら GitHub の
runner に戻す)。この方針は、運用 instruction の「個人 project の CI の runner」に短く書いてあり、手順と限界の正本はこの文書です。

## 強度ラベル (偽らない)

手順の守りであって、境界ではありません。守るのは次のことです。

- public の repo には runner を登録しない。起動のたびに API で private を確かめ、private と確かめられなければ起動しない。
- 人が設定に書いた repo だけを扱う。
- container に、host の mount・docker の socket・gh の token を渡さない。CPU・memory・process の数に上限を付ける。
- JIT の設定を、host の argv・env・log・state・`docker inspect`・`docker top` に残さない。

## 使い方

```text
personal-ci-runner check | once <owner/repo> | cleanup | serve
```

- `check`: 設定を検査し、repo ごとに公開範囲 (`private` / `public` / `unknown`) を 1 行ずつ出します。runner は作りません。
- `once <owner/repo>`: 1 job の runner を 1 つ動かし、container が終わるまで待ちます。終わったら、残った登録を消します。
- `cleanup`: state に記録した runner のうち、記録を書いた `once` が終わったものを扱います。container が動いていれば止め、
  止まったと確かめてから登録を消し、記録を外します。前の起動が途中で止まった (KILL で落ちたときを含む) ときの後片付けと、
  ふつうに終わった `once` が残した記録の片付けを兼ねます (下の「前提と不変条件」と「state」)。
- `serve`: 常駐の loop です。repo ごとに `once` の子を 1 つ保ち、`cleanup` の子を 10 分ごとに起こします (下の「serve」)。
  login のときの自動起動 (launchd) は dotfiles#656 が、この subcommand を起動します。

| exit | 意味 |
| --- | --- |
| 0 | 成功 (`once` は container が自分で終わり、記録を外せたか、10 分の規則に任せた。job の成否は GitHub の側の結果) |
| 1 | private でない・判定できない・起動や後片付けの失敗 (`cleanup` は、消せない記録が残った。止まったと確かめられない container、docker に問い合わせられない記録を含む) |
| 2 | 使い方・設定の誤り、`GH_REPO` か `GH_HOST` が立っている |
| 3 | 同じ repo の `once` か、同じ state の `serve` が動いている (lock を取れない) |

## 設定 (`~/.config/agent-tools/ci-runner.json`)

人が手で書く file です。agent は読むだけで、repo ごとに人が認めた記録を兼ねます。

```json
{
  "docker_context": "colima-ci",
  "image": "ghcr.io/actions/actions-runner@sha256:<64 桁>",
  "cpus": 2,
  "memory_mb": 4096,
  "pids": 1024,
  "repos": ["kosako/example-private"]
}
```

- key は上の 6 つだけで、全部が要ります。知らない key、JSON の key の重なりは誤りです。
- `docker_context` は `[A-Za-z0-9][A-Za-z0-9._-]{0,62}`。`image` は `ghcr.io/actions/actions-runner@sha256:<64 桁の小文字の hex>` の形
  だけを受けます (tag は受けない)。
- `cpus` は 1〜16、`memory_mb` は 512〜65536、`pids` は 64〜65536 の整数です (境界を含む。bool・小数・文字列は受けない)。
- `repos` は 0〜20 個の `owner/name` で、大文字小文字を除いて重ねません。空は、repo が 1 つの設定で公開に切り替えるとき (外した
  後に `cleanup` で片付ける) のためで、`check` は何も出さずに exit 0 です。
- file は、symlink でない regular file で、自分の持ち物で、group と other が書けないこと。親の directory も、group と other が
  書けないこと。64 KiB まで。「無い」と扱うのは `lstat` の `ENOENT` だけで、無いときは exit 2 です。
- 場所は env の `AGENT_TOOLS_CI_RUNNER_CONFIG` (絶対 path) で替えられます (test 用)。

## 前提と不変条件

後片付けと止め方は、次の不変条件 1 つと、前提だけに基づきます。受け入れ条件もこれです。

**不変条件**: runner の登録か container が残りうるなら、state の記録が残る (記録が残っていれば、後の `cleanup` が続きをする)。

記録を外してよい根拠は、次の 3 つだけです。

1. この process の DELETE が成功した (GitHub が 2xx を返した)。
2. gh の POST を起動していない (登録は作られえない)。
3. 名前で見つからず、記録を作ってから 10 分たっている。

どの根拠でも、container が動いているかもしれない間は外しません。

記録を外せるのは、記録を書いた `once` と、その `once` が終わった後の `cleanup` だけです。`once` は記録を置く前にその file の
lock を取り、終わるまで持ちます。`cleanup` は記録の lock を取れたときだけ扱います (下の「state」)。container を止めるのも
同じで、`once` は自分の container を、`cleanup` は lock を取れた記録 (記録を書いた `once` が居ない) の container を止めます。
`cleanup` は、止まったと `docker ps` で確かめてから、ほかの記録と同じ後片付けに進みます。

前提 (信じるもの) は、次のとおりです。

- 記録の lock (flock) は、持つ process が終われば (KILL を含む) 外れる。lock の descriptor は close-on-exec なので、子 (gh・
  docker) は exec の後に持たない。fork から exec までの短い間は子も持つが、子が exec するか終われば外れる。state の dir は、
  flock の効く local の file system に置く。

- `docker ps` が成功して container を出さなければ、その container は動いていない。問い合わせの失敗は「動いているかもしれない」。
  ただし、`cleanup` が見る持ち主の居ない記録では、記録を作ってから 10 分より前の「動いていない」は、後から動かないことまでは
  示さない。KILL された `once` の docker の client (`docker run`) は残って、後から container を作りうるからです (送られた起動の
  要求も同じ)。この答えは、作ってから 10 分たった後だけ信じます (登録の一覧の 10 分と同じ前提)。
- 作ってから 10 分たった後の一覧に、名前が無ければ、その登録は無い。10 分より前の一覧は、「ある」は信じ、「無い」は信じない
  (作った直後は一覧に出るのが遅れることがあり、作成の途中で止めた POST が後から効くこともある)。
- DELETE の 404 は「消せた」とはみなさない。名前で引き直し、見つからなければ根拠 3 に任せ、まだ見つかれば失敗とする。
- signal は任意の時点に届き、次に確かめるまで見えない。「signal の後は何もしない」とは約束しない。約束するのは、signal を
  受けたと確かめた後に新しい段へ進まないことと、どの時点で届いても不変条件を守ることです。

この前提の帰結として、次のようになります。

- job を終えた JIT の runner は GitHub の側で消えるので、ふつうの成功では、名前で見つからずに記録が残ります (`once` は exit 0)。
  記録は、10 分たった後の `cleanup` が外します。`cleanup` は、失敗の後片付けだけでなく、ふだんの運用の一部です (`serve` が
  10 分ごとに呼ぶ)。
- signal や公開範囲の変化で止めたときは、この process が DELETE で消すので、記録もその場で外れます。

## once の段

1. repo が設定の `repos` にあることを確かめます (大文字小文字を除いて比べ、以降は設定の綴りを使う)。無ければ exit 2。
2. repo ごとの lock を取ります。取れなければ exit 3。lock の file を用意できなければ exit 1。
3. API で private を確かめます。`private` が `true`、`visibility` が `"private"`、`full_name` が設定の名前と大文字小文字を除いて
   一致する、の 3 つがそろったときだけ private です。ほかは `unknown` で (rename や redirect で名前が違うときを含む)、何も作らずに
   exit 1。起動の前の確かめは、判定できなくても確かめ直しません (container を起動していないので、job は落ちない)。`unknown` の
   ときは、失敗の種類 (下の 8) を出力に足し、public を示す値 (下の 8) があれば「public を示す返事」と出します。gh の error の
   本文は出しません。作った直後の確かめ (下の 6) も同じです。
4. runner の名前 (`agent-tools-ci-<16 桁の hex>`) を決め、記録 (repo・名前・container の名前・作った時刻) を state に置きます。記録を
   書くのはこの 1 回だけで、以後は書き換えません。記録の file の lock を取ってから見えるようにし、`once` が終わるまで持ちます
   (置き方は下の「state」)。置けなければ (同じ名前の file がすでにあるときを含む)、API を呼ばずに exit 1。
5. JIT の runner を作ります (`POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig`。group は 1、label は `self-hosted`・
   `linux`・`arm64`)。返事からは JIT の設定だけを使い、runner の id は使いません (runner の同一性は名前だけで決める)。gh を
   起動する前に signal を受けたと確かめられたら、起動せずに記録を外して exit 1 です (根拠 2)。確かめた後に届いた signal では、
   gh は起動された後に止まります。そのときは作られたか分からないので、記録を残します。
6. もう一度 private を確かめます。そうでなければ、container を起動せずに後片付けをして exit 1。JIT の設定が無い (作成の失敗、gh を
   止めた)、base64 の 1 行 (64 KiB まで) でないときも同じです。
7. container を起動します。

   ```text
   docker --context <docker_context> run --rm -i --name <名前> --label agent-tools.ci-runner=<owner/repo>
     --cpus <cpus> --memory <memory_mb>m --memory-swap <memory_mb>m --pids-limit <pids>
     --security-opt no-new-privileges --cap-drop ALL <image> sh -c '<中の shell>'
   ```

   中の shell は、stdin の 1 行を `ACTIONS_RUNNER_INPUT_JITCONFIG` に入れて、`run.sh` を引数なしで起動します (runner は値を読んだ
   後で、自分の env から消す)。JIT の設定は container の stdin で渡すので、host の docker の argv と env に載りません。stdin への
   書き込みは別の thread で行い、docker の client が読まないままでも、次の段の見張りを止めません。container の stdout と stderr は
   捨てます (job の log は GitHub の側で見る)。docker を起動した時点から、`docker ps` で止まったと確かめるまでは、container が
   動いているかもしれないものとして扱います (途中のどこで失敗しても、記録が残る)。
8. container が動いている間、40 秒ごとに private を確かめます (その gh の期限は 20 秒。env の `AGENT_TOOLS_CI_RUNNER_POLL_SECONDS` で
   1〜40 秒に縮められ、範囲の外の値は 40 秒)。確かめの答えは 3 つに分けます (#824)。
   - private: そのまま続け、次は 40 秒後に確かめます。判定できない答えを数えていれば、数え直します。
   - public を示す返事 (`private` が false か、`visibility` が `public`。名前や値の組がそろわなくても): すぐ止めます。
     確かめが public を返したときの検知は、最大 60 秒です。
   - 判定できない (gh の失敗・期限切れ・起動できない・出力が閉じない、返事が JSON でない・形が違う・名前が違う): 1 回では止めず、
     答えを受けてから 10 秒後 (確かめの間隔を縮めたときは、短い方) に確かめ直します。確かめごとに「公開範囲を確かめられません
     でした (<種類>)」を 1 行出します (gh の返事と error の本文は出さない)。判定できない答えが 2 回以上続き、続いた最初の確かめを
     始めてから 120 秒たった後の判定できない答えを受けたら、止めます (単調な時計。ちょうど 120 秒も止める)。最後の private の
     答えから止める処理に入るまでは、最大で約 190 秒 (確かめの間 40 秒、120 秒、確かめ直しの間 10 秒、最後の確かめの期限
     20 秒) です。120 秒は env の `AGENT_TOOLS_CI_RUNNER_UNKNOWN_SECONDS` で 1〜120 秒に縮められ (延ばせない)、空・数でない・
     範囲の外の値は 120 秒です。

   public を示す返事を受けたとき、判定できない状態が続いたとき、signal を受けたとき、docker の client だけが終わったとき
   (container を見張れなくなる) は、「止めるときの時間」のとおりに止めます。確かめの最中に container が自分で終わっても、確かめの
   答えで止める理由が決まれば止める処理に進み、そこで container が終わっていることを確かめます。
9. 終わったら、後片付けをします。一覧を名前で引き、見つかった runner を DELETE し、上の根拠がそろったときだけ記録を外します。
   `once` と `cleanup` は同じ関数を使います。exit 0 は、container が自分で終わり、記録を外せたか、名前で見つからずに 10 分の
   規則に任せたときです。登録を消せない、記録を消せない、container が動いているかもしれないときは、記録を残して exit 1 です。

### 止めるときの時間

検知 (signal を受けたと確かめた、public を示す返事を受けた、判定できない状態が続いた、docker の client だけが終わった) の時点で、
期限を「検知 + 60 秒」に決めます。

- 登録を消す (別の thread) のと、container を止めるのを、同時に始めます。止めるのは `docker stop` (失敗したら `docker kill`) で、
  container が終わるまで 5 秒ごとに繰り返します。
- 後の gh と docker の全部の呼び出しに、期限までの残りを渡します (`docker stop --time` もその内に収める)。
- 期限の 5 秒前になっても container が終わらなければ、docker の client を止め (TERM、残りで KILL)、container の名前を出して
  知らせます。記録は残るので、後の `cleanup` が止め直します。それでも止まらなければ、手で止めます。
- docker の client が終わったら (動いている間でも、止めている途中でも)、終わり方によらず、`docker ps` で container が動いて
  いないことを確かめます。signal で終わった、daemon との接続が切れた、のように client だけが終わり、container が残ることが
  あるためです (接続が切れたときの exit code は、起動の失敗と見分けられない)。動いている、または問い合わせられないときは、
  名前で `docker stop` (失敗したら `docker kill`) を 5 秒ごとに繰り返し、`docker ps` で止まったと確かめます。期限の 5 秒前
  までに確かめられなければ、同じく名前を出して知らせます。
- 期限までに終わらなかった登録の削除は、その gh を止めて終わらせます。期限の後は、残った子を止める猶予 (1 秒ほど) だけ待つ
  ので、`once` は検知から約 60 秒で戻ります。
- JIT を作る前と作る段の gh (private の確かめと JIT の作成) は、signal を受けたと確かめた時点で止めます。job の途中なら、
  その job は取り消しになります。
- 想定外の例外の受け口でも、container が動いているかもしれなければ同じ形で止め、後片付けをします (出力より先に止める)。
  docker の client がもう無いときは、名前で止めます。

gh と docker の子 process は、検知が無いときも 60 秒の期限で待ちます (`docker stop` は 30 秒)。期限を過ぎたら子を止め (TERM →
5 秒 → KILL。検知の後は、この 5 秒も期限までの残りで切り、下限は 1 秒)、失敗として扱います。`once` の終わりには、残った子を
止めます (TERM → 1 秒 → KILL)。子が終わった後も出力が閉じないとき (孫の process が pipe を持ち続ける) は、2 秒で読み切りを
やめ、失敗として扱います。

## serve

repo ごとに待機の runner を 1 つ保つ常駐の loop です (#803 の PR 2)。`once` と `cleanup` には手を入れず、子の process として
起こします。子の command は、`serve` を動かしている Ruby (`RbConfig.ruby`) と、この script の path です。`serve` が持つのは、
いつ起こすか、いつ止めるかだけで、state の記録と GitHub の登録には触れません。上の不変条件は、子の `once` と `cleanup` が
そのまま守ります。

- 子は `serve` の stdout と stderr をそのまま継ぎます (pipe にしない)。`serve` 自身も、1 行ずつ stdout に出します。書き込みが失敗
  として返る (`IOError` など) ときは、出力を捨てて、止める処理を続けます。読まない相手の pipe で書き込みが止まる形は、下の
  「限界」にあります。
- 子は `serve` と同じ process group にいます。端末の Ctrl-C は、子にも直接届きます。

### 約束と前提

`serve` の約束は次の 4 つです。

1. signal を確かめた (main の loop が flag を読んだ) 後は、新しい子を起こさない。trap は flag と最初の signal の時刻を記録する
   だけです。flag を読んだ後・起こす前に届いた signal では、その子は起こされ、次の周回で TERM を受けます。
2. 子への TERM は、trap の中でなく、ふつうの終わり・signal・例外の共通の出口から、追っている子の全部に送る。子は
   `Process.spawn` が返した直後に、追う一覧に入れます。
3. `serve` が戻るとき、直接起こした子は全部終わっているか、終わっていない子の repo と種類 (`once` か `cleanup`) を出している。
4. 子は `serve` の lock を継がない。

前提 (信じるもの) は次のとおりです。

- `once` は、TERM を受けてから約 60 秒で戻る (上の「止めるときの時間」)。
- `cleanup` は signal を trap しない。TERM を受けると、そのとき動いている gh か docker の子 (`serve` から見て孫) が終わるのを
  待ってから終わる (Ruby の Open3 の後始末が子を待つ。2026-11-30 に、6 秒の子で、TERM の後 6 秒で終わると測った)。子の期限は、
  TERM の後は効かない。子が返らなければ、`cleanup` も残り、`serve` は 75 秒の後にその子を出して戻る。KILL では直ちに終わり、
  孫は自分の呼び出しを終えるまで残りえます。どの時点で終わっても、上の不変条件は守られる (記録を外すのは根拠がそろった後だけ)。
  孫は記録を書き換えないので、途中の DELETE が後から効いても、記録は残り、次の `cleanup` が 10 分の規則で外します。途中の
  `docker stop` が後から効いたときも、記録は残り、次の `cleanup` が、止まったと確かめてから後片付けをします。
- Ruby が開く file は close-on-exec なので、`serve` の lock も、`once` の repo の lock も、子と孫には渡らない。

### 段

1. `GH_REPO` と `GH_HOST` を確かめ、設定を読みます (誤りなら exit 2)。設定は起動のときに 1 回だけ読みます。
2. state の dir に `serve` の lock (`lock-serve`) を取ります。他の `serve` が持つときは exit 3、lock の file を開けないときは
   exit 1 です。`serve` が state に書くのは、この lock の file だけです。
3. `cleanup` の子を、最初と、前の `cleanup` を起こしてから 10 分ごとに起こします。前のものが動いていれば重ねず、終わってから
   起こします。起こせなかったときは、30 秒後に起こし直します。exit 1 と 2 は、1 行出して続けます。
4. 設定の `repos` のそれぞれに、`once` の子を 1 つずつ起こします。子が終わったら、次の表のとおりに間を空けて、次を起こします。

| 子の終わり方 | 次を起こすまで |
| --- | --- |
| exit 0 で、10 秒以上動いた | 前の子を起こしてから 20 秒たつまで待つ (たっていれば、すぐ)。失敗の数を 0 に戻す |
| exit 0 で 10 秒未満、exit 1、signal で終わった、表に無い code、子を起こせない | 失敗の数を 1 つ増やし (6 で頭打ち)、子が終わってから 30 秒 × 2^(数 − 1)。最大 10 分 |
| exit 2 (repo が設定から外れた、設定の誤り) | 子が終わってから 10 分。倍にせず、repo は loop から外さない |
| exit 3 (同じ repo の `once` が動いている。人の手の `once` など) | 子が終わってから 10 秒 |

exit 0 の間を、動いた時間で長くしないのは、短い job (lint など) が続いたときに遅らせないためです。10 秒未満の exit 0 を失敗と
同じにするのは、壊れた JIT の設定を受けた runner が、1 秒ほどで exit 0 で終わるためです (2026-11-29 に、network を切った
container で測った)。そのまま 20 秒の間で起こし直すと、JIT の runner を作り続けます。

`repos` に足した repo は、`serve` を起動し直すまで扱いません。外した repo は、子の `once` が設定を読み直して断る (exit 2) ので、
新しい runner は作られません。動いている子は、`serve` を起動し直すと止まります。`repos` が空なら、`once` は起こさず、`cleanup`
だけを続けます。

### serve を止めるとき

- INT・TERM・HUP を受けたら、新しい子を起こすのをやめ (間の待ちも打ち切る)、追っている子の全部に TERM を送ります。
- 子が全部終わるまで、最初の signal から 75 秒まで待ちます (2 回目の signal で延ばさない)。全部が終われば exit 0 です。
- 75 秒たっても終わらない子があれば、その repo と種類を出して、exit 1 で戻ります。子に KILL は送りません (KILL は container を
  止めず、見張りを外すだけなので)。
- `serve` の中で想定外の例外が起きたときも、同じ出口で子に TERM を送り、そこから 75 秒まで待ってから、exit 1 で戻ります。

launchd で起動するときは、`serve` が戻るまでの 75 秒より長く待つように設定します。launchd の `ExitTimeOut` (TERM から KILL
までの待ち) の既定は system が決め、`man launchd.plist` に数はありません。launchd は、job が終わった後に同じ process group に
残った process を止めます (`AbandonProcessGroup` が false の既定)。dotfiles#656 の plist は、`ExitTimeOut` を 90 秒、
`AbandonProcessGroup` を true にしています。75 秒を過ぎても終わらない子は、止められずに残ります (子に KILL を送らない上の約束と
同じ)。

## state

`${XDG_STATE_HOME:-~/.local/state}/agent-tools/ci-runner/` (env の `AGENT_TOOLS_CI_RUNNER_STATE_DIR` で替えられる) に、runner ごとに
1 つの記録 (`<名前>.json`: repo・名前・container の名前・作った時刻の 4 つだけ) と、repo ごとの lock の file と、`serve` の lock
(`lock-serve`) を置きます。dir は
0700 で、自分の持ち物で、group と other が使えないことを確かめます。JIT の設定と token は書きません。4 つの key のほかを持つ
記録は、読めない記録として扱います (消さずに知らせる)。

記録の置き方 (`once` の段 4) は次のとおりです。

1. 一時 file (`<名前>.json.tmp-<pid>`、0600) を、同じ名前の file が無いときだけ作ります。
2. その file の lock (flock の排他) を取ってから、中身を書きます。
3. link で記録の名前 (`<名前>.json`) を付け、一時 file の名前を外します。記録は lock が付いてから見え、書きかけの記録は見え
   ません。link は同じ名前の file を上書きしません (rename は上書きし、上書きされた記録の持ち主の lock が path から外れる)。
4. lock は、`once` が終わるまで持ちます。記録を外すのは、lock を持ったまま行います。

どこかで失敗したら、自分で作れた一時 file だけを消し、POST の前に exit 1 で止めます。前からあった一時 file や記録は、消さず、
書き換えません。

`cleanup` は repo の lock を取りません (`serve` の下では、同じ repo の次の `once` がいつも持つため)。記録ごとに、次の順で扱います。

1. 記録を 1 回だけ開き (symlink は開かない)、その descriptor で中身を確かめます。開けない、形が違うときは、読めない記録として
   知らせます。
2. lock を待たずに試します。取れなければ、記録を書いた `once` か別の `cleanup` が扱っているので、「残します」と出して残します
   (exit 0)。
3. 取れたら、path がまだ同じ file (dev と inode) を指すかを確かめます。別の process が外した後や、別の file に替わった後なら、
   何もしません。記録は置いた後に書き換えないので、読んだ中身はその file のものです。
4. container を名前と label で探します (`docker ps`)。答えは、動いている・動いていない・問い合わせられない、の 3 つです。
   - 動いていない: 記録を作ってから 10 分たっていれば、`once` と同じ後片付けの関数に渡します。名前で見つからない記録は、作って
     から 10 分たつまで残します (exit 0 のまま「残します」と出す)。10 分たっていなければ、container が後から現れうるので (上の
     「前提と不変条件」)、登録は名前で引いて消すのを試み、記録は残します (exit 0 のまま「残します」と出す)。後から現れた
     container は、10 分たった後の `cleanup` が止めます。
   - 動いている: 記録を書いた `once` が居ないので、止めます (#803 の PR B)。`docker stop` (猶予 10 秒、失敗したら `docker kill`) を、
     止まったと `docker ps` で確かめられるまで 5 秒ごとに繰り返します。期限は、その記録で止め始めてから 60 秒です (記録ごとに
     決め、前の記録の期限を引き継がない)。途中の `docker ps` の失敗は、止まったと確かめられなかったものとして、期限まで確かめ
     直します。止まったと確かめたら、「止めるのを試み、止まったと確かめました」と出し (止めるのが効かずに container が自分で終わった
     ときも同じ。確かめた事実だけを出す)、`once` と同じ後片付けの関数に渡します (container は作られた後なので、
     後から現れる形は無く、10 分を待たない)。期限は止めるのをやめる時刻で、戻るまでの上限ではありません。期限の直前の確かめの
     `docker ps` には最低 1 秒を渡し、期限を過ぎた子を止めるときは TERM から KILL まで 5 秒待つので、止め始めてから約 66 秒まで
     かかりえます。その前の最初の `docker ps` は、ほかの子と同じ 60 秒の期限 (と止める猶予の 5 秒) なので、1 つの記録の処理は、
     後片付けの gh の呼び出しを除いても、約 131 秒までかかりえます。
   - 問い合わせられない: 止めるのを試しません (container の有無が分からないまま、stop と kill を重ねない)。
   - 期限までに止まったと確かめられない、問い合わせられない記録は、container が動いているかもしれないものとして後片付けに
     渡します。登録は名前で引いて消すのを試み (`once` と同じ)、記録は残して、exit 1 にします。登録が消えれば、見張りの無い
     container の runner は次の job を受けません。

止める間も、記録の lock は持ったままです。別の `cleanup` は、その記録を扱いません。ただし、この排他は `cleanup` が生きている
間だけです。TERM では、`cleanup` は動いている子が終わるまで残る (上の「serve」の前提) ので、lock も持ったままです。KILL で
`cleanup` が終わると lock は外れ、途中の `docker stop` の子は残りえます。次の `cleanup` の `docker stop` と重なっても、同じ
container に stop と kill を重ねるだけで、後片付けは止まったと確かめた後に限るので、不変条件は守られます。

記録の `container` の値は、`docker stop` と `docker kill` に渡ります。記録を読むとき、`container` が名前と同じ値で、名前が
`agent-tools-ci-` と 16 桁の小文字の hex の形であることを確かめます。形の違う記録は読めない記録になり、docker に渡りません。

設定の `repos` から外した repo の記録も扱います (公開に切り替える手順で、外した後に片付けるため)。

## 限界

- private の確かめと runner の作成・起動の間、動いている間の確かめの間 (public が返れば検知まで最大 60 秒、判定できない状態が
  続けば最大で約 190 秒) には時差があります。repo を公開に切り替える
  前に、設定の `repos` から外し、動いている `once` を止めてください (下の「公開に切り替えるとき」)。
- 動いている間の確かめで判定できない (GitHub の API の一時的な失敗など) 状態が 120 秒続くと、container を止めます。その job は
  取り消しになります。判定できない間に repo が public になると、気づくのが遅れます (上の約 190 秒)。接続が途切れている間は
  container の中の runner も GitHub と通信できないと見ていますが、確かめていません (#824)。
- `docker stop` も `docker kill` も 60 秒のうちに効かないときは、container が残りえます (名前を出して知らせる)。記録が残るので、
  後の `cleanup` が止め直します (`serve` の下では 10 分ごと)。`cleanup` でも止まらなければ、`cleanup` は exit 1 を返し続けます。
- docker に問い合わせられない間 (colima の VM が止まっているなど) は、`cleanup` は記録を残して exit 1 を返します。`serve` は
  1 行出して続け、次の `cleanup` を早めません。docker が戻った後の確かめ直しは、ふつうの 10 分ごとです。
- 「名前で見つからない」の判断は、GitHub の一覧に頼ります。作ってから 10 分たった後の一覧が、残っている登録を落として
  返した場合は、記録を外します (登録は残りえます)。
- signal を受けたと確かめた直後に届いた signal では、gh の POST が起動されえます。そのときも不変条件は守ります (gh を止め、
  記録を残し、後から出た登録は `cleanup` が消す)。
- 同じ container の job は、runner の process の初めの env (`/proc/<pid>/environ`) から JIT の設定を読みえます。その 1 job の
  runner の資格に限られます。host の gh の token は container に渡しません。
- `no-new-privileges` と `--cap-drop ALL` のため、job の中で `sudo` は使えません。apt などが要る repo は、道具を入れた image を別に
  用意します (今は公式の image だけを受ける)。
- GitHub の runner は x64 の Ubuntu で、手元は arm64 の Linux です。x64 にしか無い道具は、repo の workflow の側で代わりを用意します。
- container は、GitHub への通信のために外へ出られます。2026-11-28 の実機の smoke (colima の default の profile) では、container から
  lima の host の gateway (`host.lima.internal`) を通して、host の loopback で待ち受ける service (4318 番の otel-lgtm) に届きました
  (HTTP 404 が返った)。docker の bridge の gateway (`172.17.0.1:4318`) には届きませんでした。runner 専用の colima の profile
  (VM `ci`。dotfiles#656) では、起動のたびに VM の中の nftables の規則が、container から host の gateway への転送と、IPv6 の
  転送を落とします。2026-11-29 に、同じ測り方で `host.lima.internal:4318` が timeout になることを確かめました (dotfiles#656 の
  コメント)。IPv4 で塞ぐ宛先は host の gateway だけで、LAN の機器や、host の全 interface で待ち受ける service には届きえます。
  規則を作る script が失敗すると、VM は規則なしで起動します。dotfiles の doctor が、動いている VM に規則がかかっているかを見ます
  (どちらも dotfiles の側の限界)。
- `docker_context` の名前から、接続先が専用の VM であることまでは確かめられません。
- `cleanup` は、今の設定の `docker_context` で container を探します (記録には context を書かない)。`docker_context` を変える前に、
  動いている `once` を止め、`cleanup` で記録を無くしてください。
- 一覧を引けない間 (権限が無い、repo を消した・名前を変えた) は、記録が残り、`cleanup` は exit 1 を返し続けます。repo がもう
  無いときは、state の記録の file を手で消します。
- `once` と `serve` の stdout と stderr を、読まない相手に pipe でつなぐと、出力の書き込みで止まりえます (signal の後の期限も
  効かない。`serve` は、その間は子に TERM を送れない。子は `serve` の出力を継ぐので、子の書き込みも止まる)。file か、読み続ける
  相手につなぎます。launchd で起動するときは、`StandardOutPath` と `StandardErrorPath` に file を指定します。
- `serve` の待機の runner は repo ごとに 1 つなので、同じ repo の job は 1 つずつ走ります。job ごとに、runner の起動 (実機の
  smoke で約 4 秒) がかかります。CPU と memory は、repo の数の container の分が要ります (上限は colima の VM の大きさ)。
- API の呼び出しは、待機の間の確かめが repo ごとに 1 時間に 90 回、job ごとに約 6 回 (確かめ 2 回・作成・一覧・削除) です。gh の
  上限 (2026-11-29 に `gh api rate_limit` で測って 1 時間に 5,000 回) は、ほかの gh の利用と共有です。container が 10 秒から 20 秒の
  間に exit 0 で終わる誤りが続くと、repo ごとに 1 分に 3 回 runner を作り直し、1 時間に約 1,100 回を使います。
- `serve` を起動し直すと、待機の runner は全部作り直しになります (job の途中なら、その job は取り消し)。
- `once` が手で KILL されるなどして落ちると、container は動き続け、その runner は、次の `cleanup` が止めるまで、公開範囲の
  見張りの無いまま job を待ちます (machine の強制終了では VM も止まるので、container は残らない)。`serve` の下では、`cleanup` は
  `serve` の起動の直後と 10 分ごとに流れます。
  job の途中なら、その job は取り消しになります。`serve` は子に KILL を送らないので、この形を新しく作りません。
- KILL された `once` の docker の client が、記録を作ってから 10 分より後に container を作る形 (image の取り込みが長い、docker の
  daemon が返らない、など) は、上の前提の外です。そのとき記録はもう外れていて、container は見張りも後片付けも無いまま動きえます
  (10 分のうちに流れた `cleanup` が登録を消していれば、その runner は job を受けられないと見ていますが、確かめていません)。
- `serve` を起動した直後は、`cleanup` と新しい `once` が同時に動きます。KILL で落ちた `once` の container を止める前に、新しい
  runner が登録されることがあり、短い間、同じ repo の runner が 2 つになります。古い container は、KILL の後から見張りの無いまま
  動いていたので、この重なりで危うさは増えません。
- 記録の lock を取らない前の版 (#803 の PR 2 まで) の `once` が動いている間に、この版の `cleanup` を走らせると、その記録を持ち主の
  居ないものとして扱い、container を止めます (job の途中なら取り消し)。記録の lock を取る版 (PR A) を配備するときは、`once` と
  `serve` が動いていないことを確かめてからにします。container を止める版 (PR B) を配備するときは、前の版の `once` が動いて
  いないことを確かめます。
- 人の手で記録を写す・置き換える・外す形は、lock の守りの外です。
- link の前に落ちた `once` の一時 file (`<名前>.json.tmp-<pid>`) は残ります。POST の前なので、登録はありません。`cleanup` は記録と
  して扱わないので、残ったものは人が消します。
- machine が眠っている間は CI が進まず、merge も待ちになります。

## workflow の書き方

private の repo の job は、`runs-on` を公開範囲で選ぶ次の形の式にします。private なら手元の runner、public なら GitHub の
runner を選びます。

```yaml
runs-on: ${{ github.event.repository.private && fromJSON('["self-hosted","linux","arm64"]') || 'ubuntu-26.04' }}
```

- 配列の label は、`serve` と `once` が作る runner の label (`self-hosted`・`linux`・`arm64`) に合わせます。runner が持たない label
  を足すと、job は待ちのままになります。`||` の後は GitHub の runner の label です。
- 2026-11-29 に、試し用の private repo で、push・手で起こす (`workflow_dispatch`)・同じ repo の branch からの `pull_request` の 3 つ
  で、この式が上の 3 つの label を選ぶことを確かめました (job の API の `labels`)。`schedule`、fork からの PR、
  `pull_request_target` は確かめていません。`github.event.repository.private` が読めない event では、式は `||` の後を選ぶ
  はずです。
- `personal-ci-check` の `self-hosted-fixed` が、式を含まずに self-hosted を選ぶ書き方を所見にします ([ci-check.md](ci-check.md))。
  この形でない式を見つける規則は作りません (#822 の判断)。この形でない式が self-hosted を選んでいても、sweep は知らせないので、
  下の「公開に切り替えるとき」の 4 で確かめます。式は書き換えの手間を減らすためのもので、守りの本体は public の repo に runner を登録しない
  ことです (fork の PR は workflow を書き換えられる)。

## 公開に切り替えるとき

1. 設定の `repos` から、その repo を外します (repo が 1 つなら、`repos` は空になります)。
2. 動いている `once` を止め (INT か TERM。`serve` で動かしているなら、`serve` を起動し直す)、`personal-ci-runner cleanup` で
   残った登録を消します。`cleanup` は、名前で見つからない
   記録を作ってから 10 分は残し、exit 0 のまま「残します」と出します。state の記録が無くなるまで、時間をおいて繰り返します。
3. repo の settings の runner の一覧に、`agent-tools-ci-` で始まる runner が残っていないことを確かめます。
4. repo を公開に切り替え、workflow が GitHub の runner を選ぶこと (`runs-on` の式) と、CI が通ることを確かめます。

## 検証

`scripts/tests/ci-runner-test.sh` が、偽の `gh` と `docker` で確かめます。偽の gh と docker は、呼び出しごとに結果を指定できます。

- POST: 成功、500 で作られない、500 だが作られる、作ってから返らない、止められた後で作られる、何も作らずに返らない、404、
  起動の前に TERM を確かめられる、確かめた後・起動の前に TERM が届く
- 一覧: 成功、失敗、返らない、遅い、作った直後は runner が出ない、孫の process が出力を持ち続ける
- DELETE: 成功、404 で消えている、404 なのに残っている、失敗、1 回だけ失敗、1 回だけ返らない、遅い
- gh の process: TERM で止まる、TERM を無視する (KILL でだけ止まる)
- docker run: すぐ終わる、125、job を走らせずに終わる (exit 90)、長く動く、stdin を読まない (JIT の設定は pipe の容量を超える長さ)
- docker stop・kill: 成功、何度か失敗してから成功、返らない、待ってから止める、名前ごとに失敗する
- docker run の client: 動いている間に KILL される、止めている途中で KILL される、signal でなく終わって container が残る
- docker ps: 成功、失敗、client が終わった直後の呼び出しで例外、呼び出しごとの答えの列 (動いている・動いていない・失敗・自分で
  終わる)
- 動いている間の確かめ: private、public、失敗、形の違う返事、返らない
- 作った直後の確かめ: public、途中で TERM
- 記録と lock: 記録を書けない、記録を消せない、lock の file を用意できない

「組の表」の case (M01〜M28 と T3〜T16) では、どの case の後にも同じ検査をかけます。遅れて効く偽の子が終わるのを待ってから、次を
見ます。

- 偽の GitHub に `agent-tools-ci-` の runner が残っていれば、その名前の記録も残っている。
- 動いているように見える偽の container が残っていれば、その名前の記録も残っている。
- 偽の gh と docker の process が残っていない。
- TERM を送った case では、`once` が期限のうちに戻った。
- 全部の呼び出しを成功にし、記録を 10 分より前に作ったことにして `cleanup` を流すと、runner も記録も container も残らない
  (残った container は、`cleanup` が止める)。

T3〜T8・T10・T12〜T14 は、期限を 7 秒・あきらめを 3 秒・止め直しの間を 3 秒にした `once` を、返らない偽の gh と docker で流します
(helper は差し替えない)。T8 だけは期限を 10 秒・あきらめを 4 秒にします。止めた POST の gh が KILL までの猶予の 5 秒を使い切った後に、
一覧の gh が期限のうちに起動して返らない所まで進む残りを、CI の負荷でも残すためです。T1 は短い上限で、container を待つ helper を
直接呼びます。想定外の例外 (T2) は helper の差し替えで起こし、T9 はその後の出力も失敗させて、出力より先に container を止める
ことを見ます。T11 は、止める段の例外と返らない DELETE を重ね、`once` の終わりに gh の process が残らないことを見ます。T15 と
T16 は、docker の client だけが終わった後の例外 (名前で止める段、`docker ps`) で、名前で止めることを見ます。M27 は、
記録を書いた直後に自分へ TERM を送り、gh の POST を起動せずに記録を外すことを見ます。M28 は、確かめた後・起動の前に TERM を
入れ、記録が残ることと、止めた POST が後から効いた形 (test が登録を置く) でも `cleanup` が消せることを見ます。偽の子が
狙った状態まで進んだことは、時間でなく記録で確かめます。

- 偽の gh は、入った分岐 (公開範囲の確かめの結果、POST・一覧・DELETE の形、1 回だけの失敗、遅延、TERM の無視)、返事に入れる
  repo の名前、返した POST の返事の形 (形を変えた後の実物から) を記録します。偽の docker は、呼び出しと、container の終わりの
  exit code、client だけが終わる分岐、返らない stop の分岐を記録します。
- TERM を送る時機は、その記録か目印を待ちます。M05・M06 は POST の副作用の後に置く目印、M24 は返らない確かめに入った記録、
  T10 は `docker stop` の呼び出し、T11 は返らない DELETE に入った目印です。
- 遅れて出る登録 (M06) は、期限付きで出るのを待ちます。
- 障害を仕掛けた case は、終わった後に、その障害を実際に通った記録があることも確かめます (`reached`)。確かめられなければ、
  その case は失敗です (検査が空振りで通ることを防ぐ)。例外を仕掛ける case (T2・T9・T11・T15・T16) は、例外を出す所に置いた
  目印を確かめ、出力を見られる case では、例外の受け口を通った文言も確かめます。docker の client を KILL する case
  (T10・T12・M23) は、止めた client があったことを確かめます。
- 証拠の基準は、その仕掛けを外すと、その case が落ちることです。外し方は、偽の gh と docker がその分岐に入らない、KILL が
  何にも当たらない、自分への TERM を送らない、例外を出さない、のどれかです。
- 固定の待ちを使うのは、自分に送った TERM の処理を待つ所 (M27・M28) だけです。M28 は、偽の gh がどこまで進んだかに
  頼らない形にしてあります。

`serve` は、`scripts/tests/ci-runner-serve-test.sh` が、子を偽の子に差し替えて確かめます。偽の子は、計画の file のとおりの秒と
exit code (と、自分への KILL、TERM の無視) で終わり、起動・TERM・終わりを時刻つきで記録します。間と期限は、`serve` の process の
中で短くします (間の表の 20 秒・10 秒・30 秒・10 分・10 秒は、2 秒・1 秒・1 秒・3 秒・0.5 秒、上限の 10 分は 4 秒、`cleanup` の
10 分は 3 秒、止めるときの 75 秒は 3 秒)。見るのは、間の表の各行 (子が終わってから次を起こすまでの秒)、`cleanup` を重ねないこと、
`cleanup` を起こせないときの起こし直し、子を起こした直後と間の待ちの途中と `cleanup` の間の signal、期限を過ぎた子 (KILL を送らない、2 回目の signal で延ばさない)、
`serve` の中の例外、`serve` の lock (2 つ目、KILL の後、開けない)、設定 (`GH_REPO`、誤り、起動の後に足した repo、空の `repos`)、
子の出力、記録に触れないことです。

本物の子を起こす経路は、`ci-runner-test.sh` の RS1 が見ます (子の command を差し替えない)。container がすぐ終わる間は `once` を
起こし直し、container が動いている間の TERM で、`once` が container を止めて登録を消してから、`serve` が戻ります。RS2 は、
`once` を KILL で落として docker の client だけが残ったときに、次の `once` が repo の lock を取れることを見ます。

記録ごとの lock (#803 の PR A) は、A-E01〜A-E32 が見ます (ID は PR A の期待値の表と同じ。A-E31 と A-E32 は review で足した組)。

- 記録を書いた `once` が動いている間 (POST の前、POST の途中、container が動いている間、自分の DELETE の途中) は、`cleanup` が
  lock を取れず、一覧も docker も見ずに残すこと (A-E01〜A-E04)。記録が 10 分より古く、登録が一覧に無くても同じこと (A-E31)。
- 2 つの `cleanup` が同時に動くと、1 つ目が DELETE の途中の記録を、2 つ目は扱わないこと (A-E32)。
- その `once` を KILL で落とすと、POST の gh や docker の client が動いたままでも lock が外れ、`cleanup` が扱えること
  (A-E02・A-E08・A-E10)。container が止まった後なら、止めずに登録を消して記録を外すこと (A-E12)。動いていれば止めること
  (下の PR B)。
- 同じ repo の `once` が動いていても、持ち主の居ない古い記録を扱えること (A-E20・A-E23)。別の process が lock を持つ記録だけを
  残すこと (A-E21・A-E22)。
- symlink の記録 (A-E25)、残った一時 file (A-E27)、同じ名前の一時 file や記録がすでにあるとき (A-E28)、開いた後に path が替わる・
  消えるとき (A-E29)。

持ち主の居ない記録の container を止める形 (#803 の PR B) は、B-E… の case が見ます (ID は PR B の期待値の表と同じ)。止める期限を
5 秒、確かめ直しの間を 1 秒に縮めた `cleanup` を流します。B-E13 だけは止める期限を 6 秒にします。2 回目の試しで docker stop と
kill の両方を呼ぶ残り (2 秒以上) を、CI の負荷でも残すためです。

- KILL で落ちた `once` の container を止め、止まったと確かめてから登録を消して記録を外すこと (A-E10・E28)。止めた後の
  `docker ps` が DELETE より前にあること (E28)。動いている `once` の container には触れないこと (B-E25)。
- `once` が docker の client を起動した後、container が現れる前に KILL されたとき、作ってから 10 分たつまでは記録を残し (登録は
  消す)、後から現れた container を、10 分たった後の `cleanup` が止めること (B-E31。review で足した組)。
- stop の後もまだ動いていると返れば止め直すこと (B-E11)、kill だけが効く (B-E12)、途中で自分で終わる (B-E15)、途中の
  `docker ps` の失敗を「止まった」と読まないこと (B-E16)。
- 止まったと確かめられない (stop も kill も効かない B-E13、返らない B-E14、`docker ps` が失敗し続ける B-E17)、docker に問い合わせ
  られない (B-E08・B-E09) ときは、期限のうちに戻り、登録は消し、記録を残して exit 1 にすること。
- 記録ごとに期限を決めること (1 つ目で期限を使い切っても、2 つ目を止める。B-E18・B-E24)。
- 止めた後の後片付け (DELETE の失敗 B-E19、名前で見つからない若い記録と古い記録 B-E20・B-E21)。止まったと確かめられず、DELETE も
  失敗したときに、2 つを別の行で出すこと (B-E13 delete)。登録を消して外した記録と、名前で見つからずに外した記録を、別の
  行で出すこと (E28・A-E08)。10 分より長く動いた `once` が、名前で見つからずに記録を外して exit 0 で終わること (long job)。記録の lock を確かめられないときに、扱わずに残すこと (lock fails)。
- 2 つの `cleanup` (止めている途中の 2 つ目は扱わない B-E04)。TERM では動いている `docker stop` が終わるまで lock を持つこと、
  KILL で残った `docker stop` と次の `cleanup` が重なっても片付くこと (B-E26)。
- 形の違う記録 (名前と違う `container` を含む) の値を docker に渡さないこと (B-E06)。
- `once` の側で、docker の client が先に終わり、`docker ps` も失敗し続けるとき、問い合わせの失敗を「止まった」と読まず、記録を
  残すこと (B-E29 ps。PR B の変異で見つけた、前からの test の穴)。

公開範囲を判定できないとき (#824) は、V-E… の case が見ます (ID は #824 の期待値の表と同じ)。確かめの間隔を 1 秒にし、許す秒を
env で縮めて流します。V-E16・V-E14・V-E08 は、確かめの間隔を process の中で 0.5 秒に替えます (env は整数の秒だけを受けるため)。
M22 は確かめの gh の期限 (20 秒) を、V-E19 は確かめ直しの間 (10 秒) を、process の中で 12 秒と 4 秒に縮めます。本物の 20 秒と
10 秒は、helper を直接呼ぶ検査が固定します。

- 判定できない答えが 1 回だけなら止めずに続けること (V-E16)、private を挟めば数え直すこと (V-E14)、続けば許す秒の後に止めて
  後片付けをすること (V-E17)、同じ途切れで一覧も失敗すれば記録を残すこと (V-E28)。
- public を示す返事は、判定できない答えの後でも、名前の違う返事でも、すぐ止めること (V-E15・F1・M15)。
- 返らない確かめを gh の期限 (縮めた 12 秒) で切り、1 回の期限切れでは止めず、続いた最初の確かめを始めた時から数えること (M22)。
  ほかの 10 秒の定数で切る誤りと見分けられるよう、期限は 10 秒と違う値にします。
- 失敗の種類を 1 行ずつ出し、gh の本文を出さないこと (V-E08)、確かめ直しを待つ間の signal (V-E23)、起動の前の確かめの出力
  (V-E03・V-E05)。失敗の種類の決まった言い方、公開範囲の分け方、env の読み方は、helper を直接呼んで見ます。

ほかに、設定の検査 (形・範囲・境界・key の重なり・symlink・権限・大きさ)、公開範囲の判定、JIT の設定が stdin の 1 行で届き、
出力・docker の引数・state に出ないこと、docker の引数 (付ける option と付けない option)、記録の形、同じ repo の lock、`cleanup` の
個別の場合 (動いている container を止める、docker に問い合わせられない、ほかの名前の runner、同じ名前の 2 つ、0 の id、若い記録と古い記録、
壊れた記録) を見ます。

実機の smoke は、合格の条件を先に #803 に書き、人が 1 回流します。
