--[[
    MVSD AIMBOT  v3.9.4
    Aimbot + wallcheck for ShootGun remote (Murderers vs Sheriffs Duels)

    v3.9.4:
      - fire delay validated at use (fireDelayValue); NaN/nil/out-of-range
        can no longer break aimStep every frame
      - findIdx epsilon matching; CFG.FireDelay/Part/TargetPriority synced
        to resolved levels at startup
      - cycle control clamped + nil-safe; fire delay change shows toast
      - missing GunToolName / preferred gun no longer locks out fire() and
        silent aim (falls back to held gun); equipGuard falls back to any
        gun instead of sticking on gun-missing; missing-gun toast throttled 20s

    v3.9.3:
      - Toast auto-sizes width to text (no overlap on long messages)
      - Preferred gun / cycle buttons 104px with UIPadding + ClipsDescendants

    v3.9.2:
      - fixed label/toggle, title/minimize, slider label/value overlaps
      - status/info spacing normalized; confirm dialog centered; Z-order

    Signature per Cobalt capture:
        ShootGun:FireServer(origin, lookPoint, hitPart, hitPos)

    Keybinds: RShift aim, End ESP, RCtrl hide panel.
]]

local RUN = {}
shared.MVSDPending = RUN

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")

local LP = Players.LocalPlayer
local Camera = workspace.CurrentCamera

local CoreGui = (function()
    if gethui then
        local ok, hui = pcall(gethui)
        if ok and hui then return hui end
    end
    local ok, cg = pcall(function() return game:GetService("CoreGui") end)
    if ok and cg then return cg end
    return LP:WaitForChild("PlayerGui")
end)()

local Remotes = ReplicatedStorage:WaitForChild("Remotes", 15)
local ShootGun = Remotes and Remotes:WaitForChild("ShootGun", 15)
if not (ShootGun and ShootGun:IsA("RemoteEvent")) then
    warn("[MVSD] ReplicatedStorage.Remotes.ShootGun RemoteEvent not found; not loading")
    return
end

local JoinQueue
do
    local ok, mm = pcall(function()
        return ReplicatedStorage:WaitForChild("GlobalMatchmaking", 10)
    end)
    if ok and mm then
        local ok2, rem = pcall(function() return mm:WaitForChild("Remotes", 5) end)
        if ok2 and rem then
            local ok3, jq = pcall(function() return rem:WaitForChild("JoinQueue", 5) end)
            if ok3 then JoinQueue = jq end
        end
    end
end
if not JoinQueue then
    warn("[MVSD] GlobalMatchmaking.Remotes.JoinQueue not found; auto-queue disabled")
end

local LeaveQueue
do
    local ok, mm = pcall(function()
        return ReplicatedStorage:WaitForChild("GlobalMatchmaking", 10)
    end)
    if ok and mm then
        local ok2, rem = pcall(function() return mm:WaitForChild("Remotes", 5) end)
        if ok2 and rem then
            LeaveQueue = rem:FindFirstChild("LeaveQueue")
        end
    end
end
if not LeaveQueue then
    warn("[MVSD] GlobalMatchmaking.Remotes.LeaveQueue not found; cancel-on-disable will be a no-op")
end

-- ============================================================
-- GAMEMODE CONFIG
-- ============================================================
local GAMEMODE_SLOTS = {"1v1", "2v2", "3v3", "4v4"}
local GAMEMODE_KEYS  = {"",    "Duo", "",    ""}

do
    local gi
    local ok, mm = pcall(function()
        return ReplicatedStorage:WaitForChild("GlobalMatchmaking", 5)
    end)
    if ok and mm then
        local ok2, mods = pcall(function() return mm:WaitForChild("Modules", 5) end)
        if ok2 and mods then
            local ok3, m = pcall(function() return mods:WaitForChild("GamemodeInfo", 5) end)
            if ok3 then gi = m end
        end
    end
    if gi then
        local okR, mod = pcall(require, gi)
        if okR and type(mod) == "table" then
            local hints = {
                {1, {"1v1", "solo", "duel"}},
                {2, {"2v2", "duo"}},
                {3, {"3v3", "trio"}},
                {4, {"4v4", "squad", "quad"}},
            }
            for key, info in pairs(mod) do
                if type(info) == "table" and type(info.Name) == "string" then
                    local lname = info.Name:lower()
                    for _, p in ipairs(hints) do
                        local idx, words = p[1], p[2]
                        if GAMEMODE_KEYS[idx] == "" then
                            for _, w in ipairs(words) do
                                if lname:find(w, 1, true) then
                                    GAMEMODE_KEYS[idx] = tostring(key)
                                    break
                                end
                            end
                        end
                    end
                end
            end
        end
    end
end

if shared.MVSDPending ~= RUN then return end

if shared.MVSDCleanup then
    local ok, err = pcall(shared.MVSDCleanup)
    if not ok then warn("[MVSD] previous cleanup: " .. tostring(err)) end
end
shared.MVSDRun = RUN
shared.MVSDRemote = ShootGun
for _, child in ipairs(CoreGui:GetChildren()) do
    if child.Name == "MVSD_AIM" then child:Destroy() end
end

-- ============================================================
-- CONFIG
-- ============================================================
local CFG = {
    Enabled = false,
    ToggleKey = Enum.KeyCode.RightShift,
    UIKey = Enum.KeyCode.RightControl,
    FOV = 200,
    FireDelay = 0.15,
    WallCheck = true,
    TeamCheck = true,
    AutoFire = true,
    ActivateTool = false,
    SilentAim = true,
    Part = "Head",
    GunToolName = "",
    ESP = false,
    ESPKey = Enum.KeyCode.End,
    ESPTracers = false,
    ESPRange = 1000,
    Skeleton = false,
    TargetPriority = "Fov",
    ShowFOV = true,
    AutoQueue = false,
    QueueCooldown = 5,
    AutoEquip = false,
    AutoEquipGunName = "",
    GamemodeSlot = 2,
}

local SAVE_FILE = "mvsd_aim_config.json"

local function loadConfig()
    if not isfile or not readfile then return end
    pcall(function()
        if isfile(SAVE_FILE) then
            local data = HttpService:JSONDecode(readfile(SAVE_FILE))
            if type(data) == "table" then
                for k, v in pairs(data) do
                    if CFG[k] ~= nil and type(v) == type(CFG[k]) then CFG[k] = v end
                end
            end
        end
    end)
end

local function saveConfig()
    if not writefile then return end
    pcall(function()
        local data = {}
        for k, v in pairs(CFG) do
            if typeof(v) ~= "EnumItem" then data[k] = v end
        end
        writefile(SAVE_FILE, HttpService:JSONEncode(data))
    end)
end
loadConfig()

local function clampNumber(v, lo, hi, default)
    if type(v) ~= "number" or v ~= v then return default end
    return math.clamp(v, lo, hi)
end
CFG.FOV = math.floor(clampNumber(CFG.FOV, 50, 1000, 200))
CFG.FireDelay = clampNumber(CFG.FireDelay, 0.05, 5, 0.15)
CFG.QueueCooldown = clampNumber(CFG.QueueCooldown, 1, 60, 5)
if CFG.Part ~= "Head" and CFG.Part ~= "HRP" and CFG.Part ~= "Random" then
    CFG.Part = "Head"
end
if type(CFG.GamemodeSlot) ~= "number" or CFG.GamemodeSlot < 1 or CFG.GamemodeSlot > #GAMEMODE_SLOTS then
    CFG.GamemodeSlot = 2
end

-- ============================================================
-- STATE
-- ============================================================
local S = {
    LastFire = 0,
    Target = nil,
    DELAY_LEVELS = {0.05, 0.1, 0.15, 0.2, 0.3, 0.5, 1, 1.5, 2, 2.5, 3, 4, 5},
    PRIORITY_LEVELS = {"Fov", "Distance", "Health"},
    DELAY_IDX = 3,
    PART_LEVELS = {"Head", "HRP", "Random"},
    PART_IDX = 1,
    NextQueueAllowed = 0,
    LastQueueCheck = 0,
    NextEquipAllowed = 0,
    LastEquipCheck = 0,
    QueueInFlight = false,
    EquipInFlight = false,
    QueueState = "idle",
    EquipState = "idle",
    LastNotify = {},
    LastGunCheck = 0,
    GunToolPresent = true,
    WantedGunPresent = true,
    Stats = {
        Shots = 0, Redirected = 0,
        QueueAttempts = 0, QueueSuccesses = 0,
        EquipAttempts = 0, EquipSuccesses = 0,
    },
}

local function findIdx(list, val)
    for i, v in ipairs(list) do
        if v == val then return i end
        if type(v) == "number" and type(val) == "number" and math.abs(v - val) < 1e-6 then
            return i
        end
    end
    return 1
end

if CFG.ESPRange == 0 then CFG.ESPRange = 1000 end
CFG.ESPRange = math.floor(clampNumber(CFG.ESPRange, 50, 1000, 1000))

