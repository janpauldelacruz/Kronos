//+------------------------------------------------------------------+
//|                                       CumulativeDeltaDOM.mq5      |
//|                    Cumulative Delta + DOM Strategy                 |
//|                         Version 1.0                               |
//+------------------------------------------------------------------+
#property copyright "Open Source"
#property version   "1.00"
#property description "Cumulative Delta + Depth of Market EA"
#property description "Proper MQL5 implementation"

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//|                       INPUT PARAMETERS                            |
//+------------------------------------------------------------------+

input group "═══ Risk Management ═══"
input double InpRiskPct       = 1.0;       // Risk per trade (%)
input double InpMaxDailyLoss  = 3.0;       // Max daily loss (%)
input double InpMaxDrawdown   = 15.0;      // Max drawdown (%)
input bool   InpUseFixedLot   = false;     // Use fixed lot size
input double InpFixedLot      = 0.1;       // Fixed lot size
input int    InpMaxPositions  = 2;         // Max open positions
input int    InpCooldownMin   = 15;        // Cooldown between trades (min)

input group "═══ Entry Signals ═══"
input int    InpDeltaLookback = 20;        // Delta lookback (bars)
input double InpMinDelta      = 0.5;       // Min normalized delta (0.0-1.0)
input double InpMinDOMImbal   = 0.3;       // Min DOM imbalance (0.0-1.0)
input int    InpADXThreshold  = 20;        // ADX trend threshold
input int    InpMAFast        = 20;        // Fast MA period
input int    InpMASlow        = 50;        // Slow MA period
input bool   InpNeedConflu    = true;      // Require delta+DOM agreement
input int    InpMinScore      = 60;        // Min signal score (0-100)

input group "═══ Exit & Protection ═══"
input int    InpATRPeriod     = 14;        // ATR period
input double InpSL_ATR        = 1.5;       // Stop loss (xATR)
input double InpTP_ATR        = 3.0;       // Take profit (xATR)
input bool   InpUseBE         = true;      // Enable breakeven
input double InpBE_ATR        = 1.0;       // Breakeven trigger (xATR)
input bool   InpUseTrail      = true;      // Enable trailing stop
input double InpTrailTrig_ATR = 1.5;       // Trailing trigger (xATR)
input double InpTrailStep_ATR = 0.5;       // Trailing step (xATR)
input bool   InpUsePartial    = true;      // Enable partial close
input double InpPartialPct    = 50.0;      // Partial close (%)
input double InpPartialTgt_ATR= 1.5;       // Partial close trigger (xATR)

input group "═══ General ═══"
input long   InpMagic         = 20250618;  // Magic number
input int    InpMaxSpread     = 30;        // Max spread (points)
input int    InpSlippage      = 30;        // Max slippage (points)
input bool   InpDebug         = false;     // Enable debug logging

//+------------------------------------------------------------------+
//|                       INDICATOR HANDLES                           |
//+------------------------------------------------------------------+
int g_hATR    = INVALID_HANDLE;
int g_hADX    = INVALID_HANDLE;
int g_hMAFast = INVALID_HANDLE;
int g_hMASlow = INVALID_HANDLE;

//+------------------------------------------------------------------+
//|                        GLOBAL STATE                               |
//+------------------------------------------------------------------+
CTrade   g_trade;

// Delta engine
double   g_barDelta[];
datetime g_lastBar     = 0;
double   g_liveDelta   = 0;
double   g_prevBid     = 0;

// DOM engine
bool     g_domOK       = false;
double   g_domImbal     = 0.0;

// Partial close tracking
ulong    g_partialDone[];

// Session bookkeeping
datetime g_lastEntry    = 0;
double   g_dayEquity    = 0;
double   g_peakEquity   = 0;
int      g_lastDay      = -1;
int      g_wins         = 0;
int      g_losses       = 0;
double   g_grossWin     = 0;
double   g_grossLoss    = 0;
int      g_knownDeals   = 0;

