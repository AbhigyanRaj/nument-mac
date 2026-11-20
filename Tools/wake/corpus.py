"""Text corpus, voice lists and train/test split for the wake-word TTS data.

usage: python -I corpus.py <data_dir>
Writes <data_dir>/jobs/<engine>.jsonl, one synthesis job per line:
  {"id", "engine", "voice", "text", "phonemes"?, "lang"?, "speed", "kind", "split"}
kind: "omi" | "hey" (positives), "hard" (confusable negatives), "speech" (generic negative speech).
split: "train" | "test" (test voices never appear in training).
"""
import json
import os
import random
import sys

# ---------------------------------------------------------------- positives
OMI_TEXT = ["Omi", "Omi.", "Omi?", "Omi!", "Omi...", "Omiii", "Omee", "Ohmi", "Oh-mee", "Omi!!", "Omee?", "Ohmee."]
HEY_TEXT = ["Hey Omi", "Hey Omi!", "Hey Omi?", "Hey, Omi.", "Hey Omi...", "Heyy Omi", "Hey Omee", "Hey Ohmi",
            "Hi Omi", "Hi, Omi!", "Okay Omi", "Ok Omi.", "Hey there Omi", "Hello Omi"]
# Kokoro takes phonemes directly: Indian-English pure /oː/, US /oʊ/, final-syllable stress, long final vowel.
OMI_PHON = ["ˈoːmi", "ˈoːmiː", "ˈoʊmi", "oːmˈiː", "ˈoːmi?", "ˈoːmi!", "ˈomi", "ˈoʊmiː."]
HEY_PHON = ["hˈeː ˈoːmi", "hˈeɪ ˈoʊmi", "hˈeː ˈoːmiː", "hˈaɪ ˈoːmi", "ˌoʊkˈeɪ ˈoːmi", "hˈeɪ, ˈoːmi!", "hˈeː oːmˈiː"]
OMI_HI = ["ओमी", "ओमी?", "ओमी!"]
HEY_HI = ["हे ओमी", "हाय ओमी", "अरे ओमी", "ओके ओमी"]

# ---------------------------------------------------------------- hard negatives (confusables)
HARD = [
    "me", "Amy", "army", "homie", "home", "oh my", "Oh my!", "only", "Naomi", "omni", "Emmy", "hey me", "Tommy",
    "Sami", "Romi", "Umi", "mommy", "hey mommy", "OMG", "oh man", "omega", "domino", "economy", "Jimmy", "hey Jimmy",
    "hey Amy", "hey army", "hey homie", "hey Tommy", "hey Sami", "show me", "tell me", "give me", "call me", "hey you",
    "hey Siri", "okay Google", "hey Google", "Alexa", "hey there", "hey man", "oh no", "oh wow", "hello", "hi", "hey",
    "okay", "Omaha", "Miami", "Ami", "Aamir", "Emily", "omit", "omelette", "Oman", "Omar", "Remy", "Moni", "Mona",
    "Romeo", "homely", "Tom", "Sammy", "Ronnie", "Bombay", "Mumbai", "hey Mumbai", "honey", "money", "Johnny",
    "summary", "Omicron", "hey Naomi", "hi Amy", "okay Amy", "hey Remy", "hey Romi", "hey Jamie", "hey Ali", "hey baby",
    "hey buddy", "oh, Tommy", "hum", "o maa", "humein", "hum log", "o meri maa", "ho gaya", "humko", "mummy",
    "hey mummy", "hey bhai", "theek hai", "kya hai", "arey yaar", "ho mein", "o mere", "aao", "umm", "hmm", "ohh",
]
HARD_SENT = [
    "I told my homie about it.", "Naomi called me yesterday.", "Show me the omni channel report.",
    "My mommy said hi.", "Oh my god, that's crazy.", "Amy is coming home tonight.", "The army is here.",
    "Hum log kal chalenge.", "O maa, kitna garam hai.", "Humein jaana hai.", "Tommy and Sami are friends.",
    "Give me a minute.", "Remind me tomorrow morning.", "Call me when you reach home.", "Only me and Amy went.",
    "Hey, me too!", "Oh, Miami is lovely.", "The economy is slowing down.", "Let me know.", "Emmy award winner.",
    "Hey man, how are you?", "Hey Siri, set a timer.", "Okay Google, what's the weather?", "Alexa, play music.",
    "Is that Naomi or Amy?", "My homie Omar from Oman.", "Omega three is good for you.", "Domino's pizza please.",
    "Mummy, khana ready hai?", "Arey yaar, ho gaya.", "Hey bhai, kya haal hai?", "O mere bhai, sun.",
]
HARD_HI = ["हम", "ओ माँ", "हमें", "हम लोग", "ओ मेरी माँ", "हो गया", "हमको", "मम्मी", "अरे यार", "ठीक है", "होम", "मैं",
           "हमें जाना है।", "ओ माँ, कितनी गर्मी है।", "हम लोग कल चलेंगे।"]

