// Hookstream demo core: ABI codec, JSON-RPC client, contract client, fixture curve shapes, the
// display maths and the recorded story. Shared by the page and record.mjs. No dependencies.
// Fixture shapes only; no pricing strategy lives here.

export const WAD = 10n ** 18n;
const PPM = 1_000_000n;
const WORD = 64; // hex chars per 32-byte word

// ---------------------------------------------------------------- ABI codec
const isDynamic = (p) =>
  p.type === "bytes" || p.type === "string" || p.type.endsWith("[]") ||
  (p.type === "tuple" && p.components.some(isDynamic));

const elem = (p) => ({ ...p, type: p.type.slice(0, -2) });
const word = (n) => {
  let v = BigInt(n);
  if (v < 0n) v = (1n << 256n) + v;
  return v.toString(16).padStart(WORD, "0");
};

function encodeOne(p, v) {
  if (p.type.endsWith("[]")) {
    const items = v.map(() => elem(p));
    return word(v.length) + encodeParams(items, v);
  }
  if (p.type === "tuple") {
    const values = Array.isArray(v) ? v : p.components.map((c) => v[c.name]);
    return encodeParams(p.components, values);
  }
  if (p.type === "address") return word(BigInt(v));
  if (p.type === "bool") return word(v ? 1 : 0);
  if (p.type === "bytes32") return v.replace(/^0x/, "").padEnd(WORD, "0");
  if (/^u?int\d*$/.test(p.type)) return word(v);
  throw new Error(`unsupported ABI type ${p.type}`);
}

export function encodeParams(params, values) {
  const heads = [];
  const tails = [];
  let tailBytes = params.reduce((n, p) => n + (isDynamic(p) ? 32 : staticSize(p)), 0);
  params.forEach((p, i) => {
    const body = encodeOne(p, values[i]);
    if (isDynamic(p)) {
      heads.push(word(tailBytes));
      tails.push(body);
      tailBytes += body.length / 2;
    } else heads.push(body);
  });
  return heads.join("") + tails.join("");
}

const staticSize = (p) =>
  p.type === "tuple" ? p.components.reduce((n, c) => n + staticSize(c), 0) : 32;

function readWord(hex, at) {
  return BigInt("0x" + hex.slice(at * 2, at * 2 + WORD));
}

// Static values only; decodeParams handles arrays and dynamic tuples.
function decodeOne(p, hex, at) {
  if (p.type === "tuple") {
    const values = decodeParams(p.components, hex, at);
    return Object.fromEntries(p.components.map((c, i) => [c.name, values[i]]));
  }
  const raw = readWord(hex, at);
  if (p.type === "address") return "0x" + raw.toString(16).padStart(40, "0");
  if (p.type === "bool") return raw === 1n;
  if (p.type === "bytes32") return "0x" + raw.toString(16).padStart(WORD, "0");
  const m = /^(u?)int(\d*)$/.exec(p.type);
  if (m) {
    // Signed values arrive sign-extended to 256 bits.
    if (m[1] === "u") return raw;
    return raw >= 1n << 255n ? raw - (1n << 256n) : raw;
  }
  throw new Error(`unsupported ABI type ${p.type}`);
}

// `base` is the byte offset of this parameter block; dynamic members use offsets relative to it.
export function decodeParams(params, hex, base = 0) {
  const out = [];
  let at = base;
  for (const p of params) {
    if (isDynamic(p) && !p.type.endsWith("[]") && p.type !== "tuple") {
      throw new Error(`unsupported dynamic type ${p.type}`);
    }
    if (p.type.endsWith("[]")) {
      const start = base + Number(readWord(hex, at));
      const n = Number(readWord(hex, start));
      out.push(decodeParams(Array.from({ length: n }, () => elem(p)), hex, start + 32));
      at += 32;
    } else if (p.type === "tuple" && isDynamic(p)) {
      const start = base + Number(readWord(hex, at));
      const values = decodeParams(p.components, hex, start);
      out.push(Object.fromEntries(p.components.map((c, i) => [c.name, values[i]])));
      at += 32;
    } else {
      out.push(decodeOne(p, hex, at));
      at += staticSize(p);
    }
  }
  return out;
}

// ---------------------------------------------------------------- RPC
export class Rpc {
  constructor(url) { this.url = url; this.id = 0; }
  async call(method, params = []) {
    const res = await fetch(this.url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: ++this.id, method, params }),
    });
    const body = await res.json();
    if (body.error) {
      const e = new Error(body.error.message || "rpc error");
      e.data = body.error.data;
      throw e;
    }
    return body.result;
  }
}

const jsonSafe = (_, v) => (typeof v === "bigint" ? v.toString() : v);
const MAX128 = (1n << 128n) - 1n;
const MAX256 = (1n << 256n) - 1n;

// ---------------------------------------------------------------- contract client
export const KEEP = 0;
export const RECENTER = 1;

export class Demo {
  constructor(rpc, abi, deployment) {
    this.rpc = rpc;
    this.abi = abi;
    this.d = deployment;
    this.pools = { A: deployment.poolA, B: deployment.poolB };
    if (deployment.poolC) this.pools.C = deployment.poolC;
  }

  names() { return Object.keys(this.pools); }