//+------------------------------------------------------------------+
//|                          OnInit                                   |
//+------------------------------------------------------------------+
int OnInit()
{
   g_hATR    = iATR(_Symbol, PERIOD_CURRENT, InpATRPeriod);
   g_hADX    = iADX(_Symbol, PERIOD_CURRENT, 14);
   g_hMAFast = iMA(_Symbol, PERIOD_CURRENT, InpMAFast, 0, MODE_SMA, PRICE_CLOSE);
   g_hMASlow = iMA(_Symbol, PERIOD_CURRENT, InpMASlow, 0, MODE_SMA, PRICE_CLOSE);

   if(g_hATR == INVALID_HANDLE || g_hADX == INVALID_HANDLE ||
      g_hMAFast == INVALID_HANDLE || g_hMASlow == INVALID_HANDLE)
   {
      Print("ERROR: Failed to create indicator handles");
      return INIT_FAILED;
   }

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(InpSlippage);

   long fillModes = SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((fillModes & SYMBOL_FILLING_FOK) != 0)
      g_trade.SetTypeFilling(ORDER_FILLING_FOK);
   else if((fillModes & SYMBOL_FILLING_IOC) != 0)
      g_trade.SetTypeFilling(ORDER_FILLING_IOC);
   else
      g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

   if(!BuildHistoricalDelta())
   {
      Print("ERROR: Not enough bars to build delta history");
      return INIT_FAILED;
   }

   g_domOK = MarketBookAdd(_Symbol);
   if(!g_domOK && InpDebug)
      Print("DOM not available for ", _Symbol, " — delta-only mode");

   g_dayEquity  = AccountInfoDouble(ACCOUNT_EQUITY);
   g_peakEquity = g_dayEquity;
   g_lastBar    = iTime(_Symbol, PERIOD_CURRENT, 0);
   g_prevBid    = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   HistorySelect(0, TimeCurrent());
   g_knownDeals = HistoryDealsTotal();

   ArrayResize(g_partialDone, 0);

   Print("CumulativeDeltaDOM initialized | ", _Symbol,
         " | DOM: ", g_domOK ? "YES" : "NO");
   return INIT_SUCCEEDED;
}

//+------------------------------------------------------------------+
//|                          OnDeinit                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(g_hATR    != INVALID_HANDLE) IndicatorRelease(g_hATR);
   if(g_hADX    != INVALID_HANDLE) IndicatorRelease(g_hADX);
   if(g_hMAFast != INVALID_HANDLE) IndicatorRelease(g_hMAFast);
   if(g_hMASlow != INVALID_HANDLE) IndicatorRelease(g_hMASlow);
   MarketBookRelease(_Symbol);

   int total = g_wins + g_losses;
   if(total > 0)
   {
      double pf = (g_grossLoss > 0) ? g_grossWin / g_grossLoss : 0;
      Print("--- Session Summary ---");
      PrintFormat("Trades: %d | W: %d | L: %d | WR: %.1f%%",
                  total, g_wins, g_losses, 100.0 * g_wins / total);
      PrintFormat("PF: %.2f | Net: %.2f", pf, g_grossWin - g_grossLoss);
   }
}

//+------------------------------------------------------------------+
//|                          OnTick                                   |
//+------------------------------------------------------------------+
void OnTick()
{
   CheckNewDay();
   UpdateLiveDelta();

   datetime barTime = iTime(_Symbol, PERIOD_CURRENT, 0);
   if(barTime != g_lastBar && barTime > 0)
   {
      CommitBarDelta();
      g_lastBar = barTime;

      int score = 0;
      int dir   = EvaluateSignal(score);

      if(dir != 0 && score >= InpMinScore && CanOpenTrade())
         OpenPosition(dir, score);
   }

   ManagePositions();
   UpdatePeakEquity();
}

//+------------------------------------------------------------------+
//|                       OnBookEvent                                 |
//+------------------------------------------------------------------+
void OnBookEvent(const string &symbol)
{
   if(symbol != _Symbol) return;
   ReadDOM();
}

//+------------------------------------------------------------------+
//|                         OnTrade                                   |
//+------------------------------------------------------------------+
void OnTrade()
{
   HistorySelect(0, TimeCurrent());
   int total = HistoryDealsTotal();

   for(int i = g_knownDeals; i < total; i++)
   {
      ulong ticket = HistoryDealGetTicket(i);
      if(ticket == 0) continue;
      if(HistoryDealGetInteger(ticket, DEAL_MAGIC) != InpMagic) continue;
      if(HistoryDealGetString(ticket, DEAL_SYMBOL) != _Symbol) continue;

      long entry = HistoryDealGetInteger(ticket, DEAL_ENTRY);
      if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_INOUT) continue;

      double pnl = HistoryDealGetDouble(ticket, DEAL_PROFIT)
                  + HistoryDealGetDouble(ticket, DEAL_SWAP)
                  + HistoryDealGetDouble(ticket, DEAL_COMMISSION);

      if(pnl >= 0) { g_wins++;  g_grossWin  += pnl; }
      else         { g_losses++; g_grossLoss += MathAbs(pnl); }

      if(InpDebug)
         PrintFormat("Deal #%d closed: %s %.2f",
                     ticket, pnl >= 0 ? "WIN" : "LOSS", pnl);
   }
   g_knownDeals = total;
   CleanPartialList();
}

