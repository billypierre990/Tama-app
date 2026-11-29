# Tama — iPhone & Android app

The native app for [Tama](https://tama.base44.app), built with
[Capacitor](https://capacitorjs.com). The app opens the live Tama site, so
anything changed in Base44 shows up in the installed apps straight away. A new
app build is only needed when the native parts change (icon, permissions,
call and notification code).

Built in the cloud with **Codemagic** (no Mac needed) — see `codemagic.yaml`.

## What's native so far

- Camera and microphone for calls and voice messages (Android + iPhone).
- **Speaker / earpiece switch** for calls:
  - Android: `TamaAudio` plugin (`android/app/src/main/java/com/billypierre/tama/TamaAudioPlugin.java`)
  - iPhone: `@capgo/capacitor-audio-session`
- Calls keep their sound in the background (iPhone background modes: audio, voip).
- App icon and launch screen are generated during each build from Tama's own icon.

## Coming next

- **Phone-style incoming calls** — iPhone CallKit + VoIP push; Android full-screen
  call notification with Answer / Decline.
- **Native notifications** for messages and calls (Firebase for Android, Apple
  Push for iPhone) — needs a Firebase project and an Apple push key.

## One-time setup

### Accounts
1. **Apple Developer Program** — https://developer.apple.com/programs/ ($99/year)
2. **Google Play Console** — https://play.google.com/console ($25 once) — only needed to publish on Google Play; test builds install without it.
3. **Codemagic** — https://codemagic.io (free tier)

### Apple (for the iPhone build)
1. In **Certificates, Identifiers & Profiles → Identifiers**, register an App ID
   with the bundle ID **`com.billypierre.tama`**.
2. In **App Store Connect → Apps**, create a new app with that bundle ID
   (name: Tama). Note its **Apple ID** number (App Information page) and put it
   in `codemagic.yaml` as `APP_STORE_APPLE_ID`.
3. In **App Store Connect → Users and Access → Integrations → App Store Connect API**,
   create a key with **App Manager** access. Download the `.p8` file (only once!)
   and note the **Issuer ID** and **Key ID**.
4. In **Codemagic → Team settings → Integrations → App Store Connect**, add that
   key and name it exactly **`Tama ASC`**.
5. In Codemagic, under **Code signing identities → iOS certificates**, let it
   generate a distribution certificate (or upload one).

### Codemagic
1. Add an application → connect GitHub → pick **tama-app** → project type **Ionic**.
2. It finds `codemagic.yaml` automatically. Start the **Android – test build**
   workflow first: it emails you an `.apk` to install on an Android phone.
3. Once the Apple steps above are done, start **iPhone – TestFlight**. The build
   appears in the **TestFlight** app on the iPhone.

## Changing things

- Bundle ID / app ID: `com.billypierre.tama` (in `capacitor.config.json`, the
  Android project and `codemagic.yaml`). Change it **before** the first upload
  to the stores — it can't be changed afterwards.
- After changing native settings locally: `npx cap sync`.
