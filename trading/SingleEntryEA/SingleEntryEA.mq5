//+------------------------------------------------------------------+
//|                                               SingleEntryEA.mq5  |
//|  Stop-and-reverse breakout EA (single position at a time).       |
//|                                                                  |
//|  Logic                                                           |
//|   - Flat: a Buy Stop above and a Sell Stop below the price,      |
//|     both ratcheted toward the price as it moves.                 |
//|   - In a position: the same-side order is removed and ONE        |
//|     opposite stop order trails behind the price. When it fills,  |
//|     the old position is closed and the EA is now reversed.       |
//|                                                                  |
//|  Built for XAUUSD M1, but works on any symbol/timeframe.         |
//|  TEST IN THE STRATEGY TESTER AND ON DEMO BEFORE GOING LIVE.      |
//+------------------------------------------------------------------+
#property version   "1.00"
#property description "Single-entry stop-and-reverse breakout EA"

#include <Trade/Trade.mqh>

input group "=== Trade ==="
input double InpLots            = 0.01;      // Lot size
input int    InpEntryDistance   = 60;        // Flat: stop order distance from price (points)
input int    InpReverseDistance = 60;        // In position: reverse stop distance (points)
input int    InpTrailStep       = 10;        // Min move before an order is modified (points)
input double InpAtrMult         = 0.5;       // Distance = max(fixed, ATR x this). 0 = fixed only
input int    InpAtrPeriod       = 14;        // ATR period (M1)
input ulong  InpMagic           = 20260904;  // Magic number
input int    InpSlippage        = 20;        // Max deviation (points)

input group "=== Protection ==="
input int    InpMaxSpread       = 40;        // Max spread to place/move orders (points, 0 = off)
input double InpMaxDailyLoss    = 0.0;       // Stop for the day at this loss (account currency, 0 = off)
input int    InpStartHour       = 0;         // Trading start hour (server time)
input int    InpEndHour         = 24;        // Trading end hour (server time, 24 = no end)
input int    InpModifyThrottleMs= 300;       // Min ms between order modifications

CTrade trade;
int    g_atr      = INVALID_HANDLE;
bool   g_hedging  = false;
ulong  g_lastModMs= 0;
int    g_haltDay  = -1;

struct SState
  {
   ulong  buyPos, sellPos;
   long   buyTime, sellTime;
   double buyVol, sellVol;
   ulong  buyStop, sellStop;
   double buyStopPrice, sellStopPrice;
   double buyStopVol, sellStopVol;
  };

//+------------------------------------------------------------------+
int OnInit()
  {
   trade.SetExpertMagicNumber(InpMagic);
   trade.SetDeviationInPoints(InpSlippage);
   trade.SetTypeFillingBySymbol(_Symbol);
   g_hedging = (AccountInfoInteger(ACCOUNT_MARGIN_MODE) == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);

   if(InpLots <= 0 || InpEntryDistance <= 0 || InpReverseDistance <= 0)
     {
      Print("SingleEntryEA: invalid inputs");
      return INIT_PARAMETERS_INCORRECT;
     }
   if(InpAtrMult > 0)
     {
      g_atr = iATR(_Symbol, PERIOD_M1, InpAtrPeriod);
      if(g_atr == INVALID_HANDLE)
        {
         Print("SingleEntryEA: failed to create ATR handle");
         return INIT_FAILED;
        }
     }
   return INIT_SUCCEEDED;
  }

//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   if(g_atr != INVALID_HANDLE)
      IndicatorRelease(g_atr);
   // When the EA is removed, do not leave orphan pending orders behind.
   if(reason == REASON_REMOVE)
      DeletePendings();
  }

//+------------------------------------------------------------------+
double NormPrice(const double price)
  {
   double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(ts <= 0)
      ts = _Point;
   return NormalizeDouble(MathRound(price / ts) * ts, _Digits);
  }

//+------------------------------------------------------------------+
double NormLots(double vol)
  {
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(step <= 0)
      step = 0.01;
   vol = MathFloor(vol / step + 1e-9) * step;
   vol = MathMax(vmin, MathMin(vmax, vol));
   return NormalizeDouble(vol, 8);
  }

