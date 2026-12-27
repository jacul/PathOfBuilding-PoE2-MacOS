-- smoke_test.sh appends this to Launch.lua in a throwaway copy of the app.
--
-- PoB catches Lua errors and shows them in a popup, so a broken app stays open
-- and logs nothing. This probe prints each error, opens a new build, draws every
-- tab, and runs the in-app updater's apply step. It ends with SMOKE-OK or
-- SMOKE-ERROR.
do
	local smokeDir = os.getenv("POB_SMOKE_DIR") .. "/"
	local failed = false
	local reported = {}
	local function report(text)
		failed = true
		text = tostring(text)
		if reported[text] then return end -- a broken tab fails on every frame
		reported[text] = true
		io.stdout:write("SMOKE-ERROR: " .. text .. "\n")
		io.stdout:flush()
	end

	-- Keep the test away from the user's builds and settings, and offline.
	function GetUserPath() return smokeDir end
	function launch:CheckForUpdate() end

	local showErrMsg = launch.ShowErrMsg
	function launch:ShowErrMsg(fmt, ...)
		report(string.format(fmt, ...))
		return showErrMsg(self, fmt, ...)
	end

	-- launch:ApplyUpdate and the port's UpdateApply.lua must agree on how the
	-- module is called. HOME has no staged update, so the call changes nothing.
	local function checkApplyUpdate()
		local restart, exit, spawn = Restart, Exit, SpawnProcess
		Restart = function() end
		Exit = function() report("UpdateApply called Exit without a staged update") end
		SpawnProcess = function() report("UpdateApply started a process without a staged update") end
		local ok, err = pcall(launch.ApplyUpdate, launch, "normal")
		Restart, Exit, SpawnProcess = restart, exit, spawn
		launch.doRestart = nil
		if not ok then report("ApplyUpdate: " .. tostring(err)) end
	end

	local tabs = { "TREE", "SKILLS", "ITEMS", "CALCS", "CONFIG", "NOTES", "PARTY", "COMPARE", "IMPORT" }
	local framesPerStep = 15
	local frame = 0
	local function step()
		if frame % framesPerStep ~= 0 then return end
		local n = frame / framesPerStep
		local main = launch.main
		if n == 1 then
			checkApplyUpdate()
			main:SetMode("BUILD", false, "Smoke test")
		elseif n >= 3 and n < 3 + #tabs then
			main.modes["BUILD"].viewMode = tabs[n - 2]
		elseif n == 3 + #tabs then
			local build = main.modes["BUILD"]
			local output = build and build.calcsTab and build.calcsTab.mainOutput
			if main.mode ~= "BUILD" then report("the new build did not open") end
			if not (output and output.Life and output.Life > 0) then
				report("the new build has no calculated Life")
			end
			if not failed then io.stdout:write("SMOKE-OK: Life " .. output.Life .. "\n") end
			io.stdout:flush()
			os.exit(failed and 1 or 0)
		end
	end

	local onFrame = launch.OnFrame
	function launch:OnFrame()
		onFrame(self)
		frame = frame + 1
		local ok, err = pcall(step)
		if not ok then
			report("probe: " .. tostring(err))
			os.exit(1)
		end
	end
end
