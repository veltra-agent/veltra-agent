# Veltra MCP server

It lets Claude, Cursor and other MCP clients read markets, run backtests and manage paper agents on [Veltra](https://veltrahq.xyz). One file, Node 18 or later, no dependencies.

## Set up

**Claude Code**

```bash
claude mcp add veltra -- npx -y github:veltra-agent/veltra-agent
```

**Claude Desktop, Cursor and other clients**

```json
{
  "mcpServers": {
    "veltra": {
      "command": "npx",
      "args": ["-y", "github:veltra-agent/veltra-agent"]
    }
  }
}
```

That is enough for the six tools that read public data. Ask your client "How does BTC look on 4h candles?". It calls `veltra_analyze` and gets figures computed from real candles. This is part of an answer from 20 December 2026:

```json
{
  "coin": "BTC",
  "timeframe": "4h",
  "last_close": 46472,
  "trend": "mixed",
  "rsi14": 53.79,
  "atr_pct": 1.865,
  "adx14": 16.15,
  "note": "Computed from Lighter candles; descriptive only, not a forecast."
}
```

## Add your API key

Strategies, backtests and agents belong to an account, so those tools need a key from [Developers, API keys](https://veltrahq.xyz/developers/api-keys). You make an account by signing in on the site with your wallet.

```bash
claude mcp add veltra -e VELTRA_API_KEY=vlt_... -- npx -y github:veltra-agent/veltra-agent
```

In a JSON config, add `"env": { "VELTRA_API_KEY": "vlt_..." }` next to `args`. Then try:

- "Backtest: buy ETH when RSI is below 30 on 1h candles, 2% stop loss, over 90 days."
- "Rank the five core strategies on BTC, 4h candles, 60 days."
- "Start a paper agent with the best one."

| Variable | Default | Meaning |
|---|---|---|
| `VELTRA_API_KEY` | none | Your key. Only the tools marked "no key" work without it |
| `VELTRA_API_URL` | `https://veltrahq.xyz` | The Veltra address that gets your requests and your key |

## Tools

**Market data, no key**

| Tool | What it does |
|---|---|
| `veltra_markets` | Search the markets: crypto, stocks, ETFs, commodities and pre-IPO |
| `veltra_price` | Price, 24h change, volume and funding of one market |
| `veltra_candles` | Recent candles |
| `veltra_analyze` | Trend, RSI, MACD, Bollinger, ATR and ADX |
| `veltra_models` | The AI models and their prices |
| `veltra_leaderboard` | Paper agents whose owners chose to list them |

**Strategies and backtests**

| Tool | What it does |
|---|---|
| `veltra_create_strategy` | Save a strategy from a sentence |
| `veltra_list_strategies` | Your strategies |
| `veltra_backtest` | Test a strategy on real candles |
| `veltra_showdown` | Rank five strategies at three speeds on the same candles |

**Paper agents**

| Tool | What it does |
|---|---|
| `veltra_start_paper_agent` | Create and start a paper agent |
| `veltra_list_agents`, `veltra_agent_status` | Your agents, and one in detail |
| `veltra_pause_agent`, `veltra_resume_agent`, `veltra_stop_agent` | Control an agent |
| `veltra_portfolio`, `veltra_trade_history` | Your paper portfolio and closed trades |

<details>
<summary><b>Paper memecoin and LP copy agents</b> (switched off on the site for now)</summary>

| Tool | What it does |
|---|---|
| `veltra_trench_overview` | Settings, presets and your agents |
| `veltra_trench_create` | Create a paper agent |
| `veltra_trench_status` | One agent in detail |
| `veltra_trench_action` | Run, pause, change or stop an agent |

</details>

## Safety

- **No live orders.** There is no tool for one. This server cannot start or resume a live agent either, and Veltra's API refuses that to every API key.
- **A live agent can only be read, paused or stopped.** The stop goes through only when the agent holds no position. Otherwise stop it on the website, which tries to close the position.
- **Your key goes to one place:** the address in `VELTRA_API_URL`.

## Tests

Run `npm test` in the root of the repository. The tests use a small stand-in for the API on your computer, so they need no key and no network.
