#!/usr/bin/env bash
# Tests the proxy's route to the CointMU-Bot announcement feed against a
# throwaway copy of the stack (testing/stack.sh) and a stub bot that echoes the
# headers it gets. Checks:
# - the proxy starts with no bot on the bot-feed network
# - GET /v1/announcements and POST /v1/push-tokens reach "cointmu-bot:8080"
#   with X-Real-IP set to the client address (a client's own value replaced)
#   and X-Forwarded-For, Forwarded and X-Scope-OrgID cleared
# - other /v1/ paths stay on the admin-only default (403)
# - the access log lines for the feed carry no client address
# - with the bot gone the feed answers 502 and the proxy keeps running
# Tests committed files only.
#
#   testing/check-bot-feed.sh
set -euo pipefail

cd "$(dirname "$0")/.."
readonly PROJECT="cointmu-botfeed-check-$$"
readonly STUB="$PROJECT-bot"
readonly CLIENT_IP=127.0.0.1
readonly SPOOFED_IP=203.0.113.7
readonly FORBIDDEN=403 BAD_GATEWAY=502
readonly EXPECTED_HEADERS="real=$CLIENT_IP xff= fwd= org= proto=https"

# shellcheck source=testing/stack.sh
. testing/stack.sh
cleanup() {
  docker rm -f "$STUB" >/dev/null 2>&1 || true
  stack_cleanup
}
trap cleanup EXIT

nginx_image=$(sed -n 's|^ *image: \(nginxinc/nginx-unprivileged:.*\)$|\1|p' compose.yml)
test -n "$nginx_image"

# $1 method, $2 path: the stub's echo line, or wget's error.
request() {
  local post=()
  [[ "$1" == POST ]] && post=(--post-data '{"token":"ExponentPushToken[check]"}')
  compose exec -T proxy wget -qO- --no-check-certificate "${post[@]}" \
    --header "Host: localhost" --header "X-Real-IP: $SPOOFED_IP" \
    --header "X-Forwarded-For: $SPOOFED_IP" --header "Forwarded: for=$SPOOFED_IP" \
    --header "X-Scope-OrgID: other" "https://127.0.0.1:8443$2" </dev/null 2>&1
}

# $1 path, $2 status: busybox wget prints the status in its error.
gives_status() { [[ "$(request GET "$1")" == *"$2"* ]]; }

# $1 method, $2 path.
check_forwarded() {
  local got
  got=$(request "$1" "$2")
  if [[ "$got" == "$1 $2 $EXPECTED_HEADERS" ]]; then pass "$1 $2 reaches the bot, headers as expected"
  else fail "$1 $2: $got"; fi
}

start_stub() {
  docker run -d --name "$STUB" --network "${PROJECT}_bot-feed" --network-alias cointmu-bot \
    -v "$repo/testing/bot-feed-stub.conf:/etc/nginx/conf.d/default.conf:ro" "$nginx_image" >/dev/null
}

prepare_stack
compose up -d --no-deps proxy >"$work/up.log" 2>&1 || { cat "$work/up.log" >&2; exit 1; }
wait_for "proxy answers with no bot ($BAD_GATEWAY)" gives_status /v1/announcements "$BAD_GATEWAY"

start_stub
wait_for "feed reaches the stub bot" gives_status /v1/announcements "GET /v1/announcements real="
check_forwarded GET /v1/announcements
check_forwarded POST /v1/push-tokens
check "other /v1/ path is admin-only ($FORBIDDEN)" gives_status /v1/other "$FORBIDDEN"
check "unknown suffix is admin-only ($FORBIDDEN)" gives_status /v1/announcements/x "$FORBIDDEN"

feed_log=$(compose logs --no-log-prefix proxy | grep '/v1/announcements' || true)
check "feed requests are logged" test -n "$feed_log"
if grep -qF -e "$CLIENT_IP" -e "$SPOOFED_IP" <<<"$feed_log"; then fail "client address in the access log: $feed_log"
else pass "no client address in the feed's access log"; fi

docker rm -f "$STUB" >/dev/null
wait_for "bot gone: $BAD_GATEWAY, proxy still up" gives_status /v1/announcements "$BAD_GATEWAY"

(( failures == 0 )) || { echo "$failures check(s) failed" >&2; exit 1; }
echo "OK: bot feed route as expected"
