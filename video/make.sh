#!/usr/bin/env bash
# The demo video, end to end: narration clips → a live recording paced to them → the film.
#
#   DEMO_FUNDER_KEY=0x… video/make.sh                  # Mac voice
#   DEMO_FUNDER_KEY=0x… video/make.sh my-take.m4a      # your own voice, one take, ~2s between lines
#
# The recording is re-made for each voice, so every scene lasts exactly as long as its line.
# DEMO_FUNDER_KEY is any Unichain Sepolia key with a little ETH; each recording opens a fresh wallet.
# The wallet is real MetaMask, fetched and verified by video/metamask.sh (DEMO_WALLET=test: the injected
# test wallet instead).
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
: "${DEMO_FUNDER_KEY:?set DEMO_FUNDER_KEY}"

if [ "${DEMO_WALLET:-metamask}" = metamask ] && [ -z "${METAMASK_EXT:-}" ]; then
  METAMASK_EXT="$("$here/metamask.sh")"; export METAMASK_EXT
fi
if [ $# -ge 1 ]; then node "$here/voice.mjs" --from "$1"; else node "$here/voice.mjs"; fi
(cd "$here/../frontend" && pnpm exec playwright test -c playwright.demo.config.ts --reporter=line)
node "$here/assemble.mjs"
