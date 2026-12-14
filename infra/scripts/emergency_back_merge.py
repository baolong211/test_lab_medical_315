#!/usr/bin/env python3
"""Tự động tạo Merge Request hợp nhất ngược nhánh khẩn cấp cio/* về develop trên GitLab."""

import argparse
import json
import sys
import httpx


def main() -> int:
    parser = argparse.ArgumentParser(description="Tạo MR back-merge từ nhánh khẩn cio/* về develop")
    parser.add_argument("--api-url", required=True)
    parser.add_argument("--token", required=True)
    parser.add_argument("--project-id", required=True)
    parser.add_argument("--source-branch", required=True)
    parser.add_argument("--target-branch", default="develop")
    args = parser.parse_args()

    api = args.api_url.rstrip("/")
    pid = args.project_id
    headers = {"PRIVATE-TOKEN": args.token}

    with httpx.Client(headers=headers, timeout=15.0) as client:
        existing = client.get(
            f"{api}/projects/{pid}/merge_requests",
            params={"state": "opened", "source_branch": args.source_branch, "target_branch": args.target_branch},
        )
        existing.raise_for_status()
        open_mrs = existing.json()
        if open_mrs:
            mr = open_mrs[0]
            print(json.dumps({"action": "existing", "mr_iid": mr["iid"], "web_url": mr.get("web_url", "")}, ensure_ascii=False))
            return 0

        payload = {
            "source_branch": args.source_branch,
            "target_branch": args.target_branch,
            "title": f"[Emergency Back-Merge] {args.source_branch} -> {args.target_branch}",
            "description": (
                f"MR tự động tạo khi có xử lý khẩn cấp trên nhánh `{args.source_branch}` "
                f"để đồng bộ ngược thay đổi về `{args.target_branch}`, tránh mất bản vá ở các lần phát hành sau."
            ),
            "labels": "emergency-back-merge",
            "remove_source_branch": False,
        }
        created = client.post(f"{api}/projects/{pid}/merge_requests", json=payload)
        created.raise_for_status()
        mr = created.json()
        print(json.dumps({"action": "created", "mr_iid": mr["iid"], "web_url": mr.get("web_url", "")}, ensure_ascii=False))
        return 0


if __name__ == "__main__":
    sys.exit(main())
