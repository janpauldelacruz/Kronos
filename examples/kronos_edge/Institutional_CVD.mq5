//+------------------------------------------------------------------+
//|                                        Institutional_CVD.mq5     |
//|                             Copyright 2026, Amanda V | KayruYuta |
//+------------------------------------------------------------------+
#property copyright "Amanda V | KayruYuta"
#property link      "https://www.mql5.com"
#property version   "1.02"
#property indicator_separate_window

#property indicator_buffers 2
#property indicator_plots   1

#property indicator_label1  "Cumulative Delta"
#property indicator_type1   DRAW_COLOR_HISTOGRAM
#property indicator_color1  clrSeaGreen, clrIndianRed
#property indicator_style1  STYLE_SOLID
#property indicator_width1  2

input group "=== CVD Settings ==="
input bool InpSessionReset = true; // Reset Delta at Daily Open

double ExtCvdBuffer[];
double ExtCvdColors[];

//+------------------------------------------------------------------+
int OnInit()
  {
   SetIndexBuffer(0, ExtCvdBuffer, INDICATOR_DATA);
   SetIndexBuffer(1, ExtCvdColors, INDICATOR_COLOR_INDEX);

   ArraySetAsSeries(ExtCvdBuffer, false);
   ArraySetAsSeries(ExtCvdColors, false);

   PlotIndexSetDouble(0, PLOT_EMPTY_VALUE, 0.0);
   IndicatorSetInteger(INDICATOR_DIGITS, 0);
   IndicatorSetString(INDICATOR_SHORTNAME, "Inst CVD Flow");

   Print("Institutional CVD V1.02 Initialized.");
   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
int OnCalculate(const int rates_total,
                const int prev_calculated,
                const datetime &time[],
                const double &open[],
                const double &high[],
                const double &low[],
                const double &close[],
                const long &tick_volume[],
                const long &volume[],
                const int &spread[])
  {
   if(rates_total < 1) return(0);

   ArraySetAsSeries(time, false);
   ArraySetAsSeries(open, false);
   ArraySetAsSeries(high, false);
   ArraySetAsSeries(low, false);
   ArraySetAsSeries(close, false);
   ArraySetAsSeries(tick_volume, false);

   int start = (prev_calculated == 0) ? 0 : prev_calculated - 1;

   for(int i = start; i < rates_total; i++)
     {
      double current_vol = (double)tick_volume[i];
      double range = high[i] - low[i];
      double delta = 0;

      if(range > 0)
        {
         double buying  = close[i] - low[i];
         double selling = high[i] - close[i];
         delta = current_vol * (buying - selling) / range;
        }
      else
        {
         if(close[i] > open[i])      delta =  current_vol;
         else if(close[i] < open[i]) delta = -current_vol;
        }

      bool is_new_day = false;
      if(InpSessionReset && i > 0)
        {
         MqlDateTime dt_curr, dt_prev;
         TimeToStruct(time[i], dt_curr);
         TimeToStruct(time[i-1], dt_prev);
         if(dt_curr.day != dt_prev.day) is_new_day = true;
        }

      if(is_new_day || i == 0)
         ExtCvdBuffer[i] = delta;
      else
         ExtCvdBuffer[i] = ExtCvdBuffer[i-1] + delta;

      ExtCvdColors[i] = (ExtCvdBuffer[i] >= 0) ? 0.0 : 1.0;
     }

   return(rates_total);
  }
//+------------------------------------------------------------------+
