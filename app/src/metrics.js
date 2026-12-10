"use strict";

const client = require("prom-client");

const register = new client.Registry();
client.collectDefaultMetrics({ register, prefix: "his_nodejs_" });

const httpRequestsTotal = new client.Counter({
  name: "his_http_requests_total",
  help: "Tổng số HTTP requests theo phương thức, route và mã trạng thái",
  labelNames: ["method", "route", "status_code"],
  registers: [register],
});

const httpRequestDuration = new client.Histogram({
  name: "his_http_request_duration_seconds",
  help: "Thời gian xử lý HTTP request (giây) để đo SLO p95 < 0.8s",
  labelNames: ["method", "route", "status_code"],
  buckets: [0.01, 0.05, 0.1, 0.25, 0.5, 0.8, 1.5, 3.0],
  registers: [register],
});

const ordersCreatedTotal = new client.Counter({
  name: "his_orders_created_total",
  help: "Số lượt tiếp nhận/tạo phiếu khám (chỉ số nghiệp vụ Lớp 4)",
  registers: [register],
});

const authFailuresTotal = new client.Counter({
  name: "his_auth_failures_total",
  help: "Số lần đăng nhập thất bại theo nhóm quyền",
  labelNames: ["role"],
  registers: [register],
});

module.exports = {
  register,
  httpRequestsTotal,
  httpRequestDuration,
  ordersCreatedTotal,
  authFailuresTotal,
};
