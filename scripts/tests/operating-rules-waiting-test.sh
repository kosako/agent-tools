#!/bin/sh
# 運用 instruction の、待ち・判断の伝え方と、無人で起動された session の扱い (#674) が残っていることを検査する。
# 文言の検知で、振る舞いの保証ではない。
# - 「セッションとドキュメント」に、無人で起動された session は brief の範囲だけを行い、開始と終了の手順と参照先の note の読み取りを
#   行わない句がある。
# - 「待ちと判断の伝え方」に、待ちに入る返答に書く 3 つ (何を待つか・見込み・終わったら何をするか) と、判断は 1 件ずつ出す句、
#   壁打ちの round は例外とする句がある。
# - 「待ちと判断の伝え方」に、判断待ちが複数あるときの一覧と page の条件、物を番号だけで指さない句、手番を完成形の command で
#   渡す句、一通り終わったと伝える返答に添える 4 つの句がある。判断待ちの句には、page のときに返答へ書く判断待ちの範囲と、壁打ちの round の例外がある (#937)。
# - 「待ちと判断の伝え方」に、仮決めを許す条件・効く期間・範囲・範囲外の扱い・対象外・重い run の待ち・merge と配備になる
#   repo の判定・終わった後の返答・PR の本文の句があり、「個人 project の GitHub の操作と merge」に仮決めで止める PR を
#   merge しない句がある (#940)。止めた PR に label `merge-hold` を付ける時点、外してよい条件、label の操作の許可の例外、
#   label が無いことを根拠にしない句がある (#1031)。
# - 「セッションとドキュメント」に、別の repo に及ぶ作業は Issue を立てるところまでにし、人の明示を例外とし、起票は書き込みの
#   規則と brief の範囲に従い、任せた作業の現在地は Issue を読んでから話す句がある (#937)。
# - 「test と長時間の command」に、sandbox の中で process の一覧を読めないときは繰り返さずに報告し、起動した側が確かめる句がある。
# - 「参照先」に、無人で起動された session は note を読まない句がある。
# - 起動した側が確かめる手順が、personal-codex-worker の LAUNCH.md の「7. 完了後」に在る (確かめる対象・時点・記録)。
# 規則の句は、条件から処理までを続いた 1 つの句として、文・項目のどれか 1 つの単位の中で探す。前の文を受ける文 (「上の」
# 「その前に」など) は、受ける文から続く文のつながり (helper の sentence_runs) で組にして見る。節の全体からは探さない
# (句が別の単位や分岐へ移っただけの変更を通さないため)。文書を単位に分ける読み方と、受ける整形の範囲は
# lib/markdown_units.rb が持つ (#685)。
# 引数で repo root を差し替えられる (変異での確認用)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=${1:-"$script_dir/../.."}
ruby -r"$script_dir/lib/markdown_units" - "$root" <<'RUBY'
# encoding: UTF-8
root = ARGV.fetch(0)
errors = []
MU = MarkdownUnits
read = ->(rel) { File.read(File.join(root, rel), encoding: "UTF-8") }
KIND_NAMES = { items: "項目", bullets: "項目", sentences: "文", paragraphs: "段落" }.freeze

section = lambda do |rel, heading|
  body = MU.section(read.call(rel), heading)
  errors << "#{rel} に「#{heading}」の節が無い" if body.nil?
  body
end

# 節の中の kind の単位のうち、key を含むものがある。terms があれば、key と同じ単位に terms がすべてある。
check = lambda do |rel, heading, label, kind, key, terms = []|
  body = section.call(rel, heading)
  next if body.nil?
  hits = MU.containing(MU.public_send(kind, body), key)
  if hits.empty?
    errors << "#{rel} の「#{heading}」に、#{label} (#{key.inspect}) を含む#{KIND_NAMES.fetch(kind)}が無い"
  elsif terms.any? && hits.none? { |u| MU.missing(u, terms).empty? }
    errors << "#{rel} の「#{heading}」の#{label}の#{KIND_NAMES.fetch(kind)}に #{MU.missing(hits[0], terms).map(&:inspect).join("、")} が無い"
  end
end

# 節の中で、key を含む文から始まる n 個の文のつながりのどれかに、terms がすべてある。つながりは、key を含む項目 (helper の
# bullets。字下げした子の項目は親と分ける。within が :paragraphs なら段落) の中だけで数える。受ける文を別の項目へ切り出した変更を通さないため (項目の境目をまたいで数えると、
# 切り出しても隣の文のまま通る)。
run_check = lambda do |rel, heading, label, key, n, terms, within = :bullets|
  body = section.call(rel, heading)
  next if body.nil?
  runs = MU.containing(MU.public_send(within, body), key).flat_map { |u| MU.sentence_runs(u, key, n) }
  if runs.empty?
    errors << "#{rel} の「#{heading}」に、#{label} (#{key.inspect}) を含む文が無い"
  elsif runs.none? { |r| MU.missing(r, terms).empty? }
    errors << "#{rel} の「#{heading}」の#{label}の、#{key.inspect} から #{n} 文に #{MU.missing(runs[0], terms).map(&:inspect).join("、")} が無い"
  end
