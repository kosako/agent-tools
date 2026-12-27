# Register / Catalog

register は、shared assets を検証し、tool への反映を許可してよい状態を
catalog に記録する step です。

この document は設計です。`register.sh` の実装コードは含めません (実装状態は末尾の節)。

## 目的

- sync / connect / status / doctor が「どの asset を扱ってよいか」を catalog で判断できるようにする。
- 自動 check の結果と承認の関係を機械可読にする。
- tracked manifest を自動書き換えしない。

## Catalog の形式と置き場所

- 形式は JSON。status contract と同じく機械可読を優先する。
- 置き場所は `generated/catalog.json`。`generated/` 配下なので Git では ignore され、
  いつでも再生成できる。
- catalog は commit しない。tracked source は manifest だけが source of truth。

catalog は **target-artifact 単位** (catalog_version 4) です。1 つの asset が複数 target を
持つ場合、target ごとに entry を 1 つずつ出します。各 entry は `target` と
`artifact_kind` を持ち、sync はこれを見て配置先を分岐します。

```json
{
  "catalog_version": 4,
  "assets": [
    {
      "name": "personal-example",
      "target": "claude-code",
      "artifact_kind": "skill",
      "kind": "workflow",
      "visibility": "public",
      "source": {
        "path": "shared/workflows/personal-example.md",
        "format": "markdown"
      },
      "build_id": "sha256:<full 64 hex of framed source content>",
      "manifest_path": "shared/workflows/personal-example.asset.yml",
      "manifest_digest": "<sha256 hex of manifest bytes>",
      "checks": {
        "manifest_validation": "pass",
        "prompt_injection_static": "pass"
      },
      "registration": "registered"
    }
  ]
}
```

### `build_id`

source content の決定的 hash (build の marker と同じ計算)。doctor が catalog の
鮮度判定に使う。mtime には依存しない。

形式は **full SHA-256 (64 hex)** で、directory source は各 part (相対 path / file bytes) を
**length-framing** して連結する (catalog_version 4, #184)。旧形式 (12 hex 切り詰め +
無区切り連結) は、外部由来の悪性コンテンツを脅威フレームに置くと衝突探索・構造的衝突
(part 境界の移し替え) の余地があったため廃止した。

### `manifest_path` / `manifest_digest` (v3, #148)

登録判断 (risk / review / targets) は manifest に依存する。register 時の manifest file
bytes の SHA256 を entry に記録し、reader が「register 後に manifest が変わった catalog」を
検出できるようにする。**sync は不一致の entry を配置せず** `manifest changed; run
scripts/register.sh first` で skip し (fail-closed)、**connect も同じ理由で instruction の所有確立を
skip** し、**doctor は stale として warn** する。
digest 計算は `Assets.manifest_digest` に一元化 (register と reader で割れない)。

### `registration`

registration は target-artifact 単位で決まります。

| value | 意味 |
| --- | --- |
| `registered` | sync が配置してよい。 |
| `human_review_required` | 承認が要るのに有効な承認が無い (medium finding / medium・unknown の宣言 risk / script・plugin artifact)。sync は配置しない。 |
| `unsupported` | その target では artifact を build できない (artifact_kind 非対応 / instruction が directory format など)。sync は配置しない。 |

### ビルド可能性の証明 (registered != buildable を防ぐ)

register は各 target-artifact について artifact_kind を解決し、build できるかを
確認してから registration を決めます (実 build はしません。support matrix /
source format / output path の確認のみ)。build できない target-artifact は
`unsupported` とし、`registered` にしません。これにより「catalog 上は registered
なのに build できない」サイレント断裂を防ぎます。artifact_kind 解決と buildable
判定は `scripts/lib/artifact_targets.rb` に集約し、build / register / check-manifests が
共有します。

## Gate は build / register / sync で一貫させる

