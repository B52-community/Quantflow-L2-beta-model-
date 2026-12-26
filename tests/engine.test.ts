import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

function loadQuantFlowEngine() {
  const html = fs.readFileSync('index.html', 'utf8');
  const match = html.match(/<script id="quantflow-engine">([\s\S]*?)<\/script>/);
  assert.ok(match, 'quantflow-engine script block must exist in index.html');
  const sandbox: Record<string, any> = { module: { exports: {} }, exports: {} };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.runInNewContext(match[1], sandbox, { filename: 'quantflow-engine.js' });
  return sandbox.QuantFlowEngine;
}

const E = loadQuantFlowEngine();

test('OrderBook computes exact MicroPrice, DepthImb, walls, and CKS OFI delta', () => {
  const ob = new E.OrderBook(1.0, 2.5);
  ob.setSnapshot(
    [[100, 10], [99, 5], [98, 5], [97, 5], [96, 5]],
    [[101, 20], [102, 5], [103, 5], [104, 5], [105, 5]]
  );
  assert.equal(ob.bestBid, 100);
  assert.equal(ob.bestAsk, 101);
  assert.equal(ob.spread, 1);
  // MicroPrice = (100 * 20 + 101 * 10) / (10 + 20) = 3010 / 30 = 100.333...
  assert.ok(Math.abs(ob.microPrice - 3010 / 30) < 1e-6);
  // DepthImb = (30 - 40) / 70 = -10/70
  assert.ok(Math.abs(ob.depthImb - (-10 / 70)) < 1e-6);
  assert.equal(ob.askWalls.length, 1);
  assert.equal(ob.askWalls[0].price, 101);

  // Bid size grows by +5 at same price, Ask size shrinks by -8 at same price -> e_n = 5 - (-8) = +13
  ob.setSnapshot(
    [[100, 15], [99, 5], [98, 5], [97, 5], [96, 5]],
    [[101, 12], [102, 5], [103, 5], [104, 5], [105, 5]]
  );
  assert.equal(ob.computeLastOfiDelta(), 13);
});

test('MicrostructureEngine computes VPIN, Sign Entropy, VWAP, and Stacked Imbalances', () => {
  const spec = Object.assign({}, E.SYMBOL_SPECS.BTCUSDT, { tickSize: 1.0, volBarSize: 50, vpinBucketSize: 10 });
  const micro = new E.MicrostructureEngine(spec, { imbalanceRatio: 3.0 });
  const ob = new E.OrderBook(spec.tickSize, 2.5);
  ob.setSnapshot([[96419, 10], [96418, 10]], [[96420, 10], [96421, 10]]);
  micro.onBookUpdate(ob);

  // Pure aggressive buy sweep across 4 consecutive levels -> entropy drops toward 0, VPIN rises toward 1
  let closed = null;
  for (let i = 0; i < 4; i++) {
    const p = 96420 + i;
    micro.onTrade(p, 1, false, 1000 + i * 100, ob);
    const bar = micro.onTrade(p, 12, true, 1050 + i * 100, ob);
    if (bar) closed = bar;
  }
  assert.ok(closed, 'Expected a volume bar to close after >= 50 volume');
  assert.ok(micro.signEntropy < 0.75, `Expected low entropy for dominant buys, got ${micro.signEntropy}`);
  assert.ok(micro.vpin > 0.7, `Expected elevated VPIN for one-sided buckets, got ${micro.vpin}`);
  assert.ok(micro.val <= micro.poc && micro.poc <= micro.vah, 'Value area must bracket POC');
  assert.ok(closed.stackedBuy.length >= 1, 'Expected stacked buy imbalance across 4 consecutive levels');

  // Alternating buys and sells -> high chop entropy (~1.0)
  for (let i = 0; i < 60; i++) {
    micro.onTrade(96420, 0.2, i % 2 === 0, 5000 + i * 10, ob);
  }
  assert.ok(micro.signEntropy > 0.95, `Expected chop entropy > 0.95, got ${micro.signEntropy}`);
});

