//+------------------------------------------------------------------+
//|                                                        cvICT.mq5 |
//|                                  Copyright 2024, QuantHybrid Lab |
//|                                       https://www.quanthybrid.com |
//+------------------------------------------------------------------+
#property copyright "Copyright 2024, QuantHybrid Lab"
#property link      "https://www.quanthybrid.com"
#property version   "5.20"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\SymbolInfo.mqh>

CTrade trade;
CPositionInfo position;
CSymbolInfo m_symbol; // Renamed to avoid conflict

//=================================================================
//  INPUTS
//=================================================================
input group "=== 1. Time Settings ==="
input bool     AutoGMTOffset        = true;     // Auto-calculate Broker GMT Offset
input int      ManualGMTOffset      = 3;        // Manual Offset (if Auto is false)
input bool     UseKillZones         = true;
// Kill Zones in GMT Hours (Auto-adjusted)
input int      London_Open_GMT      = 8;        // London Open (GMT)
input int      London_Close_GMT     = 11;       // London Close (GMT)
input int      NY_Open_GMT          = 13;       // NY Open (GMT)
input int      NY_Close_GMT         = 16;       // NY Close (GMT)

input group "=== 2. Risk Management ==="
input double   RiskPerTrade         = 1.0;      // Risk per trade (%)
input double   MaxDailyLoss         = 3.0;      // Max Daily Loss (%)
input double   RiskRewardRatio      = 2.0;      // Target R:R
input bool     UseFixedLot          = false;    // Use Fixed Lot instead of %
input double   FixedLotSize         = 0.01;     // Fixed Lot Size

input group "=== 3. ICT Strategy Settings ==="
input int      SwingLookback        = 10;       // Bars to define Swing High/Low
input double   FVG_MinSize_Points   = 6;        // Min FVG Size in Points
input bool     RequireMSS           = true;     // Require Market Structure Shift
input bool     RequireLiquiditySweep= true;     // Require Liquidity Sweep
input int      MaxBarsAfterSweep    = 40;       // Max bars to wait for entry after sweep
input double   SL_Buffer_Points     = 50;       // Stop Loss Buffer in Points
input int      FVG_Lookback_Bars    = 50;       // Bars to scan for FVGs
input int      FVG_MaxAgeBars       = 20;       // Max age of FVG to use
input bool     UseMidFVGEntry       = true;     // Enter at 50% of FVG
input double   EntryTolerance_Points= 5;        // Price tolerance around entry

input group "=== 4. Trade Management ==="
input bool     UseTrailingStop      = true;     // Enable Trailing Stop
input double   TrailingStart_R      = 1.0;      // Start Trailing after R:R reached
input double   TrailingStep_R       = 0.5;      // Trail Step (in R units)
input int      MagicNumber          = 888888;   // Magic Number

input group "=== 5. Filters ==="
input bool     UseEMAFilter         = true;     // Trade only with trend
input int      EMA_Period           = 50;       // EMA Period
input ENUM_TIMEFRAMES FilterTF      = PERIOD_H1;// Trend Filter Timeframe

//=================================================================
//  GLOBAL VARIABLES
//=================================================================
int maHandle;
double dailyStartEquity;
int currentDay = -1;
int gmtOffset = 0;
datetime lastBarTime = 0;

struct FVG {
   double top;
   double bottom;
   bool isBullish;
   datetime time;
   bool mitigated;
};

struct SwingPoint {
   double price;
   datetime time;
   bool isHigh;
   bool swept;
   int sweepIndex;
};

FVG detectedFVGs[];
SwingPoint swingPoints[];

//=================================================================
//  INIT
//=================================================================
int OnInit()
{
   if(!m_symbol.Name(_Symbol)) return INIT_FAILED;
   m_symbol.RefreshRates();
   
   trade.SetExpertMagicNumber(MagicNumber);
   
   // Initialize Moving Average for Trend Filter
   maHandle = iMA(_Symbol, FilterTF, EMA_Period, 0, MODE_EMA, PRICE_CLOSE);
   if(maHandle == INVALID_HANDLE) 
   {
      Print("Failed to create MA handle");
      return INIT_FAILED;
   }
   
   // GMT Offset Calculation
   if(AutoGMTOffset) {
      datetime gmt = TimeGMT();
      datetime server = TimeCurrent();
      gmtOffset = (int)((server - gmt) / 3600);
      Print("Auto GMT Offset Detected: ", gmtOffset);
   } else {
      gmtOffset = ManualGMTOffset;
      Print("Manual GMT Offset Used: ", gmtOffset);
   }
   
   dailyStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   lastBarTime = 0;
   
   Print("ICT Ultimate EA Initialized (v5.2). Ready to trade.");
   
   return INIT_SUCCEEDED;
}

