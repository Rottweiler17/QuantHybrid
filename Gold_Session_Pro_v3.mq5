//+------------------------------------------------------------------+
//| Gold_Session_Pro_v3.mq5                                          |
//| XAUUSD Institutional Session Breakout Strategy                   |
//| Upgraded from v2.mq5                                             |
//| Key Upgrades for Frequency & Performance:                        |
//| 1. Dual Session Trading: Can trade BOTH London and NY independently|
//| 2. Responsive Trend: Tuned H1 EMA 50 for faster trend alignment  |
//| 3. Instant Entry: Defaulted to 'Touch' entry to catch momentum   |
//| 4. Wider Range: Accommodates Gold's volatility                   |
//+------------------------------------------------------------------+
#property copyright "QuantHybrid"
#property link      "https://quanthybrid.com"
#property version   "3.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\AccountInfo.mqh>

CTrade trade;
CPositionInfo position;
CAccountInfo account;

// ================= INPUTS =================
input group "Risk Management"
input double RiskPercent        = 2.0;      // Risk per trade (%) (Increased for growth)
input double MaxDailyLossPercent= 5.0;      // Max daily drawdown limit (%)
input double RR                 = 2.5;      // Reward to Risk Ratio (Optimized for Hit Rate)
input int    MaxSpreadPoints    = 350;      // Max allowed spread (points)
input int    MagicNumber        = 777888;   // EA Magic Number

input group "Time Settings"
input int    StartAsianHour     = 0;        // Asian Session Start
input int    EndAsianHour       = 7;        // Asian Session End (Range Fix)
input int    LondonStart        = 7;        // London Session Start
input int    LondonEnd          = 12;       // London Session End (Extended)
input int    NYStart            = 13;       // NY Session Start
input int    NYEnd              = 17;       // NY Session End (Extended)
input int    FridayCloseHour    = 21;       // Close all trades on Friday hour

input group "Strategy Filters"
input int    TrendMaPeriod      = 50;       // Trend EMA Period (Faster Response)
input ENUM_TIMEFRAMES TrendTF   = PERIOD_H1;// Trend Timeframe
input int    AtrPeriod          = 14;       // ATR Period for Volatility
input bool   UseCandleClose     = false;    // false = Instant Touch Entry (More Trades)
input double MinAsianRangePips  = 10.0;     // Minimum Asian Range size (Pips)
input double MaxAsianRangePips  = 120.0;    // Maximum Asian Range size (Pips) - Widened

input group "Trade Management"
input bool   UseTrailing        = true;     // Enable Trailing Stop
input double TrailTriggerRR     = 1.0;      // Start trailing when profit > 1R
input double TrailStepRR        = 0.5;      // Trail step in R units

// ================= STATE =================
double asianHigh = 0;
double asianLow  = 0;
int    lastDay   = 0;
bool   tradedLondon = false;
bool   tradedNY     = false;
double startBalance = 0; // Balance at start of day

// Handles
int    atrHandle = INVALID_HANDLE;
int    maHandle  = INVALID_HANDLE;

