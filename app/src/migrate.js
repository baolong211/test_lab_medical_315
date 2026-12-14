"use strict";

const fs = require("fs");
const path = require("path");
const db = require("./db");

function listMigrations(migrationsDir, direction) {
  const suffix = `.${direction}.sql`;
  return fs
    .readdirSync(migrationsDir)
    .filter((name) => name.endsWith(suffix))
    .sort()
    .map((name) => ({
      version: name.slice(0, -suffix.length),
      file: path.join(migrationsDir, name),
    }));
}

async function ensureMigrationsTable() {
  await db.query(`
    CREATE TABLE IF NOT EXISTS schema_migrations (
      version TEXT PRIMARY KEY,
      applied_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
    )
  `);
}

async function migrateUp(migrationsDir) {
  await ensureMigrationsTable();
  const appliedRes = await db.query("SELECT version FROM schema_migrations");
  const applied = new Set(appliedRes.rows.map((r) => r.version));

  const files = listMigrations(migrationsDir, "up");
  for (const mig of files) {
    if (applied.has(mig.version)) continue;
    const sql = fs.readFileSync(mig.file, "utf8");
    // Chạy toàn bộ migration trong 1 transaction: lỗi bất kỳ câu lệnh nào -> PostgreSQL ROLLBACK sạch
    await db.withTransaction(async (client) => {
      await client.query(sql);
      await client.query("INSERT INTO schema_migrations (version) VALUES ($1)", [mig.version]);
    });
    console.log(`[migrate] UP thành công: ${mig.version}`);
  }
}

async function migrateDown(migrationsDir, targetVersion) {
  await ensureMigrationsTable();
  const appliedRes = await db.query("SELECT version FROM schema_migrations ORDER BY version DESC");
  const downMap = new Map(listMigrations(migrationsDir, "down").map((m) => [m.version, m.file]));

  for (const row of appliedRes.rows) {
    if (targetVersion && row.version <= targetVersion) break;
    const downFile = downMap.get(row.version);
    if (!downFile) {
      throw new Error(`Thiếu file rollback cho migration ${row.version}`);
    }
    const sql = fs.readFileSync(downFile, "utf8");
    await db.withTransaction(async (client) => {
      await client.query(sql);
      await client.query("DELETE FROM schema_migrations WHERE version = $1", [row.version]);
    });
    console.log(`[migrate] DOWN thành công: ${row.version}`);
    if (!targetVersion) break; // Mặc định lùi 1 bước gần nhất
  }
}

async function main() {
  const cmd = process.argv[2] || "up";
  const arg = process.argv[3] || "";
  const migrationsDir = process.env.MIGRATIONS_DIR || path.join(__dirname, "..", "migrations");

  try {
    if (cmd === "up") {
      await migrateUp(migrationsDir);
    } else if (cmd === "down") {
      await migrateDown(migrationsDir, arg);
    } else if (cmd === "status") {
      await ensureMigrationsTable();
      const res = await db.query("SELECT version, applied_at FROM schema_migrations ORDER BY version");
      console.log(JSON.stringify(res.rows, null, 2));
    } else {
      throw new Error(`Lệnh không hợp lệ: ${cmd}. Dùng: up | down [version] | status`);
    }
  } finally {
    await db.closePool();
  }
}

if (require.main === module) {
  main().catch((err) => {
    console.error(`[migrate] LỖI: ${err.message}`);
    process.exit(1);
  });
}

module.exports = { listMigrations };
