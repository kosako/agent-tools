#!/bin/sh
# scripts/tests/ の sync / status / doctor / setup の呼び出しが --opencode-home を渡していることの
# 静的な検査 (#295)。読み取りの call site (status / doctor) は canary
# (scripts/tests/opencode-home-canary-test.sh、書き込みの検出) では捕まらないので、ここで守る。
#
# shell: 行末 \ の継続行をつないだ 1 行のうち、sync / status / doctor / setup の呼び出しの token
# ("$sync" / "$status_sh" / "$doctor" / "$setup" か <name>.sh の file 名) を含む行は、すべて
# --opencode-home を渡していること。パス全体を二重引用符か単一引用符で囲んだ形も拾う (#1143)。
# shell の構文は解析せず、行頭や空白の後ろ (VAR=x や env PATH=… に続く場合も含む)、
# command 置換の中 (`out=$("$setup" …)`)、関数本体の 1 行定義 (`run15() { "$sync" …; }`)、
# pipeline / `&&` の後ろでも拾う (#338 review round 2)。
# 変数の定義行 (`sync=…`) と `for … in` の列挙行は呼び出しではないので除く。home flag を 1 つも渡さない
# 呼び出しも対象に含める (既定の home を読むので、読み取りでも実物の ~/.config/opencode に触る。
# #338 review)。行末の注記 `# no-opencode-home: <理由>` で除外できる (HOME を差し替えた
# doctor-test の XDG case、usage で止まる parse-only の case)。connect は instruction を配らない
# opencode の home を受け取らない (渡すと exit 2) ので対象外。helper 経由の呼び出し (root-default-test の
# `run_script status.sh …`) は script 名で拾う。cli-args-test の "$cmd" 経由の loop は
# 変数名が違うので対象に入らない (parse 段で止まる case のみ)。
#
# Ruby は Ripper の字句を使い、コメントは注記だけを見る (#1068)。
# A. パスを含めて script 名だけの文字列 (%w の要素も含む) を呼び出しと数える。同じ行にその数以上の
#    "--opencode-home" か、名前が homes で始まる変数・定数の展開 (*HOMES、*homes2 など、大文字小文字を問わない) が必要。
# B. "--codex-home" か "--claude-home" を直接含む [] や () には、同じ深さに "--opencode-home" が必要。
#    複数行の一覧も見る。script 名を式で組み立てる形や、1 つの文字列に引数まで書く形は見ない。
# 行末の注記は shell と同じ。子の HOME を差し替える Ruby の suite は行頭のコメント
# `# no-opencode-home-file: <理由>` でファイルごと除外できる。どちらも理由は必須。
# 対象は scripts/tests/ と scripts/tests/lib/ の .sh と .rb (この test と判定用の Ruby ファイルを除く)。
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
checker="$script_dir/lib/opencode_home_callsites.rb"
# shellcheck source=lib/test-helpers.sh
. "$script_dir/lib/test-helpers.sh"

