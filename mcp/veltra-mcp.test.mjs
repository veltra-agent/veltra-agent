// Runs the server against a small stand-in for the Veltra API on this computer. It needs no key and no network.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, symlinkSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import { after, before, test } from "node:test";
import { fileURLToPath } from "node:url";

const SERVER = fileURLToPath(new URL("./veltra-mcp.mjs", import.meta.url));
const LIVE = "a".repeat(32);
const PAPER = "b".repeat(32);
const KEYLESS = ["veltra_analyze", "veltra_candles", "veltra_leaderboard", "veltra_markets", "veltra_models", "veltra_price"];

let http, url;
let calls = [];
before(async () => {
  http = createServer((req, res) => {
    calls.push({ method: req.method, path: req.url, key: req.headers.authorization });
    const answer = (status, body) => { res.writeHead(status, { "Content-Type": "application/json" }); res.end(JSON.stringify(body)); };
    if (req.url === "/api/markets/BTC") return answer(200, { coin: "BTC", mark_price: 1 });
    if (req.url === `/api/agents/${LIVE}` || req.url === `/api/trench/${LIVE}`) return answer(200, { id: LIVE, mode: "live" });
    if (req.url === `/api/agents/${PAPER}`) return answer(200, { id: PAPER, mode: "paper" });
    if (req.url === `/api/agents/${PAPER}/resume`) return answer(200, { id: PAPER, status: "running" });
    answer(404, { detail: "not found" });
  });
  await new Promise((done) => http.listen(0, "127.0.0.1", done));
  url = `http://127.0.0.1:${http.address().port}`;
});
after(() => http.close());

/** Starts the server, sends the messages one after the other and returns the answers. */
async function talk(messages, { key = "", file = SERVER } = {}) {
  calls = [];
  const child = spawn(process.execPath, [file], { env: { ...process.env, VELTRA_API_URL: url, VELTRA_API_KEY: key }, stdio: ["pipe", "pipe", "inherit"] });
  const answers = [];
  let rest = "";
  try {
    for (const [i, m] of messages.entries()) {
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id: i + 1, ...m }) + "\n");
      answers.push(await new Promise((done, fail) => {
        const late = setTimeout(() => fail(new Error("the server did not answer")), 10_000);
        child.stdout.on("data", function read(chunk) {
          rest += chunk;
          const end = rest.indexOf("\n");
          if (end < 0) return;
          const line = rest.slice(0, end);
          rest = rest.slice(end + 1);
          clearTimeout(late);
          child.stdout.off("data", read);
          done(JSON.parse(line));
        });
      }));
    }
  } finally {
    child.kill();
  }
  return answers;
}
const tool = (name, args = {}) => ({ method: "tools/call", params: { name, arguments: args } });
const text = (answer) => answer.result.content[0].text;

test("says who it is and lists its tools", async () => {
  const [init, list] = await talk([{ method: "initialize", params: {} }, { method: "tools/list" }]);
  assert.equal(init.result.serverInfo.name, "veltra");
  assert.equal(list.result.tools.length, 22);
});

test("starts through a link with another name, as npx does", async (t) => {
  const dir = mkdtempSync(path.join(tmpdir(), "veltra-mcp-"));
  const link = path.join(dir, "veltra-mcp");
  try {
    try { symlinkSync(SERVER, link); } catch { return t.skip("this system does not allow links"); }
    const [init] = await talk([{ method: "initialize", params: {} }], { file: link });
    assert.equal(init.result.serverInfo.name, "veltra");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("reads a price without a key", async () => {
  const [price] = await talk([tool("veltra_price", { coin: "BTC" })]);
  assert.equal(JSON.parse(text(price)).mark_price, 1);
  assert.equal(calls[0].key, undefined);
});

test("asks for a key before an account tool calls the API", async () => {
  const [list] = await talk([{ method: "tools/list" }]);
  const account = list.result.tools.map((t) => t.name).filter((n) => !KEYLESS.includes(n));
  assert.equal(account.length, 16);
  const [portfolio] = await talk([tool("veltra_portfolio")]);
  assert.equal(portfolio.result.isError, true);
  assert.match(text(portfolio), /VELTRA_API_KEY/);
  assert.deepEqual(calls, []);
});

test("resumes a paper agent and refuses a live one", async () => {
  const [paper] = await talk([tool("veltra_resume_agent", { agent_id: PAPER })], { key: "vlt_test" });
  assert.equal(JSON.parse(text(paper)).status, "running");
  const [live] = await talk([tool("veltra_resume_agent", { agent_id: LIVE })], { key: "vlt_test" });
  assert.equal(live.result.isError, true);
  assert.deepEqual(calls.map((c) => c.method), ["GET"]);
});

test("on a live memecoin agent only pause and stop go through", async () => {
  for (const action of ["run", "resume", "settings", "close", "write-off", "learn", "reset-paper"]) {
    const [answer] = await talk([tool("veltra_trench_action", { agent_id: LIVE, action, position: "x" })], { key: "vlt_test" });
    assert.equal(answer.result.isError, true, action);
    assert.deepEqual(calls.map((c) => c.method), ["GET"], action);
  }
});

test("refuses a mode, a bad id and an unknown tool without calling the API", async () => {
  const [mode, id, unknown] = await talk([
    tool("veltra_trench_create", { name: "x", mode: "live" }),
    tool("veltra_agent_status", { agent_id: "../admin" }),
    tool("place_live_order"),
  ], { key: "vlt_test" });
  assert.equal(mode.result.isError, true);
  assert.equal(id.result.isError, true);
  assert.equal(unknown.error.code, -32602);
  assert.deepEqual(calls, []);
});
