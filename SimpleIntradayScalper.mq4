//+------------------------------------------------------------------+
//|                                            SimpleIntradayScalper |
//|                                        v1.0 (2025-08-28, London) |
//|  Strategy: Donchian breakout + EMA200 trend filter for intraday  |
//|  scalps on M1/M5. Optional ATR or fixed-pip SL, fixed TP (scalp),|
//|  breakeven, trailing, spread & session filters.                   |
//+------------------------------------------------------------------+
#property strict

input string   Inp___GENERAL____                 = "=== GENERAL ===";
input int      MagicNumber                       = 180528;
input string   TradeComment                      = "SimpleIntradayScalper";
input bool     OneTradePerSymbol                 = true;
input double   FixedLots                         = 0.10;
input bool     UseRiskPercent                    = true;
input double   RiskPercent                       = 0.5;   // smaller risk for scalps
input double   MaxSpreadPoints                   = 25.0;  // tighten for FX majors
input int      Slippage                          = 2;

input string   Inp___TIME____                    = "=== TIME ===";
input int      StartHour_Server                  = 6;     // session window (server time)
input int      EndHour_Server                    = 18;
input bool     BlockNewsHour                     = false; // simple time block around NY 13:30 releases
input int      NewsHour_Server                   = 13;
input int      NewsBlock_Minutes                 = 60;

input string   Inp___SETUP____                   = "=== SETUP ===";
input int      Donchian_Lookback                 = 20;    // breakout over last N bars
input int      TrendEMA_Period                   = 200;   // trend filter
input int      Cooldown_Bars                     = 5;     // bars to wait after a trade on this symbol

input string   Inp___SLTP____                    = "=== STOPS / TARGETS ===";
enum SLMode { SL_FIXED_PIPS=0, SL_ATR_MULT=1 };
input SLMode   StopMode                          = SL_ATR_MULT;
input int      FixedSL_Pips                      = 8;     // used if SL_FIXED_PIPS
input int      TP_Pips                           = 6;     // scalping TP
input int      ATR_Period                        = 14;    // used if SL_ATR_MULT
input double   ATR_Mult                          = 1.5;
input bool     MoveToBE                          = true;
input int      BE_Trigger_Pips                   = 4;
input int      BE_Offset_Pips                    = 1;
input bool     UseTrail                          = true;
input int      TrailStep_Pips                    = 3;
input int      TrailStart_Pips                   = 5;

double PointsPerPip(){ if(Digits==3 || Digits==5) return 10.0; return 1.0; }
double PipsToPoints(double p){ return p*PointsPerPip(); }
double GetSpreadPoints(){ return(MarketInfo(Symbol(), MODE_SPREAD)); }

datetime lastTradeBarTime = 0;

bool IsWithinTradingWindow(datetime now)
{
   int h = TimeHour(now);
   if(StartHour_Server<=EndHour_Server)
      return (h>=StartHour_Server && h<=EndHour_Server);
   return (h>=StartHour_Server || h<=EndHour_Server);
}
bool IsNewsBlocked(datetime now)
{
   if(!BlockNewsHour) return false;
   datetime day = DateOfDay(now);
   datetime center = day + NewsHour_Server*3600;
   int mins = (int)MathAbs((now-center)/60);
   return (mins <= NewsBlock_Minutes);
}
datetime DateOfDay(datetime t){ MqlDateTime s; TimeToStruct(t,s); s.hour=0; s.min=0; s.sec=0; return StructToTime(s); }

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

double HighestHigh(int lookback)
{
   double h=High[1];
   for(int i=2;i<=lookback && i<Bars;i++) if(High[i]>h) h=High[i];
   return h;
}
double LowestLow(int lookback)
{
   double l=Low[1];
   for(int i=2;i<=lookback && i<Bars;i++) if(Low[i]<l) l=Low[i];
   return l;
}

void TryEntries()
{
   if(OneTradePerSymbol && HasOpenPosition()) return;
   if(GetSpreadPoints() > MaxSpreadPoints) return;

   datetime now = TimeCurrent();
   if(!IsWithinTradingWindow(now)) return;
   if(IsNewsBlocked(now)) return;

   // Only once per new bar
   static datetime lastBar=0;
   datetime curBar = iTime(Symbol(), Period(), 0);
   if(curBar==lastBar) return;
   lastBar=curBar;

   // Cooldown after a trade
   if(lastTradeBarTime!=0 && lastTradeBarTime==iTime(Symbol(), Period(), 1)) return; // just traded last bar
   int barsSinceTrade = 9999;
   if(lastTradeBarTime!=0) barsSinceTrade = iBarShift(Symbol(), Period(), lastTradeBarTime, true);
   if(barsSinceTrade >= 0 && barsSinceTrade < Cooldown_Bars) return;

   double ema = iMA(Symbol(), Period(), TrendEMA_Period, 0, MODE_EMA, PRICE_CLOSE, 1);
   double recentHigh = HighestHigh(Donchian_Lookback);
   double recentLow  = LowestLow (Donchian_Lookback);

   // Breakout check on the last closed candle
   bool bullBreak = (Close[1] > recentHigh && Close[1] > ema);
   bool bearBreak = (Close[1] < recentLow  && Close[1] < ema);

   if(bullBreak) PlaceTrade(true, recentLow);
   else if(bearBreak) PlaceTrade(false, recentHigh);
}

