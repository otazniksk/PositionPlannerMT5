//+------------------------------------------------------------------+
//|                                          PositionPlannerOrder.mq5 |
//|                         Copyright 2026, otaznik.sk - Michal Škop |
//|                           https://www.mql5.com/en/users/otazniksk |
//+------------------------------------------------------------------+
//| Companion script of the PositionPlanner indicator.               |
//| Reads the ACTIVE box (clicked box) of PositionPlanner on this    |
//| chart and ALWAYS asks twice before sending:                      |
//|   1. inputs window: order type - pending at the box entry        |
//|      (Limit or Stop follows from the entry vs. the price) or     |
//|      market now (same SL / TP / lots)                            |
//|   2. confirmation dialog on the chart: Send = send, Cancel (or   |
//|      no click in 60 s) = nothing                                 |
//| Tip: Navigator -> Scripts -> PositionPlannerOrder -> right click |
//|      -> Set hotkey (e.g. Ctrl+Shift+O).                          |
//+------------------------------------------------------------------+
//| MIT License                                                      |
//|                                                                  |
//| Copyright (c) 2026 otaznik.sk - Michal Škop                      |
//|                                                                  |
//| Permission is hereby granted, free of charge, to any person      |
//| obtaining a copy of this software and associated documentation   |
//| files (the "Software"), to deal in the Software without          |
//| restriction, including without limitation the rights to use,     |
//| copy, modify, merge, publish, distribute, sublicense, and/or     |
//| sell copies of the Software, and to permit persons to whom the   |
//| Software is furnished to do so, subject to the following         |
//| conditions:                                                      |
//|                                                                  |
//| The above copyright notice and this permission notice shall be   |
//| included in all copies or substantial portions of the Software.  |
//|                                                                  |
//| THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,  |
//| EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES  |
//| OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND         |
//| NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT      |
//| HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,     |
//| WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING     |
//| FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR    |
//| OTHER DEALINGS IN THE SOFTWARE.                                  |
//+------------------------------------------------------------------+
#property copyright "Copyright 2026, otaznik.sk - Michal Škop"
#property link      "https://www.mql5.com/en/users/otazniksk"
// Internal version: raise it with every change.
#define PPO_VERSION "1.07"
#property version   PPO_VERSION
#property description "Places an order from the active PositionPlanner box - always asks first."

#property script_show_inputs

#include <Trade\Trade.mqh>

enum ENUM_PP_ORDER
  {
   PP_PENDING = 0,   // Pending at box entry (Limit / Stop)
   PP_MARKET  = 1    // Market now
  };
input ENUM_PP_ORDER InpOrder     = PP_PENDING;   // Order type
input int           InpDeviation = 10;           // Market: max price change after confirmation / slippage (points)

#define TITLE "PositionPlanner Order"
#define ACT_OBJ "PPUI_ACT"
#define MAX_CONFIRM 5   // price / box changed after "Yes" -> ask again, at most this many times

void Info(const string msg, const uint icon = MB_ICONINFORMATION)
  {
   Print(TITLE, ": ", msg);
   MessageBox(msg, TITLE, MB_OK | icon);
  }

string Px(const double v) { return DoubleToString(v, _Digits); }

int LotDigits(const double step)
  {
   int d = 0;
   while(d < 8 && MathAbs(step * MathPow(10, d) - MathRound(step * MathPow(10, d))) > 1e-9)
      d++;
   return d;
  }

double NormPrice(const double price)
  {
   double ts = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(ts <= 0)
      return NormalizeDouble(price, _Digits);
   return NormalizeDouble(MathRound(price / ts) * ts, _Digits);
  }

//--- strict number parsing (StringToDouble / StringToInteger accept garbage as 0) ---
bool ParseNum(const string s, double &v)
  {
   int n = StringLen(s), digits = 0, dots = 0;
   if(n == 0)
      return false;
   for(int i = 0; i < n; i++)
     {
      ushort c = StringGetCharacter(s, i);
      if(c >= '0' && c <= '9')
         digits++;
      else
         if(c == '.')
            dots++;
         else
            if(!(c == '-' && i == 0))
               return false;
     }
   if(digits == 0 || dots > 1)
      return false;
   v = StringToDouble(s);
   return MathIsValidNumber(v);
  }

bool ParseLong(const string s, long &v)
  {
   int n = StringLen(s), digits = 0;
   for(int i = 0; i < n; i++)
     {
      ushort c = StringGetCharacter(s, i);
      if(c >= '0' && c <= '9')
         digits++;
      else
         if(!(c == '-' && i == 0))
            return false;
     }
   if(digits == 0 || digits > 18)   // > 18 digits could overflow a long
      return false;
   v = StringToInteger(s);
   return true;
  }

//--- active box published by the indicator --------------------------
// "PP2|symbol|id|dir|entry|sl|tp|lots|riskMoney|riskPct|pctOk|ticket|locked"
// sl / tp: exactly "0" = none, otherwise a price that must be > 0.
struct SBox
  {
   string sym;
   int    id;
   int    dir;
   double entry;
   double sl;      // 0 = none
   double tp;      // 0 = none
   double lots;
   long   ticket;
  };

bool SameBox(const SBox &a, const SBox &b)
  {
   return a.sym == b.sym && a.id == b.id && a.dir == b.dir && a.entry == b.entry &&
          a.sl == b.sl && a.tp == b.tp && a.lots == b.lots && a.ticket == b.ticket;
  }

// optional level: "0" = none, anything else must be a valid price > 0
bool ParseLevel(const string s, double &v)
  {
   v = 0;
   if(s == "0")
      return true;
   double x;
   if(!ParseNum(s, x) || x <= 0)
      return false;
   v = NormPrice(x);
   return v > 0;
  }

