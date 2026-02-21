"""
ApexHydra v8 — Live Trading Dashboard
Deploy to Streamlit Cloud from GitHub.
Reads from Supabase PostgreSQL (configured via st.secrets).

st.secrets format (.streamlit/secrets.toml):
    [supabase]
    url = "https://mqmbwvzihpzzbbzvbbsf.supabase.co"
    key = "sb_publishable_221bDFf_eRM1SzlqXD1cSQ_rVAuvQ7H"
"""

import streamlit as st
import pandas as pd
import requests
import json
from datetime import datetime, timezone, timedelta

# ── Page config ───────────────────────────────────────────────────────
st.set_page_config(
    page_title="ApexHydra Dashboard",
    page_icon="🐍",
    layout="wide",
    initial_sidebar_state="collapsed"
)

# ── Dark theme CSS ────────────────────────────────────────────────────
st.markdown("""
<style>
    .main { background-color: #0e0e1a; }
    .block-container { padding-top: 1rem; padding-bottom: 0rem; }
    div[data-testid="metric-container"] {
        background: #1a1a2e; border-radius: 8px;
        padding: 12px 16px; border: 1px solid #2a2a4a;
    }
    div[data-testid="metric-container"] label { color: #8888aa !important; font-size:0.75rem; }
    div[data-testid="metric-container"] div[data-testid="stMetricValue"] {
        color: #e0e0ff !important; font-size: 1.4rem; font-weight: 700;
    }
    .green  { color: #00ff88 !important; }
    .red    { color: #ff4444 !important; }
    .gold   { color: #ffcc00 !important; }
    .gray   { color: #666688 !important; }
    h1, h2, h3 { color: #a0c4ff; }
    .stDataFrame { background: #12122a; }
    div[data-testid="stTable"] { font-size: 0.85rem; }
</style>
""", unsafe_allow_html=True)

# ── Supabase client (simple REST, no library needed) ─────────────────
@st.cache_resource
def get_supabase_config():
    try:
        url = st.secrets["supabase"]["url"]
        key = st.secrets["supabase"]["key"]
        return url, key
    except Exception:
        st.error("⚠️ Supabase not configured. Add credentials to .streamlit/secrets.toml")
        st.code("""
[supabase]
url = "https://YOUR_PROJECT_REF.supabase.co"
key = "YOUR_ANON_KEY"
        """)
        st.stop()

def sb_get(table: str, select: str = "*", order: str = None,
           limit: int = None, filters: list = None) -> list:
    url, key = get_supabase_config()
    headers = {
        "apikey": key,
        "Authorization": f"Bearer {key}",
        "Content-Type": "application/json"
    }
    params = {"select": select}
    if order:   params["order"] = order
    if limit:   params["limit"] = str(limit)
    if filters:
        for f in filters:
            params[f[0]] = f[1]

    r = requests.get(f"{url}/rest/v1/{table}", headers=headers, params=params)
    if r.status_code == 200:
        return r.json()
    return []

def sb_get_view(view: str) -> list:
    return sb_get(view)

# ── Load data ─────────────────────────────────────────────────────────
@st.cache_data(ttl=30)  # refresh every 30 seconds
def load_trades(days: int = 30) -> pd.DataFrame:
    rows = sb_get("trades", order="created_at.desc", limit=1000)
    if not rows:
        return pd.DataFrame()
    df = pd.DataFrame(rows)
    df["created_at"] = pd.to_datetime(df["created_at"])
    df["profit"] = pd.to_numeric(df["profit"], errors="coerce")
    df["confidence"] = pd.to_numeric(df.get("confidence", 0), errors="coerce")
    cutoff = datetime.now(timezone.utc) - timedelta(days=days)
    df = df[df["created_at"] > cutoff]
    return df.sort_values("created_at")

@st.cache_data(ttl=15)
def load_heartbeats(limit: int = 200) -> pd.DataFrame:
    rows = sb_get("heartbeats", order="created_at.desc", limit=limit)
    if not rows:
        return pd.DataFrame()
    df = pd.DataFrame(rows)
    df["created_at"] = pd.to_datetime(df["created_at"])
    df["equity"] = pd.to_numeric(df["equity"], errors="coerce")
    df["capital"] = pd.to_numeric(df["capital"], errors="coerce")
    return df.sort_values("created_at")

