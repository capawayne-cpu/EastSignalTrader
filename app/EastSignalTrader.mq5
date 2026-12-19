//+------------------------------------------------------------------+
//| EastSignalTrader.mq5 v1.10 - XAUUSD, multiple trades at once     |
//+------------------------------------------------------------------+
#property strict
#property version "1.10"
#include <Trade/Trade.mqh>

input double Lot               = 0.10;     // Lot size (change anytime in EA properties)
input string AllowedSymbol     = "XAUUSD"; // Only this symbol is traded
input string SymbolSuffix      = "";       // Broker suffix if any
input double NormalMaxDistance = 1.0;      // Max distance toward TPs from signal entry
input double FastMaxDistance   = 1.5;      // Same, when the market is fast
input double SLSideMaxDistance = 3.0;      // Max distance on the SL side of entry
input double FastMoveTrigger   = 1.0;      // Range inside window that counts as fast
input int    FastWindowSec     = 5;        // Fast-market window in seconds
input int    SignalMaxAgeSec   = 60;       // Drop signal if not entered within this time
input int    MaxOpenTrades     = 5;        // Safety cap on open EA trades
input int    DeviationPoints   = 50;       // Allowed slippage in points
input long   MagicNumber       = 770011;
input string SignalFile        = "eastsignal_signal.txt";

struct Pending
{
   string   side;
   double   entry, tp1, tp2, tp3, sl;
   datetime since;
   bool     logged;
   int      tries;
};

CTrade  trade;
Pending g_q[];
bool    g_netting = false;
datetime g_lastClean = 0;

//------------------------------------------------------------------
int OnInit()
{
   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(DeviationPoints);
   g_netting = (AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING);
   EventSetMillisecondTimer(250);
   Print("EastSignalTrader v1.10 started. Lot=", DoubleToString(Lot, 2),
         " mode=", (g_netting ? "NETTING (one gold position at a time)" : "HEDGING (stacking allowed)"));
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
      Print("WARNING: Algo Trading button is OFF - turn it on.");
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   EventKillTimer();
   Comment("");
}

//------------------------------------------------------------------
int CountOurPositions()
{
   int c = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) == MagicNumber) c++;
   }
   return c;
}

bool PositionExistsById(ulong id)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong tk = PositionGetTicket(i);
      if(tk == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) == MagicNumber &&
         (ulong)PositionGetInteger(POSITION_IDENTIFIER) == id) return true;
   }
   return false;
}

string GV(ulong id, string key) { return "EST_" + (string)id + "_" + key; }

bool Reached(bool isSell, double bid, double level)
{
   return isSell ? (bid <= level) : (bid >= level);
}

double NormalizeLot(string sym, double v)
{
   double step = SymbolInfoDouble(sym, SYMBOL_VOLUME_STEP);
   double mn   = SymbolInfoDouble(sym, SYMBOL_VOLUME_MIN);
   double mx   = SymbolInfoDouble(sym, SYMBOL_VOLUME_MAX);
   if(step <= 0) step = 0.01;
   double l = MathFloor(v / step + 1e-9) * step;
   l = MathMax(mn, MathMin(mx, l));
   return NormalizeDouble(l, 3);
}

ulong  g_hT[];
double g_hB[];

void RecordBid()
{
   MqlTick t;
   string sym = AllowedSymbol + SymbolSuffix;
   if(!SymbolInfoTick(sym, t) || t.bid <= 0) return;
   int n = ArraySize(g_hT);
   ArrayResize(g_hT, n + 1);
   ArrayResize(g_hB, n + 1);
   g_hT[n] = t.time_msc;
   g_hB[n] = t.bid;
   ulong cutoff = t.time_msc - (ulong)(FastWindowSec + 2) * 1000;
   int drop = 0;
   while(drop < n && g_hT[drop] < cutoff) drop++;
   if(drop > 0)
   {
      for(int i = drop; i <= n; i++) { g_hT[i - drop] = g_hT[i]; g_hB[i - drop] = g_hB[i]; }
      ArrayResize(g_hT, n + 1 - drop);
      ArrayResize(g_hB, n + 1 - drop);
   }
}

bool IsFast(string sym, MqlTick &now)
{
   ulong  from = now.time_msc - (ulong)FastWindowSec * 1000;
   double lo = now.bid, hi = now.bid;
   for(int i = ArraySize(g_hT) - 1; i >= 0; i--)
   {
      if(g_hT[i] < from) break;
      if(g_hB[i] < lo) lo = g_hB[i];
      if(g_hB[i] > hi) hi = g_hB[i];
   }
   return (hi - lo) >= FastMoveTrigger;
}

