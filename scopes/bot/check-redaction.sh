#!/usr/bin/env bash
# Runs bot.alloy in the pinned Alloy image against the running stack's Loki
# (straight over the internal network, not through nginx). It feeds it a real
# journal file built from testdata/bot-journal.txt, with random fake secrets.
# Fails if a secret, a user or chat ID or an address arrives, if a label is
# wrong, if a JSON line stops being JSON, or if the debug line or another
# container's line arrives.
# Needs the compose stack up (at least loki). Run after changing bot.alloy.
# Its lines go to host="bot-redaction-check-<time>"; a delete request removes
# them (Loki's compactor deletes them within about two hours).
#
#   scopes/bot/check-redaction.sh
set -euo pipefail

cd "$(dirname "$0")"
ALLOY_IMAGE=$(sed -n 's/^readonly ALLOY_IMAGE="\(.*\)"$/\1/p' ../cointmu/alloy/check-redaction.sh)
readonly ALLOY_IMAGE
PROBE_IMAGE=$(sed -n 's/^readonly PROBE_IMAGE="\(.*\)"$/\1/p' ../cointmu/alloy/check-redaction.sh)
readonly PROBE_IMAGE
# Debian with systemd-journal-remote, the same image scopes/ups/check-ups.sh builds.
readonly TEST_IMAGE=cointmu-ups-test:local
readonly JOURNAL=testdata/bot-journal.txt
readonly EXPECTED_LINES=16
readonly WAIT_SECONDS=60
readonly TOKEN_SECRET_LENGTH=35
HOST_LABEL="bot-redaction-check-$(date +%s)"
readonly HOST_LABEL
readonly CONTAINER="alloy-bot-check-$$"
readonly VOLUME="bot-check-journal-$$"

# By compose labels, not `docker compose ps`: that needs the stack's .env.
loki_id=$(docker ps -q --filter label=com.docker.compose.project=cointmu-telemetry \
  --filter label=com.docker.compose.service=loki)
[[ -n "$loki_id" ]] || { echo "loki is not running (docker compose up -d loki)" >&2; exit 1; }
network=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{$name}}{{end}}' "$loki_id")

query="query_range?limit=100&since=1h&query=%7Bhost%3D%22$HOST_LABEL%22%7D"
probe() { docker run --rm --network "$network" "$PROBE_IMAGE" wget -qO- "$@"; }
fetch() { probe "http://loki:3100/loki/api/v1/$query"; }

work=$(mktemp -d)
cleanup() {
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  docker volume rm "$VOLUME" >/dev/null 2>&1 || true
  rm -rf "$work"
  probe --post-data= \
    "http://loki:3100/loki/api/v1/delete?query=%7Bhost%3D%22$HOST_LABEL%22%7D&start=$(date -d '-1 hour' +%s)" \
    >/dev/null || echo "could not request deletion of host=$HOST_LABEL" >&2
}
trap cleanup EXIT

# Fakes in the real formats: Telegram token, Discord bot token (base64url of a
# 19-digit bot ID, 6-char timestamp, 38-char HMAC), Discord webhook, 128-bit
# claim code, announcement signing key (0x + 64 hex), Expo access token (40
# base64url characters).
token_tail=$(openssl rand -hex 18)
TOKEN="$(shuf -i 100000000-999999999 -n 1):${token_tail:0:TOKEN_SECRET_LENGTH}"
discord_id=$(printf '%s' "$(shuf -i 1000000000000000000-9223372036854775807 -n 1)" | base64 | tr '+/' '-_' | tr -d '=')
DISCORD_TOKEN="$discord_id.$(openssl rand -hex 3).$(openssl rand -hex 19)"
WEBHOOK="https://discord.com/api/webhooks/$(shuf -i 100000000000000000-999999999999999999 -n 1)/$(openssl rand -hex 34)"
CLAIM=$(openssl rand -hex 16)
SIGNING_KEY="0x$(openssl rand -hex 32)"
EXPO_TOKEN=$(openssl rand -base64 30 | tr '+/' '-_')
export TOKEN DISCORD_TOKEN WEBHOOK CLAIM SIGNING_KEY EXPO_TOKEN

