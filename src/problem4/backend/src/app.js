import { readFileSync } from "node:fs";
import { createServer } from "node:http";

export function readVersion(file = new URL("../VERSION", import.meta.url)) {
  try {
    return readFileSync(file, "utf8").trim();
  } catch {
    return "dev";
  }
}

export function createApp(version = readVersion()) {
  const routes = {
    "/healthz": { status: "ok" },
    "/version": { version },
    "/api/greeting": { message: "hello" },
  };

  return createServer((req, res) => {
    const path = new URL(req.url, "http://localhost").pathname;
    const body = req.method === "GET" ? routes[path] : undefined;
    const status = req.method !== "GET" ? 405 : body ? 200 : 404;

    res.writeHead(status, { "content-type": "application/json" });
    res.end(JSON.stringify(body ?? { error: status === 405 ? "method not allowed" : "not found" }));
  });
}
