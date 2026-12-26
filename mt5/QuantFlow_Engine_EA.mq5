//+------------------------------------------------------------------+
//|                                          QuantFlow_Engine_EA.mq5 |
//|     Converted from old QuantFlow L2 TypeScript Engine & Strategy |
//|  Includes: Session VWAP, POC/VAH/VAL Profile, Bar-Sign Entropy,  |
//|            Failed Auction + VWAP Reclaim, ATR Risk & Auto-BE,    |
//|            and Real-Time MT5 On-Chart PnL Dashboard.             |
//|  Omitted (orderflow/L2-only): Stacked Imbalance, CVD Divergence, |
//|            Delta Trap, L2 DOM Walls, CKS OFI, VPIN buckets.      |
//+------------------------------------------------------------------+
#property copyright "QuantFlow L2 (MT5 Port)"
#property version   "1.00"
#property description "Causal MT5 Expert Advisor ported from QuantFlow L2 TS engine (non-orderflow strategies + PnL dashboard)."

#include <Trade\Trade.mqh>

//--- Input Parameters
input group "=== Execution & Risk ==="
input ulong    InpMagicNumber        = 20261223;  // Magic Number
input bool     InpEnableTrading      = true;      // Enable Live/Tester Execution
input bool     InpUseRiskPct         = true;      // Size Lots by Account Risk %
input double   InpRiskPercent        = 1.0;       // Risk per Trade (% of Balance)
input double   InpFixedLots          = 0.10;      // Fixed Lots (when Risk % disabled)
input double   InpRRTarget           = 2.0;       // Risk:Reward Target (0.5 - 5.0)
input int      InpSlippageTicks      = 1;         // Entry Slippage Buffer (ticks)
input int      InpSlBufferTicks      = 2;         // Stop-Loss Buffer (ticks)
input double   InpAtrStopMult        = 1.05;      // ATR Stop Floor Multiplier
input int      InpMinRiskTicks       = 8;         // Minimum Stop Distance (ticks)
input int      InpMaxRiskTicks       = 340;       // Maximum Stop Distance (ticks, scaled by ATR)
input bool     InpAutoBreakeven      = true;      // Enable Auto-Breakeven Protection
input double   InpBeTriggerR         = 1.0;       // Breakeven Trigger (R)
input double   InpBeLockR            = 0.12;      // Breakeven Stop Lock (R)
input int      InpCooldownBars       = 3;         // Cooldown Bars After Trade Exit
input int      InpDeviationPoints    = 30;        // Max Execution Deviation (points)

input group "=== Strategy & Confluence ==="
input bool     InpStratFailedAuction = true;      // Enable Strategy: Failed Auction
input bool     InpStratVwapReclaim   = true;      // Enable Strategy: VWAP Reclaim
input int      InpMinScore           = 80;        // Minimum Confluence Score (50-95)
input int      InpContextTickTol     = 6;         // Context Level Tolerance (ticks)
input double   InpEntropyMax         = 0.90;      // Max Sign Entropy Chop Gate (0.50-1.00)
input int      InpEntropyWindow      = 48;        // Entropy Rolling Bar Window
input double   InpVolConvictionMult  = 1.05;      // Volume Conviction Mult (VWAP Reclaim)
input bool     InpUseRealVolume      = false;     // Use Real Volume (false = Tick Volume)

input group "=== Session Volume Profile ==="
input int      InpProfileBins        = 160;       // Max Price Bins per Session
input int      InpProfileTickStep    = 0;         // Bin Step in Ticks (0 = Auto)
input double   InpValueAreaPct       = 0.70;      // Value Area Coverage (default 70%)

input group "=== PnL Dashboard ==="
input bool             InpShowDashboard = true;         // Show On-Chart PnL Dashboard
input ENUM_BASE_CORNER InpDashCorner    = CORNER_LEFT_UPPER; // Dashboard Corner
input int              InpDashX         = 14;           // Dashboard X Offset (px)
input int              InpDashY         = 24;           // Dashboard Y Offset (px)
input string           InpDashFont      = "Consolas";   // Monospace Font

//--- QuantFlow Dark Institutional Palette (MQL5 BGR C'r,g,b' literals)
#define QF_BG_PANEL    C'12,16,24'
#define QF_BG_HEADER   C'20,27,39'
#define QF_BG_CARD     C'8,11,16'
#define QF_BORDER      C'35,45,65'
#define QF_TEXT        C'230,237,247'
#define QF_MUTED       C'142,156,181'
#define QF_DIM         C'90,103,128'
#define QF_BUY         C'0,208,156'
#define QF_SELL        C'255,71,105'
#define QF_GOLD        C'245,183,0'
#define QF_VWAP        C'125,211,252'

#define QF_PREFIX      "QF_MT5_"
#define STRAT_FAIL_AUC "Failed Auction"
#define STRAT_VWAP_REC "VWAP Reclaim"

//--- Data Structures
struct BarState
{
   datetime time;
   double   open;
   double   high;
   double   low;
   double   close;
   double   volume;
   double   vwap;
   double   poc;
   double   vah;
   double   val;
   double   emaFast;
   double   emaSlow;
   double   atr;
   double   avgVol;
   double   entropy;
};

struct SignalHit
{
   string type;
   int    score;
   double anchor;
   string reason;
};

struct SignalEval
{
   string direction;      // "LONG" | "SHORT" | "NONE"
   int    total;
   int    contextScore;
   string contextLabel;
   int    triggerScore;
   string triggerType;
   string secondaryTrigger;
   string reason;
   int    convScore;      // Bar conviction / rejection score (max 25)
   int    regimeScore;    // Volume + Entropy + Volatility sanity (max 20)
   double anchorPrice;
   double entropy;
   bool   blockedByEntropy;
   bool   canTrigger;
   double entry;
   double sl;
   double tp;
   double risk;
};

struct StratPerf
{
   int    n;
   int    wins;
   int    be;
   int    losses;
   double netMoney;
   double sumR;
};

struct DealEntryInfo
{
   ulong    posId;
   ulong    orderTicket;
   datetime openTime;
   double   openPrice;
   double   initialSl;
   double   volume;
   long     dealType;
   string   setupType;
};

struct DashboardStats
{
   int       total;
   int       wins;
   int       be;
   int       losses;
   double    winRate;
   double    netMoney;
   double    todayMoney;
   double    grossWinMoney;
   double    grossLossMoney;
   double    profitFactor;
   double    maxDdMoney;
   double    maxDdPct;
   double    totalR;
   double    expectancyR;
   StratPerf failAuc;
   StratPerf vwapRec;
};