  data(name, args) {
    const f = this.abi.functions[name];
    return f.selector + encodeParams(f.inputs, args);
  }

  // `block` is "latest" or a block number: a node that keeps history answers for past blocks too.
  async view(name, to, args, from, block = "latest") {
    const tag = typeof block === "number" ? "0x" + block.toString(16) : block;
    const out = await this.rpc.call("eth_call", [{ to, data: this.data(name, args), ...(from && { from }) }, tag]);
    const values = decodeParams(this.abi.functions[name].outputs, out.slice(2));
    return values.length === 1 ? values[0] : values;
  }

  async send(name, to, args, from) {
    const hash = await this.rpc.call("eth_sendTransaction", [{ from, to, data: this.data(name, args) }]);
    for (let i = 0; i < 200; i++) {
      const r = await this.rpc.call("eth_getTransactionReceipt", [hash]);
      if (r) {
        if (r.status !== "0x1") throw new Error(`${name} reverted (${hash})`);
        return { hash, block: Number(r.blockNumber), gas: Number(r.gasUsed) };
      }
      await new Promise((ok) => setTimeout(ok, 50));
    }
    throw new Error(`${name} not mined`);
  }

  accounts() { return this.rpc.call("eth_accounts"); }

  async snapshot(name, block = "latest") {
    const id = this.pools[name];
    const s = await this.view("HookstreamCurveLens.read", this.d.lens, [this.d.hook, id, this.d.router], undefined, block);
    const st = s.state;
    const base0 = st.baseIsCurrency0;
    return {
      name, id,
      block: Number(s.blockNumber),
      timestamp: Number(s.timestamp),
      configured: st.configured,
      maker: st.maker,
      keeper: st.keeper,
      baseIsCurrency0: base0,
      baseStock: base0 ? st.stock0 : st.stock1,
      quoteStock: base0 ? st.stock1 : st.stock0,
      z: st.effectiveZ,
      nonce: st.nonce,
      modelVersion: st.modelVersion,
      controlEpoch: st.controlEpoch,
      validUntil: Number(st.anchor.validUntil),
      paused: st.anchor.paused,
      maxModelAge: Number(st.risk.maxModelAge),
      maxBaseTrade: st.risk.maxBaseTrade,
      controls: st.controls,
      bids: s.bids,
      asks: s.asks,
      key: st.key,
    };
  }

  // Taker buy of base: input quote. zeroForOne is true when quote is currency0.
  async quote(snap, buy, baseAmount) {
    const zeroForOne = buy ? !snap.baseIsCurrency0 : snap.baseIsCurrency0;
    const exactInput = !buy; // buy: exact base out; sell: exact base in
    const q = await this.view("HookstreamCurveLens.quote", this.d.lens,
      [this.d.hook, snap.id, this.d.router, zeroForOne, exactInput, baseAmount]);
    return { zeroForOne, exactInput, q };
  }

  // What the taker pays (buy) or receives (sell) at this pool, or undefined when the hook won't quote.
  async price(snap, buy, baseAmount) {
    try { const { q } = await this.quote(snap, buy, baseAmount); return buy ? q.takerIn : q.takerOut; }
    catch { return undefined; }
  }

  // The demo's stand-in for a router. Splits the order across the pools with splitOrder (best
  // price first), then asks the hook's lens for the exact amount of every part. A pool whose
  // quote has lapsed, or that refuses its part, is left out and the order is split again.
  async route(buy, size) {
    const pools = {};
    for (const name of this.names()) {
      const snap = await this.snapshot(name);
      if (snap.paused || snap.validUntil <= snap.timestamp) continue;
      pools[name] = { snap, model: snap, z: num(snap.z), max: num(snap.maxBaseTrade) };
    }
    while (Object.keys(pools).length) {
      const legs = splitOrder(pools, buy, size);
      if (!legs) return null;
      let total = 0n, refused = null;
      for (const leg of legs) {
        leg.snap = pools[leg.maker].snap;
        leg.quoted = await this.price(leg.snap, buy, toRaw(leg.size));
        if (leg.quoted === undefined) { refused = leg.maker; break; }
        total += leg.quoted;
      }
      if (!refused) return { buy, size, legs, total };
      delete pools[refused];
    }
    return null;
  }

  // The whole order in one transaction: one router call that carries every maker's part, each
  // with the hook's quote as its limit. The quotes are read again here, on the state the call
  // will meet.
  async fill(route, from) {
    const parts = [], legs = [];
    let way = null;
    for (const leg of route.legs) {
      const amount = toRaw(leg.size);
      const { zeroForOne, exactInput, q } = await this.quote(leg.snap, route.buy, amount);
      if (way && way.zeroForOne !== zeroForOne) throw new Error("the makers' pools do not hold the pair the same way round");
      way = { zeroForOne, exactInput };
      const quoted = route.buy ? q.takerIn : q.takerOut;
      parts.push({ key: leg.snap.key, amount, limit: quoted });
      legs.push({ maker: leg.maker, size: leg.size, quoted });
    }
    const tx = await this.send("DemoSplitRouter.swapSplit", this.d.router, [parts, way.zeroForOne, way.exactInput], from);
    return { legs, tx: tx.hash, gas: tx.gas };
  }

