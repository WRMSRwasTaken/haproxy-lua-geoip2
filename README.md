# HAProxy Lua MMDB

Lua converter for HAProxy that looks up the country and network (ASN) of an
address in local `.mmdb` files. It reads GeoLite2 of MaxMind and IPinfo Lite.

Based on [toonvd/haproxy-lua-geoip2](https://github.com/toonvd/haproxy-lua-geoip2).
What is different here:

- MaxMind and IPinfo are both supported, also mixed. The names of the fields work
  with either, so `haproxy.cfg` can stay as it is when you change the files.
- Paths and other options are set in `haproxy.cfg`.
- With MaxMind, only the needed fields are read.
- The ASN is only the number, without `AS`.
- The cache is an LRU cache: when it is full, it drops the address that was not
  used for longest, instead of all. It can be resized or turned off.
- The reader is faster, and a missing file is reported instead of ignored.
- Addresses like `::ffff:192.0.2.1` are supported. HAProxy has them for IPv4
  clients if `bind` has the option `v4v6`.

## Installation

Needs HAProxy with Lua 5.3 or later.

1. Get the databases: [GeoLite2](https://dev.maxmind.com/geoip/geolite2-free-geolocation-data)
   Country and ASN, or [IPinfo Lite](https://ipinfo.io/developers/ipinfo-lite-database).
2. Copy `haproxy_mmdb.lua` and `mmdb.lua` to `/etc/haproxy/geoip/`.
3. Load the script in `haproxy.cfg`:

```haproxy
global
    tune.lua.bool-sample-conversion normal
    lua-prepend-path /etc/haproxy/geoip/?.lua
    # MaxMind
    lua-load /etc/haproxy/geoip/haproxy_mmdb.lua country=/var/lib/GeoIP/GeoLite2-Country.mmdb asn=/var/lib/GeoIP/GeoLite2-ASN.mmdb
    # or IPinfo
    #lua-load /etc/haproxy/geoip/haproxy_mmdb.lua db=/var/lib/GeoIP/ipinfo_lite.mmdb
```

4. Check it with `haproxy -c -f /etc/haproxy/haproxy.cfg`, then reload HAProxy.

HAProxy asks for `tune.lua.bool-sample-conversion` as soon as a script is loaded.
This one returns no booleans, so the value does not matter to it.

HAProxy reads the files only when it starts, so reload it after each update of
the databases.

## Options

They follow the name of the script in the `lua-load` line, as `name=value`.

| Option | Default | Description |
|---|---|---|
| `country` | see below | File for lookups of `country` |
| `asn` | see below | File for lookups of `asn` |
| `db` | none | One file for both, such as IPinfo Lite. It is loaded only once |
| `read` | `auto` | `fields`: read only the needed fields. `record`: read the whole record. `auto`: `fields` for MaxMind, `record` for IPinfo |
| `cache` | `on` | LRU cache of the addresses used last. `on`: 5000 per file, `off`: none, or a number |

Without `country`, `asn` and `db`, the first of these files in `/var/lib/GeoIP`
is used:

- for `country`: `GeoLite2-Country.mmdb`, `ipinfo.mmdb`, `ipinfo_lite.mmdb`
- for `asn`: `GeoLite2-ASN.mmdb`, `ipinfo.mmdb`, `ipinfo_lite.mmdb`

If only one of `country` and `asn` is set, lookups of the other one find nothing,
and HAProxy logs a warning about it once.

HAProxy does not start if a file is missing or broken, or an option is wrong.

## One copy per thread

With `lua-load`, only one thread at a time can run Lua. `lua-load-per-thread`
gives each thread a copy of its own, so that they do not wait for each other:

```haproxy
lua-load-per-thread /etc/haproxy/geoip/haproxy_mmdb.lua db=/var/lib/GeoIP/ipinfo_lite.mmdb
```

The options are the same. Each thread then has the databases in memory and a
cache of its own, so 8 threads need 8 times the memory. This pays off with very
many requests, or if other scripts loaded with `lua-load` are slow. Otherwise
`lua-load` is the better choice.

## Usage

`lua.mmdb_lookup(<country or asn>[,<field>])`

```haproxy
http-request set-header X-Country   %[src,lua.mmdb_lookup(country)]
http-request set-header X-Continent %[src,lua.mmdb_lookup(country,continent_code)]
http-request set-header X-ASN       %[src,lua.mmdb_lookup(asn)]
http-request set-header X-ASN-Org   %[src,lua.mmdb_lookup(asn,as_name)]
```

These fields work with both providers:

| Lookup of | Field | Example | Also as, from MaxMind |
|---|---|---|---|
| `country` | `country_code` (default) | `US` | `country,iso_code` |
| `country` | `country_name` | `United States` | `country,names,en` |
| `country` | `continent_code` | `NA` | `continent,code` |
| `country` | `continent_name` | `North America` | `continent,names,en` |
| `asn` | `asn` (default) | `15169` | `autonomous_system_number` |
| `asn` | `as_name` | `Google LLC` | `autonomous_system_organization` |

The ASN is only the number, also with IPinfo, so it can be compared as one:

```haproxy
acl banned_asn src,lua.mmdb_lookup(asn) -m int -f /etc/haproxy/banned_asn.txt
```

Every other field of a file works too, e.g. `country,registered_country,iso_code`
with MaxMind or `asn,as_domain` with IPinfo.

If an address or a field is not in the file, the result is `0`: HAProxy makes that
of an empty result of Lua. Consider it in rules which block or allow by country.

> **Note:** Use `req.fhdr()` instead of `req.hdr()` to read headers that may
> contain commas (e.g. `Cisco OpenDNS, LLC`). `req.hdr()` splits at commas.

The country of IPinfo is where the address is used. MaxMind has that as `country`
too, and where the address block is registered as `registered_country`.

## Docker

The image contains the sample database of IPinfo, so it works immediately. To use
your own files, see the volumes in `docker-compose.yml`.

```bash
docker compose up --build
curl -H "X-Client-IP: 1.1.1.1" http://localhost:8080
```

## Tests

```bash
lua5.4 tests/unit.lua # only Lua
./tests/run.sh        # everything, needs Docker, jq and wget
```

`run.sh` checks the reader and HAProxy with the sample of IPinfo and the test
databases of MaxMind, also with one copy per thread. GitHub runs it for each change.

## License

GPL-3.0, see [LICENSE](LICENSE).