//+------------------------------------------------------------------+
//|                 CUMULATIVE DELTA ENGINE                            |
//+------------------------------------------------------------------+

bool BuildHistoricalDelta()
{
   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   int need   = InpDeltaLookback + 10;
   int copied = CopyRates(_Symbol, PERIOD_CURRENT, 1, need, rates);
   if(copied < InpDeltaLookback) return false;

   ArrayResize(g_barDelta, copied);
   for(int i = 0; i < copied; i++)
      g_barDelta[i] = BarDelta(rates[i]);

   g_liveDelta = 0;
   return true;
}

double BarDelta(const MqlRates &bar)
{
   double range = bar.high - bar.low;
   if(range <= 0) return 0;
   double buyPct  = (bar.close - bar.low) / range;
   double sellPct = (bar.high - bar.close) / range;
   return (double)bar.tick_volume * (buyPct - sellPct);
}

void UpdateLiveDelta()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(g_prevBid > 0 && bid != g_prevBid)
      g_liveDelta += (bid > g_prevBid) ? 1.0 : -1.0;
   g_prevBid = bid;
}

void CommitBarDelta()
{
   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   if(CopyRates(_Symbol, PERIOD_CURRENT, 1, 1, rates) != 1) return;

   double d = BarDelta(rates[0]);

   int sz = ArraySize(g_barDelta);
   ArrayResize(g_barDelta, sz + 1);
   for(int i = sz; i > 0; i--)
      g_barDelta[i] = g_barDelta[i - 1];
   g_barDelta[0] = d;

   int cap = InpDeltaLookback + 20;
   if(ArraySize(g_barDelta) > cap)
      ArrayResize(g_barDelta, cap);

   g_liveDelta = 0;
}

double NormalizedDelta(int bars)
{
   bars = MathMin(bars, ArraySize(g_barDelta));
   if(bars <= 0) return 0;

   double cum = 0, absSum = 0;
   for(int i = 0; i < bars; i++)
   {
      cum    += g_barDelta[i];
      absSum += MathAbs(g_barDelta[i]);
   }
   if(absSum <= 0) return 0;
   return MathMax(-1.0, MathMin(1.0, cum / absSum));
}

double DeltaMomentum()
{
   int half = InpDeltaLookback / 2;
   if(ArraySize(g_barDelta) < InpDeltaLookback) return 0;

   double recent = 0, older = 0;
   for(int i = 0; i < half; i++)
      recent += g_barDelta[i];
   for(int i = half; i < InpDeltaLookback; i++)
      older += g_barDelta[i];

   double denom = MathAbs(recent) + MathAbs(older);
   if(denom <= 0) return 0;
   return (recent - older) / denom;
}

//+------------------------------------------------------------------+
//|                       DOM ENGINE                                  |
//+------------------------------------------------------------------+

void ReadDOM()
{
   MqlBookInfo book[];
   if(!MarketBookGet(_Symbol, book) || ArraySize(book) < 4)
   {
      g_domOK = false;
      return;
   }

   double bidVol = 0, askVol = 0;
   for(int i = 0; i < ArraySize(book); i++)
   {
      if(book[i].volume <= 0) continue;
      if(book[i].type == BOOK_TYPE_BUY)       bidVol += (double)book[i].volume;
      else if(book[i].type == BOOK_TYPE_SELL)  askVol += (double)book[i].volume;
   }

   double total = bidVol + askVol;
   g_domImbal = (total > 0) ? (bidVol - askVol) / total : 0;
   g_domOK = true;
}

//+------------------------------------------------------------------+
//|                   SIGNAL GENERATION                               |
//+------------------------------------------------------------------+

