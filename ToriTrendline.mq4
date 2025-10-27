//+------------------------------------------------------------------+
//|                                                    ToriTrendline |
//|                                    v1.0 (2025-08-28, London/UK)  |
//|  MT4 Expert Advisor implementing the "Trendline Bounce" and      |
//|  "Trendline Break" setups from Tori Trades' playbook.            |
//|                                                                  |
//|  Key idea: Use two manually drawn trendlines on the chart:       |
//|   - Action Line  : signals entry (touch for Bounce; break for Break)
//|   - Safety Line  : defines/controls risk (Bounce: same as Action;
//|                    Break: opposing line used as stop/trailing).  |
//|                                                                  |
//|  HOW TO USE                                                      |
//|  1) Draw *two* Trendline objects (MT4: Insert -> Lines -> Trendline).
//|  2) Name them with keywords so EA can find them (case-insensitive):
//|       - Action line  -> name contains "ACTION"  (e.g., "TL_ACTION")
//|       - Safety line  -> name contains "SAFETY"  (e.g., "TL_SAFETY")
//|     For *Bounce* setups you can draw only the Action line and set
//|     UseSeparateSafetyLine=false.                                  |
//|  3) Attach EA on H4 (recommended), load defaults or tweak Inputs. |
//|                                                                  |
//|  NOTES                                                           |
//|  - Entry is only evaluated on *bar close* to avoid intrabar noise.
//|  - Touchpoint counting is approximate: we detect bar ranges that
//|    intersect the line within a tolerance (TouchTolPips).         |
//|  - The EA enforces a minimum age between line's first anchor and
//|    "now" in days to approximate the ">= 1 week of data" rule.     |
//|  - Always backtest/forward-test; behavior depends on broker feeds.|
//+------------------------------------------------------------------+
#property strict

//------------------------------ Inputs
enum StrategyMode { MODE_BOUNCE=0, MODE_BREAK_TP2=1, MODE_BREAK_TP3=2 };
input StrategyMode  Mode                      = MODE_BOUNCE;

input string   Inp___LINES____                = "=== LINES & DETECTION ===";
input bool     UseSeparateSafetyLine          = true;         // Bounce: can be false (safety=action)
input int      TouchLookbackBars              = 500;          // bars to scan for touch counting
input int      MinTouchpointsReq              = 2;            // Bounce min touchpoints
input int      MinDaysFromFirstAnchor         = 7;            // ~ 1 week requirement
input double   TouchTolPips                   = 5.0;          // distance tolerance to consider a touch

input string   Inp___ENTRY____                = "=== ENTRY & VALIDATION ===";
input bool     EnforceH4Timeframe             = true;         // recommend H4
input bool     ConfirmOnCloseOnly             = true;         // wait for candle close for signals
input double   MaxRiskGapPoints               = 800.0;        // max distance between Action & Safety at entry (Break)

input string   Inp___RISK____                 = "=== RISK ===";
input bool     OneTradePerSymbol              = true;
input int      MagicNumber                    = 260825;
input string   TradeComment                   = "ToriTrendline";
input double   FixedLots                      = 0.10;
input bool     UseRiskPercent                 = true;
input double   RiskPercent                    = 1.0;          // % equity per trade
input double   SL_OffsetPips                  = 2.0;          // place SL slightly beyond the line
input double   MaxSpreadPoints                = 30.0;
input int      Slippage                       = 3;

input string   Inp___TIME____                 = "=== TIME WINDOW (Server Time) ===";
input int      StartHour_Server               = 0;
input int      EndHour_Server                 = 23;

input string   Inp___MGMT____                 = "=== MANAGEMENT ===";
input bool     TrailAlongLine                 = true;         // move SL along the line each new bar
input bool     MoveToBE                       = false;        // optional: move to BE after X pips
input double   BE_TriggerPips                 = 10.0;
input double   BE_OffsetPips                  = 1.0;

