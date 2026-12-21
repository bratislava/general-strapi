#!/usr/bin/env bash
# Negative test for the gitleaks gate: planted fake secrets must still be
# found, so the allowlist can never silently become too broad, and a file
# gitleaks cannot read must be refused.
#
# Usage: gitleaks-selftest.sh <gitleaks-binary> <config> <snapshot-dir>
#
# Copies the snapshot to a temp dir, plants canaries generated at runtime
# (nothing secret-looking is stored in the repo), and requires gitleaks to
# report every one of them:
#   - a fake AWS access key id in a new file           (aws-access-token)
#   - a random password= assignment in a new file      (generic-api-key)
#   - a new random value for an allowlisted key in .env.example
#                                                      (generic-api-key)
#   - a fake AWS key on a line marked "gitleaks:allow" (aws-access-token);
#     inline allow comments must never suppress a finding
#   - a fake AWS key in node_modules/.../gitleaks.toml and, when present, at
#     the end of package-lock.json (aws-access-token); upstream gitleaks skips
#     these paths, and the mirror config must not
# Then, in a separate tree, three files with a fake key that gitleaks cannot
# scan must make the scan refuse the tree (exit 3), each one named in the
# output: a file with a PDF header (named "finding=..." so a log filter can't
# hide the skip), a text file whose name contains ".tar", and UTF-16 text.
#
# Both checks call gitleaks-scan.sh, the same script the publish step uses.
set -euo pipefail