void RemovePending(int idx)
{
   int n = ArraySize(g_q);
   for(int i = idx; i < n - 1; i++) g_q[i] = g_q[i + 1];
   ArrayResize(g_q, n - 1);
}

//------------------------------------------------------------------
void CheckNewSignal()
{
   int h = FileOpen(SignalFile, FILE_READ | FILE_TXT | FILE_ANSI | FILE_COMMON |
                    FILE_SHARE_READ | FILE_SHARE_WRITE);
   if(h == INVALID_HANDLE) return;
   datetime modified = (datetime)FileGetInteger(h, FILE_MODIFY_DATE);
   string line = FileReadString(h);
   FileClose(h);
   if(StringLen(line) == 0) return;

   string p[];
   if(StringSplit(line, ';', p) != 8) return;

   double id = StringToDouble(p[0]);
   if(GlobalVariableCheck("EST_LASTID") && GlobalVariableGet("EST_LASTID") == id) return;
   GlobalVariableSet("EST_LASTID", id);

   if(MathAbs((long)(TimeLocal() - modified)) > SignalMaxAgeSec)
   {
      Print("Old signal ignored: ", line);
      return;
   }
   if(p[2] != AllowedSymbol)
   {
      Print("Signal ignored, not ", AllowedSymbol, ": ", line);
      return;
   }
   string sym = p[2] + SymbolSuffix;
   if(g_netting && PositionSelect(sym))
   {
      Print("NETTING account: a gold trade is already open, signal skipped: ", line);
      return;
   }
   if(CountOurPositions() + ArraySize(g_q) >= MaxOpenTrades)
   {
      Print("MaxOpenTrades reached, signal skipped: ", line);
      return;
   }

   Pending s;
   s.side   = p[1];
   s.entry  = StringToDouble(p[3]);
   s.tp1    = StringToDouble(p[4]);
   s.tp2    = StringToDouble(p[5]);
   s.tp3    = StringToDouble(p[6]);
   s.sl     = StringToDouble(p[7]);
   s.since  = TimeLocal();
   s.logged = false;
   s.tries  = 0;
   int n = ArraySize(g_q);
   ArrayResize(g_q, n + 1);
   g_q[n] = s;
   Print("New signal queued: ", line);
}

void TryEnter()
{
   string sym = AllowedSymbol + SymbolSuffix;
   for(int i = ArraySize(g_q) - 1; i >= 0; i--)
   {
      if(TimeLocal() - g_q[i].since > SignalMaxAgeSec)
      {
         Print("Signal expired without entry (price stayed too far).");
         RemovePending(i);
         continue;
      }
      if(!SymbolSelect(sym, true))
      {
         Print("Symbol not found at broker: ", sym, " (check SymbolSuffix)");
         RemovePending(i);
         continue;
      }
      if(g_netting && PositionSelect(sym))
      {
         Print("NETTING account: gold trade already open, signal skipped.");
         RemovePending(i);
         continue;
      }
      if(CountOurPositions() >= MaxOpenTrades)
      {
         Print("MaxOpenTrades reached, signal skipped.");
         RemovePending(i);
         continue;
      }

      MqlTick t;
      if(!SymbolInfoTick(sym, t) || t.bid <= 0 || t.ask <= 0) continue;

      bool   isSell = (g_q[i].side == "SELL");
      double price  = isSell ? t.bid : t.ask;
      double toward = isSell ? (g_q[i].entry - price) : (price - g_q[i].entry);
      double limit  = IsFast(sym, t) ? FastMaxDistance : NormalMaxDistance;

      if(toward > limit || -toward > SLSideMaxDistance)
      {
         Print("Too far from entry, signal skipped. price=", DoubleToString(price, 2),
               " entry=", DoubleToString(g_q[i].entry, 2), " limit=", DoubleToString(limit, 2));
         RemovePending(i);
         continue;
      }

      int    dg  = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
      double sl  = NormalizeDouble(g_q[i].sl, dg);
      double tp  = NormalizeDouble(g_q[i].tp3, dg);
      double lot = NormalizeLot(sym, Lot);

      bool ok = isSell ? trade.Sell(lot, sym, 0, sl, tp, "EST")
                       : trade.Buy(lot, sym, 0, sl, tp, "EST");

      if(ok && trade.ResultRetcode() == TRADE_RETCODE_DONE)
      {
         ulong posId = 0;
         ulong deal  = trade.ResultDeal();
         if(deal > 0 && HistoryDealSelect(deal))
            posId = (ulong)HistoryDealGetInteger(deal, DEAL_POSITION_ID);
         if(posId == 0) posId = trade.ResultOrder();

         GlobalVariableSet(GV(posId, "TP1"), g_q[i].tp1);
         GlobalVariableSet(GV(posId, "TP2"), g_q[i].tp2);
         GlobalVariableSet(GV(posId, "TP3"), g_q[i].tp3);
         GlobalVariableSet(GV(posId, "STAGE"), 0);
         Print("ENTERED ", g_q[i].side, " ", sym, " lot=", DoubleToString(lot, 2),
               " at ", DoubleToString(trade.ResultPrice(), dg), " id=", (string)posId);
         RemovePending(i);
      }
      else
      {
         g_q[i].tries++;
         Print("Order failed: ", trade.ResultRetcodeDescription(), " (try ", g_q[i].tries, ")");
         if(g_q[i].tries >= 5) { Print("Giving up on this signal."); RemovePending(i); }
      }
   }
}

