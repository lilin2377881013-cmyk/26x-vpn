#!/usr/bin/env bash
set -euo pipefail
source /opt/26x-node/lib/common.sh
rows=$(db "SELECT code FROM nodes WHERE status IN ('online','degraded') ORDER BY code")
failed=0
while read -r code; do
    [[ -n "$code" ]] || continue
    if ! DB_URL="$DB_URL" STATE_DIR="$STATE_DIR" bash /opt/26x-node/lib/publish-bandwidth.sh "$code"; then
        failed=1
    fi
done <<< "$rows"
exit "$failed"
