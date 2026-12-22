# Making a release

Push a tag such as `v1.5.0`. [release.yml](../.github/workflows/release.yml) then checks that everything it needs is there, runs every test, builds for both processors, signs, has Apple notarise the app and the disk image, checks that Gatekeeper accepts them, and publishes. If any step fails, nothing is published.

## Set up once

These are for the owner of the repository.

1. **Apple.** Join the [Apple Developer Program](https://developer.apple.com/programs/) and create a **Developer ID Application** certificate. Export it with its private key as a `.p12` file with a password. Create an [app-specific password](https://support.apple.com/102654) for notarisation.
2. **Update key.** Sparkle signs updates with its own key. After `swift package --package-path src resolve`, run:

   ```bash
   src/.build/artifacts/sparkle/Sparkle/bin/generate_keys                 # prints the public key
   src/.build/artifacts/sparkle/Sparkle/bin/generate_keys -x private.key  # exports the private key
   ```

   Keep an offline copy of `private.key`, then delete the file. **If this key is lost, installed copies cannot be updated again. If it leaks, someone else can sign updates.**
3. **GitHub environment.** Under Settings > Environments, create `release`. Limit it to tags that match `v*`, and require a review if someone else can approve.
4. **Secrets in that environment:**

   | Secret | Value |
   |---|---|
   | `APPLE_DEVELOPER_CERTIFICATE_P12_BASE64` | `base64 -i certificate.p12` |
   | `APPLE_DEVELOPER_CERTIFICATE_PASSWORD` | the password of the `.p12` file |
   | `APPLE_DEVELOPER_ID_APPLICATION` | the certificate's full name, `Developer ID Application: … (TEAMID)` |
   | `APPLE_ID` | the Apple account's email address |
   | `APPLE_TEAM_ID` | the ten-character team ID |
   | `APPLE_APP_SPECIFIC_PASSWORD` | the app-specific password |
   | `SPARKLE_PRIVATE_KEY` | the contents of `private.key` |

5. **Variable for the whole repository** (not the environment): `SPARKLE_PUBLIC_ED_KEY`, the public key. The build needs it and has no access to the environment.
6. **Repository settings.** Turn on private vulnerability reporting, which [SECURITY.md](../SECURITY.md) relies on. Protect `main` and require the three test jobs. Protect tags that match `v*`. Set the homepage to this repository.

## Release

1. Set `CFBundleShortVersionString` in `src/Info.plist`, and give the version a dated entry in `CHANGELOG.md`. The entry becomes the release notes.
2. Merge to `main` and wait for the tests.
3. Rehearse with a tag such as `v1.5.0-rc.1`. It goes through every step and is published as a pre-release, which installed copies are not offered. Install it on a Mac that has never run VibeRouter.
4. Push `v1.5.0` on the same commit.
5. Open the previous version and check that it offers and installs the update.

If a run fails, fix the cause and run it again, or delete the tag if the source has to change. Never replace the files of a published release: make a new version instead.

## How updates work

- Each release carries its own signed feed, `appcast-arm64.xml` and `appcast-x86_64.xml`. The app reads it from the newest full release, so a feed and the files it points to always appear together.
- The build number comes from the version (`scripts/build-number.sh`): 1.5.0 is 1050099 and 1.5.0-rc.2 is 1050002. It only goes up, and the release stops if the live feed already offers a higher one.
- Copies built without a feed and key, such as the ones from `make app`, link to the download page instead.
- Versions before 1.5.0 cannot update themselves. Their users have to download 1.5.0.

## Not decided or missing

Only the owner can supply these. Nothing in the repository stands in for them.

- The Apple Developer account and the update key above.
- An address for support and privacy questions other than public issues.
- The name of the person or company responsible for the app, terms of sale and a refund policy, if it is ever sold.
- Legal advice on the providers' terms in the [README](../README.md#before-you-connect-an-account), and permission for the providers' logos in the app.
- Screenshots that show the current app without real accounts.