# ---------------------------------------------------------------- generic speech (negatives)
SPEECH = [
    "Your meeting with the design team starts in ten minutes.", "Can you send me the slides before lunch?",
    "I think we should push the release to next week.", "The traffic on the highway was terrible this morning.",
    "Let's grab a coffee after the standup.", "Did you see the match last night? It was unbelievable.",
    "Please review the pull request when you get a chance.", "The weather is supposed to be sunny all weekend.",
    "I'm going to the market, do you need anything?", "Welcome back to the channel, today we're talking about money.",
    "Subscribe and hit the bell icon for more videos like this.", "In this video I'll show you how to save on taxes.",
    "The stock market dropped two percent on Monday.", "Mutual funds are a great way to start investing.",
    "Can you turn the volume down a little?", "What time is the flight tomorrow?", "I'll be there in five minutes.",
    "The quarterly numbers look better than expected.", "Let me share my screen.", "Can everyone hear me okay?",
    "You're on mute, Rahul.", "We need to finish this by Friday.", "That's a really good point.",
    "My phone battery is almost dead.", "He said he would call back after the meeting.", "Order some food, I'm starving.",
    "The new update broke the login page.", "Honestly, I don't remember where I kept the keys.",
    "She is moving to Bangalore next month.", "The kids are playing in the park.", "Turn left at the next signal.",
    "I watched a documentary about the ocean.", "This recipe needs two cups of flour.", "Breaking news this hour.",
    "And that's why compound interest matters so much.", "Thanks for watching, see you in the next one.",
    "Let me think about it and get back to you.", "We should automate this whole process.", "It's raining again.",
    "The printer on the second floor is jammed.", "Who moved my charger?", "I love this song.",
    "Kal office aa rahe ho kya?", "Mujhe thoda time chahiye.", "Yaar, bahut traffic hai aaj.", "Khana kha liya?",
    "Main abhi meeting mein hoon, baad mein call karta hoon.", "Chalo, phir milte hain.", "Kya scene hai aaj raat ka?",
    "Bhai, report bhej de jaldi.", "Aaj bahut garmi hai.", "Mummy ne bola ghar jaldi aana.", "Ye video zaroor dekhna.",
    "Paise bachane ka sabse aasaan tarika ye hai.", "Arre, tum kab aaye?", "Maine usko message kar diya hai.",
    "Theek hai, kal baat karte hain.", "Itna late kyun ho gaya?", "Ek chai milegi?", "Sab log ready ho?",
    "Ok so basically humein ye feature next sprint mein dena hai.", "Main soch raha tha ki weekend pe Goa chalein.",
]
SPEECH_HI = ["आज बहुत गर्मी है।", "मैं अभी मीटिंग में हूँ।", "कल ऑफिस आ रहे हो क्या?", "खाना खा लिया?",
             "चलो, फिर मिलते हैं।", "ये वीडियो ज़रूर देखना।", "पैसे बचाने का सबसे आसान तरीका यही है।",
             "हम लोग शाम को बाज़ार जाएंगे।", "माँ ने कहा घर जल्दी आना।", "मुझे थोड़ा समय चाहिए।"]

