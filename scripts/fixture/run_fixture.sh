#!/usr/bin/env bash
# Thin entry point. The fixture logic lives in fixture_impl.sh so this file stays
# small and reviewable; both are exercised only in CI, never against production.
set -euo pipefail
exec bash "$(cd "$(dirname "$0")" && pwd)/fixture_impl.sh" "$@"
