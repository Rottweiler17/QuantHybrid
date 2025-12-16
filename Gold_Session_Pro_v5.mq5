//+------------------------------------------------------------------+
//| Gold_Session_Pro_v5.mq5                                          |
//| XAUUSD Institutional Session Breakout Strategy                   |
//| Upgraded from v4.mq5                                             |
//| Key Upgrades for Precision & Profit Factor:                      |
//| 1. RSI Momentum Filter: Ensures price has energy behind the move |
//| 2. ADX Strength Filter: Avoids trading in dead/choppy markets    |
//| 3. Partial Close: Banks 50% profit at 1R to lock in wins         |
//| 4. Smart SL Cap: Optimizes Risk:Reward by capping wide stops     |
//+------------------------------------------------------------------+
#property copyright "QuantHybrid"
#property link      "https://quanthybrid.com"
#property version   "5.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\AccountInfo.mqh>

CTrade trade;
CPositionInfo position;
CAccountInfo account;

// ================= INPUTS =================
input group "Risk Management"
input double RiskPercent        = 2.0;      // Risk per trade (%)
input double MaxDailyLossPercent= 10.0;     // Max daily drawdown limit
input double RR                 = 3.0;      // Reward to Risk Ratio (Higher potential)
input int    MaxSpreadPoints    = 500;      // Max allowed spread (points)
input int    MagicNumber        = 555000;   // EA Magic Number
input int    MaxSLPips          = 60;       // Cap SL to this max pips (Boosts RR)

input group "Time Settings"
input int    StartAsianHour     = 0;        // Asian Session Start
input int    EndAsianHour       = 7;        // Asian Session End
input int    LondonStart        = 7;        // London Session Start
input int    LondonEnd          = 12;       // London Session End
input int    NYStart            = 13;       // NY Session Start
input int    NYEnd              = 17;       // NY Session End
input int    FridayCloseHour    = 21;       // Close all trades on Friday hour

input group "Precision Filters"
input bool   UseTrendFilter     = true;     // Enable H1 EMA Trend Filter
input int    TrendMaPeriod      = 50;       // Trend EMA Period
input ENUM_TIMEFRAMES TrendTF   = PERIOD_H1;// Trend Timeframe
input bool   UseRSI             = true;     // Enable RSI Momentum Filter
input int    RsiPeriod          = 14;       // RSI Period
input int    RsiBuyLevel        = 50;       // Buy if RSI > this
input int    RsiSellLevel       = 50;       // Sell if RSI < this
input bool   UseADX             = true;     // Enable ADX Strength Filter
input int    AdxPeriod          = 14;       // ADX Period
input int    MinAdxLevel        = 20;       // Min ADX to trade

input group "Trade Management"
input bool   UsePartialClose    = true;     // Bank 50% profit at 1R
input double PartialTriggerRR   = 1.0;      // Trigger partial at 1R
input double PartialPercent     = 50.0;     // Close 50% of lot
input bool   UseTrailing        = true;     // Enable Trailing Stop
input double TrailTriggerRR     = 1.5;      // Start trailing after 1.5R (after partial)
input double TrailStepRR        = 0.5;      // Trail step in R units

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
int    adxHandle = INVALID_HANDLE;

// ================= INIT =================
int OnInit()
{
   // Initialize Indicators
   atrHandle = iATR(_Symbol, PERIOD_M5, 14);
   maHandle  = iMA(_Symbol, TrendTF, TrendMaPeriod, 0, MODE_EMA, PRICE_CLOSE);
   rsiHandle = iRSI(_Symbol, PERIOD_M5, RsiPeriod, PRICE_CLOSE);
   adxHandle = iADX(_Symbol, PERIOD_M5, AdxPeriod);
   
   if(atrHandle == INVALID_HANDLE || maHandle == INVALID_HANDLE || 
      rsiHandle == INVALID_HANDLE || adxHandle == INVALID_HANDLE)
   {
      Print("Error creating indicator handles");
      return INIT_FAILED;
   }
   
   trade.SetExpertMagicNumber(MagicNumber);
   startBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   
   Print("Gold Session Pro v5 initialized. Precision Mode: RSI=", UseRSI, " ADX=", UseADX);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   IndicatorRelease(atrHandle);
   IndicatorRelease(maHandle);
   IndicatorRelease(rsiHandle);
   IndicatorRelease(adxHandle);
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
   if(position.Select(_Symbol)) return; 

   // 7. Fail-safe: Ensure Asian Range Exists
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
   int lookback = 20;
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
   // 1. Validate Range Size (Loose limits for Gold)
   double rangePips = (asianHigh - asianLow) / SymbolInfoDouble(_Symbol, SYMBOL_POINT) / 10;
   if(rangePips < 5.0) return; 

   // 2. Get Indicator Values
   double maVal[], atrVal[], rsiVal[], adxVal[];
   if(CopyBuffer(maHandle, 0, 0, 1, maVal) <= 0) return;
   if(CopyBuffer(atrHandle, 0, 0, 1, atrVal) <= 0) return;
   if(CopyBuffer(rsiHandle, 0, 0, 1, rsiVal) <= 0) return;
   if(CopyBuffer(adxHandle, 0, 0, 1, adxVal) <= 0) return;
   
   double ma  = maVal[0];
   double atr = atrVal[0];
   double rsi = rsiVal[0];
   double adx = adxVal[0];
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   // 3. Precision Filters
   // Trend
   bool bullTrend = true;
   bool bearTrend = true;
   if(UseTrendFilter)
   {
      bullTrend = (bid > ma);
      bearTrend = (ask < ma);
   }

   // RSI Momentum
   bool rsiBuy  = true;
   bool rsiSell = true;
   if(UseRSI)
   {
      rsiBuy  = (rsi > RsiBuyLevel);
      rsiSell = (rsi < RsiSellLevel);
   }

   // ADX Strength
   bool adxOk = true;
   if(UseADX)
   {
      adxOk = (adx > MinAdxLevel);
   }

   if(!adxOk) return;

   // 4. Entry Signals
   // BUY
   if(bullTrend && rsiBuy)
   {
      if(bid > asianHigh) 
         OpenTrade(ORDER_TYPE_BUY, atr, isLondon, isNY);
   }
   
   // SELL
   if(bearTrend && rsiSell)
   {
      if(ask < asianLow) 
         OpenTrade(ORDER_TYPE_SELL, atr, isLondon, isNY);
   }
}

