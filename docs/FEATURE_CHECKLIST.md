# Native feature acceptance checklist

This is a review checklist, not a list of shipped promises. Research date: 2026-12-10. Baseline findings come from [AgentRunner](<../Harness/Core/AgentRunner.swift>), [WorkspaceService](<../Harness/Core/WorkspaceService.swift>), [ProviderClient](<../Harness/Core/ProviderClient.swift>), [AppStore](<../Harness/AppStore.swift>), [RootView](<../Harness/UI/RootView.swift>) and [WorkspaceView](<../Harness/UI/WorkspaceView.swift>). Parallel work may change these files after inspection. A new source file is not sufficient evidence to tick an integration gate.

OpenCode references and intentional iOS differences are documented in [OpenCode parity research](<OPENCODE_PARITY.md>). OpenCode V2 is the reference, not its older V1 documentation. Items below marked complete were observed in baseline source only; they do not claim a fresh device test.

## Existing baseline

- [x] Native provider settings cover OpenAI Chat Completions, Responses, Anthropic and Ollama.
- [x] Responses accepts buffered SSE and replays opaque output for stateless continuation; incomplete streamed calls are rejected.
- [x] Model tools list/read/search/write workspace text, return bounded results and expose tool activity.
- [x] Workspace file operations reject path escapes/symlinks and atomically replace UTF-8 text.
- [x] Ask requests approval for model writes; Agent allows workspace writes.
- [x] Conversation/message/event persistence, cancellation and failed-unanswered-message Retry exist.
- [x] File picker imports copies; text editor exports through sharing.
- [x] GitHub REST browsing/import and reviewed feature-branch/PR publication exist.
- [x] API keys/GitHub token use Keychain rather than provider/conversation JSON.

## File tools and mutation integrity

