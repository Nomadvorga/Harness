# Harness

Harness is a native SwiftUI workspace assistant for iPhone and iPad running **iOS 26 or later**. Bring a model endpoint and credentials, chat with the model, inspect its tool activity, edit files in an isolated workspace, and review changes before publishing them to GitHub. The repository is [Nomadvorga/Harness](https://github.com/Nomadvorga/Harness).

The native app uses Apple frameworks and a local Swift package. Optional command execution uses the included [trusted-host runtime](runtime/README.md) on a separately configured computer/server with Python 3; Bash and Node require their host interpreters. XcodeGen is a development tool only. Sources are written in Swift 5 language mode using the Swift compiler bundled with Xcode 26 or newer.

## Using the app

1. Open Settings, choose a provider protocol, and enter its base URL, model identifier, and API key when required. Supported protocols are OpenAI Chat Completions, OpenAI Responses, Anthropic Messages, and Ollama. A compatible endpoint must actually implement the selected protocol and tool calls; model-list support varies by server. Set the provider's HTTP **User-Agent** preset in Settings; supported presets include DeepSeek Harness, OpenCode, Codex CLI, Claude Code, and a custom value. Presets are short client identifiers; use Custom if a server expects a specific vendor/version string.
2. For a gateway backed by a Codex/Responses service, choose **Responses API** and enable **Streaming response** in the provider editor. Responses uses streaming by default, including for previously saved providers; Chat Completions keeps JSON by default and can also enable streaming. Harness buffers the stream and displays the completed answer; interrupted streams never execute partial tool calls. Responses instructions and encrypted reasoning items are retained in the format needed to continue tool turns with `store=false`. Select **Server default** for reasoning effort when the gateway rejects an explicit effort value. HTTP failures show the protocol, model, streaming setting, request ID, and error details supplied by the server. A generic `Upstream request failed` alone does not identify the rejected field; check these settings against your gateway's documentation. **Retry** resends an unanswered message after an error without adding a duplicate to the conversation.
3. Start a conversation. Choose **Ask** or **Agent** in Settings → Agent. Ask prompts before model-requested writes, transfers, commands and GitHub mutations. Agent permits these actions within the task you give it. Reads and searches work in both modes.
4. Use the workspace browser to import UTF-8 files, inspect and edit contents, and export a file through the system share interface. Imports are copies; exporting or sharing does not silently edit the source file in Files.
5. Connect GitHub with a PAT in Settings. The agent can browse repositories, read files and refs, create branches/PRs, and commit native workspace files to the branch you request, **including main**. `github_commit` requires the observed `expected_head_sha`, writes one tree/commit, and advances the ref with `force: false`. It rejects stale heads and never force-pushes. The existing reviewed branch-and-PR publish screen remains available.
6. For shell, Python and Node, start the included [runtime server](runtime/README.md) on your host, expose it through HTTPS, then enter its URL and separate access token in **Settings → Command runtime**. Tools appear after a successful capabilities request. The token stays in Keychain. No runtime server is provisioned automatically.
7. Native and runtime workspaces are separate. Ask the agent to `runtime_push_file` before executing a local text file and `runtime_pull_file` before committing a host edit with GitHub tools. Transfers explicitly overwrite the same relative path and allow at most 24,000 characters; binary transfer is not included. Runtime write parents must already exist; create directories with a host command when necessary.

## Credentials, data, and iOS permissions

API keys and the GitHub token remain stored on the device in the app's **Keychain**, using device-only accessibility. They are not written into provider configuration, conversation JSON, this repository, or CI secrets. Provider keys are sent directly to the endpoint you configure to authenticate requests; the GitHub token is sent to GitHub. The selected User-Agent value is sent as an HTTP header to that provider for chat and model-list requests. It is only a client-identification string: it does not launch or impersonate the selected CLI application, and it does not change the API protocol or model provider. There is no Harness relay server. A custom endpoint receives the key configured for it, so verify the URL before saving credentials.

Prompts, relevant conversation history, and file contents returned by model tools can leave the device as part of requests to your configured model server. That provider's retention, training, and billing policies apply. Conversations and workspace files are stored locally in the app container and may be included in normal device backups; device-only Keychain items do not migrate through those backups. Do not put unrelated credentials into workspace files or prompts.

The iOS sandbox confines the app to its own container and files you explicitly select through Apple's picker. Model tools operate only inside the app's workspace and reject traversal and symbolic-link escapes. There is no unrestricted disk access. File import uses the picker-provided security scope. PhotosPicker grants access to the images you select. Camera capture requests camera permission when opened. The app does not request contacts, microphone, calendar, or blanket photo-library access.

A model server on your LAN can trigger Apple's **Local Network** permission prompt. Enable it in iOS Settings for Harness if you want to connect to that server. The build allows local-network HTTP destinations under Apple's App Transport Security rules; HTTPS is recommended. Use a resolvable local hostname such as `model.local`, and ensure the server listens on the LAN interface and the firewall permits it. `localhost` on an iPhone refers to the iPhone, not your Mac. Arbitrary public HTTP endpoints are not enabled; IP-literal and custom endpoint transport behavior is subject to iOS security policy.

## GitHub token permissions

Prefer a **fine-grained personal access token**, limited to the repositories you intend to use and given a short expiry. Start with these repository permissions:

| Action | Minimum permission |
| --- | --- |
| Identify the account and access repository metadata | Metadata: read (automatically included) |
| Browse and import repository files | Contents: read |
| Create branches and commits for publication | Contents: read and write |
| Open a pull request | Pull requests: read and write |

Reading or editing Actions workflow files can additionally require **Workflows** permission; grant it only when that is an intended task. Organization policy may require token approval or SSO authorization. The app can only list repositories accessible to the token. It does not need account administration, organization administration, email-address access, or repository deletion permissions.

Classic tokens are broader: `public_repo` is sufficient for publication to public repositories; accessing or publishing private repositories generally requires `repo`. Prefer a fine-grained token instead. Revoke a token on GitHub if the device or credential is compromised; disconnecting the app removes its local copy.

## Capabilities and limits

The composer’s left **+** opens photos, camera and file attachments, tools, skills, subagents, commands, usage and context panels. Attach up to eight images or UTF-8 files, at most 8 MiB per item. Photos are normalized to JPEG with a longest edge of 1,600 pixels. PDF, audio and video ingestion are not included. Vision support depends on the selected model. Attachments are saved with conversations and sent to the configured provider.

Workspace tools include `list_files`, `read_file`, `write_file`, `search_files`, `edit_file`, `glob`, `grep`, `list_skills`, `skill`, `skill_resource`, `list_commands`, `read_command`, `todo_write`, `todo_read`, and `web_fetch`. Exact edits reject ambiguous or stale content. The built-in Skills library ships six **Harness adaptations** of Fish Pocket categories (`dsh-doc`, `goal-grill`, `ios-environment`, `mini-apps`, `office`, `office-tools`), each with a reference document, loaded through `skill_resource`. These are adapted instructions, not a copy of the Pocket engine, Office CLI, device APIs or mini-app compiler. Dependency notes explicitly distinguish native support, connected host software and unavailable integrations. Workspace skills in `.harness`, `.opencode`, `.agents` and `.claude` roots override built-in IDs. Custom Markdown commands load from `.harness/commands` and `.opencode/commands`; argument expansion is textual, with shell substitutions inert. The built-in command panel documents `/compact`, `/models`, `/effort`, `/autocompact`, `/context`, `/cost`, `/tools`, `/skills`, `/agents`, `/rename`, `/export` and the remaining session commands.

A connected runtime adds `bash`, `python`, `node`, `runtime_info`, `runtime_read_file`, `runtime_write_file`, `runtime_list_files`, `runtime_push_file` and `runtime_pull_file`. Commands return stdout/stderr, exit code, timeout and truncation flags. A connected GitHub account adds `github_user`, `github_repositories`, `github_list_files`, `github_read_file`, `github_read_ref`, `github_commit`, `github_create_branch` and `github_create_pull_request`. Credentials are injected by the app, never supplied in model tool arguments.

Subagent tools launch independent read-only explore, review or general workers with isolated histories. Each parent run permits three concurrent workers, nine total worker runs including follow-ups, and eight model steps per worker. Results, errors, usage and histories are visible in the subagent panel. Parent completion joins workers and supplies their results to the model before finalization. Stop cancels the parent and children and waits for cleanup.

The status strip separates estimated current context from provider-reported cumulative token usage. Configure the model’s context window, automatic compaction threshold and recent-message retention in Settings. Manual `/compact` also works with automatic compaction disabled. Summary requests cost tokens; successful summaries replace only model-request history while the full transcript remains stored. An indivisible turn that exceeds the bounded summary budget fails without replacing history. Cost is an estimate using user-entered USD rates per million input, output and cached-input tokens; absent rates or usage are unknown. Child and compaction usage are included once. Changing model clears configured prices and opaque model-specific Responses items.

Settings → Appearance selects system/light/dark, five backgrounds and five accents. File operations reject text over 8 MiB, model-visible reads are capped at 32,000 characters, and traversal/results are bounded. Parent runs default to 32 model steps, configurable from 1 to 64, with at most 32 tool calls per response. Provider rate limits, model context limits, network failures and API costs still apply.

The iOS app does not embed a terminal, Python, Node, git, a compiler or the Fish Pocket engine. Commands run on your **separately connected host**, with that runtime account's filesystem and network permissions; the executor is not an OS sandbox. Use a dedicated account/container and HTTPS. The app's GitHub PAT is not forwarded to the runtime. The host execution deadline is at most 120 seconds, with bounded output; client requests allow 135 seconds to receive timeout cleanup. **Stop cancels waiting, not an accepted remote command**: it may continue until its host deadline, and a network error can leave a write's outcome unknown. Inspect state before retrying side effects. There are no autonomous on-device daemons, scheduled runs, embedded Office renderer, Pocket Mini Apps gallery or device-control integration. Native subagents remain read-only. iOS may suspend the app in the background; keep it open for runs. GitHub branch rules and PAT permissions still govern publication. GitHub tools commit existing UTF-8 files (no deletions or binary files); the runtime text bridge is limited to small files. Office and PDF work requires actual host dependencies and a separate binary delivery path.

See [implementation and verification status](docs/NATIVE_UPDATE.md) for the integrated update and remaining device checks.

## Build and test on a Mac

Install **Xcode 26 or later**, its iOS platform support, and Homebrew. Choose the intended Xcode in Xcode Settings → Locations, or use `sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer`. Complete Xcode's first-launch setup and license acceptance on the Mac.

```bash
brew install xcodegen
swift test --parallel
bash scripts/build-ios.sh
```

[Package.swift](Package.swift) defines the local `HarnessCore` library in [Harness/Core](Harness/Core) and the `HarnessCoreTests` test target. It excludes SwiftUI and Keychain service code so domain, networking, and workspace behavior can be tested independently on macOS. [project.yml](project.yml) generates the **Harness** application target and scheme, links the local core package, and includes the app entrypoint, UI, and Keychain service. The SwiftUI `@main` entrypoint is [HarnessApp.swift](Harness/HarnessApp.swift).

The script uses the selected Xcode, generates the project, builds Release for a generic iOS Simulator, and archives Release for a generic iOS device with signing disabled. Results are written under `build/`. Generated Xcode projects and the generated Info.plist are ignored by git; change [project.yml](project.yml), then regenerate. To inspect or run in Simulator:

```bash
xcodegen generate --spec project.yml
open Harness.xcodeproj
```

## CI and downloadable artifacts

[The CI workflow](.github/workflows/ci.yml) runs on **macos-26** for pull requests, main-branch pushes, version tags, and manual workflow dispatch. It uses the runner's selected Xcode, installs XcodeGen with Homebrew, runs package tests, builds the simulator app, then archives an unsigned device app. No Apple account, signing certificate, provisioning profile, or model key is required. Checkout and artifact-upload actions are pinned to release commit SHAs, and the workflow token has only `contents: read`.

A successful run uploads `Harness-unsigned-ios-<commit>` with these files:

- `Harness-unsigned.xcarchive.zip`: the unsigned Xcode archive, including the device app.
- `Harness-unsigned.app.zip`: the unsigned device `.app` bundle.
- `Harness-unsigned.ipa`: the same app inside the standard `Payload` directory wrapper.

These device artifacts are **unsigned and cannot be installed directly on an iPhone or submitted to the App Store**. The simulator build verifies compilation; it is not the device artifact. Artifacts are retained for **14 days**, and build/test logs for **7 days**, subject to any shorter repository or organization retention policy. Failure logs upload when available. This workflow does not create GitHub Releases, publish a website, or upload to TestFlight.

## Manual device installation and signed release

Signing happens on a trusted Mac. Unzip artifacts for inspection; for an installable or distributable build, rebuild and sign from source with your own Apple development team. Do not treat renaming an unsigned zip to `.ipa` as signing.

1. Generate the Xcode project and open it. Select the Harness target, set a unique bundle identifier you control, and choose your Apple team under Signing & Capabilities. The development default is `app.harness.ios`. Put permanent non-secret build settings in [project.yml](project.yml) so regeneration preserves them. Keep private certificates and provisioning profiles outside the repository.
2. For personal device testing, select the connected iPhone/iPad and build/run from Xcode. Trust the developer and enable Developer Mode on the device when Apple requires it. A personal team has Apple's provisioning limits; TestFlight and App Store distribution require an appropriate Apple Developer Program membership.
3. For release, add the required production app icon, verify bundle identifier, version/build numbers, supported devices, and capabilities, and review [the privacy manifest](Harness/Resources/PrivacyInfo.xcprivacy), data handling, and App Store privacy answers against the final shipped app and your provider policies. The manifest is a source declaration, not a claim that prompts never leave the device.
4. Select a generic iOS device and use **Product → Archive** with signing enabled. In Organizer, use **Distribute App** and choose the distribution method appropriate to the installed provisioning profile. Xcode's signing checks and App Store validation must pass before upload or distribution.

For a command-line App Store Connect export, first make a signed archive (replace the example team and bundle identifier):

```bash
xcodegen generate --spec project.yml
xcodebuild -project Harness.xcodeproj -scheme Harness -configuration Release \
  -destination 'generic/platform=iOS' -archivePath build/Harness-signed.xcarchive \
  DEVELOPMENT_TEAM=ABCDE12345 PRODUCT_BUNDLE_IDENTIFIER=com.example.Harness \
  -allowProvisioningUpdates archive
```

Copy [the export-options example](scripts/ExportOptions.example.plist) to a local file, replace its team identifier, then export:

```bash
cp scripts/ExportOptions.example.plist build/ExportOptions.local.plist
# Edit build/ExportOptions.local.plist: replace REPLACE_WITH_YOUR_TEAM_ID.
xcodebuild -exportArchive -archivePath build/Harness-signed.xcarchive \
  -exportPath build/signed-export -exportOptionsPlist build/ExportOptions.local.plist \
  -allowProvisioningUpdates
```

The example selects `app-store-connect`; development, ad hoc, and enterprise distribution need the corresponding export method and eligible profiles. Keep signing material, App Store Connect API keys, and account credentials out of source control. This project deliberately has no automatic signed-release workflow.

## License

Harness is available under the [MIT License](LICENSE).
