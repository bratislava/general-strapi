#!/usr/bin/env bash
# The one gitleaks invocation used by the publisher. Both the "gitleaks scan of
# the snapshot" step in publish-mirror.yml and gitleaks-selftest.sh call it,
# so the self-test always exercises exactly the real scan.
#
# Usage: gitleaks-scan.sh <gitleaks-binary> <config> <dir> <report.json>
#
# Exit codes:
#   0  clean
#   1  leaks found (details in <report.json>, secrets redacted)
#   3  gitleaks skipped a file it could not read, so the tree cannot be
#      published. gitleaks v8.30.1 skips:
#        - every application/* type: PDF, Office, gzip, SQLite, web fonts
#          (.woff/.woff2/.ttf/.otf), .wasm, ...
#        - archives, and any file whose NAME contains an archive extension
#          (e.g. x.tar.json, a.gz.ts), since archive detection is by name
#        - unreadable files, symlinks, too-large files
#      Images (.ico/.png/.jpg/.svg/...) are scanned and are fine.
#      To recover: remove or rename the file on master (or extend this gate),
#      then publish the tag with workflow_dispatch while it is still newer
#      than the mirror's latest tag.
#   4  gitleaks reported an error (exit code or ERR/FTL log line)
#   2  usage error
#
# Only <config> may allow a finding:
#   - --ignore-gitleaks-allow: inline "gitleaks:allow" comments are ignored.
#   - gitleaks runs from an empty directory with --gitleaks-ignore-path pointing
#     there, so no .gitleaksignore outside <dir> is used. (A .gitleaksignore
#     inside <dir> is always honoured by gitleaks; build-mirror-snapshot.sh
#     refuses such files.)
#
# gitleaks logs every skip, but only at debug/trace level, so it runs at trace
# level. Trace lines can contain secret values (allowlisted findings, decoded
# segments), so log lines are matched only on their message (right after the
# time and level), and only the level, the message and the path=/error=
# fields are ever printed.
set -euo pipefail

if [[ $# -ne 4 ]]; then
  echo "usage: $0 <gitleaks-binary> <config> <dir> <report.json>" >&2
  exit 2
fi

abs() { printf '%s/%s' "$(cd "$(dirname "$1")" && pwd)" "$(basename "$1")"; }
gitleaks="$(abs "$1")"
config="$(abs "$2")"
dir="$(abs "$3")"
report="$(abs "$4")"

empty="$(mktemp -d)"
trace="$empty.trace"
trap 'rm -rf "$empty" "$trace" "$trace.raw"' EXIT

# gitleaks uses exit 1 for its own fatal errors too, so leaks get exit 10.
leak_rc=10
set +e
(
  cd "$empty" &&
    "$gitleaks" dir "$dir" --config "$config" \
      --ignore-gitleaks-allow --gitleaks-ignore-path "$empty" \
      --no-banner --no-color --redact --log-level trace --exit-code "$leak_rc" \
      --report-format json --report-path "$report"
) 2>"$trace.raw"
rc=$?
set -e
# FTL lines are coloured even with --no-color.
sed "s/$(printf '\033')\[[0-9;]*m//g" "$trace.raw" >"$trace"

# Print "<LVL> <message> [path=...] [error=...]" for matching lines only.
safe_lines() {
  grep -E "^[^ ]+ (TRC|DBG|INF|WRN|ERR|FTL) $1" "$trace" | awk '{
    lvl = $2
    rest = $0
    sub(/^[^ ]+ [A-Z]+ /, "", rest)
    msg = rest
    if (match(rest, / [a-z_]+=/)) msg = substr(rest, 1, RSTART - 1)
    out = lvl " " msg
    if (match(rest, / path=("[^"]*"|[^ ]*)/)) out = out substr(rest, RSTART, RLENGTH)
    if (match(rest, / error=("[^"]*"|[^ ]*)/)) out = out substr(rest, RSTART, RLENGTH)
    print out
  }' || true
}

errors="$(safe_lines '(.*)' | grep -E '^(ERR|FTL) ' || true)"
if [[ ($rc -ne 0 && $rc -ne $leak_rc) || -n "$errors" ]]; then
  echo "::error::gitleaks failed (exit $rc), refusing to publish:" >&2
  [[ -n "$errors" ]] && printf '%s\n' "$errors" >&2
  exit 4
fi

# File-level skip messages in gitleaks v8.30.1 (sources/file.go, files.go):
# "skipping archive: ...", "skipping unknown archive type", "skipping binary
# file", "skipping file: ...", "skipping directory...", "skipping symlink...",
# and a bare "skipping" with an error. Not matched: "skipping empty file"
# (harmless) and "skipping finding: ..." (an allowlisted finding).
skipped="$(safe_lines 'skipping( (archive|unknown archive|binary file|file:|directory|symlink)| error=|$)')"
if [[ -n "$skipped" ]]; then
  echo "::error::gitleaks could not scan some files, refusing to publish:" >&2
  printf '%s\n' "$skipped" >&2
  exit 3
fi

if [[ $rc -eq $leak_rc ]]; then
  exit 1
fi
exit 0
