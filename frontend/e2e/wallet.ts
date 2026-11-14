import type { Page } from "@playwright/test";
import { createPublicClient, createWalletClient, http, type Address, type Hex } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { unichainSepolia } from "../src/lib/chain";

/**
 * A real wallet for end-to-end tests, injected into the page as `window.ethereum`.
 *
 * The page gets a plain EIP-1193 provider whose every request is handed to this Node process. The
 * key stays here and never enters the page. Reads go to the RPC unchanged and transactions are
 * signed here and broadcast for real, so everything the app does reaches the live chain exactly
 * as it would from a browser wallet.
 *
 * It can also behave like a person: refuse the next request, sit on the wrong network, or wait
 * for an on-screen confirmation before signing (which is what the demo recording uses).
 */
export type PendingTx = { to?: Address; data?: Hex; value?: bigint; label: string };

export class TestWallet {
  readonly account;
  readonly address: Address;
  readonly rpcUrl: string;
  readonly chain = unichainSepolia;
  chainId = unichainSepolia.id;
  connected = false;
  /** Refuse the next transaction as a user pressing "reject" would. */
  rejectNext = false;
  /** Called before signing; return false to reject. The demo uses it to show a confirm step. */
  confirm?: (tx: PendingTx) => Promise<boolean>;
  readonly sent: Hex[] = [];
  readonly wallet;
  readonly pub;
  private page?: Page;

  constructor(privateKey: Hex, rpcUrl = process.env.E2E_RPC_URL || unichainSepolia.rpcUrls.default.http[0]) {
    this.account = privateKeyToAccount(privateKey);
    this.address = this.account.address;
    this.rpcUrl = rpcUrl;
    this.wallet = createWalletClient({ account: this.account, chain: unichainSepolia, transport: http(rpcUrl) });
    this.pub = createPublicClient({ chain: unichainSepolia, transport: http(rpcUrl) });
  }

  async install(page: Page) {
    this.page = page;
    await page.exposeBinding("__abWallet", (_src, method: string, params: unknown[]) => this.handle(method, params));
    await page.addInitScript(PROVIDER);
  }

  /** Move the wallet to another network, as a user switching it in their extension would. */
  async setChain(id: number) {
    this.chainId = id;
    await this.page?.evaluate((hex) => (window as any).ethereum.__emit("chainChanged", hex), `0x${id.toString(16)}`);
  }

  private async handle(method: string, params: unknown[] = []): Promise<{ result?: unknown; error?: { code: number; message: string } }> {
    try {
      switch (method) {
        case "eth_requestAccounts":
          this.connected = true;
          return { result: [this.address] };
        case "eth_accounts":
          return { result: this.connected ? [this.address] : [] };
        case "eth_chainId":
          return { result: `0x${this.chainId.toString(16)}` };
        case "net_version":
          return { result: String(this.chainId) };
        case "wallet_requestPermissions":
          this.connected = true;
          return { result: [{ parentCapability: "eth_accounts" }] };
        case "wallet_getPermissions":
          return { result: this.connected ? [{ parentCapability: "eth_accounts" }] : [] };
        case "wallet_revokePermissions":
          this.connected = false;
          return { result: null };
        case "wallet_switchEthereumChain": {
          const id = parseInt((params[0] as { chainId: string }).chainId, 16);
          if (id !== unichainSepolia.id) return { error: { code: 4902, message: "Unrecognized chain." } };
          setTimeout(() => void this.setChain(id), 0);
          return { result: null };
        }
        case "eth_sendTransaction":
          return { result: await this.send(params[0] as Record<string, string>) };
        default:
          return await this.forward(method, params);
      }
    } catch (e) {
      return { error: { code: -32603, message: e instanceof Error ? e.message : String(e) } };
    }
  }

  private async send(tx: Record<string, string>): Promise<Hex> {
    const pending: PendingTx = {
      to: tx.to as Address,
      data: tx.data as Hex,
      value: tx.value ? BigInt(tx.value) : undefined,
      label: "transaction",
    };
    if (this.chainId !== unichainSepolia.id) throw Object.assign(new Error("Wrong network"), { code: 4901 });
    const refused = this.rejectNext || (this.confirm && !(await this.confirm(pending)));
    if (refused) {
      this.rejectNext = false;
      throw new RejectedError();
    }
    const hash = await this.wallet.sendTransaction({
      to: pending.to,
      data: pending.data,
      value: pending.value,
      gas: tx.gas ? BigInt(tx.gas) : undefined,
    });
    this.sent.push(hash);
    return hash;
  }

  private async forward(method: string, params: unknown[]) {
    const res = await fetch(this.rpcUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    });
    const body = (await res.json()) as { result?: unknown; error?: { code: number; message: string } };
    return body.error ? { error: body.error } : { result: body.result };
  }
}

class RejectedError extends Error {
  code = 4001;
  constructor() {
    super("User rejected the request.");
  }
}

/** The in-page half. Kept dependency-free: it runs before the app's own scripts. */
const PROVIDER = `(() => {
  const listeners = {};
  const provider = {
    isTestWallet: true,
    async request({ method, params }) {
      const r = await window.__abWallet(method, params || []);
      if (r && r.error) {
        const code = /User rejected/.test(r.error.message) ? 4001 : r.error.code;
        const e = new Error(r.error.message);
        e.code = code;
        throw e;
      }
      return r.result;
    },
    on(ev, fn) { (listeners[ev] = listeners[ev] || []).push(fn); return provider; },
    removeListener(ev, fn) { listeners[ev] = (listeners[ev] || []).filter((f) => f !== fn); return provider; },
    __emit(ev, arg) { (listeners[ev] || []).forEach((f) => f(arg)); },
  };
  window.ethereum = provider;
})();`;
