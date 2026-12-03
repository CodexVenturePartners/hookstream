import { Demo, Rpc, KEEP, RECENTER, TESTNET, RELEASE, FUNDING, shapeModel, shapeOf, nextOrder, marketTick, readProof, SITE } from "./core.js";
// ABI, REPLAY and HOSTED are defined by build.mjs ahead of this file. HOSTED is the build that is
// served as the project's front end: it opens on the public testnet and offers nothing else.

// The demo page. A swap box and a trade ticker on the left; every swap runs through the router
// and the one hook to the makers. A small swap goes to the maker with the best price; a bigger
// one is split across the makers, best prices first. Each maker is drawn as a depth map: price
// across, WETH available rising on both sides of the market. The strip below keeps inventory
// over time. Replay plays a recording made on a local chain; the other two modes read a live hook.
// Replay ends on one real swap, read back from the public testnet and played on the same screen.

const $ = (id) => document.getElementById(id);
const n18 = (x) => Number(x) / 1e18;
const usd = (x) => x.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const trim = (x) => String(Number(Number(x).toFixed(4)));
const short = (a) => a.slice(0, 6) + "…" + a.slice(-4);
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
const ease = (k) => (k < 0.5 ? 4 * k * k * k : 1 - Math.pow(-2 * k + 2, 3) / 2);
const esc = (s) => String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;");
const f1 = (x) => x.toFixed(1);
const big = (x) => (x >= 999500 ? "$" + (x / 1e6).toFixed(2) + "M" : "$" + Math.round(x / 1e3) + "K"); // $1.04M, $520K
// What a pool holds, as the page keeps it: WETH and USDC. Its TVL is the two valued at the market.
const stockOf = (p) => ({ base: n18(p.baseStock), quote: Number(p.quoteStock) / 1e6 });
// A frame, or 50 ms if the browser is not painting this tab (a backgrounded pane starves rAF).
const raf = (fn) => {
  let done = false;
  const go = (t) => { if (!done) { done = true; fn(t); } };
  requestAnimationFrame(go);
  setTimeout(() => go(performance.now()), 50);
};
const XBPS = 22;     // half-width of every maker's picture, in bps around the market
const DMAX = 16;     // top of the depth scale, in WETH
const TICK = 2;      // price axis: a label every 2 USDC
const SIZE_MAX = 30; // largest order the swap box takes: three makers, 10 WETH each
const TAPE = 9;      // rows in the trade ticker
// The real swap Replay ends on: the hash in core.js, or `?tx=`. `?rpc=` reads it from another node,
// such as a local fork, and the page then says so instead of naming the public chain.
const QS = new URLSearchParams(location.search);
const PROOF_TX = /^0x[0-9a-fA-F]{64}$/.test(QS.get("tx") || "") ? QS.get("tx") : TESTNET.proof;
const PROOF_RPC = /^https?:\/\//.test(QS.get("rpc") || "") ? QS.get("rpc") : TESTNET.rpc;
const PROOF_PUBLIC = PROOF_RPC === TESTNET.rpc;
const PROOF_CHAIN = PROOF_PUBLIC ? TESTNET.name : `Local fork of ${TESTNET.name}`;
const PROOF_HOST = PROOF_RPC.replace(/^https?:\/\//, "").replace(/\/.*$/, "");

const st = {
  mode: "replay", step: 0, gen: 0, playing: false, playToken: null,
  makers: [], view: {}, // name -> { pts, label, z, ref, flash, flashUntil, ... }
  market: 2600, marketShown: 2600, win: 2600, winHold: false,
  order: null, // { buy, size, legs: {name: {size, px}}, total, lit, phase, fade, base: {name: z} }
  dots: {}, tape: [], hist: [], histCap: 0, tweens: [], fx: [], geo: null, rem: 16, cache: {},
  buy: true, size: 1, demo: null, acct: null, busy: false, swapping: false, flow: false, conn: null,
  proof: null, proofLoad: null, proofOn: false, receipt: "", rc: 0, head: 0, // the real swap, read back
  wallet: null, ethBal: null, tryReady: false, mine: null, mineHtml: "", // a visitor's own swap on the testnet tab
};

// ---------------------------------------------------------------- small engine
function tween(o, key, to, dur) {
  st.tweens = st.tweens.filter((t) => !(t.o === o && t.key === key));
  if (!dur) { o[key] = to; return; }
  st.tweens.push({ o, key, from: o[key], to, t0: performance.now(), dur });
}
const fx = (dur, fn) => st.fx.push({ t0: performance.now(), dur, fn });
async function hold(ms, gen) { await sleep(ms); return st.gen === gen; }
function flash(n, text, ms = 1500) { const v = st.view[n]; if (v) { v.flash = text; v.flashUntil = performance.now() + ms; } }

// Writes only when the value changed, so the per-frame draw stays cheap.
function attr(id, k, val) {
  const key = id + "|" + k;
  if (st.cache[key] === val) return;
  st.cache[key] = val;
  const el = $(id);
  if (el) el.setAttribute(k, val);
}
function html(id, s) {
  if (st.cache[id] === s) return;
  st.cache[id] = s;
  const el = $(id);
  if (el) el.innerHTML = s;
}

// ---------------------------------------------------------------- curves and depth
// A model as corner points: [position in WETH sold, price in bps from the maker's reference].
function shapePts(model) {
  const c = model.controls, sa = 1 + Number(c.extraSpreadAsk) / 1e6, sb = 1 - Number(c.extraSpreadBid) / 1e6;
  const corners = (pieces, s) => {
    const out = [];
    for (const p of pieces) {
      const a = [n18(p.leftRaw), (n18(p.leftFactorX18) * s - 1) * 1e4], b = [n18(p.rightRaw), (n18(p.rightFactorX18) * s - 1) * 1e4];
      const last = out[out.length - 1];
      if (!last || last[0] !== a[0] || Math.abs(last[1] - a[1]) > 1e-9) out.push(a);
      out.push(b);
    }
    return out;
  };
  return { a: corners(model.asks, sa), b: corners(model.bids, sb), ref: n18(c.referenceX18) * (1 + Number(c.tiltPpm) / 1e6) };
}
function at(pts, z) {
  if (z <= pts[0][0]) return pts[0][1];
  for (let i = 1; i < pts.length; i++) {
    if (z <= pts[i][0]) { const a = pts[i - 1], b = pts[i]; return b[0] === a[0] ? b[1] : a[1] + (b[1] - a[1]) * (z - a[0]) / (b[0] - a[0]); }
  }
  return pts[pts.length - 1][1];
}
// One side of a maker's depth from position z outwards: [price, WETH available at that price or
// better]. The same curve, read the way a trader reads it.
function depthPts(v, z, ask) {
  const pts = ask ? v.pts.a : v.pts.b, P = (bps) => v.ref * (1 + bps / 1e4), out = [[P(at(pts, z)), 0]];
  if (ask) { for (const q of pts) if (q[0] > z + 1e-9) out.push([P(q[1]), q[0] - z]); }
  else for (let i = pts.length - 1; i >= 0; i--) if (pts[i][0] < z - 1e-9) out.push([P(pts[i][1]), z - pts[i][0]]);
  return out;
}
// Price to x in a picture `w` wide: the window is the market give or take XBPS.
const priceX = (w, price) => w / 2 + (price / st.win - 1) * 1e4 / XBPS * w / 2;

// ---------------------------------------------------------------- layout
function setMakers(names) {
  if (names.join() === st.makers.join()) return;
  st.makers = [...names];
  $("makers").innerHTML = names.map((n) => `<article class="maker" id="mk-${n}" style="--mc:var(--m${n})">
    <div class="who"><div class="nm"><i></i><b>Maker ${n}</b></div><div class="tag" id="tag-${n}"></div><div class="tvl" id="tvl-${n}"></div><div class="inv" id="inv-${n}"></div></div>
    <div class="plot"><svg id="plot-${n}" aria-hidden="true"></svg></div>
    <div class="px" id="px-${n}"></div></article>`).join("") +
    `<div class="axis"><span class="al">price, USDC per WETH</span><svg id="axis" aria-hidden="true"></svg>` +
    `<span class="key"><span><i class="kb"></i>maker buys</span><span><i class="ka"></i>maker sells</span></span></div>`;
  $("legend").innerHTML = names.map((n) => `<span style="--mc:var(--m${n})"><i></i>Maker ${n}</span>`).join("");
  layout();
}

function layout() {
  st.rem = parseFloat(getComputedStyle(document.documentElement).fontSize) || 16;
  const stage = $("stage").getBoundingClientRect();
  if (!stage.width || !st.makers.length) return;
  const rel = (el) => { const r = el.getBoundingClientRect(); return { x: r.left - stage.left, y: r.top - stage.top, w: r.width, h: r.height }; };
  const g = { w: stage.width, h: stage.height, swap: rel($("swap")), hook: rel($("hook")), row: {}, plot: {} };
  for (const n of st.makers) { g.row[n] = rel($("mk-" + n)); g.plot[n] = rel($("plot-" + n).parentNode); }
  g.x0 = g.swap.x + g.swap.w;
  g.ys = g.swap.y + g.swap.h / 2;
  g.xr = g.x0 + (g.hook.x - g.x0) * 0.5;
  g.dx = (g.hook.x - g.xr) * 0.6;
  const mid = (n) => g.row[n].y + g.row[n].h / 2, r = st.rem;
  const route = $("route");
  route.setAttribute("viewBox", `0 0 ${f1(g.w)} ${f1(g.h)}`);
  route.innerHTML = `<path class="feed" d="M${f1(g.x0)} ${f1(g.ys)}L${f1(g.xr)} ${f1(g.ys)}"/>` +
    st.makers.map((n) => `<path class="lane" id="lane-${n}" style="--mc:var(--m${n})" d="M${f1(g.xr)} ${f1(g.ys)}C${f1(g.xr + g.dx)} ${f1(g.ys)},${f1(g.hook.x - g.dx)} ${f1(mid(n))},${f1(g.hook.x)} ${f1(mid(n))}M${f1(g.hook.x + g.hook.w)} ${f1(mid(n))}L${f1(g.row[n].x)} ${f1(mid(n))}"/>`).join("") +
    `<circle class="node" cx="${f1(g.xr)}" cy="${f1(g.ys)}" r="${f1(0.45 * r)}"/>` +
    (st.proofOn && st.proof && st.proof.viaRouter ? ["Uniswap", "Universal", "Router"] : ["Uniswap v4", "router"]).map((line, j, all) =>
      `<text class="rl" x="${f1(g.xr - 0.2 * r)}" y="${f1(g.ys - (0.65 + 1.1 * (all.length - 1 - j)) * r)}" text-anchor="end">${line}</text>`).join("") +
    st.makers.map((n) => `<text class="la" id="amt-${n}" style="fill:var(--m${n})" text-anchor="middle" x="${f1((g.hook.x + g.hook.w + g.row[n].x) / 2)}" y="${f1(mid(n) - 0.5 * r)}"></text>`).join("") +
    st.makers.map((n) => `<circle class="dot" id="dot-${n}" r="${f1(0.55 * r)}" style="fill:var(--m${n});display:none"/>`).join("");
  for (const n of st.makers) {
    const p = g.plot[n], s = $("plot-" + n);
    p.yb = p.h - 0.45 * r; p.yt = 0.75 * r;
    const Y = (d) => p.yb - d / DMAX * (p.yb - p.yt);
    s.setAttribute("viewBox", `0 0 ${f1(p.w)} ${f1(p.h)}`);
    s.innerHTML = `<path class="gx" id="gx-${n}"/>` +
      [5, 10, 15].map((d) => `<line class="gy" x1="0" x2="${f1(p.w)}" y1="${f1(Y(d))}" y2="${f1(Y(d))}"/>`).join("") +
      `<path class="dbid" id="bid-${n}"/><path class="dask" id="ask-${n}"/>` +
      `<path class="take" id="take-${n}"/>` +
      `<path class="lbid" id="bidl-${n}"/><path class="lask" id="askl-${n}"/>` +
      `<line class="base" x1="0.5" x2="0.5" y1="${f1(p.yt - 0.4 * r)}" y2="${f1(p.yb)}"/>` +
      `<line class="base" x1="0" x2="${f1(p.w)}" y1="${f1(p.yb)}" y2="${f1(p.yb)}"/>` +
      `<line class="mkt" id="mkt-${n}" y1="0" y2="${f1(p.h)}"/>` +
      `<circle class="db" id="db-${n}" cy="${f1(p.yb)}" r="${f1(0.32 * r)}"/><circle class="da" id="da-${n}" cy="${f1(p.yb)}" r="${f1(0.32 * r)}"/>`;
    // the depth scale, in the gutter left of the picture
    s.parentNode.querySelectorAll(".yl").forEach((e) => e.remove());
    s.parentNode.insertAdjacentHTML("beforeend", [5, 10, 15].map((d) => `<span class="yl" style="top:${f1(Y(d))}px">${d} WETH</span>`).join(""));
  }
  const ar = $("axis").getBoundingClientRect();
  g.axis = { w: ar.width, h: ar.height };
  $("axis").setAttribute("viewBox", `0 0 ${f1(ar.width)} ${f1(ar.height)}`);
  const hr = $("hist").getBoundingClientRect();
  g.hist = { w: hr.width, h: hr.height };
  $("hist").setAttribute("viewBox", `0 0 ${f1(hr.width)} ${f1(hr.height)}`);
  st.geo = g;
  st.cache = {};
}

// ---------------------------------------------------------------- drawing
// The price labels every picture shares: round prices inside the window.
function ticks() {
  const lo = st.win * (1 - XBPS / 1e4), hi = st.win * (1 + XBPS / 1e4), out = [];
  for (let t = Math.ceil(lo / TICK) * TICK; t <= hi; t += TICK) out.push(t);
  return out;
}

function drawMaker(n, tk) {
  const v = st.view[n], p = st.geo.plot[n], o = st.order;
  const X = (price) => priceX(p.w, price), Y = (d) => p.yb - Math.min(d, DMAX) / DMAX * (p.yb - p.yt);
  const path = (pts) => pts.map((q, j) => (j ? "L" : "M") + f1(X(q[0])) + " " + f1(Y(q[1]))).join("");
  for (const ask of [true, false]) {
    const pts = depthPts(v, v.z, ask), last = pts[pts.length - 1], x0 = f1(X(pts[0][0]));
    const xe = f1(ask ? Math.max(X(last[0]), p.w + 4) : Math.min(X(last[0]), -4));
    const top = path(pts) + `L${xe} ${f1(Y(last[1]))}`; // past its last corner the maker has no more to give
    attr((ask ? "askl-" : "bidl-") + n, "d", top);
    attr((ask ? "ask-" : "bid-") + n, "d", `${top}L${xe} ${f1(p.yb)}L${x0} ${f1(p.yb)}Z`);
    attr((ask ? "da-" : "db-") + n, "cx", x0);
  }
  const xm = f1(X(st.marketShown));
  attr("mkt-" + n, "x1", xm); attr("mkt-" + n, "x2", xm);
  attr("gx-" + n, "d", tk.map((t) => `M${f1(X(t))} 0V${f1(p.yb)}`).join(""));
  // the order on screen: the part of this maker's depth it takes. A fill lowers the whole side by
  // that much, so the part is the bottom band of the side, as tall as the fill.
  const leg = o && o.lit && o.phase !== "done" && o.legs[n];
  if (leg) {
    const pts = depthPts(v, o.base[n], o.buy), cut = [pts[0]];
    for (let j = 1; j < pts.length; j++) {
      const a = pts[j - 1], b = pts[j];
      if (b[1] <= leg.size + 1e-9) { cut.push(b); continue; }
      const k = (leg.size - a[1]) / (b[1] - a[1]);
      cut.push([a[0] + (b[0] - a[0]) * k, leg.size]);
      break;
    }
    const far = pts[pts.length - 1], xe = f1(o.buy ? Math.max(X(far[0]), p.w + 4) : Math.min(X(far[0]), -4));
    attr("take-" + n, "d", `${path(cut)}L${xe} ${f1(Y(leg.size))}L${xe} ${f1(p.yb)}L${f1(X(cut[0][0]))} ${f1(p.yb)}Z`);
    attr("take-" + n, "class", "take " + (o.buy ? "buy" : "sell"));
    attr("take-" + n, "opacity", (0.8 * o.fade).toFixed(2));
    attr("take-" + n, "visibility", "visible");
  } else attr("take-" + n, "visibility", "hidden");
}

function priceBlock(n, now) {
  const v = st.view[n], o = st.order, leg = o && o.lit && o.legs[n];
  const note = v.stale ? `<small class="late">behind the market</small>` : v.flash && now < v.flashUntil ? `<small>${esc(v.flash)}</small>` : "";
  if (leg) return `<b class="fill">${trim(leg.size)}<i>WETH</i></b><span class="at">at ${usd(leg.px)}</span>${note}`;
  if (v.dead) return `<span class="none">no quote</span>${note}`;
  const a = v.ref * (1 + at(v.pts.a, v.z) / 1e4), b = v.ref * (1 + at(v.pts.b, v.z) / 1e4);
  return `<span class="two"><span class="la">sells at<b>${usd(a)}</b></span><span class="lb">buys at<b>${usd(b)}</b></span></span>${note}`;
}

// Where a swap's dot is, u from 0 to 1: out of the box, through the router and the hook, into
// the maker's picture at the price where that maker starts filling.
function dotAt(u, n) {
  const g = st.geo, row = g.row[n], y = row.y + row.h / 2, p = g.plot[n], v = st.view[n], o = st.order;
  const xe = p.x + Math.max(0, Math.min(p.w, priceX(p.w, v.ref * (1 + at(o.buy ? v.pts.a : v.pts.b, o.base[n]) / 1e4))));
  if (u < 0.15) return [g.x0 + (g.xr - g.x0) * u / 0.15, g.ys];
  if (u < 0.55) {
    const t = (u - 0.15) / 0.4, a = 1 - t, B = (c) => a * a * a * c[0] + 3 * a * a * t * c[1] + 3 * a * t * t * c[2] + t * t * t * c[3];
    return [B([g.xr, g.xr + g.dx, g.hook.x - g.dx, g.hook.x]), B([g.ys, g.ys, y, y])];
  }
  const t = (u - 0.55) / 0.45;
  return [g.hook.x + (xe - g.hook.x) * t, y + (p.y + p.yb - y) * t * t];
}

function drawAxis(tk) {
  const g = st.geo.axis, r = st.rem, y = f1(g.h / 2 + 0.3 * r), xm = priceX(g.w, st.marketShown);
  let out = "";
  for (const t of tk) {
    const x = priceX(g.w, t);
    if (Math.abs(x - xm) > 5.4 * r && x > 1.6 * r && x < g.w - 1.6 * r) out += `<text x="${f1(x)}" y="${y}">${t.toLocaleString("en-US")}</text>`;
  }
  html("axis", out + `<text class="am" x="${f1(Math.max(4.6 * r, Math.min(g.w - 4.6 * r, xm)))}" y="${y}">market ${usd(st.marketShown)}</text>`);
}

function drawHist() {
  const g = st.geo.hist, last = st.hist.length - 1;
  if (!g || last < 0) { html("hist", ""); return; }
  const r = st.rem, cap = Math.max(st.histCap, last, 1), padL = 0.3 * r, padR = 4.2 * r, w = g.w - padL - padR, mid = g.h / 2, top = Math.max(8.5, ...st.hist.flatMap((s) => Object.values(s.inv).map(Math.abs))), k = (g.h / 2 - 0.4 * r) / top;
  const X = (j) => padL + j / cap * w;
  let out = `<line class="zero" x1="0" x2="${f1(g.w)}" y1="${f1(mid)}" y2="${f1(mid)}"/><text class="hl" x="${f1(g.w)}" y="${f1(mid - 0.4 * r)}" text-anchor="end">target</text>`;
  st.hist.forEach((s, j) => {
    if (s.mark) out += `<line class="mm" x1="${f1(X(j))}" x2="${f1(X(j))}" y1="0" y2="${f1(g.h)}"/><text class="hl" x="${f1(X(j) + 0.4 * r)}" y="${f1(0.85 * r)}">market ${usd(s.mark)}</text>`;
  });
  for (const n of st.makers) {
    if (!st.view[n]) continue;
    const y = (j) => mid - k * (j === last ? -st.view[n].z : (st.hist[j].inv[n] ?? 0));
    let d = `M${f1(X(0))} ${f1(y(0))}`;
    for (let j = 1; j <= last; j++) d += `L${f1(X(j))} ${f1(y(j - 1))}L${f1(X(j))} ${f1(y(j))}`;
    out += `<path class="hln" style="--mc:var(--m${n})" d="${d}"/><circle class="hd" style="--mc:var(--m${n})" cx="${f1(X(last))}" cy="${f1(y(last))}" r="${f1(0.3 * r)}"/>`;
  }
  html("hist", out);
}

// How an order was shared out: one bar, a slice per maker.
const splitBar = (legs) => `<span class="split">${st.makers.filter((n) => legs[n]).map((n) => `<i style="flex:${legs[n].size};background:var(--m${n})"></i>`).join("")}</span>`;

function drawSwap() {
  html("go", goLabel());
  html("hint", st.mode === "testnet" ? hintHtml() : "");
  const o = st.order, live = st.mode !== "replay", buy = o ? o.buy : st.buy;
  attr("fields", "class", "fields " + (buy ? "buy" : "sell"));
  html("lQuote", buy ? "You pay" : "You receive");
  html("lBase", buy ? "You receive" : "You pay");
  const total = o && o.lit && o.total != null ? o.total : null;
  html("total", total === null ? `<span class="zero">0</span>` : usd(total));
  const amt = $("amt"), size = o ? o.size : live ? st.size : null;
  amt.readOnly = !live;
  if (document.activeElement !== amt || !live) { const s = size === null ? "" : trim(size); if (amt.value !== s) amt.value = s; }
  attr("go", "class", "go" + (o && o.phase === "press" ? " down" : ""));
  const used = o && o.lit ? st.makers.filter((n) => o.legs[n]) : [];
  const rate = total === null || !used.length ? "" : `<span class="rate"><span><b>${usd(total / o.size)}</b>per WETH</span>` +
    `<span>${(Math.abs(total / o.size / st.market - 1) * 100).toFixed(2)}% from market</span></span>`;
  html("via", !o || !o.lit ? "" : !used.length ? `<span class="none">no quote for this size</span>`
    : rate + splitBar(o.legs) + `<span class="chips">${used.map((n) => `<span><i style="background:var(--m${n})"></i>Maker ${n}<b>${trim(o.legs[n].size)}</b></span>`).join("")}</span>`);
}

function drawTape() {
  html("tape", st.tape.slice(-TAPE).reverse().map((t, j) => `<div class="tr${j === 0 ? " new" : ""}" data-k="${t.k}"><span class="sd">${t.buy ? "Buy" : "Sell"}</span>` +
    `<span class="sz">${trim(t.size)} WETH</span><span class="pr">${usd(t.px)}</span>${splitBar(t.legs)}</div>`).join(""));
}

function draw(now) {
  const chainOn = st.proofOn || st.mode === "testnet";
  html("head", chainOn && st.head ? "block " + st.head.toLocaleString("en-US") : "");
  $("chain").classList.toggle("live", chainOn && st.head > 0); // green once the node has answered
  if (!st.geo) return;
  html("mkt", usd(st.marketShown));
  drawReceipt();
  drawSwap();
  drawTape();
  const o = st.order, tk = ticks();
  for (const n of st.makers) {
    const v = st.view[n];
    if (!v) continue;
    drawMaker(n, tk);
    const leg = o && o.lit && o.legs[n], on = leg && o.phase !== "done";
    attr("mk-" + n, "class", "maker" + (leg ? " win" : "") + (v.stale ? " stale" : ""));
    html("amt-" + n, on ? trim(leg.size) : "");
    html("tvl-" + n, v.base === undefined ? "" : `<span>TVL</span><b>${big(v.base * st.marketShown + v.quote)}</b>`);
    attr("lane-" + n, "class", "lane" + (on ? " lit" : ""));
    attr("lane-" + n, "style", `--mc:var(--m${n})` + (on ? `;stroke-width:${(0.16 + 0.3 * leg.size / o.size).toFixed(2)}rem` : ""));
    html("tag-" + n, esc(v.label).replace(", ", ",<br>"));
    const inv = -v.z;
    html("inv-" + n, `<span>inventory</span><b>${Math.abs(inv) < 0.05 ? "on target" : (inv > 0 ? "+" : "−") + Math.abs(inv).toFixed(1) + " WETH"}</b>`);
    html("px-" + n, priceBlock(n, now));
    const dot = $("dot-" + n), d = st.dots[n];
    if (dot) {
      if (d && o && o.legs[n]) {
        const [x, y] = dotAt(ease(Math.max(0, Math.min(1, (now - d.t0) / d.dur))), n);
        dot.setAttribute("cx", f1(x)); dot.setAttribute("cy", f1(y));
        dot.style.display = "";
      } else dot.style.display = "none";
    }
  }
  drawAxis(tk);
  drawHist();
}

let lastT = performance.now();
function tick() {
  const now = performance.now(); // one clock for everything; a frame timestamp can lag it
  const dt = Math.min(0.1, Math.max(0, (now - lastT) / 1000));
  lastT = now;
  for (const t of st.tweens) { const k = Math.max(0, Math.min(1, (now - t.t0) / t.dur)); t.o[t.key] = t.from + (t.to - t.from) * ease(k); t.end = k >= 1; }
  st.tweens = st.tweens.filter((t) => !t.end);
  for (const f of st.fx) { const k = Math.max(0, Math.min(1, (now - f.t0) / f.dur)); f.fn(k); f.end = k >= 1; }
  st.fx = st.fx.filter((f) => !f.end);
  if (!st.winHold) st.win += (st.marketShown - st.win) * Math.min(1, dt * 1.4);
  try { draw(now); } catch (e) { console.error(e); }
  raf(tick);
}

// ---------------------------------------------------------------- replay
const FR = REPLAY.frames;
const SWAP_TITLES = {
  0: "A swap goes to the maker with the best price.",
  1: "A bigger swap is split across the makers, best prices first, in one transaction.",
  2: "Every fill moves a maker's inventory, and its prices.",
  4: "Trading carries on at the new price.",
};
const SLOW = { see: 1100, quote: 2000, press: 350, fly: 900, fill: 900, rest: 900 };
const FAST = { see: 0, quote: 520, press: 130, fly: 430, fill: 380, rest: 140 };
// Play gives the run more room than stepping by hand: stream swaps a little slower, and a longer
// pause after every beat (the `hold` of each step, which only Play waits for).
const FAST_PLAY = { see: 0, quote: 650, press: 140, fly: 470, fill: 420, rest: 220 };
const PAUSE = { title: 3200, start: 4500, swap: 2600, split: 3400, stream: 2600, requote: 2000, total: 3600, proof: 5000 };
// What the recorded run added up to: the caption its last stream ends on.
const RUN_TOTAL = (() => {
  const sw = FR.filter((f) => f.event.type === "swap").map((f) => f.event);
  return `${sw.length} swaps, one transaction each: ${trim(sw.reduce((sum, e) => sum + e.size, 0))} WETH traded, ${big(sw.reduce((sum, e) => sum + Number(e.quoted) / 1e6, 0))}.`;
})();
// The closing step's headline. It names the Universal Router only once the transaction has been
// read back and did go through it (the hash may be any transaction, also through `?tx=`).
const proofTitle = (p) => (PROOF_PUBLIC ? `A real swap on ${TESTNET.name}` : `A dry run on a local fork of ${TESTNET.name}`) +
  (p && p.viaRouter ? ", through Uniswap's Universal Router." : ".");
const STEPS = (() => {
  const out = [{ card: "title", hold: PAUSE.title }, { kind: "start", frame: 0, hold: PAUSE.start, title: "Three makers quote WETH/USDC through one Uniswap v4 hook." }];
  for (let i = 1; i < FR.length; i++) {
    const e = FR[i].event, last = out[out.length - 1], stream = e.type === "swap" || e.tick;
    if (stream && last.kind === "swap" && last.scene === e.scene) last.frames.push(i); // a market tick rides inside its stream
    else if (stream) out.push({ kind: "swap", scene: e.scene, frames: [i], slow: !!e.slow, title: SWAP_TITLES[e.scene] || SWAP_TITLES[2],
      hold: !e.slow ? PAUSE.stream : e.scene === 1 ? PAUSE.split : PAUSE.swap });
    else if (e.type === "requote") out.push({ kind: "requote", frame: i, hold: PAUSE.requote, title: "The market moves. Each maker re-quotes in one transaction." });
  }
  const last = out[out.length - 1];
  if (last.kind === "swap") { last.last = true; last.hold = PAUSE.total; } // ends on the run's totals
  if (PROOF_TX) out.push({ kind: "proof", hold: PAUSE.proof, title: proofTitle(null) });
  out.push({ card: "end", hold: 0 });
  return out;
})();
const lastFrame = (s) => (s.frames ? s.frames[s.frames.length - 1] : s.frame);
function frameBefore(i) {
  for (let j = i - 1; j >= 0; j--) if (!STEPS[j].card) return lastFrame(STEPS[j]);
  return 0;
}
const invOf = (f) => Object.fromEntries(f.makers.map((n) => [n, -n18(f.pools[n].z)]));
// A recorded swap as the page shows it: each maker's part and the price that part filled at.
function legsOf(ev) {
  const legs = {};
  for (const l of ev.legs) legs[l.maker] = { size: l.size, px: Number(l.quoted) / 1e6 / l.size };
  return legs;
}
const tapeRow = (k, buy, size, total, legs) => ({ k, buy, size, px: total / size, legs });
const tapeUpTo = (i) => FR.slice(1, i + 1).map((f, j) => ({ f, j })).filter((x) => x.f.event.type === "swap")
  .map(({ f, j }) => tapeRow(j, f.event.buy, f.event.size, Number(f.event.quoted) / 1e6, legsOf(f.event)));
function histUpTo(i) {
  const h = [{ inv: invOf(FR[0]) }];
  for (let j = 1; j <= i; j++) {
    const e = FR[j].event;
    if (e.type === "swap") h.push({ inv: invOf(FR[j]) });
    else if (e.type === "requote" && !e.tick) h[h.length - 1].mark = e.market.to;
  }
  return h;
}

function showFrame(i) {
  const f0 = FR[0], f = FR[i];
  setMakers(f.makers);
  st.tweens = []; st.fx = []; st.order = null; st.dots = {}; st.winHold = false;
  for (const n of f.makers) {
    st.view[n] = { pts: shapePts(f0.pools[n]), label: shapeOf(f0.pools[n]).label, z: n18(f.pools[n].z), ref: n18(f.pools[n].reference), ...stockOf(f.pools[n]) };
  }
  st.market = st.marketShown = st.win = f.market;
  st.hist = histUpTo(i);
  st.tape = tapeUpTo(i);
  st.histCap = FR.filter((x) => x.event.type === "swap").length;
}

async function playSwap(f, T, gen) {
  const ev = f.event, legs = legsOf(ev), total = Number(ev.quoted) / 1e6;
  st.order = { buy: ev.buy, size: ev.size, legs, total, lit: !T.see, phase: "quote", fade: 1,
    base: Object.fromEntries(st.makers.map((n) => [n, st.view[n].z])) };
  if (T.see) { if (!(await hold(T.see, gen))) return false; st.order.lit = true; } // the order first, then how it is shared out
  if (!(await hold(T.quote, gen))) return false;
  st.order.phase = "press";
  if (!(await hold(T.press, gen))) return false;
  st.order.phase = "fly";
  const t0 = performance.now();
  st.dots = Object.fromEntries(Object.keys(legs).map((n) => [n, { t0, dur: T.fly }]));
  if (!(await hold(T.fly, gen))) return false;
  st.dots = {};
  st.order.phase = "fill";
  st.hist.push({ inv: invOf(f) });
  st.tape.push(tapeRow(st.tape.length, ev.buy, ev.size, total, legs));
  for (const n of Object.keys(legs)) { tween(st.view[n], "z", n18(f.pools[n].z), T.fill); Object.assign(st.view[n], stockOf(f.pools[n])); }
  tween(st.order, "fade", 0, T.fill);
  if (!(await hold(T.fill, gen))) return false;
  st.order.phase = "done";
  return hold(T.rest, gen);
}

// A small market move inside a stream: the line slides and each maker follows, one transaction each.
async function playTick(f, gen) {
  const ev = f.event;
  st.order = null;
  st.market = ev.market.to;
  tween(st, "marketShown", ev.market.to, 320);
  if (!(await hold(220, gen))) return false;
  for (const item of ev.items) {
    tween(st.view[item.maker], "ref", n18(f.pools[item.maker].reference), 300);
    if (!(await hold(110, gen))) return false;
  }
  return hold(360, gen);
}

async function playRequote(f, gen) {
  const ev = f.event;
  st.winHold = true;
  st.market = ev.market.to;
  tween(st, "marketShown", ev.market.to, 900);
  st.hist[st.hist.length - 1].mark = ev.market.to;
  for (const item of ev.items) st.view[item.maker].stale = true; // until its own update lands
  if (!(await hold(1700, gen))) return false;
  for (const item of ev.items) {
    st.view[item.maker].stale = false;
    tween(st.view[item.maker], "ref", n18(f.pools[item.maker].reference), 550);
    flash(item.maker, "re-quoted · 1 transaction", 2200);
    if (!(await hold(950, gen))) return false;
  }
  st.winHold = false;
  return hold(1900, gen);
}

async function enterStep(i) {
  const s = STEPS[i], gen = ++st.gen;
  syncRail();
  if (s.kind !== "proof") setProof(false);
  if (s.card) { showFrame(i === 0 ? 0 : FR.length - 1); showCard(s.card); return true; }
  hideCard();
  if (s.kind === "proof") return playProof(gen);
  showFrame(s.kind === "start" ? 0 : frameBefore(i));
  $("title").textContent = s.title;
  if (s.kind === "start") return true;
  if (s.kind === "requote") return playRequote(FR[s.frame], gen);
  for (const fi of s.frames) {
    const f = FR[fi];
    if (!(await (f.event.type === "swap" ? playSwap(f, s.slow ? SLOW : st.playing ? FAST_PLAY : FAST, gen) : playTick(f, gen)))) return false;
  }
  if (s.last) $("title").textContent = RUN_TOTAL;
  return true;
}
function goStep(i) {
  st.step = Math.max(0, Math.min(STEPS.length - 1, i));
  return enterStep(st.step);
}
async function play() {
  if (st.playing) { st.playing = false; st.playToken = null; syncRail(); return; }
  const token = (st.playToken = Symbol());
  st.playing = true;
  let i = st.step >= STEPS.length - 1 ? 0 : st.step;
  while (st.playToken === token) {
    const done = await goStep(i);
    if (!done || st.playToken !== token || i >= STEPS.length - 1) break;
    if (!(await hold(STEPS[i].hold, st.gen))) break;
    i++;
  }
  if (st.playToken === token) { st.playing = false; st.playToken = null; }
  syncRail();
}
function syncRail() {
  $("play").textContent = st.playing ? "Pause" : "Play";
  document.querySelectorAll("#rail button").forEach((b) => {
    const i = Number(b.dataset.step);
    b.className = i === st.step ? "on" : i < st.step ? "past" : "";
  });
}

// ---------------------------------------------------------------- a real swap, read back from the chain
// The last step before the end card. Nothing in it is recorded: the page asks the public node for
// the transaction, its receipt, and both pools one block before it and at its block, then plays
// the fill on the same screen. The strip below becomes the receipt: the hash from the start, and
// each hop lights up as the swap passes it, but only if the receipt shows that hop.
const ROUTER_NOTE = "This page plays the router: it splits each order across the makers, best prices first, and sends the split as one transaction. On Uniswap that is the router's job, once the hook is allowlisted.";
const REPLAY_NOTE = `Recorded ${REPLAY.recordedAt.slice(0, 10)} on a local chain: the real hook, lens and demo router, test tokens, fixture curves. ${ROUTER_NOTE}`;
const proofNote = (p) => `Read just now from ${PROOF_HOST}: this transaction, its receipt, and both pools one block before it and at its block. Test tokens.` +
  (!p ? "" : p.viaRouter ? " A script chose the split and Uniswap's Universal Router executed it; choosing the split inside Uniswap's apps is its routing service's job, once the hook is allowlisted."
    : p.viaDemo ? " It went through the demo kit's own router, not Uniswap's Universal Router."
    : " This transaction did not go through Uniswap's Universal Router.");

function loadProof() {
  if (!st.proofLoad) {
    st.proofLoad = readProof(new Rpc(PROOF_RPC), ABI, TESTNET, PROOF_TX).then(
      (p) => {
        st.receipt = receiptHtml(p); st.proof = p;
        if ($("card").classList.contains("end")) showCard("end"); // the end card names what the receipt showed
        return p;
      },
      (e) => { st.proofLoad = null; throw e; });
  }
  return st.proofLoad;
}
async function pollHead() { // the chain's newest block, while the step is on screen
  const token = (st.headToken = Symbol()), rpc = new Rpc(PROOF_RPC);
  while (st.proofOn && st.headToken === token) {
    try { st.head = Number(await rpc.call("eth_blockNumber")); } catch {}
    await sleep(1000);
  }
}
function setProof(on) {
  if (st.proofOn === on) return;
  st.proofOn = on;
  document.body.classList.toggle("is-proof", on);
  $("note").textContent = on ? proofNote(st.proof) : REPLAY_NOTE;
  say("");
  if (on) pollHead();
}
function receiptHtml(p) {
  const t = TESTNET, link = `${t.explorer}/tx/${p.hash}`, n = p.legs.length;
  const hop = (k, ok, name, sub, tint = "") => `<div class="hop" id="hop-${k}"${tint}><b><i>${ok ? "✓" : "–"}</i>${name}</b><span>${sub}</span></div>`;
  // A fork's transaction is not on the explorer, so a dry run gets neither the link nor the address.
  const hash = PROOF_PUBLIC ? `<a class="rc-hash" href="${link}" target="_blank" rel="noopener">${p.hash}</a>` : `<span class="rc-hash">${p.hash}</span>`;
  return `<div class="rc-top" id="rc-top"><b>Transaction</b>${hash}` +
    `<span class="rc-ok${p.ok ? "" : " bad"}">${p.ok ? "Success" : "Reverted"}</span>` +
    `<span class="rc-meta">block ${p.block.toLocaleString("en-US")} · ${p.gas.toLocaleString("en-US")} gas</span></div>` +
    `<div class="rc-hops" id="rc-hops">` +
    hop(0, p.viaRouter || p.viaDemo, p.viaRouter ? "Uniswap Universal Router" : p.viaTry ? "Try-it router (demo)" : p.viaDemo ? "Demo router" : "Not the Universal Router", short(p.viaRouter ? t.universalRouter : p.to)) +
    hop(1, p.managerSwaps === n, "Uniswap v4 pool manager", short(t.poolManager)) +
    hop(2, p.hookFills === n, "Hookstream hook", short(t.hook)) +
    p.legs.map((l, j) => hop(3 + j, true, `Maker ${l.maker}`, `filled ${trim(l.size)} WETH`, ` style="--mc:var(--m${l.maker})"`)).join("") +
    `</div><div class="rc-foot" id="rc-foot"><span>1 transaction · ${n} maker${n === 1 ? "" : "s"} filled</span><span>${PROOF_PUBLIC ? link.replace("https://", "") : "local fork: not on the explorer"}</span></div>`;
}
// What the receipt shows for each hop, in order: sent to the router, a pool manager swap per maker
// with the router as swapper, a hook fill per maker for that router, then each maker's own fill.
const hopChecks = (p) => [p.viaRouter || p.viaDemo, p.managerSwaps === p.legs.length, p.hookFills === p.legs.length, ...p.legs.map(() => true)];
function drawReceipt() {
  const mine = st.mode === "testnet" && st.mine; // a visitor's own swap is shown the same way
  const p = (st.proofOn && st.proof) || mine;
  html("receipt", p ? (mine ? st.mineHtml : st.receipt) : "");
  if (!p) return;
  const checks = hopChecks(p);
  attr("rc-top", "class", "rc-top" + (st.rc >= 1 ? " on" : ""));
  attr("rc-hops", "class", "rc-hops" + (st.rc >= 1 ? " on" : ""));
  checks.forEach((ok, k) => attr("hop-" + k, "class", "hop" + (ok && st.rc >= 2 + k ? " on" : "")));
  attr("rc-foot", "class", "rc-foot" + (st.rc >= 2 + checks.length ? " on" : ""));
}
async function playProof(gen) {
  st.tweens = []; st.fx = []; st.order = null; st.dots = {}; st.winHold = false; st.tape = []; st.hist = []; st.rc = 0;
  setProof(true);
  $("title").textContent = proofTitle(st.proof);
  if (!st.proof) {
    setMakers([]); st.view = {};
    say(`Reading the transaction from ${PROOF_HOST} …`);
    try { await loadProof(); } catch (e) {
      if (st.gen === gen) fail(new Error(`Could not read the transaction from ${PROOF_HOST} (${e.message || e}). Step back and forward to try again.`));
      return false;
    }
    if (st.gen !== gen) return false;
    say("");
    $("title").textContent = proofTitle(st.proof); $("note").textContent = proofNote(st.proof);
  }
  const p = st.proof;
  setMakers(p.makers);
  st.view = {};
  for (const n of p.makers) {
    const pts = shapePts(p.before[n]);
    st.view[n] = { pts, label: shapeOf(p.before[n]).label, z: n18(p.before[n].z), ref: pts.ref, ...stockOf(p.before[n]) };
  }
  st.market = st.marketShown = st.win = st.view[p.makers[0]].ref;
  st.rc = 1; // the hash and the path, before anything moves
  if (!(await hold(900, gen))) return false; // the makers as they stood one block before
  // Each hop lights up as the swap's dot passes it; the makers' as their fills land.
  const fly = SLOW.see + SLOW.quote + SLOW.press, light = (ms, k) => sleep(ms).then(() => { if (st.gen === gen && st.rc < k) st.rc = k; });
  light(fly + 0.15 * SLOW.fly, 2); light(fly + 0.4 * SLOW.fly, 3); light(fly + 0.6 * SLOW.fly, 4);
  p.legs.forEach((_, j) => light(fly + SLOW.fly + 260 * j, 5 + j));
  if (!(await playSwap({ event: p, makers: p.makers, pools: p.after }, SLOW, gen))) return false;
  st.rc = 5 + p.legs.length; // the explorer line
  return true;
}

// ---------------------------------------------------------------- title and end cards
const markInner = `<polygon class="up" points="6,58 14,41 14,23 22,6 32,6 24,23 24,41 16,58"/>` +
  `<polygon class="up up2" points="32,58 40,41 40,23 48,6 58,6 50,23 50,41 42,58"/><rect class="bar" x="23" y="28" width="18" height="8"/>`;
function showCard(kind) {
  const c = $("card");
  c.className = `card show ${kind}`;
  const lock = `<div class="lock"><svg class="big" viewBox="0 0 64 64" aria-hidden="true">${markInner}</svg><div class="name">Hookstream</div></div>`;
  if (kind === "title") {
    c.innerHTML = `${lock}<div class="desc">Professional market makers inside a Uniswap v4 pool</div><div class="foot">UHI11 Hookathon · December 2026</div><div class="foot chrome">→ steps · space plays</div>`;
    titleAt(0);
    fx(2000, (k) => titleAt(k * 2000));
  } else {
    const t = TESTNET, p = st.proof, row = (k, v) => `<tr><td>${k}</td><td>${v}</td></tr>`;
    const fact = (k, v) => `<div><span>${k}</span><b><i>✓</i>${v}</b></div>`;
    c.innerHTML = `${lock}<h2>Ready for allowlist review and audit</h2><div class="facts">` +
      fact(`On ${t.name} today`, "Deployed code matches the frozen build") +
      (p && p.ok && p.viaRouter && p.legs.length > 1 ? fact(`Uniswap's Universal Router${PROOF_PUBLIC ? "" : ", on a local fork"}`, `${p.legs.length} makers filled in one transaction`) : "") +
      fact("Tests", `${RELEASE.tests} pass · ${RELEASE.invariantCalls.toLocaleString("en-US")} invariant calls, 0 reverts`) +
      `</div><table>` + row("hook", t.hook) + (p && p.ok && PROOF_PUBLIC ? row("transaction", p.hash) : "") +
      row("explorer", t.explorer.replace("https://", "")) + row("source", t.source.replace("https://", "")) + `</table>`;
  }
}
// The mark draws itself: the two curves rise, then the position line settles between them.
function titleAt(ms) {
  const c = $("card"), part = (a, b) => ease(Math.max(0, Math.min(1, (ms - a) / (b - a))));
  const bar = c.querySelector(".bar");
  if (!bar || !c.classList.contains("title")) return;
  c.querySelectorAll(".up").forEach((u, i) => (u.style.clipPath = `inset(${((1 - part(i * 180, 900 + i * 180)) * 100).toFixed(1)}% 0 0 0)`));
  const b = part(750, 1850);
  bar.style.transform = `translateY(${(-20 * (1 - b)).toFixed(2)}px)`;
  bar.style.opacity = Math.min(1, b * 3).toFixed(2);
  c.querySelector(".name").style.opacity = part(500, 1200).toFixed(2);
  c.querySelectorAll(".desc, .foot").forEach((n) => (n.style.opacity = part(1200, 1900).toFixed(2)));
}
function hideCard() { $("card").className = "card"; }

// ---------------------------------------------------------------- live hook (local Anvil, or read-only testnet)
const senderOf = (n) => (n === "C" ? st.acct.makerC : st.acct.makerA); // A is the wallet; the wallet is B's keeper
const say = (h) => { $("sub").innerHTML = h; };
const fail = (e) => say(`<span class="warn">${esc(e.message || e)}</span>`);

async function connect(kind) {
  const token = (st.conn = Symbol());
  try {
    const dep = kind === "testnet" ? TESTNET : JSON.parse($("dep").value);
    const rpc = new Rpc(kind === "testnet" ? PROOF_RPC : $("rpc").value.trim());
    let chainId;
    try { chainId = Number(await rpc.call("eth_chainId")); }
    catch { throw new Error(kind === "testnet" ? `No answer from ${PROOF_HOST}` : `No Anvil answering at ${rpc.url}: start it and seed the demo pools first`); }
    if (kind === "live" && chainId !== 31337) throw new Error(`chain ${chainId}: Local Anvil mode talks to chain 31337 only`);
    if (kind === "testnet" && chainId !== TESTNET.chainId) throw new Error(`chain ${chainId}: expected ${TESTNET.chainId}`);
    if (st.conn !== token || st.mode !== kind) return;
    const demo = new Demo(rpc, ABI, { ...dep, chainId });
    if (kind === "live") {
      const [makerA, trader, makerC] = await demo.accounts();
      st.acct = { makerA, trader, makerC };
      if (!(await demo.canSplit())) throw new Error("This chain's demo router is an older one that cannot split a swap in one transaction. Restart Anvil and run the deploy and seed scripts again.");
      await demo.fundTrader(trader);
      try { // a third maker opened earlier on this chain
        const saved = JSON.parse(localStorage.getItem("hookstream-demo-maker-c") || "null");
        if (saved && saved.hook === dep.hook) { demo.pools.C = saved.id; if (!(await demo.snapshot("C")).configured) delete demo.pools.C; }
      } catch { delete demo.pools.C; }
      try { localStorage.setItem("hookstream-demo-dep", $("dep").value); } catch {}
    }
    st.demo = demo;
    if (kind === "testnet") watchHead(token, rpc);
    await poll(true);
    st.market = st.marketShown = st.win = st.view[st.makers[0]].ref;
    say(kind === "live" ? "Connected. Type a size and press Swap, or start the flow." : "");
    while (st.conn === token && st.mode === kind) {
      await sleep(kind === "testnet" ? 5000 : 1500);
      if (st.conn === token && !st.busy) await poll(false).catch(() => {});
    }
  } catch (e) { if (st.conn === token) fail(e); }
}

// Reads every pool. A position that moved is a fill; a curve or reference that moved is a re-quote.
async function readPools(first) {
  const d = st.demo, names = d.names();
  setMakers(names);
  let moved = false;
  for (const n of names) {
    const s = await d.snapshot(n), v = st.view[n], pts = shapePts(s), z = n18(s.z), sig = JSON.stringify([pts.a, pts.b]);
    const dead = s.validUntil <= s.timestamp;
    if (!v) { st.view[n] = { pts, sig, label: shapeOf(s).label, z, zTo: z, ref: pts.ref, refTo: pts.ref, snap: s, dead, ...stockOf(s) }; moved = true; continue; }
    v.snap = s; v.dead = dead; Object.assign(v, stockOf(s));
    if (sig !== v.sig) { v.pts = pts; v.sig = sig; v.label = shapeOf(s).label; if (!first) flash(n, "re-quoted"); }
    if (Math.abs(pts.ref - v.refTo) > 1e-9) { v.refTo = pts.ref; v.stale = false; tween(v, "ref", pts.ref, first ? 0 : st.quiet ? 300 : 550); if (!first && !st.quiet) flash(n, "re-quoted · 1 transaction", 2200); }
    if (Math.abs(z - v.zTo) > 1e-9) { v.zTo = z; tween(v, "z", z, first ? 0 : 600); moved = true; }
  }
  st.tryReady = st.mode === "testnet" && d.tryReady(names.map((n) => st.view[n].snap));
  if (moved && names.every((n) => st.view[n])) {
    st.hist.push({ inv: Object.fromEntries(names.map((n) => [n, -st.view[n].zTo])) });
    st.histCap = 40;
    if (st.hist.length > 41) st.hist.shift();
  }
}
async function poll(first) {
  await readPools(first);
  if (st.mode === "testnet") $("title").textContent = st.tryReady ? `Swap against two makers on ${TESTNET.name} from your own wallet.` : `Live quotes from the hook on ${TESTNET.name}`;
  await liveQuotes();
  const a = st.view[st.makers[0]].snap, left = Math.min(...st.makers.map((n) => st.view[n].snap.validUntil)) - a.timestamp;
  const fresh = left > 0 ? `Quotes valid for ${left} s more (the hook's maximum is ${a.maxModelAge} s).`
    : `<span class="warn">Quotes have expired: the hook stops quoting until each maker publishes again (maximum age ${a.maxModelAge} s).</span>`;
  const hook = `hook <a href="${TESTNET.explorer}/address/${TESTNET.hook}" target="_blank" rel="noopener">${short(TESTNET.hook)}</a>`;
  const lapsed = `The makers' quotes have lapsed: the hook lets a quote live ${a.maxModelAge} s at most, and nobody runs a pricing engine for these two test pools.`;
  $("note").innerHTML = st.mode !== "testnet"
    ? `${fresh} Local chain: the real hook, test tokens, Anvil's unlocked accounts. ${ROUTER_NOTE}`
    : st.tryReady
      ? `${left > 0 ? `Quotes valid for ${left} s more.` : lapsed} A swap sent from this page re-arms them first: both pools name an open demo keeper that re-posts each maker's own curve and price, unchanged. Test tokens, minted inside your transaction. ${PROOF_CHAIN}, block ${a.block}: ${hook}. ${ROUTER_NOTE}`
      : `${fresh} Read-only view of chain ${TESTNET.chainId}, block ${a.block}: ${hook}. ${ROUTER_NOTE}`;
}
// The order in the swap box: split across the pools, each part priced by the hook's lens.
async function liveQuotes() {
  if (!st.demo || st.swapping) return;
  const buy = st.buy, size = st.size;
  const route = await (st.tryReady ? st.demo.routeTry(buy, size) : st.demo.route(buy, size)).catch(() => null);
  if (st.swapping || buy !== st.buy || size !== st.size) return;
  const legs = {};
  for (const l of route ? route.legs : []) legs[l.maker] = { size: l.size, px: Number(l.quoted) / 1e6 / l.size };
  st.order = { buy, size, legs, total: route ? Number(route.total) / 1e6 : null, lit: true, phase: "quote", fade: 1,
    base: Object.fromEntries(st.makers.map((n) => [n, st.view[n].zTo])) };
}
// One chain action at a time. A button pressed while the flow is mid-swap waits its turn.
async function act(fn, wait = false) {
  if (!st.demo || st.mode !== "live") return;
  if (wait) { st.queued = (st.queued || 0) + 1; for (let i = 0; i < 150 && st.busy; i++) await sleep(100); st.queued--; }
  if (st.busy) return;
  st.busy = true;
  try { await fn(); await poll(false); }
  catch (e) { fail(e); st.flow = false; $("flow").textContent = "Start flow"; }
  finally { st.busy = false; }
}
function liveSwap() {
  const o = st.order;
  if (!o || !Object.keys(o.legs).length || o.phase !== "quote") return;
  return act(async () => {
    st.swapping = true;
    try {
      const d = st.demo;
      o.phase = "press";
      const route = await d.route(o.buy, o.size); // split again on the state the swaps will meet
      if (!route) throw new Error("the makers are not quoting this size right now");
      const { legs: done } = await d.fill(route, st.acct.trader); // one transaction for the whole split
      o.legs = {};
      for (const l of done) o.legs[l.maker] = { size: l.size, px: Number(l.quoted) / 1e6 / l.size };
      o.total = done.reduce((sum, l) => sum + Number(l.quoted), 0) / 1e6;
      o.phase = "fly";
      const t0 = performance.now();
      st.dots = Object.fromEntries(done.map((l) => [l.maker, { t0, dur: 450 }]));
      await sleep(450);
      st.dots = {};
      o.phase = "fill";
      st.tape.push(tapeRow(Date.now(), o.buy, o.size, o.total, o.legs));
      if (st.tape.length > 40) st.tape.shift();
      tween(o, "fade", 0, 600);
      await readPools(false);
      await sleep(650);
      o.phase = "done";
      await sleep(350);
    } finally { st.swapping = false; st.dots = {}; }
  });
}
// The demo's market price moves to `to` and every maker re-quotes with one transaction. A big
// move is shown step by step; `quiet` is the small tick the flow makes every few swaps.
function moveMarket(to, quiet = false) {
  return act(async () => {
    const d = st.demo;
    st.market = to; st.order = null; st.swapping = true; st.winHold = !quiet; st.quiet = quiet;
    try {
      tween(st, "marketShown", to, quiet ? 320 : 900);
      if (!quiet) {
        for (const n of st.makers) st.view[n].stale = true; // until its own update lands
        if (st.hist.length) st.hist[st.hist.length - 1].mark = to;
        $("title").textContent = "The market moves. Each maker re-quotes in one transaction.";
      }
      await sleep(quiet ? 200 : 1200);
      for (const n of st.makers) {
        const s = await d.snapshot(n);
        await d.updateReference(s, { ...s.controls, referenceX18: BigInt(Math.round(to * 1e6)) * 10n ** 12n }, KEEP, senderOf(n));
        await readPools(false);
        await sleep(quiet ? 60 : 500);
      }
    } finally { st.winHold = false; st.swapping = false; st.quiet = false; for (const n of st.makers) if (st.view[n]) st.view[n].stale = false; }
    if (st.flow && !quiet) $("title").textContent = SWAP_TITLES[4];
  }, true);
}
// The story's three makers on a freshly seeded chain: A deep, B tight, C opens a pool and goes mid size.
function setupMakers() {
  return act(async () => {
    const d = st.demo, m = st.market;
    say("Setting up three makers …");
    await d.topUp("A", st.acct.makerA, FUNDING.A); // the story's pool sizes: A 200 WETH, C 150, B as seeded
    await d.publishModel(await d.snapshot("A"), shapeModel("deep", m), RECENTER, st.acct.makerA);
    await d.publishModel(await d.snapshot("B"), shapeModel("tight", m), RECENTER, st.acct.makerA);
    if (d.pools.C) {
      await d.topUp("C", st.acct.makerC, FUNDING.C);
      await d.publishModel(await d.snapshot("C"), shapeModel("mid", m), RECENTER, st.acct.makerC);
    } else {
      await d.openMaker("C", st.acct.makerC, shapeModel("mid", m), FUNDING.C);
      try { localStorage.setItem("hookstream-demo-maker-c", JSON.stringify({ hook: d.d.hook, id: d.pools.C })); } catch {}
    }
    st.hist = []; st.tape = []; st.order = null;
    for (const n of Object.keys(st.view)) delete st.view[n];
    say("Three makers are quoting. Type a size and press Swap, or start the flow.");
  }, true);
}
async function toggleFlow() {
  st.flow = !st.flow;
  $("flow").textContent = st.flow ? "Stop flow" : "Start flow";
  const token = (st.flowToken = Symbol());
  if (st.flow) $("title").textContent = SWAP_TITLES[2];
  for (let i = 0; st.flow && st.flowToken === token && st.mode === "live" && st.demo; i++) {
    if (st.busy || st.queued) { await sleep(200); i--; continue; }
    if (i % 3 === 0) { // the market ticks and the makers follow it
      if (st.anchor === undefined) st.anchor = st.market;
      await moveMarket(marketTick(Math.random, st.market, st.anchor), true);
    }
    const o = nextOrder(Math.random, st.makers.reduce((s, n) => s + st.view[n].zTo, 0));
    st.buy = o.buy; st.size = o.size; st.order = null;
    await liveQuotes();
    await sleep(500);
    await liveSwap();
    await sleep(150);
  }
}
function pick(buy, size) { // the order in the box changed by hand
  st.buy = buy; st.size = size; st.order = null;
  liveQuotes().catch(() => {});
}

// ---------------------------------------------------------------- a visitor's own swap (public testnet)
// The Unichain Sepolia tab reads the two deployed pools. Once both name the open demo keeper, a
// visitor's wallet can send one transaction to the try-it router: it re-arms the makers' lapsed
// quotes, mints the test tokens the order pays with, swaps through the hook and pays the visitor.
// The page then reads that transaction back from the chain and shows it like the closing step.
const goLabel = () => (st.mode !== "testnet" || !st.tryReady || !window.ethereum ? "Swap" : !st.wallet ? "Connect wallet" : st.swapping ? "Swapping …" : "Swap");
function hintHtml() {
  if (!st.tryReady) return "";
  const o = st.order; // a curve only reaches so far from the maker's target, and earlier swaps use that room up
  if (o && o.lit && o.phase === "quote" && !Object.keys(o.legs).length) return "The makers' curves do not reach this far in this direction right now. Try a smaller size, or swap the other way.";
  if (!window.ethereum) return `To send this swap you need a browser wallet on ${TESTNET.name} with a little test ETH for gas. The quote above and the makers' curves are read from the chain.`;
  if (!st.wallet) return `Connect a wallet to send this swap on ${TESTNET.name}. It costs a little test ETH for gas and nothing else.`;
  return (st.ethBal === 0n ? `<span class="warn">This wallet has no ETH on ${TESTNET.name}. It needs a little for gas.</span> ` : "") +
    "One transaction: it mints the test tokens you pay with, re-arms the two makers' quotes if they have lapsed, swaps through the hook and sends you what the makers pay out.";
}
async function watchHead(token, rpc) { // the chain's newest block, in the header
  while (st.conn === token && st.mode === "testnet") {
    try { st.head = Number(await rpc.call("eth_blockNumber")); } catch {}
    await sleep(2000);
  }
}
const walletError = (e) => (e && e.code === 4001 ? new Error("Cancelled in the wallet.") : e);
async function ensureChain() {
  const eth = window.ethereum, want = "0x" + TESTNET.chainId.toString(16);
  if (Number(await eth.request({ method: "eth_chainId" })) === TESTNET.chainId) return;
  try { await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId: want }] }); }
  catch (e) {
    if (e && e.code === 4001) throw e;
    // The wallet does not know the chain yet: offer it, with the public node and the explorer.
    await eth.request({ method: "wallet_addEthereumChain", params: [{ chainId: want, chainName: TESTNET.name,
      nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 }, rpcUrls: [TESTNET.rpc], blockExplorerUrls: [TESTNET.explorer] }] });
  }
  if (Number(await eth.request({ method: "eth_chainId" })) !== TESTNET.chainId) throw new Error(`Switch the wallet to ${TESTNET.name} and press Swap again.`);
}
async function walletBalance() {
  try { st.ethBal = BigInt(await st.demo.rpc.call("eth_getBalance", [st.wallet, "latest"])); } catch { st.ethBal = null; }
}
async function connectWallet() {
  const eth = window.ethereum;
  st.busy = true;
  try {
    const [acct] = await eth.request({ method: "eth_requestAccounts" });
    if (!acct) throw new Error("The wallet returned no account.");
    await ensureChain();
    st.wallet = acct;
    if (eth.on && !st.walletWatch) { st.walletWatch = true; eth.on("accountsChanged", (a) => { st.wallet = (a && a[0]) || null; st.ethBal = null; if (st.wallet && st.demo) walletBalance(); }); }
    await walletBalance();
    say(`Wallet ${short(acct)} connected. Press Swap to send the order above.`);
  } catch (e) { fail(walletError(e)); }
  finally { st.busy = false; }
}
function testnetGo() {
  if (!st.demo || !st.tryReady || !window.ethereum || st.busy) return;
  return st.wallet ? testnetSwap() : connectWallet();
}
async function testnetSwap() {
  const o = st.order, d = st.demo, eth = window.ethereum;
  if (!o || !Object.keys(o.legs).length || o.phase !== "quote") return;
  st.busy = true; st.swapping = true;
  try {
    o.phase = "press";
    await ensureChain();
    const route = await d.routeTry(o.buy, o.size); // split again on the state the swap will meet
    if (!route) throw new Error("the makers will not quote this size right now");
    const call = d.tryCall(route);
    let gas; // with room: the re-arm is part of the call and costs more when the quotes have lapsed
    try { gas = "0x" + (BigInt(await d.rpc.call("eth_estimateGas", [{ from: st.wallet, to: call.to, data: call.data }])) * 3n / 2n).toString(16); } catch {}
    say("Confirm the swap in your wallet …");
    const hash = await eth.request({ method: "eth_sendTransaction", params: [{ from: st.wallet, to: call.to, data: call.data, ...(gas && { gas }) }] });
    say(`Sent. Waiting for ${PROOF_CHAIN} to include it …`);
    const rc = await d.receipt(hash);
    if (!rc) throw new Error(`No receipt yet for ${hash}. Look it up on ${TESTNET.explorer.replace("https://", "")}.`);
    if (rc.status !== "0x1") throw new Error("The swap reverted on chain: a maker's price moved past the order's limit. Press Swap to try again.");
    // Everything shown from here on is read back from the chain. The public node is several
    // machines behind one address, and one of them may not have the new block yet: ask again.
    let p = null, why = null;
    for (let i = 0; i < 8 && !p; i++) { try { p = await readProof(d.rpc, ABI, TESTNET, hash); } catch (e) { why = e; await sleep(750); } }
    if (!p) throw new Error(`The swap is in block ${Number(rc.blockNumber).toLocaleString("en-US")} (${hash}), but ${PROOF_HOST} would not read it back: ${why.message || why}`);
    st.mine = p; st.mineHtml = receiptHtml(p); st.rc = 1;
    document.body.classList.add("has-receipt");
    o.legs = {};
    for (const l of p.legs) o.legs[l.maker] = { size: l.size, px: Number(l.quoted) / 1e6 / l.size };
    o.total = Number(p.quoted) / 1e6;
    o.phase = "fly";
    const t0 = performance.now(), fly = 800, light = (ms, k) => sleep(ms).then(() => { if (st.mine === p && st.rc < k) st.rc = k; });
    st.dots = Object.fromEntries(p.legs.map((l) => [l.maker, { t0, dur: fly }]));
    light(0.15 * fly, 2); light(0.4 * fly, 3); light(0.6 * fly, 4);
    p.legs.forEach((_, j) => light(fly + 260 * j, 5 + j));
    await sleep(fly);
    st.dots = {};
    o.phase = "fill";
    st.tape.push(tapeRow(Date.now(), p.buy, p.size, o.total, o.legs));
    tween(o, "fade", 0, 600);
    await readPools(false);
    await sleep(650 + 260 * p.legs.length);
    st.rc = 5 + p.legs.length;
    o.phase = "done";
    say(`${p.buy ? "Bought" : "Sold"} ${trim(p.size)} WETH for ${usd(o.total)} USDC in one transaction, block ${p.block.toLocaleString("en-US")}. ` +
      `The ${p.buy ? "WETH" : "USDC"} is a test token and is in your wallet.`);
    await walletBalance();
  } catch (e) { fail(walletError(e)); if (st.order === o && o.phase === "press") o.phase = "quote"; }
  finally { st.busy = false; st.swapping = false; st.dots = {}; }
  if (st.demo === d) await poll(false).catch(() => {});
}
// The hosted front end: this page on the public testnet and one quiet row of links.
function hostedChrome() {
  document.body.classList.add("hosted");
  const t = TESTNET, a = (href, text) => `<a href="${href}"${/^https:/.test(href) ? ' target="_blank" rel="noopener"' : ""}>${text}</a>`;
  $("links").innerHTML = a(t.source, "Source") + a(SITE.deck, "Deck") + a(`${t.explorer}/address/${t.hook}`, `Hook ${short(t.hook)}`);
}