//=================================================================
//  DEINIT
//=================================================================
void OnDeinit(const int reason)
{
   IndicatorRelease(maHandle);
   Comment("");
}

//=================================================================
//  ON TICK
//=================================================================
void OnTick()
{
   if(!m_symbol.RefreshRates()) return;
   
   datetime barTime = iTime(_Symbol, PERIOD_CURRENT, 0);
   bool isNewBar = (barTime != lastBarTime);
   if(isNewBar) lastBarTime = barTime;
   
   // Day Management for Daily Loss Limit
   MqlDateTime dt;
   TimeCurrent(dt);
   if(dt.day != currentDay) {
      currentDay = dt.day;
      dailyStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   }

   // 1. Dashboard Update
   UpdateDashboard();

   // 2. Check Open Positions
   if(IsPositionOpen()) {
      ManagePosition();
      if(!isNewBar) return;
      // continue on new bar to look for add/scale rules if ever added
   }

   // 3. Risk Check
   if(!isNewBar && !IsPositionOpen()) return;
   if(CheckDailyLoss()) return;

   // 4. Time Check
   if(UseKillZones && !IsKillZone()) return;

   // 5. Strategy Logic
   IdentifyStructure();
   IdentifyFVG();
   
   CheckForEntry();
}

//=================================================================
//  DASHBOARD
//=================================================================
void UpdateDashboard()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double dailyPL = equity - dailyStartEquity;
   double dailyPLPercent = (dailyStartEquity > 0) ? (dailyPL / dailyStartEquity * 100.0) : 0;
   
   string trend = "NEUTRAL";
   double maVal = GetMA(0);
   double close = iClose(_Symbol, FilterTF, 0);
   if(close > maVal) trend = "BULLISH";
   else if(close < maVal) trend = "BEARISH";
   
   string killZone = IsKillZone() ? "OPEN" : "CLOSED";
   
   MqlDateTime dt;
   TimeCurrent(dt);
   int currentGmtHour = (dt.hour - gmtOffset + 24) % 24;
   
   string comment = "╔══════════════════════════════════════╗\n";
   comment += "║      ICT ULTIMATE TRADER v5.2        ║\n";
   comment += "╠══════════════════════════════════════╣\n";
   comment += StringFormat("║ Time: %s (GMT%+d)        ║\n", TimeToString(TimeCurrent(), TIME_MINUTES), gmtOffset);
   comment += StringFormat("║ GMT Hour: %02d                       ║\n", currentGmtHour);
   comment += StringFormat("║ Kill Zone: %-10s                ║\n", killZone);
   comment += StringFormat("║ Trend (%s): %-10s            ║\n", EnumToString(FilterTF), trend);
   comment += "╠══════════════════════════════════════╣\n";
   comment += StringFormat("║ Daily P&L: %+.2f (%+.2f%%)        ║\n", dailyPL, dailyPLPercent);
   comment += StringFormat("║ Balance: %.2f                   ║\n", AccountInfoDouble(ACCOUNT_BALANCE));
   comment += "╚══════════════════════════════════════╝";
   
   Comment(comment);
}