@st.cache_data(ttl=30)
def load_regime_log(limit: int = 100) -> pd.DataFrame:
    rows = sb_get("regime_log", order="created_at.desc", limit=limit)
    if not rows:
        return pd.DataFrame()
    return pd.DataFrame(rows)

# ── Header ────────────────────────────────────────────────────────────
col_title, col_refresh = st.columns([5, 1])
with col_title:
    st.markdown("## 🐍 ApexHydra v8 — Live Dashboard")
with col_refresh:
    st.button("🔄 Refresh", on_click=lambda: [
        load_trades.clear(), load_heartbeats.clear(), load_regime_log.clear()
    ])

st.markdown("---")

# ── Load all data ─────────────────────────────────────────────────────
df_trades    = load_trades()
df_hb        = load_heartbeats()
df_regime    = load_regime_log()

# ── Live Status Row ───────────────────────────────────────────────────
st.markdown("### 📡 Live Status")

if not df_hb.empty:
    latest_hb = df_hb.iloc[-1]
    equity   = float(latest_hb.get("equity", 0) or 0)
    capital  = float(latest_hb.get("capital", 0) or 0)
    pnl      = equity - capital
    pnl_pct  = (pnl / capital * 100) if capital > 0 else 0
    open_t   = int(latest_hb.get("open_trades", 0) or 0)
    state    = str(latest_hb.get("ea_state", "UNKNOWN"))
    regime   = str(latest_hb.get("regime", "UNKNOWN"))
    last_seen= latest_hb["created_at"]
    age_mins = (datetime.now(timezone.utc) - last_seen.tz_convert("UTC")).total_seconds() / 60

    state_emoji = "🟢" if state == "RUNNING" else "🔴" if state == "HARDSTOP" else "⚫"
    regime_color= "green" if regime == "NORMAL" else "red" if regime == "HIGH_VOL" else "gold"

    c1, c2, c3, c4, c5, c6 = st.columns(6)
    c1.metric("EA State",    f"{state_emoji} {state}")
    c2.metric("Equity",      f"${equity:,.2f}",    f"{pnl_pct:+.2f}%")
    c3.metric("Session P&L", f"${pnl:+,.2f}")
    c4.metric("Open Trades", str(open_t))
    c5.metric("Regime",      regime)
    c6.metric("Last Seen",   f"{age_mins:.0f}m ago")

    if age_mins > 5:
        st.warning(f"⚠️ EA last reported {age_mins:.0f} minutes ago — may be offline")
else:
    st.info("No heartbeat data yet. Start the EA and wait 60 seconds.")
    c1, c2, c3, c4, c5, c6 = st.columns(6)
    for c in [c1,c2,c3,c4,c5,c6]:
        c.metric("--", "--")

st.markdown("---")

# ── Trade Stats Overview ──────────────────────────────────────────────
st.markdown("### 📊 Performance Overview")

if not df_trades.empty:
    total  = len(df_trades)
    wins   = (df_trades["profit"] > 0).sum()
    losses = (df_trades["profit"] < 0).sum()
    wr     = wins / total * 100 if total > 0 else 0
    net    = df_trades["profit"].sum()
    avg_w  = df_trades[df_trades["profit"] > 0]["profit"].mean()
    avg_l  = df_trades[df_trades["profit"] < 0]["profit"].mean()
    pf     = abs(avg_w * wins / (avg_l * losses)) if losses > 0 and avg_l else 0
    avg_conf = df_trades["confidence"].mean() if "confidence" in df_trades else 0

    c1, c2, c3, c4, c5, c6, c7 = st.columns(7)
    c1.metric("Total Trades",   str(total))
    c2.metric("Win Rate",       f"{wr:.1f}%",   delta=f"{wins}W / {losses}L")
    c3.metric("Net Profit",     f"${net:+.2f}")
    c4.metric("Avg Win",        f"${avg_w:.2f}"  if pd.notna(avg_w) else "--")
    c5.metric("Avg Loss",       f"${avg_l:.2f}"  if pd.notna(avg_l) else "--")
    c6.metric("Profit Factor",  f"{pf:.2f}"      if pf > 0 else "--")
    c7.metric("Avg Confidence", f"{avg_conf:.0f}/100" if avg_conf > 0 else "--")
else:
    st.info("No trade data yet. Trades will appear here after the EA closes its first position.")

st.markdown("---")

# ── Two column layout: Equity curve + Per-pair breakdown ─────────────
col_left, col_right = st.columns([3, 2])

