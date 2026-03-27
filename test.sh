#!/usr/bin/env bash
# Verification script for Envoy Gateway PoC
# Uses kubectl port-forward since the NLB is internal (VPC-only).
#
# Usage: ./test.sh [gateway-name] [gateway-namespace]
#
# Defaults: gateway=poc-eg-gateway  namespace=poc-envoy-gw

set -euo pipefail

GATEWAY_NAME="${1:-poc-eg-gateway}"
GATEWAY_NS="${2:-poc-envoy-gw}"
CONTROLLER_NS="envoy-gateway-system"
PORT=18080
BASE="http://localhost:${PORT}"
PASS=0
FAIL=0

# Dynamically resolve the envoy proxy Service from the owning gateway label
SVC=$(kubectl get svc -n "${CONTROLLER_NS}" \
  -l "gateway.envoyproxy.io/owning-gateway-namespace=${GATEWAY_NS},gateway.envoyproxy.io/owning-gateway-name=${GATEWAY_NAME}" \
  -o jsonpath='{.items[0].metadata.name}')

if [ -z "$SVC" ]; then
  echo "Error: no envoy proxy Service found for gateway ${GATEWAY_NS}/${GATEWAY_NAME}" >&2
  exit 1
fi

# ── Colours ────────────────────────────────────────────────────────────────────
GREEN='\033[0;32m'
RED='\033[0;31m'
BOLD='\033[1m'
RESET='\033[0m'

pass() { echo -e "  ${GREEN}✓${RESET} $1"; PASS=$((PASS + 1)); }
fail() { echo -e "  ${RED}✗${RESET} $1"; FAIL=$((FAIL + 1)); }

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    pass "$label → $got"
  else
    fail "$label → got '$got', want '$want'"
  fi
}

assert_present() {
  local label="$1" got="$2"
  if [ -n "$got" ] && [ "$got" != "(missing)" ] && [ "$got" != "null" ]; then
    pass "$label → $got"
  else
    fail "$label → missing or empty"
  fi
}

assert_absent() {
  local label="$1" got="$2"
  if [ -z "$got" ]; then
    pass "$label → absent"
  else
    fail "$label → expected absent, got '$got'"
  fi
}

# ── Port-forward ───────────────────────────────────────────────────────────────
setup_portforward() {
  # Kill any existing port-forward on PORT
  kill "$(lsof -ti :${PORT})" 2>/dev/null || true
  sleep 1
  kubectl port-forward "svc/${SVC}" "${PORT}:80" -n "${CONTROLLER_NS}" > /tmp/envoy-gw-pf.log 2>&1 &
  PF_PID=$!

  echo "Waiting for port-forward (pid ${PF_PID}) to be ready..."
  for i in $(seq 1 15); do
    if curl -so /dev/null --connect-timeout 2 "${BASE}/"; then
      echo "Ready."
      return
    fi
    sleep 1
  done
  echo "Port-forward failed to start. Check /tmp/envoy-gw-pf.log" >&2
  exit 1
}

teardown_portforward() {
  kill "$(lsof -ti :${PORT})" 2>/dev/null || true
}

get_path()          { curl -sf "${BASE}$1" | python3 -c "import sys,json; print(json.load(sys.stdin)['path'])" 2>/dev/null; }
get_req_header()    { curl -sf "${BASE}$1" | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('headers',{}).get('$2',''))" 2>/dev/null; }
get_resp_header()   { curl -sI "${BASE}$1" | grep -i "^$2:" | awk '{print $2}' | tr -d '\r'; }
get_http_code()     { curl -so /dev/null -w "%{http_code}" "${BASE}$1"; }

# ── Tests ──────────────────────────────────────────────────────────────────────
test_uc1_regex_rewrite() {
  echo -e "\n${BOLD}UC1: Regex URL Rewrite${RESET}"
  echo "  nginx equivalent: rewrite ^/api/activity(/|\$)(.*) /\$2 break"
  echo ""

  assert_eq "/api/activity → /"              "$(get_path /api/activity)"           "/"
  assert_eq "/api/activity/ → /"             "$(get_path /api/activity/)"          "/"
  assert_eq "/api/activity/users → /users"   "$(get_path /api/activity/users)"     "/users"
  assert_eq "/api/activity/users/123 → /users/123" "$(get_path /api/activity/users/123)" "/users/123"

  # Boundary check: /api/activityfoo must NOT be rewritten (no slash/end boundary)
  assert_eq "/api/activityfoo → /api/activityfoo (no rewrite)" \
    "$(get_path /api/activityfoo)" "/api/activityfoo"

  # Unrelated path must pass through untouched
  assert_eq "/other → /other (no rewrite)" \
    "$(get_path /other)" "/other"
}

