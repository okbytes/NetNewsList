#!/bin/bash
# Like install-mac.sh, but installs into ~/Applications, for a Mac where /Applications is managed.
# Usage: scripts/install-mac-user.sh [--no-pull]
set -euo pipefail

APPLICATIONS_DIR="$HOME/Applications" exec "$(dirname "$0")/install-mac.sh" "$@"