int EvaluateSignal(int &score)
{
   score = 0;

   double delta   = NormalizedDelta(InpDeltaLookback);
   double mom     = DeltaMomentum();
   double adx     = Buf(g_hADX, 0, 1);
   double plusDI   = Buf(g_hADX, 1, 1);
   double minusDI  = Buf(g_hADX, 2, 1);
   double maFast  = Buf(g_hMAFast, 0, 1);
   double maSlow  = Buf(g_hMASlow, 0, 1);

   if(adx < 0 || maFast <= 0 || maSlow <= 0) return 0;

   // Direction from delta
   int dir = 0;
   if(delta >  InpMinDelta) dir = +1;
   else if(delta < -InpMinDelta) dir = -1;
   else return 0;

   // === Delta score (0-40) ===
   double absDelta = MathAbs(delta);
   int ds = (int)MathMin(30.0, 30.0 * absDelta);
   bool momAligned = (dir > 0 && mom > 0) || (dir < 0 && mom < 0);
   if(momAligned)
      ds += (int)MathMin(10.0, 10.0 * MathAbs(mom));
   score += ds;

   // === DOM score (0-25) ===
   if(g_domOK)
   {
      double absImbal = MathAbs(g_domImbal);
      bool domAgrees = (dir > 0 && g_domImbal > 0) || (dir < 0 && g_domImbal < 0);

      if(InpNeedConflu && absImbal > InpMinDOMImbal && !domAgrees)
         return 0;

      if(domAgrees)
         score += (int)MathMin(25.0, 25.0 * absImbal);
   }

   // === Trend score (0-25) ===
   bool trendUp   = maFast > maSlow && plusDI > minusDI;
   bool trendDown = maFast < maSlow && minusDI > plusDI;

   if(adx >= InpADXThreshold)
   {
      if((dir > 0 && trendUp) || (dir < 0 && trendDown))
      {
         score += 15;
         score += (int)MathMin(10.0, (adx - InpADXThreshold) * 0.5);
      }
      else if((dir > 0 && trendDown) || (dir < 0 && trendUp))
         return 0;
   }

   // === Price action score (0-10) ===
   MqlRates r[];
   ArraySetAsSeries(r, true);
   if(CopyRates(_Symbol, PERIOD_CURRENT, 1, 1, r) == 1)
   {
      double body = r[0].close - r[0].open;
      if((dir > 0 && body > 0) || (dir < 0 && body < 0))
         score += 10;
   }

   if(InpDebug)
      PrintFormat("Signal: dir=%+d score=%d delta=%.3f mom=%.3f dom=%.3f adx=%.1f",
                  dir, score, delta, mom, g_domImbal, adx);

   return dir;
}

//+------------------------------------------------------------------+
//|                    TRADE VALIDATION                               |
//+------------------------------------------------------------------+

bool CanOpenTrade()
{
   if(CountMyPositions() >= InpMaxPositions) return false;

   if(TimeCurrent() - g_lastEntry < InpCooldownMin * 60) return false;

   long spread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(spread > InpMaxSpread) return false;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(g_dayEquity > 0)
   {
      double dailyPct = (equity - g_dayEquity) / g_dayEquity * 100.0;
      if(dailyPct < -InpMaxDailyLoss) return false;
   }

   if(g_peakEquity > 0)
   {
      double dd = (g_peakEquity - equity) / g_peakEquity * 100.0;
      if(dd > InpMaxDrawdown) return false;
   }

   return true;
}

int CountMyPositions()
{
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) == InpMagic &&
         PositionGetString(POSITION_SYMBOL) == _Symbol)
         count++;
   }
   return count;
}

//+------------------------------------------------------------------+
//|                    TRADE EXECUTION                                |
//+------------------------------------------------------------------+

void OpenPosition(int dir, int score)
{
   double atr = Buf(g_hATR, 0, 1);
   if(atr <= 0) return;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;

   double slDist = atr * InpSL_ATR;
   double tpDist = atr * InpTP_ATR;
   double lot    = CalcLot(slDist);
   if(lot <= 0) return;

   string comment = "CD_DOM_" + IntegerToString(score);
   bool ok = false;

   if(dir > 0)
   {
      double sl = NormalizeDouble(tick.ask - slDist, _Digits);
      double tp = NormalizeDouble(tick.ask + tpDist, _Digits);
      ok = g_trade.Buy(lot, _Symbol, tick.ask, sl, tp, comment);
   }
   else
   {
      double sl = NormalizeDouble(tick.bid + slDist, _Digits);
      double tp = NormalizeDouble(tick.bid - tpDist, _Digits);
      ok = g_trade.Sell(lot, _Symbol, tick.bid, sl, tp, comment);
   }

   if(ok)
   {
      g_lastEntry = TimeCurrent();
      if(InpDebug)
         PrintFormat("Opened %s | lot=%.2f | score=%d | SL=%.1f*ATR | TP=%.1f*ATR",
                     dir > 0 ? "BUY" : "SELL", lot, score, InpSL_ATR, InpTP_ATR);
   }
}

double CalcLot(double slDistance)
{
   if(InpUseFixedLot) return InpFixedLot;
   if(slDistance <= 0) return 0;

   double equity   = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskCash = equity * InpRiskPct / 100.0;
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);

   if(tickSize <= 0 || tickVal <= 0) return 0;

   double lot    = riskCash / (slDistance / tickSize * tickVal);
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   if(step > 0) lot = MathFloor(lot / step) * step;
   return MathMax(minLot, MathMin(maxLot, NormalizeDouble(lot, 2)));
}

