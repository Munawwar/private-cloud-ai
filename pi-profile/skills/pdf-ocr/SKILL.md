---
name: pdf-ocr
description: Parse digital PDFs, scanned image-only PDFs, DOCX/PPTX files, and images 100% locally/privately without sending documents to any external OCR cloud API. Use whenever the user asks to read, extract text/tables from, or OCR a PDF or scanned document.
---

# Local & Private PDF Parsing and OCR

**PRIVACY RULE:** Never upload local PDFs or images to any external/cloud OCR service. Always use the 100% offline local tools below (plus this model's own private vision via `read`).

## Decision Flow (Fastest → Most Visual)

### 1. Inspect page count & check if PDF has embedded text (instant)
```bash
pdfinfo "<file.pdf>"
pdftotext -layout "<file.pdf>" - | head -c 1500
```
- If `pdftotext` outputs clean readable text and there are no complex tables: extract directly with `pdftotext -layout "<file.pdf>" /tmp/doc.txt` (or specific pages with `-f <first> -l <last>`) and read `/tmp/doc.txt`.

### 2. Complex tables, multi-column layouts, or scanned image-only PDFs → `docling` (100% offline)
Use `docling` whenever `pdftotext` is empty/garbled (image-only scanned PDF) or table/heading structure matters. Force offline mode so zero network requests are ever made:
```bash
HF_HUB_OFFLINE=1 docling --artifacts-path "$HOME/.cache/docling/models" --to md --output /tmp/docling-out "<file.pdf>"
```
- For very large PDFs, split a page range first with `gs` or `pdfseparate`, or inspect `/tmp/docling-out/<basename>.md` in bounded chunks.
- Lightweight fallback for a single plain scanned page/image if `docling` is overkill:
  ```bash
  tesseract "<image.png>" stdout
  ```

### 3. Handwriting, checkboxes, stamps, signatures, charts, or skewed photos → Private Vision (`read`)
Classical OCR misses handwriting, ticked boxes, visual diagrams, and stamps. Render only the relevant pages locally to PNG, then inspect them directly with Pi's built-in `read` tool (processed inside your private GCP L4 VM via Qwen4 Vision):
```bash
mkdir -p /tmp/pdf-pages
pdftoppm -png -r 150 -f <first_page> -l <last_page> "<file.pdf>" /tmp/pdf-pages/page
```
Then call `read` on `/tmp/pdf-pages/page-01.png` (keep batches to 1–4 pages at a time to conserve context window).

## Cleanup
Delete temporary extracted text/PNG files in `/tmp/docling-out` or `/tmp/pdf-pages` when finished with sensitive documents.