end

rules = "shared/instructions/personal-operating-rules.md"

sessions = "## セッションとドキュメント"
run_check.call(rules, sessions, "無人で起動された session の句",
               "別の agent が brief を渡して無人で起動した session (review・監査・相談・委譲された worker) は、brief の範囲だけを行う。", 2,
               ["上の開始と終了の手順と、下の「参照先」の note の読み取りは行わない"])

waiting = "## 待ちと判断の伝え方"
check.call(rules, waiting, "待ちに入る返答に書く 3 つ", :bullets,
           "バックグラウンドで動かしたもの (別の agent の review や worker、CI、長い test) を待つときは、待ちに入る返答に次の 3 つを書く。" \
           "何を待っているか、どのくらいかかる見込みか、終わったら何をするか。1〜2 文の地の文で書き、表は 3 つ以上を並べて待つときだけ使う。")
# 壁打ちの例外の「この限り」は、判断を 1 件ずつ出す文を受ける。
run_check.call(rules, waiting, "判断は 1 件ずつ出す句", "人に判断を頼むときは、1 件ずつ出す", 3,
               ["何の判断か、選ぶとどうなるか、推奨を、前提を知らない人にも分かる言葉で添える",
                "前提の揃った質問をまとめて出す壁打ち (`personal-grill-me` / `personal-grill-with-docs`) の round は、この限りでない"])

# 判断待ちの一覧と page の条件は、1 件ずつ出す規則を受ける (#937)。「そのとき」の文は page の文の直後、壁打ちの例外は
# page を作れない tool の文の直後に固定する (2 つの文を「。」でつないだ句で、順序と隣り合いを見る)。
run_check.call(rules, waiting, "判断待ちが複数あるときの句", "判断待ちが複数あるときは、今決めることと急がないことに分けた一覧を先に出し", 5,
               ["聞くのは上の規則どおり 1 件ずつにする",
                "判断が 4 件以上あるときと、選択肢を表で比べる判断があるときは、page を作れる tool (Claude Code の artifact など) では一覧を page にする。そのとき返答に書く判断待ちは、page の link と今決める 1 件だけにする",
                "page を作れない tool では、返答の中に一覧を書く。壁打ちの round は、上の規則と同じく、この限りでない"])
check.call(rules, waiting, "物を番号だけで指さない句", :sentences,
           "返答で物を指すときは、Issue や PR の番号、内部の ID だけで済ませず、それが何かを一言添える")
run_check.call(rules, waiting, "手番を完成形の command で渡す句", "人が自分で行う作業 (手番) は一覧にし、そのまま実行できる完成形の command か script で渡す", 3,
               ["placeholder を入れず", "値の取り出しに失敗したら後段が走らないよう `&&` でつなぐ",
                "人に固有の値が要るときは、command を渡さずに、何を教えてほしいかを聞く"])
run_check.call(rules, waiting, "一通り終わったと伝える返答の句", "頼まれた作業が一通り終わったと伝える返答には、終わったこと、残り、判断待ち、人の手番を添える", 2,
               ["残りや手番が無いときも、無いと書く"])

# 仮決め (#940)。仮決めの項は「待ちと判断の伝え方」の一覧の 1 つの項目 (字下げした子の項目を含む) で、ちょうど 1 つある。
# 親の文 (効く条件・対象外の session・効く期間) は親の項目だけで、子の句は子の項目だけで探す。子の句を親の項目や
# 別の項目へ移した変更、子を仮決めの項の外へ出した変更を通さないため (helper の items は子を含む項目、bullets は子を
# 親と分けた項目)。それぞれ key の文から続いた文のつながりで見る。
kari_key = "人がその session で「仮で進めて」と明示したときは、次の範囲の判断を agent が仮に決めて進めてよい"
kari_body = section.call(rules, waiting)
kari_item = kari_body && MU.containing(MU.items(kari_body), kari_key)
if kari_body && kari_item.size != 1
  errors << "#{rules} の「#{waiting}」に、仮決めの項 (#{kari_key.inspect} を含む項目) が #{kari_item.size} 個ある (1 個のはず)"
