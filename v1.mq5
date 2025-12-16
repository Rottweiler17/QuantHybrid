//+------------------------------------------------------------------+
//| Gold_Session_Breakout_RR3_MT5_EA.mq5                             |
//| XAUUSD Session Breakout Strategy (London + NY)                  |
//| Logic: Asian range break + volatility expansion                 |
//| RR = 1 : 3                                                      |
//+------------------------------------------------------------------+
#property strict
#property version "1.00"

#include <Trade\Trade.mqh>

CTrade trade;

// ================= INPUTS =================
input double RiskPercent     = 0.30;
input int    AtrPeriod       = 14;
input double RR              = 3.0;
input int    StartAsianHour  = 0;
input int    EndAsianHour    = 7;
input int    LondonStart     = 7;
input int    LondonEnd       = 10;
input int    NYStart         = 13;
input int    NYEnd           = 16;

// ================= STATE =================
double asianHigh = 0;
double asianLow  = 0;
datetime lastDay = 0;
bool tradedToday = false;
int atrHandle = INVALID_HANDLE;

// ================= INIT =================
int OnInit()
{
   atrHandle = iATR(_Symbol, PERIOD_M5, AtrPeriod);
   if(atrHandle == INVALID_HANDLE)
   {
      Print("Error creating ATR handle");
      return INIT_FAILED;
   }

   Print("Gold Session Breakout EA initialized");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   IndicatorRelease(atrHandle);
}

// ================= ON TICK =================
void OnTick()
{
   datetime now = TimeCurrent();
   MqlDateTime t;
   TimeToStruct(now, t);

   // New day reset
   if(t.day != lastDay)
   {
      lastDay = t.day;
      tradedToday = false;
      asianHigh = 0;
      asianLow = 0;
   }

   // Build Asian range
   if(t.hour >= StartAsianHour && t.hour < EndAsianHour)
      UpdateAsianRange();

   // Trade only once per day
   if(tradedToday) return;

   // Check session
   bool london = (t.hour >= LondonStart && t.hour < LondonEnd);
   bool ny     = (t.hour >= NYStart && t.hour < NYEnd);
   if(!london && !ny) return;

   // No open trades
   if(PositionSelect(_Symbol)) return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   double atrArr[];
   if(CopyBuffer(atrHandle, 0, 0, 1, atrArr) <= 0) return;
   double atr = atrArr[0];
   
   if(atr <= 0) return;

   // BUY breakout
   if(bid > asianHigh)
      OpenTrade(ORDER_TYPE_BUY, atr);

   // SELL breakout
   if(ask < asianLow)
      OpenTrade(ORDER_TYPE_SELL, atr);
}

// ================= ASIAN RANGE =================
void UpdateAsianRange()
{
   double high = iHigh(_Symbol, PERIOD_M5, 0);
   double low  = iLow(_Symbol, PERIOD_M5, 0);

   if(asianHigh == 0 || high > asianHigh)
      asianHigh = high;
   if(asianLow == 0 || low < asianLow)
      asianLow = low;
}

// ================= OPEN TRADE =================
void OpenTrade(int type, double atr)
{
   double stop = MathAbs(asianHigh - asianLow);
   if(stop <= 0) return;

   double price, sl, tp;
   if(type == ORDER_TYPE_BUY)
   {
      price = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      sl = price - stop;
      tp = price + stop * RR;
   }
   else
   {
      price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      sl = price + stop;
      tp = price - stop * RR;
   }

   double lot = CalcLot(stop);
   if(lot <= 0) return;

   bool ok = (type == ORDER_TYPE_BUY)
      ? trade.Buy(lot, _Symbol, price, sl, tp)
      : trade.Sell(lot, _Symbol, price, sl, tp);

   if(ok)
   {
      tradedToday = true;
      Print("Session breakout trade executed");
   }
}

// ================= LOT SIZE =================
double CalcLot(double stop)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney = equity * (RiskPercent / 100.0);

   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickVal <= 0 || tickSize <= 0) return 0;

   double lossPerLot = stop / tickSize * tickVal;
   if(lossPerLot <= 0) return 0;

   return NormalizeDouble(riskMoney / lossPerLot, 2);
}
