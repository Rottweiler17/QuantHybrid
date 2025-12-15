//+------------------------------------------------------------------+
//| QuantHybrid_MT5_EA.mq5                                           |
//| Institutional-style hybrid mean-reversion + OFI alpha (MT5)      |
//| Features: ATR volatility forecast, SMA zscore, OFI approx, risk  |
//| controls, limit-first execution, fallback market orders, logging.|
//| Author: (Generated blueprint)                                    |
//+------------------------------------------------------------------+
#property copyright "QuantHybrid Blueprint"
#property link      ""
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>
#include <Arrays\ArrayDouble.mqh>

//---- input parameters (tweakable for optimization)
input double   InitialRiskPercent     = 0.5;      // % of equity risk per trade (volatility targeting base)
input double   KellyCap               = 0.1;      // cap on Kelly fraction (0.0 - 1.0)
input int      AtrPeriod              = 14;       // ATR period for volatility forecast
input int      SmaPeriod              = 50;       // SMA period for mean reversion
input int      StddevPeriod           = 50;       // rolling stddev period for zscore
input int      OfiTicks               = 500;      // number of recent ticks to approximate OFI
input double   EntryThreshold         = 1.0;      // alpha threshold for entry (zscore units)
input double   ExitZscore             = 0.25;     // zscore target to exit (mean reversion)
input double   MaxDrawdownPercent     = 5.0;      // max equity drawdown before kill switch (percent)
input double   MaxDailyLossPercent    = 1.0;      // max loss per day before stop trading (percent)
input double   MaxNotionalLeverage    = 10.0;     // safety cap on effective leverage
input double   SpreadLimitPoints      = 50;       // max spread (in points) allowed for entries
input double   MaxLots                = 10.0;     // maximum lots allowed
input double   MinLots                = 0.01;     // minimum lots allowed
input int      MaxRetries             = 5;        // retries for limit order
input int      LimitTimeoutMs         = 5000;     // time to wait for limit fill (ms)
input bool     UseLimitFirst          = true;     // try limit orders first
input ENUM_TIMEFRAMES EngineTF        = PERIOD_M1; // timeframe used for engine calculations
input bool     AutoTrade              = true;     // master switch to enable/disable trading
input string   LogFileName            = "QuantHybrid_MT5_EA.log";

//---- objects
CTrade trade;
CArrayDouble recentPrices;
int atrHandle = INVALID_HANDLE;



//---- runtime state variables
double  equityPeak = 0.0;
double  dailyEquityOpen = 0.0;
datetime lastDay = 0;
bool    killSwitch = false;

//---- logging helper
int Log(string text)
{
   string line = TimeToString(TimeCurrent(), TIME_DATE|TIME_SECONDS) + " | " + text;
   // print to Experts log
   Print(line);
   // append to file
   int handle = FileOpen(LogFileName, FILE_READ|FILE_WRITE|FILE_SHARE_WRITE|FILE_TXT);
   if(handle == INVALID_HANDLE)
   {
      // create a new file
      handle = FileOpen(LogFileName, FILE_WRITE|FILE_SHARE_WRITE|FILE_TXT);
      if(handle == INVALID_HANDLE)
         return(-1);
   }
   FileSeek(handle, 0, SEEK_END);
   FileWrite(handle, line);
   FileClose(handle);
   return(1);
}

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
{
   Log("EA initializing...");
   
   // Initialize ATR indicator
   atrHandle = iATR(_Symbol, EngineTF, AtrPeriod);
   if(atrHandle == INVALID_HANDLE)
   {
      Log("Failed to create ATR indicator handle");
      return(INIT_FAILED);
   }

   SymbolInfoDouble(_Symbol, SYMBOL_BID); // ensure availability
   equityPeak = AccountInfoDouble(ACCOUNT_EQUITY);
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   lastDay = dt.day;
   dailyEquityOpen = AccountInfoDouble(ACCOUNT_EQUITY);
   // warm-up recentPrices
   recentPrices.Clear();
   int bars = MathMax(SmaPeriod, StddevPeriod) + 10;
   MqlRates rates[];
   if(CopyRates(_Symbol, EngineTF, 1, bars, rates) > 0)
   {
      // Store in chronological order [oldest, ..., newest]
      for(int i = 0; i < ArraySize(rates); i++) recentPrices.Add(rates[i].close);
   }
   EventSetTimer(1); // 1 second timer for housekeeping
   Log("EA initialized. Symbol: " + _Symbol + " TF: " + EnumToString(EngineTF));
   return(INIT_SUCCEEDED);
}

