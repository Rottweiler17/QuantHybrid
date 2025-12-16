//+------------------------------------------------------------------+
//| Gold_Institutional_System_v2.mq5                                  |
//| Institutional-Grade Multi-Regime Adaptive Trading System          |
//| Target: 2-3% monthly | Max DD: <5% | Sharpe: >2.0                |
//+------------------------------------------------------------------+
#property strict
#property version "2.00"

#include <Trade\Trade.mqh>

CTrade trade;

//=================================================================
//  INPUTS - Risk & Position Management
//=================================================================
input group "=== Risk Management ==="
input double   MaxRiskPerTrade      = 0.5;      // Max risk per trade (%)
input double   MaxPortfolioHeat     = 2.0;      // Max total exposure (%)
input double   MaxDailyLoss         = 1.5;      // Max daily loss (%)
input double   TargetMonthlyReturn  = 2.5;      // Target monthly return (%)
input bool     UseKellyCriterion    = true;     // Use Kelly position sizing
input double   KellyFraction        = 0.25;     // Kelly fraction (conservative)

input group "=== Session Parameters ==="
input int      AsianStart           = 0;        // Asian session start (hour)
input int      AsianEnd             = 7;        // Asian session end (hour)
input int      LondonStart          = 7;        // London session start (hour)
input int      LondonEnd            = 10;       // London breakout window end
input int      NYStart              = 13;       // NY session start (hour)
input int      NYEnd                = 16;       // NY breakout window end

input group "=== Strategy Parameters ==="
input int      ATR_Period           = 14;       // ATR period
input int      ATR_Slow             = 50;       // Slow ATR for regime
input double   VolExpansion_Thresh  = 1.3;      // Volatility expansion threshold
input double   MinTradeQuality      = 70.0;     // Min trade quality score (0-100)
input int      ADX_Period           = 14;       // ADX period for trend strength
input double   ADX_Trending         = 25.0;     // ADX threshold for trending
input int      RSI_Period           = 14;       // RSI period
input double   RSI_OB               = 70.0;     // RSI overbought
input double   RSI_OS               = 30.0;     // RSI oversold

input group "=== Multi-Timeframe ==="
input bool     UseMTF_Confirmation  = true;     // Use multi-timeframe confluence
input ENUM_TIMEFRAMES HTF1           = PERIOD_H4; // Higher timeframe 1
input ENUM_TIMEFRAMES HTF2           = PERIOD_H1; // Higher timeframe 2

input group "=== Trade Management ==="
input double   RR_Ratio             = 3.0;      // Risk:Reward ratio
input bool     UseTrailingStop      = true;     // Use trailing stop
input double   TrailStart_ATR       = 2.0;      // Start trailing at X*ATR profit
input double   TrailDistance_ATR    = 1.5;      // Trail distance in ATR
input bool     BreakevenEnabled     = true;     // Move to breakeven
input double   BreakevenTrigger     = 1.0;      // BE trigger (R multiple)

//=================================================================
//  GLOBAL STATE VARIABLES
//=================================================================
datetime lastBarTime = 0;
datetime currentDay = 0;
bool tradedToday = false;

// Asian range
double asianHigh = 0;
double asianLow = 0;
double asianMid = 0;

// Daily tracking
double dailyPnL = 0;
double dailyStartEquity = 0;
int dailyTrades = 0;

// Market regime
enum MARKET_REGIME {
   REGIME_RANGING,
   REGIME_TRENDING,
   REGIME_VOLATILE,
   REGIME_QUIET
};
MARKET_REGIME currentRegime = REGIME_RANGING;

// Volatility regime
enum VOL_REGIME {
   VOL_LOW,
   VOL_NORMAL,
   VOL_HIGH,
   VOL_EXTREME
};
VOL_REGIME volRegime = VOL_NORMAL;

// Performance tracking
double winRate = 0.5;           // Initialize at 50%
double avgWin = 0;
double avgLoss = 0;
int totalTrades = 0;
int consecutiveLosses = 0;

// Indicator handles
int atrHandle = INVALID_HANDLE;
int atrSlowHandle = INVALID_HANDLE;
int adxHandle = INVALID_HANDLE;
int rsiHandle = INVALID_HANDLE;
int maHandle = INVALID_HANDLE;      // For trend filter

