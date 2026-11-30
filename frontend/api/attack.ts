import { createPublicClient, http, defineChain, parseEther, encodeFunctionData } from "viem";
import { privateKeyToAccount } from "viem/accounts";

/**
 * Fire a real three-leg sandwich at the live pool and report what the hook did about it.
 *
 * This exists as a server function for one reason: the demo actors' keys cannot ship in a browser
 * bundle. Everything else on the site is a read and runs client-side.
 *
 * ── Why it signs first and publishes in parallel ──────────────────────────────────────────────
 * `SandwichExit` requires the attacker's two legs to share a block *with a third party's trade
 * between them* — that is what separates a sandwich from a round trip. Signing each transaction at
 * send time costs a network round trip apiece and spreads them across blocks, so all three are
 * signed up front and published together with a short stagger to fix arrival order.
 *
 * Co-location is probable, not guaranteed: a public testnet offers no bundle endpoint. The client
 * reports the block each leg actually landed in and says plainly which detector fired. A demo that
 * claimed the strong result regardless of what the chain did would be the exact dishonesty this
 * project was built to correct.
 *
 * ── Why it does not wait for receipts ─────────────────────────────────────────────────────────
 * Publishing takes ~2s; confirmation takes 15-30s. Waiting for all three inside the request would
 * push the function against its execution ceiling for no benefit, and a demo that times out under
 * load is worse than no demo. So this returns the hashes as soon as they are accepted and the
 * browser watches them land — which also lets the UI reveal each leg as it confirms rather than
 * dumping the whole result at once.
 */

export const config = { maxDuration: 60 };

const unichainSepolia = defineChain({
  id: 1301,
  name: "Unichain Sepolia",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: ["https://sepolia.unichain.org"] } },
  testnet: true,
});

const ROUTER = "0x9cD2b0a732dd5e023a5539921e0FD1c30E198Dba" as const;
const DYNAMIC_FEE_FLAG = 8388608;

const ROUTER_ABI = [
  {
    type: "function",
    name: "swapExactTokensForTokens",
    stateMutability: "payable",
    inputs: [
      { name: "amountIn", type: "uint256" },
      { name: "amountOutMin", type: "uint256" },
      { name: "zeroForOne", type: "bool" },
      {
        name: "poolKey",
        type: "tuple",
        components: [
          { name: "currency0", type: "address" },
          { name: "currency1", type: "address" },
          { name: "fee", type: "uint24" },
          { name: "tickSpacing", type: "int24" },
          { name: "hooks", type: "address" },
        ],
      },
      { name: "hookData", type: "bytes" },
      { name: "receiver", type: "address" },
      { name: "deadline", type: "uint256" },
    ],
    outputs: [{ type: "int256" }],
  },
] as const;

/** Best-effort throttle. Serverless instances are not shared, so this is a speed bump, not a lock —
 *  the real protection is that these are testnet funds and each run costs a fraction of a cent. */
let lastRun = 0;
const COOLDOWN_MS = 20_000;

/** First endpoint to answer eth_chainId within 4s. Returns null if none do. */
async function pickEndpoint(urls: string[]): Promise<string | null> {
  for (const url of urls) {
    try {
      const ctl = new AbortController();
      const t = setTimeout(() => ctl.abort(), 4_000);
      const r = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "eth_chainId", params: [] }),
        signal: ctl.signal,
      });
      clearTimeout(t);
      if (!r.ok) continue;
      const j = await r.json();
      if (parseInt(j?.result ?? "0", 16) === unichainSepolia.id) return url;
    } catch {
      // unreachable or too slow from here: try the next one
    }
  }
  return null;
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

/**
 * Vercel runs files in api/ as NODE functions: it calls (req, res) and waits for res to be sent.
 * This handler was written Web-style, returning a Response object that the Node runtime simply
 * discards -- so every request, including a GET that should 405 on the first line, hung until the
 * 60s ceiling and surfaced as FUNCTION_INVOCATION_TIMEOUT. It looked like an RPC problem for three
 * deploy cycles because the timings pointed at the network.
 *
 * The logic below stays Web-style, and the adapter at the bottom of the file translates it.
 */
