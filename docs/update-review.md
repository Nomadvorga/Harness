# Integration review: Harness update

Audit date: 2026-12-10. This is a read-only review of a concurrently edited working tree, not a build certificate. Only this document was written by the audit agent. No native compile, tests, commits, profile changes, or code changes were performed.

## Second integration pass (10:33 Moscow)

This section supersedes initial working-tree observations below where noted. Source files were still being changed by their owners during review; validate against the final branch and CI result.

### Confirmed improvements

- AppStore now connects extra tools, executor dispatch, prepareHistory, usage callbacks, run-ID guards, captured provider rates, persisted compaction baseline, and child snapshots.
- AgentRunner now collects completed child reports through beforeFinish and requests another parent response before declaring success.
- Stop leaves the run busy until cancellation and child cleanup complete, avoiding immediate overlap with another run.
- ContextManager now splits large histories into bounded complete-turn chunks and reduces their summaries. This resolves the earlier whole-history 240k-byte cap issue; a single indivisible turn over the bound remains an explicit limitation.
- Tool schema estimates are now included through ContextManager.estimateTokens. The fixed runner system prompt and provider output reserve still need allowance.
- HarnessApp observes appearance preferences with AppStorage and passes a palette through the environment, preserving draft and navigation state.
- SubagentCoordinator now has both ID-based and Snapshot-based toolSnapshot overloads; an intermediate missing-overload compile issue was corrected during this review.
- ContextManager now invokes per-request onUsage before summary validation/cancellation. AppStore must use that callback and avoid counting the returned aggregate again, so failed later stages still retain already billed usage.

### Concrete remaining issues reported to integrator

1. At review time, AppStore.mode wrote harness.agentMode in didSet but init/load never restored it. An Ask preference therefore returned to Agent on app restart. Restore the saved raw value explicitly; this affects whether writes require approval.
2. ChatCommandCatalog accepts `/autocompact 0.8` and fractional percentages, but the AppStore handler used Int after stripping `%`, silently ignoring accepted decimal forms. Use the catalog's normalizer and an explicit integer rounding policy.
3. requestApproval installs a continuation without checking cancellation. Stop can run after the runner's cancellation check and before the MainActor approval callback, resulting in an approval arriving after Stop and stranding cleanup. Guard cancellation/run identity before installing the continuation; make cancellation and continuation registration serialize on MainActor.
4. Custom command dispatch returned true before asynchronous catalog refresh resolved the command or provider validation. That success can clear the composer's draft even if the command is unknown, send later fails, or the user switches conversations during discovery. Resolve synchronously from a loaded catalog or use an async result that clears only on actual admission. Capture the intended conversation and attachment draft if work is deferred.
5. activeConversationID was declared but not assigned or used. Deleting a running thread silently drops later persistence callbacks while its tool activity can continue. Disable deletion for the active thread or stop/join it before removal.
6. UI files were in progress: an intermediate nested TranscriptMessageView used appearance without declaring its own environment property, and ChatPanel had not yet landed. These are compile checklist items for the stable final sources, not assertions about a completed update.

### CI provenance verified

The following GitHub API tag refs returned HTTP 200 and exactly match the workflow pins:

