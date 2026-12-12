#!/usr/bin/python3
"""Collect the node's cumulative usage counters and publish current account limits."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys

LIB = Path(__file__).resolve().parent
STATE = LIB.parent / "state"


def pg(*args):
    return subprocess.run(
        ["runuser", "-u", "postgres", "--", "psql", "-XqAt", "-v", "ON_ERROR_STOP=1",
         "-d", "26x_control", *args], check=True, capture_output=True, text=True, timeout=12,
    ).stdout.strip()


def update(code):
    node = json.loads((STATE / f"node-{code}.json").read_text())
    password = (STATE / f".vault-{code}").read_text().strip()
    counters = subprocess.run(
        ["sshpass", "-e", "ssh", "-T", "-o", "StrictHostKeyChecking=yes",
         "-o", f"UserKnownHostsFile={STATE / 'bandwidth-known-hosts'}", "-o", "ConnectTimeout=6",
         "-p", str(node["ssh_port"]), "-l", node["ssh_user"], "--", node["host"],
         "/usr/local/bin/xray api statsquery --server=127.0.0.1:10085 -pattern user"],
        env={**os.environ, "SSHPASS": password}, capture_output=True, check=True, text=True, timeout=18,
    )
    samples = {}
    for item in json.loads(counters.stdout).get("stat", []):
        match = re.fullmatch(r"user>>>(.{1,180})>>>traffic>>>(uplink|downlink)", item["name"])
        if match:
            label, direction = match.groups()
            sample = samples.setdefault(label, {"email": label, "up": 0, "down": 0})
            sample["up" if direction == "uplink" else "down"] = int(item.get("value", 0))
    pg("-v", "node=" + code, "-v", "samples=" + json.dumps(list(samples.values())),
       "-f", str(LIB / "collect-usage.sql"))
    subprocess.run(["bash", str(LIB / "publish-bandwidth.sh"), code], check=True, timeout=50)


if __name__ == "__main__":
    failed = []
    for code in pg("-c", "SELECT code FROM nodes WHERE status IN ('online','degraded') ORDER BY code").splitlines():
        try:
            if not re.fullmatch("[a-z0-9][a-z0-9-]{1,47}", code):
                raise ValueError("Invalid node code")
            update(code)
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            failed.append(code)
    if failed:
        sys.exit("Usage collection or rate-limit sync failed on " + ",".join(failed))
