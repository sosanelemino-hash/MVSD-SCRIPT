--[[
    MVSD AIMBOT  v4.9
    Aimbot + wallcheck for ShootGun remote (Murderers vs Sheriffs Duels)

    Signature per Cobalt capture:
        ShootGun:FireServer(origin, lookPoint, hitPart, hitPos)
    Where:
        origin    = CharacterRayOrigin(character) -> head position
        lookPoint = mouse.Hit.Position + 50 * mouse.UnitRay.Direction
        hitPart   = raycast hit instance
        hitPos    = raycast hit position

    This script mimics that call but aims at the nearest visible enemy
    inside the FOV circle. Optional wallcheck (raycast from head -> target)
    and team-check. Config saved to mvsd_aim_config.json.

    Keybinds:
        RShift = toggle aimbot on/off
        RCtrl  = show/hide UI panel
        End    = toggle ESP
]]

-- claimed before anything can yield: the newest execution wins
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

-- a newer execution started while this one was waiting
if shared.MVSDPending ~= RUN then return end

-- the previous run is removed only now, after this one passed its checks
if shared.MVSDCleanup then
    local ok, err = pcall(shared.MVSDCleanup)
    if not ok then warn("[MVSD] previous cleanup: " .. tostring(err)) end
end
shared.MVSDRun = RUN
-- read by the hook, so a re-run can point it at a new remote instance
shared.MVSDRemote = ShootGun
-- a GUI whose cleanup was lost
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
    FireDelay = 1.5,
    ButtonsX = -1, -- touch buttons; -1 = right edge
    ButtonsY = 60,
    AutoPlay = false,
    Full360 = false, -- target in every direction, ignoring the FOV circle
    QueueMode = "2v2",
    ConfigVersion = 0,
    AutoEquip = true,
    WallCheck = true,
    TeamCheck = true,
    AutoFire = true,
    -- off: Activate() can make the game's own gun script fire at the mouse
    -- as well, spending the shot before ours
    ActivateTool = false,
    -- aim the game's own shot (your tap or click) at the target
    SilentAim = true,
    Part = "Head",
    -- exact name of the gun Tool; "" = any equipped Tool (name not known yet)
    GunToolName = "",
    ESP = false,
    ESPKey = Enum.KeyCode.End,
    ESPTracers = false,
    ESPRange = 1000, -- studs, 50..1000
    Skeleton = false,
    TargetPriority = "Fov",
    ShowFOV = true,
    ESPNames = true,
    ESPHealth = true,
    ESPVisibleOnly = false,
    PanelX = 20,
    PanelY = 80,
    AimRange = 500, -- studs; players further away are never targeted
    LeadMs = 0, -- aim ahead of moving players; uncalibrated, 0 = off
    PassInvisible = false, -- shoot through invisible solid barriers
    PassNonSolid = false, -- shoot through visible parts without collision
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

local DEFAULTS = table.clone(CFG)
loadConfig()

-- a hand-edited or stale config file must not feed bad values to the loop
local function clampNumber(v, lo, hi, default)
    if v ~= v then return default end
    return math.clamp(v, lo, hi)
end
CFG.FOV = math.floor(clampNumber(CFG.FOV, 50, 1000, 200))
CFG.FireDelay = clampNumber(CFG.FireDelay, 0.05, 5, 1.5)
-- a config saved by an older version still holds the old delay; replace it once
if CFG.ConfigVersion < 2 then
    CFG.FireDelay, CFG.ConfigVersion = 1.5, 2
    saveConfig()
end
DEFAULTS.ConfigVersion = 2
CFG.AimRange = math.floor(clampNumber(CFG.AimRange, 50, 1000, 500))
CFG.LeadMs = math.floor(clampNumber(CFG.LeadMs, 0, 300, 0))
if CFG.Part ~= "Head" and CFG.Part ~= "HRP" and CFG.Part ~= "Random" then
    CFG.Part = "Head"
end

-- ============================================================
-- STATE
-- ============================================================
local S = {
    LastFire = 0,
    Target = nil,
    DELAY_LEVELS = {0.05, 0.1, 0.15, 0.2, 0.3, 0.5, 1, 1.5, 2, 2.5, 3, 4, 5},
    PRIORITY_LEVELS = {"Fov", "Distance", "Health"},
    QUEUE_LEVELS = {"1v1", "2v2", "3v3", "4v4"},
    DELAY_IDX = 3,
    PART_LEVELS = {"Head", "HRP", "Random"},
    PART_IDX = 1,
}

local function findIdx(list, val)
    for i, v in ipairs(list) do
        if v == val then return i end
    end
    return 1
end

-- 0 meant "no limit" in v1.5
if CFG.ESPRange == 0 then CFG.ESPRange = 1000 end
CFG.ESPRange = math.floor(clampNumber(CFG.ESPRange, 50, 1000, 1000))

