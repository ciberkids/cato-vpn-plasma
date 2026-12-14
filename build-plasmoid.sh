#!/bin/sh
# Build the widget as a .plasmoid file: a zip of the package directory with metadata.json at
# its root. Upload it to the KDE Store, or install it with
#   kpackagetool6 -t Plasma/Applet -i <file>.plasmoid
#
#   ./build-plasmoid.sh [OUTDIR]      default OUTDIR: ./dist (git-ignored)
set -eu
here=$(cd "$(dirname "$0")" && pwd)
PLUGIN=io.github.ciberkids.catovpn
out=${1:-$here/dist}
mkdir -p "$out" && out=$(cd "$out" && pwd)
version=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["KPlugin"]["Version"])' \
          "$here/package/$PLUGIN/metadata.json")
file="$out/$PLUGIN-$version.plasmoid"
# -FS keeps an existing archive in sync with the package (drops entries for removed files)
(cd "$here/package/$PLUGIN" && zip -q -X -r -FS "$file" metadata.json contents)
echo "$file"
