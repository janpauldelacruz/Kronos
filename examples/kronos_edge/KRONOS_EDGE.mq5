//+------------------------------------------------------------------+
//|                                                   KRONOS_EDGE.mq5 |
//|                 KRONOS EDGE - XAUUSD MT5 Execution EA             |
//| Purpose: Use local Kronos bridge as predictive edge layer         |
//+------------------------------------------------------------------+
#property strict
#property version   "1.00"

#include <Trade/Trade.mqh>

CTrade trade;

input string          InpBridgeURL              = "http://127.0.0.1:7800";
input string          InpAllowedSymbol          = "XAUUSD";
input ENUM_TIMEFRAMES InpSignalTF               = PERIOD_M1;
input ENUM_TIMEFRAMES InpStructureTF            = PERIOD_M5;
input int             InpCandlesToSend          = 256;
input int             InpForecastHorizon        = 5;
input double          InpRiskPercent            = 1.0;
input double          InpDailyLossPercent       = 3.0;
input int             InpMaxSpreadPoints        = 30;
input int             InpMinSLPoints            = 120;
input int             InpMaxSLPoints            = 900;
input int             InpSlippagePoints         = 30;
input double          InpMinConfidence          = 0.58;
input double          InpMinRewardRisk          = 1.20;
input bool            InpUseBuy                 = true;
input bool            InpUseSell                = true;
input bool            InpUseStructureFilter     = true;
input bool            InpUseSessionFilter       = true;
input int             InpSessionStartHour       = 6;
input int             InpSessionEndHour         = 21;
input bool            InpUseKronosExit          = true;
input int             InpRecheckSeconds         = 20;
input bool            InpUseBreakEven           = true;
input double          InpBreakEvenAtR           = 1.0;
input int             InpBreakEvenPlusPoints    = 20;
input bool            InpUseTrailing            = true;
input double          InpTrailStartR            = 1.3;
input double          InpTrailDistanceR         = 0.8;
input long            InpMagic                  = 26050801;

struct KronosSignal
{
   bool ok;
   string direction;
   double confidence;
   double entry_ref;
   double path_tp;
   double path_sl;
   bool should_exit;
   string reason;
};

datetime g_lastBarTime = 0;
datetime g_lastRecheck = 0;
double   g_dayStartEquity = 0.0;
int      g_dayOfYear = -1;

void Log(string s){ Print("[KRONOS_EDGE] ", s); }

int OnInit()
{
   if(InpAllowedSymbol != "" && _Symbol != InpAllowedSymbol)
   {
      Log("Wrong symbol. Expected " + InpAllowedSymbol + " current " + _Symbol);
      return INIT_FAILED;
   }
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippagePoints);
   ResetDailyEquity();
   Log("IMPORTANT: Add " + InpBridgeURL + " to Tools->Options->Expert Advisors->Allowed URLs");
   return INIT_SUCCEEDED;
}

void OnTick()
{
   UpdateDailyState();
   ManageOpenPosition();
   if(IsDailyLossHit()) return;
   if(!IsNewBar()) return;
   if(HasOpenPosition()) return;
   if(!SessionOK()) return;
   if(!SpreadOK()) return;

   KronosSignal sig;
   InitSignal(sig);
   if(!GetKronos("/predict", sig))
   {
      Log("Signal fetch failed: " + sig.reason);
      return;
   }
   if(!sig.ok)
   {
      Log("No signal: " + sig.reason);
      return;
   }
   if(sig.confidence < InpMinConfidence)
   {
      Log("Blocked confidence " + DoubleToString(sig.confidence, 3));
      return;
   }

   int structBias = StructureBias();
   if(InpUseStructureFilter)
   {
      if(sig.direction == "BUY" && structBias < 0){ Log("BUY blocked by structure"); return; }
      if(sig.direction == "SELL" && structBias > 0){ Log("SELL blocked by structure"); return; }
   }

   if(sig.direction == "BUY" && InpUseBuy)  TryOpenBuy(sig);
   if(sig.direction == "SELL" && InpUseSell) TryOpenSell(sig);
}

bool IsNewBar()
{
   datetime t = iTime(_Symbol, InpSignalTF, 0);
   if(t <= 0) return false;
   if(t != g_lastBarTime){ g_lastBarTime = t; return true; }
   return false;
}

