# Hookstream

**Prop AMMs, native to Uniswap v4.**

Hookstream is a full prop AMM inside one Uniswap v4 hook: any market maker can launch their own
pool on it, post their own bid and ask curves and reprice every block from a private pricing
engine. Routers integrate and review one hook once, so every maker after that has distribution on
day one.

Submitted to the UHI11 Hookathon, December 2026.

| | |
|---|---|
| Front end: swap against the two testnet makers from your own wallet | https://codexventurepartners.github.io/hookstream/ |
| Deck, with the recorded demo as its last slide | https://codexventurepartners.github.io/hookstream/deck/ |

## The problem

Prop AMMs are market makers quoting on chain from their own pricing engines. On Ethereum they
went from no volume in February 2026 to about 16% of DEX volume in November ($7.70B of $48.15B;
DefiLlama, venues it tags Prop AMM, read 2 December 2026), and almost all of it trades outside
Uniswap.

The way they reach that flow does not scale. Almost every prop AMM is its own contract. Each
maker has to win an integration with every router, on every chain, before it fills a trade. Each
router has to wire up and watch every venue separately. As v4 hooks it is the same story, because
each one is a separate review.

## How it works

Hookstream is one hook with any number of pools and one maker per pool.

```mermaid
flowchart LR
  subgraph Makers
    A[Maker A<br/>own pool, own curve]
    B[Maker B<br/>own pool, own curve]
    C[Maker C<br/>own pool, own curve]
  end
  subgraph V4[Uniswap v4]
    H[Hookstream hook<br/>one contract, no admin]
    PM[PoolManager]
    H <--> PM
  end
  subgraph Routers
    R1[Universal Router]
    R2[Any v4 router]
  end
  A -- curve and price updates --> H
  B --> H
  C --> H
  R1 -- swap --> PM
  R2 -- swap --> PM
```

- **A pool belongs to its maker.** Anyone can create a pool on the hook, and whoever creates it
  is its maker. Only the maker funds it. Nobody else can add liquidity: `beforeAddLiquidity`
  reverts.
- **The maker publishes a curve.** Bid and ask, up to 8 pieces a side, flat or sloped, placed
  around a reference price.
- **A swap is an ordinary v4 swap.** It arrives through the PoolManager. In `beforeSwap` the hook
  prices it along the maker's curve, fills it from the maker's inventory and returns the amounts
  itself. Exact input and exact output both work.
- **One update moves the whole curve.** When the price moves, the maker sends a new reference
  price, a tilt, an extra spread for each side, a recovery rate and a target. The pieces stay
  where they are and the curve moves with the price.
- **Between updates the curve trades by itself.** Each fill moves the quote along the curve. The
  quote then eases back at the maker's recovery rate, with no transaction.
- **Every pool is isolated.** Inventory sits in the PoolManager as ERC-6909 claims and is
  accounted per pool. One maker's pool cannot touch another's inventory, roles or limits.
- **The maker sets the limits and the hook enforces them on every swap.** Trade size, depth,
  rolling volume caps for both tokens, a minimum spread, bounds on both the raw and post-tilt
  reference price, and a quote expiry of at most 300 seconds. A quote that has expired does not
  trade.
- **The hook is immutable and has no owner or admin.** Nobody can pause, change or drain someone
  else's pool. A maker can name a keeper key that sends their updates and a guardian that can
  only stop their pool.

The hook uses four permissions (flags `0x2888`):

| Permission | What the hook does with it |
|---|---|
| `beforeInitialize` | Reverts. A pool is only created through the hook's own `createPool`, which records its maker. |
| `beforeAddLiquidity` | Reverts. The maker's inventory is the only liquidity. |
| `beforeSwap` | Prices the swap on the maker's curve and fills it. |
| `beforeSwapReturnDelta` | Lets the hook return the amounts for the whole swap. |

If Uniswap's protocol fee is switched on for a pool, the hook reads it from the PoolManager and
pays it to the fee controller's Token Jar inside the same swap.

## What a maker does

There is no contract to deploy and nothing to integrate.

