//+------------------------------------------------------------------+
//|                                              CVD_Scalper.mq5     |
//|                    CVD Crossover Scalper for XAUUSD M1           |
//+------------------------------------------------------------------+
#property copyright "Open Source"
#property version   "1.00"
#property description "CVD Crossover Scalper"
#property description "Reads Institutional_CVD indicator for entry signals"
#property description "Optimized for XAUUSD M1"

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//|                       INPUT PARAMETERS                            |
//+------------------------------------------------------------------+

input group "═══ Risk Management ═══"
input double InpRiskPct      = 0.75;      // Risk per trade (%)
input double InpMaxDailyLoss = 2.5;       // Max daily loss (%)
input bool   InpUseFixedLot  = false;     // Use fixed lot
input double InpFixedLot     = 0.05;      // Fixed lot size
input int    InpMaxSpread    = 30;        // Max spread (points)

input group "═══ CVD Signal ═══"
input string InpCVDName      = "Institutional_CVD"; // CVD indicator name
input bool   InpCVDReset     = true;      // CVD daily session reset
input double InpCVDMinSize   = 100.0;     // Min CVD magnitude at crossover
input int    InpCooldownBars = 3;         // Min bars between trades

input group "═══ Exit & Protection ═══"
input int    InpATRPeriod    = 14;        // ATR period
input double InpSL_ATR       = 0.8;       // Stop loss (xATR)
input double InpTP_ATR       = 1.5;       // Take profit (xATR)
input bool   InpUseBE        = true;      // Enable breakeven
input double InpBE_ATR       = 0.5;       // Breakeven trigger (xATR)
input bool   InpUseTrail     = true;      // Enable trailing stop
input double InpTrailTrig_ATR= 0.8;       // Trailing trigger (xATR)
input double InpTrailStep_ATR= 0.3;       // Trailing step (xATR)

input group "═══ General ═══"
input long   InpMagic        = 20250619;  // Magic number
input int    InpSlippage     = 50;        // Max slippage (points)
input bool   InpDebug        = true;      // Debug logging

//+------------------------------------------------------------------+
//|                       GLOBAL STATE                                |
//+------------------------------------------------------------------+

int    g_hCVD = INVALID_HANDLE;
int    g_hATR = INVALID_HANDLE;
CTrade g_trade;

datetime g_lastBar         = 0;
int      g_barsSinceTrade  = 999;
double   g_dayEquity       = 0;
double   g_peakEquity      = 0;
int      g_lastDay         = -1;
int      g_wins            = 0;
int      g_losses          = 0;
double   g_grossWin        = 0;
double   g_grossLoss       = 0;
int      g_knownDeals      = 0;

//+------------------------------------------------------------------+
//|                          OnInit                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
   g_hCVD = iCustom(_Symbol, PERIOD_CURRENT, InpCVDName, InpCVDReset);
   if(g_hCVD == INVALID_HANDLE)
     {
      Print("ERROR: Cannot load indicator '", InpCVDName, "' — check name/path");
      return INIT_FAILED;
     }

   g_hATR = iATR(_Symbol, PERIOD_CURRENT, InpATRPeriod);
   if(g_hATR == INVALID_HANDLE)
     {
      Print("ERROR: Cannot create ATR handle");
      return INIT_FAILED;
     }

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(InpSlippage);

   long fills = SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((fills & SYMBOL_FILLING_FOK) != 0)
      g_trade.SetTypeFilling(ORDER_FILLING_FOK);
   else if((fills & SYMBOL_FILLING_IOC) != 0)
      g_trade.SetTypeFilling(ORDER_FILLING_IOC);
   else
      g_trade.SetTypeFilling(ORDER_FILLING_RETURN);

   g_dayEquity  = AccountInfoDouble(ACCOUNT_EQUITY);
   g_peakEquity = g_dayEquity;
   g_lastBar    = iTime(_Symbol, PERIOD_CURRENT, 0);

   HistorySelect(0, TimeCurrent());
   g_knownDeals = HistoryDealsTotal();

   Print("CVD Scalper ready | ", _Symbol, " | Indicator: ", InpCVDName);
   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
//|                         OnDeinit                                  |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_hCVD != INVALID_HANDLE) IndicatorRelease(g_hCVD);
   if(g_hATR != INVALID_HANDLE) IndicatorRelease(g_hATR);

   int total = g_wins + g_losses;
   if(total > 0)
     {
      double pf = (g_grossLoss > 0) ? g_grossWin / g_grossLoss : 0;
      Print("--- CVD Scalper Summary ---");
      PrintFormat("Trades: %d | W: %d | L: %d | WR: %.1f%% | PF: %.2f | Net: %.2f",
                  total, g_wins, g_losses, 100.0 * g_wins / total, pf,
                  g_grossWin - g_grossLoss);
     }
  }

