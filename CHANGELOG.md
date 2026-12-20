# Changelog

Versions follow [Semantic Versioning](https://semver.org).

## Unreleased

- The repository moved to `veltra-agent/veltra-agent`.
- The vault contracts with their tests, their ABIs and the addresses they use. They are not deployed yet. The README says what has been checked so far.
- Two skills for AI agents: `veltra-paper-agent` and `veltra-trench-agent`.
- A setup for GitHub Codespaces.

## 0.1.0 (2026-12-20)

First public version.

- 22 tools: six for public market data, sixteen for your own strategies, backtests, portfolio and agents.
- Trading is paper only. A live agent can be read, paused, and stopped when it holds no position.
- Runs with `npx -y github:veltra-agent/veltra-agent`, on Node 18 or later, without dependencies.
