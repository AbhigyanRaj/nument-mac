# How Omi behaves (product logic)

| Situation | Omi does |
|---|---|
| ⌥ tap / "Omi" / "Hey Omi" | Ting, panel drops, listens. Spotify ducks. AI connection pre-warms. |
| You stop talking | Turn ends ~0.65 s after your voice stops (0.45 s after a question). |
| Nothing said for 6 s | Closes quietly. |
| Reply to a voice request | Speaks a short line + shows details on screen. Typed request: screen only. |
| After the reply | Keeps listening ~6 s, no wake word ("Listening, just keep talking"). Talk = next turn, same conversation. |
| "thanks" / "bye" / "bas" / "nothing" | Short goodbye (or silent), closes, wake word back on. |
| Esc / ⌥ tap while it waits | Closes the conversation. |
| ⌥ tap while it talks | Stops talking, listens to you. Headphones: just talk over it. |
| Slow task (tool > 1.3 s) | Says "On it" / "Haan, ek sec" so silence never feels broken. |
| Risky action (send, call, delete) | Card + asks out loud; answer "haan / yes / no / make it formal". Unclear: card stays for a click. |
| "Fill this form" / "turn on X in Settings" / any app | Does it on screen by itself (page or app view first, screenshot only if needed), shows progress lines. Asks first only to submit, send, post, pay, delete or change security; never types passwords, codes or card numbers. |
| "What's on my screen?" | Reads the front window (page text, or the app's controls); looks at a screenshot only when the app shows nothing readable. |
| Unclear who/which | Asks with 2–3 options; you answer by voice in the follow-up. |
| Can't do it | Says so plainly + the closest thing it can do. |
| In a call (Meet / Zoom) | Wake word ignored; ⌥ still works. Meet: offers to take notes. |
| Its own voice says "Omi" | Ignored. |
| Small talk | Chats like a friend, remembers this conversation, refers to past ones as "you asked me / I told you". |
| Conversation idle 2 min | Memory written (first person), session ends. |
| Control tap | Dictation capsule; Control again inserts (polished); Esc cancels. Music ducks. |

Known gaps: background speech can trigger a follow-up turn until Voice ID lands; voice barge-in only on headphones.
