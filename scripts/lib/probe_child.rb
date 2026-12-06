# frozen_string_literal: true

# probe (skill routing の probe と OpenCode plugin の probe) が CLI を起動するときの、子 process の扱いの共通部分 (#568)。
# argv を配列のまま専用の process group (pgroup: true) で起動し、期限を過ぎたら group 全体へ TERM → KILL を送る。
# CLI の子孫 (codex の command 実行、claude の hook、OpenCode の bash / git など) は stdout / stderr の pipe を継承する
# ので、CLI の PID だけを止めても孫が pipe を握ったままだと read が返らない。reader の join は猶予つきにし、閉じない
# pipe は runner 側で閉じる。
# env・stdin の中身・出力の解析・観測の成否の判定は各 probe に残す。この module は stdin の書き込みと
# 子の終了を扱い、終了の状態を返す。

require "open3"

module ProbeChild
  # 正常終了の後も reader が返らない (pipe を孫 process が握っている) 場合に、runner 自体がハングしないための床。
  READER_GRACE = 5
  # 期限を過ぎたときに TERM から KILL までに最大で待つ秒数。group が先に空になれば、その時点で KILL に進む (#910)。
  TERM_GRACE = 1

  # 上限つきで読むときの 1 回の量。
  READ_CHUNK = 16_384

  # completed: 期限の中で子が終わった。drained: stdout / stderr を EOF まで読み切った。
  # status: 子の終了の状態 (Process::Status)。終わったと確かめられなければ nil。
  # truncated: max_bytes を越えたので、途中までしか残していない (上限を渡さなければ false)。
  # stopped: stop_line が真を返したので、子が終わる前に止めた (#802)。out はその行までで切る (後の event を含めない)。
  #   止める前に子が終わっていれば false (completed が true)。stop_line を渡さなければ false。
  Result = Struct.new(:out, :err, :status, :completed, :drained, :truncated, :stopped, keyword_init: true)

  # stop_line を渡したときに子の終了と止める印を見る間隔と、TERM の後に group が空になったかを見る間隔 (秒)。
  STOP_POLL = 0.05

  # pgroup: true なので pgid == 子の pid。負の pid で group 全体に送る。止めるものが無ければ何もしない
  # (group が空なら ESRCH、macOS は中が zombie だけの group に EPERM を返す)。
  def self.kill_group(pid, signal)
    Process.kill(signal, -pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  # group が空になったか。ESRCH なら空。member が生きている間と EPERM の間 (macOS の、中が zombie だけの group。
  # 回収を待つ) は空でない。leader の pid ではなく group 全体を見る (leader が先に終わっても、TERM を受けて
  # 後始末をしている member が残りうる)。
  def self.group_gone?(pid)
    Process.kill(0, -pid)
    false
  rescue Errno::ESRCH
    true
  rescue Errno::EPERM
    false
  end

  # 経過を測る時計。時刻の変更 (NTP の補正や手での変更) で進み戻りしない。
  def self.monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  # runner 側で pipe を閉じると、read 中の thread は IOError で抜ける。それは意図した打ち切りなので握り (join で
  # 再送出させない)、読めた分だけを残す。
  # max_bytes があれば、越えたところで読むのをやめて口を閉じる (書き続ける子は EPIPE を受ける)。
  def self.reader(io, buf, max_bytes = nil)
    buf.force_encoding(Encoding::BINARY) if max_bytes
    t = Thread.new do
      if max_bytes
        buf << io.readpartial(READ_CHUNK) while buf.bytesize <= max_bytes
        io.close
      else
        buf << io.read
      end
    rescue IOError
      nil
    end
    t.report_on_exception = false
    t
  end

  # stdout を読みながら、改行までそろった行ごとに stop_line を呼ぶ (#802)。真を返した行の終わりの byte の位置を
  # state[:stop_at] に入れ、それより後の行には呼ばない (読むのは EOF まで続ける)。buf は byte の列として扱う。
  def self.line_reader(io, buf, stop_line, state)
    buf.force_encoding(Encoding::BINARY)
    t = Thread.new do
      scan = 0
      loop do
        buf << io.readpartial(READ_CHUNK)
        next if state[:stop_at]

        while (nl = buf.index("\n".b, scan))
          line = buf.byteslice(scan, nl - scan + 1).force_encoding(Encoding::UTF_8)
          scan = nl + 1
          next unless stop_line.call(line)

          state[:stop_at] = scan
          break
        end
      end
    rescue EOFError, IOError
      nil
    end
    t.report_on_exception = false
    t
  end

  # max_bytes は、stdout と stderr のそれぞれで残す量の上限 (byte)。渡さなければ、全部を残す。
  # stop_line は、stdout の完全な行 (改行を含む) を受け、真なら子の group を止める (#802)。max_bytes とは組まない。
  def self.run(argv, env:, chdir:, timeout:, stdin: nil, unsetenv_others: false, max_bytes: nil, stop_line: nil)
    raise ArgumentError, "stop_line and max_bytes cannot be combined" if stop_line && max_bytes

    out = +""
    err = +""
    status = nil
    completed = false
    drained = false
    stopped = false
    state = {}
    spawn_opts = { chdir: chdir, pgroup: true }
    spawn_opts[:unsetenv_others] = true if unsetenv_others
    Open3.popen3(env, *argv, **spawn_opts) do |i, o, e, wait|
      readers = []
      writer = nil
      begin
        # 先に reader を起こす (子が stdin を読む前に出力の pipe を埋めても詰まらない)。
        out_reader = stop_line ? line_reader(o, out, stop_line, state) : reader(o, out, max_bytes)
        readers = [out_reader, reader(e, err, max_bytes)]
        limit = Time.now + timeout
        writer = Thread.new do
          begin
            i.write(stdin) if stdin
          rescue Errno::EPIPE, IOError
            nil
          ensure
            begin
              i.close
            rescue IOError
              nil
            end
          end
        end
        writer.report_on_exception = false
        if stop_line
          # 子の終了・止める印・期限のどれかまで待つ。印を見た時点で子が終わっていれば、止めずに終わった run とする
          # (止める要求より前に確かめた終了を優先する)。
          loop do
            completed = !wait.join(0).nil?
            break if completed
            if state[:stop_at]
              stopped = true
              break
            end
            break if Time.now >= limit

            wait.join([STOP_POLL, limit - Time.now].min)
          end
        else
          completed = !wait.join([limit - Time.now, 0].max).nil?
        end
        unless completed
          # TERM の後は、group が空になるまで TERM_GRACE を上限に待つ。空になれば猶予の残りは待たない (もう誰も
          # 居ないので、KILL は何もしない)。TERM を無視して残った member は、猶予の後の KILL で止める。
          # 猶予は単調時計で測る。時刻が進むと猶予の途中で KILL を送り、戻ると猶予より長く待つため (#910)。
          kill_group(wait.pid, "TERM")
          term_deadline = monotonic_now + TERM_GRACE
          sleep STOP_POLL until group_gone?(wait.pid) || monotonic_now >= term_deadline
          kill_group(wait.pid, "KILL")
        end
        # 正常終了でも、CLI が残した孫 process が pipe を継承していると read が返らない。共通の deadline で
        # 猶予つきに待ち、閉じなければ group を KILL して、読めた分を回収する。
        deadline = Time.now + READER_GRACE
        drained = readers.map { |t| t.join([deadline - Time.now, 0].max) }.all?
        unless drained
          kill_group(wait.pid, "KILL")
          readers.each { |t| t.join(1) }
        end
        wait.join(READER_GRACE)
        status = wait.value unless wait.alive?
      ensure
        # 正常終了・timeout・中断 (Ctrl-C)・例外のどれでも、子の process group を残さない。pgroup: true なので
        # 端末の SIGINT は子に届かず、ここで止めないと Open3 の終了待ちで runner も止まる。CLI が detach したまま
        # 残した process もここで回収する (残っていなければ no-op)。
        kill_group(wait.pid, "KILL")
        begin
          i.close
        rescue IOError
          nil
        end
        [o, e].each { |io| io.close unless io.closed? }
        writer&.join(1) || writer&.kill&.join
        readers.each { |t| t.join(1) }
      end
    end
    truncated = false
    if max_bytes
      truncated = [out, err].any? { |b| b.bytesize > max_bytes }
      # 越えたところで口を閉じているので、EOF まで読み切っていない。
      drained = false if truncated
      out, err = [out, err].map { |b| b.byteslice(0, max_bytes).force_encoding(Encoding.default_external) }
    end
    if stop_line
      out = out.byteslice(0, state[:stop_at]) if stopped
      out = out.force_encoding(Encoding.default_external)
    end
    Result.new(out: out, err: err, status: status, completed: completed, drained: drained, truncated: truncated,
               stopped: stopped)
  end
end
