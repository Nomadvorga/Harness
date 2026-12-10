# Office and PDF routing

Harness adaptation of the Fish Pocket Office category. There are no built-in office_render, office_convert or office_recalculate tools in this app. Read references/formats.md via skill_resource. Do not call nonexistent format skills such as office-docx or assume loading a document enables a service.

First establish where the file lives and which tools can access it. Native file tools and transfers are UTF-8 text only; do not read a DOCX/XLSX/PPTX/PDF as text or push it through the text bridge. Work with binary documents already on a connected host, or ask the user to place the document there. Never claim native Files import supports a binary type it rejects.

Call runtime_info and verify required host modules/programs before using them. For creation/editing common host dependencies are python-docx, openpyxl and python-pptx. PDF extraction can use pypdf; scanned pages need OCR software. Rendering/conversion/recalculation usually need LibreOffice or another installed office engine; creating a ZIP/XML file does not render or calculate it.

Preserve the original. Use a separate output, inspect requested content and validate package structure with office-tools guidance. A text edit needs content checks; layout work additionally needs rendering and visual inspection when a real rendering/browser/image tool is available. Honor requests to skip visual rendering, and state the check not performed.

Word: inspect paragraphs, runs, tables, headers/footers before editing. Avoid replacing whole paragraph text when formatting matters. PowerPoint: inspect slide size, placeholders, text and media, then edit only relevant shapes. Excel: inspect sheets, formulas, names and merges, preserve formulas, and distinguish expressions from cached results. Never assert openpyxl recalculated formulas.

PDF: distinguish selectable text from scanned images. Extracted text is not proof of correct layout or reading order. If OCR/rendering cannot be performed, describe the missing dependency and continue with available content rather than inventing a reading.

Outputs remain on the host unless a real binary download/export path is available. Report the actual output location and checks run. Do not claim an Office file is attached to the iPhone conversation merely because a host script wrote it.