  // Whether a visitor's own wallet can swap here: the try-it router is deployed and every pool
  // names the open demo keeper, which re-arms a lapsed quote inside the visitor's transaction.
  tryReady(snaps) {
    return !!this.d.tryIt && !!this.d.openKeeper && snaps.length > 0 && snaps.every((s) => same(s.keeper, this.d.openKeeper));
  }

  // The split for a visitor's swap. Unlike route(), a pool whose quote has lapsed stays in: the
  // try-it router re-arms it. One eth_call to its `preview` re-arms inside the simulation and
  // returns the hook's own quote for every part, so nothing here is priced by the page.
  async routeTry(buy, size) {
    const pools = {};
    for (const snap of await Promise.all(this.names().map((name) => this.snapshot(name)))) {
      const name = snap.name;
      if (snap.paused || !same(snap.keeper, this.d.openKeeper)) continue;
      pools[name] = { snap, model: snap, z: num(snap.z), max: num(snap.maxBaseTrade) };
    }
    while (Object.keys(pools).length) {
      const legs = splitOrder(pools, buy, size);
      if (!legs) return null;
      const base0 = pools[legs[0].maker].snap.baseIsCurrency0;
      const zeroForOne = buy ? !base0 : base0, exactInput = !buy; // buy: exact base out; sell: exact base in
      const part = (l) => ({ key: pools[l.maker].snap.key, amount: toRaw(l.size), limit: 0n });
      const ask = async (some) => {
        try { return await this.view("DemoTryItRouter.preview", this.d.tryIt, [some.map(part), zeroForOne, exactInput]); }
        catch { return null; }
      };
      const quoted = await ask(legs);
      if (quoted) {
        legs.forEach((l, i) => { l.snap = pools[l.maker].snap; l.quoted = quoted[i]; });
        return { buy, size, legs, total: quoted.reduce((sum, q) => sum + q, 0n), zeroForOne, exactInput };
      }
      let refused = null; // leave out the first pool that will not quote its own part, and split again
      for (const l of legs) if (!(await ask([l]))) { refused = l.maker; break; }
      if (!refused) return null;
      delete pools[refused];
    }
    return null;
  }

  // The call a visitor's wallet sends for that split. Each part's limit is the previewed quote
  // with half a percent of room: a quote that is still live eases back toward the market between
  // the preview and the block the swap lands in. The tokens paid are minted inside the call.
  tryCall(route) {
    const room = (q) => (route.exactInput ? q * 995n / 1000n : q * 1005n / 1000n + 1n);
    const parts = route.legs.map((l) => ({ key: l.snap.key, amount: toRaw(l.size), limit: room(l.quoted) }));
    return { to: this.d.tryIt, data: this.data("DemoTryItRouter.tryIt", [parts, route.zeroForOne, route.exactInput]) };
  }

  // A sent transaction's receipt, once the chain has it (null if it never shows up).
  async receipt(hash, tries = 90, gap = 1000) {
    for (let i = 0; i < tries; i++) {
      const r = await this.rpc.call("eth_getTransactionReceipt", [hash]).catch(() => null);
      if (r) return r;
      await new Promise((ok) => setTimeout(ok, gap));
    }
    return null;
  }

  // Whether this chain's demo router can send a split in one call. A router deployed before
  // DemoSplitRouter has no swapSplit and reverts with no data; this one answers an empty order
  // with its own error.
  async canSplit() {
    try { await this.rpc.call("eth_call", [{ to: this.d.router, data: this.data("DemoSplitRouter.swapSplit", [[], false, false]) }, "latest"]); return true; }
    catch (e) { return typeof e.data === "string" && e.data.length >= 10; }
  }

  // Anvil only: mine first so observedAt is current even after an idle stretch.
  async envelope(snap) {
    if (this.d.chainId === undefined || Number(this.d.chainId) === 31337) await this.rpc.call("evm_mine", []);
    const now = await this.blockTime();
    return {
      poolId: snap.id, nonce: snap.nonce + 1n, expectedModelVersion: snap.modelVersion,
      controlEpoch: snap.controlEpoch, observedAt: BigInt(now), validUntil: BigInt(now + snap.maxModelAge),
      minBase: 0n, maxBase: MAX128, minQuote: 0n, maxQuote: MAX128,
    };
  }

  // Full publication: both sides and every control, one transaction.
  async publishModel(snap, model, mode, from) {
    const target = mode === RECENTER ? snap.baseStock : 0n;
    return this.send("HookstreamCurveHook.publishModel", this.d.hook,
      [snap.id, model.bids, model.asks, model.controls, target, mode, await this.envelope(snap)], from);
  }

  // Fast update: reference price, tilt, extra spread and recovery, without resending the shape.
  async updateReference(snap, controls, mode, from) {
    const target = mode === RECENTER ? snap.baseStock : 0n;
    return this.send("HookstreamCurveHook.updateReference", this.d.hook,
      [snap.id, controls, target, mode, await this.envelope(snap)], from);
  }

  async balances(who) {
    return {
      base: await this.view("MockERC20Decimals.balanceOf", this.d.base, [who]),
      quote: await this.view("MockERC20Decimals.balanceOf", this.d.quote, [who]),
    };
  }