async function run(req: Request): Promise<Response> {
  if (req.method !== "POST") {
    return Response.json({ error: "POST only" }, { status: 405 });
  }

  const now = Date.now();
  if (now - lastRun < COOLDOWN_MS) {
    return Response.json(
      { error: "cooling down", retryInMs: COOLDOWN_MS - (now - lastRun) },
      { status: 429 }
    );
  }
  lastRun = now;

  const { DEMO_ATTACKER_KEY, DEMO_VICTIM_KEY, HOOK_ADDRESS, TOKEN0, TOKEN1 } = process.env;
  if (!DEMO_ATTACKER_KEY || !DEMO_VICTIM_KEY || !HOOK_ADDRESS || !TOKEN0 || !TOKEN1) {
    return Response.json({ error: "server not configured" }, { status: 500 });
  }

  // Pick an endpoint that actually answers from here, rather than trusting one.
  //
  // sepolia.unichain.org serves a laptop in under a second and does not answer Vercel at all: the
  // function burned its whole 60s budget on two eth_getTransactionCount calls and returned
  // FUNCTION_INVOCATION_TIMEOUT, while the identical code ran fine locally. Datacenter IPs are
  // treated differently, and which provider is unhappy on a given day is not something this demo
  // should depend on.
  //
  // So: probe each candidate with a 4s eth_chainId and take the first that responds. Worst case
  // this costs a few seconds; the alternative is a dead button during judging.
  const rpcUrl = await pickEndpoint([
    ...(process.env.RPC_URL ? [process.env.RPC_URL] : []),
    "https://unichain-sepolia.drpc.org",
    "https://unichain-sepolia-rpc.publicnode.com",
    unichainSepolia.rpcUrls.default.http[0],
  ]);
  if (!rpcUrl) {
    return Response.json({ error: "no reachable rpc endpoint" }, { status: 503 });
  }
  const transport = http(rpcUrl, { timeout: 8_000, retryCount: 1 });
  const publicClient = createPublicClient({ chain: unichainSepolia, transport });

  const attacker = privateKeyToAccount(DEMO_ATTACKER_KEY as `0x${string}`);
  const victim = privateKeyToAccount(DEMO_VICTIM_KEY as `0x${string}`);

  const poolKey = {
    currency0: TOKEN0 as `0x${string}`,
    currency1: TOKEN1 as `0x${string}`,
    fee: DYNAMIC_FEE_FLAG,
    tickSpacing: 60,
    hooks: HOOK_ADDRESS as `0x${string}`,
  };
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 3600);

  // Every step is timed and returned. A 504 tells you nothing about which call hung; this does.
  const t0 = Date.now();
  const marks: Record<string, number> = {};
  const mark = (k: string) => { marks[k] = Date.now() - t0; };

  // ?dry=1 reads nonces and signs, but publishes nothing. Isolates "is the RPC reachable at all"
  // from "did the sends fail", without spending anything.
  // req.url is not guaranteed to be absolute across runtimes, and a crash here would be a worse
  // failure than the one being diagnosed.
  const dry = (() => {
    try {
      return new URL(req.url, "http://x").searchParams.get("dry") === "1";
    } catch {
      return false;
    }
  })();
  const ATTACK = parseEther("2");
  const VICTIM = parseEther("0.1"); // inside the calibrated band, so the victim is not itself flagged

  try {
    const [an, vn] = await Promise.all([
      publicClient.getTransactionCount({ address: attacker.address }),
      publicClient.getTransactionCount({ address: victim.address }),
    ]);
    mark("nonces");

    // Sign all three offline, on the ACCOUNT rather than the wallet client.
    //
    // walletClient.signTransaction still makes a round trip per signature even with every field
    // supplied -- measured at ~270ms each against this endpoint. account.signTransaction is pure
    // local crypto and returns in under 2ms.
    //
    // This previously used prepareTransactionRequest, which looks up chain id and fee data per
    // transaction even when gas is fixed. Together with the client-side signing round trips that is
    // roughly fourteen calls against the public Unichain Sepolia endpoint, and it pushed the
    // function past Vercel's 60s ceiling: the deployed attack button returned
    // FUNCTION_INVOCATION_TIMEOUT while the identical code ran fine locally, because a datacenter
    // IP is throttled harder than a laptop. It is five calls now -- two nonce reads and three
    // sends -- and none of them are avoidable.
    //
    // Fees are hardcoded well above the measured 0.0005 gwei this chain actually charges. 0.05 gwei
    // is a hundred times that, which absorbs any spike, and at ~200k gas a leg still costs about
    // 0.00001 ETH -- the demo wallets fund hundreds of runs.
    const MAX_FEE = 50_000_000n; // 0.05 gwei
    const PRIORITY = 5_000_000n; // 0.005 gwei
    const common = {
      to: ROUTER,
      gas: 900_000n,
      maxFeePerGas: MAX_FEE,
      maxPriorityFeePerGas: PRIORITY,
      chainId: unichainSepolia.id,
      type: "eip1559",
    } as const;

    const [raw1, raw3, raw2] = await Promise.all([
      // Priority fees set the order inside the block, as a real sandwich bot sets it: the
      // front-run tips most, the victim less, the exit least. Without them the sequencer put the
      // victim first, and with no victim between the attacker's legs there is no sandwich.
      attacker.signTransaction({
        ...common,
        maxPriorityFeePerGas: PRIORITY * 3n,
        nonce: an,
        data: encodeSwap(ATTACK, true, attacker.address, poolKey, deadline),
      }),
      attacker.signTransaction({
        ...common,
        maxPriorityFeePerGas: PRIORITY,
        nonce: an + 1,
        data: encodeSwap(ATTACK, false, attacker.address, poolKey, deadline),
      }),
      victim.signTransaction({
        ...common,
        maxPriorityFeePerGas: PRIORITY * 2n,
        nonce: vn,
        data: encodeSwap(VICTIM, true, victim.address, poolKey, deadline),
      }),
    ]);

    mark("signed");

    if (dry) {
      return Response.json({ dry: true, rpc: rpcUrl, nonces: { attacker: an, victim: vn }, marks });
    }

    // Narrative order with a short stagger: the victim must land *between* the attacker's legs, and
    // the attacker's consecutive nonces guarantee the exit cannot execute before the entry.
    // One JSON-RPC batch, in order: front-run, victim, exit. Sent as three requests 50ms apart, the
    // legs landed in one block from a quiet machine but straddled blocks from a busy one (the demo
    // recorder's), because Unichain makes a block a second and the pauses stretched. A batch reaches
    // the node as one message, so nothing on the sending side can spread the legs out.
    const sender = createPublicClient({
      chain: unichainSepolia,
      transport: http(rpcUrl, { timeout: 8_000, retryCount: 0, batch: { batchSize: 3, wait: 10 } }),
    });
    const [h1, h2, h3] = await Promise.all([
      sender.sendRawTransaction({ serializedTransaction: raw1 }),
      sender.sendRawTransaction({ serializedTransaction: raw2 }),
      sender.sendRawTransaction({ serializedTransaction: raw3 }),
    ]);
    mark("published");

    return Response.json({
      marks,
      legs: [
        { role: "front-run", tx: h1 },
        { role: "victim", tx: h2 },
        { role: "exit", tx: h3 },
      ],
    });
  } catch (e) {
    lastRun = 0; // a failed run should not lock the button
    return Response.json(
      { error: e instanceof Error ? e.message : String(e), marks, rpc: rpcUrl },
      { status: 500 }
    );
  }
}

