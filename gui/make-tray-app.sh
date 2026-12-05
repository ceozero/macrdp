#!/bin/bash
# Compatibility wrapper: macrdpController.app has been merged into the unified
# macrdp.app bundle (Contents/MacOS/macrdptray + Contents/MacOS/macrdp).
# Delegate directly to packaging/make-app.sh so existing scripts continue to work.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
echo "==> Note: macrdpController.app is now merged into macrdp.app; delegating to packaging/make-app.sh"
exec "$REPO_ROOT/packaging/make-app.sh" "$@"
