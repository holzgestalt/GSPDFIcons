#!/bin/sh
# Renders every PDF in a folder with GSPDFIcons and compares the results
# with pdftocairo's (poppler-utils). Run it after make, from the top folder,
# with GNUstep.sh sourced:
#
#   Tests/run.sh [-scale S] [-report DIR] [PDF-FOLDER]
#
# PDF-FOLDER defaults to Tests/samples, the sample PDFs that
# Tests/samples/make-samples.py writes. Tests/pdfs is ignored by git, for
# icons of your own. The scale defaults to 2: at 1, 16 point icons are 16 pixels
# wide and the two rasterizers' antialiasing of edges and corners is most
# of what is compared. Failing files are written to the report folder as
# ours | pdftocairo | difference.
set -e
top=$(cd "$(dirname "$0")/.." && pwd)
scale=2
report=""
while [ $# -gt 0 ]; do
  case "$1" in
    -scale) scale=$2; shift 2 ;;
    -report) report=$2; shift 2 ;;
    -*) echo "usage: $0 [-scale S] [-report DIR] [PDF-FOLDER]" >&2; exit 2 ;;
    *) break ;;
  esac
done
pdfs=$(cd "${1:-$top/Tests/samples}" && pwd)
if ! ls "$pdfs"/*.pdf > /dev/null 2>&1; then
  echo "no PDFs in $pdfs" >&2
  exit 2
fi
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
# NSImage asks NSBitmapImageRep first, whose TIFF check logs an error for
# every PDF: stderr is shown only when rendering fails.
if ! LD_LIBRARY_PATH="$top/obj${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
  "$top/obj/gspdficon-render" -scale "$scale" -out "$out" "$pdfs"/*.pdf \
  > "$out/render.txt" 2> "$out/stderr.txt"; then
  grep -v ' ok ' "$out/render.txt" >&2
  grep -v 'Tiff Error' "$out/stderr.txt" >&2
  exit 1
fi
if grep -v ' ok ' "$out/render.txt"; then
  echo "some files were not drawn by GSPDFIcons" >&2
  exit 1
fi
python3 -I "$top/Tests/compare.py" "$out" "$pdfs" ${report:+--report "$report"}
