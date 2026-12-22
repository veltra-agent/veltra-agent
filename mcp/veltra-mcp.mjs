#!/usr/bin/env node
// Veltra MCP server (stdio, JSON-RPC 2.0, no dependencies, Node >= 18).
// Exposes markets, analysis, strategies, backtests, paper agents, paper trench/LP agents and portfolio from a Veltra API.
// Trading tools are paper-only: this server can never create, start or resume a live agent.
// Live agents are read-only here, apart from pause and a stop the API allows only when the agent holds nothing.
//
//   VELTRA_API_URL  default https://veltrahq.xyz
//   VELTRA_API_KEY  an API key from https://veltrahq.xyz/developers/api-keys (needed for account tools)

import { realpathSync } from "node:fs";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const API = (process.env.VELTRA_API_URL || "https://veltrahq.xyz").replace(/\/$/, "");
const KEY = process.env.VELTRA_API_KEY || "";
const PROTOCOL = "2025-06-18";

const DAYS = [7, 30, 90, 180];
const TRENCH_PRESETS = ["sniper", "dip_buy", "smart_money", "degen"];
const TRENCH_ACTIONS = ["run", "pause", "resume", "settings", "close", "write-off", "learn", "reset-paper", "stop"];
const TRENCH_ANY_MODE = ["pause", "stop"]; // the only actions allowed on a live or confirm trench agent
// The API refuses this too. Saying it here saves the call.
const LIVE_ONLY_WEB = "Live agents start and resume only from the web app, with a wallet signature.";
const TRENCH_PAPER_ONLY = "On a live or confirm trench agent MCP can only read, pause and stop (stop is refused while it holds open positions). Run, resume, settings, close, write-off, learn and reset-paper are paper only; use the Veltra web app.";
const TRENCH_SETTINGS = ["strategy", "lp", "model", "provider", "savedWallets", "allowedHooks"];