// HTF handles
int htf1_TrendHandle = INVALID_HANDLE;
int htf2_TrendHandle = INVALID_HANDLE;

// Global control for MTF
bool g_UseMTF_Confirmation;

//=================================================================
//  INITIALIZATION
//=================================================================
int OnInit()
{
   g_UseMTF_Confirmation = UseMTF_Confirmation;

   // Initialize indicators
   atrHandle = iATR(_Symbol, PERIOD_M5, ATR_Period);
   atrSlowHandle = iATR(_Symbol, PERIOD_M5, ATR_Slow);
   adxHandle = iADX(_Symbol, PERIOD_M5, ADX_Period);
   rsiHandle = iRSI(_Symbol, PERIOD_M5, RSI_Period, PRICE_CLOSE);
   maHandle = iMA(_Symbol, PERIOD_M5, 50, 0, MODE_EMA, PRICE_CLOSE);
   
   if(atrHandle == INVALID_HANDLE || atrSlowHandle == INVALID_HANDLE || 
      adxHandle == INVALID_HANDLE || rsiHandle == INVALID_HANDLE || 
      maHandle == INVALID_HANDLE)
   {
      Print("ERROR: Failed to create indicator handles");
      return INIT_FAILED;
   }
   
   // HTF indicators
   if(g_UseMTF_Confirmation)
   {
      htf1_TrendHandle = iMA(_Symbol, HTF1, 50, 0, MODE_EMA, PRICE_CLOSE);
      htf2_TrendHandle = iMA(_Symbol, HTF2, 50, 0, MODE_EMA, PRICE_CLOSE);
      
      if(htf1_TrendHandle == INVALID_HANDLE || htf2_TrendHandle == INVALID_HANDLE)
      {
         Print("WARNING: HTF indicators failed, disabling MTF");
         g_UseMTF_Confirmation = false;
      }
   }
   
   dailyStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   
   Print("=== Institutional Gold System v2.0 Initialized ===");
   Print("Target Monthly Return: ", TargetMonthlyReturn, "%");
   Print("Max Risk Per Trade: ", MaxRiskPerTrade, "%");
   Print("Max Portfolio Heat: ", MaxPortfolioHeat, "%");
   
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   IndicatorRelease(atrHandle);
   IndicatorRelease(atrSlowHandle);
   IndicatorRelease(adxHandle);
   IndicatorRelease(rsiHandle);
   IndicatorRelease(maHandle);
   if(htf1_TrendHandle != INVALID_HANDLE) IndicatorRelease(htf1_TrendHandle);
   if(htf2_TrendHandle != INVALID_HANDLE) IndicatorRelease(htf2_TrendHandle);
}

//=================================================================
//  MAIN TICK HANDLER
//=================================================================
void OnTick()
{
   // Wait for new bar
   datetime currentBarTime = iTime(_Symbol, PERIOD_M5, 0);
   if(currentBarTime == lastBarTime) return;
   lastBarTime = currentBarTime;
   
   // Time structure
   MqlDateTime timeStruct;
   TimeToStruct(TimeCurrent(), timeStruct);
   
   // New day reset
   if(timeStruct.day != currentDay)
   {
      OnNewDay();
      currentDay = timeStruct.day;
   }
   
   // Update market regime
   UpdateMarketRegime();
   
   // Build Asian range
   if(timeStruct.hour >= AsianStart && timeStruct.hour < AsianEnd)
      UpdateAsianRange();
   
   // Risk checks
   if(!PassRiskChecks()) return;
   
   // Check if in valid trading session
   bool londonSession = (timeStruct.hour >= LondonStart && timeStruct.hour < LondonEnd);
   bool nySession = (timeStruct.hour >= NYStart && timeStruct.hour < NYEnd);
   
   if(!londonSession && !nySession) return;
   
   // Already in position - manage it
   if(PositionSelect(_Symbol))
   {
      ManagePosition();
      return;
   }
   
   // Already traded today in same regime
   if(tradedToday) return;
   
   // Validate Asian range
   if(asianHigh <= 0 || asianLow <= 0) return;
   if((asianHigh - asianLow) < GetMinRangeSize()) return;
   
   // Look for trading opportunities
   EvaluateTradeSetups();
}

