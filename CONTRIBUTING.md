# Contributing

Bug reports and small fixes are welcome. For a new tool or a larger change, open an issue first, because most tools also need work on Veltra's server, which is not in this repository.

## Run the tests

You need Node 18 or later. There is nothing to install.

```bash
npm test
```

To try your copy in Claude Code:

```bash
claude mcp add veltra-dev -- node /path/to/veltra/mcp/veltra-mcp.mjs
```

## What a change must keep

- No dependencies. The server is one file that runs on plain Node.
- No tool that places a live order, or that starts or resumes a live agent.
- The API key goes only to `VELTRA_API_URL`, and never into a log or an error message.
- A new behaviour comes with a test that fails without it. Tests use the stand-in API, never the real one.

Never put an API key, a private key or a seed phrase in an issue, a pull request or a test.

Report security problems privately, as [SECURITY.md](SECURITY.md) explains.

By contributing you agree that your work is under this repository's [MIT license](LICENSE).
