--[[
    MVSD AIMBOT  v3.5  (mouse-following FOV)
    Aimbot + wallcheck + silent aim + ESP (box / tracer / skeleton)

    Changelog v3.5:
      - FOV circle now follows the mouse cursor on PC.
      - On mobile (or when ForceMobileButtons is enabled) FOV stays
        centred on the screen, same as before.
      - Single source of truth for the FOV centre: getFovCenter() is
        used both for drawing the circle and for picking a target,
        so the visual circle and the detection radius no longer drift
        apart when the cursor is off-centre.
      - Changelog v3.4, v3.3 kept below for reference.

    Changelog v3.4:
      - Skeleton rewritten:
          * Proper R15 hierarchy (14 bones): Head -> UpperTorso -> each arm
            to hand, LowerTorso -> each leg to foot. Includes forearms,
            hands, shins, feet.
          * Proper R6 hierarchy (5 bones): Head -> Torso -> 4 limbs.
          * SKELETON_LINES bumped 5 -> 16.
          * project() no longer requires onScreen; only Z > 0 with a
            1000px off-screen margin, so lines clip cleanly at edges.
      - Skeleton no longer collapses to an asterisk on R15.
      - Falls back to HumanoidRootPart as lower-torso anchor if LowerTorso
        is missing (custom rigs).

    Changelog v3.3:
      - hitFlash wrapped in pcall + throttled. MVSDAimV2 calls it after
        return values are built.
      - Camera tracked via workspace.CurrentCamera property signal.
      - shared.MVSDRemote refreshed every 0.5s.
      - S.LastFireFail shown in status bar.
      - LP.Character change detection clears stale state.
      - fire() wrapped in pcall.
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

local IS_TOUCH = (UserInputService.TouchEnabled == true)
    or (UserInputService.KeyboardEnabled == false)
local UI_SCALE = IS_TOUCH and 1.3 or 1.0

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
    ForceMobileButtons = false,
    ShowFOV = true,
    Jitter = true,
    MobilePanelX = -1,
    MobilePanelY = -1,
    MobilePanelMinimized = false,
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
    if v ~= v then return default end
    return math.clamp(v, lo, hi)
end
CFG.FOV = math.floor(clampNumber(CFG.FOV, 50, 1000, 200))
CFG.FireDelay = clampNumber(CFG.FireDelay, 0.05, 5, 0.15)
if CFG.Part ~= "Head" and CFG.Part ~= "HRP" and CFG.Part ~= "Random" then
    CFG.Part = "Head"
end
if CFG.TargetPriority ~= "Fov" and CFG.TargetPriority ~= "Distance" and CFG.TargetPriority ~= "Health" then
    CFG.TargetPriority = "Fov"
end
CFG.MobilePanelMinimized = CFG.MobilePanelMinimized == true
if type(CFG.MobilePanelX) ~= "number" then CFG.MobilePanelX = -1 end
if type(CFG.MobilePanelY) ~= "number" then CFG.MobilePanelY = -1 end

if CFG.ForceMobileButtons then
    IS_TOUCH = true
    UI_SCALE = 1.3
end
-- Desktop mice follow the cursor; touch stays centred. ForceMobileButtons
-- flips IS_TOUCH to true, so this stays consistent with the mobile UI.
local FOLLOW_MOUSE = not IS_TOUCH

-- ============================================================
-- STATE
-- ============================================================
local S = {
    LastFire = 0,
    JitterMult = 1.0,
    Target = nil,
    Redirected = 0,
    LastFireFail = nil,
    LastFireFailTime = 0,
    CharacterRef = nil,
    DELAY_LEVELS = {0.05, 0.1, 0.15, 0.2, 0.3, 0.5, 1.0},
    DELAY_IDX = 3,
    PART_LEVELS = {"Head", "HRP", "Random"},
    PART_IDX = 1,
    PRIORITY_LEVELS = {"Fov", "Distance", "Health"},
    PRIORITY_IDX = 1,
    Stats = { Fires = 0 },
}

local function findIdx(list, val)
    for i, v in ipairs(list) do
        if v == val then return i end
    end
    return 1
end

if CFG.ESPRange == 0 then CFG.ESPRange = 1000 end
CFG.ESPRange = math.floor(clampNumber(CFG.ESPRange, 50, 1000, 1000))
S.DELAY_IDX = findIdx(S.DELAY_LEVELS, CFG.FireDelay)
S.PART_IDX = findIdx(S.PART_LEVELS, CFG.Part)
S.PRIORITY_IDX = findIdx(S.PRIORITY_LEVELS, CFG.TargetPriority)
S.CharacterRef = LP.Character

-- ============================================================
-- PALETTE
-- ============================================================
local C = {
    BG = Color3.fromRGB(6, 6, 10),
    PANEL = Color3.fromRGB(14, 12, 18),
    PANEL2 = Color3.fromRGB(28, 22, 32),
    PANEL3 = Color3.fromRGB(40, 32, 46),
    LINE = Color3.fromRGB(140, 30, 50),
    ACCENT = Color3.fromRGB(255, 42, 66),
    ACCENT2 = Color3.fromRGB(140, 70, 255),
    ACCENT_GLOW = Color3.fromRGB(255, 70, 100),
    TEXT = Color3.fromRGB(248, 245, 250),
    MUTED = Color3.fromRGB(150, 140, 160),
    OFF = Color3.fromRGB(50, 44, 56),
    KNOB = Color3.fromRGB(255, 255, 255),
    GREEN = Color3.fromRGB(80, 230, 140),
    RED = Color3.fromRGB(255, 42, 66),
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
    if shared.MVSDRun == RUN then
        shared.MVSDRun = nil
        shared.MVSDAimV2 = nil
        shared.MVSDCleanup = nil
    end
end
shared.MVSDCleanup = cleanup

local lastWarn = {}
local LastError = nil
local LastErrorTime = 0

local function guarded(name, fn)
    return function(...)
        local ok, err = pcall(fn, ...)
        if not ok then
            LastError = name .. ": " .. tostring(err)
            LastErrorTime = os.clock()
            if os.clock() - (lastWarn[name] or -10) >= 5 then
                lastWarn[name] = os.clock()
                warn("[MVSD] " .. name .. ": " .. tostring(err))
            end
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

local function grad(inst, colorSeq, rotation)
    local g = Instance.new("UIGradient")
    g.Color = colorSeq
    g.Rotation = rotation or 0
    g.Parent = inst
    return g
end

local function tween(inst, t, props)
    if not inst or not inst.Parent then return end
    TweenService:Create(inst, TweenInfo.new(t, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), props):Play()
end

-- ============================================================
-- CAMERA (self-healing)
-- ============================================================
local function cameraValid()
    return Camera ~= nil and Camera.Parent ~= nil
end

local function refreshCamera()
    local cam = workspace.CurrentCamera
    if cam and cam ~= Camera then
        Camera = cam
    end
    return cameraValid()
end

track(workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(function()
    refreshCamera()
end))

local function fovRadius()
    if not cameraValid() then return CFG.FOV end
    local vp = Camera.ViewportSize
    local scale = vp.Y / 1080
    return CFG.FOV * math.clamp(scale, 0.5, 2.5)
end

-- Where the FOV circle lives, in the same coordinate space used for target
-- detection and for the ScreenGui (IgnoreGuiInset = true). On PC the circle
-- tracks the mouse cursor; on mobile it stays at viewport centre.
local function getFovCenter()
    if FOLLOW_MOUSE then
        return UserInputService:GetMouseLocation()
    end
    if cameraValid() then
        return Camera.ViewportSize * 0.5
    end
    return Vector2.new(0, 0)
end

-- ============================================================
-- REMOTE (self-healing)
-- ============================================================
local lastRemoteCheck = 0

local function refreshRemote()
    local remotes = ReplicatedStorage:FindFirstChild("Remotes")
    if not remotes then return nil end
    local sg = remotes:FindFirstChild("ShootGun")
    if sg and sg:IsA("RemoteEvent") then
        if sg ~= ShootGun or shared.MVSDRemote ~= sg then
            ShootGun = sg
            shared.MVSDRemote = sg
        end
        return sg
    end
    return nil
end

local function getShootGun()
    if ShootGun and ShootGun.Parent and ShootGun:IsA("RemoteEvent") then
        return ShootGun
    end
    return refreshRemote()
end

-- ============================================================
-- SCREEN GUI + FOV + TARGET DOT + HITMARKER
-- ============================================================
ScreenGui = Instance.new("ScreenGui")
ScreenGui.Name = "MVSD_AIM"
ScreenGui.ResetOnSpawn = false
ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
ScreenGui.DisplayOrder = 100
ScreenGui.IgnoreGuiInset = true
ScreenGui.Parent = CoreGui

local FovCircle = Instance.new("Frame")
FovCircle.Name = "FovCircle"
FovCircle.BackgroundTransparency = 1
FovCircle.BorderSizePixel = 0
FovCircle.AnchorPoint = Vector2.new(0.5, 0.5)
FovCircle.Position = UDim2.new(0.5, 0, 0.5, 0)
FovCircle.Size = UDim2.fromOffset(fovRadius() * 2, fovRadius() * 2)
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

local HitMarker = Instance.new("Frame")
HitMarker.Name = "HitMarker"
HitMarker.Size = UDim2.fromOffset(14, 14)
HitMarker.AnchorPoint = Vector2.new(0.5, 0.5)
HitMarker.Position = UDim2.new(0.5, 0, 0.5, 0)
HitMarker.BackgroundTransparency = 1
HitMarker.BorderSizePixel = 0
HitMarker.Visible = false
HitMarker.ZIndex = 7
HitMarker.Parent = ScreenGui
corner(HitMarker, 999999)
local HitStroke = stroke(HitMarker, C.GREEN, 2, 0)

local lastHitFlash = 0
local function hitFlash()
    local now = os.clock()
    if now - lastHitFlash < 0.08 then return end
    lastHitFlash = now
    pcall(function()
        if not HitMarker or not HitMarker.Parent then return end
        HitMarker.Size = UDim2.fromOffset(14, 14)
        HitStroke.Transparency = 0
        HitMarker.Visible = true
        tween(HitMarker, 0.3, { Size = UDim2.fromOffset(46, 46) })
        tween(HitStroke, 0.3, { Transparency = 1 })
        task.delay(0.35, function()
            if HitMarker and HitMarker.Parent then
                HitMarker.Visible = false
            end
        end)
    end)
end

-- ============================================================
-- CHARACTER HELPERS
-- ============================================================
local function isAlive(char)
    if not char then return false end
    local hum = char:FindFirstChildOfClass("Humanoid")
    return hum ~= nil and hum.Health > 0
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
    local lt = LP.Team
    local pt = p.Team
    return lt ~= nil and pt ~= nil and lt == pt
end

local function surfacePoint(origin, part)
    local toOrigin = origin - part.Position
    local mag = toOrigin.Magnitude
    if mag < 0.001 then return part.Position end
    local dir = toOrigin / mag
    local half = part.Size * 0.5
    local localDir = part.CFrame:VectorToObjectSpace(dir)
    local t = math.huge
    if math.abs(localDir.X) > 0.001 then t = math.min(t, half.X / math.abs(localDir.X)) end
    if math.abs(localDir.Y) > 0.001 then t = math.min(t, half.Y / math.abs(localDir.Y)) end
    if math.abs(localDir.Z) > 0.001 then t = math.min(t, half.Z / math.abs(localDir.Z)) end
    if t == math.huge then return part.Position end
    return part.Position + dir * t
end

-- ============================================================
-- WALLCHECK
-- ============================================================
local function shotOrigin(myChar)
    local head = myChar and myChar:FindFirstChild("Head")
    if head then return head.Position end
    if cameraValid() then return Camera.CFrame.Position end
    return Vector3.zero
end

local function solveShot(origin, part, char, forceCheck)
    if not (CFG.WallCheck or forceCheck) then
        return part, surfacePoint(origin, part)
    end

    local ex = {}
    for _, p in ipairs(Players:GetPlayers()) do
        if p.Character and p.Character ~= char then ex[#ex + 1] = p.Character end
    end
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    params.IgnoreWater = true

    local offset = part.Position - origin
    if offset.Magnitude < 1 then return nil end

    for _ = 1, 8 do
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

-- ============================================================
-- TARGET FINDER
-- ============================================================
local function findTarget()
    local myChar = LP.Character
    if not myChar or not isAlive(myChar) then return nil end
    if not cameraValid() then return nil end
    local center = getFovCenter()
    local radius = fovRadius()
    local candidates = {}

    for _, p in ipairs(Players:GetPlayers()) do
        local char = p ~= LP and not isTeammate(p) and p.Character
        if char and isAlive(char) and not char:FindFirstChildOfClass("ForceField") then
            local part = getPart(char, CFG.Part)
            if part then
                local pos, onScreen = Camera:WorldToViewportPoint(part.Position)
                local screenVec = Vector2.new(pos.X, pos.Y)
                local d2 = (screenVec - center).Magnitude
                if onScreen and d2 <= radius then
                    candidates[#candidates + 1] = {
                        part = part, player = p, char = char,
                        hum = char:FindFirstChildOfClass("Humanoid"),
                        screen = screenVec, score = d2,
                    }
                end
            end
        end
    end

    local camPos = Camera.CFrame.Position
    local priority = CFG.TargetPriority
    table.sort(candidates, function(a, b)
        if priority == "Distance" then
            return (a.part.Position - camPos).Magnitude < (b.part.Position - camPos).Magnitude
        elseif priority == "Health" then
            local ha = a.hum and a.hum.Health or math.huge
            local hb = b.hum and b.hum.Health or math.huge
            if ha == hb then return a.score < b.score end
            return ha < hb
        else
            return a.score < b.score
        end
    end)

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
local function setFireFail(reason)
    S.LastFireFail = reason
    S.LastFireFailTime = os.clock()
end

local function fireInner(target)
    local myChar = LP.Character
    if not myChar or not isAlive(myChar) then
        setFireFail("dead")
        return false
    end
    if not (target and target.part and target.part.Parent) then
        setFireFail("no-part")
        return false
    end

    local tool = myChar:FindFirstChildOfClass("Tool")
    if CFG.GunToolName ~= "" then
        if not tool or tool.Name ~= CFG.GunToolName then
            setFireFail("no-tool")
            return false
        end
    end

    local remote = getShootGun()
    if not remote then
        setFireFail("no-remote")
        return false
    end

    local origin = shotOrigin(myChar)
    local diff = target.pos - origin
    if diff.Magnitude < 1 then
        setFireFail("too-close")
        return false
    end

    local lookJitter = CFG.Jitter and Vector3.new(
        (math.random() - 0.5) * 0.3,
        (math.random() - 0.5) * 0.3,
        (math.random() - 0.5) * 0.3
    ) or Vector3.zero
    local lookPoint = target.pos + diff.Unit * 50 + lookJitter

    local hitJitter = CFG.Jitter and Vector3.new(
        (math.random() - 0.5) * 0.1,
        (math.random() - 0.5) * 0.1,
        (math.random() - 0.5) * 0.1
    ) or Vector3.zero

    if tool and (CFG.ActivateTool or not CFG.SilentAim) then
        pcall(function() tool:Activate() end)
    end

    local ok, err = pcall(function()
        remote:FireServer(origin, lookPoint, target.part, target.pos + hitJitter)
    end)
    if not ok then
        setFireFail("remote-error")
        warn("[MVSD] fire: " .. tostring(err))
        return false
    end

    S.Stats.Fires = S.Stats.Fires + 1
    S.LastFireFail = nil
    hitFlash()
    randomPick[target.char] = nil
    return true
end

local function fire(target)
    local ok, result = pcall(fireInner, target)
    if not ok then
        setFireFail("internal")
        return false
    end
    return result
end

-- ============================================================
-- SILENT AIM
-- ============================================================
shared.MVSDAimV2 = function(origin)
    local target = S.Target
    if not (CFG.Enabled and CFG.SilentAim and target and target.part.Parent) then return end
    if not (target.hum and target.hum.Health > 0) then return end
    if typeof(origin) ~= "Vector3" then return end
    local diff = target.pos - origin
    if diff.Magnitude < 1 then return end
    S.Redirected = (S.Redirected or 0) + 1
    local result = { target.pos + diff.Unit * 50, target.part, target.pos }
    hitFlash()
    return result[1], result[2], result[3]
end

local HOOK_VERSION = 3
if shared.MVSDHook ~= HOOK_VERSION and hookmetamethod and getnamecallmethod and checkcaller then
    local old
    local ok, err = pcall(function()
        old = hookmetamethod(game, "__namecall", function(self, ...)
            local aim = shared.MVSDAimV2
            local remote = shared.MVSDRemote
            if aim and remote and self == remote and getnamecallmethod() == "FireServer" and not checkcaller() then
                local args = {...}
                local origin = args[1]
                local aimed, lookPoint, part, pos = pcall(aim, origin)
                if aimed and part then
                    args[2] = lookPoint
                    args[3] = part
                    args[4] = pos
                    return old(self, table.unpack(args))
                end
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
-- MAIN LOOP (aim) + self-heal
-- ============================================================
local lastCharCheck = 0
local function checkCharacterChange()
    local now = os.clock()
    if now - lastCharCheck < 0.25 then return end
    lastCharCheck = now
    local cur = LP.Character
    if cur ~= S.CharacterRef then
        S.CharacterRef = cur
        S.Target = nil
        S.LastFire = 0
        S.LastFireFail = nil
        if cur then
            for k in pairs(randomPick) do
                if not k.Parent then randomPick[k] = nil end
            end
        end
    end
end

local aimStep = guarded("aim", function()
    refreshCamera()
    checkCharacterChange()

    if os.clock() - lastRemoteCheck >= 0.5 then
        lastRemoteCheck = os.clock()
        refreshRemote()
    end

    if not CFG.Enabled then
        FovCircle.Visible = false
        TargetDot.Visible = false
        S.Target = nil
        return
    end

    if not cameraValid() then
        FovCircle.Visible = false
        TargetDot.Visible = false
        S.Target = nil
        return
    end

    FovCircle.Visible = CFG.ShowFOV
    local r = fovRadius()
    FovCircle.Size = UDim2.fromOffset(r * 2, r * 2)
    -- Circle and target selection share the same centre: mouse on PC,
    -- viewport centre on mobile. Keeps the visual ring honest.
    local center = getFovCenter()
    FovCircle.Position = UDim2.fromOffset(center.X, center.Y)

    local target = findTarget()
    S.Target = target

    if target then
        FovStroke.Color = C.GREEN
        TargetDot.Visible = true
        TargetDot.Position = UDim2.fromOffset(target.screen.X, target.screen.Y)
        if CFG.AutoFire and (os.clock() - S.LastFire) >= (CFG.FireDelay * S.JitterMult) then
            if fire(target) then
                S.LastFire = os.clock()
                S.JitterMult = CFG.Jitter and (0.8 + math.random() * 0.4) or 1.0
            end
        end
    else
        FovStroke.Color = C.ACCENT
        TargetDot.Visible = false
    end
end)
track(RunService.RenderStepped:Connect(function()
    if shared.MVSDRun ~= RUN then cleanup() return end
    if not aimStep() then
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
EspLayer.ZIndex = 15
EspLayer.Parent = ScreenGui

local EspEntries = {}
local SKELETON_LINES = 16

local function makeEntry()
    local box = Instance.new("Frame")
    box.BackgroundTransparency = 1
    box.BorderSizePixel = 0
    box.Visible = false
    box.ZIndex = 1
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
        l.ZIndex = 2
        l.Parent = box
        return l
    end

    local barBack = Instance.new("Frame")
    barBack.Position = UDim2.fromOffset(-7, 0)
    barBack.Size = UDim2.new(0, 3, 1, 0)
    barBack.BackgroundColor3 = C.OFF
    barBack.BorderSizePixel = 0
    barBack.ZIndex = 1
    barBack.Parent = box

    local bar = Instance.new("Frame")
    bar.AnchorPoint = Vector2.new(0, 1)
    bar.Position = UDim2.fromScale(0, 1)
    bar.BorderSizePixel = 0
    bar.ZIndex = 2
    bar.Parent = barBack

    local tracer = Instance.new("Frame")
    tracer.AnchorPoint = Vector2.new(0.5, 0.5)
    tracer.BorderSizePixel = 0
    tracer.Visible = false
    tracer.ZIndex = 1
    tracer.Parent = EspLayer

    local skeleton = {}
    for i = 1, SKELETON_LINES do
        local line = Instance.new("Frame")
        line.AnchorPoint = Vector2.new(0, 0.5)
        line.BorderSizePixel = 0
        line.BackgroundTransparency = 0
        line.BackgroundColor3 = C.GREEN
        line.Visible = false
        line.ZIndex = 0
        line.Parent = EspLayer
        skeleton[i] = line
    end

    return {
        box = box, outline = outline, bar = bar, tracer = tracer,
        skeleton = skeleton,
        name = text(1, 0, -2), info = text(0, 1, 2),
        nextVis = 0, visible = false,
    }
end

local function removeEntry(p)
    local e = EspEntries[p]
    if e then
        e.box:Destroy()
        e.tracer:Destroy()
        for _, line in ipairs(e.skeleton) do line:Destroy() end
        EspEntries[p] = nil
    end
end
track(Players.PlayerRemoving:Connect(removeEntry))

-- ============================================================
-- SKELETON (proper R15 / R6 hierarchy)
-- ============================================================
-- Returns list of {Vector3, Vector3} pairs (part positions).
-- R15: 14 bones. R6: 5 bones. Fallback: as many as can be resolved.
local function resolveSkeleton(char)
    local bones = {}
    local function add(a, b)
        if a and b and a.Position and b.Position then
            bones[#bones + 1] = { a.Position, b.Position }
        end
    end

    local head = char:FindFirstChild("Head")
    local upperTorso = char:FindFirstChild("UpperTorso")

    if upperTorso then
        -- R15 hierarchy
        local lowerTorso = char:FindFirstChild("LowerTorso")
            or char:FindFirstChild("HumanoidRootPart")
        local luarm = char:FindFirstChild("LeftUpperArm")
        local llarm = char:FindFirstChild("LeftLowerArm")
        local lhand = char:FindFirstChild("LeftHand")
        local ruarm = char:FindFirstChild("RightUpperArm")
        local rlarm = char:FindFirstChild("RightLowerArm")
        local rhand = char:FindFirstChild("RightHand")
        local luleg = char:FindFirstChild("LeftUpperLeg")
        local llleg = char:FindFirstChild("LeftLowerLeg")
        local lfoot = char:FindFirstChild("LeftFoot")
        local ruleg = char:FindFirstChild("RightUpperLeg")
        local rlleg = char:FindFirstChild("RightLowerLeg")
        local rfoot = char:FindFirstChild("RightFoot")

        add(head, upperTorso)
        add(upperTorso, luarm)
        add(luarm, llarm)
        add(llarm, lhand)
        add(upperTorso, ruarm)
        add(ruarm, rlarm)
        add(rlarm, rhand)
        add(upperTorso, lowerTorso)
        add(lowerTorso, luleg)
        add(luleg, llleg)
        add(llleg, lfoot)
        add(lowerTorso, ruleg)
        add(ruleg, rlleg)
        add(rlleg, rfoot)
    else
        -- R6 (or fallback if no UpperTorso)
        local torso = char:FindFirstChild("Torso")
            or char:FindFirstChild("HumanoidRootPart")
        if not torso then return bones end

        add(head, torso)
        add(torso, char:FindFirstChild("Left Arm") or char:FindFirstChild("LeftUpperArm"))
        add(torso, char:FindFirstChild("Right Arm") or char:FindFirstChild("RightUpperArm"))
        add(torso, char:FindFirstChild("Left Leg") or char:FindFirstChild("LeftUpperLeg"))
        add(torso, char:FindFirstChild("Right Leg") or char:FindFirstChild("RightUpperLeg"))
    end

    return bones
end

-- Project a world position to viewport. Only requires Z > 0 (in front of
-- camera). Allows generous off-screen margin so skeleton lines don't
-- vanish when one endpoint is off-screen.
local function project(worldPos)
    if not cameraValid() then return nil end
    local v = Camera:WorldToViewportPoint(worldPos)
    if v.Z <= 0 then return nil end
    local vp = Camera.ViewportSize
    local margin = 1000
    if v.X < -margin or v.X > vp.X + margin
        or v.Y < -margin or v.Y > vp.Y + margin then
        return nil
    end
    return Vector2.new(v.X, v.Y)
end

local function drawSkeleton(char, entry, color)
    local bones = resolveSkeleton(char)
    local pool = entry.skeleton
    local used = 0

    for _, pair in ipairs(bones) do
        if used >= SKELETON_LINES then break end
        local a = project(pair[1])
        local b = project(pair[2])
        if a and b then
            local dx = b.X - a.X
            local dy = b.Y - a.Y
            local len = math.sqrt(dx * dx + dy * dy)
            if len >= 2 then
                used = used + 1
                local line = pool[used]
                line.Position = UDim2.fromOffset(a.X, a.Y)
                line.Size = UDim2.fromOffset(len, 2)
                line.Rotation = math.deg(math.atan2(dy, dx))
                line.BackgroundColor3 = color
                line.Visible = true
            end
        end
    end

    for i = used + 1, SKELETON_LINES do
        pool[i].Visible = false
    end
end

-- ============================================================
-- ESP (box + tracer + skeleton)
-- ============================================================
local function screenRect(char)
    if not cameraValid() then return nil end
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
    if not cameraValid() then return end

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
    e.bar.Size = UDim2.fromScale(1, frac)
    e.bar.BackgroundColor3 = C.RED:Lerp(C.GREEN, frac)
    e.box.Visible = true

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

    if CFG.Skeleton then
        drawSkeleton(char, e, color)
    end
end

local espStep = guarded("esp", function()
    refreshCamera()
    EspLayer.Visible = CFG.ESP
    if not CFG.ESP then return end
    if not cameraValid() then return end
    for _, p in ipairs(Players:GetPlayers()) do
        if p ~= LP then
            local e = EspEntries[p]
            if not e then
                e = makeEntry()
                EspEntries[p] = e
            end
            e.box.Visible = false
            e.tracer.Visible = false
            for _, line in ipairs(e.skeleton) do line.Visible = false end
            local ok, err = pcall(drawPlayer, p, e)
            if not ok then
                e.box.Visible = false
                e.tracer.Visible = false
                for _, line in ipairs(e.skeleton) do line.Visible = false end
                if os.clock() - (lastWarn.draw or -10) >= 5 then
                    lastWarn.draw = os.clock()
                    warn("[MVSD] esp " .. p.Name .. ": " .. tostring(err))
                end
            end
        end
    end
end)
track(RunService.RenderStepped:Connect(function()
    if shared.MVSDRun ~= RUN then cleanup() return end
    if not espStep() then EspLayer.Visible = false end
end))

-- ============================================================
-- UI PANEL
-- ============================================================
local PANEL_W = IS_TOUCH and 220 or 264
local _vpY = cameraValid() and Camera.ViewportSize.Y or 720
local PANEL_H = math.clamp(_vpY - (IS_TOUCH and 120 or 100), 220, IS_TOUCH and 420 or 560)

local PanelGlow = Instance.new("Frame")
PanelGlow.Name = "PanelGlow"
PanelGlow.BackgroundColor3 = C.ACCENT
PanelGlow.BackgroundTransparency = 0.88
PanelGlow.BorderSizePixel = 0
PanelGlow.Size = UDim2.fromOffset(PANEL_W + 24, PANEL_H + 24)
PanelGlow.Position = IS_TOUCH and UDim2.fromOffset(-2, 48) or UDim2.fromOffset(8, 68)
PanelGlow.ZIndex = 19
PanelGlow.Parent = ScreenGui
corner(PanelGlow, 20)

local Panel = Instance.new("Frame")
Panel.Name = "Panel"
Panel.Size = UDim2.fromOffset(PANEL_W, PANEL_H)
Panel.Position = IS_TOUCH and UDim2.fromOffset(10, 60) or UDim2.fromOffset(20, 80)
Panel.BackgroundColor3 = C.PANEL
Panel.BorderSizePixel = 0
Panel.Active = true
Panel.ClipsDescendants = true
Panel.ZIndex = 20
Panel.Parent = ScreenGui
corner(Panel, 14)
grad(Panel, ColorSequence.new({
    ColorSequenceKeypoint.new(0, Color3.fromRGB(20, 14, 28)),
    ColorSequenceKeypoint.new(1, Color3.fromRGB(6, 4, 10)),
}), 135)

local panelStroke = stroke(Panel, C.LINE, 1, 0.2)
grad(panelStroke, ColorSequence.new({
    ColorSequenceKeypoint.new(0, C.ACCENT),
    ColorSequenceKeypoint.new(1, C.ACCENT2),
}))

local TopAccent = Instance.new("Frame")
TopAccent.Name = "TopAccent"
TopAccent.Size = UDim2.new(1, -24, 0, 2)
TopAccent.Position = UDim2.new(0, 12, 0, 0)
TopAccent.BackgroundColor3 = C.ACCENT
TopAccent.BorderSizePixel = 0
TopAccent.ZIndex = 22
TopAccent.Parent = Panel
corner(TopAccent, 1)
grad(TopAccent, ColorSequence.new({
    ColorSequenceKeypoint.new(0, C.ACCENT),
    ColorSequenceKeypoint.new(0.5, C.ACCENT2),
    ColorSequenceKeypoint.new(1, C.ACCENT),
}))

local Header = Instance.new("Frame")
Header.Name = "Header"
Header.Size = UDim2.new(1, 0, 0, 44)
Header.BackgroundTransparency = 1
Header.BorderSizePixel = 0
Header.Active = true
Header.ZIndex = 22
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
Title.ZIndex = 22
Title.Parent = Header
grad(Title, ColorSequence.new({
    ColorSequenceKeypoint.new(0, Color3.fromRGB(255, 255, 255)),
    ColorSequenceKeypoint.new(1, Color3.fromRGB(255, 120, 140)),
}))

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
MinBtn.ZIndex = 23
MinBtn.Parent = Header
corner(MinBtn, 12)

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
CloseBtn.ZIndex = 23
CloseBtn.Parent = Header
corner(CloseBtn, 12)
grad(CloseBtn, ColorSequence.new({
    ColorSequenceKeypoint.new(0, C.ACCENT),
    ColorSequenceKeypoint.new(1, C.ACCENT2),
}))

local unloadPending = false
local unloadTimer = 0
CloseBtn.Activated:Connect(function()
    if IS_TOUCH then
        if unloadPending and (os.clock() - unloadTimer) < 2 then
            S.Target = nil
            cleanup()
        else
            unloadPending = true
            unloadTimer = os.clock()
            CloseBtn.Text = "!"
        end
    else
        S.Target = nil
        cleanup()
    end
end)
track(ScreenGui.AncestryChanged:Connect(function()
    if not ScreenGui:IsDescendantOf(game) then cleanup() end
end))

local TabBar = Instance.new("Frame")
TabBar.Size = UDim2.new(1, -24, 0, 30)
TabBar.Position = UDim2.fromOffset(12, 46)
TabBar.BackgroundColor3 = C.PANEL2
TabBar.BorderSizePixel = 0
TabBar.ZIndex = 21
TabBar.Parent = Panel
corner(TabBar, 8)

local tabIndicator = Instance.new("Frame")
tabIndicator.AnchorPoint = Vector2.new(0, 0)
tabIndicator.Position = UDim2.new(0, 4, 0, 4)
tabIndicator.Size = UDim2.new(0.5, -6, 1, -8)
tabIndicator.BackgroundColor3 = C.ACCENT
tabIndicator.BorderSizePixel = 0
tabIndicator.ZIndex = 21
tabIndicator.Parent = TabBar
corner(tabIndicator, 6)
grad(tabIndicator, ColorSequence.new({
    ColorSequenceKeypoint.new(0, C.ACCENT),
    ColorSequenceKeypoint.new(1, C.ACCENT2),
}))

local Body = Instance.new("ScrollingFrame")
Body.BorderSizePixel = 0
Body.ScrollBarThickness = 3
Body.CanvasSize = UDim2.new()
Body.AutomaticCanvasSize = Enum.AutomaticSize.Y
Body.Position = UDim2.fromOffset(0, 82)
Body.Size = UDim2.new(1, 0, 1, -128)
Body.ScrollBarImageColor3 = C.LINE
Body.BackgroundTransparency = 1
Body.ZIndex = 22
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
local Tabs = {}
local currentTab

local function selectTab(name)
    for tabName, tab in pairs(Tabs) do
        local on = tabName == name
        tab.active = on
        tab.button.TextColor3 = on and C.TEXT or C.MUTED
        for _, row in ipairs(tab.rows) do row.Visible = on end
        if on then
            tween(tabIndicator, 0.2, {
                Position = tab.button.Position,
                Size = tab.button.Size,
            })
        end
    end
    Body.CanvasPosition = Vector2.zero
end

local function makeTab(name, index)
    local btn = Instance.new("TextButton")
    btn.Size = UDim2.new(0.5, -6, 1, -8)
    btn.Position = UDim2.new(0.5 * (index - 1), index == 1 and 4 or 2, 0, 4)
    btn.BackgroundTransparency = 1
    btn.BorderSizePixel = 0
    btn.AutoButtonColor = false
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 12
    btn.Text = name
    btn.TextColor3 = C.MUTED
    btn.ZIndex = 23
    btn.Parent = TabBar
    btn.Activated:Connect(function() selectTab(name) end)
    btn.MouseEnter:Connect(function()
        if not (Tabs[name] and Tabs[name].active) then
            tween(btn, 0.1, { TextColor3 = C.TEXT })
        end
    end)
    btn.MouseLeave:Connect(function()
        if not (Tabs[name] and Tabs[name].active) then
            tween(btn, 0.1, { TextColor3 = C.MUTED })
        end
    end)
    Tabs[name] = { button = btn, rows = {} }
end
makeTab("Aim", 1)
makeTab("ESP", 2)

local function addRow(height)
    local row = Instance.new("Frame")
    row.Size = UDim2.new(1, 0, 0, height)
    row.BackgroundColor3 = C.PANEL
    row.BorderSizePixel = 0
    row.LayoutOrder = #Body:GetChildren()
    row.ZIndex = 22
    row.Parent = Body
    corner(row, 8)
    table.insert(Tabs[currentTab].rows, row)
    return row
end

local function makeToggle(name, get, set)
    local row = addRow(math.floor(32 * UI_SCALE))

    local hit = Instance.new("TextButton")
    hit.Size = UDim2.new(1, 0, 1, 0)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.AutoButtonColor = false
    hit.ZIndex = 22
    hit.Parent = row

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -50, 1, 0)
    lbl.Position = UDim2.fromOffset(12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = name
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.ZIndex = 23
    lbl.Parent = row

    local btn = Instance.new("Frame")
    btn.Size = UDim2.fromOffset(math.floor(36 * UI_SCALE), math.floor(18 * UI_SCALE))
    btn.Position = UDim2.new(1, -math.floor(48 * UI_SCALE), 0.5, -math.floor(9 * UI_SCALE))
    btn.BackgroundColor3 = C.OFF
    btn.BorderSizePixel = 0
    btn.ZIndex = 23
    btn.Parent = row
    corner(btn, math.floor(9 * UI_SCALE))
    local btnStroke = stroke(btn, C.ACCENT, 1, 1)

    local knob = Instance.new("Frame")
    knob.Size = UDim2.fromOffset(math.floor(14 * UI_SCALE), math.floor(14 * UI_SCALE))
    knob.Position = UDim2.fromOffset(2, 2)
    knob.BackgroundColor3 = C.KNOB
    knob.BorderSizePixel = 0
    knob.ZIndex = 24
    knob.Parent = btn
    corner(knob, math.floor(7 * UI_SCALE))

    local function refresh()
        local on = get()
        tween(btn, 0.15, { BackgroundColor3 = on and C.ACCENT or C.OFF })
        tween(btnStroke, 0.15, { Transparency = on and 0 or 1 })
        tween(knob, 0.15, {
            Position = on and UDim2.fromOffset(math.floor(20 * UI_SCALE), 2) or UDim2.fromOffset(2, 2),
        })
    end
    refresh()
    Refreshers[#Refreshers + 1] = refresh

    hit.Activated:Connect(function()
        set(not get())
        saveConfig()
        refresh()
    end)
    hit.MouseEnter:Connect(function()
        tween(row, 0.1, { BackgroundColor3 = C.PANEL2 })
    end)
    hit.MouseLeave:Connect(function()
        tween(row, 0.1, { BackgroundColor3 = C.PANEL })
    end)
end

local function makeCycle(name, levels, getIdx, setIdx, fmt)
    local row = addRow(math.floor(32 * UI_SCALE))

    local hit = Instance.new("TextButton")
    hit.Size = UDim2.new(1, 0, 1, 0)
    hit.BackgroundTransparency = 1
    hit.Text = ""
    hit.AutoButtonColor = false
    hit.ZIndex = 22
    hit.Parent = row

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -132, 1, 0)
    lbl.Position = UDim2.fromOffset(12, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = name
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.ZIndex = 23
    lbl.Parent = row

    local valBtn = Instance.new("Frame")
    valBtn.Size = UDim2.fromOffset(96, math.floor(22 * UI_SCALE))
    valBtn.Position = UDim2.new(1, -108, 0.5, -math.floor(11 * UI_SCALE))
    valBtn.BackgroundColor3 = C.PANEL2
    valBtn.BorderSizePixel = 0
    valBtn.ZIndex = 23
    valBtn.Parent = row
    corner(valBtn, 6)
    local valStroke = stroke(valBtn, C.LINE, 1, 0.5)

    local valLbl = Instance.new("TextLabel")
    valLbl.Size = UDim2.new(1, 0, 1, 0)
    valLbl.BackgroundTransparency = 1
    valLbl.Text = ""
    valLbl.TextColor3 = C.ACCENT
    valLbl.Font = Enum.Font.GothamBold
    valLbl.TextSize = 11
    valLbl.ZIndex = 24
    valLbl.Parent = valBtn

    local function refresh()
        local v = levels[getIdx()]
        valLbl.Text = fmt and fmt(v) or tostring(v)
    end
    refresh()
    Refreshers[#Refreshers + 1] = refresh

    hit.Activated:Connect(function()
        setIdx((getIdx() % #levels) + 1)
        saveConfig()
        refresh()
    end)
    hit.MouseEnter:Connect(function()
        tween(row, 0.1, { BackgroundColor3 = C.PANEL2 })
        tween(valStroke, 0.1, { Transparency = 0 })
    end)
    hit.MouseLeave:Connect(function()
        tween(row, 0.1, { BackgroundColor3 = C.PANEL })
        tween(valStroke, 0.1, { Transparency = 0.5 })
    end)
end

local function addSection(text)
    local holder = Instance.new("Frame")
    holder.Size = UDim2.new(1, 0, 0, 26)
    holder.BackgroundTransparency = 1
    holder.LayoutOrder = #Body:GetChildren()
    holder.ZIndex = 22
    holder.Parent = Body
    table.insert(Tabs[currentTab].rows, holder)

    local bar = Instance.new("Frame")
    bar.Size = UDim2.fromOffset(3, 14)
    bar.Position = UDim2.new(0, 8, 0.5, -7)
    bar.BackgroundColor3 = C.ACCENT
    bar.BorderSizePixel = 0
    bar.ZIndex = 23
    bar.Parent = holder
    corner(bar, 2)
    grad(bar, ColorSequence.new({
        ColorSequenceKeypoint.new(0, C.ACCENT),
        ColorSequenceKeypoint.new(1, C.ACCENT2),
    }))

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -22, 1, 0)
    lbl.Position = UDim2.fromOffset(18, 0)
    lbl.BackgroundTransparency = 1
    lbl.Text = text
    lbl.TextColor3 = C.ACCENT
    lbl.Font = Enum.Font.GothamBold
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.TextYAlignment = Enum.TextYAlignment.Center
    lbl.ZIndex = 23
    lbl.Parent = holder
end

local function makeSlider(name, key, lo, hi, step, unit)
    local hitH = math.floor((IS_TOUCH and 30 or 20))
    local row = addRow(hitH + 28)

    local lbl = Instance.new("TextLabel")
    lbl.Size = UDim2.new(1, -24, 0, 20)
    lbl.Position = UDim2.fromOffset(12, 2)
    lbl.BackgroundTransparency = 1
    lbl.TextColor3 = C.TEXT
    lbl.Font = Enum.Font.GothamMedium
    lbl.TextSize = 12
    lbl.TextXAlignment = Enum.TextXAlignment.Left
    lbl.ZIndex = 23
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
    value.ZIndex = 23
    value.Parent = row

    local hitbox = Instance.new("TextButton")
    hitbox.Size = UDim2.new(1, -24, 0, hitH)
    hitbox.Position = UDim2.fromOffset(12, 22)
    hitbox.BackgroundTransparency = 1
    hitbox.Text = ""
    hitbox.AutoButtonColor = false
    hitbox.ZIndex = 22
    hitbox.Parent = row

    local bar = Instance.new("Frame")
    bar.Size = UDim2.new(1, 0, 0, 4)
    bar.Position = UDim2.new(0, 0, 0.5, -2)
    bar.BackgroundColor3 = C.OFF
    bar.BorderSizePixel = 0
    bar.ZIndex = 23
    bar.Parent = hitbox
    corner(bar, 2)

    local fill = Instance.new("Frame")
    fill.BackgroundColor3 = C.ACCENT
    fill.BorderSizePixel = 0
    fill.ZIndex = 24
    fill.Parent = bar
    corner(fill, 2)
    grad(fill, ColorSequence.new({
        ColorSequenceKeypoint.new(0, C.ACCENT),
        ColorSequenceKeypoint.new(1, C.ACCENT2),
    }))

    local knob = Instance.new("Frame")
    knob.AnchorPoint = Vector2.new(0.5, 0.5)
    knob.Size = UDim2.fromOffset(12, 12)
    knob.BackgroundColor3 = C.KNOB
    knob.BorderSizePixel = 0
    knob.ZIndex = 25
    knob.Parent = bar
    corner(knob, 6)

    local knobGlow = Instance.new("Frame")
    knobGlow.Size = UDim2.fromOffset(22, 22)
    knobGlow.AnchorPoint = Vector2.new(0.5, 0.5)
    knobGlow.Position = UDim2.fromScale(0.5, 0.5)
    knobGlow.BackgroundColor3 = C.ACCENT
    knobGlow.BackgroundTransparency = 0.65
    knobGlow.BorderSizePixel = 0
    knobGlow.ZIndex = -1
    knobGlow.Parent = knob
    corner(knobGlow, 11)

    local function refresh()
        local frac = (CFG[key] - lo) / (hi - lo)
        fill.Size = UDim2.fromScale(frac, 1)
        knob.Position = UDim2.fromScale(frac, 0.5)
        value.Text = string.format("%d %s", CFG[key], unit)
    end
    refresh()
    Refreshers[#Refreshers + 1] = refresh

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
        saveConfig()
    end

    track(hitbox.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            drag = input
            Body.ScrollingEnabled = false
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

    hitbox.MouseEnter:Connect(function()
        tween(row, 0.1, { BackgroundColor3 = C.PANEL2 })
    end)
    hitbox.MouseLeave:Connect(function()
        tween(row, 0.1, { BackgroundColor3 = C.PANEL })
    end)
end

currentTab = "Aim"
addSection("Aimbot")
makeToggle("Aimbot", function() return CFG.Enabled end, function(v) CFG.Enabled = v end)
makeToggle("Silent aim on tap", function() return CFG.SilentAim end, function(v) CFG.SilentAim = v end)
makeToggle("Auto fire", function() return CFG.AutoFire end, function(v) CFG.AutoFire = v end)
makeToggle("Show FOV ring", function() return CFG.ShowFOV end, function(v) CFG.ShowFOV = v end)
addSection("Targeting")
makeSlider("Field of view", "FOV", 50, 1000, 10, "px")
makeCycle("Target part", S.PART_LEVELS,
    function() return S.PART_IDX end,
    function(i) S.PART_IDX = i; CFG.Part = S.PART_LEVELS[i] end)
makeCycle("Priority", S.PRIORITY_LEVELS,
    function() return S.PRIORITY_IDX end,
    function(i) S.PRIORITY_IDX = i; CFG.TargetPriority = S.PRIORITY_LEVELS[i] end)
makeToggle("Wall check", function() return CFG.WallCheck end, function(v) CFG.WallCheck = v end)
makeToggle("Skip teammates", function() return CFG.TeamCheck end, function(v) CFG.TeamCheck = v end)
addSection("Firing")
makeCycle("Fire delay", S.DELAY_LEVELS,
    function() return S.DELAY_IDX end,
    function(i) S.DELAY_IDX = i; CFG.FireDelay = S.DELAY_LEVELS[i] end,
    function(v) return string.format("%.2fs", v) end)
makeToggle("Activate tool", function() return CFG.ActivateTool end, function(v) CFG.ActivateTool = v end)
makeToggle("Jitter (anti-pattern)", function() return CFG.Jitter end, function(v) CFG.Jitter = v end)
addSection("System")
makeToggle("Force mobile buttons", function() return CFG.ForceMobileButtons end, function(v)
    CFG.ForceMobileButtons = v
    saveConfig()
end)

currentTab = "ESP"
addSection("Players")
makeToggle("Show players", function() return CFG.ESP end, function(v) CFG.ESP = v end)
makeToggle("Tracers", function() return CFG.ESPTracers end, function(v) CFG.ESPTracers = v end)
makeToggle("Skeleton", function() return CFG.Skeleton end, function(v) CFG.Skeleton = v end)
addSection("Range")
makeSlider("Radius", "ESPRange", 50, 1000, 10, "studs")

selectTab("Aim")

local StatusBox = Instance.new("TextLabel")
StatusBox.Size = UDim2.new(1, -24, 0, 22)
StatusBox.Position = UDim2.new(0, 12, 1, -42)
StatusBox.TextTruncate = Enum.TextTruncate.AtEnd
StatusBox.BackgroundColor3 = C.PANEL2
StatusBox.BorderSizePixel = 0
StatusBox.Font = Enum.Font.GothamMedium
StatusBox.TextSize = 11
StatusBox.TextColor3 = C.MUTED
StatusBox.Text = "Aimbot off"
StatusBox.TextXAlignment = Enum.TextXAlignment.Left
StatusBox.ZIndex = 22
StatusBox.Parent = Panel
corner(StatusBox, 8)

local statusPad = Instance.new("UIPadding")
statusPad.PaddingLeft = UDim.new(0, 18)
statusPad.Parent = StatusBox

local statusDot = Instance.new("Frame")
statusDot.Size = UDim2.fromOffset(8, 8)
statusDot.AnchorPoint = Vector2.new(0.5, 0.5)
statusDot.Position = UDim2.new(0, 24, 1, -31)
statusDot.BackgroundColor3 = C.MUTED
statusDot.BorderSizePixel = 0
statusDot.ZIndex = 23
statusDot.Parent = Panel
corner(statusDot, 4)

local Info = Instance.new("TextLabel")
Info.Size = UDim2.new(1, -24, 0, 16)
Info.Position = UDim2.new(0, 12, 1, -18)
Info.BackgroundTransparency = 1
Info.Font = Enum.Font.Gotham
Info.TextSize = 9
Info.TextColor3 = C.MUTED
Info.Text = IS_TOUCH and "A=aim E=esp M=menu" or "RShift aim, End ESP, RCtrl hide"
Info.ZIndex = 22
Info.Parent = Panel

track(RunService.Heartbeat:Connect(function()
    if not StatusBox or not StatusBox.Parent then return end
    if unloadPending and (os.clock() - unloadTimer) >= 2 then
        unloadPending = false
        CloseBtn.Text = "X"
    end

    local errAge = os.clock() - LastErrorTime
    if LastError and errAge < 3 then
        StatusBox.Text = "ERR " .. LastError:sub(1, 42)
        StatusBox.TextColor3 = C.RED
        statusDot.BackgroundColor3 = C.RED
    elseif CFG.Enabled and S.Target then
        StatusBox.Text = string.format("Lock %s | fires %d redir %d",
            S.Target.player.Name, S.Stats.Fires, S.Redirected or 0)
        StatusBox.TextColor3 = C.GREEN
        statusDot.BackgroundColor3 = C.GREEN
    elseif CFG.Enabled and S.LastFireFail then
        StatusBox.Text = string.format("Scanning | last fail: %s", S.LastFireFail)
        StatusBox.TextColor3 = C.ACCENT
        statusDot.BackgroundColor3 = C.ACCENT
    elseif CFG.Enabled then
        StatusBox.Text = string.format("Scanning | fires %d redir %d", S.Stats.Fires, S.Redirected or 0)
        StatusBox.TextColor3 = C.ACCENT
        statusDot.BackgroundColor3 = C.ACCENT
    else
        StatusBox.Text = "Aimbot off"
        StatusBox.TextColor3 = C.MUTED
        statusDot.BackgroundColor3 = C.MUTED
    end
    local t = (os.clock() % 1.2) / 1.2
    local pulse = 0.5 + 0.5 * math.sin(t * math.pi * 2)
    statusDot.BackgroundTransparency = 0.2 + 0.4 * pulse
end))

local function makeDraggable(handle, target, glow)
    local dragging = false
    local startPos, startAbs, glowAbs
    track(handle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragging = true
            startPos = input.Position
            startAbs = target.Position
            if glow then glowAbs = glow.Position end
        end
    end))
    track(UserInputService.InputChanged:Connect(function(input)
        if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
            or input.UserInputType == Enum.UserInputType.Touch) then
            local d = input.Position - startPos
            target.Position = UDim2.new(
                startAbs.X.Scale, startAbs.X.Offset + d.X,
                startAbs.Y.Scale, startAbs.Y.Offset + d.Y)
            if glow and glowAbs then
                glow.Position = UDim2.new(
                    glowAbs.X.Scale, glowAbs.X.Offset + d.X,
                    glowAbs.Y.Scale, glowAbs.Y.Offset + d.Y)
            end
        end
    end))
    track(UserInputService.InputEnded:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.MouseButton1
            or input.UserInputType == Enum.UserInputType.Touch then
            dragging = false
        end
    end))
end
makeDraggable(Header, Panel, PanelGlow)

local minimized = false
MinBtn.Activated:Connect(function()
    minimized = not minimized
    for _, item in ipairs({Body, TabBar, StatusBox, Info, statusDot}) do
        item.Visible = not minimized
    end
    Panel.Size = UDim2.fromOffset(PANEL_W, minimized and 44 or PANEL_H)
    PanelGlow.Size = UDim2.fromOffset(PANEL_W + 24, (minimized and 44 or PANEL_H) + 24)
    MinBtn.Text = minimized and "+" or "-"
end)

-- ============================================================
-- MOBILE VIRTUAL BUTTONS
-- ============================================================
if IS_TOUCH then
    if CFG.MobilePanelMinimized then
        CFG.MobilePanelMinimized = false
        saveConfig()
    end

    local VPanel = Instance.new("Frame")
    VPanel.Name = "VPanel"
    VPanel.BackgroundTransparency = 1
    VPanel.Size = UDim2.fromOffset(56, 0)
    VPanel.AutomaticSize = Enum.AutomaticSize.Y
    VPanel.ZIndex = 30
    VPanel.Parent = ScreenGui

    local function getViewport()
        local cam = workspace.CurrentCamera or Camera
        if not cam then return Vector2.new(1280, 720) end
        local vp = cam.ViewportSize
        if vp.X < 1 or vp.Y < 1 then
            return Vector2.new(1280, 720)
        end
        return vp
    end

    local function applyPosition()
        local vp = getViewport()
        local maxX = math.max(0, vp.X - 56)
        local maxY = math.max(0, vp.Y - 56)
        local x, y
        if CFG.MobilePanelX >= 0 and CFG.MobilePanelY >= 0 then
            x = math.clamp(CFG.MobilePanelX, 0, maxX)
            y = math.clamp(CFG.MobilePanelY, 0, maxY)
        else
            x = math.max(0, vp.X - 64)
            y = 60
        end
        VPanel.Position = UDim2.fromOffset(math.floor(x), math.floor(y))
    end
    applyPosition()

    track(workspace:GetPropertyChangedSignal("CurrentCamera"):Connect(function()
        local cam = workspace.CurrentCamera
        if cam then
            track(cam:GetPropertyChangedSignal("ViewportSize"):Connect(applyPosition))
        end
        applyPosition()
    end))
    local initialCam = workspace.CurrentCamera or Camera
    if initialCam then
        track(initialCam:GetPropertyChangedSignal("ViewportSize"):Connect(applyPosition))
    end

    local VLayout = Instance.new("UIListLayout")
    VLayout.Padding = UDim.new(0, 6)
    VLayout.SortOrder = Enum.SortOrder.LayoutOrder
    VLayout.Parent = VPanel

    local btnHolder = {}

    local function attachDrag(btn)
        local ps = {
            active = false, moved = false, suppress = false,
            dragInput = nil, startPos = nil,
            panelStartX = 0, panelStartY = 0,
        }
        track(btn.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.Touch
                or input.UserInputType == Enum.UserInputType.MouseButton1 then
                ps.active = true
                ps.moved = false
                ps.suppress = false
                ps.dragInput = input
                ps.startPos = input.Position
                local vp = getViewport()
                local p = VPanel.Position
                ps.panelStartX = p.X.Scale * vp.X + p.X.Offset
                ps.panelStartY = p.Y.Scale * vp.Y + p.Y.Offset
            end
        end))
        track(UserInputService.InputChanged:Connect(function(input)
            if not ps.active then return end
            local isDrag = (input == ps.dragInput)
                or (ps.dragInput
                    and ps.dragInput.UserInputType == Enum.UserInputType.MouseButton1
                    and input.UserInputType == Enum.UserInputType.MouseMovement)
            if not isDrag then return end
            local d = input.Position - ps.startPos
            if not ps.moved and d.Magnitude > 8 then
                ps.moved = true
                ps.suppress = true
            end
            if ps.moved then
                local vp = getViewport()
                local nx = math.clamp(ps.panelStartX + d.X, 0, math.max(0, vp.X - 56))
                local ny = math.clamp(ps.panelStartY + d.Y, 0, math.max(0, vp.Y - 56))
                VPanel.Position = UDim2.fromOffset(math.floor(nx), math.floor(ny))
            end
        end))
        track(UserInputService.InputEnded:Connect(function(input)
            if not ps.active then return end
            if input.UserInputType == Enum.UserInputType.Touch
                or input.UserInputType == Enum.UserInputType.MouseButton1 then
                ps.active = false
                if ps.moved then
                    CFG.MobilePanelX = math.floor(VPanel.Position.X.Offset)
                    CFG.MobilePanelY = math.floor(VPanel.Position.Y.Offset)
                    saveConfig()
                end
            end
        end))
        return ps
    end

    local MinBtn2 = Instance.new("TextButton")
    MinBtn2.LayoutOrder = 1
    MinBtn2.Size = UDim2.fromOffset(56, 56)
    MinBtn2.BackgroundColor3 = C.PANEL3
    MinBtn2.Text = "–"
    MinBtn2.TextColor3 = C.TEXT
    MinBtn2.Font = Enum.Font.GothamBold
    MinBtn2.TextSize = 22
    MinBtn2.BorderSizePixel = 0
    MinBtn2.AutoButtonColor = false
    MinBtn2.ZIndex = 31
    MinBtn2.Parent = VPanel
    corner(MinBtn2, 28)
    stroke(MinBtn2, C.ACCENT2, 2, 0.4)
    local minPS = attachDrag(MinBtn2)

    local function setMinimized(m)
        CFG.MobilePanelMinimized = m
        for _, b in ipairs(btnHolder) do b.Visible = not m end
        MinBtn2.Text = m and "+" or "–"
    end

    MinBtn2.Activated:Connect(function()
        if minPS.suppress then
            minPS.suppress = false
            return
        end
        setMinimized(not CFG.MobilePanelMinimized)
        saveConfig()
    end)

    local function vbtn(text, fn, getState, layoutOrder)
        local b = Instance.new("TextButton")
        b.LayoutOrder = layoutOrder
        b.Size = UDim2.fromOffset(56, 56)
        b.BackgroundColor3 = C.PANEL2
        b.Text = text
        b.TextColor3 = C.TEXT
        b.Font = Enum.Font.GothamBold
        b.TextSize = 18
        b.BorderSizePixel = 0
        b.AutoButtonColor = false
        b.ZIndex = 31
        b.Parent = VPanel
        corner(b, 28)
        local bStroke = stroke(b, C.ACCENT, 2, 0.4)

        local function refresh()
            if getState then
                local on = getState()
                tween(b, 0.15, { BackgroundColor3 = on and C.ACCENT or C.PANEL2 })
                tween(bStroke, 0.15, { Transparency = on and 0 or 0.4 })
            end
        end
        refresh()
        Refreshers[#Refreshers + 1] = refresh

        local ps = attachDrag(b)
        b.Activated:Connect(function()
            if ps.suppress then
                ps.suppress = false
                return
            end
            fn()
        end)
        btnHolder[#btnHolder + 1] = b
        return b
    end

    vbtn("M", function()
        Panel.Visible = not Panel.Visible
        PanelGlow.Visible = Panel.Visible
    end, nil, 2)

    vbtn("A", function()
        CFG.Enabled = not CFG.Enabled
        saveConfig()
        for _, r in ipairs(Refreshers) do r() end
    end, function() return CFG.Enabled end, 3)

    vbtn("E", function()
        CFG.ESP = not CFG.ESP
        saveConfig()
        for _, r in ipairs(Refreshers) do r() end
    end, function() return CFG.ESP end, 4)

    setMinimized(CFG.MobilePanelMinimized)
end

-- ============================================================
-- KEYBINDS
-- ============================================================
track(UserInputService.InputBegan:Connect(function(input, gp)
    if gp then return end
    if input.KeyCode == CFG.ToggleKey or input.KeyCode == CFG.ESPKey then
        if input.KeyCode == CFG.ToggleKey then CFG.Enabled = not CFG.Enabled
        else CFG.ESP = not CFG.ESP end
        saveConfig()
        for _, refresh in ipairs(Refreshers) do refresh() end
    elseif input.KeyCode == CFG.UIKey then
        Panel.Visible = not Panel.Visible
        PanelGlow.Visible = Panel.Visible
    end
end))
