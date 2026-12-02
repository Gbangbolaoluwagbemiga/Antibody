#!/usr/bin/env bash
# The demo video, end to end: narration clips → a live recording paced to them → the film.
#
#   DEMO_FUNDER_KEY=0x… video/make.sh                  # Mac voice
#   DEMO_FUNDER_KEY=0x… video/make.sh my-take.m4a      # your own voice, one take, ~2s between lines
#
# The recording is re-made for each voice, so every scene lasts exactly as long as its line.
# DEMO_FUNDER_KEY is any Unichain Sepolia key with a little ETH; each recording opens a fresh wallet.
# The wallet is real Rabby, fetched by video/rabby.sh (DEMO_WALLET=metamask: real MetaMask, verified by
# video/metamask.sh; DEMO_WALLET=test: the injected test wallet). DEMO_APP=<url> records the hosted app.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
: "${DEMO_FUNDER_KEY:?set DEMO_FUNDER_KEY}"

if [ "${DEMO_WALLET:-rabby}" = rabby ] && [ -z "${RABBY_EXT:-}" ]; then
  RABBY_EXT="$("$here/rabby.sh")"; export RABBY_EXT
fi
if [ "${DEMO_WALLET:-rabby}" = metamask ] && [ -z "${METAMASK_EXT:-}" ]; then
  METAMASK_EXT="$("$here/metamask.sh")"; export METAMASK_EXT
fi
if [ $# -ge 1 ]; then node "$here/voice.mjs" --from "$1"; else node "$here/voice.mjs"; fi
# The attack scene fires a real sandwich through the dev server's copy of api/attack.ts, with the
# keys and addresses from contracts/.env.
if [ -f "$here/../contracts/.env" ]; then set -a; . "$here/../contracts/.env"; set +a; fi
export ATTACK_API=1 VITE_ATTACK_API=1
# The attack's own wallets, shared with no keeper, so no other transaction can take their nonces.
if [ -n "${ATTACK_ATTACKER_KEY:-}" ]; then export DEMO_ATTACKER_KEY="$ATTACK_ATTACKER_KEY" DEMO_VICTIM_KEY="$ATTACK_VICTIM_KEY"; fi
# Playwright reuses a dev server already on its port, which would lack the attack endpoint.
if lsof -nP -iTCP:5174 -sTCP:LISTEN >/dev/null 2>&1; then
  echo "port 5174 is in use: stop that dev server first (the recording starts its own)" >&2; exit 1
fi
(cd "$here/../frontend" && pnpm exec playwright test -c playwright.demo.config.ts --reporter=line)
node "$here/assemble.mjs"