bool SessionOK()
{
   if(!InpUseSessionFilter) return true;
   MqlDateTime dt; TimeToStruct(TimeCurrent(), dt);
   if(InpSessionStartHour <= InpSessionEndHour)
      return (dt.hour >= InpSessionStartHour && dt.hour < InpSessionEndHour);
   return (dt.hour >= InpSessionStartHour || dt.hour < InpSessionEndHour);
}

bool SpreadOK()
{
   int spread = (int)SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(spread > InpMaxSpreadPoints)
   {
      Log("Blocked spread " + IntegerToString(spread));
      return false;
   }
   return true;
}

void ResetDailyEquity()
{
   MqlDateTime dt; TimeToStruct(TimeCurrent(), dt);
   g_dayOfYear = dt.day_of_year;
   g_dayStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
}

void UpdateDailyState()
{
   MqlDateTime dt; TimeToStruct(TimeCurrent(), dt);
   if(dt.day_of_year != g_dayOfYear) ResetDailyEquity();
}

bool IsDailyLossHit()
{
   double eq = AccountInfoDouble(ACCOUNT_EQUITY);
   double maxLoss = g_dayStartEquity * InpDailyLossPercent / 100.0;
   if(g_dayStartEquity - eq >= maxLoss)
   {
      Log("Daily loss cap hit");
      return true;
   }
   return false;
}

bool HasOpenPosition()
{
   int type; ulong ticket;
   return GetCurrentPosition(type, ticket);
}

bool GetCurrentPosition(int &posType, ulong &ticket)
{
   for(int i=PositionsTotal()-1; i>=0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(!PositionSelectByTicket(tk)) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol && PositionGetInteger(POSITION_MAGIC) == InpMagic)
      {
         posType = (int)PositionGetInteger(POSITION_TYPE);
         ticket = tk;
         return true;
      }
   }
   return false;
}

string TFToString(ENUM_TIMEFRAMES tf)
{
   if(tf==PERIOD_M1) return "M1"; if(tf==PERIOD_M5) return "M5"; if(tf==PERIOD_M15) return "M15";
   if(tf==PERIOD_M30) return "M30"; if(tf==PERIOD_H1) return "H1"; if(tf==PERIOD_H4) return "H4";
   return "TF";
}

string BuildPayload()
{
   MqlRates rates[]; ArraySetAsSeries(rates, true);
   int copied = CopyRates(_Symbol, InpSignalTF, 0, InpCandlesToSend, rates);
   if(copied < 80) return "";
   string j = "{";
   j += "\"symbol\":\"" + _Symbol + "\",";
   j += "\"timeframe\":\"" + TFToString(InpSignalTF) + "\",";
   j += "\"horizon\":" + IntegerToString(InpForecastHorizon) + ",";
   j += "\"candles\":[";
   for(int i=copied-1; i>=0; i--)
   {
      j += "{";
      j += "\"time\":" + IntegerToString((int)rates[i].time) + ",";
      j += "\"open\":" + DoubleToString(rates[i].open, _Digits) + ",";
      j += "\"high\":" + DoubleToString(rates[i].high, _Digits) + ",";
      j += "\"low\":" + DoubleToString(rates[i].low, _Digits) + ",";
      j += "\"close\":" + DoubleToString(rates[i].close, _Digits) + ",";
      j += "\"volume\":" + DoubleToString((double)rates[i].tick_volume, 0) + ",";
      j += "\"spread\":" + IntegerToString(rates[i].spread);
      j += "}";
      if(i>0) j += ",";
   }
   j += "]}";
   return j;
}

bool PostJSON(string endpoint, string payload, string &response)
{
   string url = InpBridgeURL + endpoint;
   char post[], result[];
   string headers = "Content-Type: application/json\r\n";
   string result_headers = "";
   StringToCharArray(payload, post, 0, WHOLE_ARRAY, CP_UTF8);
   ResetLastError();
   int status = WebRequest("POST", url, headers, 7000, post, result, result_headers);
   response = CharArrayToString(result, 0, -1, CP_UTF8);
   if(status == -1)
   {
      response = "WebRequest error " + IntegerToString(GetLastError()) + " add allowed URL " + InpBridgeURL;
      return false;
   }
   if(status < 200 || status >= 300)
   {
      Log("SendPost: HTTP " + IntegerToString(status) + " url=" + url + " body=" + response);
      return false;
   }
   return true;
}