// ---------------------------------------------------------------- modes and controls
function setMode(mode) {
  st.mode = mode;
  st.playing = false; st.playToken = null; st.conn = null; st.flow = false; st.gen++;
  setProof(false);
  $("flow").textContent = "Start flow";
  document.body.classList.toggle("is-live", mode === "live");
  document.body.classList.toggle("is-chain", mode !== "replay");
  document.body.classList.toggle("is-testnet", mode === "testnet");
  document.body.classList.remove("has-receipt");
  st.mine = null; st.tryReady = false;
  if (mode === "testnet") st.head = 0;
  document.querySelectorAll("#mode button").forEach((b) => b.classList.toggle("on", b.dataset.m === mode));
  st.tweens = []; st.fx = []; st.order = null; st.dots = {}; st.winHold = false;
  st.makers = []; $("makers").innerHTML = ""; st.view = {}; st.hist = []; st.tape = []; st.demo = null; st.geo = null; st.anchor = undefined;
  hideCard();
  say("");
  if (mode === "replay") {
    $("note").textContent = REPLAY_NOTE;
    if (PROOF_TX) loadProof().catch(() => {}); // ready before the run reaches it
    goStep(st.step);
  } else {
    st.buy = true; st.size = 1;
    $("title").textContent = mode === "live" ? "Local chain: swap, and watch the makers" : `Live quotes from the hook on ${TESTNET.name}`;
    $("note").textContent = "";
    say(mode === "live" ? "Paste the deployment file written by the seed script, then Connect." : "Reading the demo pools …");
    if (mode === "testnet" || $("dep").value.trim()) connect(mode);
  }
}
function setTheme(theme) {
  if (theme === "light") document.documentElement.dataset.theme = "light"; else delete document.documentElement.dataset.theme;
  try { localStorage.setItem("hookstream-demo-theme", theme); } catch {}
}

