//+------------------------------------------------------------------+
//|                                               TraderKane_PO3_SMT |
//|                                   v1.0 (2025-08-28, Europe/London)
//|  Strategy: SMT Divergence + Power of Three (PO3) implementation
//|  Source model: Accumulation -> Manipulation -> Distribution with
//|  50% dealing-range target, SMT divergence confirmation, inversion
//|  zone (FVG/previous S/R) rejection, session/time filters.
//|
//|  IMPORTANT
//|  - This EA encodes a *rules-based approximation* of the playbook.
//|  - Brokers name symbols differently (e.g., "US100", "NAS100", "NQ100", "US500", "SPX500").
//|    Configure SMT_SymbolA/SMT_SymbolB to match your broker for SMT divergence checks.
//|  - Backtest first. Results vary by symbol/feeds/spreads. No guarantees.
//|
//|  Copyright (c) 2025
//+------------------------------------------------------------------+
#property strict

input string   Inp___GENERAL____                 = "=== GENERAL ===";
input int      MagicNumber                       = 905031;
input string   TradeComment                      = "TraderKane_PO3_SMT";
input bool     OneTradePerSymbol                 = true;
input double   FixedLots                         = 0.10;
input bool     UseRiskPercent                    = true;
input double   RiskPercent                       = 1.0;   // % of equity per trade
input int      Slippage                          = 3;      // points
input double   MaxSpreadPoints                   = 30.0;   // spread filter in points

input string   Inp___TIME____                    = "=== TIME ===";
input int      StartHour_Server                  = 0;      // trading window start (server time, inclusive)
input int      EndHour_Server                    = 23;     // trading window end   (server time, inclusive)
input bool     UseEventHour                      = true;   // NY 10:00 (approx) filter (configure to your server time)
input int      EventHour_Server                  = 15;     // default ~15:00 London when NY is on EDT
input int      EventWindow_Minutes               = 90;     // +/- window around event hour

input string   Inp___BIAS____                    = "=== BIAS & VALIDATION ===";
input bool     RequirePrevDaySweep               = true;   // require sweep of PDH/PDL before entries
input double   SweepMinPips                      = 2.0;    // min sweep distance above PDH / below PDL
input bool     RequireH1Flip                     = true;   // require prior H1 candle to flip in entry direction

input string   Inp___SMT____                     = "=== SMT DIVERGENCE ===";
input bool     UseSMT                            = true;
input string   SMT_SymbolA                       = "US100"; // e.g., NAS100/NQ100
input string   SMT_SymbolB                       = "US500"; // e.g., SPX500/US500
input ENUM_TIMEFRAMES SMT_Timeframe              = PERIOD_M5;
input int      SMT_LookbackBars                  = 60;     // lookback bars to form the "session high/low"
input int      SMT_WindowBars                    = 6;      // bars to detect most recent divergence event
input bool     SMT_Bearish_RequireA_HH_B_Not     = true;   // For shorts: A makes HH, B does not
input bool     SMT_Bullish_RequireA_LL_B_Not     = true;   // For longs:  A makes LL, B does not

input string   Inp___ENTRY____                   = "=== ENTRY ===";
input bool     UseFVG_Inversion                  = false;  // optional simple FVG-as-inversion filter
input int      FVG_LookbackBars                  = 30;
input double   FVG_MinSizePoints                 = 10.0;
input int      SwingLookbackBars                 = 10;     // stop above/below this swing

input string   Inp___TARGETS____                 = "=== TARGETS & MANAGEMENT ===";
input int      MinTP_Pips                        = 5;
input bool     Target_DailyMidpoint              = true;   // TP at 50% of previous day's range
input double   TP_Fallback_R_Multiple            = 1.5;    // used if midpoint invalid or behind price
input bool     MoveToBE                          = true;
input double   BE_Trigger_RR                     = 1.0;    // move SL to BE at 1R
input double   BE_Offset_Pips                    = 1.0;    // lock small profit
input bool     UseATR_Trailing                   = false;
input int      ATR_Period                        = 14;
input double   ATR_Mult                          = 2.0;

