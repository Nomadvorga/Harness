# Office package inspection

Harness adaptation of the Fish Pocket office-tools category. The Pocket office.js CLI, its Node wrapper and device-specific paths are not bundled. Use actual Python standard-library tools on a connected runtime for package inspection; references/package-checks.md provides the checklist. Editing/rendering libraries are separate dependencies.

Operate on an explicit host path within the authorized task. Keep the original untouched; copy to an output before editing. Check ZIP signature/integrity, content-type records, XML well-formedness and internal relationship targets. Put reasonable limits on entry count, decompressed bytes and compression ratios before reading unfamiliar packages. Never extract traversal paths or follow links.

Use zipfile and a real XML parser. Never string-splice or regex-edit XML: namespaces, escaping, relationships and run boundaries matter. Preserve unchanged package entries, attributes and namespaces as far as possible. Write an atomic replacement/new archive and reopen it before reporting success.

Word: inventory body paragraphs, runs, tables, headers/footers, notes, fields, comments and revision elements. Tracked changes require an explicit semantic policy; blindly deleting w:ins or w:del can lose content. Avoid claiming stable block IDs unless the current tool actually implements them.

PowerPoint: inventory slide order, size, shape positions/text, media and relationship graph. Reordering/duplicating slides also requires updating relationships, content types, notes, charts and embedded workbooks. Text overlap/off-slide checks are useful but do not establish font rendering or text fit.

Excel: inventory sheets, formulas, shared strings, styles, merges, tables, defined names and error cells. Changing the XML formula does not calculate its value. Cached results may be absent/stale. Report that distinction.

Finish by checking package health against the original, reopening with an available format library, verifying requested edits and describing remaining visual/recalculation limits. Do not promise a binary export path that Harness does not supply.
