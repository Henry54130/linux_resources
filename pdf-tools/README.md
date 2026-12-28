# pdf-tools

Lets the agent read PDFs in this sandbox, where `poppler`/`pdftoppm` is **not**
installed (no root, no apt, no working conda) so the built-in Read tool cannot
render PDFs. Uses **PyMuPDF** (self-contained pip wheel, no system deps) for both
text extraction and page→PNG rendering, plus `pypdf`.

## Setup (once, or after a container rebuild)

```bash
./setup.sh          # creates ./.venv with pypdf + pymupdf
```

## Use

```bash
PY=./.venv/bin/python

# page count (works on a Zotero WebDAV <KEY>.zip too — extracts the inner PDF)
$PY read_pdf.py paper.pdf --info

# text of pages 1-3 (default: all pages)
$PY read_pdf.py paper.pdf --pages 1-3

# render pages to PNG so figures/tables become viewable via the Read tool
$PY read_pdf.py paper.zip --render --pages 1,5 --out /tmp/png --dpi 150
```

Papers to read live in `/workspace/agents-nextcloud/zotero/` (plain PDFs named
`YYYY_first author_simple name.pdf`, or Zotero `<KEY>.zip`).
