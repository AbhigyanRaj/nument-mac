#!/bin/zsh
# Runs every TTS engine's job list, one engine at a time (RAM: one model loaded at once).
# usage: Tools/wake/gen_tts.sh <data_dir> [engine ...]
# Each engine runs in its own venv; override the interpreters with env vars (see README).
set -u
HERE=${0:A:h}
DATA=$1; shift
ENGINES=($@)
(( $# == 0 )) && ENGINES=(say kokoro phonon kitten pocket supertonic)
TTSB=${OMI_TTS_BAKEOFF:-/private/tmp/claude-501/-Users-abhigyan/77126d4c-b18f-4ddf-b3d5-8470044573bc/scratchpad/tts-bakeoff}
export HF_HOME=${HF_HOME:-$TTSB/hf}
export OMP_NUM_THREADS=${OMP_NUM_THREADS:-3}
typeset -A PY
PY[say]=${SAY_PY:-$HERE/../../build/wake/venv/bin/python}
PY[kokoro]=${KOKORO_PY:-$TTSB/venvs/kokoro/bin/python}
PY[phonon]=${PHONON_PY:-$TTSB/venvs/phonon/bin/python}
PY[kitten]=${KITTEN_PY:-$TTSB/venvs/kitten/bin/python}
PY[pocket]=${POCKET_PY:-$TTSB/venvs/pocket/bin/python}
PY[supertonic]=${SUPERTONIC_PY:-$TTSB/venvs/supertonic/bin/python}
for e in $ENGINES; do
  echo "=== $e $(date +%T)"
  ${PY[$e]} -I $HERE/tts_run.py $e $DATA/jobs/$e.jsonl $DATA/tts/$e ${KOKORO_DIR:-$TTSB/models/kokoro}
done