void PlaceTrade(bool isLong, double refLevel)
{
   double entry = isLong ? Ask : Bid;
   double sl=0,tp=0;

   double stopPoints;
   if(StopMode==SL_ATR_MULT)
   {
      double atr = iATR(Symbol(), Period(), ATR_Period, 1);
      if(atr<=0) return;
      stopPoints = (ATR_Mult*atr)/Point;
      if(isLong) sl = entry - stopPoints*Point;
      else       sl = entry + stopPoints*Point;
   }
   else
   {
      stopPoints = PipsToPoints(FixedSL_Pips);
      if(isLong) sl = entry - stopPoints*Point;
      else       sl = entry + stopPoints*Point;
   }

   double lots = CalcLotsByRisk(stopPoints);
   double tpPoints = PipsToPoints(TP_Pips);
   if(isLong) tp = entry + tpPoints*Point;
   else       tp = entry - tpPoints*Point;

   int ticket = OrderSend(Symbol(), isLong?OP_BUY:OP_SELL, lots, isLong?Ask:Bid, Slippage, sl, tp, TradeComment, MagicNumber, 0, isLong?clrGreen:clrRed);
   if(ticket>0) lastTradeBarTime = iTime(Symbol(), Period(), 1);
}

void ManagePositions()
{
   for(int i=OrdersTotal()-1;i>=0;i--)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES)) continue;
      if(OrderSymbol()!=Symbol()) continue;
      if(OrderMagicNumber()!=MagicNumber) continue;
      if(OrderType()!=OP_BUY && OrderType()!=OP_SELL) continue;

      double price = (OrderType()==OP_BUY)? Bid : Ask;
      double entry = OrderOpenPrice();
      double sl    = OrderStopLoss();
      double tp    = OrderTakeProfit();

      // Breakeven
      if(MoveToBE && sl>0)
      {
         double triggerPts = PipsToPoints(BE_Trigger_Pips);
         double offsetPts  = PipsToPoints(BE_Offset_Pips);
         double profitPts  = (OrderType()==OP_BUY)? (price-entry)/Point : (entry-price)/Point;
         if(profitPts >= triggerPts)
         {
            double be = (OrderType()==OP_BUY)? (entry + offsetPts*Point) : (entry - offsetPts*Point);
            if(OrderType()==OP_BUY && be>sl+Point*0.5)
               OrderModify(OrderTicket(), OrderOpenPrice(), be, tp, 0, clrBlue);
            if(OrderType()==OP_SELL && be<sl-Point*0.5)
               OrderModify(OrderTicket(), OrderOpenPrice(), be, tp, 0, clrBlue);
         }
      }

      // Trailing
      if(UseTrail && sl>0)
      {
         double startPts = PipsToPoints(TrailStart_Pips);
         double stepPts  = PipsToPoints(TrailStep_Pips);
         double moveRef  = (OrderType()==OP_BUY)? (price - startPts*Point) : (price + startPts*Point);

         if(OrderType()==OP_BUY)
         {
            double newSL = MathMax(sl, moveRef);
            // step lock
            double steps = MathFloor((newSL - sl)/(stepPts*Point));
            if(steps>=1)
            {
               double stepped = sl + steps*stepPts*Point;
               if(stepped < price - Point*2) // avoid too tight
                  OrderModify(OrderTicket(), OrderOpenPrice(), stepped, tp, 0, clrBlue);
            }
         }
         else
         {
            double newSL = MathMin(sl, moveRef);
            double steps = MathFloor((sl - newSL)/(stepPts*Point));
            if(steps>=1)
            {
               double stepped = sl - steps*stepPts*Point;
               if(stepped > price + Point*2)
                  OrderModify(OrderTicket(), OrderOpenPrice(), stepped, tp, 0, clrBlue);
            }
         }
      }
   }
}

int OnInit(){ return(INIT_SUCCEEDED); }
void OnDeinit(const int reason){}
void OnTick()
{
   // Only attempt entries on a new bar to reduce noise
   static datetime lastBar=0;
   datetime curBar = iTime(Symbol(), Period(), 0);
   if(curBar != lastBar)
   {
      lastBar = curBar;
      TryEntries();
   }
   ManagePositions();
}
//+------------------------------------------------------------------+
