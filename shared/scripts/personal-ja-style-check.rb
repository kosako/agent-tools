#!/usr/bin/env ruby
# frozen_string_literal: true
#
# personal-ja-style-check: AI が書いた日本語の文章に残りやすい型を見つけて指摘する (#556)。
#
# 見る型は 2 種類ある。finding は件数に数え、personal-post-check はこの件数で exit 3 を決める。
# 参考 (note) は表示するだけで、件数にも exit 3 にも数えない (#925)。
#
# finding は、agent-tools の文章 (session の返答・Issue / PR の本文とコメント・commit message・作業ログ) を
# 測って user が「直したい」と選んだ 4 つ (#556):
# - em-dash: ダッシュ (—・―・–・─) を文の区切りに使う。
# - bold-label: 太字の見出しに中身を続ける箇条書き (`- **見出し**: 中身`) と、行頭の `**見出し**:`。
# - long-run / long-sentence: 長い文が切れ目なく続く、1 文が長すぎる。
# - negation-run / idiom: 文末の打ち消しが続く、「〜側に倒す」「黙って無視」のような慣用の言い回し。
#
# 参考は、#925 で測った癖: 同じ動詞の繰り返し、「確かめ」の名詞化、3 つ以上つながる「の」、複合語を「の」で
# 割る書き方、何にでも使う「形」、1 行に重ねた括弧、自家製の和語、「在る」「居る」の漢字、長い題名。
#
# 指摘を出すだけで、文章を直さず、何も書かない。gate ではない。走り終えれば指摘の有無にかかわらず exit 0 で、
# 止めるかは読んだ人 (agent) が決める。公開前の検査 (public-safety の gate) とは別の検査で、並べて使う。
#
# 使い方: personal-ja-style-check [--json] [--title-line] (--stdin | <file>...)
#         personal-ja-style-check [--json] --base <rev>
# - --stdin: 標準入力の text を 1 つの入力として見る。file と一緒には使えない。
# - <file>: UTF-8 の text file (1 MiB まで)。複数可。
# - --json: 入力ごとの findings・notes・stats を JSON で stdout に出す。
# - --title-line: 入力ごとに 1 行目を題名として見る (long-title)。
# - --base <rev>: 今の directory の git の作業ツリーで、基準の版から変わった Markdown (まだ add していないものを
#   含む) を選び、基準の版と比べて変更で増えた指摘だけを出す (#925)。入力の指定と --title-line とは一緒に使えない。
#   docs と skill の本文を、変更するときに直すための入口 (docs/ja-style-check.md)。
# 既定の出力は `<入力>:<行>: [<規則>] <説明> | <抜き出し>` を 1 指摘 1 行で stdout に出す。参考の行は
# `[<規則>] (参考) <説明>` の形で、同じ入力の finding の後に出す。参考が 1 件以上あれば参考の件数の行を出し、
# 最後の行には finding の件数の行を出す。
#
# 読み方 (Markdown を前提にする): fenced code block の中は見ない。inline code・<code>・URL は 1 文字の
# 記号 (〓) に置き換えてから見る (中の記号や長さで判定しないため)。これらと HTML のコメント・link は左から順に
# 先に始まったものを 1 つの区間として読む。見出し・表・区切り線の行は文として数えない (ダッシュだけ見る)。
# 箇条書きの印・引用の印・太字の印・link の書き方は文の長さに含めない。文は「。！？!?」か行末で切る。空行・
# 見出し・表・区切り線・code block で段落が切れ、「続く」の判定はそこで途切れる。
#
# exit: 0 = 走り終えた (指摘の有無は問わない) / 2 = usage・入力を読めない (file が無い・通常の file でない・
# 1 MiB を超える)・--base で git の作業ツリーの外・基準の版を解決できない・git が失敗した・想定外の例外。
# stderr の message に入力の text は載せない。
#
# C locale でも読む text を UTF-8 として扱う (#432。personal-public-safety-gate と同じ固定)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

require "json"
require "open3"

