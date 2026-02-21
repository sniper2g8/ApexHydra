//+------------------------------------------------------------------+
//|  ApexHydra v8.1 — Multi-Pair Scanner + Supabase Integration      |
//|  9 pairs | M15 | Confidence >= 75 | Posts to Supabase REST API   |
//|  Regime detection built-in (no local server needed)              |
//+------------------------------------------------------------------+
#property copyright "ApexHydra"
#property version   "8.10"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <WinInet.mqh>

//--- Inputs
input group "=== PAIRS ==="
input string   InpPairs          = "EURUSD,GBPUSD,USDJPY,USDCAD,USDCHF,AUDUSD,NZDUSD,EURJPY,GBPJPY";
input int      InpMinConfidence  = 75;

input group "=== ENTRY FILTERS ==="
input int      InpBB_Period      = 20;
input double   InpBB_Dev         = 2.0;
input int      InpStoch_K        = 5;
input int      InpStoch_D        = 3;
input int      InpStoch_Slw      = 3;
input double   InpStoch_OS       = 28.0;
input double   InpStoch_OB       = 72.0;
input int      InpEMA_Fast       = 21;
input int      InpEMA_Slow       = 50;
input int      InpEMA_H4         = 100;
input int      InpATR_Period     = 14;

input group "=== RISK ==="
input double   InpRiskPct        = 1.0;
input double   InpSL_Multi       = 1.5;       // Fallback SL (regime overrides)
input double   InpTP_Multi       = 2.8;       // Fallback TP (regime overrides)
input double   InpPartialPct     = 50.0;
input double   InpPartialR       = 0.5;
input double   InpMaxDailyLossPct= 3.5;
input double   InpMaxTotalDDPct  = 7.5;
input int      InpMaxOpenTrades  = 5;
input int      InpMaxSpreadPts   = 20;
input int      InpMaxConsecLoss  = 4;

input group "=== SESSION (GMT) ==="
input int      InpSessionStart   = 6;
input int      InpSessionEnd     = 20;

input group "=== SUPABASE ==="
input string   InpSupabaseURL    = "https://YOUR_PROJECT_REF.supabase.co"; // Your Supabase project URL
input string   InpSupabaseKey    = "YOUR_ANON_KEY";                         // Supabase anon key

input group "=== MAGIC ==="
input long     InpMagic          = 80001;

//--- States
enum ESTATE { STATE_STOPPED, STATE_RUNNING, STATE_HARDSTOP };

//--- Confidence struct
struct SConfidence {
   int bb, stoch, trend, regime, total, direction;
};

//--- Per-pair state
struct SPairState {
   string   symbol;
   int      h_bb, h_stoch, h_ema_fast, h_ema_slow, h_ema_h4, h_atr;
   bool     handles_ok;
   datetime last_bar;
   SConfidence conf;
   // ATR rolling window for regime detection (last 100 readings)
   double   atr_history[100];
   int      atr_idx;
   int      atr_count;
};

//--- Globals
SPairState  g_pairs[];
int         g_pair_count  = 0;
ESTATE      g_state       = STATE_STOPPED;
double      g_Capital     = 0;
double      g_SessProfit  = 0;
int         g_ConsecLoss  = 0;
datetime    g_DayStart    = 0;

// Current regime (recalculated each bar from ATR history)
double      g_SL_Multi    = 1.5;
double      g_TP_Multi    = 2.8;
int         g_RegimeScore = 15;
string      g_RegimeName  = "WARMING_UP";

CTrade      g_trade;

// Dashboard
string  PFX = "AHv8_";
int     DX=10, DY=20, RH=18, DW=530;

//+------------------------------------------------------------------+
//| ATR regime detection (built-in, no server needed)                |
//+------------------------------------------------------------------+
struct SRegime { double sl_multi; double tp_multi; int score; string name; };

SRegime CalcRegime(double atr_history[], int count)
{
   SRegime r;
   r.sl_multi = InpSL_Multi; r.tp_multi = InpTP_Multi;
   r.score = 15; r.name = "WARMING_UP";

   if(count < 10) return r;   // not enough history yet

   // Copy valid values and sort
   int n = MathMin(count, 100);
   double sorted[];
   ArrayResize(sorted, n);
   for(int i = 0; i < n; i++) sorted[i] = atr_history[i];
   ArraySort(sorted);

   double p75 = sorted[(int)(n * 0.75)];
   double p30 = sorted[(int)(n * 0.30)];
   double median = sorted[n / 2];

   // Current ATR = most recent reading
   double cur = atr_history[(count - 1) % 100];

   // Session bonus: London/NY overlap 12-16 UTC
   MqlDateTime dt; TimeGMT(dt);
   bool overlap = (dt.hour >= 12 && dt.hour <= 16);

   if(cur >= p75) {
      r.name     = "HIGH_VOL";
      r.sl_multi = 1.2;
      r.tp_multi = 2.0;
      r.score    = 8;
   } else if(cur <= p30) {
      r.name     = "RANGE";
      r.sl_multi = 1.8;
      r.tp_multi = 2.2;
      r.score    = 10;
   } else {
      r.name     = "NORMAL";
      r.sl_multi = 1.5;
      r.tp_multi = 2.8;
      r.score    = overlap ? 20 : 15;
   }
   return r;
}