//--- Globals
CTrade         g_trade;
datetime       g_lastBarTime      = 0;
datetime       g_sessionDay       = 0;
int            g_cooldownLeft     = 0;
ulong          g_lastPosTicket    = 0;
bool           g_posWasOpen       = false;
double         g_openInitialRisk  = 0.0;
double         g_openInitialEntry = 0.0;
bool           g_openBeMoved      = false;
string         g_openSetup        = "—";

// Session profile state
double         g_profCumPV        = 0.0;
double         g_profCumVol       = 0.0;
double         g_profBasePrice    = 0.0;
double         g_profBinStep      = 0.0;
double         g_profBins[];
double         g_vwap             = 0.0;
double         g_poc              = 0.0;
double         g_vah              = 0.0;
double         g_val              = 0.0;
double         g_prevVwap         = 0.0;

// Indicator state (causal, updated strictly on closed bars)
double         g_emaFast          = 0.0;
double         g_emaSlow          = 0.0;
double         g_atr              = 0.0;
double         g_prevClose        = 0.0;
double         g_prevBarLow       = 0.0;
double         g_prevBarHigh      = 0.0;
double         g_avgVol           = 0.0;
double         g_entropy          = 0.50;
bool           g_stateReady       = false;

// Last evaluation & cached stats
SignalEval     g_lastEval;
DashboardStats g_stats;
datetime       g_lastDashRefresh  = 0;

//--- Utility Helper for non-POD struct initialization (MQL5 forbids ZeroMemory on structs with strings)
void ResetSignalEval(SignalEval &ev)
{
   ev.direction        = "NEUTRAL";
   ev.total            = 0;
   ev.contextScore     = 0;
   ev.contextLabel     = "—";
   ev.triggerScore     = 0;
   ev.triggerType      = "None";
   ev.secondaryTrigger = "";
   ev.reason           = "No active trigger";
   ev.convScore        = 0;
   ev.regimeScore      = 0;
   ev.anchorPrice      = 0.0;
   ev.entropy          = 0.50;
   ev.blockedByEntropy = false;
   ev.canTrigger       = false;
   ev.entry            = 0.0;
   ev.sl               = 0.0;
   ev.tp               = 0.0;
   ev.risk             = 0.0;
}

//+------------------------------------------------------------------+
//| Utility Helpers                                                  |
//+------------------------------------------------------------------+
double ClampD(double v, double lo, double hi)
{
   if(v < lo) return lo;
   if(v > hi) return hi;
   return v;
}

int ClampI(int v, int lo, int hi)
{
   if(v < lo) return lo;
   if(v > hi) return hi;
   return v;
}

double GetTickSize()
{
   double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(ts <= 0.0) ts = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   if(ts <= 0.0) ts = 0.0001;
   return ts;
}

double RoundToTick(double price)
{
   double ts = GetTickSize();
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   return NormalizeDouble(MathRound(price / ts) * ts, digits);
}

double GetBarVolume(const MqlRates &r)
{
   if(InpUseRealVolume && r.real_volume > 0)
      return (double)r.real_volume;
   return (double)MathMax((long)1, r.tick_volume);
}

datetime StartOfDay(datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   dt.hour = 0;
   dt.min  = 0;
   dt.sec  = 0;
   return StructToTime(dt);
}

ENUM_ORDER_TYPE_FILLING ResolveFillingMode()
{
   uint filling = (uint)SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((filling & SYMBOL_FILLING_FOK) == SYMBOL_FILLING_FOK)
      return ORDER_FILLING_FOK;
   if((filling & SYMBOL_FILLING_IOC) == SYMBOL_FILLING_IOC)
      return ORDER_FILLING_IOC;
   return ORDER_FILLING_RETURN;
}

double NormalizeLots(double lots)
{
   double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(lotStep <= 0.0) lotStep = 0.01;
   lots = MathFloor(lots / lotStep) * lotStep;
   lots = ClampD(lots, minLot, maxLot);
   int lotDigits = 2;
   if(lotStep >= 1.0) lotDigits = 0;
   else if(lotStep >= 0.1) lotDigits = 1;
   else if(lotStep >= 0.01) lotDigits = 2;
   else if(lotStep >= 0.001) lotDigits = 3;
   return NormalizeDouble(lots, lotDigits);
}

double CalcPositionLots(double riskDistancePrice)
{
   if(!InpUseRiskPct || riskDistancePrice <= 0.0)
      return NormalizeLots(InpFixedLots);

   double balance   = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskMoney = balance * (ClampD(InpRiskPercent, 0.05, 10.0) / 100.0);
   double tickSize  = GetTickSize();
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickValue <= 0.0)
      return NormalizeLots(InpFixedLots);

   double moneyPerLot = (riskDistancePrice / tickSize) * tickValue;
   if(moneyPerLot <= 0.0)
      return NormalizeLots(InpFixedLots);

   return NormalizeLots(riskMoney / moneyPerLot);
}

//+------------------------------------------------------------------+
//| Session Volume Profile (POC / VAH / VAL) & VWAP                  |
//+------------------------------------------------------------------+
void ResetSessionProfile(double anchorPrice, datetime dayStart)
{
   g_sessionDay    = dayStart;
   g_profCumPV     = 0.0;
   g_profCumVol    = 0.0;
   g_profBasePrice = RoundToTick(anchorPrice);
   double ts       = GetTickSize();
   if(InpProfileTickStep > 0)
      g_profBinStep = ts * InpProfileTickStep;
   else
      g_profBinStep = MathMax(ts, (g_atr > ts ? g_atr * 0.15 : ts * 4.0));

   int nBins = ClampI(InpProfileBins, 40, 400);
   ArrayResize(g_profBins, nBins);
   ArrayInitialize(g_profBins, 0.0);
   g_vwap = anchorPrice;
   g_poc  = anchorPrice;
   g_vah  = anchorPrice;
   g_val  = anchorPrice;
}

