"use strict";

const { describe, it } = require("node:test");
const assert = require("node:assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");

const auth = require("../src/auth");
const { listMigrations } = require("../src/migrate");

describe("Kiểm thử hàm bảo mật & xác thực (auth.js)", () => {
  it("băm và kiểm tra mật khẩu bằng scrypt với salt ngẫu nhiên", () => {
    const h1 = auth.hashPassword("MatKhauTest#123");
    const h2 = auth.hashPassword("MatKhauTest#123");
    assert.notEqual(h1, h2);
    assert.equal(auth.verifyPassword("MatKhauTest#123", h1), true);
    assert.equal(auth.verifyPassword("SaiMatKhau", h1), false);
    assert.equal(auth.verifyPassword("MatKhauTest#123", "invalid"), false);
  });

  it("ký và xác thực session token HMAC-SHA256", () => {
    const secret = "test-signing-key-only";
    const token = auth.signSession({ sub: 1, username: "doctor1", role: "staff" }, secret, 60);
    const decoded = auth.verifySession(token, secret);
    assert.equal(decoded.username, "doctor1");
    assert.equal(decoded.role, "staff");

    // Sửa 1 ký tự chữ ký -> từ chối
    const tampered = `${token.slice(0, -1)}${token.endsWith("a") ? "b" : "a"}`;
    assert.equal(auth.verifySession(tampered, secret), null);

    // Token hết hạn -> từ chối
    const expired = auth.signSession({ sub: 1, username: "doctor1" }, secret, -5);
    assert.equal(auth.verifySession(expired, secret), null);
  });

  it("phân tích chuỗi Cookie chính xác", () => {
    const parsed = auth.parseCookies("a=1; his_session=abc.xyz; theme=light");
    assert.equal(parsed.his_session, "abc.xyz");
    assert.equal(parsed.theme, "light");
    assert.deepEqual(auth.parseCookies(""), {});
  });
});

describe("Kiểm thử sắp xếp thứ tự migration (migrate.js)", () => {
  it("đọc và sắp xếp đúng thứ tự up/down SQL", () => {
    const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "his-mig-"));
    try {
      fs.writeFileSync(path.join(tmpDir, "002_add_col.up.sql"), "SELECT 1;");
      fs.writeFileSync(path.join(tmpDir, "001_init.up.sql"), "SELECT 1;");
      fs.writeFileSync(path.join(tmpDir, "001_init.down.sql"), "SELECT 1;");

      const ups = listMigrations(tmpDir, "up");
      assert.deepEqual(
        ups.map((m) => m.version),
        ["001_init", "002_add_col"]
      );
      const downs = listMigrations(tmpDir, "down");
      assert.deepEqual(
        downs.map((m) => m.version),
        ["001_init"]
      );
    } finally {
      fs.rmSync(tmpDir, { recursive: true, force: true });
    }
  });
});
