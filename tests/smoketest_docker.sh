#!/usr/bin/env bash

TARGET_URL="${TARGET_URL:-http://localhost:8080/}"

GREEN="\033[0;32m"
RED="\033[0;31m"
YELLOW="\033[0;33m"
BOLD="\033[1m"
RESET="\033[0m"

# Test cases dataset
TEST_CASES=(
    "8.8.8.8|US|NA|AS15169|Google"
    "1.1.1.1|AU|OC|AS13335|Cloudflare"
    "9.9.9.9|US|NA|AS19281|Quad9"
    "208.67.222.222|US|NA|AS36692|OpenDNS"
    "18.9.22.69|US|NA|AS3|Massachusetts Institute"
)

PASSED=0
FAILED=0

# Extract value for key regardless of tabs/spaces around the colon
get_val() {
  local key="$1"
  local text="$2"
  echo "$text" | grep -i "^[[:space:]]*${key}[[:space:]]*:" | cut -d':' -f2- | xargs
}

echo -e "${BOLD}Starting GeoIP Suite against ${TARGET_URL}${RESET}\n"

for test_case in "${TEST_CASES[@]}"; do
  IFS="|" read -r ip exp_country exp_continent exp_asn exp_org_match <<< "$test_case"

  # Fetch response and strip \r immediately to prevent terminal corruption
  raw_output=$(curl -s -m 5 -H "X-Client-IP: $ip" "$TARGET_URL" 2>&1 | tr -d '\r')
  curl_exit=$?

  if [ $curl_exit -ne 0 ]; then
    echo -e "[${RED}FAIL${RESET}] ${BOLD}$ip${RESET} - Curl failed (exit code $curl_exit)"
    ((FAILED++))
    continue
  fi

  if [ -z "$raw_output" ]; then
    echo -e "[${RED}FAIL${RESET}] ${BOLD}$ip${RESET} - Received empty response from server"
    ((FAILED++))
    continue
  fi

  # First non-empty line as status
  actual_status=$(echo "$raw_output" | head -n 1 | xargs)

  # Robust field extraction
  actual_country=$(get_val "Country" "$raw_output")
  actual_continent=$(get_val "Continent" "$raw_output")
  actual_asn=$(get_val "ASN" "$raw_output")
  actual_asn_org=$(get_val "ASN-Org" "$raw_output")

  case_errors=()

  [ "$actual_status" != "OK" ] && case_errors+=("Status: expected 'OK', got '$actual_status'")
  [ "$actual_country" != "$exp_country" ] && case_errors+=("Country: expected '$exp_country', got '$actual_country'")
  [ "$actual_continent" != "$exp_continent" ] && case_errors+=("Continent: expected '$exp_continent', got '$actual_continent'")
  [ "$actual_asn" != "$exp_asn" ] && case_errors+=("ASN: expected '$exp_asn', got '$actual_asn'")

  if [[ ! "$actual_asn_org" =~ $exp_org_match ]]; then
    case_errors+=("ASN-Org: expected to contain '$exp_org_match', got '$actual_asn_org'")
  fi

  if [ ${#case_errors[@]} -eq 0 ]; then
    echo -e "[${GREEN}PASS${RESET}] ${BOLD}$ip${RESET} -> $actual_country | $actual_continent | $actual_asn | $actual_asn_org"
    ((PASSED++))
  else
    echo -e "[${RED}FAIL${RESET}] ${BOLD}$ip${RESET}"
    for err in "${case_errors[@]}"; do
      echo -e "       ${RED}↳ ${err}${RESET}"
    done
    echo -e "       ${YELLOW}Raw server output:${RESET}"
    echo "$raw_output" | sed 's/^/         | /'
    ((FAILED++))
  fi
done

echo ""
echo "=================================================="
echo -e "Results: ${GREEN}${PASSED} passed${RESET}, ${RED}${FAILED} failed${RESET}"
echo "=================================================="

[ $FAILED -eq 0 ] && exit 0 || exit 1
