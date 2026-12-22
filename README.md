<h1 align="center">Veltra</h1>

<p align="center"><b>Build the trade in paper first.</b></p>

<p align="center">
AI trading agents you can test before you trust them, on Robinhood Chain.<br>
Write the strategy in one sentence, backtest it on real prices from Lighter,<br>
then let an agent run it with paper money.
</p>

<p align="center">
<a href="https://veltrahq.xyz">Website</a> ·
<a href="https://veltrahq.xyz/docs">Docs</a> ·
<a href="https://x.com/veltra_agent">X</a> ·
<a href="#mcp-server">MCP</a> ·
<a href="#the-veltra-api">API</a> ·
<a href="#nine-checks-on-every-swap">The checks</a> ·
<a href="#verify-it-yourself">Verify it yourself</a>
</p>

<p align="center">
<a href="https://github.com/veltra-agent/veltra-agent/actions/workflows/ci.yml"><img alt="Tests" src="https://github.com/veltra-agent/veltra-agent/actions/workflows/ci.yml/badge.svg?branch=main"></a>
<img alt="MIT license" src="https://img.shields.io/badge/license-MIT-16306b">
<img alt="Solidity 0.8.24" src="https://img.shields.io/badge/solidity-0.8.24-16306b">
<img alt="Robinhood Chain 4663" src="https://img.shields.io/badge/Robinhood_Chain-4663-16306b">
<a href="#who-can-do-what"><img alt="Vault withdrawals: owner only" src="https://img.shields.io/badge/vault_withdrawals-owner_only-16306b"></a>
</p>

<p align="center">
<a href="https://codespaces.new/veltra-agent/veltra-agent"><img alt="Open in GitHub Codespaces" src="https://github.com/codespaces/badge.svg"></a>
</p>

<p align="center"><a href="https://veltrahq.xyz"><img src="assets/banner.jpg" alt="Veltra. Build the trade in paper first." width="100%"></a></p>

<p align="center">
<b>Where Veltra stands, 22 December 2026</b><br>
Online: market data, backtests, paper trading, paper agents, MCP, and live trading on Lighter's exchange on Robinhood Chain.<br>
The first live orders went through on 21 December 2026. New accounts are open.<br>
Live orders and live agents start only in the web app, with your wallet's signature. API keys and MCP stay on paper.<br>
On Robinhood Chain since 21 December 2026: the trading vault and LP vault contracts below. Creating a vault on the site stays switched off for now.
</p>

<p align="center">
Only your own wallet can withdraw from your vault. There is no upgrade path and no fee in the contracts.<br>
454 contract tests run on every push, and you can <a href="#verify-it-yourself">run them yourself</a>.<br>
<sub><a href="#security">What has been checked so far</a> · Veltra has no token.</sub>
</p>

<details>
<summary><b>Contents</b></summary>