  // Mock tokens with open mint: gives the demo trader a balance and lets the router pull from it.
  async fundTrader(trader) {
    const bal = await this.balances(trader);
    if (bal.base < 50n * WAD) await this.send("MockERC20Decimals.mint", this.d.base, [trader, 100n * WAD], trader);
    if (bal.quote < 150_000n * 10n ** 6n) await this.send("MockERC20Decimals.mint", this.d.quote, [trader, 300_000n * 10n ** 6n], trader);
    for (const token of [this.d.base, this.d.quote]) {
      const allowed = await this.view("MockERC20Decimals.allowance", token, [trader, this.d.router]);
      if (allowed < MAX128) await this.send("MockERC20Decimals.approve", token, [this.d.router, MAX256], trader);
    }
  }

  // A new maker opens their own pool on the same hook: same pair, their own key, inventory and
  // limits. Returns the hook transactions, in order. Token mint and approvals are test-token chores.
  async openMaker(name, from, model, funding = [100, 260_000]) {
    const a = await this.snapshot("A"), hook = this.d.hook;
    const key = { ...a.key, fee: 500n, tickSpacing: 10n };
    const base0 = a.baseIsCurrency0;
    const baseFunding = toRaw(funding[0]), quoteFunding = BigInt(funding[1]) * 10n ** 6n;
    await this.send("MockERC20Decimals.mint", this.d.base, [from, baseFunding], from);
    await this.send("MockERC20Decimals.mint", this.d.quote, [from, quoteFunding], from);
    await this.send("MockERC20Decimals.approve", this.d.base, [hook, MAX256], from);
    await this.send("MockERC20Decimals.approve", this.d.quote, [hook, MAX256], from);
    const args = [key, base0, sqrtPriceX96(num(model.controls.referenceX18), base0)];
    const id = await this.view("HookstreamCurveHook.createPool", hook, args, from);
    const txs = [];
    const step = async (call, callArgs) => txs.push({ call, ...(await this.send(`HookstreamCurveHook.${call}`, hook, callArgs, from)) });
    await step("createPool", args);
    await step("configureRisk", [id, DEMO_RISK]);
    await step("fundPool", base0 ? [id, baseFunding, quoteFunding] : [id, quoteFunding, baseFunding]);
    await step("resumePool", [id]);
    this.pools[name] = id;
    const first = await this.publishModel(await this.snapshot(name), model, RECENTER, from);
    txs.push({ call: "publishModel", ...first });
    return txs.map((t) => ({ call: t.call, tx: t.hash, gas: t.gas }));
  }

  // A maker adds to its own pool until it holds about `want` = [WETH, USDC] (test-token mint,
  // then fundPool). Judged by value, so a pool that has traded since is not topped up twice.
  async topUp(name, from, want) {
    const s = await this.snapshot(name), ref = num(s.controls.referenceX18);
    const have = num(s.baseStock) * ref + Number(s.quoteStock) / 1e6;
    if (have >= 0.9 * (want[0] * ref + want[1])) return null;
    const pos = (x) => (x > 0n ? x : 0n);
    const base = pos(toRaw(want[0]) - s.baseStock), quote = pos(BigInt(want[1]) * 10n ** 6n - s.quoteStock);
    for (const [token, amount] of [[this.d.base, base], [this.d.quote, quote]]) {
      if (!amount) continue;
      await this.send("MockERC20Decimals.mint", token, [from, amount], from);
      if ((await this.view("MockERC20Decimals.allowance", token, [from, this.d.hook])) < amount) await this.send("MockERC20Decimals.approve", token, [this.d.hook, MAX256], from);
    }
    return this.send("HookstreamCurveHook.fundPool", this.d.hook, s.baseIsCurrency0 ? [s.id, base, quote] : [s.id, quote, base], from);
  }

  async blockTime() {
    const b = await this.rpc.call("eth_getBlockByNumber", ["latest", false]);
    return Number(b.timestamp);
  }

  // Anvil time travel, for the recovery clock only.
  async mineAt(timestamp) {
    await this.rpc.call("evm_setNextBlockTimestamp", [timestamp]);
    await this.rpc.call("evm_mine", []);
  }
}

// Mirror of DemoCurvePresets.risk(): the limits a demo maker sets on their own pool.
const DEMO_RISK = {
  maxBaseTrade: 10n * WAD, maxQuoteTrade: 100_000n * 10n ** 6n, maxBaseDepth: 20n * WAD, maxQuoteDepth: 100_000n * 10n ** 6n,
  maxBaseVolume: 100n * WAD, maxQuoteVolume: 1_000_000n * 10n ** 6n, volumeWindow: 60, maxModelAge: 300, minSpreadPpm: 500,
  maxExtraSpreadBid: 10_000, maxExtraSpreadAsk: 10_000, maxRecoveryRate: WAD, maxAbsTiltPpm: 50_000,
  minReferenceX18: 1000n * WAD, maxReferenceX18: 5000n * WAD, maxTargetBaseRaw: 200n * WAD,
};

