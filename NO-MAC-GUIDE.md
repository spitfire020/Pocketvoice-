# Running PocketVoice without a Mac

You still need macOS *somewhere* to compile an iOS app — but you can rent
it by the minute in the cloud instead of owning it. Three routes, cheapest
first.

## Route 1 — Free: GitHub Actions + sideload (recommended to start)

Cost: **₹0**. Limit: with a free Apple ID the installed app expires every
**7 days** (re-install/refresh to renew) and you can have 3 sideloaded apps.

1. Create a GitHub account if you don't have one, then a new repository.
   Public repos get free macOS build minutes; private repos have a small
   free allowance that macOS minutes burn through ~10× faster, so public
   is the free option (the code contains no secrets or API keys).
2. Upload the contents of this folder to the repo (web upload works:
   "Add file → Upload files", including the `.github` folder), or push
   with git from any computer.
3. Go to the repo's **Actions** tab → **Build iOS app (unsigned IPA)** →
   **Run workflow**. Wait ~10–15 minutes. (Pushes to `main` also build
   automatically, but only after the `unit-tests` and `screenshots`
   jobs pass; pull requests run those two checks and build no IPA.
   If Actions shows no PR checks at all, the gated workflow in
   `docs/ci/build-ios.yml` has not been applied to
   `.github/workflows/build-ios.yml` yet — see its header.)
4. Open the finished run, download the **PocketVoice-unsigned-ipa-<n>**
   artifact, unzip it — inside is
   `PocketVoice-unsigned-<short-sha>-b<n>.ipa` (commit + build number
   in the name; never install an unlabelled IPA).
5. Install it on your iPhone with one of:
   - **AltStore / SideStore** — installs and can refresh over Wi-Fi;
     needs a Windows PC (AltServer) for first setup, then refreshes
     from the phone. Best for the weekly refresh.
   - **Sideloadly** — simplest one-off from a Windows PC with the
     iPhone plugged in.
   Both sign the app with your free Apple ID at install time. Enable
   Developer Mode on the iPhone if prompted
   (Settings → Privacy & Security → Developer Mode).
6. First launch downloads the Pocket TTS English model (~550 MB compact
   `int8` or ~767 MB full `fp16`) — use Wi-Fi. After that the app works
   fully offline.
7. **Extensions, App IDs & sideloading caveats** — the unsigned `.ipa`
   embeds BOTH `PocketVoiceShare.appex` (**Read with PocketVoice** in
   Safari's share sheet) and `PocketVoiceWidgets.appex` (widget + Live
   Activity), all using App Group `group.com.vignesh.pocketvoice`.
   Unsigned means the IPA carries **no entitlements at all**: the
   sideload re-sign must recreate the App Group and register **3 App
   IDs** (app + share extension + widgets) against the free Apple ID
   limits (3 sideloaded apps, 10 App IDs/week, 7-day expiry). AltStore
   and SideStore handle embedded extensions and rewrite App Groups;
   Sideloadly or a free Apple ID may exhaust App IDs or require
   removing extensions — if widgets/Live Activity silently never
   appear, failed provisioning is the usual cause. If the App Group
   isn't available after sideloading, the share extension automatically
   copies the link or text to the clipboard, and you can still launch
   PocketVoice from Shortcuts using
   `pocketvoice://extract?url=<https-url>` or `pocketvoice://speak?text=<text>`.
   There is no iCloud, CarPlay or push entitlement in the app today;
   do not expect iCloud sync or CarPlay from a sideload.

If the build fails, open the failed step's log, copy the error, and check
`PocketVoice/Services/TTSEngine.swift` — fixes are usually one-liners, and
all FluidAudio API calls are isolated in that single file.

## Route 2 — Apple Developer Program ($99/year) + cloud CI / TestFlight

Cost: **$99/year**, no Mac needed. Removes the 7-day expiry, unlocks
TestFlight (install on your phone like a real beta) and eventually the
App Store. Build/sign/upload can be automated by:

- **Codemagic** — 500 free macOS minutes/month for individuals, then
  pay-as-you-go; handles signing with an App Store Connect API key and
  TestFlight upload.
- **Xcode Cloud** — 25 compute hours/month included with the Developer
  Program.
- **GitHub Actions** with your signing certificate stored as repo secrets.

This is the route to take when PocketVoice goes from "my app" to
"something other people install".

## Route 3 — Rent a cloud Mac

Cost: roughly **$1–5/day** pay-as-you-go (e.g. MacinCloud) up to
~$109–149/month for a dedicated Mac mini (MacStadium). You get a remote
macOS desktop with Xcode — useful if you want to click around Xcode or
debug interactively. Overkill for just building; Routes 1–2 automate it.

## What not to do

- Don't pay anyone for "signing services" or shared developer accounts —
  they violate Apple's terms and the app can be revoked without warning.
- Don't put your Apple ID password anywhere except Apple's own sign-in
  or the well-known sideload tools above. A dedicated free Apple ID for
  sideloading is a reasonable extra precaution.