module JaStyleCheck
  VERSION = "2"
  MAX_INPUT_BYTES = 1024 * 1024

  # 閾値 (文字数は空白を除く)。corpus で測って決めた値 (docs/ja-style-check.md)。
  LONG_SENTENCE = 60       # この長さ以上の文が LONG_RUN 文続くと long-run
  LONG_RUN = 3
  VERY_LONG_SENTENCE = 120 # 1 文がこの長さ以上なら long-sentence
  NEGATION_RUN = 3         # 文末の打ち消しがこの数続くと negation-run

  PLACEHOLDER = "〓"

  DASH = /[–—―─]+/
  FENCE_OPEN = /\A {0,3}(`{3,}|~{3,})/
  HEADING = /\A {0,3}\#{1,6}\s/
  TABLE_ROW = /\A\s*\|/
  LIST_MARKER = /\A\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?/
  QUOTE_MARKER = /\A\s*(?:>\s?)+/
  # `- **見出し**: 中身` / `1. **見出し**: 中身` / 行頭の `**見出し**: 中身`。太字の中にコロンがある
  # 1 行まるごと太字 (`**判定: APPROVE**`) は当たらない。
  BOLD_LABEL_COLON = /\A\s*(?:(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?)?\*\*[^*\n]+?\*\*\s*[:：]/
  # 箇条書きの先頭が太字の見出しで、コロンの無い形 (`- **見出し** 中身`)。
  BULLET_BOLD_LEAD = /\A\s*(?:[-*+]|\d+[.)])\s+(?:\[[ xX]\]\s+)?\*\*[^*\n]+?\*\*(?:\s|\z)/
  INLINE_CODE = /`[^`\n]+`/
  HTML_CODE = %r{<code>.*?</code>}
  HTML_BOLD = %r{</?b>}
  HTML_TAG = %r{</?[A-Za-z][^<>\n]*>}
  HTML_COMMENT = /<!--.*?-->/
  # 区切り線 (`---` `* * *` `___`)。文ではなく、段落の切れ目。
  THEMATIC_BREAK = /\A {0,3}([-*_])(?: *\1){2,} *\z/
  # 空白は Unicode で見る (Ruby の \s は全角空白 U+3000 を含まない)。
  BLANK = /\A[[:space:]]*\z/
  SPACES = /[[:space:]]+/
  EDGE_SPACES = /\A[[:space:]]+|[[:space:]]+\z/
  # URL は空白 (全角空白を含む)・括弧の閉じ・日本語の句読点と括弧の開きの前で終わる (句点まで飲み込むと、後ろの文が消える)。
  URL = %r{https?://[^[[:space:]]<>)）」』。、！？（「『]+}
  # link と画像は宛先が何 (URL・相対 path・fragment、括弧を 1 段含む) でも text (画像は alt) だけを残す。
  LINK = /!?\[(?<text>[^\]\n]*)\]\((?:[^()\n]|\([^()\n]*\))*\)/
  # 区間 (HTML のコメント・code span・link と画像・裸の URL) は左から順に、先に始まったものを 1 つの区間として読む。
  # 先に始まった区間の中は別の構文として読まない (code span の中のコメント記号、link の宛先の中の URL や括弧)。
  SPAN = /(?<comment>#{HTML_COMMENT})|(?<code>#{INLINE_CODE}|#{HTML_CODE})|(?<link>#{LINK})|(?<url>#{URL})/
  EMPHASIS = /\*\*|__/
  SENTENCE = /[^。！？!?]*[。！？!?]+|[^。！？!?]+\z/
  TERMINATORS = /[。！？!?]+\z/
  NEGATION_END = /(?:ない|ません|ぬ)[」』）)]*\z/
  IDIOMS = [
    [/側に倒[すしさせ]/, "「〜側に倒す」"],
    [/黙って(?:無視|捨て|落と|消)/, "「黙って〜する」"],
    [/前提が崩れ/, "「前提が崩れる」"],
  ].freeze

  # ---- 参考の規則 (#925)。件数と personal-post-check の exit 3 には数えない。
  # 同じ動詞が VERB_REPEAT_MIN 回以上、かつ 1,000 字あたり VERB_REPEAT_PER_1000 回以上なら verb-repeat。
  VERB_REPEAT_MIN = 3
  VERB_REPEAT_PER_1000 = 2
  VERB_REPEAT_LINES = 5 # 説明に書く行の数
  # 動詞と、数える形。複合語 (補足・除外・割り当て など) は直前の字で除く。
  VERBS = [
    ["確かめる", /確かめ/],
    ["足す", /(?<![補不満充])足[しすさせそ]/],
    ["外す", /(?<![除以案意号郊疎])外[しすさそ]/],
    ["当てる", /(?<!割|割り)当て[まてたるず]/],
    ["そろえる", /(?:揃|そろ)[えうわ]/],
  ].freeze
  VERB_NOUN = /確かめ(?:直し)?(?=[のをがはもで」）):：]|ごと)/
  # 語を「の」で 3 回以上つなぐ。語は、ひらがな・句読点・括弧・コロンを含まない 1〜40 字で、後ろに助詞でない
  # ひらがなを 3 字まで許す。語の前は文の始まりか、語に含まれない字。
  NO_CHAIN_STOP = '\p{Hiragana}、。\n()（）「」『』:：,，;；!?！？\[\]|'
  NO_CHAIN_WORD = "[^#{NO_CHAIN_STOP}]{1,40}"
  NO_CHAIN_SUFFIX = "[ぁ-ゖ&&[^のをがはにでとへもやかよねな]]{0,3}"
  NO_CHAIN = /(?<![^#{NO_CHAIN_STOP}])(?:#{NO_CHAIN_WORD}#{NO_CHAIN_SUFFIX}の){3,}#{NO_CHAIN_WORD}/
  # 「X の前の」「X の後の」(その・この・あの・どの の後は除く) と「範囲の外」など (外国・外来・外部・外側 は除く)。
  SPLIT_COMPOUND = /(?<![そこあど])の(?:前|後)の|(?:範囲|対象|想定)の外(?![国来部側])/
  # 動詞の終わり (る・た・い・く・ず・う。「ない」「ている」を含む) の後の「形にする」「形です」など。
  KATACHI = /[るたいくずう]形(?:に(?:する|した|して|します|しまし|なる|なっ|なり)|です|でした)/
  # paren-stack は 1 行の括弧を、開きと閉じの対で読む (半角と全角は区別しない)。次のどれかに当たれば参考を出す。
  # - 括弧の中に「。」がある。
  # - 外側の括弧で、中身が PAREN_ASIDE 字以上の補足が 2 つあり、間が PAREN_GAP 字までで「。」を含まない。
  # - 括弧の中に括弧がある (入れ子)。中が 1〜2 桁の数字だけの括弧 (`（12）`) は入れ子に数えず、外側の中身として読む。
  # 字数は括弧の内側の字数で、空白と中の括弧を含む。補足の長さに上限は無い。
  PAREN_ASIDE = 8
  PAREN_GAP = 60
  PAREN_OPEN = ["(", "（"].freeze
  PAREN_CLOSE = [")", "）"].freeze
  # 開いている括弧の状態: 開きの位置、中身の字数、「。」を含むか、中身が数字だけか (中に括弧があれば字数が 2 を超える)。
  ParenFrame = Struct.new(:pos, :len, :period, :digits)
  # 自家製の和語と、定着した言い方の例。口・窓・印は、後ろに助詞・読点・句点・閉じ括弧が続くときだけ拾う。
  COINED_NEXT = "(?=[をがはにでの、。)）])"
  COINED = [
    [/(?<!書き|引き|[書引転])写し#{COINED_NEXT}/, "写し", "コピー"],
    [/(?<=の)口#{COINED_NEXT}/, "口", "入口、窓口"],
    [/(?<=の)窓#{COINED_NEXT}/, "窓", "期間、ウィンドウ"],
    [/(?<=[のな])印#{COINED_NEXT}/, "印", "フラグ、目印"],
    [/裏で/, "裏で", "バックグラウンドで"],
    [/(?<![真虚])偽の/, "偽の", "テスト用の、ダミーの"],
    [/在否/, "在否", "有無"],
  ].freeze
  ARU_IRU = /(?<![存現所実不健滞散駐])在(?:る|り|れ|っ)(?!方)|(?<![芝住鳥])居(?:る|ない|た|れ|て|ず)/
  LONG_TITLE = 50 # --title-line の 1 行目が、空白を除いてこの長さ以上で読点を含むと long-title

  class InputError < StandardError; end

  Finding = Struct.new(:rule, :line, :severity, :message, :snippet) do
    def to_h
      { "rule" => rule, "line" => line, "severity" => severity, "message" => message, "snippet" => snippet }
    end
  end

  Sentence = Struct.new(:line, :text, :length, :negation, :paragraph)

  # 1 つの入力の text を読み、findings・notes (参考)・stats を持つ。
  class Document
    attr_reader :findings, :notes, :stats

    def initialize(text, scrubbed: false, title_line: false)
      @findings = []
      @notes = []
      @sentences = []
      @masked_spans = 0
      @lines = 0
      @title_line = title_line
      scan(text)
      sentence_rules
      note_rules
      @findings.sort_by! { |f| [f.line, f.rule] }
      @notes.sort_by! { |f| [f.line, f.rule] }
      @stats = build_stats(scrubbed)
    end

    private

    # 行ごとに Markdown の構造を見分け、ダッシュと太字の見出しの規則を当て、文を切り出す。
    def scan(text)
      fence = nil
      fence_quoted = false
      paragraph = 0
      # 行末は LF でも CRLF でも同じに読む。
      text.split(/\r?\n/, -1).each_with_index do |raw, i|
        lineno = i + 1
        @lines = lineno
        # 引用の印は構造 (code block・見出し・表) を読む前に外す。引用の中の code block や見出しも同じに扱うため。
        line = raw.sub(QUOTE_MARKER, "")
        quoted = line != raw
        if fence && fence_quoted && !quoted
          # 引用の中で開いた code block は、引用の印の無い行 (空行を含む) で引用が終わるときに一緒に終わる。その行は通常どおり読む。
          fence = nil
        end
        if fence
          # 引用の中で開いた code block は引用の印を外した行で閉じ、引用の外で開いたものは元の行で閉じる。
          fence = nil if (fence_quoted ? line : raw) =~ /\A {0,3}#{Regexp.escape(fence[0])}{#{fence.size},}\s*\z/
          paragraph += 1
          next
        end
        if (m = FENCE_OPEN.match(line))
          fence = m[1]
          fence_quoted = quoted
          paragraph += 1
          next
        end
        if BLANK.match?(line) || THEMATIC_BREAK.match?(line)
          paragraph += 1
          next
        end
        masked = mask(line)
        dash_rule(masked, lineno)
        if HEADING.match?(line) || TABLE_ROW.match?(line)
          paragraph += 1
          next
        end
        bold_label_rule(masked, lineno)
        text = prose(masked)
        # 括弧の中の「。」で文が切れるので、括弧の規則は文に切る前の行に当てる。
        paren_rule(text, lineno)
        # 題名は 1 行目だけを見る。1 行目が空行・見出し・表・区切り線・code block なら、ここまで来ない。
        title_rule(text, lineno) if @title_line && lineno == 1
        split_sentences(text, lineno, paragraph)
      end
    end

    # 区間を左から 1 回の走査で読む: HTML のコメントは外し、code span と裸の URL は置き字にし、link と画像は text だけ
    # にする。その後で HTML の太字は Markdown の太字に、他の tag は外す。規則はこの結果に当てる (区間の中の記号で指摘
    # しないため)。
    def mask(line)
      out = spans(line)
      out = out.gsub(HTML_BOLD, "**")
      out.gsub(HTML_TAG, "")
    end

    # link の text の中の code span・URL・コメントも同じに読む (text は `]` を含めないので、入れ子は 1 段で止まる)。
    def spans(str)
      str.gsub(SPAN) do
        m = Regexp.last_match
        if m[:comment]
          ""
        elsif m[:text]
          spans(m[:text])
        else
          count_masked
        end
      end
    end

    def count_masked
      @masked_spans += 1
      PLACEHOLDER
    end

    # 文として読む部分: 箇条書きの印と太字の印を外す (引用の印は scan で、link の書き方は mask で外してある)。
    def prose(masked)
      masked.sub(LIST_MARKER, "").gsub(EMPHASIS, "")
    end

    def dash_rule(masked, lineno)
      masked.scan(DASH) do
        pos = Regexp.last_match.begin(0)
        @findings << Finding.new("em-dash", lineno, "warn",
                                 "ダッシュを文の区切りに使っている。読点か句点で区切るか、文を分ける",
                                 around(masked, pos, 24))
      end
    end

    def bold_label_rule(masked, lineno)
      return unless BOLD_LABEL_COLON.match?(masked) || BULLET_BOLD_LEAD.match?(masked)
      @findings << Finding.new("bold-label", lineno, "warn",
                               "太字の見出しに中身を続ける箇条書き。地の文で書くか、見出しを外す",
                               excerpt(masked.strip, 40))
    end

    def split_sentences(text, lineno, paragraph)
      text.scan(SENTENCE) do |part|
        body = part.gsub(EDGE_SPACES, "")
        next if body.empty?
        length = body.gsub(SPACES, "").size
        negation = NEGATION_END.match?(body.sub(TERMINATORS, "").gsub(EDGE_SPACES, ""))
        @sentences << Sentence.new(lineno, body, length, negation, paragraph)
      end
    end

    # 文の並びに当てる規則。「続く」は同じ段落の中だけで数える。
    def sentence_rules
      @sentences.group_by(&:paragraph).each_value do |sentences|
        runs(sentences) { |s| s.length >= LONG_SENTENCE }.each do |run|
          next if run.size < LONG_RUN
          lengths = run.map(&:length).join(", ")
          @findings << Finding.new("long-run", run.first.line, "warn",
                                   "#{LONG_SENTENCE} 字以上の文が #{run.size} つ続く (長さ: #{lengths})。" \
                                   "1 文を 2 つに分けるか、短い文を挟む",
                                   excerpt(run.first.text, 40))
        end
        runs(sentences, &:negation).each do |run|
          next if run.size < NEGATION_RUN
          @findings << Finding.new("negation-run", run.first.line, "warn",
                                   "文末の打ち消しが #{run.size} 文続く。肯定の言い方に変えられるか見る",
                                   excerpt(run.first.text, 40))
        end
      end
      @sentences.each do |s|
        if s.length >= VERY_LONG_SENTENCE
          @findings << Finding.new("long-sentence", s.line, "warn",
                                   "1 文が #{VERY_LONG_SENTENCE} 字を超える (#{s.length} 字)。2 つに分ける",
                                   excerpt(s.text, 40))
        end
        IDIOMS.each do |(pattern, label)|
          next unless pattern.match?(s.text)
          @findings << Finding.new("idiom", s.line, "info",
                                   "慣用の言い回し #{label}。平易な言い方にできるか見る",
                                   excerpt(s.text, 40))
        end
      end
    end

    # ---- 参考の規則 (#925)。文と行の規則は、同じ単位に何回当たっても 1 件で、抜き出しは最初に当たった所から取る。

    def note(rule, line, message, snippet)
      @notes << Finding.new(rule, line, "note", message, snippet)
    end

    # 当たった所の前後を抜き出す。
    def note_at(rule, line, text, match, message)
      note(rule, line, message, around(text, match.begin(0), 40))
    end

    def paren_rule(text, lineno)
      pos = paren_hit(text)
      return unless pos
      note("paren-stack", lineno, "1 行に括弧の補足を重ねているか、括弧の中に文がある。補足が文になるなら別の文にする",
           around(text, pos, 40))
    end

    # 当たった所 (開き括弧の位置) のうち最初のものを返す。当たらなければ nil。行を 1 回だけ読み、中身を切り出さない。
    def paren_hit(text)
      stack = []
      asides = [] # 外側の括弧で、中身が PAREN_ASIDE 字以上のもの: [開きの位置, 閉じの位置]
      hits = []
      text.each_char.with_index do |c, i|
        if PAREN_OPEN.include?(c)
          stack << ParenFrame.new(i, 0, false, true)
        elsif PAREN_CLOSE.include?(c)
          next if stack.empty? # 対の無い閉じ括弧は読まない
          frame = stack.pop
          numeric = frame.digits && frame.len.between?(1, 2)
          if stack.empty?
            hits << frame.pos if frame.period
            asides << [frame.pos, i] if frame.len >= PAREN_ASIDE
          else
            hits << frame.pos unless numeric
            # 中の括弧は、外側の中身の字数に入る。中の括弧の「。」は、中の括弧が入れ子で当たるので外側には写さない。
            stack.last.len += frame.len + 2
          end
        elsif (frame = stack.last)
          frame.len += 1
          frame.period = true if c == "。"
          frame.digits = false unless c.between?("0", "9")
        end
      end
      # 閉じないまま残った括弧のうち、2 つ目から先は入れ子。
      hits.concat(stack.drop(1).map(&:pos))
      # 補足の 2 つ目は、すぐ次の長い補足だけを見れば足りる (間の短い方が条件を満たす)。
      asides.each_cons(2) do |(open, close), (next_open, _)|
        gap = next_open - close - 1
        hits << open if gap <= PAREN_GAP && !text[close + 1, gap].include?("。")
      end
      hits.min
    end

    def title_rule(text, lineno)
      body = text.gsub(SPACES, "")
      return unless body.size >= LONG_TITLE && body.include?("、")
      note("long-title", lineno, "題名が #{body.size} 字で読点を含む。1 つの句か短い文にする", excerpt(text.strip, 40))
    end

    def note_rules
      verb_repeat_rule
      @sentences.each do |s|
        if (m = VERB_NOUN.match(s.text))
          note_at("verb-noun", s.line, s.text, m, "「確かめ」を名詞にしている。何を調べて何が分かったかを書く")
        end
        if (m = NO_CHAIN.match(s.text))
          note("no-chain", s.line, "語を「の」で 3 回以上つないでいる。複合語にするか、文を組み替える", excerpt(m[0], 40))
        end
        if (m = SPLIT_COMPOUND.match(s.text))
          note_at("split-compound", s.line, s.text, m,
                  "複合語を「の」で割っている。「merge の前の」でなく「merge 前の」のように書く")
        end
        if (m = KATACHI.match(s.text))
          note_at("katachi", s.line, s.text, m, "「形」を何にでも使っている。何をどうしたかを直接書く")
        end
        coined_rule(s)
        if (m = ARU_IRU.match(s.text))
          note_at("aru-iru", s.line, s.text, m, "補助的な「ある」「いる」を漢字で書いている。ひらがなで書く")
        end
      end
    end

    # 文の中で最初に当たった語を報告する。
    def coined_rule(sentence)
      # filter_map は Ruby 2.7 から。この machine の Ruby 2.6 でも動くように map と compact で書く。
      hit = COINED.map do |(pattern, word, usual)|
        m = pattern.match(sentence.text)
        m && [m, word, usual]
      end.compact.min_by { |(m, _, _)| m.begin(0) }
      return unless hit
      m, word, usual = hit
      note_at("coined-term", sentence.line, sentence.text, m,
              "自家製の和語「#{word}」。定着した言い方 (#{usual}) で書けるか見る")
    end

    # 動詞ごとに、入力全体の回数と字数で見る。字数は stats の chars と同じ (文として数えた部分の、空白を除く字数)。
    def verb_repeat_rule
      chars = @sentences.sum(&:length)
      return if chars.zero?
      VERBS.each do |(verb, pattern)|
        hits = @sentences.map { |s| [s, s.text.scan(pattern).size] }.reject { |(_, n)| n.zero? }
        count = hits.sum { |(_, n)| n }
        next unless count >= VERB_REPEAT_MIN && count * 1000 >= VERB_REPEAT_PER_1000 * chars
        lines = hits.map { |(s, _)| s.line }.uniq.first(VERB_REPEAT_LINES)
        rate = format("%.1f", count * 1000.0 / chars)
        first = hits.first[0]
        # 抜き出しは、最初に当たった所の前後から取る (文頭から取ると、長い文では当たった語が入らない)。
        note_at("verb-repeat", first.line, first.text, pattern.match(first.text),
                "「#{verb}」が #{count} 回出る。1,000 字あたり #{rate} 回で、行は #{lines.join(', ')}。" \
                "何をしたかが伝わる語を選ぶ")
      end
    end

    # 条件を満たす要素が隣り合う最大の並びを返す。
    def runs(items)
      result = []
      current = []
      items.each do |item|
        if yield(item)
          current << item
        else
          result << current unless current.empty?
          current = []
        end
      end
      result << current unless current.empty?
      result
    end

    def excerpt(text, max)
      text.size > max ? "#{text[0, max]}…" : text
    end

    def around(text, pos, width)
      from = [pos - width / 2, 0].max
      excerpt(text[from, width], width)
    end

    def build_stats(scrubbed)
      lengths = @sentences.map(&:length)
      n = lengths.size
      mean = n.zero? ? 0.0 : lengths.sum.to_f / n
      sd = n.zero? ? 0.0 : Math.sqrt(lengths.sum { |l| (l - mean)**2 } / n)
      cv = mean.zero? ? 0.0 : sd / mean
      {
        "lines" => @lines,
        "sentences" => n,
        "chars" => lengths.sum,
        "mean_length" => mean.round(1),
        "max_length" => lengths.max || 0,
        "cv" => cv.round(3),
        "long_sentences" => lengths.count { |l| l >= LONG_SENTENCE },
        "negation_endings" => @sentences.count(&:negation),
        "masked_spans" => @masked_spans,
        "scrubbed" => scrubbed,
      }
    end
  end

  USAGE = "usage: personal-ja-style-check [--json] [--title-line] (--stdin | <file>...) | [--json] --base <rev>"

  def self.run(argv)
    json = false
    use_stdin = false
    title_line = false
    base = nil
    files = []
    i = 0
    while i < argv.size
      arg = argv[i]
      if arg == "--json"
        json = true
      elsif arg == "--stdin"
        use_stdin = true
      elsif arg == "--title-line"
        title_line = true
      elsif arg == "--base"
        # 値は次の引数 1 つ。無い・空・`-` で始まる・2 回目は usage。
        value = argv[i + 1]
        if base || value.nil? || value.empty? || value.b.start_with?("-")
          $stderr.puts USAGE
          return 2
        end
        base = value.b
        i += 1
      elsif arg.b.start_with?("-")
        # option の判定は byte で見る (壊れた UTF-8 の引数に正規表現を当てると ArgumentError になる)。
        $stderr.puts USAGE
        return 2
      else
        # ARGV は locale の encoding で来る (C locale なら ASCII-8BIT)。byte は変えずに UTF-8 として扱う (#432)。
        files << arg.dup.force_encoding(Encoding::UTF_8)
      end
      i += 1
    end
    if base
      # --base は、作業ツリーの Markdown を自分で選ぶ。入力の指定と題名の行とは一緒に使えない。
      if use_stdin || !files.empty? || title_line
        $stderr.puts USAGE
        return 2
      end
      return BaseDiff.run(base, json)
    end
    if use_stdin == !files.empty?
      $stderr.puts USAGE
      return 2
    end

    inputs = use_stdin ? [["-", read_stdin]] : files.map { |f| [display_name(f), read_file(f)] }
    results = inputs.map { |(name, (text, scrubbed))| [name, Document.new(text, scrubbed: scrubbed, title_line: title_line)] }
    json ? print_json(results) : print_text(results)
    0
  rescue InputError => e
    $stderr.puts "ja-style-check: error: #{e.message}"
    2
  rescue StandardError => e
    # 想定外も exit 2 に倒す。内容を含みうる message は出さず class 名だけ。
    $stderr.puts "ja-style-check: unexpected error (#{e.class})"
    2
  end

  # 入力の bytes を UTF-8 の text にする。壊れた byte は置き換え、置き換えたことを stats に残す。
  def self.decode(bytes)
    text = bytes.force_encoding(Encoding::UTF_8)
    return [text, false] if text.valid_encoding?
    [text.scrub("�"), true]
  end

  # 出力に載せる入力の名前。UTF-8 として読めない byte を含む path は置き換え文字にする (file を開く path には使わない)。
  def self.display_name(path)
    path.valid_encoding? ? path : path.scrub("�")
  end

  def self.read_stdin
    bytes = $stdin.read
    raise InputError, "stdin が #{MAX_INPUT_BYTES} byte を超える" if bytes.bytesize > MAX_INPUT_BYTES
    decode(bytes)
  end

  def self.read_file(path)
    raise InputError, "#{path}: 通常の file でない" unless File.file?(path)
    raise InputError, "#{path}: #{MAX_INPUT_BYTES} byte を超える" if File.size(path) > MAX_INPUT_BYTES
    decode(File.read(path, mode: "rb"))
  end

  # 最後の行は finding の件数の行にする。personal-post-check は、この行だけから件数を読む。
  def self.print_text(results)
    total = 0
    notes = 0
    results.each do |(name, doc)|
      doc.findings.each do |f|
        total += 1
        $stdout.puts "#{name}:#{f.line}: [#{f.rule}] #{f.message} | #{f.snippet}"
      end
      doc.notes.each do |f|
        notes += 1
        $stdout.puts "#{name}:#{f.line}: [#{f.rule}] (参考) #{f.message} | #{f.snippet}"
      end
    end
    $stdout.puts "ja-style-check: #{notes} note(s) (参考。finding の件数に数えない)" if notes.positive?
    $stdout.puts "ja-style-check: #{total} finding(s) in #{results.size} input(s)"
  end

  # base は --base のときだけ渡す (file と --stdin の出力には key を足さない)。
  def self.print_json(results, base: nil)
    payload = { "tool" => "personal-ja-style-check", "version" => VERSION }
    payload["base"] = base if base
    payload["inputs"] = results.map do |(name, doc)|
      { "name" => name, "stats" => doc.stats, "findings" => doc.findings.map(&:to_h), "notes" => doc.notes.map(&:to_h) }
    end
    $stdout.puts JSON.generate(payload)
  end

  # --base <rev>: 基準の版と作業ツリーの Markdown を比べ、変更で増えた指摘だけを出す (#925)。
  # docs と skill の本文は一括で直さず、変更するときに直すので、既存の指摘は出さない。
  # git は読むだけで、index も書かない。repo の設定で command を起動しないよう、fsmonitor を外し、外部の diff と
  # textconv を使わない (作業ツリーとの比較で repo の filter が動くことは、git diff と同じ)。
  module BaseDiff
    # repository を選ぶ git の env。値が空でも、設定されていれば止める (別の repo や index を読まないため)。
    GIT_REPO_ENV = %w[GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
                      GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE].freeze
    GIT_ENV = { "GIT_OPTIONAL_LOCKS" => "0" }.freeze
    GIT_GLOBAL = ["--no-lazy-fetch", "--no-replace-objects", "-c", "core.fsmonitor=false"].freeze
    # 対象から除く path。外から取り込んだ文章 (vendored の policy、NOTICE)、test の fixture、build の出力。
    EXCLUDED_PREFIXES = ["generated/", "shared/skills/personal-production-rail/references/policies/"].freeze
    EXCLUDED_DIR = "evals"
    EXCLUDED_NAME = "NOTICE.md"
    REGULAR_MODES = %w[100644 100755].freeze
    CONTROL = /[\x00-\x1f\x7f]/.freeze

    # 増えた指摘だけを持つ結果。print_text と print_json は findings・notes・stats だけを読む。
    Result = Struct.new(:findings, :notes, :stats)

    def self.run(base, json)
      set = GIT_REPO_ENV.select { |key| ENV.key?(key) }
      raise InputError, "repository を選ぶ git の env が設定されている (#{set.join(", ")})" unless set.empty?

      root = git(Dir.pwd, "rev-parse", "--show-toplevel", error: "git の作業ツリーの中で走らせる").chomp("\n")
      raise InputError, "git の作業ツリーの中で走らせる" if root.empty?
      oid = git(root, "rev-parse", "--verify", "--quiet", "--end-of-options", base + "^{commit}",
                error: "基準の版を commit に解決できない").chomp("\n").force_encoding(Encoding::UTF_8)

      results = targets(root, oid).map do |(path, base_path)|
        compared = compare(root, oid, path, base_path)
        compared && [path, compared]
      end.compact
      if json
        named = results.map { |(path, res)| [JaStyleCheck.display_name(utf8(path)), res] }
        JaStyleCheck.print_json(named, base: oid)
      else
        JaStyleCheck.print_text(results.map { |(path, res)| [text_name(path), res] })
      end
      0
    end

    # 比べる path と、基準の版で読む path の組を、path の byte の順に返す。
    def self.targets(root, oid)
      pairs = {}
      # 登録された submodule の作業ツリーは調べない (登録先の中で git を起動させない。#1088)。
      tokens = git(root, "diff", "--name-status", "-z", "--find-renames", "--no-ext-diff", "--no-textconv",
                   "--ignore-submodules=dirty", "--diff-filter=ACMRT", oid, "--", error: "git diff が失敗した").split("\0")
      i = 0
      while i < tokens.size
        status = tokens[i]
        if status.start_with?("R")
          # 改名は元の path の内容と比べる。
          pairs[tokens[i + 2]] = tokens[i + 1]
          i += 3
        elsif status.start_with?("C")
          # コピーは新しい path の追加として扱う (基準の版に同じ path が無ければ空)。
          pairs[tokens[i + 2]] = tokens[i + 2]
          i += 3
        else
          pairs[tokens[i + 1]] = tokens[i + 1]
          i += 2
        end
      end
      git(root, "ls-files", "-z", "--others", "--exclude-standard", error: "git ls-files が失敗した").split("\0").each do |path|
        pairs[path] ||= path
      end
      pairs.select { |path, _| target?(path) }.sort_by { |path, _| path }
    end

    def self.target?(path)
      return false unless path.end_with?(".md")
      return false if EXCLUDED_PREFIXES.any? { |prefix| path.start_with?(prefix) }
      parts = path.split("/")
      return false if parts[0...-1].include?(EXCLUDED_DIR)
      parts.last != EXCLUDED_NAME
    end

    # 作業ツリーの側が通常の file でなければ nil (比べた数に入れない)。
    def self.compare(root, oid, path, base_path)
      bytes = worktree_bytes(root, path)
      return nil unless bytes

      text, scrubbed = JaStyleCheck.decode(bytes)
      base_text, base_scrubbed = JaStyleCheck.decode(base_blob(root, oid, base_path))
      doc = Document.new(text, scrubbed: scrubbed)
      before = Document.new(base_text, scrubbed: base_scrubbed)
      Result.new(increased(doc.findings, before.findings), increased(doc.notes, before.notes), doc.stats)
    end

    # 作業ツリーの file を 1 回だけ開き、開いた file の種類と大きさを見てから、上限つきで読む。
    # 最後の要素が symlink なら開かない (NOFOLLOW)。FIFO は開くときに待たない (NONBLOCK)。通常の file でなければ nil。
    # 種類を見てから開き直すと、その間に symlink や大きな file に置き換わったときに、それを読んでしまうため。
    def self.worktree_bytes(root, path)
      File.open(File.join(root, path), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
        stat = file.stat
        return nil unless stat.file?
        bytes = file.read(MAX_INPUT_BYTES + 1) || "".b
        raise InputError, "#{text_name(path)}: #{MAX_INPUT_BYTES} byte を超える" if bytes.bytesize > MAX_INPUT_BYTES
        bytes
      end
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ELOOP
      nil
    rescue InputError
      raise
    rescue SystemCallError, IOError
      raise InputError, "#{text_name(path)}: 読めない"
    end

    # 基準の版の内容。その path に通常の file の blob が無ければ空 (追加、symlink、submodule、directory)。
    def self.base_blob(root, oid, path)
      out = git(root, "--literal-pathspecs", "ls-tree", "-z", "--full-tree", oid, "--", path,
                error: "git ls-tree が失敗した")
      entry = out.split("\0").find { |line| line.split("\t", 2)[1] == path }
      return "".b unless entry
      mode, type, blob = entry.split("\t", 2)[0].split(" ")
      return "".b unless REGULAR_MODES.include?(mode) && type == "blob"
      size = git(root, "cat-file", "-s", blob, error: "git cat-file が失敗した").to_i
      raise InputError, "#{text_name(path)}: 基準の版の内容が #{MAX_INPUT_BYTES} byte を超える" if size > MAX_INPUT_BYTES
      git(root, "cat-file", "blob", blob, error: "git cat-file が失敗した")
    end

    # (規則, 抜き出し) の組で、基準の版に残っている分を出力の順に消し、残りを増えた指摘として返す。
    def self.increased(current, before)
      left = Hash.new(0)
      before.each { |f| left[[f.rule, f.snippet]] += 1 }
      current.reject do |f|
        key = [f.rule, f.snippet]
        next false unless left[key].positive?
        left[key] -= 1
        true
      end
    end

    def self.utf8(path)
      path.dup.force_encoding(Encoding::UTF_8)
    end

    # text の 1 指摘 1 行を保つため、path の制御文字 (改行を含む) を ? にする。
    def self.text_name(path)
      JaStyleCheck.display_name(utf8(path)).gsub(CONTROL, "?")
    end

    # git を argv で起動し、stdout を byte で返す。失敗は決まった message で exit 2 にする (git の出力は載せない)。
    def self.git(dir, *args, error:)
      out, _err, status = Open3.capture3(GIT_ENV, "git", *GIT_GLOBAL, *args, chdir: dir, binmode: true)
      raise InputError, error unless status.success?
      out
    end
  end
end

exit JaStyleCheck.run(ARGV) if $PROGRAM_NAME == __FILE__
