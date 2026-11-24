# Nument — a voice assistant for macOS (assistant: Omi)

Say "Hey Omi" (or tap Option) and Omi listens, understands English and Hinglish, remembers you,
and gets things done on your Mac: WhatsApp, Gmail, Calendar, Chrome, Spotify, Terminal, files, coding.
Nument is the app (bundle `com.nument.app`); Omi is the assistant's default, renamable name.

- Plan: [implementation.md](implementation.md)
- Build: `OMI_JOBS=2 ./Scripts/bundle.sh debug|release` → `build/<config>/Nument.app` (SwiftPM only, macOS 26, Apple Silicon)
- Core library tests: `cd Packages/OmiCore && ../../Scripts/swift-test.sh -j 2`

## Accounts and AI
Testers sign in through the browser (`nument.in/login`, PKCE) and the app keeps a device token in
`~/Library/Application Support/Nument/account.json` (0600, not the Keychain). AI calls go through the Nument proxy
(`api.nument.in/v1/ai/openai`, `/v1/ai/gemini`) with that token. Test servers: `NUMENT_API=…` / `NUMENT_WEB=…`
(environment) or `defaults write com.nument.app nument.api …`. Debug builds can skip the account and use the gateway
in `.env.local` with `OMI_DEV_DIRECT_GATEWAY=1`.

## Releases (Sparkle)
- `./Scripts/release.sh [version]` bumps the version and build, builds the release app, makes
  `build/Nument-<version>.dmg`, signs it with Sparkle's `sign_update` and prints the `npm run release` command for the
  backend. It uploads nothing.
- Sparkle EdDSA private key: `~/Library/Application Support/Nument-release/sparkle_ed_private.key` (0600, outside the
  repo; back it up somewhere safe: losing it means existing installs can't verify new updates). Its public half is
  `SUPublicEDKey` in `App/Info.plist`. Feed: `SUFeedURL` = `https://api.nument.in/v1/updates/appcast.xml`.
