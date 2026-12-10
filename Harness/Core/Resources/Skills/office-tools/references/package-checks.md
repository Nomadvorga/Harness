# Bounded ZIP/XML validation

Before parsing an untrusted archive inspect ZipInfo entries. Reject absolute paths, parent components, backslashes used as path escapes, symlink modes, duplicates and unreasonable expansion. Prefer reading selected entries in memory instead of extractall. Set a maximum entry count and total uncompressed size appropriate to the document; do not trust only compressed file size.

Every OOXML package needs [Content_Types].xml. Inspect root _rels/.rels and the primary document part: word/document.xml, xl/workbook.xml or ppt/presentation.xml. Parse XML using xml.etree.ElementTree; do not enable external entity resolution or fetch external relationships.

For each .rels part, relationship IDs should be unique in that part. Internal targets resolve relative to the owning source part (not relative to the _rels directory). External targets have TargetMode=External and should remain data, never fetched automatically. Normalized internal targets must stay in the package and reference existing parts. Content types should cover required parts without contradictory duplicate overrides.

For a DOCX verify body/table content, comments and referenced note parts. For a PPTX verify presentation slide IDs and relationships after reordering, plus media/chart/notes references. For XLSX verify workbook-sheet relations, shared-string indices, styles and formula/error cell inventory. Keep macros and embedded objects untouched unless the user explicitly asks to remove them.

Run ZipFile.testzip, parse selected XML parts, compare findings against the original, and reopen the output. A structural validator cannot prove that Word will never show a repair prompt; actual application opening remains stronger evidence. A contact sheet requires actual rendered images and an image tool, neither supplied by this instruction alone.