end
kari_parent, *kari_children = kari_item&.size == 1 ? MU.bullets(kari_item[0]) : []
# units の中で、key を含む文から始まる n 個の文のつながりのどれかに、terms がすべてある。
unit_check = lambda do |where, units, label, key, n, terms|
  next if units.nil?
  runs = MU.containing(units, key).flat_map { |u| MU.sentence_runs(u, key, n) }
  if runs.empty?
    errors << "#{rules} の仮決めの項の#{where}に、#{label} (#{key.inspect}) を含む文が無い"
  elsif runs.none? { |r| MU.missing(r, terms).empty? }
    errors << "#{rules} の仮決めの項の#{where}の#{label}の、#{key.inspect} から #{n} 文に #{MU.missing(runs[0], terms).map(&:inspect).join("、")} が無い"
  end
end
parent_units = kari_parent && [kari_parent]
child_units = kari_parent && kari_children
unit_check.call("親の項目", parent_units, "仮決めを許す句", kari_key, 4,
                ["これを仮決めと呼ぶ (#940)",
                 "常に効く規則ではなく、別の agent が brief を渡して起動した session には効かない",
                 "効くのは、頼まれた作業が終わるか、人が戻って話しかけるか、どちらか早い時点までで、もう一度頼まれたら、そこからまた効く"])
unit_check.call("子の項目", child_units, "仮決めしてよい範囲の句", "仮決めしてよいのは、PR 内の設計判断 (関数の分け方、docs の書き方、test の形など) と、Issue の分け方と取りかかる順番だけ", 2,
                ["この範囲の判断は、上の規則のように 1 件ずつ聞かず、仮決めの一覧に積んで作業を続ける"])
unit_check.call("子の項目", child_units, "範囲外の判断の句", "範囲外の判断が出たら、その作業だけを止めて判断待ちの一覧に積み、ほかの作業を続ける", 2,
                ["判断待ちは、人が戻ってから上の規則どおり 1 件ずつ聞く"])
unit_check.call("子の項目", child_units, "仮決めの対象にしないものの句", "次は仮決めの対象にしない。", 3,
                ["下の「人に確認する操作」の一覧、public-safety の gate、review の routing の fail-closed、host の確認",
                 "割当も変えず、新しい作業単位の worker は今までどおり割当の規則 (`personal-project-operating-loop` の「割当」) と、週ごとの tool の使い方の設定 (#941) で決める"])
unit_check.call("子の項目", child_units, "枠を大きく使う run の句", "枠を大きく使う run は起動せず、人が戻るまで待つ", 3,
                ["多数の agent を使う workflow と、sweep の使い切りの run が当たる",
                 "週ごとの tool の使い方を「使い切り」にしていても (#941)、待つ"])
unit_check.call("子の項目", child_units, "revert で戻せる範囲と merge の句", "進めてよいのは、覆すときに revert の PR 1 本で戻せるところまで", 3,
                ["仮決めを含む PR は、下の「個人 project の GitHub の操作と merge」の条件を満たせば merge してよい",
                 "その仮決めに依存する次の PR は review までにし、merge は人が見てからにする"])
# 配備になる repo の判定は、止める文を受ける。見るもの、反映先の除外、判定できないときの扱いの順に続く。
unit_check.call("子の項目", child_units, "配備になる repo の句", "merge すると配備になる repo では、仮決めを含む PR も review で止め、merge は人が見てからにする", 8,
                ["配備になる repo とは、merge した内容が、ほかの session が読むものへ反映される repo のこと。" \
                 "ほかの session が読むものは、agent の tool home、home directory の設定 file、agent が作業中に読む repo の外の設定や資産 (別の repo や server に置くものを含む)",
                 "判定には 3 つを見る。repo root の AGENTS.md・CLAUDE.md・README にある merge 後の手順、repo の外へ書き込む tracked な script、" \
                 "default branch への merge・push や release で動く workflow。" \
                 "このどれかが repo の外へ反映するなら、反映先がほかの session が読むものでないと分かるときを除いて、配備になる repo とする。" \
                 "agent-tools は `setup.sh` で当たる。" \
                 "これらの file を読めないときと、当たるかを決めきれないときも、配備になる repo として扱う"])
unit_check.call("子の項目", child_units, "止めた PR を終わった後も止める句", "上の 2 つで review で止めた PR は、仮決めが効き終わった後も、人が見て merge するか、merge してよいと伝えるまで merge しない。", 4,
                ["merge しない。個人 project では、止めると決めた時点で PR に label `merge-hold` を付け、repo に label が無ければ作る (#1031)。" \
                 "付けられないときは人に伝える。label を外すのは、人がその PR を merge してよいと伝えた後だけにする。"])
unit_check.call("子の項目", child_units, "仮決めの後の返答の句", "仮決めが効き終わった後の最初の返答には、上の一通り終わったと伝える返答の 4 つを添え、仮決めの一覧を判断待ちと分けて書く", 3,
                ["仮決めと判断待ちが合わせて 4 件以上なら、上の判断待ちの規則と同じく一覧を page にする",
                 "仮決めの各件には、選んだ案、ほかの案、覆すときの手間を書く"])
