#!/usr/bin/env bash
# The `targeted` strict-concurrency inventory (CONCURRENCY.md, "Build-setting ratchet";
# architecture review 2026-11, concurrency-model#6). Builds the app and the test target for
# testing from a clean DerivedData with SWIFT_STRICT_CONCURRENCY=targeted and warnings not
# treated as errors, then counts the warnings, deduplicated by file:line:message
# (Scripts/count-build-diagnostics.py).
#
# Advisory. Both settings are overridden on this build's command line only: the project
# stays at its ratchet floor (SWIFT_STRICT_CONCURRENCY = minimal in the project,
# SWIFT_TREAT_WARNINGS_AS_ERRORS = YES in the xcconfigs), and nothing reads what this
# writes but a person. CI runs it once a week on its own toolchain
# (.github/workflows/targeted-concurrency.yml); run it locally the same way to measure
# this Mac's toolchain.
#
# Usage: Scripts/targeted-concurrency-inventory.sh <output-dir>
#
#   <output-dir> must not exist yet, or be empty: its DerivedData is the clean build. An
#   incremental build reports only the files it compiles again, so its count means nothing.
#   The destination is codex-build.sh's (DESTINATION, else the wrappers' iPhone 17 Pro).
#
# Writes to <output-dir>: build.log, warnings-app.txt, warnings-tests.txt,
# warnings-other.txt, errors.txt and summary.md. Exits with xcodebuild's status, after
# writing the counts either way (partial when the build failed).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ $# -ne 1 || "$1" == -* ]]; then
  echo "usage: $0 <output-dir>   (the directory must not exist yet, or be empty)" >&2
  exit 2
fi
OUT="$1"
if [[ -e "${OUT}" && ( ! -d "${OUT}" || -n "$(ls -A "${OUT}")" ) ]]; then
  echo "error: ${OUT} exists and is not an empty directory; the inventory needs a clean build" >&2
  exit 2
fi
mkdir -p "${OUT}"
OUT="$(cd "${OUT}" && pwd)"

status=0
bash "${SCRIPT_DIR}/codex-build.sh" --for-testing \
  -derivedDataPath "${OUT}/DerivedData" \
  SWIFT_STRICT_CONCURRENCY=targeted \
  SWIFT_TREAT_WARNINGS_AS_ERRORS=NO \
  2>&1 | tee "${OUT}/build.log" || status=$?

python3 "${SCRIPT_DIR}/count-build-diagnostics.py" \
  --repo-root "${REPO_ROOT}" \
  --build-status "${status}" \
  "${OUT}/build.log" "${OUT}"

exit "${status}"
