# Hookstream demo

One self-contained page, [index.html](index.html), that shows what the curve hook is for:
professional makers quoting inside a Uniswap v4 pool. A trader makes an ordinary swap. Behind the
pool, each maker has their own pool on the same hook, their own inventory and their own curve.
A small swap goes to the maker with the best price. A bigger one is split across the makers,
best prices first, and the whole split is one transaction.

## What is on screen

- **Swap box (left).** You pay, you receive, one Swap button. Under it: the order's average
  price and how far that is from the market, and a bar showing which makers filled the order
  and how much each.
- **Trades (left, under the box).** A ticker of the swaps as they fill: side, size, average
  price, and the same bar. Each row is one transaction, however many makers filled it.
- **The route (middle).** Every swap runs from the box through the router and the one hook to
  the makers that fill it. A dot travels each part of the route, and each maker's share of the
  order is written where the route enters its row.
- **Makers (right).** One row each. The picture is that maker's depth map: price across (USDC
  per WETH, one axis shared by all rows), WETH available up. Blue is what the maker will buy
  at that price or better, orange is what it will sell, and the dashed line is the market price.
  It is the maker's curve read the way a trader reads it. The bright band is the part of the
  order on screen that this maker fills; the number on the right is that part and its price.
  The three makers are three strategies: a tight spread with small size, a mid spread with mid
  size, and a wide spread with big size. TVL is what that maker's pool holds, both tokens
  valued at the market price: about $520K, $780K and $1.04M in the story.
- **Inventory over time (bottom).** One line per maker, stepping at each fill.

Three things move. A fill takes the band off one side of that maker's picture and adds it to the
other, and the whole picture leans away from the market line: that is the maker's inventory skew.
A market move shifts each maker's whole picture when that maker re-quotes (one transaction
each); until it does, its picture is dimmed and marked "behind the market". The strip keeps the
history.

The page shows the tokens as WETH and USDC. On the local chain and on Unichain Sepolia they are
the demo's own test tokens.

## Replay

Opens by default and needs no chain. It plays a run recorded on a local Anvil chain against the
real hook, lens and demo router (about 90 seconds on Play, which pauses longer between steps
and runs the streams a little slower than stepping by hand):

1. Three makers quote WETH/USDC through one hook. Their pools differ in size: the seed script
   funds A and B with 100 WETH and 260,000 USDC each, the story tops A up to 200 WETH and
   520,000 USDC and opens C with 150 WETH and 390,000 USDC (`FUNDING` in `src/core.js`).
2. A 1 WETH swap goes to the maker with the best price (the tight curve).
3. A 12 WETH swap, more than any one demo maker fills in a trade, is split across all three
   in one transaction.
4. Sixteen swaps of mixed size and direction: every fill moves a maker's inventory, and its
   prices, so the split keeps changing. Before every third swap the market ticks by a few
   tenths of a USDC and each maker follows with one `updateReference`.
5. The market jumps by 4 (2,600.10 to 2,604.10) and each maker re-quotes with one
   `updateReference`.
6. Seven more swaps at the new price, the market still ticking.

The last stream ends on the run's totals as its caption: 25 swaps, one transaction each,
99 WETH traded, $258K. When a transaction hash is set, one more step follows: the closing
transaction (below). The end card reads "Ready for allowlist review and audit" over what stands
behind that, then the hook's address, the transaction, the explorer and the source link.

Keys: `space` plays, `←` `→` step, the number keys jump to a step, `R` restarts, `H` hides the controls,
`T` switches dark and light, `C` puts the mark in the bid and ask colours on the title and end
cards. Address options: `?step=4`, `?play`, `?clean`, `?theme=light`, `?duo`, `?mode=testnet`,
`?mode=live`, `?tx=<hash>`, `?rpc=<url>` (the node the closing step and the Unichain Sepolia tab read).

What the page does and does not show:

- The page plays the router. It splits each order in steps of 0.5 WETH, each step to whichever
  maker prices it best (`splitOrder` in `src/core.js`), asks the hook's lens for the exact amount
  of every part, and sends the whole split in one transaction: one `swapSplit` call on
  `DemoSplitRouter` (`contracts/script/curve/`), which swaps each maker's pool inside a single
  unlock, pays the input once and takes the output once, with the hook's quote as each part's
  limit. It is the same plan Uniswap's Universal Router runs for a split route; the RC3 fork
  suite sends one through the real Universal Router. On Uniswap, choosing the split and sending
  it is the router's job, once the hook is allowlisted.
