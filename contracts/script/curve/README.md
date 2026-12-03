# Shared curve hook: demo scripts

Public-safe deploy and seed scripts for `HookstreamCurveHook`. Fixture curve shapes and mock
tokens only; no pricing strategy or keeper code. Run from `contracts/` with
`FOUNDRY_PROFILE=shared_curve`, which compiles this folder and not the historical scripts.

| Script | What it does |
|---|---|
| `DeployHookstreamCurve.s.sol` | Deploys the hook through the deterministic CREATE2 deployer at a salt mined for flags `0x2888`, then the lens and the demo router (`DemoSplitRouter`). PoolManager: `POOL_MANAGER`, else Unichain Sepolia's official one on chain 1301, else a fresh one on local Anvil. |
| `SeedTwoMakerDemoPools.s.sol` | Mock dWETH (18) and dUSDC (6). Two pools on the same pair: maker A is the broadcasting wallet; maker B is a `DemoMakerProxy` owned by that wallet, with the wallet as its keeper. Funds both (100 dWETH + 260,000 dUSDC), configures risk and publishes a preset to each. |
| `RefreshDemoQuotes.s.sol` | Republishes both pools. A quote lives at most 300 s (the hook's ceiling), so run it before showing the pools. `PRESET_A` / `PRESET_B` pick shapes; `RECENTER=true` resets z to 0. |
| `SmokeSwapDemoPools.s.sol` | One fill per maker through the demo router at the hook's own quote. |
| `SplitViaUniversalRouter.s.sol` | One swap through Uniswap's own Universal Router, split across both makers: republishes both quotes, then buys `SIZE` dWETH (default 12) in a single `execute` call, one exact-output swap into each pool, paid once and received once. The demo page plays this transaction as its closing step. |

`DemoSplitRouter.sol` is the demo router: `PropAMMDemoRouter`'s single-pool `swap`, plus
`swapSplit`, which sends one order to several makers' pools in one transaction (one unlock, one
swap per pool, the input paid once and the output taken once). The Unichain Sepolia router
listed in `deployments/curve-demo-1301.json` was deployed before it and has `swap` only.

Presets (`DemoCurvePresets.sol`): 0 reference, 1 tight, 2 inventory skew, 3 piecewise impact,
4 defensive, 5 recovery (0.5 dWETH/s: after a 5 dWETH buy the marginal ask goes 15 → 11 → 5 bps
over 10 s). Reference price 2,600 dUSDC per dWETH; every side covers z in [−10, +10] dWETH.

Scripts share `deployments/curve-demo-<chainId>.json`. It is written only by a broadcasting run.

Publishing for a pool is allowed for its maker or its keeper. The scripts publish directly when
the broadcasting wallet is one of the two, and otherwise through the pool's `DemoMakerProxy`,
which only its owner may call. So the wallet that seeded the pools can always refresh both, also
after maker B's keeper has been handed to another address.

`SplitViaUniversalRouter.s.sol` chooses the split itself, in steps of 0.5 dWETH, as the cheapest
total by the hook's own quotes for the router; the router contract only executes it. It gives
the two makers the demo page's story shapes (A wide spread and big size, B tight spread and
small size) at 2,600, both recentred, mints the wallet the dUSDC it needs and approves Permit2.
It reverts unless the wallet ends with exactly `SIZE` more dWETH. `REFRESH=false` keeps the
quotes already on chain; `UNIVERSAL_ROUTER` names the router on a chain other than 1301. The
Universal Router on Unichain Sepolia decodes the five-field swap struct the script sends;
Universal Router 2.1.1 and 2.1.2 take one more field and are covered by the fork suite.

## Local Anvil

```sh
anvil
cd contracts
export FOUNDRY_PROFILE=shared_curve
K=--private-key=0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80  # Anvil dev key 0
for s in DeployHookstreamCurve SeedTwoMakerDemoPools SmokeSwapDemoPools; do
  forge script script/curve/$s.s.sol --rpc-url http://127.0.0.1:8545 $K --broadcast --slow
done
```

Then open `demo/curve-workbench/index.html` and use Live mode (see that README).

## Unichain Sepolia (chain 1301)

Official v4 addresses (Uniswap v4 deployments page, checked on chain): PoolManager
`0x00b036b58a818b1bc34d502d3fe730db729e62ac`, Quoter `0x572B9cDBcd8c2b8F3Fe849B9d250F35284455d7f`,
Universal Router `0xf70536b3bcc1bd1a972dc186a2cf84cc6da6be5d`. RPC `https://sepolia.unichain.org`,
explorer `https://sepolia.uniscan.xyz`.

One funded wallet in a Foundry keystore runs everything (`cast wallet import <name> --interactive`).
Verification uses an Etherscan v2 API key in `ETHERSCAN_API_KEY`.

```sh
cd contracts
export FOUNDRY_PROFILE=shared_curve
R="--rpc-url https://sepolia.unichain.org --account <name> --broadcast --slow"
forge script script/curve/DeployHookstreamCurve.s.sol $R --verify --verifier etherscan --chain 1301
forge script script/curve/SeedTwoMakerDemoPools.s.sol $R
forge script script/curve/SmokeSwapDemoPools.s.sol $R
forge script script/curve/RefreshDemoQuotes.s.sol $R   # before each showing
forge script script/curve/SplitViaUniversalRouter.s.sol $R   # the demo page's closing transaction
```

The closing transaction's hash is the last one in
`broadcast/SplitViaUniversalRouter.s.sol/1301/run-latest.json`. Open the demo page with
`?tx=<hash>` to play it, or set `proof` in `demo/curve-workbench/src/core.js` and rebuild.