void AccumulateBarProfile(const MqlRates &bar)
{
   datetime dayStart = StartOfDay(bar.time);
   if(dayStart != g_sessionDay || ArraySize(g_profBins) == 0)
      ResetSessionProfile((bar.high + bar.low + bar.close) / 3.0, dayStart);

   double vol = GetBarVolume(bar);
   double typ = (bar.high + bar.low + bar.close) / 3.0;
   g_profCumPV  += typ * vol;
   g_profCumVol += vol;
   g_vwap = (g_profCumVol > 0.0) ? (g_profCumPV / g_profCumVol) : typ;

   int nBins = ArraySize(g_profBins);
   int half  = nBins / 2;
   double step = (g_profBinStep > 0.0) ? g_profBinStep : GetTickSize();

   // Distribute bar volume evenly across bins spanning [low..high]
   int loIdx = ClampI(half + (int)MathRound((bar.low  - g_profBasePrice) / step), 0, nBins - 1);
   int hiIdx = ClampI(half + (int)MathRound((bar.high - g_profBasePrice) / step), 0, nBins - 1);
   int span  = MathMax(1, hiIdx - loIdx + 1);
   double perBin = vol / (double)span;
   for(int i = loIdx; i <= hiIdx; i++)
      g_profBins[i] += perBin;

   // Compute POC & 70% Value Area (exact outward expansion matching TS engine)
   int pocIdx = half;
   double maxV = -1.0;
   double totV = 0.0;
   for(int i = 0; i < nBins; i++)
   {
      double bv = g_profBins[i];
      totV += bv;
      if(bv > maxV)
      {
         maxV = bv;
         pocIdx = i;
      }
   }
   g_poc = RoundToTick(g_profBasePrice + (pocIdx - half) * step);
   if(totV <= 0.0)
   {
      g_val = g_poc;
      g_vah = g_poc;
      return;
   }

   double target = totV * ClampD(InpValueAreaPct, 0.50, 0.90);
   double acc    = g_profBins[pocIdx];
   int lo = pocIdx;
   int hi = pocIdx;
   while(acc < target && (lo > 0 || hi < nBins - 1))
   {
      double vLo = (lo > 0) ? g_profBins[lo - 1] : -1.0;
      double vHi = (hi < nBins - 1) ? g_profBins[hi + 1] : -1.0;
      if(vHi >= vLo)
      {
         hi++;
         acc += g_profBins[hi];
      }
      else
      {
         lo--;
         acc += g_profBins[lo];
      }
   }
   g_val = RoundToTick(g_profBasePrice + (lo - half) * step);
   g_vah = RoundToTick(g_profBasePrice + (hi - half) * step);
}

//+------------------------------------------------------------------+
//| Volume-Weighted Bar Sign Entropy (Shannon H = -sum(p log2 p))    |
//| Non-orderflow OHLC equivalent of QuantFlow's trade sign entropy  |
//+------------------------------------------------------------------+
double ComputeBarSignEntropy(const MqlRates &rates[], int startClosedIdx, int count)
{
   int avail = ArraySize(rates);
   int endIdx = MathMin(avail - 1, startClosedIdx + count - 1);
   if(endIdx - startClosedIdx < 6) return 0.50;

   double upVol = 0.0;
   double totVol = 0.0;
   for(int i = startClosedIdx; i <= endIdx; i++)
   {
      double v = GetBarVolume(rates[i]);
      totVol += v;
      if(rates[i].close >= rates[i].open)
         upVol += v;
   }
   if(totVol <= 1e-9) return 0.50;
   double pUp = ClampD(upVol / totVol, 0.0, 1.0);
   double pDn = 1.0 - pUp;
   double h = 0.0;
   double ln2 = MathLog(2.0);
   if(pUp > 0.0) h -= pUp * (MathLog(pUp) / ln2);
   if(pDn > 0.0) h -= pDn * (MathLog(pDn) / ln2);
   return ClampD(h, 0.0, 1.0);
}

//+------------------------------------------------------------------+
//| Warm Up Indicators & Current Session Profile on Startup          |
//+------------------------------------------------------------------+
void WarmupEngine()
{
   int need = 260;
   MqlRates rates[];
   ArraySetAsSeries(rates, false); // chronological oldest -> newest
   int copied = CopyRates(_Symbol, _Period, 1, need, rates); // closed bars only (shift=1)
   if(copied < 25) return;

   double ts = GetTickSize();
   g_emaFast = rates[0].close;
   g_emaSlow = rates[0].close;
   g_atr     = MathMax(ts * 3.0, rates[0].high - rates[0].low);
   g_prevClose = rates[0].close;
   g_prevVwap  = rates[0].close;
   g_prevBarLow  = rates[0].low;
   g_prevBarHigh = rates[0].high;
   g_sessionDay  = 0;

   datetime today = StartOfDay(rates[copied - 1].time);
   for(int i = 0; i < copied; i++)
   {
      double tr = MathMax(rates[i].high - rates[i].low,
                  MathMax(MathAbs(rates[i].high - g_prevClose),
                          MathAbs(rates[i].low  - g_prevClose)));
      if(i > 0)
      {
         g_emaFast = g_emaFast + (2.0 / 10.0) * (rates[i].close - g_emaFast);
         g_emaSlow = g_emaSlow + (2.0 / 22.0) * (rates[i].close - g_emaSlow);
         g_atr     = g_atr     + (2.0 / 15.0) * (tr - g_atr);
      }

      if(StartOfDay(rates[i].time) == today)
      {
         g_prevVwap = g_vwap;
         AccumulateBarProfile(rates[i]);
      }

      g_prevClose   = rates[i].close;
      g_prevBarLow  = rates[i].low;
      g_prevBarHigh = rates[i].high;
   }

   int lb = MathMin(20, copied);
   double vSum = 0.0;
   for(int i = copied - lb; i < copied; i++) vSum += GetBarVolume(rates[i]);
   g_avgVol = (lb > 0) ? (vSum / lb) : 1.0;

   MqlRates desc[];
   ArraySetAsSeries(desc, true);
   int dc = CopyRates(_Symbol, _Period, 1, MathMin(copied, InpEntropyWindow + 2), desc);
   if(dc > 6)
      g_entropy = ComputeBarSignEntropy(desc, 0, MathMin(dc, InpEntropyWindow));

   g_lastBarTime = rates[copied - 1].time;
   g_stateReady  = true;
}

