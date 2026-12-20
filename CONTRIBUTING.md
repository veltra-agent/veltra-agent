# Contributing

Bug reports and small fixes are welcome. For a new tool or a larger change, open an issue first, because most of them also need work on Veltra's server, which is not in this repository.

## Run the tests

The MCP server needs Node 18 or later and nothing else:

```bash
npm test
```

The contracts need [Foundry](https://getfoundry.sh):

```bash
cd contracts
forge install foundry-rs/forge-std@v1.17.0 --no-git
forge test
forge fmt --check
node script/export-abi.mjs --check
```

To try your copy in Claude Code:

```bash
claude mcp add veltra-dev -- node /path/to/veltra/mcp/veltra-mcp.mjs
```

## What a change must keep

- The MCP server has no dependencies. It is one file that runs on plain Node.
- No tool that places a live order, or that starts or resumes a live agent.
- The API key goes only to `VELTRA_API_URL`, and never into a log or an error message.
- In the contracts, only the owner can take money out of a vault, and the owner can do so while it is paused.
- No code under the GPL in `contracts/src/`.
- A new behaviour comes with a test that fails without it. Tests use the stand-in API, never the real one.

Never put an API key, a private key or a seed phrase in an issue, a pull request or a test.

Report security problems privately, as [SECURITY.md](SECURITY.md) explains.

By contributing you agree that your work is under this repository's [MIT license](LICENSE).
