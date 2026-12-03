----------------------------------------------------------------------------------------------------
-- load monitor (runs all the time: tells you if the game is still pulling stuff in)
----------------------------------------------------------------------------------------------------
-- counts NET growth (added - removed): games that spawn and delete effects all the time would otherwise never look settled
local Load = { net = 0, rate = 0, queue = 0, snapshotAt = nil, sinceSnapshot = nil }
do
	local samples = {}
	track(game.DescendantAdded:Connect(function() Load.net += 1 end))
	track(game.DescendantRemoving:Connect(function() Load.net -= 1 end))
	task.spawn(function()
		while RT.alive do
			insert(samples, { os.clock(), Load.net })
			while #samples > 1 and os.clock() - samples[1][1] > 2 do table.remove(samples, 1) end
			local a, b = samples[1], samples[#samples]
			Load.rate = (b[1] - a[1]) > 0.2 and math.max(0, (b[2] - a[2]) / (b[1] - a[1])) or 0
			Load.sinceSnapshot = Load.snapshotAt and (Load.net - Load.snapshotAt) or nil
			Load.queue = ContentProvider.RequestQueueSize
			task.wait(0.25)
		end
	end)
end
function Load.busy()
	return not game:IsLoaded() or Load.rate > CFG.SettleRate or Load.queue > 0
end

