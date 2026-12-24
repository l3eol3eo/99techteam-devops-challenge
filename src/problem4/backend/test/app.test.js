import assert from "node:assert/strict";
import { after, before, test } from "node:test";
import { createApp } from "../src/app.js";

let base;
let server;

before(async () => {
  server = createApp("abc123");
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  base = `http://127.0.0.1:${server.address().port}`;
});

after(() => {
  server.closeAllConnections();
  server.close();
});

test("the health endpoint answers ok", async () => {
  const response = await fetch(`${base}/healthz`);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { status: "ok" });
});

test("the version endpoint reports the deployed version", async () => {
  const response = await fetch(`${base}/version`);
  assert.deepEqual(await response.json(), { version: "abc123" });
});

test("unknown paths return 404", async () => {
  assert.equal((await fetch(`${base}/nope`)).status, 404);
});

test("writes are refused", async () => {
  assert.equal((await fetch(`${base}/healthz`, { method: "POST" })).status, 405);
});