//+------------------------------------------------------------------+
//| Expert deinitialization function                                 |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
{
   if(atrHandle != INVALID_HANDLE) IndicatorRelease(atrHandle);
   EventKillTimer();
   Log("EA deinitialized. Reason: " + IntegerToString(reason));
}

//+------------------------------------------------------------------+
//| Timer: housekeeping tasks (update equity peak, daily reset)      |
//+------------------------------------------------------------------+
void OnTimer()
{
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   // update peak
   if(equity > equityPeak) equityPeak = equity;
   // daily reset
   datetime now = TimeCurrent();
   MqlDateTime dt;
   TimeToStruct(now, dt);
   int day = dt.day;
   if(day != lastDay)
   {
      lastDay = day;
      dailyEquityOpen = AccountInfoDouble(ACCOUNT_EQUITY);
      Log("New day: resetting daily open equity to " + DoubleToString(dailyEquityOpen,2));
   }
   // enforce kill-switch
   double dd = (equityPeak - equity) / equityPeak * 100.0;
   if(dd >= MaxDrawdownPercent)
   {
      if(!killSwitch)
      {
         killSwitch = true;
         Log("KILL SWITCH ACTIVATED: drawdown " + DoubleToString(dd,2) + "% >= max " + DoubleToString(MaxDrawdownPercent,2) + "%");
      }
   }
}

//+------------------------------------------------------------------+
//| Helper: Get ATR value                                            |
//+------------------------------------------------------------------+
double GetATR(int index)
{
   if(atrHandle == INVALID_HANDLE) return 0.0;
   double buffer[];
   if(CopyBuffer(atrHandle, 0, index, 1, buffer) > 0)
      return buffer[0];
   return 0.0;
}

