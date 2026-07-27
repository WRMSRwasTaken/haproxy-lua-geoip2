# HAProxy Lua GeoIP2

![Tests](https://img.shields.io/github/actions/workflow/status/toonvd/haproxy-lua-geoip2/tests.yml?branch=main&style=for-the-badge&label=Tests) ![Lint](https://img.shields.io/github/actions/workflow/status/toonvd/haproxy-lua-geoip2/lint.yml?branch=main&style=for-the-badge&label=Linter) ![Format](https://img.shields.io/github/actions/workflow/status/toonvd/haproxy-lua-geoip2/format.yml?branch=main&style=for-the-badge&label=Format) ![Tested On](https://img.shields.io/badge/Tested%20on-Haproxy%202%209%2015-004B59?style=for-the-badge)

This project provides a Lua module for HAProxy to perform GeoIP lookups using IPInfo MMDB databases. It allows you to enrich HTTP requests with geographic and ASN information based on client IP addresses.

## Features

- Fast MMDB lookups using Lua in HAProxy
- IPInfo database support
- Flexible property traversal for any nested data
- In-memory lookup cache to avoid repeated tree walks

## Installation

### Docker (Recommended)

The Docker image ships with the IPInfo **sample** database so it works immediately. To use your real database, mount it as a volume.

```bash
# Run with the sample DB
docker compose up --build

# Test
curl http://localhost:8080
```

To override with your real IPInfo Lite database, uncomment the volume in `docker-compose.yml`:

```yaml
volumes:
  - ./ipinfo_lite.mmdb:/var/lib/GeoIP/ipinfo.mmdb:ro
```

Then restart:
```bash
docker compose up --build
```

### Manual

1. Download the IPInfo database:
   - [IPInfo Lite](https://ipinfo.io/developers/ipinfo-lite-database)

2. Rename it to `ipinfo.mmdb` and place it in `/var/lib/GeoIP/`.

3. Copy `haproxy_mmdb.lua` and `mmdb.lua` to your HAProxy Lua path (e.g., `/etc/haproxy/geoip/`).

4. Load the module in your HAProxy config:
   ```
   global
    lua-prepend-path /etc/haproxy/geoip/?.lua
    lua-load /etc/haproxy/geoip/haproxy_mmdb.lua
   ```

## Usage

Use the `lua.mmdb_lookup` converter in HAProxy expressions:

```haproxy
http-request set-header X-Country   %[src,lua.mmdb_lookup("country","country_code")]
http-request set-header X-Continent %[src,lua.mmdb_lookup("country","continent_code")]
http-request set-header X-ASN       %[src,lua.mmdb_lookup("asn","asn")]
http-request set-header X-ASN-Org   %[src,lua.mmdb_lookup("asn","as_name")]
```

> **Note:** Use `req.fhdr()` instead of `req.hdr()` when reading headers back that may contain commas (e.g. `Cisco OpenDNS, LLC`). HAProxy's `req.hdr()` splits on comma by default.

### Default Lookups

When no property path is provided, sensible defaults are returned:

| DB Type | No Props Given | Result |
|---------|---------------|--------|
| country | `lua.mmdb_lookup("country")` | `country_code` (e.g., "US") |
| asn | `lua.mmdb_lookup("asn")` | `asn` (e.g., "AS15169") |

### Available Fields

- `country_code` — ISO 3166-1 alpha-2 (e.g., "US")
- `country_name` — Full country name (e.g., "United States")
- `continent_code` — Two-letter continent code (e.g., "NA")
- `continent_name` — Full continent name (e.g., "North America")
- `asn` — ASN string (e.g., "AS15169")
- `as_name` — Organization name (e.g., "Google LLC")
- `as_domain` — Organization domain (e.g., "google.com")

For full database schemas, see the [IPInfo Documentation](https://ipinfo.io/developers/ipinfo-lite-database).

## Performance Notes

- **Lookup cache:** `haproxy_mmdb.lua` keeps a 5 000-entry in-memory cache. When you extract multiple properties from the same IP, subsequent reads are served instantly without re-traversing the MMDB tree.
- **Zero-allocation searches:** `mmdb.lua` avoids creating bit-array tables for every lookup. IPv4 and IPv6 addresses are parsed directly into the tree walk.

## Testing

All tests run inside the Docker container:

```bash
./tests/run.sh
```

Or manually:

```bash
docker compose build
docker compose run --rm haproxy lua5.4 /etc/haproxy/geoip/tests/smoke_test.lua
```

## Disclaimer

This software is provided "as is", without warranty of any kind, express or implied, including but not limited to the warranties of merchantability, fitness for a particular purpose and noninfringement. In no event shall the authors or copyright holders be liable for any claim, damages or other liability, whether in an action of contract, tort or otherwise, arising from, out of or in connection with the software or the use or other dealings in the software.

## License
See LICENSE.md for details.

## Contributing

Contributions welcome! Please open issues or pull requests on GitHub.