bool ReadBox(SBox &b, string &err)
  {
   ZeroMemory(b);
   string raw = ObjectFind(0, ACT_OBJ) >= 0 ? ObjectGetString(0, ACT_OBJ, OBJPROP_TEXT) : "";
   if(raw == "")
     {
      err = "No active PositionPlanner box on this chart.\n\nClick a box first (PositionPlanner indicator must be on this chart).";
      return false;
     }
   string f[];
   int n = StringSplit(raw, '|', f);
   if(n > 0 && f[0] == "PP1")
     {
      err = "The PositionPlanner indicator on this chart is an older version.\n\nUpdate (recompile) the indicator, then run this script again.";
      return false;
     }
   if(n != 13 || f[0] != "PP2")
     {
      err = "Unknown data from the PositionPlanner indicator - nothing to place.\n\nIndicator and script versions must match.";
      return false;
     }
   b.sym = f[1];
   if(b.sym != _Symbol)
     {
      err = StringFormat("The active box belongs to %s, but this chart is %s - nothing to place.", b.sym, _Symbol);
      return false;
     }
   long id, dir, ticket;
   double entry, lots;
   if(!ParseLong(f[2], id) || id <= 0 || id > INT_MAX || !ParseLong(f[3], dir) || (dir != 1 && dir != -1) ||
      !ParseNum(f[4], entry) || !ParseNum(f[7], lots) || !ParseLong(f[11], ticket) || ticket < 0)
     {
      err = "Invalid data from the PositionPlanner indicator - nothing to place.";
      return false;
     }
   b.id     = (int)id;
   b.dir    = (int)dir;
   b.lots   = lots;
   b.ticket = ticket;
   b.entry = entry > 0 ? NormPrice(entry) : 0;
   if(b.entry <= 0)
     {
      err = StringFormat("Box #%d: entry price %s is not valid - nothing to place.", b.id, f[4]);
      return false;
     }
   if(!ParseLevel(f[5], b.sl))
     {
      err = StringFormat("Box #%d: stop price %s is not valid - nothing to place.", b.id, f[5]);
      return false;
     }
   if(!ParseLevel(f[6], b.tp))
     {
      err = StringFormat("Box #%d: target price %s is not valid - nothing to place.", b.id, f[6]);
      return false;
     }
   return true;
  }

// Box itself makes sense: linked? lots? stop on the loss side, target on the profit side.
bool CheckBox(const SBox &b, string &err)
  {
   if(b.ticket > 0)
     {
      err = StringFormat("Box #%d is linked to the real position #%I64d - nothing to place.", b.id, b.ticket);
      return false;
     }
   if(b.lots <= 0)
     {
      err = StringFormat("Box #%d has no lot size (no stop or no risk set) - nothing to place.", b.id);
      return false;
     }
   if(b.sl <= 0)
     {
      err = StringFormat("Box #%d has no stop - nothing to place.", b.id);
      return false;
     }
   if(b.dir > 0 ? b.sl >= b.entry : b.sl <= b.entry)
     {
      err = StringFormat("Box #%d: stop is on the wrong side of the entry - nothing to place.", b.id);
      return false;
     }
   if(b.tp > 0 && (b.dir > 0 ? b.tp <= b.entry : b.tp >= b.entry))
     {
      err = StringFormat("Box #%d: target is on the wrong side of the entry - nothing to place.", b.id);
      return false;
     }
   return true;
  }

// Open volume + pending volume in one direction on this symbol (for SYMBOL_VOLUME_LIMIT).
double DirVolume(const int dir)
  {
   double v = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(PositionGetTicket(i) == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      long t = PositionGetInteger(POSITION_TYPE);
      if((dir > 0 && t == POSITION_TYPE_BUY) || (dir < 0 && t == POSITION_TYPE_SELL))
         v += PositionGetDouble(POSITION_VOLUME);
     }
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(OrderGetTicket(i) == 0 || OrderGetString(ORDER_SYMBOL) != _Symbol)
         continue;
      long t = OrderGetInteger(ORDER_TYPE);
      bool buy  = t == ORDER_TYPE_BUY || t == ORDER_TYPE_BUY_LIMIT || t == ORDER_TYPE_BUY_STOP || t == ORDER_TYPE_BUY_STOP_LIMIT;
      bool sell = t == ORDER_TYPE_SELL || t == ORDER_TYPE_SELL_LIMIT || t == ORDER_TYPE_SELL_STOP || t == ORDER_TYPE_SELL_STOP_LIMIT;
      if((dir > 0 && buy) || (dir < 0 && sell))
         v += OrderGetDouble(ORDER_VOLUME_CURRENT);
     }
   return v;
  }

bool CheckVolume(const SBox &b, double &lots, int &ld, string &err)
  {
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double vmin = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double vlim = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_LIMIT);
   if(step <= 0)
     {
      err = "The symbol has no volume step - nothing to place.";
      return false;
     }
   ld = LotDigits(step);
   double k = b.lots / step;   // the box volume itself, before any rounding
   lots = NormalizeDouble(MathRound(k) * step, ld);
   if(MathAbs(k - MathRound(k)) > 1e-6 || MathAbs(lots - b.lots) > step * 1e-6)
     {
      err = StringFormat("Lot %s is not a multiple of the volume step %s - nothing to place.",
                         DoubleToString(b.lots, 8), DoubleToString(step, ld));
      return false;
     }
   if(lots < vmin - 1e-9 || (vmax > 0 && lots > vmax + 1e-9))
     {
      err = StringFormat("Lot %s is outside the symbol limits (%s - %s).", DoubleToString(lots, ld),
                         DoubleToString(vmin, ld), DoubleToString(vmax, ld));
      return false;
     }
   if(vlim > 0)
     {
      double used = DirVolume(b.dir);
      if(used + lots > vlim + 1e-9)
        {
         err = StringFormat("Volume limit of %s: max %s lot in one direction (positions + pending orders).\n\nAlready %s lot %s, this order %s lot - nothing to place.",
                            _Symbol, DoubleToString(vlim, ld), DoubleToString(used, ld),
                            b.dir > 0 ? "buy" : "sell", DoubleToString(lots, ld));
         return false;
        }
     }
   return true;
  }

//--- CTrade that can run the exact request through OrderCheck only ---
class CPPTrade : public CTrade
  {
public:
   bool                 m_dry;
   MqlTradeCheckResult  m_chk;
                     CPPTrade(void) : m_dry(false) { ZeroMemory(m_chk); }
   virtual bool      OrderSend(const MqlTradeRequest &request, MqlTradeResult &result)
     {
      if(!m_dry)
         return CTrade::OrderSend(request, result);
      ZeroMemory(m_chk);
      ResetLastError();
      bool ok = ::OrderCheck(request, m_chk);
      result.retcode = m_chk.retcode;
      result.comment = m_chk.comment;
      return ok;
     }
  };

