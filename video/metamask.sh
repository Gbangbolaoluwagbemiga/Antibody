#!/usr/bin/env bash
# The official MetaMask Chrome build, verified, unpacked for the demo recorder.
#
#   video/metamask.sh            # prints the unpacked folder (video/build/metamask/<version>)
#
# Downloaded from MetaMask's GitHub release and accepted only if its Sigstore attestation says it was
# built by github.com/MetaMask/metamask-extension. Needs the GitHub CLI (gh).
set -euo pipefail
VERSION="${METAMASK_VERSION:-v13.56.0}"
here="$(cd "$(dirname "$0")" && pwd)"
dl="$here/build/metamask-download/$VERSION"
out="$here/build/metamask/$VERSION"

if [ -f "$out/manifest.json" ]; then echo "$out"; exit 0; fi
mkdir -p "$dl"
zip="metamask-chrome-${VERSION#v}.zip"
gh release download "$VERSION" -R MetaMask/metamask-extension -p "$zip" -p "$zip.sigstore.json" -D "$dl" --clobber >&2
gh attestation verify "$dl/$zip" --bundle "$dl/$zip.sigstore.json" --repo MetaMask/metamask-extension >&2 \
  || { echo "MetaMask build failed verification; not using it" >&2; exit 1; }
rm -rf "$out" && mkdir -p "$out"
unzip -q "$dl/$zip" -d "$out"
echo "$out"