//------------------------------ Helpers
double PointsPerPip(){ if(Digits==3 || Digits==5) return 10.0; return 1.0; }
double PipsToPoints(double p){ return p*PointsPerPip(); }
double GetSpreadPoints(){ return MarketInfo(Symbol(), MODE_SPREAD); }
bool IsWithinTradingWindow(datetime now)
{
   int h = TimeHour(now);
   if(StartHour_Server<=EndHour_Server) return (h>=StartHour_Server && h<=EndHour_Server);
   return (h>=StartHour_Server || h<=EndHour_Server);
}
bool BarsOk(int need=200){ return (Bars > need); }

//------------------------------ Trendline math
bool GetTrendlineXY(string name, datetime &t1, double &p1, datetime &t2, double &p2)
{
   if(ObjectFind(0, name) < 0) return false;
   if(ObjectGetInteger(0, name, OBJPROP_TYPE) != OBJ_TREND) return false;
   t1 = (datetime)ObjectGetInteger(0, name, OBJPROP_TIME1);
   t2 = (datetime)ObjectGetInteger(0, name, OBJPROP_TIME2);
   p1 = ObjectGetDouble(0, name, OBJPROP_PRICE1);
   p2 = ObjectGetDouble(0, name, OBJPROP_PRICE2);
   return (t1>0 && t2>0 && p1>0 && p2>0 && t2!=t1);
}
double TrendlinePriceAt(string name, datetime t)
{
   datetime t1,t2; double p1,p2;
   if(!GetTrendlineXY(name,t1,p1,t2,p2)) return 0.0;
   double k = (double)(t - t1) / (double)(t2 - t1);
   return p1 + (p2 - p1)*k;
}
double TrendlineSlope(string name)
{
   datetime t1,t2; double p1,p2;
   if(!GetTrendlineXY(name,t1,p1,t2,p2)) return 0.0;
   return (p2 - p1) / (double)(t2 - t1);
}
int CountTouches(string name, int lookbackBars, double tolPips)
{
   int touches=0;
   double tol = PipsToPoints(tolPips)*Point;
   for(int i=1; i<=lookbackBars && i<Bars; i++)
   {
      datetime bt = iTime(Symbol(), Period(), i);
      double lp = TrendlinePriceAt(name, bt);
      if(lp<=0) continue;
      double hi = iHigh(Symbol(), Period(), i);
      double lo = iLow (Symbol(), Period(), i);
      // bar intersects a small channel around the line
      if( (lo - tol) <= lp && (hi + tol) >= lp )
         touches++;
   }
   return touches;
}
datetime FirstAnchorTime(string name)
{
   datetime t1,t2; double p1,p2;
   if(!GetTrendlineXY(name,t1,p1,t2,p2)) return 0;
   return MathMin(t1,t2);
}
bool NameHas(string name, string key) // case-insensitive contains
{
   string n = StringToLower(name);
   string k = StringToLower(key);
   return (StringFind(n,k,0) >= 0);
}

// Find first trendline whose name contains a key
bool FindLineByKey(string key, string &outName)
{
   int total = ObjectsTotal(0,-1,-1);
   for(int i=0;i<total;i++)
   {
      string nm = ObjectName(0,i);
      if(ObjectGetInteger(0,nm,OBJPROP_TYPE) != OBJ_TREND) continue;
      if(NameHas(nm,key)) { outName = nm; return true; }
   }
   return false;
}

//------------------------------ State
string ActionLineName = "";
string SafetyLineName = "";

//------------------------------ Risk & orders
double PipValuePerLot(){ return MarketInfo(Symbol(), MODE_TICKVALUE); }
double CalcLotsByRisk(double stopPoints)
{
   if(!UseRiskPercent) return FixedLots;
   double eq  = AccountEquity();
   double risk= eq*(RiskPercent/100.0);
   double pipVal = PipValuePerLot();
   if(pipVal<=0) return FixedLots;
   double stopPips = stopPoints/PointsPerPip();
   if(stopPips<=0.1) stopPips=0.1;
   double lots = risk/(pipVal*stopPips);
   double step = MarketInfo(Symbol(), MODE_LOTSTEP);
   double minL = MarketInfo(Symbol(), MODE_MINLOT);
   double maxL = MarketInfo(Symbol(), MODE_MAXLOT);
   lots = MathFloor(lots/step)*step;
   if(lots<minL) lots=minL;
   if(lots>maxL) lots=maxL;
   return lots;
}
bool HasOpenPosition()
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