function init() {
  const q = QS;
  if (HOSTED) hostedChrome();
  $("chainName").textContent = PROOF_CHAIN;
  let theme = q.get("theme");
  try { theme = theme || localStorage.getItem("hookstream-demo-theme"); } catch {}
  setTheme(theme === "light" ? "light" : "dark");
  if (q.has("clean")) document.body.classList.add("clean");
  if (q.has("duo")) document.body.classList.add("duo");
  $("flip").addEventListener("click", () => { if (st.mode !== "replay") pick(!st.buy, st.size); });
  $("amt").addEventListener("input", (e) => { const x = Number(e.target.value); if (st.mode !== "replay" && x > 0 && x <= SIZE_MAX) pick(st.buy, x); });
  $("go").addEventListener("click", () => {
    if (st.mode === "live") liveSwap();
    else if (st.mode === "testnet") testnetGo();
    else if (st.mode === "replay" && st.step < STEPS.length - 1) stepTo(st.step + 1); // in Replay the button plays the next recorded step
  });
  const jump = (by) => { st.anchor = Math.round((st.market + by) * 100) / 100; moveMarket(st.anchor); };
  $("mktUp").addEventListener("click", () => jump(4));
  $("mktDown").addEventListener("click", () => jump(-4));
  $("setup").addEventListener("click", setupMakers);
  $("flow").addEventListener("click", toggleFlow);
  const stepTo = (i) => { st.playing = false; st.playToken = null; goStep(i); };
  $("rail").innerHTML = STEPS.map((s, i) => `<button data-step="${i}" aria-label="Step ${i}"></button>`).join("");
  $("rail").addEventListener("click", (e) => { const b = e.target.closest("button[data-step]"); if (b) stepTo(Number(b.dataset.step)); });
  document.querySelectorAll("#mode button").forEach((b) => b.addEventListener("click", () => setMode(b.dataset.m)));
  $("prev").addEventListener("click", () => stepTo(st.step - 1));
  $("next").addEventListener("click", () => stepTo(st.step + 1));
  $("play").addEventListener("click", play);
  $("card").addEventListener("click", () => stepTo(st.step + 1));
  $("connect").addEventListener("click", () => connect("live"));
  window.addEventListener("resize", layout);
  if (window.ResizeObserver) new ResizeObserver(layout).observe($("stage"));
  window.addEventListener("keydown", (e) => {
    const typing = /^(INPUT|TEXTAREA|SELECT)$/.test(e.target.tagName || "") && !e.target.readOnly;
    if (e.metaKey || e.ctrlKey || e.altKey || typing) return;
    const k = e.key.toLowerCase();
    if (k === "h") document.body.classList.toggle("clean");
    else if (k === "t") setTheme(document.documentElement.dataset.theme === "light" ? "dark" : "light");
    else if (k === "c") document.body.classList.toggle("duo"); // title and end cards: mark in the bid and ask colours
    else if (st.mode !== "replay") return;
    else if (k === " ") play();
    else if (k === "arrowright") stepTo(st.step + 1);
    else if (k === "arrowleft") stepTo(st.step - 1);
    else if (k === "r") stepTo(0);
    else if (k >= "1" && k <= String(STEPS.length - 2)) stepTo(Number(k));
    else return;
    e.preventDefault();
  });
  try { const saved = localStorage.getItem("hookstream-demo-dep"); if (saved) $("dep").value = saved; } catch {}
  const step = Number(q.get("step"));
  st.step = Number.isInteger(step) && step > 0 ? Math.min(STEPS.length - 1, step) : 0;
  raf(tick);
  setMode(HOSTED ? "testnet" : ["testnet", "live"].includes(q.get("mode")) ? q.get("mode") : "replay");
  if (q.has("play") && st.mode === "replay") play();
}

init();
