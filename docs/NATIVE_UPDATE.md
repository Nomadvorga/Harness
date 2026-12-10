# Integrated native workspace update

This document describes the integrated source, rather than claiming OpenCode runtime compatibility. The earlier [research comparison](OPENCODE_PARITY.md), [acceptance checklist](FEATURE_CHECKLIST.md) and [integration audit](update-review.md) are historical review material; unchecked wishlist items there are not shipped promises.

## Implemented paths

- The left composer + menu opens PhotosPicker, camera, Files, tool schemas, workspace skills, child workers, commands, usage, context, workspace browsing and changes. User-Agent remains in provider Settings. Ask/Agent moves to Settings.
- Attachment drafts show previews/removal, survive failed admission, and support attachment-only messages. Photos normalize to JPEG at 1,600 pixels; eight items and 8 MiB per item are enforced. The transcript retains attachments. Images and UTF-8 text have payload adapters for Chat Completions, Responses, Anthropic and Ollama. Model vision support remains provider-dependent.
- The runner advertises and dispatches extended sandboxed tools: exact edit with atomic stale-content comparison, glob, filtered literal/regex grep, skills, Markdown command catalog/reads, task list and bounded HTTP(S) text fetch. Four workspace skill roots and two command roots have bounded discovery and source precedence.
- Parent runs use configurable 1–64 model steps (default 32). Independent read-only children have isolated histories, three concurrent slots, nine total runs including follow-ups, and eight steps each. Status/history/results/errors/usage persist as snapshots. Parent Stop cancels and joins children; normal finalization delivers their results for model synthesis.
- Local slash commands include model/effort selection, manual compaction, auto-compaction threshold, context/cost/tools/skills/agents, rename/export and session controls. Thread titles are searchable. Markdown command arguments expand textually; shell substitutions do not execute.
- Provider-reported input/output/cache/reasoning usage accumulates for parent, children and each summary request once. Estimated spend uses configured USD-per-million rates. Missing rates are unknown; a + suffix identifies a priced subtotal with unpriced usage. Historical spend is not recalculated when model prices change.
- Context estimates include current projected messages, the runner system prompt, attachment allowances and tool schemas. These are heuristic counts, not exact tokenizer results. The context window defaults to 128,000 and auto-compaction to 80%; both are user settings. Set a threshold leaving enough model-specific output headroom.
- Compaction retains complete recent user/tool groups, summarizes bounded older chunks, and atomically saves a separate request-history baseline. Full visible messages remain stored. Summary requests budget the configured context window and output headroom. Empty, failed, oversized or cancelled compaction does not replace history; reported usage from completed intermediate requests is retained. A per-run growth guard avoids repeatedly paying to compact the same retained turn.
- Changing model, protocol, endpoint, account key or conversation provider clears opaque Responses continuation items; public assistant text/tool calls remain. Prices reset on model/protocol changes.
- System/light/dark themes, five adaptive backgrounds and five accents update through the SwiftUI environment without resetting drafts/navigation.

## Verification

Source checks and deterministic regression tests were added for payload formats, usage, commands, attachments, tool confinement/stale writes, child lifecycle, compaction boundaries/budgets and runner callback integration. The development session runs on iOS without Swift or Xcode; it cannot execute XCTest, typecheck SwiftUI, or build/install this source locally.

The existing macOS CI runs `swift test --parallel`, builds the iOS Simulator app, and archives an unsigned device app. A passing CI result is required before merge. Unsigned artifacts require signing before installation. Camera/Photos/Files permissions, keyboard and Dynamic Type layout, theme contrast, Stop/retry, relaunch and sharing still require device/simulator interaction checks even after compilation passes.

## Boundaries

There is no native shell, package runner, LSP, desktop browser, local Git checkout, guaranteed background execution, recursive child delegation, arbitrary plugin process execution, PDF/OCR/audio/video ingestion, configured web-search backend, or full OpenCode configuration compatibility. File imports remain copies inside one shared app workspace. Conversation media are encoded in local state; large long-lived histories can grow storage and persistence costs. Skill and command metadata do not grant access outside the workspace or override write approvals.