# ---------------------------------------------------------------- voices
KOKORO = ['af_alloy', 'af_aoede', 'af_bella', 'af_heart', 'af_jessica', 'af_kore', 'af_nicole', 'af_nova', 'af_river',
          'af_sarah', 'af_sky', 'am_adam', 'am_echo', 'am_eric', 'am_fenrir', 'am_liam', 'am_michael', 'am_onyx',
          'am_puck', 'am_santa', 'bf_alice', 'bf_emma', 'bf_isabella', 'bf_lily', 'bm_daniel', 'bm_fable', 'bm_george',
          'bm_lewis', 'ef_dora', 'em_alex', 'em_santa', 'ff_siwis', 'hf_alpha', 'hf_beta', 'hm_omega', 'hm_psi',
          'if_sara', 'im_nicola', 'jf_alpha', 'jf_gongitsune', 'jf_nezumi', 'jf_tebukuro', 'jm_kumo', 'pf_dora',
          'pm_alex', 'pm_santa', 'zf_xiaobei', 'zf_xiaoni', 'zf_xiaoxiao', 'zf_xiaoyi', 'zm_yunjian', 'zm_yunxi',
          'zm_yunxia', 'zm_yunyang']
KOKORO_TEST = {'hf_beta', 'hm_psi', 'am_puck', 'af_nicole', 'bf_lily', 'bm_lewis', 'jf_tebukuro', 'zm_yunxi', 'ef_dora'}
SAY = ["Albert", "Aman", "Daniel", "Eddy (English (UK))", "Eddy (English (US))", "Flo (English (UK))",
       "Flo (English (US))", "Fred", "Grandma (English (US))", "Grandpa (English (UK))", "Karen", "Kathy", "Moira",
       "Ralph", "Reed (English (UK))", "Reed (English (US))", "Rishi", "Rocko (English (US))", "Samantha",
       "Sandy (English (UK))", "Shelley (English (US))", "Tara (English (India))", "Tessa", "Junior", "Lekha"]
SAY_TEST = {"Tara (English (India))", "Daniel", "Moira", "Reed (English (US))", "Flo (English (UK))", "Shelley (English (US))"}
SAY_HINDI = {"Lekha"}
KITTEN = ["Bella", "Jasper", "Luna", "Bruno", "Rosie", "Hugo", "Kiki", "Leo"]
KITTEN_TEST = {"Rosie", "Bruno"}
POCKET = ["cosette", "marius", "javert", "alba", "jean", "anna", "vera", "fantine", "charles", "paul", "eponine",
          "azelma", "george", "mary", "jane", "michael", "eve", "bill_boerst", "peter_yearsley", "stuart_bell",
          "caro_davy", "giovanni", "lola", "juergen", "rafael", "daan", "estelle"]
POCKET_TEST = {"alba", "charles", "eve", "peter_yearsley", "lola", "rafael", "vera", "jean"}
SUPERTONIC = ["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"]   # whole engine held out


