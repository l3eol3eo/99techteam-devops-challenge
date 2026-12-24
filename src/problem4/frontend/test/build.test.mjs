import assert from "node:assert/strict";
import { mkdtemp, readdir, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { build } from "../build.mjs";

test("the build fingerprints assets and records the version", async () => {
  const dir = await mkdtemp(join(tmpdir(), "frontend-"));
  await build({ version: "abc123", out: pathToFileURL(`${dir}/`) });

  const html = await readFile(join(dir, "index.html"), "utf8");
  const assets = await readdir(join(dir, "assets"));

  assert.equal(assets.length, 2);
  for (const asset of assets) {
    assert.match(asset, /^(app|style)\.[0-9a-f]{12}\.(js|css)$/);
    assert.ok(html.includes(`/assets/${asset}`));
  }
  assert.ok(!html.includes('"/app.js"') && !html.includes('"/style.css"'));
  assert.deepEqual(JSON.parse(await readFile(join(dir, "version.json"), "utf8")), { version: "abc123" });
});