export const TOOLS = [
  { name: "veltra_markets", description: "Perpetual markets of Lighter on Robinhood Chain (crypto, stocks, ETFs, commodities, pre-IPO) with category, price, 24h change, volume, funding and highest leverage. A null number is unknown, not zero.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, limit: { type: "integer", minimum: 1, maximum: 100 } } }, key: false },
  { name: "veltra_price", description: "Latest price and 24h stats for one market, by its plain name, e.g. BTC or TSLA.",
    inputSchema: { type: "object", properties: { coin: { type: "string" } }, required: ["coin"] }, key: false },
  { name: "veltra_candles", description: "Recent OHLCV candles for a market. No market on Lighter has candles from before 2026-06-26.",
    inputSchema: { type: "object", properties: { coin: { type: "string" }, interval: { type: "string", enum: ["1m", "5m", "15m", "30m", "1h", "4h", "12h", "1d", "1w"] }, bars: { type: "integer", minimum: 10, maximum: 500 } }, required: ["coin"] }, key: false },
  { name: "veltra_analyze", description: "Technical snapshot computed from real candles (trend, RSI, MACD, Bollinger, ATR, ADX). Descriptive, not a forecast.",
    inputSchema: { type: "object", properties: { coin: { type: "string" }, timeframe: { type: "string", enum: ["15m", "1h", "4h", "1d"] } }, required: ["coin"] }, key: false },
  { name: "veltra_models", description: "AI models in the catalog with list prices and whether they are usable on this server.",
    inputSchema: { type: "object", properties: { query: { type: "string" } } }, key: false },
  { name: "veltra_list_strategies", description: "Your saved strategies.", inputSchema: { type: "object", properties: {} }, key: true },
  { name: "veltra_create_strategy", description: "Save a strategy from one sentence (e.g. 'RSI below 30 on ETH 4h, 2% stop loss') or a definition object.",
    inputSchema: { type: "object", properties: { name: { type: "string" }, text: { type: "string" }, definition: { type: "object" } } }, key: true },
  { name: "veltra_backtest", description: "Backtest a sentence, a definition or a saved strategy on real historical candles; waits for the result. One test covers at most 5,000 candles, and it starts once the market has enough candles for the indicators. Before a market opened on Robinhood Chain (2026-06-26 or later) the prices and funding are those of Lighter's main exchange (BTC: from January 2025), and the warnings say so. Hourly funding is counted. Costs without other settings: fee 0%, slippage 0.05% for each fill.",
    inputSchema: { type: "object", properties: { text: { type: "string" }, definition: { type: "object" }, strategy_id: { type: "string" }, days: { type: "integer", enum: DAYS } } }, key: true },
  { name: "veltra_showdown", description: "Run the five core strategies at three speeds each (15 variants) on the same real candles and rank them by return. Nothing is saved.",
    inputSchema: { type: "object", properties: { coin: { type: "string" }, timeframe: { type: "string", enum: ["15m", "1h", "4h", "1d"] }, days: { type: "integer", minimum: 1, maximum: 365 }, stop_loss_pct: { type: "number", minimum: 0, maximum: 90 } }, required: ["coin"] }, key: true },
  { name: "veltra_leaderboard", description: "Public leaderboard of paper agents their owners chose to list (pseudonymous). Simulated results.",
    inputSchema: { type: "object", properties: { limit: { type: "integer", minimum: 1, maximum: 100 } } } },
  { name: "veltra_list_agents", description: "Your agents with status, mode, market, equity and return. A live agent's numbers are its own (its live budget plus its PnL, without funding payments), and live agents are read-only here apart from pause and a stop when they hold nothing: MCP can pause and stop them, and cannot start, resume, change or trade them.", inputSchema: { type: "object", properties: {} }, key: true },
  { name: "veltra_agent_status", description: "One agent: settings, position, recent log and decisions. For a live agent: its own equity and PnL from its live budget (funding payments excluded), its network, and an account error when its account cannot be read. A null number is unknown, not zero. Read-only for live agents.",
    inputSchema: { type: "object", properties: { agent_id: { type: "string" } }, required: ["agent_id"] }, key: true },
  { name: "veltra_portfolio", description: "Paper portfolio overview: equity, PnL, positions, allocation. Equity is null while the price of an open position is unknown.", inputSchema: { type: "object", properties: {} }, key: true },
  { name: "veltra_trade_history", description: "Closed trades, newest first. kind says paper (virtual money) or live (real money of a live agent): never add the two up. fees null means not known yet, and pnl leaves it out.",
    inputSchema: { type: "object", properties: { limit: { type: "integer", minimum: 1, maximum: 200 } } }, key: true },
  { name: "veltra_start_paper_agent", description: "Create and start a PAPER agent (virtual money, live prices) from a strategy_id, sentence or definition.",
    inputSchema: { type: "object", properties: { name: { type: "string" }, strategy_id: { type: "string" }, text: { type: "string" }, definition: { type: "object" }, initial_capital: { type: "number", minimum: 100, maximum: 1000000 } }, required: ["name"] }, key: true },
  { name: "veltra_pause_agent", description: "Pause an agent: no new trades; an open position keeps its stop loss and take profit. A live agent's position stays open on Lighter (or in the vault); nothing is sent.",
    inputSchema: { type: "object", properties: { agent_id: { type: "string" } }, required: ["agent_id"] }, key: true },
  { name: "veltra_resume_agent", description: "Resume a paused PAPER agent. Live agents resume only from the web app, with a wallet signature.",
    inputSchema: { type: "object", properties: { agent_id: { type: "string" } }, required: ["agent_id"] }, key: true },
  { name: "veltra_stop_agent", description: "Stop an agent. A paper agent stops and its paper position is closed. A LIVE agent stops only when it holds no position and every order it sent has settled; otherwise the server refuses and nothing is sent. This tool cannot close a live position, settle a live order or cancel one: tell the user to stop the agent from the Veltra web app, which tries to close the position and says if any is left open, or to pause it here.",
    inputSchema: { type: "object", properties: { agent_id: { type: "string" } }, required: ["agent_id"] }, key: true },
  { name: "veltra_trench_overview", description: "Paper memecoin (trench) and LP copy agents on Robinhood Chain, overview: whether trench_agents is enabled, presets, preset table, LP defaults, known hooks, pool feed status (GeckoTerminal) and your agents. Paper only through MCP; token holder numbers are heuristic estimates, not verdicts.",
    inputSchema: { type: "object", properties: {} }, key: true },
  { name: "veltra_trench_create", description: "Create a PAPER memecoin (trench) or LP copy agent on Robinhood Chain (virtual ETH, paper only, never live). Choose kind ('trench' or 'lp'), name, and optional preset ('sniper', 'dip_buy', 'smart_money', 'degen'), strategy, lp settings, model, provider, savedWallets (at least one required for 'lp') or allowedHooks. Amounts are in ETH. How much of a pool's liquidity must be proven locked is min_locked_liquidity_pct in strategy and minLockedLiquidityPct in lp (0 to 100, 0 is off); locked liquidity does not stop a price crash. Paper only; token holder numbers used by filters are heuristic estimates.",
    inputSchema: { type: "object", properties: {
      kind: { type: "string", enum: ["trench", "lp"] },
      name: { type: "string" },
      preset: { type: "string", enum: TRENCH_PRESETS },
      strategy: { type: "object" },
      lp: { type: "object" },
      model: { type: "string" },
      provider: { type: "string" },
      savedWallets: { type: "array", items: { type: "object", properties: { label: { type: "string" }, address: { type: "string" } }, required: ["label", "address"] } },
      allowedHooks: { type: "array", items: { type: "string" } },
    }, required: ["name"] }, key: true },
  { name: "veltra_trench_status", description: "Inspect one trench or LP agent: agent summary, strategy or LP settings, saved wallets, allowed hooks, last-run candidates, recent decisions, open and closed positions, LP signals/positions, recent log and lessons. Paper-only control through MCP; token holder numbers carry estimate: true and are heuristic estimates, not verdicts.",
    inputSchema: { type: "object", properties: { agent_id: { type: "string" } }, required: ["agent_id"] }, key: true },
  { name: "veltra_trench_action", description: "Control a trench or LP agent: run a cycle now, pause, resume, stop (409 while it holds open positions), update settings (strategy, lp, model with its provider, savedWallets, allowedHooks), close one paper position, write-off one stuck paper position (one that cannot be sold: closed at what it really returned, its tokens kept on record and never priced; reset-paper needs none left), trigger learn, or reset-paper. On a live or confirm agent only pause and stop are allowed; everything else is refused (never starts, resumes or runs a live agent and never places, closes or cancels a live order); token holder numbers are heuristic estimates.",
    inputSchema: { type: "object", properties: {
      agent_id: { type: "string" },
      action: { type: "string", enum: TRENCH_ACTIONS },
      position: { type: "string" },
      strategy: { type: "object" },
      lp: { type: "object" },
      model: { type: "string" },
      provider: { type: "string" },
      savedWallets: { type: "array", items: { type: "object", properties: { label: { type: "string" }, address: { type: "string" } }, required: ["label", "address"] } },
      allowedHooks: { type: "array", items: { type: "string" } },
    }, required: ["agent_id", "action"] }, key: true },
];

class ToolError extends Error {}

async function api(path, { method = "GET", body, auth = true } = {}) {
  const headers = { "Content-Type": "application/json", "User-Agent": "veltra-mcp/0.1" };
  if (auth) {
    if (!KEY) throw new ToolError("This tool needs VELTRA_API_KEY. Create a key at https://veltrahq.xyz/developers/api-keys.");
    headers.Authorization = `Bearer ${KEY}`;
  }
  let res;
  try {
    res = await fetch(API + path, { method, headers, body: body ? JSON.stringify(body) : undefined, signal: AbortSignal.timeout(60_000) });
  } catch (e) {
    throw new ToolError(`Cannot reach the Veltra API at ${API}: ${e.message}`);
  }
  const text = await res.text();
  let data;
  try { data = text ? JSON.parse(text) : {}; } catch { data = { raw: text.slice(0, 500) }; }
  if (!res.ok) {
    const d = data.detail;
    throw new ToolError(`API ${res.status}: ${typeof d === "string" ? d : JSON.stringify(d ?? data).slice(0, 800)}`);
  }
  return data;
}

const ID = /^[a-f0-9]{32}$/;
function needId(id) { if (!ID.test(String(id || ""))) throw new ToolError("agent_id must be a 32-character id"); return id; }

async function definitionFrom(args) {
  if (args.definition) return args.definition;
  if (args.text) return (await api("/api/strategies/parse", { method: "POST", body: { text: String(args.text).slice(0, 2000), mode: "rules" } })).definition;
  return null;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export async function callTool(name, args = {}) {
  switch (name) {
    case "veltra_markets": {
      const q = new URLSearchParams({ q: String(args.query || ""), limit: String(Math.min(args.limit || 20, 100)) });
      const d = await api(`/api/markets?${q}`, { auth: false });
      return d.markets.map(({ coin, category, mark_price, change_24h_pct, volume_24h_usd, funding_rate, max_leverage }) => ({ coin, category, mark_price, change_24h_pct, volume_24h_usd, funding_rate, max_leverage }));
    }
    case "veltra_price": return api(`/api/markets/${encodeURIComponent(args.coin)}`, { auth: false });
    case "veltra_candles": {
      const q = new URLSearchParams({ interval: args.interval || "1h", bars: String(args.bars || 100) });
      return api(`/api/markets/${encodeURIComponent(args.coin)}/candles?${q}`, { auth: false });
    }
    case "veltra_analyze": return api(`/api/markets/${encodeURIComponent(args.coin)}/analysis?timeframe=${args.timeframe || "1h"}`, { auth: false });
    case "veltra_models": {
      const d = await api(`/api/models?featured=true&q=${encodeURIComponent(args.query || "")}`, { auth: false });
      return d.models.slice(0, 80).map(({ id, name, maker, prompt_price_per_mtok, completion_price_per_mtok, available }) => ({ id, name, maker, prompt_price_per_mtok, completion_price_per_mtok, available }));
    }
    case "veltra_list_strategies": return (await api("/api/strategies")).strategies.map(({ id, name, latest_version, explanation }) => ({ id, name, latest_version, explanation }));
    case "veltra_create_strategy": {
      const definition = await definitionFrom(args);
      if (!definition) throw new ToolError("Send text or a definition.");
      return api("/api/strategies", { method: "POST", body: { name: String(args.name || "MCP strategy").slice(0, 120), definition, source: args.text ? "ai" : "manual" } });
    }
    case "veltra_backtest": {
      const days = DAYS.includes(args.days) ? args.days : 30;
      const body = { days };
      if (args.strategy_id) body.strategy_id = args.strategy_id;
      else {
        const def = await definitionFrom(args);
        if (!def) throw new ToolError("Send text, a definition or a strategy_id.");
        body.definition = def;
      }
      const { id } = await api("/api/backtests", { method: "POST", body });
      for (let i = 0; i < 90; i++) {
        const j = await api(`/api/backtests/${id}`);
        if (j.status === "done") return { id, data: j.data_info, metrics: Object.fromEntries(Object.entries(j.metrics || {}).filter(([, v]) => typeof v !== "object" || v === null)), explanation: j.explanation, last_trades: (j.trades || []).slice(-5) };
        if (j.status === "failed") throw new ToolError(`Backtest failed: ${j.error}`);
        await sleep(1000);
      }
      throw new ToolError(`Backtest ${id} is still running; check it later in the app.`);
    }
    case "veltra_showdown": {
      const body = { coin: String(args.coin), timeframe: args.timeframe || "1h", days: Math.min(Math.max(args.days || 30, 1), 365), risk: { stop_loss_pct: args.stop_loss_pct ?? 0 } };
      const j = await api("/api/strategies/showdown", { method: "POST", body });
      return { coin: j.coin, timeframe: j.timeframe, period: j.period, buy_hold_return_pct: j.buy_hold_return_pct, warnings: j.warnings,
        ranking: j.rows.map(({ name, speed, signal, metrics, steady }) => ({ name, speed, signal, steady, ...metrics })) };
    }
    case "veltra_leaderboard": return api(`/api/public/leaderboard?limit=${Math.min(args.limit || 25, 100)}`, { auth: false });
    case "veltra_list_agents": return (await api("/api/agents")).agents.map(({ id, name, status, mode, coin, timeframe, account, position, live, last_log }) => ({ id, name, status, mode, coin, timeframe, equity: account?.equity, return_pct: account?.return_pct, ...(account?.error ? { account_error: account.error } : {}), position, ...(live ? { live: { read_only: true, ...live } } : {}), last_log: last_log?.message }));
    case "veltra_agent_status": {
      const id = needId(args.agent_id);
      const [a, logs, dec] = await Promise.all([api(`/api/agents/${id}`), api(`/api/agents/${id}/logs?limit=10`), api(`/api/agents/${id}/decisions?limit=5`)]);
      return { ...a, recent_logs: logs.logs.map((l) => `${l.created_at} [${l.level}] ${l.message}`), recent_decisions: dec.decisions.map(({ candle_time, status, action, risk, ai }) => ({ candle_time, status, action, risk: risk?.reasons, ai: ai?.reason })) };
    }
    case "veltra_portfolio": return api("/api/portfolio/overview");
    case "veltra_trade_history": return (await api(`/api/paper/trades?limit=${Math.min(args.limit || 50, 200)}`)).trades;
    case "veltra_start_paper_agent": {
      const body = { name: String(args.name).slice(0, 80), mode: "paper" };
      if (args.strategy_id && !args.definition && !args.text) body.strategy_id = args.strategy_id;
      else {
        const definition = await definitionFrom(args);
        if (!definition) throw new ToolError("Send strategy_id, text or a definition.");
        body.config = { definition, initial_capital: args.initial_capital || 10000 };
      }
      const a = await api("/api/agents", { method: "POST", body });
      if (a.mode !== "paper") throw new ToolError("refusing: not a paper agent");
      return api(`/api/agents/${a.id}/start`, { method: "POST", body: {} });
    }
    case "veltra_pause_agent": return api(`/api/agents/${needId(args.agent_id)}/pause`, { method: "POST", body: {} });
    case "veltra_resume_agent": {
      const id = needId(args.agent_id);
      const a = await api(`/api/agents/${id}`);
      if (a.mode !== "paper") throw new ToolError(LIVE_ONLY_WEB);
      return api(`/api/agents/${id}/resume`, { method: "POST", body: {} });
    }
    case "veltra_stop_agent": return api(`/api/agents/${needId(args.agent_id)}/stop`, { method: "POST", body: {} });
    case "veltra_trench_overview": return api("/api/trench");
    case "veltra_trench_create": {
      if ("mode" in args && args.mode !== undefined) throw new ToolError("Trench agents created through MCP are paper only; omit mode.");
      const name = String(args.name || "").trim().slice(0, 80);
      if (!name) throw new ToolError("name is required");
      const kind = args.kind ?? "trench";
      if (kind !== "trench" && kind !== "lp") throw new ToolError("kind must be 'trench' or 'lp'");
      if (args.preset !== undefined && !TRENCH_PRESETS.includes(args.preset)) throw new ToolError(`preset must be one of: ${TRENCH_PRESETS.join(", ")}`);
      const body = { kind, name };
      for (const k of ["preset", "strategy", "lp", "model", "provider", "savedWallets", "allowedHooks"]) {
        if (args[k] !== undefined) body[k] = args[k];
      }
      const created = await api("/api/trench", { method: "POST", body });
      const mode = created?.mode ?? created?.agent?.mode;
      if (mode !== "paper") throw new ToolError("refusing: not a paper agent");
      return created;
    }
    case "veltra_trench_status": return api(`/api/trench/${needId(args.agent_id)}`);
    case "veltra_trench_action": {
      const id = needId(args.agent_id);
      const action = String(args.action || "");
      if (!TRENCH_ACTIONS.includes(action)) throw new ToolError(`action must be one of: ${TRENCH_ACTIONS.join(", ")}`);
      const cur = await api(`/api/trench/${id}`);
      const mode = cur?.agent?.mode ?? cur?.mode;
      if (mode !== "paper" && !TRENCH_ANY_MODE.includes(action)) throw new ToolError(TRENCH_PAPER_ONLY);
      const body = { action };
      if (action === "close" || action === "write-off") {
        if (!args.position || typeof args.position !== "string") throw new ToolError(`${action} requires position`);
        body.position = args.position;
      } else if (action === "settings") {
        for (const k of TRENCH_SETTINGS) {
          if (args[k] !== undefined) body[k] = args[k];
        }
      }
      return api(`/api/trench/${id}`, { method: "PATCH", body });
    }
    default: throw new ToolError(`unknown tool ${name}`);
  }
}

function reply(id, result) { process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n"); }
function fail(id, code, message) { process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id, error: { code, message } }) + "\n"); }