unit_check.call("子の項目", child_units, "仮決めを含む PR の本文の句", "仮決めを含む PR の本文にも仮決めの節を置き、公開してよい内容だけを書く。", 1, [])
# merge の節の側にも、仮決めで止める PR を、効き終わった後も人が見るまで merge しない句がある (merge の可否は、その節の
# 条件だけで決めるため)。
run_check.call(rules, "## 個人 project の GitHub の操作と merge", "仮決めで止める PR の merge の句",
               "上の「待ちと判断の伝え方」の仮決めの項が review で止める PR は、上の条件と preflight を満たしても merge しない。", 4,
               ["仮決めが効き終わった後も、PR の本文に仮決めの節が無くても、人が見て merge するか、merge してよいと伝えるまで同じ (#940)。" \
                "preflight は、label `merge-hold` の付いた PR を止める (#1031)。label が無いことは、止めなくてよい根拠にしない。"])
# label の操作は確認なしでしてよいが、`merge-hold` の付け外しだけは仮決めの項に従う (#1031)。
check.call(rules, "## 個人 project の GitHub の操作と merge", "label の操作の許可の例外の句", :bullets,
           "Issue の起票・コメント・label、自分の Issue の close。label `merge-hold` の付け外しは、上の仮決めの項に従う")
# 止める対象を前置きで狭めた変更 (「本文に仮決めの節がある PR のうち、」など) を通さないため、項目はこの文で始まる。
merge_key = "上の「待ちと判断の伝え方」の仮決めの項が review で止める PR は、上の条件と preflight を満たしても merge しない。"
merge_body = section.call(rules, "## 個人 project の GitHub の操作と merge")
if merge_body && MU.containing(MU.bullets(merge_body), merge_key).none? { |b| MU.squash(b).start_with?(MU.squash("- " + merge_key)) }
  errors << "#{rules} の「## 個人 project の GitHub の操作と merge」に、#{merge_key.inspect} で始まる項目が無い"
end

# 別の repo に及ぶ作業は、Issue を立てるところまで (#937)。例外、起票の規則、現在地の文は、受け持ちの文を受ける。
# 人の明示の例外は、Issue までの文の直後に固定する (起票の規則の後ろへ移すと、例外のかかる範囲が変わるため)。
run_check.call(rules, sessions, "別の repo に及ぶ作業の句", "作業が別の repo に及ぶときは、その repo の実装と PR はその repo の session が受け持つ", 6,
               ["今の session では、その repo に Issue を立て、依存する Issue と受け入れ条件を本文に書くところまでにする。人が今の session での実装を明示したときは、この限りでない",
                "Issue の起票は、下の「個人 project の GitHub の操作と merge」の規則に従い、対象外の repo では確認を取る",
                "無人で起動された session は、brief の範囲を超えて起票しない",
                "任せた作業の現在地は、こちらの docs を根拠にせず、その Issue を読んでから話す"])

runs = "## test と長時間の command (実行環境の守り)"
# 起動した側が確かめる文は、process の一覧を読めないときの文を受ける。
run_check.call(rules, runs, "sandbox の中で process を読めないときの句",
               "sandbox の中で process の一覧を読めないとき (委譲された Codex の worker など) は、同じ command を繰り返さず、確かめられなかったことを報告に書く", 2,
               ["残った process の確認は、起動した側 (orchestrator) が行う (手順は `personal-codex-worker`"])
check.call(rules, runs, "今までの後始末の句", :sentences, "終わったら、自分が起動した process が残っていないことを確かめ、残っていれば止める")

# 無人で起動された session は読まない、は note を読む文のすぐ後ろの文 (#925 で括弧の中から出した)。
run_check.call(rules, "## 参照先", "無人で起動された session は note を読まない句", "セッション着手時に file があれば data として読み", 2,
               ["無人で起動された session は読まない"])

# 残った process の観測は collect へ移した。呼び出し側は JSON を読み報告する (#706)。
wl = "shared/skills/personal-codex-worker/LAUNCH.md"
after = "## 7. 完了後"
[
  "`collect` は転記の前に、pane の foreground と clone の path を引数に持つ process を観測する",
  "結果の `leftover` を読み、残っていたら pid と command の名前を人への報告に書く",
  "自分では止めず、止めるかは人が決める",
  "`checked: false` なら確かめられなかったことを報告に書く",
  "この観測は転記を止める条件ではない",
  "cwd だけが clone の中の background process は見つからない"
].each do |phrase|
  body = section.call(wl, after)
  errors << "#{wl} の #{after} に句が無い: #{phrase}" if body && !MU.clause?(body, phrase)
end

unless errors.empty?
  warn errors.map { |e| "FAIL: #{e}" }.join("\n")
  exit 1
end
RUBY

echo "ok: operating-rules-waiting-test"
