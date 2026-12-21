# Security

## Report a problem

Use **Report a vulnerability** on this repository's Security tab. The report stays private. Please do not open a public issue for it.

Tell us what you found, where, and the steps that show it. Never send a private key, a seed phrase or a working API key. If an API key leaked, revoke it first under Developers, API keys.

## In scope

- The MCP server in `mcp/`
- The contracts in `contracts/src/`
- The website and its API at https://veltrahq.xyz

Test only with your own account. Please do not run load tests or try to reach another person's data.

## What should always hold

- An API key cannot place a live order, and cannot start or resume a live agent.
- The MCP server sends your key only to the address in `VELTRA_API_URL`.
- Only a vault's owner can take money out of it, at any time, also while it is paused.
- One account cannot see or change what belongs to another.

A way to break one of these is a vulnerability.

## What has been checked

The contracts have 454 automated tests, fork tests against Robinhood Chain's real pools and price feeds, and a [Slither review](contracts/README.md#static-analysis) by us. An outside audit of Veltra has not been done yet. The trading vault and LP vault contracts are deployed on Robinhood Chain (addresses in the README), with a cap of $1,000 per vault. The memecoin factory is not deployed. There is no bug bounty.
