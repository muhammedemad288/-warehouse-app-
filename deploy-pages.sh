#!/bin/sh
set -eu
mkdir -p dist
cp index.html recovery.html recovery-link.js manifest.webmanifest sw.js icon-192.png icon-512.png dist/
test -s dist/index.html
test -s dist/recovery.html