//+------------------------------------------------------------------+
//| Supabase REST helpers                                             |
//+------------------------------------------------------------------+
bool SupabaseInsert(string table, string json_body)
{
   if(StringFind(InpSupabaseURL, "YOUR_PROJECT") >= 0) return false;  // not configured

   string url = InpSupabaseURL + "/rest/v1/" + table;
   string headers_in =
      "Content-Type: application/json\r\n"
      "apikey: " + InpSupabaseKey + "\r\n"
      "Authorization: Bearer " + InpSupabaseKey + "\r\n"
      "Prefer: return=minimal\r\n";

   uchar post[], res[];
   string headers_out;
   StringToCharArray(json_body, post, 0, StringLen(json_body));
   int rc = WebRequest("POST", url, headers_in, 3000, post, res, headers_out);
   return (rc == 200 || rc == 201);
}

//+------------------------------------------------------------------+
//| Log closed trade to Supabase                                      |
//+------------------------------------------------------------------+
void LogTrade(string sym, string dir, double profit, double lot,
              int confidence, string regime, double sl_m, double tp_m,
              datetime open_t, datetime close_t)
{
   string body = StringFormat(
      "{\"symbol\":\"%s\",\"direction\":\"%s\",\"profit\":%.2f,"
      "\"lot_size\":%.2f,\"confidence\":%d,\"regime\":\"%s\","
      "\"sl_multi\":%.2f,\"tp_multi\":%.2f,"
      "\"open_time\":%d,\"close_time\":%d}",
      sym, dir, profit, lot, confidence, regime, sl_m, tp_m,
      (int)open_t, (int)close_t);

   if(!SupabaseInsert("trades", body))
      Print("ApexHydra: Supabase trade log failed for ", sym);
}

//+------------------------------------------------------------------+
//| Send heartbeat to Supabase                                        |
//+------------------------------------------------------------------+
void SendHeartbeat()
{
   string state_str = (g_state==STATE_RUNNING)?"RUNNING":
                      (g_state==STATE_HARDSTOP)?"HARDSTOP":"STOPPED";
   double eq = GetCapitalEquity();
   string body = StringFormat(
      "{\"equity\":%.2f,\"capital\":%.2f,\"open_trades\":%d,"
      "\"session_profit\":%.2f,\"consec_loss\":%d,"
      "\"regime\":\"%s\",\"ea_state\":\"%s\",\"timestamp\":%d}",
      eq, g_Capital, CountOpenTrades(),
      g_SessProfit, g_ConsecLoss,
      g_RegimeName, state_str, (int)TimeCurrent());
   SupabaseInsert("heartbeats", body);
}

//+------------------------------------------------------------------+
//| Log regime change to Supabase                                     |
//+------------------------------------------------------------------+
void LogRegime(double avg_atr)
{
   string body = StringFormat(
      "{\"regime\":\"%s\",\"avg_atr\":%.6f,\"sl_multi\":%.2f,"
      "\"tp_multi\":%.2f,\"regime_score\":%d,\"pair_count\":%d}",
      g_RegimeName, avg_atr, g_SL_Multi, g_TP_Multi,
      g_RegimeScore, g_pair_count);
   SupabaseInsert("regime_log", body);
}

//+------------------------------------------------------------------+
//| Dashboard primitives                                              |
//+------------------------------------------------------------------+
void Lbl(string n,int x,int y,string t,color c,int fs=9){
   string f=PFX+n;
   if(ObjectFind(0,f)<0){ObjectCreate(0,f,OBJ_LABEL,0,0,0);
      ObjectSetInteger(0,f,OBJPROP_CORNER,CORNER_LEFT_UPPER);
      ObjectSetString(0,f,OBJPROP_FONT,"Consolas");
      ObjectSetInteger(0,f,OBJPROP_SELECTABLE,false);}
   ObjectSetInteger(0,f,OBJPROP_XDISTANCE,x);ObjectSetInteger(0,f,OBJPROP_YDISTANCE,y);
   ObjectSetInteger(0,f,OBJPROP_FONTSIZE,fs);ObjectSetString(0,f,OBJPROP_TEXT,t);
   ObjectSetInteger(0,f,OBJPROP_COLOR,c);}

void Rect(string n,int x,int y,int w,int h,color c){
   string f=PFX+n;
   if(ObjectFind(0,f)<0){ObjectCreate(0,f,OBJ_RECTANGLE_LABEL,0,0,0);
      ObjectSetInteger(0,f,OBJPROP_CORNER,CORNER_LEFT_UPPER);
      ObjectSetInteger(0,f,OBJPROP_SELECTABLE,false);
      ObjectSetInteger(0,f,OBJPROP_BORDER_TYPE,BORDER_FLAT);}
   ObjectSetInteger(0,f,OBJPROP_XDISTANCE,x);ObjectSetInteger(0,f,OBJPROP_YDISTANCE,y);
   ObjectSetInteger(0,f,OBJPROP_XSIZE,w);ObjectSetInteger(0,f,OBJPROP_YSIZE,h);
   ObjectSetInteger(0,f,OBJPROP_BGCOLOR,c);ObjectSetInteger(0,f,OBJPROP_COLOR,c);}