//+------------------------------------------------------------------+
//|                          OnTick                                   |
//+------------------------------------------------------------------+
void OnTick()
  {
   CheckNewDay();

   datetime barTime = iTime(_Symbol, PERIOD_CURRENT, 0);
   if(barTime != g_lastBar && barTime > 0)
     {
      g_lastBar = barTime;
      g_barsSinceTrade++;

      int dir = DetectCrossover();

      if(dir != 0 && CanTrade())
         OpenScalp(dir);
     }

   ManagePosition();
   UpdatePeak();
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
         PrintFormat("Scalp closed: %s %.2f", pnl >= 0 ? "WIN" : "LOSS", pnl);
     }
   g_knownDeals = total;
  }

//+------------------------------------------------------------------+
//|                  CVD CROSSOVER DETECTION                          |
//+------------------------------------------------------------------+
int DetectCrossover()
  {
   double cvd[];
   ArraySetAsSeries(cvd, true);

   if(CopyBuffer(g_hCVD, 0, 1, 2, cvd) != 2) return 0;

   // cvd[0] = just closed bar, cvd[1] = bar before that
   double curr = cvd[0];
   double prev = cvd[1];

   if(MathAbs(curr) < InpCVDMinSize) return 0;

   if(prev < 0 && curr > 0)
     {
      if(InpDebug)
         PrintFormat("BUY signal: CVD %.0f -> %.0f", prev, curr);
      return +1;
     }

   if(prev > 0 && curr < 0)
     {
      if(InpDebug)
         PrintFormat("SELL signal: CVD %.0f -> %.0f", prev, curr);
      return -1;
     }

   return 0;
  }

//+------------------------------------------------------------------+
//|                    TRADE VALIDATION                               |
//+------------------------------------------------------------------+
bool CanTrade()
  {
   if(HasPosition()) return false;
   if(g_barsSinceTrade < InpCooldownBars) return false;

   long spread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(spread > InpMaxSpread) return false;

   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(g_dayEquity > 0)
     {
      double dailyPct = (equity - g_dayEquity) / g_dayEquity * 100.0;
      if(dailyPct < -InpMaxDailyLoss) return false;
     }

   return true;
  }

bool HasPosition()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) == InpMagic &&
         PositionGetString(POSITION_SYMBOL) == _Symbol)
         return true;
     }
   return false;
  }

//+------------------------------------------------------------------+
//|                    TRADE EXECUTION                                |
//+------------------------------------------------------------------+
void OpenScalp(int dir)
  {
   double atr = Buf(g_hATR, 0, 1);
   if(atr <= 0) return;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;

   double slDist = atr * InpSL_ATR;
   double tpDist = atr * InpTP_ATR;
   double lot    = CalcLot(slDist);
   if(lot <= 0) return;

   bool ok = false;

   if(dir > 0)
     {
      double sl = NormalizeDouble(tick.ask - slDist, _Digits);
      double tp = NormalizeDouble(tick.ask + tpDist, _Digits);
      ok = g_trade.Buy(lot, _Symbol, tick.ask, sl, tp, "CVD_Scalp");
     }
   else
     {
      double sl = NormalizeDouble(tick.bid + slDist, _Digits);
      double tp = NormalizeDouble(tick.bid - tpDist, _Digits);
      ok = g_trade.Sell(lot, _Symbol, tick.bid, sl, tp, "CVD_Scalp");
     }

   if(ok)
     {
      g_barsSinceTrade = 0;
      PrintFormat("SCALP %s | lot=%.2f | SL=%.2f | TP=%.2f | ATR=%.2f",
                  dir > 0 ? "BUY" : "SELL", lot, slDist, tpDist, atr);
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
//|                  POSITION MANAGEMENT                              |
//+------------------------------------------------------------------+
void ManagePosition()
  {
   double atr = Buf(g_hATR, 0, 1);
   if(atr <= 0) return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;

      long   type  = PositionGetInteger(POSITION_TYPE);
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      double tp    = PositionGetDouble(POSITION_TP);

      MqlTick tick;
      if(!SymbolInfoTick(_Symbol, tick)) continue;

      double price  = (type == POSITION_TYPE_BUY) ? tick.bid : tick.ask;
      double profit = (type == POSITION_TYPE_BUY) ? (price - entry) : (entry - price);

      // Breakeven
      if(InpUseBE && profit >= atr * InpBE_ATR)
        {
         bool slWorse = (type == POSITION_TYPE_BUY  && sl < entry) ||
                        (type == POSITION_TYPE_SELL && sl > entry);
         if(slWorse)
           {
            double newSL = NormalizeDouble(entry, _Digits);
            g_trade.PositionModify(ticket, newSL, tp);
           }
        }

      // Trailing stop
      if(InpUseTrail && profit >= atr * InpTrailTrig_ATR)
        {
         double trailDist = atr * InpTrailStep_ATR;
         double newSL;

         if(type == POSITION_TYPE_BUY)
            newSL = NormalizeDouble(price - trailDist, _Digits);
         else
            newSL = NormalizeDouble(price + trailDist, _Digits);

         bool better = (type == POSITION_TYPE_BUY  && newSL > sl) ||
                       (type == POSITION_TYPE_SELL && (newSL < sl || sl == 0));
         if(better)
            g_trade.PositionModify(ticket, newSL, tp);
        }
     }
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

void UpdatePeak()
  {
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > g_peakEquity) g_peakEquity = equity;
  }
//+------------------------------------------------------------------+