def phonon_voices():
    """Names from the Phonon catalog (English + accented non-English voices), sorted; every 5th is test."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "phonon_voices.txt")
    return [l.strip() for l in open(path, encoding="utf-8") if l.strip()]


def main(data_dir):
    rnd = random.Random(1234)
    jobs = {}

    def add(engine, voice, split, kind, text=None, phonemes=None, lang=None, speed=1.0, **extra):
        j = {"engine": engine, "voice": voice, "split": split, "kind": kind, "speed": round(speed, 3)}
        if text is not None:
            j["text"] = text
        if phonemes is not None:
            j["phonemes"] = phonemes
        if lang:
            j["lang"] = lang
        j.update(extra)
        jobs.setdefault(engine, []).append(j)

    def plan(engine, voice, split, n_pos, n_hard, n_speech, speed_rng=(0.85, 1.2), hindi=False, phon=False, **extra):
        sp = lambda: rnd.uniform(*speed_rng)
        for _ in range(n_pos):
            kind = "omi" if rnd.random() < 0.5 else "hey"
            if hindi and rnd.random() < 0.6:
                add(engine, voice, split, kind, text=rnd.choice(OMI_HI if kind == "omi" else HEY_HI), lang="hi", speed=sp(), **extra)
            elif phon and rnd.random() < 0.5:
                add(engine, voice, split, kind, phonemes=rnd.choice(OMI_PHON if kind == "omi" else HEY_PHON), speed=sp(), **extra)
            else:
                add(engine, voice, split, kind, text=rnd.choice(OMI_TEXT if kind == "omi" else HEY_TEXT), speed=sp(), **extra)
        for _ in range(n_hard):
            if hindi and rnd.random() < 0.5:
                add(engine, voice, split, "hard", text=rnd.choice(HARD_HI), lang="hi", speed=sp(), **extra)
            else:
                add(engine, voice, split, "hard", text=rnd.choice(HARD if rnd.random() < 0.7 else HARD_SENT), speed=sp(), **extra)
        for _ in range(n_speech):
            if hindi and rnd.random() < 0.5:
                add(engine, voice, split, "speech", text=rnd.choice(SPEECH_HI), lang="hi", speed=sp(), **extra)
            else:
                add(engine, voice, split, "speech", text=rnd.choice(SPEECH), speed=sp(), **extra)

    for v in KOKORO:
        split = "test" if v in KOKORO_TEST else "train"
        plan("kokoro", v, split, 44, 40, 8, hindi=v.startswith("h"), phon=True)
    # blended Kokoro voices: new timbres between two speakers (train blends from train voices only)
    train_k = [v for v in KOKORO if v not in KOKORO_TEST]
    test_k = sorted(KOKORO_TEST)
    for i in range(30):
        a, b = rnd.sample(train_k, 2)
        plan("kokoro", f"{a}+{b}@{rnd.uniform(0.3, 0.7):.2f}", "train", 30, 30, 6, hindi=a.startswith("h") or b.startswith("h"), phon=True)
    for i in range(6):
        a, b = rnd.sample(test_k, 2)
        plan("kokoro", f"{a}+{b}@{rnd.uniform(0.3, 0.7):.2f}", "test", 30, 30, 6, hindi=a.startswith("h") or b.startswith("h"), phon=True)
    pv = phonon_voices()
    for i, v in enumerate(pv):
        plan("phonon", v, "test" if i % 5 == 2 else "train", 30, 30, 5)
    for v in SAY:
        plan("say", v, "test" if v in SAY_TEST else "train", 44, 40, 8, speed_rng=(0.8, 1.3), hindi=v in SAY_HINDI)
    for v in KITTEN:
        plan("kitten", v, "test" if v in KITTEN_TEST else "train", 40, 36, 6)
    for v in POCKET:
        plan("pocket", v, "test" if v in POCKET_TEST else "train", 36, 30, 5)
    for v in SUPERTONIC:
        plan("supertonic", v, "test", 40, 36, 6)

    os.makedirs(os.path.join(data_dir, "jobs"), exist_ok=True)
    for engine, js in jobs.items():
        with open(os.path.join(data_dir, "jobs", f"{engine}.jsonl"), "w", encoding="utf-8") as f:
            for i, j in enumerate(js):
                j["id"] = f"{engine}-{i:05d}"
                f.write(json.dumps(j, ensure_ascii=False) + "\n")
        n = {k: sum(1 for j in js if j["kind"] == k and j["split"] == "train") for k in ("omi", "hey", "hard", "speech")}
        t = {k: sum(1 for j in js if j["kind"] == k and j["split"] == "test") for k in ("omi", "hey", "hard", "speech")}
        print(engine, len(js), "train", n, "test", t)


if __name__ == "__main__":
    main(sys.argv[1])
