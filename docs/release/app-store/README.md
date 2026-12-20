# App Store Connect setup for the iOS and iPadOS app

What must exist on the Apple side before the `ios-app` job of `release.yml` can upload a build
to TestFlight. Everything here is done once, in a browser, by the account holder. The texts to
paste are in this folder:

- [listing.md](listing.md): name, subtitle, description, keywords, URLs.
- [privacy.md](privacy.md): App Privacy answers (the "nutrition label").
- [testflight.md](testflight.md): What to Test notes and Beta App Review information.

## What the build contains

| Target | Bundle id | Capabilities (entitlements) |
| --- | --- | --- |
| FondationMobile (app, iPhone and iPad) | `com.ultra.fondation.mobile` | Push Notifications, Sign in with Apple, Associated Domains, HealthKit, App Groups `group.com.ultra.fondation` |
| FondationWidgets (widget extension) | `com.ultra.fondation.mobile.widgets` | App Groups `group.com.ultra.fondation` |
| FondationNotificationContent (notification content extension) | `com.ultra.fondation.mobile.notification-content` | App Groups `group.com.ultra.fondation` |

Associated domains: `webcredentials:` and `applinks:` on
`fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io` (the account service).
Version 0.2.0, build 20099 (from `project.yml`, set by `scripts/release/bump-version.sh`).

## Steps

1. **Identifiers** (developer.apple.com > Certificates, IDs & Profiles > Identifiers).
   - App Groups > + > `group.com.ultra.fondation`.
   - App IDs > + > App > Explicit, for each bundle id in the table, with the capabilities of its
     row. For the app: Push Notifications, Sign in with Apple (enable as a primary App ID),
     Associated Domains, HealthKit, App Groups (select `group.com.ultra.fondation`).
   - Xcode with an Admin API key can create missing App IDs during the first archive
     (`-allowProvisioningUpdates`), but HealthKit, Sign in with Apple and the App Group are
     safer registered by hand: a missing capability fails the export.
2. **App record** (appstoreconnect.apple.com > Apps > + > New App).
   - Platforms: iOS. Name: see [listing.md](listing.md) (if "Fondation" is taken, use the
     fallback there). Primary language: English (U.S.). Bundle ID: `com.ultra.fondation.mobile`.
     SKU: `fondation-ios`. User Access: Full Access.
3. **API key for CI** (App Store Connect > Users and Access > Integrations > App Store Connect
   API > Team Keys > +).
   - Name "Fondation CI", Access **Admin** (Developer cannot create the cloud-managed
     distribution certificate and profiles that automatic signing needs).
   - Download the `.p8` (only once), note the Key ID and the Issuer ID, then set the three
     secrets (`APPLE_API_KEY_P8_BASE64`, `APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`, see
     `docs/release/LAUNCH-CHECKLIST.md`). The same key also notarizes the Mac app.
4. **App Privacy** (App record > App Privacy). Privacy Policy URL and the answers in
   [privacy.md](privacy.md). Required before external testing.
5. **Export compliance.** The app uses encryption: HTTPS, and end-to-end encryption between
   your devices through Fondation Connect with standard algorithms (Noise protocol: X25519,
   ChaCha20-Poly1305, AES-GCM, SHA-256). Standard algorithms only, nothing proprietary, so the exemption applies.
   - When TestFlight asks after the first upload: "Does your app use encryption?" Yes. "Does it
     qualify for any of the exemptions?" Yes (standard encryption algorithms).
   - Distribution in France: Apple may ask for the French encryption declaration (ANSSI) for
     apps with end-to-end encryption. Answer per your own legal reading; if in doubt, leave
     France out of the first external TestFlight countries.
   - To stop the question on every build, add `ITSAppUsesNonExemptEncryption = NO` to the app's
     Info.plist (`INFOPLIST_KEY_ITSAppUsesNonExemptEncryption: NO` in `project.yml`) once the
     answer is settled. Not done tonight: it is a legal answer, not a build detail.
6. **TestFlight** (App record > TestFlight), after the first build is processed (10 to 30 min):
   - Internal testing: create a group "Team", add yourself. Internal builds need no review.
   - External testing: create a group, paste the Beta App Review information and the What to
     Test notes from [testflight.md](testflight.md), submit the build for Beta App Review.

## Known gaps for this first build

- HealthKit is in the entitlements (read-only Health connector). App Review asks why: the
  justification is in [testflight.md](testflight.md). If you prefer to avoid the question, the
  capability can come later.
- The account service host is the Azure default domain. A custom domain later means a new
  associated domain in the entitlements and an `apple-app-site-association` on the new host.
- The Mac release is signed without a provisioning profile (`MAC_PROVISIONING_PROFILE` is not set
  in `release.yml`), so Sign in with Apple and passkeys are unavailable in the Mac app of 0.2.0;
  e-mail and GitHub sign-in work. Adding a Developer ID provisioning profile for
  `com.ultra.fondation.mac` turns them on in a later release.
