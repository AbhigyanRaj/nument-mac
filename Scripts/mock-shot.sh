#!/bin/zsh
# Window-only mock screenshot of a demo state (never full screen).
# Usage: Scripts/mock-shot.sh <name> [wait-seconds] KEY=VAL ...
#   e.g. Scripts/mock-shot.sh panel-confirm 6 OMI_DEMO_STATE=confirm OMI_DEMO_APPEARANCE=dark
# Launches build/debug/Nument.app with the env, captures its largest on-screen window to build/mocks/<name>.png,
# then kills only the instance it started.
set -u
ROOT=${0:A:h:h}
cd "$ROOT"
NAME=$1; WAIT=${2:-6}; shift 2
OUT="build/mocks/$NAME.png"
mkdir -p build/mocks
WINID=build/winid
[ -x "$WINID" ] && [ "$WINID" -nt Scripts/winid.swift ] || swiftc -O Scripts/winid.swift -o "$WINID"
env OMI_DEV_SECRETS=1 OMI_ALLOW_SECOND=1 OMI_TTS_MUTE=1 "$@" build/debug/Nument.app/Contents/MacOS/Nument >/dev/null 2>&1 &
PID=$!
perl -e "select(undef,undef,undef,$WAIT)"
ok=0
for i in 1 2 3 4 5; do
  ID=$("$WINID" $PID | head -1 | awk '{print $1}')
  if [ -n "$ID" ] && screencapture -x -l "$ID" -o "$OUT" 2>/dev/null && [ -s "$OUT" ]; then ok=1; break; fi
  perl -e 'select(undef,undef,undef,1.5)'
done
kill $PID 2>/dev/null; perl -e 'select(undef,undef,undef,0.5)'; kill -9 $PID 2>/dev/null
[ $ok = 1 ] && echo "saved $OUT" || { echo "no window captured for $NAME"; exit 1; }
