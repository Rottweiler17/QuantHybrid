

MaxRiskPerTrade = 0.3%
MinTradeQuality = 75.0
KellyFraction = 0.20
UseMTF_Confirmation = true

MaxRiskPerTrade = 0.5%
MinTradeQuality = 70.0
KellyFraction = 0.25
UseMTF_Confirmation = true

MaxRiskPerTrade = 0.8%
MinTradeQuality = 65.0
KellyFraction = 0.30
UseMTF_Confirmation = false

------------------


// For Manual Control:
UseManualLotSize = true
ManualLotSize = 0.02      // Your desired lot size
UseKellyCriterion = false // Disable (not used in manual mode)

// For Automatic Risk-Based:
UseManualLotSize = false
MaxRiskPerTrade = 0.5     // 0.5% risk per trade
UseKellyCriterion = true  // Enable adaptive sizing

-------------

UseManualTPSL = true
ManualSL_Points = 1000    // $10 stop loss
ManualTP_Points = 2000    // $20 take profit (1:2 RR)

UseManualTPSL = false     // Uses Asian range + ATR
RR_Ratio = 3.0           // Risk:Reward = 1:3

-----------

FULL MANUAL 

// === Full Manual Control ===
UseManualLotSize = true
ManualLotSize = 0.02

UseManualTPSL = true
ManualSL_Points = 500     // $5 SL
ManualTP_Points = 1500    // $15 TP