| When | Calls | Gas |
|---|---|---|
| Once | `createPool`, `fundPool`, `configureRisk`, `resumePool`: open a pool, fund it, set your own limits and switch it on | |
| When the shape changes | `publishModel`: post the bid and ask curves | 143,712, measured on Unichain Sepolia ([transaction](https://sepolia.uniscan.xyz/tx/0x58af13cb6f355fd0963b235435a3ff9b320e1561b368e5ea21217c00e442701f)) |
| When the price moves | `updateReference`: send the new numbers | about 120,000 (115,585, 121,734 and 119,585 in the demo's recorded run, on a local chain) |

At Unichain mainnet's gas price on 3 December 2026 (0.0015 gwei, plus the data fee for a
700-byte transaction, with ETH at $1,577) an update of 120,000 gas came to about $0.0004. Gas
prices move, so read that as one day's figure.

## How it compares

**A prop AMM as its own contract.** This is how almost all prop AMM volume trades today. It
works, and every new venue is another contract to review and another integration for every
router.

**A hosted shared order book.** HyFi, from UHI9, takes on the same problem. Makers quote to one
off-chain order book and the platform posts that book on chain (hyfi.markets, read 3 December
2026).

**A passive v4 pool.** Anyone can add liquidity and a formula sets the price. Nobody reprices it,
so its price only moves when someone trades against it.

**Hookstream** has no operator in the middle. Each maker owns their pool, funds it and publishes
their own curve on chain, straight to the hook. Nobody's permission is needed to start, and
nobody else can change a maker's pool. To a router it is a Uniswap v4 pool, reached through the
same PoolManager and the same Universal Router.

## Evidence

**Tests.** The offline run is 22 suites and 200 tests, all passing:

    forge test --root contracts --offline --no-match-path 'test/fork/*' -vv

**Isolation.** A random-sequence invariant test checks that one maker's pool can never touch
another maker's inventory, roles or limits: 2,000 runs, 100,000 calls, 0 reverts. A second
invariant test covers settlement and stops across pools with another 100,000 calls.

**Size.** The hook's runtime code is 23,337 bytes against the 24,576-byte limit,
1,239 to spare. The curve math lives in a stateless engine the hook calls.

**Deployed on Unichain Sepolia** (chain 1301), against Uniswap's own v4 contracts there:

| Contract | Address |
|---|---|
| `HookstreamCurveHook` | [`0x558569fA71c8a176B2E364F3A19e8064CDDe6888`](https://sepolia.uniscan.xyz/address/0x558569fA71c8a176B2E364F3A19e8064CDDe6888) |
| `HookstreamCurveMathEngine` | [`0xF7E9B327FDc228431B1C82243e7B97Bdb3A3531f`](https://sepolia.uniscan.xyz/address/0xF7E9B327FDc228431B1C82243e7B97Bdb3A3531f) |
| `HookstreamCurveLens` | [`0x667300544929f68216c13Fc5348feE8Fde210463`](https://sepolia.uniscan.xyz/address/0x667300544929f68216c13Fc5348feE8Fde210463) |
| Demo router | [`0xc508126f1Fa69D90cBb7d098036717EeCC84fb76`](https://sepolia.uniscan.xyz/address/0xc508126f1Fa69D90cBb7d098036717EeCC84fb76) |
| Maker B (demo maker contract) | [`0x73a8A8eC2b60A248764B2F52Cc5B96BB6a1dBC71`](https://sepolia.uniscan.xyz/address/0x73a8A8eC2b60A248764B2F52Cc5B96BB6a1dBC71) |
| Open demo keeper (front-end fixture) | [`0x06717dec8DcC31cEfA9aF74C71CF8eBe2eCCF14b`](https://sepolia.uniscan.xyz/address/0x06717dec8DcC31cEfA9aF74C71CF8eBe2eCCF14b) |
| Try-it router (front-end fixture) | [`0x1DD9cE4c81e8e7E2AB3A609b105a76fD366a7513`](https://sepolia.uniscan.xyz/address/0x1DD9cE4c81e8e7E2AB3A609b105a76fD366a7513) |
| Uniswap v4 PoolManager | [`0x00B036B58a818B1BC34d502D3fE730Db729e62AC`](https://sepolia.uniscan.xyz/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC) |
| Uniswap Universal Router | [`0xf70536B3bcC1bD1a972dc186A2cf84cC6da6Be5D`](https://sepolia.uniscan.xyz/address/0xf70536B3bcC1bD1a972dc186A2cf84cC6da6Be5D) |

The full record is in [`contracts/deployments/curve-demo-1301.json`](contracts/deployments/curve-demo-1301.json).

**A real swap through Uniswap's Universal Router.** One transaction bought 12 test WETH and
filled two makers' pools in the same call, 9.5 from Maker A and 2.5 from Maker B:
[`0x23af084c0b52a54a4b128011456d07a25ccdb4b33b66503a5e1f0310f1bfeb42`](https://sepolia.uniscan.xyz/tx/0x23af084c0b52a54a4b128011456d07a25ccdb4b33b66503a5e1f0310f1bfeb42),
block 69,815,710, 370,396 gas. The recorded demo ends by reading this transaction from the chain.

**Swaps from the front end.** The hosted page sends one transaction per swap. Two live swaps sent
through the try-it router on 7 December 2026: a buy of 2 test WETH filled by both makers
([`0x202120c236ee8193b312c588c9f542377218d01989e7131de1a14e98c0a122ac`](https://sepolia.uniscan.xyz/tx/0x202120c236ee8193b312c588c9f542377218d01989e7131de1a14e98c0a122ac),
block 69,816,142, 493,267 gas) and a sale of 2
([`0xf35642ea388757158a1f72c6fcd66753db687b42d7553acd4619fcb47513a21b`](https://sepolia.uniscan.xyz/tx/0xf35642ea388757158a1f72c6fcd66753db687b42d7553acd4619fcb47513a21b),
block 69,816,144, 443,954 gas).

**The deployed code is this code.** `demo/curve-workbench/check-deployed.py` compares the hook,
the lens and the math engine on Unichain Sepolia with this repository's build, byte for byte:

    (cd contracts && FOUNDRY_PROFILE=shared_curve forge build)
    python3 demo/curve-workbench/check-deployed.py

## Partner integrations

**Unichain.** Hookstream is deployed on Unichain Sepolia and the demo ends on a real transaction
there. Unichain's one-second blocks and low gas are what make the design practical: a maker's
price update is about 120,000 gas, so repricing every block is affordable.

There are no other partner integrations.

## Built during the hookathon, and credits

By commit date, the code in this repository was written between 13 November and 7 December 2026.
The hook, its math engine, the lens and their tests were first committed on 16 November, reworked
on 28 November after a code review, and tightened on 7 December after a multi-model red-team pass
so `validateControls` enforces `[minReferenceX18, maxReferenceX18]` on the post-tilt
`normalizedReference` as well as raw `referenceX18`. The demo page and its scripts were written
between 29 November and 3 December. One test helper,
`contracts/test/mocks/MockERC20Decimals.sol`, is older (February 2026).

Code we did not write, copied unmodified into `contracts/lib` at the exact git commits recorded
in `EXPORT_MANIFEST.json`:

- [Uniswap v4-core](https://github.com/Uniswap/v4-core) at `59d3ecf53afa9264a16bba0e38f4c5d2231f80bc`
  (`v1.0.2`, the commit `v4-periphery` pins): the hook interface, the PoolManager and the types
  and libraries the hook builds on.
- [Uniswap v4-periphery](https://github.com/Uniswap/v4-periphery) at
  `5da22e609fd78c01fb7ddf2a6abb1f2ec7dc2b87` (4 commits after the `1.0.3` tag `60cd9380`;
  upstream `package.json` still lists `"1.0.3"`, and `V4Router` includes multi-hop
  `maxHopSlippage` checks from upstream PR `#497`): `V4Router`, `V4Quoter` and the router
  actions, used by the demo router, the scripts and the tests. Its own dependencies (Permit2 at
  `cc56ad0f`, solmate at `4b47a190`) come with it.
- [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) at
  `fcbae5394ae8ad52d8e580a3477db99814b9d565`: `IERC20`, `SafeERC20` and `Math` in the hook, and
  the ERC-20 used for test tokens.
- [forge-std](https://github.com/foundry-rs/forge-std) at
  `87f3448138b6ee16e33055116b150d37a8cf912f` (`v1.14.0-29-g87f3448`; upstream `package.json`
  lists `"1.14.0"`): the test and script framework.

The demo page uses no third-party libraries.

## Status and limits

- This build has not been externally audited.
- It is on testnet only. The tokens in the demo pools are test tokens.
- No pricing engine runs for the two testnet pools, and a quote there lapses after 300 seconds.
  Both pools name an open demo keeper (`contracts/script/curve/DemoOpenKeeper.sol`), so a swap
  sent from the front end first re-arms each maker's last published curve and price, unchanged.
  That keeps a fixed price alive for as long as anyone asks, which is only acceptable on test
  pools. One `setKeeper` from the maker ends it.
- Each testnet maker's curve spans 10 WETH either side of its target. Swaps in one direction use
  that room up and swaps in the other give it back.
- The demo's recorded run does not show recovery between updates. The tests do.
- Splitting an order across makers is the router's job. The hook prices and fills one pool at a
  time.
- Standard ERC-20s with 6 to 18 decimals only. Rebasing and fee-on-transfer tokens are not
  supported.
- A swap that carries hook data or a custom price limit reverts.
- Makers' pricing engines are their own and are not in this repository. The demo's makers are
  scripted.

## Run it

You need [Foundry](https://book.getfoundry.sh/). The dependencies are already in
`contracts/lib`, so there is no submodule step.

    git clone https://github.com/CodexVenturePartners/hookstream
    cd hookstream
    forge test --root contracts --offline --no-match-path 'test/fork/*' -vv

To try it with nothing installed, open the
[front end](https://codexventurepartners.github.io/hookstream/) with a wallet that holds a little
test ETH on Unichain Sepolia and press Swap. One transaction mints the test tokens you pay with,
re-arms the two makers' quotes, swaps through the hook and sends you what the makers pay out. It
is the hosted build of the demo page (`node demo/curve-workbench/build.mjs --hosted --out <file>`).

To see the recorded run, open [`demo/curve-workbench/index.html`](demo/curve-workbench/index.html)
in a browser. It needs no install and no build.

- It opens on a run recorded on a local chain against the real hook, lens and demo router. Three
  makers quote WETH/USDC through one hook. A 1 WETH swap goes to the maker with the best price. A
  12 WETH swap is split across all three in one transaction. A stream of swaps moves each maker's
  inventory and prices, then the market moves and each maker re-quotes with one
  `updateReference`.
- The run ends on the real Unichain Sepolia transaction above, read from the chain as the page
  plays it.
- To drive it yourself on a local chain, see
  [`demo/curve-workbench/README.md`](demo/curve-workbench/README.md) and
  [`contracts/script/curve/README.md`](contracts/script/curve/README.md).

A fork test under `contracts/test/fork/` runs two makers' pools through Uniswap's Universal
Router on an Arbitrum fork. It needs an RPC URL in `ARBITRUM_MAINNET_RPC_URL` and is not part of
the offline run:

    HOOKSTREAM_SHARED_REQUIRE_FORK=true forge test --root contracts --match-path 'test/fork/*' -vv

A second fork test runs the front end's path against the deployed pools on Unichain Sepolia: a
fresh address buys and sells in one call each. It runs when `UNICHAIN_SEPOLIA_RPC_URL` is set:

    UNICHAIN_SEPOLIA_RPC_URL=https://sepolia.unichain.org forge test --root contracts --match-path 'test/fork/DemoTryIt*' -vv

## License

The source files are marked MIT in their SPDX headers. The dependencies in `contracts/lib` carry
their own licenses.