//------------------------------ Entry Logic
void EvaluateBounce()
{
   if(ActionLineName=="") return;
   // Direction by slope: positive slope -> we expect bounce long; negative -> bounce short
   double slope = TrendlineSlope(ActionLineName);
   if(slope==0) return;

   int shift = 1; // last closed bar
   datetime bt = iTime(Symbol(), Period(), shift);
   double lp = TrendlinePriceAt(ActionLineName, bt);
   if(lp<=0) return;

   double hi = iHigh(Symbol(), Period(), shift);
   double lo = iLow(Symbol(), Period(), shift);
   double cl = iClose(Symbol(), Period(), shift);
   double tol = PipsToPoints(TouchTolPips)*Point;

   // Touch condition
   bool touched = ( (lo - tol) <= lp && (hi + tol) >= lp );

   // Age & touchpoints
   int touches = CountTouches(ActionLineName, TouchLookbackBars, TouchTolPips);
   datetime ftime = FirstAnchorTime(ActionLineName);
   bool ageOk = (TimeCurrent() - ftime) >= (MinDaysFromFirstAnchor*86400);

   if(!touched || touches < MinTouchpointsReq || !ageOk) return;

   // Respect confirmation: close stays on "expected" side
   if(slope>0)
   {
      // expect long bounce: close above line
      if(cl <= lp) return;
      PlaceTrade(true, lp, false); // Use safety=action
   }
   else
   {
      // expect short bounce: close below line
      if(cl >= lp) return;
      PlaceTrade(false, lp, false);
   }
}

void EvaluateBreak(int minTPReq)
{
   if(ActionLineName=="" || (!UseSeparateSafetyLine && SafetyLineName=="")) return;

   // Need a safety line (opposing) if UseSeparateSafetyLine=true
   if(UseSeparateSafetyLine && SafetyLineName=="") return;

   double slope = TrendlineSlope(ActionLineName);
   if(slope==0) return;

   int shift = 1; // last closed bar
   datetime bt = iTime(Symbol(), Period(), shift);
   double aprice = TrendlinePriceAt(ActionLineName, bt);
   if(aprice<=0) return;

   // touchpoints requirement on action line
   int touches = CountTouches(ActionLineName, TouchLookbackBars, TouchTolPips);
   if(touches < minTPReq) return;

   // age requirement
   datetime ftime = FirstAnchorTime(ActionLineName);
   bool ageOk = (TimeCurrent() - ftime) >= (MinDaysFromFirstAnchor*86400);
   if(!ageOk) return;

   double cl = iClose(Symbol(), Period(), shift);
   bool brokeUp   = (cl > aprice);
   bool brokeDown = (cl < aprice);

   // Determine expected break direction by slope:
   // Downward action line -> long on break up; Upward action line -> short on break down.
   bool longSignal  = (slope < 0 && brokeUp);
   bool shortSignal = (slope > 0 && brokeDown);
   if(!longSignal && !shortSignal) return;

   // If safety line is separate, ensure gap is not too wide
   double sline = aprice;
   if(UseSeparateSafetyLine && SafetyLineName!="")
   {
      sline = TrendlinePriceAt(SafetyLineName, bt);
      if(sline<=0) return;
      double gapPts = MathAbs(aprice - sline)/Point;
      if(gapPts > MaxRiskGapPoints) return; // too far, skip
   }

   PlaceTrade(longSignal, sline, true);
}