// PoolKey metadata only (the hook's curve sets the real price): sqrt(quote raw per base raw) in Q96.
function sqrtPriceX96(price, base0) {
  const quoteRaw = BigInt(Math.round(price * 1e6)), baseRaw = 10n ** 18n;
  const ratio = base0 ? (quoteRaw << 192n) / baseRaw : (baseRaw << 192n) / quoteRaw;
  let x = ratio, y = (x + 1n) / 2n;
  while (y < x) { x = y; y = (x + ratio / x) / 2n; }
  return x;
}

// ---------------------------------------------------------------- curve shapes
const dec = (x) => BigInt(Math.round(x * 1e6)) * 10n ** 12n; // decimal -> X18 / raw base
const seg = (l, r, fl, fr) => ({ leftRaw: dec(l), rightRaw: dec(r), leftFactorX18: dec(fl), rightFactorX18: dec(fr) });
// A side from its corner points: [position z in base units, price in bps from the maker's mid].
const side = (pts) => pts.slice(1).map((p, i) => seg(pts[i][0], p[0], 1 + pts[i][1] / 1e4, 1 + p[1] / 1e4));

// The three makers of the recorded story: three strategies, told apart by spread and size.
// Tight quotes closest to the market but only for small size, mid sits further out with a block
// at nearly one price, wide sits furthest out and fills big size at nearly one price. Corner
// points are [position in WETH sold, price in bps from the maker's reference].
export const SHAPES = {
  deep: { label: "Wide spread, big size", blurb: "furthest from the market, nearly one price at any size",
    bids: side([[-10, -9], [10, -5]]), asks: side([[-10, 5], [10, 9]]) },
  tight: { label: "Tight spread, small size", blurb: "closest to the market, best price on the first WETH",
    bids: side([[-10, -39], [-4, -15], [-1, -4.5], [0, -3], [10, 2]]), asks: side([[-10, -2], [0, 3], [1, 4.5], [4, 15], [10, 39]]) },
  mid: { label: "Mid spread, mid size", blurb: "flat out to 2.5 WETH",
    bids: side([[-10, -31], [-2.5, -5.5], [0, -5], [10, 0]]), asks: side([[-10, 0], [0, 5], [2.5, 5.5], [10, 31]]) },
};
// Mirror of contracts/script/curve/DemoCurvePresets.sol, so pools seeded by the forge scripts get a name.
export const PRESETS = {
  reference: { label: "Flat spread", blurb: "the same two prices at any size",
    bids: [seg(-10, 10, 0.9995, 0.9995)], asks: [seg(-10, 10, 1.0005, 1.0005)] },
  tight_preset: { label: "Tight", blurb: "tight at centre, leans with inventory",
    bids: [seg(-10, 10, 0.9987, 1.0007)], asks: [seg(-10, 10, 0.9993, 1.0013)] },
  inventory_skew: { label: "Inventory skew", blurb: "asks pushed out, bids kept close",
    bids: [seg(-10, 10, 0.9987, 1.0007)], asks: [seg(-10, 10, 1.001, 1.003)] },
  piecewise_impact: { label: "Piecewise impact", blurb: "cheap small fills, steeper large fills",
    bids: [seg(-10, 0, 0.9955, 0.9995), seg(0, 1, 0.9995, 0.9996), seg(1, 4, 0.9996, 1.0005), seg(4, 10, 1.0005, 1.0025)],
    asks: [seg(-10, 0, 0.9995, 1.0005), seg(0, 0.5, 1.0005, 1.00055), seg(0.5, 2, 1.00055, 1.001), seg(2, 10, 1.001, 1.005)] },
  defensive: { label: "Defensive", blurb: "extra spread on both sides",
    bids: [seg(-10, 10, 0.9985, 1.0005)], asks: [seg(-10, 10, 0.9995, 1.0015)] },
  recovery: { label: "Recovery", blurb: "sloped, with recovery on",
    bids: [seg(-10, 10, 0.9975, 1.0015)], asks: [seg(-10, 10, 0.9985, 1.0025)] },
};

export function shapeModel(key, reference, controls = {}) {
  const s = SHAPES[key] || PRESETS[key];
  return { bids: s.bids, asks: s.asks,
    controls: { referenceX18: dec(reference), tiltPpm: 0n, extraSpreadBid: 0n, extraSpreadAsk: 0n, recoveryRate: 0n, ...controls } };
}

const sideKey = (s) => s.map((x) => [x.leftRaw, x.rightRaw, x.leftFactorX18, x.rightFactorX18].join(":")).join("|");
// Name a pool's shape if it is one of the fixtures; otherwise it is the maker's own.
export function shapeOf(model) {
  const k = sideKey(model.bids) + "/" + sideKey(model.asks);
  for (const [key, s] of [...Object.entries(SHAPES), ...Object.entries(PRESETS)]) {
    if (sideKey(s.bids) + "/" + sideKey(s.asks) === k) return { key, label: s.label, blurb: s.blurb };
  }
  return { key: null, label: "Own curve", blurb: "a shape this maker published" };
}

