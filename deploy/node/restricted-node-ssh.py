#!/usr/bin/env python3
"""Forced command for the control plane's regional node SSH key."""
import grp
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import uuid


def publish_limits():
    max_bytes = 16 * 1024 * 1024
    data = sys.stdin.buffer.read(max_bytes + 1)
    if len(data) > max_bytes:
        raise ValueError("Bandwidth configuration too large")
    config = json.loads(data)
    if not isinstance(config, dict) or not isinstance(config.get("users"), dict):
        raise ValueError("Invalid account limits")
    if config.get("nodeMbps") is not None and type(config["nodeMbps"]) is not int:
        raise ValueError("Invalid node limit")

    target = Path("/etc/26x/bandwidth.json")
    if target.exists() and target.read_bytes() == data:
        return
    with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".limits-", delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.flush()
            os.fchown(tmp.fileno(), 0, grp.getgrnam("xray").gr_gid)
            os.fchmod(tmp.fileno(), 0o640)
            os.fsync(tmp.fileno())
            os.replace(tmp.name, target)
        finally:
            Path(tmp.name).unlink(missing_ok=True)


def main():
    command = os.environ.get("SSH_ORIGINAL_COMMAND", "")
    stats = "/usr/local/bin/xray api statsquery --server=127.0.0.1:10085 -pattern user"
    if command == stats:
        os.execv("/usr/local/bin/xray", stats.split())

    device = re.fullmatch(
        r"python3 /usr/local/lib/26x/regional-device-user\.py 8443 ([a-f0-9-]{36})", command
    )
    if device:
        device_id = str(uuid.UUID(device[1]))
        os.execv("/usr/bin/python3", [
            "python3", "/usr/local/lib/26x/regional-device-user.py", "8443", device_id,
        ])

    # publish-bandwidth.sh sends this shell fragment on legacy nodes. Only
    # recognize the operation here. Never execute the remote command as shell.
    if command.startswith("set -eu\n") and "tmp=$(mktemp /etc/26x/.bandwidth.XXXXXX)" in command:
        publish_limits()
        return
    sys.exit("Unsupported node management operation")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError):
        sys.exit("Unable to complete node management operation")