void Btn(string n,int x,int y,int w,int h,string t,color bg,color tc){
   string f=PFX+n;
   if(ObjectFind(0,f)<0){ObjectCreate(0,f,OBJ_BUTTON,0,0,0);
      ObjectSetInteger(0,f,OBJPROP_CORNER,CORNER_LEFT_UPPER);
      ObjectSetString(0,f,OBJPROP_FONT,"Consolas");
      ObjectSetInteger(0,f,OBJPROP_FONTSIZE,9);
      ObjectSetInteger(0,f,OBJPROP_SELECTABLE,false);}
   ObjectSetInteger(0,f,OBJPROP_XDISTANCE,x);ObjectSetInteger(0,f,OBJPROP_YDISTANCE,y);
   ObjectSetInteger(0,f,OBJPROP_XSIZE,w);ObjectSetInteger(0,f,OBJPROP_YSIZE,h);
   ObjectSetString(0,f,OBJPROP_TEXT,t);
   ObjectSetInteger(0,f,OBJPROP_BGCOLOR,bg);ObjectSetInteger(0,f,OBJPROP_COLOR,tc);}

void Edit(string n,int x,int y,int w,int h,string t){
   string f=PFX+n;
   if(ObjectFind(0,f)<0){ObjectCreate(0,f,OBJ_EDIT,0,0,0);
      ObjectSetInteger(0,f,OBJPROP_CORNER,CORNER_LEFT_UPPER);
      ObjectSetString(0,f,OBJPROP_FONT,"Consolas");
      ObjectSetInteger(0,f,OBJPROP_FONTSIZE,10);
      ObjectSetInteger(0,f,OBJPROP_ALIGN,ALIGN_CENTER);}
   ObjectSetInteger(0,f,OBJPROP_XDISTANCE,x);ObjectSetInteger(0,f,OBJPROP_YDISTANCE,y);
   ObjectSetInteger(0,f,OBJPROP_XSIZE,w);ObjectSetInteger(0,f,OBJPROP_YSIZE,h);
   ObjectSetString(0,f,OBJPROP_TEXT,t);}

void ConfBar(string n,int x,int y,int score,int dir){
   int bw=90,fw=MathMax(1,(int)MathRound(score/100.0*bw));
   color fc=(score>=75)?((dir>0)?clrLimeGreen:clrTomato):(score>=50)?clrGold:C'55,55,55';
   Rect(n+"_bg",x,y+3,bw,RH-5,C'40,40,40');
   Rect(n+"_fg",x,y+3,fw,RH-5,fc);}

