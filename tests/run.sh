#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

SAMPLE_MMDb="https://raw.githubusercontent.com/ipinfo/sample-database/main/IPinfo%20Lite/ipinfo_lite_sample.mmdb"
SAMPLE_CSV="https://raw.githubusercontent.com/ipinfo/sample-database/main/IPinfo%20Lite/ipinfo_lite_sample.csv"

TMP_MMDb="/tmp/ipinfo_sample_$$.mmdb"
TMP_CSV="/tmp/ipinfo_sample_$$.csv"

cleanup() {
    rm -f "$TMP_MMDb" "$TMP_CSV"
    docker compose down &>/dev/null || true
}
trap cleanup EXIT

echo "=== Downloading sample database ==="
wget -q "$SAMPLE_MMDb" -O "$TMP_MMDb"
wget -q "$SAMPLE_CSV" -O "$TMP_CSV"

echo ""
echo "=== Direct MMDB validation (all CSV rows) ==="

LUA_PATH="./?.lua;./?/init.lua;;" lua5.4 - "$TMP_MMDb" "$TMP_CSV" <<'LUA'
local mmdb = require("mmdb")
local db = mmdb.open(arg[1])

local function parse_csv_line(line)
    local fields = {}
    local i = 1
    while i <= #line do
        if line:sub(i, i) == '"' then
            local j = i + 1
            while j <= #line and line:sub(j, j) ~= '"' do
                j = j + 1
            end
            table.insert(fields, line:sub(i + 1, j - 1))
            i = j + 2
        else
            local j = line:find(',', i) or #line + 1
            table.insert(fields, line:sub(i, j - 1))
            i = j + 1
        end
    end
    return fields
end

local fh = assert(io.open(arg[2], "r"))
local header = fh:read("*l")
local pass, fail = 0, 0

for line in fh:lines() do
    local cols = parse_csv_line(line)
    local network = cols[1]
    local exp_country = cols[3]
    local exp_continent = cols[5]
    local exp_asn = cols[6] or ""
    local exp_as_name = cols[7] or ""

    local ip = network:match("^([^/]+)")
    local result = db:search_ipv4(ip)

    local errors = {}
    if result then
        if result.country_code ~= exp_country then
            table.insert(errors, "country_code: expected " .. exp_country .. ", got " .. tostring(result.country_code))
        end
        if result.continent_code ~= exp_continent then
            table.insert(errors, "continent_code: expected " .. exp_continent .. ", got " .. tostring(result.continent_code))
        end
        local actual_asn = result.asn or ""
        if actual_asn ~= exp_asn then
            table.insert(errors, "asn: expected '" .. exp_asn .. "', got '" .. actual_asn .. "'")
        end
        local actual_as_name = result.as_name or ""
        if actual_as_name ~= exp_as_name then
            table.insert(errors, "as_name: expected '" .. exp_as_name .. "', got '" .. actual_as_name .. "'")
        end
    else
        table.insert(errors, "no result for " .. ip)
    end

    if #errors == 0 then
        pass = pass + 1
    else
        fail = fail + 1
        print("FAIL " .. ip)
        for _, e in ipairs(errors) do
            print("     " .. e)
        end
    end
end

fh:close()
print(pass .. "/" .. (pass + fail) .. " passed")
if fail > 0 then os.exit(1) end
LUA

echo ""
echo "=== Building Docker image ==="
docker compose build

echo ""
echo "=== Starting HAProxy container ==="
docker compose up -d

# Wait for HAProxy to be ready
for i in {1..30}; do
    if curl -sf http://localhost:8080/ &>/dev/null; then
        break
    fi
    sleep 1
done

echo ""
echo "=== Integration tests (all CSV rows via HAProxy) ==="

PASS=0
FAIL=0

# Read CSV, skip header, test each IPv4 row
while IFS= read -r line; do
    network=$(echo "$line" | awk -F',' '{print $1}' | tr -d '"')
    exp_country=$(echo "$line" | awk -F',' '{print $3}' | tr -d '"')
    ip=$(echo "$network" | cut -d'/' -f1)

    # Skip IPv6
    if echo "$ip" | grep -q ':'; then
        continue
    fi

    raw=$(curl -sf -m 5 -H "X-Client-IP: $ip" http://localhost:8080/ 2>/dev/null | tr -d '\r')
    if [ -z "$raw" ]; then
        echo "FAIL $ip - no response"
        FAIL=$((FAIL + 1))
        continue
    fi

    actual_country=$(echo "$raw" | grep "^Country:" | cut -d':' -f2- | xargs)
    if [ "$actual_country" = "$exp_country" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL $ip - expected '$exp_country', got '$actual_country'"
        FAIL=$((FAIL + 1))
    fi
done < <(tail -n +2 "$TMP_CSV")

echo ""
echo "Integration tests: $PASS/$((PASS + FAIL)) passed"

if [ $FAIL -gt 0 ]; then
    exit 1
fi

echo ""
echo "=== All tests passed ==="
