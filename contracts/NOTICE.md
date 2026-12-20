# NOTICE: attribution and licences

## Veltra contracts

Every Solidity file in `src/`, `test/` and `script/` was written for Veltra and carries `SPDX-License-Identifier: MIT`.
No file was copied from another project. Files in `src/trench/` adapt Norce code or design under its MIT licence
(see "Norce Agent (MIT): code adapted" below).

## Norce Agent (MIT): vault design adapted, no code copied

`src/VeltraVault.sol` and `src/VeltraVaultFactory.sol` reproduce the functional design of Norce's
`contracts/contracts/NorceVault.sol` and `contracts/contracts/NorceVaultFactory.sol` (commit `964f5ac`), so that the
Veltra keeper has parity with it. Specifically:
- the roles (immutable owner, replaceable operator, factory admin);
- the swap check list (stable on one side, oracle floor that the operator can only raise, beta cap, daily USD limit,
  approval reset, balance-delta check);
- most event and error names;
- the factory model (one vault per owner, token list fixed at deploy, admin limited to the beta cap and the default
  operator).

The implementation is Veltra's own, and it changes the behaviour in the places listed in `README.md` ("Differences
from NorceVault"). Both files carry this credit line in their header:

> Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

## Norce Agent (MIT): code adapted

`src/trench/PoolRoutes.sol` and `src/trench/VeltraProbe.sol` adapt Norce's MIT code at commit `964f5ac`:
- `PoolRoutes.sol` adapts the swap path of `contracts/contracts/elysium/trench/ElysiumSwaps.sol`: the `Venue` and
  `Route` types, official-factory pool resolution (`_v3Pool`, `_v4Key`), `_swap` with the expected-pool check in
  `uniswapV3SwapCallback`, the v4 `unlockCallback` swap action and `_settleOrTake`, and balance-measured output. Norce's
  liquidity functions were not taken. Veltra's version uses its own `SafeTokenLib` and hand-written interfaces, rejects
  zero or oversized amounts, and checks the route before reading any balance.
  The liquidity paths are adapted from the same file's LP functions: `_addLiquidity` with the one-sided
  check (the token balance must not decrease), `_removeLiquidity` (burn then collect) and `uniswapV3MintCallback` with
  the same expected-pool check. Veltra's version has a balance check on removal too, and no v4
  liquidity.
  `_slot0` (moved from `VeltraProbe.state`) is Veltra's own.
- `VeltraProbe.sol` adapts `contracts/contracts/elysium/trench/TrenchProbe.sol` (`roundTrip`, `quoteBuy`, the
  self-call `sellAll`) and adds `quoteSell` and `state`.

- `VeltraTrenchVault.sol` and `VeltraTrenchFactory.sol` reproduce the functional design of Norce's
  `contracts/contracts/elysium/trench/NorceTrenchVault.sol` and `NorceTrenchFactory.sol`: the roles (immutable owner,
  replaceable operator, two-step factory admin), the operator and owner calls, the hook allow-list, `MAX_POSITIONS`
  and the event names. The implementation is Veltra's own and changes the behaviour where `README.md` ("Memecoin
  vault") lists the differences: a rolling 24 h window, a sell floor from the pool's spot price, a per-day sell count, and
  an admin that is always the deployer. The 512-bit `_mulDiv` in the vault was written from the published
  full-precision method (Remco Bloemen, MIT); no library code was copied.

The names, comments and wording are Veltra's. Each of these files carries this credit line in its header:

> Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent

`src/trench/IUniswapMinimal.sol` was written by hand from the public function signatures of Uniswap V3 and
the Uniswap v4 PoolManager. No code from
Uniswap v4-core, v3-core or any GPL source is included or imported. The two
price-limit numbers in `PoolRoutes.sol` (one step inside the minimum and maximum sqrt price) and the v4 storage slot
numbers read by `VeltraProbe.state` are protocol constants, not code. The mocks in `test/mocks/trench/` were written
from scratch.

**Not used from Norce:**
- `contracts/contracts/elysium/TickMath.sol` is GPL-2.0-or-later. It was not copied, adapted or imported. Nothing else
  GPL was used. Veltra's own tick math is `src/TickPrice.sol`, written from scratch; its constants and the test
  vectors in `test/fixtures/tick_vectors.json` come from the committed stdlib-only generator
  `script/gen_tick_constants.py` (run with `--check` to confirm the library matches it).
- Norce's `contracts/contracts/test/Mocks.sol` was not used. The mocks in `test/mocks/` were written from scratch.
- No Norce name, logo, token or deployed address appears in this code. The only Norce-related chain id, Elysium (99901),
  appears in the factories' `isKnownMainnet`, which makes deployment there revert.

Norce's licence, reproduced as its terms require:

```
MIT License

Copyright (c) 2026 Norce

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## LP vault (Norce design adapted, no code copied)

`src/lp/VeltraLPVault.sol` and `src/lp/VeltraLPVaultFactory.sol` follow the functional design of Norce's
`contracts/contracts/elysium/NorceLPVault.sol` (MIT): one owner, one pinned pool, one position, a rate-limited
operator that may only re-centre the band, the owner's `exit` with no price checks, and a factory with a two-step admin.
The implementation is Veltra's own. The guards that Norce does not have (value cap, 1% per-call loss guard, rolling
daily loss budget) are described in `README.md` ("LP vault"). Both files carry the credit line
"Adapted from Norce Agent (MIT), https://github.com/norceagent/norceagent".

- Norce's GPL `TickMath.sol` was not used. `src/lp/VeltraClMath.sol` was written from the concentrated-liquidity
  formulas on top of `TickPrice`. Its full-precision `mulDiv` is an independent construction of the standard 512-bit
  multiply-divide (the technique popularised by Remco Bloemen's MIT-licensed `mulDiv`); no code was copied from it.
- The mocks used by the LP tests (`MockClPool` and the others in `test/mocks/`) were written from scratch.

## Patterns, not code

- `src/ReentrancyGuard.sol` and `src/SafeTokenLib.sol` follow the well-known behaviour of OpenZeppelin's
  `ReentrancyGuard` and `SafeERC20` (MIT). They were written from scratch; no OpenZeppelin code is included or imported.
- The `IPriceFeed` interface is the read-only subset of Chainlink's `AggregatorV3Interface` (function signatures only),
  so real Chainlink feeds can be listed unchanged.

## Test dependency: forge-std

- `lib/forge-std` is forge-std v1.17.0 by foundry-rs, dual-licensed MIT or Apache-2.0
  (its `LICENSE-MIT` and `LICENSE-APACHE`).
- It is not in this repository. `forge install foundry-rs/forge-std@v1.17.0 --no-git` puts it in `lib/`.
- It is used only by tests and the local deploy script, never by `src/`.
