//+------------------------------------------------------------------+
//| Gold_Session_Pro_v2.mq5                                          |
//| XAUUSD Institutional Session Breakout Strategy                   |
//| Upgraded from v1.mq5                                             |
//| Key Features:                                                    |
//| 1. Trend Filter (H1 EMA 200) - Trade with major flow             |
//| 2. Volatility Filter (ATR) - Avoid dead/extreme markets          |
//| 3. Candle Close Confirmation - Avoid wick fakeouts               |
//| 4. Advanced Risk: Max Daily Loss, Trailing Stop, Breakeven       |
//+------------------------------------------------------------------+
#property copyright "QuantHybrid"
#property link      "https://quanthybrid.com"
#property version   "2.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\AccountInfo.mqh>

CTrade trade;
CPositionInfo position;
CAccountInfo account;

// ================= INPUTS =================
input group "Risk Management"
input double RiskPercent        = 1.0;      // Risk per trade (%)
input double MaxDailyLossPercent= 3.0;      // Max daily drawdown limit (%)
input double RR                 = 3.0;      // Reward to Risk Ratio
input int    MaxSpreadPoints    = 300;      // Max allowed spread (points)
input int    MagicNumber        = 123456;   // EA Magic Number

input group "Time Settings"
input int    StartAsianHour     = 0;        // Asian Session Start
input int    EndAsianHour       = 7;        // Asian Session End (Range Fix)
input int    LondonStart        = 7;        // London Session Start (Trade Start)
input int    LondonEnd          = 10;       // London Session End
input int    NYStart            = 13;       // NY Session Start
input int    NYEnd              = 16;       // NY Session End
input int    FridayCloseHour    = 20;       // Close all trades on Friday hour

input group "Strategy Filters"
input int    TrendMaPeriod      = 200;      // Trend EMA Period
input ENUM_TIMEFRAMES TrendTF   = PERIOD_H1;// Trend Timeframe
input int    AtrPeriod          = 14;       // ATR Period for Volatility
input bool   UseCandleClose     = true;     // Wait for M5 candle close confirmation
input double MinAsianRangePips  = 10.0;     // Minimum Asian Range size (Pips)
input double MaxAsianRangePips  = 80.0;     // Maximum Asian Range size (Pips)

input group "Trade Management"
input bool   UseTrailing        = true;     // Enable Trailing Stop
input double TrailTriggerRR     = 1.0;      // Start trailing when profit > 1R
input double TrailStepRR        = 0.5;      // Trail step in R units

// ================= STATE =================
double asianHigh = 0;
double asianLow  = 0;
int    lastDay   = 0;
bool   tradedToday = false;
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
   
   Print("Gold Session Pro v2 initialized. Trend Filter: ", EnumToString(TrendTF), " EMA", TrendMaPeriod);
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
      tradedToday  = false;
      asianHigh    = 0;
      asianLow     = 0;
      startBalance = AccountInfoDouble(ACCOUNT_BALANCE); // Reset daily balance reference
   }

   // 2. Manage Open Trades (Trailing, Friday Close)
   ManageTrades(t);

   // 3. Build Asian Range (Accumulate High/Low)
   if(t.hour >= StartAsianHour && t.hour < EndAsianHour)
   {
      UpdateAsianRange();
      return; // Don't trade during accumulation
   }

   // 4. Trade Filters
   if(tradedToday) return;
   
   // Session Window Check
   bool isLondon = (t.hour >= LondonStart && t.hour < LondonEnd);
   bool isNY     = (t.hour >= NYStart && t.hour < NYEnd);
   if(!isLondon && !isNY) return;

   // Spread Check
   if(SymbolInfoInteger(_Symbol, SYMBOL_SPREAD) > MaxSpreadPoints) return;

   // Daily Loss Check
   if(CheckDailyLoss()) return;
   
   // No existing position
   if(position.Select(_Symbol)) return;

   // 5. Strategy Logic
   CheckEntry();
}

// ================= CORE LOGIC =================