// ---------------------------------------------------------------- public testnet deployment
// Mirror of contracts/deployments/curve-demo-1301.json (build.mjs checks the two agree). The page
// reads from it over the public RPC. It sends nothing itself: on the Unichain Sepolia tab a
// visitor's own wallet can send one swap through `tryIt`.
export const TESTNET = {
  chainId: 1301, name: "Unichain Sepolia",
  rpc: "https://sepolia.unichain.org", explorer: "https://sepolia.uniscan.xyz",
  source: "https://github.com/CodexVenturePartners/hookstream",
  hook: "0x9521303F15Dd241286a88e2655088d42424Aa888",
  lens: "0xe6832DF9Afc33c7DA04ED697e42382A3cA21a1CC",
  router: "0x7387E10e6055DE09F4bDDFe22afB5F6c6CC1685b",
  poolA: "0xda2dd8608dea7f8b4f41487a0d00ab0a2b406a375c73a70e2ea97bde28c436ae",
  poolB: "0x033325e74a1cb1c62c7d84ae10befd7e93f0694c5fec4c2e4eaec7e0d44853ff",
  // Uniswap's own contracts on this chain (Uniswap v4 deployments page; checked on chain).
  poolManager: "0x00B036B58a818B1BC34d502D3fE730Db729e62AC",
  universalRouter: "0xf70536B3bcC1bD1a972dc186A2cf84cC6da6Be5D",
  // The try-it path, deployed by contracts/script/curve/DeployDemoTryIt.s.sol (the script prints
  // both; with CREATE2 and a fixed salt they are these for this build). `openKeeper` is the
  // keeper both demo pools must name; `tryIt` is the router a visitor's wallet calls. Until both
  // pools name that keeper on chain, the tab stays read-only, as it was.
  openKeeper: "0x527f383A5E06D83EE0b10E6D7fd4D215696B4Bb9",
  tryIt: "0xe8c615bF8e6fAA18746a4b3f7Bae4fB15f8D2d39",
  // The real transaction Replay ends on; the page plays it back from the chain. `?tx=` overrides it.
  // Sent 2 Dec 2026 by contracts/script/curve/SplitViaUniversalRouter.s.sol (block 69,379,917): one
  // `execute` on Uniswap's Universal Router that buys 12 dWETH, split across both makers.
  proof: "0x2be86d761031756061dde9911a7b3cc4e904c4a8bc557c06daed5c98fdd32766",
};
// The hosted page's row of links (build.mjs --hosted).
export const SITE = { deck: "deck/index.html" };
// What the last public export's own build reported (tools/export_shared_curve.py --verify).
export const RELEASE = { tests: 193, invariantCalls: 100_000 };

// ---------------------------------------------------------------- a real transaction, read back
const ERC20_TRANSFER = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef";
const V4_SWAP = "0x40e9cecb9f5f1f1c5b9c97dec2917b7ee92e57ba5563708daca94dd84ad7112f"; // PoolManager's Swap
const same = (a, b) => typeof a === "string" && typeof b === "string" && BigInt(a) === BigInt(b);

// One swap, read back from the chain it was sent on: the transaction, its receipt, and every demo
// pool one block before it and at its block. Nothing here is recorded; every field comes from the
// node. `t` is a deployment like TESTNET. The checks say what the receipt itself shows: who the
// transaction was sent to, and which contracts logged a swap for which pool.
export async function readProof(rpc, abi, t, hash) {
  const [tx, rc] = await Promise.all([rpc.call("eth_getTransactionByHash", [hash]), rpc.call("eth_getTransactionReceipt", [hash])]);
  if (!tx || !rc) throw new Error(`transaction ${hash.slice(0, 10)}… was not found on ${t.name}`);
  const block = Number(rc.blockNumber), demo = new Demo(rpc, abi, t), names = demo.names();
  const pools = async (b) => Object.fromEntries(await Promise.all(names.map(async (n) => [n, await demo.snapshot(n, b)])));
  const [before, after, head] = await Promise.all([pools(block - 1), pools(block), rpc.call("eth_getBlockByNumber", [rc.blockNumber, false])]);
  const ev = abi.events, from = (log, a) => same(log.address, a);
  const data = (name, log) => {
    const inputs = ev[name].inputs.filter((i) => !i.indexed), values = decodeParams(inputs, log.data.slice(2));
    return Object.fromEntries(inputs.map((i, j) => [i.name, values[j]]));
  };
  const abs = (x) => (x < 0n ? -x : x);
  const legs = [];
  let hookFills = 0;
  for (const n of names) {
    const mine = (name) => rc.logs.find((l) => from(l, t.hook) && l.topics[0] === ev[name].topic && same(l.topics[1], demo.pools[n]));
    const swap = mine("HookSwap"), fill = mine("CurveFill");
    if (!swap || !fill) continue;
    if (same(swap.topics[2], tx.to)) hookFills++;
    const amounts = data("HookSwap", swap), base0 = before[n].baseIsCurrency0;
    legs.push({ maker: n, size: num(data("CurveFill", fill).baseAmount), quoted: abs(base0 ? amounts.amount1 : amounts.amount0) });
  }
  if (!legs.length) throw new Error("that transaction did not fill either demo maker");
  const key = before[legs[0].maker].key, base0 = before[legs[0].maker].baseIsCurrency0;
  const baseToken = base0 ? key.currency0 : key.currency1, quoteToken = base0 ? key.currency1 : key.currency0;
  const moved = (token, who, slot) => rc.logs.filter((l) => from(l, token) && l.topics[0] === ERC20_TRANSFER && same(l.topics[slot], who))
    .reduce((sum, l) => sum + BigInt(l.data), 0n);
  const buy = after[legs[0].maker].z > before[legs[0].maker].z; // the maker sold WETH: the trader bought
  return {
    hash, block, time: Number(head.timestamp), gas: Number(rc.gasUsed), ok: rc.status === "0x1",
    trader: tx.from, to: tx.to,
    viaRouter: same(tx.to, t.universalRouter), // sent to Uniswap's Universal Router
    viaDemo: same(tx.to, t.router) || same(tx.to, t.tryIt), // sent to one of the deployment's own demo routers
    viaTry: same(tx.to, t.tryIt), // the try-it router: a visitor's own swap
    managerSwaps: rc.logs.filter((l) => from(l, t.poolManager) && l.topics[0] === V4_SWAP && same(l.topics[2], tx.to)).length,
    hookFills, // fills the hook logged with the router as the swapper
    buy, size: Number(legs.reduce((sum, l) => sum + l.size, 0).toFixed(6)), legs,
    quoted: legs.reduce((sum, l) => sum + l.quoted, 0n),
    paid: moved(buy ? quoteToken : baseToken, tx.from, 1), received: moved(buy ? baseToken : quoteToken, tx.from, 2),
    makers: names, before, after,
  };
}

