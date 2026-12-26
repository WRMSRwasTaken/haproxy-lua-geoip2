#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."

echo "=== Unit tests ==="
lua5.4 tests/unit.lua
echo ""

SAMPLE_MMDb="https://raw.githubusercontent.com/ipinfo/sample-database/main/IPinfo%20Lite/ipinfo_lite_sample.mmdb"
SAMPLE_CSV="https://raw.githubusercontent.com/ipinfo/sample-database/main/IPinfo%20Lite/ipinfo_lite_sample.csv"

TMP_MMDb="/tmp/ipinfo_sample_$$.mmdb"
TMP_CSV="/tmp/ipinfo_sample_$$.csv"

MAXMIND="https://raw.githubusercontent.com/maxmind/MaxMind-DB/main"
TMP_MAXMIND="$(mktemp -d)"
MAXMIND_CONTAINER="haproxy-mmdb-maxmind"

cleanup() {
    rm -f "$TMP_MMDb" "$TMP_CSV"
    rm -rf "$TMP_MAXMIND"
    docker rm -f "$MAXMIND_CONTAINER" &>/dev/null || true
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
    local record = db:find(ip)
    local result = record and db:read(record)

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
echo "=== MaxMind: direct validation (all networks of the test data) ==="
for name in Country ASN; do
    wget -q "$MAXMIND/test-data/GeoLite2-$name-Test.mmdb" -O "$TMP_MAXMIND/$name.mmdb"
    wget -q "$MAXMIND/source-data/GeoLite2-$name-Test.json" -O "$TMP_MAXMIND/$name.json"
done
chmod -R a+rX "$TMP_MAXMIND"

# network, country, continent / network, number, name
jq -r '.[] | to_entries[] | [.key, .value.country.iso_code // "", .value.continent.code // ""] | join("|")' \
    "$TMP_MAXMIND/Country.json" >"$TMP_MAXMIND/Country.txt"
jq -r '.[] | to_entries[] | [.key, .value.autonomous_system_number // "", .value.autonomous_system_organization // ""]
    | join("|")' "$TMP_MAXMIND/ASN.json" >"$TMP_MAXMIND/ASN.txt"

lua5.4 - "$TMP_MAXMIND" <<'LUA'
local mmdb = require("mmdb")
local fail = 0
local function check(name, first, second)
    local db = mmdb.open(arg[1] .. "/" .. name .. ".mmdb")
    local count = 0
    for line in io.lines(arg[1] .. "/" .. name .. ".txt") do
        local ip, a, b = line:match("^([^/|]+)[^|]*|([^|]*)|(.*)$")
        local record = db:find(ip)
        local got_a = record and tostring(db:get(record, first) or "")
        local got_b = record and tostring(db:get(record, second) or "")
        count = count + 1
        if got_a ~= a or got_b ~= b then
            fail = fail + 1
            print("FAIL " .. line .. ": got " .. tostring(got_a) .. ", " .. tostring(got_b))
        end
    end
    print(name .. ": " .. count .. " networks")
    if count == 0 then fail = fail + 1 end
end
check("Country", { "country", "iso_code" }, { "continent", "code" })
check("ASN", { "autonomous_system_number" }, { "autonomous_system_organization" })
if fail > 0 then os.exit(1) end
LUA

echo ""
# Paths of its own in haproxy.cfg, and the names of the fields of MaxMind
check_maxmind() {
    local ip="$1" expected="$2" actual
    actual=$(curl -sf -m 5 -H "X-Client-IP: $ip" http://localhost:8081/ | tr -d '\r')
    if [ "$actual" = "$expected" ]; then
        PASS=$((PASS + 1))
    else
        echo "FAIL $ip - expected '$expected', got '$actual'"
        FAIL=$((FAIL + 1))
    fi
}

sed 's/lua-load /lua-load-per-thread /' tests/haproxy-maxmind.cfg >"$TMP_MAXMIND/per-thread.cfg"
grep -q "lua-load-per-thread " "$TMP_MAXMIND/per-thread.cfg"

for config in "$PWD/tests/haproxy-maxmind.cfg" "$TMP_MAXMIND/per-thread.cfg"; do
    echo "=== MaxMind: integration tests via HAProxy, $(basename "$config") ==="
    docker rm -f "$MAXMIND_CONTAINER" &>/dev/null || true
    docker run -d --name "$MAXMIND_CONTAINER" -p 8081:80 -v "$TMP_MAXMIND:/geoip:ro" \
        -v "$config:/usr/local/etc/haproxy/haproxy.cfg:ro" haproxy-lua-mmdb >/dev/null
    for _ in {1..30}; do
        curl -sf http://localhost:8081/ &>/dev/null && break
        sleep 1
    done

    PASS=0
    FAIL=0
    # native name|short name; HAProxy makes 0 of "nothing found"
    check_maxmind 81.2.69.142 "GB|GB|EU|EU|0|0"
    check_maxmind 67.43.156.1 "BT|BT|AS|AS|AS35908|AS35908"
    check_maxmind 1.128.0.1 "0|0|0|0|AS1221|AS1221"
    check_maxmind 10.0.0.1 "0|0|0|0|0|0"
    check_maxmind ::ffff:81.2.69.142 "GB|GB|EU|EU|0|0"
    check_maxmind 2001:218::1 "JP|JP|AS|AS|0|0"
    echo "MaxMind integration tests: $PASS/$((PASS + FAIL)) passed"

    # Many at once: each answer is right, and more than one thread has answered
    # (a file for each, so that they do not get mixed up)
    rm -rf "$TMP_MAXMIND/answers"
    mkdir "$TMP_MAXMIND/answers"
    seq 400 | xargs -P 16 -I{} curl -sS -m 5 -H "X-Client-IP: 67.43.156.1" -o "$TMP_MAXMIND/answers/{}" \
        -w '%{http_code} thread %header{x-thread}\n' http://localhost:8081/ >"$TMP_MAXMIND/answers.txt" || true
    RIGHT=$(grep -lxF 'BT|BT|AS|AS|AS35908|AS35908' "$TMP_MAXMIND"/answers/* | wc -l)
    THREADS=$(sed 's/.* thread //' "$TMP_MAXMIND/answers.txt" | sort -u | wc -l)
    echo "Parallel requests: $RIGHT/400 passed, $THREADS threads"
    if [ $FAIL -gt 0 ] || [ "$RIGHT" -ne 400 ] || [ "$THREADS" -lt 2 ]; then
        cat "$TMP_MAXMIND"/answers/* | sort | uniq -c | head -20
        sort "$TMP_MAXMIND/answers.txt" | uniq -c | head -20
        docker logs "$MAXMIND_CONTAINER"
        exit 1
    fi
    echo ""
done

echo "=== A wrong path stops HAProxy ==="
if docker run --rm -v "$PWD/tests/haproxy-maxmind.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" haproxy-lua-mmdb \
    haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg; then
    echo "FAIL: accepted without the databases"
    exit 1
fi

echo ""
echo "=== All tests passed ==="
