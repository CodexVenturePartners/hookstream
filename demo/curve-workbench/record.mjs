#!/usr/bin/env node
// Records the demo story against a seeded local Anvil chain into src/replay.json.
//   node demo/curve-workbench/record.mjs [rpc] [deployment.json] [out.json]
// Defaults: http://127.0.0.1:8545, contracts/deployments/curve-demo-31337.json, src/replay.json.
// Local Anvil only: the story sends from Anvil's unlocked accounts (maker A and keeper of B,
// the trader, and maker C).
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { Demo, Rpc, SIZES, runStory } from "./src/core.js";

const here = dirname(fileURLToPath(import.meta.url));
const rpcUrl = process.argv[2] || "http://127.0.0.1:8545";
const file = process.argv[3] || join(here, "../../contracts/deployments/curve-demo-31337.json");
const out = process.argv[4] || join(here, "src/replay.json");
const deployment = JSON.parse(readFileSync(file, "utf8"));
const abi = JSON.parse(readFileSync(join(here, "src/abi.json"), "utf8"));
const rpc = new Rpc(rpcUrl);
const chainId = Number(await rpc.call("eth_chainId"));
if (chainId !== 31337) throw new Error(`refusing to record on chain ${chainId}: local Anvil only`);

const demo = new Demo(rpc, abi, deployment);
if (!(await demo.canSplit())) throw new Error("this chain's demo router has no swapSplit: deploy and seed a fresh Anvil with script/curve first");
const { frames, actors } = await runStory(demo, (line) => console.log("  " + line));
const replay = {
  schema: 5, // 5: a swap is one transaction; `tx` and `gas` sit on the swap, not on each maker's part
  recordedAt: new Date().toISOString(),
  chainId,
  note: "Recorded on a local Anvil chain: the real hook, lens and demo router, fixture curve shapes, mock tokens.",
  deployment: { hook: deployment.hook, lens: deployment.lens, router: deployment.router,
    base: deployment.base, quote: deployment.quote },
  sizes: SIZES,
  actors,
  frames,
};
writeFileSync(out, JSON.stringify(replay) + "\n");
console.log(`wrote ${frames.length} frames to ${out}`);