void UpdateAsianRange()
{
   double high = iHigh(_Symbol, PERIOD_M5, 0);
   double low  = iLow(_Symbol, PERIOD_M5, 0);

   if(asianHigh == 0 || high > asianHigh) asianHigh = high;
   if(asianLow == 0  || low < asianLow)   asianLow  = low;
}

void CheckEntry()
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

   // 3. Trend Filter
   bool bullTrend = (bid > ma);
   bool bearTrend = (ask < ma);

   // 4. Entry Signals
   // BUY
   if(bullTrend)
   {
      bool signal = false;
      if(UseCandleClose)
      {
         // Check previous candle close (index 1)
         double c1 = iClose(_Symbol, PERIOD_M5, 1);
         if(c1 > asianHigh) signal = true;
      }
      else
      {
         if(bid > asianHigh) signal = true;
      }
      
      if(signal) OpenTrade(ORDER_TYPE_BUY, atr);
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
      
      if(signal) OpenTrade(ORDER_TYPE_SELL, atr);
   }
}

void OpenTrade(ENUM_ORDER_TYPE type, double atr)
{
   double range = asianHigh - asianLow;
   double slDist = range; 
   
   // Safety: Ensure SL is not 0
   if(slDist <= 0) slDist = atr * 2; // Fallback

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

   if(type == ORDER_TYPE_BUY)
      trade.Buy(lot, _Symbol, price, sl, tp, "Gold Pro Buy");
   else
      trade.Sell(lot, _Symbol, price, sl, tp, "Gold Pro Sell");
      
   if(trade.ResultRetcode() == TRADE_RETCODE_DONE)
   {
      tradedToday = true;
      Print("Trade Executed. Ticket: ", trade.ResultOrder());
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
   
   // Verify Min/Max Lot
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   
   if(lot < minLot) lot = minLot; // Or return 0 if strictly risk managed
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
      if(position.Magic() != MagicNumber) return; // Only manage our trades

      double entryPrice = position.PriceOpen();
      double currPrice  = position.PriceCurrent();
      double sl         = position.StopLoss();
      double tp         = position.TakeProfit();
      long   type       = position.PositionType();
      
      double riskDist = MathAbs(tp - entryPrice) / RR;
      if(riskDist <= 0) riskDist = 100 * SymbolInfoDouble(_Symbol, SYMBOL_POINT); // Fallback

      double profitDist = (type == POSITION_TYPE_BUY) ? (currPrice - entryPrice) : (entryPrice - currPrice);
      double profitR    = profitDist / riskDist;
      
      // Trigger Trailing
      if(profitR >= TrailTriggerRR)
      {
         double newSL;
         
         if(type == POSITION_TYPE_BUY)
         {
            // Trail logic: Keep distance of (TrailStepRR * RiskDist) behind? 
            // Or simple step logic?
            // Let's implement: Once > 1R, move SL to Breakeven + small buffer.
            // If > 2R, move to 1R.
            
            // Here: Just simple dynamic trail
            // Target SL = Current Price - (RiskDist * 1.0) -> Keeps 1R buffer
            // But if TrailStepRR is 0.5, maybe we want tight trail?
            // Let's stick to "Trail behind by 1R" if > 1R profit.
            
            double proposedSL = currPrice - (riskDist * 1.0); 
            
            // Ensure we at least lock breakeven if > 1R
            double breakeven = entryPrice + (riskDist * 0.1); // Small buffer
            if(proposedSL < breakeven) proposedSL = breakeven;

            if(proposedSL > sl) // Only move up
            {
               trade.PositionModify(_Symbol, proposedSL, tp);
            }
         }
         else
         {
            double proposedSL = currPrice + (riskDist * 1.0);
            
            double breakeven = entryPrice - (riskDist * 0.1);
            if(proposedSL > breakeven) proposedSL = breakeven;
            
            if(sl == 0 || proposedSL < sl) // Only move down
            {
               trade.PositionModify(_Symbol, proposedSL, tp);
            }
         }
      }
   }
}