//+------------------------------------------------------------------+
//| Tick handler - core loop                                         |
//+------------------------------------------------------------------+
void OnTick()
{
   static datetime lastProcess = 0;
   // avoid too frequent processing: use timeframe timeframe bar close for main logic
   MqlRates lastBar[];
   if(CopyRates(_Symbol, EngineTF, 0, 1, lastBar) <= 0) return;
   datetime barTime = (datetime)lastBar[0].time;
   if(barTime == lastProcess) return;
   lastProcess = barTime;

   // update runtime and checks
   if(!AutoTrade) { Log("AutoTrade disabled - skipping logic."); return; }
   if(killSwitch) { Log("Trading disabled by kill switch."); return; }

   // update price series
   UpdatePriceSeries();

   // compute features
   double price = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double sma = ComputeSMA(SmaPeriod);
   double stddev = ComputeStdDev(StddevPeriod);
   double zscore = 0.0;
   if(stddev > 0.0) zscore = (price - sma) / stddev;

   double atr = GetATR(0); // ATR in price units
   double volForecast = 0.0;
   if(price > 0) volForecast = NormalizeDouble(atr / price, 8); // normalized volatility proxy

   double ofi = ComputeOFI(OfiTicks); // approx order-flow imbalance metric
   double regime = ComputeRegime(volForecast, atr);

   // compute alpha: mean-reversion weighted by OFI and regime
   double alpha = (-zscore) * ofi * regime; // negative zscore = long (mean reversion)

   // Logging key metrics
   Log(StringFormat("Metrics: price=%.5f sma=%.5f z=%.3f atr=%.5f vol=%.6f ofi=%.4f regime=%.2f alpha=%.4f",
                    price, sma, zscore, atr, volForecast, ofi, regime, alpha));

   // risk / sizing
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   // daily loss check
   double dailyLoss = (dailyEquityOpen - equity) / dailyEquityOpen * 100.0;
   if(dailyLoss >= MaxDailyLossPercent)
   {
      Log("Daily loss threshold hit: " + DoubleToString(dailyLoss,2) + "% >= " + DoubleToString(MaxDailyLossPercent,2) + "%. Pausing trading for the day.");
      return;
   }

   // simple single-symbol policy: ensure only one position at a time per symbol
   if(PositionsTotalForSymbol(_Symbol) > 0)
   {
      ManageOpenPosition();
   }
   else
   {
      // evaluate entry
      if(MathAbs(alpha) >= EntryThreshold)
      {
         // compute direction and size
         int direction = alpha > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL; // positive alpha => buy
         double stopDistance = MathMax(atr * 1.5, stddev * 2.0); // structural stop distance in price units
         double lot = ComputeLotSize(equity, stopDistance, direction, volForecast);
         lot = NormalizeLot(lot);
         if(lot >= MinLots)
         {
            // check spread
            double spreadPoints = (SymbolInfoDouble(_Symbol, SYMBOL_ASK) - SymbolInfoDouble(_Symbol, SYMBOL_BID)) / _Point;
            if(spreadPoints <= SpreadLimitPoints)
            {
               Log("Attempting entry: dir=" + IntegerToString(direction) + " lot=" + DoubleToString(lot,2) + " stopDist=" + DoubleToString(stopDistance,_Digits));
               bool opened = ExecuteEntry(direction, lot, stopDistance);
               if(opened)
                  Log("Entry executed: dir=" + IntegerToString(direction) + " lot=" + DoubleToString(lot,2));
               else
                  Log("Entry failed.");
            }
            else
            {
               Log("Spread too wide: " + DoubleToString(spreadPoints,1) + " points > limit " + DoubleToString(SpreadLimitPoints,1));
            }
         }
         else
         {
            Log("Calculated lot below min: " + DoubleToString(lot,2));
         }
      } // end entry check
   } // end else no open pos
}

//+------------------------------------------------------------------+
//| Update price series for features                                 |
//+------------------------------------------------------------------+
void UpdatePriceSeries()
{
   // append latest close from EngineTF
   MqlRates rates[];
   if(CopyRates(_Symbol, EngineTF, 1, 1, rates) > 0)
   {
      double lastClose = rates[0].close;
      // keep recentPrices at capacity
      int cap = MathMax(SmaPeriod, StddevPeriod) + 100;
      if(recentPrices.Total() == 0 || recentPrices[recentPrices.Total() - 1] != lastClose)
      {
         recentPrices.Add(lastClose);
         while(recentPrices.Total() > cap) recentPrices.Delete(0);
      }
   }
}

//+------------------------------------------------------------------+
//| Compute SMA from recentPrices                                    |
//+------------------------------------------------------------------+
double ComputeSMA(int period)
{
   int tot = recentPrices.Total();
   if(tot < period) return(0.0);
   double sum = 0.0;
   for(int i = tot - period; i < tot; ++i) sum += recentPrices[i];
   return(sum / period);
}

//+------------------------------------------------------------------+
//| Compute rolling stddev                                            |
//+------------------------------------------------------------------+
double ComputeStdDev(int period)
{
   int tot = recentPrices.Total();
   if(tot < period) return(0.0);
   double mean = 0.0;
   for(int i = tot - period; i < tot; ++i) mean += recentPrices[i];
   mean /= period;
   double s = 0.0;
   for(int i = tot - period; i < tot; ++i)
   {
      double d = recentPrices[i] - mean;
      s += d * d;
   }
   return(MathSqrt(s / (period - 1)));
}