bool GetKronos(string endpoint, KronosSignal &sig)
{
   InitSignal(sig);
   string payload = BuildPayload();
   if(payload == ""){ sig.reason = "payload empty"; return false; }
   string response;
   if(!PostJSON(endpoint, payload, response)){ sig.reason = response; return false; }
   ParseResponse(response, sig);
   return true;
}

void InitSignal(KronosSignal &s)
{
   s.ok=false; s.direction="FLAT"; s.confidence=0; s.entry_ref=0; s.path_tp=0; s.path_sl=0; s.should_exit=false; s.reason="";
}

void ParseResponse(string json, KronosSignal &s)
{
   s.ok = JsonBool(json, "ok");
   s.direction = JsonString(json, "direction");
   s.confidence = JsonDouble(json, "confidence");
   s.entry_ref = JsonDouble(json, "entry_ref");
   s.path_tp = JsonDouble(json, "path_tp");
   s.path_sl = JsonDouble(json, "path_sl");
   s.should_exit = JsonBool(json, "should_exit");
   s.reason = JsonString(json, "reason");
}

string JsonString(string json, string key)
{
   string pat = "\"" + key + "\":\"";
   int p = StringFind(json, pat); if(p<0) return "";
   p += StringLen(pat);
   int e = StringFind(json, "\"", p); if(e<0) return "";
   return StringSubstr(json, p, e-p);
}

double JsonDouble(string json, string key)
{
   string pat = "\"" + key + "\":";
   int p = StringFind(json, pat); if(p<0) return 0.0;
   p += StringLen(pat);
   int e1 = StringFind(json, ",", p);
   int e2 = StringFind(json, "}", p);
   int e = (e1<0 ? e2 : (e2<0 ? e1 : MathMin(e1,e2)));
   if(e<0) return 0.0;
   return StringToDouble(StringSubstr(json, p, e-p));
}

bool JsonBool(string json, string key)
{
   string pat = "\"" + key + "\":";
   int p = StringFind(json, pat); if(p<0) return false;
   p += StringLen(pat);
   return StringFind(StringSubstr(json, p, 5), "true") == 0;
}

int StructureBias()
{
   MqlRates r[]; ArraySetAsSeries(r, true);
   int n = CopyRates(_Symbol, InpStructureTF, 0, 80, r);
   if(n < 30) return 0;
   double emaFast=0, emaSlow=0;
   for(int i=20; i>=1; i--) emaFast += r[i].close;
   for(int i=50; i>=1; i--) emaSlow += r[i].close;
   emaFast /= 20.0; emaSlow /= 50.0;
   bool bullReclaim = r[1].low < LowestLow(r, 2, 12) && r[1].close > r[1].open && r[1].close > r[2].close;
   bool bearReclaim = r[1].high > HighestHigh(r, 2, 12) && r[1].close < r[1].open && r[1].close < r[2].close;
   if(bullReclaim) return 1;
   if(bearReclaim) return -1;
   if(emaFast > emaSlow) return 1;
   if(emaFast < emaSlow) return -1;
   return 0;
}

double LowestLow(MqlRates &r[], int start, int count)
{
   double v = DBL_MAX;
   for(int i=start; i<start+count && i<ArraySize(r); i++) if(r[i].low < v) v = r[i].low;
   return v;
}

double HighestHigh(MqlRates &r[], int start, int count)
{
   double v = -DBL_MAX;
   for(int i=start; i<start+count && i<ArraySize(r); i++) if(r[i].high > v) v = r[i].high;
   return v;
}

void TryOpenBuy(KronosSignal &s)
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double sl = NormalizeDouble(s.path_sl, _Digits);
   double tp = NormalizeDouble(s.path_tp, _Digits);
   if(sl <= 0 || tp <= 0 || sl >= ask || tp <= ask){ Log("BUY invalid path"); return; }
   double risk = ask - sl, reward = tp - ask;
   if(!RiskDistanceOK(risk)) return;
   double rr = reward / risk;
   if(rr < InpMinRewardRisk){ Log("BUY RR blocked " + DoubleToString(rr,2)); return; }
   double lots = CalcLots(risk);
   if(lots <= 0){ Log("BUY lot calc failed"); return; }
   if(!trade.Buy(lots, _Symbol, ask, sl, tp, "KRONOS BUY"))
      Log("BUY failed " + IntegerToString((int)trade.ResultRetcode()) + " " + trade.ResultRetcodeDescription());
   else Log("BUY opened lots=" + DoubleToString(lots,2) + " conf=" + DoubleToString(s.confidence,3));
}

