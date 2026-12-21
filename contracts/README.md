# Veltra contracts

> **Beta.** The trading vault and LP vault factories run on Robinhood Chain since 21 December 2026 ([addresses](../README.md#deployments)). 454 tests cover the contracts, and an outside audit has not been done yet. The factories accept a local chain (31337), Robinhood Chain (4663) with a cap of at most $1,000 per vault, and testnets named at deploy. They refuse other well-known mainnets. That check is a safety net, not a security boundary. Do not put in more than you can lose.

Three kinds of vault. In each, one wallet owns the money and an operator key, held by that user's agent, may act within limits.

| Contract | Holds | The operator may |
|---|---|---|
| [`VeltraVault`](src/VeltraVault.sol) | USDG and WETH | swap between them |
| [`VeltraLPVault`](src/lp/VeltraLPVault.sol) | One Uniswap V3 position | move its price range |
| [`VeltraTrenchVault`](src/trench/VeltraTrenchVault.sol) | ETH and new tokens | buy, sell, and open or close one-sided LP positions |

Each has a factory that creates one vault per wallet. No proxy, no upgrade path, no fee.

## Trading vault

`swap(adapter, tokenIn, tokenOut, amountIn, minOutFromOperator, reasonHash)` is the operator's only function. The main [README](../README.md#nine-checks-on-every-swap) lists its nine checks in order. The vault then emits `Swapped` with the USD value and the reason.

The owner can call `withdraw`, `setOperator`, `setPaused`, `setLimits` (slippage at most 5%), `disableToken` and `disableAdapter`. The last two cannot be undone, and nobody can add a token or an adapter.

**The daily limit is a rolling window.** Buys are counted in 25 hourly buckets, so a buy counts for at least 24 and at most 25 hours. In any 24 hour period the operator buys at most `dailyLimitUsd`. Sales back into USDG do not count.

**Prices must be recent and believable.** The vault refuses a price that is zero or negative, older than `maxStaleness`, or stamped with the current block's time. A feed that always answers "now" can never look old. A real feed meets this only in the second of its own update, and the operator tries again in the next one.

**Unknown value stops buying.** `totalValueUsd()` reverts when a held token cannot be priced, instead of leaving it out, so a vault with a broken feed cannot pass the cap check. Sales need only the two prices of the swap. Withdrawals need none.

### Differences from NorceVault

The design follows Norce's `NorceVault` (MIT, see [NOTICE.md](NOTICE.md)). What changed:

| NorceVault | VeltraVault |
|---|---|
| The daily counter restarts 24 hours after it began, so about twice the limit fits around a restart | Rolling window |
| Tokens without a price are left out of the total value | The total reverts |
| A router and one pool per token | A list of adapters that the owner can switch off |
| The admin role moves in one step | Two steps: `transferAdmin`, `acceptAdmin` |
| A cap of 0 means no cap | A cap of 0 blocks every buy |

## LP vault

One wallet, one fixed pool, one position. The operator may only call `rebalance`.

| Check on a rebalance | Error | Applies to |
|---|---|---|
| A reason is named | `MissingReason` | all |
| The interval has passed (at least 15 minutes) | `TooSoon` | operator |
| The vault is not paused | `IsPaused` | operator |
| The range is valid and its width is within the owner's limits | `BadTicks`, `BadWidth` | all |
| The pool's price is close to its time-weighted average, before and after the swap | `PriceOffAverage` | all |
| The swap gives at least `minSwapOut` | `InsufficientOutput` | all |
| The price is inside the new range | `OutOfRange` | all |
| The value falls by at most 1% | `RebalanceLoss` | all |
| The loss fits the 24 hour budget | `RebalanceBudget` | operator |
| The vault is worth no more than the cap | `AboveBetaCap` | all, and deposits |

Values use the pool's average price (30 minutes by default), never the current one.

The loss budget is 0.5% to 5%, and 2% by default. Its window is fixed, not rolling: around the boundary the operator could use two budgets in a short time.

`exit` and `withdraw` need no price and work while the vault is paused.

## Memecoin vault

| Who | Can call |
|---|---|
| Operator | `buy`, `sell`, `openLp`, `closeLp`, `claimLp` |
| Owner | `withdraw`, `ownerSell`, `ownerCloseLp`, `ownerCloseLpNativeOnly`, `resetPin`, `setLimits`, `setOperator`, `setPaused`, `setHookAllowed` |

- **Spending.** `maxTradeNative` limits each buy, and `maxDailyNative` limits any 24 hours.
- **One pool per token.** The operator's first buy fixes the pool. Only the owner can reset it.
- **Sell floor.** The operator must ask for at least the pool's current value of the tokens minus `maxSellSlippageBps`. This is weaker than an oracle, because someone can move a pool's price inside one block.
- **Buys have no floor.** If the operator key is stolen, the limits above are what bounds the loss of unspent ETH. What it already bought can also be lost.
- **v4 pools.** Trading works. A pool with a hook needs the owner's `setHookAllowed`. LP positions in v4 pools are refused, because the author of a token could lock them for good.

If an operator key leaks: first `setPaused(true)` or `setOperator(newOperator)`, then `resetPin(token)` for each token it touched. In the other order, the old key can fix a bad pool again.

### The sell-back probe

[`VeltraProbe`](src/trench/VeltraProbe.sol) is never deployed. Veltra's server runs its code inside `eth_call` with a state override. It buys a token, sells everything back and reports what returned. It is a screen, not a guarantee: a token can pass and still become impossible to sell later.

## Build and test

You need [Foundry](https://getfoundry.sh). Solidity 0.8.24 is fixed in `foundry.toml`.

```bash
cd contracts
forge install foundry-rs/forge-std@v1.17.0 --no-git
forge build
forge test
node script/export-abi.mjs      # writes ../abi/*.json
```

### A local chain

```bash
anvil                           # in a second terminal

forge script script/DeployLocal.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
```

The sender is anvil's public test account, so no key is needed. The script deploys mock tokens, a mock price feed and a factory, creates a vault and makes one swap. It stops on any chain other than 31337. `DeployLPLocal.s.sol` does the same for the LP vault. `DeployTrenchLocal.s.sol`, for the memecoin vault, also needs `--skip-simulation`.

### Fork tests

These run the vaults against a local copy of Robinhood Chain, with the real tokens, pools and Chainlink feeds. Nothing is sent to the chain and no key is used. Without `CHAIN_FORK_RPC` they are skipped.

```bash
export CHAIN_FORK_RPC=<a Robinhood Chain RPC URL>
forge test --match-path "test/fork/*" -j 1
forge test --match-path "test/trench/*Fork.t.sol" -j 1
```

Public nodes limit the request rate. If a run fails with HTTP 429, run one file at a time or use your own node. Foundry writes the RPC URL into `cache/`, which git ignores.

## Deploy

`DeployVault.s.sol`, `DeployLP.s.sol` and `DeployTrench.s.sol` work on Robinhood Chain only. Each script's header has its settings. Run it without `--broadcast` first: that sends nothing.

```bash
export CHAIN_RPC_URL=<a Robinhood Chain RPC URL>
forge script script/DeployVault.s.sol --rpc-url "$CHAIN_RPC_URL"
```

Sign with a hardware wallet (`--ledger`) or a browser wallet (`--browser`). Never write a private key into a file or a command.

The trading vault's factory is deployed with USDG and WETH at their Chainlink prices, a staleness limit of 25 hours, 1% slippage, a daily limit of $1,000 and a cap of $1,000.

## Known limits

- USDG can be frozen or paused by its issuer, and the chain's administrators can change WETH's contract.
- A Chainlink price up to 25 hours old is accepted. If a feed stops in a fast market, the vault's floor is the old price.
- The trading vault checks the cap before a buy, not after it, and does not limit deposits.
- Tokens that take a fee on transfer, and tokens that change balances by themselves, are not supported in the trading vault.
- Gas is not optimised.

## Static analysis

Slither 0.11.6 ran over `src/` on 17 December 2026 and reported 122 findings (19 high, 51 medium, 42 low, 10 informational). We read the high and medium ones and found no real problem. Most high ones are balance comparisons around a swap, which are the defence itself. This is our own review, not an audit. To repeat it, run `forge clean && slither .` here.

## Licence

MIT. [NOTICE.md](NOTICE.md) lists what was adapted from Norce and the test library.
