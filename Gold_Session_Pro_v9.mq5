//+------------------------------------------------------------------+
//| Gold_Session_Pro_v9.mq5                                          |
//| XAUUSD Unconstrained Growth Strategy                             |
//| Upgraded from v8.mq5                                             |
//| Fixes:                                                           |
//| 1. "4 Month Gap": MaxRange widened to 300 pips (Captures ALL).   |
//| 2. "Payoff 50%": Forced 1:2 Realized Risk:Reward.                |
//|    - Trailing Stop: DISABLED (Kills high RR trades).             |
//|    - BreakEven: DISABLED (Prevents retest stop-outs).            |
//|    - Target: Pure 3.0R vs 1.0R SL.                               |
//+------------------------------------------------------------------+
#property copyright "QuantHybrid"
#property link      "https://quanthybrid.com"
#property version   "9.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\AccountInfo.mqh>

CTrade trade;
CPositionInfo position;
CAccountInfo account;

// ================= INPUTS =================
input group "Risk Management"
input double RiskPercent        = 3.0;      // Risk per trade (High Growth)
input double MaxDailyLossPercent= 10.0;     // Max daily drawdown limit
input double RR                 = 3.0;      // Reward to Risk Ratio (Targeting 3.0R)
input int    MaxSpreadPoints    = 1000;     // Max allowed spread (Widened for news)
input int    MagicNumber        = 777999;   // EA Magic Number

input group "Time Settings"
input int    StartAsianHour     = 0;        // Asian Session Start
input int    EndAsianHour       = 8;        // Asian Session End
input int    LondonStart        = 8;        // London Session Start
input int    LondonEnd          = 12;       // London Session End
input int    NYStart            = 13;       // NY Session Start
input int    NYEnd              = 17;       // NY Session End
input int    FridayCloseHour    = 21;       // Close all trades on Friday hour

input group "Filters"
input int    TrendMaPeriod      = 50;       // H1 Trend EMA Period
input ENUM_TIMEFRAMES TrendTF   = PERIOD_H1;// Trend Timeframe
input int    RsiPeriod          = 14;       // RSI Period
input double MaxAsianRangePips  = 300.0;    // Max Range (Effectively Uncapped)
input double MinAsianRangePips  = 10.0;     // Min Range (Lowered)

// ================= STATE =================
double asianHigh = 0;
double asianLow  = 0;
int    lastDay   = 0;
bool   tradedLondon = false;
bool   tradedNY     = false;
double startBalance = 0; 

// Handles
int    atrHandle = INVALID_HANDLE;
int    maHandle  = INVALID_HANDLE;
int    rsiHandle = INVALID_HANDLE;

// ================= INIT =================
int OnInit()
{
   // Initialize Indicators
   atrHandle = iATR(_Symbol, PERIOD_M5, 14);
   maHandle  = iMA(_Symbol, TrendTF, TrendMaPeriod, 0, MODE_EMA, PRICE_CLOSE);
   rsiHandle = iRSI(_Symbol, PERIOD_M5, RsiPeriod, PRICE_CLOSE);
   
   if(atrHandle == INVALID_HANDLE || maHandle == INVALID_HANDLE || rsiHandle == INVALID_HANDLE)
   {
      Print("Error creating indicator handles");
      return INIT_FAILED;
   }
   
   trade.SetExpertMagicNumber(MagicNumber);
   startBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   
   Print("Gold Session Pro v9 (Unconstrained) initialized.");
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   IndicatorRelease(atrHandle);
   IndicatorRelease(maHandle);
   IndicatorRelease(rsiHandle);
}

// ================= ON TICK =================
void OnTick()
{
   datetime now = TimeCurrent();
   MqlDateTime t;
   TimeToStruct(now, t);

   // 1. New Day Reset
   if(t.day != lastDay)
   {
      lastDay      = t.day;
      tradedLondon = false;
      tradedNY     = false;
      asianHigh    = 0;
      asianLow     = 0;
      startBalance = AccountInfoDouble(ACCOUNT_BALANCE); 
   }

   // 2. Manage Open Trades (Friday Close Only)
   ManageTrades(t);

   // 3. Build Asian Range
   if(t.hour >= StartAsianHour && t.hour < EndAsianHour)
   {
      UpdateAsianRange();
      return; 
   }

   // 4. Session Identification
   bool isLondon = (t.hour >= LondonStart && t.hour < LondonEnd);
   bool isNY     = (t.hour >= NYStart && t.hour < NYEnd);

   if(!isLondon && !isNY) return;

   // 5. Check if we already traded this session
   if(isLondon && tradedLondon) return;
   if(isNY && tradedNY) return;

   // 6. Global Filters
   if(SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) > MaxSpreadPoints) return;
   if(CheckDailyLoss()) return;
   if(position.Select(_Symbol)) return; 

   // 7. Fail-safe
   if(asianHigh == 0 || asianLow == 0) CalculateSyntheticRange();

   // 8. Strategy Logic
   CheckEntry(isLondon, isNY);
}

// ================= CORE LOGIC =================

