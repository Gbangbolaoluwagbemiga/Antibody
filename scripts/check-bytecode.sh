#!/usr/bin/env bash
# Prove the repo source compiles to exactly the bytecode deployed on chain.
#
# A verified contract on a block explorer proves the explorer was given source that compiles to the
# deployed bytecode. It does not prove THIS repo still does -- a later edit to a comment changes the
# metadata hash Solidity appends, and the two silently diverge. That happened here: a comment in
# AntibodyHook.sol asserted "zero were same-origin", a larger scan disproved it, and correcting it
# meant redeploying rather than quietly desyncing the repo from the verified source.
#
# Checks every contract of the UHI11 curation deployment recorded in
# contracts/deployments/curation-<chainId>.json: the hook, the factory and the benchmark and
# registry it created, the migrator, the flow lens, and every vault in the registry.
#
# The UHI10 hook (HOOK_ADDRESS in .env) was built from UHI10's source and compiler settings, so it
# is checked from that commit, not this one:   git checkout acaf5a5 && scripts/check-bytecode.sh uhi10
#
# Immutables are masked before comparing: the compiler emits zero placeholders for them and the
# constructor writes the real values, so those bytes legitimately differ.
set -euo pipefail
cd "$(dirname "$0")/.."
set -a; . ./contracts/.env; set +a
RPC="${UNICHAIN_SEPOLIA_RPC_URL:-https://sepolia.unichain.org}"
TMP=$(mktemp -d)
( cd contracts && forge build >/dev/null 2>&1 )

check() { # name artifact address
  cast code "$3" --rpc-url "$RPC" | tr -d '\n\r ' | tr 'A-F' 'a-f' > "$TMP/onchain.hex"
  python3 - "$1" "contracts/out/$2" "$3" "$TMP/onchain.hex" <<'PY'
import json, sys
name, artifact, address, onchain = sys.argv[1:]
art = json.load(open(artifact))
a = open(onchain).read().strip().removeprefix("0x")
b = art["deployedBytecode"]["object"].lower().removeprefix("0x")
if not a:
    sys.exit(f"  {name:<12} NO CODE at {address}")
if len(a) != len(b):
    sys.exit(f"  {name:<12} LENGTH MISMATCH at {address}: on-chain {len(a)//2}, local {len(b)//2} bytes")
spans = [(r["start"], r["length"])
         for v in art["deployedBytecode"].get("immutableReferences", {}).values() for r in v]
la, lb = list(a), list(b)
for start, length in spans:
    for i in range(start * 2, (start + length) * 2):
        la[i] = lb[i] = "0"
if "".join(la) != "".join(lb):
    sys.exit(f"  {name:<12} BYTECODE MISMATCH at {address}: this repo does not compile to it")
print(f"  {name:<12} matches {address} ({len(a)//2} bytes, {len(spans)} immutables masked)")
PY
}

if [ "${1:-}" = "uhi10" ]; then
  check AntibodyHook AntibodyHook.sol/AntibodyHook.json "$HOOK_ADDRESS"
  exit 0
fi

CHAIN=$(cast chain-id --rpc-url "$RPC")
D="contracts/deployments/curation-$CHAIN.json"
[ -f "$D" ] || { echo "no $D"; exit 1; }
get() { python3 -c "import json;print(json.load(open('$D'))['$1'])"; }

check AntibodyHook  AntibodyHook.sol/AntibodyHook.json                 "$(get hook)"
check Factory       AntibodyVaultFactory.sol/AntibodyVaultFactory.json "$(get factory)"
check Benchmark     AntibodyBenchmark.sol/AntibodyBenchmark.json       "$(get benchmark)"
check Registry      CuratorRegistry.sol/CuratorRegistry.json           "$(get registry)"
check Migrator      StrategyMigrator.sol/StrategyMigrator.json         "$(get migrator)"
if LENS=$(get lens 2>/dev/null) && [ -n "$LENS" ] && [ "$LENS" != "null" ]; then
  check FlowLens    AntibodyFlowLens.sol/AntibodyFlowLens.json         "$LENS"
fi
REGISTRY=$(get registry)
n=$(cast call "$REGISTRY" 'vaultCount()(uint256)' --rpc-url "$RPC")
for ((i = 0; i < n; i++)); do
  check "Vault #$i" AntibodyVault.sol/AntibodyVault.json "$(cast call "$REGISTRY" 'vaultAt(uint256)(address)' "$i" --rpc-url "$RPC")"
done