//=================================================================
//  STRATEGY LOGIC
//=================================================================
void IdentifyStructure()
{
   // Identify Swing Highs and Lows
   int bars = iBars(_Symbol, PERIOD_CURRENT);
   if(bars < SwingLookback * 2 + 1) return;
   
   ArrayResize(swingPoints, 0);
   
   for(int i = 2; i < 50; i++) // Look back 50 bars
   {
      // Swing High
      bool isHigh = true;
      for(int j = 1; j <= SwingLookback; j++) {
         if(iHigh(_Symbol, PERIOD_CURRENT, i) < iHigh(_Symbol, PERIOD_CURRENT, i-j) ||
            iHigh(_Symbol, PERIOD_CURRENT, i) < iHigh(_Symbol, PERIOD_CURRENT, i+j)) {
            isHigh = false;
            break;
         }
      }
      
      if(isHigh) {
         SwingPoint sp;
         sp.price = iHigh(_Symbol, PERIOD_CURRENT, i);
         sp.time = iTime(_Symbol, PERIOD_CURRENT, i);
         sp.isHigh = true;
         sp.swept = false;
         
         // Check if swept by ANY recent candle (0 to i-1)
         // Using Helper GetHighestIndex
         int highestIndex = GetHighestIndex(_Symbol, PERIOD_CURRENT, i, 0); 
         // Search from 0, count=i. 
         
         if(highestIndex != -1 && iHigh(_Symbol, PERIOD_CURRENT, highestIndex) > sp.price) {
             sp.swept = true; 
             sp.sweepIndex = highestIndex;
         }
         
         AddToSwingArray(sp);
      }
      
      // Swing Low
      bool isLow = true;
      for(int j = 1; j <= SwingLookback; j++) {
         if(iLow(_Symbol, PERIOD_CURRENT, i) > iLow(_Symbol, PERIOD_CURRENT, i-j) ||
            iLow(_Symbol, PERIOD_CURRENT, i) > iLow(_Symbol, PERIOD_CURRENT, i+j)) {
            isLow = false;
            break;
         }
      }
      
      if(isLow) {
         SwingPoint sp;
         sp.price = iLow(_Symbol, PERIOD_CURRENT, i);
         sp.time = iTime(_Symbol, PERIOD_CURRENT, i);
         sp.isHigh = false;
         sp.swept = false;
         
         // Sweep of Low
         int lowestIndex = GetLowestIndex(_Symbol, PERIOD_CURRENT, i, 0);
         
         if(lowestIndex != -1 && iLow(_Symbol, PERIOD_CURRENT, lowestIndex) < sp.price) {
             sp.swept = true;
             sp.sweepIndex = lowestIndex;
         }
         
         AddToSwingArray(sp);
      }
   }
}

void IdentifyFVG()
{
   ArrayResize(detectedFVGs, 0);
   
   for(int i = 1; i <= FVG_Lookback_Bars; i++)
   {
      // Bullish FVG (Gap between High[i+2] and Low[i])
      double high3 = iHigh(_Symbol, PERIOD_CURRENT, i+2);
      double low1 = iLow(_Symbol, PERIOD_CURRENT, i);
      
      if(low1 > high3)
      {
         double gapSize = (low1 - high3) / m_symbol.Point();
         if(gapSize >= FVG_MinSize_Points)
         {
            FVG fvg;
            fvg.top = low1;
            fvg.bottom = high3;
            fvg.isBullish = true;
            fvg.time = iTime(_Symbol, PERIOD_CURRENT, i);
            fvg.mitigated = false;
            AddToFVGArray(fvg);
         }
      }
      
      // Bearish FVG (Gap between Low[i+2] and High[i])
      double low3 = iLow(_Symbol, PERIOD_CURRENT, i+2);
      double high1 = iHigh(_Symbol, PERIOD_CURRENT, i);
      
      if(high1 < low3)
      {
         double gapSize = (low3 - high1) / m_symbol.Point();
         if(gapSize >= FVG_MinSize_Points)
         {
            FVG fvg;
            fvg.top = low3;
            fvg.bottom = high1;
            fvg.isBullish = false;
            fvg.time = iTime(_Symbol, PERIOD_CURRENT, i);
            fvg.mitigated = false;
            AddToFVGArray(fvg);
         }
      }
   }
}

