#!/usr/bin/env bash
#
# Antibody — the market a curated vault needs, kept running.
#
# A testnet pool with nobody trading in it is a museum: the price record never moves, no fees are
# earned, and the 0.30% and 1% pools drift away from the 0.05% price source until every vault
# refuses to operate (by design — it will not act while any of its pools is more than 1% off the
# record). This loop supplies the three missing actors, each from its own account so Antibody sees
# them as the different traders they are:
#
#   FLOW_KEY     ordinary two-way flow, one swap every FLOW_EVERY seconds
#   ARB_KEY      re-aligns the 0.30% and 1% pools to the price source every ARB_EVERY flows
#   CURATOR_KEYS space-separated; each curator's vaults are stepped every CURATE_EVERY flows
#   (ARB_KEY)    also settles any vault whose period is over, on the same cadence, so curators'
#                records keep accruing in the registry without anyone having to remember.
#
# Vaults are discovered from the registry recorded in deployments/curation-<chainId>.json, and
# each is curated by the key whose address the vault names as curator.
#
# Usage (from contracts/):  script/demo/keeper.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
set -a; . ./.env; set +a

RPC="${UNICHAIN_SEPOLIA_RPC_URL:-https://sepolia.unichain.org}"
FLOW_EVERY=${FLOW_EVERY:-20}
ARB_EVERY=${ARB_EVERY:-3}
CURATE_EVERY=${CURATE_EVERY:-30}
CHAIN=$(cast chain-id --rpc-url "$RPC")
DEPLOYMENT="deployments/curation-$CHAIN.json"
[ -f "$DEPLOYMENT" ] || { echo "no $DEPLOYMENT — run 10_DeployCuration first"; exit 1; }
REGISTRY=$(python3 -c "import json;print(json.load(open('$DEPLOYMENT'))['registry'])")

: "${FLOW_KEY:?set FLOW_KEY}"; : "${ARB_KEY:?set ARB_KEY}"
read -r -a CURATORS <<< "${CURATOR_KEYS:-}"

run() { forge script "$@" --rpc-url "$RPC" --broadcast --slow 2>&1 | grep -E "^  [a-zA-Z]|Error|revert" | grep -v "Sensitive\|saved"; }

curate_all() {
  local n; n=$(cast call "$REGISTRY" 'vaultCount()(uint256)' --rpc-url "$RPC")
  for ((i = 0; i < n; i++)); do
    local vault curator
    vault=$(cast call "$REGISTRY" 'vaultAt(uint256)(address)' "$i" --rpc-url "$RPC")
    curator=$(cast call "$vault" 'curator()(address)' --rpc-url "$RPC")
    local ends now
    ends=$(( $(cast call "$vault" 'epochStart()(uint64)' --rpc-url "$RPC" | awk '{print $1}') + $(cast call "$vault" 'epochLength()(uint32)' --rpc-url "$RPC" | awk '{print $1}') ))
    now=$(cast block latest -f timestamp --rpc-url "$RPC")
    if ((now >= ends)); then
      echo "[$(date +%T)] settle $vault"
      run script/12_Keeper.s.sol --sig 'settle(address)' "$vault" --private-key "$ARB_KEY"
    fi
    for key in "${CURATORS[@]}"; do
      if [ "$(cast wallet address "$key")" = "$curator" ]; then
        echo "[$(date +%T)] curate $vault"
        run script/12_Keeper.s.sol --sig 'curate(address)' "$vault" --private-key "$key"
      fi
    done
  done
}

step=0
while true; do
  step=$((step + 1))
  echo "[$(date +%T)] flow #$step"
  run script/12_Keeper.s.sol --sig 'flow(uint256)' "$RANDOM$step" --private-key "$FLOW_KEY"
  if ((step % ARB_EVERY == 0)); then
    echo "[$(date +%T)] arbitrage"
    run script/12_Keeper.s.sol --sig 'arbitrage()' --private-key "$ARB_KEY"
  fi
  ((step % CURATE_EVERY == 0)) && curate_all
  sleep "$FLOW_EVERY"
done