//+------------------------------------------------------------------+
//| Draw dashboard                                                    |
//+------------------------------------------------------------------+
void DrawDashboard()
{
   int y=DY;

   // Header
   Rect("hdr",DX,y,DW,22,C'15,15,35');
   Lbl("title",DX+6,y+4,"ApexHydra v8.1  ·  9-Pair M15  ·  Confidence >= "+IntegerToString(InpMinConfidence),clrSkyBlue,10);
   color rc=(g_RegimeName=="NORMAL")?clrLimeGreen:(g_RegimeName=="HIGH_VOL")?clrTomato:
            (g_RegimeName=="RANGE")?clrGold:clrGray;
   Lbl("rgm",DX+DW-120,y+4,g_RegimeName,rc,9);

   // Supabase indicator
   bool sb_ok=(StringFind(InpSupabaseURL,"YOUR_PROJECT")<0);
   Lbl("sb",DX+DW-55,y+4,sb_ok?"SB ✓":"SB ✗",sb_ok?clrLimeGreen:clrDimGray,8);
   y+=24;

   // Control row
   if(g_state==STATE_STOPPED){
      Rect("ctrl",DX,y,DW,50,C'8,18,8');
      Lbl("cap_lbl",DX+6,y+6,"Capital ($):",clrSilver,9);
      Edit("cap_edit",DX+100,y+5,85,18,g_Capital>0?DoubleToString(g_Capital,0):"200");
      double c=g_Capital>0?g_Capital:200;
      string prev=StringFormat("Risk: $%.2f   Daily stop: $%.2f   Hard stop: $%.2f",
                  c*InpRiskPct/100,c*InpMaxDailyLossPct/100,c*InpMaxTotalDDPct/100);
      Lbl("prev",DX+6,y+27,prev,clrGray,8);
      Btn("btn_start",DX+200,y+5,90,20,"  ▶  START",C'0,110,0',clrWhite);
      y+=52;
   } else if(g_state==STATE_RUNNING){
      Rect("ctrl",DX,y,DW,50,C'8,18,8');
      double eq=GetCapitalEquity();
      double dd=(g_Capital>0)?(g_Capital-eq)/g_Capital*100:0;
      double day_dd=(g_Capital>0)?MathAbs(g_SessProfit)/g_Capital*100:0;
      color ec=(eq>=g_Capital)?clrLimeGreen:clrTomato;
      Lbl("eq",DX+6,y+6,StringFormat("Capital: $%.0f → $%.2f (%+.2f%%)",
          g_Capital,eq,(eq-g_Capital)/g_Capital*100),ec,9);
      Lbl("dd",DX+6,y+26,StringFormat("Day DD: %.1f%%/%.1f%%   Total DD: %.1f%%/%.1f%%  SL×%.1f TP×%.1f",
          day_dd,InpMaxDailyLossPct,dd,InpMaxTotalDDPct,g_SL_Multi,g_TP_Multi),clrSilver,8);
      Btn("btn_stop",DX+DW-110,y+12,90,24,"  ■  STOP",C'110,0,0',clrWhite);
      y+=52;
   } else {
      Rect("ctrl",DX,y,DW,36,C'40,20,0');
      Lbl("hs",DX+8,y+10,"⚠  HARD STOP — DD limit hit. Review before continuing.",clrYellow,9);
      Btn("btn_ack",DX+DW-155,y+8,140,22,"Acknowledge & Reset",C'70,50,0',clrYellow);
      y+=38;
   }

   // Column headers
   Rect("chdr",DX,y,DW,RH,C'25,25,45');
   Lbl("ch_p",DX+6,y+3,"PAIR",clrSilver,8);
   Lbl("ch_d",DX+78,y+3,"DIR",clrSilver,8);
   Lbl("ch_b",DX+118,y+3,"CONFIDENCE",clrSilver,8);
   Lbl("ch_s",DX+218,y+3,"SCORE",clrSilver,8);
   Lbl("ch_bb",DX+275,y+3,"BB",clrSilver,8);
   Lbl("ch_st",DX+305,y+3,"ST",clrSilver,8);
   Lbl("ch_tr",DX+340,y+3,"TR",clrSilver,8);
   Lbl("ch_rg",DX+375,y+3,"RG",clrSilver,8);
   Lbl("ch_pl",DX+420,y+3,"OPEN P&L",clrSilver,8);
   y+=RH;

   for(int i=0;i<g_pair_count;i++){
      SPairState &p=g_pairs[i];
      string si=IntegerToString(i);
      Rect("row"+si,DX,y,DW,RH,(i%2==0)?C'16,16,26':C'20,20,32');
      if(!p.handles_ok){
         Lbl("p_n"+si,DX+6,y+3,p.symbol,C'55,55,55',9);
         Lbl("p_x"+si,DX+78,y+3,"no data",C'45,45,45',8);
         y+=RH; continue;
      }
      color nc=(p.conf.total>=InpMinConfidence&&p.conf.direction!=0)?
               ((p.conf.direction>0)?clrLimeGreen:clrTomato):clrWhite;
      Lbl("p_n"+si,DX+6,y+3,p.symbol,nc,9);
      string dt=(p.conf.direction>0)?"▲ BUY":(p.conf.direction<0)?"▼ SELL":"  --";
      color dc=(p.conf.direction>0)?clrLimeGreen:(p.conf.direction<0)?clrTomato:clrGray;
      Lbl("p_d"+si,DX+78,y+3,dt,dc,9);
      ConfBar("p_b"+si,DX+118,y,p.conf.total,p.conf.direction);
      Lbl("p_s"+si,DX+218,y+3,IntegerToString(p.conf.total)+"/100",
          (p.conf.total>=InpMinConfidence)?clrYellow:clrGray,9);
      Lbl("p_bb"+si,DX+275,y+3,IntegerToString(p.conf.bb),clrSilver,8);
      Lbl("p_st"+si,DX+305,y+3,IntegerToString(p.conf.stoch),clrSilver,8);
      Lbl("p_tr"+si,DX+340,y+3,IntegerToString(p.conf.trend),clrSilver,8);
      Lbl("p_rg"+si,DX+375,y+3,IntegerToString(p.conf.regime),clrSilver,8);
      double pl=GetPairPL(p.symbol);
      color pc=(pl>0)?clrLimeGreen:(pl<0)?clrTomato:clrGray;
      Lbl("p_pl"+si,DX+420,y+3,(pl==0)?"--":StringFormat("%+.2f",pl),pc,9);
      y+=RH;
   }

   Rect("ftr",DX,y+2,DW,RH+2,C'10,10,20');
   Lbl("ftr_t",DX+6,y+5,StringFormat(
      "Risk %.1f%%  |  Max %d trades  |  Session %02d-%02d GMT  |  SL×%.1f  TP×%.1f  |  Regime: %s",
      InpRiskPct,InpMaxOpenTrades,InpSessionStart,InpSessionEnd,
      g_SL_Multi,g_TP_Multi,g_RegimeName),clrDimGray,8);
   ChartRedraw(0);
}

//+------------------------------------------------------------------+
//| Utility functions                                                 |
//+------------------------------------------------------------------+
double GetPairPL(string sym){
   double t=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(PositionGetSymbol(i)==sym&&PositionGetInteger(POSITION_MAGIC)==InpMagic)
         t+=PositionGetDouble(POSITION_PROFIT)+PositionGetDouble(POSITION_SWAP);
   return t;}

double GetCapitalEquity(){
   double pl=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(PositionGetInteger(POSITION_MAGIC)==InpMagic)
         pl+=PositionGetDouble(POSITION_PROFIT)+PositionGetDouble(POSITION_SWAP);
   return g_Capital+g_SessProfit+pl;}

int CountOpenTrades(){
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(PositionGetInteger(POSITION_MAGIC)==InpMagic) n++;
   return n;}

int CountPairTrades(string sym){
   int n=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
      if(PositionGetSymbol(i)==sym&&PositionGetInteger(POSITION_MAGIC)==InpMagic) n++;
   return n;}

bool InSession(){
   MqlDateTime dt;TimeGMT(dt);
   return(dt.hour>=InpSessionStart&&dt.hour<InpSessionEnd);}

