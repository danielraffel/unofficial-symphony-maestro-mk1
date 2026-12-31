# Building Maestro (advanced)

**For everyday use, download the signed and notarized installer from
[Releases](https://github.com/danielraffel/unofficial-symphony-maestro-mk1/releases).**
Compiling the app is only one part of building this product. Installing a working
ThunderBridge driver with SIP enabled requires Apple-approved entitlements,
matching provisioning profiles, and the correct Developer ID certificates.
Obtaining and configuring these approvals can be complicated. This source is
available for learning, future maintenance, and developers willing to undertake
that setup.

## Source layout

- `Apps/Maestro`: desktop app, device control, simulator and Swift tests.
- `Drivers/Thunderbolt`: shipping ThunderBridge DriverKit extension.
- `Drivers/AudioServerPlugin` and `Drivers/VolumeProxy`: shipping USB HAL support
  and hardware volume-key helper, using Apple's USB audio stack.
- `Installer`: package assembly, resources and installation scripts.
- `Tools`: build, verification and diagnostic helpers.
- `website`: landing-page source; `docs/screenshots`: gallery assets.

Third-party notices are in `docs/third-party`.

## Tools and app-only checks

Use an Apple Silicon Mac, full Xcode with the DriverKit SDK selected through
`xcode-select`, Swift 6 or newer, CMake, Python 3 and the standard macOS signing
and packaging tools. The shipping product targets macOS 26 or later. Dependency
resolution downloads Sparkle and libASPL; their versions are pinned in the source.

```sh
swift test --package-path Apps/Maestro --jobs 4
swift build --package-path Apps/Maestro -c release --jobs 4
```

These commands do not install a driver. A successful app build or simulator test
does not establish that hardware audio, DriverKit activation or updates work.

## Apple approvals and identities

Read Apple's [entitlement documentation](https://developer.apple.com/documentation/bundleresources/entitlements/)
and submit the [DriverKit/system-extension request](https://developer.apple.com/contact/request/system-extension/)
for your own team and registered identifiers. The shipped ThunderBridge path needs
DriverKit, DriverKit Family Audio and DriverKit PCI transport authorization,
including the approved PCI matching values. The client app needs system-extension
installation and DriverKit UserClient Access to the extension it opens. Inspect
the checked-in entitlement files and driver `Info.plist` for the exact values.

Hardware identifiers are public matching data: ThunderBridge PCI vendor **6594**,
device **8704**; Symphony I/O USB vendor **3168**. They are not signing secrets.
Apple approval is team-specific: copying these values or another developer's
bundle IDs does not grant permission to sign or install a driver.

Historical requests for this project selected Audio, PCI Transport, USB Transport
and UserClient Access, and included both `com.danielraffel.maestro.thunderbridge`
and `com.danielraffel.maestro.usb`. The latter belongs to the abandoned USB DriverKit
experiment; the shipping USB path uses Apple's USB audio stack. Do not request
USB DriverKit transport solely to build the currently shipped USB implementation.
Request the capabilities actually required by your targets and confirm them with
Apple if the portal or generated profiles disagree.

For UserClient Access, the array contains the **driver-extension bundle IDs** the
app opens, not the client application's own ID. For the shipping ThunderBridge
target that is `com.danielraffel.maestro.thunderbridge`. Compare the generated
Developer ID profile against the signed app's entitlements; portal checkboxes
alone are insufficient. `Tools/verify-profile.sh` provides profile checks.

Obtain Developer ID Application and Developer ID Installer certificates and the
appropriate Developer ID provisioning profiles. Their private keys must remain
in your own signing keychain. This checkout retains the project's shipping bundle
IDs in source, plists and installer scripts. Forks must consistently replace those
IDs, team values, application groups, helper paths and entitlement references;
setting a team variable alone does not convert this into a distributable fork.
Do not install a fork over the official app while testing identity changes.

## Private build configuration

Copy `.env.example` to a location **outside this checkout**, set its permissions
to `600`, and fill in the certificate identities, already-unlocked keychain,
external app/driver profiles and notarization configuration. Never commit private
keys, credentials or profiles. The file is sourced as shell configuration: use
only a file you trust. No private project directory is needed by the build.

```sh
MAESTRO_ENV_FILE=/absolute/path/to/private-build.env bash Installer/build-installer.sh
```

Standalone component build scripts compile without signing or installation. The
old direct-deploy helpers are excluded: they assumed private signing setup and
modified live system audio. Use the full package pipeline and its bundled install
and uninstall scripts to keep shipping components together.

The default pipeline builds the shipping components, signs them, assembles the
PKG, submits it to Apple's notarization service, and staples the accepted ticket.
It does not upload a GitHub release or change the Sparkle feed. `--skip-notarize`
builds a signed local test package; it is not a distribution-ready installer.
Avoid `--skip-build` for release validation because it reuses previous binaries.

Versions are recorded in `Tools/versions.json` and the app version in
`Apps/Maestro/MaestroCore/MaestroCore.swift`; keep them consistent. Preserve the
public app, package and dext version sequences. Build numbers cannot be derived
from commit counts after migrating repositories. Signing timestamps, build
metadata and version changes mean PKGs are not expected to be byte-identical.

## Sparkle and release validation

Sparkle verifies update packages using an Ed25519 signature. Its public key is
embedded in the app; the project's private signing key is **not shared**. Forks
must generate their own key with Sparkle's `generate_keys`, embed their public
key, and configure their own HTTPS appcast and release destinations. Never use
the production appcast to rehearse an update.

Maestro 0.8.14 introduced the current public key. Its installer was signed
for 0.8.13, which used a different key. Anyone still on 0.8.13 can use the
signed stable installer. Keep a path for clients that skip a release.

`Tools/released-sparkle-key.sha256` is the SHA-256 of the decoded 32-byte
public key from released clients. Publication and promotion check it
independently of the candidate and signing file. Keep it fixed during routine
releases. For a new fork, establish a separate pin before the first release.
For a shipped product, change trust only with a tested upgrade and recovery
path. Sparkle's [package updates](https://sparkle-project.org/documentation/package-updates/)
need a signature from the key the installed client trusts.

Sparkle verifies the signed feed and checks the download before extraction.
The zero failure interval keeps an invalid feed from becoming acceptable
after repeated failures. If the feed fails verification, restore a correctly
signed feed. Do not relax the client policy. Test both the current feed and
a separately signed successor before shipping.

Adding a release with `Tools/feed.py` inserts Maestro’s `sparkle:bundleIdentifier`
in the signed channel once. Older signed feeds lack that field. Enable
`SURequireFeedBundleIdentifier` only after the published feed includes it
and a released client has verified the transition.

Freeze the final signed and stapled PKG before producing its Sparkle signature,
SHA-256 and byte length. Any later change requires regenerating those values.
Validate signature verification separately from an actual released-client update:
a locally generated signature alone does not prove the updater can download,
verify and install the package. Keep test feeds private and isolated.

Before release, verify package signature and notarization, compare payloads and
entitlements, and deliberately test installation, driver activation, audio and
updating on a suitable machine. Installation changes system audio components;
unit tests cannot replace these hardware checks. Source publication, website
deployment and release/appcast publication are separate operations.

### Test the upgrade before publishing

1. Run `Tools/test-feed-tools.sh` and `Tools/test-installer-tools.sh`. They use
   temporary files and stand-ins for release operations. Publication checks
   the same package snapshot with Sparkle and with the public key in the app
   source. Verify the final package against each **older** client as well.
   Read the signature and decimal length from the intended enclosure in the
   signed test feed. The following check needs only public data.

   ```sh
   /usr/bin/swift Tools/verify-sparkle-package.swift \
     "$OLD_APP/Contents/Info.plist" "$PKG" "$ED_SIGNATURE" "$LENGTH"
   ```

2. Use a fresh disposable Mac guest per starting version. Verify the published
   stable and beta packages, then use their original signed apps. Share only
   the test assets with the guest, read-only. Keep signing keys on the build
   Mac. Serve a copy of the signed feed and assets on guest loopback. Set the
   guest's `SUFeedURL` preference for `com.danielraffel.maestro` to that feed
   before opening the app. Confirm the requests reach the local server.
3. Check that Stable skips a beta and Beta offers it. Promote only the private
   feed copy, keeping the same enclosure. On the old stable client, serve an
   invalid package of the same length and confirm rejection with no installed
   change. Restore the original bytes, recheck the digest and test the upgrade
   directly from stable. Test the beta upgrade in its separate guest.
4. Record each starting version, package hash, installed app and framework
   versions, signatures, receipts, driver identity and channel preference.
   Relaunch and check that neither channel offers the same build again. A
   same-team Sparkle command-line client can exercise unattended installation.
   Check the interactive authorization path and physical audio separately.
   Discard the test guests and keep the original images intact.
