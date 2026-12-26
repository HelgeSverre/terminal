# Releases

The [Release workflow](../.github/workflows/release.yml) tests, builds, signs,
and notarizes the app and the universal macOS SDK XCFrameworks. A version tag
publishes the app ZIP, `HelgeTerminal-SDK-<version>.xcframework.zip`, checksums,
and artifact manifest to GitHub Releases, then updates
`Casks/helge-terminal.rb` in [homebrew-tap](https://github.com/HelgeSverre/homebrew-tap).
That cask update also refreshes [tap.helgesver.re](https://tap.helgesver.re/).

Tests run on their own runner. Only after they pass does a fresh runner build,
sign and notarize the release; it installs no Homebrew test tools and restores
no test cache or artifacts. The test runner builds the developer tool, test app,
suites and integration probes in one optimized SwiftPM graph. Its cache is
scoped to the platform and toolchain, with content-verified input timestamps
for reuse between CI runs at the same workspace path. The signing runner independently compiles its tool
and universal release app from source.

The release app excludes smoke-test entry points, `--execute`, font-catalog
generation, and diagnostic file writers. `just build` enables these with
`TERMINAL_DIAGNOSTICS`; the test suites enable them as well. For measurements,
`just diagnostic-build` retains the release build's universal architectures and
whole-module optimization while enabling those entry points. The benchmark
recipes use this configuration. Neither the
universal release build nor a SwiftPM release build without test hooks enables
them. Working-directory, window-size and background launch options remain
available.

## Publish a version

Set `CFBundleShortVersionString` and increment `CFBundleVersion` in
`Resources/Terminal/Info.plist`. Write nonempty UTF-8 Markdown release notes in
`release-notes/X.Y.Z.md` for that version, using short headings and bullets for
user-visible changes. Keep published versions’ notes unchanged. Commit the tested changes to `main`, then tag that commit:

```shell
git tag vX.Y.Z
git push origin vX.Y.Z
```

The tag must match the bundle version and point to a commit on `main`.
The workflow verifies both before using credentials. It creates a draft,
uploads and checks the assets, publishes the release, then updates the cask's
version, download URL, checksum, and livecheck source. It refuses to replace
different assets under an existing version or downgrade a newer cask.

To test signing and notarization without publishing, run the workflow manually:

```shell
gh workflow run release.yml --ref main
```

Manual runs upload signed artifacts to the workflow run and skip GitHub Releases
and Homebrew. Rerunning a failed tag run resumes publication when the uploaded
assets match; a changed build needs a new version.

## Preview the update dialog

Run `just update-preview` (or `dev update-preview`) to open Sparkle’s real
update dialog with the current bundle version’s Markdown notes. This builds a
separate preview app from the development bundle (including its icon and names),
uses the production appcast generator, and serves its feed on an ephemeral
loopback port with isolated updater preferences. All update choices close the preview before
downloading; the feed contains no installable update. The installed terminal
and published releases are untouched. Close the window when finished.

The helper’s build products are in `target/update-preview`. Each launch keeps
its bundle in the user’s Caches directory so it survives checkout cleanup.

## Rehearse an update

`just update-rehearsal` installs the current build as an update through
Sparkle, on this Mac, with nothing published: a private "installed" copy, a
loopback feed and a key made for the run. It checks that programs in the
copy's panes survive the update. See
[session handoff](session-handoff.md#rehearsing-an-update). With
`--signed` the copies are Developer ID signed and the update notarized, with
`--windows` Sparkle's own windows are used, and with `--published` Sparkle
installs the published release from the published feed.

## Credentials

Recovery copies live in Helge's **Personal** 1Password vault:

- **Terminal Release Signing** holds the notarization API key, its identifiers,
  signing metadata, and the dedicated `terminal-homebrew-tap` token.
- **Sourcefour Release Signing** holds the shared application
  certificate export and its password.

The fine-grained Homebrew token is restricted to `homebrew-tap`, with Contents
read/write and Metadata read permissions. It follows the other project tap
tokens' no-expiry setup. The workflow uses it only in the publication job to
update the tap. The release repository's own token publishes its assets.

Repository secrets contain working copies:

| Secret | Value |
| --- | --- |
| `APPLE_APPLICATION_CERTIFICATE_BASE64` | Base64 application PKCS#12 export |
| `APPLE_APPLICATION_CERTIFICATE_PASSWORD` | Export password |
| `APPLE_APPLICATION_SIGNING_IDENTITY` | Developer ID Application identity |
| `APPLE_NOTARY_KEY_BASE64` | Base64 notarization API private key |
| `APPLE_NOTARY_KEY_ID` | API key ID |
| `APPLE_NOTARY_ISSUER_ID` | API issuer ID |
| `APPLE_TEAM_ID` | Apple developer team ID |
| `HOMEBREW_TAP_TOKEN` | Dedicated tap token |
| `SPARKLE_PRIVATE_KEY` | Base64 Ed25519 key that signs app updates |

Back up new or changed credentials in Personal before updating these secrets.
Read back attachments and compare them with the originals; verify the export
passwords and matching private keys. Never store populated credential files,
passwords, or private keys in Git, build artifacts, or caches.

The signing job imports credentials into a temporary Keychain, deletes the
import files, and stores the notarization profile in that Keychain. Cleanup
restores the runner's search list and deletes the temporary Keychain even if
the build fails. Only the app ZIP, `HelgeTerminal-SDK-<version>.xcframework.zip`,
checksums, and release metadata are uploaded as workflow artifacts.

## Updates

Installed copies check `SUFeedURL` in `Info.plist`:
`https://github.com/HelgeSverre/terminal/releases/latest/download/appcast.xml`.
The release workflow writes that file with `dev release-publisher appcast`,
after the ZIP is notarized and before the checksums are recorded. It lists the
release's ZIP with its size and an Ed25519 signature, and is published, and
covered by `release-manifest.json` and `SHA256SUMS`, like the ZIP. The app
accepts an update only if the signature matches `SUPublicEDKey` in `Info.plist`.

The appcast embeds the version’s Markdown notes directly in its description,
so the updater shows a simple changelog without loading GitHub’s page. The same
file supplies the GitHub release body. GitHub remains the separate version-history
link. Validation rejects missing or empty notes before building.

The private key is in Helge's **Personal** 1Password vault, in the item
**Terminal Release Signing**. The repository secret `SPARKLE_PRIVATE_KEY` holds
a working copy, and the public key is in `Info.plist`. The command refuses to
sign unless the two belong together.

Create the key once, on a private local session:

```shell
target/native/dev update-key generate --private-key-file ~/terminal-update.key
```

It prints the public key and where the private key was written, and never the
private key. Store the file's contents in the 1Password item, read it back and
compare, then set the secret from the file
(`gh secret set SPARKLE_PRIVATE_KEY < ~/terminal-update.key`) and delete the
file. Put the printed public key in `Info.plist` as `SUPublicEDKey`.
`dev update-key public --private-key-file PATH` prints the public key again.

Until both the public key and the secret exist, releases skip the appcast and
print that updates are not configured. Having only one of them fails the
release.

Losing the private key strands every installed copy: they accept only updates
signed by it, so they would never see a release signed with a new key. Keep the
1Password copy safe, and never commit the key or put it in an artifact or a log.

## Build and install locally

```shell
just release-status  # Check signing identities and notarization access
just package         # Sign the app and ZIP
just release         # Also notarize, staple, and validate the app and ZIP
just install         # Install an optimized build in ~/Applications
```

Artifacts go to `dist/release`. The bundle ID is `no.helgesverre.terminal`;
the Homebrew cask installs the ZIP to `/Applications`. Quit the installed app before
replacing it. `just install` selects a matching notarized artifact when available.

Local configuration is `~/.config/terminal/release.json`, with optional
`applicationIdentity` and `notaryProfile` fields.
`APPLE_NOTARY_PROFILE` overrides the profile; `APPLE_SIGNING_KEYCHAIN` selects an
explicit Keychain. When there is one valid Developer ID Application certificate, the
identity is detected automatically.

Releases no longer include a PKG: the installer certificate and its repository
secrets are no longer used and can be removed.

## Recover on another Mac

Retrieve the API key and shared certificate attachments into a temporary
directory with permissions `0700`, with each secret file set to `0600`.
Use `op read --out-file` for binary attachments. Import both certificates with
their matching passwords, then create a local profile with
`xcrun notarytool store-credentials`. Record its name in the local release
configuration and run `just release-status`. Delete the temporary secret files.
Existing certificate exports require OpenSSL 3's `-legacy` option for inspection.

The restricted automation service account sees only the Automation vault. Use
the desktop-integrated account explicitly for Personal, removing the service
token only from that command's child environment:

```shell
env -u OP_SERVICE_ACCOUNT_TOKEN op item get 'Terminal Release Signing' \
  --vault Personal --account my.1password.com
```

That command displays item fields; run it only in a private local session.
Automated recovery should capture values in memory and report verification
results without printing credentials. Local Keychain profiles are working
copies; Personal remains the recovery source.

Tag a tested code commit whose message does not contain `[skip ci]` or another
Actions skip marker. Such markers also suppress tag-push release workflows.