S.DELAY_IDX = findIdx(S.DELAY_LEVELS, CFG.FireDelay)
S.PART_IDX = findIdx(S.PART_LEVELS, CFG.Part)
S.QUEUE_IDX = findIdx(S.QUEUE_LEVELS, CFG.QueueMode)
CFG.QueueMode = S.QUEUE_LEVELS[S.QUEUE_IDX]
S.PRIORITY_IDX = findIdx(S.PRIORITY_LEVELS, CFG.TargetPriority)
CFG.TargetPriority = S.PRIORITY_LEVELS[S.PRIORITY_IDX]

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
    GREEN = Color3.fromRGB(70, 220, 130), -- visible / locked
    RED = Color3.fromRGB(230, 36, 52), -- blocked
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
local function cleanup()
    for _, c in ipairs(Connections) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(Connections)
    if ScreenGui then ScreenGui:Destroy() end
    -- a late call from an old run must not unhook the current one
    if shared.MVSDRun == RUN then
        shared.MVSDRun = nil
        shared.MVSDAimV2 = nil
        shared.MVSDCleanup = nil
    end
end
shared.MVSDCleanup = cleanup

local lastWarn = {}
-- a failing frame must not flood the console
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
ScreenGui.IgnoreGuiInset = true -- same coordinate space as WorldToViewportPoint
ScreenGui.Parent = CoreGui

-- FOV circle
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

-- Target dot indicator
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

-- "Random" keeps one body part per character until the next shot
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
    local lt = LP.Team
    local pt = p.Team
    return lt ~= nil and pt ~= nil and lt == pt
end

-- ============================================================
-- WALLCHECK
-- ============================================================
-- the game's capture uses the head as the ray origin
local function shotOrigin(myChar)
    local head = myChar:FindFirstChild("Head")
    return head and head.Position or Camera.CFrame.Position
end

local BODY_PARTS = {"Head", "UpperTorso", "Torso", "LowerTorso", "LeftUpperArm", "RightUpperArm",
    "Left Arm", "Right Arm", "LeftLowerLeg", "RightLowerLeg", "Left Leg", "Right Leg"}
