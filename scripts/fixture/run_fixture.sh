#!/usr/bin/env bash
# Entry point for the CI fixture. The harness lives in pipeline_fixture.sh so this
# file stays small and reviewable. Both run only in CI, never against production.
set -euo pipefail
exec bash "$(cd "$(dirname "$0")" && pwd)/pipeline_fixture.sh" "$@"