// ---------------------------------------------------------------- curve maths (display)
// Price in quote per base at position z, as the hook prices it: reference shifted by tilt,
// scaled by the side's extra spread, times the piece's linear factor at z.
const num = (x) => Number(x) / 1e18;
export function referencePrice(controls) {
  return num(controls.referenceX18) * (1 + Number(controls.tiltPpm) / 1e6);
}
export function sidePrice(model, ask, z) {
  const pieces = ask ? model.asks : model.bids;
  const c = model.controls;
  const scale = ask ? 1 + Number(c.extraSpreadAsk) / 1e6 : 1 - Number(c.extraSpreadBid) / 1e6;
  for (const s of pieces) {
    const l = num(s.leftRaw), r = num(s.rightRaw);
    if (z >= l - 1e-9 && z <= r + 1e-9) {
      const f = num(s.leftFactorX18) + (num(s.rightFactorX18) - num(s.leftFactorX18)) * (z - l) / (r - l);
      return referencePrice(c) * f * scale;
    }
  }
  return null;
}
// Buy walks the ask up from z; sell walks the bid down. Returns quote amount and edge vs mid.
export function integrate(model, buy, z0, size, steps = 200) {
  const mid = num(model.controls.referenceX18);
  let total = 0;
  for (let i = 0; i < steps; i++) {
    const a = buy ? z0 + size * i / steps : z0 - size * i / steps;
    const b = buy ? z0 + size * (i + 1) / steps : z0 - size * (i + 1) / steps;
    const pa = sidePrice(model, buy, a), pb = sidePrice(model, buy, b);
    if (pa === null || pb === null) return null;
    total += (pa + pb) / 2 * size / steps;
  }
  const avg = total / size;
  return { quote: total, avg, edgeBps: (buy ? avg / mid - 1 : 1 - avg / mid) * 1e4,
    marginal: sidePrice(model, buy, buy ? z0 + size : z0 - size) };
}

// How the demo splits an order: in steps of `step` WETH, each step from whichever pool prices it
// best at that pool's position so far. `pools` maps a name to { model, z, max } where max is the
// pool's limit for one trade. Returns [{ maker, size }], or null when the pools cannot fill it.
export function splitOrder(pools, buy, size, step = 0.5) {
  const names = Object.keys(pools), got = Object.fromEntries(names.map((n) => [n, 0]));
  for (let left = size; left > 1e-9;) {
    const x = Math.min(step, left);
    let pick = null, best = 0;
    for (const n of names) {
      const p = pools[n];
      if (got[n] + x > p.max + 1e-9) continue;
      const c = integrate(p.model, buy, p.z + (buy ? got[n] : -got[n]), x, 8);
      if (c && (pick === null || (buy ? c.avg < best : c.avg > best))) { pick = n; best = c.avg; }
    }
    if (pick === null) return null;
    got[pick] += x;
    left -= x;
  }
  return names.filter((n) => got[n] > 0).map((n) => ({ maker: n, size: Number(got[n].toFixed(6)) }));
}

// ---------------------------------------------------------------- the recorded story
// One pair, three makers, one hook. A trader swaps through the demo router. A small swap goes to
// the pool with the best price; a bigger one is split across the pools, best prices first, and
// the whole split goes through in one transaction. Two
// slow trades teach the picture, then a stream of swaps moves the makers' inventories, the market
// jumps and every maker re-quotes, and the stream carries on at the new price. During the streams
// the market also ticks by small amounts and every maker follows it.
export const SIZES = [0.5, 1, 2, 3, 5, 6, 8];
export const BIG = 12; // more than the 10 WETH any one demo maker fills in a trade
// What each story maker keeps in its pool, as [WETH, USDC]. The seed script funds A and B with
// 100 WETH and 260,000 USDC each; the story tops A up and opens C with its own amount, so the
// three pools differ in size as well as in shape.
export const FUNDING = { A: [200, 520_000], B: [100, 260_000], C: [150, 390_000] };
export const toRaw = (size) => BigInt(Math.round(size * 1e6)) * 10n ** 12n;

