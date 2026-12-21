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
#   3  gitleaks skipped a file it could not read (archive, binary document,
#      unreadable or too large file), so the tree cannot be published
#   other  gitleaks or usage error
#
# Only <config> may allow a finding:
#   - --ignore-gitleaks-allow: inline "gitleaks:allow" comments are ignored.
#   - gitleaks runs from an empty directory with --gitleaks-ignore-path pointing
#     there, so no .gitleaksignore outside <dir> is used. (A .gitleaksignore
#     inside <dir> is always honoured by gitleaks; build-mirror-snapshot.sh
#     refuses such files.)
# gitleaks silently skips archives and application/* binaries (PDF, gzip,
# SQLite, ...). Every skip is logged with "skipping", so the scan runs at trace
# level and fails closed on any skip except empty files.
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
trap 'rm -rf "$empty" "$trace"' EXIT

set +e
(
  cd "$empty" &&
    "$gitleaks" dir "$dir" --config "$config" \
      --ignore-gitleaks-allow --gitleaks-ignore-path "$empty" \
      --no-banner --no-color --redact --log-level trace --exit-code 1 \
      --report-format json --report-path "$report"
) 2>"$trace"
rc=$?
set -e

if [[ $rc -ne 0 && $rc -ne 1 ]]; then
  echo "::error::gitleaks failed with exit $rc" >&2
  grep -E ' (ERR|FTL) ' "$trace" >&2 || true
  exit "$rc"
fi

# File-level skip messages in gitleaks v8.30.1 (sources/file.go, files.go):
# "skipping archive: ...", "skipping unknown archive type", "skipping binary
# file", "skipping file: ...", "skipping directory...", "skipping symlink...",
# and a bare "skipping" with an error. "skipping empty file" is harmless.
# Trace lines for allowlisted findings ("skipping finding: ...") carry the
# unredacted secret, so lines with "finding=" are never matched or printed.
skipped="$(grep -E ' skipping( (archive|unknown archive|binary file|file:|directory|symlink)| error=|$)' "$trace" |
  grep -v 'finding=' || true)"
if [[ -n "$skipped" ]]; then
  echo "::error::gitleaks could not scan some files, refusing to publish:" >&2
  printf '%s\n' "$skipped" >&2
  exit 3
fi

exit "$rc"