//+------------------------------------------------------------------+
//| Detect Non-Orderflow Strategies on Confirmed Closed Bar          |
//| Ported 1:1 from old QuantFlow TS SignalEngine._detectStrategies  |
//+------------------------------------------------------------------+
int DetectStrategies(const string dir, const BarState &bar, SignalHit &hits[])
{
   bool isLong = (dir == "LONG");
   double ts   = GetTickSize();
   double range     = MathMax(ts, bar.high - bar.low);
   double bodyHigh  = MathMax(bar.open, bar.close);
   double bodyLow   = MathMin(bar.open, bar.close);
   double lowerWick = bodyLow - bar.low;
   double upperWick = bar.high - bodyHigh;
   double closePos  = (bar.close - bar.low) / range; // 0=low, 1=high
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   int count = 0;
   ArrayResize(hits, 0);

   // 1. Failed Auction (probe outside VAH/VAL, fail acceptance, close back inside Value Area)
   if(InpStratFailedAuction && bar.vah > bar.val && bar.val > 0.0)
   {
      double vaSpan = bar.vah - bar.val;
      if(vaSpan >= ts * 6.0)
      {
         if(isLong && bar.low < bar.val - ts && bar.close >= bar.val + ts &&
            bar.close > bar.open && lowerWick >= range * 0.25 && closePos >= 0.55)
         {
            ArrayResize(hits, count + 1);
            hits[count].type   = STRAT_FAIL_AUC;
            hits[count].score  = 26;
            hits[count].anchor = bar.low;
            hits[count].reason = "Failed below VAL " + DoubleToString(bar.val, digits);
            count++;
         }
         else if(!isLong && bar.high > bar.vah + ts && bar.close <= bar.vah - ts &&
                 bar.close < bar.open && upperWick >= range * 0.25 && closePos <= 0.45)
         {
            ArrayResize(hits, count + 1);
            hits[count].type   = STRAT_FAIL_AUC;
            hits[count].score  = 26;
            hits[count].anchor = bar.high;
            hits[count].reason = "Failed above VAH " + DoubleToString(bar.vah, digits);
            count++;
         }
      }
   }

   // 2. VWAP Reclaim (cross back across VWAP with volume conviction & close location)
   if(InpStratVwapReclaim && g_prevClose > 0.0 && bar.vwap > 0.0)
   {
      double pVwap = (g_prevVwap > 0.0) ? g_prevVwap : bar.vwap;
      bool volOk = (bar.avgVol > 0.0) ? (bar.volume >= bar.avgVol * InpVolConvictionMult) : true;
      if(isLong && g_prevClose <= pVwap && bar.close > bar.vwap + ts * 0.5 &&
         closePos >= 0.60 && volOk && bar.close > bar.open)
      {
         ArrayResize(hits, count + 1);
         hits[count].type   = STRAT_VWAP_REC;
         hits[count].score  = 24;
         hits[count].anchor = MathMin(bar.low, g_prevBarLow);
         hits[count].reason = "Reclaimed VWAP " + DoubleToString(bar.vwap, digits);
         count++;
      }
      else if(!isLong && g_prevClose >= pVwap && bar.close < bar.vwap - ts * 0.5 &&
              closePos <= 0.40 && volOk && bar.close < bar.open)
      {
         ArrayResize(hits, count + 1);
         hits[count].type   = STRAT_VWAP_REC;
         hits[count].score  = 24;
         hits[count].anchor = MathMax(bar.high, g_prevBarHigh);
         hits[count].reason = "Lost VWAP " + DoubleToString(bar.vwap, digits);
         count++;
      }
   }

   // Sort descending by score
   if(count == 2 && hits[1].score > hits[0].score)
   {
      SignalHit tmp = hits[0];
      hits[0] = hits[1];
      hits[1] = tmp;
   }
   return count;
}

//+------------------------------------------------------------------+
//| Score One Direction (Exact 100-pt Confluence Architecture)       |
//+------------------------------------------------------------------+
SignalEval ScoreDirection(const string dir, const BarState &bar)
{
   SignalEval ev;
   ResetSignalEval(ev);
   ev.direction = dir;
   ev.entropy = bar.entropy;

   bool isLong = (dir == "LONG");
   double ts   = GetTickSize();
   double tol  = InpContextTickTol * ts;
   double atr  = MathMax(ts * 2.0, bar.atr);
   double price = bar.close;

   // 1. Context Score (0..25 pts): Proximity to VWAP/POC/VAH/VAL + EMA/VWAP trend alignment
   int ctxPts = 0;
   string nearName = "";
   double minDist = 1e18;
   double lvlVals[4];
   string lvlNames[4] = { "VWAP", "POC", "VAH", "VAL" };
   lvlVals[0] = bar.vwap;
   lvlVals[1] = bar.poc;
   lvlVals[2] = bar.vah;
   lvlVals[3] = bar.val;
   for(int i = 0; i < 4; i++)
   {
      if(lvlVals[i] <= 0.0) continue;
      double d = MathAbs(price - lvlVals[i]);
      if(d < minDist)
      {
         minDist = d;
         nearName = lvlNames[i];
      }
   }
   double nearBand = MathMax(tol * 1.5, atr * 0.9);
   if(minDist <= nearBand)
   {
      ctxPts += 17;
      ev.contextLabel = nearName;
   }
   else if(minDist <= nearBand * 2.0)
   {
      ctxPts += 11;
      ev.contextLabel = nearName + "~";
   }
   else
   {
      ev.contextLabel = "Away";
   }

   bool emaAligned = isLong ? (bar.emaFast >= bar.emaSlow) : (bar.emaFast <= bar.emaSlow);
   bool vwapSide   = isLong ? (price <= bar.vwap + atr * 0.6) : (price >= bar.vwap - atr * 0.6);
   if(emaAligned || vwapSide) ctxPts += 8;
   ctxPts = ClampI(ctxPts, 0, 25);

   // 2. Trigger Score (0..30 pts): Failed Auction / VWAP Reclaim + Confluence Bonus
   SignalHit hits[];
   int nHits = DetectStrategies(dir, bar, hits);
   int trgPts = 0;
   double anchor = isLong ? bar.low : bar.high;
   if(nHits > 0)
   {
      ev.triggerType = hits[0].type;
      ev.reason      = hits[0].reason;
      anchor         = hits[0].anchor;
      trgPts         = hits[0].score;
      if(nHits >= 2)
      {
         ev.secondaryTrigger = hits[1].type;
         trgPts = MathMin(30, trgPts + 5);
         ev.reason = hits[0].reason + " + " + hits[1].type;
      }
   }

   // 3. Bar Conviction & Rejection Confirmation (0..25 pts — causal OHLC substitute for L2)
   double range = MathMax(ts, bar.high - bar.low);
   double closePos = (bar.close - bar.low) / range; // 0..1
   double bodyFrac = MathAbs(bar.close - bar.open) / range;
   double closeLoc = closePos * 2.0 - 1.0; // -1..+1
   int convPts = 0;
   if((isLong && closeLoc > 0.35) || (!isLong && closeLoc < -0.35)) convPts += 14;
   else if((isLong && closeLoc > 0.10) || (!isLong && closeLoc < -0.10)) convPts += 9;
   else if((isLong && closeLoc > 0.0) || (!isLong && closeLoc < 0.0)) convPts += 5;

   if(bodyFrac >= 0.45) convPts += 11;
   else if(bodyFrac >= 0.28) convPts += 7;
   else if(emaAligned) convPts += 4;

   // Match old engine's Failed Auction rejection floor (lines 2643-2649)
   if(nHits > 0 && ev.triggerType == STRAT_FAIL_AUC)
   {
      if((isLong && closePos >= 0.60) || (!isLong && closePos <= 0.40))
         convPts = MathMax(convPts, 17);
   }
   convPts = ClampI(convPts, 0, 25);

   // 4. Regime Filter (0..20 pts): Volume Expansion + Low Sign Entropy + Volatility Sanity
   int regPts = 0;
   double volRatio = (bar.avgVol > 0.0) ? (bar.volume / bar.avgVol) : 1.0;
   if(volRatio >= 1.35) regPts += 8;
   else if(volRatio >= 1.05) regPts += 6;
   else if(volRatio >= 0.85) regPts += 3;

   if(bar.entropy <= 0.78) regPts += 7;
   else if(bar.entropy <= InpEntropyMax) regPts += 5;

   if(atr >= ts * 6.0) regPts += 5;
   else if(atr >= ts * 3.0) regPts += 3;
   else regPts = MathMax(0, regPts - 6);
   regPts = ClampI(regPts, 0, 20);

   ev.contextScore = ctxPts;
   ev.triggerScore = trgPts;
   ev.convScore    = convPts;
   ev.regimeScore  = regPts;
   ev.total        = ctxPts + trgPts + convPts + regPts;
   ev.anchorPrice  = RoundToTick(anchor);
   return ev;
}

