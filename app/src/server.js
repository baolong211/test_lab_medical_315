"use strict";

const crypto = require("crypto");
const express = require("express");
const db = require("./db");
const auth = require("./auth");
const metrics = require("./metrics");

const PORT = Number(process.env.PORT || 3000);
const APP_ENV = process.env.APP_ENV || "dev";
const APP_VERSION = process.env.APP_VERSION || "1.0.0";
const NODE_NAME = process.env.NODE_NAME || require("os").hostname();
const SESSION_SECRET = process.env.SESSION_SECRET || crypto.randomBytes(32).toString("hex");
const COOKIE_NAME = "his_session";

function escapeHtml(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function getClientIp(req) {
  const xff = req.headers["x-forwarded-for"];
  if (typeof xff === "string" && xff.trim()) {
    return xff.split(",")[0].trim();
  }
  return req.socket?.remoteAddress || "unknown";
}

function wantsJson(req) {
  const accept = req.headers.accept || "";
  const ct = req.headers["content-type"] || "";
  return accept.includes("application/json") || ct.includes("application/json");
}

function requireAuth(req, res, next) {
  const cookies = auth.parseCookies(req.headers.cookie);
  const authHeader = req.headers.authorization || "";
  const bearer = authHeader.startsWith("Bearer ") ? authHeader.slice(7).trim() : "";
  const token = bearer || cookies[COOKIE_NAME];

  const user = auth.verifySession(token, SESSION_SECRET);
  if (!user) {
    if (wantsJson(req) || req.path.startsWith("/orders")) {
      return res.status(401).json({ error: "Chưa đăng nhập hoặc phiên đã hết hạn" });
    }
    return res.redirect("/login");
  }
  req.user = user;
  return next();
}

function createApp() {
  const app = express();
  app.disable("x-powered-by");
  app.use(express.json({ limit: "256kb" }));
  app.use(express.urlencoded({ extended: false }));

  // Middleware đo metrics Lớp 3 (tỷ lệ lỗi 5xx và độ trễ p95)
  app.use((req, res, next) => {
    const start = process.hrtime.bigint();
    res.on("finish", () => {
      const elapsedSec = Number(process.hrtime.bigint() - start) / 1e9;
      const route = req.route ? req.route.path : req.path;
      const labels = {
        method: req.method,
        route,
        status_code: String(res.statusCode),
      };
      metrics.httpRequestsTotal.inc(labels);
      metrics.httpRequestDuration.observe(labels, elapsedSec);
    });
    next();
  });

  // Kiểm tra sức khỏe ứng dụng + trạng thái Primary đọc/ghi của PostgreSQL
  app.get("/health", async (req, res) => {
    try {
      const r = await db.query("SELECT pg_is_in_recovery() AS is_replica");
      const isReplica = Boolean(r.rows[0]?.is_replica);
      if (isReplica) {
        return res.status(503).json({
          status: "degraded",
          reason: "db_read_only",
          env: APP_ENV,
          version: APP_VERSION,
          node: NODE_NAME,
        });
      }
      return res.status(200).json({
        status: "ok",
        db: "read_write",
        env: APP_ENV,
        version: APP_VERSION,
        node: NODE_NAME,
      });
    } catch (err) {
      return res.status(503).json({
        status: "error",
        reason: "db_unreachable",
        message: err.message,
        env: APP_ENV,
        version: APP_VERSION,
        node: NODE_NAME,
      });
    }
  });

  app.get("/ready", async (req, res) => {
    try {
      await db.query("SELECT 1");
      return res.status(200).json({ ready: true });
    } catch {
      return res.status(503).json({ ready: false });
    }
  });

  app.get("/metrics", async (req, res) => {
    res.set("Content-Type", metrics.register.contentType);
    res.end(await metrics.register.metrics());
  });

  app.get("/login", (req, res) => {
    const errMsg = req.query.error ? '<p style="color:#b91c1c">Sai tên đăng nhập hoặc mật khẩu.</p>' : "";
    res.type("html").send(`<!doctype html>
<html lang="vi"><head><meta charset="utf-8"><title>HIS - Đăng nhập</title>
<style>body{font-family:system-ui,sans-serif;max-width:420px;margin:60px auto;padding:24px;border:1px solid #ddd;border-radius:8px}
input,button{width:100%;padding:10px;margin:8px 0;box-sizing:border-box}button{background:#0f766e;color:#fff;border:0;cursor:pointer}</style>
</head><body>
<h2>Hệ thống HIS (${escapeHtml(APP_ENV.toUpperCase())})</h2>
${errMsg}
<form method="post" action="/login">
  <label>Tên đăng nhập</label><input name="username" required autocomplete="username">
  <label>Mật khẩu</label><input name="password" type="password" required autocomplete="current-password">
  <button type="submit">Đăng nhập</button>
</form>
</body></html>`);
  });

  app.post("/login", async (req, res) => {
    const username = String(req.body.username || "").trim();
    const password = String(req.body.password || "");
    const ip = getClientIp(req);

    if (!username || !password) {
      return res.status(400).json({ error: "Thiếu username hoặc password" });
    }

    try {
      const r = await db.query("SELECT id, username, password_hash, role FROM users WHERE username = $1", [username]);
      const user = r.rows[0];
      if (!user || !auth.verifyPassword(password, user.password_hash)) {
        const failedRole = user ? user.role : "unknown";
        metrics.authFailuresTotal.inc({ role: failedRole });
        auth.logAudit("auth_login_failed", { username, role: failedRole, ip, is_admin: failedRole === "admin" });
        if (wantsJson(req)) {
          return res.status(401).json({ error: "Sai thông tin đăng nhập" });
        }
        return res.redirect("/login?error=1");
      }

      const token = auth.signSession({ sub: user.id, username: user.username, role: user.role }, SESSION_SECRET);
      auth.logAudit("auth_login_success", { username: user.username, role: user.role, ip });
      res.cookie(COOKIE_NAME, token, {
        httpOnly: true,
        sameSite: "lax",
        secure: process.env.COOKIE_SECURE === "true",
        maxAge: 28800 * 1000,
      });

      if (wantsJson(req)) {
        return res.status(200).json({ status: "ok", username: user.username, role: user.role, token });
      }
      return res.redirect("/");
    } catch (err) {
      return res.status(500).json({ error: "Lỗi hệ thống khi xác thực", detail: err.message });
    }
  });

  app.post("/logout", (req, res) => {
    res.clearCookie(COOKIE_NAME);
    if (wantsJson(req)) return res.status(200).json({ status: "logged_out" });
    return res.redirect("/login");
  });

  app.get("/", requireAuth, async (req, res) => {
    try {
      const r = await db.query("SELECT id, patient_code, patient_name, service_name, amount, status, created_by, created_at FROM orders ORDER BY id DESC LIMIT 20");
      const rowsHtml = r.rows
        .map(
          (o) =>
            `<tr><td>${o.id}</td><td>${escapeHtml(o.patient_code)}</td><td>${escapeHtml(o.patient_name)}</td><td>${escapeHtml(o.service_name)}</td><td>${o.amount}</td><td>${escapeHtml(o.status)}</td></tr>`
        )
        .join("");

      res.type("html").send(`<!doctype html>
<html lang="vi"><head><meta charset="utf-8"><title>HIS Dashboard</title>
<style>body{font-family:system-ui,sans-serif;max-width:920px;margin:24px auto;padding:0 16px}
table{width:100%;border-collapse:collapse;margin-top:16px}th,td{border:1px solid #ddd;padding:8px;text-align:left}
form.inline{display:flex;gap:8px;flex-wrap:wrap;margin:16px 0}input{padding:8px}</style>
</head><body>
<h1>HIS Quản lý Phiếu Khám — ${escapeHtml(APP_ENV.toUpperCase())} (${escapeHtml(APP_VERSION)} @ ${escapeHtml(NODE_NAME)})</h1>
<p>Người dùng: <strong>${escapeHtml(req.user.username)}</strong> (${escapeHtml(req.user.role)})</p>
<form method="post" action="/logout"><button type="submit">Đăng xuất</button></form>
<form class="inline" method="post" action="/orders">
  <input name="patient_code" placeholder="Mã BN (vd BN-1001)" required>
  <input name="patient_name" placeholder="Tên BN" required>
  <input name="service_name" placeholder="Dịch vụ khám" required>
  <input name="amount" type="number" min="0" value="200000" required>
  <button type="submit">Tạo phiếu</button>
</form>
<table><thead><tr><th>ID</th><th>Mã BN</th><th>Họ tên</th><th>Dịch vụ</th><th>Số tiền</th><th>Trạng thái</th></tr></thead>
<tbody>${rowsHtml}</tbody></table>
</body></html>`);
    } catch (err) {
      res.status(503).send(`Không đọc được dữ liệu CSDL: ${escapeHtml(err.message)}`);
    }
  });

  app.get("/orders", requireAuth, async (req, res) => {
    try {
      const limit = Math.min(Number(req.query.limit || 50), 200);
      const r = await db.query(
        "SELECT id, patient_code, patient_name, service_name, amount, status, created_by, created_at FROM orders ORDER BY id DESC LIMIT $1",
        [limit]
      );
      return res.status(200).json({ orders: r.rows });
    } catch (err) {
      return res.status(503).json({ error: "Không truy vấn được orders", detail: err.message });
    }
  });

  app.post("/orders", requireAuth, async (req, res) => {
    const patientCode = String(req.body.patient_code || "").trim();
    const patientName = String(req.body.patient_name || "").trim();
    const serviceName = String(req.body.service_name || "").trim();
    const amount = Number(req.body.amount);

    if (!patientCode || !patientName || !serviceName || !Number.isFinite(amount) || amount < 0) {
      return res.status(400).json({ error: "Dữ liệu phiếu khám không hợp lệ" });
    }

    try {
      const r = await db.query(
        `INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
         VALUES ($1, $2, $3, $4, 'pending', $5)
         RETURNING id, patient_code, patient_name, service_name, amount, status, created_by, created_at`,
        [patientCode, patientName, serviceName, Math.trunc(amount), req.user.username]
      );
      metrics.ordersCreatedTotal.inc();
      if (wantsJson(req)) {
        return res.status(201).json({ order: r.rows[0] });
      }
      return res.redirect("/");
    } catch (err) {
      // Mã lỗi PostgreSQL 25006: đang ở chế độ read-only (chẳng hạn mất quorum etcd ở S1)
      const isReadOnly = err && (err.code === "25006" || String(err.message).includes("read-only"));
      if (isReadOnly) {
        return res.status(503).json({
          error: "Hệ thống CSDL đang ở chế độ chỉ đọc (read-only), không thể lưu phiếu",
          code: err.code || "25006",
        });
      }
      return res.status(503).json({ error: "Không lưu được phiếu khám", detail: err.message });
    }
  });

  app.delete("/orders/:id", requireAuth, async (req, res) => {
    const id = Number(req.params.id);
    if (!Number.isInteger(id) || id <= 0) {
      return res.status(400).json({ error: "ID không hợp lệ" });
    }
    try {
      const r = await db.query("DELETE FROM orders WHERE id = $1 RETURNING id", [id]);
      if (r.rowCount === 0) {
        return res.status(404).json({ error: "Không tìm thấy phiếu" });
      }
      return res.status(200).json({ deleted_id: Number(r.rows[0].id) });
    } catch (err) {
      return res.status(503).json({ error: "Không xóa được phiếu", detail: err.message });
    }
  });

  return app;
}

if (require.main === module) {
  db.startCredentialWatcher();
  const app = createApp();
  const server = app.listen(PORT, "0.0.0.0", () => {
    auth.logAudit("server_started", { port: PORT, version: APP_VERSION, node: NODE_NAME });
  });

  const shutdown = async () => {
    server.close(async () => {
      await db.closePool();
      process.exit(0);
    });
  };
  process.on("SIGTERM", shutdown);
  process.on("SIGINT", shutdown);
}

module.exports = { createApp };