double CalcLot(string sym,double sl_pts){
   if(g_Capital<=0||sl_pts<=0) return 0;
   double risk=g_Capital*InpRiskPct/100.0;
   double tv=SymbolInfoDouble(sym,SYMBOL_TRADE_TICK_VALUE);
   double ts=SymbolInfoDouble(sym,SYMBOL_TRADE_TICK_SIZE);
   if(tv<=0||ts<=0) return 0;
   double lot=risk/(sl_pts/ts*tv);
   double mn=SymbolInfoDouble(sym,SYMBOL_VOLUME_MIN);
   double mx=SymbolInfoDouble(sym,SYMBOL_VOLUME_MAX);
   double st=SymbolInfoDouble(sym,SYMBOL_VOLUME_STEP);
   return MathMax(mn,MathMin(mx,MathFloor(lot/st)*st));}

//+------------------------------------------------------------------+
//| Confidence calculation                                            |
//+------------------------------------------------------------------+
SConfidence CalcConfidence(SPairState &p)
{
   SConfidence c; c.bb=c.stoch=c.trend=c.regime=c.total=c.direction=0;
   if(!p.handles_ok) return c;

   double bb_u[],bb_l[],bb_m[],sk[],sd[],ef[],es[],eh4[],atr[];
   ArraySetAsSeries(bb_u,true);ArraySetAsSeries(bb_l,true);ArraySetAsSeries(bb_m,true);
   ArraySetAsSeries(sk,true);ArraySetAsSeries(sd,true);
   ArraySetAsSeries(ef,true);ArraySetAsSeries(es,true);
   ArraySetAsSeries(eh4,true);ArraySetAsSeries(atr,true);

   if(CopyBuffer(p.h_bb,1,0,3,bb_u)<3||CopyBuffer(p.h_bb,2,0,3,bb_l)<3) return c;
   if(CopyBuffer(p.h_bb,0,0,3,bb_m)<3) return c;
   if(CopyBuffer(p.h_stoch,0,0,3,sk)<3||CopyBuffer(p.h_stoch,1,0,3,sd)<3) return c;
   if(CopyBuffer(p.h_ema_fast,0,0,3,ef)<3||CopyBuffer(p.h_ema_slow,0,0,3,es)<3) return c;
   if(CopyBuffer(p.h_ema_h4,0,0,2,eh4)<2||CopyBuffer(p.h_atr,0,0,2,atr)<2) return c;

   // Update ATR history for regime detection
   p.atr_history[p.atr_idx % 100] = atr[1];
   p.atr_idx++;
   if(p.atr_count < 100) p.atr_count++;

   double price=SymbolInfoDouble(p.symbol,SYMBOL_BID);
   double bw=bb_u[1]-bb_l[1];
   if(bw<=0) return c;

   bool buy_ctx=(price<=bb_l[1]+0.30*bw);
   bool sell_ctx=(price>=bb_u[1]-0.30*bw);
   if(!buy_ctx&&!sell_ctx) return c;
   int dir=buy_ctx?1:-1;

   // BB score
   int bbs=0;
   if(dir>0){if(price<=bb_l[1])bbs=25;else if(price<=bb_l[1]+0.15*bw)bbs=18;else bbs=10;}
   else     {if(price>=bb_u[1])bbs=25;else if(price>=bb_u[1]-0.15*bw)bbs=18;else bbs=10;}

   // Stoch score
   int sts=0;
   if(dir>0){
      bool cross=(sk[1]>sd[1]&&sk[2]<=sd[2]);
      if(sk[1]<20&&cross)sts=25;else if(sk[1]<(int)InpStoch_OS)sts=20;else if(sk[1]<40)sts=10;
   }else{
      bool cross=(sk[1]<sd[1]&&sk[2]>=sd[2]);
      if(sk[1]>80&&cross)sts=25;else if(sk[1]>(int)InpStoch_OB)sts=20;else if(sk[1]>60)sts=10;
   }

   // Trend score
   int trs=0;
   if(dir>0){bool h4b=(price>eh4[0]),m15b=(ef[0]>es[0]),abv=(price>ef[0]);
      if(h4b&&m15b&&abv)trs=25;else if(h4b&&m15b)trs=18;else if(h4b)trs=10;}
   else     {bool h4be=(price<eh4[0]),m15be=(ef[0]<es[0]),blw=(price<ef[0]);
      if(h4be&&m15be&&blw)trs=25;else if(h4be&&m15be)trs=18;else if(h4be)trs=10;}

   c.bb=bbs; c.stoch=sts; c.trend=trs;
   c.regime=g_RegimeScore;   // from global regime
   c.total=MathMin(100,bbs+sts+trs+g_RegimeScore);
   c.direction=dir;
   return c;
}