function encodeSwap(
  amountIn: bigint,
  zeroForOne: boolean,
  receiver: `0x${string}`,
  poolKey: {
    currency0: `0x${string}`;
    currency1: `0x${string}`;
    fee: number;
    tickSpacing: number;
    hooks: `0x${string}`;
  },
  deadline: bigint
): `0x${string}` {
  return encodeFunctionData({
    abi: ROUTER_ABI,
    functionName: "swapExactTokensForTokens",
    args: [amountIn, 0n, zeroForOne, poolKey, "0x", receiver, deadline],
  });
}


/** Node-runtime entry point. Translates the Web-style handler above into (req, res). */
export default async function handler(req: any, res: any) {
  try {
    const url = `http://localhost${req.url ?? "/"}`;
    const body =
      req.body === undefined
        ? undefined
        : typeof req.body === "string"
          ? req.body
          : JSON.stringify(req.body);
    const out = await run(
      new Request(url, {
        method: req.method ?? "GET",
        headers: { "content-type": "application/json" },
        ...(req.method === "POST" ? { body: body ?? "{}" } : {}),
      })
    );
    const text = await out.text();
    res.status(out.status);
    res.setHeader("content-type", out.headers.get("content-type") ?? "application/json");
    res.send(text);
  } catch (e) {
    res.status(500).json({ error: e instanceof Error ? e.message : String(e) });
  }
}
