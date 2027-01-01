# Fatline for iPhone

A SwiftUI app in one Xcode project. [`Shared`](Shared) holds the network client, signing, the feed's rows and the styles; [`iPhone`](iPhone) holds the screens; [`iPhoneNotify`](iPhoneNotify) is the notification extension that opens each network's sealed notes; [`iPhoneShare`](iPhoneShare) posts links, photos and text from the system share sheet. The unit tests are in [`Tests`](Tests) and [`SharedTests`](SharedTests), and both run in the **iPhone** scheme's `iPhoneTests`.

## Which networks it opens

A copy you build opens any network. The one on TestFlight is Fatline's own build, and only opens networks Fatline has approved. A copy you build needs iOS 26.2 or later.

## Build it

You need a Mac with Xcode 26.4 or later and an Apple Developer account, because the app keeps its keys in the Keychain, which needs a signed build. Everything below runs from this folder.

```bash
cp Signing.local.example.xcconfig Signing.local.xcconfig
```

Put your team ID and a bundle ID you own in that file. Git ignores it. Debug builds are called Fatline Dev and add `.dev` to the bundle ID, so they can sit next to a released copy with their own memberships.

A paid account is what lets you share it with your members, through TestFlight, and send notifications.

Four more settings there are optional. [`Signing.xcconfig`](Signing.xcconfig) explains each:

- `FATLINE_PUSH_RELAY`: your push relay, deployed from [`push`](../push) for your bundle ID. Each network lists it in `PUSH_RELAYS`. Without it the app has no notifications.
- `FATLINE_ASSOCIATED_DOMAIN`: the domain whose networks open post links in the app and use its own passkey sheet. Each of those networks names your app in `APPLE_APP_ID`. Without it, networks sign in with the system's web sheet.
- `FATLINE_TESTFLIGHT_URL`: your TestFlight join link, if you ship there, for Open TestFlight when a newer build is out. Networks offer it to their members with `IPHONE_DOWNLOAD_URL`.
- `FATLINE_APPROVED_NETWORKS`: the address of a list of the networks your build opens. Leave it empty, as it is, and your build opens any network.

The networks' own settings are in [network/SETUP.md](../network/SETUP.md#other-settings). Leave `FATLINE_ACCOUNT_DOMAIN` as it is: the one Fatline passkey only works on networks Fatline runs, and each of yours keeps its own.

Open `Fatline.xcodeproj`, choose the **iPhone** scheme and a device or simulator, and run.

To try it against networks on your own computer, run `npm run demo:phone` in [`network`](../network): it starts a few networks and prints the `xcrun simctl launch` line that opens Fatline Dev in them.

### Share extension

Open Fatline once after installing. The app places approved posting sessions in the `.share` extension’s Keychain access group, accessible only while the phone is unlocked. Device approval keys and PQ seeds stay in the app. The extension checks the account again before sending. A session that needs renewal asks you to open Fatline. Named development profiles and end-to-end tests leave the normal share destinations alone.

From Safari, Photos or a text selection, choose Fatline from Share. Change the network in the title before posting. A photo goes to the selected network only after Post. The extension reuses the app’s metadata stripping and message signing. If a request loses its response, Retry sends the same signed bytes until the note or destination changes.

## Test it

Replace `SIMULATOR_NAME` with an iOS 26.4 or later simulator from `xcrun simctl list devices`. This also runs the UI tests, including the offline Home restore. The five-launch benchmark runs during performance and release checks. To include it locally, prefix the command with `TEST_RUNNER_FATLINE_LAUNCH_BENCH=1`.

```bash
xcodebuild test -project Fatline.xcodeproj -scheme iPhone -destination 'platform=iOS Simulator,name=SIMULATOR_NAME'
```

## Ship it

The app ships through App Store Connect. Archive the **iPhone** scheme in Xcode and upload it from the Organizer.