//+------------------------------------------------------------------+
//| Distance (in price) between market and the stop order            |
//+------------------------------------------------------------------+
double DistancePrice(const bool inPosition)
  {
   double d = (inPosition ? InpReverseDistance : InpEntryDistance) * _Point;
   if(g_atr != INVALID_HANDLE)
     {
      double buf[1];
      if(CopyBuffer(g_atr, 0, 0, 1, buf) == 1 && buf[0] > 0)
         d = MathMax(d, buf[0] * InpAtrMult);
     }
   double minD = (double)(SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) + 2) * _Point;
   return MathMax(d, minD);
  }

//+------------------------------------------------------------------+
void Scan(SState &s)
  {
   ZeroMemory(s);

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      long   t   = PositionGetInteger(POSITION_TIME_MSC);
      double vol = PositionGetDouble(POSITION_VOLUME);
      if(PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY)
        {
         // keep the newest one in the slot; older duplicates get closed below
         if(s.buyPos == 0 || t > s.buyTime)
           { s.buyPos = ticket; s.buyTime = t; s.buyVol = vol; }
        }
      else
        {
         if(s.sellPos == 0 || t > s.sellTime)
           { s.sellPos = ticket; s.sellTime = t; s.sellVol = vol; }
        }
     }

   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0)
         continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol)
         continue;
      if((ulong)OrderGetInteger(ORDER_MAGIC) != InpMagic)
         continue;
      ENUM_ORDER_TYPE type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
      double price = OrderGetDouble(ORDER_PRICE_OPEN);
      double vol   = OrderGetDouble(ORDER_VOLUME_CURRENT);
      if(type == ORDER_TYPE_BUY_STOP)
        {
         if(s.buyStop == 0)
           { s.buyStop = ticket; s.buyStopPrice = price; s.buyStopVol = vol; }
         else
            trade.OrderDelete(ticket);   // duplicate
        }
      else if(type == ORDER_TYPE_SELL_STOP)
        {
         if(s.sellStop == 0)
           { s.sellStop = ticket; s.sellStopPrice = price; s.sellStopVol = vol; }
         else
            trade.OrderDelete(ticket);   // duplicate
        }
     }
  }

//+------------------------------------------------------------------+
void DeletePendings()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0)
         continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol)
         continue;
      if((ulong)OrderGetInteger(ORDER_MAGIC) != InpMagic)
         continue;
      trade.OrderDelete(ticket);
     }
  }

//+------------------------------------------------------------------+
void CloseAllPositions()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      trade.PositionClose(ticket);
     }
  }

//+------------------------------------------------------------------+
//| Today's realised + floating result of this EA (account currency) |
//+------------------------------------------------------------------+
double TodayResult()
  {
   datetime now      = TimeCurrent();
   datetime dayStart = now - (now % 86400);
   double   total    = 0.0;

   if(HistorySelect(dayStart, now + 60))
     {
      for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
        {
         ulong deal = HistoryDealGetTicket(i);
         if(deal == 0)
            continue;
         if(HistoryDealGetString(deal, DEAL_SYMBOL) != _Symbol)
            continue;
         if((ulong)HistoryDealGetInteger(deal, DEAL_MAGIC) != InpMagic)
            continue;
         total += HistoryDealGetDouble(deal, DEAL_PROFIT)
                  + HistoryDealGetDouble(deal, DEAL_SWAP)
                  + HistoryDealGetDouble(deal, DEAL_COMMISSION);
        }
     }
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) != InpMagic)
         continue;
      total += PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
     }
   return total;
  }

//+------------------------------------------------------------------+
bool TradingWindowOpen()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);

   if(g_haltDay == dt.day_of_year)
      return false;
   if(InpMaxDailyLoss > 0 && TodayResult() <= -InpMaxDailyLoss)
     {
      g_haltDay = dt.day_of_year;
      Print("SingleEntryEA: daily loss limit reached, trading halted until tomorrow");
      return false;
     }
   if(InpStartHour == InpEndHour)
      return true;
   if(InpStartHour < InpEndHour)
      return (dt.hour >= InpStartHour && dt.hour < InpEndHour);
   return (dt.hour >= InpStartHour || dt.hour < InpEndHour);   // window over midnight
  }

