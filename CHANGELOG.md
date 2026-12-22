# Changelog

Versions follow [Semantic Versioning](https://semver.org).

## Unreleased

- Backtests at veltrahq.xyz count hourly funding, and can start before 26 June 2026 with the prices and funding of Lighter's main exchange (BTC: from January 2025). The MCP tool, the paper agent skill and the README say so.

## 0.2.0 (2026-12-22)

- The repository moved to `veltra-agent/veltra-agent`.
- The vault contracts with their tests, their ABIs and the addresses they use. The README says what has been checked so far.
- Deployed on Robinhood Chain on 21 December 2026: `VeltraVaultFactory`, `UniswapV3Adapter` and `VeltraLPVaultFactory`, with their source verified on Sourcify.
- Two skills for AI agents: `veltra-paper-agent` and `veltra-trench-agent`.
- The README says live trading on Lighter is on at veltrahq.xyz since 21 December 2026. MCP and API keys still trade on paper only.
- A setup for GitHub Codespaces.

## 0.1.0 (2026-12-20)

First public version.

- 22 tools: six for public market data, sixteen for your own strategies, backtests, portfolio and agents.
- Trading through MCP is paper only. A live agent can be read, paused, and stopped when it holds no position.
- Runs with `npx -y github:veltra-agent/veltra-agent`, on Node 18 or later, without dependencies.