test('SignalEngine enforces entropy chop gate and customizable RR slippage math', () => {
  const spec = Object.assign({}, E.SYMBOL_SPECS.BTCUSDT, { tickSize: 1.0 });
  const sig = new E.SignalEngine(spec, { minScore: 70, slippageTicks: 1, slBufferTicks: 2, entropyMax: 0.92, snapTpToWall: false });
  const ob = new E.OrderBook(spec.tickSize, 3.0);
  ob.setSnapshot([[96419, 40], [96418, 10]], [[96420, 10], [96421, 10]]);

  const plan = sig.buildTradePlan('LONG', 'Stacked Imbalance', 96415, 96420, ob, 84);
  // Entry includes +1 tick adverse slippage -> 96421
  assert.equal(plan.entry, 96421);
  // SL = 96415 - 2 = 96413 -> risk = 8
  assert.equal(plan.sl, 96413);
  assert.equal(plan.risk, 8);
  // TP = 96421 + 16 = 96437 (exact 1:2 RR)
  assert.equal(plan.tp, 96437);
  assert.equal(plan.rrTarget, 2);

  // Custom RR: 1:3.0 and 1:1.0
  sig.updateSettings({ rrTarget: 3.0 });
  const plan3 = sig.buildTradePlan('LONG', 'Stacked Imbalance', 96415, 96420, ob, 84);
  assert.equal(plan3.tp, 96421 + 24);
  assert.equal(plan3.rrTarget, 3);

  sig.updateSettings({ rrTarget: 1.0 });
  const plan1 = sig.buildTradePlan('LONG', 'Stacked Imbalance', 96415, 96420, ob, 84);
  assert.equal(plan1.tp, 96421 + 8);
  assert.equal(plan1.rrTarget, 1);
});

test('OrderBook.mergeTopSnapshot updates top levels while preserving deeper REST depth', () => {
  const ob = new E.OrderBook(0.5, 2.5);
  // Initial 100-level REST snapshot spanning wider depth
  ob.setSnapshot(
    [[44700.0, 2], [44699.5, 3], [44699.0, 4], [44698.0, 8], [44695.0, 15]],
    [[44700.5, 2], [44701.0, 3], [44701.5, 4], [44702.5, 7], [44705.0, 12]]
  );
  // Narrow WS @depth20 update covers only top ~$1
  ob.mergeTopSnapshot(
    [[44700.0, 5], [44699.5, 1]],
    [[44700.5, 1], [44701.0, 6]]
  );
  assert.equal(ob.bestBid, 44700.0);
  assert.equal(ob.bestBidSize, 5);
  assert.equal(ob.bestAsk, 44700.5);
  assert.equal(ob.bestAskSize, 1);
  // Deeper levels from REST snapshot must remain intact
  assert.equal(ob.getBidSizeAt(44695.0), 15);
  assert.equal(ob.getAskSizeAt(44705.0), 12);
});

test('runRealBacktest replays Binance aggTrade format cleanly across 70/80/90 cutoffs', () => {
  const spec = Object.assign({}, E.SYMBOL_SPECS.BTCUSDT, { volBarSize: 5, vpinBucketSize: 2 });
  const trades = [];
  let price = 44700;
  for (let i = 0; i < 400; i++) {
    const dir = (Math.floor(i / 25) % 2 === 0) ? 1 : -1;
    price = Number((price + dir * (i % 3 === 0 ? 0.5 : 0)).toFixed(1));
    trades.push({
      a: 100000 + i,
      p: price.toFixed(1),
      q: (0.4 + (i % 5) * 0.25).toFixed(3),
      T: 1730000000000 + i * 250,
      m: dir < 0, // m === false means aggressive buy
    });
  }
  const res = E.runRealBacktest(spec, E.DEFAULT_SETTINGS, trades);
  assert.ok(res[70] && res[80] && res[90]);
  assert.ok(res[80].bars > 10, `Expected >10 volume bars from 400 trades, got ${res[80].bars}`);
  assert.ok(res[80].stats.total <= res[70].stats.total);
  assert.ok(res[90].stats.total <= res[80].stats.total);
  assert.equal(res[80].stats.equityCurve[0], 0);
});

test('runStressTest runs walk-forward across 70/80/90 cutoffs honestly', () => {
  const res = E.runStressTest(E.SYMBOL_SPECS.BTCUSDT, E.DEFAULT_SETTINGS, 220, 99123);
  assert.ok(res[70] && res[80] && res[90]);
  assert.ok(res[70].bars >= 200);
  assert.ok(res[80].stats.total <= res[70].stats.total, 'Stricter threshold 80 should not fire more trades than 70');
  assert.ok(res[90].stats.total <= res[80].stats.total, 'Stricter threshold 90 should not fire more trades than 80');
  assert.ok(Array.isArray(res[80].stats.equityCurve));
  assert.equal(res[80].stats.equityCurve[0], 0);
});

