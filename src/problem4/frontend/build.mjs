import { createHash } from "node:crypto";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

export async function build({
  version = process.env.VERSION ?? "dev",
  out = new URL("./dist/", import.meta.url),
} = {}) {
  const src = new URL("./src/", import.meta.url);

  await rm(out, { recursive: true, force: true });
  await mkdir(new URL("assets/", out), { recursive: true });

  let html = await readFile(new URL("index.html", src), "utf8");

  for (const name of ["app.js", "style.css"]) {
    const content = await readFile(new URL(name, src));
    const hash = createHash("sha256").update(content).digest("hex").slice(0, 12);
    const hashed = name.replace(".", `.${hash}.`);

    await writeFile(new URL(`assets/${hashed}`, out), content);
    html = html.replace(`/${name}`, `/assets/${hashed}`);
  }

  await writeFile(new URL("index.html", out), html);
  await writeFile(new URL("version.json", out), `${JSON.stringify({ version })}\n`);
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  await build();
}