void TryOpenSell(KronosSignal &s)
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double sl = NormalizeDouble(s.path_sl, _Digits);
   double tp = NormalizeDouble(s.path_tp, _Digits);
   if(sl <= 0 || tp <= 0 || sl <= bid || tp >= bid){ Log("SELL invalid path"); return; }
   double risk = sl - bid, reward = bid - tp;
   if(!RiskDistanceOK(risk)) return;
   double rr = reward / risk;
   if(rr < InpMinRewardRisk){ Log("SELL RR blocked " + DoubleToString(rr,2)); return; }
   double lots = CalcLots(risk);
   if(lots <= 0){ Log("SELL lot calc failed"); return; }
   if(!trade.Sell(lots, _Symbol, bid, sl, tp, "KRONOS SELL"))
      Log("SELL failed " + IntegerToString((int)trade.ResultRetcode()) + " " + trade.ResultRetcodeDescription());
   else Log("SELL opened lots=" + DoubleToString(lots,2) + " conf=" + DoubleToString(s.confidence,3));
}

bool RiskDistanceOK(double risk)
{
   int points = (int)MathRound(risk / _Point);
   if(points < InpMinSLPoints){ Log("SL too tight points=" + IntegerToString(points)); return false; }
   if(points > InpMaxSLPoints){ Log("SL too wide points=" + IntegerToString(points)); return false; }
   return true;
}

double CalcLots(double priceRisk)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney = equity * InpRiskPercent / 100.0;
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0 || tickValue <= 0 || priceRisk <= 0) return 0.0;
   double lossPerLot = (priceRisk / tickSize) * tickValue;
   if(lossPerLot <= 0) return 0.0;
   double lots = riskMoney / lossPerLot;
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   lots = MathMax(minLot, MathMin(maxLot, lots));
   lots = MathFloor(lots / step) * step;
   return NormalizeDouble(lots, 2);
}

void ManageOpenPosition()
{
   int type; ulong ticket;
   if(!GetCurrentPosition(type, ticket)) return;
   if(!PositionSelectByTicket(ticket)) return;

   double open = PositionGetDouble(POSITION_PRICE_OPEN);
   double sl = PositionGetDouble(POSITION_SL);
   double tp = PositionGetDouble(POSITION_TP);
   double price = (type == POSITION_TYPE_BUY ? SymbolInfoDouble(_Symbol, SYMBOL_BID) : SymbolInfoDouble(_Symbol, SYMBOL_ASK));
   double initRisk = MathAbs(open - sl);
   if(initRisk <= 0) return;
   double rNow = (type == POSITION_TYPE_BUY ? (price-open)/initRisk : (open-price)/initRisk);

   if(InpUseBreakEven && rNow >= InpBreakEvenAtR)
   {
      double newSL = (type == POSITION_TYPE_BUY ? open + InpBreakEvenPlusPoints*_Point : open - InpBreakEvenPlusPoints*_Point);
      newSL = NormalizeDouble(newSL, _Digits);
      if((type == POSITION_TYPE_BUY && newSL > sl) || (type == POSITION_TYPE_SELL && (sl == 0 || newSL < sl)))
         trade.PositionModify(ticket, newSL, tp);
   }

   if(InpUseTrailing && rNow >= InpTrailStartR)
   {
      double dist = initRisk * InpTrailDistanceR;
      double newSL = (type == POSITION_TYPE_BUY ? price - dist : price + dist);
      newSL = NormalizeDouble(newSL, _Digits);
      if((type == POSITION_TYPE_BUY && newSL > sl) || (type == POSITION_TYPE_SELL && (sl == 0 || newSL < sl)))
         trade.PositionModify(ticket, newSL, tp);
   }

   if(InpUseKronosExit && TimeCurrent() - g_lastRecheck >= InpRecheckSeconds)
   {
      g_lastRecheck = TimeCurrent();
      KronosSignal s; InitSignal(s);
      if(GetKronos("/recheck", s) && s.ok)
      {
         bool exitNow = s.should_exit;
         if(type == POSITION_TYPE_BUY && s.direction == "SELL" && s.confidence >= InpMinConfidence) exitNow = true;
         if(type == POSITION_TYPE_SELL && s.direction == "BUY" && s.confidence >= InpMinConfidence) exitNow = true;
         if(exitNow)
         {
            if(trade.PositionClose(ticket)) Log("Closed by Kronos recheck");
         }
      }
   }
}
