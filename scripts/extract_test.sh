#!/usr/bin/env bash
#
# extract_test.sh — check that a zip archive extracts through PowerShell when
# unzip is unavailable, as on Windows images without it. Run on Windows only:
# the archive and destination are Git Bash paths that PowerShell must accept.
#
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=install.sh
source "${here}/install.sh"

# Hide unzip from extract_archive so the PowerShell branch runs.
command() {
  if [ "${1:-}" = "-v" ] && [ "${2:-}" = "unzip" ]; then
    return 1
  fi
  builtin command "$@"
}

OS=windows
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/src"
printf 'fixture\n' >"$work/src/atago.exe"
ps="$(builtin command -v pwsh || builtin command -v powershell)"
"$ps" -NoProfile -NonInteractive -Command \
  "Compress-Archive -Path '$(cygpath -w "$work/src/atago.exe")' -DestinationPath '$(cygpath -w "$work/atago.zip")'"

extract_archive "$work/atago.zip" "$work/out"
if [ "$(cat "$work/out/atago.exe")" != "fixture" ]; then
  printf 'FAIL: extract_archive without unzip did not extract atago.exe\n'
  exit 1
fi
printf 'ok:   extract_archive without unzip extracts through PowerShell\n'