//+------------------------------------------------------------------+
//| Update global regime from all pairs' ATR history                  |
//+------------------------------------------------------------------+
void UpdateGlobalRegime()
{
   // Use average ATR from all active pairs
   double sum=0; int cnt=0;
   for(int i=0;i<g_pair_count;i++){
      SPairState &p=g_pairs[i];
      if(!p.handles_ok||p.atr_count<1) continue;
      sum+=p.atr_history[(p.atr_idx-1)%100];
      cnt++;
   }
   if(cnt==0) return;
   double avg_atr=sum/cnt;

   // Combine all ATR history for percentile calculation
   double combined[]; int total_n=0;
   for(int i=0;i<g_pair_count;i++){
      int n=MathMin(g_pairs[i].atr_count,100);
      ArrayResize(combined,total_n+n);
      for(int j=0;j<n;j++) combined[total_n+j]=g_pairs[i].atr_history[j];
      total_n+=n;
   }

   // Use first pair's history as proxy for regime calc
   SRegime reg=CalcRegime(g_pairs[0].atr_history,g_pairs[0].atr_count);

   string old_regime=g_RegimeName;
   g_SL_Multi=reg.sl_multi; g_TP_Multi=reg.tp_multi;
   g_RegimeScore=reg.score; g_RegimeName=reg.name;

   // Log regime change to Supabase
   if(old_regime!=g_RegimeName){
      Print("ApexHydra: Regime changed ",old_regime," → ",g_RegimeName,
            " (SL×",g_SL_Multi," TP×",g_TP_Multi,")");
      LogRegime(avg_atr);
   }
}

