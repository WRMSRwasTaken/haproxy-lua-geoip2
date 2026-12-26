-- Reader for MaxMind DB files (.mmdb), needs Lua 5.3 or later
--
--   local db = mmdb.open("GeoLite2-Country.mmdb")
--   local record = db:find("192.0.2.1")
--   if record then
--     db:get(record, { "country", "iso_code" }) -- one field, the rest is skipped
--     db:read(record) -- everything
--   end

local byte, sub, unpack = string.byte, string.sub, string.unpack

local METADATA_MARKER = "\171\205\239MaxMind.com"
local METADATA_MAX_SIZE = 128 * 1024
-- Zero bytes between the search tree and the data
local SEPARATOR_SIZE = 16

local POINTER, STRING, DOUBLE, BYTES, UINT16, UINT32, MAP = 1, 2, 3, 4, 5, 6, 7
local INT32, UINT64, UINT128, ARRAY, BOOLEAN, FLOAT = 8, 9, 10, 11, 14, 15

local UINT_FORMATS = {}
for size = 1, 16 do
	UINT_FORMATS[size] = ">I" .. size
end

-- Follow the bits of `value` from bit `top` down to 0. A node is a pair of
-- numbers: the next node for a 0 and for a 1. From `count` on it is no node any
-- more: `count` itself means "not found", a higher number leads to a record.
local walkers = {
	[24] = function(data, node, count, value, top)
		for shift = top, 0, -1 do
			node = unpack(">I3", data, node * 6 + ((value >> shift) & 1) * 3 + 1)
			if node >= count then
				return node
			end
		end
		return node
	end,
	[28] = function(data, node, count, value, top)
		for shift = top, 0, -1 do
			local pair = unpack(">I7", data, node * 7 + 1)
			if (value >> shift) & 1 == 1 then
				node = pair & 0xFFFFFFF
			else
				-- The high 4 bits are in the middle byte
				node = (pair >> 32) | ((pair >> 4) & 0xF000000)
			end
			if node >= count then
				return node
			end
		end
		return node
	end,
	[32] = function(data, node, count, value, top)
		for shift = top, 0, -1 do
			node = unpack(">I4", data, node * 8 + ((value >> shift) & 1) * 4 + 1)
			if node >= count then
				return node
			end
		end
		return node
	end,
}

-- Returns the type and size of a field, and the position after them
local function read_control(data, pos)
	local control = byte(data, pos)
	local kind, size = control >> 5, control & 31
	pos = pos + 1
	if kind == POINTER then
		return kind, size, pos
	end
	if kind == 0 then
		kind = byte(data, pos) + 7
		pos = pos + 1
	end
	if size == 29 then
		return kind, 29 + byte(data, pos), pos + 1
	elseif size == 30 then
		return kind, 285 + unpack(">I2", data, pos), pos + 2
	elseif size == 31 then
		return kind, 65821 + unpack(">I3", data, pos), pos + 3
	end
	return kind, size, pos
end

-- Returns the offset a pointer leads to, and the position after the pointer
local function read_pointer(data, pos, bits)
	local size, high = bits >> 3, bits & 7
	if size == 0 then
		return (high << 8) | byte(data, pos), pos + 1
	elseif size == 1 then
		return 2048 + ((high << 16) | unpack(">I2", data, pos)), pos + 2
	elseif size == 2 then
		return 526336 + ((high << 24) | unpack(">I3", data, pos)), pos + 3
	end
	return unpack(">I4", data, pos), pos + 4
end

-- Returns the value of a field, and the position after it
local function decode(data, base, pos)
	local kind, size
	kind, size, pos = read_control(data, pos)

	if kind == STRING or kind == BYTES then
		return sub(data, pos, pos + size - 1), pos + size
	elseif kind == POINTER then
		local offset
		offset, pos = read_pointer(data, pos, size)
		return (decode(data, base, base + offset)), pos
	elseif kind == MAP then
		local map = {}
		for _ = 1, size do
			local key
			key, pos = decode(data, base, pos)
			map[key], pos = decode(data, base, pos)
		end
		return map, pos
	elseif kind == UINT16 or kind == UINT32 or kind == UINT64 or kind == UINT128 then
		return size == 0 and 0 or (unpack(UINT_FORMATS[size], data, pos)), pos + size
	elseif kind == INT32 then
		-- Shorter ones are positive
		return size == 0 and 0 or (unpack(size == 4 and ">i4" or UINT_FORMATS[size], data, pos)), pos + size
	elseif kind == BOOLEAN then
		return size == 1, pos
	elseif kind == ARRAY then
		local array = {}
		for i = 1, size do
			array[i], pos = decode(data, base, pos)
		end
		return array, pos
	elseif kind == DOUBLE then
		return (unpack(">d", data, pos)), pos + 8
	elseif kind == FLOAT then
		return (unpack(">f", data, pos)), pos + 4
	end
	error("unknown data type " .. kind)
end

-- Returns the position after a field without reading its value
local function skip(data, pos)
	local kind, size
	kind, size, pos = read_control(data, pos)

	if kind == POINTER then
		return pos + (size >> 3) + 1
	elseif kind == MAP or kind == ARRAY then
		for _ = 1, kind == MAP and size * 2 or size do
			pos = skip(data, pos)
		end
		return pos
	elseif kind == BOOLEAN then
		return pos
	end
	return pos + size
end