//=================================================================
//  NEW DAY HANDLER
//=================================================================
void OnNewDay()
{
   tradedToday = false;
   asianHigh = 0;
   asianLow = 0;
   asianMid = 0;
   dailyPnL = 0;
   dailyTrades = 0;
   dailyStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   consecutiveLosses = 0;
   
   Print("=== NEW TRADING DAY ===");
}

//=================================================================
//  UPDATE ASIAN RANGE
//=================================================================
void UpdateAsianRange()
{
   double high = iHigh(_Symbol, PERIOD_M5, 1);
   double low = iLow(_Symbol, PERIOD_M5, 1);
   
   if(asianHigh == 0 || high > asianHigh)
      asianHigh = high;
   if(asianLow == 0 || low < asianLow)
      asianLow = low;
   
   asianMid = (asianHigh + asianLow) / 2.0;
}

//=================================================================
//  MARKET REGIME CLASSIFICATION
//=================================================================
void UpdateMarketRegime()
{
   double atr[], atrSlow[], adxMain[], adxPlus[], adxMinus[];
   
   if(CopyBuffer(atrHandle, 0, 0, 3, atr) <= 0) return;
   if(CopyBuffer(atrSlowHandle, 0, 0, 3, atrSlow) <= 0) return;
   if(CopyBuffer(adxHandle, 0, 0, 3, adxMain) <= 0) return;
   if(CopyBuffer(adxHandle, 1, 0, 3, adxPlus) <= 0) return;
   if(CopyBuffer(adxHandle, 2, 0, 3, adxMinus) <= 0) return;
   
   double atrCurrent = atr[0];
   double atrAvg = atrSlow[0];
   double adxValue = adxMain[0];
   
   // Volatility regime
   double volRatio = atrCurrent / atrAvg;
   
   if(volRatio > 2.0)
      volRegime = VOL_EXTREME;
   else if(volRatio > 1.5)
      volRegime = VOL_HIGH;
   else if(volRatio > 0.7)
      volRegime = VOL_NORMAL;
   else
      volRegime = VOL_LOW;
   
   // Market regime
   if(volRegime == VOL_EXTREME)
      currentRegime = REGIME_VOLATILE;
   else if(adxValue > ADX_Trending)
      currentRegime = REGIME_TRENDING;
   else if(volRegime == VOL_LOW)
      currentRegime = REGIME_QUIET;
   else
      currentRegime = REGIME_RANGING;
}

//=================================================================
//  RISK MANAGEMENT CHECKS
//=================================================================
bool PassRiskChecks()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   
   // Check daily loss limit
   dailyPnL = equity - dailyStartEquity;
   double dailyLossPct = (dailyPnL / dailyStartEquity) * 100.0;
   
   if(dailyLossPct < -MaxDailyLoss)
   {
      Print("Daily loss limit reached: ", dailyLossPct, "%");
      return false;
   }
   
   // Check portfolio heat
   double currentHeat = CalculatePortfolioHeat();
   if(currentHeat >= MaxPortfolioHeat)
   {
      Print("Portfolio heat limit reached: ", currentHeat, "%");
      return false;
   }
   
   // Check consecutive losses
   if(consecutiveLosses >= 5)
   {
      Print("Consecutive loss limit reached - reducing activity");
      if(MathRand() % 2 == 0) return false; // Skip 50% of opportunities
   }
   
   // Regime-based filtering
   if(currentRegime == REGIME_VOLATILE && volRegime == VOL_EXTREME)
   {
      Print("Extreme volatility - skipping trade");
      return false;
   }
   
   return true;
}

//=================================================================
//  CALCULATE PORTFOLIO HEAT
//=================================================================
double CalculatePortfolioHeat()
{
   double totalRisk = 0;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(PositionSelectByTicket(ticket))
      {
         if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
         
         double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
         double sl = PositionGetDouble(POSITION_SL);
         double volume = PositionGetDouble(POSITION_VOLUME);
         
         if(sl > 0)
         {
            double riskDistance = MathAbs(openPrice - sl);
            double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
            double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
            double riskMoney = (riskDistance / tickSize) * tickValue * volume;
            totalRisk += riskMoney;
         }
      }
   }
   
   return (totalRisk / equity) * 100.0;
}