//+------------------------------------------------------------------+
//| Build Trade Plan & Evaluate Confirmed Closed Bar                 |
//+------------------------------------------------------------------+
SignalEval EvaluateClosedBar(const BarState &bar)
{
   SignalEval lEv = ScoreDirection("LONG", bar);
   SignalEval sEv = ScoreDirection("SHORT", bar);
   SignalEval best = (lEv.total >= sEv.total) ? lEv : sEv;

   best.blockedByEntropy = (bar.entropy > InpEntropyMax);
   best.canTrigger = (!best.blockedByEntropy &&
                      best.total >= InpMinScore &&
                      best.triggerType != "None");

   if(best.canTrigger)
   {
      double ts   = GetTickSize();
      double slip = MathMax(0, InpSlippageTicks) * ts;
      double buf  = MathMax(0, InpSlBufferTicks) * ts;
      double rr   = ClampD(InpRRTarget, 0.5, 5.0);
      double atr  = MathMax(ts * 3.0, bar.atr);
      double atrMult = ClampD(InpAtrStopMult, 0.2, 3.0);
      bool isLong = (best.direction == "LONG");

      double refPrice = isLong ? SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID);
      if(refPrice <= 0.0) refPrice = bar.close;
      double entry   = RoundToTick(isLong ? refPrice + slip : refPrice - slip);
      double rawStop = isLong ? (best.anchorPrice - buf) : (best.anchorPrice + buf);
      double risk    = isLong ? (entry - rawStop) : (rawStop - entry);

      double minRisk = MathMax(InpMinRiskTicks * ts, atr * atrMult);
      double maxRisk = MathMax(InpMaxRiskTicks * ts, atr * 2.4);
      risk = ClampD(risk, minRisk, maxRisk);

      best.entry = entry;
      best.risk  = risk;
      best.sl    = RoundToTick(isLong ? (entry - risk) : (entry + risk));
      best.tp    = RoundToTick(isLong ? (entry + risk * rr) : (entry - risk * rr));
   }
   return best;
}

//+------------------------------------------------------------------+
//| Position Management & Auto-Breakeven                             |
//+------------------------------------------------------------------+
bool HasOpenPosition(ulong &ticketOut)
{
   ticketOut = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC) == InpMagicNumber)
      {
         ticketOut = tk;
         return true;
      }
   }
   return false;
}

void ManageAutoBreakeven()
{
   if(!InpAutoBreakeven) return;
   ulong tk = 0;
   if(!HasOpenPosition(tk)) return;
   if(!PositionSelectByTicket(tk)) return;

   long   pType = PositionGetInteger(POSITION_TYPE);
   double entry = PositionGetDouble(POSITION_PRICE_OPEN);
   double curSl = PositionGetDouble(POSITION_SL);
   double curTp = PositionGetDouble(POSITION_TP);
   double bid   = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask   = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   bool isLong = (pType == POSITION_TYPE_BUY);
   double risk = g_openInitialRisk;
   if(risk <= 0.0 && curSl > 0.0)
   {
      // After EA restart, only derive initial risk if SL is still on the loss side of entry
      bool slStillInitial = isLong ? (curSl < entry) : (curSl > entry);
      if(slStillInitial) risk = MathAbs(entry - curSl);
   }
   if(risk <= 0.0) return;

   double favR = isLong ? ((bid - entry) / risk) : ((entry - ask) / risk);
   if(favR < ClampD(InpBeTriggerR, 0.5, 3.0)) return;

   double lockR = ClampD(InpBeLockR, 0.0, 0.8);
   double newSl = RoundToTick(isLong ? (entry + risk * lockR) : (entry - risk * lockR));
   bool better  = isLong ? (curSl < newSl - GetTickSize() * 0.5)
                         : (curSl == 0.0 || curSl > newSl + GetTickSize() * 0.5);
   if(!better) return;

   if(g_trade.PositionModify(tk, newSl, curTp))
      g_openBeMoved = true;
}

void ExecuteSignal(const SignalEval &ev)
{
   if(!InpEnableTrading || !ev.canTrigger || ev.risk <= 0.0) return;

   double lots = CalcPositionLots(ev.risk);
   if(lots <= 0.0) return;

   string comment = "QF|" + ev.triggerType;
   bool ok = false;
   if(ev.direction == "LONG")
      ok = g_trade.Buy(lots, _Symbol, 0.0, ev.sl, ev.tp, comment);
   else
      ok = g_trade.Sell(lots, _Symbol, 0.0, ev.sl, ev.tp, comment);

   if(ok)
   {
      g_openInitialRisk  = ev.risk;
      g_openInitialEntry = ev.entry;
      g_openBeMoved      = false;
      g_openSetup        = ev.triggerType;
      g_posWasOpen       = true;
      Print("QuantFlow MT5 ENTRY: ", ev.direction, " ", ev.triggerType,
            " Score=", ev.total, " Lots=", lots, " SL=", ev.sl, " TP=", ev.tp,
            " Reason=", ev.reason);
   }
   else
   {
      Print("QuantFlow MT5 Order Failed: ", g_trade.ResultRetcode(), " ", g_trade.ResultRetcodeDescription());
   }
}

//+------------------------------------------------------------------+
//| Historical PnL Calculator (Exact from MT5 Deal History)          |
//+------------------------------------------------------------------+
string ParseSetupFromComment(const string cmt)
{
   if(StringFind(cmt, STRAT_FAIL_AUC) >= 0) return STRAT_FAIL_AUC;
   if(StringFind(cmt, STRAT_VWAP_REC) >= 0) return STRAT_VWAP_REC;
   return "Other";
}

