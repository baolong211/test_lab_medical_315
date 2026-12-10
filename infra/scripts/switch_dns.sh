#!/usr/bin/env bash
set -euo pipefail

# Chuyển bản ghi DNS gốc his.internal giữa VIP Site A (172.16.10.100) và Site B (172.16.110.100)
TARGET="${1:-}"
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
ZONE_FILE="${PROJECT_DIR}/runtime/coredns/db.his.internal"

[[ -f "${ZONE_FILE}" ]] || { echo "Không tìm thấy ${ZONE_FILE}. Hãy chạy 'make up' trước." >&2; exit 1; }

case "${TARGET}" in
  a|A)
    NEW_IP="172.16.10.100"
    ;;
  b|B)
    NEW_IP="172.16.110.100"
    ;;
  *)
    echo "Cách dùng: $0 {a|b}" >&2
    exit 1
    ;;
esac

NEW_SERIAL="$(date +%s)"
python3 - "${ZONE_FILE}" "${NEW_IP}" "${NEW_SERIAL}" <<'PYEOF'
import re, sys
path, new_ip, new_serial = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path, "r", encoding="utf-8").read()
text = re.sub(r"(\s+)\d+(\s*;\s*Serial)", rf"\g<1>{new_serial}\g<2>", text, count=1)
text = re.sub(r"^(@\s+IN\s+A\s+)\S+", rf"\g<1>{new_ip}", text, count=1, flags=re.MULTILINE)
open(path, "w", encoding="utf-8", newline="\n").write(text)
PYEOF

echo "[CoreDNS] Đã chuyển his.internal -> ${NEW_IP} (Site ${TARGET^^}, Serial ${NEW_SERIAL})."
