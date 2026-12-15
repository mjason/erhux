#!/bin/sh
set -eu
cd "$(dirname "$0")"
npm ci
out=../../Resources
./node_modules/.bin/esbuild render.js --bundle --minify --loader:.woff=dataurl --loader:.woff2=dataurl --loader:.ttf=dataurl --outfile=render.out.js
mv render.out.js "$out/Markdown.script"
mv render.out.css "$out/Markdown.style"
cp node_modules/mermaid/dist/mermaid.min.js "$out/Mermaid.script"
find node_modules -iname 'license*' -type f | sort | while read -r file;do
 echo "$file"
 cat "$file"
 echo
done > "$out/ReviewLicenses.txt"
