# Demo video: narration script

Read this straight through in **one take**. Leave a clear **two-second pause** between numbered lines, and no long pause inside a line. The take is split at those pauses into one clip per line, and the screen recording is re-made so each scene lasts exactly as long as you take to say its line. So read at a natural pace, without rushing.

Record in a quiet room, phone or laptop mic about a hand's width away. Any format works (m4a, mp3, wav). Then:

```
DEMO_FUNDER_KEY=0x… video/make.sh path/to/your-take.m4a
```

The final film is exported at 1.1× speed, voice included.

| # | On screen | Say |
|---|---|---|
| 1 | Landing page, full screen. | Hi, I'm Oluwagbemiga, and this is Antibody, my submission for the Uniswap hookathon. |
| 2 | Landing page, scrolling slowly. | Here's the problem it solves. When you hand your liquidity to an active manager on Uniswap, there's no honest way to tell whether they actually helped. |
| 3 | Landing page, scrolling on. | If ETH rises, the vault rises, and the manager gets paid for a market they didn't move. And if a vault prices itself at spot, one swap can push that price, so someone deposits cheap, withdraws dear, or inflates the manager's fee. |
| 4 | Click The attack. Run a live sandwich attack; three legs land in one block, and the closing leg is flagged. | Antibody started as a hook that protects pools, so let me show that first. This fires a real sandwich attack on Unichain, right now: three transactions in one block. The hook catches the attacker's closing trade and charges it the five percent ceiling, paid to the pool's LPs, so the attack loses money. |
| 5 | Click Try it. Drag the trade-size slider; the quote stays at the base fee for an ordinary trader. | Any wallet or router can ask the hook what a trade will pay, live, before sending it. An ordinary trader pays the base fee, even at size. |
| 6 | Click Curated vaults. The vaults page opens. | Now the main event. Antibody uses that same hook to make curated liquidity honest. Every vault is measured against a passive benchmark: its own positions, frozen at the start of each period. The curator is paid only for beating it. |
| 7 | Cursor moves along the three leaderboard rows, ending on Passive. | These are three live vaults on Unichain Sepolia, run by three different curators. Tight re-centres as the price moves, Flow follows the flow lens, and Passive never touches its positions: it is the control the others must beat. A registry turns each period's result into a score, and the score sets how much capital each vault may take. No votes, and no admin. |
| 8 | Scroll to Where the flow is clean; cursor moves along the three pool rows. | This is new. The hook records what share of each pool's last hour of volume it flagged: sandwiches, arbitrage, bursts of outsized trades. A lens ranks the pools by what their clean flow paid LPs, and the Flow curator follows it. Fee APR can't tell those fees apart. |
| 9 | Scroll to What protects a depositor. | Nothing is valued at spot. Shares, the benchmark and the fee all use a time-weighted price that the Antibody hook records every block. And the same hook makes a sandwich attack on these pools lose money. |
| 10 | Scroll up, click the Tight vault. | Let's use it. This is the Tight vault: its value, its benchmark, the curator's edge so far, the share price and its capacity, all read live from the chain. |
| 11 | Click Connect wallet and approve in MetaMask, then Get 50,000 tUSDC and confirm in MetaMask. | I connect a fresh MetaMask wallet, and mint some test USDC. |
| 12 | Type 1000, approve, then deposit. Both confirm. | Now I deposit one thousand. My shares are priced at the record, never at spot, so nobody can move the price just before I join. |
| 13 | Scroll to Where the money is, then The price guard. | Here is where the money sits: a concentrated range in the zero point zero five percent pool. And this is the price guard. If any pool moves more than one percent from the record, the vault refuses every deposit, exit and rebalance until the record catches up. |
| 14 | Back to Your position. Exit tab, 25%, Exit to tUSDC. Confirms. | To leave, the app simulates both exits as me. I take a quarter out as USDC. The exit carries a floor half a percent below the simulation, so a front-run makes it revert instead of filling worse. |
| 15 | 25%, Exit in kind. Confirms. | Or I can exit in kind: my slice of both tokens, with no swap at all, so there is nothing to sandwich. |
| 16 | Move curator tab. Approve the migrator, then Move to the Flow vault. Both confirm. | Now say I trust the other curator more. The migrator moves my whole position to the Flow vault in one transaction, as Pool Manager claims. No tokens leave the Pool Manager, and no price moves. |
| 17 | Back to All vaults, open the Flow vault. The balance shows the position. | And here it is, in the Flow vault, worth what it was when it left. |
| 18 | Click Open a vault. The form is checked against the factory; click Check without sending. | And anyone can become a curator. This page opens a vault through the factory. It checks its vault code against the hash the factory accepts, and runs the call against the chain before you send anything. |
| 19 | Click Verify. Scroll through the addresses. | Every contract is listed here, and a script in the repository checks each deployed one against its source. |
| 20 | Verify page, scrolling to the limitations. | I also replayed a full day of real mainnet swaps through these contracts. It found three bugs, changed how the hook prices large trades, and compared three ways to choose a pool: staying put, chasing APR, and following flow quality. The ERC-4626 test suite caught one more bug. Every one of them is fixed in what you see live. |
| 21 | Closing card. | Antibody pays curators for skill, not for the market. Curated liquidity where the curator is paid only for beating doing nothing, and nobody can fake the score. Thank you for watching. |

Closing card text (shown, not read separately):

- Active liquidity managers get paid for the market, not for their skill, and spot prices can be pushed.
- *Curated liquidity where the curator is paid only for beating doing nothing, and nobody can fake the score.*
- Thank you for watching.

## Pitch for X (about 60 seconds at 1.2×)

The same way: one take, a clear **two-second pause** between numbered lines. Read with energy; this is the one people scroll past or stop for. Then:

```
node video/pitch/build.mjs --from path/to/your-pitch-take.m4a   # needs a demo recording in video/build first
```

| # | On screen | Say |
|---|---|---|
| 1 | Animation: hook | Your liquidity manager is up twelve percent. ETH is up fifteen. They still got paid. |
| 2 | Animation: benchmark | Antibody scores each curator against the vault's own book, frozen at the period start. They're paid only on the gap. |
| 3 | Animation: record | Everything is valued at a price record our v4 hook writes each block. Push the price, and the vault won't trade. |
| 4 | Animation: sandwich | The same hook still stops sandwiches: the closing trade pays up to five percent, so the attack loses money. |
| 5 | Live footage: 03b-attack | Live on Unichain: three legs in one block, and the exit is caught. |
| 6 | Live footage: 05-leaderboard | Live on Unichain: three curators compete, and one never touches its book, as the control. |
| 7 | Live footage: 05b-flow | The hook also scores each pool's flow, and the Flow curator goes where clean flow pays most. |
| 8 | Live footage: 09-deposit | Here's a real MetaMask deposit: one thousand test USDC, priced at the record, never at spot. |
| 9 | Live footage: 13-move | Switching curators takes one transaction, and no swap. |
| 10 | Animation: capacity | Each period's score sets how much a curator may manage. No votes, no admin key. |
| 11 | Live footage: 15-open | Anyone can open a vault and compete, checked against the factory first. |
| 12 | Animation: proof | Two hundred and thirty-seven tests, a real mainnet day replayed, live around the clock. |
| 13 | Closing card | Antibody. Paid for skill, not for the market. |