void OpenTrade(ENUM_ORDER_TYPE type, double atr, bool isLondon, bool isNY)
{
   double range = asianHigh - asianLow;
   double slDist = range; 
   
   // Smart SL Cap: Don't risk more than MaxSLPips distance
   double maxDist = MaxSLPips * SymbolInfoDouble(_Symbol, SYMBOL_POINT) * 10;
   if(slDist > maxDist) slDist = maxDist;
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

   string comment = isLondon ? "Gold V5 London" : "Gold V5 NY";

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

   // Trade Management
   if(position.Select(_Symbol))
   {
      if(position.Magic() != MagicNumber) return; 

      double entryPrice = position.PriceOpen();
      double currPrice  = position.PriceCurrent();
      double sl         = position.StopLoss();
      double tp         = position.TakeProfit();
      double vol        = position.Volume();
      long   type       = position.PositionType();
      string comment    = position.Comment();
      
      double riskDist = MathAbs(tp - entryPrice) / RR;
      if(riskDist <= 0) riskDist = 100 * SymbolInfoDouble(_Symbol, SYMBOL_POINT); 

      double profitDist = (type == POSITION_TYPE_BUY) ? (currPrice - entryPrice) : (entryPrice - currPrice);
      double profitR    = profitDist / riskDist;
      
      // 1. Partial Close (Bank 50% at 1R)
      if(UsePartialClose && profitR >= PartialTriggerRR)
      {
         // Check if already partialed (hack: check volume or comment)
         // Better: Check if comment contains "Partial". 
         // Since we can't easily change comment on existing position in MT5 live (sometimes), 
         // we rely on volume. If volume < original? Hard to track original.
         // Simple Hack: If SL is already moved to BE, we assume partial is done?
         // Let's use a specific SL check. If SL != Original, we assume managed.
         // Or just check if SL is at Breakeven.
         
         bool isAtBE = false;
         if(type == POSITION_TYPE_BUY) isAtBE = (sl >= entryPrice);
         else                          isAtBE = (sl <= entryPrice);
         
         if(!isAtBE)
         {
             // Close Partial
             double closeVol = NormalizeDouble(vol * (PartialPercent / 100.0), 2);
             double minVol   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
             double stepVol  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
             
             // Align to step
             closeVol = MathFloor(closeVol / stepVol) * stepVol;
             
             if(closeVol >= minVol && (vol - closeVol) >= minVol)
             {
                trade.PositionClosePartial(position.Ticket(), closeVol);
                Print("Partial Close Executed: ", closeVol, " lots");
             }
             
             // Move SL to Breakeven
             double be = entryPrice;
             // Add tiny buffer to cover swap/commissions?
             if(type == POSITION_TYPE_BUY) be += riskDist * 0.05;
             else                          be -= riskDist * 0.05;
             
             trade.PositionModify(position.Ticket(), be, tp);
         }
      }

      // 2. Trailing Stop (Starts deeper, e.g., 1.5R)
      if(UseTrailing && profitR >= TrailTriggerRR)
      {
         if(type == POSITION_TYPE_BUY)
         {
            double proposedSL = currPrice - (riskDist * 1.0); // Trail 1R behind
            if(proposedSL > sl) trade.PositionModify(_Symbol, proposedSL, tp);
         }
         else
         {
            double proposedSL = currPrice + (riskDist * 1.0);
            if(sl == 0 || proposedSL < sl) trade.PositionModify(_Symbol, proposedSL, tp);
         }
      }
   }
}
