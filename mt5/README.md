# QuantFlow L2 — MT5 MQL5 Port

`QuantFlow_Engine_EA.mq5` converts the **old snapshot (`quantflow-engine` in `index.html`)** TypeScript engine and non-orderflow strategies to native **MQL5** for MetaTrader 5, including a live on-chart **PnL Dashboard**.

## Converted vs. Omitted
- **Converted (causal, confirmed bar close / zero repaint):**
  - Session **VWAP**, **POC**, **VAH**, **VAL** (70% Value Area outward expansion from session bar volume profile).
  - **EMA9 / EMA21 / ATR14** and 20-bar rolling average volume.
  - **Sign Entropy Chop Gate** (Shannon entropy over bar close polarity weighted by volume, blocking entries above `InpEntropyMax`).
  - Strategy **`Failed Auction`** (probe outside VAH/VAL, wick rejection ≥ 25% of range, close back inside Value Area).
  - Strategy **`VWAP Reclaim`** (cross back across VWAP with volume conviction and close location).
  - 100-point confluence scoring (`Context 25 + Trigger 30 + Conviction 25 + Regime 20`), multi-strategy `+5` confluence bonus, ATR stop clamping, configurable `InpRRTarget` (`0.5–5.0`), `%` balance risk lot sizing, cooldown bars, and **Auto-Breakeven** (`+1.0R` trigger → `+0.12R` lock).
  - **On-Chart PnL Dashboard** reading live MT5 deal history (`NET PnL $`, `TODAY $`, `Win Rate %`, `Profit Factor`, `Expectancy R`, `Max DD %`, `W/B/L`, Open Position `R/$`, and per-strategy breakdown table).
- **Omitted (require true L2 order book / aggressive trade tape unavailable in standard MT5 OHLC):**
  - `Stacked Imbalance`, `CVD Divergence`, `Delta Trap`, L2 DOM Walls, Cont-Kukanov-Stoikov OFI, Micro-price lead, Depth Imbalance, and VPIN buy/sell toxicity buckets.

## How to Install & Run in MT5
1. Open **MetaTrader 5 → File → Open Data Folder**.
2. Copy `QuantFlow_Engine_EA.mq5` into `MQL5/Experts/`.
3. Open **MetaEditor** (`F4`), open `QuantFlow_Engine_EA.mq5`, and press **Compile (`F7`)**.
4. Drag **QuantFlow_Engine_EA** onto any chart (enable **Algo Trading**). Set `InpEnableTrading = false` if you want signals + dashboard only.
