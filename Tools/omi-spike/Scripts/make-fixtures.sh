#!/bin/zsh
# Generates synthetic test clips with macOS `say` (16 kHz mono Int16 WAV).
# Results on synthetic voices are only indicative; real fixtures come from `omi-spike record`.
set -euo pipefail
OUT="${0:A:h}/../fixtures"
TMP="$(mktemp -d)"
mkdir -p "$OUT"
rm -f "$OUT"/*.wav(N) "$OUT/index.tsv"
printf 'file\tvoice\ttext\n' > "$OUT/index.tsv"

mk() {
  local name=$1 voice=$2 text=$3
  say -v "$voice" -o "$TMP/$name.aiff" "$text"
  afconvert -f WAVE -d LEI16@16000 -c 1 "$TMP/$name.aiff" "$OUT/$name.wav"
  # strip say's [[slnc N]] markup from the reference text
  printf '%s\t%s\t%s\n' "$name.wav" "$voice" "$(echo "$text" | sed -E 's/ ?\[\[slnc [0-9]+\]\]//g')" >> "$OUT/index.tsv"
}

mk en-short-rishi Rishi "Open Slack and set volume to thirty."
mk en-medium-rishi Rishi "What's on my calendar tomorrow morning? Also remind me to call the bank before lunch, and check if Rahul replied."
mk en-long-tara Tara "Draft a message to the design team saying that the new onboarding screens look great, but the second step still feels a little slow on older phones. Ask them to share the updated Figma link by Friday, and tell them I will review everything over the weekend before the client meeting on Monday. Also mention that the budget numbers for the next quarter need one more pass from finance."
mk hinglish-short-rishi Rishi "Kal subah nau baje ka reminder laga do."
mk hinglish-medium-rishi Rishi "Maa ko WhatsApp pe bolo main das minute mein aa raha hoon, aur Sukku ko bolo ki meeting shaam ko hai."
mk hinglish-short-lekha Lekha "कल सुबह 9 बजे का reminder लगा दो।"
mk hinglish-medium-lekha Lekha "माँ को WhatsApp पे बोलो मैं दस minute में आ रहा हूँ, और Sukku को बोलो कि meeting शाम को है।"
mk hindi-long-lekha Lekha "आज का दिन काफ़ी व्यस्त रहा। सुबह ऑफिस पहुँचते ही दो meetings थीं, फिर दोपहर में client के साथ call हुई जो एक घंटे तक चली। शाम को मुझे बाज़ार जाना है, कुछ सब्ज़ियाँ और दूध लेना है, और फिर रात को माँ से बात करनी है।"
# Smart Turn probes: complete vs. trailing-off utterances (silence appended via [[slnc]])
mk turn-complete-rishi Rishi "Play some music on Spotify. [[slnc 600]]"
mk turn-incomplete-rishi Rishi "Open [[slnc 700]] uh [[slnc 500]] Spotify and [[slnc 600]]"
mk turn-incomplete-hinglish-rishi Rishi "Maa ko bolo ki matlab [[slnc 600]]"
mk turn-complete-hinglish-rishi Rishi "Maa ko bolo main aa raha hoon. [[slnc 600]]"

rm -rf "$TMP"
for f in "$OUT"/*.wav; do
  printf '%-36s %6.2f s\n' "${f:t}" "$(afinfo "$f" | awk '/estimated duration/ {print $3}')"
done
