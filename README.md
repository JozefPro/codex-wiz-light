# Codex WiZ Light

Codex WiZ Light is a native macOS menu bar app that turns a WiZ color bulb into a status indicator for local Codex conversations.

- **Pulsing blue** while Codex is working. The working effect stays active until the last turn ends. The app retries missed bulb replies while the turn remains active.
- **Fast blue on/off flashes** at 100% peak brightness by default. A selectable question keeps flashing until you answer. The working light then stays steady for the responding turn. An approval request gives three flashes.
- **Steady green** for 30 seconds after the last active turn finishes. A new prompt during the glow restarts the working effect and keeps the original bulb state for restoration.
- **Restored light** after the glow, after cancelling the last active turn, or when you turn the feature off or quit. An interruption that ends the last turn restores the bulb without a green signal. When you switch bulbs, the app restores the first before applying an active effect to the new one. It restores power, brightness, and the reported color, temperature, or scene as supported by the bulb. If the bulb is unreachable, the app saves the original state and retries, including on the next launch.

## Requirements

- **macOS 26.0 or later** on an Apple silicon or supported Intel Mac.
- **Xcode 26 or later** to build from source. Use Xcode 26 on Intel.
- A WiZ color bulb reachable over your local network, with standard WiZ local communication enabled.
- A local Codex client with lifecycle hooks, such as the Codex tab in the ChatGPT desktop app.