//--- internal state
datetime lastOrderTime = 0;

//+------------------------------------------------------------------+
//| Utility                                                          |
//+------------------------------------------------------------------+
double PointsPerPip()
{
   if(Digits==3 || Digits==5) return(10.0);
   return(1.0);
}
double PipsToPoints(double pips){ return pips*PointsPerPip(); }
double GetSpreadPoints(){ return (MarketInfo(Symbol(), MODE_SPREAD)); }
bool IsWithinTradingWindow(datetime now)
{
   int h = TimeHour(now);
   if(StartHour_Server<=EndHour_Server)
      return (h>=StartHour_Server && h<=EndHour_Server);
   // wrap-around case
   return (h>=StartHour_Server || h<=EndHour_Server);
}
bool IsWithinEventWindow(datetime now)
{
   if(!UseEventHour) return true;
   datetime today = DateOfDay(now);
   datetime center = today + EventHour_Server*3600; // EventHour on server time
   int minutes = (int)MathAbs((now - center)/60);
   return(minutes <= EventWindow_Minutes);
}
datetime DateOfDay(datetime t)
{
   MqlDateTime s; TimeToStruct(t, s);
   s.hour=0; s.min=0; s.sec=0;
   return(StructToTime(s));
}
bool BarsAvailable(string sym, ENUM_TIMEFRAMES tf, int count=100)
{
   if(!SymbolSelect(sym,true)) return false;
   if(iBars(sym,tf) < count) return false;
   return true;
}

// Previous day H/L (uses D1 where shift 1 is previous day)
bool GetPrevDayHL(string sym, double &pdh, double &pdl)
{
   if(iBars(sym, PERIOD_D1) < 2) return false;
   pdh = iHigh(sym, PERIOD_D1, 1);
   pdl = iLow(sym, PERIOD_D1, 1);
   return true;
}
double GetDailyMidpoint(string sym)
{
   double h,l; if(!GetPrevDayHL(sym,h,l)) return 0;
   return (h + l) * 0.5;
}
bool TodayHitMidpoint(bool isShort, string sym)
{
   double mid = GetDailyMidpoint(sym);
   if(mid==0) return false;
   double dHi = iHigh(sym, PERIOD_D1, 0);
   double dLo = iLow(sym,  PERIOD_D1, 0);
   if(isShort) return (dLo <= mid); // already delivered to mid
   else        return (dHi >= mid);
}

// Detect sweep of previous day's H/L
bool CheckPrevDaySweep(bool isShort, string sym, double minSweepPips)
{
   double pdh, pdl; if(!GetPrevDayHL(sym, pdh, pdl)) return false;
   double currHi = iHigh(sym, PERIOD_D1, 0);
   double currLo = iLow(sym,  PERIOD_D1, 0);
   double minSweepPts = PipsToPoints(minSweepPips)*Point;
   if(isShort)
   {
      bool swept = (currHi > pdh + minSweepPts);
      bool backInRange = (Bid < pdh);
      return (swept && backInRange);
   }
   else
   {
      bool swept = (currLo < pdl - minSweepPts);
      bool backInRange = (Ask > pdl);
      return (swept && backInRange);
   }
}

// H1 flip in entry direction (use previous closed H1 candle)
bool H1FlipConfirms(bool isShort, string sym)
{
   if(iBars(sym, PERIOD_H1) < 2) return false;
   double o = iOpen(sym, PERIOD_H1, 1);
   double c = iClose(sym, PERIOD_H1, 1);
   if(isShort) return (c < o);
   else        return (c > o);
}

// Swing High/Low over lookback (on current chart timeframe)
double HighestHigh(int lookback)
{
   double h = High[1];
   for(int i=2; i<=lookback && i<Bars; i++)
      if(High[i] > h) h = High[i];
   return h;
}
double LowestLow(int lookback)
{
   double l = Low[1];
   for(int i=2; i<=lookback && i<Bars; i++)
      if(Low[i] < l) l = Low[i];
   return l;
}

