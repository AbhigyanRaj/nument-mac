#!/bin/zsh
# Builds the optimized app and installs it to /Applications/Omi.app (replacing any copy), registers the
# Chrome native host for it, and launches it. Usage: Scripts/install.sh
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
./Scripts/bundle.sh release
pkill -x Omi 2>/dev/null || true
sleep 1
rm -rf /Applications/Omi.app
ditto build/release/Omi.app /Applications/Omi.app
./Scripts/install-native-host.sh release
open /Applications/Omi.app
echo "installed /Applications/Omi.app"
