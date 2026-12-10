"use strict";

const db = require("./db");
const { hashPassword } = require("./auth");

const SAMPLE_SERVICES = [
  "Khám nội tổng quát",
  "Xét nghiệm huyết học",
  "Chụp X-quang ngực",
  "Siêu âm ổ bụng",
  "Điện tim đồ",
];

/**
 * Nạp dữ liệu mẫu tổng hợp (đã che thông tin cá nhân) cho môi trường DEV/QC.
 * Tuyệt đối không chứa mật khẩu cứng trong mã nguồn: đọc từ biến môi trường SEED_*_PASS.
 */
async function seed() {
  const adminPass = process.env.SEED_ADMIN_PASS;
  const staffPass = process.env.SEED_STAFF_PASS;
  const qcPass = process.env.SEED_QC_PASS || staffPass;

  if (!adminPass || !staffPass) {
    throw new Error("Thiếu biến môi trường SEED_ADMIN_PASS hoặc SEED_STAFF_PASS.");
  }

  const users = [
    { username: "admin", password: adminPass, role: "admin" },
    { username: "doctor1", password: staffPass, role: "staff" },
    { username: "qc", password: qcPass, role: "qc" },
  ];

  for (const u of users) {
    const hash = hashPassword(u.password);
    await db.query(
      `INSERT INTO users (username, password_hash, role)
       VALUES ($1, $2, $3)
       ON CONFLICT (username) DO UPDATE SET password_hash = EXCLUDED.password_hash, role = EXCLUDED.role`,
      [u.username, hash, u.role]
    );
  }
  console.log("[seed] Đã khởi tạo tài khoản mẫu (admin, doctor1, qc).");

  const countRes = await db.query("SELECT COUNT(*)::int AS cnt FROM orders");
  if (countRes.rows[0].cnt === 0) {
    for (let i = 1; i <= 15; i += 1) {
      const code = `BN-${String(i).padStart(4, "0")}`;
      const maskedName = `Bệnh nhân mẫu #${i} (***)`;
      const svc = SAMPLE_SERVICES[i % SAMPLE_SERVICES.length];
      const amount = 150000 + (i % 5) * 50000;
      await db.query(
        `INSERT INTO orders (patient_code, patient_name, service_name, amount, status, created_by)
         VALUES ($1, $2, $3, $4, 'completed', 'seed')`,
        [code, maskedName, svc, amount]
      );
    }
    console.log("[seed] Đã nạp 15 phiếu khám giả lập (đã che danh tính).");
  } else {
    console.log("[seed] Bảng orders đã có dữ liệu, bỏ qua bước chèn mẫu.");
  }
}

if (require.main === module) {
  seed()
    .then(() => db.closePool())
    .catch(async (err) => {
      console.error(`[seed] LỖI: ${err.message}`);
      await db.closePool().catch(() => {});
      process.exit(1);
    });
}

module.exports = { seed };