//=================================================================
//  EVALUATE TRADE SETUPS
//=================================================================
void EvaluateTradeSetups()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   
   // Check for bullish breakout
   if(bid > asianHigh)
   {
      double quality = CalculateTradeQuality(ORDER_TYPE_BUY);
      if(quality >= MinTradeQuality)
      {
         Print("LONG setup quality: ", quality);
         ExecuteTrade(ORDER_TYPE_BUY, quality);
      }
   }
   
   // Check for bearish breakout
   if(ask < asianLow)
   {
      double quality = CalculateTradeQuality(ORDER_TYPE_SELL);
      if(quality >= MinTradeQuality)
      {
         Print("SHORT setup quality: ", quality);
         ExecuteTrade(ORDER_TYPE_SELL, quality);
      }
   }
}

//=================================================================
//  CALCULATE TRADE QUALITY SCORE
//=================================================================
double CalculateTradeQuality(ENUM_ORDER_TYPE type)
{
   double score = 0;
   double maxScore = 100.0;
   
   // Get indicators
   double atr[], rsi[], ma[], adxMain[];
   if(CopyBuffer(atrHandle, 0, 0, 3, atr) <= 0) return 0;
   if(CopyBuffer(rsiHandle, 0, 0, 3, rsi) <= 0) return 0;
   if(CopyBuffer(maHandle, 0, 0, 3, ma) <= 0) return 0;
   if(CopyBuffer(adxHandle, 0, 0, 3, adxMain) <= 0) return 0;
   
   double currentATR = atr[0];
   double avgATR = (atr[0] + atr[1] + atr[2]) / 3.0;
   double currentRSI = rsi[0];
   double currentMA = ma[0];
   double currentADX = adxMain[0];
   double currentPrice = (type == ORDER_TYPE_BUY) ? 
      SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID);
   
   // 1. Volatility expansion (20 points)
   double volExpansion = currentATR / avgATR;
   if(volExpansion >= VolExpansion_Thresh)
      score += 20;
   else if(volExpansion >= 1.15)
      score += 10;
   
   // 2. Trend alignment (25 points)
   if(type == ORDER_TYPE_BUY)
   {
      if(currentPrice > currentMA) score += 15;
      if(currentADX > ADX_Trending) score += 10;
   }
   else
   {
      if(currentPrice < currentMA) score += 15;
      if(currentADX > ADX_Trending) score += 10;
   }
   
   // 3. RSI confirmation (15 points)
   if(type == ORDER_TYPE_BUY)
   {
      if(currentRSI > 50 && currentRSI < RSI_OB) score += 15;
      else if(currentRSI > 45) score += 8;
   }
   else
   {
      if(currentRSI < 50 && currentRSI > RSI_OS) score += 15;
      else if(currentRSI < 55) score += 8;
   }
   
   // 4. Range quality (15 points)
   double rangeSize = asianHigh - asianLow;
   double rangeATRRatio = rangeSize / currentATR;
   if(rangeATRRatio >= 1.0 && rangeATRRatio <= 3.0)
      score += 15;
   else if(rangeATRRatio >= 0.7)
      score += 8;
   
   // 5. Market regime bonus (15 points)
   if(currentRegime == REGIME_TRENDING)
      score += 15;
   else if(currentRegime == REGIME_RANGING)
      score += 10;
   else if(currentRegime == REGIME_VOLATILE)
      score += 5;
   
   // 6. Multi-timeframe confluence (10 points)
   if(g_UseMTF_Confirmation && CheckMTFAlignment(type))
      score += 10;
   
   return NormalizeDouble(score, 1);
}

//=================================================================
//  CHECK MULTI-TIMEFRAME ALIGNMENT
//=================================================================
bool CheckMTFAlignment(ENUM_ORDER_TYPE type)
{
   double htf1_ma[], htf2_ma[];
   
   if(CopyBuffer(htf1_TrendHandle, 0, 0, 2, htf1_ma) <= 0) return false;
   if(CopyBuffer(htf2_TrendHandle, 0, 0, 2, htf2_ma) <= 0) return false;
   
   double currentPrice = (type == ORDER_TYPE_BUY) ?
      SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID);
   
   if(type == ORDER_TYPE_BUY)
      return (currentPrice > htf1_ma[0] && currentPrice > htf2_ma[0]);
   else
      return (currentPrice < htf1_ma[0] && currentPrice < htf2_ma[0]);
}

