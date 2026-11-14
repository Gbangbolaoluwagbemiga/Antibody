import type { Abi, Address } from "viem";
import { client } from "./chain";

type Call = { address: Address; abi: Abi | readonly unknown[]; functionName: string; args?: readonly unknown[]; value?: bigint };

/**
 * A gas limit with 30% headroom over the estimate.
 *
 * Some wallets send exactly the estimate. On these pools that is not enough often enough to matter:
 * between the estimate and inclusion, other trades move the price and fee counters a vault exit
 * must update, and the first swap in a block also writes the hook's price record. The end-to-end
 * test caught an in-kind exit that ran out of gas by 4,000 units this way. Unused gas is refunded.
 *
 * Estimating here also catches a call that would revert before the wallet ever asks to sign it.
 */
export async function withHeadroom(account: Address, call: Call): Promise<bigint> {
  const estimate = await client.estimateContractGas({ account, ...(call as any) });
  return (estimate * 13n) / 10n;
}
