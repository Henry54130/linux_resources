#!/usr/bin/env python3
"""Read a PDF (or a Zotero WebDAV <KEY>.zip wrapping one) for the agent.

poppler/pdftoppm is unavailable in this sandbox (no root), so the Read tool
cannot render PDFs. PyMuPDF is self-contained and needs no system deps, so this
helper covers both needs:

  - text extraction (body / equations-as-text / numbers), and
  - page -> PNG rendering (so figures & table layout become viewable via Read).

Run with the sibling venv's python:
    .venv/bin/python read_pdf.py <file.pdf|file.zip> [options]

Options:
    --info               print page count + (for zips) the inner PDF name, exit
    --pages 1-3,5        1-indexed pages/ranges (default: all)
    --render --out DIR   render the selected pages to DIR/p<NN>.png (then Read them)
    --dpi 150            render resolution (default 150)
By default (no --render) it prints the selected pages' text to stdout.
"""
import argparse, os, sys, tempfile, zipfile
import pymupdf


def resolve_pdf(src):
    """Return (path_to_pdf, cleanup_fn). Extracts the inner PDF if src is a zip."""
    if src.lower().endswith(".zip"):
        z = zipfile.ZipFile(src)
        pdfs = [n for n in z.namelist() if n.lower().endswith(".pdf")]
        if not pdfs:
            sys.exit(f"no PDF inside {src}")
        tmp = tempfile.NamedTemporaryFile(suffix=".pdf", delete=False)
        tmp.write(z.read(pdfs[0]))
        tmp.close()
        sys.stderr.write(f"[zip] {src} -> {pdfs[0]}\n")
        return tmp.name, lambda: os.unlink(tmp.name)
    return src, lambda: None


def parse_pages(spec, n):
    if not spec:
        return list(range(n))
    out = []
    for part in spec.split(","):
        part = part.strip()
        if "-" in part:
            a, b = part.split("-")
            out += list(range(int(a) - 1, int(b)))
        else:
            out.append(int(part) - 1)
    return [p for p in out if 0 <= p < n]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("--info", action="store_true")
    ap.add_argument("--pages", default="")
    ap.add_argument("--render", action="store_true")
    ap.add_argument("--out", default="")
    ap.add_argument("--dpi", type=int, default=150)
    a = ap.parse_args()

    path, cleanup = resolve_pdf(a.src)
    try:
        doc = pymupdf.open(path)
        if a.info:
            print(f"pages: {doc.page_count}")
            return
        pages = parse_pages(a.pages, doc.page_count)
        if a.render:
            if not a.out:
                sys.exit("--render requires --out DIR")
            os.makedirs(a.out, exist_ok=True)
            for p in pages:
                pix = doc.load_page(p).get_pixmap(dpi=a.dpi)
                fp = os.path.join(a.out, f"p{p + 1:02d}.png")
                pix.save(fp)
                print(fp)
        else:
            for p in pages:
                print(f"\n===== page {p + 1} =====")
                print(doc.load_page(p).get_text())
    finally:
        cleanup()


if __name__ == "__main__":
    main()
