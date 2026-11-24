#!/bin/zsh
# Registers omi-native-host with Chrome for Nument's extension (stable ID from Extension/chrome/extension-id.txt).
# Usage: Scripts/install-native-host.sh [debug|release]   (release → /Applications/Nument.app)
set -euo pipefail
ROOT=${0:A:h:h}
CONFIG=${1:-debug}
if [ "$CONFIG" = release ]; then HOST=/Applications/Nument.app/Contents/Helpers/omi-native-host
else HOST="$ROOT/build/debug/Nument.app/Contents/Helpers/omi-native-host"; fi
ID=$(cat "$ROOT/Extension/chrome/extension-id.txt")
DIR="$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts"
mkdir -p "$DIR"
cat > "$DIR/com.nument.app.json" <<JSON
{
  "name": "com.nument.app",
  "description": "Nument bridge",
  "path": "$HOST",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$ID/"]
}
JSON
echo "installed native host → $HOST (extension $ID)"