void CheckForEntry()
{
   // Filter check
   double maVal = GetMA(0);
   double close = iClose(_Symbol, PERIOD_CURRENT, 0);
   bool trendBullish = (close > maVal);
   bool trendBearish = (close < maVal);
   
   if(UseEMAFilter) {
      if(!trendBullish && !trendBearish) return;
   }
   
   // BUY LOGIC
   bool lowSwept = false;
   if(RequireLiquiditySweep) {
       for(int i=0; i<ArraySize(swingPoints); i++) {
           if(!swingPoints[i].isHigh && swingPoints[i].swept) {
               // Check if sweep was recent
               if(swingPoints[i].sweepIndex <= MaxBarsAfterSweep) {
                   lowSwept = true;
                   break;
               }
           }
       }
   } else {
       lowSwept = true;
   }
   
   bool buyReady = false;
   if(lowSwept && (!UseEMAFilter || trendBullish))
   {
       for(int i=0; i<ArraySize(detectedFVGs); i++) {
           if(!detectedFVGs[i].isBullish) continue;
           int age = iBarShift(_Symbol, PERIOD_CURRENT, detectedFVGs[i].time);
           if(age < 0 || age > FVG_MaxAgeBars) continue;
           double mid = (detectedFVGs[i].top + detectedFVGs[i].bottom) * 0.5;
           double tol = EntryTolerance_Points * m_symbol.Point();
           if(UseMidFVGEntry) {
               if(m_symbol.Ask() <= mid + tol) { buyReady = true; break; }
           } else {
               if(m_symbol.Ask() >= detectedFVGs[i].bottom && m_symbol.Ask() <= detectedFVGs[i].top) { buyReady = true; break; }
           }
       }
       if(buyReady) {
           ExecuteTrade(ORDER_TYPE_BUY);
           return;
       }
   }
   
   // SELL LOGIC
   bool highSwept = false;
   if(RequireLiquiditySweep) {
       for(int i=0; i<ArraySize(swingPoints); i++) {
           if(swingPoints[i].isHigh && swingPoints[i].swept) {
               // Check if sweep was recent
               if(swingPoints[i].sweepIndex <= MaxBarsAfterSweep) {
                   highSwept = true;
                   break;
               }
           }
       }
   } else {
       highSwept = true;
   }
   
   bool sellReady = false;
   if(highSwept && (!UseEMAFilter || trendBearish))
   {
       for(int i=0; i<ArraySize(detectedFVGs); i++) {
           if(detectedFVGs[i].isBullish) continue;
           int age = iBarShift(_Symbol, PERIOD_CURRENT, detectedFVGs[i].time);
           if(age < 0 || age > FVG_MaxAgeBars) continue;
           double mid = (detectedFVGs[i].top + detectedFVGs[i].bottom) * 0.5;
           double tol = EntryTolerance_Points * m_symbol.Point();
           if(UseMidFVGEntry) {
               if(m_symbol.Bid() >= mid - tol) { sellReady = true; break; }
           } else {
               if(m_symbol.Bid() <= detectedFVGs[i].top && m_symbol.Bid() >= detectedFVGs[i].bottom) { sellReady = true; break; }
           }
       }
       if(sellReady) {
           ExecuteTrade(ORDER_TYPE_SELL);
           return;
       }
   }
}

//=================================================================
//  TRADE EXECUTION
//=================================================================
void ExecuteTrade(ENUM_ORDER_TYPE type)
{
   double price = (type == ORDER_TYPE_BUY) ? m_symbol.Ask() : m_symbol.Bid();
   
   // Stop Loss based on recent structure or fixed points
   double sl = 0;
   double tp = 0;
   
   // Simple SL Logic: Recent Swing Low/High
   if(type == ORDER_TYPE_BUY) {
       // Find lowest in last 10 candles
       int lowestIdx = GetLowestIndex(_Symbol, PERIOD_CURRENT, 10, 1);
       double lowest = (lowestIdx != -1) ? iLow(_Symbol, PERIOD_CURRENT, lowestIdx) : price - 200 * m_symbol.Point();
       
       sl = lowest - SL_Buffer_Points * m_symbol.Point();
       double dist = price - sl;
       // Ensure minimum SL distance
       if(dist < 50 * m_symbol.Point()) {
           sl = price - 50 * m_symbol.Point();
           dist = price - sl;
       }
       tp = price + (dist * RiskRewardRatio);
   } else {
       // Find highest in last 10 candles
       int highestIdx = GetHighestIndex(_Symbol, PERIOD_CURRENT, 10, 1);
       double highest = (highestIdx != -1) ? iHigh(_Symbol, PERIOD_CURRENT, highestIdx) : price + 200 * m_symbol.Point();
       
       sl = highest + SL_Buffer_Points * m_symbol.Point();
       double dist = sl - price;
       // Ensure minimum SL distance
       if(dist < 50 * m_symbol.Point()) {
           sl = price + 50 * m_symbol.Point();
           dist = sl - price;
       }
       tp = price - (dist * RiskRewardRatio);
   }
   
   // Lot Size
   double lot = FixedLotSize;
   if(!UseFixedLot) {
       double riskMoney = AccountInfoDouble(ACCOUNT_EQUITY) * (RiskPerTrade / 100.0);
       double distPoints = MathAbs(price - sl) / m_symbol.Point();
       double tickVal = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
       if(distPoints > 0 && tickVal > 0)
           lot = NormalizeDouble(riskMoney / (distPoints * tickVal), 2);
   }
   
   // Check Limits
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(lot < minLot) lot = minLot;
   if(lot > maxLot) lot = maxLot;
   
   if(type == ORDER_TYPE_BUY)
   {
      if(!trade.Buy(lot, _Symbol, price, sl, tp, "ICT_Ultimate_Buy"))
         Print("ORDER FAILED. Error: ", trade.ResultRetcode(), " Desc: ", trade.ResultRetcodeDescription());
      else
         Print("BUY Order Success. Ticket: ", trade.ResultOrder());
   }
   else
   {
      if(!trade.Sell(lot, _Symbol, price, sl, tp, "ICT_Ultimate_Sell"))
         Print("ORDER FAILED. Error: ", trade.ResultRetcode(), " Desc: ", trade.ResultRetcodeDescription());
      else
         Print("SELL Order Success. Ticket: ", trade.ResultOrder());
   }
}