void SetupTrade(CPPTrade &trade)
  {
   trade.SetDeviationInPoints(MathMax(InpDeviation, 0));
   trade.SetTypeFillingBySymbol(_Symbol);
  }

// The same request is used for the dry run (OrderCheck) and for sending.
bool Place(CPPTrade &trade, const SBox &b, const bool market, const ENUM_ORDER_TYPE pType,
           const double lots, const double price)
  {
   string comment = "PositionPlanner #" + IntegerToString(b.id);
   if(!market)
      return trade.OrderOpen(_Symbol, pType, lots, 0, b.entry, b.sl, b.tp, ORDER_TIME_GTC, 0, comment);
   return b.dir > 0 ? trade.Buy(lots, _Symbol, price, b.sl, b.tp, comment)
                    : trade.Sell(lots, _Symbol, price, b.sl, b.tp, comment);
  }

//--- everything that depends on the current price -------------------
struct SPlan
  {
   double          ref;     // price at which the order would fill now (Ask buy / Bid sell)
   ENUM_ORDER_TYPE pType;   // pending type
   string          pName;
   string          msg;     // confirmation text (log)
   // the same for the confirmation dialog ("" = not shown)
   string          what;    // e.g. SELL LIMIT 0.03 lot @ 1.09060
   string          sub;     // order kind + current price
   string          slPx, slMoney, slPct;
   string          tpPx, tpMoney, tpPct;
   string          rr, mrg, freeLbl, freeVal;
   string          notes;   // extra lines (market execution, netting)
   string          sendLbl; // e.g. Send SELL LIMIT
  };

// distance in whole points, >= stops level and > 0
bool FarEnough(const double dist, const long stopsPts)
  {
   long pts = (long)MathRound(dist / _Point);
   return dist > 0 && pts >= MathMax(stopsPts, 1);
  }

// Money lost at SL for `lots` opened at `open` (positive number), exact via OrderCalcProfit.
bool RiskAt(const int dir, const double lots, const double open, const double sl, double &risk)
  {
   risk = 0;
   if(sl <= 0)
      return false;
   double pr = 0;
   if(!OrderCalcProfit(dir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, lots, open, sl, pr))
      return false;
   risk = -pr;
   return risk > 0;   // SL on the wrong side of the open price -> no risk figure
  }

bool MakePlan(const SBox &b, const bool market, const double lots, const int ld, SPlan &pl, string &err)
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.bid <= 0 || tick.ask <= 0)
     {
      err = "No price for " + _Symbol + ".";
      return false;
     }
   int dir = b.dir;
   pl.ref = dir > 0 ? tick.ask : tick.bid;
   if(dir > 0)
      pl.pType = b.entry < pl.ref ? ORDER_TYPE_BUY_LIMIT : ORDER_TYPE_BUY_STOP;
   else
      pl.pType = b.entry > pl.ref ? ORDER_TYPE_SELL_LIMIT : ORDER_TYPE_SELL_STOP;
   pl.pName = StringSubstr(EnumToString(pl.pType), 11);   // ORDER_TYPE_BUY_LIMIT -> BUY_LIMIT
   StringReplace(pl.pName, "_", " ");
   string side = dir > 0 ? "BUY" : "SELL";

   //--- stops level: pending entry vs. price, SL / TP vs. entry (pending) or vs. Bid/Ask (market)
   long stopsPts = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   string lvl = stopsPts > 0 ? StringFormat(" (broker minimum %I64d points)", stopsPts) : "";
   if(!market)
     {
      if(!FarEnough(MathAbs(b.entry - pl.ref), stopsPts))
        {
         err = "Entry is too close to the current price for a pending order" + lvl + ".\n\nRun again and choose \"Market now\".";
         return false;
        }
      if(!FarEnough(dir * (b.entry - b.sl), stopsPts) || (b.tp > 0 && !FarEnough(dir * (b.tp - b.entry), stopsPts)))
        {
         err = "Stop or target is too close to the entry" + lvl + " - nothing to place.";
         return false;
        }
     }
   else
     {
      // buy position: SL / TP against Bid, sell position: against Ask
      double cp = dir > 0 ? tick.bid : tick.ask;
      // ... and the target must still be a profit from the real fill price (Ask buy / Bid sell)
      if(!FarEnough(dir * (cp - b.sl), stopsPts) || (b.tp > 0 && !FarEnough(dir * (b.tp - cp), stopsPts)) ||
         dir * (pl.ref - b.sl) <= 0 || (b.tp > 0 && dir * (b.tp - pl.ref) <= 0))
        {
         err = "Price is already at or beyond the box stop / target" + lvl + " - a market order is not possible.\n\nRun again and choose \"Pending\".";
         return false;
        }
     }

   //--- confirmation text; money at SL / TP exact (OrderCalcProfit) from the real open price
   string cur = AccountInfoString(ACCOUNT_CURRENCY);
   double bal = AccountInfoDouble(ACCOUNT_BALANCE);
   string what = market ? StringFormat("%s %s lot at market now (~%s)", side, DoubleToString(lots, ld), Px(pl.ref))
                        : StringFormat("%s %s lot @ %s", pl.pName, DoubleToString(lots, ld), Px(b.entry));
   string msg = StringFormat("Box #%d   %s %s\n\n", b.id, _Symbol, dir > 0 ? "LONG" : "SHORT");
   msg += what + "\n\n";
   double open = market ? pl.ref : b.entry;
   double mSL = 0, mTP = 0;
   bool   hasSL = RiskAt(dir, lots, open, b.sl, mSL);
   bool   hasTP = b.tp > 0 && OrderCalcProfit(dir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, lots, open, b.tp, mTP) && mTP > 0;
   // % of balance only when the balance is known (> 0) - otherwise left out, never 0 %
   string sTxt = Px(b.sl) + (hasSL ? StringFormat("     -%.2f %s", mSL, cur) + (bal > 0 ? StringFormat(" (%.2f%%)", mSL / bal * 100) : "") : "");
   string tTxt = b.tp <= 0 ? "none" : Px(b.tp) + (hasTP ? StringFormat("     +%.2f %s", mTP, cur) + (bal > 0 ? StringFormat(" (%.2f%%)", mTP / bal * 100) : "") : "");
   pl.what  = market ? StringFormat("%s %s lot @ market", side, DoubleToString(lots, ld))
                     : StringFormat("%s %s lot @ %s", pl.pName, DoubleToString(lots, ld), Px(b.entry));
   pl.sub   = market ? StringFormat("Market now · %s %s · max. change %d points", dir > 0 ? "Ask" : "Bid", Px(pl.ref), MathMax(InpDeviation, 0))
                     : StringFormat("Pending at box entry · current %s %s", dir > 0 ? "Ask" : "Bid", Px(pl.ref));
   pl.sendLbl = "Send " + (market ? side : pl.pName);
   pl.slPx    = Px(b.sl);
   pl.slMoney = hasSL ? StringFormat("−%.2f %s", mSL, cur) : "";
   pl.slPct   = hasSL && bal > 0 ? StringFormat("%.2f %%", mSL / bal * 100) : "";
   pl.tpPx    = b.tp <= 0 ? "none" : Px(b.tp);
   pl.tpMoney = hasTP ? StringFormat("+%.2f %s", mTP, cur) : "";
   pl.tpPct   = hasTP && bal > 0 ? StringFormat("%.2f %%", mTP / bal * 100) : "";
   pl.rr      = hasSL && hasTP ? StringFormat("%.2f", mTP / mSL) : "";
   pl.mrg = pl.freeLbl = pl.freeVal = pl.notes = "";
   msg += "Stop      " + sTxt + "\n";
   msg += "Target   " + tTxt + "\n";
   if(hasSL && hasTP)
      msg += StringFormat("R:R        %.2f\n", mTP / mSL);

   //--- dry run of the exact request on the trade server rules (OrderCheck)
   CPPTrade dry;
   SetupTrade(dry);
   dry.m_dry = true;
   if(!Place(dry, b, market, pl.pType, lots, pl.ref))
     {
      uint rc = dry.ResultRetcode();
      err = StringFormat("The order would be rejected: %u - %s", rc,
                         dry.ResultComment() != "" ? dry.ResultComment() : dry.ResultRetcodeDescription());
      return false;
     }

   // Margin of THIS order alone (OrderCalcMargin ignores other positions / orders - scripts may
   // call it, indicators may not). Market: free margin after the order from OrderCheck, which
   // includes the account's existing positions. Not shown if it cannot be calculated.
   double mrg = 0;
   if(OrderCalcMargin(dir > 0 ? ORDER_TYPE_BUY : ORDER_TYPE_SELL, _Symbol, lots, open, mrg) && mrg > 0)
     {
      msg += StringFormat("Margin of this order   %.2f %s\n", mrg, cur);
      pl.mrg = StringFormat("%.2f %s", mrg, cur);
     }
   double free = market ? dry.m_chk.margin_free : AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   pl.freeLbl = market ? "Free margin after" : "Free margin now";
   pl.freeVal = StringFormat("%.2f %s", free, cur);
   msg += StringFormat("%s   %.2f %s\n", pl.freeLbl, free, cur);
   if(market && SymbolInfoInteger(_Symbol, SYMBOL_TRADE_EXEMODE) == SYMBOL_TRADE_EXECUTION_MARKET)
     {
      string n = "Market execution: the broker fills at its current price - the fill may differ from ~" + Px(pl.ref) +
                 "\n(the max price change is checked only until sending).";
      msg += "\n" + n + "\n";
      pl.notes += "Market execution: the broker fills at its current price,\nthe fill may differ from ~" + Px(pl.ref) +
                  " (max. change is checked until sending).\n";
     }
   if(!market && AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
     {
      msg += "\nNetting account: if " + _Symbol + " has an open position when this order fills,\nthe order is merged into it.\n";
      pl.notes += "Netting account: if " + _Symbol + " has an open position when\nthis order fills, the order is merged into it.\n";
     }
   pl.msg = msg;
   return true;
  }

