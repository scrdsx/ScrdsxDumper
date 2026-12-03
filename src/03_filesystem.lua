----------------------------------------------------------------------------------------------------
-- filesystem
----------------------------------------------------------------------------------------------------
local FS = { written = 0 }
local madeFolders = {}
function FS.folder(path)
	if madeFolders[path] or not X.makefolder then return end
	local acc = ""
	for part in path:gmatch("[^/]+") do
		acc = acc == "" and part or (acc .. "/" .. part)
		if not madeFolders[acc] then
			local exists = X.isfolder and select(2, pcall(X.isfolder, acc))
			if not exists then pcall(X.makefolder, acc) end
			madeFolders[acc] = true
		end
	end
end
function FS.write(path, data)
	FS.folder(path:match("^(.*)/[^/]*$") or "")
	local ok, err = pcall(X.writefile, path, data)
	if ok then FS.written += #data end
	return ok, err
end
-- streaming writer: big files go out in chunks through appendfile (keeps memory flat)
function FS.stream(path)
	local s = { buf = {}, size = 0, path = path, total = 0, all = not X.appendfile and {} or nil }
	FS.write(path, "")
	function s.w(str)
		local b = s.buf
		b[#b + 1] = str
		s.size += #str
		if s.size > 524288 then s.flush() end
	end
	function s.flush()
		if s.size == 0 then return end
		local chunk = concat(s.buf)
		s.buf, s.size = {}, 0
		s.total += #chunk
		if s.all then insert(s.all, chunk) else
			pcall(X.appendfile, path, chunk)
			FS.written += #chunk
		end
	end
	function s.close()
		s.flush()
		if s.all then FS.write(path, concat(s.all)) end
	end
	return s
end