void ManageTrades()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      ulong  id     = (ulong)PositionGetInteger(POSITION_IDENTIFIER);
      string sym    = PositionGetString(POSITION_SYMBOL);
      bool   isSell = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_SELL);
      double curSL  = PositionGetDouble(POSITION_SL);
      double curTP  = PositionGetDouble(POSITION_TP);
      double fill   = PositionGetDouble(POSITION_PRICE_OPEN);

      if(!GlobalVariableCheck(GV(id, "STAGE")) || !GlobalVariableCheck(GV(id, "TP1")) ||
         !GlobalVariableCheck(GV(id, "TP2"))   || !GlobalVariableCheck(GV(id, "TP3"))) continue;

      double tp1  = GlobalVariableGet(GV(id, "TP1"));
      double tp2  = GlobalVariableGet(GV(id, "TP2"));
      double tp3  = GlobalVariableGet(GV(id, "TP3"));
      int stage   = (int)GlobalVariableGet(GV(id, "STAGE"));
      double estp = (tp2 + tp3) / 2.0;

      MqlTick t;
      if(!SymbolInfoTick(sym, t) || t.bid <= 0) continue;

      int ns = stage;
      if(Reached(isSell, t.bid, tp1))  ns = MathMax(ns, 1);
      if(Reached(isSell, t.bid, tp2))  ns = MathMax(ns, 2);
      if(Reached(isSell, t.bid, estp)) ns = MathMax(ns, 3);
      if(ns <= stage) continue;

      int dg = (int)SymbolInfoInteger(sym, SYMBOL_DIGITS);
      double target = (ns == 1) ? fill : (ns == 2 ? tp1 : tp2);
      target = NormalizeDouble(target, dg);

      bool better = isSell ? (curSL == 0 || target < curSL) : (curSL == 0 || target > curSL);
      if(!better)
      {
         GlobalVariableSet(GV(id, "STAGE"), ns);
         continue;
      }
      if(trade.PositionModify(ticket, target, curTP))
      {
         GlobalVariableSet(GV(id, "STAGE"), ns);
         string what = (ns == 1) ? "BREAKEVEN" : (ns == 2 ? "TP1" : "TP2");
         Print("Trade ", (string)id, " stage ", ns, ": SL moved to ", what, " = ", DoubleToString(target, dg));
      }
      else
         Print("SL move failed for ", (string)id, ", will retry: ", trade.ResultRetcodeDescription());
   }
}

void CleanState()
{
   if(TimeLocal() - g_lastClean < 5) return;
   g_lastClean = TimeLocal();
   for(int i = GlobalVariablesTotal() - 1; i >= 0; i--)
   {
      string name = GlobalVariableName(i);
      if(StringFind(name, "EST_") != 0) continue;
      int len = StringLen(name);
      if(len <= 10 || StringSubstr(name, len - 6) != "_STAGE") continue;
      ulong id = (ulong)StringToInteger(StringSubstr(name, 4, len - 10));
      if(id > 0 && !PositionExistsById(id))
      {
         GlobalVariableDel(GV(id, "TP1"));
         GlobalVariableDel(GV(id, "TP2"));
         GlobalVariableDel(GV(id, "TP3"));
         GlobalVariableDel(GV(id, "STAGE"));
         Print("Trade ", (string)id, " closed, state cleared.");
      }
   }
}

//------------------------------------------------------------------
void OnTimer()
{
   RecordBid();
   ManageTrades();
   CheckNewSignal();
   TryEnter();
   CleanState();

   Comment("EastSignalTrader   Lot: ", DoubleToString(Lot, 2),
           "\nOpen trades: ", CountOurPositions(), "   Pending signals: ", ArraySize(g_q));
}
//+------------------------------------------------------------------+