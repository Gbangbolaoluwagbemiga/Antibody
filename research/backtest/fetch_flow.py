#!/usr/bin/env python3
"""
Fetch a window of real Uniswap v3 USDC/WETH swap flow, for replay through Antibody on a fork-free
local chain (contracts/test/AntibodyBacktest.t.sol).

WHAT IS TAKEN FROM MAINNET, AND WHY ONLY THAT
---------------------------------------------
For every swap in the window: its block, its position in the block, the price it left the pool at
(sqrtPriceX96), the pool's active liquidity, the token amounts, and the transaction's true sender.

The replay does not re-run these amounts. It drives each Antibody pool to the exact price each
mainnet swap left behind, as that swap's sender, in that swap's block. Two consequences make that
the honest choice:

  - An LP position's income and loss depend only on the price path and its own liquidity — fees are
    earned per unit of liquidity per unit of sqrt-price crossed. So per-dollar results follow
    mainnet's path exactly, whatever depth the local pool has.
  - A swap's size relative to the liquidity it trades against equals the price move it causes. So
    Antibody's detectors see the same relative sizes, and the same senders in the same order, that
    mainnet saw.

What it cannot reproduce: how traders would have behaved had the fee been different. Flow that
Antibody prices higher might not have happened at all. The replay charges every swap whatever
Antibody would have charged and reports the premium; it does not pretend to know the elasticity.

Usage:  python3 research/backtest/fetch_flow.py --end <block> --span 7200
"""
import argparse, json, os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

RPC = "https://ethereum-rpc.publicnode.com"
SWAP_TOPIC = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
POOLS = {
    "fine": "0x88e6a0c2ddd26feeb64f039a2c41296fcb3f5640",      # USDC/WETH 0.05%
    "standard": "0x8ad599c3a0ff1de082011efddc58f1908eb6e6d8",  # USDC/WETH 0.30%
}
OUT = os.path.join(os.path.dirname(__file__), "..", "..", "contracts", "test", "fixtures", "backtest_flow.json")


def rpc(payload):
    # curl, not urllib: public nodes reject Python's default user agent.
    for _ in range(5):
        out = subprocess.run(
            ["curl", "-s", "-m", "90", "-X", "POST", RPC, "-H", "content-type: application/json", "-d", json.dumps(payload)],
            capture_output=True, text=True,
        ).stdout
        try:
            return json.loads(out)
        except json.JSONDecodeError:
            continue
    sys.exit(f"RPC failed repeatedly: {out[:200]}")


def logs(pool, start, end):
    r = rpc({"jsonrpc": "2.0", "id": 1, "method": "eth_getLogs",
             "params": [{"address": pool, "topics": [SWAP_TOPIC], "fromBlock": hex(start), "toBlock": hex(end)}]})
    if "error" in r:
        sys.exit(f"getLogs {start}-{end}: {r['error']}")
    return r["result"]


def signed(word, bits):
    v = int(word, 16)
    return v - (1 << bits) if v >= 1 << (bits - 1) else v


def senders(hashes):
    batch = [{"jsonrpc": "2.0", "id": i, "method": "eth_getTransactionByHash", "params": [h]} for i, h in enumerate(hashes)]
    r = rpc(batch)
    return {x["result"]["hash"]: x["result"]["from"].lower() for x in r if x.get("result")}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--end", type=int, required=True, help="last block of the window (fixed, for reproducibility)")
    ap.add_argument("--span", type=int, default=7200, help="blocks in the window (7200 ≈ one day)")
    a = ap.parse_args()
    start = a.end - a.span + 1

    raw = {}
    for name, pool in POOLS.items():
        chunks = [(s, min(s + 999, a.end)) for s in range(start, a.end + 1, 1000)]
        with ThreadPoolExecutor(6) as ex:
            raw[name] = [l for part in ex.map(lambda c: logs(pool, *c), chunks) for l in part]
        print(f"{name}: {len(raw[name])} swaps", file=sys.stderr)

    hashes = sorted({l["transactionHash"] for v in raw.values() for l in v})
    origin = {}
    with ThreadPoolExecutor(6) as ex:
        for part in ex.map(senders, [hashes[i:i + 100] for i in range(0, len(hashes), 100)]):
            origin.update(part)
    missing = [h for h in hashes if h not in origin]
    if missing:
        sys.exit(f"{len(missing)} senders unresolved; rerun")

    addresses = sorted(set(origin.values()))
    index = {x: i for i, x in enumerate(addresses)}
    out = {
        "source": {"rpc": RPC, "pools": POOLS, "fromBlock": start, "toBlock": a.end,
                   "note": "Real mainnet swaps. sqrtPriceX96 is the price each swap left the pool at; "
                           "origin indexes `traders`, the transaction's true sender."},
        "traders": len(addresses),
    }
    for name in POOLS:
        rows = sorted(raw[name], key=lambda l: (int(l["blockNumber"], 16), int(l["logIndex"], 16)))
        d = [l["data"][2:] for l in rows]
        out[name] = {
            "block": [int(l["blockNumber"], 16) - start for l in rows],
            "origin": [index[origin[l["transactionHash"]]] for l in rows],
            "sqrtPriceX96": [str(int(x[128:192], 16)) for x in d],
            "amount0": [str(signed(x[0:64], 256)) for x in d],
            "amount1": [str(signed(x[64:128], 256)) for x in d],
            "liquidity": [str(int(x[192:256], 16)) for x in d],
        }
    # The price each pool stood at before the window: the first swap's starting point is the
    # previous swap's end, so read it from the last swap before `start`.
    for name, pool in POOLS.items():
        before = logs(pool, start - 999, start - 1)
        if not before:
            sys.exit(f"{name}: no swap in the 999 blocks before the window")
        out[name]["startSqrtPriceX96"] = str(int(before[-1]["data"][2:][128:192], 16))

    json.dump(out, open(OUT, "w"))
    print(f"wrote {OUT}: {sum(len(out[n]['block']) for n in POOLS)} swaps, {len(addresses)} distinct senders", file=sys.stderr)


if __name__ == "__main__":
    main()
