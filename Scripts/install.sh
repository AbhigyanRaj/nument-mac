#!/bin/zsh
# Builds the optimized app and installs it to /Applications/Nument.app (replacing any copy), registers the
# Chrome native host for it, and launches it. Usage: Scripts/install.sh
set -euo pipefail
ROOT=${0:A:h:h}
cd "$ROOT"
./Scripts/bundle.sh release
pkill -x Nument 2>/dev/null || true
sleep 1
rm -rf /Applications/Nument.app
ditto build/release/Nument.app /Applications/Nument.app
./Scripts/install-native-host.sh release
open /Applications/Nument.app
echo "installed /Applications/Nument.app"