// Netting account: a new order is merged into the existing position of the symbol (the box SL / TP
// would then apply to the whole position) -> refused, so the confirmed risk is the real risk.
bool CheckNetting(string &err)
  {
   ENUM_ACCOUNT_MARGIN_MODE mm = (ENUM_ACCOUNT_MARGIN_MODE)AccountInfoInteger(ACCOUNT_MARGIN_MODE);
   if(mm == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING)
      return true;
   if(PositionSelect(_Symbol))
     {
      err = StringFormat("Netting account: %s already has an open position (%s lot).\n\nA new order would be merged into it and the box Stop / Target would apply to the whole position - nothing to place.",
                         _Symbol, DoubleToString(PositionGetDouble(POSITION_VOLUME), 2));
      return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
//| Confirmation dialog drawn on the chart (instead of a MessageBox)  |
//| Scripts get no chart events: the two buttons are OBJ_BUTTONs whose |
//| state is polled. While the dialog exists the PositionPlanner      |
//| indicator ignores mouse clicks (it checks for DLG_OBJ).           |
//+------------------------------------------------------------------+
#define DLG_OBJ     "PPO_DLG"
#define DLG_SEND    "PPO_DLG_SEND"
#define DLG_CANCEL  "PPO_DLG_CANCEL"
#define DLG_RES     "::PPO_DLG"
#define DLG_MOUSE   "PPO_DLG_MOUSE"  // "x|y" of the mouse, written by the indicator (hover)
#define DLG_HB      "PPO_DLG_HB"   // heartbeat: GetTickCount64() while the script waits for a click
#define DLG_W       360
#define DLG_PAD     14
#define DLG_ROW     26
#define DLG_BTN_H   34
#define DLG_TIMEOUT 60          // s without a click = Cancel
#define DLG_FONT    "Segoe UI"
#define COL_LONG    C'38,166,154'
#define COL_SHORT   C'239,83,80'
#define COL_NOTE    C'230,160,40'
#define CAP_OBJ     "PPO_CAP"   // heartbeat of an indicator that protects the dialog (1.22+)

struct SDlgSkin
  {
   color bg, bd, fg, dim, row, btn, btnFg;
  };

void DlgSkin(SDlgSkin &k)
  {
   color cb = (color)ChartGetInteger(0, CHART_COLOR_BACKGROUND);
   double lum = 0.299 * (cb & 0xFF) + 0.587 * ((cb >> 8) & 0xFF) + 0.114 * ((cb >> 16) & 0xFF);
   if(lum < 128)   // dark chart
     {
      k.bg = C'28,32,38';   k.bd = C'50,57,67';    k.fg = C'230,233,237';
      k.dim = C'141,151,163'; k.row = C'35,40,48'; k.btn = C'43,49,58'; k.btnFg = C'215,220,226';
     }
   else
     {
      k.bg = C'255,255,255'; k.bd = C'200,206,214'; k.fg = C'29,34,41';
      k.dim = C'107,116,128'; k.row = C'244,246,248'; k.btn = C'232,236,240'; k.btnFg = C'43,49,58';
     }
  }

// src over dst (both ARGB, not premultiplied)
void PxBlend(uint &dst, const color c, const double a)
  {
   if(a <= 0)
      return;
   double da = ((dst >> 24) & 0xFF) / 255.0;
   double oa = a + da * (1 - a);
   if(oa <= 0)
      return;
   double r = ((c & 0xFF) * a + ((dst >> 16) & 0xFF) * da * (1 - a)) / oa;
   double g = (((c >> 8) & 0xFF) * a + ((dst >> 8) & 0xFF) * da * (1 - a)) / oa;
   double b = (((c >> 16) & 0xFF) * a + (dst & 0xFF) * da * (1 - a)) / oa;
   dst = ((uint)MathRound(oa * 255) << 24) | ((uint)MathRound(r) << 16) | ((uint)MathRound(g) << 8) | (uint)MathRound(b);
  }

// Anti-aliased rounded rectangle [x0,x1) x [y0,y1). top / bottom: round those corners.
void FillRound(uint &d[], const int w, const int h, const int x0, const int y0, const int x1, const int y1,
               const int r, const color c, const double a, const bool top = true, const bool bottom = true)
  {
   for(int y = MathMax(y0, 0); y < MathMin(y1, h); y++)
      for(int x = MathMax(x0, 0); x < MathMin(x1, w); x++)
        {
         double cov = 1;
         double px = x + 0.5, py = y + 0.5, cx = -1, cy = -1;
         if(px < x0 + r)
            cx = x0 + r;
         else
            if(px > x1 - r)
               cx = x1 - r;
         if(top && py < y0 + r)
            cy = y0 + r;
         else
            if(bottom && py > y1 - r)
               cy = y1 - r;
         if(cx >= 0 && cy >= 0)
           {
            double dist = MathSqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
            cov = MathMax(0.0, MathMin(1.0, r - dist + 0.5));
           }
         if(cov > 0)
            PxBlend(d[y * w + x], c, a * cov);
        }
  }

bool g_drawOk = true;   // false after a failed text call -> the dialog is not used

void DText(uint &d[], const int w, const int h, const string t, const int x, const int y, const uint anchor,
           const color c, const int pt10, const int weight = FW_NORMAL)
  {
   if(t == "")
      return;
   if(!TextSetFont(DLG_FONT, -pt10, weight) ||
      !TextOut(t, x, y, anchor, d, w, h, ColorToARGB(c, 255), COLOR_FORMAT_ARGB_NORMALIZE))
      g_drawOk = false;
  }

int SplitLines(const string s, string &out[])
  {
   ArrayResize(out, 0);
   if(s == "")
      return 0;
   string t = s;
   while(StringLen(t) > 0 && StringGetCharacter(t, StringLen(t) - 1) == '\n')
      t = StringSubstr(t, 0, StringLen(t) - 1);
   return StringSplit(t, '\n', out);
  }

// Text width in px (font as DText draws it).
int TW(const string t, const int pt10, const int weight = FW_NORMAL)
  {
   if(t == "")
      return 0;
   uint w = 0, h = 0;
   if(!TextSetFont(DLG_FONT, -pt10, weight) || !TextGetSize(t, w, h) || w == 0)
      g_drawOk = false;
   return (int)w;
  }

// Draws the dialog bitmap. Width follows the longest text, heights follow the font size
// (Windows display scaling). Returns false when it cannot be drawn - then nothing may be sent.
// create: also creates the object + buttons.
bool DrawDialog(const SBox &b, const SPlan &pl, const string note, const int secLeft, const bool create)
  {
   SDlgSkin k;
   DlgSkin(k);
   g_drawOk = true;
   color dc = b.dir > 0 ? COL_LONG : COL_SHORT;
   string nl[], ol[];
   int nn = SplitLines(note, nl), no = SplitLines(pl.notes, ol);

   // scale: height of 9 pt text vs. 100 % display scaling (~15 px)
   uint tw0 = 0, th0 = 0;
   if(!TextSetFont(DLG_FONT, -90, FW_NORMAL) || !TextGetSize("Ag", tw0, th0) || th0 == 0)
      return false;
   double f = MathMax(1.0, th0 / 15.0);
   int pad = (int)MathRound(DLG_PAD * f), row = (int)MathRound(DLG_ROW * f), head = (int)MathRound(40 * f);
   int gap = (int)MathRound(18 * f), btnH = (int)MathRound(DLG_BTN_H * f);

   // table rows: label | price | money | %
   string lab[5], v1[5], v2[5], v3[5];
   color  c2[5];
   bool   use[5];
   for(int i = 0; i < 5; i++)
     {
      lab[i] = v1[i] = v2[i] = v3[i] = "";
      c2[i] = k.fg;
      use[i] = true;
     }
   lab[0] = "Stop";   v1[0] = pl.slPx; v2[0] = pl.slMoney; v3[0] = pl.slPct; c2[0] = COL_SHORT;
   lab[1] = "Target"; v1[1] = pl.tpPx; v2[1] = pl.tpMoney; v3[1] = pl.tpPct; c2[1] = COL_LONG;
   lab[2] = "R:R";    v1[2] = pl.rr;      use[2] = pl.rr != "";
   lab[3] = "Margin"; v2[3] = pl.mrg;     use[3] = pl.mrg != "";
   lab[4] = pl.freeLbl; v2[4] = pl.freeVal; use[4] = pl.freeVal != "";
   int wL = 0, wP = 0, wM = 0, wC = 0, rows = 0;
   for(int i = 0; i < 5; i++)
     {
      if(!use[i])
         continue;
      rows++;
      wL = MathMax(wL, TW(lab[i], 90));
      wP = MathMax(wP, TW(v1[i], 90));
      wM = MathMax(wM, TW(v2[i], 90, FW_SEMIBOLD));
      wC = MathMax(wC, TW(v3[i], 90, FW_SEMIBOLD));
     }
   int in = (int)MathRound(8 * f);
   int xL = pad + in, xP = xL + wL + gap + wP, xM = xP + gap + wM, xC = xM + (wC > 0 ? gap + wC : 0);
   string meta = StringFormat("Box #%d · %s · %s", b.id, _Symbol, StringSubstr(EnumToString((ENUM_TIMEFRAMES)_Period), 7));
   string dirT = b.dir > 0 ? "LONG" : "SHORT";
   int W = (int)MathRound(DLG_W * f);
   W = MathMax(W, xC + in + pad);
   W = MathMax(W, 3 * pad + TW(dirT, 110, FW_BOLD) + TW(meta, 85));
   W = MathMax(W, 2 * pad + TW(pl.what, 125, FW_SEMIBOLD));
   W = MathMax(W, 2 * pad + TW(pl.sub, 85));
   for(int i = 0; i < nn; i++)
      W = MathMax(W, 2 * pad + TW(nl[i], 90, FW_BOLD));
   for(int i = 0; i < no; i++)
      W = MathMax(W, 2 * pad + TW(ol[i], 85));
   // right-align the columns to the table edge when the dialog is wider than the table
   int shift = (W - pad - in) - xC;
   if(shift > 0)
     {
      xP += shift / 3;
      xM += shift * 2 / 3;
      xC += shift;
      if(wC == 0)
         xM = xC;
     }

   int lnN = (int)MathRound(17 * f), lnO = (int)MathRound(16 * f);
   int H = head + (nn > 0 ? (int)MathRound(10 * f) + nn * lnN : 0) + (int)MathRound(12 * f) + (int)MathRound(24 * f)
           + (int)MathRound(18 * f) + (int)MathRound(10 * f) + rows * row + (no > 0 ? (int)MathRound(8 * f) + no * lnO : 0)
           + (int)MathRound(14 * f);
   int btnY = H;
   H += btnH + (int)MathRound(30 * f);

   uint d[];
   if(ArrayResize(d, W * H) != W * H)
      return false;
   ArrayInitialize(d, 0);
   int rad = (int)MathRound(8 * f);
   FillRound(d, W, H, 0, 0, W, H, rad, k.bd, 1.0);
   FillRound(d, W, H, 1, 1, W - 1, H - 1, rad - 1, k.bg, 1.0);
   FillRound(d, W, H, 1, 1, W - 1, head, rad - 1, dc, 1.0, true, false);   // header
   DText(d, W, H, dirT, pad, head / 2, TA_LEFT | TA_VCENTER, clrWhite, 110, FW_BOLD);
   DText(d, W, H, meta, W - pad, head / 2, TA_RIGHT | TA_VCENTER, clrWhite, 85);
   int y = head;
   if(nn > 0)
     {
      y += (int)MathRound(10 * f);
      for(int i = 0; i < nn; i++, y += lnN)
         DText(d, W, H, nl[i], pad, y + lnN / 2, TA_LEFT | TA_VCENTER, COL_NOTE, 90, FW_BOLD);
     }
   y += (int)MathRound(12 * f);
   DText(d, W, H, pl.what, pad, y + (int)MathRound(12 * f), TA_LEFT | TA_VCENTER, k.fg, 125, FW_SEMIBOLD);
   y += (int)MathRound(24 * f);
   DText(d, W, H, pl.sub, pad, y + (int)MathRound(9 * f), TA_LEFT | TA_VCENTER, k.dim, 85);
   y += (int)MathRound(18 * f) + (int)MathRound(10 * f);
   int r = 0;
   for(int i = 0; i < 5; i++)
     {
      if(!use[i])
         continue;
      if(r % 2 == 0)
         FillRound(d, W, H, pad, y, W - pad, y + row, (int)MathRound(3 * f), k.row, 1.0);
      int cy = y + row / 2;
      DText(d, W, H, lab[i], xL, cy, TA_LEFT | TA_VCENTER, k.dim, 90);
      DText(d, W, H, v1[i], xP, cy, TA_RIGHT | TA_VCENTER, k.fg, 90);
      DText(d, W, H, v2[i], xM, cy, TA_RIGHT | TA_VCENTER, c2[i], 90, i < 2 ? FW_SEMIBOLD : FW_NORMAL);
      DText(d, W, H, v3[i], xC, cy, TA_RIGHT | TA_VCENTER, c2[i], 90, FW_SEMIBOLD);
      y += row;
      r++;
     }
   if(no > 0)
     {
      y += (int)MathRound(8 * f);
      for(int i = 0; i < no; i++, y += lnO)
         DText(d, W, H, ol[i], pad, y + lnO / 2, TA_LEFT | TA_VCENTER, k.dim, 85);
     }
   DText(d, W, H, StringFormat("Closes in %d s without sending (Esc = Cancel)", secLeft), W / 2,
         btnY + btnH + (int)MathRound(15 * f), TA_CENTER | TA_VCENTER, k.dim, 80);
   if(!g_drawOk || !ResourceCreate(DLG_RES, d, W, H, 0, 0, W, COLOR_FORMAT_ARGB_NORMALIZE))
      return false;
   if(!create)
      return true;

   long cw = ChartGetInteger(0, CHART_WIDTH_IN_PIXELS), ch = ChartGetInteger(0, CHART_HEIGHT_IN_PIXELS, 0);
   if(cw < W || ch < H)
     {
      Print(TITLE, ": the chart is too small for the confirmation dialog");
      return false;
     }
   int x0 = (int)((cw - W) / 2), y0 = (int)MathMax(0, (ch - H) / 2);
   if(!ObjectCreate(0, DLG_OBJ, OBJ_BITMAP_LABEL, 0, 0, 0))
      return false;
   ObjectSetInteger(0, DLG_OBJ, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, DLG_OBJ, OBJPROP_XDISTANCE, x0);
   ObjectSetInteger(0, DLG_OBJ, OBJPROP_YDISTANCE, y0);
   if(!ObjectSetString(0, DLG_OBJ, OBJPROP_BMPFILE, 0, DLG_RES) || !ObjectSetString(0, DLG_OBJ, OBJPROP_BMPFILE, 1, DLG_RES))
      return false;
   ObjectSetInteger(0, DLG_OBJ, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, DLG_OBJ, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, DLG_OBJ, OBJPROP_ZORDER, 200);
   ObjectSetString(0, DLG_OBJ, OBJPROP_TOOLTIP, "\n");
   int bgap = (int)MathRound(10 * f);
   int bw = (W - 2 * pad - bgap) / 2;
   return DlgButton(DLG_CANCEL, "Cancel", x0 + pad, y0 + btnY, bw, btnH, k.btn, k.btnFg, k.bd) &&
          DlgButton(DLG_SEND, pl.sendLbl, x0 + pad + bw + bgap, y0 + btnY, bw, btnH, dc, clrWhite, dc);
  }

bool DlgButton(const string n, const string text, const int x, const int y, const int w, const int h,
               const color bg, const color fg, const color bd)
  {
   if(!ObjectCreate(0, n, OBJ_BUTTON, 0, 0, 0))
      return false;
   ObjectSetInteger(0, n, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, n, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, n, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, n, OBJPROP_XSIZE, w);
   ObjectSetInteger(0, n, OBJPROP_YSIZE, h);
   ObjectSetString(0, n, OBJPROP_TEXT, text);
   ObjectSetString(0, n, OBJPROP_FONT, "Segoe UI Semibold");
   ObjectSetInteger(0, n, OBJPROP_FONTSIZE, 10);
   ObjectSetInteger(0, n, OBJPROP_COLOR, fg);
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, bg);
   ObjectSetInteger(0, n, OBJPROP_BORDER_COLOR, bd);
   ObjectSetInteger(0, n, OBJPROP_STATE, false);
   ObjectSetInteger(0, n, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, n, OBJPROP_HIDDEN, true);
   ObjectSetInteger(0, n, OBJPROP_ZORDER, 201);
   ObjectSetString(0, n, OBJPROP_TOOLTIP, "\n");
   return ObjectGetInteger(0, n, OBJPROP_STATE) == 0;   // must start released
  }

void DlgBeat()
  {
   if(ObjectFind(0, DLG_HB) < 0)
     {
      ObjectCreate(0, DLG_HB, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, DLG_HB, OBJPROP_XDISTANCE, -1000);   // off screen
      ObjectSetInteger(0, DLG_HB, OBJPROP_YDISTANCE, -1000);
      ObjectSetInteger(0, DLG_HB, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, DLG_HB, OBJPROP_HIDDEN, true);
      ObjectSetInteger(0, DLG_HB, OBJPROP_TIMEFRAMES, OBJ_NO_PERIODS);
     }
   ObjectSetString(0, DLG_HB, OBJPROP_TEXT, IntegerToString((long)GetTickCount64()));
  }

// c mixed toward white (t > 0) or black (t < 0)
color Mix(const color c, const double t)
  {
   double tgt = t > 0 ? 255 : 0, a = MathAbs(t);
   int r = (int)MathRound((c & 0xFF) + (tgt - (c & 0xFF)) * a);
   int g = (int)MathRound(((c >> 8) & 0xFF) + (tgt - ((c >> 8) & 0xFF)) * a);
   int b = (int)MathRound(((c >> 16) & 0xFF) + (tgt - ((c >> 16) & 0xFF)) * a);
   return (color)(r | (g << 8) | (b << 16));
  }

bool OverObj(const string n, const int x, const int y)
  {
   int ox = (int)ObjectGetInteger(0, n, OBJPROP_XDISTANCE), oy = (int)ObjectGetInteger(0, n, OBJPROP_YDISTANCE);
   return x >= ox && x < ox + ObjectGetInteger(0, n, OBJPROP_XSIZE) && y >= oy && y < oy + ObjectGetInteger(0, n, OBJPROP_YSIZE);
  }

void SetBtnColor(const string n, const color c)
  {
   ObjectSetInteger(0, n, OBJPROP_BGCOLOR, c);
   ObjectSetInteger(0, n, OBJPROP_BORDER_COLOR, c);
  }

void DlgRemove()
  {
   ObjectDelete(0, DLG_HB);
   ObjectDelete(0, DLG_MOUSE);
   ObjectDelete(0, DLG_SEND);
   ObjectDelete(0, DLG_CANCEL);
   ObjectDelete(0, DLG_OBJ);
   ResourceFree(DLG_RES);
   ChartRedraw();
  }

// The old modal confirmation: an indicator without dialog protection (older version) or a dialog
// that cannot be drawn.
bool ConfirmBox(const SPlan &pl, const string note)
  {
   return MessageBox((note != "" ? note + "\n\n" : "") + pl.msg + "\nSend this order?", TITLE,
                     MB_YESNO | MB_ICONQUESTION | MB_DEFBUTTON2) == IDYES;
  }

// true = Send clicked; Cancel, Esc, timeout, script stopped or dialog removed = false
bool ConfirmOrder(const SBox &b, const SPlan &pl, const string note)
  {
   long cap = StringToInteger(ObjectGetString(0, CAP_OBJ, OBJPROP_TEXT));
   long age = (long)GetTickCount64() - cap;
   if(ObjectFind(0, CAP_OBJ) < 0 || cap <= 0 || age < 0 || age > 3000)
     {
      Print(TITLE, ": running PositionPlanner indicator 1.22+ not found - classic confirmation");
      return ConfirmBox(pl, note);
     }
   DlgRemove();
   DlgBeat();   // before the dialog object, so the indicator never sees a dialog without a beat
   if(!DrawDialog(b, pl, note, DLG_TIMEOUT, true))
     {
      DlgRemove();
      Print(TITLE, ": the dialog could not be drawn - classic confirmation");
      return ConfirmBox(pl, note);
     }
   ChartRedraw();
   uint start = GetTickCount();
   int  shown = DLG_TIMEOUT;
   bool send  = false;
   // hover: the indicator writes the mouse position (scripts get no mouse events)
   SDlgSkin k;
   DlgSkin(k);
   bool  dark  = k.bg == C'28,32,38';
   color cSend = b.dir > 0 ? COL_LONG : COL_SHORT;
   color cCanc = k.btn;
   int   hover = -1;   // 0 none, 1 cancel, 2 send
   ObjectSetString(0, DLG_MOUSE, OBJPROP_TEXT, "");
   while(!IsStopped())
     {
      if(ObjectFind(0, DLG_SEND) < 0 || ObjectFind(0, DLG_CANCEL) < 0 || ObjectFind(0, DLG_OBJ) < 0)
         break;                                   // removed by the user
      DlgBeat();
      // Cancel / Esc and the timeout win over Send when both happened in one polling interval
      if(ObjectGetInteger(0, DLG_CANCEL, OBJPROP_STATE))
         break;
      int left = DLG_TIMEOUT - (int)((GetTickCount() - start) / 1000);
      if(left <= 0)
        {
         Print(TITLE, ": no answer in ", DLG_TIMEOUT, " s - cancelled");
         break;
        }
      if(ObjectGetInteger(0, DLG_SEND, OBJPROP_STATE))
        {
         send = !IsStopped();
         break;
        }
      string mp[];
      int h = 0;
      if(StringSplit(ObjectGetString(0, DLG_MOUSE, OBJPROP_TEXT), '|', mp) == 2)
        {
         int mx = (int)StringToInteger(mp[0]), my = (int)StringToInteger(mp[1]);
         h = OverObj(DLG_SEND, mx, my) ? 2 : OverObj(DLG_CANCEL, mx, my) ? 1 : 0;
        }
      if(h != hover)
        {
         hover = h;
         SetBtnColor(DLG_SEND,   h == 2 ? Mix(cSend, dark ? 0.18 : -0.12) : cSend);
         SetBtnColor(DLG_CANCEL, h == 1 ? Mix(cCanc, dark ? 0.12 : -0.08) : cCanc);
         ObjectSetInteger(0, DLG_CANCEL, OBJPROP_BORDER_COLOR, h == 1 ? Mix(cCanc, dark ? 0.12 : -0.08) : k.bd);
         ChartRedraw();
        }
      if(left != shown)
        {
         shown = left;
         if(!DrawDialog(b, pl, note, left, false))
           {
            Print(TITLE, ": the dialog could not be redrawn - cancelled");
            break;
           }
         ChartRedraw();
        }
      Sleep(50);
     }
   DlgRemove();
   return send;
  }

void OnStart()
  {
   string err;
   SBox   b;
   if(!ReadBox(b, err) || !CheckBox(b, err))
     {
      Info(err, MB_ICONWARNING);
      return;
     }
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
     {
      Info("Trading is not allowed.\n\nTurn on \"Algo Trading\" in the toolbar (and allow it for scripts).", MB_ICONWARNING);
      return;
     }

   bool   market = (InpOrder == PP_MARKET);
   double lots   = 0;
   int    ld     = 2;
   SPlan  pl;
   string note   = "";
   bool   go     = false;
   for(int attempt = 0; attempt < MAX_CONFIRM && !go; attempt++)
     {
      if(!CheckNetting(err) || !CheckVolume(b, lots, ld, err) || !MakePlan(b, market, lots, ld, pl, err))
        {
         Info(err, MB_ICONWARNING);
         return;
        }
      Print(TITLE, ": confirm\n", note, pl.msg);
      if(!ConfirmOrder(b, pl, note))
        {
         Print(TITLE, ": cancelled");
         return;
        }

      //--- the dialog may have been open for a while: box and price again
      SBox b2;
      if(!ReadBox(b2, err) || !CheckBox(b2, err))
        {
         Info("The box changed while the confirmation was open - nothing sent.\n\n" + err, MB_ICONWARNING);
         return;
        }
      if(!SameBox(b, b2))
        {
         b    = b2;
         note = "The box changed - values updated, please check again.";
         continue;
        }
      SPlan pl2;
      if(!CheckNetting(err) || !CheckVolume(b, lots, ld, err) || !MakePlan(b, market, lots, ld, pl2, err))
        {
         Info("Nothing sent - the price changed:\n\n" + err, MB_ICONWARNING);
         return;
        }
      if(market ? MathAbs(pl2.ref - pl.ref) > MathMax(InpDeviation, 0) * _Point + _Point * 0.5
                : pl2.pType != pl.pType)
        {
         note = market ? StringFormat("The price moved from %s to %s -\nvalues updated, please check again.", Px(pl.ref), Px(pl2.ref))
                       : StringFormat("The price crossed the entry - the order is\nnow %s, please check again.", pl2.pName);
         continue;
        }
      // pl (confirmed price) stays: the request price is the confirmed one, so the
      // deviation (instant / request execution) is measured from what was confirmed
      go = true;
     }
   if(!go)
     {
      Info("The price keeps changing - nothing sent. Run the script again.", MB_ICONWARNING);
      return;
     }

   CPPTrade trade;
   SetupTrade(trade);
   bool ok = Place(trade, b, market, pl.pType, lots, pl.ref);
   uint rc = trade.ResultRetcode();
   string sl = Px(b.sl), tp = b.tp > 0 ? Px(b.tp) : "none";
   if(ok && (rc == TRADE_RETCODE_DONE || rc == TRADE_RETCODE_PLACED || rc == TRADE_RETCODE_DONE_PARTIAL))
     {
      if(market)
        {
         double vol = trade.ResultVolume();
         string part = rc == TRADE_RETCODE_DONE_PARTIAL
                       ? StringFormat("\n\nPARTIAL FILL: %s of %s lot.", DoubleToString(vol, ld), DoubleToString(lots, ld)) : "";
         Info(StringFormat("%s market sent.\n\nOrder #%I64u   %s lot @ %s   SL %s   TP %s%s",
                           b.dir > 0 ? "BUY" : "SELL", trade.ResultOrder(), DoubleToString(vol > 0 ? vol : lots, ld),
                           trade.ResultPrice() > 0 ? Px(trade.ResultPrice()) : "-", sl, tp, part));
        }
      else
         Info(StringFormat("%s placed.\n\nOrder #%I64u   %s lot @ %s   SL %s   TP %s",
                           pl.pName, trade.ResultOrder(), DoubleToString(lots, ld), Px(b.entry), sl, tp));
     }
   else
      Info(StringFormat("Order failed: %u - %s", rc, trade.ResultRetcodeDescription()), MB_ICONERROR);
  }
//+------------------------------------------------------------------+
