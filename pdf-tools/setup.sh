#!/usr/bin/env bash
# Recreate the PDF-reading venv. No root / apt / conda needed.
# poppler is unavailable in the agent sandbox, so we use PyMuPDF (self-contained).
set -euo pipefail
d="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
python3 -m venv "$d/.venv"
"$d/.venv/bin/pip" install --quiet --upgrade pip pypdf pymupdf
echo "OK -> $d/.venv  (use: $d/.venv/bin/python $d/read_pdf.py <file.pdf|file.zip>)"
