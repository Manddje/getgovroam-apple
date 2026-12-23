# Using the Mac app on managed Macs

The Mac App Store version of the app downloads a configuration profile and opens System Settings, where the user installs it. That doesn't work on Macs that are managed according to a baseline such as the Dutch BIO, where:

- users are not allowed to install configuration profiles themselves, and
- users are standard users, without administrator rights.

For those Macs the app can configure the network directly, the way the Windows app does: the personal client certificate is stored in the keychain of the user and linked to the network. No profile is installed and no administrator rights are needed.

> [!IMPORTANT]
> This has not been built or tested on a Mac yet. The points under [To verify](#to-verify) need to be checked on a managed Mac before rolling this out.

## How it works

The app picks one of two configuration methods on macOS:

| Method    | When                                         | What happens                                                                 |
| --------- | -------------------------------------------- | ---------------------------------------------------------------------------- |
| `profile` | The app is sandboxed (Mac App Store build)   | Unchanged: a profile is downloaded and handed to System Settings             |
| `direct`  | The app is not sandboxed (the build below)   | The app requests the EAP configuration, like on iOS, and applies it itself   |

With the `direct` method the app:

1. lets the user log in at their organization, as usual;
2. downloads the EAP configuration with the personal client certificate;
3. imports the certificate and private key into the login keychain of the user;
4. marks that identity as the one to use for the SSIDs in the configuration (`CWKeychainSetWiFiEAPIdentity`, the same identity preference macOS stores when a user picks a certificate while joining a network);
5. removes the certificate it imported the previous time, so renewed certificates don't pile up;
6. schedules the reminder to renew before the certificate expires;
7. stores what is needed to renew the certificate automatically, see [Automatic renewal](#automatic-renewal).

Only EAP-TLS with a client certificate is supported this way. For other methods the app reports that a configuration profile is needed.

The method can be overridden with the `ConfigurationMethod` key (`direct` or `profile`) in the preferences of the app, for instance with a managed preference for the bundle identifier of the app.

## What the app can't do: server validation

macOS has no API to tell the system which RADIUS server and certificate authority to trust for a network, other than a configuration profile. So with the `direct` method the trust in the server has to come from somewhere else:

- **Recommended: from MDM.** Deploy a Wi-Fi profile for the network that contains the trusted certificate and server name, but no client certificate. The trust decision is then made by IT, not by the user.
- **Otherwise: by the user.** Without such a profile macOS asks the user to verify the server certificate the first time the Mac joins the network.

A Wi-Fi payload for the first option looks like this. The `PayloadCertificateAnchorUUID` refers to a certificate payload in the same profile with the CA of the RADIUS server.

```xml
<dict>
    <key>PayloadType</key>
    <string>com.apple.wifi.managed</string>
    <key>PayloadIdentifier</key>
    <string>nl.example.govroam.wifi</string>
    <key>PayloadUUID</key>
    <string>REPLACE-WITH-A-UUID</string>
    <key>PayloadVersion</key>
    <integer>1</integer>
    <key>SSID_STR</key>
    <string>govroam</string>
    <key>AutoJoin</key>
    <true/>
    <key>EncryptionType</key>
    <string>WPA2</string>
    <key>EAPClientConfiguration</key>
    <dict>
        <key>AcceptEAPTypes</key>
        <array>
            <integer>13</integer>
        </array>
        <key>TLSTrustedServerNames</key>
        <array>
            <string>radius.example.nl</string>
        </array>
        <key>PayloadCertificateAnchorUUID</key>
        <array>
            <string>UUID-OF-THE-CA-CERTIFICATE-PAYLOAD</string>
        </array>
    </dict>
</dict>
```

In Intune this is deployed as a custom configuration profile.

## Automatic renewal

The certificate is renewed in the background, without the user having to log in again, the way the Windows app does with a scheduled task.

- When the network is configured and the organization hands out a refresh token, the app stores that token in the login keychain of the user.
- The installation package contains a LaunchAgent that starts the app with the `--renew` argument for each user at login and daily after that. Started that way the app doesn't show itself.
- The app then checks if the certificate is in the last third of its validity (at most 30 days and at least 1 day before it expires). If so it requests a new certificate with the refresh token and replaces the old one.
- If the server no longer accepts the refresh token, the app stops trying. The user then gets the regular reminder to renew and logs in again.

How long a refresh token stays valid is decided by the server of the organization. If that is shorter than the validity of the certificate, automatic renewal can't work and the reminder remains the way to renew.

Automatic renewal can be turned off by setting the `AutomaticRenewal` key to `false` in the preferences of the app. No refresh token is stored then.

On macOS 13 and later the LaunchAgent shows up as a background item the user can turn off under Login Items in System Settings. A *Managed Login Items* payload from MDM for the label of the LaunchAgent (the bundle identifier followed by `.renew`) prevents that.

## Building

The build for managed Macs is the regular app, signed with a Developer ID and without the App Sandbox. It is distributed outside the Mac App Store, so it needs:

- a Mac with Xcode;
- an Apple Developer account with a *Developer ID Application* and a *Developer ID Installer* certificate;
- credentials for notarization, stored with `xcrun notarytool store-credentials`.

```bash
APP_SIGN_IDENTITY="Developer ID Application: Example (TEAMID)" \
INSTALLER_SIGN_IDENTITY="Developer ID Installer: Example (TEAMID)" \
NOTARY_PROFILE="notary" \
Scripts/build-managed-mac.sh
```

This builds the `getgovroam` scheme (set `SCHEME=geteduroam` for the other app) and leaves a signed and notarized package in `build/managed-mac`. That package installs the app in `/Applications` and the LaunchAgent for [automatic renewal](#automatic-renewal) in `/Library/LaunchAgents`, and can be uploaded to the MDM solution.

The LaunchAgent is loaded the next time a user logs in.

### On GitHub

The workflow *Managed Mac package* (`.github/workflows/managed-mac-package.yml`) runs the same script on GitHub:

- when a release is published, the signed and notarized package is attached to that release as `getgovroam-<version>.pkg`;
- when the workflow is started manually, the package is available as an artifact of the run;
- on a push the app is only built, without signing, to check that it compiles. The built dependencies are cached for these builds, so only the first one after a change of dependencies or Xcode takes long. Packages are always built from scratch.

If the tag of the release looks like a version (`v2.5.1` or `2.5.1`), that becomes the version of the app. Otherwise the version from the project is used. The build number is the number of the workflow run.

The workflow needs these secrets in the repository (Settings > Secrets and variables > Actions):

| Secret                         | Contents                                                                                   |
| ------------------------------ | ------------------------------------------------------------------------------------------ |
| `DEVELOPER_ID_APPLICATION_P12` | The *Developer ID Application* certificate with private key, exported as .p12, base64 encoded |
| `DEVELOPER_ID_INSTALLER_P12`   | The *Developer ID Installer* certificate with private key, exported as .p12, base64 encoded  |
| `DEVELOPER_ID_P12_PASSWORD`    | The password both .p12 files were exported with                                            |
| `NOTARY_KEY`                   | An App Store Connect API key (.p8) for notarization, base64 encoded                        |
| `NOTARY_KEY_ID`                | The identifier of that key                                                                 |
| `NOTARY_ISSUER_ID`             | The issuer identifier of that key                                                          |

A file is base64 encoded for a secret with `base64 -i certificate.p12 | pbcopy`.

Keep in mind:

- In a fork workflows have to be enabled first, on the Actions tab of the repository.
- For a release the workflow of the commit the release points to is used, so the release has to be made from a branch that contains the workflow.
- The assets of a release in a public repository can be downloaded by anyone. Start the workflow manually instead if the package shouldn't be public: artifacts of a run can only be downloaded by people who are logged in to GitHub and they expire.

Keep the bundle identifier as it is, or set the `OAuthClientID` key in the Info.plist to the original bundle identifier when changing it: the servers of the organizations only accept the client identifiers they know.

## What the user sees

1. The user opens the app, picks their organization and logs in.
2. The app asks to download and install the certificate.
3. The app shows that the certificate is installed and until when it is valid.
4. The Mac joins the network when it is in range. The first time macOS may ask the user to choose the certificate, and to allow access to the private key in the keychain. Both are answered with the password of the user, no administrator is needed.

## To verify

These points come from Apple's documentation and the source of the 802.1X client in macOS, but have not been tried on a Mac:

- that a Mac with the Wi-Fi profile above (without client certificate) uses the identity the app stored for the SSID, or else lets the user choose it once;
- which prompts the user gets the first time the private key is used, and that a standard user can answer them;
- that the server certificate prompt for a standard user, when no Wi-Fi profile is deployed, only needs the password of the user;
- that the previous certificate is removed from the keychain after renewing;
- that the server hands out a refresh token, and how long it stays valid;
- that the app renews when started with `--renew` (run `/Applications/getgovroam.app/Contents/MacOS/getgovroam --renew` in Terminal and follow the log of the `renewal` category in Console);
- whether macOS asks again to allow access to the private key after each renewal: every renewed certificate comes with a new private key.

## Limitations

- Automatic renewal depends on the refresh token of the organization. When it can't be used, the app shows a reminder before the certificate expires and the user logs in again. The reminder needs notifications to be allowed for the app.
- The app shows "Connected" only when macOS lets it read the name of the current network, which from macOS 14 requires access to Location Services. Without it the app shows that the certificate is installed.
- Hotspot 2.0 (Passpoint) can't be configured without a profile.