test_uc2_request_headers() {
  echo -e "\n${BOLD}UC2: Request Header Injection (backend sees)${RESET}"
  echo "  nginx equivalent: proxy_set_header"
  echo ""

  # Static header
  assert_eq "X-Custom-Tenant injected" \
    "$(get_req_header /api x-custom-tenant)" "poc-tenant"

  # Dynamic header from Envoy format string %REQ(X-Forwarded-For)%
  assert_present "X-Real-Ip injected (dynamic from X-Forwarded-For)" \
    "$(get_req_header /api x-real-ip)"

  # Dynamic protocol from %REQ(:scheme)%
  assert_present "X-Forwarded-Proto injected" \
    "$(get_req_header /api x-forwarded-proto)"
}

test_uc2_response_headers() {
  echo -e "\n${BOLD}UC2: Response Header Injection (client sees)${RESET}"
  echo "  nginx equivalent: add_header / more_clear_headers"
  echo ""

  assert_eq "X-Frame-Options: SAMEORIGIN" \
    "$(get_resp_header /api x-frame-options)" "SAMEORIGIN"

  assert_eq "X-Content-Type-Options: nosniff" \
    "$(get_resp_header /api x-content-type-options)" "nosniff"

  assert_present "Strict-Transport-Security set" \
    "$(get_resp_header /api strict-transport-security)"

  # Arbitrary custom header — not possible with AWS LBC
  assert_eq "X-Custom-Response: envoy-gw-poc (arbitrary header)" \
    "$(get_resp_header /api x-custom-response)" "envoy-gw-poc"

  # Server header should be removed
  assert_absent "Server header removed" \
    "$(get_resp_header /api server)"
}

test_uc2_header_routing() {
  echo -e "\n${BOLD}UC2: Header-Based Routing${RESET}"
  echo "  nginx equivalent: if (\$http_x_api_version = v2)"
  echo ""

  # With matching header → routed to v2 rule (200)
  code=$(curl -so /dev/null -w "%{http_code}" "${BASE}/api/v2" -H "X-API-Version: v2")
  assert_eq "/api/v2 + X-API-Version:v2 → 200" "$code" "200"

  # Without header → falls to catch-all (200)
  code=$(curl -so /dev/null -w "%{http_code}" "${BASE}/api/v2")
  assert_eq "/api/v2 (no header) → 200 (catch-all)" "$code" "200"

  # Confirm wrong header value doesn't match the v2 rule
  code=$(curl -so /dev/null -w "%{http_code}" "${BASE}/api/v2" -H "X-API-Version: v1")
  assert_eq "/api/v2 + X-API-Version:v1 → 200 (catch-all, not v2 rule)" "$code" "200"
}

# ── Main ───────────────────────────────────────────────────────────────────────
echo -e "${BOLD}=== Envoy Gateway PoC Verification ===${RESET}"
echo "Gateway           : ${GATEWAY_NS}/${GATEWAY_NAME}"
echo "Proxy service     : ${CONTROLLER_NS}/${SVC}"
echo "Port-forward      : localhost:${PORT}"

setup_portforward
trap teardown_portforward EXIT

test_uc1_regex_rewrite
test_uc2_request_headers
test_uc2_response_headers
test_uc2_header_routing

# ── Summary ───────────────────────────────────────────────────────────────────
echo ""
echo -e "${BOLD}=== Summary ===${RESET}"
TOTAL=$((PASS + FAIL))
if [ "$FAIL" -eq 0 ]; then
  echo -e "${GREEN}All ${TOTAL} tests passed.${RESET}"
  exit 0
else
  echo -e "${RED}${FAIL}/${TOTAL} tests failed.${RESET}"
  exit 1
fi
