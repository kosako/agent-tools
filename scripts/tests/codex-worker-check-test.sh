#!/bin/sh
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$script_dir/lib/test-helpers.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
ruby - "$repo_root" "$tmp" "$script_dir/lib/codex-worker-check-test.rb" <<'RUBY'
source, root, existing_test = ARGV
ARGV.replace([source, root])
load existing_test

# The fixture and its check helpers live outside this issue's edit scope.
# Keep these destination cases here while exercising the same full check path.
good_https = "https://github.com/owner/project.git"
good_ssh = "git@github.com:owner/project"
other = "https://github.com/other/project.git"
git(MAIN, "remote", "set-url", "--push", "origin", good_https)
assert(invoke_check["status"] == "READY", "D01: one valid push URL is ready")
git(MAIN, "config", "--add", "remote.origin.pushurl", good_ssh)
assert(invoke_check["status"] == "READY", "D02: both valid push URLs are ready")
git(MAIN, "config", "--replace-all", "remote.origin.pushurl", good_https)
git(MAIN, "config", "--add", "remote.origin.pushurl", other)
failure("public-safety", "destination") # D03: second URL differs.
git(MAIN, "config", "--replace-all", "remote.origin.pushurl", other)
git(MAIN, "config", "--add", "remote.origin.pushurl", good_https)
failure("public-safety", "destination") # D04: first URL differs.

# Fetch still uses the fixture's local origin while destination sees real Git config.
original_origin = git(MAIN, "config", "--get", "remote.origin.url")
wrapper = File.join(BIN, "git")
wrapper_code = File.read(wrapper)
hook = <<~'FETCH'
  if ENV["FAKE_ORIGIN_FETCH_URL"] && ARGV[2, 2] == %w[fetch origin]
    exec(ENV.fetch("FAKE_GIT_REAL"), *ARGV.first(3), ENV.fetch("FAKE_ORIGIN_FETCH_URL"), *ARGV.drop(4))
  end
  exec(ENV.fetch("FAKE_GIT_REAL"), *ARGV)
FETCH
assert(wrapper_code.include?('exec(ENV.fetch("FAKE_GIT_REAL"), *ARGV)'), "fixture Git wrapper has expected hook")
write_exec(wrapper, wrapper_code.sub('exec(ENV.fetch("FAKE_GIT_REAL"), *ARGV)', hook))
fetch_env = { "FAKE_ORIGIN_FETCH_URL" => original_origin }
git(MAIN, "config", "--unset-all", "remote.origin.pushurl")
git(MAIN, "config", "--replace-all", "remote.origin.url", good_https)
git(MAIN, "config", "--add", "remote.origin.url", other)
failure("public-safety", "destination", fetch_env) # D05: pushurl absent; all url entries are used.

git(MAIN, "config", "--replace-all", "remote.origin.url", good_https)
git(MAIN, "config", "url.https://example.invalid/.pushInsteadOf", "https://github.com/")
failure("public-safety", "destination", fetch_env) # D06: resolved URL differs.
git(MAIN, "config", "--unset-all", "url.https://example.invalid/.pushInsteadOf")
git(MAIN, "config", "--replace-all", "remote.origin.url", original_origin)
git(MAIN, "remote", "set-url", "--push", "origin", "https://github.com/Owner/project.git")
failure("public-safety", "destination") # D08: slug case stays exact.

# Remove origin after the earlier check stages, at the fixture's gh view call.
gh_script = File.join(BIN, "gh")
gh_code = File.read(gh_script)
needle = 'puts JSON.generate("nameWithOwner" => ENV.fetch("FAKE_GH_SLUG", "owner/project"))'
assert(gh_code.include?(needle), "fixture gh view has expected hook")
remove_origin = <<~'REMOVE'
  if ENV["FAKE_GH_REMOVE_ORIGIN"]
    system(ENV.fetch("FAKE_GIT_REAL"), "-C", ENV.fetch("FAKE_GH_MAIN"), "remote", "remove", "origin") || exit(1)
  end
REMOVE
write_exec(gh_script, gh_code.sub(needle, remove_origin + needle))
failure("public-safety", "destination", { "FAKE_GH_REMOVE_ORIGIN" => "1", "FAKE_GH_MAIN" => MAIN }) # D07.
puts "codex-worker-destination: #{$count} assertions passed"
RUBY