S.DELAY_IDX = findIdx(S.DELAY_LEVELS, CFG.FireDelay)
S.PART_IDX = findIdx(S.PART_LEVELS, CFG.Part)
S.PRIORITY_IDX = findIdx(S.PRIORITY_LEVELS, CFG.TargetPriority)
-- force CFG to the resolved level so UI and logic can never diverge
CFG.FireDelay = S.DELAY_LEVELS[S.DELAY_IDX]
CFG.Part = S.PART_LEVELS[S.PART_IDX]
CFG.TargetPriority = S.PRIORITY_LEVELS[S.PRIORITY_IDX]

local function fireDelayValue()
    local d = CFG.FireDelay
    if type(d) ~= "number" or d ~= d or d < 0.05 or d > 5 then
        d = 0.15
        CFG.FireDelay = d
    end
    return d
end

-- ============================================================
-- PALETTE
-- ============================================================
local C = {
    BG = Color3.fromRGB(8, 8, 9),
    PANEL = Color3.fromRGB(20, 18, 19),
    PANEL2 = Color3.fromRGB(38, 28, 30),
    LINE = Color3.fromRGB(120, 24, 34),
    ACCENT = Color3.fromRGB(230, 36, 52),
    TEXT = Color3.fromRGB(242, 238, 238),
    MUTED = Color3.fromRGB(146, 132, 134),
    OFF = Color3.fromRGB(56, 48, 50),
    KNOB = Color3.fromRGB(255, 255, 255),
    GREEN = Color3.fromRGB(70, 220, 130),
    RED = Color3.fromRGB(230, 36, 52),
}