void ManagePosition()
{
   if(!UseTrailingStop) return;
   
   if(position.Select(_Symbol))
   {
      double openPrice = position.PriceOpen();
      double sl = position.StopLoss();
      double tp = position.TakeProfit();
      double currentPrice = position.PriceCurrent();
      long type = position.PositionType();
      
      double risk = MathAbs(openPrice - sl);
      if(risk < m_symbol.Point()) return; // Prevent division by zero
      
      double profitPoints = 0;
      if(type == POSITION_TYPE_BUY) profitPoints = currentPrice - openPrice;
      else profitPoints = openPrice - currentPrice;
      
      double currentR = profitPoints / risk;
      
      // Move to Break Even if R >= TrailingStart_R
      if(currentR >= TrailingStart_R)
      {
         double newSL = 0;
         
         if(type == POSITION_TYPE_BUY)
         {
             // Standard Break Even + Trail
             if(sl < openPrice) // Not yet at BE
             {
                 newSL = openPrice + 10 * m_symbol.Point(); // BE + little buffer
                 if(newSL < currentPrice) // Ensure valid SL
                    trade.PositionModify(position.Ticket(), newSL, tp);
             }
             else
             {
                 // Dynamic Trailing
                 double targetSL = openPrice + (currentR - TrailingStep_R) * risk;
                 if(targetSL > sl && targetSL < currentPrice)
                 {
                     trade.PositionModify(position.Ticket(), targetSL, tp);
                 }
             }
         }
         else // SELL
         {
             if(sl > openPrice) // Not yet at BE
             {
                 newSL = openPrice - 10 * m_symbol.Point(); // BE - little buffer
                 if(newSL > currentPrice) // Ensure valid SL
                    trade.PositionModify(position.Ticket(), newSL, tp);
             }
             else
             {
                 double targetSL = openPrice - (currentR - TrailingStep_R) * risk;
                 if(targetSL < sl && targetSL > currentPrice)
                 {
                     trade.PositionModify(position.Ticket(), targetSL, tp);
                 }
             }
         }
      }
   }
}

//=================================================================
//  HELPERS
//=================================================================
bool IsPositionOpen()
{
   return PositionSelect(_Symbol);
}

bool CheckDailyLoss()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double lossPct = (dailyStartEquity - equity) / dailyStartEquity * 100.0;
   return (lossPct >= MaxDailyLoss);
}

bool IsKillZone()
{
   if(!UseKillZones) return true;

   MqlDateTime dt;
   TimeCurrent(dt);
   
   // Convert Broker Time to GMT
   int gmtHour = dt.hour - gmtOffset;
   
   // Handle day wrap-around
   if(gmtHour < 0) gmtHour += 24;
   if(gmtHour >= 24) gmtHour -= 24;
   
   bool london = (gmtHour >= London_Open_GMT && gmtHour < London_Close_GMT);
   bool ny = (gmtHour >= NY_Open_GMT && gmtHour < NY_Close_GMT);
   
   return (london || ny);
}

double GetMA(int shift)
{
   double buf[];
   CopyBuffer(maHandle, 0, shift, 1, buf);
   return buf[0];
}

void AddToSwingArray(SwingPoint &sp)
{
   int size = ArraySize(swingPoints);
   ArrayResize(swingPoints, size + 1);
   swingPoints[size] = sp;
}

void AddToFVGArray(FVG &fvg)
{
   int size = ArraySize(detectedFVGs);
   ArrayResize(detectedFVGs, size + 1);
   detectedFVGs[size] = fvg;
}

// Custom helper to replace iHighest
int GetHighestIndex(string symbol, ENUM_TIMEFRAMES tf, int count, int start)
{
   double high[];
   ArraySetAsSeries(high, true);
   int copied = CopyHigh(symbol, tf, start, count, high);
   if(copied <= 0) return -1;
   
   int maxIdx = ArrayMaximum(high);
   if(maxIdx == -1) return -1;
   
   return start + maxIdx;
}

// Custom helper to replace iLowest
int GetLowestIndex(string symbol, ENUM_TIMEFRAMES tf, int count, int start)
{
   double low[];
   ArraySetAsSeries(low, true);
   int copied = CopyLow(symbol, tf, start, count, low);
   if(copied <= 0) return -1;
   
   int minIdx = ArrayMinimum(low);
   if(minIdx == -1) return -1;
   
   return start + minIdx;
}