Reference: [OpenCode tools](https://opencode.ai/docs/tools/).

- [ ] Path glob supports a documented subset, bounded traversal/result count, hidden-file behavior and cancellation.
- [ ] Content search distinguishes literal/regex, accepts include/path filters, reports malformed regex, truncation and skipped files.
- [ ] Read tools document whether offsets count characters or lines; numbered line paging handles Unicode and long lines correctly.
- [ ] Exact edit fails when old text is absent or ambiguous; explicit replace-all is required for multiple matches.
- [ ] Mutation detects a stale revision/read instead of silently overwriting intervening edits.
- [ ] Every mutation tool uses the same confinement, permission, change-record and refresh paths as write.
- [ ] Rename/delete/patch, if included, preserve before/after metadata and handle missing files/conflicting destinations safely.
- [ ] Multi-file patch validation finishes before the first mutation; partial-failure semantics are explicit.
- [ ] Approval preview shows the concrete affected path and bounded diff, rather than unbounded JSON alone.

## Skills and project instructions

References: [Skills](https://opencode.ai/docs/skills/), [Instructions](https://opencode.ai/docs/instructions/).

- [ ] Workspace skills have a bounded catalog with ID, description and exact source path; malformed metadata has an actionable result.
- [ ] Discovery paths, maximum depth/bytes/count and duplicate-ID precedence are documented.
- [ ] Root/nested project guidance uses explicit scope and order, with deduplication and source labels.
- [ ] Catalog summaries are advertised before full bodies; a skill loader accepts exact known IDs and reads supporting resources lazily.
- [ ] Tool output/attachments remain data; imported instructions never bypass app policy or a user's rejection.
- [ ] Executable skill scripts are never advertised as locally runnable; remote verification is clearly identified.
- [ ] Repeated discovery, source changes and compaction do not silently duplicate or discard effective instructions.

## Chat commands

Reference: [Commands](https://opencode.ai/docs/commands/). New [command module](<../Harness/Core/ChatCommands.swift>) requires integration verification.

- [ ] Slash suggestions and help match real local command handlers; unknown commands explain available options.
- [ ] Commands execute locally before sending provider text, with arguments validated and dangerous session actions confirmed appropriately.
- [ ] Workspace Markdown templates are bounded and distinct from built-ins.
- [ ] `$ARGUMENTS`, quoted positional arguments, missing positions and literal dollar text behave as documented.
- [ ] Either implement OpenCode's highest-position-consumes-tail and no-placeholder-argument fallback, or state the deliberate subset.
- [ ] Expanded prompt and selected model/agent are visible; unsupported frontmatter is not represented as working.
- [ ] Composer attachments survive command expansion; template `@path` does not silently read arbitrary files.
- [ ] Shell interpolation is rejected or explicitly inert; no command substitution or script execution occurs.
- [ ] `/compact`, `/models`, `/effort`, `/tools`, `/skills`, `/agents`, `/status` and `/stop` describe actual app behavior.

## Context, usage and compaction

Reference: [Compaction](https://opencode.ai/docs/compaction/). New [context module](<../Harness/Core/ContextManager.swift>) and [usage module](<../Harness/Core/Usage.swift>) require integration verification.

- [ ] UI separates estimated context from provider-reported usage and user-configured cost estimates.
- [ ] Context thresholds are configurable, migrated safely and bounded; unknown model windows are not presented as known facts.
- [ ] Request budgeting accounts for system instructions, tool schemas, pending prompt, attachments and output reserve, or clearly states exclusions.
- [ ] Manual compaction operates at a safe boundary, keeps recent user turns and complete assistant/tool groups, and preserves objectives/corrections/outcomes/remaining work.
- [ ] Full original transcript persists separately from compacted model history and summary metadata.
- [ ] Empty/failed/cancelled summaries leave original active history intact.
- [ ] Automatic compaction cannot run repeatedly without progress or retry mutations accidentally.
- [ ] Context-overflow recovery, if included, recognizes an actual context error and retries at most once; generic HTTP 400 does not trigger it blindly.
- [ ] Checkpoint use after restart/model change is explicit; provider-specific encrypted items are not treated as portable across endpoints/models.
- [ ] Usage includes parent, compaction and child calls once each; absent usage remains unknown rather than zero spend.
- [ ] Cached/reasoning counts are subsets, not added again to total tokens or cost; configured price units/currency are visible.
- [ ] No guaranteed background compaction claim; additional requests and iOS execution limits are clear.

## Agents, questions and task progress

References: [Agents](https://opencode.ai/docs/agents/), [Permissions](https://opencode.ai/docs/permissions/), [Interaction tools](https://opencode.ai/docs/tools/#interaction). New [child coordinator](<../Harness/Core/SubagentCoordinator.swift>) requires integration verification.

- [ ] Read-only Plan/Explore is enforced in tool exposure and execution; it is distinct from Ask-with-write-approval.
- [ ] Prompt, tool catalog, UI mode description and actual permissions agree.
- [ ] Child sessions use fresh context and bounded read-only tools; no nested delegation or arbitrary writes unless explicitly implemented.
- [ ] Child concurrency, total runs and model-step limits are visible and enforced before reserving work.
- [ ] Parent Stop cancels children; every child failure/cancellation is surfaced accurately.
- [ ] Parent gathers required child outcomes before finalization and avoids duplicate follow-ups to running workers.
- [ ] Result identifiers, usage and durable summaries have a defined lifetime; app suspension/termination behavior is explicit.
- [ ] Structured questions support choices/free text/cancel and resume exactly one pending call; dismissal is not approval.
- [ ] A persisted task list has clear pending/in-progress/completed states and does not claim to schedule work.

## Attachments and native composer

Reference: [Attachments](https://opencode.ai/docs/attachments/). New [attachment module](<../Harness/Core/Attachments.swift>) requires integration verification.

- [ ] Picker/paste imports user-selected content only; preview/remove controls appear before Send.
- [ ] Attachment-only prompts are allowed and text+image ordering remains stable.
- [ ] Bytes/type/signature/dimensions are validated; aggregate item/decoded/encoded payload limits are enforced before upload.
- [ ] JPEG/PNG/GIF/WebP and UTF-8 support match each protocol adapter and selected model capabilities.
- [ ] Unsupported formats and text-only model errors are explicit; filename changes never imply conversion.
- [ ] Image normalization uses actual native decoding with bounded dimensions; corrupt/decompression-heavy inputs fail safely.
- [ ] Persisted media survives relaunch and retries, but deletion/cache cleanup and total storage bounds are defined.
- [ ] Transcript previews use thumbnails/metadata instead of rendering unbounded Base64.
- [ ] Compaction retains selected recent media or a documented description without claiming that omitted pixels are still model-visible.
- [ ] PDF/OCR/audio/video remain separate capabilities until ingestion and provider support are implemented and verified.

## Additional feasible functions

- [ ] Session search/rename/export, explicit conversation fork and draft persistence.
- [ ] True project/workspace isolation: unique root per project, changes and publication destination scoped together.
- [ ] Versioned local change journal with conflict-checked undo/redo, including files created by a run.
- [ ] Context inspector listing effective instruction/skill/attachment sources and summary checkpoints.
- [ ] Safe provider connection probe plus redacted diagnostic export.
- [ ] Bounded HTTP(S) text fetch with final source URL, timeout/type/size rules and cancellation.
- [ ] Optional configured web-search backend; do not equate URL fetch with search.
- [ ] GitHub Actions status/log/artifact browsing for an exact commit; remote verification evidence is labelled correctly.

## Explicit product boundaries

- [x] Do not promise an arbitrary native shell, command substitution, package installation, local compiler/test runner, LSP server, process supervisor, container or daemon.
- [x] Do not call GitHub REST import/publication a local Git clone, checkout or worktree.
- [x] Do not promise that a Swift Task keeps running after app suspension, screen lock or termination.
- [x] Do not claim OpenCode identity, authorization or runtime behavior from a User-Agent header.
- [x] Do not copy desktop browser/process features into the tool catalog without a real supported backend.
- [ ] UI strings, README and tool descriptions all preserve these boundaries after integration.

## Integration release gate

- [ ] Read the combined diff and reconcile this checklist against the final app, not intermediate contributor modules.
- [ ] Add targeted checks for tool protocols, stale edits, policy enforcement, command parsing, context boundaries and payload formats.
- [ ] Decode pre-extension saved state and verify defaults; reject malformed new persisted values safely.
- [ ] Run core tests and simulator/device compilation on a supported Mac or macOS CI; report them as remote checks when performed remotely.
- [ ] Exercise native picker, keyboard/composer, approvals, Stop, retry, relaunch and compact UI on a device/simulator; compilation alone is not UX verification.
- [ ] Update feature status only after the actual integration and its evidence are available.