- The market price is the demo's own scripted number, standing in for the price on other venues:
  small ticks during the streams and one jump of 4. Swaps on the hook do not move it; they move
  each maker's own prices. The hook has no oracle; a maker's keeper moves its reference.
- The order flow is drawn from a seeded generator (sizes 0.5 to 8 WETH; the side leans against
  the makers' combined position). How each swap is shared out is whatever the hook quoted.

## The closing transaction

The replay is a recording. The step after it is not: it reads one transaction from Unichain
Sepolia while you watch and plays it on the same screen.

- **Which transaction.** `proof` in the `TESTNET` block of `src/core.js`, or `?tx=<hash>` on the
  address. With neither, the step is left out and the end card has no transaction line.
- **What it is today.** `proof` holds
  `0x2be86d761031756061dde9911a7b3cc4e904c4a8bc557c06daed5c98fdd32766` (block 69,379,917,
  2 Dec 2026), sent by `contracts/script/curve/SplitViaUniversalRouter.s.sol` (see that README):
  one `execute` call on Uniswap's own Universal Router that bought 12 WETH for 31,223.39 USDC,
  9.5 from maker A and 2.5 from maker B. The headline, the marks and the end card's router line
  follow from what the page reads back, not from this note.
- **To play another one.** Send the script again and put the new hash in `proof`, then rebuild,
  or pass any hash as `?tx=`. The first smoke swap of the 1 Dec deployment
  (`0x730888951f5d3daeb32dccfb2bafac4fdf0e40b2abf3fcd4680bc54108dbeeb9`) is a one-maker swap
  through the demo router: it plays with "Demo router" as the first mark and no router line on
  the end card.
- **What the page reads** (`readProof` in `src/core.js`): the transaction, its receipt, and
  both pools through the lens one block before it and at its block. Nothing about it is stored
  in the page except the hash.
- **What the page shows.** The header names the chain and counts its blocks. The swap plays
  from the pools as they stood one block earlier to how the transaction left them. The strip
  at the bottom has the hash, the block, the gas, and one mark per contract the swap passed
  through, each lit from the receipt's own logs: the transaction's target is the Universal
  Router, the pool manager logged one `Swap` per pool with the router as sender, and the hook
  logged one `HookSwap` and one `CurveFill` per maker. Each maker's fill is the size in its
  `CurveFill`. "You pay" is the USDC that left the trader, "You receive" the WETH that arrived.
- **What it does not show.** The script chose the split, by the hook's own quotes; Uniswap's
  router contract executed it. Choosing a split inside Uniswap's apps is its routing service's
  job, for hooks it has allowlisted. The tokens are the demo's test tokens.

`?rpc=<url>` reads from another node, for a rehearsal on a local fork
(`anvil --fork-url https://sepolia.unichain.org`). The page then says "a dry run on a local
fork" in the title and on the end card, says "not on the explorer" on the strip, and leaves
the transaction line off the end card.

## The end card

"Ready for allowlist review and audit", over up to three checked facts:

- **Deployed code matches the frozen build.** Reproduce it with
  `python3 demo/curve-workbench/check-deployed.py` after a `shared_curve` build: it fetches the
  hook, the lens and the math engine from Unichain Sepolia and compares each with the build's
  artifact, byte for byte, with the values a constructor fills in set to zero on both sides.
- **Uniswap's Universal Router: N makers filled in one transaction.** Shown only when the
  closing transaction loaded, succeeded, went through the router and filled more than one
  maker. Any hash can be passed as `?tx=`: one that did not go through the Universal Router
  plays with that mark unlit, and neither the headline nor the end card names the router.
- **Tests.** `RELEASE` in `src/core.js`: the test count and the invariant calls from the public
  export's own run (`tools/export_shared_curve.py --verify`). Update it if that run changes.

## Unichain Sepolia

Reads the demo pools on chain 1301 through the lens over the public RPC every five seconds: type
a size and the page shows how the order would be split and each pool's live price for its part.
A fill or re-quote that lands on chain moves the picture. Addresses are the `TESTNET` block in
`src/core.js`, a mirror of `contracts/deployments/curve-demo-1301.json`; `build.mjs` refuses to
build if the two disagree.

**Swapping from your own wallet.** Quotes live at most 300 s and nobody runs a pricing engine
for the two test pools, so on their own the rows say "no quote". When both pools name the open
demo keeper (`TESTNET.openKeeper`), the tab offers a swap instead. Connect a browser wallet
(plain EIP-1193; the page asks the wallet to switch to chain 1301, or to add it) and press Swap.
The wallet sends one transaction to the try-it router (`TESTNET.tryIt`), which

1. has the open keeper re-arm each lapsed quote: `updateReference` with the maker's own
   controls, unchanged, so the curve and its price are the ones the maker published;
2. mints the test tokens the order pays with (the tokens have an open `mint`);
3. swaps through the pool manager and the hook, split across the makers, each part with the
   hook's own quote as its limit;
4. sends what the makers paid out to the wallet.

The visitor needs test ETH for gas and nothing else: no tokens and no approvals. The page then
reads that transaction back from the chain and shows it the way the closing step does: the
route, each maker's share, the hash, the block and the gas. Without a wallet the tab still
shows the quote and the curves. If either pool names another keeper, the tab is read-only as
before.

The two contracts are `contracts/script/curve/DemoOpenKeeper.sol` and `DemoTryItRouter.sol`,
deployed and named by `DeployDemoTryIt.s.sol`. They are demo fixtures. The open keeper cannot
change a price, a shape, a target or a limit, and it cannot revive a pool its maker paused,
cancelled or reconfigured, but it does keep a fixed price alive for as long as anyone asks,
which is only acceptable for test pools. A maker takes it away with one `setKeeper`.

A curve reaches a set distance from the maker's target inventory. Visitors' swaps use that room up in one direction and give it back in the other; when a
size does not fit, the page says so.

## Local Anvil (interactive)

1. Seed a local chain with the scripts in `contracts/script/curve/` (see that README).
2. Open `index.html`, choose Local Anvil, paste `contracts/deployments/curve-demo-31337.json`,
   Connect.
3. Press "Set up three makers": maker A tops its pool up to the story's size (`fundPool`),
   makers A and B publish the story's curves and a third maker opens its own pool on the same
   hook from Anvil account 2 (`createPool`, `configureRisk`, `fundPool`, `resumePool`,
   `publishModel`).

Then everything is real on the local chain. Type a size (up to 30 WETH) and press Swap as the
trader (Anvil account 1); the makers' parts go through `DemoSplitRouter` together in one
transaction, each with the hook's quote as its slippage limit. A chain seeded before
`DemoSplitRouter` existed has the older router: the page says so on Connect, and the fix is a
fresh Anvil and the two scripts again. "Start flow" sends a stream of swaps, with the market ticking before every third one. "Market ±4" moves the demo's market
price and has every maker re-quote. This mode refuses any chain other than 31337.

## Rebuild

```sh
python3 demo/curve-workbench/extract-abi.py   # after a shared_curve build; writes src/abi.json
python3 demo/curve-workbench/check-deployed.py # deployed code against that build
node demo/curve-workbench/record.mjs          # freshly seeded Anvil -> src/replay.json
node demo/curve-workbench/build.mjs           # src/* -> index.html
node demo/curve-workbench/build.mjs --hosted --out <file>   # the hosted front end (below)
```

The hosted front end is the same page built to open on Unichain Sepolia and offer nothing else:
no Replay, no Local Anvil, and a row of links at the bottom (`SITE` in `src/core.js` holds the
deck address). It is a second file; `index.html` is not touched.

`src/core.js` holds the ABI codec, RPC client, contract client, the fixture curve shapes (the
three story shapes, and a mirror of `DemoCurvePresets.sol` so seeded pools get a name), the
order split, the recorded story and the testnet addresses. `src/app.js` draws the page and plays the story;
`src/template.html` is the page and its styles. No dependencies and no network fonts; Node 18+
for the tools.
