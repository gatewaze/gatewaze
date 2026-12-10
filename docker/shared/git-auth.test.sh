#!/bin/sh
# Tests for docker/shared/git-auth.sh, the git authentication block the
# admin, api and portal entrypoints source. Run from anywhere:
#   sh docker/shared/git-auth.test.sh
# CI runs it in the "Git auth block" job of .github/workflows/pr.yml.
#
# It checks three things:
#   1. Each entrypoint sources the shared file and has no inline rewrite.
#   2. Every Dockerfile that copies one of those entrypoints also copies
#      the shared file, since a missing sourced file stops the container.
#   3. The block itself, run with a fake token in a clean environment.
#
# This test does not clone through the rewrite. The rewrite points at
# https://github.com, and git applies only one insteadOf rewrite per URL,
# so a test cannot redirect it to a local repo without replacing it.
# Instead, `git ls-remote --get-url` shows the URL git would fetch, which
# also proves the exports reach a child process.
set -eu

root=$(cd "$(dirname "$0")/../.." && pwd)
lib="$root/docker/shared/git-auth.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

# Runs a shell snippet after sourcing the block, in an environment holding
# only what the case passes. HOME and XDG_CONFIG_HOME point at empty temp
# folders, so a `git config --global` would write a file the test can see.
run_case() {
  mkdir -p "$tmp/home" "$tmp/xdg"
  snippet=$1
  shift
  env -i PATH="$PATH" HOME="$tmp/home" XDG_CONFIG_HOME="$tmp/xdg" \
    GIT_CONFIG_NOSYSTEM=1 "$@" \
    sh -c '. "$1"; '"$snippet" _ "$lib"
}

# 1. Entrypoints source the shared file.
for ep in admin api portal; do
  f="$root/docker/$ep/entrypoint.sh"
  if grep -qx '\. /docker/shared/git-auth\.sh' "$f"; then
    pass "$ep entrypoint sources git-auth.sh"
  else
    fail "$ep entrypoint does not source /docker/shared/git-auth.sh"
  fi
  if grep -qi 'insteadof\|git config --global' "$f"; then
    fail "$ep entrypoint has its own git rewrite; keep it in git-auth.sh"
  fi
done

# 2. Images that use those entrypoints ship the shared file.
for df in "$root"/docker/*/Dockerfile; do
  name=${df#"$root"/}
  if tr -d '\r' < "$df" | grep -q '^COPY docker/\(admin\|api\|portal\)/entrypoint\.sh '; then
    if tr -d '\r' < "$df" | grep -qx 'COPY docker/shared/git-auth\.sh /docker/shared/git-auth\.sh'; then
      pass "$name copies git-auth.sh"
    else
      fail "$name uses a module entrypoint but does not copy docker/shared/git-auth.sh"
    fi
  fi
done

# 3. Behaviour.
want="https://x-token:FAKETOKEN@github.com/x/y.git"

got=$(run_case 'git ls-remote --get-url https://github.com/x/y.git' GITHUB_TOKEN=FAKETOKEN) || got='(error)'
[ "$got" = "$want" ] && pass "token set: github.com URLs are rewritten" \
  || fail "token set: expected the rewritten URL, got a different one"

got=$(run_case 'echo "${GIT_CONFIG_COUNT:-}|${_git_auth_n:-unset}"' GITHUB_TOKEN=FAKETOKEN) || got='(error)'
[ "$got" = "1|unset" ] && pass "token set: GIT_CONFIG_COUNT is 1 and no helper variable is left" \
  || fail "token set: expected '1|unset', got '$got'"

got=$(run_case 'git config --get http.proxy; git ls-remote --get-url https://github.com/x/y.git; echo "$GIT_CONFIG_COUNT"' \
  GITHUB_TOKEN=FAKETOKEN GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.proxy GIT_CONFIG_VALUE_0=http://proxy:3128) || got='(error)'
expected=$(printf '%s\n%s\n%s' "http://proxy:3128" "$want" "2")
[ "$got" = "$expected" ] && pass "existing GIT_CONFIG_* is kept and the rewrite is added after it" \
  || fail "existing GIT_CONFIG_*: proxy, rewrite or count is wrong"

got=$(run_case 'git ls-remote --get-url https://github.com/x/y.git; echo "count=${GIT_CONFIG_COUNT:-}"') || got='(error)'
expected=$(printf '%s\n%s' "https://github.com/x/y.git" "count=")
[ "$got" = "$expected" ] && pass "no token: nothing is rewritten or exported" \
  || fail "no token: expected no rewrite and no GIT_CONFIG_COUNT"

# Nothing with the token is written to disk: not the global config, and
# not a clone made while the exports are active.
git -c init.defaultBranch=main init -q --bare "$tmp/bare.git"
git -c init.defaultBranch=main init -q "$tmp/seed"
git -C "$tmp/seed" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m seed
git -C "$tmp/seed" push -q "$tmp/bare.git" HEAD:main
if ! run_case 'git clone -q "$GA_BARE" "$GA_CLONE"' \
  GITHUB_TOKEN=FAKETOKEN GA_BARE="$tmp/bare.git" GA_CLONE="$tmp/clone"; then
  fail "clone with the exports active failed"
elif grep -rq FAKETOKEN "$tmp/home" "$tmp/xdg" "$tmp/clone/.git"; then
  fail "token found on disk in the git config or the clone"
else
  pass "token is not written to the git config or the clone"
fi

if [ "$fails" -gt 0 ]; then
  echo "$fails check(s) failed"
  exit 1
fi
echo "all checks passed"