//=================================================================
//  EXECUTE TRADE
//=================================================================
void ExecuteTrade(ENUM_ORDER_TYPE type, double quality)
{
   // Calculate stop loss
   double rangeSize = asianHigh - asianLow;
   double atr[];
   if(CopyBuffer(atrHandle, 0, 0, 1, atr) <= 0) return;
   
   // Use larger of range or 1.5*ATR for stop
   double stopDistance = MathMax(rangeSize, atr[0] * 1.5);
   
   double price, sl, tp;
   
   if(type == ORDER_TYPE_BUY)
   {
      price = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      sl = price - stopDistance;
      tp = price + (stopDistance * RR_Ratio);
   }
   else
   {
      price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      sl = price + stopDistance;
      tp = price - (stopDistance * RR_Ratio);
   }
   
   // Calculate position size
   double lotSize = CalculatePositionSize(stopDistance, quality);
   if(lotSize <= 0) return;
   
   // Execute trade
   bool result = false;
   if(type == ORDER_TYPE_BUY)
      result = trade.Buy(lotSize, _Symbol, price, sl, tp, "InstGold_v2");
   else
      result = trade.Sell(lotSize, _Symbol, price, sl, tp, "InstGold_v2");
   
   if(result)
   {
      tradedToday = true;
      dailyTrades++;
      totalTrades++;
      
      Print("=== TRADE EXECUTED ===");
      Print("Type: ", (type == ORDER_TYPE_BUY ? "BUY" : "SELL"));
      Print("Quality Score: ", quality);
      Print("Lot Size: ", lotSize);
      Print("Stop Distance: ", stopDistance);
      Print("Risk: ", CalculateTradeRisk(stopDistance, lotSize), "%");
   }
}

//=================================================================
//  POSITION SIZING - KELLY CRITERION
//=================================================================
double CalculatePositionSize(double stopDistance, double quality)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double baseRisk = MaxRiskPerTrade;
   
   // Adjust risk based on regime
   if(volRegime == VOL_HIGH)
      baseRisk *= 0.7;
   else if(volRegime == VOL_LOW)
      baseRisk *= 0.8;
   
   // Adjust based on consecutive losses
   if(consecutiveLosses >= 3)
      baseRisk *= 0.5;
   else if(consecutiveLosses >= 2)
      baseRisk *= 0.75;
   
   // Kelly criterion adjustment
   if(UseKellyCriterion && totalTrades > 20)
   {
      double kellyPct = CalculateKelly();
      if(kellyPct > 0)
         baseRisk = MathMin(baseRisk, kellyPct * KellyFraction);
   }
   
   // Quality-based adjustment
   double qualityMultiplier = quality / 100.0;
   baseRisk *= qualityMultiplier;
   
   // Calculate lot size
   double riskMoney = equity * (baseRisk / 100.0);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   
   if(tickValue <= 0 || tickSize <= 0 || stopDistance <= 0) return 0;
   
   double lossPerLot = (stopDistance / tickSize) * tickValue;
   if(lossPerLot <= 0) return 0;
   
   double lotSize = riskMoney / lossPerLot;
   
   // Normalize and validate
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double lotStep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   
   lotSize = MathMax(lotSize, minLot);
   lotSize = MathMin(lotSize, maxLot);
   lotSize = MathFloor(lotSize / lotStep) * lotStep;
   
   return NormalizeDouble(lotSize, 2);
}

//=================================================================
//  KELLY CRITERION
//=================================================================
double CalculateKelly()
{
   if(totalTrades < 20 || winRate <= 0 || avgWin <= 0 || avgLoss <= 0)
      return MaxRiskPerTrade;
   
   double winLossRatio = avgWin / avgLoss;
   double kelly = (winRate * winLossRatio - (1 - winRate)) / winLossRatio;
   
   return MathMax(0, kelly * 100.0);
}