# 小さな例では必須 suite の照合を省き、呼び出しと除外の件数も見る。
ruby -r"$script_dir/lib/check_helper" -r"$checker" -rtmpdir - <<'RUBY'
Dir.mktmpdir do |dir|
  file = File.join(dir, "example.rb")
  scan = lambda do |source|
    File.write(file, source)
    OpenCodeHomeCallsites.new([file])
  end

  result = scan.call(<<~'SOURCE')
    run("scripts/setup.sh", *HOMES)
    run("doctor.sh", "--opencode-home", dir)
    run("status.sh", *homes2)
    run("sync.sh", *HoMeS); run("status.sh", *homes)
    flags = ["--codex-home", dir,
             "--claude-home", dir, "--opencode-home", dir]
    puts "setup.sh would add" # run("sync.sh")
    puts "setup.sh --apply", "setup.sh#{suffix}", /setup.sh/
    run("sync.sh") # no-opencode-home: parse only
  SOURCE
  check("valid calls and list", result.offenders.empty? && result.checked.values.sum == 5 && result.exempt.size == 1)

  result = scan.call(<<~'SOURCE')
    # no-opencode-home-file: isolated HOME
    run("setup.sh", "--codex-home", dir)
  SOURCE
  check("isolated HOME", result.offenders.empty? && result.checked.empty? && result.exempt_files == [file])

  [
    'run("sync.sh")',
    'run("scripts/setup.sh", *args)',
    'run("scripts/setup.sh", 2 * homes)',
    'run("sync.sh", *HOMES); run("doctor.sh")',
    '%w[other status.sh]',
    '%w[--codex-home dir]',
    'run("status.sh") # "--opencode-home" *homes',
    'run("status.sh", "# no-opencode-home: string")',
    'run("setup.sh") # no-opencode-home-file: inline',
    'run("setup.sh") # no-opencode-home: ',
    "# no-opencode-home-file: \nrun('setup.sh')",
    '["--codex-home", dir]',
    '["--claude-home", dir] # "--opencode-home"',
    '["--codex-home", dir, *HOMES]',
    "flags('--claude-home',\n      dir)",
    "['--codex-home', dir, # no-opencode-home: only this line\n '--claude-home', dir]",
    'flags("--codex-home", nested("--opencode-home"))',
    'flags(["--claude-home", dir], "--opencode-home", dir)'
  ].each do |source|
    check("missing --opencode-home in #{source.inspect}", scan.call(source).offenders.size == 1)
  end

  file = File.join(dir, "example.sh")
  result = scan.call(<<~'SOURCE')
    "$script_dir/../status.sh" --json --opencode-home "$tmp/o"
    "$script_dir/../status.sh" --json \
      --opencode-home "$tmp/o"
    out=$("$script_dir/../doctor.sh" --opencode-home "$tmp/o")
    VAR=x "$dir/sync.sh" --opencode-home "$tmp/o"
    env PATH="$bin" "$root/scripts/doctor.sh" --opencode-home "$tmp/o"
    'scripts/sync.sh' --opencode-home "$tmp/o"
    $dir/status.sh --opencode-home "$tmp/o"
    "$sync" --opencode-home "$tmp/o"
    run_script status.sh --opencode-home "$tmp/o"
    "$script_dir/../status.sh" --json # no-opencode-home: isolated HOME
  SOURCE
  check("valid shell calls", result.offenders.empty? && result.checked.values.sum == 9 && result.exempt.size == 1)

  result = scan.call(<<~'SOURCE')
    sync="$script_dir/../sync.sh"
    bin="$dir/$cmd.sh"
    for f in "$dir"/*.sh
    for f in "$dir/sync.sh" "$dir/status.sh"
  SOURCE
  check("shell definitions and loop", result.offenders.empty? && result.checked.empty? && result.exempt.empty?)

  missing = <<~'SOURCE'
    "$script_dir/../status.sh" --json
    out=$("$script_dir/../doctor.sh")
    VAR=x "$dir/sync.sh" --apply
    env PATH="$bin" "$root/scripts/doctor.sh" --json
    'scripts/sync.sh' --apply
    $dir/status.sh --json
    "$sync" --apply
    run_script status.sh --json
    "$dir/setup.sh" # no-opencode-home:
  SOURCE
  missing.each_line do |source|
    result = scan.call(source)
    check("missing --opencode-home in #{source.inspect}",
          result.offenders.size == 1 && result.checked.empty? && result.exempt.empty?)
  end
end
exit(@failed.zero? ? 0 : 1)
RUBY

set --
for f in "$script_dir"/*.sh "$script_dir"/lib/*.sh "$script_dir"/*.rb "$script_dir"/lib/*.rb; do
  [ "$f" = "$script_dir/opencode-home-callsites-test.sh" ] && continue
  [ "$f" = "$checker" ] && continue
  set -- "$@" "$f"
done
ruby "$checker" "$@" || fail "static --opencode-home check failed"

echo "ok: opencode-home call-site check passed"
