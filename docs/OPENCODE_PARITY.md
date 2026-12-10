# OpenCode patterns and native iOS parity

Research snapshot: 2026-12-10. This is an engineering comparison, not a claim that Harness embeds OpenCode. The current upstream documentation describes **OpenCode V2**; older V1 tutorials use different tool names, configuration fields, and compaction behavior. The sources below were fetched directly, including the raw documentation source for tools and commands. No upstream runtime implementation was audited.

## Sources

| ID | Source | Evidence used |
| --- | --- | --- |
| O1 | [Tools](https://opencode.ai/docs/tools/) · [raw documentation](https://raw.githubusercontent.com/anomalyco/opencode/dev/services/site/src/docs/content/tools.mdx) | Paged reads; glob; grep; exact-match edit; write/patch; questions; skills; children; host-only shell/browser/worktree capabilities. |
| O2 | [Skills](https://opencode.ai/docs/skills/) | Small advertised catalogs, exact-ID lazy loading, directory-based resources, precedence and explicit permissions. |
| O3 | [Compaction](https://opencode.ai/docs/compaction/) | Summary checkpoints plus recent context, configurable thresholds, retained original history, once-only context-overflow recovery. |
| O4 | [Commands](https://opencode.ai/docs/commands/) · [raw documentation](https://raw.githubusercontent.com/anomalyco/opencode/dev/services/site/src/docs/content/commands.mdx) | Markdown templates, argument expansion, command/agent/model selection, attachment preservation, shell interpolation warning. |
| O5 | [Agents](https://opencode.ai/docs/agents/) | Named prompt/model/permission profiles; primary and child modes; Build/Plan/General/Explore; bounded steps. |
| O6 | [Attachments](https://opencode.ai/docs/attachments/) | Separate content parts, line-scoped text, content sniffing, model capabilities, normalization and explicit limits. |
| O7 | [Instructions](https://opencode.ai/docs/instructions/) | Scoped project instructions, nested discovery, source tracking and deduplication. |
| O8 | [Permissions](https://opencode.ai/docs/permissions/) | Ordered allow/ask/deny rules, per-resource checks, enforcement independent of prompt text. |
| O9 | [Snapshots](https://opencode.ai/docs/snapshots/) | Step-attributed file changes, staged undo/redo, limits of rollback, preservation of durable history. |

These are moving documentation URLs, not a pinned runtime specification. Recheck them before claiming exact OpenCode compatibility. OpenCode brand names and a User-Agent string confer no runtime capability.

## Harness evidence and status convention

The inspected working tree is being extended by parallel contributors. **Baseline** means observed in the existing runner/store/UI before integration of those extensions; **module present** means source exists but wiring, migration, cancellation, tests, and UI still need integration review. A type or parser alone is not a shipped feature.

- [AgentRunner](<../Harness/Core/AgentRunner.swift>) supplies the native workspace model/tool loop, bounded steps, tool results and approval callbacks.
- [WorkspaceService](<../Harness/Core/WorkspaceService.swift>) anchors file access to workspace directory descriptors, rejects symbolic-link escapes, imports UTF-8 copies, and atomically replaces text files.
- [ProviderClient](<../Harness/Core/ProviderClient.swift>) adapts Chat Completions, Responses, Anthropic and Ollama; existing Responses support buffers SSE, rejects incomplete calls and replays opaque output items.
- [Models](<../Harness/Core/Models.swift>) holds persisted conversations, calls/results, provider configuration and extension hooks.
- [AppStore](<../Harness/AppStore.swift>), [RootView](<../Harness/UI/RootView.swift>) and [WorkspaceView](<../Harness/UI/WorkspaceView.swift>) connect run lifecycle, conversation persistence, file UI and GitHub publication.
- New [ContextManager](<../Harness/Core/ContextManager.swift>), [Usage](<../Harness/Core/Usage.swift>), [Attachments](<../Harness/Core/Attachments.swift>), [ChatCommands](<../Harness/Core/ChatCommands.swift>) and [SubagentCoordinator](<../Harness/Core/SubagentCoordinator.swift>) were present during research. Treat their end-to-end status as pending the lead's integration checks.

## Concrete patterns to adapt

### File tools: discover, read, make a focused change

OpenCode separates `glob` path discovery from `grep` content search, then provides numbered, paged reads and unique literal replacements [O1]. Its documented defaults are 100 glob paths, 100 matching grep lines, 2,000 text lines/50 KiB per read, and 2,000 characters per displayed line. Those defaults are references rather than mandatory Harness values.

Harness baseline offers immediate `list_files`, character-offset `read_file`, literal recursive `search_files`, and whole-file `write_file`. Reads expose 32,000 characters per page; workspace text is capped at 8 MiB. Search bounds depth, directories, files, bytes and results. These limits should remain visible in tool results.

High-value native additions are `glob_files`, filtered regex/literal `grep_files`, and `edit_file(path, old_text, new_text, replace_all)` with exact-one-match behavior by default. Use the same actor and no-follow path validation for every mutation. A read revision/hash makes stale-edit rejection explicit. Add rename/delete/patch only with change records and rollback support; validate all patch paths before changing anything. Do not advertise formatter, compiler or LSP diagnostics unless an actual supported backend exists.

### Skills: a catalog is cheaper than injecting everything

OpenCode advertises permitted skill IDs, names and descriptions, then `skill` loads the selected body and base directory [O2]. Resources remain lazy. Project and global sources have explicit precedence. Skills are instructions, not executable plugins and not authority to bypass permissions.

For Harness, discover a bounded workspace-only subset such as `.opencode/skills/<id>/SKILL.md`, optionally `.agents/skills` and `.claude/skills`. Do not scan outside the imported workspace or imply access to the user's real home directory. Record source paths and show duplicate-ID resolution. Limit catalog count, file bytes and discovery depth. Load only exact catalog IDs or explicitly named workspace skills, and treat scripts mentioned by skills as unavailable on-device. A skill can suggest a remote build but cannot create a local terminal.

### Instructions: explicit scope and provenance

OpenCode supports root/ancestor instructions and lazily discovered nested instructions [O7]. Harness should implement its own simpler, documented rule: workspace-root guidance first, then ancestor-to-target nested guidance, with source labels and deduplication. This is an adaptation, not OpenCode's exact ordering. Imported project instructions must not override the app's path confinement, user approvals, or attachment trust boundaries. Keep ordinary source files and tool results as data unless the user has selected them as instruction sources.

### Commands: reusable prompts with an honest subset

OpenCode command files are Markdown under `.opencode/commands`; nested paths form slash names [O4]. `$ARGUMENTS` is the full invocation argument string. Quotes group positional arguments, the highest-numbered placeholder takes the remaining arguments, and a template with no placeholders appends nonempty arguments after a blank line. Stored `@path` is ordinary text; composer attachments are separately retained. Command model overrides take precedence over agent defaults, then the current session model.

Harness can support local commands such as `/help`, `/models`, `/effort`, `/compact`, `/new`, `/status`, `/tools`, `/skills` and `/agents`, plus workspace prompt templates. Built-ins should stay recognizable and unknown commands should produce a local explanation. Show the expanded prompt before or with its durable user message. Define whether positional-tail and no-placeholder behavior match OpenCode; if not, document the subset.

**Do not evaluate OpenCode shell blocks.** Upstream `!` plus backtick blocks run at template expansion outside its normal tool approval flow [O4]. Harness should reject that syntax with an explanation or preserve it strictly as inert quoted text. Never silently imply that shell output was collected. Agent/model/frontmatter fields that Harness does not implement must be reported or documented as ignored.

### Compaction: keep the task and the exact recent work

OpenCode V2 summarizes the conversation and keeps approximately 15,000 recent tokens by default; buffer defaults to 15% with at least 16k free [O3]. It preserves original history in storage. Native provider checkpoints are deployment/model-specific; opaque checkpoints are not portable. A context-length rejection triggers at most one recovery compaction and retry.

Harness's new context module uses a message-count tail, extends boundaries to a complete user turn and keeps tool calls paired with results. That is a feasible first adaptation. A messages-only token estimate is a heuristic, not provider usage or an exact tokenizer; tool schemas, system text, attachments and future output reservations also consume context. Show estimated context separately from reported usage. Persist full transcript and checkpoint metadata separately from the active compacted projection; leave the original untouched if summarization fails. Perform compaction only between complete tool groups, cancel cleanly, and never retry a write just because a summary request failed.

Do not copy OpenCode's speculative background compaction initially: extra provider requests cost money and iOS may suspend them. Foreground manual/threshold compaction is a more predictable first implementation.

### Agents: profiles and bounded model tasks

OpenCode has primary `build` and `plan` profiles, and child `general` and `explore` profiles [O5]. Profiles combine prompts, model preferences and enforced permissions. Child sessions have fresh context, return durable identifiers, and can be continued. Its children are background **model sessions**, distinct from host shell processes.

Harness baseline Ask is an approval mode: it can write after permission. It is not a hard read-only Plan mode, despite an existing footer suggesting that. A true Plan/Explore policy must remove or deny mutations at execution time as well as in its tool catalog. New native child workers can use Swift concurrency with fresh histories, read-only tools, bounded concurrency/turns and parent cancellation. Clearly label that they run only while the app has execution time; no daemon, guaranteed lock-screen operation, process spawning or resume-after-termination promise. Preserve results before the parent finalizes, propagate failures as failures, and aggregate their actual usage without counting it twice.

### Attachments: selection is not proof of model support

OpenCode supports UTF-8, immediate directory listings, common raster images and PDFs when supported by the selected model [O6]. It validates bytes, distinguishes per-item from picker-total limits, and may resize images. Renaming a file does not convert it. Its documented image defaults are 2,000×2,000 and 5 MiB Base64, with 20 MiB source per item; these are not Harness's limits.

Harness baseline file import copies UTF-8 into the workspace; that does not attach an image to a prompt. The new attachment module separates text and image parts for each protocol and currently declares eight items and 8 MiB per item, with an additional Anthropic image limit. A native picker should show names, types, previews and removal before Send; support attachment-only messages; validate decoded image dimensions before allocating; and bound aggregate bytes. Use platform image processing for JPEG/PNG normalization if added. PDF extraction/OCR is a separate feature; neither PDF, audio nor video support should be advertised from an image/text data model. Persist media in a bounded file store rather than endlessly rewriting Base64 in the full conversation JSON.

## Feature map

| Area | Baseline / observed extension | Native adaptation and remaining gap | Source |
| --- | --- | --- | --- |
| Provider chat/tool loop | Baseline four protocols, selected model, buffered SSE, durable tool transcript | Preserve incomplete-stream rejection and provider-specific adapters | [O1](https://opencode.ai/docs/tools/) |
| Workspace discovery/read | Baseline listing, literal search, character paging | Glob/filter/regex and numbered line paging add precision | [O1](https://opencode.ai/docs/tools/) |
| Editing | Baseline whole-file atomic write and review record | Unique edit + revision checks; validated patch later | [O1](https://opencode.ai/docs/tools/) |
| Permissions/modes | Baseline Ask prompts for writes, Agent permits them | Hard read-only Plan/Explore, common mutation gateway; no prompt-only security | [O8](https://opencode.ai/docs/permissions/) |
| Skills/instructions | Baseline static system instruction; discovery is being extended | Bounded project catalogs, source labels, precedence, lazy load | [O2](https://opencode.ai/docs/skills/), [O7](https://opencode.ai/docs/instructions/) |
| Commands | New parser/templates module present | Store/UI dispatch, supported syntax list, attachment preservation, no execution blocks | [O4](https://opencode.ai/docs/commands/) |
| Context/usage | New context policy, compaction and usage modules present | Safe persistence and manual/automatic integration; honest estimates/costs | [O3](https://opencode.ai/docs/compaction/) |
| Child agents | New bounded read-only coordinator present | Parent lifecycle/cancellation, result collection, costs, session persistence | [O5](https://opencode.ai/docs/agents/) |
| Attachments | New image/text adapters and picker present | Validate integration across all protocols and model capability errors | [O6](https://opencode.ai/docs/attachments/) |
| Undo/redo | Baseline before/after records, no step rollback UI | Native revision journal and conflict-checked restore; not Git snapshots | [O9](https://opencode.ai/docs/snapshots/) |
| Web | No baseline fetch/search model tool | Bounded URLSession text fetch; provider-backed search only if configured | [O1](https://opencode.ai/docs/tools/) |
| Shell/LSP/processes | Not provided | Outside local product scope; remote service would be separate explicit integration | [O1](https://opencode.ai/docs/tools/) |
| Git worktrees | GitHub import/PR publication only | Do not call remote REST publication a local checkout/worktree | [O1](https://opencode.ai/docs/tools/), [O9](https://opencode.ai/docs/snapshots/) |

## Additional useful native functions

1. **Conflict-aware focused edits and restore.** Record file revision, original bytes, resulting bytes and run/message ID. Preview a unified diff, reject stale replacements, and restore only after matching the current revision. This improves real editing reliability more than adding tool names.
2. **Structured questions and task progress.** A SwiftUI choices sheet with free text, cancellation and a persisted tool response; a bounded todo list with pending/active/done states. Resume exactly one suspended tool continuation and never interpret dismissal as consent.
3. **Session hygiene.** Search/rename/export threads, fork conversation history explicitly, persist drafts, and give each project a real workspace root. A stored workspace UUID alone does not isolate files when the store still uses one shared root.
4. **Context inspector.** List included instruction/skill/attachment sources, estimated context, provider-reported input/output/cache counts, summary checkpoint and exclusions. Keep opaque reasoning encrypted; do not display it as human-readable chain of thought.
5. **Bounded web fetch.** HTTP(S) only, explicit timeout/size/type limits, final URL and attribution, cancellation, and untrusted-data wrappers. Fetching a URL is feasible; claiming browser automation or arbitrary web search without its backend is not.
6. **Remote verification evidence.** Read GitHub Actions status/logs/artifact metadata for a selected commit through GitHub's API, with permissions and links. Report 'remote CI passed' separately from 'tested on this device'. Triggering CI is a distinct authenticated external action, not an on-device test runner.
7. **Connection diagnostics.** A minimal provider probe showing endpoint/protocol/model/stream settings and safe error/request IDs, plus model input capabilities and user-configured prices. Never include keys in exported diagnostics.
8. **Resume clarity.** Persist a stopped/interrupted run marker and pending work summary; let the user continue explicitly after suspension. Do not suggest that a Swift `Task` guarantees execution after app termination.

See the acceptance gates in [Feature checklist](<FEATURE_CHECKLIST.md>) before marking any extension complete.
