# Host dependencies and format checks

| Task | Common host dependency | Check |
| --- | --- | --- |
| DOCX paragraphs/tables | python-docx | reopen output and inspect requested content |
| XLSX workbook edits | openpyxl | reopen, inspect formulas, errors and caches separately |
| PPTX slide edits | python-pptx | inspect shape boxes, relationships and slide order |
| PDF text extraction | pypdf or installed extractor | report pages and extraction limits |
| Scanned PDF | renderer plus OCR engine | check page images and recognized text |
| Office render/convert/recalculate | installed LibreOffice or equivalent | actual nonempty output and process result |

Check imports using python code such as import importlib.util and find_spec before promising a library. Verify CLI availability on the host using shutil.which. Installing dependencies requires a host that supports them and must fit the user's task; do not install native packages on the phone by following Fish Pocket commands.

DOCX edits can lose run formatting when replacing paragraph.text. Prefer targeted run edits or a parser that preserves relevant structure. PPTX text boxes need actual dimensions; character count alone cannot prove fit. For XLSX, data_only=True reads saved caches, not formula calculation. Load once with formulas and once with data_only when checking both.

ZIP packages can be checked without external dependencies through Python zipfile and xml.etree.ElementTree. See office-tools for relationships/content types and bounded extraction. Full compatibility still requires opening with an Office engine.

Keep an original copy, write a new file, check package integrity, reopen with the editing library, and verify outputs promised by the user. Run rendering for visual tasks if available; otherwise clearly mark layout as unverified. A PDF export should begin with %PDF- and be nonempty; that alone does not prove every page rendered correctly.
