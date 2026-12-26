-- luacheck: globals core
--
-- Converter "mmdb_lookup": country and network of an address from files of
-- MaxMind or IPinfo. Options follow the name of this file in haproxy.cfg:
--
--   lua-load haproxy_mmdb.lua country=/path/to/file asn=/path/to/file
--
-- README.md lists all options.
local mmdb = require("mmdb")

-- Without paths in haproxy.cfg: the first file that exists
local DEFAULT_PATHS = {
	country = {
		"/var/lib/GeoIP/GeoLite2-Country.mmdb",
		"/var/lib/GeoIP/ipinfo.mmdb",
		"/var/lib/GeoIP/ipinfo_lite.mmdb",
	},
	asn = {
		"/var/lib/GeoIP/GeoLite2-ASN.mmdb",
		"/var/lib/GeoIP/ipinfo.mmdb",
		"/var/lib/GeoIP/ipinfo_lite.mmdb",
	},
}

-- The same field in the files of both providers. All three names work with
-- either file, so haproxy.cfg can stay as it is when the files change
local FIELDS = {
	{ name = "country_code", maxmind = "country.iso_code", ipinfo = "country_code" },
	{ name = "country_name", maxmind = "country.names.en", ipinfo = "country" },
	{ name = "continent_code", maxmind = "continent.code", ipinfo = "continent_code" },
	{ name = "continent_name", maxmind = "continent.names.en", ipinfo = "continent" },
	{ name = "asn", maxmind = "autonomous_system_number", ipinfo = "asn" },
	{ name = "as_name", maxmind = "autonomous_system_organization", ipinfo = "as_name" },
}
local DEFAULT_FIELDS = { country = "country_code", asn = "asn" }

local options = { read = "auto", cache = "5000" }
for _, argument in ipairs({ ... }) do
	local name, value = argument:match("^(%a+)=(.+)$")
	if name == "db" then
		options.country, options.asn = value, value
	elseif name == "country" or name == "asn" or name == "read" or name == "cache" then
		options[name] = value
	else
		error("haproxy_mmdb: unknown option " .. argument, 0)
	end
end
if options.read ~= "auto" and options.read ~= "fields" and options.read ~= "record" then
	error("haproxy_mmdb: read must be auto, fields or record", 0)
end
local cache_max = math.tointeger(tonumber(options.cache))
if not cache_max or cache_max < 0 then
	error("haproxy_mmdb: cache must be a number", 0)
end

-- A file that is used for both is loaded only once
local loaded = {}
local function load_database(path)
	if loaded[path] then
		return loaded[path]
	end

	local file = mmdb.open(path)
	local is_ipinfo = tostring(file.metadata.database_type):lower():find("ipinfo", 1, true)
	local layout = is_ipinfo and "ipinfo" or "maxmind"

	local names = {}
	for _, field in ipairs(FIELDS) do
		names[field.name] = field[layout]
		names[field.maxmind] = field[layout]
		names[field.ipinfo] = field[layout]
	end

	-- Records of MaxMind hold names in many languages: reading only the needed
	-- fields is much faster. Those of IPinfo are so small that reading all at
	-- once is faster if more than one field is needed
	local read = options.read
	if read == "auto" then
		read = is_ipinfo and "record" or "fields"
	end

	loaded[path] = {
		file = file,
		names = names,
		paths = {},
		whole_records = read == "record",
		cache = {},
		cache_count = 0,
	}
	return loaded[path]
end

local databases = {}
if options.country or options.asn then
	for kind in pairs(DEFAULT_PATHS) do
		databases[kind] = options[kind] and load_database(options[kind])
	end
else
	for kind, paths in pairs(DEFAULT_PATHS) do
		for _, path in ipairs(paths) do
			local file = io.open(path, "rb")
			if file then
				file:close()
				databases[kind] = load_database(path)
				break
			end
		end
	end
	if not next(databases) then
		error("haproxy_mmdb: no database found in /var/lib/GeoIP", 0)
	end
end

-- Splits the name of a field into the keys that lead to it
local function get_path(db, name)
	local path = db.paths[name]
	if not path then
		path = {}
		for key in (db.names[name] or name):gmatch("[^.]+") do
			path[#path + 1] = key
		end
		db.paths[name] = path
	end
	return path
end

-- What is known about an address. Whole records: the record. Otherwise its
-- position in the file and the fields that were read so far. False: not found
local function get_entry(db, ip)
	local entry = db.cache[ip]
	if entry ~= nil then
		return entry
	end

	local position = db.file:find(ip)
	if not position then
		entry = false
	elseif db.whole_records then
		entry = db.file:read(position)
	else
		entry = { position = position, fields = {} }
	end

	if cache_max > 0 then
		if db.cache_count >= cache_max then
			db.cache, db.cache_count = {}, 0
		end
		db.cache[ip] = entry
		db.cache_count = db.cache_count + 1
	end
	return entry
end

local function get_value(db, ip, name)
	local entry = get_entry(db, ip)
	if not entry then
		return nil
	end

	local path = get_path(db, name)
	if not db.whole_records then
		local value = entry.fields[path]
		if value == nil then
			value = db.file:get(entry.position, path)
			entry.fields[path] = value == nil and false or value
		end
		return value or nil
	end

	local value = entry
	for i = 1, #path do
		if type(value) ~= "table" then
			return nil
		end
		value = value[path[i]]
	end
	return value or nil
end

-- A lookup that can never find anything is a mistake in haproxy.cfg
local warned = {}
local function warn_once(kind)
	if not warned[kind] then
		warned[kind] = true
		core.Warning("haproxy_mmdb: there is no database for lookups of " .. kind)
	end
end

core.register_converters("mmdb_lookup", function(ip, kind, field, ...)
	if not ip or ip == "" then
		return nil
	end
	local db = databases[kind]
	if not db then
		warn_once(tostring(kind))
		return nil
	end

	local name = field or DEFAULT_FIELDS[kind]
	if ... then
		name = table.concat({ field, ... }, ".")
	end
	local ok, value = pcall(get_value, db, ip, name)
	if not ok or value == nil or type(value) == "table" then
		return nil
	end
	-- MaxMind has only the number
	if type(value) == "number" and (name == "asn" or name == "autonomous_system_number") then
		return "AS" .. value
	end
	return tostring(value)
end)
