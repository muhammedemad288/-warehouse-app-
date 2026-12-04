#!/bin/sh
set -eu
mkdir -p dist
cp index.html recovery.html recovery-link.js manifest.webmanifest sw.js icon-192.png icon-512.png ref-wms-icon.svg ref-wms-xlsx.js ref-wms-import.js dist/
python3 generate-ref-wms-icons.py dist
test -s dist/ref-wms-192.png
test -s dist/ref-wms-512.png
test -s dist/index.html
test -s dist/recovery.html