// Optional simple FVG detection (bearish: High[i+1] < Low[i-1], bullish: Low[i+1] > High[i-1])
bool FindRecentFVG(bool bearish, int lookback, double minSizePoints, double &zoneTop, double &zoneBottom)
{
   int maxIdx = MathMin(lookback, Bars-3);
   for(int i=2; i<=maxIdx; i++)
   {
      if(bearish)
      {
         // gap between low of (i) and high of (i-2) after a down impulse
         double up = High[i-1];
         double dn = Low[i+1];
         // Use a conservative definition
         if(up < Low[i] && (Low[i] - up)/Point >= minSizePoints)
         {
            zoneTop = up;
            zoneBottom = Low[i];
            return true;
         }
      }
      else
      {
         double dn2 = Low[i-1];
         double up2 = High[i+1];
         if(dn2 > High[i] && (dn2 - High[i])/Point >= minSizePoints)
         {
            zoneTop = High[i];
            zoneBottom = dn2;
            return true;
         }
      }
   }
   return false;
}

// SMT divergence check (approximate)
// For bearish: SymbolA makes a new HH within SMT_WindowBars vs its prior SMT_LookbackBars; SymbolB does NOT.
bool CheckSMT(bool isShort)
{
   if(!UseSMT) return true;
   if(!BarsAvailable(SMT_SymbolA, SMT_Timeframe) || !BarsAvailable(SMT_SymbolB, SMT_Timeframe)) return false;

   int bars = iBars(SMT_SymbolA, SMT_Timeframe);
   if(bars < SMT_LookbackBars+SMT_WindowBars+2) return false;

   // Helper lambdas simulated
   double A_max_old = -DBL_MAX, A_max_recent = -DBL_MAX;
   double B_max_old = -DBL_MAX, B_max_recent = -DBL_MAX;
   double A_min_old = DBL_MAX,  A_min_recent = DBL_MAX;
   double B_min_old = DBL_MAX,  B_min_recent = DBL_MAX;

   for(int i=SMT_WindowBars+1; i<=SMT_LookbackBars+SMT_WindowBars; i++)
   {
      double Ah = iHigh(SMT_SymbolA, SMT_Timeframe, i);
      double Bh = iHigh(SMT_SymbolB, SMT_Timeframe, i);
      double Al = iLow (SMT_SymbolA, SMT_Timeframe, i);
      double Bl = iLow (SMT_SymbolB, SMT_Timeframe, i);
      if(Ah>A_max_old) A_max_old=Ah; if(Bh>B_max_old) B_max_old=Bh;
      if(Al<A_min_old) A_min_old=Al; if(Bl<B_min_old) B_min_old=Bl;
   }
   for(int i=1; i<=SMT_WindowBars; i++)
   {
      double Ah = iHigh(SMT_SymbolA, SMT_Timeframe, i);
      double Bh = iHigh(SMT_SymbolB, SMT_Timeframe, i);
      double Al = iLow (SMT_SymbolA, SMT_Timeframe, i);
      double Bl = iLow (SMT_SymbolB, SMT_Timeframe, i);
      if(Ah>A_max_recent) A_max_recent=Ah; if(Bh>B_max_recent) B_max_recent=Bh;
      if(Al<A_min_recent) A_min_recent=Al; if(Bl<B_min_recent) B_min_recent=Bl;
   }

   if(isShort)
   {
      bool A_made_HH = (A_max_recent > A_max_old);
      bool B_not_HH  = (B_max_recent <= B_max_old);
      return SMT_Bearish_RequireA_HH_B_Not ? (A_made_HH && B_not_HH) : (A_made_HH || B_not_HH);
   }
   else
   {
      bool A_made_LL = (A_min_recent < A_min_old);
      bool B_not_LL  = (B_min_recent >= B_min_old);
      return SMT_Bullish_RequireA_LL_B_Not ? (A_made_LL && B_not_LL) : (A_made_LL || B_not_LL);
   }
}