-- ============================================================
-- UTIL
-- ============================================================
local Connections = {}
local function track(conn)
    Connections[#Connections + 1] = conn
    return conn
end

local ScreenGui
local Toast
local NotifyQueue = {}
local NotifyId = 0
local NotifyBusy = false

local function cleanup()
    for _, c in ipairs(Connections) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(Connections)
    table.clear(NotifyQueue)
    NotifyBusy = false
    if ScreenGui then ScreenGui:Destroy() end
    if shared.MVSDRun == RUN then
        shared.MVSDRun = nil
        shared.MVSDAimV2 = nil
        shared.MVSDCleanup = nil
    end
end
shared.MVSDCleanup = cleanup

local lastWarn = {}
local function guarded(name, fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok and os.clock() - (lastWarn[name] or -10) >= 5 then
            lastWarn[name] = os.clock()
            warn("[MVSD] " .. name .. ": " .. tostring(err))
        end
        return ok
    end
end

local function corner(inst, r)
    local c = Instance.new("UICorner")
    c.CornerRadius = UDim.new(0, r)
    c.Parent = inst
    return c
end

local function stroke(inst, color, thickness, transparency)
    local s = Instance.new("UIStroke")
    s.Color = color
    s.Thickness = thickness or 1
    s.Transparency = transparency or 0
    s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
    s.Parent = inst
    return s
end

local function tween(inst, t, props)
    if not inst or not inst.Parent then return end
    TweenService:Create(inst, TweenInfo.new(t, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), props):Play()
end

local function hover(target, prop, normal, over)
    track(target.MouseEnter:Connect(function() tween(target, 0.12, { [prop] = over }) end))
    track(target.MouseLeave:Connect(function() tween(target, 0.12, { [prop] = normal }) end))
end

-- ============================================================
-- SCREEN GUI
-- ============================================================
ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "MVSD_AIM"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.DisplayOrder = 100
ScreenGui.IgnoreGuiInset = true
ScreenGui.Parent = CoreGui

Toast = Instance.new("TextLabel")
Toast.AnchorPoint = Vector2.new(0.5, 0)
Toast.Position = UDim2.new(0.5, 0, 0, -40)
Toast.Size = UDim2.fromOffset(0, 30)
Toast.AutomaticSize = Enum.AutomaticSize.X
Toast.ClipsDescendants = true
Toast.BackgroundColor3 = C.BG
Toast.BorderSizePixel = 0
Toast.Font = Enum.Font.GothamBold
Toast.TextSize = 13
Toast.TextWrapped = false
Toast.Visible = false
Toast.ZIndex = 15
Toast.Parent = ScreenGui
corner(Toast, 8)
stroke(Toast, C.LINE, 1, 0)

do
    local toastPad = Instance.new("UIPadding")
    toastPad.PaddingLeft = UDim.new(0, 14)
    toastPad.PaddingRight = UDim.new(0, 14)
    toastPad.Parent = Toast

    local toastSize = Instance.new("UISizeConstraint")
    toastSize.MinSize = Vector2.new(140, 30)
    toastSize.MaxSize = Vector2.new(520, 30)
    toastSize.Parent = Toast
end

local function pumpNotifications()
    if NotifyBusy or #NotifyQueue == 0 then return end
    local item = table.remove(NotifyQueue, 1)
    NotifyBusy = true
    NotifyId += 1
    local id = NotifyId
    Toast.Text = item.text
    Toast.TextColor3 = item.color
    Toast.Visible = true
    tween(Toast, 0.2, { Position = UDim2.new(0.5, 0, 0, 64) })
    task.delay(item.duration or 1.4, function()
        if id ~= NotifyId then return end
        tween(Toast, 0.2, { Position = UDim2.new(0.5, 0, 0, -40) })
        task.delay(0.2, function()
            if id == NotifyId then Toast.Visible = false end
            NotifyBusy = false
            pumpNotifications()
        end)
    end)
end

local function notify(text, kind, duration)
    local color = C.MUTED
    if kind == "ok" then color = C.GREEN
    elseif kind == "err" then color = C.RED
    elseif kind == "warn" then color = C.ACCENT
    end
    NotifyQueue[#NotifyQueue + 1] = { text = text, color = color, duration = duration or 1.4 }
    pumpNotifications()
end

local function toast(text, on)
    notify(text, on and "ok" or "warn")
end

local function maybeNotify(key, text, kind, interval)
    local now = os.clock()
    interval = interval or 3
    if now - (S.LastNotify[key] or -100) < interval then return end
    S.LastNotify[key] = now
    notify(text, kind)
end

local FovCircle = Instance.new("Frame")
FovCircle.Name = "FovCircle"
FovCircle.BackgroundTransparency = 1
FovCircle.BorderSizePixel = 0
FovCircle.AnchorPoint = Vector2.new(0.5, 0.5)
FovCircle.Position = UDim2.new(0.5, 0, 0.5, 0)
FovCircle.Size = UDim2.fromOffset(CFG.FOV * 2, CFG.FOV * 2)
FovCircle.Visible = false
FovCircle.ZIndex = 5
FovCircle.Parent = ScreenGui
corner(FovCircle, 999999)
local FovStroke = stroke(FovCircle, C.ACCENT, 1, 0.35)

local TargetDot = Instance.new("Frame")
TargetDot.Name = "TargetDot"
TargetDot.Size = UDim2.fromOffset(8, 8)
TargetDot.AnchorPoint = Vector2.new(0.5, 0.5)
TargetDot.BackgroundColor3 = C.GREEN
TargetDot.BorderSizePixel = 0
TargetDot.Visible = false
TargetDot.ZIndex = 6
TargetDot.Parent = ScreenGui
corner(TargetDot, 4)

-- ============================================================
-- CHARACTER HELPERS
-- ============================================================
local function isAlive(char)
    if not char then return false end
    local hum = char:FindFirstChildOfClass("Humanoid")
    return hum and hum.Health > 0
end

local randomPick = setmetatable({}, { __mode = "k" })
local function getPart(char, which)
    if which == "HRP" then
        return char:FindFirstChild("HumanoidRootPart")
    elseif which == "Random" then
        local chosen = randomPick[char]
        if chosen and chosen.Parent == char then return chosen end
        local parts = {}
        for _, c in ipairs(char:GetChildren()) do
            if c:IsA("BasePart") and c.Name ~= "HumanoidRootPart" then
                parts[#parts + 1] = c
            end
        end
        if #parts > 0 then
            randomPick[char] = parts[math.random(1, #parts)]
            return randomPick[char]
        end
    end
    return char:FindFirstChild("Head")
end

local function isTeammate(p)
    if not CFG.TeamCheck then return false end
    local lt, pt = LP.Team, p.Team
    return lt ~= nil and pt ~= nil and lt == pt
end

local function findToolByName(name)
    if name == nil or name == "" then return nil end
    local char = LP.Character
    if char then
        for _, t in ipairs(char:GetChildren()) do
            if t:IsA("Tool") and t.Name == name then return t end
        end
    end
    local bp = LP:FindFirstChild("Backpack")
    if bp then
        for _, t in ipairs(bp:GetChildren()) do
            if t:IsA("Tool") and t.Name == name then return t end
        end
    end
    return nil
end

-- ============================================================
-- WALLCHECK
-- ============================================================
local function shotOrigin(myChar)
    local head = myChar:FindFirstChild("Head")
    return head and head.Position or Camera.CFrame.Position
end

local BODY_PARTS = {"Head", "UpperTorso", "Torso", "LowerTorso", "LeftUpperArm", "RightUpperArm",
    "Left Arm", "Right Arm", "LeftLowerLeg", "RightLowerLeg", "Left Leg", "Right Leg"}
local OFFSETS = {Vector3.zero, Vector3.new(0, 0.4, 0), Vector3.new(0.4, 0, 0), Vector3.new(-0.4, 0, 0)}

local function castAt(origin, point, char, params, ex)
    local offset = point - origin
    if offset.Magnitude < 1 then return nil end
    for _ = 1, 20 do
        params.FilterDescendantsInstances = ex
        local hit = workspace:Raycast(origin, offset + offset.Unit, params)
        if not hit then return nil end
        local inst = hit.Instance
        if inst.Parent == char and inst.Name ~= "HumanoidRootPart" then
            return inst, hit.Position
        end
        if inst:IsDescendantOf(char) or (inst.Transparency >= 0.95 and not inst.CanCollide) then
            ex[#ex + 1] = inst
        else
            return nil
        end
    end
    return nil
end

local function solveShot(origin, part, char, forceCheck)
    if not (CFG.WallCheck or forceCheck) then return part, part.Position end
    local ex = {}
    for _, p in ipairs(Players:GetPlayers()) do
        if p.Character and p.Character ~= char then ex[#ex + 1] = p.Character end
    end
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.IgnoreWater = true

    local list = {part}
    for _, name in ipairs(BODY_PARTS) do
        local other = char:FindFirstChild(name)
        if other and other ~= part then list[#list + 1] = other end
    end
    for _, candidate in ipairs(list) do
        for _, o in ipairs(OFFSETS) do
            local inst, pos = castAt(origin, candidate.CFrame * (candidate.Size * o), char, params, ex)
            if inst then return inst, pos end
        end
    end
    return nil
end

-- ============================================================
-- TARGET FINDER
-- ============================================================
local function findTarget()
    local myChar = LP.Character
    if not myChar or not isAlive(myChar) then return nil end
    local center = Camera.ViewportSize * 0.5
    local candidates = {}

    for _, p in ipairs(Players:GetPlayers()) do
        local char = p ~= LP and not isTeammate(p) and p.Character
        if char and isAlive(char) and not char:FindFirstChildOfClass("ForceField") then
            local part = getPart(char, CFG.Part)
            if part then
                local pos, onScreen = Camera:WorldToViewportPoint(part.Position)
                local screenVec = Vector2.new(pos.X, pos.Y)
                local d2 = (screenVec - center).Magnitude
                if onScreen and d2 <= CFG.FOV then
                    candidates[#candidates + 1] = {
                        part = part, player = p, char = char,
                        hum = char:FindFirstChildOfClass("Humanoid"),
                        screen = screenVec, score = d2,
                    }
                end
            end
        end
    end

    for _, c in ipairs(candidates) do
        if CFG.TargetPriority == "Distance" then
            c.key = (c.part.Position - Camera.CFrame.Position).Magnitude
        elseif CFG.TargetPriority == "Health" then
            c.key = c.hum and c.hum.Health or math.huge
        else
            c.key = c.score
        end
    end
    table.sort(candidates, function(a, b) return a.key < b.key end)
    local origin = shotOrigin(myChar)
    for _, c in ipairs(candidates) do
        local hitPart, hitPos = solveShot(origin, c.part, c.char)
        if hitPart then
            c.part, c.pos = hitPart, hitPos
            return c
        end
    end
    return nil
end

-- ============================================================
-- FIRE
-- ============================================================
local function fire(target)
    local myChar = LP.Character
    if not myChar then return false end
    local hum = myChar:FindFirstChildOfClass("Humanoid")
    if not hum or hum.Health <= 0 then
        S.Fail = "dead"
        return false
    end
    local tool = myChar:FindFirstChildOfClass("Tool")
    if not tool then S.Fail = "no tool equipped" return false end
    if CFG.GunToolName ~= "" and tool.Name ~= CFG.GunToolName then
        if S.GunToolPresent then
            S.Fail = "not the gun (" .. tool.Name .. ")"
            return false
        end
        maybeNotify("gun:fallback:" .. tool.Name,
            "gun " .. CFG.GunToolName .. " missing, using " .. tool.Name, "warn", 20)
    end
    S.Fail = nil

    local origin = shotOrigin(myChar)
    local diff = target.pos - origin
    if diff.Magnitude < 1 then
        S.Fail = "too close"
        return false
    end
    local lookPoint = target.pos + diff.Unit * 50

    if CFG.ActivateTool then pcall(function() tool:Activate() end) end
    local ok, err = pcall(function()
        ShootGun:FireServer(origin, lookPoint, target.part, target.pos)
    end)
    if not ok then warn("[MVSD] fire: " .. tostring(err)) end
    randomPick[target.char] = nil
    return ok
end

-- ============================================================
-- SILENT AIM
-- ============================================================
shared.MVSDAimV2 = function(origin)
    if CFG.GunToolName == "" and S.HeldTool then
        S.LearnedTool = S.HeldTool
    end
    local target = S.Target
    if not (CFG.Enabled and CFG.SilentAim and target and target.part.Parent) then return end
    if not (target.hum and target.hum.Health > 0) then return end
    if typeof(origin) ~= "Vector3" then return end
    if CFG.GunToolName ~= "" and S.HeldTool and S.HeldTool ~= CFG.GunToolName and S.GunToolPresent then
        return
    end
    local diff = target.pos - origin
    if diff.Magnitude < 1 then return end
    S.Stats.Redirected = S.Stats.Redirected + 1
    return target.pos + diff.Unit * 50, target.part, target.pos
end

local HOOK_VERSION = 3
if shared.MVSDHook ~= HOOK_VERSION and hookmetamethod and getnamecallmethod and checkcaller then
    local old
    local ok, err = pcall(function()
        old = hookmetamethod(game, "__namecall", function(self, ...)
            local aim = shared.MVSDAimV2
            if aim and self == shared.MVSDRemote and getnamecallmethod() == "FireServer" and not checkcaller() then
                local origin = ...
                local aimed, lookPoint, part, pos = pcall(aim, origin)
                if aimed and part then return old(self, origin, lookPoint, part, pos) end
            end
            return old(self, ...)
        end)
    end)
    if ok then
        shared.MVSDHook = HOOK_VERSION
    else
        warn("[MVSD] hook install failed: " .. tostring(err))
    end
end
if shared.MVSDHook ~= HOOK_VERSION then
    warn("[MVSD] silent aim unavailable")
end

-- ============================================================
-- AUTO QUEUE
-- ============================================================
local function slotLabel(idx)
    return GAMEMODE_SLOTS[idx] or "?"
end

local function queueGuard()
    if not (CFG.AutoQueue and JoinQueue) then
        S.QueueState = "off"
        return
    end
    local slot = CFG.GamemodeSlot or 2
    local key = GAMEMODE_KEYS[slot] or ""
    local label = slotLabel(slot)
    if key == "" then
        S.QueueState = "no-key"
        maybeNotify("q:nokey:" .. label, "queue: " .. label .. " no key", "warn")
        return
    end
    if S.QueueInFlight then
        S.QueueState = "queuing"
        return
    end
    if os.clock() < S.NextQueueAllowed then
        S.QueueState = "cooldown"
        return
    end

    local char = LP.Character
    if char and char:FindFirstChildOfClass("ForceField") then
        if S.QueueState ~= "match" then
            maybeNotify("q:match:" .. label, "queue: match started", "ok")
        end
        S.QueueState = "match"
        S.NextQueueAllowed = os.clock() + 3
        return
    end

    S.QueueState = "requesting"
    S.QueueInFlight = true
    S.Stats.QueueAttempts = S.Stats.QueueAttempts + 1

    task.spawn(function()
        local ok, result = pcall(function()
            return JoinQueue:InvokeServer(key)
        end)
        S.QueueInFlight = false
        if ok and result == true then
            S.Stats.QueueSuccesses = S.Stats.QueueSuccesses + 1
            S.QueueState = "queued"
            S.NextQueueAllowed = os.clock() + 15
            maybeNotify("q:queued:" .. label, "queued " .. label, "ok")
        elseif ok then
            S.QueueState = "rejected"
            S.NextQueueAllowed = os.clock() + 5
            maybeNotify("q:rejected:" .. label, "queue rejected " .. label, "warn")
        else
            S.QueueState = "error"
            S.NextQueueAllowed = os.clock() + 5
            maybeNotify("q:error:" .. label, "queue error " .. label, "err")
        end
    end)
end
queueGuard = guarded("queue", queueGuard)

-- ============================================================
-- AUTO EQUIP
-- ============================================================
local GUN_KEYWORDS = {
    "gun", "pistol", "revolver", "rifle", "smg", "shotgun", "sniper",
    "weapon", "firearm", "deagle", "colt", "glock", "beretta",
    "m9", "ak", "ak47", "m4", "m4a1", "lmg", "dmr", "carbine",
    "magnum", "tommy", "uzi", "p90", "mp5",
}

local function isGunTool(tool)
    if not tool:IsA("Tool") then return false end
    if not tool:FindFirstChild("Handle") then return false end
    local hay = (tool.Name .. " " .. (tool.ToolTip or "")):lower()
    for _, kw in ipairs(GUN_KEYWORDS) do
        if hay:find("%f[%a]" .. kw .. "%f[%A]") then return true end
    end
    return false
end

local function equipGuard()
    if not CFG.AutoEquip then
        S.EquipState = "off"
        return
    end
    if S.EquipInFlight then
        S.EquipState = "busy"
        return
    end
    if os.clock() < S.NextEquipAllowed then return end

    local char = LP.Character
    if not char then S.EquipState = "no-char" return end
    local hum = char:FindFirstChildOfClass("Humanoid")
    if not hum or hum.Health <= 0 then S.EquipState = "dead" return end

    local held = char:FindFirstChildOfClass("Tool")
    local wanted = CFG.AutoEquipGunName
    if wanted == "" then wanted = CFG.GunToolName end

    if held and wanted ~= "" and held.Name == wanted then
        S.EquipState = "held"
        return
    end
    if held and wanted == "" and isGunTool(held) then
        S.EquipState = "held"
        return
    end
    if held and wanted ~= "" and not S.WantedGunPresent and isGunTool(held) then
        S.EquipState = "held"
        return
    end

    local bp = LP:FindFirstChild("Backpack")
    if not bp then S.EquipState = "no-backpack" return end

    local target
    if wanted ~= "" then
        for _, item in ipairs(bp:GetChildren()) do
            if item:IsA("Tool") and item.Name == wanted then
                target = item
                break
            end
        end
        if not target then
            for _, item in ipairs(bp:GetChildren()) do
                if isGunTool(item) then target = item break end
            end
            if target then
                maybeNotify("eq:fallback:" .. wanted,
                    "preferred gun missing, using " .. target.Name, "warn", 20)
            else
                S.EquipState = "gun-missing"
                maybeNotify("eq:missing:" .. wanted,
                    "preferred gun missing: " .. wanted, "warn", 20)
                return
            end
        end
    else
        for _, item in ipairs(bp:GetChildren()) do
            if isGunTool(item) then target = item break end
        end
        if not target then
            S.EquipState = "no-gun"
            return
        end
    end

    S.EquipState = "equipping"
    S.EquipInFlight = true
    S.Stats.EquipAttempts = S.Stats.EquipAttempts + 1

    local ok = pcall(function() hum:EquipTool(target) end)
    S.EquipInFlight = false
    if ok and target.Parent == char then
        S.Stats.EquipSuccesses = S.Stats.EquipSuccesses + 1
        S.NextEquipAllowed = os.clock() + 1
        S.EquipState = "equipped"
        maybeNotify("eq:equipped:" .. target.Name, "equipped " .. target.Name, "ok")
        if CFG.GunToolName == "" then
            CFG.GunToolName = target.Name
            saveConfig()
            notify("gun learned: " .. target.Name, "ok")
        end
    elseif ok then
        S.EquipState = "rejected"
        S.NextEquipAllowed = os.clock() + 0.5
        maybeNotify("eq:rejected:" .. target.Name, "equip rejected " .. target.Name, "warn")
    else
        S.EquipState = "error"
        S.NextEquipAllowed = os.clock() + 1
        maybeNotify("eq:error:" .. target.Name, "equip error " .. target.Name, "err")
    end
end
equipGuard = guarded("equip", equipGuard)

-- ============================================================
-- MAIN LOOP
-- ============================================================
local fovShown = CFG.FOV
local nextRemoteCheck = 0
local function refreshRemote()
    if os.clock() < nextRemoteCheck then return end
    nextRemoteCheck = os.clock() + 0.5
    if ShootGun and ShootGun.Parent then return end
    local found = ReplicatedStorage:FindFirstChild("ShootGun", true)
    if found and found:IsA("RemoteEvent") then
        ShootGun = found
        shared.MVSDRemote = found
        warn("[MVSD] ShootGun was replaced; using the new one")
        notify("ShootGun remote replaced", "warn")
    end
end

local aimStep = guarded("aim", function(dt)
    refreshRemote()
    local held = LP.Character and LP.Character:FindFirstChildOfClass("Tool")
    S.HeldTool = held and held.Name
    if CFG.GunToolName == "" and S.LearnedTool then
        CFG.GunToolName = S.LearnedTool
        saveConfig()
        notify("gun learned: " .. S.LearnedTool, "ok")
    end
    if not CFG.Enabled or S.Closing then
        FovCircle.Visible = false
        TargetDot.Visible = false
        S.Target = nil
        return
    end

    Camera = workspace.CurrentCamera or Camera
    FovCircle.Visible = CFG.ShowFOV
    local alpha = 1 - math.exp(-18 * dt)
    fovShown += (CFG.FOV - fovShown) * alpha
    FovCircle.Size = UDim2.fromOffset(fovShown * 2, fovShown * 2)

    local target = findTarget()
    S.Target = target

    if target then
        FovStroke.Color = FovStroke.Color:Lerp(C.GREEN, alpha)
        local pulse = 9 + 2 * math.sin(os.clock() * 8)
        TargetDot.Size = UDim2.fromOffset(pulse, pulse)
        TargetDot.Visible = true
        TargetDot.Position = UDim2.fromOffset(target.screen.X, target.screen.Y)
        local lastFire = tonumber(S.LastFire) or 0
        if CFG.AutoFire and (os.clock() - lastFire) >= fireDelayValue() then
            if fire(target) then
                S.LastFire = os.clock()
                S.Stats.Shots = S.Stats.Shots + 1
            end
        end
    else
        S.Fail = nil
        FovStroke.Color = FovStroke.Color:Lerp(C.ACCENT, alpha)
        TargetDot.Visible = false
    end
end)

track(RunService.RenderStepped:Connect(function(dt)
    if shared.MVSDRun ~= RUN then
        cleanup()
        return
    end
    if not aimStep(dt) then
        S.Target = nil
        TargetDot.Visible = false
    end
    local now = os.clock()
    if now - S.LastGunCheck >= 0.5 then
        S.LastGunCheck = now
        local wanted = CFG.AutoEquipGunName
        if wanted == "" then wanted = CFG.GunToolName end
        S.WantedGunPresent = wanted == "" or findToolByName(wanted) ~= nil
        S.GunToolPresent = CFG.GunToolName == "" or findToolByName(CFG.GunToolName) ~= nil
    end
    if now - S.LastQueueCheck >= 1 then
        S.LastQueueCheck = now
        queueGuard()
    end
    if now - S.LastEquipCheck >= 0.3 then
        S.LastEquipCheck = now
        equipGuard()
    end
end))

-- ============================================================
-- ESP
-- ============================================================
local EspLayer = Instance.new("Frame")
EspLayer.Name = "Esp"
EspLayer.BackgroundTransparency = 1
EspLayer.Size = UDim2.fromScale(1, 1)
EspLayer.ZIndex = 0
EspLayer.Parent = ScreenGui

local EspEntries = {}

local R15 = {
    {"Head", "UpperTorso"}, {"UpperTorso", "LowerTorso"},
    {"UpperTorso", "LeftUpperArm"}, {"LeftUpperArm", "LeftLowerArm"}, {"LeftLowerArm", "LeftHand"},
    {"UpperTorso", "RightUpperArm"}, {"RightUpperArm", "RightLowerArm"}, {"RightLowerArm", "RightHand"},
    {"LowerTorso", "LeftUpperLeg"}, {"LeftUpperLeg", "LeftLowerLeg"}, {"LeftLowerLeg", "LeftFoot"},
    {"LowerTorso", "RightUpperLeg"}, {"RightUpperLeg", "RightLowerLeg"}, {"RightLowerLeg", "RightFoot"},
}
local R6 = {{"Head", "Torso"}, {"Torso", "Left Arm"}, {"Torso", "Right Arm"},
    {"Torso", "Left Leg"}, {"Torso", "Right Leg"}}

local function drawSkeleton(char, e, color)
    local rig = char:FindFirstChild("UpperTorso") and R15 or R6
    for i, pair in ipairs(rig) do
        local p0, p1 = char:FindFirstChild(pair[1]), char:FindFirstChild(pair[2])
        if p0 and p1 then
            local a = Camera:WorldToViewportPoint(p0.Position)
            local b = Camera:WorldToViewportPoint(p1.Position)
            if a.Z > 0 and b.Z > 0 then
                local line = e.bones[i]
                if not line then
                    line = Instance.new("Frame")
                    line.AnchorPoint = Vector2.new(0.5, 0.5)
                    line.BorderSizePixel = 0
                    line.Parent = EspLayer
                    e.bones[i] = line
                end
                local dx, dy = b.X - a.X, b.Y - a.Y
                line.Position = UDim2.fromOffset((a.X + b.X) / 2, (a.Y + b.Y) / 2)
                line.Size = UDim2.fromOffset(math.sqrt(dx * dx + dy * dy), 2)
                line.Rotation = math.deg(math.atan2(dy, dx))
                line.BackgroundColor3 = color
                line.Visible = true
            end
        end
    end
end

local function makeEntry()
    local box = Instance.new("Frame")
    box.BackgroundTransparency = 1
    box.BorderSizePixel = 0
    box.Visible = false
    box.Parent = EspLayer
    local outline = stroke(box, C.RED, 1.5, 0)

    local function text(anchorY, posScale, offset)
        local l = Instance.new("TextLabel")
        l.AnchorPoint = Vector2.new(0.5, anchorY)
        l.Position = UDim2.new(0.5, 0, posScale, offset)
        l.Size = UDim2.fromOffset(200, 14)
        l.BackgroundTransparency = 1
        l.Font = Enum.Font.GothamBold
        l.TextSize = 11
        l.TextColor3 = C.TEXT
        l.TextStrokeTransparency = 0.3
        l.Parent = box
        return l
    end

    local barBack = Instance.new("Frame")
    barBack.Position = UDim2.fromOffset(-7, 0)
    barBack.Size = UDim2.new(0, 3, 1, 0)
    barBack.BackgroundColor3 = C.OFF
    barBack.BorderSizePixel = 0
    barBack.Parent = box

    local bar = Instance.new("Frame")
    bar.AnchorPoint = Vector2.new(0, 1)
    bar.Position = UDim2.fromScale(0, 1)
    bar.BorderSizePixel = 0
    bar.Parent = barBack

    local tracer = Instance.new("Frame")
    tracer.AnchorPoint = Vector2.new(0.5, 0.5)
    tracer.BorderSizePixel = 0
    tracer.Visible = false
    tracer.Parent = EspLayer

    return {
        box = box, outline = outline, bar = bar, tracer = tracer,
        name = text(1, 0, -2), info = text(0, 1, 2),
        nextVis = 0, visible = false, bones = {},
    }
end

local function removeEntry(p)
    local e = EspEntries[p]
    if e then
        e.box:Destroy()
        e.tracer:Destroy()
        for _, line in pairs(e.bones) do line:Destroy() end
        EspEntries[p] = nil
    end
end
track(Players.PlayerRemoving:Connect(removeEntry))

local function screenRect(char)
    local lo, hi
    for _, part in ipairs(char:GetChildren()) do
        if part:IsA("BasePart") and part.Name ~= "HumanoidRootPart" then
            local cf, h = part.CFrame, part.Size * 0.5
            local ext = cf.RightVector:Abs() * h.X + cf.UpVector:Abs() * h.Y + cf.LookVector:Abs() * h.Z
            local a, b = cf.Position - ext, cf.Position + ext
            lo = lo and lo:Min(a) or a
            hi = hi and hi:Max(b) or b
        end
    end
    if not lo then return nil end

    local minX, minY, maxX, maxY = math.huge, math.huge, -math.huge, -math.huge
    for _, x in ipairs({lo.X, hi.X}) do
        for _, y in ipairs({lo.Y, hi.Y}) do
            for _, z in ipairs({lo.Z, hi.Z}) do
                local v = Camera:WorldToViewportPoint(Vector3.new(x, y, z))
                if v.Z <= 0 then return nil end
                minX, maxX = math.min(minX, v.X), math.max(maxX, v.X)
                minY, maxY = math.min(minY, v.Y), math.max(maxY, v.Y)
            end
        end
    end
    local view = Camera.ViewportSize
    if maxX < 0 or maxY < 0 or minX > view.X or minY > view.Y then return nil end
    return minX, minY, maxX - minX, maxY - minY
end

local function drawPlayer(p, e)
    local char = p.Character
    if not (char and char:IsDescendantOf(workspace)) or isTeammate(p) then return end
    local hum = char:FindFirstChildOfClass("Humanoid")
    local root = char:FindFirstChild("HumanoidRootPart")
    local head = char:FindFirstChild("Head")
    if not (hum and root and head and hum.Health > 0) or char:FindFirstChildOfClass("ForceField") then return end

    local dist = (root.Position - Camera.CFrame.Position).Magnitude
    if dist > CFG.ESPRange then return end

    local x, y, w, h = screenRect(char)
    if not x then return end

    local myChar = LP.Character
    if os.clock() >= e.nextVis then
        e.nextVis = os.clock() + 0.1
        e.visible = myChar ~= nil and solveShot(shotOrigin(myChar), head, char, true) ~= nil
    end
    local color = e.visible and C.GREEN or C.RED
    local targeted = S.Target ~= nil and S.Target.player == p

    e.box.Position = UDim2.fromOffset(x, y)
    e.box.Size = UDim2.fromOffset(w, h)
    e.outline.Color = color
    e.outline.Thickness = targeted and 3 or 1.5
    e.name.Text = p.DisplayName == p.Name and p.Name or (p.DisplayName .. " (@" .. p.Name .. ")")
    local tool = char:FindFirstChildOfClass("Tool")
    e.info.Text = string.format("%d studs%s", math.floor(dist + 0.5), tool and (" | " .. tool.Name) or "")
    local frac = hum.MaxHealth > 0 and math.clamp(hum.Health / hum.MaxHealth, 0, 1) or 0
    if e.char ~= char then
        e.char, e.health = char, frac
    end
    e.health += (frac - e.health) * 0.2
    e.bar.Size = UDim2.fromScale(1, e.health)
    e.bar.BackgroundColor3 = C.RED:Lerp(C.GREEN, e.health)
    e.box.Visible = true

    if CFG.Skeleton then drawSkeleton(char, e, color) end

    if CFG.ESPTracers then
        local view = Camera.ViewportSize
        local from = Vector2.new(view.X * 0.5, view.Y)
        local to = Vector2.new(x + w * 0.5, y + h)
        local d = to - from
        local mid = from + d * 0.5
        e.tracer.Position = UDim2.fromOffset(mid.X, mid.Y)
        e.tracer.Size = UDim2.fromOffset(d.Magnitude, 1)
        e.tracer.Rotation = math.deg(math.atan2(d.Y, d.X))
        e.tracer.BackgroundColor3 = color
        e.tracer.Visible = true
    end
end

local espStep = guarded("esp", function()
    EspLayer.Visible = CFG.ESP and not S.Closing
    if not EspLayer.Visible then return end
    Camera = workspace.CurrentCamera or Camera
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= LP then
            local e = EspEntries[p]
            if not e then
                e = makeEntry()
                EspEntries[p] = e
            end
            e.box.Visible = false
            e.tracer.Visible = false
            for _, line in pairs(e.bones) do line.Visible = false end
            local ok, err = pcall(drawPlayer, p, e)
            if not ok then
                e.box.Visible = false
                e.tracer.Visible = false
                for _, line in pairs(e.bones) do line.Visible = false end
                if os.clock() - (lastWarn.draw or -10) >= 5 then
                    lastWarn.draw = os.clock()
                    warn("[MVSD] esp " .. p.Name .. ": " .. tostring(err))
                end
            end
        end
    end
end)
track(RunService.RenderStepped:Connect(function()
    if shared.MVSDRun ~= RUN then
        cleanup()
        return
    end
    if not espStep() then EspLayer.Visible = false end
end))

-- ============================================================
-- UI PANEL
-- ============================================================
local Panel = Instance.new("Frame")
Panel.Name = "Panel"
Panel.Size = UDim2.fromOffset(240, 386)
Panel.Position = UDim2.fromOffset(20, 80)
Panel.BackgroundColor3 = C.BG
Panel.BorderSizePixel = 0
Panel.Active = true
Panel.ClipsDescendants = true
Panel.ZIndex = 10
Panel.Parent = ScreenGui
corner(Panel, 14)
stroke(Panel, C.LINE, 1, 0)

local Header = Instance.new("Frame")
Header.Name = "Header"
Header.Size = UDim2.new(1, 0, 0, 44)
Header.BackgroundTransparency = 1
Header.BorderSizePixel = 0
Header.Active = true
Header.Parent = Panel

local Title = Instance.new("TextLabel")
Title.Size = UDim2.new(1, -86, 1, 0)
Title.Position = UDim2.fromOffset(12, 0)
Title.BackgroundTransparency = 1
Title.RichText = true
Title.Text = "MVSD BY PIPING"
Title.TextColor3 = C.TEXT
Title.Font = Enum.Font.GothamBold
Title.TextSize = 16
Title.TextXAlignment = Enum.TextXAlignment.Left
Title.Parent = Header

local MinBtn = Instance.new("TextButton")
MinBtn.Size = UDim2.fromOffset(24, 24)
MinBtn.Position = UDim2.new(1, -66, 0.5, -12)
MinBtn.BackgroundColor3 = C.PANEL2
MinBtn.Text = "-"
MinBtn.TextColor3 = C.TEXT
MinBtn.Font = Enum.Font.GothamBold
MinBtn.TextSize = 14
MinBtn.BorderSizePixel = 0
MinBtn.AutoButtonColor = false
MinBtn.Parent = Header
corner(MinBtn, 12)
hover(MinBtn, "BackgroundColor3", C.PANEL2, C.LINE)

local PanelScale = Instance.new("UIScale")
PanelScale.Scale = 0.85
PanelScale.Parent = Panel
local shown = true
local function setShown(v)
    shown = v
    if v then
        Panel.Visible = true
        tween(PanelScale, 0.2, { Scale = 1 })
    else
        tween(PanelScale, 0.14, { Scale = 0.85 })
        task.delay(0.14, function()
            if not shown then Panel.Visible = false end
        end)
    end
end

local CloseBtn = Instance.new("TextButton")
CloseBtn.Size = UDim2.fromOffset(24, 24)
CloseBtn.Position = UDim2.new(1, -36, 0.5, -12)
CloseBtn.BackgroundColor3 = C.ACCENT
CloseBtn.Text = "X"
CloseBtn.TextColor3 = C.TEXT
CloseBtn.Font = Enum.Font.GothamBold
CloseBtn.TextSize = 12
CloseBtn.BorderSizePixel = 0
CloseBtn.AutoButtonColor = false
CloseBtn.Parent = Header
corner(CloseBtn, 12)
hover(CloseBtn, "BackgroundTransparency", 0, 0.3)

-- Confirm-close modal
local ConfirmModal = Instance.new("Frame")
ConfirmModal.Name = "ConfirmClose"
ConfirmModal.Size = UDim2.new(1, 0, 1, 0)
ConfirmModal.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
ConfirmModal.BackgroundTransparency = 0.45
ConfirmModal.BorderSizePixel = 0
ConfirmModal.Visible = false
ConfirmModal.Active = true
ConfirmModal.ZIndex = 20
ConfirmModal.Parent = ScreenGui

local ConfirmBox = Instance.new("Frame")
ConfirmBox.Size = UDim2.fromOffset(220, 110)
ConfirmBox.AnchorPoint = Vector2.new(0.5, 0.5)
ConfirmBox.Position = UDim2.new(0.5, 0, 0.5, 0)
ConfirmBox.BackgroundColor3 = C.PANEL
ConfirmBox.BorderSizePixel = 0
ConfirmBox.Active = true
ConfirmBox.ZIndex = 21
ConfirmBox.Parent = ConfirmModal
corner(ConfirmBox, 10)
stroke(ConfirmBox, C.LINE, 1, 0)

local ConfirmText = Instance.new("TextLabel")
ConfirmText.Size = UDim2.new(1, -20, 0, 40)
ConfirmText.Position = UDim2.fromOffset(10, 14)
ConfirmText.BackgroundTransparency = 1
ConfirmText.Text = "Are you sure you want to close?"
ConfirmText.TextColor3 = C.TEXT
ConfirmText.Font = Enum.Font.GothamMedium
ConfirmText.TextSize = 13
ConfirmText.TextWrapped = true
ConfirmText.TextXAlignment = Enum.TextXAlignment.Center
ConfirmText.TextYAlignment = Enum.TextYAlignment.Center
ConfirmText.ZIndex = 22
ConfirmText.Parent = ConfirmBox

local function mkConfirmBtn(text, xPos, color)
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.fromOffset(90, 30)
    btn.Position = UDim2.fromOffset(xPos, 68)
    btn.BackgroundColor3 = color
    btn.Text = text
    btn.TextColor3 = C.TEXT
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 12
    btn.BorderSizePixel = 0
    btn.AutoButtonColor = false
    btn.ZIndex = 22
    btn.Parent = ConfirmBox
    corner(btn, 6)
    hover(btn, "BackgroundTransparency", 0, 0.25)
    return btn
end
local YesBtn = mkConfirmBtn("Yes", 14, C.ACCENT)
local NoBtn  = mkConfirmBtn("No", 116, C.PANEL2)

local function actuallyClose()
    if S.Closing then return end
    S.Closing = true
    S.Target = nil
    shared.MVSDAimV2 = nil
    setShown(false)
    task.delay(0.16, cleanup)
end

CloseBtn.Activated:Connect(function()
    if S.Closing then return end
    ConfirmModal.Visible = true
end)
NoBtn.Activated:Connect(function()
    ConfirmModal.Visible = false
end)
YesBtn.Activated:Connect(function()
    ConfirmModal.Visible = false
    actuallyClose()
end)
track(ScreenGui.AncestryChanged:Connect(function()
    if not ScreenGui:IsDescendantOf(game) then cleanup() end
end))

local PANEL_W = 264
local PANEL_H = math.clamp(Camera.ViewportSize.Y - 100, 220, 542)
Panel.Size = UDim2.fromOffset(PANEL_W, PANEL_H)

local Body = Instance.new("ScrollingFrame")
Body.BorderSizePixel = 0
Body.ScrollBarThickness = 3
Body.CanvasSize = UDim2.new()
Body.AutomaticCanvasSize = Enum.AutomaticSize.Y
Body.Position = UDim2.fromOffset(0, 82)
Body.Size = UDim2.new(1, 0, 1, -132)
Body.ScrollBarImageColor3 = C.LINE
Body.BackgroundTransparency = 1
Body.Parent = Panel

local Layout = Instance.new("UIListLayout")
Layout.Padding = UDim.new(0, 4)
Layout.SortOrder = Enum.SortOrder.LayoutOrder
Layout.Parent = Body

local Pad = Instance.new("UIPadding")
Pad.PaddingTop = UDim.new(0, 2)
Pad.PaddingLeft = UDim.new(0, 12)
Pad.PaddingRight = UDim.new(0, 12)
Pad.PaddingBottom = UDim.new(0, 4)
Pad.Parent = Body

local Refreshers = {}

local TabBar = Instance.new("Frame")
TabBar.Size = UDim2.new(1, -24, 0, 30)
TabBar.Position = UDim2.fromOffset(12, 46)
TabBar.BackgroundColor3 = C.PANEL
TabBar.BorderSizePixel = 0
TabBar.Parent = Panel
corner(TabBar, 8)

local TabPill = Instance.new("Frame")
TabPill.Size = UDim2.new(0.5, -4, 1, -6)
TabPill.Position = UDim2.new(0, 3, 0, 3)
TabPill.BackgroundColor3 = C.ACCENT
TabPill.BorderSizePixel = 0
TabPill.Parent = TabBar
corner(TabPill, 6)

local Tabs = {}
local currentTab

local activeTab
local function selectTab(name)
    if name == activeTab then return end
    activeTab = name
    for tabName, tab in pairs(Tabs) do
        local on = tabName == name
        tween(tab.button, 0.2, { TextColor3 = on and C.TEXT or C.MUTED })
        for _, row in ipairs(tab.rows) do row.Visible = on end
    end
    local index = Tabs[name].index
    tween(TabPill, 0.22, { Position = UDim2.new(0.5 * (index - 1), index == 1 and 3 or 1, 0, 3) })
    Body.CanvasPosition = Vector2.zero
    Body.Position = UDim2.fromOffset(index == 1 and -28 or 28, 82)
    tween(Body, 0.22, { Position = UDim2.fromOffset(0, 82) })
end

local function makeTab(name, index)
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0.5, -4, 1, -6)
    btn.Position = UDim2.new(0.5 * (index - 1), index == 1 and 3 or 1, 0, 3)
    btn.BackgroundTransparency = 1
    btn.TextColor3 = C.MUTED
    btn.ZIndex = 2
    btn.BorderSizePixel = 0
    btn.AutoButtonColor = false
    btn.Font = Enum.Font.GothamMedium
    btn.TextSize = 12
    btn.Text = name
    btn.Parent = TabBar
    btn.Activated:Connect(function() selectTab(name) end)
    Tabs[name] = { button = btn, rows = {}, index = index }
end
makeTab("Aim", 1)
makeTab("ESP", 2)

local function addRow(height)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, height)
    row.BackgroundColor3 = C.PANEL
    row.BorderSizePixel = 0
    row.LayoutOrder = #Body:GetChildren()
    row.Parent = Body
    corner(row, 8)
    hover(row, "BackgroundColor3", C.PANEL, C.PANEL2:Lerp(C.PANEL, 0.5))
    table.insert(Tabs[currentTab].rows, row)
    return row
end

local function makeToggle(name, get, set)
    local row = addRow(32)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -68, 1, 0)
    lbl.Position = UDim2.fromOffset(12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = name
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.fromOffset(36, 18)
    btn.Position = UDim2.new(1, -48, 0.5, -9)
    btn.BackgroundColor3 = C.OFF
    btn.Text = ""
    btn.BorderSizePixel = 0
    btn.AutoButtonColor = false
    btn.Parent = row
    corner(btn, 9)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.fromOffset(14, 14)
    knob.Position = UDim2.fromOffset(2, 2)
    knob.BackgroundColor3 = C.KNOB
    knob.BorderSizePixel = 0
    knob.Parent = btn
    corner(knob, 7)

    local function refresh()
        local on = get()
        tween(btn, 0.1, { BackgroundColor3 = on and C.ACCENT or C.OFF })
        tween(knob, 0.1, {
            Position = on and UDim2.fromOffset(20, 2) or UDim2.fromOffset(2, 2),
            BackgroundColor3 = C.KNOB,
        })
    end
    refresh()
    Refreshers[#Refreshers + 1] = refresh

    btn.Activated:Connect(function()
        set(not get())
        saveConfig()
        refresh()
    end)
end

local function makeCycle(name, levels, getIdx, setIdx, fmt)
    local row = addRow(32)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -140, 1, 0)
    lbl.Position = UDim2.fromOffset(12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = name
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local valBtn = Instance.new("TextButton")
    valBtn.Size = UDim2.fromOffset(104, 22)
    valBtn.Position = UDim2.new(1, -116, 0.5, -11)
    valBtn.BackgroundColor3 = C.PANEL2
    valBtn.Text = ""
    valBtn.TextColor3 = C.ACCENT
    valBtn.Font = Enum.Font.GothamBold
    valBtn.TextSize = 11
    valBtn.TextWrapped = false
    valBtn.TextTruncate = Enum.TextTruncate.AtEnd
    valBtn.ClipsDescendants = true
    valBtn.BorderSizePixel = 0
    valBtn.AutoButtonColor = false
    valBtn.Parent = row
    corner(valBtn, 6)
    hover(valBtn, "BackgroundColor3", C.PANEL2, C.LINE)

    local valPad = Instance.new("UIPadding")
    valPad.PaddingLeft = UDim.new(0, 6)
    valPad.PaddingRight = UDim.new(0, 6)
    valPad.Parent = valBtn

    local function refresh()
        local v = levels[getIdx()]
        if v == nil then v = levels[1] end
        valBtn.Text = fmt and fmt(v) or tostring(v)
    end
    refresh()

    valBtn.Activated:Connect(function()
        local n = #levels
        if n == 0 then return end
        local cur = getIdx() or 1
        cur = math.clamp(math.floor(cur), 1, n)
        local nxt = (cur % n) + 1
        setIdx(nxt)
        saveConfig()
        refresh()
        valBtn.TextTransparency = 1
        tween(valBtn, 0.18, { TextTransparency = 0 })
    end)
end

local function addSection(text)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, 0, 0, 20)
    lbl.BackgroundTransparency = 1
    lbl.Text = text
    lbl.TextColor3 = C.ACCENT
    lbl.Font = Enum.Font.GothamBold
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.TextYAlignment = Enum.TextYAlignment.Bottom
    lbl.LayoutOrder = #Body:GetChildren()
    lbl.Parent = Body
    local inset = Instance.new("UIPadding")
    inset.PaddingLeft = UDim.new(0, 12)
    inset.Parent = lbl
    table.insert(Tabs[currentTab].rows, lbl)
end

local function makeSlider(name, key, lo, hi, step, unit)
    local row = addRow(48)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -104, 0, 20)
    lbl.Position = UDim2.fromOffset(12, 2)
    lbl.BackgroundTransparency = 1
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row
    lbl.Text = name

    local value = Instance.new("TextLabel")
    value.AnchorPoint = Vector2.new(1, 0)
    value.Position = UDim2.new(1, -12, 0, 2)
    value.Size = UDim2.fromOffset(72, 20)
    value.BackgroundTransparency = 1
    value.TextColor3 = C.ACCENT
    value.Font = Enum.Font.GothamBold
    value.TextSize = 12
    value.TextXAlignment = Enum.TextXAlignment.Right
    value.Parent = row

    local hitbox = Instance.new("TextButton")
    hitbox.Size = UDim2.new(1, -24, 0, 20)
    hitbox.Position = UDim2.fromOffset(12, 22)
    hitbox.BackgroundTransparency = 1
    hitbox.Text = ""
    hitbox.AutoButtonColor = false
    hitbox.Parent = row

    local bar = Instance.new("Frame")
    bar.Size = UDim2.new(1, 0, 0, 4)
    bar.Position = UDim2.new(0, 0, 0.5, -2)
    bar.BackgroundColor3 = C.OFF
    bar.BorderSizePixel = 0
    bar.Parent = hitbox
    corner(bar, 2)

    local fill = Instance.new("Frame")
    fill.BackgroundColor3 = C.ACCENT
    fill.BorderSizePixel = 0
    fill.Parent = bar
    corner(fill, 2)

    local knob = Instance.new("Frame")
    knob.AnchorPoint = Vector2.new(0.5, 0.5)
    knob.Size = UDim2.fromOffset(12, 12)
    knob.BackgroundColor3 = C.KNOB
    knob.BorderSizePixel = 0
    knob.Parent = bar
    corner(knob, 9)

    local function refresh()
        local frac = (CFG[key] - lo) / (hi - lo)
        fill.Size = UDim2.fromScale(frac, 1)
        knob.Position = UDim2.fromScale(frac, 0.5)
        value.Text = string.format("%d %s", CFG[key], unit)
    end
    refresh()

    local drag
    local function setFromX(x)
        local width = bar.AbsoluteSize.X
        if width <= 0 then return end
        local frac = math.clamp((x - bar.AbsolutePosition.X) / width, 0, 1)
        CFG[key] = math.clamp(lo + math.floor(frac * (hi - lo) / step + 0.5) * step, lo, hi)
        refresh()
    end
    local function finish()
        if not drag then return end
        drag = nil
        Body.ScrollingEnabled = true
        tween(knob, 0.15, { Size = UDim2.fromOffset(12, 12) })
        saveConfig()
    end

    track(hitbox.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            drag = input
            Body.ScrollingEnabled = false
            tween(knob, 0.1, { Size = UDim2.fromOffset(17, 17) })
            setFromX(input.Position.X)
        end
    end))
    track(UserInputService.InputChanged:Connect(function(input)
        if not drag then return end
        if input == drag or (drag.UserInputType == Enum.UserInputType.MouseButton1
            and input.UserInputType == Enum.UserInputType.MouseMovement) then
            setFromX(input.Position.X)
        end
    end))
    track(UserInputService.InputEnded:Connect(function(input)
        if drag and (input == drag or (drag.UserInputType == Enum.UserInputType.MouseButton1
            and input.UserInputType == Enum.UserInputType.MouseButton1)) then
            finish()
        end
    end))
    track(UserInputService.WindowFocusReleased:Connect(finish))
end

-- build UI
currentTab = "Aim"
addSection("Aimbot")
makeToggle("Aimbot", function() return CFG.Enabled end, function(v) CFG.Enabled = v end)
makeToggle("Silent aim on tap", function() return CFG.SilentAim end, function(v) CFG.SilentAim = v end)
makeToggle("Auto fire", function() return CFG.AutoFire end, function(v) CFG.AutoFire = v end)
addSection("Targeting")
makeSlider("Field of view", "FOV", 50, 1000, 10, "px")
makeCycle("Target part", S.PART_LEVELS,
    function() return S.PART_IDX end,
    function(i) S.PART_IDX = i; CFG.Part = S.PART_LEVELS[i] end)
makeCycle("Priority", S.PRIORITY_LEVELS,
    function() return S.PRIORITY_IDX end,
    function(i) S.PRIORITY_IDX = i; CFG.TargetPriority = S.PRIORITY_LEVELS[i] end)
makeToggle("Show FOV ring", function() return CFG.ShowFOV end, function(v) CFG.ShowFOV = v end)
makeToggle("Wall check", function() return CFG.WallCheck end, function(v) CFG.WallCheck = v end)
makeToggle("Skip teammates", function() return CFG.TeamCheck end, function(v) CFG.TeamCheck = v end)
addSection("Firing")
makeCycle("Fire delay", S.DELAY_LEVELS,
    function() return S.DELAY_IDX end,
    function(i)
        i = math.clamp(math.floor(i), 1, #S.DELAY_LEVELS)
        S.DELAY_IDX = i
        CFG.FireDelay = S.DELAY_LEVELS[i]
        notify(string.format("fire delay %.2fs", CFG.FireDelay), "ok")
    end,
    function(v) return string.format("%.2fs", v) end)
makeToggle("Activate tool", function() return CFG.ActivateTool end, function(v) CFG.ActivateTool = v end)

addSection("Automation")
makeToggle("Auto queue", function() return CFG.AutoQueue end,
    function(v)
        if not v and CFG.AutoQueue then
            if LeaveQueue then pcall(function() LeaveQueue:FireServer() end) end
            S.QueueState = "off"
            S.NextQueueAllowed = 0
            notify("queue cancelled", "warn")
        end
        CFG.AutoQueue = v
    end)
makeCycle("Gamemode", GAMEMODE_SLOTS,
    function() return CFG.GamemodeSlot or 2 end,
    function(i)
        CFG.GamemodeSlot = i
        local label = GAMEMODE_SLOTS[i]
        local key = GAMEMODE_KEYS[i] or ""
        if key == "" then
            notify("gamemode " .. label .. " (no key)", "warn")
        else
            notify("gamemode " .. label, "ok")
        end
    end)
makeToggle("Auto equip gun", function() return CFG.AutoEquip end,
    function(v) CFG.AutoEquip = v end)

local PreferredGunBtn
do
    local row = addRow(32)
    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -140, 1, 0)
    lbl.Position = UDim2.fromOffset(12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = "Preferred gun"
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local btn = Instance.new("TextButton")
    btn.Size = UDim2.fromOffset(104, 22)
    btn.Position = UDim2.new(1, -116, 0.5, -11)
    btn.BackgroundColor3 = C.PANEL2
    btn.TextColor3 = C.ACCENT
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 11
    btn.TextWrapped = false
    btn.TextTruncate = Enum.TextTruncate.AtEnd
    btn.ClipsDescendants = true
    btn.BorderSizePixel = 0
    btn.AutoButtonColor = false
    btn.Parent = row
    corner(btn, 6)
    hover(btn, "BackgroundColor3", C.PANEL2, C.LINE)
    PreferredGunBtn = btn

    local btnPad = Instance.new("UIPadding")
    btnPad.PaddingLeft = UDim.new(0, 6)
    btnPad.PaddingRight = UDim.new(0, 6)
    btnPad.Parent = btn

    local function refresh()
        local label = CFG.AutoEquipGunName
        if label == "" then label = CFG.GunToolName end
        if label == "" then label = "auto" end
        btn.Text = label
    end
    refresh()

    btn.Activated:Connect(function()
        local list = {""}
        local bp = LP:FindFirstChild("Backpack")
        if bp then
            for _, item in ipairs(bp:GetChildren()) do
                if item:IsA("Tool") then list[#list + 1] = item.Name end
            end
        end
        if CFG.GunToolName ~= "" then
            local found = false
            for _, n in ipairs(list) do if n == CFG.GunToolName then found = true break end end
            if not found then list[#list + 1] = CFG.GunToolName end
        end
        if S.LearnedTool and S.LearnedTool ~= "" then
            local found = false
            for _, n in ipairs(list) do if n == S.LearnedTool then found = true break end end
            if not found then list[#list + 1] = S.LearnedTool end
        end
        local idx = 1
        for i, n in ipairs(list) do if n == CFG.AutoEquipGunName then idx = i break end end
        idx = (idx % #list) + 1
        CFG.AutoEquipGunName = list[idx]
        saveConfig()
        refresh()
    end)
end

currentTab = "ESP"
addSection("Players")
makeToggle("Show players", function() return CFG.ESP end, function(v) CFG.ESP = v end)
makeToggle("Skeleton", function() return CFG.Skeleton end, function(v) CFG.Skeleton = v end)
makeToggle("Tracers", function() return CFG.ESPTracers end, function(v) CFG.ESPTracers = v end)
addSection("Range")
makeSlider("Radius", "ESPRange", 50, 1000, 10, "studs")

selectTab("Aim")

local StatusBox = Instance.new("TextLabel")
StatusBox.Size = UDim2.new(1, -24, 0, 22)
StatusBox.Position = UDim2.new(0, 12, 1, -46)
StatusBox.TextTruncate = Enum.TextTruncate.AtEnd
StatusBox.BackgroundColor3 = C.PANEL
StatusBox.BorderSizePixel = 0
StatusBox.Font = Enum.Font.GothamMedium
StatusBox.TextSize = 11
StatusBox.TextColor3 = C.MUTED
StatusBox.TextXAlignment = Enum.TextXAlignment.Left
StatusBox.Text = "Aimbot off"
StatusBox.Parent = Panel
corner(StatusBox, 8)

local Info = Instance.new("TextLabel")
Info.Size = UDim2.new(1, -24, 0, 16)
Info.Position = UDim2.new(0, 12, 1, -20)
Info.BackgroundTransparency = 1
Info.Font = Enum.Font.Gotham
Info.TextSize = 10
Info.TextColor3 = C.MUTED
Info.TextXAlignment = Enum.TextXAlignment.Left
Info.Text = "RShift aim, End ESP, RCtrl hide"
Info.Parent = Panel

-- status updater
track(RunService.Heartbeat:Connect(function()
    if not StatusBox or not StatusBox.Parent then return end
    local parts = {}
    if CFG.Enabled then
        if S.Target then
            if CFG.AutoFire and S.Fail then
                parts[#parts + 1] = "aim:blocked(" .. S.Fail .. ")"
            else
                parts[#parts + 1] = "aim:locked(" .. S.Target.player.Name .. ")"
            end
        else
            parts[#parts + 1] = "aim:scan"
        end
    else
        parts[#parts + 1] = "aim:off"
    end
    if CFG.AutoQueue then
        local slot = CFG.GamemodeSlot or 2
        local label = slotLabel(slot)
        local key = GAMEMODE_KEYS[slot] or ""
        if key == "" then
            parts[#parts + 1] = "q:" .. label .. "(no-key)"
        else
            parts[#parts + 1] = "q:" .. label .. ":" .. S.QueueState
        end
    end
    if CFG.AutoEquip then parts[#parts + 1] = "eq:" .. S.EquipState end
    StatusBox.Text = table.concat(parts, " ")

    if CFG.Enabled and S.Target and not S.Fail then
        StatusBox.TextColor3 = C.GREEN
    elseif CFG.Enabled then
        StatusBox.TextColor3 = C.ACCENT
    else
        StatusBox.TextColor3 = C.MUTED
    end

    if PreferredGunBtn and PreferredGunBtn.Parent then
        local label = CFG.AutoEquipGunName
        if label == "" then label = CFG.GunToolName end
        if label == "" then label = "auto" end
        if PreferredGunBtn.Text ~= label then PreferredGunBtn.Text = label end
    end
end))

-- dragging
local function makeDraggable(handle, target)
    local drag, startPos, startAbs
    track(handle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            drag, startPos, startAbs = input, input.Position, target.Position
        end
    end))
    track(UserInputService.InputChanged:Connect(function(input)
        if not drag then return end
        if input == drag or (drag.UserInputType == Enum.UserInputType.MouseButton1
            and input.UserInputType == Enum.UserInputType.MouseMovement) then
            local d = input.Position - startPos
            local view = Camera.ViewportSize
            target.Position = UDim2.fromOffset(
                math.clamp(startAbs.X.Offset + d.X, 0, math.max(0, view.X - target.Size.X.Offset)),
                math.clamp(startAbs.Y.Offset + d.Y, 0, math.max(0, view.Y - 44)))
        end
    end))
    track(UserInputService.InputEnded:Connect(function(input)
        if drag and (input == drag or (drag.UserInputType == Enum.UserInputType.MouseButton1
            and input.UserInputType == Enum.UserInputType.MouseButton1)) then
            drag = nil
        end
    end))
    track(UserInputService.WindowFocusReleased:Connect(function() drag = nil end))
end
makeDraggable(Header, Panel)

-- minimize
local minimized = false
local function setContent(v)
    for _, item in ipairs({Body, TabBar, StatusBox, Info}) do item.Visible = v end
end
MinBtn.Activated:Connect(function()
    minimized = not minimized
    MinBtn.Text = minimized and "+" or "-"
    if minimized then setContent(false) end
    tween(Panel, 0.2, { Size = UDim2.fromOffset(PANEL_W, minimized and 44 or PANEL_H) })
    if not minimized then
        task.delay(0.2, function()
            if not minimized then setContent(true) end
        end)
    end
end)

-- keybinds
track(UserInputService.InputBegan:Connect(function(input, gp)
    if gp or S.Closing then return end
    if input.KeyCode == CFG.ToggleKey or input.KeyCode == CFG.ESPKey then
        local key = input.KeyCode == CFG.ESPKey and "ESP" or "Enabled"
        CFG[key] = not CFG[key]
        saveConfig()
        for _, refresh in ipairs(Refreshers) do refresh() end
        toast((key == "ESP" and "ESP " or "Aimbot ") .. (CFG[key] and "on" or "off"), CFG[key])
    elseif input.KeyCode == CFG.UIKey then
        setShown(not shown)
    end
end))

-- touch buttons
if UserInputService.TouchEnabled then
    local function touchButton(text, order, action)
        local btn = Instance.new("TextButton")
        btn.Size = UDim2.fromOffset(50, 50)
        btn.Position = UDim2.new(1, -60, 0, 60 + (order - 1) * 58)
        btn.BackgroundColor3 = C.PANEL2
        btn.Text = text
        btn.TextColor3 = C.TEXT
        btn.Font = Enum.Font.GothamBold
        btn.TextSize = 18
        btn.Parent = ScreenGui
        corner(btn, 25)
        stroke(btn, C.ACCENT, 2, 0.3)
        btn.Activated:Connect(function()
            if not S.Closing then action() end
        end)
    end
    local function flip(key, label)
        CFG[key] = not CFG[key]
        saveConfig()
        for _, refresh in ipairs(Refreshers) do refresh() end
        toast(label .. (CFG[key] and " on" or " off"), CFG[key])
    end
    touchButton("M", 1, function() setShown(not shown) end)
    touchButton("A", 2, function() flip("Enabled", "Aimbot") end)
    touchButton("E", 3, function() flip("ESP", "ESP") end)
end

setShown(true)