// What the page needs per pool after each event. The curve itself rides along only when `full`.
const light = (s) => ({ z: s.z, baseStock: s.baseStock, quoteStock: s.quoteStock, nonce: s.nonce,
  reference: s.controls.referenceX18, validUntil: s.validUntil });

export async function capture(demo, event, market, trader, full = false) {
  const pools = {};
  for (const name of demo.names()) {
    const s = await demo.snapshot(name);
    pools[name] = full ? { ...light(s), maker: s.maker, id: s.id, bids: s.bids, asks: s.asks, controls: s.controls } : light(s);
  }
  const wallet = trader ? { address: trader, ...(await demo.balances(trader)) } : null;
  return JSON.parse(JSON.stringify({ event, market, makers: demo.names(), pools, trader: wallet }, jsonSafe));
}

// Small seeded generator, so a recording can be repeated.
function seeded(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// The order flow: side leans against the makers' combined position so inventories wander and
// come back; size is drawn from SIZES. Shared by the recorder and the page's live flow.
// A small market move: 0.3 to 0.9 USDC, leaning back towards `anchor`. Shared the same way.
export function marketTick(rand, market, anchor) {
  const up = rand() < Math.min(0.8, Math.max(0.2, 0.5 - 0.3 * (market - anchor)));
  const by = Math.round((0.3 + 0.6 * rand()) * 10) / 10;
  return Math.round((market + (up ? by : -by)) * 100) / 100;
}

export function nextOrder(rand, netSold) {
  const buy = rand() < Math.min(0.85, Math.max(0.15, 0.5 - 0.05 * netSold));
  return { buy, size: SIZES[Math.floor(rand() * SIZES.length)] };
}

export async function runStory(demo, log = () => {}, seed = 376, tickSeed = 56) {
  const [walletA, trader, walletC] = await demo.accounts();
  const frames = [], rand = seeded(seed), tickRand = seeded(tickSeed);
  let market = 2600, anchor = 2600;
  const push = async (event, full) => {
    frames.push(await capture(demo, event, market, trader, full));
    log(`${event.type}${event.market ? ` ${event.market.from} -> ${event.market.to}` : ""}${event.size ? ` ${event.buy ? "buy" : "sell"} ${event.size}: ${event.legs.map((l) => l.maker + " " + l.size).join(", ")}` : ""}`);
  };
  const trade = async (buy, size, extra = {}) => {
    const route = await demo.route(buy, size);
    if (!route) return;
    const { legs, tx, gas } = await demo.fill(route, trader); // one transaction, however many makers
    await push({ type: "swap", buy, size, legs, quoted: legs.reduce((sum, l) => sum + l.quoted, 0n), tx, gas, ...extra });
  };
  // The market moves to `to` and every maker follows with one fast update.
  const signer = { A: walletA, B: walletA, C: walletC }; // wallet A is maker B's keeper
  const requote = async (to, extra) => {
    const from = market, items = [];
    market = to;
    for (const name of demo.names()) {
      const s = await demo.snapshot(name);
      const tx = await demo.updateReference(s, { ...s.controls, referenceX18: dec(market) }, KEEP, signer[name]);
      items.push({ maker: name, call: "updateReference", tx: tx.hash, gas: tx.gas });
    }
    await push({ type: "requote", market: { from, to }, items, ...extra });
  };
  // A stream of swaps. Before every third one the market ticks by a few tenths of a USDC.
  const flow = async (n, scene, phase) => {
    for (let i = 0; i < n; i++) {
      if (i % 3 === phase) await requote(marketTick(tickRand, market, anchor), { scene, tick: true });
      let net = 0;
      for (const name of demo.names()) net += num((await demo.snapshot(name)).z);
      const o = nextOrder(rand, net);
      await trade(o.buy, o.size, { scene });
    }
  };

  await demo.fundTrader(trader);
  await demo.topUp("A", walletA, FUNDING.A);
  await demo.publishModel(await demo.snapshot("A"), shapeModel("deep", market), RECENTER, walletA);
  await demo.publishModel(await demo.snapshot("B"), shapeModel("tight", market), RECENTER, walletA);
  if (demo.pools.C) await demo.publishModel(await demo.snapshot("C"), shapeModel("mid", market), RECENTER, walletC);
  else await demo.openMaker("C", walletC, shapeModel("mid", market), FUNDING.C);
  await push({ type: "start", scene: 0 }, true);

  // 1. A swap goes to the maker with the best price. `slow` asks the page to take its time.
  await trade(true, 1, { scene: 0, slow: true });
  // 2. A swap bigger than any one maker's limit is split across all three.
  await trade(true, BIG, { scene: 1, slow: true });
  // 3. A stream of swaps: every fill moves a maker's inventory, and with it that maker's prices.
  await flow(16, 2, 0);
  // 4. The market jumps; each maker re-quotes with one fast update.
  anchor = market + 4;
  await requote(anchor, { scene: 3 });
  // 5. The stream carries on at the new price.
  await flow(7, 4, 1);

  return { frames, actors: { trader, makers: { A: walletA, B: demo.d.makerB, C: walletC } } };
}
