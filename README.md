# HeySelector (Gate 0 / first prompt)

Native SwiftUI app: connect ChatGPT, connect Apple Music, type a request, get a playlist matched in Apple Music, and play it in the app.

## Local setup (signing)

Your Apple Developer Team ID stays out of git. Signing reads it from a git-ignored local xcconfig:

1. Copy the template and add your team (Team ID is under **Membership details** at https://developer.apple.com/account):

   ```sh
   cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
   # edit it: replace YOUR_TEAM_ID with your Team ID
   ```

   `Config/Signing.xcconfig` (committed) includes this file if it exists; both targets pick the team up from there. Simulator builds work without it.
2. Turn on the guard hook, which blocks commits containing a real `DEVELOPMENT_TEAM` value or a non-noreply email address:

   ```sh
   git config core.hooksPath .githooks
   ```

   Run it by hand with `tools/check-secrets.sh` (staged changes), `--tree` (all tracked files) or `--range A..B` (commits). CI runs it on every pull request.
3. **Don't pick a team in Xcode's Signing & Capabilities tab.** Xcode writes it into `project.pbxproj`, where it overrides the xcconfig and would be committed. If that happens, the hook will refuse the commit; discard the `project.pbxproj` change instead.

## One-time setup in your Apple developer account

1. **Accept the latest Program License Agreement.** Sign in at https://developer.apple.com/account and accept the agreement banner. Xcode can't create provisioning profiles until you do.
2. **Run once from Xcode** (open `HeySelector.xcodeproj`, choose your iPhone, press Run). With automatic signing, Xcode registers the `com.levinmedia.heyselector` App ID under your team.
3. **Turn on MusicKit for the App ID.** Certificates, Identifiers & Profiles → Identifiers → `com.levinmedia.heyselector` → **App Services** tab → check **MusicKit** → Save. Without this, Apple Music search and playback fail with a developer-token error. (MusicKit is an App Service, not an Xcode capability, so it isn't in the project file.)
4. On the iPhone, the first install may need **Settings → General → VPN & Device Management** → trust your developer certificate, and **Developer Mode** turned on.

## What to test (Gate 0)

- **Continue with ChatGPT** opens an in-app sign-in sheet. After you approve, the sheet should close on its own and show "Connected as …". This is the unproven part: the redirect goes to a listener inside the app on `http://127.0.0.1:1455/auth/callback`.
- **Connect Apple Music** shows the system permission prompt.
- **Start selecting**, type a request, and you should see a playlist, songs matched in Apple Music, and playback.

## Layout

- `ChatGPT/` — Sign in with ChatGPT (loopback listener, PKCE, ID token validation, Keychain storage, refresh, revoke) and the streaming Responses API client.
- `Music/` — MusicKit permission, subscription check, catalog matching, playback.
- `Playlist/` — SwiftData models, the agent's instructions and `create_playlist` tool, and the prompt → playlist pipeline.
- `Views/` — Onboarding, home, playlist, and mini player.
