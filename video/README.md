# Demo video: narration script

Read this straight through in **one take**. Leave a clear **two-second pause** between numbered lines, and no long pause inside a line. The take is split at those pauses into one clip per line, and the screen recording is re-made so each scene lasts exactly as long as you take to say its line. So read at a natural pace, without rushing.

Record in a quiet room, phone or laptop mic about a hand's width away. Any format works (m4a, mp3, wav). Then:

```
DEMO_FUNDER_KEY=0x… video/make.sh path/to/your-take.m4a
```

The final film is exported at 1.2× speed, voice included.

| # | On screen | Say |
|---|---|---|
| 1 | Landing page, full screen. | Hi, my name is Oluwagbemiga, and this is my project submission for the uniswap hookathon. It is called Antibody. |
| 2 | Landing page, scrolling slowly. | Here is the problem. When you hand your liquidity to an active manager on Uniswap, you have no honest way to know whether they helped. |
| 3 | Landing page, scrolling on. | If ETH goes up, the vault goes up, and the manager is paid for a market they did not move. And if the vault prices itself at spot, a single swap can push that price, so someone can deposit cheap, withdraw dear, or inflate the manager's fee. |
| 4 | Click Curated vaults. The vaults page opens. | Antibody fixes this. Every vault is measured against a passive benchmark: its own positions, frozen at the start of each period. The curator is paid only for beating it. |
| 5 | Cursor moves along the leaderboard rows. | These are two live vaults on Unichain Sepolia, run by two different curators. A registry turns each period's result into a score, and the score sets how much capital each vault may take. No votes, and no admin. |
| 6 | Scroll to What protects a depositor. | Nothing is valued at spot. Shares, the benchmark and the fee all use a time-weighted price that the Antibody hook records every block. And the same hook makes a sandwich attack on these pools lose money. |
| 7 | Scroll up, click the Tight vault. | Let's use it. This is the Tight vault: its value, its benchmark, the curator's edge so far, the share price and its capacity, all read live from the chain. |
| 8 | Click Connect wallet and approve in MetaMask, then Get 50,000 tUSDC and confirm in MetaMask. | I connect a fresh MetaMask wallet, and mint some test USDC. |
| 9 | Type 1000, approve, then deposit. Both confirm. | Now I deposit one thousand. My shares are priced at the record, never at spot, so nobody can move the price just before I join. |
| 10 | Scroll to Where the money is, then The price guard. | Here is where the money sits: a concentrated range in the zero point zero five percent pool. And this is the price guard. If any pool moves more than one percent from the record, the vault refuses every deposit, exit and rebalance until the record catches up. |
| 11 | Back to Your position. Exit tab, 25%, Exit to tUSDC. Confirms. | To leave, the app simulates both exits as me. I take a quarter out as USDC. The exit carries a floor half a percent below the simulation, so a front-run makes it revert instead of filling worse. |
| 12 | 25%, Exit in kind. Confirms. | Or I can exit in kind: my slice of both tokens, with no swap at all, so there is nothing to sandwich. |
| 13 | Move curator tab. Approve the migrator, then Move to the Wide vault. Both confirm. | Now say I trust the other curator more. The migrator moves my whole position to the Wide vault in one transaction, as Pool Manager claims. No tokens leave the Pool Manager, and no price moves. |
| 14 | Back to All vaults, open the Wide vault. The balance shows the position. | And here it is, in the Wide vault, worth what it was when it left. |
| 15 | Click Verify. Scroll through the addresses. | Every contract is listed here, and a script in the repository checks each deployed one against its source. |
| 16 | Verify page, scrolling to the limitations. | I also replayed a full day of real mainnet USDC and WETH swaps through these contracts. It found three bugs, all now fixed, and it changed how the hook prices large trades, so ordinary whales are no longer taxed. |
| 17 | Closing card. | Antibody pays curators for skill, not for the market. Curated liquidity where the curator is paid only for beating doing nothing, and nobody can fake the score. Thank you for watching. |

Closing card text (shown, not read separately):

- Active liquidity managers get paid for the market, not for their skill, and spot prices can be pushed.
- *Curated liquidity where the curator is paid only for beating doing nothing, and nobody can fake the score.*
- Thank you for watching.
