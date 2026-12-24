const express = require("express");
const { Pool } = require("pg");
const Redis = require("ioredis");

for (const name of ["DB_HOST", "DB_USER", "DB_PASSWORD", "REDIS_HOST"]) {
  if (!process.env[name]) {
    console.error(`missing environment variable ${name}`);
    process.exit(1);
  }
}

const app = express();
app.disable("x-powered-by");

const pool = new Pool({
  host: process.env.DB_HOST,
  port: 5432,
  user: process.env.DB_USER,
  password: process.env.DB_PASSWORD,
  database: process.env.DB_NAME || "postgres",
  max: 10,
  connectionTimeoutMillis: 2000,
  idleTimeoutMillis: 10000,
  // Must stay below nginx's 5 s proxy_read_timeout.
  query_timeout: 2000,
  statement_timeout: 2000,
});

pool.on("error", (err) => {
  console.error("postgres idle client error:", err.message);
});

const redis = new Redis({
  host: process.env.REDIS_HOST,
  port: 6379,
  connectTimeout: 1000,
  commandTimeout: 500,
  maxRetriesPerRequest: 1,
  enableOfflineQueue: false,
});

let redisErrorLoggedAt = 0;

function logRedisError(err) {
  const now = Date.now();
  if (now - redisErrorLoggedAt < 10000) return;
  redisErrorLoggedAt = now;
  console.error("redis unavailable:", err.message);
}

redis.on("error", logRedisError);

app.get("/api/users", async (req, res) => {
  try {
    const result = await pool.query("SELECT NOW()");

    redis.set("last_call", Date.now()).catch(logRedisError);
    res.json({ ok: true, time: result.rows[0] });
  } catch (err) {
    console.error("database query failed:", err.message);
    res.status(503).json({ ok: false, error: "service unavailable" });
  }
});

app.get("/status", (req, res) => {
  res.json({ status: "ok" });
});

app.get("/ready", async (req, res) => {
  try {
    await pool.query("SELECT 1");
    res.json({ status: "ready" });
  } catch (err) {
    res.status(503).json({ status: "unavailable" });
  }
});

const server = app.listen(3000, () => console.log("API running on 3000"));

function shutdown(signal) {
  console.log(`${signal} received, closing`);
  server.close(() => {
    Promise.allSettled([pool.end(), redis.quit()]).then(() => process.exit(0));
  });
  setTimeout(() => process.exit(1), 8000).unref();
}

process.on("SIGTERM", () => shutdown("SIGTERM"));
process.on("SIGINT", () => shutdown("SIGINT"));