- [actions/checkout v7.0.1 ref](https://api.github.com/repos/actions/checkout/git/ref/tags/v7.0.1): `3d3c42e5aac5ba805825da76410c181273ba90b1`.
- [actions/upload-artifact v7.0.2 ref](https://api.github.com/repos/actions/upload-artifact/git/ref/tags/v7.0.2): `cf430e030ddbb5b0abf93d22962f4752f3646cd9`.
- The [pinned checkout manifest](https://raw.githubusercontent.com/actions/checkout/3d3c42e5aac5ba805825da76410c181273ba90b1/action.yml) and [pinned upload manifest](https://raw.githubusercontent.com/actions/upload-artifact/cf430e030ddbb5b0abf93d22962f4752f3646cd9/action.yml) both specify Node 24. Workflow input names used here exist in those manifests.
- The official [macOS 26 arm64 runner image inventory](https://raw.githubusercontent.com/actions/runner-images/main/images/macos/macos-26-arm64-Readme.md), image `20261130.0538.1`, lists Xcode 26.6 as default and iOS 26.5 SDKs. No obvious SDK/runtime incompatibility was found. The actual job's xcodebuild output remains the evidence for the selected toolchain.
- `pull_request` triggers CI for a draft PR; feature-branch pushes alone do not match the workflow's main-only push filter. The draft PR is therefore the appropriate way to run this unchanged pipeline before merge.

## Initial integration gates (historical snapshot)

1. **Wire the real runner, then exercise the UI paths.** The inspected `AppStore.startRun` still passed unmodified visible history, `maxSteps: 16`, and only the original callbacks. New modules expose `extraTools`, `executeExtra`, `prepareHistory`, and `onUsage` on `AgentRunner.run`. Connect the extended executor and subagent coordinator to the exact tool list sent to the model; keep the menu catalog and actual runner catalog consistent. This snapshot is expected to be integration work in progress.
2. **Close the gap between compaction input bounds and its trigger.** `ContextManager.boundedTranscript` currently permits 240,000 UTF-8 bytes. The default 128,000 context window at 80% triggers at 102,400 estimated tokens. The estimator uses roughly three bytes per token, so a normal ASCII transcript can exceed the summary cap around 80,000 estimated tokens, well before the default trigger. An accepted large text attachment can exceed the summary cap immediately. Before claiming automatic recovery, address this mismatch with bounded staged summaries, an earlier size-aware trigger, or a clear recoverable limitation that does not repeatedly attempt an impossible summary. Original history must remain intact on failure.
3. **Scope callbacks to both run and conversation.** Stop followed immediately by another run must not allow the cancelled task to mark the new run stopped, dismiss its approval, overwrite status, or add stale usage to a different conversation. Capture provider, pricing, conversation ID, and run ID at start. Resolve approval continuations once; cancel and join children before finalizing the old run.
4. **Treat child completion as part of the parent's result contract.** Call `finishAll` on normal completion and `cancelAll` plus cleanup on stop/error. Joining children alone does not automatically make their results visible to the parent model. If a parent returns without waiting on a child, either deliver pending reports into a subsequent parent step or show their status/results explicitly in the UI. Never imply the final response incorporated unseen child results.
5. **Connect measured usage to persistent totals.** Sum every main-agent, child-agent, and compaction request using the provider rates captured for that request. Display unknown usage as unknown rather than zero. Keep current-context estimate separate from cumulative billed tokens. Preserve costs when switching models; do not reprice historical usage with the new rates.
6. **Verify draft handling and command execution together.** Successful send clears the draft; failed validation preserves text and attachments. Commands must not silently discard attachments. Slash-command parsing needs an actionable unknown-command response, argument hints, and protection against changing model/effort while a request is already running. `/compact` must operate with auto-compaction disabled as well.
7. **Preserve visible history separately from model history.** After a successful compaction, save its baseline and coverage index atomically for the target conversation. The next run must use baseline plus newly appended messages, not replay the original older transcript. Mid-run compaction must include already emitted assistant/tool messages and use a boundary with no outstanding calls. Save/load must retain the baseline and usage.
8. **Check actual attachment visibility at the provider.** A picker accepting an image does not prove a text-only model can see it. Test image/text wire payloads for all four supported protocols, attachment-only sends, count/size rejection, invalid data, denied camera permission, unavailable camera, removal before send, and app restart. Native UI should normalize photo orientation/dimensions before upload. Do not advertise PDF/audio support where no adapter exists.
9. **Regenerate and compile the app after core tests.** Swift package tests cover only `Harness/Core`. AppStore, UI, camera, PhotosPicker, Keychain, generated Info.plist, and SwiftUI generic type checking are outside that target. Require the existing simulator build and unsigned device archive to complete on a Mac before claiming the update builds.

## Official OpenCode facts verified against current docs

The documentation fetched on 2026-12-10 is **OpenCode V2**. Do not mix its schemas with V1 examples. All URLs below returned HTTP 200 during this review.

| Area | Verified behavior | Harness integration implication |
| --- | --- | --- |
| [Commands](https://opencode.ai/docs/commands/) | Global and project Markdown command directories; nested IDs; description/agent/model/subagent metadata; `$ARGUMENTS`; positional placeholders with the highest position consuming the remaining arguments; fallback appending arguments. Stored `@path` text does not expand into an attachment. | Current string-only template expansion is a useful native subset. Preserve composer attachments. Clearly document unsupported agent/model overrides and JSONC discovery rather than silently suggesting full compatibility. |
| [Command execution](https://opencode.ai/docs/commands/#shell) | OpenCode supports explicit shell-output interpolation and warns that those blocks execute outside normal tool permissions. | Harness has no shell runtime. Keep shell-looking template text inert and describe that limitation; never emulate it by executing arbitrary JavaScript or by pretending a command succeeded. |
| [Agents](https://opencode.ai/docs/agents/) | Primary/subagent/all modes; reusable Markdown or JSONC profiles; model and permission overrides. Children start with fresh context in separate sessions, run in background, and report to the parent. Default child nesting depth is one. | Independent model requests with isolated histories are real subagents. Current fixed read-only explore/review/general workers are a bounded subset, not general OpenCode agent-profile compatibility. |
| [Tools](https://opencode.ai/docs/tools/) | Files, shell, web, question, skill, subagent, Code Mode, session/worktree helpers, desktop browser, and MCP extensions are distinct capabilities with permissions. | Listing an unavailable tool is not implementation. Native iOS can implement workspace/file/network tools, but shell, LSP, arbitrary local MCP subprocesses, terminal, and desktop browser need an appropriate external runtime. |
| [Skills](https://opencode.ai/docs/skills/) | Skill discovery advertises ID/name/description; full instructions load only on explicit skill-tool use. Supporting paths resolve relative to the skill directory. V2 includes flat Markdown and nested SKILL.md forms, precedence, project/global compatibility roots, and HTTP catalogs. | Current single-level workspace roots and first-match loading are a deliberate subset. Return a base directory and complete/truncated indicator. Add a clear description catalog rather than injecting every skill body in every model request. |
| [Compaction](https://opencode.ai/docs/compaction/) | Original messages remain stored; summaries replace the request history. Manual requests work with auto disabled. Default recent tail is about 15,000 tokens; default buffer is 15% with at least 16k free. The usable input window is the input limit capped at context. Too-long requests get one compaction recovery attempt. | Preserve stored history and use safe request boundaries. Harness's 80%-full threshold and eight-message tail are different settings; label them accurately. Reserve space for tools/system prompt/output rather than treating message-only estimates as exact context use. |
| [Model controls](https://opencode.ai/docs/models/) | `/models` selects the session's model; provider and model availability matters. Reasoning variants are model-specific; unknown variants error. Provider, model, then variant settings merge in that order. | Do not promise every effort value works for every provider. Revalidate model capabilities and prevent opaque provider-specific response items from being replayed to an incompatible model or protocol. |
| [Attachments](https://opencode.ai/docs/attachments/) | Supported model-visible formats are UTF-8 text, directory listings, PNG/JPEG/GIF/WebP, and PDF when the model supports PDF. Unsupported media may be omitted. Size checks and image normalization do not guarantee model support. | Harness currently supports images and UTF-8 text, with stricter limits. State this scope explicitly. Image header checks validate format signatures, not full decodability or vision capability. |
| [Themes](https://opencode.ai/docs/themes/) | Light/dark/system are client settings. V2 CLI themes live in cli.json, not opencode.json; full themes include text/background/borders/diff/syntax/markdown tokens. | Native SwiftUI palettes are a native implementation. Apply the chosen scheme at the app root, observe preference changes, and ensure sheets/composer/code/error surfaces remain readable across all backgrounds. Do not claim CLI theme-file compatibility. |

## Build configuration and compile pitfalls

- `Package.swift` declares a local `HarnessCore` target at `Harness/Core`, a `HarnessCoreTests` target, Swift tools 5.9, Swift language version 5, macOS 13, and iOS 26. Swift language mode 5 does not mean an old compiler is sufficient: UI uses modern SDK APIs.
- `project.yml` generates an iOS 26 app, excludes `Core/**` from the app source group, and links the local HarnessCore package. New cross-module model initializers and methods consumed by UI must be public. A successful package test cannot catch missing imports or internal-only APIs referenced from AppStore/UI.
- The camera wrapper imports UIKit, AVFoundation, UniformTypeIdentifiers and is correctly outside the core package. Keep UIKit/PhotosUI dependencies out of portable `Harness/Core` files.
- `project.yml` now contains `NSCameraUsageDescription`; changing only a generated Info.plist would be lost on regeneration. Review the generated app's Info.plist on the Mac build. System PhotosPicker normally avoids blanket library permission; direct PhotoKit access has different requirements.
- `@MainActor` AppStore/UI state must be mutated through actor-isolated methods from `@Sendable` runner callbacks. Capture Sendable values in callbacks; Swift 6 compilers in Swift 5 mode can emit warnings for code that becomes an error under strict concurrency. Do not assume a core-only test run checks these closures.
- Theme helpers read UserDefaults statically. Ensure the app root observes the relevant `@AppStorage` values; reading a static property alone is not a change notification.
- Optional persisted model fields generally support legacy snapshots. Adding a new non-optional Codable property with a default initializer value does not, by itself, guarantee old snapshots decode. Use migration/default decoding and verify actual older fixtures.
- Responses `responsesOutput` contains opaque provider-specific reasoning. Preserve it for compatible stateless continuation, keep it out of Chat/Anthropic/Ollama payloads, and do not assume it is portable across model switches.
- `.github/workflows/ci.yml` uses macos-26, runs `swift test --parallel`, then the XcodeGen/script build. The selected Xcode version is shown, but not explicitly selected or asserted by the script. Confirm it supplies the iOS 26 SDK before attributing failures to source changes.
- `scripts/build-ios.sh` generates the project, builds Release for generic iOS Simulator, archives generic iOS with signing disabled, and packages unsigned artifacts. Those artifacts cannot be installed directly or submitted to the App Store; packaging an IPA is not signing.
- Existing tests use per-host URLProtocol fixtures and temporary directories. Preserve their isolation with parallel tests. No external provider keys should be required for deterministic tests.

## Existing test evidence inspected

These are source-level observations, not executed results.

- Streaming tests cover Responses streaming defaults/instructions, retained encrypted reasoning, Chat tool-argument fragments, multiline SSE, incomplete streams, gateway failures, and secret redaction.
- Context tests cover policy migration/clamping, exact threshold crossing, complete user/tool turn boundaries, unmatched tool calls, one tool-free summary request, original-history preservation on failures, attachment reference preservation, and oversized transcript rejection.
- Subagent tests cover isolated read-only history, usage/events, forbidden writes, continuation with private history, three-worker concurrency, nine-run cap including follow-ups, eight-step cap, cancellation, cleanup joining, and argument validation.
- Attachment, command, usage, extended-tool, provider, workspace, and GitHub test files are present in the same test target. Integration should add tests only for real uncovered behavior, particularly stale-run callbacks and compaction/run persistence. Do not replace meaningful checks with tests that merely mirror UI strings.

## Honest release checklist

- [ ] New AppStore runner hooks are connected and the visible catalog matches the sent schemas.
- [ ] Stop/restart, conversation switching, pending approvals, and child cleanup are scoped to the correct run.
- [ ] Main/child/compaction usage increments persist and display unknown versus estimated versus reported values correctly.
- [ ] Automatic compaction can process a transcript at the selected trigger; manual compaction works with auto disabled; failed compaction preserves history and avoids a request loop.
- [ ] New run after compaction and app restart uses the saved baseline plus the exact retained tail.
- [ ] All command suggestions invoke working handlers; custom templates preserve attachments; unsupported metadata is disclosed.
- [ ] Camera/files/photos produce supported payloads, picker cancellation is harmless, and oversized inputs retain an editable draft.
- [ ] HTTP User-Agent remains editable in provider settings and absent from the composer; the removed Ask control has an intentional replacement mode policy/settings entry.
- [ ] System/light/dark plus every background and accent are checked for contrast, sheets, Dynamic Type, keyboard, and iPad layout.
- [ ] Full core tests, simulator build, and unsigned device archive pass on a compatible Mac toolchain; publish exact results without implying a local iOS compile.
- [ ] README and parity documentation distinguish implemented native functions from external-runtime features and future work.
