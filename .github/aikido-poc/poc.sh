#!/usr/bin/env bash
# Proof of concept: the Aikido Device Protection L7 proxy cuts off large git fetches at about 500 MiB.
#
# Run it on Ubuntu with the agent installed in container mode, which uses the L7 datapath. Either:
#   - after the AikidoSec/safechain-internals/github-action-setup step in a GitHub Actions job, or
#   - on a VM after `install-endpoint-linux.sh --token <TOKEN> --container`.
# It needs git, curl and openssl, and it doesn't need root.
#
# Exit status: 1 when the cutoff reproduces, 0 when every fetch succeeds, 2 when the setup is wrong
# (agent not active, or a control fetch failed), so the result can't be read either way.
set -uo pipefail

# The large fetch is 949 MiB and 333,182 objects. The small one is about 52 MiB. Both are public and
# pinned to a commit, so every run fetches the same pack.
LARGE_URL="${LARGE_URL:-https://github.com/bitwarden/clients}"
LARGE_REV="${LARGE_REV:-00cf24972d944638bbd1adc00a0ae3eeabb6eb9a}"
SMALL_URL="${SMALL_URL:-https://github.com/bitwarden/server}"
SMALL_REV="${SMALL_REV:-68dab020e4ad84c3ccffe01f9ede10f6fd3c26d7}"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
RESULTS=()

section() { printf '\n== %s\n' "$1"; }

# A VM login shell gets the proxy settings from /etc/profile.d. The GitHub Action exports them already.
if [[ -z "${HTTPS_PROXY:-}" ]]; then
  shopt -s nullglob
  for f in /etc/profile.d/aikido-*.sh; do
    # shellcheck source=/dev/null
    . "$f"
  done
  shopt -u nullglob
fi

section "Environment"
uname -srm
grep -m1 "^PRETTY_NAME=" /etc/os-release | cut -d= -f2- | tr -d '"'
git --version
aikidoctl status 2> /dev/null | grep -E 'Protected|proxy|version' || echo "aikidoctl status unavailable"
echo "HTTPS_PROXY=${HTTPS_PROXY:-<unset>}"

section "Checks that the agent is active and on L7"
if [[ -z "${HTTPS_PROXY:-}" ]]; then
  echo "HTTPS_PROXY isn't set, so this isn't the L7 datapath. Install the agent with --container."
  exit 2
fi
PING=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 https://device-protection.aikido.help/ping || true)
echo "Device Protection ping: HTTP $PING (200 means active)"
ISSUER=$(curl -sv -o /dev/null --max-time 15 https://github.com 2>&1 | sed -n 's/^\*  issuer: //p')
echo "github.com certificate issuer through the proxy: ${ISSUER:-unknown}"
if [[ "$PING" != "200" ]]; then
  echo "Device Protection isn't active, so the result would mean nothing."
  exit 2
fi

# fetch NAME URL REV COMMAND... runs one fresh fetch with COMMAND (git plus any options) and records
# the outcome.
fetch() {
  local name="$1" url="$2" rev="$3"
  shift 3
  local dir="$WORK/repo" log="$WORK/fetch.log" start=$SECONDS outcome progress
  rm -rf "$dir"
  git init -q "$dir"
  section "$name"
  if "$@" -C "$dir" fetch --progress --no-tags "$url" "$rev" 2> "$log"; then
    outcome=ok
  else
    outcome=FAILED
  fi
  progress=$(tr '\r' '\n' < "$log" | grep -E 'Receiving objects' | tail -n 1)
  # git's progress line has a | in it, which is the field separator below.
  progress="${progress//|/,}"
  echo "$outcome after $((SECONDS - start))s"
  echo "$progress"
  tr '\r' '\n' < "$log" | grep -E '^(error|fatal)' || true
  RESULTS+=("$outcome|$name|$((SECONDS - start))s|${progress:-no data received}")
}

fetch "1. Small git fetch through the L7 proxy (control)" "$SMALL_URL" "$SMALL_REV" git
fetch "2. Large git fetch through the L7 proxy" "$LARGE_URL" "$LARGE_REV" git
fetch "3. Large git fetch through the L7 proxy, HTTP/1.1" "$LARGE_URL" "$LARGE_REV" git -c http.version=HTTP/1.1
fetch "4. Large git fetch without the proxy (control)" "$LARGE_URL" "$LARGE_REV" \
  env -u HTTPS_PROXY -u https_proxy -u HTTP_PROXY -u http_proxy git

section "Summary"
printf '%s\n' "${RESULTS[@]}" | column -t -s '|'
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "| Result | Fetch | Time | Last progress |"
    echo "| --- | --- | --- | --- |"
    printf '| %s |\n' "${RESULTS[@]//|/ | }"
  } >> "$GITHUB_STEP_SUMMARY"
fi

small="${RESULTS[0]%%|*}" large="${RESULTS[1]%%|*}" direct="${RESULTS[3]%%|*}"
if [[ "$small" != ok || "$direct" != ok ]]; then
  echo "A control fetch failed, so the result is inconclusive."
  exit 2
fi
if [[ "$large" != ok ]]; then
  echo "REPRODUCED: the L7 proxy cut off the large git fetch. The same fetch succeeds without the proxy."
  exit 1
fi
echo "NOT REPRODUCED: the large git fetch succeeded through the L7 proxy."
exit 0
