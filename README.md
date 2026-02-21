# 🐍 ApexHydra v8 — Multi-Pair MT5 Scanner + Live Dashboard

**9-pair M15 scanner | Confidence-based entry (≥75/100) | Supabase cloud logging | Streamlit dashboard**

---

## Architecture

```
MT5 EA (ApexHydra_v8.mq5)
    │
    │  POST trades, heartbeats (REST)
    ▼
Supabase PostgreSQL  ←──────────────────────────────────┐
    │                                                    │
    │  SELECT (REST)                              tables: trades
    ▼                                                    heartbeats
Streamlit Cloud Dashboard                               regime_log
(dashboard/app.py)
```

No separate server needed. Regime detection runs inside the EA using a rolling ATR percentile window.

---

## Setup — 4 Steps

### Step 1 — Supabase (5 minutes)

1. Go to [supabase.com](https://supabase.com) → New Project (free tier)
2. Once created, go to **SQL Editor → New Query**
3. Paste the contents of `sql/setup.sql` → **Run**
4. Go to **Project Settings → API**
5. Copy your **Project URL** and **anon public key**

### Step 2 — MT5 EA

1. Open MetaEditor (F4 in MT5)
2. Open `ea/ApexHydra_v8.mq5` → Compile (F7) → 0 errors
3. Attach to any chart (e.g. EURUSD H1)
4. In **Inputs**, fill in:
   - `InpSupabaseURL` = `https://YOUR_PROJECT_REF.supabase.co`
   - `InpSupabaseKey` = your anon key
5. In MT5 **Tools → Options → Expert Advisors**:
   - ✅ Allow WebRequest for listed URL
   - Add: `https://YOUR_PROJECT_REF.supabase.co`
6. Click **▶ START** on the dashboard, enter your trading capital

### Step 3 — Push to GitHub

```bash
git init
git add .
git commit -m "ApexHydra v8 initial commit"
git remote add origin https://github.com/YOUR_USERNAME/apexhydra.git
git push -u origin main
```

### Step 4 — Streamlit Cloud (2 minutes)

1. Go to [share.streamlit.io](https://share.streamlit.io) → New app
2. Connect your GitHub repo
3. Set **Main file path**: `dashboard/app.py`
4. Click **Advanced settings → Secrets**, paste:
   ```toml
   [supabase]
   url = "https://YOUR_PROJECT_REF.supabase.co"
   key = "YOUR_ANON_KEY"
   ```
5. Deploy → your dashboard is live at `https://YOUR_APP.streamlit.app`

---

## Confidence Score System (0–100)

| Component | Max | Trigger |
|-----------|-----|---------|
| Bollinger Band | 25 | Price fully outside band = 25, near band = 18 |
| Stochastic | 25 | Crossover at extreme (<20 or >80) = 25 |
| Trend (EMA) | 25 | H4 + M15 fast/slow all aligned = 25 |
| ATR Regime | 25 | NORMAL session = 15–20, HIGH_VOL = 8, RANGE = 10 |

Trade fires only when total ≥ `InpMinConfidence` (default: 75).

## ATR Regime (built into EA)

The EA maintains a rolling window of the last 100 ATR readings per pair and auto-calibrates percentile thresholds:

| Regime | ATR Percentile | SL × | TP × | Score |
|--------|---------------|------|------|-------|
| NORMAL | 30th–75th     | 1.5  | 2.8  | 15–20 |
| HIGH_VOL | > 75th      | 1.2  | 2.0  | 8     |
| RANGE  | < 30th        | 1.8  | 2.2  | 10    |

Regime changes are logged to Supabase `regime_log` table.

---

## Repo Structure

```
apexhydra/
├── ea/
│   └── ApexHydra_v8.mq5       ← MT5 Expert Advisor
├── dashboard/
│   ├── app.py                  ← Streamlit dashboard
│   ├── requirements.txt
│   └── .streamlit/
│       └── secrets.toml.example
├── sql/
│   └── setup.sql               ← Supabase table setup
├── .gitignore
└── README.md
```

---

## Key EA Inputs

| Input | Default | Description |
|-------|---------|-------------|
| `InpPairs` | 9 majors | Comma-separated pair list |
| `InpMinConfidence` | 75 | Minimum score to open trade |
| `InpRiskPct` | 1.0 | Risk % per trade of trading capital |
| `InpSL_Multi` | 1.5 | SL = ATR × this (overridden by regime) |
| `InpTP_Multi` | 2.8 | TP = ATR × this (overridden by regime) |
| `InpMaxDailyLossPct` | 3.5 | Daily DD hard stop % |
| `InpMaxTotalDDPct` | 7.5 | Total DD hard stop % |
| `InpSessionStart/End` | 6–20 GMT | Active trading hours |
| `InpSupabaseURL` | — | Your Supabase project URL |
| `InpSupabaseKey` | — | Your Supabase anon key |

---

## Notes

- The EA manages positions (partial close at 0.5×ATR, BE stop) even when STOPPED
- Hard stop requires manual acknowledgement before restarting
- WebRequest must be enabled in MT5 for Supabase posting to work
- If Supabase is not configured, the EA trades normally but doesn't log to cloud