安全判定の source of truth は **致命 gate** (`scripts/lib/gate.rb`)。build と register が
同じ判定を共有するので、同じ asset に対して両者の合否は必ず一致する。
register は gate の評価の途中で作った injection の finding と manifest の一覧を、medium finding の帰属に使い回す
(同じ run の中で検査を走らせ直さない。#569)。build と register を別々に実行したときは、それぞれが gate を評価する。

致命 gate (どれか 1 つでも該当すれば fail):

- root に `shared/` が無い (agent-tools の repo ではない。#305)。
- manifest validation error。
- static injection high finding。
- 宣言 risk (prompt_injection / privacy) が `high`。
- `review.human_review: rejected`。

致命 gate を通った後の medium の扱いは段階で異なる:

- **build**: medium では止めない。artifact を `generated/` に生成する (中間物)。
- **register**: medium を `human_review` と突き合わせ、catalog に
  `registered` / `human_review_required` を記録する (次節)。
- **sync**: catalog を読み、`registration: registered` の artifact だけ配置する。
  `human_review_required` / catalog 不在の artifact は配置せず、理由つきで skip する。
- **connect**: instruction の所有確立 (初回配置) の前に catalog を読み、`registered` で
  `manifest_digest` が一致し、generated の marker が entry と一致する instruction だけを配置する。
  それ以外は理由つきで skip する (初回配置で sync の gate を迂回させないため)。

これにより「build は生成するが、承認が要るのに有効な承認が無いものは sync が止める」という
一貫した流れになる。

## Register の意味論

- 単位は repository 全体。register の実行は catalog を丸ごと再生成する。
- register = 致命 gate + medium 突き合わせ + catalog 書き込み。
- catalog 書き込みが唯一の副作用で、書き込み先は `generated/` のみ。
- 出力の経路 (`generated/` そのものから書き込み先まで) に symlink があるとき、単一 file の書き込み先が
  regular file でない (directory など) とき、build が旧い skill の dir を消しきれないときは、register も
  build もその時点でそれ以上書かず、理由を出して exit 1 で止める。設定ミスで出力先が `generated/` の外を
  指したときの事故よけで、攻撃の防御としては扱わない (検査の後の差し替えは [sync-policy](sync-policy.md) の
  既知の限界と同じく対象外, #386)。

## 承認の意味と根拠 (#1026)

manifest の `review.human_review: approved` と、`approved_build_id`・`approved_artifact_kind` の組を、この文書では
**承認** と呼ぶ。承認が要る理由は 3 つあり、何を根拠に承認してよいかが違う。2 つ以上に当たる asset には、当たるものすべての
根拠が要る。

| 承認が要る理由 | 承認の根拠 |
| --- | --- |
| script / plugin artifact に解決される | その内容を入れた PR が、運用 instruction の「個人 project の GitHub の操作と merge」の条件 (別の AI の review、必要な CI、merge 前の検査) を満たして merge されたこと。人が review して merge した PR も根拠になる。 |
| medium finding がある、または宣言 risk に `medium` がある | script / plugin artifact と同じ。ただし、下の「medium の asset で、人が見て merge する変更」に当たる PR では、人が内容を見て merge したこと。 |
| 宣言 risk に `unknown` がある | 人の review (human review)。どの変更でも要る。 |

- 承認の値は、変更の作者 (agent か人) が最終版の source から計算し、同じ PR に入れる。書いた時点では、まだ根拠は
  そろっていない。review の後に source を変えたら、計算し直して review を受け直す。
- `approved_build_id` は承認した内容を、`approved_artifact_kind` は承認した配布形態を固定する。どちらも、誰が確認したかは
  表さない。確認の記録は、PR の review の結果コメントと check に残る。
- `human_review` と `human_review_required` は、承認の根拠が人の review だけだった頃に付けた名前で、manifest・catalog・
  status の契約で使っているので変えない。この値だけでは、人の review が済んだことを意味しない。
- この節の根拠を変える PR は、人が merge する。配ってよい条件を agent が自分で広げないため。

次のことは保証しない。

- register が見るのは値の一致だけで、PR の review や merge が済んでいるかは見ない。
- 下の「medium の asset で、人が見て merge する変更」に当たるかの判定は、register にも `personal-merge-preflight` にも無い。
  preflight が ok でも、当たる PR の merge は人が行う。この区別は手順で守る。
- GitHub の ruleset が強制するのは、main への変更が PR を通ることと、必要な CI の成功まで ([repo-baseline](repo-baseline.md))。
  別の AI の review と merge 前の検査は、手順で守る。
- `setup.sh --apply` は、配る元が手元の `origin/main` の先端と同じかを照合する (#1094。
  [install-and-usage](install-and-usage.md) の「配る元の照合」)。`--allow-unmerged` を付けたとき、`sync.sh --apply` を直接
  走らせたとき、手元の `origin/main` が古いときは、merge 済みの最新の内容であることを見ない。ここは手順で守る。

### medium の asset で、人が見て merge する変更 (#1028)

medium finding があるか、宣言 risk に `medium` がある asset では、次のどれかに当たる PR は、merge の条件を満たしても agent は
merge せず、人が内容を見て merge する。変更の前と後のどちらかで medium なら、この節に従う。

比べるのは、merge する時点の base branch の先端 (以下 base) にある版と、PR をそこへ取り込んだ結果とする。asset を変える
PR では、review の後に base でその asset の source か manifest が変わっていないかを、merge の直前に見る。変わっていたら、
取り込んだ結果で条件を判定し直す。merge 前の検査が ok でも省かない。検査は、base が進んだだけなら review を有効とするため。

差分から機械的に分かるもの:

- base に、その asset の有効な承認が無い。新しく入れるときと、止めていた asset を戻すときが当たる。
- 宣言 risk の値が変わる。上げるときも下げるときも同じ。
- 配布形態 (`approved_artifact_kind`) が変わる、または base の `targets` に無かった tool が 1 つでも加わる。
- medium finding の件数が、file と種類 (category) の組ごとに見て base より増える。行番号のずれだけなら当たらない。

差分を読んで判断するもの:

- 読む private な情報の範囲、保存や出力に残す情報の範囲、書き込み先か送り先が広がる。既存の項目でも、文字数の上限を
  上げる、伏せていた部分を残すなどで、残る情報が増えるなら当たる。
- 上のどれかに当たるかを決めきれない。

PR の作者は、当たる条件か、どれにも当たらない理由を PR の本文に書き、reviewer に重点観点として渡す。書いていない PR は、
決めきれないものとして扱う。作者と reviewer の判断が分かれたときも、人が見て merge する。

## Medium finding と承認の解決

medium finding があれば、その asset には承認が要る。register は finding の path を
asset の source path に対応づけ、manifest の `review.human_review` と突き合わせる。finding の path を
所有する asset が複数あれば、そのすべてに finding を付ける (fail-closed。check-manifests が重複所有を
拒むので、gate を通った構成では 1 つ。#427 の 3)。

- `review.human_review: approved` **かつ** `review.approved_build_id` が現在の build_id と
  一致 **かつ** `review.approved_artifact_kind` が target の resolve 済み artifact_kind と
  一致 → その target-artifact は `registered`。
- それ以外 (`pending` / 欠落 / approved_build_id・approved_artifact_kind 不一致) →
  `human_review_required`。
- `review.human_review: rejected` の asset は、finding の有無によらず register fail
  とする (reject 済み asset が shared/ に残っている状態は矛盾なので、修正か削除を促す)。
- どの asset にも属さない file (`shared/README.md` など) の medium finding は register fail
  (exit 1、catalog を更新しない)。build は medium で止まらないので、この場合は build が通って
  register だけが止まる。

### 承認は内容と配布形態に紐づく (`approved_build_id` + `approved_artifact_kind`, #148 #184)

`approved` 単独の永続承認は「承認後に source が全面的に変わっても registered のまま」に
なる穴。承認には `review.approved_build_id` (承認時点の build_id) を併記し、現在の
build_id と一致するときだけ効かせる。source を変更したら register が不一致を警告する
(現在の build_id を表示) ので、同じ PR で approved_build_id を更新し、review を受ける。

内容の一致だけでは不十分 (#184): source 不変のまま manifest の kind を変えると、
「skill として承認した source を script = 実行ファイルとして配布」のように**配布の意味が
変わるのに承認が生き残る**。承認には `review.approved_artifact_kind` も併記し、target の
**resolve 後の artifact_kind と一致するときだけ**効かせる (承認の有効性は target 単位で
判定)。kind を変えたら register が不一致を警告するので、同じ PR で approved_artifact_kind を
更新し、配布形態の review を受ける。

## 宣言 risk の enforce

manifest が宣言する `risk` (prompt_injection / privacy) も schema の rules どおり
enforce する。static finding と宣言 risk の厳しい方が勝つ。

- いずれかが `high` → register fail。catalog を更新しない。
- いずれかが `medium` / `unknown` → 承認が要る。根拠は `medium` と `unknown` で違う (上の「承認の意味と根拠」)
  (承認が有効 = `approved` かつ `approved_build_id` / `approved_artifact_kind` 一致なら
  `registered`、それ以外は `human_review_required`。上記「承認は内容と配布形態に紐づく」参照)。
- 両方 `low` → 宣言 risk による承認は要らない。medium finding があるときと、script / plugin artifact に解決されるときは、
  宣言 risk とは別に承認が要る (次の節)。どれにも当たらなければ `registered`。

## script / plugin artifact は risk によらず承認が要る

いずれかの target が `artifact_kind: script` または `artifact_kind: plugin` に解決される asset は
実行コードの配布で、static check が当てられるのは injection 文言 pattern のみ (コードの悪性は
検査できない。[prompt-injection-check.md](prompt-injection-check.md) の honest-label 参照)。
directory skill の `scripts/` を #43 まで fail-closed にしているのと対称に、宣言 risk / finding の
有無によらず承認を要求する (承認が有効 = `approved` かつ `approved_build_id` /
`approved_artifact_kind` 一致なら `registered`、それ以外は `human_review_required`)。コードの安全性は別の AI か人の
review で見る。この承認の根拠は、上の「承認の意味と根拠」のとおり。
plugin は置いた時点で OpenCode の process の中で動く実行コードになる (trust gate が無く、
`plugins/` に file があればそのまま読み込まれる) ので、risk が `low` でも例外にしない (#295)。
判定は manifest の `kind` でなく **resolve 後の artifact_kind** で行う (配布形態の
実体は resolve 結果が単一の真実。実装は `Register::Runner#review_needed?`)。なお `compatibility`
override による script / plugin 化は check-manifests が manifest error として弾く (#184) ので
通常ここまで来ないが、register 側の判定も resolve 基準のまま残す (defense in depth)。

plugin の entry は `target: opencode` / `artifact_kind: plugin` / `kind: plugin` で、key の集合と順は
他の kind と同じ。exit code も同じ (human_review_required があれば 3)。

### plugin を足しても catalog_version は上げない (#295)

`plugin` kind と `opencode` target を足しても `catalog_version` は 4 のまま。version を上げるのは、
**新しい reader (sync / status / doctor) が旧 catalog を誤読しうるとき** で、今回は entry の key 集合も
`build_id` の決め方 (format `text` の単一 file 経路。marker 行は含めない) も変わらないので、この PR より
前に register した catalog も新しい reader は正しく読める。script kind を足した #134 でも上げていない。
同じ理由で status の `contract_version` も 3 のまま ([Status / Manifest Contract](status-manifest-contract.md))。

逆方向 (この PR より前の reader が、`target: opencode` を含む新しい catalog を読む) の互換性は保証しない。
旧 reader は `opencode` を tool として知らず、home の解決 (`@homes.fetch`) で止まる。reader と catalog は同じ
checkout の `register` で一緒に更新されるので、この混在は想定しない (catalog は generated/ にあり、tracked
ではない)。

## Check 結果の書き戻し方針

**manifest には書き戻さない。check 結果は catalog (別 report) に出す。**

理由:

- tracked files を script が自動変更すると、PR ごとに機械的な diff churn が生まれる。
- sidecar manifest は「変更の作者が PR で宣言する metadata」、catalog は「機械が計測した結果」
  という分離を保つ。
- check 結果は manifest より頻繁に変わる。再生成可能な値は `generated/` に置く。

これに伴い、manifest の `review` fields の役割を再定義する:

- `human_review`: 変更の作者が PR で宣言する (上の「承認の意味と根拠」)。register は `approved_build_id`・
  `approved_artifact_kind` と合わせて、承認が有効かを決める。
- 旧 `static_check` / `llm_review` は informational で消費者がいなかったため撤去済み
  (#153)。自動 check の真実は catalog 側。

## Status / doctor / dotfiles への露出

- catalog は repository 内部の中間生成物。dotfiles は catalog を直接読まない。
- catalog の reader (sync / connect / status / doctor) は `catalog_version` が一致しない catalog を
  古いものとして無視する (再度 register を実行して再生成する)。これにより古い catalog が
  残った状態で reader 間の判断がずれることを防ぐ。
- `status.sh` には register summary を追加する (導入時に contract_version 2 へ bump。現行版は
  `docs/status-manifest-contract.md` が正本):
  `"register": {"catalog_present": true, "registered": 1, "human_review_required": 0, "unsupported": 0}`。
- `doctor.sh` は catalog の存在と鮮度 (build_id 比較) を check する。
- sync は catalog の `registration: registered` の artifact だけを配置する。

## 実装状態

- 致命 gate (`scripts/lib/gate.rb`): build と register が共有。
- `scripts/register.sh`: catalog 生成、human_review 突き合わせ。
  exit code は 0 (human_review_required なし) / 3 (human_review_required あり) /
  1 (gate fail / どの asset にも属さない file の medium finding / 出力の経路に symlink がある、または catalog の
  書き込み先が regular file でない。上の「Register の意味論」) / 2 (usage の誤り)。
  `unsupported` は exit code に影響しない (catalog に `unsupported` として
  記録され sync が skip する設計上の想定状態で、0 は「全 registered」を意味しない)。
- `scripts/sync.sh`: catalog を尊重し registered のみ配置。
- status contract の register summary (v2 で導入) / doctor の鮮度 check: 実装済み。
- asset discovery/load は `scripts/lib/assets.rb` に集約。
