#!/usr/bin/env ruby
# frozen_string_literal: true

# cleaned-clone-prune: personal-codex-worker の後始末が退避した worker の clone のうち、退避から決めた日数 (既定 14 日) を
# 過ぎたものを消す (#939)。退避先は `<main worktree>-clones/.cleaned/<issue>-<UTC の時刻>` で、後始末は rename で移すだけなので、
# 消す時期をこの script で決める。
#
# 正本: docs/cleaned-clone-prune.md。
#
# usage: personal-cleaned-clone-prune [--days N] [--apply] <clones dir>
#
# 引数の誤り (exit 2):
# - <clones dir> は、絶対 path で、末尾に `/` が無く、空・`.`・`..` の要素を持たず、最後の要素が `-clones` で終わる (その前に
#   1 文字以上ある)。lstat で symlink でない directory であること。置き場を自分で探し回らない。
# - <clones dir> から `-clones` を除いた path (main worktree) も、lstat で symlink でない directory であること。中で git は実行しない。
# - `--days N` は、先頭が 0 でない 10 進の 1〜365。既定は 14。option は 1 回ずつ。
#
# 判定の順 (`.cleaned` の直下の entry を 1 つずつ、名前の byte の順に):
# 1. 名前が `\A[1-9][0-9]{0,8}-[0-9]{8}T[0-9]{6}Z\z` (ASCII) に合わなければ、名前の形が違うとして残す。
# 2. 名前の時刻 (YYYYMMDDTHHMMSSZ) を組み立て直して同じにならなければ (13 月、2 月 30 日、秒の 60 など)、時刻が不正として残す。
# 3. 名前の時刻が、始めに 1 回だけ取った今より 5 分を超えて未来なら残す。
# 4. 経った時間が N × 24 時間以内なら残す (ちょうどは残す)。経った時間は名前の時刻だけで決め、mtime は見ない。
# 5. lstat できない、symlink、directory でない、device が `.cleaned` と違う (mount point) なら残す。
# 6. ここまで通ったものだけを消す候補にする。
#
# <clones dir> の device と inode は、最初の lstat で控える。`.cleaned` の検査の後と、`.cleaned` の列挙の後に、<clones dir> を lstat し
# 直し、同じ device と inode の、symlink でない directory でなければ、何も消さずに止まる (exit 1)。置き場を別の場所への symlink に
# 差し替えると、差し替え先の `.cleaned` と entry を控えてしまうため。
#
# `.cleaned` が無ければ消すものは無い (exit 0)。`.cleaned` が symlink か directory でない、lstat できない、<clones dir> の一覧に
# `.cleaned` という名前がそのまま無い (大文字小文字だけ違う名前に当たった)、列挙できない、列挙の間に差し替わったときは、何も消さずに
# 止まる (exit 1)。全部の entry を列挙して判定し終えてから消し始める。
#
# 既定は dry-run で何も消さない。`--apply` のときだけ、走った時点でもう一度判定した候補を消す (dry-run の一覧は使わない)。消す直前に、
# <clones dir>・`.cleaned`・entry のどれもが、控えたときと同じ device と inode の、symlink でない directory であることを、この順に
# 見る。違えば消さずに failed にし、残りの entry も同じ照合を通してから続ける (置き場が差し替わったままなら、残りも failed になる)。
# 消すのは `FileUtils.remove_entry_secure` で、中の symlink は辿らずに link として消す。途中で失敗しても戻さず、その entry を
# failed にして残りを続ける。次の実行では、残った entry を名前と種類からもう一度判定する。
#
# 境界: 使うのは directory の列挙、lstat、unlink、rmdir だけ。clone の中で git も shell も実行せず、file の中身を読まず、chdir もしない
# (personal-codex-worker の後始末と同じ。worker が書き換えうる `.git` や設定を読ませない)。例外は `.cleaned` が誰でも書ける
# directory のとき。sticky bit つきなら、remove_entry_secure が消す前に entry の中の directory の owner と mode を自分に変え、entry を
# 開いて同じものかを確かめる。sticky bit が無ければ ArgumentError で消さずに failed にする。
#
# 強度ラベル (偽らない): <clones dir>・`.cleaned`・entry の device と inode の照合で、判定の間と後の明らかな差し替えを拒む。
# Ruby の標準では `*at` の system call を使えないので、照合と削除の間に別の process が path を差し替える競合は完全には防げない。
# 置き場に同時に書き込む process が無いこと (worker は終わり、clone は退避済み) を前提にする。entry の中のより深い mount point は
# 見ない。時計が正しいことも前提にする。
#
# 出力 (stdout、1 entry 1 行): dry-run は `would-delete: <名前> (<経った日数> 日)` か `keep: <名前> (<理由>)`、`--apply` は
# `deleted: <名前> (<経った日数> 日)`・`keep: …`・`failed: <名前> (<理由>)`。最後の行は `prune: dry-run (消す候補 N、残す M)` か
# `prune: applied (消した N、残した M、失敗 K)`。止まったとき (exit 1・2) は entry の行を出さず、`prune: stopped (<理由>)` の
# 1 行だけを出す (exit 2 のときは stderr に usage を 1 行)。名前が UTF-8 として読めないか、表示できない文字・`"`・`\` を含む
# ときは `String#dump` の形で出す。経った日数は、経った秒を 86,400 で割って切り捨てる。理由に path は載せない。
#
# exit: 0 = 終わった (消すものが無いときを含む) / 1 = <clones dir> か `.cleaned` の検査で止まった、または消せない entry があった /
# 2 = 引数の誤り。