export async function handle(msg) {
  const { id, method, params } = msg;
  if (method === "initialize") {
    return reply(id, { protocolVersion: params?.protocolVersion || PROTOCOL, capabilities: { tools: {} },
      serverInfo: { name: "veltra", version: "0.2.0" },
      instructions: "Veltra trading tools. Trading is paper-only through MCP; live agents can be read, paused, and stopped only when they hold nothing. Trench and LP tools are paper-only and their token holder figures are heuristic estimates. A null number is unknown, never zero. Backtest before launching an agent and show the result against buy-and-hold. Past results do not predict future results." });
  }
  if (method === "notifications/initialized" || method?.startsWith("notifications/")) return;
  if (method === "ping") return reply(id, {});
  if (method === "tools/list") return reply(id, { tools: TOOLS.map(({ name, description, inputSchema }) => ({ name, description, inputSchema })) });
  if (method === "tools/call") {
    const name = params?.name;
    if (!TOOLS.find((t) => t.name === name)) return fail(id, -32602, `unknown tool ${name}`);
    try {
      const out = await callTool(name, params?.arguments || {});
      return reply(id, { content: [{ type: "text", text: JSON.stringify(out, null, 2).slice(0, 60_000) }] });
    } catch (e) {
      return reply(id, { isError: true, content: [{ type: "text", text: e instanceof ToolError ? e.message : `Unexpected error: ${e.message}` }] });
    }
  }
  if (id !== undefined) fail(id, -32601, `method not found: ${method}`);
}

// npx starts this file through a link with another name, so compare the real paths.
if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  const rl = createInterface({ input: process.stdin });
  rl.on("line", async (line) => {
    if (!line.trim()) return;
    let msg;
    try { msg = JSON.parse(line); } catch { return fail(null, -32700, "parse error"); }
    await handle(msg);
  });
}