//------------------------------ Place & Manage
void PlaceTrade(bool isLong, double linePrice, bool useSafetyLine)
{
   if(OneTradePerSymbol && HasOpenPosition()) return;
   if(GetSpreadPoints() > MaxSpreadPoints) return;

   double entry = isLong ? Ask : Bid;
   double sl_line = linePrice;
   double sl_off  = PipsToPoints(SL_OffsetPips)*Point;
   double sl = isLong ? (sl_line - sl_off) : (sl_line + sl_off);

   double stopPoints = MathAbs(entry - sl)/Point;
   if(stopPoints < 5.0) stopPoints = 5.0; // minimal safety

   double lots = CalcLotsByRisk(stopPoints);
   int type = isLong?OP_BUY:OP_SELL;
   int ticket = OrderSend(Symbol(), type, lots, isLong?Ask:Bid, Slippage, sl, 0, TradeComment, MagicNumber, 0, isLong?clrGreen:clrRed);
   if(ticket>0) Print("Order placed: ", isLong?"BUY":"SELL", " @", entry, " SL@ ", sl);
}

void ManagePositions()
{
   int shift = 1; // manage on last closed bar so line value is stable
   datetime bt = iTime(Symbol(), Period(), shift);

   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol()) continue;
      if(OrderMagicNumber()!=MagicNumber) continue;
      if(OrderType()!=OP_BUY && OrderType()!=OP_SELL) continue;

      bool isLong = (OrderType()==OP_BUY);
      double price = isLong? Bid : Ask;
      double entry = OrderOpenPrice();
      double sl    = OrderStopLoss();
      double tp    = OrderTakeProfit();

      // Move to BE option
      if(MoveToBE && sl>0)
      {
         double trigPts = PipsToPoints(BE_TriggerPips);
         double offPts  = PipsToPoints(BE_OffsetPips);
         double profitPts = isLong? (price-entry)/Point : (entry-price)/Point;
         if(profitPts >= trigPts)
         {
            double be = isLong? (entry + offPts*Point) : (entry - offPts*Point);
            if(isLong && be>sl+Point*0.5)   OrderModify(OrderTicket(), entry, be, tp, 0, clrBlue);
            if(!isLong && be<sl-Point*0.5) OrderModify(OrderTicket(), entry, be, tp, 0, clrBlue);
         }
      }

      // Trailing along the relevant line
      if(TrailAlongLine && bt>0)
      {
         string refLine = (Mode==MODE_BOUNCE && !UseSeparateSafetyLine) ? ActionLineName : SafetyLineName;
         if(refLine=="") refLine = ActionLineName; // fallback
         double lpx = TrendlinePriceAt(refLine, bt);
         if(lpx>0)
         {
            double off = PipsToPoints(SL_OffsetPips)*Point;
            double newSL = isLong ? (lpx - off) : (lpx + off);
            if(isLong && newSL > sl + Point*0.5)   OrderModify(OrderTicket(), entry, newSL, tp, 0, clrBlue);
            if(!isLong && newSL < sl - Point*0.5) OrderModify(OrderTicket(), entry, newSL, tp, 0, clrBlue);
         }
      }
   }
}

//------------------------------ Init / Deinit / Tick
int OnInit()
{
   // Find lines by keywords
   if(!FindLineByKey("action", ActionLineName))
      Print("Action line not found. Name a trendline containing 'ACTION'.");
   if(UseSeparateSafetyLine && !FindLineByKey("safety", SafetyLineName))
      Print("Safety line not found (expected name contains 'SAFETY').");

   if(EnforceH4Timeframe && Period()!=PERIOD_H4)
      Print("Warning: H4 timeframe recommended; you are on period ", Period());

   return(INIT_SUCCEEDED);
}
void OnDeinit(const int reason){}

void OnTick()
{
   // Entries & management on new bar only to reduce noise
   static datetime lastBar=0;
   datetime curBar = iTime(Symbol(), Period(), 0);
   if(curBar != lastBar)
   {
      lastBar = curBar;

      if(!BarsOk()) return;
      if(!IsWithinTradingWindow(TimeCurrent())) return;
      if(GetSpreadPoints() > MaxSpreadPoints) return;

      if(Mode==MODE_BOUNCE)
      {
         EvaluateBounce();
      }
      else if(Mode==MODE_BREAK_TP2)
      {
         EvaluateBreak(2);
      }
      else if(Mode==MODE_BREAK_TP3)
      {
         EvaluateBreak(3);
      }
   }

   ManagePositions();
}
//+------------------------------------------------------------------+
