# Git authentication for private module repos. Sourced (not run) by the
# admin, api and portal entrypoints, so the exports reach every git command
# they run and every process they exec. The worker and se-runner images use
# the api entrypoint. Tested by docker/shared/git-auth.test.sh.
#
# The token goes to git through GIT_CONFIG_* env vars, not
# `git config --global`, so it is never written to disk. A rewrite in
# /root/.gitconfig written during `docker build` ends up in a published
# image layer.
#
# The rewrite is added at the next free GIT_CONFIG_* index, so any
# GIT_CONFIG_* an operator sets through the chart's extraEnvFrom (e.g.
# http.proxy) is kept.
if [ -n "$GITHUB_TOKEN" ]; then
  _git_auth_n="${GIT_CONFIG_COUNT:-0}"
  # Strip leading zeros. git reads "08" as 8, but dash arithmetic treats a
  # leading zero as octal and fails on "08", and the key name must be
  # GIT_CONFIG_KEY_8, not GIT_CONFIG_KEY_08.
  _git_auth_n="${_git_auth_n#"${_git_auth_n%%[!0]*}"}"
  _git_auth_n="${_git_auth_n:-0}"
  export "GIT_CONFIG_KEY_${_git_auth_n}=url.https://x-token:${GITHUB_TOKEN}@github.com/.insteadOf"
  export "GIT_CONFIG_VALUE_${_git_auth_n}=https://github.com/"
  export GIT_CONFIG_COUNT=$((_git_auth_n + 1))
  unset _git_auth_n
fi