//+------------------------------------------------------------------+
//| Place a stop order, or ratchet the existing one toward the price |
//+------------------------------------------------------------------+
void ManageStop(const bool isBuy, const ulong ticket, const double curPrice,
                const double curVol, double wantPrice, const double wantVol,
                const bool spreadOk, const double ask, const double bid)
  {
   wantPrice = NormPrice(wantPrice);

   if(ticket == 0)
     {
      if(!spreadOk)
         return;
      if(isBuy)
         trade.BuyStop(wantVol, wantPrice, _Symbol, 0, 0, ORDER_TIME_GTC, 0, "SE");
      else
         trade.SellStop(wantVol, wantPrice, _Symbol, 0, 0, ORDER_TIME_GTC, 0, "SE");
      return;
     }

   // Wrong volume (e.g. position size changed on a netting account): rebuild.
   if(MathAbs(curVol - wantVol) > 1e-8)
     {
      trade.OrderDelete(ticket);
      return;
     }

   if(!spreadOk)
      return;

   // Only tighten: a buy stop moves down, a sell stop moves up.
   double step  = InpTrailStep * _Point;
   double delta = isBuy ? (curPrice - wantPrice) : (wantPrice - curPrice);
   if(delta < step)
      return;

   // Respect the broker freeze level.
   double freeze = (double)SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL) * _Point;
   double gap    = isBuy ? (curPrice - ask) : (bid - curPrice);
   if(gap <= freeze)
      return;

   ulong nowMs = GetTickCount64();
   if(nowMs - g_lastModMs < (ulong)InpModifyThrottleMs)
      return;

   if(trade.OrderModify(ticket, wantPrice, 0, 0, ORDER_TIME_GTC, 0))
      g_lastModMs = nowMs;
  }

//+------------------------------------------------------------------+
void OnTick()
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.ask <= 0 || tick.bid <= 0)
      return;

   SState s;
   Scan(s);

   // Hedging account: the reverse order just filled, so both sides are open.
   // Close the older position; the newer one is the live trade.
   if(s.buyPos != 0 && s.sellPos != 0)
     {
      trade.PositionClose(s.buyTime < s.sellTime ? s.buyPos : s.sellPos);
      return;
     }

   if(!TradingWindowOpen())
     {
      if(s.buyStop != 0 || s.sellStop != 0)
         DeletePendings();
      if(s.buyPos != 0 || s.sellPos != 0)
         CloseAllPositions();
      return;
     }

   double spreadPts = (tick.ask - tick.bid) / _Point;
   bool   spreadOk  = (InpMaxSpread <= 0 || spreadPts <= InpMaxSpread);
   double lots      = NormLots(InpLots);

   //--- flat: straddle the price
   if(s.buyPos == 0 && s.sellPos == 0)
     {
      double d = DistancePrice(false);
      ManageStop(true,  s.buyStop,  s.buyStopPrice,  s.buyStopVol,  tick.ask + d, lots, spreadOk, tick.ask, tick.bid);
      ManageStop(false, s.sellStop, s.sellStopPrice, s.sellStopVol, tick.bid - d, lots, spreadOk, tick.ask, tick.bid);
      return;
     }

   //--- in a position: one trailing reverse stop on the other side
   double d = DistancePrice(true);
   if(s.buyPos != 0)
     {
      if(s.buyStop != 0)
         trade.OrderDelete(s.buyStop);
      // Netting: the order must close the position AND open the reverse one.
      double vol = g_hedging ? lots : NormLots(s.buyVol + lots);
      ManageStop(false, s.sellStop, s.sellStopPrice, s.sellStopVol, tick.bid - d, vol, spreadOk, tick.ask, tick.bid);
     }
   else
     {
      if(s.sellStop != 0)
         trade.OrderDelete(s.sellStop);
      double vol = g_hedging ? lots : NormLots(s.sellVol + lots);
      ManageStop(true, s.buyStop, s.buyStopPrice, s.buyStopVol, tick.ask + d, vol, spreadOk, tick.ask, tick.bid);
     }
  }
//+------------------------------------------------------------------+