local function parse_ipv4(ip)
	local a, b, c, d = ip:match("^(%d%d?%d?)%.(%d%d?%d?)%.(%d%d?%d?)%.(%d%d?%d?)$")
	if not a then
		return nil
	end
	a, b, c, d = tonumber(a), tonumber(b), tonumber(c), tonumber(d)
	if a > 255 or b > 255 or c > 255 or d > 255 then
		return nil
	end
	return (a << 24) | (b << 16) | (c << 8) | d
end

-- Appends the groups of a part of an IPv6 address, false if one is invalid
local function add_groups(groups, part)
	if part == "" then
		return true
	end
	for group in (part .. ":"):gmatch("([^:]*):") do
		if #group > 4 or not group:find("^%x+$") then
			return false
		end
		groups[#groups + 1] = tonumber(group, 16)
	end
	return true
end

-- Returns the address as two numbers of 64 bits
local function parse_ipv6(ip)
	-- The last 32 bits may be written like an IPv4 address
	local start, last = ip:match("^(.*:)([%d.]+)$")
	if start and last:find(".", 1, true) then
		last = parse_ipv4(last)
		if not last then
			return nil
		end
		ip = ("%s%x:%x"):format(start, last >> 16, last & 0xFFFF)
	end

	local groups = {}
	local gap = ip:find("::", 1, true)
	if gap then
		local tail = {}
		if not add_groups(groups, ip:sub(1, gap - 1)) or not add_groups(tail, ip:sub(gap + 2)) then
			return nil
		end
		local zeros = 8 - #groups - #tail
		if zeros < 1 then
			return nil
		end
		for _ = 1, zeros do
			groups[#groups + 1] = 0
		end
		table.move(tail, 1, #tail, #groups + 1, groups)
	elseif not add_groups(groups, ip) or #groups ~= 8 then
		return nil
	end
	return (groups[1] << 48) | (groups[2] << 32) | (groups[3] << 16) | groups[4],
		(groups[5] << 48) | (groups[6] << 32) | (groups[7] << 16) | groups[8]
end

local methods = {}
local metatable = { __index = methods }

-- Returns the record of an address (a position, for `get` and `read`), nil if
-- the file has none or the address is invalid
function methods:find(ip)
	local data, count, walk = self.data, self.node_count, self.walk
	local node

	local high, low
	local ipv4 = parse_ipv4(ip)
	if not ipv4 then
		high, low = parse_ipv6(ip)
		-- ::ffff:192.0.2.1 is the IPv4 address 192.0.2.1
		if high == 0 and low >> 32 == 0xFFFF then
			ipv4 = low & 0xFFFFFFFF
		end
	end

	if ipv4 then
		node = self.ipv4_start
		if node < count then
			node = walk(data, node, count, ipv4, 31)
		end
	elseif high and self.metadata.ip_version == 6 then
		node = walk(data, 0, count, high, 63)
		if node < count then
			node = walk(data, node, count, low, 63)
		end
	end

	if not node or node <= count then
		return nil
	end
	return self.base + node - count - SEPARATOR_SIZE
end

-- Returns a whole record
function methods:read(record)
	return (decode(self.data, self.base, record))
end

-- Returns one field of a record, nil if there is none. `path` lists the keys
-- that lead to it
function methods:get(record, path)
	local data, base, pos = self.data, self.base, record
	for i = 1, #path do
		local kind, size, offset
		kind, size, pos = read_control(data, pos)
		if kind == POINTER then
			offset = read_pointer(data, pos, size)
			kind, size, pos = read_control(data, base + offset)
		end
		if kind ~= MAP then
			return nil
		end

		local wanted, found = path[i], false
		for _ = 1, size do
			local key
			key, pos = decode(data, base, pos)
			if key == wanted then
				found = true
				break
			end
			pos = skip(data, pos)
		end
		if not found then
			return nil
		end
	end
	return (decode(data, base, pos))
end

local function open(filename)
	local file = assert(io.open(filename, "rb"))
	local data = file:read("a")
	file:close()
	if not data then
		error(filename .. ": cannot be read", 0)
	end

	-- The metadata follows the last marker
	local start
	local _, marker_end = data:find(METADATA_MARKER, -METADATA_MAX_SIZE, true)
	while marker_end do
		start = marker_end + 1
		_, marker_end = data:find(METADATA_MARKER, start, true)
	end
	if not start then
		error(filename .. ": not a MaxMind DB file", 0)
	end

	local ok, metadata = pcall(decode, data, start, start)
	if not ok or type(metadata) ~= "table" or not metadata.node_count then
		error(filename .. ": broken metadata", 0)
	end
	local walk = walkers[metadata.record_size]
	if not walk or metadata.binary_format_major_version ~= 2 then
		error(filename .. ": unsupported format", 0)
	end

	local tree_size = metadata.node_count * metadata.record_size // 4
	if tree_size + SEPARATOR_SIZE >= start then
		error(filename .. ": incomplete file", 0)
	end

	local db = setmetatable({
		data = data,
		metadata = metadata,
		node_count = metadata.node_count,
		walk = walk,
		-- Position of the first record
		base = tree_size + SEPARATOR_SIZE + 1,
		ipv4_start = 0,
	}, metatable)

	if metadata.ip_version == 6 then
		-- IPv4 addresses are in ::/96, so these 96 steps are needed only once
		local node = walk(data, 0, db.node_count, 0, 63)
		if node < db.node_count then
			node = walk(data, node, db.node_count, 0, 31)
		end
		db.ipv4_start = node
	end

	return db
end

return {
	open = open,
}
