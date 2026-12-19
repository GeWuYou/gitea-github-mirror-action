#!/usr/bin/env bash
# GIT_ASKPASS helper. mirror_to_github.sh copies it into an ephemeral 0700 directory
# that also holds the credential files, so tokens never enter argv, URLs or .git/config.
#
# Files read from the helper's own directory:
#   target_host  host that receives the GitHub token (exact match)
#   gh_token     GitHub token
#   origin_host  host that receives the source (Gitea) token (exact match)
#   src_token    source token (optional)
#
# Git prompts look like:      Username for 'https://github.com':
# Git LFS prompts look like:  Username for "https://github.com/owner/repo.git/info/lfs"
set -euo pipefail

prompt="${1:-}"
cred_dir="$(cd "$(dirname "$0")" && pwd)"

read_file() {
  if [[ -f "${cred_dir}/$1" ]]; then
    cat "${cred_dir}/$1"
  fi
}

prompt_host=""
if [[ "$prompt" =~ (https?://[^\"\'[:space:]]+) ]]; then
  rest="${BASH_REMATCH[1]#*://}"
  rest="${rest%%/*}"
  rest="${rest##*@}"
  rest="${rest%%:*}"
  prompt_host="${rest,,}"
fi

kind="password"
if [[ "${prompt,,}" == username* ]]; then
  kind="username"
fi

target_host="$(read_file target_host)"
origin_host="$(read_file origin_host)"

if [[ -z "$prompt_host" ]]; then
  exit 0
fi

if [[ -n "$target_host" && "$prompt_host" == "${target_host,,}" ]]; then
  if [[ "$kind" == "username" ]]; then
    printf '%s\n' "x-access-token"
  else
    read_file gh_token
  fi
  exit 0
fi

if [[ -n "$origin_host" && "$prompt_host" == "${origin_host,,}" && -f "${cred_dir}/src_token" ]]; then
  if [[ "$kind" == "username" ]]; then
    printf '%s\n' "gitea-actions"
  else
    read_file src_token
  fi
  exit 0
fi

exit 0
