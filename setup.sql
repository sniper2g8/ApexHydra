-- ApexHydra v8 — Supabase Database Setup
-- Run this in your Supabase project: SQL Editor → New Query → Paste → Run

-- ── Trades table ─────────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS trades (
    id            BIGSERIAL PRIMARY KEY,
    symbol        TEXT        NOT NULL,
    direction     TEXT        NOT NULL,   -- 'BUY' or 'SELL'
    profit        NUMERIC(10,2),
    pips          NUMERIC(8,1),
    lot_size      NUMERIC(8,2),
    confidence    INTEGER,                -- 0-100
    regime        TEXT,                   -- NORMAL | HIGH_VOL | RANGE
    sl_multi      NUMERIC(4,2),
    tp_multi      NUMERIC(4,2),
    open_time     BIGINT,
    close_time    BIGINT,
    created_at    TIMESTAMPTZ DEFAULT NOW()
);

-- ── Heartbeats table ─────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS heartbeats (
    id            BIGSERIAL PRIMARY KEY,
    equity        NUMERIC(12,2),
    capital       NUMERIC(12,2),
    open_trades   INTEGER,
    session_profit NUMERIC(10,2),
    consec_loss   INTEGER,
    regime        TEXT,
    ea_state      TEXT,                   -- RUNNING | STOPPED | HARDSTOP
    timestamp     BIGINT,
    created_at    TIMESTAMPTZ DEFAULT NOW()
);

-- ── Regime log table ─────────────────────────────────────────────────
CREATE TABLE IF NOT EXISTS regime_log (
    id            BIGSERIAL PRIMARY KEY,
    regime        TEXT,
    avg_atr       NUMERIC(10,6),
    sl_multi      NUMERIC(4,2),
    tp_multi      NUMERIC(4,2),
    regime_score  INTEGER,
    pair_count    INTEGER,
    created_at    TIMESTAMPTZ DEFAULT NOW()
);

-- ── Indexes for dashboard queries ────────────────────────────────────
CREATE INDEX IF NOT EXISTS idx_trades_symbol     ON trades(symbol);
CREATE INDEX IF NOT EXISTS idx_trades_created    ON trades(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_heartbeats_created ON heartbeats(created_at DESC);

-- ── Enable Row Level Security (required for anon key access) ─────────
ALTER TABLE trades      ENABLE ROW LEVEL SECURITY;
ALTER TABLE heartbeats  ENABLE ROW LEVEL SECURITY;
ALTER TABLE regime_log  ENABLE ROW LEVEL SECURITY;

-- Allow anonymous reads (for dashboard) and inserts (for EA)
CREATE POLICY "Allow anon read"   ON trades      FOR SELECT USING (true);
CREATE POLICY "Allow anon insert" ON trades      FOR INSERT WITH CHECK (true);

CREATE POLICY "Allow anon read"   ON heartbeats  FOR SELECT USING (true);
CREATE POLICY "Allow anon insert" ON heartbeats  FOR INSERT WITH CHECK (true);

CREATE POLICY "Allow anon read"   ON regime_log  FOR SELECT USING (true);
CREATE POLICY "Allow anon insert" ON regime_log  FOR INSERT WITH CHECK (true);

-- ── Convenience view for dashboard stats ─────────────────────────────
CREATE OR REPLACE VIEW trade_stats AS
SELECT
    symbol,
    COUNT(*)                                        AS total_trades,
    SUM(CASE WHEN profit > 0 THEN 1 ELSE 0 END)    AS wins,
    ROUND(SUM(CASE WHEN profit > 0 THEN 1 ELSE 0 END)::NUMERIC / COUNT(*) * 100, 1) AS win_rate,
    ROUND(SUM(profit), 2)                           AS net_profit,
    ROUND(AVG(profit), 2)                           AS avg_profit,
    ROUND(MAX(profit), 2)                           AS best_trade,
    ROUND(MIN(profit), 2)                           AS worst_trade,
    ROUND(AVG(confidence), 0)                       AS avg_confidence
FROM trades
GROUP BY symbol
ORDER BY net_profit DESC;

COMMENT ON TABLE trades IS 'ApexHydra v8 closed trade results';
COMMENT ON TABLE heartbeats IS 'ApexHydra v8 live EA status (every 60s)';
COMMENT ON TABLE regime_log IS 'ATR regime detection history';