with col_left:
    st.markdown("#### 📈 Equity Curve")
    if not df_hb.empty and "equity" in df_hb.columns:
        chart_df = df_hb[["created_at", "equity"]].set_index("created_at")
        st.line_chart(chart_df, use_container_width=True, height=260)
    else:
        st.caption("Equity curve will appear once heartbeats are received.")

with col_right:
    st.markdown("#### 🌍 Per-Pair Breakdown")
    if not df_trades.empty:
        pair_stats = df_trades.groupby("symbol").agg(
            Trades   = ("profit", "count"),
            Wins     = ("profit", lambda x: (x > 0).sum()),
            Net      = ("profit", "sum"),
            Avg      = ("profit", "mean"),
        ).reset_index()
        pair_stats["WR%"] = (pair_stats["Wins"] / pair_stats["Trades"] * 100).round(1)
        pair_stats["Net"] = pair_stats["Net"].round(2)
        pair_stats["Avg"] = pair_stats["Avg"].round(2)
        pair_stats = pair_stats.sort_values("Net", ascending=False)
        pair_stats = pair_stats[["symbol","Trades","WR%","Net","Avg"]]
        pair_stats.columns = ["Pair", "Trades", "WR %", "Net $", "Avg $"]

        def color_net(val):
            if isinstance(val, float):
                return "color: #00ff88" if val > 0 else "color: #ff4444" if val < 0 else ""
            return ""

        st.dataframe(
            pair_stats.style.applymap(color_net, subset=["Net $", "Avg $"]),
            use_container_width=True,
            height=260,
            hide_index=True
        )
    else:
        st.caption("Per-pair stats will appear after trades close.")

st.markdown("---")

# ── Cumulative P&L by pair ─────────────────────────────────────────
st.markdown("#### 📉 Cumulative P&L by Pair")
if not df_trades.empty and len(df_trades) > 2:
    pivot = df_trades.pivot_table(
        index=pd.Grouper(key="created_at", freq="D"),
        columns="symbol",
        values="profit",
        aggfunc="sum"
    ).fillna(0).cumsum()
    st.line_chart(pivot, use_container_width=True, height=220)
else:
    st.caption("Chart will populate after multiple closed trades.")

st.markdown("---")

# ── Regime history ────────────────────────────────────────────────────
st.markdown("#### 🌡️ Regime History")
if not df_regime.empty:
    display_cols = [c for c in ["created_at","regime","sl_multi","tp_multi",
                                "regime_score","avg_atr"] if c in df_regime.columns]
    st.dataframe(
        df_regime[display_cols].head(20).rename(columns={
            "created_at":"Time","regime":"Regime","sl_multi":"SL ×",
            "tp_multi":"TP ×","regime_score":"Score","avg_atr":"Avg ATR"
        }),
        use_container_width=True, hide_index=True, height=220
    )
else:
    st.caption("Regime changes will be logged here as the EA runs.")

st.markdown("---")

# ── Recent trades log ─────────────────────────────────────────────────
st.markdown("#### 📋 Recent Trades")
if not df_trades.empty:
    show_cols = [c for c in ["created_at","symbol","direction","profit",
                             "lot_size","confidence","regime"] if c in df_trades.columns]
    recent = df_trades[show_cols].tail(50).sort_values("created_at", ascending=False)
    recent = recent.rename(columns={
        "created_at":"Time","symbol":"Pair","direction":"Dir",
        "profit":"P&L","lot_size":"Lot","confidence":"Conf","regime":"Regime"
    })

    def color_pnl(val):
        if isinstance(val, float):
            return "color: #00ff88; font-weight:600" if val > 0 \
                   else "color: #ff4444; font-weight:600" if val < 0 else ""
        return ""

    st.dataframe(
        recent.style.applymap(color_pnl, subset=["P&L"]),
        use_container_width=True,
        height=350,
        hide_index=True
    )
else:
    st.caption("Trade log will appear here after the EA closes positions.")

# ── Footer ─────────────────────────────────────────────────────────────
st.markdown("---")
st.markdown(
    "<div style='text-align:center;color:#444466;font-size:0.75rem'>"
    "ApexHydra v8 · Auto-refreshes every 30s · "
    f"Last loaded: {datetime.now().strftime('%H:%M:%S')}"
    "</div>",
    unsafe_allow_html=True
)
