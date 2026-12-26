-- Tests of mmdb.lua and haproxy_mmdb.lua without HAProxy: the databases are
-- built in memory by mmdb_writer.lua.
--
--   lua5.4 tests/unit.lua

local script = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("\\", "/")
local root = (script:match("^(.*)/[^/]*$") or ".") .. "/../"
local writer = dofile(root .. "tests/mmdb_writer.lua")
local enc = writer.enc

local files, opened = {}, {}
local real_open = io.open
io.open = function(path, mode)
	if not path:find("%.mmdb$") then
		return real_open(path, mode)
	elseif not files[path] then
		return nil, path .. ": No such file or directory"
	end
	return {
		read = function()
			opened[#opened + 1] = path
			return files[path]
		end,
		close = function() end,
	}
end

local mmdb = dofile(root .. "mmdb.lua")
package.loaded.mmdb = mmdb

local function equal(got, wanted)
	if got ~= wanted then
		error(string.format("got %s, expected %s", tostring(got), tostring(wanted)), 2)
	end
end
local failures = 0
local function test(name, func)
	local ok, err = pcall(func)
	print((ok and "ok: " or "FAIL: ") .. name .. (ok and "" or ": " .. tostring(err)))
	failures = failures + (ok and 0 or 1)
end

-- Data

local data, records = "", {}
local function add(name, encoded)
	records[name] = #data
	data = data .. encoded
	return enc.pointer(records[name])
end
local function names(en)
	return enc.map({ "de", enc.str(en .. " (de)"), "en", add("name " .. en, enc.str(en)), "ja", enc.str(en .. " (ja)") })
end

local europe = add("europe", enc.map({ "code", enc.str("EU"), "geoname_id", enc.u32(6255148), "names", names("Europe") }))
local germany = add("germany", enc.map({ "geoname_id", enc.u32(2921044), "iso_code", enc.str("DE"), "names", names("Germany") }))
local france = add("france", enc.map({ "geoname_id", enc.u32(3017382), "iso_code", enc.str("FR"), "names", names("France") }))
add("maxmind", enc.map({ "continent", europe, "country", germany, "registered_country", france }))
add("maxmind6", enc.map({ "continent", europe, "country", france }))
add("network", enc.map({ "autonomous_system_number", enc.u32(64496), "autonomous_system_organization", enc.str("Example A") }))
add(
	"ipinfo",
	enc.map({
		"as_domain",
		enc.str("example.com"),
		"as_name",
		enc.str("Example B"),
		"asn",
		enc.str("AS64497"),
		"continent",
		enc.str("Europe"),
		"continent_code",
		enc.str("EU"),
		"country",
		enc.str("Germany"),
		"country_code",
		enc.str("DE"),
	})
)
add("ipinfo6", enc.map({ "country", enc.str("France"), "country_code", enc.str("FR") }))
add(
	"types",
	enc.map({
		"negative",
		enc.i32(-28800),
		"short",
		enc.i32(200),
		"zero",
		enc.u32(0),
		"big",
		enc.u64(1 << 48),
		"yes",
		enc.bool(true),
		"no",
		enc.bool(false),
		"double",
		enc.double(string.pack(">d", -122.5)),
		"float",
		enc.float(string.pack(">f", 1.5)),
		"bytes",
		enc.bytes("\0\1"),
		"list",
		enc.array({ enc.str("a"), enc.bool(true), enc.map({ "k", enc.str("v") }) }),
		"s29",
		enc.str(("a"):rep(100)),
		"s30",
		enc.str(("b"):rep(1000)),
		"s31",
		enc.str(("c"):rep(70000)),
		"last",
		enc.str("end"),
	})
)
add("loop", enc.pointer(#data))

local function v6(...)
	local octets = {}
	for i, group in ipairs({ ... }) do
		octets[i * 2 - 1], octets[i * 2] = group >> 8, group & 255
	end
	return octets
end
local function v4(a, b, c, d)
	return { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, a, b, c, d }
end

local function database(record_size, database_type, main, other, ip_version)
	local networks = {
		{ v4(192, 0, 2, 0), 96 + 24, records[main] },
		{ v4(198, 51, 100, 7), 128, records[other or main] },
		{ v4(203, 0, 113, 0), 96 + 24, records.loop },
		{ v6(0x2001, 0xdb8, 0, 0, 0, 0, 0, 0), 32, records[other or main] },
		{ v6(0x2001, 0xdb9, 0, 0, 0, 0, 0xffff, 1), 128, records[main] },
	}
	if ip_version == 4 then
		networks = { { { 192, 0, 2, 0 }, 24, records[main] } }
	end
	return writer.build({
		ip_version = ip_version or 6,
		record_size = record_size,
		networks = networks,
		data = data,
		database_type = database_type,
	})
end

local COUNTRY = "/var/lib/GeoIP/GeoLite2-Country.mmdb"
local ASN = "/var/lib/GeoIP/GeoLite2-ASN.mmdb"
local IPINFO = "/var/lib/GeoIP/ipinfo_lite.mmdb"
local contents = {
	[COUNTRY] = database(24, "GeoLite2-Country", "maxmind", "maxmind6"),
	[ASN] = database(24, "GeoLite2-ASN", "network"),
	[IPINFO] = database(32, "ipinfo bundle_location_lite.mmdb", "ipinfo", "ipinfo6"),
}

-- Reader

for _, record_size in ipairs({ 24, 28, 32 }) do
	test("addresses, record size " .. record_size, function()
		files = { ["x.mmdb"] = database(record_size, "x", "maxmind", "maxmind6") }
		local db = mmdb.open("x.mmdb")
		local code = { "country", "iso_code" }
		local function country(ip)
			local record = db:find(ip)
			return record and db:get(record, code)
		end
		equal(country("192.0.2.0"), "DE")
		equal(country("192.0.2.255"), "DE")
		equal(country("192.0.3.0"), nil)
		equal(country("192.0.1.255"), nil)
		equal(country("198.51.100.7"), "FR")
		equal(country("198.51.100.6"), nil)
		equal(country("2001:db8::"), "FR")
		equal(country("2001:DB8:ffff:ffff:ffff:ffff:ffff:ffff"), "FR")
		equal(country("2001:db9::ffff:1"), "DE")
		equal(country("2001:db9:0:0:0:0:ffff:1"), "DE")
		equal(country("2001:db9::ffff:2"), nil)
		equal(country("8000::"), nil)
		equal(country("::1"), nil)
		equal(country("::c000:201"), "DE")
		equal(country("::192.0.2.1"), "DE")
		equal(country("::ffff:192.0.2.1"), "DE")
		equal(country("::FFFF:c000:201"), "DE")
		equal(country("0:0:0:0:0:ffff:198.51.100.7"), "FR")
		equal(country("::ffff:192.0.3.1"), nil)
		equal(country("::fffe:192.0.2.1"), nil)
		equal(country("1::ffff:192.0.2.1"), nil)
		equal(country("2001:db9::255.255.0.1"), "DE")
	end)
end

test("invalid addresses", function()
	files = { ["x.mmdb"] = database(24, "x", "maxmind") }
	local db = mmdb.open("x.mmdb")
	for _, ip in ipairs({ "", "x", "192.0.2", "192.0.2.256", "192.0.2.1.1", "192.0.2.1 ", "2001:db8", ":::", "2001:db8::1::2",
		"2001:db8:0:0:0:0:0:0:0", "2001:db8::12345", "2001:db8:0:0:0:0:0:g", "1:2:3:4:5:6:7::8", ":2001:db8::",
		"::ffff:192.0.2", "::ffff:192.0.2.256", "::ffff:192.0.2.1:1", "192.0.2.1::", "1:2:3:4:5:6:7:192.0.2.1", ":192.0.2.1" }) do
		equal(db:find(ip), nil)
	end
end)

test("file with IPv4 only", function()
	files = { ["x.mmdb"] = database(24, "x", "maxmind", nil, 4) }
	local db = mmdb.open("x.mmdb")
	equal(db:get(db:find("192.0.2.9"), { "country", "iso_code" }), "DE")
	equal(db:find("192.1.2.9"), nil)
	equal(db:find("2001:db8::1"), nil)
	equal(db:get(db:find("::ffff:192.0.2.9"), { "country", "iso_code" }), "DE")
end)

test("node numbers of more than 24 bits", function()
	local far = data .. ("\0"):rep(17000000)
	local offset = #far
	far = far .. enc.map({ "k", enc.str("far") })
	for _, record_size in ipairs({ 28, 32 }) do
		files = { ["x.mmdb"] = writer.build({ ip_version = 4, record_size = record_size, data = far,
			networks = { { { 100, 64, 0, 0 }, 10, offset }, { { 100, 0, 0, 0 }, 10, offset } } }) }
		local db = mmdb.open("x.mmdb")
		equal(db:get(db:find("100.64.1.1"), { "k" }), "far")
		equal(db:get(db:find("100.1.1.1"), { "k" }), "far")
	end
end)

test("data types, single fields and whole records", function()
	files = { ["x.mmdb"] = database(24, "x", "types") }
	local db = mmdb.open("x.mmdb")
	local position = db:find("192.0.2.1")
	local whole = db:read(position)
	for key, wanted in pairs({ negative = -28800, short = 200, zero = 0, big = 2 ^ 48, yes = true, no = false,
		double = -122.5, float = 1.5, bytes = "\0\1", s29 = ("a"):rep(100), s30 = ("b"):rep(1000),
		s31 = ("c"):rep(70000), last = "end" }) do
		equal(whole[key], wanted)
		equal(db:get(position, { key }), wanted)
	end
	equal(#whole.list, 3)
	equal(whole.list[3].k, "v")
	equal(db:get(position, { "missing" }), nil)
	equal(db:get(position, { "last", "k" }), nil)
	equal(db:get(position, { "list", "k" }), nil)
end)

test("broken files", function()
	local good = database(24, "x", "maxmind")
	for _, content in ipairs({ "", "text", good:sub(1, -5), good:sub(-400), good:sub(1, 5000) }) do
		files = { ["x.mmdb"] = content }
		local ok, err = pcall(mmdb.open, "x.mmdb")
		equal(ok, false)
		equal(err:find("x.mmdb", 1, true), 1)
	end
end)

-- Converter

local warnings
local function load_plugin(available, ...)
	local converter
	files, opened, warnings = {}, {}, {}
	for name, content in pairs(available) do
		files[name] = content
	end
	_G.core = {
		register_converters = function(_, func)
			converter = func
		end,
		Warning = function(message)
			warnings[#warnings + 1] = message
		end,
	}
	assert(loadfile(root .. "haproxy_mmdb.lua"))(...)
	return converter
end

local maxmind = { [COUNTRY] = contents[COUNTRY], [ASN] = contents[ASN] }
local ipinfo = { [IPINFO] = contents[IPINFO] }

-- For each provider: name of the test, files, network number and name
local providers = { { "MaxMind", maxmind, "AS64496", "Example A" }, { "IPinfo", ipinfo, "AS64497", "Example B" } }
for _, provider in ipairs(providers) do
	for _, read in ipairs({ "auto", "fields", "record" }) do
		for _, cache in ipairs({ "off", "on", "0", "1", "2" }) do
			test(string.format("%s, read=%s, cache=%s", provider[1], read, cache), function()
				local lookup = load_plugin(provider[2], "read=" .. read, "cache=" .. cache)
				-- Twice, so that the second round comes from the cache
				for _ = 1, 2 do
					local ip = "192.0.2.1"
					equal(lookup(ip, "country"), "DE")
					equal(lookup(ip, "asn"), provider[3])
					equal(lookup(ip, "country", "country_code"), "DE")
					equal(lookup(ip, "country", "country_name"), "Germany")
					equal(lookup(ip, "country", "continent_code"), "EU")
					equal(lookup(ip, "country", "continent_name"), "Europe")
					equal(lookup(ip, "asn", "asn"), provider[3])
					equal(lookup(ip, "asn", "as_name"), provider[4])
					-- Names of MaxMind
					equal(lookup(ip, "country", "country", "iso_code"), "DE")
					equal(lookup(ip, "country", "country", "names", "en"), "Germany")
					equal(lookup(ip, "country", "continent", "code"), "EU")
					equal(lookup(ip, "asn", "autonomous_system_number"), provider[3])
					equal(lookup(ip, "asn", "autonomous_system_organization"), provider[4])

					equal(lookup(ip, "country", "missing"), nil)
					equal(lookup(ip, "country", "country", "missing"), nil)
					equal(lookup("198.51.100.7", "country"), "FR")
					equal(lookup("2001:db8::1", "country"), "FR")
					equal(lookup("::ffff:198.51.100.7", "country"), "FR")
					equal(lookup("10.0.0.1", "country"), nil)
					equal(lookup("203.0.113.1", "country", "country_code"), nil)
					equal(lookup("", "country"), nil)
					equal(lookup(nil, "country"), nil)
					equal(lookup("invalid", "country"), nil)
				end
				equal(#warnings, 0)
			end)
		end
	end
end

test("fields of one provider only", function()
	local lookup = load_plugin(maxmind)
	equal(lookup("192.0.2.1", "country", "registered_country", "iso_code"), "FR")
	equal(lookup("192.0.2.1", "country", "country", "names", "de"), "Germany (de)")
	equal(lookup("192.0.2.1", "country", "country", "geoname_id"), "2921044")
	-- Not a value
	equal(lookup("192.0.2.1", "country", "registered_country"), nil)
	lookup = load_plugin(ipinfo)
	equal(lookup("192.0.2.1", "asn", "as_domain"), "example.com")
	equal(lookup("192.0.2.1", "country", "registered_country", "iso_code"), nil)
end)

test("paths in haproxy.cfg", function()
	local available = { ["c.mmdb"] = contents[COUNTRY], ["a.mmdb"] = contents[ASN], ["i.mmdb"] = contents[IPINFO],
		[COUNTRY] = "not used" }
	local lookup = load_plugin(available, "country=c.mmdb", "asn=a.mmdb")
	equal(lookup("192.0.2.1", "asn"), "AS64496")
	equal(#opened, 2)
	lookup = load_plugin(available, "country=c.mmdb", "asn=i.mmdb")
	equal(lookup("192.0.2.1", "country", "registered_country", "iso_code"), "FR")
	equal(lookup("192.0.2.1", "asn"), "AS64497")
	for _, arguments in ipairs({ { "db=i.mmdb" }, { "country=i.mmdb", "asn=i.mmdb" } }) do
		lookup = load_plugin(available, table.unpack(arguments))
		equal(lookup("192.0.2.1", "country"), "DE")
		equal(lookup("192.0.2.1", "asn"), "AS64497")
		equal(#opened, 1)
	end
end)

test("MaxMind comes first without paths", function()
	local lookup = load_plugin(contents)
	equal(lookup("192.0.2.1", "asn"), "AS64496")
	lookup = load_plugin({ [COUNTRY] = contents[COUNTRY], [IPINFO] = contents[IPINFO] })
	equal(lookup("192.0.2.1", "country", "registered_country", "iso_code"), "FR")
	equal(lookup("192.0.2.1", "asn"), "AS64497")
end)

test("a missing database is reported once", function()
	local lookup = load_plugin(contents, "country=" .. COUNTRY)
	equal(lookup("192.0.2.1", "country"), "DE")
	equal(lookup("192.0.2.1", "asn"), nil)
	equal(lookup("192.0.2.1", "asn"), nil)
	equal(lookup("192.0.2.1", "city"), nil)
	equal(#warnings, 2)
end)

test("the cache drops the address that was not used for longest", function()
	-- Counts the searches in the file
	local searches = 0
	local real_mmdb_open = mmdb.open
	mmdb.open = function(path)
		local db = real_mmdb_open(path)
		return setmetatable({
			find = function(_, ip)
				searches = searches + 1
				return db:find(ip)
			end,
		}, { __index = db })
	end

	math.randomseed(1)
	for _, provider in ipairs(providers) do
		for _, size in ipairs({ 1, 2, 3, 7, 50 }) do
			local lookup = load_plugin(provider[2], "cache=" .. size)
			-- The same as a plain list: the last used address comes first
			local list, expected = {}, 0
			searches = 0
			for _ = 1, 3000 do
				-- 0 to 9: in the file, 10 to 14: not
				local number = math.random(0, 14)
				local ip = (number < 10 and "192.0.2." or "10.0.0.") .. number
				local known = false
				for i, listed in ipairs(list) do
					if listed == ip then
						table.remove(list, i)
						known = true
						break
					end
				end
				if not known then
					expected = expected + 1
				end
				table.insert(list, 1, ip)
				list[size + 1] = nil
				equal(lookup(ip, "country"), number < 10 and "DE" or nil)
				equal(searches, expected)
			end
		end
	end

	local lookup = load_plugin(maxmind, "cache=off")
	searches = 0
	for _ = 1, 5 do
		equal(lookup("192.0.2.1", "country"), "DE")
	end
	equal(searches, 5)
	mmdb.open = real_mmdb_open
end)

test("mistakes in haproxy.cfg", function()
	for _, arguments in ipairs({ { "country=none.mmdb" }, { "contry=x" }, { "x" }, { "read=all" }, { "cache=x" }, { "cache=-1" }, { "cache=1.5" } }) do
		equal(pcall(load_plugin, contents, table.unpack(arguments)), false)
	end
	equal(pcall(load_plugin, {}), false)
end)

io.open = real_open
if failures > 0 then
	error(failures .. " test(s) failed")
end
print("ALL TESTS PASSED")