// Calculate lot size by risk
double PipValuePerLot(string sym)
{
   // Simplified: MODE_TICKVALUE often returns per *tick*, compatible enough
   return MarketInfo(sym, MODE_TICKVALUE);
}
double CalcLotsByRisk(double stopPoints)
{
   if(!UseRiskPercent) return FixedLots;
   double equity   = AccountEquity();
   double riskCash = equity * (RiskPercent/100.0);
   double pipValue = PipValuePerLot(Symbol()); // per lot
   if(pipValue<=0) return FixedLots;
   double stopPips = (stopPoints/PointsPerPip());
   if(stopPips<=0.0) stopPips=1.0;
   double lots = riskCash / (pipValue * stopPips);
   // normalize to lot step
   double lotstep = MarketInfo(Symbol(), MODE_LOTSTEP);
   double minlot  = MarketInfo(Symbol(), MODE_MINLOT);
   double maxlot  = MarketInfo(Symbol(), MODE_MAXLOT);
   lots = MathFloor(lots/lotstep)*lotstep;
   if(lots<minlot) lots=minlot;
   if(lots>maxlot) lots=maxlot;
   return lots;
}

// Check existing positions
bool HasOpenPositionForSymbol()
{
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol()) continue;
      if(OrderMagicNumber()!=MagicNumber) continue;
      if(OrderType()==OP_BUY || OrderType()==OP_SELL) return true;
   }
   return false;
}

// Entry & management
void TryEntries()
{
   if(OneTradePerSymbol && HasOpenPositionForSymbol()) return;
   if(GetSpreadPoints() > MaxSpreadPoints) return;

   datetime now = TimeCurrent();
   if(!IsWithinTradingWindow(now)) return;
   if(!IsWithinEventWindow(now)) return;

   // SHORT setup (bearish)
   bool short_ok = true;
   if(RequirePrevDaySweep) short_ok = short_ok && CheckPrevDaySweep(true, Symbol(), SweepMinPips);
   if(RequireH1Flip)       short_ok = short_ok && H1FlipConfirms(true, Symbol());
   short_ok = short_ok && CheckSMT(true);
   if(short_ok)
   {
      // Optional inversion/FVG rejection: require last closed bar to have closed below zone top
      if(UseFVG_Inversion)
      {
         double top, bot;
         if(FindRecentFVG(true, FVG_LookbackBars, FVG_MinSizePoints, top, bot))
         {
            if(Close[1] >= top) short_ok = false;
         }
      }
      // Avoid if target already done
      if(Target_DailyMidpoint && TodayHitMidpoint(true, Symbol())) short_ok = false;
   }

   // LONG setup (bullish)
   bool long_ok = true;
   if(RequirePrevDaySweep) long_ok = long_ok && CheckPrevDaySweep(false, Symbol(), SweepMinPips);
   if(RequireH1Flip)       long_ok = long_ok && H1FlipConfirms(false, Symbol());
   long_ok = long_ok && CheckSMT(false);
   if(long_ok)
   {
      if(UseFVG_Inversion)
      {
         double top, bot;
         if(FindRecentFVG(false, FVG_LookbackBars, FVG_MinSizePoints, top, bot))
         {
            if(Close[1] <= bot) long_ok = false;
         }
      }
      if(Target_DailyMidpoint && TodayHitMidpoint(false, Symbol())) long_ok = false;
   }

   // Choose entry by last closed candle momentum: if previous bar bearish & short_ok -> sell; if bullish & long_ok -> buy.
   if(short_ok && (Close[1] < Open[1]))
      PlaceTrade(false);
   else if(long_ok && (Close[1] > Open[1]))
      PlaceTrade(true);
}

