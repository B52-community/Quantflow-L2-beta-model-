import express from 'express';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const PORT = Number(process.env.PORT) || 3000;
const ALLOWED_SYMBOLS = new Set(['BTCUSDT', 'ETHUSDT', 'SOLUSDT']);
const REST_MIRRORS: Array<{ name: string; base: string }> = [
  { name: 'fapi', base: 'https://fapi.binance.com/fapi/v1' },
  { name: 'fapi1', base: 'https://fapi1.binance.com/fapi/v1' },
  { name: 'vision', base: 'https://data-api.binance.vision/api/v3' },
];

function parseAllowedSymbol(raw: unknown): string | null {
  const sym = String(raw || 'BTCUSDT').trim().toUpperCase();
  return ALLOWED_SYMBOLS.has(sym) ? sym : null;
}

async function fetchBinanceWithFailover(
  pathAndQuery: string,
  timeoutMs = 5500
): Promise<{ source: string; data: unknown }> {
  let lastErr: unknown = new Error('No Binance upstream responded');
  for (const mirror of REST_MIRRORS) {
    const ctrl = new AbortController();
    const timer = setTimeout(() => ctrl.abort(), timeoutMs);
    try {
      const resp = await fetch(`${mirror.base}${pathAndQuery}`, {
        signal: ctrl.signal,
        headers: { Accept: 'application/json', 'User-Agent': 'QuantFlow-L2/2.0' },
      });
      if (!resp.ok) {
        throw new Error(`${mirror.name} HTTP ${resp.status}`);
      }
      const data = await resp.json();
      return { source: mirror.name, data };
    } catch (err) {
      lastErr = err;
    } finally {
      clearTimeout(timer);
    }
  }
  throw lastErr;
}

interface SseClient {
  write: (chunk: string) => void;
}

interface SymbolHub {
  symbol: string;
  clients: Set<SseClient>;
  ws: WebSocket | null;
  mirrorIdx: number;
  status: 'connecting' | 'ws' | 'rest';
  source: string;
  reconnectTimer: ReturnType<typeof setTimeout> | null;
  idleCloseTimer: ReturnType<typeof setTimeout> | null;
  pingTimer: ReturnType<typeof setInterval> | null;
  restTimer: ReturnType<typeof setInterval> | null;
  lastAggId: number;
}