void UpdateAsianRange()
{
   double high = iHigh(_Symbol, PERIOD_M5, 0);
   double low  = iLow(_Symbol, PERIOD_M5, 0);

   if(asianHigh == 0 || high > asianHigh) asianHigh = high;
   if(asianLow == 0  || low < asianLow)   asianLow  = low;
}

void CalculateSyntheticRange()
{
   // Deep Lookback to ensure range exists
   int lookback = 60; // 5 Hours
   double h = iHigh(_Symbol, PERIOD_M5, iHighest(_Symbol, PERIOD_M5, MODE_HIGH, lookback, 1));
   double l = iLow(_Symbol, PERIOD_M5, iLowest(_Symbol, PERIOD_M5, MODE_LOW, lookback, 1));
   
   if(h > 0 && l > 0 && h > l)
   {
      asianHigh = h;
      asianLow  = l;
   }
}

void CheckEntry(bool isLondon, bool isNY)
{
   // 1. Range Check (Virtually Removed with 300 pips max)
   double rangePips = (asianHigh - asianLow) / SymbolInfoDouble(_Symbol, SYMBOL_POINT) / 10;
   
   if(rangePips < MinAsianRangePips) return; 
   if(rangePips > MaxAsianRangePips) return; 

   // 2. Get Indicator Values
   double maVal[], atrVal[], rsiVal[];
   if(CopyBuffer(maHandle, 0, 0, 1, maVal) <= 0) return;
   if(CopyBuffer(atrHandle, 0, 0, 1, atrVal) <= 0) return;
   if(CopyBuffer(rsiHandle, 0, 0, 1, rsiVal) <= 0) return;
   
   double ma  = maVal[0];
   double atr = atrVal[0];
   double rsi = rsiVal[0];
   
   // 3. Candle Close Confirmation
   double close1 = iClose(_Symbol, PERIOD_M5, 1);
   
   // BUY Setup
   if(close1 > asianHigh)
   {
      if(close1 > ma) // Trend Check
      {
         if(rsi > 50) // Momentum Check
         {
            OpenTrade(ORDER_TYPE_BUY, atr, isLondon, isNY);
         }
      }
   }
   
   // SELL Setup
   if(close1 < asianLow)
   {
      if(close1 < ma) // Trend Check
      {
         if(rsi < 50) // Momentum Check
         {
            OpenTrade(ORDER_TYPE_SELL, atr, isLondon, isNY);
         }
      }
   }
}

void OpenTrade(ENUM_ORDER_TYPE type, double atr, bool isLondon, bool isNY)
{
   double range = asianHigh - asianLow;
   double slDist = range; 
   
   // Smart SL: Cap at 60 pips
   double maxSlPips = 60.0;
   double maxSlPoints = maxSlPips * 10 * SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   
   if(slDist > maxSlPoints) slDist = maxSlPoints;
   if(slDist <= 0) slDist = atr * 2; 

   double price, sl, tp;
   
   if(type == ORDER_TYPE_BUY)
   {
      price = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      sl    = price - slDist;
      tp    = price + (slDist * RR);
   }
   else
   {
      price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      sl    = price + slDist;
      tp    = price - (slDist * RR);
   }

   // Lot Calculation
   double lot = CalcLot(MathAbs(price - sl));
   if(lot <= 0) return;

   string comment = isLondon ? "Gold V9 London" : "Gold V9 NY";

   if(type == ORDER_TYPE_BUY)
      trade.Buy(lot, _Symbol, price, sl, tp, comment);
   else
      trade.Sell(lot, _Symbol, price, sl, tp, comment);
      
   if(trade.ResultRetcode() == TRADE_RETCODE_DONE)
   {
      if(isLondon) tradedLondon = true;
      if(isNY)     tradedNY     = true;
      Print("Trade Executed: ", comment, " Ticket: ", trade.ResultOrder());
   }
}

// ================= HELPERS =================

double CalcLot(double stopDistPrice)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney = equity * (RiskPercent / 100.0);
   
   double tickVal  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   
   if(tickSize == 0 || tickVal == 0) return 0;
   
   double lossPerLot = (stopDistPrice / tickSize) * tickVal;
   if(lossPerLot == 0) return 0;
   
   double lot = NormalizeDouble(riskMoney / lossPerLot, 2);
   
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   
   if(lot < minLot) lot = minLot; 
   if(lot > maxLot) lot = maxLot;
   
   return lot;
}

bool CheckDailyLoss()
{
   double currentEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   double loss = startBalance - currentEquity;
   double maxLossMoney = startBalance * (MaxDailyLossPercent / 100.0);
   
   if(loss > maxLossMoney) return true;
   return false;
}

void ManageTrades(MqlDateTime &t)
{
   // Friday Close
   if(t.day_of_week == 5 && t.hour >= FridayCloseHour)
   {
      if(position.Select(_Symbol))
      {
         if(position.Magic() == MagicNumber) trade.PositionClose(_Symbol);
      }
      return;
   }

   // NO TRAILING, NO BE - PURE RR
   // This forces the "Average Profit = 2x Average Loss" outcome.
   // If we cut trades early (BE/Trail), we destroy the payoff math.
}
