--[[
	Anti-Freeze Guard
	Chạy script này TRƯỚC khi chạy các script khác.
	Chức năng:
	  1. Giới hạn tốc độ tạo luồng (task.spawn/defer/delay, spawn, coroutine) -> chặn vòng lặp spam luồng gây lag
	  2. Watchdog: nếu game đứng hình quá lâu, ngắt luồng đang chiếm CPU (cần executor hỗ trợ debug.sethook)
	  3. Tự dừng luồng mới nhất khi lag liên tục (tuỳ chọn)
	  4. Quét mã nguồn script trước khi chạy + "Chạy an toàn"
]]

local Players    = game:GetService("Players")
local RunService = game:GetService("RunService")
local UIS        = game:GetService("UserInputService")
local LP         = Players.LocalPlayer

local env = (getgenv and getgenv()) or _G
if env.__AFG then pcall(function() env.__AFG.destroy() end) end

local Guard = {
	enabled = false,
	autoKill = false,
	limit = 200,      -- số luồng tối đa được tạo mỗi giây
	lagSec = 0.35,    -- 1 frame lâu hơn mức này = lag
	stallSec = 2.5,   -- đứng hình lâu hơn mức này thì ngắt vòng lặp
	blocked = 0, killed = 0, yielded = 0, fps = 60,
}
env.__AFG = Guard

------------------------------------------------------------------
-- Lõi bảo vệ
------------------------------------------------------------------
local realTask, realCo, realSpawn, realDelay = task, coroutine, spawn, delay
local oldEnv = {
	task = rawget(env, "task"), coroutine = rawget(env, "coroutine"),
	spawn = rawget(env, "spawn"), delay = rawget(env, "delay"),
	loadstring = rawget(env, "loadstring"),
}
local realLoadstring = loadstring
local hasHook = type(debug) == "table" and type(debug.sethook) == "function"

local lastBeat = os.clock()
local winStart, winCount = os.clock(), 0
local order = {}

local function allow()
	if not Guard.enabled then return true end
	local now = os.clock()
	if now - winStart >= 1 then winStart, winCount = now, 0 end
	winCount += 1
	if winCount > Guard.limit then
		Guard.blocked += 1
		return false
	end
	return true
end

local function hookFn()
	if Guard.enabled and os.clock() - lastBeat > Guard.stallSec then
		Guard.killed += 1
		error("[Guard] da dung vong lap treo may", 0)
	end
end

local function arm(co)
	if hasHook and Guard.enabled then
		pcall(debug.sethook, co, hookFn, "", 200000)
	end
end

local function wrapFn(f)
	if type(f) == "thread" then arm(f) return f end
	if type(f) ~= "function" then return f end
	return function(...)
		arm(realCo.running())
		return f(...)
	end
end