test('SignalEngine removes Liquidity Hunt and Absorption and supports 5 toggleable strategies', () => {
  assert.equal(E.STRATEGIES.length, 5);
  const ids = E.STRATEGIES.map((s: any) => s.id);
  assert.ok(!ids.includes('Absorption'), 'Absorption must be removed');
  assert.ok(!ids.includes('Liquidity Hunt'), 'Liquidity Hunt must be removed');

  const spec = Object.assign({}, E.SYMBOL_SPECS.BTCUSDT, { tickSize: 1.0, volBarSize: 10 });
  const micro = new E.MicrostructureEngine(spec, E.DEFAULT_SETTINGS);
  micro.val = 44702;
  micro.vah = 44720;
  micro.poc = 44710;
  micro.vwap = 44710;
  for (let i = 0; i < 6; i++) {
    micro.bars.push({
      index: i + 1, open: 44708, high: 44714, low: 44704, close: 44710,
      volume: 12, buyVol: 6, sellVol: 6, delta: 0, cvdClose: 0, ofiNorm: 0, microLead: 0, depthImb: 0,
      vwapClose: 44710, emaFast: 44710, emaSlow: 44709, atr: 8, stackedBuy: [], stackedSell: [], imbalances: [],
    });
  }
  const failBar = {
    index: 7, open: 44703, high: 44709, low: 44696, close: 44706,
    volume: 18, buyVol: 11, sellVol: 7, delta: 4, cvdClose: 4, ofiNorm: 0.4, microLead: 0.35, depthImb: 0.2,
    vwapClose: 44710, emaFast: 44710, emaSlow: 44709, atr: 8, stackedBuy: [], stackedSell: [], imbalances: [],
  };
  const sig = new E.SignalEngine(spec, { minScore: 60, enabledStrategies: { 'Stacked Imbalance': false, 'Failed Auction': true, 'CVD Divergence': false, 'VWAP Reclaim': false, 'Delta Trap': false } });
  const ev = sig.evaluate(failBar, micro, null);
  assert.equal(ev.triggerType, 'Failed Auction');
  assert.equal(ev.direction, 'LONG');
  assert.ok(ev.reason.includes('VAL'));
});

test('resolveOpenTradeOnBar arms auto-breakeven at trigger MFE and exits BE honestly', () => {
  const ot = { direction: 'LONG', entry: 100, sl: 90, initialSl: 90, tp: 120, risk: 10, rrTarget: 2, slippageTicks: 0.5, beMoved: false, mfeR: 0, maeR: 0, barsHeld: 0 };
  const s = { autoBreakeven: true, beTriggerR: 1.0 };
  // Bar 1 runs to 112 (+1.2R MFE) without hitting TP 120 -> arms BE stop at 101.2 (+0.12R)
  const r1 = E.resolveOpenTradeOnBar(ot, { high: 112, low: 99 }, 1.0, s);
  assert.equal(r1, null);
  assert.equal(ot.beMoved, true);
  assert.ok(ot.sl > ot.entry);
  // Bar 2 pulls back to 100 -> exits at BE stop with honest slippage deduction
  const r2 = E.resolveOpenTradeOnBar(ot, { high: 105, low: 100 }, 1.0, s);
  assert.ok(r2);
  assert.equal(r2.outcome, 'BE');
  assert.ok(r2.pnlR > 0);
  const stats = E.computePerformanceStats([Object.assign({}, ot, r2, { setupType: 'Stacked Imbalance' })]);
  assert.equal(stats.be, 1);
  assert.equal(stats.bySetup['Stacked Imbalance'].be, 1);
});

test('MicrostructureEngine.seedKlines retains 2,000 Binance candles with exact delta and profile', () => {
  const spec = E.SYMBOL_SPECS.BTCUSDT;
  const micro = new E.MicrostructureEngine(spec, E.DEFAULT_SETTINGS);
  const start = 1700000000000;
  const klines = [];
  let expectedCvd = 0;
  for (let i = 0; i < 2000; i++) {
    const base = 90000 + Math.sin(i / 40) * 120;
    const o = base;
    const c = base + (i % 2 === 0 ? 4 : -3);
    const h = Math.max(o, c) + 5;
    const l = Math.min(o, c) - 5;
    const vol = 10 + (i % 5);
    const takerBuy = i % 2 === 0 ? vol * 0.65 : vol * 0.35;
    expectedCvd += takerBuy - (vol - takerBuy);
    klines.push([
      start + i * 60000,
      o.toFixed(2),
      h.toFixed(2),
      l.toFixed(2),
      c.toFixed(2),
      vol.toFixed(4),
      start + i * 60000 + 59999,
      (vol * c).toFixed(2),
      100 + i,
      takerBuy.toFixed(4),
      (takerBuy * c).toFixed(2),
      '0',
    ]);
  }
  const count = micro.seedKlines(klines);
  assert.equal(count, 2000);
  assert.equal(micro.bars.length, 2000);
  assert.ok(Math.abs(micro.cvd - expectedCvd) < 1e-3);
  assert.ok(micro.vwap > 89000 && micro.vwap < 91000);
  assert.ok(micro.poc > 0 && micro.vah >= micro.poc && micro.val <= micro.poc);
  assert.ok(micro.bars[1999].emaFast > 0 && micro.bars[1999].emaSlow > 0 && micro.bars[1999].atr > 0);
  assert.equal(micro.bars[1999].heatmap.length, 0);
  assert.ok(micro.bars[0].openTime < micro.bars[1999].openTime);
});

