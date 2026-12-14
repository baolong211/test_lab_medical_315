#!/usr/bin/env python3
"""Cập nhật kết quả kiểm thử QC tự động lên GitLab (PASS -> gắn nhãn on-QC, FAIL -> mở Issue cho dev1)."""

import argparse
import json
import sys
import httpx


def main() -> int:
    parser = argparse.ArgumentParser(description="Báo cáo kết quả kiểm thử QC lên GitLab")
    parser.add_argument("--status", required=True, choices=["pass", "fail"])
    parser.add_argument("--api-url", required=True)
    parser.add_argument("--token", required=True)
    parser.add_argument("--project-id", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--summary", default="")
    args = parser.parse_args()

    api = args.api_url.rstrip("/")
    pid = args.project_id
    headers = {"PRIVATE-TOKEN": args.token}

    with httpx.Client(headers=headers, timeout=15.0) as client:
        if args.status == "pass":
            labeled = []
            # Ưu tiên MR đã merge gần nhất vào develop, nếu chưa có thì gắn vào MR đang mở tới develop
            for state in ("merged", "opened"):
                r = client.get(
                    f"{api}/projects/{pid}/merge_requests",
                    params={"state": state, "target_branch": "develop", "order_by": "updated_at", "sort": "desc", "per_page": 5},
                )
                r.raise_for_status()
                mrs = r.json()
                if mrs:
                    mr = mrs[0]
                    labels = list(dict.fromkeys((mr.get("labels") or []) + ["on-QC"]))
                    upd = client.put(
                        f"{api}/projects/{pid}/merge_requests/{mr['iid']}",
                        json={"labels": ",".join(labels)},
                    )
                    upd.raise_for_status()
                    labeled.append({"iid": mr["iid"], "state": state, "labels": labels})
                    break
            print(json.dumps({"status": "pass", "labeled_mrs": labeled}, ensure_ascii=False))
            return 0

        # Trạng thái FAIL -> tìm người dùng dev1 và mở Issue tự động
        u_resp = client.get(f"{api}/users", params={"username": "dev1"})
        u_resp.raise_for_status()
        users = u_resp.json()
        assignee_ids = [users[0]["id"]] if users else []

        short_sha = args.sha[:8]
        desc = (
            f"Kết quả chạy kiểm thử tự động trên môi trường **QC** thất bại tại commit `{args.sha}`.\n\n"
            f"- Giao cho: `@dev1`\n"
            f"- Chi tiết: {args.summary or 'Xem log job deploy_qc_scheduled trong GitLab CI.'}\n"
        )
        issue_payload = {
            "title": f"[QC-FAIL] Smoke test thất bại ({short_sha})",
            "description": desc,
            "labels": "qc-failed",
            "assignee_ids": assignee_ids,
        }
        i_resp = client.post(f"{api}/projects/{pid}/issues", json=issue_payload)
        i_resp.raise_for_status()
        issue = i_resp.json()
        print(json.dumps({"status": "fail", "issue_iid": issue["iid"], "title": issue["title"]}, ensure_ascii=False))
        return 0


if __name__ == "__main__":
    sys.exit(main())
