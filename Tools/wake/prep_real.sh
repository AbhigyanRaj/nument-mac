#!/bin/zsh
# Real-audio negatives: DEMAND noise + LibriSpeech/FLEURS speech -> embedding sequences in <data>/feat.
# usage: Tools/wake/prep_real.sh <py> <emb_onnx> <data_dir> <dl_dir>
# dl_dir holds the downloads listed in README.md (libri/*.parquet, fleurs/hi_*.tar.gz, demand/d0,d11.parquet).
set -eu
HERE=${0:A:h}
PY=$1 EMB=$2 DATA=$3 DL=$4
F=$DATA/feat
export OMP_NUM_THREADS=${OMP_NUM_THREADS:-3}
[[ -d $F/noise ]] || $PY -I $HERE/real_speech.py demand $F noise $DL/demand/d0.parquet
[[ -d $F/noise_test ]] || $PY -I $HERE/real_speech.py demand $F noise_test $DL/demand/d11.parquet
run() { [[ -f $F/$1.emb.npy ]] || $PY -I $HERE/real_speech.py speech $EMB $F "$@"; }
run libri_train_a $DL/libri/train.clean.100_0000.parquet --pool-min 25 --seed 11
run libri_test_clean $DL/libri/test.clean_0000.parquet --augment 0 --pool-min 15 --seed 21
run fleurs_hi_train $DL/fleurs/hi_train.tar.gz --seed 14
[[ -f $F/noise_train.emb.npy ]] || $PY -I $HERE/real_speech.py noise $EMB $F noise_train $F/noise 120 31
[[ -f $F/noise_test.emb.npy ]] || $PY -I $HERE/real_speech.py noise $EMB $F noise_test $F/noise_test 75 32
run libri_test_other $DL/libri/test.other_0000.parquet --augment 0.6 --noise $F/noise_test --seed 22
run fleurs_hi_test $DL/fleurs/hi_test.tar.gz --augment 0.4 --noise $F/noise_test --seed 23
run libri_train_c $DL/libri/train.other.500_0000.parquet --seed 13
if [[ -n ${MORE:-} ]]; then run libri_train_b $DL/libri/train.clean.100_0001.parquet --seed 12; fi