-- fractions of the part size, tried only when no part center is clear
local OFFSETS = {Vector3.new(0, 0.3, 0), Vector3.new(0.3, 0, 0), Vector3.new(-0.3, 0, 0)}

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
        -- anything visible or solid counts as a wall unless a pass option says otherwise
        local invisible, solid = inst.Transparency >= 0.95, inst.CanCollide
        if inst:IsDescendantOf(char) or (invisible and not solid)
            or (invisible and CFG.PassInvisible) or (not solid and CFG.PassNonSolid) then
            ex[#ex + 1] = inst
        else
            S.Blocker = inst.Name
            return nil
        end
    end
    return nil
end

-- returns the part and point a shot from origin would hit, or nil
local function solveShot(origin, part, char, forceCheck)
    if not (CFG.WallCheck or forceCheck) then return part, part.Position end
    local ex = {}
    for _, p in ipairs(Players:GetPlayers()) do
        if p.Character and p.Character ~= char then ex[#ex + 1] = p.Character end
    end
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.IgnoreWater = true

    local list = {part} -- preferred part first
    for _, name in ipairs(BODY_PARTS) do
        local other = char:FindFirstChild(name)
        if other and other ~= part then list[#list + 1] = other end
    end
    -- a ray starting inside a wall passes through it, so the path from
    -- the body to the shot origin has to be clear too
    local myChar = LP.Character
    local root = myChar and myChar:FindFirstChild("HumanoidRootPart")
    if root then
        params.FilterDescendantsInstances = { myChar }
        local hit = workspace:Raycast(root.Position, origin - root.Position, params)
        if hit and hit.Instance.CanCollide and hit.Instance.Transparency < 0.95 then
            S.Blocker = hit.Instance.Name
            return nil
        end
    end

    -- every part center first: a fully visible torso beats the edge of a head
    for _, candidate in ipairs(list) do
        local inst, pos = castAt(origin, candidate.Position, char, params, ex)
        if inst then return inst, pos end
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
                if (CFG.Full360 or (onScreen and d2 <= CFG.FOV))
                    and (part.Position - Camera.CFrame.Position).Magnitude <= CFG.AimRange then
                    candidates[#candidates + 1] = {
                        part = part, player = p, char = char,
                        hum = char:FindFirstChildOfClass("Humanoid"),
                        screen = screenVec, onScreen = onScreen, score = d2,
                    }
                end
            end
        end
    end

    -- raycast nearest-first and stop at the first clear shot
    for _, c in ipairs(candidates) do
        if CFG.TargetPriority == "Distance" then
            c.key = (c.part.Position - Camera.CFrame.Position).Magnitude
        elseif CFG.TargetPriority == "Health" then
            c.key = c.hum and c.hum.Health or math.huge
        elseif CFG.Full360 then
            c.key = (c.part.Position - Camera.CFrame.Position).Magnitude
        else
            c.key = c.score
        end
    end
    table.sort(candidates, function(a, b) return a.key < b.key end)
    S.Blocker, S.AimBlocker = nil, nil
    local origin = shotOrigin(myChar)
    for _, c in ipairs(candidates) do
        local hitPart, hitPos = solveShot(origin, c.part, c.char)
        if hitPart then
            c.part, c.pos = hitPart, hitPos
            return c
        end
    end
    S.AimBlocker = S.Blocker
    return nil
end

local function leadPoint(target)
    return target.pos + target.part.AssemblyLinearVelocity * (CFG.LeadMs / 1000)
end

-- ============================================================
-- FIRE
-- ============================================================
local function fire(target)
    local myChar = LP.Character
    if not myChar then return false end
    local tool = myChar:FindFirstChildOfClass("Tool")
    if not tool then S.Fail = "no tool equipped" return false end
    if CFG.GunToolName ~= "" and tool.Name ~= CFG.GunToolName then
        S.Fail = "not the gun (" .. tool.Name .. ")"
        return false
    end
    S.Fail = nil

    local origin = shotOrigin(myChar)
    local aimPos = leadPoint(target)
    local diff = aimPos - origin
    if diff.Magnitude < 1 then return false end
    -- the capture puts lookPoint 50 studs past the hit, along the shot
    local lookPoint = aimPos + diff.Unit * 50

    if CFG.ActivateTool then pcall(function() tool:Activate() end) end
    local ok, err = pcall(function()
        ShootGun:FireServer(origin, lookPoint, target.part, aimPos)
    end)
    if not ok then warn("[MVSD] fire: " .. tostring(err)) end
    randomPick[target.char] = nil
    return ok
end

-- ============================================================
-- SILENT AIM
-- ============================================================
-- called by the hook with the game's own ray origin. No ":" calls in here:
-- they would replace the namecall method the hook is forwarding.
shared.MVSDAimV2 = function(origin)
    -- the game's own shot shows which tool is the gun
    if CFG.GunToolName == "" then S.LearnedTool = S.HeldTool end
    local target = S.Target
    if not (CFG.Enabled and CFG.SilentAim and target and target.part.Parent) then return end
    -- property reads only: the target may have died since the last frame
    if not (target.hum and target.hum.Health > 0) then return end
    if typeof(origin) ~= "Vector3" then return end
    local aimPos = leadPoint(target)
    local diff = aimPos - origin
    if diff.Magnitude < 1 then return end
    S.Redirected = (S.Redirected or 0) + 1
    return aimPos + diff.Unit * 50, target.part, aimPos
end

-- Installed once per session per hook version. Hooks left by v1.2/v1.3 read
-- shared.MVSDAim, which is no longer set, so they only pass calls through.
-- Bump the version and the entry name together if the hook body changes.
local HOOK_VERSION = 3
if shared.MVSDHook ~= HOOK_VERSION and hookmetamethod and getnamecallmethod and checkcaller then
    local old
    local ok, err = pcall(function()
        old = hookmetamethod(game, "__namecall", function(self, ...)
            local aim = shared.MVSDAimV2
            if aim and self == shared.MVSDRemote and getnamecallmethod() == "FireServer" and not checkcaller() then
                local origin = ...
                -- an error here must not swallow the game's own shot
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
-- MAIN LOOP
-- ============================================================
local fovShown = CFG.FOV
local nextRemoteCheck = 0
local function refreshRemote()
    if os.clock() < nextRemoteCheck then return end
    nextRemoteCheck = os.clock() + 0.5
    local folder = ReplicatedStorage:FindFirstChild("Remotes")
    local remote = folder and folder:FindFirstChild("ShootGun")
    if remote and remote:IsA("RemoteEvent") and remote ~= ShootGun then
        ShootGun = remote
        shared.MVSDRemote = remote
        warn("[MVSD] ShootGun was replaced; using the new one")
    end
end

local aimStep = guarded("aim", function(dt)
    refreshRemote()
    local held = LP.Character and LP.Character:FindFirstChildOfClass("Tool")
    -- equip only with a target, empty hands and a learned gun name
    if not held and CFG.Enabled and CFG.AutoEquip and CFG.GunToolName ~= ""
        and S.Target and isAlive(LP.Character) then
        local bag = LP:FindFirstChildOfClass("Backpack")
        local gun = bag and bag:FindFirstChild(CFG.GunToolName)
        if gun then LP.Character:FindFirstChildOfClass("Humanoid"):EquipTool(gun) end
    end
    S.HeldTool = held and held.Name
    if CFG.GunToolName == "" and S.LearnedTool then
        CFG.GunToolName = S.LearnedTool
        saveConfig()
    end
    if not CFG.Enabled or S.Closing then
        FovCircle.Visible = false
        TargetDot.Visible = false
        S.Target = nil
        return
    end

    Camera = workspace.CurrentCamera or Camera
    FovCircle.Visible = CFG.ShowFOV and not CFG.Full360
    local alpha = 1 - math.exp(-18 * dt) -- same speed at any frame rate
    fovShown += (CFG.FOV - fovShown) * alpha
    FovCircle.Size = UDim2.fromOffset(fovShown * 2, fovShown * 2)

    -- when nobody is clear, 360 would raycast every player every frame: pause briefly
    local target
    if not CFG.Full360 or os.clock() >= (S.IdleUntil or 0) then
        target = findTarget()
        if not target then S.IdleUntil = os.clock() + 0.05 end
    end
    S.Target = target

    if target then
        FovStroke.Color = FovStroke.Color:Lerp(C.GREEN, alpha)
        local pulse = 9 + 2 * math.sin(os.clock() * 8)
        TargetDot.Size = UDim2.fromOffset(pulse, pulse)
        TargetDot.Visible = target.onScreen
        TargetDot.Position = UDim2.fromOffset(target.screen.X, target.screen.Y)
        if CFG.AutoFire and (os.clock() - S.LastFire) >= CFG.FireDelay then
            if fire(target) then
                S.LastFire = os.clock()
                S.Shots = (S.Shots or 0) + 1
            end
        end
    else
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

local EspEntries = {} -- [Player] = widgets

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
                    -- rotation is around the center, so position the midpoint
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

-- world bounds of the body parts only, so tools and accessories do not
-- stretch the box; nil if any corner is behind the camera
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
    -- same rule as the aim: spawn-protected players are not targets
    if not (hum and root and head and hum.Health > 0) or char:FindFirstChildOfClass("ForceField") then return end

    local dist = (root.Position - Camera.CFrame.Position).Magnitude
    if dist > CFG.ESPRange then return end

    local x, y, w, h = screenRect(char)
    if not x then return end

    -- raycasts are throttled; 10 per second per player is enough for a color
    local myChar = LP.Character
    if os.clock() >= e.nextVis then
        e.nextVis = os.clock() + 0.2 + math.random() * 0.1 -- spread across frames
        e.visible = myChar ~= nil and solveShot(shotOrigin(myChar), head, char, true) ~= nil
    end
    if CFG.ESPVisibleOnly and not e.visible then return end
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
    e.name.Visible, e.info.Visible = CFG.ESPNames, CFG.ESPNames
    e.bar.Parent.Visible = CFG.ESPHealth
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
            -- hidden first, so anything that fails to draw does not stay frozen
            e.box.Visible = false
            e.tracer.Visible = false
            for _, line in pairs(e.bones) do line.Visible = false end
            -- one broken character must not stop the others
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
Title.Size = UDim2.new(1, -68, 1, 0)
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
-- full unload: loops, keybinds, GUI and silent aim
CloseBtn.Activated:Connect(function()
    if S.Closing then return end
    -- aim and ESP stop now; the GUI goes after the animation
    S.Closing = true
    S.Target = nil
    if CFG.AutoPlay and S.LeaveQueue then task.spawn(pcall, S.LeaveQueue) end
    shared.MVSDAimV2 = nil
    setShown(false)
    task.delay(0.16, cleanup)
end)
-- if something else removes the GUI, unload too instead of running unseen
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
Body.Size = UDim2.new(1, 0, 1, -128)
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

local Tabs = {} -- name -> { button, rows, index }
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
    -- the new page slides in from the side of its tab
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

-- toggle row
local function makeToggle(name, get, set)
    local row = addRow(32)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -50, 1, 0)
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
        for _, each in ipairs(Refreshers) do each() end
    end)
end

-- cycle row
local function makeCycle(name, levels, getIdx, setIdx, fmt)
    local row = addRow(32)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -132, 1, 0)
    lbl.Position = UDim2.fromOffset(12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = name
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    local valBtn = Instance.new("TextButton")
    valBtn.Size = UDim2.fromOffset(96, 22)
    valBtn.Position = UDim2.new(1, -108, 0.5, -11)
    valBtn.BackgroundColor3 = C.PANEL2
    valBtn.Text = ""
    valBtn.TextColor3 = C.ACCENT
    valBtn.Font = Enum.Font.GothamBold
    valBtn.TextSize = 11
    valBtn.BorderSizePixel = 0
    valBtn.AutoButtonColor = false
    valBtn.Parent = row
    corner(valBtn, 6)
    hover(valBtn, "BackgroundColor3", C.PANEL2, C.LINE)

    local function refresh()
        local v = levels[getIdx()]
        valBtn.Text = fmt and fmt(v) or tostring(v)
    end
    refresh()
    Refreshers[#Refreshers + 1] = refresh

    valBtn.Activated:Connect(function()
        setIdx((getIdx() % #levels) + 1)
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

-- slider row; writes CFG[key] while dragging, saves on release
local function makeSlider(name, key, lo, hi, step, unit)
    local row = addRow(48)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -24, 0, 20)
    lbl.Position = UDim2.fromOffset(12, 2)
    lbl.BackgroundTransparency = 1
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.Parent = row

    lbl.Text = name

    local value = Instance.new("TextLabel")
    value.Size = lbl.Size
    value.Position = lbl.Position
    value.BackgroundTransparency = 1
    value.TextColor3 = C.ACCENT
    value.Font = Enum.Font.GothamBold
    value.TextSize = 12
    value.TextXAlignment = Enum.TextXAlignment.Right
    value.Parent = row

    -- taller than the visible bar so it is easy to grab by touch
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
    Refreshers[#Refreshers + 1] = refresh

    local drag -- the InputObject that started the drag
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
        -- a second finger must not move the slider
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
    -- the release is not delivered if the window loses focus mid-drag
    track(UserInputService.WindowFocusReleased:Connect(finish))
end

-- build UI
currentTab = "Aim"
addSection("Aimbot")
makeToggle("Aimbot", function() return CFG.Enabled end, function(v) CFG.Enabled = v end)
makeToggle("Silent aim on tap", function() return CFG.SilentAim end, function(v) CFG.SilentAim = v end)
makeToggle("Auto fire", function() return CFG.AutoFire end, function(v) CFG.AutoFire = v end)
makeToggle("360 auto shot", function() return CFG.Full360 end, function(v)
    CFG.Full360 = v
    -- it is an auto shot, so turning it on also turns on what it needs
    if v then CFG.Enabled, CFG.AutoFire = true, true end
end)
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
makeSlider("Aim range", "AimRange", 50, 1000, 10, "studs")
makeSlider("Lead moving players", "LeadMs", 0, 300, 10, "ms")
addSection("Wall check")
makeToggle("Pass invisible walls", function() return CFG.PassInvisible end, function(v) CFG.PassInvisible = v end)
makeToggle("Pass non-solid parts", function() return CFG.PassNonSolid end, function(v) CFG.PassNonSolid = v end)
addSection("Firing")
makeCycle("Fire delay", S.DELAY_LEVELS,
    function() return S.DELAY_IDX end,
    function(i) S.DELAY_IDX = i; CFG.FireDelay = S.DELAY_LEVELS[i] end,
    function(v) return string.format("%.2fs", v) end)
makeToggle("Activate tool", function() return CFG.ActivateTool end, function(v) CFG.ActivateTool = v end)
makeToggle("Auto equip gun", function() return CFG.AutoEquip end, function(v) CFG.AutoEquip = v end)

currentTab = "ESP"
addSection("Players")
makeToggle("Show players", function() return CFG.ESP end, function(v) CFG.ESP = v end)
makeToggle("Skeleton", function() return CFG.Skeleton end, function(v) CFG.Skeleton = v end)
makeToggle("Tracers", function() return CFG.ESPTracers end, function(v) CFG.ESPTracers = v end)
makeToggle("Names and distance", function() return CFG.ESPNames end, function(v) CFG.ESPNames = v end)
makeToggle("Health bar", function() return CFG.ESPHealth end, function(v) CFG.ESPHealth = v end)
makeToggle("Visible players only", function() return CFG.ESPVisibleOnly end, function(v) CFG.ESPVisibleOnly = v end)
addSection("Range")
makeSlider("Radius", "ESPRange", 50, 1000, 10, "studs")

currentTab = "Aim"
addSection("Matchmaking")
makeToggle("Auto play", function() return CFG.AutoPlay end, function(v)
    CFG.AutoPlay = v
    S.NextQueue = nil
    if v then
        S.Before = { CFG.Enabled, CFG.AutoFire }
        CFG.Enabled, CFG.AutoFire = true, true
    elseif S.Before then
        CFG.Enabled, CFG.AutoFire = S.Before[1], S.Before[2]
        S.Before = nil
    end
end)
makeCycle("Mode", S.QUEUE_LEVELS,
    function() return S.QUEUE_IDX end,
    function(i)
        S.QUEUE_IDX = i
        CFG.QueueMode = S.QUEUE_LEVELS[i]
        S.NextQueue, S.Requeue = nil, true
    end)
local queueLabel = Instance.new("TextLabel")
queueLabel.Size = UDim2.new(1, -24, 1, 0)
queueLabel.Position = UDim2.fromOffset(12, 0)
queueLabel.BackgroundTransparency = 1
queueLabel.Font = Enum.Font.GothamMedium
queueLabel.TextSize = 11
queueLabel.TextColor3 = C.MUTED
queueLabel.TextXAlignment = Enum.TextXAlignment.Left
queueLabel.TextTruncate = Enum.TextTruncate.AtEnd
queueLabel.Text = "Not queueing"
queueLabel.Parent = addRow(28)
addSection("System")
local resetRow = addRow(32)
local resetBtn = Instance.new("TextButton")
resetBtn.Size = UDim2.fromScale(1, 1)
resetBtn.BackgroundTransparency = 1
resetBtn.Text = "Reset settings"
resetBtn.TextColor3 = C.TEXT
resetBtn.Font = Enum.Font.GothamMedium
resetBtn.TextSize = 12
resetBtn.Parent = resetRow
resetBtn.Activated:Connect(function()
    for k, v in pairs(DEFAULTS) do
        if typeof(v) ~= "EnumItem" then CFG[k] = v end
    end
    S.DELAY_IDX = findIdx(S.DELAY_LEVELS, CFG.FireDelay)
    S.PART_IDX = findIdx(S.PART_LEVELS, CFG.Part)
    S.QUEUE_IDX = findIdx(S.QUEUE_LEVELS, CFG.QueueMode)
    S.NextQueue = nil
    S.PRIORITY_IDX = findIdx(S.PRIORITY_LEVELS, CFG.TargetPriority)
    Panel.Position = UDim2.fromOffset(CFG.PanelX, CFG.PanelY)
    saveConfig()
    for _, refresh in ipairs(Refreshers) do refresh() end
end)

selectTab("Aim")

local StatusBox = Instance.new("TextLabel")
StatusBox.Size = UDim2.new(1, -24, 0, 22)
StatusBox.Position = UDim2.new(0, 12, 1, -42)
StatusBox.TextTruncate = Enum.TextTruncate.AtEnd
StatusBox.BackgroundColor3 = C.PANEL
StatusBox.BorderSizePixel = 0
StatusBox.Font = Enum.Font.GothamMedium
StatusBox.TextSize = 11
StatusBox.TextColor3 = C.MUTED
StatusBox.Text = "Aimbot off"
StatusBox.Parent = Panel
corner(StatusBox, 8)

local Info = Instance.new("TextLabel")
Info.Size = UDim2.new(1, -24, 0, 16)
Info.Position = UDim2.new(0, 12, 1, -18)
Info.BackgroundTransparency = 1
Info.Font = Enum.Font.Gotham
Info.TextSize = 9
Info.TextColor3 = C.MUTED
Info.Text = "RShift aim, End ESP, RCtrl hide"
Info.Parent = Panel

-- status updater
track(RunService.Heartbeat:Connect(function()
    if not StatusBox or not StatusBox.Parent then return end
    if not S.Target then S.Fail = nil end
    if CFG.Enabled and CFG.AutoFire and S.Target and S.Fail then
        StatusBox.Text = "Cannot fire: " .. S.Fail
        StatusBox.TextColor3 = C.RED
    elseif CFG.Enabled and S.Target then
        StatusBox.Text = (CFG.Full360 and "360 " or "") .. "Locked: " .. S.Target.player.Name .. " (" .. S.Target.part.Name .. "), sent " .. (S.Shots or 0)
            .. (CFG.AutoFire and string.format(", next %.1fs", math.max(0, CFG.FireDelay - (os.clock() - S.LastFire))) or "")
        StatusBox.TextColor3 = C.GREEN
    elseif CFG.Enabled then
        StatusBox.Text = (CFG.AutoEquip and CFG.GunToolName == "" and "Tap one gun shot to learn it")
            or (S.AimBlocker and ("Blocked by " .. S.AimBlocker)) or "Scanning"
        StatusBox.TextColor3 = C.ACCENT
    else
        StatusBox.Text = "Aimbot off"
        StatusBox.TextColor3 = C.MUTED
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
            CFG.PanelX, CFG.PanelY = target.Position.X.Offset, target.Position.Y.Offset
            saveConfig()
        end
    end))
    track(UserInputService.WindowFocusReleased:Connect(function() drag = nil end))
end
Panel.Position = UDim2.fromOffset(
    math.clamp(CFG.PanelX, 0, math.max(0, Camera.ViewportSize.X - PANEL_W)),
    math.clamp(CFG.PanelY, 0, math.max(0, Camera.ViewportSize.Y - 44)))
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

-- toast for hotkey changes, readable while the panel is hidden
local Toast = Instance.new("TextLabel")
Toast.AnchorPoint = Vector2.new(0.5, 0)
Toast.Position = UDim2.new(0.5, 0, 0, -40)
Toast.Size = UDim2.fromOffset(150, 30)
Toast.BackgroundColor3 = C.BG
Toast.BorderSizePixel = 0
Toast.Font = Enum.Font.GothamBold
Toast.TextSize = 13
Toast.Visible = false
Toast.ZIndex = 10
Toast.Parent = ScreenGui
corner(Toast, 8)
stroke(Toast, C.LINE, 1, 0)
local toastId = 0
local function toast(text, on)
    toastId += 1
    local id = toastId
    Toast.Text = text
    Toast.TextColor3 = on and C.GREEN or C.MUTED
    Toast.Visible = true
    tween(Toast, 0.2, { Position = UDim2.new(0.5, 0, 0, 64) })
    task.delay(1.4, function()
        if id ~= toastId then return end
        tween(Toast, 0.2, { Position = UDim2.new(0.5, 0, 0, -40) })
        task.delay(0.2, function()
            if id == toastId then Toast.Visible = false end
        end)
    end)
end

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

-- on-screen buttons for touch devices: M menu, A aimbot, E ESP.
-- Drag any of them to move the whole column.
if UserInputService.TouchEnabled then
    local SIZE, GAP, DRAG_SLOP = 50, 8, 8
    local buttons = {}
    local x, y = 0, 0

    local function place(nx, ny)
        local view = Camera.ViewportSize
        local height = #buttons * (SIZE + GAP) - GAP
        x = math.clamp(nx, 0, math.max(0, view.X - SIZE))
        y = math.clamp(ny, 0, math.max(0, view.Y - height))
        for i, btn in ipairs(buttons) do
            btn.Position = UDim2.fromOffset(x, y + (i - 1) * (SIZE + GAP))
        end
    end
    local function placeSaved()
        place(CFG.ButtonsX >= 0 and CFG.ButtonsX or Camera.ViewportSize.X - SIZE - 10, CFG.ButtonsY)
    end

    local drag, dragStart, baseX, baseY
    local moved = false -- stays set until the next press, so a drag never counts as a tap

    local function touchButton(text, action, key)
        local btn = Instance.new("TextButton")
        btn.Size = UDim2.fromOffset(SIZE, SIZE)
        btn.BackgroundColor3 = C.PANEL2
        btn.Text = text
        btn.TextColor3 = C.TEXT
        btn.Font = Enum.Font.GothamBold
        btn.TextSize = 18
        btn.AutoButtonColor = false
        btn.Parent = ScreenGui
        corner(btn, SIZE / 2)
        stroke(btn, C.ACCENT, 2, 0.3)
        buttons[#buttons + 1] = btn

        if key then
            Refreshers[#Refreshers + 1] = function()
                tween(btn, 0.12, { BackgroundColor3 = CFG[key] and C.ACCENT or C.PANEL2 })
            end
        end
        track(btn.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.Touch
                or input.UserInputType == Enum.UserInputType.MouseButton1 then
                drag, dragStart, baseX, baseY, moved = input, input.Position, x, y, false
            end
        end))
        btn.Activated:Connect(function()
            if moved or S.Closing then return end
            action()
            for _, refresh in ipairs(Refreshers) do refresh() end
        end)
    end

    local function flip(key, label)
        CFG[key] = not CFG[key]
        saveConfig()
        toast(label .. (CFG[key] and " on" or " off"), CFG[key])
    end
    touchButton("M", function() setShown(not shown) end)
    touchButton("A", function() flip("Enabled", "Aimbot") end, "Enabled")
    touchButton("E", function() flip("ESP", "ESP") end, "ESP")

    track(UserInputService.InputChanged:Connect(function(input)
        if not drag then return end
        if input == drag or (drag.UserInputType == Enum.UserInputType.MouseButton1
            and input.UserInputType == Enum.UserInputType.MouseMovement) then
            local d = input.Position - dragStart
            if d.Magnitude > DRAG_SLOP then moved = true end
            if moved then place(baseX + d.X, baseY + d.Y) end
        end
    end))
    local function finish()
        if not drag then return end
        drag = nil
        if moved then
            CFG.ButtonsX, CFG.ButtonsY = x, y
            saveConfig()
        end
    end
    track(UserInputService.InputEnded:Connect(function(input)
        if drag and (input == drag or (drag.UserInputType == Enum.UserInputType.MouseButton1
            and input.UserInputType == Enum.UserInputType.MouseButton1)) then
            finish()
        end
    end))
    track(UserInputService.WindowFocusReleased:Connect(finish))
    -- rotating the phone must not leave the buttons off screen
    track(Camera:GetPropertyChangedSignal("ViewportSize"):Connect(placeSaved))

    placeSaved()
    Refreshers[#Refreshers + 1] = placeSaved -- "Reset settings" restores the position
    for _, refresh in ipairs(Refreshers) do refresh() end
end

-- ============================================================
-- AUTO QUEUE
-- ============================================================
-- Names of GamemodeEnum entries in the game's QueueGamemodes handler. Only
-- "Duo" was captured as a remote argument; the others are read from the module.
local QUEUE_KEYS = { ["1v1"] = "Solo", ["2v2"] = "Duo", ["3v3"] = "Trio", ["4v4"] = "Squad" }
local refusals, queueBusy = 0, false

local function child(parent, ...)
    for _, name in ipairs({...}) do
        parent = parent and parent:FindFirstChild(name)
    end
    return parent
end

local function tryRequire(module)
    if not module then return nil end
    local ok, value = pcall(require, module)
    return ok and type(value) == "table" and value or nil
end

-- same order as the game's handler: party size, request bindable, remote, error bindable
local function joinQueue(mode)
    local folder = child(ReplicatedStorage, "GlobalMatchmaking")
    local join = child(folder, "Remotes", "JoinQueue")
    if not (join and join:IsA("RemoteFunction")) then return false, "No queue remote here" end

    local key = QUEUE_KEYS[mode]
    local enum = tryRequire(child(folder, "Modules", "GamemodeEnum"))
    local gamemode = enum and enum[key] or key
    local infos = tryRequire(child(folder, "Modules", "GamemodeInfo"))
    local info = infos and infos[gamemode]
    local getMembers = child(ReplicatedStorage, "Party", "Bindables", "GetMembers")
    if info and getMembers then
        local ok, members = pcall(function() return getMembers:Invoke() end)
        local limit = info.MaxPartySize or info.TeamSize
        if ok and type(members) == "table" and limit and #members > limit then
            return false, "Party too big for " .. mode
        end
    end

    local request = child(folder, "Bindables", "OnQueueJoinRequest")
    if request then request:Fire(gamemode) end
    local result = table.pack(pcall(function() return join:InvokeServer(gamemode) end))
    print("[MVSD] JoinQueue", mode, tostring(gamemode), "->", table.unpack(result, 1, result.n))
    if result[1] and result[2] then return true, "Queued for " .. mode end
    local failed = child(folder, "Bindables", "OnQueueJoinError")
    if failed then failed:Fire() end
    return false, (result[1] and "Refused: " or "Error: ") .. mode
end

-- From the game's QueueHudGuiHandler: the Cancel button fires LeaveQueue and
-- then resets its own HUD; OnDequeued runs the same reset.
local function searchingFrame()
    return child(LP:FindFirstChild("PlayerGui"), "QueueHUD", "Frame", "SearchingFrame")
end

local function isSearching()
    local frame = searchingFrame()
    return frame ~= nil and frame.Visible
end

-- the game hides its queue HUD on this condition: a match is being played
local function inMatch()
    return workspace:GetAttribute("IsQueuedMatch") == true
        and not workspace:GetAttribute("IsQueuedMatchFinished")
        and not workspace:GetAttribute("IsQueuedMatchCancelled")
end

local function leaveQueue()
    local leave = child(ReplicatedStorage, "GlobalMatchmaking", "Remotes", "LeaveQueue")
    if not (leave and leave:IsA("RemoteEvent")) then return false, "No leave remote here" end
    local ok, err = pcall(function() leave:FireServer() end)
    if not ok then
        warn("[MVSD] leave: " .. tostring(err))
        return false, "Leave error"
    end
    -- our FireServer does not run the button's HUD reset
    local dequeued = child(ReplicatedStorage, "GlobalMatchmaking", "Remotes", "OnDequeued")
    local reset = dequeued and firesignal and pcall(firesignal, dequeued.OnClientEvent)
    local frame = searchingFrame()
    if not reset and frame then frame.Visible = false end
    return true, "Left the queue"
end
S.LeaveQueue = leaveQueue

local wasOn = false
local function leaveAndReport()
    task.spawn(function()
        local ran, sent, text = pcall(leaveQueue)
        if shared.MVSDRun ~= RUN then return end
        queueLabel.Text = ran and text or "Leave error"
        toast(queueLabel.Text, ran and sent)
    end)
end

track(RunService.Heartbeat:Connect(function()
    if not CFG.AutoPlay then
        refusals = 0
        -- switched off by the toggle or by "Reset settings"
        if wasOn then
            wasOn = false
            queueLabel.Text = "Leaving queue"
            leaveAndReport()
        end
        return
    end
    wasOn = true
    if S.Closing then return end
    if queueBusy then queueLabel.Text = "Asking to join " .. CFG.QueueMode return end
    if inMatch() then
        queueLabel.Text = "In a match"
        S.NextQueue, S.Requeue = nil, false
        return
    end
    if isSearching() then
        if S.Requeue then
            S.Requeue = false
            leaveAndReport()
        else
            queueLabel.Text = "Searching for a match"
            S.NextQueue = os.clock() + 5 -- ask again shortly after the search ends
        end
        return
    end
    S.Requeue = false
    -- nil means "just switched on or changed mode": short delay, then ask
    if not S.NextQueue then S.NextQueue, refusals = os.clock() + 2, 0 return end
    local left = S.NextQueue - os.clock()
    if left > 0 then
        queueLabel.Text = string.format("%s, next request in %ds", S.QueueResult or CFG.QueueMode, math.ceil(left))
        return
    end
    queueBusy = true -- InvokeServer yields; never stack calls
    local mode = CFG.QueueMode
    task.spawn(function()
        local ran, accepted, text = pcall(joinQueue, mode)
        queueBusy = false
        if shared.MVSDRun ~= RUN then return end
        if not ran then warn("[MVSD] queue: " .. tostring(accepted)) end
        -- switched off while the request was in flight: undo it
        if not CFG.AutoPlay or S.Closing then
            if ran and accepted then leaveAndReport() end
            return
        end
        local wait = 15 -- the searching check above prevents repeats
        if ran and accepted then
            refusals = 0
        else
            refusals = math.min(refusals + 1, 3)
            wait = 15 * 2 ^ refusals
        end
        S.QueueResult = ran and text or "Queue error"
        if mode == CFG.QueueMode and S.NextQueue then S.NextQueue = os.clock() + wait end
        toast(S.QueueResult, ran and accepted)
    end)
end))

setShown(true)
