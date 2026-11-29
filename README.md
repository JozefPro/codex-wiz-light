# Codex WiZ Light

Codex WiZ Light is a native macOS menu bar app that turns a WiZ color bulb into a status indicator for local Codex conversations.

- **Pulsing blue** while Codex is working. The working effect stays active until the last turn ends. The app retries missed bulb replies while the turn remains active.
- **Steady green** for 30 seconds after the last active turn finishes. A new prompt during the glow restarts the working effect and keeps the original bulb state for restoration.
- **Restored light** after the glow, after cancelling the last active turn, or when you turn the feature off or quit. An interruption that ends the last turn restores the bulb without a green signal. When you switch bulbs, the app restores the first before applying an active effect to the new one. It restores power, brightness, and the reported color, temperature, or scene as supported by the bulb. If the bulb is unreachable, the app saves the original state and retries, including on the next launch.

## Requirements

- **macOS 26.0 or later** on an Apple silicon or supported Intel Mac.
- **Xcode 26 or later** to build from source. Use Xcode 26 on Intel.
- A WiZ color bulb reachable over your local network, with standard WiZ local communication enabled.
- A local Codex client with lifecycle hooks, such as the Codex tab in the ChatGPT desktop app.

The universal Release build contains `arm64` and `x86_64` for both executables. The menu bar app and automated tests were checked on Apple silicon running macOS 27.0.1, using Xcode 27.2. Intel hardware and macOS 26 runtime were untested. The light behavior was tested with a mock bulb over UDP and simulated Codex hook input.

## Build and run

Open `Codex WiZ Light.xcodeproj`, choose the **Codex WiZ Light** scheme and **My Mac**, and press **⌘R**. The app appears as a lightbulb in the menu bar.

To build a universal Release bundle and verify both executables:

```sh
xcodebuild -project 'Codex WiZ Light.xcodeproj' -scheme 'Codex WiZ Light' \
  -configuration Release -destination 'generic/platform=macOS' \
  -derivedDataPath .build/release build

app='.build/release/Build/Products/Release/Codex WiZ Light.app'
lipo -archs "$app/Contents/MacOS/Codex WiZ Light"
lipo -archs "$app/Contents/Helpers/codex-light-hook"
```