# The test lines in journal export format, stamped now, as the Docker journald
# driver writes them (CONTAINER_NAME, SYSLOG_IDENTIFIER = the compose tag).
journal_export() {
  local now i=0 name message
  now=$(date +%s%6N)
  while read -r name message; do
    [[ "$name" == "#"* ]] && continue
    i=$((i + 1))
    message=${message//@TOKEN@/$TOKEN}
    message=${message//@DISCORD_TOKEN@/$DISCORD_TOKEN}
    message=${message//@WEBHOOK@/$WEBHOOK}
    message=${message//@CLAIM@/$CLAIM}
    message=${message//@SIGNING_KEY@/$SIGNING_KEY}
    message=${message//@EXPO_TOKEN@/$EXPO_TOKEN}
    printf '__REALTIME_TIMESTAMP=%s\n__MONOTONIC_TIMESTAMP=%s\n_BOOT_ID=0123456789abcdef0123456789abcdef\nCONTAINER_NAME=%s\nSYSLOG_IDENTIFIER=cointmu-telegram-bot\nMESSAGE=%s\n\n' \
      "$((now + i))" "$i" "$name" "$message"
  done < "$JOURNAL"
}

docker build -q -t "$TEST_IMAGE" ../ups/testdata >/dev/null
docker volume create "$VOLUME" >/dev/null
journal_export | docker run --rm -i --network none -v "$VOLUME:/journal" "$TEST_IMAGE" \
  /lib/systemd/systemd-journal-remote -o /journal/check.journal - 2>/dev/null

# Throwaway files the push config expects; plain HTTP to Loki ignores both.
mkdir -p "$work/etc"
echo unused > "$work/etc/push-password"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj /CN=check -keyout "$work/etc/key.pem" -out "$work/etc/telemetry.crt" 2>/dev/null
chmod -R a+rX "$work"

docker run -d --name "$CONTAINER" --network "$network" \
  -e LOKI_PUSH_URL=http://loki:3100/loki/api/v1/push \
  -e LOKI_PUSH_USER=check \
  -e AGENT_HOST="$HOST_LABEL" \
  -e BOT_JOURNAL_PATH=/journal \
  -e BOT_CONTAINER= \
  -v "$PWD/bot.alloy:/etc/alloy/conf.d/bot.alloy:ro" \
  -v "$PWD/../../agent/push-logs.alloy:/etc/alloy/conf.d/push-logs.alloy:ro" \
  -v "$work/etc/push-password:/etc/alloy/push-password:ro" \
  -v "$work/etc/telemetry.crt:/etc/alloy/telemetry.crt:ro" \
  -v "$VOLUME:/journal:ro" \
  "$ALLOY_IMAGE" run --stability.level=experimental --storage.path=/tmp/alloy /etc/alloy/conf.d >/dev/null

result=""
for _ in $(seq "$WAIT_SECONDS"); do
  result=$(fetch)
  count=$(python3 -c 'import json,sys; print(sum(len(s["values"]) for s in json.load(sys.stdin)["data"]["result"]))' <<<"$result")
  (( count >= EXPECTED_LINES )) && break
  sleep 1
done
if (( count < EXPECTED_LINES )); then
  docker logs --tail 30 "$CONTAINER" >&2
fi

RESULT="$result" python3 - "$EXPECTED_LINES" <<'EOF'
import json, os, re, sys

expected = int(sys.argv[1])
streams = json.loads(os.environ["RESULT"])["data"]["result"]
lines = [(s["stream"], v[1]) for s in streams for v in s["values"]]
webhook = os.environ["WEBHOOK"]
secrets = [os.environ["TOKEN"], os.environ["DISCORD_TOKEN"], webhook, webhook.rsplit("/", 1)[1],
           os.environ["CLAIM"], os.environ["SIGNING_KEY"], os.environ["SIGNING_KEY"][2:],
           os.environ["EXPO_TOKEN"]]
ids = ["5550001234", "805550001234567890", "815550001234567890", "905550001234567890"]
addresses = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b|2001:db8")
markers = ["<bot-token>", "<discord-token>", "<discord-webhook>", '"<claim-code>"', '"<user>"',
           "<@<user>>", '"<chat>"', "<ip>", "ANNOUNCE_SIGNING_KEY=<signing-key>",
           '\\"signingKey\\":\\"<signing-key>\\"', "Bearer <access-token>",
           "EXPO_ACCESS_TOKEN=<access-token>"]
# Near misses in testdata: dotted values, hex, a censored token. They must survive.
kept = ['"user":"CointMU Feed#0420"',
        '"hash":"0x3df55dbfb9af3df55dbfb9af3df55dbfb9af3df55dbfb9af3df55dbfb9af1234"',
        '"path":"node_modules/discord.js/src/client/websocket/WebSocketShard.js"',
        '"host":"cdn.discordapp.com"', '"version":"14.28.1"',
        '"file":"cointmu-telegram-bot-1-data.backup.20261202-180700-snapshot-sqlite.db"',
        '"censored":"MTIzNDU2Nzg5MDEyMzQ1Njc4OTA.GaBcDe.**************************************"',
        '"signer":"0x9fA3b0C1d2E3f4051627384950a1b2c3d4e5f607"',
        '"tx":"0x5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f5e1f9876"']
errors = []
if len(lines) != expected:
    errors.append(f"expected {expected} lines, got {len(lines)}")
for labels, line in lines:
    print(f"{labels.get('level', '-'):5} {line}")
    if any(secret in line for secret in secrets):
        errors.append(f"secret not redacted: {line}")
    if any(i in line for i in ids) or addresses.search(line):
        errors.append(f"ID or address not redacted: {line}")
    if labels.get("job") != "cointmu-bot" or labels.get("scope") != "bot":
        errors.append(f"labels {labels}: {line}")
    if line.startswith("{"):
        try:
            json.loads(line)
        except ValueError:
            errors.append(f"no longer JSON: {line}")
levels = {labels.get("level") for labels, _ in lines}
if levels != {"info", "warn", "error", None}:
    errors.append(f"level labels {sorted(map(str, levels))}")
text = "\n".join(line for _, line in lines)
for marker in markers:
    if marker not in text:
        errors.append(f"no {marker} in any line")
for value in kept:
    if value not in text:
        errors.append(f"near miss changed or missing: {value}")
if "reply dropped" in text:
    errors.append("debug line was not dropped")
if "must not arrive" in text:
    errors.append("another container's line arrived")
for error in errors:
    print("FAIL:", error, file=sys.stderr)
sys.exit(1 if errors else 0)
EOF
echo "OK: redaction and labels as expected"
