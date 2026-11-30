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
#   (FLOW_KEY)   also runs an aggressive trader every TOXIC_EVERY flows: a burst of outsized swaps
#                in one pool, rotating, which the hook flags, so the pools' flow quality differs
#   (ARB_KEY)    also settles any vault whose period is over, on the same cadence, so curators'
#                records keep accruing in the registry without anyone having to remember.
#
# Vaults are discovered from the registry recorded in deployments/curation-<chainId>.json, and
# each is curated by the key whose address the vault names as curator.
#
# Usage (from contracts/):  script/demo/keeper.sh
#
# Runs anywhere Foundry does. Keys and settings come from the environment, or from contracts/.env when
# there is one (a hosted runner sets them as service variables instead; see contracts/Dockerfile).
# Every chain read is retried and validated, and a step that fails is skipped, never fatal: a network
# blip must not stop the market a judge is looking at.
set -uo pipefail
cd "$(dirname "$0")/../.."
if [ -f ./.env ]; then set -a; . ./.env; set +a; fi

RPC="${KEEPER_RPC_URL:-${UNICHAIN_SEPOLIA_RPC_URL:-https://unichain-sepolia-rpc.publicnode.com}}"
FLOW_EVERY=${FLOW_EVERY:-20}
ARB_EVERY=${ARB_EVERY:-3}
CURATE_EVERY=${CURATE_EVERY:-30}
TOXIC_EVERY=${TOXIC_EVERY:-20} # 0 turns the aggressive trader off

: "${FLOW_KEY:?set FLOW_KEY}"; : "${ARB_KEY:?set ARB_KEY}"
read -r -a CURATORS <<< "${CURATOR_KEYS:-}"

log() { echo "[$(date -u +%FT%TZ)] $*"; }
is_addr() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]]; }
is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }

# A read, retried three times; prints the first field of the answer, or nothing.
read_chain() {
  local out
  for _ in 1 2 3; do
    if out=$("$@" --rpc-url "$RPC" 2>/dev/null) && [ -n "$out" ]; then
      echo "$out" | awk 'NR==1 {print $1}'
      return 0
    fi
    sleep 3
  done
  return 1
}

until CHAIN=$(read_chain cast chain-id) && is_uint "$CHAIN"; do log "waiting for $RPC"; sleep 15; done
DEPLOYMENT="deployments/curation-$CHAIN.json"
[ -f "$DEPLOYMENT" ] || { log "no $DEPLOYMENT: run 10_DeployCuration first"; exit 1; }
REGISTRY=$(grep -oE '"registry"[[:space:]]*:[[:space:]]*"0x[0-9a-fA-F]{40}"' "$DEPLOYMENT" | grep -oE '0x[0-9a-fA-F]{40}')
is_addr "$REGISTRY" || { log "no registry in $DEPLOYMENT"; exit 1; }

# Curator keys resolved to addresses once, not on every pass.
declare -a CURATOR_ADDRS=()
for key in "${CURATORS[@]}"; do CURATOR_ADDRS+=("$(cast wallet address --private-key "$key")"); done

run() { forge script "$@" --rpc-url "$RPC" --broadcast --slow 2>&1 | grep -E "^  [a-zA-Z]|Error|revert" | grep -v "Sensitive\|saved"; }
# Without --slow: the transactions go out back to back and land within a few blocks.
run_fast() { forge script "$@" --rpc-url "$RPC" --broadcast 2>&1 | grep -E "^  [a-zA-Z]|Error|revert" | grep -v "Sensitive\|saved"; }

curate_all() {
  local n; n=$(read_chain cast call "$REGISTRY" 'vaultCount()(uint256)') && is_uint "$n" || { log "registry unreadable; skipping"; return; }
  for ((i = 0; i < n; i++)); do
    local vault curator start length now
    vault=$(read_chain cast call "$REGISTRY" 'vaultAt(uint256)(address)' "$i") && is_addr "$vault" || continue
    curator=$(read_chain cast call "$vault" 'curator()(address)') && is_addr "$curator" || continue

    # Settle a finished period (anyone may), so the registry keeps recording.
    start=$(read_chain cast call "$vault" 'epochStart()(uint64)')
    length=$(read_chain cast call "$vault" 'epochLength()(uint32)')
    now=$(read_chain cast block latest -f timestamp)
    if is_uint "$start" && is_uint "$length" && is_uint "$now" && ((now >= start + length)); then
      log "settle $vault"
      run script/12_Keeper.s.sol --sig 'settle(address)' "$vault" --private-key "$ARB_KEY"
    fi

    for k in "${!CURATORS[@]}"; do
      if [ "${CURATOR_ADDRS[$k]}" = "$curator" ]; then
        log "curate $vault"
        run script/12_Keeper.s.sol --sig 'curate(address)' "$vault" --private-key "${CURATORS[$k]}"
      fi
    done
  done
}

# Gas, checked every FUEL_EVERY flows. An empty account fails every transaction it sends, and the
# market quietly drifts until every vault pauses: that happened once, for ten days, unnoticed.
FUEL_EVERY=${FUEL_EVERY:-40}
FUEL_LOW_WEI=${FUEL_LOW_WEI:-2000000000000000} # 0.002 ETH
declare -a FUEL_ADDRS=("$(cast wallet address --private-key "$FLOW_KEY")" "$(cast wallet address --private-key "$ARB_KEY")" "${CURATOR_ADDRS[@]}")
fuel() {
  local a wei
  for a in "${FUEL_ADDRS[@]}"; do
    wei=$(read_chain cast balance "$a") && is_uint "$wei" || continue
    if awk -v w="$wei" -v l="$FUEL_LOW_WEI" 'BEGIN { exit !(w + 0 < l + 0) }'; then
      log "LOW FUEL: $a has $(cast from-wei "$wei") ETH. Top it up, or every transaction it sends will fail."
    else
      log "fuel: $a $(cast from-wei "$wei") ETH"
    fi
  done
}

log "keeper on chain $CHAIN, registry $REGISTRY, ${#CURATORS[@]} curator key(s)"
fuel
step=0
while true; do
  step=$((step + 1))
  log "flow #$step"
  run script/12_Keeper.s.sol --sig 'flow(uint256)' "$RANDOM$step" --private-key "$FLOW_KEY"
  if ((step % ARB_EVERY == 0)); then
    log "arbitrage"
    run script/12_Keeper.s.sol --sig 'arbitrage()' --private-key "$ARB_KEY"
  fi
  if ((TOXIC_EVERY > 0 && step % TOXIC_EVERY == 0)); then
    log "aggressive trader"
    run_fast script/12_Keeper.s.sol --sig 'toxic(uint256)' "$((step / TOXIC_EVERY))" --private-key "$FLOW_KEY"
  fi
  if ((step % CURATE_EVERY == 0)); then curate_all; fi
  if ((step % FUEL_EVERY == 0)); then fuel; fi
  sleep "$FLOW_EVERY"
done