// ================= INIT =================
int OnInit()
{
   // Initialize Indicators
   atrHandle = iATR(_Symbol, PERIOD_M5, AtrPeriod);
   maHandle  = iMA(_Symbol, TrendTF, TrendMaPeriod, 0, MODE_EMA, PRICE_CLOSE);
   
   if(atrHandle == INVALID_HANDLE || maHandle == INVALID_HANDLE)
   {
      Print("Error creating indicator handles");
      return INIT_FAILED;
   }
   
   trade.SetExpertMagicNumber(MagicNumber);
   startBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   
   Print("Gold Session Pro v3 initialized. Trend: ", EnumToString(TrendTF), " EMA", TrendMaPeriod);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   IndicatorRelease(atrHandle);
   IndicatorRelease(maHandle);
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

   // 2. Manage Open Trades
   ManageTrades(t);

   // 3. Build Asian Range (Accumulate High/Low)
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
   if(position.Select(_Symbol)) return; // One trade at a time

   // 7. Strategy Logic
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

void CheckEntry(bool isLondon, bool isNY)
{
   // 1. Validate Range Size
   double rangePips = (asianHigh - asianLow) / SymbolInfoDouble(_Symbol, SYMBOL_POINT) / 10;
   if(rangePips < MinAsianRangePips || rangePips > MaxAsianRangePips) return;

   // 2. Get Indicator Values
   double maVal[];
   double atrVal[];
   if(CopyBuffer(maHandle, 0, 0, 1, maVal) <= 0) return;
   if(CopyBuffer(atrHandle, 0, 0, 1, atrVal) <= 0) return;
   
   double ma  = maVal[0];
   double atr = atrVal[0];
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   // 3. Trend Filter (Relaxed: Just Price vs MA)
   bool bullTrend = (bid > ma);
   bool bearTrend = (ask < ma);

   // 4. Entry Signals
   // BUY
   if(bullTrend)
   {
      bool signal = false;
      if(UseCandleClose)
      {
         double c1 = iClose(_Symbol, PERIOD_M5, 1);
         if(c1 > asianHigh) signal = true;
      }
      else
      {
         if(bid > asianHigh) signal = true;
      }
      
      if(signal) OpenTrade(ORDER_TYPE_BUY, atr, isLondon, isNY);
   }
   
   // SELL
   if(bearTrend)
   {
      bool signal = false;
      if(UseCandleClose)
      {
         double c1 = iClose(_Symbol, PERIOD_M5, 1);
         if(c1 < asianLow) signal = true;
      }
      else
      {
         if(ask < asianLow) signal = true;
      }
      
      if(signal) OpenTrade(ORDER_TYPE_SELL, atr, isLondon, isNY);
   }
}

void OpenTrade(ENUM_ORDER_TYPE type, double atr, bool isLondon, bool isNY)
{
   double range = asianHigh - asianLow;
   double slDist = range; 
   
   // Cap SL to 1.5x ATR if range is huge, or Min 0.5x ATR
   // Let's keep strict Range SL for structural validity, but maybe cap it?
   // For now, use Range as SL logic as it's robust.
   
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

   string comment = isLondon ? "Gold V3 London" : "Gold V3 NY";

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
   
   if(loss > maxLossMoney)
   {
      Print("Daily Loss Limit Hit. Stopping trading.");
      return true;
   }
   return false;
}

void ManageTrades(MqlDateTime &t)
{
   // Friday Close
   if(t.day_of_week == 5 && t.hour >= FridayCloseHour)
   {
      if(position.Select(_Symbol))
      {
         if(position.Magic() == MagicNumber)
         {
            trade.PositionClose(_Symbol);
            Print("Friday Close Triggered");
         }
      }
      return;
   }

   // Trailing Stop
   if(!UseTrailing) return;
   
   if(position.Select(_Symbol))
   {
      if(position.Magic() != MagicNumber) return; 

      double entryPrice = position.PriceOpen();
      double currPrice  = position.PriceCurrent();
      double sl         = position.StopLoss();
      double tp         = position.TakeProfit();
      long   type       = position.PositionType();
      
      double riskDist = MathAbs(tp - entryPrice) / RR;
      if(riskDist <= 0) riskDist = 100 * SymbolInfoDouble(_Symbol, SYMBOL_POINT); 

      double profitDist = (type == POSITION_TYPE_BUY) ? (currPrice - entryPrice) : (entryPrice - currPrice);
      double profitR    = profitDist / riskDist;
      
      // Trigger Trailing
      if(profitR >= TrailTriggerRR)
      {
         if(type == POSITION_TYPE_BUY)
         {
            double proposedSL = currPrice - (riskDist * 1.0); // Trail 1R behind
            
            // Breakeven Check: At least move to BE
            double be = entryPrice + (riskDist * 0.1);
            if(proposedSL < be) proposedSL = be;

            if(proposedSL > sl) trade.PositionModify(_Symbol, proposedSL, tp);
         }
         else
         {
            double proposedSL = currPrice + (riskDist * 1.0);
            
            double be = entryPrice - (riskDist * 0.1);
            if(proposedSL > be) proposedSL = be;
            
            if(sl == 0 || proposedSL < sl) trade.PositionModify(_Symbol, proposedSL, tp);
         }
      }
   }
}