void ComputeHistoryStats()
{
   ZeroMemory(g_stats);
   if(!HistorySelect(0, TimeCurrent())) return;

   int totalDeals = HistoryDealsTotal();
   DealEntryInfo entries[];
   int nEntries = 0;

   // Pass 1: map entry deals by position ID to recover strategy tag & original SL risk
   for(int i = 0; i < totalDeals; i++)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol) continue;
      if((ulong)HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagicNumber) continue;
      long entryFlag = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(entryFlag != DEAL_ENTRY_IN) continue;

      ulong posId = (ulong)HistoryDealGetInteger(tk, DEAL_POSITION_ID);
      ulong ordTk = (ulong)HistoryDealGetInteger(tk, DEAL_ORDER);
      double initSl = 0.0;
      if(ordTk > 0 && HistoryOrderSelect(ordTk))
         initSl = HistoryOrderGetDouble(ordTk, ORDER_SL);

      ArrayResize(entries, nEntries + 1);
      entries[nEntries].posId       = posId;
      entries[nEntries].orderTicket = ordTk;
      entries[nEntries].openTime    = (datetime)HistoryDealGetInteger(tk, DEAL_TIME);
      entries[nEntries].openPrice   = HistoryDealGetDouble(tk, DEAL_PRICE);
      entries[nEntries].initialSl   = initSl;
      entries[nEntries].volume      = HistoryDealGetDouble(tk, DEAL_VOLUME);
      entries[nEntries].dealType    = HistoryDealGetInteger(tk, DEAL_TYPE);
      entries[nEntries].setupType   = ParseSetupFromComment(HistoryDealGetString(tk, DEAL_COMMENT));
      nEntries++;
   }

   // Pass 2: aggregate closed exit deals
   datetime todayStart = StartOfDay(TimeCurrent());
   double tickSize  = GetTickSize();
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double eq = 0.0, peak = 0.0, maxDd = 0.0;
   double startBal = AccountInfoDouble(ACCOUNT_BALANCE);

   for(int i = 0; i < totalDeals; i++)
   {
      ulong tk = HistoryDealGetTicket(i);
      if(tk == 0) continue;
      if(HistoryDealGetString(tk, DEAL_SYMBOL) != _Symbol) continue;
      if((ulong)HistoryDealGetInteger(tk, DEAL_MAGIC) != InpMagicNumber) continue;
      long entryFlag = HistoryDealGetInteger(tk, DEAL_ENTRY);
      if(entryFlag != DEAL_ENTRY_OUT && entryFlag != DEAL_ENTRY_OUT_BY) continue;

      double pnl = HistoryDealGetDouble(tk, DEAL_PROFIT)
                 + HistoryDealGetDouble(tk, DEAL_COMMISSION)
                 + HistoryDealGetDouble(tk, DEAL_SWAP);
      datetime dTime = (datetime)HistoryDealGetInteger(tk, DEAL_TIME);
      ulong posId = (ulong)HistoryDealGetInteger(tk, DEAL_POSITION_ID);

      string setup = "Other";
      double rMult = 0.0;
      for(int j = 0; j < nEntries; j++)
      {
         if(entries[j].posId == posId)
         {
            setup = entries[j].setupType;
            double slDist = MathAbs(entries[j].openPrice - entries[j].initialSl);
            if(slDist > 0.0 && tickSize > 0.0 && tickValue > 0.0 && entries[j].volume > 0.0)
            {
               double initRiskUsd = (slDist / tickSize) * tickValue * entries[j].volume;
               if(initRiskUsd > 0.01) rMult = pnl / initRiskUsd;
            }
            break;
         }
      }

      g_stats.total++;
      g_stats.netMoney += pnl;
      g_stats.totalR   += rMult;
      if(dTime >= todayStart) g_stats.todayMoney += pnl;

      bool isBe = (MathAbs(rMult) <= 0.22 && pnl >= -0.01 && MathAbs(rMult) > 0.0);
      if(isBe)
      {
         g_stats.be++;
         if(pnl >= 0.0) g_stats.grossWinMoney += pnl;
         else g_stats.grossLossMoney += MathAbs(pnl);
      }
      else if(pnl > 0.0)
      {
         g_stats.wins++;
         g_stats.grossWinMoney += pnl;
      }
      else
      {
         g_stats.losses++;
         g_stats.grossLossMoney += MathAbs(pnl);
      }

      eq += pnl;
      if(eq > peak) peak = eq;
      double dd = peak - eq;
      if(dd > maxDd) maxDd = dd;

      // Per-strategy bucket
      if(setup == STRAT_FAIL_AUC)
      {
         g_stats.failAuc.n++;
         g_stats.failAuc.netMoney += pnl;
         g_stats.failAuc.sumR     += rMult;
         if(isBe) g_stats.failAuc.be++;
         else if(pnl > 0.0) g_stats.failAuc.wins++;
         else g_stats.failAuc.losses++;
      }
      else if(setup == STRAT_VWAP_REC)
      {
         g_stats.vwapRec.n++;
         g_stats.vwapRec.netMoney += pnl;
         g_stats.vwapRec.sumR     += rMult;
         if(isBe) g_stats.vwapRec.be++;
         else if(pnl > 0.0) g_stats.vwapRec.wins++;
         else g_stats.vwapRec.losses++;
      }
   }

   int decisive = g_stats.wins + g_stats.losses;
   g_stats.winRate = (decisive > 0) ? ((double)g_stats.wins / (double)decisive) * 100.0 : 0.0;
   g_stats.expectancyR = (g_stats.total > 0) ? (g_stats.totalR / (double)g_stats.total) : 0.0;
   g_stats.profitFactor = (g_stats.grossLossMoney > 0.0)
                          ? (g_stats.grossWinMoney / g_stats.grossLossMoney)
                          : ((g_stats.grossWinMoney > 0.0) ? 9.99 : 0.0);
   g_stats.maxDdMoney = maxDd;
   double eqBase = MathMax(1.0, startBal - g_stats.netMoney + peak);
   g_stats.maxDdPct = (maxDd / eqBase) * 100.0;
}

//+------------------------------------------------------------------+
//| On-Chart Institutional PnL Dashboard                             |
//+------------------------------------------------------------------+
void PutRect(const string name, int x, int y, int w, int h, color bg, color border, int zOrder)
{
   string id = QF_PREFIX + name;
   if(ObjectFind(0, id) < 0)
      ObjectCreate(0, id, OBJ_RECTANGLE_LABEL, 0, 0, 0);
   ObjectSetInteger(0, id, OBJPROP_CORNER, InpDashCorner);
   ObjectSetInteger(0, id, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, id, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, id, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, id, OBJPROP_YSIZE, h);
   ObjectSetInteger(0, id, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, id, OBJPROP_COLOR, border);
   ObjectSetInteger(0, id, OBJPROP_BORDER_TYPE, BORDER_FLAT);
   ObjectSetInteger(0, id, OBJPROP_WIDTH, 1);
   ObjectSetInteger(0, id, OBJPROP_BACK, false);
   ObjectSetInteger(0, id, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, id, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, id, OBJPROP_ZORDER, zOrder);
}

