#!/usr/bin/env bash
set -euo pipefail

# Sinh luật SLO bằng Sloth, sao chép rule cảnh báo và render cấu hình Alertmanager (Webhook + GoAlert + Telegram tùy chọn)
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${PROJECT_DIR}"

mkdir -p runtime/obs/rules
cp -f infra/observability/prometheus/rules/his-alerts.yml runtime/obs/rules/his-alerts.yml

docker run --rm -v "${PROJECT_DIR}:/workspace" -w /workspace his-tools:local \
  sloth generate -i /workspace/infra/observability/sloth/his-slo.yml -o /workspace/runtime/obs/rules/his-slo.yml

set -a
# shellcheck disable=SC1091
[[ -f runtime/obs.secrets.env ]] && source runtime/obs.secrets.env
# shellcheck disable=SC1091
[[ -f runtime/obs/goalert.env ]] && source runtime/obs/goalert.env
set +a

docker run --rm -i -v "${PROJECT_DIR}:/workspace" -w /workspace \
  -e "GOALERT_AM_WEBHOOK_URL=${GOALERT_AM_WEBHOOK_URL:-}" \
  -e "TELEGRAM_BOT_TOKEN=${TELEGRAM_BOT_TOKEN:-}" \
  -e "TELEGRAM_CHAT_ID=${TELEGRAM_CHAT_ID:-}" \
  his-tools:local python3 - <<'PYEOF'
import os
import yaml

goalert_url = os.environ.get("GOALERT_AM_WEBHOOK_URL", "").strip()
tg_token = os.environ.get("TELEGRAM_BOT_TOKEN", "").strip()
tg_chat = os.environ.get("TELEGRAM_CHAT_ID", "").strip()

s1_webhooks = [{"url": "http://172.16.40.66:8080/webhook/s1", "send_resolved": True}]
if goalert_url:
    s1_webhooks.append({"url": goalert_url, "send_resolved": True})

s1_receiver = {"name": "s1-escalation", "webhook_configs": s1_webhooks}
ops_receiver = {"name": "ops-webhook", "webhook_configs": [{"url": "http://172.16.40.66:8080/webhook/ops", "send_resolved": True}]}

if tg_token and tg_chat:
    tg_cfg = {"bot_token": tg_token, "chat_id": int(tg_chat), "send_resolved": True, "parse_mode": "HTML"}
    s1_receiver["telegram_configs"] = [tg_cfg]
    ops_receiver["telegram_configs"] = [tg_cfg]

cfg = {
    "global": {"resolve_timeout": "5m"},
    "route": {
        "receiver": "ops-webhook",
        "group_by": ["alertname", "severity", "env"],
        "group_wait": "10s",
        "group_interval": "30s",
        "repeat_interval": "1h",
        "routes": [
            {
                "matchers": ['alertname="Watchdog"'],
                "receiver": "site-b-watchdog",
                "group_wait": "5s",
                "group_interval": "15s",
                "repeat_interval": "30s",
            },
            {
                "matchers": ['severity="S1"'],
                "receiver": "s1-escalation",
                "group_wait": "5s",
                "group_interval": "15s",
                "repeat_interval": "15m",
            },
        ],
    },
    "inhibit_rules": [
        {
            "source_matchers": ['severity="S1"'],
            "target_matchers": ['severity=~"S2|S3"'],
            "equal": ["env"],
        }
    ],
    "receivers": [
        {
            "name": "site-b-watchdog",
            "webhook_configs": [{"url": "http://172.16.40.254:3001/watchdog", "send_resolved": False}],
        },
        s1_receiver,
        ops_receiver,
    ],
}

with open("/workspace/runtime/obs/alertmanager.yml", "w", encoding="utf-8", newline="\n") as f:
    yaml.safe_dump(cfg, f, sort_keys=False, allow_unicode=True)
print("[obs] Đã tạo runtime/obs/alertmanager.yml và runtime/obs/rules/his-slo.yml.")
PYEOF