if [[ $# -ne 3 ]]; then
  echo "usage: $0 <gitleaks-binary> <config> <snapshot-dir>" >&2
  exit 2
fi

gitleaks="$1"
config="$2"
snapshot="$3"

rand() {
  # rand <charset> <length>
  LC_ALL=C tr -dc "$1" </dev/urandom 2>/dev/null | head -c "$2" || true
}

mixed() {
  # mixed <groups>: random value of <groups>*4 chars that alternates letters
  # and digits (e.g. "K3q7..."). gitleaks' generic rule drops a value that
  # contains a stopword; every stopword has at least two adjacent letters (or
  # is "000000"), so this shape can never match one. A fully random value made
  # the test fail now and then.
  local i out=""
  for ((i = 0; i < $1; i++)); do
    out+="$(rand 'A-Z' 1)$(rand '1-9' 1)$(rand 'a-z' 1)$(rand '1-9' 1)"
  done
  printf '%s' "$out"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cp -R "$snapshot" "$work/tree"
mkdir -p "$work/tree/gitleaks-canary"

aws_id="AKIA$(rand 'A-Z2-7' 16)"
printf 'aws_access_key_id = %s\n' "$aws_id" >"$work/tree/gitleaks-canary/aws.ini"
printf 'password = "%s"\n' "$(mixed 8)" >"$work/tree/gitleaks-canary/app.conf"
printf 'aws_access_key_id = %s # gitleaks:allow\n' "AKIA$(rand 'A-Z2-7' 16)" \
  >"$work/tree/gitleaks-canary/inline-allow.ini"
mkdir -p "$work/tree/gitleaks-canary/node_modules/pkg"
printf 'aws_access_key_id = "%s"\n' "AKIA$(rand 'A-Z2-7' 16)" \
  >"$work/tree/gitleaks-canary/node_modules/pkg/gitleaks.toml"

expected=4
has_env=0
if [[ -f "$work/tree/.env.example" ]]; then
  printf '\nJWT_SECRET=%s==\n' "$(mixed 8)" >>"$work/tree/.env.example"
  has_env=1
  expected=$((expected + 1))
fi
has_lock=0
if [[ -f "$work/tree/package-lock.json" ]]; then
  printf '\n{"aws_access_key_id": "%s"}\n' "AKIA$(rand 'A-Z2-7' 16)" >>"$work/tree/package-lock.json"
  has_lock=1
  expected=$((expected + 1))
fi

scan="$(dirname "$0")/gitleaks-scan.sh"
set +e
"$scan" "$gitleaks" "$config" "$work/tree" "$work/report.json" 2>"$work/scan.err"
rc=$?
set -e

if [[ $rc -ne 1 ]]; then
  # scan.err only holds gitleaks-scan.sh's own safe diagnostics. Exit 3 here
  # usually means the release itself contains a file gitleaks cannot read.
  cat "$work/scan.err" >&2
  echo "::error::gitleaks self-test: expected exit 1 (leaks found), got $rc" >&2
  exit 1
fi

found_aws=$(jq '[.[] | select(.RuleID == "aws-access-token" and (.File | endswith("gitleaks-canary/aws.ini")))] | length' "$work/report.json")
found_pw=$(jq '[.[] | select(.RuleID == "generic-api-key" and (.File | endswith("gitleaks-canary/app.conf")))] | length' "$work/report.json")
found_inline=$(jq '[.[] | select(.RuleID == "aws-access-token" and (.File | endswith("gitleaks-canary/inline-allow.ini")))] | length' "$work/report.json")
found_env=$(jq '[.[] | select(.File | endswith(".env.example"))] | length' "$work/report.json")
found_skip=$(jq '[.[] | select(.RuleID == "aws-access-token" and (.File | endswith("node_modules/pkg/gitleaks.toml")))] | length' "$work/report.json")
found_lock=$(jq '[.[] | select(.RuleID == "aws-access-token" and (.File | endswith("/package-lock.json")))] | length' "$work/report.json")

ok=0
[[ $found_aws -ge 1 ]] && ok=$((ok + 1)) || echo "::error::self-test: planted AWS key not detected" >&2
[[ $found_pw -ge 1 ]] && ok=$((ok + 1)) || echo "::error::self-test: planted password not detected" >&2
[[ $found_inline -ge 1 ]] && ok=$((ok + 1)) || echo "::error::self-test: a gitleaks:allow comment suppressed a finding" >&2
[[ $found_skip -ge 1 ]] && ok=$((ok + 1)) || echo "::error::self-test: key in node_modules/.../gitleaks.toml not detected (path allowlist is back)" >&2
if [[ $has_env -eq 1 ]]; then
  [[ $found_env -ge 1 ]] && ok=$((ok + 1)) || echo "::error::self-test: new secret in .env.example not detected (allowlist too broad)" >&2
fi
if [[ $has_lock -eq 1 ]]; then
  [[ $found_lock -ge 1 ]] && ok=$((ok + 1)) || echo "::error::self-test: key in package-lock.json not detected (path allowlist is back)" >&2
fi

if [[ $ok -ne $expected ]]; then
  exit 1
fi

mkdir -p "$work/binary"
printf '%%PDF-1.4\naws_access_key_id = %s\n' "AKIA$(rand 'A-Z2-7' 16)" >"$work/binary/finding=doc.pdf"
printf 'aws_access_key_id = %s\n' "AKIA$(rand 'A-Z2-7' 16)" >"$work/binary/notes.tar.txt"
line="aws_access_key_id = AKIA$(rand 'A-Z2-7' 16)"
for ((i = 0; i < ${#line}; i++)); do printf '%s\0' "${line:i:1}"; done >"$work/binary/utf16le.txt"
set +e
"$scan" "$gitleaks" "$config" "$work/binary" "$work/binary-report.json" 2>"$work/binary.err"
rc=$?
set -e
missing=""
for name in finding=doc.pdf notes.tar.txt utf16le.txt; do
  grep -qF "$name" "$work/binary.err" || missing+=" $name"
done
if [[ $rc -ne 3 || -n "$missing" ]]; then
  cat "$work/binary.err" >&2
  echo "::error::self-test: unscannable files not refused (exit $rc, expected 3; not named:${missing:- none})" >&2
  exit 1
fi

echo "gitleaks self-test passed: all $expected planted canaries detected, 3 unscannable files refused"
