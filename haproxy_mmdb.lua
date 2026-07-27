-- luacheck: globals core
local mmdb = require("mmdb")
local db

-- Simple fixed-size lookup cache.
-- Since HAProxy often extracts multiple properties from the same IP
-- (e.g. country_code + continent_code + ASN), caching the raw MMDB
-- record avoids repeated tree traversals.
local cache = {}
local cache_count = 0
local CACHE_MAX = 5000

local function init()
	local paths = {
		"/var/lib/GeoIP/ipinfo.mmdb",
		"/var/lib/GeoIP/ipinfo_lite.mmdb",
		"./ipinfo.mmdb",
		"./ipinfo_lite.mmdb",
	}
	for _, path in ipairs(paths) do
		local ok, r = pcall(mmdb.open, path)
		if ok then
			db = r
			return
		end
	end
end

local function search(ip)
	if not db or not ip or ip == "" then
		return nil
	end
	local method = ip:match(":") and "search_ipv6" or "search_ipv4"
	local ok, r = pcall(db[method], db, ip)
	return ok and r or nil
end

local function mmdb_lookup(ip, db_type, ...)
	if not ip or ip == "" then
		return nil
	end

	local cache_key = db_type .. ":" .. ip
	local result = cache[cache_key]
	if result == nil then
		result = search(ip)
		if result ~= nil then
			if cache_count >= CACHE_MAX then
				cache = {}
				cache_count = 0
			end
			if cache[cache_key] == nil then
				cache_count = cache_count + 1
			end
			cache[cache_key] = result
		end
	end

	if not result then
		return nil
	end

	local props = { ... }
	local obj = result
	if #props == 0 then
		if db_type == "country" and result.country_code then
			return result.country_code
		elseif db_type == "asn" and result.asn then
			return result.asn
		end
		return nil
	else
		for _, key in ipairs(props) do
			if type(obj) == "table" and obj[key] then
				obj = obj[key]
			else
				return nil
			end
		end
		return tostring(obj)
	end
end

core.register_converters("mmdb_lookup", function(ip, db_type, ...)
	return mmdb_lookup(ip, db_type, ...)
end)

init()