The universal Release build contains `arm64` and `x86_64` for both executables. The menu bar app and automated tests were checked on Apple silicon running macOS 27.0.1, using Xcode 27.2. The tests exercise simulated Codex events through the local socket and a mock bulb over UDP. A local model fixture also drove both installed Codex app-server binaries, and the connected WiZ bulb acknowledged the flash burst for a desktop-runtime shell approval and a VS Code-runtime structured question.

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
2. Open **Settings…** and go to **WiZ light**. Click **Find lights**, allow local network access when macOS asks, and choose a light. **Identify light** briefly changes the selected light’s brightness. Expand **Advanced** to see network details or use **Enter IP address…** with the bulb’s local IPv4 address from the WiZ app.
3. In **Codex connection**, click **Connect to Codex**. Choose **Review hooks** in the desktop or VS Code composer, or open **Settings → Hooks** in Codex desktop. Review and trust the entries that run `codex-light-hook`. Upgrades add a `PreToolUse` entry for `request_user_input_async` and a `PostToolUse` entry for blocking-question answers. Start a fresh local Codex chat after trusting the new entries.
4. Turn on **Status Light** and send a prompt in a fresh local Codex conversation. **Codex connection** in Settings shows when the app has received an event. [Codex hook documentation](https://learn.chatgpt.com/docs/hooks)

## Settings

Choose **Settings…** in the menu bar popover to open a separate window. Customize the working and finished effects. The default working pulse is blue at up to 33% brightness with a 7.8-second period, and the default finished glow is green at 30% brightness for 30 seconds.

Under **Needs Input**, change the flash color and peak brightness or turn the alerts off. Approval alerts use `PermissionRequest` and leave the decision to Codex’s normal approval flow. The approval decision is delivered to the client’s App Server connection, so the hook-based approval alert plays a short burst. [Codex App Server approvals](https://learn.chatgpt.com/docs/app-server#approvals)

Selectable questions use `PreToolUse` for both question tools. A matching `PostToolUse` event ends the blocking `request_user_input` alert. A subsequent submission in the same conversation ends an asynchronous `request_user_input_async` alert, including an answer within the original turn. An asynchronous question can remain visible after its original turn ends, so its alert can continue until input arrives. Cancelling its turn or turning off **Status Light** ends the alert. [Codex tool hook documentation](https://learn.chatgpt.com/docs/hooks)

Use **Try** beside **Working**, **Finished**, or **Needs Input** to preview one full pulse, the configured finish hold, or three cycles of the input flash. Previews work with Status Light off and independently of the Codex connection. **Stop Preview** restores the bulb, and a real turn can take over using the same original bulb snapshot.

**Restore Defaults** resets the three effects. Preferences are saved on this Mac, including your existing working and finished settings when you upgrade.

## ChatGPT Work on macOS

Fully local Work can use the same local command hooks as Codex when the desktop runtime loads them. Use the existing **Codex connection** setup and trust the WiZ Light commands in **ChatGPT desktop → Settings → Hooks**. An existing shared configuration needs just one set of hook entries. The **Local Work** row in WiZ Light Settings shows when this launch has received a Work-tagged hook. WiZ Light starts listening at launch and stops on quit. It makes no model or ChatGPT API calls and uses no ChatGPT credits. [Codex hook documentation](https://learn.chatgpt.com/docs/hooks)

| Work hook | Light behavior when delivered |
| --- | --- |
| `UserPromptSubmit` | Starts the working pulse. Codex and Work hook deliveries with the same session and turn IDs count as one turn. |
| `PermissionRequest` or `PreToolUse` for either built-in question tool | Flashes for a tracked turn. |
| `Interrupt` | Ends the tracked turn. The bulb restores when no other turn is active. |
| `Stop` | Ends the tracked turn and restores when idle. A pending asynchronous question can continue flashing. Work completion color requires a separate success signal. |

WiZ Light also clears tracked Work turns when ChatGPT desktop exits. Turns missed while WiZ Light is closed are skipped on relaunch. A lost terminal notification while the desktop app stays open has no recovery signal. In that case, turning **Status Light** off restores the bulb.

On desktop version **26.1120.50957**, the hooks delivered live Codex events, but none reached WiZ Light during a user-run fully local Work test. Work’s use of the same installed hook configuration is unconfirmed on that build. The Work paths above were exercised with fixtures. The running desktop session exposed no documented external App Server attachment. The local desktop completion notices carried IDs but lacked an outcome, and the logs lacked matching turn-level start, cancel, and input markers. [App Server protocol](https://learn.chatgpt.com/docs/app-server)

Cloud-orchestrated Work, including Work Cloud using tools on this Mac, does not run user command hooks. Its documented hook route uses workspace-managed MCP callbacks on the cloud coordinator, so WiZ Light does not observe it. [Work admin FAQ](https://learn.chatgpt.com/docs/enterprise/work-admin-faq)

## Troubleshooting

- **Bulb missing or unreachable.** Check its power and network, then check **System Settings → Privacy & Security → Local Network**. In the WiZ app, check **Settings → Security**. The app uses standard local UDP control. WiZ homes configured for **Only verified controls** require an integration that supports the home security key. [WiZ local communication security](https://faq.wizconnected.com/hc/en/7-wiz-v2/faq/548-secure-or-disable-local-network-communication/) · [Apple local network privacy](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)
- **Waiting for an event.** In Codex, check that the hooks are trusted and enabled. If newly added hooks are missing in an already-open conversation, reopen the client and try a new local conversation. Approval alerts require an approval covered by `PermissionRequest`, such as a shell escalation.
- **Blue persists after a Codex error.** Some errors leave a turn without a completion or interruption hook. The app keeps the turn active until it receives a terminal event. Turn off **Status Light** to restore the bulb, or quit and reopen the app to clear stale activity.
- **VS Code.** The Codex extension in a local VS Code window can run the same trusted user hooks as the desktop app. The VS Code extension host and the desktop app must use the same local Codex home for shared setup. Use **Review hooks** in the VS Code composer when it appears. You can also review trust in Codex desktop or with the Codex CLI’s `/hooks` command for that home. Reload the VS Code window after setup if its app-server is still using old configuration. A remote VS Code extension host cannot reach the Mac’s local Unix socket. Test in a local window when troubleshooting.
- **Selectable answers appear without a flash.** Check that the added `^request_user_input_async$` hook is trusted and start a fresh local chat. VS Code can keep an already-open chat’s old hook configuration. The original matcher skipped the asynchronous tool in a live reproduction. A fresh chat delivered the question through the helper, socket, and controller to the physical bulb. The live answer stopped the flash. A separate live shell test verified `PermissionRequest` and the short approval burst.

## Data and uninstall

The hook helper forwards event types and correlation IDs over a private per-user Unix socket. It tags Work events and distinguishes asynchronous questions. It uses Codex’s tool-use ID for questions and generates a local ID for each submission. The approval hook supplies no request ID, so the helper hashes the tool name and arguments with the turn identifiers. Identical approval payloads within one turn are treated as the same request. Prompts, replies, transcript paths, and raw tool arguments stay out of the forwarded payload. The app stores your bulb selection, settings, and any pending restoration state in local macOS preferences and sends bulb commands on the local network. [Codex permission hook schema](https://github.com/openai/codex/blob/main/codex-rs/hooks/schema/generated/permission-request.command.input.schema.json)

Setup adds entries to `~/.codex/hooks.json` or to `hooks.json` under `CODEX_HOME` if set in the app’s launch environment. Any local Codex client sharing that configuration can trigger the light. The installed helper keeps its original location so existing hook commands and trust settings carry over when you upgrade.

In Settings under **Codex connection**, click **Disconnect from Codex** to remove this app’s hook entries and helper while preserving unrelated configuration. Quit **Codex WiZ Light**, then move the app to the Trash.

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