//=================================================================
//  CALCULATE TRADE RISK
//=================================================================
double CalculateTradeRisk(double stopDistance, double lotSize)
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   
   double riskMoney = (stopDistance / tickSize) * tickValue * lotSize;
   return (riskMoney / equity) * 100.0;
}

//=================================================================
//  POSITION MANAGEMENT
//=================================================================
void ManagePosition()
{
   if(!PositionSelect(_Symbol)) return;
   
   ulong ticket = PositionGetInteger(POSITION_TICKET);
   double openPrice = PositionGetDouble(POSITION_PRICE_OPEN);
   double currentSL = PositionGetDouble(POSITION_SL);
   double currentTP = PositionGetDouble(POSITION_TP);
   ENUM_POSITION_TYPE posType = (ENUM_POSITION_TYPE)PositionGetInteger(POSITION_TYPE);
   
   double currentPrice = (posType == POSITION_TYPE_BUY) ?
      SymbolInfoDouble(_Symbol, SYMBOL_BID) : SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   
   double atr[];
   if(CopyBuffer(atrHandle, 0, 0, 1, atr) <= 0) return;
   
   double profit = 0;
   if(posType == POSITION_TYPE_BUY)
      profit = currentPrice - openPrice;
   else
      profit = openPrice - currentPrice;
   
   double initialRisk = MathAbs(openPrice - currentSL);
   double rMultiple = profit / initialRisk;
   
   // Breakeven
   if(BreakevenEnabled && rMultiple >= BreakevenTrigger && currentSL != openPrice)
   {
      double newSL = openPrice;
      if(posType == POSITION_TYPE_BUY && newSL > currentSL)
         trade.PositionModify(ticket, newSL, currentTP);
      else if(posType == POSITION_TYPE_SELL && newSL < currentSL)
         trade.PositionModify(ticket, newSL, currentTP);
      
      Print("Moved to breakeven, R = ", rMultiple);
   }
   
   // Trailing stop
   if(UseTrailingStop && profit > (atr[0] * TrailStart_ATR))
   {
      double trailDistance = atr[0] * TrailDistance_ATR;
      double newSL = 0;
      
      if(posType == POSITION_TYPE_BUY)
      {
         newSL = currentPrice - trailDistance;
         if(newSL > currentSL)
            trade.PositionModify(ticket, newSL, currentTP);
      }
      else
      {
         newSL = currentPrice + trailDistance;
         if(newSL < currentSL)
            trade.PositionModify(ticket, newSL, currentTP);
      }
   }
}

//=================================================================
//  UTILITY FUNCTIONS
//=================================================================
double GetMinRangeSize()
{
   double atr[];
   if(CopyBuffer(atrHandle, 0, 0, 1, atr) <= 0) return 0;
   return atr[0] * 0.5; // Minimum range = 50% of ATR
}

//=================================================================
//  TRADE HISTORY ANALYSIS (for Kelly & stats)
//=================================================================
void UpdatePerformanceStats()
{
   HistorySelect(0, TimeCurrent());
   int totalDeals = HistoryDealsTotal();
   
   double totalWin = 0;
   double totalLoss = 0;
   int wins = 0;
   int losses = 0;
   
   for(int i = 0; i < totalDeals; i++)
   {
      ulong ticket = HistoryDealGetTicket(i);
      if(HistoryDealGetString(ticket, DEAL_SYMBOL) != _Symbol) continue;
      if(HistoryDealGetInteger(ticket, DEAL_ENTRY) != DEAL_ENTRY_OUT) continue;
      
      double profit = HistoryDealGetDouble(ticket, DEAL_PROFIT);
      
      if(profit > 0)
      {
         totalWin += profit;
         wins++;
      }
      else if(profit < 0)
      {
         totalLoss += MathAbs(profit);
         losses++;
      }
   }
   
   if(wins + losses > 0)
   {
      winRate = (double)wins / (wins + losses);
      avgWin = (wins > 0) ? totalWin / wins : 0;
      avgLoss = (losses > 0) ? totalLoss / losses : 0;
      totalTrades = wins + losses;
   }
}
//+------------------------------------------------------------------+