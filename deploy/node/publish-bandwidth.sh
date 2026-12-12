#!/usr/bin/env bash
set -euo pipefail
code=${1:?node code required}
trial_device=${2:-}
[[ "$code" =~ ^[a-z0-9][a-z0-9-]{1,47}$ ]]
state=${STATE_DIR:-/opt/26x-node/state}
lib=$(cd "$(dirname "$0")" && pwd)

# Serialize the snapshot and publish together, so an older meter run cannot
# overwrite a rule just installed for a newly issued credential.
exec 9>"$state/.bandwidth-$code.lock"
flock -w 25 9
pg=(runuser -u postgres -- psql -d 26x_control)
if [[ -n "${DB_URL:-}" ]]; then pg=(psql "$DB_URL"); fi
config=$("${pg[@]}" -XqAtw -v ON_ERROR_STOP=1 -v node="$code" -f "$lib/bandwidth-config.sql")
python3 -c '
import json, sys
rules = json.load(sys.stdin)["users"]
if not isinstance(rules, dict) or (sys.argv[1] and rules.get("26x-device-" + sys.argv[1], {}).get("mbps") != -1):
    sys.exit("Expected bandwidth rule is unavailable")
' "$trial_device" <<< "$config"
read -r host port user < <(python3 -c '
import json, sys
with open(sys.argv[1]) as f: n = json.load(f)
print(n["host"], int(n.get("ssh_port", 22)), n.get("ssh_user", "root"))
' "$state/node-$code.json")
SSHPASS="$(cat "$state/.vault-$code")" sshpass -e ssh -T -o ConnectTimeout=6 \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o StrictHostKeyChecking=yes \
    -o "UserKnownHostsFile=$state/bandwidth-known-hosts" -p "$port" -l "$user" -- "$host" \
    'set -eu
     test -d /etc/26x || install -d -m 755 /etc/26x
     tmp=$(mktemp /etc/26x/.bandwidth.XXXXXX)
     trap '\''rm -f "$tmp"'\'' EXIT
     cat > "$tmp"
     chown root:xray "$tmp"
     chmod 640 "$tmp"
     if ! cmp -s "$tmp" /etc/26x/bandwidth.json; then mv "$tmp" /etc/26x/bandwidth.json; fi' <<< "$config"
if [[ -n "$trial_device" ]]; then
    flock -u 9
    # Xray refreshes its policy on writes at most once per two seconds.
    sleep 2
fi