//+------------------------------------------------------------------+
//| Open trade                                                        |
//+------------------------------------------------------------------+
void OpenTrade(SPairState &p)
{
   if(p.conf.direction==0||!InSession()) return;
   if(CountOpenTrades()>=InpMaxOpenTrades) return;
   if(CountPairTrades(p.symbol)>0)        return;
   if(g_ConsecLoss>=InpMaxConsecLoss)     return;

   double spread=(SymbolInfoDouble(p.symbol,SYMBOL_ASK)-SymbolInfoDouble(p.symbol,SYMBOL_BID))
                 /SymbolInfoDouble(p.symbol,SYMBOL_POINT);
   if(spread>InpMaxSpreadPts) return;

   double atr_b[];ArraySetAsSeries(atr_b,true);
   if(CopyBuffer(p.h_atr,0,1,1,atr_b)<1) return;
   double atr=atr_b[0];
   double sl_d=atr*g_SL_Multi, tp_d=atr*g_TP_Multi;
   double lot=CalcLot(p.symbol,sl_d/SymbolInfoDouble(p.symbol,SYMBOL_POINT));
   if(lot<=0) return;

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetDeviationInPoints(20);
   int dg=(int)SymbolInfoInteger(p.symbol,SYMBOL_DIGITS);
   double ask=SymbolInfoDouble(p.symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(p.symbol,SYMBOL_BID);
   string dir_str=(p.conf.direction>0)?"BUY":"SELL";
   string cmt=StringFormat("AHv8|%s|C=%d|%s",dir_str,p.conf.total,g_RegimeName);

   if(p.conf.direction>0){
      double sl=NormalizeDouble(ask-sl_d,dg), tp=NormalizeDouble(ask+tp_d,dg);
      if(g_trade.Buy(lot,p.symbol,ask,sl,tp,cmt))
         Print("AHv8 BUY ",p.symbol," lot=",lot," conf=",p.conf.total," regime=",g_RegimeName);
   }else{
      double sl=NormalizeDouble(bid+sl_d,dg), tp=NormalizeDouble(bid-tp_d,dg);
      if(g_trade.Sell(lot,p.symbol,bid,sl,tp,cmt))
         Print("AHv8 SELL ",p.symbol," lot=",lot," conf=",p.conf.total," regime=",g_RegimeName);
   }
}

//+------------------------------------------------------------------+
//| Manage partial close + BE                                         |
//+------------------------------------------------------------------+
void ManagePositions()
{
   for(int i=PositionsTotal()-1;i>=0;i--){
      if(!PositionSelectByTicket(PositionGetTicket(i))) continue;
      if(PositionGetInteger(POSITION_MAGIC)!=InpMagic)  continue;
      string sym=(string)PositionGetString(POSITION_SYMBOL);
      double op=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl=PositionGetDouble(POSITION_SL);
      double tp=PositionGetDouble(POSITION_TP);
      double vol=PositionGetDouble(POSITION_VOLUME);
      int    pt=(int)PositionGetInteger(POSITION_TYPE);
      double bid=SymbolInfoDouble(sym,SYMBOL_BID);
      double ask=SymbolInfoDouble(sym,SYMBOL_ASK);
      int    dg=(int)SymbolInfoInteger(sym,SYMBOL_DIGITS);
      ulong  tk=PositionGetTicket(i);
      string cmt=(string)PositionGetString(POSITION_COMMENT);
      bool done=(StringFind(cmt,"|P")>=0);
      double atr_b[];ArraySetAsSeries(atr_b,true);
      double atr=0;
      for(int pi=0;pi<g_pair_count;pi++)
         if(g_pairs[pi].symbol==sym&&g_pairs[pi].handles_ok)
            if(CopyBuffer(g_pairs[pi].h_atr,0,1,1,atr_b)>0){atr=atr_b[0];break;}
      if(atr<=0) continue;
      double part_d=atr*InpPartialR;
      double mn=SymbolInfoDouble(sym,SYMBOL_VOLUME_MIN);
      double st=SymbolInfoDouble(sym,SYMBOL_VOLUME_STEP);
      int dec=(int)MathMax(0,MathRound(-MathLog10(st)));
      if(pt==POSITION_TYPE_BUY&&!done&&(bid-op)>=part_d){
         double cv=NormalizeDouble(vol*InpPartialPct/100.0,dec);
         if(cv>=mn&&vol-cv>=mn&&g_trade.PositionClosePartial(tk,cv)){
            double nsl=NormalizeDouble(op+2*SymbolInfoDouble(sym,SYMBOL_POINT),dg);
            if(nsl>sl)g_trade.PositionModify(tk,nsl,tp);}
      }else if(pt==POSITION_TYPE_SELL&&!done&&(op-ask)>=part_d){
         double cv=NormalizeDouble(vol*InpPartialPct/100.0,dec);
         if(cv>=mn&&vol-cv>=mn&&g_trade.PositionClosePartial(tk,cv)){
            double nsl=NormalizeDouble(op-2*SymbolInfoDouble(sym,SYMBOL_POINT),dg);
            if(nsl<sl)g_trade.PositionModify(tk,nsl,tp);}
      }
   }
}

//+------------------------------------------------------------------+
//| Track closed trades                                               |
//+------------------------------------------------------------------+
void CheckClosedTrades()
{
   static int s_cnt=0;
   int now=HistoryDealsTotal();
   if(now==s_cnt) return;
   HistorySelect(g_DayStart,TimeCurrent());
   for(int i=s_cnt;i<now;i++){
      ulong tk=HistoryDealGetTicket(i);
      if(HistoryDealGetInteger(tk,DEAL_MAGIC)!=InpMagic) continue;
      if(HistoryDealGetInteger(tk,DEAL_ENTRY)!=DEAL_ENTRY_OUT) continue;
      double pr=HistoryDealGetDouble(tk,DEAL_PROFIT)+
                HistoryDealGetDouble(tk,DEAL_SWAP)+
                HistoryDealGetDouble(tk,DEAL_COMMISSION);
      g_SessProfit+=pr;
      if(pr<0){g_ConsecLoss++;
         if(g_ConsecLoss>=InpMaxConsecLoss)
            Print("ApexHydra: ",InpMaxConsecLoss," consec losses — new entries paused");}
      else g_ConsecLoss=0;
      string sym=HistoryDealGetString(tk,DEAL_SYMBOL);
      long   otype=HistoryDealGetInteger(tk,DEAL_TYPE);
      string dir_str=(otype==DEAL_TYPE_BUY)?"BUY":"SELL";
      double lot=HistoryDealGetDouble(tk,DEAL_VOLUME);
      datetime ot=(datetime)HistoryDealGetInteger(tk,DEAL_TIME);
      LogTrade(sym,dir_str,pr,lot,0,g_RegimeName,g_SL_Multi,g_TP_Multi,ot,TimeCurrent());
   }
   s_cnt=now;
}

bool CheckDD(){
   if(g_Capital<=0) return false;
   double eq=GetCapitalEquity();
   if((g_Capital-eq)/g_Capital*100>=InpMaxTotalDDPct){
      Print("ApexHydra: Total DD → HARD STOP");g_state=STATE_HARDSTOP;return false;}
   if(g_SessProfit<0&&MathAbs(g_SessProfit)/g_Capital*100>=InpMaxDailyLossPct){
      Print("ApexHydra: Daily DD → HARD STOP");g_state=STATE_HARDSTOP;return false;}
   return true;}

bool InitHandles(SPairState &p){
   p.h_bb      =iBands(p.symbol,PERIOD_M15,InpBB_Period,0,InpBB_Dev,PRICE_CLOSE);
   p.h_stoch   =iStochastic(p.symbol,PERIOD_M15,InpStoch_K,InpStoch_D,InpStoch_Slw,MODE_SMA,STO_LOWHIGH);
   p.h_ema_fast=iMA(p.symbol,PERIOD_M15,InpEMA_Fast,0,MODE_EMA,PRICE_CLOSE);
   p.h_ema_slow=iMA(p.symbol,PERIOD_M15,InpEMA_Slow,0,MODE_EMA,PRICE_CLOSE);
   p.h_ema_h4  =iMA(p.symbol,PERIOD_H4, InpEMA_H4,  0,MODE_EMA,PRICE_CLOSE);
   p.h_atr     =iATR(p.symbol,PERIOD_M15,InpATR_Period);
   p.handles_ok=(p.h_bb!=INVALID_HANDLE&&p.h_stoch!=INVALID_HANDLE&&
                 p.h_ema_fast!=INVALID_HANDLE&&p.h_ema_slow!=INVALID_HANDLE&&
                 p.h_ema_h4!=INVALID_HANDLE&&p.h_atr!=INVALID_HANDLE);
   return p.handles_ok;}

//+------------------------------------------------------------------+
//| OnInit                                                            |
//+------------------------------------------------------------------+
int OnInit()
{
   Print("ApexHydra v8.1 initializing...");
   if(StringFind(InpSupabaseURL,"YOUR_PROJECT")>=0)
      Print("ApexHydra: ⚠ Supabase not configured — trades will not be logged to cloud");

   string arr[];
   g_pair_count=StringSplit(InpPairs,',',arr);
   if(g_pair_count<=0){Alert("No pairs configured!");return INIT_FAILED;}

   ArrayResize(g_pairs,g_pair_count);
   for(int i=0;i<g_pair_count;i++){
      StringTrimRight(arr[i]);StringTrimLeft(arr[i]);
      g_pairs[i].symbol=arr[i];
      g_pairs[i].handles_ok=false;g_pairs[i].last_bar=0;
      g_pairs[i].atr_idx=0;g_pairs[i].atr_count=0;
      ArrayInitialize(g_pairs[i].atr_history,0);
      g_pairs[i].h_bb=g_pairs[i].h_stoch=g_pairs[i].h_ema_fast=
      g_pairs[i].h_ema_slow=g_pairs[i].h_ema_h4=g_pairs[i].h_atr=INVALID_HANDLE;
      g_pairs[i].conf.total=g_pairs[i].conf.direction=0;
      if(!InitHandles(g_pairs[i]))Print("ApexHydra: Handle init failed — ",arr[i]);
      else Print("ApexHydra: Handles OK — ",arr[i]);
   }

   double bal=AccountInfoDouble(ACCOUNT_BALANCE);
   g_Capital=MathRound(bal*0.20/50)*50;
   if(g_Capital<10)g_Capital=10;
   g_state=STATE_STOPPED;g_DayStart=iTime(_Symbol,PERIOD_D1,0);
   g_SessProfit=0;g_ConsecLoss=0;

   DrawDashboard();
   EventSetMillisecondTimer(500);
   Print("ApexHydra v8.1 ready | ",g_pair_count," pairs | Capital=$",g_Capital);
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason){
   EventKillTimer();
   for(int i=0;i<g_pair_count;i++){
      SPairState &p=g_pairs[i];
      if(p.h_bb!=INVALID_HANDLE)IndicatorRelease(p.h_bb);
      if(p.h_stoch!=INVALID_HANDLE)IndicatorRelease(p.h_stoch);
      if(p.h_ema_fast!=INVALID_HANDLE)IndicatorRelease(p.h_ema_fast);
      if(p.h_ema_slow!=INVALID_HANDLE)IndicatorRelease(p.h_ema_slow);
      if(p.h_ema_h4!=INVALID_HANDLE)IndicatorRelease(p.h_ema_h4);
      if(p.h_atr!=INVALID_HANDLE)IndicatorRelease(p.h_atr);}
   ObjectsDeleteAll(0,PFX);
   Print("ApexHydra v8.1 stopped.");}

void OnTimer(){
   static datetime s_hb=0;
   if(g_state==STATE_RUNNING&&TimeCurrent()-s_hb>=60){SendHeartbeat();s_hb=TimeCurrent();}
   DrawDashboard();}

void OnTick(){
   datetime today=iTime(_Symbol,PERIOD_D1,0);
   if(today!=g_DayStart){g_DayStart=today;g_SessProfit=0;g_ConsecLoss=0;}
   ManagePositions();
   if(g_state!=STATE_RUNNING)return;
   if(!CheckDD())return;
   CheckClosedTrades();
   for(int i=0;i<g_pair_count;i++){
      SPairState &p=g_pairs[i];
      if(!p.handles_ok)continue;
      datetime bt=iTime(p.symbol,PERIOD_M15,0);
      if(bt==p.last_bar)continue;
      p.last_bar=bt;
      p.conf=CalcConfidence(p);
   }
   UpdateGlobalRegime();
   for(int i=0;i<g_pair_count;i++){
      SPairState &p=g_pairs[i];
      if(!p.handles_ok)continue;
      if(p.conf.total>=InpMinConfidence&&p.conf.direction!=0){
         Print("AHv8 SIGNAL: ",p.symbol," CONF=",p.conf.total,
               " ",(p.conf.direction>0?"BUY":"SELL"),
               " [BB=",p.conf.bb," ST=",p.conf.stoch,
               " TR=",p.conf.trend," RG=",p.conf.regime,"]");
         OpenTrade(p);}
   }
}

void OnChartEvent(const int id,const long &lp,const double &dp,const string &sp){
   if(id!=CHARTEVENT_OBJECT_CLICK&&id!=CHARTEVENT_OBJECT_ENDEDIT)return;
   string n=sp;
   if(n==PFX+"btn_start"){
      ObjectSetInteger(0,n,OBJPROP_STATE,false);
      string cs=ObjectGetString(0,PFX+"cap_edit",OBJPROP_TEXT);
      double cv=StringToDouble(cs);
      if(cv<10){Alert("Capital must be >= $10");return;}
      double bal=AccountInfoDouble(ACCOUNT_BALANCE);
      if(cv>bal){Alert(StringFormat("$%.0f exceeds balance $%.2f",cv,bal));return;}
      g_Capital=cv;g_SessProfit=0;g_ConsecLoss=0;g_state=STATE_RUNNING;
      Print(StringFormat("ApexHydra STARTED | Capital=$%.0f",g_Capital));
      DrawDashboard();return;}
   if(n==PFX+"btn_stop"){
      ObjectSetInteger(0,n,OBJPROP_STATE,false);g_state=STATE_STOPPED;
      Print(StringFormat("ApexHydra STOPPED | P&L=$%.2f",g_SessProfit));
      DrawDashboard();return;}
   if(n==PFX+"btn_ack"){
      ObjectSetInteger(0,n,OBJPROP_STATE,false);
      g_state=STATE_STOPPED;g_ConsecLoss=0;
      Print("ApexHydra: Hard stop acknowledged.");DrawDashboard();return;}
   if(n==PFX+"cap_edit"&&g_state==STATE_STOPPED){
      string cs=ObjectGetString(0,n,OBJPROP_TEXT);
      double cv=StringToDouble(cs);
      if(cv>=10){g_Capital=cv;DrawDashboard();}return;}
}