require "fileutils"

# C locale (LC_ALL=C や LANG の未設定) でも、読む text を UTF-8 として扱う (#432)。
Encoding.default_external = Encoding::UTF_8 unless Encoding.default_external == Encoding::UTF_8

module CleanedClonePrune
  NAME = "personal-cleaned-clone-prune"
  USAGE = "usage: #{NAME} [--days N] [--apply] <clones dir>"
  EXIT_OK = 0
  EXIT_STOPPED = 1
  EXIT_USAGE = 2

  CLEANED = ".cleaned"
  SUFFIX = "-clones"
  DEFAULT_DAYS = 14
  DAYS_RANGE = (1..365).freeze
  DAYS_RE = /\A[1-9][0-9]{0,2}\z/.freeze
  DAY_SECONDS = 86_400
  # 名前の時刻が今より先でも、この秒数までは時計のずれとして扱う。
  FUTURE_TOLERANCE = 300
  # personal-codex-worker の後始末が付ける名前 (`<issue>-<date -u +%Y%m%dT%H%M%SZ>`)。issue は正の整数で 9 桁まで。
  ENTRY_RE = /\A[1-9][0-9]{0,8}-([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z\z/.freeze
  # 名前をそのまま出さない文字。制御・書式・未割り当て・行と段落の区切り、と dump の表記に使う `"` と `\`。
  UNPRINTABLE_RE = /[\p{C}\p{Zl}\p{Zp}"\\]/.freeze

  # 引数の誤り (exit 2)。
  class Usage < StandardError; end
  # <clones dir> か `.cleaned` の検査で止まる (exit 1)。
  class Stop < StandardError; end

  # 判定の結果。verdict は :delete か :keep。stat は消す候補の判定に使った lstat。
  Entry = Struct.new(:name, :verdict, :reason, :days, :stat)
  # 置き場の path と、控えた lstat。cleaned_stat は `.cleaned` が無ければ nil。
  Place = Struct.new(:clones, :clones_stat, :cleaned, :cleaned_stat)

  module_function

  # 今の UTC の時刻。test は library として読み込み、この method を差し替えて境目を見る。
  def now
    Time.now.getutc
  end

  def main(argv, out: $stdout, err: $stderr)
    started = now
    options = parse_args(argv.map(&:b))
    clones, clones_stat = check_clones_dir(options[:dir])
    cleaned = File.join(clones, CLEANED)
    cleaned_stat = check_cleaned(clones, cleaned)
    raise Stop, "<clones dir> が .cleaned の検査の間に差し替わった" unless same_dir?(clones, clones_stat)

    place = Place.new(clones, clones_stat, cleaned, cleaned_stat)
    entries = cleaned_stat.nil? ? [] : judge(place, started, options[:days])
    options[:apply] ? apply(place, entries, out) : report(entries, out)
  rescue Usage => e
    out.puts "prune: stopped (引数の誤り: #{e.message})"
    err.puts USAGE
    EXIT_USAGE
  rescue Stop => e
    out.puts "prune: stopped (#{e.message})"
    EXIT_STOPPED
  end

  def parse_args(argv)
    days = nil
    apply = false
    dirs = []
    args = argv.dup
    until args.empty?
      arg = args.shift
      case arg
      when "--apply"
        raise Usage, "--apply が 2 回ある" if apply

        apply = true
      when "--days"
        raise Usage, "--days が 2 回ある" unless days.nil?

        value = args.shift
        raise Usage, "--days は 1〜365 の整数" unless value&.match?(DAYS_RE) && DAYS_RANGE.cover?(value.to_i)

        days = value.to_i
      else
        raise Usage, "知らない option" if arg.start_with?("-")

        dirs << arg
      end
    end
    raise Usage, "<clones dir> を 1 つだけ渡す" unless dirs.length == 1

    { days: days || DEFAULT_DAYS, apply: apply, dir: dirs.first }
  end

  def check_clones_dir(dir)
    raise Usage, "<clones dir> が絶対 path でない" unless dir.start_with?("/")
    raise Usage, "<clones dir> の末尾に / がある" if dir.end_with?("/")

    parts = dir.split("/", -1).drop(1)
    raise Usage, "<clones dir> に空・.・.. の要素がある" if parts.any? { |part| part.empty? || part == "." || part == ".." }

    base = parts.last
    raise Usage, "<clones dir> の名前が <名前>-clones の形でない" unless base.end_with?(SUFFIX) && base.length > SUFFIX.length
    stat = dir_stat(dir)
    raise Usage, "<clones dir> が symlink でない directory でない" if stat.nil?
    raise Usage, "<clones dir> から -clones を除いた main worktree が symlink でない directory でない" if dir_stat(dir.delete_suffix(SUFFIX)).nil?

    [dir, stat]
  end

  # lstat が directory (symlink は directory にならない) ならその stat、違うか確かめられなければ nil。
  def dir_stat(path)
    stat = File.lstat(path)
    stat.directory? ? stat : nil
  rescue SystemCallError
    nil
  end

  # `.cleaned` の直下の名前を列挙し、<clones dir> が列挙の間に差し替わっていないことを見てから、entry を 1 つずつ判定する。
  def judge(place, started, days)
    names = list_cleaned(place.cleaned, place.cleaned_stat)
    raise Stop, "<clones dir> が列挙の間に差し替わった" unless same_dir?(place.clones, place.clones_stat)

    names.map { |name| classify(place.cleaned, place.cleaned_stat, name, started, days) }
  end

  # `.cleaned` の lstat。無ければ nil。
  def check_cleaned(clones, cleaned)
    stat = begin
      File.lstat(cleaned)
    rescue Errno::ENOENT
      return nil
    rescue SystemCallError => e
      raise Stop, ".cleaned を lstat できない (#{e.class})"
    end
    raise Stop, ".cleaned が symlink" if stat.symlink?
    raise Stop, ".cleaned が directory でない" unless stat.directory?

    names = begin
      Dir.children(clones).map(&:b)
    rescue SystemCallError => e
      raise Stop, "<clones dir> を列挙できない (#{e.class})"
    end
    raise Stop, "<clones dir> の一覧に .cleaned という名前が無い" unless names.include?(CLEANED)

    stat
  end

  # `.cleaned` の直下の名前を、全部読み終えてから byte の順で返す。
  def list_cleaned(cleaned, cleaned_stat)
    names = begin
      Dir.children(cleaned).map(&:b)
    rescue SystemCallError => e
      raise Stop, ".cleaned を列挙できない (#{e.class})"
    end
    raise Stop, ".cleaned が列挙の間に差し替わった" unless same_dir?(cleaned, cleaned_stat)

    names.sort
  end

  # path の lstat が、控えた stat と同じ device と inode の directory か。
  def same_dir?(path, stat)
    current = File.lstat(path)
    current.directory? && current.dev == stat.dev && current.ino == stat.ino
  rescue SystemCallError
    false
  end

  def classify(cleaned, cleaned_stat, name, started, days)
    match = ENTRY_RE.match(name)
    return keep(name, "名前の形が違う") if match.nil?

    time = name_time(match)
    return keep(name, "名前の時刻が暦として正しくない") if time.nil?

    age = started.to_r - time.to_r
    return keep(name, "名前の時刻が 5 分を超えて未来") if -age > FUTURE_TOLERANCE
    return keep(name, "#{days} 日以内") if age <= days * DAY_SECONDS

    stat = begin
      File.lstat(File.join(cleaned, name))
    rescue SystemCallError => e
      return keep(name, "lstat できない (#{e.class})")
    end
    return keep(name, "symlink") if stat.symlink?
    return keep(name, "directory でない") unless stat.directory?
    return keep(name, "device が .cleaned と違う (mount point)") unless stat.dev == cleaned_stat.dev

    Entry.new(name, :delete, nil, (age / DAY_SECONDS).floor, stat)
  end

  def keep(name, reason)
    Entry.new(name, :keep, reason, nil, nil)
  end

  # 名前の時刻。組み立て直して同じにならない (暦として在りえない、秒が 60 など) ときは nil。
  def name_time(match)
    parts = match.captures.map(&:to_i)
    time = Time.utc(*parts)
    [time.year, time.month, time.day, time.hour, time.min, time.sec] == parts ? time : nil
  rescue ArgumentError
    nil
  end

  def report(entries, out)
    entries.each do |entry|
      if entry.verdict == :keep
        out.puts "keep: #{display(entry.name)} (#{entry.reason})"
      else
        out.puts "would-delete: #{display(entry.name)} (#{entry.days} 日)"
      end
    end
    candidates = entries.count { |entry| entry.verdict == :delete }
    out.puts "prune: dry-run (消す候補 #{candidates}、残す #{entries.length - candidates})"
    EXIT_OK
  end

  def apply(place, entries, out)
    deleted = 0
    kept = 0
    failed = 0
    entries.each do |entry|
      if entry.verdict == :keep
        out.puts "keep: #{display(entry.name)} (#{entry.reason})"
        kept += 1
      elsif (reason = remove_candidate(place, entry))
        out.puts "failed: #{display(entry.name)} (#{reason})"
        failed += 1
      else
        out.puts "deleted: #{display(entry.name)} (#{entry.days} 日)"
        deleted += 1
      end
    end
    out.puts "prune: applied (消した #{deleted}、残した #{kept}、失敗 #{failed})"
    failed.zero? ? EXIT_OK : EXIT_STOPPED
  end

  # 消す直前に、<clones dir>・`.cleaned`・entry が控えたときと同じ device と inode の、symlink でない directory であることを、
  # この順に見てから消す。消せたら nil、消さなかった・消せなかったら理由を返す。
  def remove_candidate(place, entry)
    return "<clones dir> が判定の後に差し替わった" unless same_dir?(place.clones, place.clones_stat)
    return ".cleaned が判定の後に差し替わった" unless same_dir?(place.cleaned, place.cleaned_stat)

    path = File.join(place.cleaned, entry.name)
    return "判定の後に差し替わった" unless same_dir?(path, entry.stat)

    FileUtils.remove_entry_secure(path)
    nil
  rescue StandardError => e
    "消せない (#{e.class})"
  end

  def display(name)
    text = String.new(name, encoding: Encoding::UTF_8)
    return text.dump if !text.valid_encoding? || text.match?(UNPRINTABLE_RE)

    text
  end
end

exit CleanedClonePrune.main(ARGV) if $PROGRAM_NAME == __FILE__