local function track(th)
	if typeof(th) ~= "thread" then return end
	order[#order + 1] = th
	if #order > 500 then table.remove(order, 1) end
end

local function killNewest()
	for i = #order, 1, -1 do
		local th = order[i]
		table.remove(order, i)
		if th and realCo.status(th) ~= "dead" and th ~= realCo.running() then
			pcall(realTask.cancel, th)
			Guard.killed += 1
			return true
		end
	end
	return false
end

env.task = setmetatable({
	spawn = function(f, ...)
		if not allow() then return end
		local th = realTask.spawn(wrapFn(f), ...)
		track(th)
		return th
	end,
	defer = function(f, ...)
		if not allow() then return end
		local th = realTask.defer(wrapFn(f), ...)
		track(th)
		return th
	end,
	delay = function(t, f, ...)
		if not allow() then return end
		local th = realTask.delay(t, wrapFn(f), ...)
		track(th)
		return th
	end,
}, { __index = realTask })

env.spawn = function(f)
	if not allow() then return end
	return realSpawn(wrapFn(f))
end
env.delay = function(t, f)
	if not allow() then return end
	return realDelay(t, wrapFn(f))
end
env.coroutine = setmetatable({
	wrap   = function(f) return realCo.wrap(wrapFn(f)) end,
	create = function(f) return realCo.create(wrapFn(f)) end,
}, { __index = realCo })


------------------------------------------------------------------
-- Chèn "nhường frame" vào mọi vòng lặp (while/for/repeat) của code được nạp
-- => vòng lặp không có wait sẽ tự nhường frame, game không bị đứng.
------------------------------------------------------------------
local CALL = " __AFGchk() "

local function instrument(src)
	if src:sub(1, 1) == "\27" then return src end -- bytecode, không sửa được
	local out, i, n, last = {}, 1, #src, 1
	while i <= n do
		local c = src:sub(i, i)
		if c == "-" and src:sub(i, i + 1) == "--" then
			local eq = src:match("^%-%-%[(=*)%[", i)
			if eq then
				local _, e = src:find("]" .. eq .. "]", i, true)
				i = e and e + 1 or n + 1
			else
				local e = src:find("\n", i, true)
				i = e and e + 1 or n + 1
			end
		elseif c == '"' or c == "'" or c == "`" then
			local j = i + 1
			while j <= n do
				local d = src:sub(j, j)
				if d == "\\" then j += 2
				elseif d == c then break
				else j += 1 end
			end
			i = j + 1
		elseif c == "[" and src:match("^%[=*%[", i) then
			local eq = src:match("^%[(=*)%[", i)
			local _, e = src:find("]" .. eq .. "]", i, true)
			i = e and e + 1 or n + 1
		elseif c:match("[%a_]") then
			local _, e = src:find("^[%w_]+", i)
			local w = src:sub(i, e)
			if w == "do" or w == "repeat" then
				out[#out + 1] = src:sub(last, e)
				out[#out + 1] = CALL
				last = e + 1
			end
			i = e + 1
		elseif c:match("%d") then
			local _, e = src:find("^0[xX]%x+", i)
			if not e then
				_, e = src:find("^%d+%.?%d*", i)
				local _, x2 = src:find("^[eE][%+%-]?%d+", e + 1)
				if x2 then e = x2 end
			end
			i = e + 1
		else
			i += 1
		end
	end
	out[#out + 1] = src:sub(last, n)
	return table.concat(out)
end

local cnt = 0
env.__AFGchk = function()
	if not Guard.enabled then return end
	cnt += 1
	if cnt >= 20 then
		cnt = 0
		if os.clock() - lastBeat > 0.1 then   -- chạy liên tục >0.1s mà chưa có frame nào
			Guard.yielded += 1
			pcall(realTask.wait)                -- nhường frame cho game
		end
	end
end

env.loadstring = function(src, chunk)
	if Guard.enabled and type(src) == "string" then
		local ok, new = pcall(instrument, src)
		if ok then
			local f, err = realLoadstring(new, chunk)
			if f then return f end
		end
	end
	return realLoadstring(src, chunk)
end

local lagFrames, acc = 0, 0
local statusLabel
local hb = RunService.Heartbeat:Connect(function(dt)
	lastBeat = os.clock()
	Guard.fps = math.floor(1 / math.max(dt, 0.001))
	if Guard.enabled then
		lagFrames = (dt > Guard.lagSec) and (lagFrames + 1) or 0
		if Guard.autoKill and lagFrames >= 3 then
			lagFrames = 0
			killNewest()
		end
	end
	acc += dt
	if acc >= 0.5 and statusLabel then
		acc = 0
		statusLabel.Text = string.format(
			"FPS: %d  |  Chặn spawn: %d  |  Đã ngắt: %d  |  Nhường frame: %d\nHook ngắt vòng lặp: %s",
			Guard.fps, Guard.blocked, Guard.killed, Guard.yielded, hasHook and "có" or "không hỗ trợ")
	end
end)

------------------------------------------------------------------
-- Quét mã nguồn
------------------------------------------------------------------
local function lineOf(src, pos)
	local _, n = src:sub(1, pos):gsub("\n", "")
	return n + 1
end

local function hasYield(chunk)
	return chunk:find("wait") or chunk:find("Heartbeat") or chunk:find("RenderStepped")
		or chunk:find("Stepped") or chunk:find("yield")
end

local function scan(src)
	local out = {}
	for _, pat in ipairs({ "while%s+true%s+do", "while%s+1%s+do", "repeat" }) do
		local init = 1
		while true do
			local s, e = src:find(pat, init)
			if not s then break end
			if not hasYield(src:sub(e, e + 600)) then
				out[#out + 1] = ("Dòng %d: vòng lặp '%s' không thấy wait/yield"):format(lineOf(src, s), pat:gsub("%%s%+", " "))
			end
			init = e + 1
		end
	end
	for s, cap in src:gmatch("()for%s+[%w_]+%s*=%s*[%w_%.]+%s*,%s*([%w_%.%+%^]+)") do
		local n = tonumber(cap)
		if cap:find("math%.huge") or (n and n >= 1e7) then
			out[#out + 1] = ("Dòng %d: vòng for rất lớn (%s)"):format(lineOf(src, s), cap)
		end
	end
	for s, cap in src:gmatch("()string%.rep%b()") do
		local n = tonumber(src:sub(s, s + 80):match(",%s*(%d+)"))
		if n and n >= 1e7 then
			out[#out + 1] = ("Dòng %d: string.rep rất lớn (%d)"):format(lineOf(src, s), n)
		end
	end
	local _, esc = src:gsub("\\%d%d?%d?", "")
	local _, hex = src:gsub("\\x%x%x", "")
	if esc + hex > 60 then
		out[#out + 1] = "Script bị làm rối (obfuscate), không quét được hết - nên chạy bằng 'Chạy an toàn'"
	end
	if src:find("HttpGet") and src:find("loadstring") then
		out[#out + 1] = "Script tải thêm code từ mạng, phần đó không quét được"
	end
	return out
end

------------------------------------------------------------------
-- Giao diện
------------------------------------------------------------------
local function mk(class, props, parent)
	local i = Instance.new(class)
	for k, v in pairs(props) do i[k] = v end
	i.Parent = parent
	return i
end

local parent
pcall(function() parent = (gethui and gethui()) or game:GetService("CoreGui") end)
parent = parent or LP:WaitForChild("PlayerGui")

local gui = mk("ScreenGui", { Name = "AntiFreezeGuard", ResetOnSpawn = false, IgnoreGuiInset = true }, parent)
local main = mk("Frame", {
	Size = UDim2.fromOffset(280, 360), Position = UDim2.new(0.5, -140, 0.5, -180),
	BackgroundColor3 = Color3.fromRGB(24, 26, 33), BorderSizePixel = 0,
}, gui)
mk("UICorner", { CornerRadius = UDim.new(0, 10) }, main)

local title = mk("TextLabel", {
	Size = UDim2.new(1, 0, 0, 34), BackgroundColor3 = Color3.fromRGB(35, 38, 48), BorderSizePixel = 0,
	Text = "🛡️ Anti-Freeze Guard (kéo để di chuyển)", TextColor3 = Color3.new(1, 1, 1),
	Font = Enum.Font.GothamBold, TextSize = 13,
}, main)
mk("UICorner", { CornerRadius = UDim.new(0, 10) }, title)

-- kéo thả (chuột + cảm ứng)
do
	local dragging, startPos, startInput
	title.InputBegan:Connect(function(i)
		if i.UserInputType == Enum.UserInputType.MouseButton1 or i.UserInputType == Enum.UserInputType.Touch then
			dragging, startPos, startInput = true, main.Position, i.Position
			i.Changed:Connect(function()
				if i.UserInputState == Enum.UserInputState.End then dragging = false end
			end)
		end
	end)
	UIS.InputChanged:Connect(function(i)
		if dragging and (i.UserInputType == Enum.UserInputType.MouseMovement or i.UserInputType == Enum.UserInputType.Touch) then
			local d = i.Position - startInput
			main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X, startPos.Y.Scale, startPos.Y.Offset + d.Y)
		end
	end)
end

local function button(text, y, x, w)
	local b = mk("TextButton", {
		Size = UDim2.new(w or 1, w and -12 or -20, 0, 32),
		Position = UDim2.new(x or 0, x and 6 or 10, 0, y),
		BackgroundColor3 = Color3.fromRGB(60, 64, 80), BorderSizePixel = 0,
		Text = text, TextColor3 = Color3.new(1, 1, 1), Font = Enum.Font.GothamMedium, TextSize = 13,
	}, main)
	mk("UICorner", { CornerRadius = UDim.new(0, 8) }, b)
	return b
end

local function setOn(b, label, on)
	b.Text = label .. (on and ": BẬT" or ": TẮT")
	b.BackgroundColor3 = on and Color3.fromRGB(46, 160, 90) or Color3.fromRGB(60, 64, 80)
end

local tgGuard = button("", 42)
setOn(tgGuard, "Bảo vệ chống đơ", false)
tgGuard.MouseButton1Click:Connect(function()
	Guard.enabled = not Guard.enabled
	setOn(tgGuard, "Bảo vệ chống đơ", Guard.enabled)
end)

local tgKill = button("", 80)
setOn(tgKill, "Tự dừng luồng gây lag", false)
tgKill.MouseButton1Click:Connect(function()
	Guard.autoKill = not Guard.autoKill
	setOn(tgKill, "Tự dừng luồng gây lag", Guard.autoKill)
end)

statusLabel = mk("TextLabel", {
	Size = UDim2.new(1, -20, 0, 36), Position = UDim2.fromOffset(10, 118), BackgroundTransparency = 1,
	Text = "", TextColor3 = Color3.fromRGB(190, 195, 210), Font = Enum.Font.Gotham, TextSize = 11,
	TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left,
}, main)

local box = mk("TextBox", {
	Size = UDim2.new(1, -20, 0, 80), Position = UDim2.fromOffset(10, 158),
	BackgroundColor3 = Color3.fromRGB(16, 17, 22), BorderSizePixel = 0, ClearTextOnFocus = false,
	MultiLine = true, TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left,
	TextYAlignment = Enum.TextYAlignment.Top, PlaceholderText = "Dán script cần quét / chạy an toàn...",
	Text = "", TextColor3 = Color3.new(1, 1, 1), Font = Enum.Font.Code, TextSize = 11,
}, main)
mk("UICorner", { CornerRadius = UDim.new(0, 8) }, box)

local btnScan = button("Quét", 244, 0, 0.5)
local btnRun  = button("Chạy an toàn", 244, 0.5, 0.5)

local result = mk("TextLabel", {
	Size = UDim2.new(1, -20, 0, 70), Position = UDim2.fromOffset(10, 284), BackgroundTransparency = 1,
	Text = "", TextColor3 = Color3.fromRGB(230, 200, 120), Font = Enum.Font.Gotham, TextSize = 11,
	TextWrapped = true, TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
	ClipsDescendants = true,
}, main)

local pending
local function doScan()
	local src = box.Text
	if src == "" then result.Text = "Chưa có script." return nil, {} end
	local found = scan(src)
	if #found == 0 then
		result.TextColor3 = Color3.fromRGB(120, 220, 140)
		result.Text = "Không thấy vòng lặp nguy hiểm (quét theo mẫu, không đảm bảo 100%)."
	else
		result.TextColor3 = Color3.fromRGB(230, 200, 120)
		result.Text = #found .. " cảnh báo:\n" .. table.concat(found, "\n")
	end
	return src, found
end

btnScan.MouseButton1Click:Connect(function() pending = nil doScan() end)

btnRun.MouseButton1Click:Connect(function()
	local src, found = doScan()
	if not src then return end
	if #found > 0 and pending ~= src then
		pending = src
		result.Text = result.Text .. "\n→ Nhấn 'Chạy an toàn' lần nữa để chạy bất chấp."
		return
	end
	pending = nil
	local fn, err = env.loadstring(src)
	if not fn then result.Text = "Lỗi cú pháp: " .. tostring(err) return end
	local co = realCo.create(function()
		local ok, e = pcall(fn)
		if not ok then result.Text = "Script lỗi/bị ngắt: " .. tostring(e) end
	end)
	arm(co)
	realTask.spawn(co)
	track(co)
	if not Guard.enabled then result.Text = "Đã chạy (lưu ý: đang TẮT bảo vệ)." end
end)

------------------------------------------------------------------
function Guard.destroy()
	Guard.enabled = false
	pcall(function() hb:Disconnect() end)
	env.task, env.coroutine, env.spawn, env.delay = oldEnv.task, oldEnv.coroutine, oldEnv.spawn, oldEnv.delay
	env.loadstring, env.__AFGchk = oldEnv.loadstring, nil
	pcall(function() gui:Destroy() end)
end