void PlaceTrade(bool isLong)
{
   // Determine SL using swing
   double sl=0,tp=0, entry = isLong ? Ask : Bid;

   if(isLong)
   {
      double swing = LowestLow(SwingLookbackBars);
      double stopPoints = (entry - swing)/Point;
      if(stopPoints < 5.0) stopPoints = 5.0; // safety
      double lots = CalcLotsByRisk(stopPoints);
      // TP logic
      if(Target_DailyMidpoint)
      {
         double mid = GetDailyMidpoint(Symbol());
         if(mid>entry) tp = mid; // valid only if ahead of entry
      }
      if(tp==0)
      {
         // fallback to R multiple
         double tpPoints = stopPoints * TP_Fallback_R_Multiple;
         tp = entry + tpPoints*Point;
      }
      sl = entry - stopPoints*Point;

      int ticket = OrderSend(Symbol(), OP_BUY, lots, Ask, Slippage, sl, tp, TradeComment, MagicNumber, 0, clrGreen);
      if(ticket>0) lastOrderTime = TimeCurrent();
   }
   else
   {
      double swing = HighestHigh(SwingLookbackBars);
      double stopPoints = (swing - entry)/Point;
      if(stopPoints < 5.0) stopPoints = 5.0;
      double lots = CalcLotsByRisk(stopPoints);
      if(Target_DailyMidpoint)
      {
         double mid = GetDailyMidpoint(Symbol());
         if(mid<entry) tp = mid;
      }
      if(tp==0)
      {
         double tpPoints = stopPoints * TP_Fallback_R_Multiple;
         tp = entry - tpPoints*Point;
      }
      sl = entry + stopPoints*Point;

      int ticket = OrderSend(Symbol(), OP_SELL, lots, Bid, Slippage, sl, tp, TradeComment, MagicNumber, 0, clrRed);
      if(ticket>0) lastOrderTime = TimeCurrent();
   }
}

void ManagePositions()
{
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol()) continue;
      if(OrderMagicNumber()!=MagicNumber) continue;
      if(OrderType()!=OP_BUY && OrderType()!=OP_SELL)  continue;

      double price = (OrderType()==OP_BUY)? Bid : Ask;
      double entry = OrderOpenPrice();
      double sl    = OrderStopLoss();
      double tp    = OrderTakeProfit();

      double stopDistPoints = MathAbs(entry - sl)/Point;
      if(stopDistPoints<1) continue;

      // Move to BE at R multiple
      if(MoveToBE && sl>0)
      {
         double profitPoints = (OrderType()==OP_BUY)? (price-entry)/Point : (entry-price)/Point;
         if(profitPoints >= BE_Trigger_RR * stopDistPoints)
         {
            double be = (OrderType()==OP_BUY)? (entry + PipsToPoints(BE_Offset_Pips)*Point)
                                             : (entry - PipsToPoints(BE_Offset_Pips)*Point);
            // Only modify if improves SL
            if(OrderType()==OP_BUY && be>sl-Point*0.5)
               OrderModify(OrderTicket(), OrderOpenPrice(), be, tp, 0, clrBlue);
            if(OrderType()==OP_SELL && be<sl+Point*0.5)
               OrderModify(OrderTicket(), OrderOpenPrice(), be, tp, 0, clrBlue);
         }
      }

      // Optional ATR trailing
      if(UseATR_Trailing)
      {
         double atr = iATR(Symbol(), Period(), ATR_Period, 1);
         if(atr>0)
         {
            if(OrderType()==OP_BUY)
            {
               double trailSL = price - ATR_Mult*atr;
               if(trailSL > sl+Point*0.5)
                  OrderModify(OrderTicket(), OrderOpenPrice(), trailSL, tp, 0, clrBlue);
            }
            else
            {
               double trailSL = price + ATR_Mult*atr;
               if(trailSL < sl-Point*0.5)
                  OrderModify(OrderTicket(), OrderOpenPrice(), trailSL, tp, 0, clrBlue);
            }
         }
      }
   }
}

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
{
   // Ensure SMT symbols are selected if used
   if(UseSMT)
   {
      SymbolSelect(SMT_SymbolA, true);
      SymbolSelect(SMT_SymbolB, true);
   }
   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
}

//+------------------------------------------------------------------+
//| Expert tick function                                             |
//+------------------------------------------------------------------+
void OnTick()
{
   // Entries only on new bar close? We'll approximate using lastOrderTime and M1 timer.
   static datetime lastBarTime = 0;
   datetime curBarTime = iTime(Symbol(), Period(), 0);
   if(curBarTime != lastBarTime)
   {
      lastBarTime = curBarTime;
      TryEntries();
   }
   ManagePositions();
}
//+------------------------------------------------------------------+