//+------------------------------------------------------------------+
//|                 POSITION MANAGEMENT                               |
//+------------------------------------------------------------------+

void ManagePositions()
{
   double atr = Buf(g_hATR, 0, 1);
   if(atr <= 0) return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;

      long   type   = PositionGetInteger(POSITION_TYPE);
      double entry  = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl     = PositionGetDouble(POSITION_SL);
      double tp     = PositionGetDouble(POSITION_TP);
      double volume = PositionGetDouble(POSITION_VOLUME);

      MqlTick tick;
      if(!SymbolInfoTick(_Symbol, tick)) continue;

      double price  = (type == POSITION_TYPE_BUY) ? tick.bid : tick.ask;
      double profit = (type == POSITION_TYPE_BUY) ? (price - entry) : (entry - price);

      // --- Breakeven ---
      if(InpUseBE && profit >= atr * InpBE_ATR)
      {
         bool slWorsesThanEntry =
            (type == POSITION_TYPE_BUY  && sl < entry) ||
            (type == POSITION_TYPE_SELL && sl > entry);

         if(slWorsesThanEntry)
         {
            double newSL = NormalizeDouble(entry, _Digits);
            g_trade.PositionModify(ticket, newSL, tp);
            if(InpDebug) PrintFormat("BE set on #%d", ticket);
         }
      }

      // --- Partial close (once per ticket) ---
      if(InpUsePartial && profit >= atr * InpPartialTgt_ATR && !IsPartialDone(ticket))
      {
         double minLot  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
         double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
         double closeLot = volume * InpPartialPct / 100.0;

         if(lotStep > 0) closeLot = MathFloor(closeLot / lotStep) * lotStep;

         if(closeLot >= minLot && (volume - closeLot) >= minLot)
         {
            if(g_trade.PositionClosePartial(ticket, closeLot))
            {
               MarkPartialDone(ticket);
               if(InpDebug) PrintFormat("Partial close %.2f lots on #%d", closeLot, ticket);
            }
         }
      }

      // --- Trailing stop ---
      if(InpUseTrail && profit >= atr * InpTrailTrig_ATR)
      {
         double trailDist = atr * InpTrailStep_ATR;
         double newSL;

         if(type == POSITION_TYPE_BUY)
            newSL = NormalizeDouble(price - trailDist, _Digits);
         else
            newSL = NormalizeDouble(price + trailDist, _Digits);

         bool better =
            (type == POSITION_TYPE_BUY  && newSL > sl) ||
            (type == POSITION_TYPE_SELL && (newSL < sl || sl == 0));

         if(better)
            g_trade.PositionModify(ticket, newSL, tp);
      }
   }
}

//+------------------------------------------------------------------+
//|                PARTIAL CLOSE TRACKING                             |
//+------------------------------------------------------------------+

bool IsPartialDone(ulong ticket)
{
   for(int i = 0; i < ArraySize(g_partialDone); i++)
      if(g_partialDone[i] == ticket) return true;
   return false;
}

void MarkPartialDone(ulong ticket)
{
   int sz = ArraySize(g_partialDone);
   ArrayResize(g_partialDone, sz + 1);
   g_partialDone[sz] = ticket;
}

void CleanPartialList()
{
   ulong keep[];
   int kept = 0;
   for(int i = 0; i < ArraySize(g_partialDone); i++)
   {
      if(PositionSelectByTicket(g_partialDone[i]))
      {
         ArrayResize(keep, kept + 1);
         keep[kept] = g_partialDone[i];
         kept++;
      }
   }
   ArrayResize(g_partialDone, kept);
   for(int i = 0; i < kept; i++)
      g_partialDone[i] = keep[i];
}

//+------------------------------------------------------------------+
//|                      UTILITIES                                    |
//+------------------------------------------------------------------+

double Buf(int handle, int buffer, int shift)
{
   double val[];
   ArraySetAsSeries(val, true);
   if(CopyBuffer(handle, buffer, shift, 1, val) != 1) return -1;
   return val[0];
}

void CheckNewDay()
{
   MqlDateTime dt;
   TimeCurrent(dt);
   if(dt.day_of_year != g_lastDay)
   {
      g_dayEquity = AccountInfoDouble(ACCOUNT_EQUITY);
      g_lastDay = dt.day_of_year;
   }
}

void UpdatePeakEquity()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > g_peakEquity) g_peakEquity = equity;
}
//+------------------------------------------------------------------+
