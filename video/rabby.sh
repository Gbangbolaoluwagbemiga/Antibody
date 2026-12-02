#!/usr/bin/env bash
# The official Rabby Wallet Chrome build, unpacked for the demo recorder.
#
#   video/rabby.sh            # prints the unpacked folder (video/build/rabby/<version>)
#
# Downloaded from Rabby's GitHub release (github.com/RabbyHub/Rabby). Pinned to a release at least two
# weeks old. Rabby is the default demo wallet: MetaMask's scanner flags every unrecognised *.vercel.app
# domain as a drainer, so on the hosted app it buries each transaction under three warning screens.
set -euo pipefail
VERSION="${RABBY_VERSION:-v0.94.16}"
here="$(cd "$(dirname "$0")" && pwd)"
dl="$here/build/rabby-download/$VERSION"
out="$here/build/rabby/$VERSION"

if [ -f "$out/manifest.json" ]; then echo "$out"; exit 0; fi
mkdir -p "$dl"
gh release download "$VERSION" -R RabbyHub/Rabby -p "Rabby_$VERSION.zip" -D "$dl" --clobber >&2
rm -rf "$out" && mkdir -p "$out"
unzip -q "$dl/Rabby_$VERSION.zip" -d "$out"
# Some releases wrap the build in one folder.
if [ ! -f "$out/manifest.json" ]; then inner="$(dirname "$(find "$out" -maxdepth 2 -name manifest.json | head -1)")"; echo "$inner"; exit 0; fi
echo "$out"