void PutLabel(const string name, int x, int y, const string text, color clr, int fontSize = 8, bool bold = false)
{
   string id = QF_PREFIX + name;
   if(ObjectFind(0, id) < 0)
      ObjectCreate(0, id, OBJ_LABEL, 0, 0, 0);
   ObjectSetInteger(0, id, OBJPROP_CORNER, InpDashCorner);
   ObjectSetInteger(0, id, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, id, OBJPROP_YDISTANCE, y);
   ObjectSetString(0, id, OBJPROP_TEXT, text);
   ObjectSetString(0, id, OBJPROP_FONT, InpDashFont);
   ObjectSetInteger(0, id, OBJPROP_FONTSIZE, bold ? fontSize + 1 : fontSize);
   ObjectSetInteger(0, id, OBJPROP_COLOR, clr);
   ObjectSetInteger(0, id, OBJPROP_BACK, false);
   ObjectSetInteger(0, id, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, id, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, id, OBJPROP_ZORDER, 20);
}

void DestroyDashboard()
{
   int total = ObjectsTotal(0, 0, -1);
   for(int i = total - 1; i >= 0; i--)
   {
      string nm = ObjectName(0, i, 0, -1);
      if(StringFind(nm, QF_PREFIX) == 0)
         ObjectDelete(0, nm);
   }
}

string MoneyStr(double v)
{
   string s = (v >= 0.0 ? "+$" : "-$") + DoubleToString(MathAbs(v), 2);
   return s;
}

string RStr(double r)
{
   return (r >= 0.0 ? "+" : "") + DoubleToString(r, 2) + "R";
}

string StratRowText(const string label, const StratPerf &sp)
{
   int dec = sp.wins + sp.losses;
   double wr = (dec > 0) ? ((double)sp.wins / (double)dec) * 100.0 : 0.0;
   string wrTxt = (dec > 0) ? (DoubleToString(wr, 0) + "%") : "--";
   return StringFormat("%-11s %3d  %4s  %8s  %6s", label, sp.n, wrTxt, MoneyStr(sp.netMoney), RStr(sp.sumR));
}

void RenderDashboard()
{
   if(!InpShowDashboard) return;
   int x = InpDashX;
   int y = InpDashY;
   int w = 342;
   int h = 372;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);

   // Shell & header
   PutRect("bg", x, y, w, h, QF_BG_PANEL, QF_BORDER, 10);
   PutRect("hdr", x, y, w, 28, QF_BG_HEADER, QF_BORDER, 11);
   PutLabel("title", x + 10, y + 7, "QUANTFLOW MT5  |  " + _Symbol + " " + EnumToString(_Period), QF_TEXT, 9, true);
   PutLabel("mode", x + w - 82, y + 8, InpEnableTrading ? "LIVE AUTO" : "SIGNAL ONLY", InpEnableTrading ? QF_BUY : QF_GOLD, 8, true);

   // Section 1: Session Profile & Gate
   int rY = y + 36;
   PutRect("sec1", x + 8, rY, w - 16, 46, QF_BG_CARD, QF_BORDER, 12);
   PutLabel("s1_vwap", x + 16, rY + 7, "VWAP: " + DoubleToString(g_vwap, digits) + "   POC: " + DoubleToString(g_poc, digits), QF_VWAP, 8);
   PutLabel("s1_va",   x + 16, rY + 24, "VAL:  " + DoubleToString(g_val, digits) + "   VAH: " + DoubleToString(g_vah, digits), QF_MUTED, 8);
   string gateTxt = (g_entropy > InpEntropyMax) ? ("H " + DoubleToString(g_entropy, 2) + " CHOP") : ("H " + DoubleToString(g_entropy, 2) + " PASS");
   PutLabel("s1_gate", x + w - 92, rY + 24, gateTxt, (g_entropy > InpEntropyMax) ? QF_GOLD : QF_BUY, 8, true);

   // Section 2: Confluence Signal
   rY += 54;
   PutRect("sec2", x + 8, rY, w - 16, 62, QF_BG_CARD, QF_BORDER, 12);
   string dirTxt = (g_lastEval.direction == "" ? "NEUTRAL" : g_lastEval.direction);
   color dirClr = (dirTxt == "LONG") ? QF_BUY : ((dirTxt == "SHORT") ? QF_SELL : QF_MUTED);
   PutLabel("s2_score", x + 16, rY + 7, "SCORE: " + IntegerToString(g_lastEval.total) + "/100   " + dirTxt + "   [>= " + IntegerToString(InpMinScore) + "]", dirClr, 9, true);
   PutLabel("s2_sub", x + 16, rY + 26,
            "CTX " + IntegerToString(g_lastEval.contextScore) + "/25  TRG " + IntegerToString(g_lastEval.triggerScore) +
            "/30  CNV " + IntegerToString(g_lastEval.convScore) + "/25  REG " + IntegerToString(g_lastEval.regimeScore) + "/20",
            QF_MUTED, 8);
   PutLabel("s2_trg", x + 16, rY + 42, "SETUP: " + (g_lastEval.triggerType == "" ? "Scanning..." : g_lastEval.triggerType) + " (" + g_lastEval.contextLabel + ")", QF_TEXT, 8);

   // Section 3: Open Position
   rY += 70;
   PutRect("sec3", x + 8, rY, w - 16, 48, QF_BG_CARD, QF_BORDER, 12);
   ulong posTk = 0;
   if(HasOpenPosition(posTk) && PositionSelectByTicket(posTk))
   {
      bool isLong = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
      double fpnl = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
      double openP = PositionGetDouble(POSITION_PRICE_OPEN);
      double curSl = PositionGetDouble(POSITION_SL);
      double curTp = PositionGetDouble(POSITION_TP);
      double lots  = PositionGetDouble(POSITION_VOLUME);
      double curR  = 0.0;
      if(g_openInitialRisk > 0.0)
      {
         double curP = isLong ? SymbolInfoDouble(_Symbol, SYMBOL_BID) : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
         curR = isLong ? ((curP - openP) / g_openInitialRisk) : ((openP - curP) / g_openInitialRisk);
      }
      PutLabel("s3_hd", x + 16, rY + 7,
               "OPEN " + (isLong ? "LONG " : "SHORT ") + DoubleToString(lots, 2) + "L   " + MoneyStr(fpnl) + " (" + RStr(curR) + ")",
               fpnl >= 0.0 ? QF_BUY : QF_SELL, 8, true);
      PutLabel("s3_lv", x + 16, rY + 26,
               "E " + DoubleToString(openP, digits) + "  " + (g_openBeMoved ? "BE " : "SL ") + DoubleToString(curSl, digits) + "  TP " + DoubleToString(curTp, digits),
               QF_MUTED, 8);
   }
   else
   {
      string cdTxt = (g_cooldownLeft > 0) ? ("Cooldown: " + IntegerToString(g_cooldownLeft) + " bar(s)") : ("Risk: " + DoubleToString(InpRiskPercent, 1) + "%  R:R 1:" + DoubleToString(InpRRTarget, 2));
      PutLabel("s3_hd", x + 16, rY + 7, "NO OPEN POSITION", QF_MUTED, 8, true);
      PutLabel("s3_lv", x + 16, rY + 26, cdTxt, QF_DIM, 8);
   }

   // Section 4: Account PnL KPIs
   rY += 56;
   PutRect("sec4", x + 8, rY, w - 16, 70, QF_BG_CARD, QF_BORDER, 12);
   PutLabel("s4_net", x + 16, rY + 7, "NET PnL: " + MoneyStr(g_stats.netMoney) + "  (" + RStr(g_stats.totalR) + ")",
            g_stats.netMoney >= 0.0 ? QF_BUY : QF_SELL, 9, true);
   PutLabel("s4_day", x + 16, rY + 26, "TODAY:   " + MoneyStr(g_stats.todayMoney) + "   TRADES: " + IntegerToString(g_stats.total) +
            " (" + IntegerToString(g_stats.wins) + "W/" + IntegerToString(g_stats.be) + "B/" + IntegerToString(g_stats.losses) + "L)",
            g_stats.todayMoney >= 0.0 ? QF_BUY : QF_SELL, 8);
   PutLabel("s4_kpi", x + 16, rY + 45, "WR " + DoubleToString(g_stats.winRate, 1) + "%   PF " + DoubleToString(g_stats.profitFactor, 2) +
            "   EXP " + RStr(g_stats.expectancyR) + "   DD -" + DoubleToString(g_stats.maxDdPct, 1) + "%",
            QF_TEXT, 8);

   // Section 5: Strategy Breakdown Table
   rY += 78;
   PutRect("sec5", x + 8, rY, w - 16, 56, QF_BG_CARD, QF_BORDER, 12);
   PutLabel("s5_hdr", x + 16, rY + 6,  "STRATEGY      N    WR      PnL       R", QF_DIM, 8);
   PutLabel("s5_fa",  x + 16, rY + 22, StratRowText("Fail Auc", g_stats.failAuc), g_stats.failAuc.netMoney >= 0.0 ? QF_TEXT : QF_SELL, 8);
   PutLabel("s5_vr",  x + 16, rY + 37, StratRowText("VWAP Rec", g_stats.vwapRec), g_stats.vwapRec.netMoney >= 0.0 ? QF_TEXT : QF_SELL, 8);

   ChartRedraw(0);
}