//+------------------------------------------------------------------+
//| Compute an approximate OFI using recent ticks                     |
//+------------------------------------------------------------------+
double ComputeOFI(int ticksToUse)
{
   MqlTick ticks[];
   datetime from = TimeCurrent() - 3600; // fallback time window
   int copied = CopyTicks(_Symbol, ticks, COPY_TICKS_ALL, 0, ticksToUse);
   if(copied <= 1) return(1.0); // neutral OFI if insufficient data

   double ofi = 0.0;
   double prevPrice = ticks[0].last;
   for(int i = 1; i < copied; ++i)
   {
      double d = ticks[i].last - prevPrice;
      double sign = 0;
      if(d > 0) sign = 1;
      else if(d < 0) sign = -1;
      ofi += sign * ticks[i].volume;
      prevPrice = ticks[i].last;
   }
   // normalize OFI to [-2,2] roughly
   double norm = MathLog10(MathAbs(ofi) + 10.0);
   double scaled = (ofi >= 0 ? 1.0 : -1.0) * (MathMin(MathAbs(ofi) / (ticksToUse*50.0), 2.0));
   // fallback if very small
   if(scaled == 0.0) scaled = 1.0;
   return(scaled);
}

//+------------------------------------------------------------------+
//| Compute regime filter (0 or 1) based on volatility & ATR         |
//+------------------------------------------------------------------+
double ComputeRegime(double volForecast, double atr)
{
   // Simple regime: permit trades when volatility neither extremely low nor extremely high
   double lowVol = 0.0001;
   double highVol = 0.02;
   if(volForecast < lowVol) return(0.0);   // too quiet -> avoid
   if(volForecast > highVol) return(0.0);  // too wild -> avoid
   return(1.0); // normal regime
}

//+------------------------------------------------------------------+
//| Compute lot size using volatility targeting + Kelly cap          |
//+------------------------------------------------------------------+
double ComputeLotSize(double equity, double stopDistance, int direction, double volForecast)
{
   if(stopDistance <= 0.0) return(0.0);
   // risk currency (per trade) from volatility targeting
   double riskCurrency = equity * (InitialRiskPercent / 100.0); // base
   // an alternative is to scale by volForecast: smaller vols -> larger size
   if(volForecast > 0.0) riskCurrency = equity * (InitialRiskPercent / 100.0) * (0.01 / volForecast);

   // approximate tick value per price movement: use SYMBOL_TRADE_TICK_VALUE
   double tick_value = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   double tick_size  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tick_value <= 0.0 || tick_size <= 0.0) // fallback
   {
      // generic approach: risk per lot roughly = stopDistance * contract_size (approx)
      tick_value = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE);
      tick_size = _Point;
      if(tick_value <= 0.0) tick_value = 1.0;
   }

   double stopTicks = MathAbs(stopDistance) / tick_size;
   double riskPerLot = stopTicks * tick_value; // currency risk per 1 lot
   if(riskPerLot <= 0.0) return(0.0);

   double baseLots = riskCurrency / riskPerLot;
   // Kelly approx: mu and sigma unknown; we approximate by volatility
   double mu = 0.01; // placeholder expected return per trade (tunable)
   double sigma = volForecast;
   double kelly = 0.0;
   if(sigma > 0.0) kelly = mu / (sigma * sigma);
   if(kelly <= 0.0) kelly = 0.0;
   if(kelly > KellyCap) kelly = KellyCap;

   double finalLots = baseLots * kelly;
   // Cap by max lots and leverage considerations
   if(finalLots > MaxLots) finalLots = MaxLots;
   if(finalLots < MinLots) finalLots = 0.0;
   // extra safeguard using margin available
   double maxPossible = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(maxPossible > 0 && finalLots > maxPossible) finalLots = maxPossible;
   return(finalLots);
}

