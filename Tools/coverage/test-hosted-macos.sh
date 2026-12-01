#!/usr/bin/env bash
##===----------------------------------------------------------------------===##
## Copyright 2026 Containerization project authors.
##
## Licensed under the Apache License, Version 2.0 (the "License");
## you may not use this file except in compliance with the License.
## You may obtain a copy of the License at
##
## https://www.apache.org/licenses/LICENSE-2.0
##
## Unless required by applicable law or agreed to in writing, software
## distributed under the License is distributed on an "AS IS" BASIS,
## WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
## See the License for the specific language governing permissions and
## limitations under the License.
##===----------------------------------------------------------------------===##

# Usage: test-hosted-macos.sh SWIFT [build flags...]
set -euo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted ||
      ${RUNNER_OS:-} != macOS || ${GITHUB_REPOSITORY:-} != stephenlclarke/containerization ||
      -e "$HOME/.config/container-stack/pause-host-tests" ]]; then
    printf 'The split scheduler gate requires hosted macOS on the Containerization fork.\n' >&2
    exit 77
fi
swift=${1:?expected Swift executable}
shift
scratch=$(mktemp -d "${RUNNER_TEMP:?}/scheduler-coverage.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
filter=CommandWaitAsyncTests/poolStaysResponsiveWithManyWaiters
report=$("$swift" test "$@" --show-coverage-path)
profile="$(dirname "$report")/default.profdata"

printf 'Testing scheduler responsiveness in isolation\n'
"$swift" test "$@" --enable-code-coverage --filter "$filter" 2>&1 | tee "$scratch/stress.log"
grep -F 'poolStaysResponsiveWithManyWaiters() passed' "$scratch/stress.log" >/dev/null
test -s "$profile"
cp "$profile" "$scratch/stress.profdata"

printf 'Testing remaining suites with the same instrumented binaries\n'
"$swift" test "$@" --enable-code-coverage --skip-build --skip "$filter" 2>&1 | tee "$scratch/rest.log"
grep -Eq 'Test run with [1-9][0-9]* tests? .*passed' "$scratch/rest.log"
test -s "$profile"
# SwiftPM clears the profile directory at the start of each invocation.
xcrun llvm-profdata merge "$scratch/stress.profdata" "$profile" -o "$scratch/all.profdata"
mv "$scratch/all.profdata" "$profile"