//+------------------------------------------------------------------+
//| Expert Lifecycle                                                 |
//+------------------------------------------------------------------+
int OnInit()
{
   g_trade.SetExpertMagicNumber(InpMagicNumber);
   g_trade.SetDeviationInPoints(InpDeviationPoints);
   g_trade.SetTypeFilling(ResolveFillingMode());

   ResetSignalEval(g_lastEval);

   WarmupEngine();
   ComputeHistoryStats();
   RenderDashboard();
   EventSetTimer(1);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   DestroyDashboard();
}

void OnTimer()
{
   datetime now = TimeCurrent();
   if(now - g_lastDashRefresh >= 1)
   {
      g_lastDashRefresh = now;
      ComputeHistoryStats();
      RenderDashboard();
   }
}

void OnTick()
{
   // Continuously protect open trade with auto-breakeven
   ulong openTk = 0;
   bool isOpen = HasOpenPosition(openTk);
   if(isOpen)
   {
      g_posWasOpen = true;
      g_lastPosTicket = openTk;
      ManageAutoBreakeven();
   }
   else if(g_posWasOpen)
   {
      // Position just closed -> arm cooldown & refresh PnL stats
      g_posWasOpen = false;
      g_openInitialRisk = 0.0;
      g_openBeMoved = false;
      g_openSetup = "—";
      g_cooldownLeft = MathMax(0, InpCooldownBars);
      ComputeHistoryStats();
   }

   // Strictly evaluate strategies on newly CLOSED confirmed bar (shift = 1, zero repaint)
   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   int copied = CopyRates(_Symbol, _Period, 0, MathMax(25, InpEntropyWindow + 4), rates);
   if(copied < 22) return;

   datetime closedBarTime = rates[1].time;
   if(closedBarTime == g_lastBarTime)
      return; // wait for next confirmed bar close

   if(!g_stateReady)
   {
      WarmupEngine();
      return;
   }

   g_lastBarTime = closedBarTime;
   MqlRates closedBar = rates[1];

   // Update causal EMA9, EMA21, ATR14
   double tr = MathMax(closedBar.high - closedBar.low,
               MathMax(MathAbs(closedBar.high - g_prevClose),
                       MathAbs(closedBar.low  - g_prevClose)));
   g_emaFast = g_emaFast + (2.0 / 10.0) * (closedBar.close - g_emaFast);
   g_emaSlow = g_emaSlow + (2.0 / 22.0) * (closedBar.close - g_emaSlow);
   g_atr     = g_atr     + (2.0 / 15.0) * (tr - g_atr);

   // Update session VWAP & Volume Profile
   g_prevVwap = g_vwap;
   AccumulateBarProfile(closedBar);

   // Update 20-bar rolling average volume & volume-weighted sign entropy
   int lb = MathMin(20, copied - 1);
   double vSum = 0.0;
   for(int i = 1; i <= lb; i++) vSum += GetBarVolume(rates[i]);
   g_avgVol  = (lb > 0) ? (vSum / lb) : 1.0;
   g_entropy = ComputeBarSignEntropy(rates, 1, MathMin(copied - 1, InpEntropyWindow));

   BarState bs;
   bs.time    = closedBar.time;
   bs.open    = closedBar.open;
   bs.high    = closedBar.high;
   bs.low     = closedBar.low;
   bs.close   = closedBar.close;
   bs.volume  = GetBarVolume(closedBar);
   bs.vwap    = g_vwap;
   bs.poc     = g_poc;
   bs.vah     = g_vah;
   bs.val     = g_val;
   bs.emaFast = g_emaFast;
   bs.emaSlow = g_emaSlow;
   bs.atr     = MathMax(GetTickSize() * 2.0, g_atr);
   bs.avgVol  = g_avgVol;
   bs.entropy = g_entropy;

   g_lastEval = EvaluateClosedBar(bs);

   // Persist prior bar fields for next bar's VWAP Reclaim check
   g_prevClose   = closedBar.close;
   g_prevBarLow  = closedBar.low;
   g_prevBarHigh = closedBar.high;

   if(g_cooldownLeft > 0)
      g_cooldownLeft--;

   if(!isOpen && g_cooldownLeft <= 0 && g_lastEval.canTrigger)
      ExecuteSignal(g_lastEval);

   ComputeHistoryStats();
   RenderDashboard();
}
//+------------------------------------------------------------------+