//+------------------------------------------------------------------+
//| Normalize lot to step and safety constraints                     |
//+------------------------------------------------------------------+
double NormalizeLot(double lots)
{
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double minlot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxlot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(step <= 0.0) step = 0.01;
   if(minlot <= 0.0) minlot = MinLots;
   if(maxlot <= 0.0) maxlot = MaxLots;
   double normalized = MathFloor(lots / step) * step;
   if(normalized < minlot) normalized = 0.0;
   if(normalized > maxlot) normalized = maxlot;
   return(NormalizeDouble(normalized, (int)DigitsToLotPrecision(step)));
}

//+------------------------------------------------------------------+
//| Convert volume step to precision digits (helper)                 |
//+------------------------------------------------------------------+
int DigitsToLotPrecision(double step)
{
   // e.g. step = 0.01 -> precision 2
   string s = DoubleToString(step, 8);
   int pos = StringFind(s, ".");
   if(pos < 0) return(0);
   int trailing = StringLen(s) - pos - 1;
   // trim trailing zeros
   while(trailing > 0 && StringGetCharacter(s, StringLen(s)-1) == '0')
   {
      trailing--;
      s = StringSubstr(s, 0, StringLen(s)-1);
   }
   return(trailing);
}

//+------------------------------------------------------------------+
//| Execute entry: try limit order at microprice, fallback to market |
//+------------------------------------------------------------------+
bool ExecuteEntry(int orderType, double lots, double stopDistance)
{
   double price = 0.0;
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double microprice = (ask + bid) / 2.0;
   if(orderType == ORDER_TYPE_BUY) price = MathMax(bid, microprice - (_Point * 2));
   else price = MathMin(ask, microprice + (_Point * 2));

   // compute stop-loss and take-profit
   double sl = 0.0, tp = 0.0;
   if(orderType == ORDER_TYPE_BUY)
   {
      sl = price - stopDistance;
      tp = price + (stopDistance * 1.5); // asymmetric TP
   }
   else
   {
      sl = price + stopDistance;
      tp = price - (stopDistance * 1.5);
   }

   // prepare trade request
   MqlTradeRequest req;
   MqlTradeResult  res;
   MqlTradeCheckResult check;
   ZeroMemory(req); ZeroMemory(res); ZeroMemory(check);

   // try limit order first
   if(UseLimitFirst)
   {
      req.action = TRADE_ACTION_PENDING;
      req.symbol = _Symbol;
      req.volume = lots;
      req.type = (orderType == ORDER_TYPE_BUY ? ORDER_TYPE_BUY_LIMIT : ORDER_TYPE_SELL_LIMIT);
      req.price = price;
      req.sl = NormalizeDouble(sl, _Digits);
      req.tp = NormalizeDouble(tp, _Digits);
      req.deviation = 10;
      req.magic = 123456;
      req.expiration = TimeCurrent() + 60; // 60 seconds expiry
      if(!OrderCheck(req, check))
      {
         Log("OrderCheck failed: " + check.comment);
      }
      if(SafeOrderSend(req, res))
      {
         if(res.retcode == TRADE_RETCODE_DONE || res.retcode == TRADE_RETCODE_PLACED)
         {
            Log("Pending order placed: ticket=" + IntegerToString((int)res.order) + " type=" + IntegerToString(req.type));
            // wait for fill within timeout (polling)
            if(WaitForFill(res.order, LimitTimeoutMs))
            {
               Log("Pending order filled: ticket=" + IntegerToString((int)res.order));
               return(true);
            }
            else
            {
               // cancel pending then fallback
               ulong ticket = res.order;
               CancelOrder(ticket);
               Log("Pending order not filled in timeout; canceled.");
            }
         }
         else
         {
            Log("Pending order send returned retcode=" + IntegerToString(res.retcode) + " comment=" + res.comment);
         }
      }
      else
      {
         Log("OrderSend for pending failed: ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
      }
   }

   // fallback: market order
   req.action = TRADE_ACTION_DEAL;
   req.symbol = _Symbol;
   req.volume = lots;
   req.type = (ENUM_ORDER_TYPE)orderType;
   req.price = (orderType == ORDER_TYPE_BUY ? SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID));
   req.sl = NormalizeDouble(sl, _Digits);
   req.tp = NormalizeDouble(tp, _Digits);
   req.deviation = 10;
   req.magic = 123456;
   if(!OrderCheck(req, check))
   {
      Log("Market OrderCheck failed: " + check.comment);
      return(false);
   }
   if(SafeOrderSend(req, res))
   {
      if(res.retcode == TRADE_RETCODE_DONE)
      {
         Log("Market order executed: ticket=" + IntegerToString((int)res.order));
         return(true);
      }
      else
      {
         Log("Market order failed ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
         return(false);
      }
   }
   else
   {
      Log("OrderSend failed for market order: ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
      return(false);
   }
}

//+------------------------------------------------------------------+
//| Wait for pending order to fill (simple polling)                  |
//+------------------------------------------------------------------+
bool WaitForFill(ulong ticket, int timeoutMs)
{
   int elapsed = 0;
   int step = 200;
   while(elapsed < timeoutMs)
   {
      Sleep(step);
      elapsed += step;
      // check positions for this ticket (pending fill becomes position)
      // We'll search for any position opened with magic or by checking orders history
      // Simpler: check OrdersHistory for corresponding close of pending -> new trade
      // Use OrdersTotal/PositionsTotal scanning
      if(PositionsTotalForSymbol(_Symbol) > 0) return(true);
   }
   return(false);
}

//+------------------------------------------------------------------+
//| Cancel order by ticket                                            |
//+------------------------------------------------------------------+
bool CancelOrder(ulong ticket)
{
   MqlTradeRequest req; MqlTradeResult res;
   ZeroMemory(req); ZeroMemory(res);
   req.action = TRADE_ACTION_REMOVE;
   req.order = ticket;
   if(!SafeOrderSend(req, res))
   {
      Log("CancelOrder: OrderSend failed for ticket " + IntegerToString((int)ticket) + " res.ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
      return(false);
   }
   Log("CancelOrder returned ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
   return(res.retcode == TRADE_RETCODE_DONE);
}

//+------------------------------------------------------------------+
//| Manage existing open position                                    |
//+------------------------------------------------------------------+
void ManageOpenPosition()
{
   // single pos per symbol assumption
   for(int i = PositionsTotal() - 1; i >= 0; --i)
   {
      ulong ticket = PositionGetTicket(i);
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      double posPrice = PositionGetDouble(POSITION_PRICE_OPEN);
      double posLots = PositionGetDouble(POSITION_VOLUME);
      long   posType = (int)PositionGetInteger(POSITION_TYPE);
      double current = (posType == POSITION_TYPE_BUY ? SymbolInfoDouble(_Symbol, SYMBOL_BID) : SymbolInfoDouble(_Symbol, SYMBOL_ASK));
      // check hard stop: max drawdown per position (in currency)
      double sl = PositionGetDouble(POSITION_SL);
      double tp = PositionGetDouble(POSITION_TP);
      // simple exit on Zscore close to zero (mean reversion achieved)
      double sma = ComputeSMA(SmaPeriod);
      double stddev = ComputeStdDev(StddevPeriod);
      double zscore = 0.0;
      if(stddev > 0.0) zscore = (current - sma) / stddev;
      bool closeNow = false;
      if(MathAbs(zscore) <= ExitZscore) closeNow = true;
      // also close if sudden volatility spike
      double atr = GetATR(0);
      double prevAtr = GetATR(1);
      if(prevAtr > 0 && atr > 10 * prevAtr) // a simple spike test
      {
         closeNow = true;
         Log("Volatility spike detected; closing position ticket=" + DoubleToString((double)ticket,0));
      }
      if(closeNow)
      {
         // close position
         Log("Closing position ticket=" + DoubleToString((double)ticket,0) + " due to zscore exit condition z=" + DoubleToString(zscore,3));
         ClosePosition(PositionGetInteger(POSITION_TICKET));
      }
   }
}

//+------------------------------------------------------------------+
//| Close position helper                                             |
//+------------------------------------------------------------------+
bool ClosePosition(long ticket)
{
   ulong t = (ulong)ticket;
   // find position by ticket
   for(int i = PositionsTotal() - 1; i >= 0; --i)
   {
      if(GetPositionTicketByIndex(i) != t) continue;
      MqlTradeRequest req; MqlTradeResult res; ZeroMemory(req); ZeroMemory(res);
      req.action = TRADE_ACTION_DEAL;
      req.position = t;
      req.symbol = _Symbol;
      req.volume = PositionGetDouble(POSITION_VOLUME);
      long posType = PositionGetInteger(POSITION_TYPE);
      req.type = (posType == POSITION_TYPE_BUY ? ORDER_TYPE_SELL : ORDER_TYPE_BUY);
      req.price = (req.type == ORDER_TYPE_BUY ? SymbolInfoDouble(_Symbol, SYMBOL_ASK) : SymbolInfoDouble(_Symbol, SYMBOL_BID));
      req.deviation = 10;
      req.magic = 123456;
      if(!SafeOrderSend(req, res))
      {
         Log("ClosePosition OrderSend failed: ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
         return(false);
      }
      if(res.retcode == TRADE_RETCODE_DONE)
      {
         Log("Position closed ticket=" + IntegerToString((long)ticket));
         return(true);
      }
      else
      {
         Log("ClosePosition failed ret=" + IntegerToString(res.retcode) + " comment=" + res.comment);
         return(false);
      }
   }
   return(false);
}

//+------------------------------------------------------------------+
//| Utility: number of positions for this symbol                      |
//+------------------------------------------------------------------+
int PositionsTotalForSymbol(string symbol)
{
   int count = 0;
   for(int i=0;i<PositionsTotal();++i)
   {
      if(PositionGetSymbol(i) == symbol) count++;
   }
   return(count);
}

//+------------------------------------------------------------------+
//| Helper: Get ticket by index (wrapper rename)                      |
//+------------------------------------------------------------------+
ulong GetPositionTicketByIndex(int index)
{
   return PositionGetTicket(index); 
}

//+------------------------------------------------------------------+
//| Utility: OrderSend wrapper (with trade object fallback)           |
//+------------------------------------------------------------------+
bool SafeOrderSend(const MqlTradeRequest &request, MqlTradeResult &result)
{
   MqlTradeRequest req = request;
   if(!OrderSendInternal(req, result))
   {
      // try CTrade as fallback for market deals
      if(req.action == TRADE_ACTION_DEAL)
      {
         if(req.type == ORDER_TYPE_BUY)
            return(trade.Buy(req.volume, req.symbol, req.price, req.sl, req.tp, "EABuy"));
         else
            return(trade.Sell(req.volume, req.symbol, req.price, req.sl, req.tp, "EASell"));
      }
      return(false);
   }
   return(true);
}

//+------------------------------------------------------------------+
//| Low-level: call OrderSend (native) and capture result            |
//+------------------------------------------------------------------+
bool OrderSendInternal(MqlTradeRequest &req, MqlTradeResult &res)
{
   bool ok = OrderSend(req, res);
   // If OrderSend returned false, res.retcode often contains reason
   if(!ok)
   {
      Log("Native OrderSend returned false, retcode=" + IntegerToString(res.retcode) + " comment=" + res.comment);
   }
   else
   {
      if(res.retcode != TRADE_RETCODE_DONE && res.retcode != TRADE_RETCODE_PLACED)
      {
         Log("Native OrderSend retcode=" + IntegerToString(res.retcode) + " comment=" + res.comment);
      }
   }
   return(ok);
}

//+------------------------------------------------------------------+