- [Why a vault](#why-a-vault)
- [Who can do what](#who-can-do-what)
- [The life of one trade](#the-life-of-one-trade)
- [Nine checks on every swap](#nine-checks-on-every-swap)
- [Prices from Chainlink](#prices-from-chainlink)
- [LP vault](#lp-vault)
- [Memecoin vault](#memecoin-vault)
- [What the app does](#what-the-app-does)
- [Screenshots](#screenshots)
- [Markets](#markets)
- [Deployments](#deployments)
- [Verify it yourself](#verify-it-yourself)
- [Quick start](#quick-start)
- [The Veltra API](#the-veltra-api)
- [MCP server](#mcp-server)
- [Agent skills](#agent-skills)
- [Repository map](#repository-map)
- [FAQ](#faq)
- [Security](#security)
- [Risk](#risk)
- [License](#license)

</details>

## Why a vault

An agent that trades for you needs the right to trade. It does not need the right to take your money out. `VeltraVault` separates the two: the agent's key can call one function, `swap`, and the contract decides whether that swap is allowed.

| | Your private key in a bot | Veltra's vault |
|---|---|---|
| Who can withdraw | Whoever has the key | Only the owner's wallet |
| What can be traded | Anything | Two listed tokens, through one pinned pool |
| Worst price accepted | None | The Chainlink price minus your slippage limit, at most 5% |
| How much can be bought | Everything | Up to your limit in any 24 hours |
| How to stop it | Move the money in time | Pause, or remove the agent's key, in one transaction |

The vault limits the damage a bad strategy or a stolen agent key can do. It does not make a strategy profitable.

## Who can do what

Each user creates one `VeltraVault` through the `VeltraVaultFactory`. The **owner** is the user's wallet. The **operator** is the key of that user's agent. The **admin** deployed the factory.

| Action | Owner | Operator | Factory admin | Anyone else |
|---|:---:|:---:|:---:|:---:|
| Withdraw any token, also while paused | ✅ | ❌ | ❌ | ❌ |
| Pause or resume the operator | ✅ | ❌ | ❌ | ❌ |
| Replace or remove the operator | ✅ | ❌ | ❌ | ❌ |
| Set the slippage limit and the daily limit | ✅ | ❌ | ❌ | ❌ |
| Stop a token or an adapter for good | ✅ | ❌ | ❌ | ❌ |
| Swap between USDG and a listed token, within the limits | ❌ | ✅ | ❌ | ❌ |
| Change the cap above which operators may not buy | ❌ | ❌ | ✅ | ❌ |
| Choose the default operator of *new* vaults | ❌ | ❌ | ✅ | ❌ |
| Add a token, a price feed or an adapter | ❌ | ❌ | ❌ | ❌ |

The lists are fixed when the factory is deployed. There is no proxy, no upgrade path and no fee in the contracts.

## The life of one trade

```mermaid
sequenceDiagram
    autonumber
    participant S as Strategy
    participant R as Risk checks (server)
    participant AI as AI review (optional)
    participant K as Agent key
    participant V as VeltraVault
    participant C as Chainlink
    participant U as Uniswap V3 pool
    S->>R: candle closed, buy ETH
    R->>AI: the order passes the user's limits
    AI-->>K: go or skip, it cannot change the order
    K->>V: swap(adapter, USDG, WETH, amount, floor, reasonHash)
    V->>C: ETH and USDG prices, fresh?
    C-->>V: prices
    V->>V: cap, daily limit, lowest output
    V->>U: swap through the pinned adapter
    U-->>V: WETH
    V->>V: compare the balances before and after
    V-->>K: Swapped event with reasonHash
```

`reasonHash` is the hash of the agent's log entry for the trade, so each swap on the chain points to the reason behind it. AI review is asked only before a position opens. Exits never wait for it.

## Nine checks on every swap

All of them are in [`VeltraVault.swap`](contracts/src/VeltraVault.sol). When one fails, the transaction reverts and nothing moves.

| # | Check | Reverts with |
|---|---|---|
| 1 | The caller is the operator, and the vault is not paused | `NotOperator`, `IsPaused` |
| 2 | The swap names a reason and an amount | `MissingReason`, `ZeroAmount` |
| 3 | The adapter is on the list | `AdapterNotAllowed` |
| 4 | Exactly one side is USDG, and both tokens are listed and enabled | `PairNotAllowed`, `TokenNotAllowed` |
| 5 | For a buy: the vault is worth no more than the cap | `AboveBetaCap` |
| 6 | Both Chainlink prices are valid and recent | `BadOraclePrice`, `StaleOraclePrice`, `UntrustedOracleTimestamp` |
| 7 | For a buy: it fits in what is left of the 24 hour limit | `DailyLimitExceeded` |
| 8 | The output is at least the Chainlink value minus the slippage limit | `InsufficientOutput` |
| 9 | The vault's own balances moved by the right amounts | `BadBalanceChange` |

The operator can raise the floor in check 8, never lower it. Checks 5 and 7 apply to buys only, because neither limit should block a sale back into USDG.

## Prices from Chainlink

The vault reads the ETH/USD and USDG/USD feeds on Robinhood Chain. It refuses a price older than 25 hours, and it refuses a feed that stamps every answer with the current second, because such a feed can never look old. If it cannot price a token it holds, buying stops. Withdrawing needs no price.

25 hours is long. A feed may go a day without an update while the price barely moves, so a shorter limit would stop the vault for no reason. It also means that a feed which stops during a fast market is trusted for up to 25 hours.

## LP vault

[`VeltraLPVault`](contracts/src/lp/VeltraLPVault.sol) holds one liquidity position in the main ETH/USDG pool on Uniswap V3. The agent may move the price range. It cannot take anything out.

| | Owner | Operator | Anyone else |
|---|:---:|:---:|:---:|
| Deposit | ✅ | ❌ | ❌ |
| Move the range | ✅ | ✅ at least 15 minutes apart, within the owner's width limits | ❌ |
| Close the position and withdraw, also while paused | ✅ | ❌ | ❌ |
| Pause, change limits, replace the operator | ✅ | ❌ | ❌ |

A move is refused when the pool's price is too far from its own time-weighted average, or when the position would lose more than 1% of its value in that move. The operator also has a loss budget for each 24 hour window, 2% by default.

## Memecoin vault

[`VeltraTrenchVault`](contracts/src/trench/VeltraTrenchVault.sol) holds ETH for an agent that trades new tokens in Uniswap V3 and v4 pools. New tokens have no Chainlink price, so its guards are weaker than the trading vault's: a limit per trade and per 24 hours, a sell floor taken from the pool itself, and a pool that is fixed at the first buy of each token.

Before a buy, [`VeltraProbe`](contracts/src/trench/VeltraProbe.sol) simulates buying the token and selling it back. Nothing is sent to the chain. A token that passes can still become impossible to sell later.

## What the app does

The website, the server and the agents' code are not in this repository. This is what they do.

```mermaid
flowchart LR
    A["One sentence<br/>Buy ETH on 4h when RSI drops below 35"] --> B["Rules you can read<br/>and edit"]
    B --> C["Backtest<br/>on Lighter's candles"]
    C --> D["Paper agent<br/>live prices, virtual money"]
    D -->|"you sign in your wallet"| E["Live agent<br/>on Lighter"]
    D -.->|"switched off for now"| F["Live agent<br/>in your own vault"]
```

- **Strategies from a sentence.** A rule parser turns your words into settings you can check and change. It needs no AI model.
- **Backtests next to buying and holding.** Orders fill at the next candle's open, with slippage. Every result shows the return, the return of just holding, the largest drop and the number of trades.
- **Compare 15 variants.** Five strategies at three speeds on the same candles, ranked, including the ones that lose.
- **Paper agents.** An agent decides once for each closed candle. You can pause it, stop it, and read why it did or did not trade.
- **Limits before every order.** Position size, leverage, stop loss, daily loss and drawdown are checked by the server each time. AI can only approve or skip an order.
- **Paper trading by hand.** Chart, order book, market, limit and stop orders.
- **Live trading on Lighter.** Your own account on Lighter's exchange, through a key you approve in your wallet and that Lighter limits to the markets you choose. The server checks every live order against your limits before it goes out.
- **AI chat.** Free models through OpenRouter, and paid models through your own Orbio account, which you top up yourself. The chat has market data tools. A trade that the chat suggests is placed only after you confirm it.

## Screenshots

| Home | New agent |
|---|---|
| <img src="assets/home.jpg" alt="The Veltra home page" width="100%"> | <img src="assets/agent.png" alt="A sentence turned into an agent's rules" width="100%"> |
| **Backtest** | **Trade on paper** |
| <img src="assets/backtest.png" alt="A backtest: the strategy's equity against buying and holding BTC" width="100%"> | <img src="assets/trade.png" alt="The trade page with chart, order book and order form" width="100%"> |

<p align="center"><img src="assets/showdown.png" alt="Fifteen strategy variants ranked on the same BTC candles" width="85%"></p>

<p align="center"><sub>BTC on 1h candles, 90 days to 20 December 2026. All 15 variants lost money. Holding BTC lost 45.17%.</sub></p>

## Markets

**Paper trading and backtests** use the markets of [Lighter](https://lighter.xyz) on Robinhood Chain. On 20 December 2026 there were 81: 40 stocks, 29 crypto, 6 ETFs, 5 commodities and 1 pre-IPO. Price history on Robinhood Chain begins on 26 June 2026. A backtest can start earlier: it then uses the prices and funding of Lighter's main exchange (BTC: from January 2025), and the result says so.

**The trading vault** is built for one pair. The addresses are in [`deployments/robinhood.json`](deployments/robinhood.json).

| Token | Address | Price | Refused when older than |
|---|---|---|---|
| **USDG** | [`0x5fc5…d168`](https://robinhoodchain.blockscout.com/address/0x5fc5360D0400a0Fd4f2af552ADD042D716F1d168) | Chainlink USDG/USD | 25 h |
| **WETH** | [`0x0Bd7…AD73`](https://robinhoodchain.blockscout.com/address/0x0Bd7D308f8E1639FAb988df18A8011f41EAcAD73) | Chainlink ETH/USD | 25 h |

Swaps go through the [0.01% WETH/USDG pool](https://robinhoodchain.blockscout.com/address/0x52e65b17fb6e5ba00ed806f37afcd2daa50271ca) on Uniswap V3.

## Deployments

Robinhood Chain (4663), deployed on 21 December 2026:

| Contract | Address | Source |
|---|---|---|
| `VeltraVaultFactory` | [`0x0ef9fa99Ad86C13Be0346fa704D84925879D8806`](https://robinhoodchain.blockscout.com/address/0x0ef9fa99Ad86C13Be0346fa704D84925879D8806) | [verified](https://repo.sourcify.dev/4663/0x0ef9fa99Ad86C13Be0346fa704D84925879D8806) |
| `UniswapV3Adapter` | [`0xFCaaf33cbae54fb230E3E171B1e0232438B0d6E9`](https://robinhoodchain.blockscout.com/address/0xFCaaf33cbae54fb230E3E171B1e0232438B0d6E9) | [verified](https://repo.sourcify.dev/4663/0xFCaaf33cbae54fb230E3E171B1e0232438B0d6E9) |
| `VeltraLPVaultFactory` | [`0x914686Cb40931300d2D5C747292dd462C1c697fB`](https://robinhoodchain.blockscout.com/address/0x914686Cb40931300d2D5C747292dd462C1c697fB) | [verified](https://repo.sourcify.dev/4663/0x914686Cb40931300d2D5C747292dd462C1c697fB) |
| `VeltraTrenchFactory` | Not deployed | |

Sourcify compiled the source in this repository and got the same bytecode as on the chain. Both factories have a cap of $1,000 and no default operator. Each vault is created by its owner and names its own operator.

Any other address that claims to be Veltra's is not ours, and Veltra has no token. New addresses appear in this table first, and in [`deployments/robinhood.json`](deployments/robinhood.json).

## Verify it yourself

1. **Read the rules.** [`VeltraVault.sol`](contracts/src/VeltraVault.sol) is one file of about 440 lines. Search it for `onlyOperator`: one function has it, `swap`. Search for `safeTransfer(`: one function sends tokens to an address of its caller's choice, `withdraw`, and it is `onlyOwner`. In a swap, the adapter may take exactly the amount of that swap.
2. **Run the tests.** `forge test` runs unit, fuzz and invariant tests against mock tokens, pools and feeds.
3. **Try the real pools.** The fork tests run the vaults against a local copy of Robinhood Chain with the real tokens, pools and Chainlink feeds. They send nothing. CI does not run them, because they need a Robinhood Chain RPC address of your own. See [contracts/README.md](contracts/README.md#fork-tests).
4. **Compare the ABIs.** `node contracts/script/export-abi.mjs --check` fails when `abi/` differs from the source. CI runs it on every push.

What the tests cover:

| Unit, fuzz and invariant tests | Fork tests on Robinhood Chain's state |
|---|---|
| Only the owner withdraws, also while paused | Buy and sell in the real WETH/USDG pool, above the Chainlink floor |
| Only the operator swaps, and only listed pairs | A pool price 2% away from Chainlink is refused |
| No 24 hour period goes over the buy limit | An old price stops the operator, not the owner |
| Output never below the floor, for random prices and sizes | The LP vault's whole life, from deposit to withdrawal |
| Old, broken and fake prices are refused | The memecoin vault's trades in real V3 and v4 pools |
| Malicious adapters and reentrancy fail | |

## Quick start

**In the browser:** press **Open in GitHub Codespaces** above. The container installs Node and Foundry and builds the contracts.

**On your computer**, with Node 18 or later and [Foundry](https://getfoundry.sh):

```bash
git clone https://github.com/veltra-agent/veltra-agent.git veltra
cd veltra
npm test                # the MCP server; nothing to install

cd contracts
forge install foundry-rs/forge-std@v1.17.0 --no-git
forge test              # the contracts
```

To try a vault with mock tokens on a local chain, see [contracts/README.md](contracts/README.md#a-local-chain).

## The Veltra API

The site's API answers public market data without a key:

```bash
curl "https://veltrahq.xyz/api/markets?q=BTC"
curl "https://veltrahq.xyz/api/markets/BTC/analysis?timeframe=4h"
```

| | |
|---|---|
| Base URL | `https://veltrahq.xyz/api` |
| Auth | `Authorization: Bearer vlt_...`, from [Developers, API keys](https://veltrahq.xyz/developers/api-keys) |
| Read a strategy from a sentence | `POST /strategies/parse` |
| Backtest | `POST /backtests`, then `GET /backtests/{id}` |
| Paper agents | `POST /agents`, `POST /agents/{id}/start` |

An API key trades with paper money only. The [docs](https://veltrahq.xyz/docs) describe the rest.

## MCP server

Use Veltra from Claude, Cursor or another MCP client. This repository is the server: Node 18 or later, no dependencies.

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

Claude Code: `claude mcp add veltra -- npx -y github:veltra-agent/veltra-agent`

Then ask your client something like "How does BTC look on 4h candles?". Six of the 22 tools work without a key. The server has no tool for a live order. All tools and settings are in [mcp/README.md](mcp/README.md).

## Agent skills

Two instruction files teach an AI agent to use Veltra over plain HTTP, including what it must never do or claim:

- [`veltra-paper-agent`](skills/veltra-paper-agent/SKILL.md): research a market, backtest a strategy and run it on paper
- [`veltra-trench-agent`](skills/veltra-trench-agent/SKILL.md): paper agents for memecoins and LP copying (switched off on the site for now)

For Claude Code, copy a folder to `~/.claude/skills/`.

## Repository map

| Path | What it holds |
|---|---|
| `contracts/src/` | `VeltraVault`, its factory and the Uniswap V3 adapter |
| `contracts/src/lp/` | The LP vault and its factory |
| `contracts/src/trench/` | The memecoin vault, its factory and the sell-back probe |
| `contracts/script/` | Deploy scripts and the ABI export |
| `contracts/test/` | Unit, fuzz, invariant and fork tests |
| `abi/` | The contract ABIs as JSON |
| `deployments/` | Addresses on Robinhood Chain that the contracts use |
| `mcp/` | The MCP server (`package.json` at the root runs it) |
| `skills/` | Instructions for AI agents |
| `assets/` | Images for this README |
| `.devcontainer/`, `.github/` | Codespaces setup, tests and releases |

## FAQ

<details>
<summary><b>Can Veltra take the money in a vault?</b></summary>

The contract has no function for it. Only the owner can call `withdraw`. The agent's key can only swap between USDG and listed tokens, and the result stays in the vault. A stolen agent key could still lose money through bad trades, inside the limits above. The tests cover these rules, but no test can rule out every bug. See [Security](#security).
</details>

<details>
<summary><b>What if Veltra goes offline?</b></summary>

The agent stops trading. The owner can still withdraw, pause or remove the operator by calling the contract from a block explorer or any wallet tool.
</details>

<details>
<summary><b>Can I trade real money with Veltra today?</b></summary>

Yes, on Lighter's exchange on Robinhood Chain, since 21 December 2026. You link your Lighter account with a key that you approve in your wallet, and Lighter limits that key to the markets you choose. Live orders and live agents start only in the web app. Use a separate wallet with little money in it. Lighter's terms exclude some countries.

The vault factories are on Robinhood Chain too. Creating a vault on the site stays off until the first small trades have been checked.
</details>

<details>
<summary><b>Why is there a cap on a vault?</b></summary>

The vaults start as a beta, so we keep them small. On Robinhood Chain the factories refuse a cap above $1,000. The trading vault does not stop you from depositing more. It stops the agent from buying while the vault is above the cap.
</details>

<details>
<summary><b>Does the vault charge a fee?</b></summary>

No. The contracts have no fee logic. Uniswap's pool fee and network gas still apply.
</details>

<details>
<summary><b>Does Veltra have a token?</b></summary>

No.
</details>

## Security

What has been checked so far:

- 454 unit, fuzz and invariant tests pass. CI runs them on every push.
- Fork tests run the vaults against the real tokens, pools and price feeds on a local copy of Robinhood Chain. They need an RPC address, so CI skips them. You can [run them yourself](contracts/README.md#fork-tests).
- We ran Slither, a static analyser, and read every high and medium finding. The [result](contracts/README.md#static-analysis) is public.
- All contract source is here under the MIT license, so anyone can review it.

An outside audit has not been done yet. Until then the vaults are a beta with a cap of at most $1,000 each. Put in only what you can afford to lose.

Please report a vulnerability privately with **Report a vulnerability** on the [Security tab](https://github.com/veltra-agent/veltra-agent/security). [SECURITY.md](SECURITY.md) says what is in scope.

## Risk

Backtests and paper trades are simulations. Real fills, funding and liquidity differ, and past results do not predict future ones. Nothing here is financial advice.

Live trading on Lighter uses real money, and you can lose it. If somebody stole your Lighter key, they could lose the money in that account through bad trades in the markets you chose. Lighter can replace its contracts without notice.

Veltra is not affiliated with, endorsed by, or connected to Robinhood Markets, Inc., Lighter, Uniswap or Chainlink.

## License

[MIT](LICENSE). Veltra rebuilds the design of [Norce Agent](https://github.com/norceagent/norceagent) (MIT). Most of the code is Veltra's own, and two Solidity files adapt Norce's. [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and [contracts/NOTICE.md](contracts/NOTICE.md) list what was adapted.