async function startServer(): Promise<void> {
  const app = express();
  const symbolHubs = new Map<string, SymbolHub>();

  function broadcast(hub: SymbolHub, payload: string): void {
    for (const c of hub.clients) {
      try {
        c.write(payload);
      } catch {
        hub.clients.delete(c);
      }
    }
  }

  function broadcastStatus(hub: SymbolHub): void {
    broadcast(
      hub,
      `event: status\ndata: ${JSON.stringify({ status: hub.status, source: hub.source, symbol: hub.symbol })}\n\n`
    );
  }

  function stopHubTimers(hub: SymbolHub): void {
    if (hub.reconnectTimer) {
      clearTimeout(hub.reconnectTimer);
      hub.reconnectTimer = null;
    }
    if (hub.restTimer) {
      clearInterval(hub.restTimer);
      hub.restTimer = null;
    }
  }

  function startHubRestFallback(hub: SymbolHub): void {
    if (hub.restTimer || hub.clients.size === 0) return;
    hub.status = 'rest';
    hub.source = 'rest-proxy';
    broadcastStatus(hub);

    const tick = async () => {
      if (hub.clients.size === 0) return;
      try {
        const tradeQs =
          hub.lastAggId >= 0
            ? `/aggTrades?symbol=${encodeURIComponent(hub.symbol)}&fromId=${hub.lastAggId + 1}&limit=200`
            : `/aggTrades?symbol=${encodeURIComponent(hub.symbol)}&limit=100`;
        const [depthRes, tradesRes] = await Promise.all([
          fetchBinanceWithFailover(`/depth?symbol=${encodeURIComponent(hub.symbol)}&limit=20`, 4000),
          fetchBinanceWithFailover(tradeQs, 4000),
        ]);
        const depth = depthRes.data as { bids?: unknown[]; asks?: unknown[] };
        if (depth && Array.isArray(depth.bids) && Array.isArray(depth.asks) && depth.bids.length && depth.asks.length) {
          broadcast(
            hub,
            `data: ${JSON.stringify({ stream: `${hub.symbol.toLowerCase()}@depth20@100ms`, data: { b: depth.bids, a: depth.asks } })}\n\n`
          );
        }
        const trades = tradesRes.data as Array<{ a?: number }>;
        if (Array.isArray(trades)) {
          for (const t of trades) {
            if (typeof t.a === 'number' && t.a <= hub.lastAggId) continue;
            if (typeof t.a === 'number') hub.lastAggId = t.a;
            broadcast(
              hub,
              `data: ${JSON.stringify({ stream: `${hub.symbol.toLowerCase()}@aggTrade`, data: t })}\n\n`
            );
          }
        }
        hub.source = depthRes.source;
      } catch {
        /* keep retrying silently */
      }
    };

    tick();
    hub.restTimer = setInterval(tick, 1000);
  }

  function connectHubUpstream(hub: SymbolHub): void {
    if (hub.clients.size === 0) return;
    stopHubTimers(hub);

    const s = hub.symbol.toLowerCase();
    const mirrors = [
      { name: 'fstream', url: `wss://fstream.binance.com/stream?streams=${s}@trade/${s}@depth20@100ms` },
      { name: 'spot-stream', url: `wss://stream.binance.com:9443/stream?streams=${s}@aggTrade/${s}@depth20@100ms` },
    ];
    const target = mirrors[hub.mirrorIdx % mirrors.length];

    try {
      const ws = new WebSocket(target.url);
      hub.ws = ws;
      let opened = false;

      const openTimeout = setTimeout(() => {
        if (!opened && hub.ws === ws) {
          try {
            ws.close();
          } catch {
            /* ignore */
          }
        }
      }, 6000);

      ws.onopen = () => {
        if (hub.ws !== ws || hub.clients.size === 0) {
          clearTimeout(openTimeout);
          try {
            ws.close();
          } catch {
            /* ignore */
          }
          return;
        }
        opened = true;
        clearTimeout(openTimeout);
        if (hub.restTimer) {
          clearInterval(hub.restTimer);
          hub.restTimer = null;
        }
        hub.status = 'ws';
        hub.source = target.name;
        broadcastStatus(hub);
      };

      ws.onmessage = (evt: MessageEvent) => {
        if (hub.ws !== ws || hub.clients.size === 0) return;
        const raw = typeof evt.data === 'string' ? evt.data : String(evt.data);
        try {
          const parsed = JSON.parse(raw) as { stream?: string; data?: { a?: number; t?: number } };
          if (parsed.stream?.endsWith('@aggTrade') && typeof parsed.data?.a === 'number') {
            if (parsed.data.a > hub.lastAggId) hub.lastAggId = parsed.data.a;
          }
        } catch {
          /* forward raw anyway */
        }
        broadcast(hub, `data: ${raw}\n\n`);
      };

      ws.onerror = () => {
        clearTimeout(openTimeout);
      };

      ws.onclose = () => {
        clearTimeout(openTimeout);
        if (hub.ws !== ws) return;
        hub.ws = null;
        if (hub.clients.size === 0) return;
        hub.mirrorIdx += 1;
        hub.status = 'connecting';
        broadcastStatus(hub);
        if (!opened) {
          startHubRestFallback(hub);
        }
        hub.reconnectTimer = setTimeout(() => connectHubUpstream(hub), opened ? 1500 : 6000);
      };
    } catch {
      startHubRestFallback(hub);
      hub.reconnectTimer = setTimeout(() => connectHubUpstream(hub), 6000);
    }
  }

  function getOrCreateHub(symbol: string): SymbolHub {
    let hub = symbolHubs.get(symbol);
    if (!hub) {
      hub = {
        symbol,
        clients: new Set<SseClient>(),
        ws: null,
        mirrorIdx: 0,
        status: 'connecting',
        source: 'fstream',
        reconnectTimer: null,
        idleCloseTimer: null,
        pingTimer: null,
        restTimer: null,
        lastAggId: -1,
      };
      hub.pingTimer = setInterval(() => {
        if (hub && hub.clients.size > 0) {
          broadcast(hub, ': ping\n\n');
        }
      }, 15000);
      symbolHubs.set(symbol, hub);
    }
    if (hub.idleCloseTimer) {
      clearTimeout(hub.idleCloseTimer);
      hub.idleCloseTimer = null;
    }
    return hub;
  }

  app.get('/api/binance/depth', async (req, res) => {
    const symbol = parseAllowedSymbol(req.query.symbol);
    if (!symbol) {
      res.status(400).json({ error: 'Unsupported symbol.' });
      return;
    }
    const limit = Math.max(5, Math.min(1000, Math.round(Number(req.query.limit) || 100)));
    try {
      const { source, data } = await fetchBinanceWithFailover(`/depth?symbol=${encodeURIComponent(symbol)}&limit=${limit}`);
      res.setHeader('X-Binance-Source', source);
      res.setHeader('Cache-Control', 'no-store');
      res.json(data);
    } catch (err) {
      res.status(502).json({ error: err instanceof Error ? err.message : 'Binance depth fetch failed' });
    }
  });

  app.get('/api/binance/aggTrades', async (req, res) => {
    const symbol = parseAllowedSymbol(req.query.symbol);
    if (!symbol) {
      res.status(400).json({ error: 'Unsupported symbol.' });
      return;
    }
    const limit = Math.max(1, Math.min(1000, Math.round(Number(req.query.limit) || 1000)));
    const qs = new URLSearchParams({ symbol, limit: String(limit) });
    if (req.query.fromId !== undefined && req.query.fromId !== '') {
      const fromId = Number(req.query.fromId);
      if (Number.isInteger(fromId) && fromId >= 0) {
        qs.set('fromId', String(fromId));
      }
    }
    try {
      const { source, data } = await fetchBinanceWithFailover(`/aggTrades?${qs.toString()}`);
      res.setHeader('X-Binance-Source', source);
      res.setHeader('Cache-Control', 'no-store');
      res.json(data);
    } catch (err) {
      res.status(502).json({ error: err instanceof Error ? err.message : 'Binance aggTrades fetch failed' });
    }
  });

  const ALLOWED_KLINE_INTERVALS = new Set(['1m', '3m', '5m', '15m', '1h']);
  app.get('/api/binance/klines', async (req, res) => {
    const symbol = parseAllowedSymbol(req.query.symbol);
    if (!symbol) {
      res.status(400).json({ error: 'Unsupported symbol.' });
      return;
    }
    const interval = String(req.query.interval || '1m').trim();
    if (!ALLOWED_KLINE_INTERVALS.has(interval)) {
      res.status(400).json({ error: 'Unsupported interval.' });
      return;
    }
    const targetLimit = Math.max(100, Math.min(5000, Math.round(Number(req.query.limit) || 2000)));
    const byOpenTime = new Map<number, unknown[]>();
    let endTime: number | null = null;
    let source = 'fapi';
    const maxPages = Math.ceil(targetLimit / 1000) + 1;

    try {
      for (let page = 0; page < maxPages && byOpenTime.size < targetLimit; page++) {
        const remaining = targetLimit - byOpenTime.size;
        const batchLimit = Math.max(1, Math.min(1000, remaining));
        const qs = new URLSearchParams({
          symbol,
          interval,
          limit: String(batchLimit),
        });
        if (endTime !== null) {
          qs.set('endTime', String(endTime));
        }
        const fetched = await fetchBinanceWithFailover(`/klines?${qs.toString()}`, 7000);
        source = fetched.source;
        const rows = fetched.data as unknown[];
        if (!Array.isArray(rows) || rows.length === 0) break;

        let earliest = Infinity;
        let added = 0;
        for (let i = 0; i < rows.length; i++) {
          const row = rows[i] as unknown[];
          if (!Array.isArray(row) || row.length < 10) continue;
          const ot = Number(row[0]);
          if (!Number.isFinite(ot)) continue;
          if (!byOpenTime.has(ot)) {
            byOpenTime.set(ot, row);
            added += 1;
          }
          if (ot < earliest) earliest = ot;
        }
        if (added === 0 || !Number.isFinite(earliest)) break;
        endTime = earliest - 1;
      }

      const candles = Array.from(byOpenTime.entries())
        .sort((a, b) => a[0] - b[0])
        .slice(-targetLimit)
        .map((entry) => entry[1]);

      res.setHeader('X-Binance-Source', source);
      res.setHeader('X-Candle-Count', String(candles.length));
      res.setHeader('Cache-Control', 'no-store');
      res.json(candles);
    } catch (err) {
      res.status(502).json({ error: err instanceof Error ? err.message : 'Binance klines fetch failed' });
    }
  });

  app.get('/api/binance/stream', (req, res) => {
    const symbol = parseAllowedSymbol(req.query.symbol);
    if (!symbol) {
      res.status(400).json({ error: 'Unsupported symbol.' });
      return;
    }

    res.setHeader('Content-Type', 'text/event-stream; charset=utf-8');
    res.setHeader('Cache-Control', 'no-cache, no-transform');
    res.setHeader('Connection', 'keep-alive');
    res.setHeader('X-Accel-Buffering', 'no');
    res.flushHeaders?.();

    const hub = getOrCreateHub(symbol);
    const client: SseClient = {
      write: (chunk: string) => {
        if (!res.writableEnded) res.write(chunk);
      },
    };
    hub.clients.add(client);
    client.write(`event: status\ndata: ${JSON.stringify({ status: hub.status, source: hub.source, symbol })}\n\n`);

    if (!hub.ws && !hub.restTimer) {
      connectHubUpstream(hub);
    }

    req.on('close', () => {
      hub.clients.delete(client);
      if (hub.clients.size === 0) {
        hub.idleCloseTimer = setTimeout(() => {
          if (hub.clients.size === 0) {
            stopHubTimers(hub);
            if (hub.ws) {
              try {
                hub.ws.close();
              } catch {
                /* ignore */
              }
              hub.ws = null;
            }
            if (hub.pingTimer) {
              clearInterval(hub.pingTimer);
              hub.pingTimer = null;
            }
            symbolHubs.delete(symbol);
          }
        }, 10000);
      }
    });
  });

  const isProd = process.env.NODE_ENV === 'production';
  if (!isProd) {
    const { createServer: createViteServer } = await import('vite');
    const vite = await createViteServer({
      server: { middlewareMode: true },
      appType: 'spa',
    });
    app.use(vite.middlewares);
  } else {
    const distDir = path.resolve(__dirname, 'dist');
    app.use(express.static(distDir));
    app.get('*', (_req, res) => {
      res.sendFile(path.join(distDir, 'index.html'));
    });
  }

  app.listen(PORT, '0.0.0.0', () => {
    console.log(`QuantFlow L2 listening on http://localhost:${PORT}`);
  });
}

startServer().catch((err) => {
  console.error('Failed to start server:', err);
  process.exit(1);
});
