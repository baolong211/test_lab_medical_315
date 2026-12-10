"use strict";

const fs = require("fs");
const { Pool } = require("pg");

/**
 * Đọc thông tin đăng nhập DB từ tệp JSON của OpenBao Agent (nếu có),
 * hoặc fallback về biến môi trường DB_USER / DB_PASSWORD.
 */
function readDbCredentials() {
  const credsFile = process.env.DB_CREDS_FILE;
  if (credsFile && fs.existsSync(credsFile)) {
    const raw = fs.readFileSync(credsFile, "utf8").trim();
    if (raw) {
      const parsed = JSON.parse(raw);
      return {
        user: parsed.username || parsed.user || process.env.DB_USER || "his_app",
        password: parsed.password || process.env.DB_PASSWORD || "",
      };
    }
  }
  return {
    user: process.env.DB_USER || "his_app",
    password: process.env.DB_PASSWORD || "",
  };
}

function buildSslConfig() {
  const mode = (process.env.DB_SSL_MODE || "disable").toLowerCase();
  if (mode === "disable" || mode === "off") {
    return false;
  }
  const caPath = process.env.DB_SSL_CA_PATH;
  const ssl = {
    rejectUnauthorized: mode === "verify-full" || mode === "verify-ca",
  };
  if (caPath && fs.existsSync(caPath)) {
    ssl.ca = fs.readFileSync(caPath, "utf8");
  }
  if (mode === "verify-full") {
    ssl.servername = process.env.DB_SSL_SERVERNAME || process.env.DB_HOST || "db-prod.internal";
  }
  return ssl;
}

function createPool() {
  const creds = readDbCredentials();
  const pool = new Pool({
    host: process.env.DB_HOST || "127.0.0.1",
    port: Number(process.env.DB_PORT || 5432),
    database: process.env.DB_NAME || "his_db",
    user: creds.user,
    password: creds.password,
    ssl: buildSslConfig(),
    max: Number(process.env.DB_POOL_MAX || 20),
    idleTimeoutMillis: 15000,
    connectionTimeoutMillis: 3000,
  });

  pool.on("error", (err) => {
    console.error(JSON.stringify({ ts: new Date().toISOString(), event: "db_pool_error", message: err.message }));
  });

  return pool;
}

let activePool = createPool();
let watcherStarted = false;

/**
 * Khởi tạo lại Pool một cách êm ái khi OpenBao xoay mật khẩu DB (không làm gián đoạn request).
 */
function reloadPool(reason = "manual") {
  const oldPool = activePool;
  activePool = createPool();
  console.log(JSON.stringify({ ts: new Date().toISOString(), event: "db_pool_reloaded", reason }));
  setTimeout(() => {
    oldPool.end().catch(() => {});
  }, 2000);
}

function startCredentialWatcher() {
  if (watcherStarted) return;
  watcherStarted = true;

  const credsFile = process.env.DB_CREDS_FILE;
  if (credsFile) {
    fs.watchFile(credsFile, { interval: 2000 }, (curr, prev) => {
      if (curr.mtimeMs !== prev.mtimeMs && curr.size > 0) {
        reloadPool("creds_file_changed");
      }
    });
  }

  process.on("SIGHUP", () => reloadPool("sighup"));
}

async function query(text, params = []) {
  try {
    return await activePool.query(text, params);
  } catch (err) {
    // Nếu vừa đúng nhịp xoay mật khẩu (mã lỗi PostgreSQL 28P01), nạp lại credential và thử lại 1 lần
    if (err && err.code === "28P01" && process.env.DB_CREDS_FILE) {
      reloadPool("auth_retry_28P01");
      return await activePool.query(text, params);
    }
    throw err;
  }
}

async function withTransaction(fn) {
  const client = await activePool.connect();
  try {
    await client.query("BEGIN");
    const result = await fn(client);
    await client.query("COMMIT");
    return result;
  } catch (err) {
    await client.query("ROLLBACK").catch(() => {});
    throw err;
  } finally {
    client.release();
  }
}

async function closePool() {
  if (process.env.DB_CREDS_FILE) {
    fs.unwatchFile(process.env.DB_CREDS_FILE);
  }
  await activePool.end();
}

module.exports = {
  query,
  withTransaction,
  reloadPool,
  startCredentialWatcher,
  closePool,
  readDbCredentials,
  buildSslConfig,
};