The project uses Xcode’s local signing by default. For a public macOS download that opens normally under Gatekeeper, use Developer ID signing and Apple notarization. [Apple distribution guidance](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## Connect Codex and select a bulb

1. Open **Codex WiZ Light** from Finder and click the lightbulb in the menu bar.
2. Click **Find lights** and allow local network access when macOS asks. Choose your bulb from the picker. If discovery misses it, choose **Enter IP address…** and use the bulb’s local IPv4 address from the WiZ app. The picker shows the friendly name if the bulb provides one, otherwise the MAC address or IP. **Identify light** briefly changes its brightness before restoring it.
3. Click **Connect to Codex**. In the Codex tab, open **Settings → Hooks** or choose **Review hooks** in the composer. Review and trust the entries that run `codex-light-hook` for `UserPromptSubmit`, `Stop`, and `Interrupt`.
4. Turn on **Status light** and send a prompt in a local Codex conversation. The popover confirms when it receives a hook event. [Codex hook documentation](https://learn.chatgpt.com/docs/hooks)

## Settings

Choose **Settings…** in the menu bar popover to open a separate window. Set the working color, peak brightness, and time for a full pulse. Set the finished color, brightness, and hold time separately. The default is blue at up to 33% brightness with a 7.8-second pulse, followed by green at 30% brightness for 30 seconds. **Restore Defaults** resets both groups. Settings are saved on this Mac.

## Troubleshooting

- **Bulb missing or unreachable.** Check its power and network, then check **System Settings → Privacy & Security → Local Network**. In the WiZ app, check **Settings → Security**. The app uses standard local UDP control. WiZ homes configured for **Only verified controls** require an integration that supports the home security key. [WiZ local communication security](https://faq.wizconnected.com/hc/en/7-wiz-v2/faq/548-secure-or-disable-local-network-communication/) · [Apple local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- **Waiting for the first hook event.** Check the three hooks are trusted and enabled. If they are missing in an already-open Codex conversation, reopen the client and try a new local conversation.
- **Blue persists after a Codex error.** Some errors leave a turn without a completion or interruption hook. The app keeps the turn active until it receives a terminal event. Turn off **Status light** to restore the bulb, or quit and reopen the app to clear stale activity.
- **VS Code.** The Codex extension in a local VS Code window can run the same trusted user hooks as the desktop app. The VS Code extension host and the desktop app must use the same local Codex home for shared setup. Use **Review hooks** in the VS Code composer when it appears. You can also review trust in Codex desktop or with the Codex CLI’s `/hooks` command for that home. Reload the VS Code window after setup if its app-server is still using old configuration. A remote VS Code extension host cannot reach the Mac’s local Unix socket. Test in a local window when troubleshooting.

## Data and uninstall

The hook helper reads Codex’s hook input and forwards only the event type, session ID, and turn ID over a private per-user Unix socket. Prompts, replies, and transcript paths stay out of the forwarded payload. The app stores your bulb selection, settings, and any pending restoration state in local macOS preferences and sends bulb commands on the local network.

Setup adds three entries to `~/.codex/hooks.json` or to `hooks.json` under `CODEX_HOME` if set in the app’s launch environment. Any local Codex client sharing that configuration can trigger the light. The installed helper keeps its original location so existing hook commands and approvals continue to work after upgrading from Codex Light.

Click **Disconnect from Codex** to remove this app’s hook entries and helper while preserving unrelated configuration. Quit **Codex WiZ Light**, then move the app to the Trash.

## Tests

Quit any running copy to free the hook socket, then use **⌘U** in Xcode or run:

```sh
xcodebuild -project 'Codex WiZ Light.xcodeproj' -scheme 'Codex WiZ Light' \
  -destination 'platform=macOS' -parallel-testing-enabled NO \
  -derivedDataPath .build/test test
```

## Publish a release

Keep build outputs out of Git. The suggested repository name is `codex-wiz-light`. With the GitHub CLI installed and authenticated, run these commands from this folder for the first public source release:

```sh
git init -b main
git add .gitignore README.md LICENSE 'Codex WiZ Light.xcodeproj' Sources Tests
git diff --cached --check
git commit -m 'Prepare Codex WiZ Light for its first release'
gh repo create codex-wiz-light --public --source=. --remote=origin --push
git tag -a v1.0.0 -m 'Codex WiZ Light v1.0.0'
git push origin v1.0.0
gh release create v1.0.0 --verify-tag --title 'Codex WiZ Light v1.0.0' --generate-notes --draft
```

Review the draft before running `gh release edit v1.0.0 --draft=false`. To include a public binary, use a Developer ID Application identity and an existing `notarytool` keychain profile. Replace the two shell variable values below and run this before publishing the draft:

```sh
signing_identity='Developer ID Application: YOUR IDENTITY'
notary_profile='YOUR_NOTARYTOOL_PROFILE'
app='dist/Codex WiZ Light.app'
zip='dist/Codex-WiZ-Light-v1.0.0-macOS-universal-notarized.zip'

codesign --force --sign "$signing_identity" --options runtime --timestamp "$app/Contents/Helpers/codex-light-hook"
codesign --force --sign "$signing_identity" --options runtime --timestamp "$app"
codesign --verify --deep --strict "$app"

notary_dir=$(mktemp -d)
ditto -c -k --keepParent "$app" "$notary_dir/submission.zip"
xcrun notarytool submit "$notary_dir/submission.zip" --keychain-profile "$notary_profile" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"

ditto -c -k --keepParent "$app" "$zip"
gh release upload v1.0.0 "$zip"
```

## License

[Beer-Ware](LICENSE). Retain the notice when redistributing. The beer is optional, including for commercial use.

WiZ protocol reference and implementation notes are available in the [WiZ local control repository](https://gitlab.com/wizlighting/wiz-local-control).
