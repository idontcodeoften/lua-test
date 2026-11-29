--============================================================
-- DrawingLibrary v2  —  centralized, cached, throttled,
-- feature-complete ESP library for Roblox.
--============================================================
local DrawingLibrary = {}

DrawingLibrary.Drawings       = {}
DrawingLibrary.Instances      = {}
DrawingLibrary.ESPConnections = {}
DrawingLibrary.Subjects       = {}
DrawingLibrary.SubjectListeners = {}
DrawingLibrary.Debug          = false
DrawingLibrary._systems       = {}

local Players          = game:GetService("Players")
local RunService       = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local LocalPlayer      = Players.LocalPlayer
local Camera           = workspace.CurrentCamera

--============================================================
-- GUI root (lazy)
--============================================================
local _gradGui
local function getRoot()
    local ok, hui = pcall(gethui)
    if ok and hui then return hui end
    return game:GetService("CoreGui")
end
local function getGradGui()
    if _gradGui and _gradGui.Parent then return _gradGui end
    local sg = Instance.new("ScreenGui")
    sg.Name           = "\0\0GradESP"
    sg.IgnoreGuiInset = true
    sg.ResetOnSpawn   = false
    sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    sg.DisplayOrder   = 10
    pcall(function() sg.Parent = getRoot() end)
    _gradGui = sg
    return sg
end

--============================================================
-- Utilities
--============================================================
local function buildSequence(colors)
    local n = #colors
    if n == 0 then return ColorSequence.new(Color3.new(1,1,1)) end
    if n == 1 then return ColorSequence.new(colors[1]) end
    local kps = {}
    for i = 1, n do kps[i] = ColorSequenceKeypoint.new((i-1)/(n-1), colors[i]) end
    return ColorSequence.new(kps)
end
local function patchColor(colors, index, newColor)
    local copy = {}
    for i, c in ipairs(colors) do copy[i] = c end
    copy[math.clamp(index, 1, #copy)] = newColor
    return copy, buildSequence(copy)
end
local function safeDisconnect(conn)
    if conn and conn.Disconnect then pcall(conn.Disconnect, conn) end
end
local function safeRemove(obj)
    if obj and obj.Remove then pcall(obj.Remove, obj) end
end

--============================================================
-- Subject system (kept for compatibility)
--============================================================
local function isSubject(p) return type(p) == "table" and p.IsPreview == true end
function DrawingLibrary:AddSubject(subject)
    if not subject or table.find(self.Subjects, subject) then return subject end
    table.insert(self.Subjects, subject)
    for _, listener in ipairs(self.SubjectListeners) do
        task.spawn(listener, subject)
    end
    return subject
end
DrawingLibrary.AttachPreview = DrawingLibrary.AddSubject

local function TrackSubjects(library, target, properties, setup)
    local lower = string.lower(target or "")
    if lower ~= "preview" and (lower ~= "all" or properties.Preview == false) then return end
    for _, subject in ipairs(library.Subjects) do setup(subject) end
    table.insert(library.SubjectListeners, setup)
end

--============================================================
-- Player reference cache (invalidate on CharacterAdded)
--============================================================
local PlayerRefs = {}

local function WatchPlayer(p)
    p.CharacterAdded:Connect(function() PlayerRefs[p] = nil end)
end
for _, p in ipairs(Players:GetPlayers()) do WatchPlayer(p) end
Players.PlayerAdded:Connect(WatchPlayer)
Players.PlayerRemoving:Connect(function(p) PlayerRefs[p] = nil end)

local function GetPlayerRefs(player)
    local refs = PlayerRefs[player]
    if refs and refs.character == player.Character then return refs end
    local char = player.Character
    if not char then PlayerRefs[player] = nil; return nil end
    refs = {
        character = char,
        humanoid  = char:FindFirstChildOfClass("Humanoid"),
        root      = char:FindFirstChild("HumanoidRootPart"),
        head      = char:FindFirstChild("Head"),
        primary   = char.PrimaryPart or char:FindFirstChild("HumanoidRootPart"),
    }
    PlayerRefs[player] = refs
    return refs
end

--============================================================
-- Per-frame caches (viewport & character box)
--============================================================
local FrameTick = 0
local ViewportCache = {}
local BoxCache      = {}

local function NewFrame()
    FrameTick = FrameTick + 1
    ViewportCache = { _frame = FrameTick }
    BoxCache      = { _frame = FrameTick }
end

local function Project(player, worldPos)
    if isSubject(player) then
        local pt, on = player:Project(worldPos)
        return Vector3.new(pt.X, pt.Y, 0), on
    end
    local key = tostring(worldPos)
    local c = ViewportCache[key]
    if c then return c[1], c[2] end
    local sp, os = Camera:WorldToViewportPoint(worldPos)
    ViewportCache[key] = { sp, os }
    return sp, os
end

local function GetCharacterBox(player)
    if BoxCache[player] ~= nil then
        local c = BoxCache[player]
        return c[1], c[2], c[3]
    end
    local refs = GetPlayerRefs(player)
    if not refs or not refs.root or not refs.head then
        BoxCache[player] = { nil, nil, false }
        return nil, nil, false
    end
    local rootSp, onScreen = Project(player, refs.root.Position)
    if not onScreen then
        BoxCache[player] = { nil, nil, false }
        return nil, nil, false
    end
    local headSp = Project(player, refs.head.Position + Vector3.new(0, 0.5, 0))
    local legSp  = Project(player, refs.root.Position - Vector3.new(0, 3, 0))
    local height = math.abs(headSp.Y - legSp.Y)
    local width  = height * 0.5
    local pos    = Vector2.new(rootSp.X - width * 0.5, headSp.Y)
    local size   = Vector2.new(width, height)
    BoxCache[player] = { pos, size, true }
    return pos, size, true
end

--============================================================
-- Shared visibility filter
--============================================================
local function ShouldRenderPlayer(player, props)
    if not props.Visible then return false end
    if player == LocalPlayer and not props.ShowLocal then return false end
    if isSubject(player) and not player:IsVisible() then return false end
    if not player.Parent then return false end
    if props.MaxDistance then
        local refs = GetPlayerRefs(player)
        if refs and refs.root then
            local camPos = isSubject(player) and player:CameraPosition()
                or Camera.CFrame.Position
            if (camPos - refs.root.Position).Magnitude > props.MaxDistance then
                return false
            end
        end
    end
    if props.IgnoreDead then
        local refs = GetPlayerRefs(player)
        if not refs or not refs.humanoid or refs.humanoid.Health <= 0 then
            return false
        end
    end
    if props.IgnoreTeammates and player.Team ~= nil
       and player.Team == LocalPlayer.Team then return false end
    if props.TeammatesOnly and not (player.Team ~= nil
       and player.Team == LocalPlayer.Team) then return false end
    if props.VisibilityFilter and not props.VisibilityFilter(player) then return false end
    return true
end

local function GetRenderColor(player, props, default)
    if props.ColorFilter then
        local c = props.ColorFilter(player)
        if c then return c end
    end
    return props.Color or default
end

--============================================================
-- Central render pipeline
--============================================================
local function RegisterSystem(sys)
    table.insert(DrawingLibrary._systems, sys)
    table.insert(DrawingLibrary.Drawings, sys)
    return sys
end

local function CreateSystem(props)
    return {
        _enabled        = true,
        _destroyed      = false,
        _accum          = 0,
        _updateInterval = (props.UpdateRate and props.UpdateRate > 0)
                          and (1 / props.UpdateRate) or 0,
    }
end

local function Central(dt)
    NewFrame()
    local systems = DrawingLibrary._systems
    for i = #systems, 1, -1 do
        if systems[i]._destroyed then table.remove(systems, i) end
    end
    for _, sys in ipairs(systems) do
        if not sys._enabled then goto continue end
        if sys._updateInterval > 0 then
            sys._accum = sys._accum + dt
            if sys._accum < sys._updateInterval then goto continue end
            sys._accum = 0
        end
        local ok, err = pcall(sys._render, sys, dt)
        if not ok and DrawingLibrary.Debug then
            warn("[DrawingLibrary] render error: " .. tostring(err))
        end
        ::continue::
    end
end
RunService.RenderStepped:Connect(Central)

--============================================================
-- Player-iteration helper for systems
--============================================================
local function ForEachTrackedPlayer(target, properties, objects, createFn, removeFn)
    local lower = string.lower(target or "")
    if lower == "all" then
        for _, p in ipairs(Players:GetPlayers()) do createFn(p) end
        table.insert(DrawingLibrary.ESPConnections,
            Players.PlayerAdded:Connect(createFn))
        table.insert(DrawingLibrary.ESPConnections,
            Players.PlayerRemoving:Connect(removeFn))
    elseif lower ~= "preview" then
        local p = Players:FindFirstChild(target)
        if p then createFn(p) end
    end
    TrackSubjects(DrawingLibrary, target, properties, createFn)
end

--============================================================
-- SHARED BOX DRAWING (used by box, corner-box, gradient)
--============================================================
local function CreateBoxBundle(props)
    local outline = Drawing.new("Square")
    outline.Color        = props.Color or Color3.new(1,1,1)
    outline.Thickness    = props.Thickness or 1
    outline.Transparency = props.Transparency or 1
    outline.Filled       = false
    outline.Visible      = false

    local border = Drawing.new("Square")
    border.Color        = props.BorderColor or Color3.new(0,0,0)
    border.Thickness    = props.BorderThickness or 1
    border.Transparency = 1
    border.Filled       = false
    border.Visible      = false

    local corners = {}
    if props.Corner then
        for i = 1, 8 do
            local ln = Drawing.new("Line")
            ln.Color        = props.CornerColor or props.Color or Color3.new(1,1,1)
            ln.Thickness    = props.CornerThickness or props.Thickness or 1
            ln.Transparency = props.Transparency or 1
            ln.Visible      = false
            corners[i] = ln
        end
    end

    local frame = Instance.new("Frame")
    frame.BorderSizePixel        = 0
    frame.BackgroundColor3       = Color3.new(1,1,1)
    frame.BackgroundTransparency = props.FillTransparency or 0.5
    frame.Visible                = false
    frame.ZIndex                 = 2
    frame.Parent                 = getGradGui()

    local uig = Instance.new("UIGradient")
    uig.Color    = buildSequence(props.GradientColors or {
        Color3.fromRGB(255,0,0), Color3.fromRGB(0,255,0), Color3.fromRGB(0,0,255),
    })
    uig.Rotation = props.GradientRotation or 0
    uig.Parent   = frame

    return { outline = outline, border = border, corners = corners,
             frame = frame, uig = uig,
             _lastColor = props.Color, _lastGradSig = nil }
end

local function DestroyBoxBundle(b)
    safeRemove(b.outline)
    safeRemove(b.border)
    for _, ln in ipairs(b.corners) do safeRemove(ln) end
    if b.frame then b.frame:Destroy() end
end

local function UpdateBoxBundle(b, player, props, pos, size, spin)
    local color = GetRenderColor(player, props, Color3.new(1,1,1))

    -- Outline
    b.outline.Position     = pos
    b.outline.Size         = size
    b.outline.Color        = color
    b.outline.Thickness    = props.Thickness or 1
    b.outline.Transparency = props.Transparency or 1
    b.outline.Visible      = true

    -- Border
    if props.ShowBorder then
        b.border.Position  = pos
        b.border.Size      = size
        b.border.Thickness = props.BorderThickness or 1
        b.border.Visible   = true
    else
        b.border.Visible = false
    end

    -- Corner lines
    if props.Corner and #b.corners == 8 then
        local segX, segY = size.X * 0.25, size.Y * 0.25
        local x1, y1, x2, y2 = pos.X, pos.Y, pos.X + size.X, pos.Y + size.Y
        local segs = {
            { x1, y1, x1+segX, y1 }, { x1, y1, x1, y1+segY },
            { x2, y1, x2-segX, y1 }, { x2, y1, x2, y1+segY },
            { x1, y2, x1+segX, y2 }, { x1, y2, x1, y2-segY },
            { x2, y2, x2-segX, y2 }, { x2, y2, x2, y2-segY },
        }
        for i, s in ipairs(segs) do
            local ln = b.corners[i]
            ln.From         = Vector2.new(s[1], s[2])
            ln.To           = Vector2.new(s[3], s[4])
            ln.Color        = props.CornerColor or color
            ln.Thickness    = props.CornerThickness or props.Thickness or 1
            ln.Transparency = props.Transparency or 1
            ln.Visible      = true
        end
    end

    -- Gradient fill (only if enabled)
    local gradOn = props.Gradient ~= false
    if gradOn and props.Fill ~= false then
        b.frame.Position             = UDim2.fromOffset(pos.X, pos.Y)
        b.frame.Size                 = UDim2.fromOffset(size.X, size.Y)
        b.frame.BackgroundTransparency = props.FillTransparency or 0.5
        b.frame.Visible              = true
        b.uig.Enabled                = true
        -- Only rebuild ColorSequence if colors changed
        local gcol = props.GradientColors
        local sig = gcol and table.concat(
            { tostring(#gcol), tostring(gcol[1]), tostring(gcol[#gcol]) }, "|") or "def"
        if sig ~= b._lastGradSig then
            b.uig.Color      = buildSequence(gcol or {
                Color3.fromRGB(255,0,0), Color3.fromRGB(0,255,0), Color3.fromRGB(0,0,255) })
            b._lastGradSig   = sig
        end
        if props.GradientSpin ~= false then
            b.uig.Rotation = spin % 360
        end
    else
        b.frame.Visible = false
    end
end

local function HideBoxBundle(b)
    b.outline.Visible = false
    b.border.Visible  = false
    b.frame.Visible   = false
    for _, ln in ipairs(b.corners) do ln.Visible = false end
end

--============================================================
-- MakeBox
--============================================================
function DrawingLibrary:MakeBox(targetOrProperties, properties)
    -- Table overload: create a static drawing
    if type(targetOrProperties) == "table" and not properties then
        local p = targetOrProperties
        local box = Drawing.new("Square")
        box.Visible      = p.Visible      or false
        box.Color        = p.Color        or Color3.new(1,1,1)
        box.Thickness    = p.Thickness    or 1
        box.Transparency = p.Transparency or 1
        box.Filled       = p.Filled       or false
        box.Position     = p.Position     or Vector2.new(0,0)
        box.Size         = p.Size         or Vector2.new(100,100)
        return RegisterSystem({
            _enabled = false, _destroyed = false,
            Object = box,
            UpdateVisible = function(self, s) self.Object.Visible = s end,
            UpdateColor   = function(self, c) self.Object.Color   = c end,
            Destroy       = function(self) safeRemove(self.Object); self._destroyed = true end,
            Remove        = function(self) self:Destroy() end,
        })
    end

    properties = properties or {}
    local props = properties
    local objects = {}
    local system  = CreateSystem(props)
    local spin    = 0

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        objects[player] = CreateBoxBundle(props)
    end
    local function removeFor(player)
        local b = objects[player]
        if b then DestroyBoxBundle(b); objects[player] = nil end
    end

    ForEachTrackedPlayer(targetOrProperties, props, objects, createFor, removeFor)

    system._render = function(self, dt)
        spin = (spin + dt * (props.GradientSpeed or 0)) % 360
        for player, b in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then
                HideBoxBundle(b) goto next
            end
            local pos, size, onScreen = GetCharacterBox(player)
            if not onScreen then HideBoxBundle(b) goto next end
            UpdateBoxBundle(b, player, props, pos, size, spin)
            ::next::
        end
    end

    system.UpdateVisible = function(self, s)
        props.Visible = s
        if not s then
            for _, b in pairs(objects) do HideBoxBundle(b) end
        end
    end
    system.UpdateColor          = function(self, c) props.Color = c end
    system.UpdateThickness      = function(self, t) props.Thickness = t end
    system.UpdateGradientColors = function(self, cols) props.GradientColors = cols; for _, b in pairs(objects) do b._lastGradSig = nil end end
    system.UpdateGradientColor  = function(self, i, c)
        local new, _ = patchColor(props.GradientColors or { Color3.new(1,0,0), Color3.new(0,1,0), Color3.new(0,0,1) }, i, c)
        props.GradientColors = new
        for _, b in pairs(objects) do b._lastGradSig = nil end
    end
    system.UpdateGradient       = function(self, s) props.Gradient = s end
    system.UpdateGradientSpin   = function(self, s) props.GradientSpin = s end
    system.UpdateGradientSpeed  = function(self, s) props.GradientSpeed = s end
    system.UpdateFill           = function(self, s) props.Fill = s end
    system.UpdateFillTransparency = function(self, a) props.FillTransparency = a end
    system.UpdateTeamCheck      = function(self, s) props.IgnoreTeammates = s end
    system.UpdateTeammatesOnly  = function(self, s) props.TeammatesOnly = s end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end

    return RegisterSystem(system)
end

--============================================================
-- MakeText / MakeName
--============================================================
function DrawingLibrary:MakeText(targetOrProperties, properties)
    if type(targetOrProperties) == "table" and not properties then
        local p = targetOrProperties
        local t = Drawing.new("Text")
        t.Visible      = p.Visible      or false
        t.Color        = p.Color        or Color3.new(1,1,1)
        t.Text         = p.Text         or "Text"
        t.Size         = p.Size         or 16
        t.Center       = p.Center       ~= false
        t.Outline      = p.Outline      ~= false
        t.OutlineColor = p.OutlineColor or Color3.new(0,0,0)
        t.Position     = p.Position     or Vector2.new(0,0)
        t.Font         = p.Font         or 2
        return RegisterSystem({
            _enabled = false, _destroyed = false,
            Object = t,
            UpdateText     = function(self, v) self.Object.Text     = tostring(v) end,
            UpdateSize     = function(self, v) self.Object.Size     = v end,
            UpdateFont     = function(self, v) self.Object.Font     = v end,
            UpdatePosition = function(self, v) self.Object.Position = v end,
            UpdateColor    = function(self, v) self.Object.Color    = v end,
            UpdateVisible  = function(self, v) self.Object.Visible  = v end,
            Destroy        = function(self) safeRemove(self.Object); self._destroyed = true end,
            Remove         = function(self) self:Destroy() end,
        })
    end

    if type(targetOrProperties) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        local t = Drawing.new("Text")
        t.Center       = props.Center ~= false
        t.Outline      = props.Outline ~= false
        t.OutlineColor = props.OutlineColor or Color3.new(0,0,0)
        t.Font         = props.Font or 2
        t.Visible      = false
        objects[player] = { obj = t, _lastText = nil }
    end
    local function removeFor(player)
        local b = objects[player]
        if b then safeRemove(b.obj); objects[player] = nil end
    end
    ForEachTrackedPlayer(targetOrProperties, props, objects, createFor, removeFor)

    system._render = function(self)
        for player, b in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then b.obj.Visible = false; goto next end
            local pos, size, onScreen = GetCharacterBox(player)
            if not onScreen then b.obj.Visible = false; goto next end

            local refs = GetPlayerRefs(player)
            local humanoid = refs and refs.humanoid
            local textContent = props.Text or "Name"
            local finalStr = ""

            if type(textContent) == "function" then
                local ok, res = pcall(textContent, player)
                finalStr = ok and tostring(res or "") or ""
            elseif string.find(textContent, "[health]", 1, true) then
                local hp = humanoid and math.floor(humanoid.Health) or 0
                finalStr = string.gsub(textContent, "%[health%]", tostring(hp))
            elseif string.lower(textContent) == "health" then
                finalStr = "HP: " .. tostring(humanoid and math.floor(humanoid.Health) or 0)
            else
                finalStr = textContent
            end

            -- Only update if text changed (dirty flag)
            if finalStr ~= b._lastText then
                b.obj.Text = finalStr
                b._lastText = finalStr
            end
            local tSize = props.Size or 16
            b.obj.Size = tSize
            b.obj.Font = props.Font or 2
            b.obj.Position = Vector2.new(pos.X + size.X/2, pos.Y - tSize - 2)
            b.obj.Color    = GetRenderColor(player, props, Color3.new(1,1,1))
            b.obj.Visible  = true
            ::next::
        end
    end

    system.UpdateVisible = function(self, s)
        props.Visible = s
        if not s then for _, b in pairs(objects) do b.obj.Visible = false end end
    end
    system.UpdateText   = function(self, v) props.Text = v; for _, b in pairs(objects) do b._lastText = nil end end
    system.UpdateColor  = function(self, c) props.Color = c end
    system.UpdateSize   = function(self, s) props.Size = s end
    system.UpdateFont   = function(self, f) props.Font = f end
    system.UpdateTeamCheck = function(self, s) props.IgnoreTeammates = s end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

function DrawingLibrary:MakeName(target, properties)
    properties = properties or {}
    if type(target) == "string" then
        properties.Text = function(p) return p.Name end
    end
    return self:MakeText(target, properties)
end

--============================================================
-- MakeLine (tracer)
--============================================================
function DrawingLibrary:MakeLine(targetOrProperties, properties)
    if type(targetOrProperties) == "table" and not properties then
        local p = targetOrProperties
        local ln = Drawing.new("Line")
        ln.Visible      = p.Visible      or false
        ln.Color        = p.Color        or Color3.new(1,1,1)
        ln.Thickness    = p.Thickness    or 1
        ln.Transparency = p.Transparency or 1
        ln.From         = p.From         or Vector2.new(0,0)
        ln.To           = p.To           or Vector2.new(100,100)
        return RegisterSystem({
            _enabled = false, _destroyed = false,
            Object = ln,
            UpdateVisible = function(self, s) self.Object.Visible = s end,
            Destroy       = function(self) safeRemove(self.Object); self._destroyed = true end,
            Remove        = function(self) self:Destroy() end,
        })
    end

    if type(targetOrProperties) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        local ln = Drawing.new("Line")
        ln.Color        = props.Color or Color3.new(1,1,1)
        ln.Thickness    = props.Thickness or 1
        ln.Transparency = props.Transparency or 1
        ln.Visible      = false
        objects[player] = ln
    end
    local function removeFor(player)
        if objects[player] then safeRemove(objects[player]); objects[player] = nil end
    end
    ForEachTrackedPlayer(targetOrProperties, props, objects, createFor, removeFor)

    system._render = function(self)
        local vp = Camera.ViewportSize
        for player, ln in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then ln.Visible = false; goto next end
            local pos, size, onScreen = GetCharacterBox(player)
            if not onScreen then ln.Visible = false; goto next end
            local from = isSubject(player) and player:Origin() or props.From
                or Vector2.new(vp.X / 2, vp.Y)
            ln.From    = from
            ln.To      = Vector2.new(pos.X + size.X/2, pos.Y + size.Y)
            ln.Color   = GetRenderColor(player, props, Color3.new(1,1,1))
            ln.Visible = true
            ::next::
        end
    end

    system.UpdateVisible = function(self, s) props.Visible = s end
    system.UpdateColor   = function(self, c) props.Color = c end
    system.UpdateThickness = function(self, t) props.Thickness = t end
    system.UpdateTeamCheck = function(self, s) props.IgnoreTeammates = s end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeSkeleton  (R6 + R15)
--============================================================
local R15_BONES = {
    { "Head",          "UpperTorso"     },
    { "UpperTorso",    "LowerTorso"     },
    { "UpperTorso",    "LeftUpperArm"   },
    { "LeftUpperArm",  "LeftLowerArm"   },
    { "LeftLowerArm",  "LeftHand"       },
    { "UpperTorso",    "RightUpperArm"  },
    { "RightUpperArm", "RightLowerArm"  },
    { "RightLowerArm", "RightHand"      },
    { "LowerTorso",    "LeftUpperLeg"   },
    { "LeftUpperLeg",  "LeftLowerLeg"   },
    { "LeftLowerLeg",  "LeftFoot"       },
    { "LowerTorso",    "RightUpperLeg"  },
    { "RightUpperLeg", "RightLowerLeg"  },
    { "RightLowerLeg", "RightFoot"      },
}
local R6_BONES = {
    { "Head",      "Torso"     },
    { "Torso",     "Left Arm"  },
    { "Torso",     "Right Arm" },
    { "Torso",     "Left Leg"  },
    { "Torso",     "Right Leg" },
}
local R15_POINTS = { "Head","UpperTorso","LowerTorso","LeftUpperArm","LeftLowerArm",
                     "LeftHand","RightUpperArm","RightLowerArm","RightHand",
                     "LeftUpperLeg","LeftLowerLeg","LeftFoot",
                     "RightUpperLeg","RightLowerLeg","RightFoot" }
local R6_POINTS  = { "Head","Torso","Left Arm","Right Arm","Left Leg","Right Leg" }

function DrawingLibrary:MakeSkeleton(target, properties)
    if type(target) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        local lines = {}
        for _ = 1, 15 do
            local ln = Drawing.new("Line")
            ln.Color        = props.Color or Color3.new(1,1,1)
            ln.Thickness    = props.Thickness or 1
            ln.Transparency = props.Transparency or 1
            ln.Visible      = false
            table.insert(lines, ln)
        end
        objects[player] = { lines = lines, mode = nil }
    end
    local function removeFor(player)
        local b = objects[player]
        if b then for _, ln in ipairs(b.lines) do safeRemove(ln) end; objects[player] = nil end
    end
    ForEachTrackedPlayer(target, props, objects, createFor, removeFor)

    system._render = function(self)
        for player, b in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then
                for _, ln in ipairs(b.lines) do ln.Visible = false end
                goto next
            end
            local refs = GetPlayerRefs(player)
            if not refs or not refs.character then goto hide end

            -- Detect rig type once
            local bones, points
            if refs.character:FindFirstChild("UpperTorso") then
                bones, points = R15_BONES, R15_POINTS
            else
                bones, points = R6_BONES, R6_POINTS
            end

            local color = GetRenderColor(player, props, Color3.new(1,1,1))
            local idx = 1
            for _, pair in ipairs(bones) do
                local a = refs.character:FindFirstChild(pair[1])
                local c = refs.character:FindFirstChild(pair[2])
                if a and c then
                    local pa, onA = Project(player, a.Position)
                    local pc, onC = Project(player, c.Position)
                    local ln = b.lines[idx]
                    if ln and onA and onC then
                        ln.From         = Vector2.new(pa.X, pa.Y)
                        ln.To           = Vector2.new(pc.X, pc.Y)
                        ln.Color        = color
                        ln.Thickness    = props.Thickness or 1
                        ln.Transparency = props.Transparency or 1
                        ln.Visible      = true
                    elseif ln then
                        ln.Visible = false
                    end
                    idx = idx + 1
                end
            end
            for i = idx, #b.lines do b.lines[i].Visible = false end
            goto next
            ::hide::
            for _, ln in ipairs(b.lines) do ln.Visible = false end
            ::next::
        end
    end

    system.UpdateVisible = function(self, s) props.Visible = s end
    system.UpdateColor   = function(self, c) props.Color = c end
    system.UpdateThickness = function(self, t) props.Thickness = t end
    system.UpdateTeamCheck = function(self, s) props.IgnoreTeammates = s end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeHeadDot
--============================================================
function DrawingLibrary:MakeHeadDot(target, properties)
    if type(target) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)
    local radius  = props.Radius or 3

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        local c = Drawing.new("Circle")
        c.Filled    = true
        c.Radius    = radius
        c.NumSides  = 12
        c.Thickness = 1
        c.Visible   = false
        objects[player] = c
    end
    local function removeFor(player)
        if objects[player] then safeRemove(objects[player]); objects[player] = nil end
    end
    ForEachTrackedPlayer(target, props, objects, createFor, removeFor)

    system._render = function(self)
        for player, c in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then c.Visible = false; goto next end
            local refs = GetPlayerRefs(player)
            if not refs or not refs.head then c.Visible = false; goto next end
            local sp, on = Project(player, refs.head.Position)
            if not on then c.Visible = false; goto next end
            c.Position     = Vector2.new(sp.X, sp.Y)
            c.Radius       = radius
            c.Color        = GetRenderColor(player, props, Color3.new(1,0,0))
            c.Transparency = props.Transparency or 1
            c.Visible      = true
            ::next::
        end
    end
    system.UpdateVisible = function(self, s) props.Visible = s end
    system.UpdateColor   = function(self, c) props.Color = c end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeDistance
--============================================================
function DrawingLibrary:MakeDistance(target, properties)
    if type(target) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        local t = Drawing.new("Text")
        t.Center       = true
        t.Outline      = true
        t.OutlineColor = Color3.new(0,0,0)
        t.Font         = 2
        t.Size         = props.Size or 13
        t.Visible      = false
        objects[player] = { obj = t, _last = nil }
    end
    local function removeFor(player)
        local b = objects[player]
        if b then safeRemove(b.obj); objects[player] = nil end
    end
    ForEachTrackedPlayer(target, props, objects, createFor, removeFor)

    system._render = function(self)
        local camPos = Camera.CFrame.Position
        for player, b in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then b.obj.Visible = false; goto next end
            local refs = GetPlayerRefs(player)
            if not refs or not refs.root then b.obj.Visible = false; goto next end
            local pos, size, onScreen = GetCharacterBox(player)
            if not onScreen then b.obj.Visible = false; goto next end

            local cam = isSubject(player) and player:CameraPosition() or camPos
            local dist = math.floor((cam - refs.root.Position).Magnitude)
            local text = tostring(dist) .. "m"
            if text ~= b._last then b.obj.Text = text; b._last = text end
            b.obj.Size     = props.Size or 13
            b.obj.Color    = GetRenderColor(player, props, Color3.new(1,1,1))
            b.obj.Position = Vector2.new(pos.X + size.X/2, pos.Y + size.Y + 2)
            b.obj.Visible  = true
            ::next::
        end
    end
    system.UpdateVisible = function(self, s) props.Visible = s end
    system.UpdateColor   = function(self, c) props.Color = c end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeArrow  (offscreen pointer)
--============================================================
function DrawingLibrary:MakeArrow(target, properties)
    if type(target) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end
        local tri = Drawing.new("Triangle")
        tri.Filled = true
        tri.Thickness = 1
        tri.Visible = false
        objects[player] = tri
    end
    local function removeFor(player)
        if objects[player] then safeRemove(objects[player]); objects[player] = nil end
    end
    ForEachTrackedPlayer(target, props, objects, createFor, removeFor)

    system._render = function(self)
        local vp = Camera.ViewportSize
        local cx, cy = vp.X / 2, vp.Y / 2
        local R = props.Radius or 100
        for player, tri in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then tri.Visible = false; goto next end
            local refs = GetPlayerRefs(player)
            if not refs or not refs.root then tri.Visible = false; goto next end
            local sp, on = Project(player, refs.root.Position)
            if on then tri.Visible = false; goto next end
            -- clamp to viewport radius around center
            local dx, dy = sp.X - cx, sp.Y - cy
            local ang = math.atan2(dy, dx)
            local px, py = cx + math.cos(ang) * R, cy + math.sin(ang) * R
            -- triangle pointing along (ang)
            local a1 = ang + math.rad(140)
            local a2 = ang - math.rad(140)
            tri.PointA = Vector2.new(px, py)
            tri.PointB = Vector2.new(px + math.cos(a1)*10, py + math.sin(a1)*10)
            tri.PointC = Vector2.new(px + math.cos(a2)*10, py + math.sin(a2)*10)
            tri.Color = GetRenderColor(player, props, Color3.new(1,1,1))
            tri.Visible = true
            ::next::
        end
    end
    system.UpdateVisible = function(self, s) props.Visible = s end
    system.UpdateColor   = function(self, c) props.Color = c end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeHealthBar  (optimized)
--============================================================
local function GetWeaponName(player, character, customPath)
    if customPath then
        if typeof(customPath) == "Instance" then return customPath.Name end
        if type(customPath) == "string" then
            local root = game
            for seg in string.gmatch(customPath, "[^/]+") do
                root = root:FindFirstChild(seg)
                if not root then break end
            end
            if root then return root.Name end
        end
    end
    if character then
        for _, obj in ipairs(character:GetChildren()) do
            if obj:IsA("Tool") then return obj.Name end
        end
    end
    if player then
        local bp = player:FindFirstChild("Backpack")
        if bp then
            for _, obj in ipairs(bp:GetChildren()) do
                if obj:IsA("Tool") then return obj.Name end
            end
        end
    end
    return "None"
end

function DrawingLibrary:MakeHealthBar(target, properties)
    if type(target) ~= "string" then return end
    local props = properties or {}
    local objects = {}
    local system  = CreateSystem(props)
    local gui     = getGradGui()

    local function defaultColors()
        return props.GradientColors or {
            Color3.fromRGB(255,0,0), Color3.fromRGB(255,200,0), Color3.fromRGB(0,255,0) }
    end

    local function createFor(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        if objects[player] then return end

        local bg = Instance.new("Frame")
        bg.BorderSizePixel        = 0
        bg.BackgroundColor3       = props.BackgroundColor or Color3.fromRGB(0,0,0)
        bg.BackgroundTransparency = props.BackgroundAlpha or 0.5
        bg.Visible                = false
        bg.ZIndex                 = 2
        bg.Parent                 = gui

        local fill = Instance.new("Frame")
        fill.BorderSizePixel        = 0
        fill.BackgroundColor3       = Color3.new(1,1,1)
        fill.BackgroundTransparency = props.BarTransparency or 0
        fill.Visible                = false
        fill.ZIndex                 = 3
        fill.Parent                 = gui

        local uig = Instance.new("UIGradient")
        uig.Color    = buildSequence(defaultColors())
        uig.Rotation = 270
        uig.Parent   = fill

        local distText = Drawing.new("Text")
        distText.Center = true; distText.Outline = true
        distText.OutlineColor = Color3.new(0,0,0); distText.Font = 2
        distText.Color = props.DistanceColor or Color3.new(1,1,1)
        distText.Size  = props.DistanceSize or 13
        distText.Visible = false

        local weapText = Drawing.new("Text")
        weapText.Center = true; weapText.Outline = true
        weapText.OutlineColor = Color3.new(0,0,0); weapText.Font = 2
        weapText.Color = props.WeaponColor or Color3.new(1,1,1)
        weapText.Size  = props.WeaponSize or 13
        weapText.Visible = false

        objects[player] = { bg = bg, fill = fill, uig = uig,
                            distText = distText, weapText = weapText,
                            _lastW = nil }
    end
    local function removeFor(player)
        local b = objects[player]
        if not b then return end
        b.bg:Destroy(); b.fill:Destroy()
        safeRemove(b.distText); safeRemove(b.weapText)
        objects[player] = nil
    end
    ForEachTrackedPlayer(target, props, objects, createFor, removeFor)

    system._render = function(self)
        local worldCam = Camera.CFrame.Position
        for player, b in pairs(objects) do
            if not ShouldRenderPlayer(player, props) then
                b.bg.Visible = false; b.fill.Visible = false
                b.distText.Visible = false; b.weapText.Visible = false
                goto next
            end
            local refs = GetPlayerRefs(player)
            if not refs or not refs.humanoid then goto hide end
            local hum = refs.humanoid
            if hum.Health <= 0 then goto hide end
            local pos, size, onScreen = GetCharacterBox(player)
            if not onScreen then goto hide end

            local barW = props.BarWidth or 4
            local off  = props.Offset or 6
            local bx   = pos.X - off - barW
            local by   = pos.Y
            local bh   = size.Y
            local maxH = hum.MaxHealth > 0 and hum.MaxHealth or 100
            local frac = math.clamp(hum.Health / maxH, 0, 1)
            local barH = bh * frac

            b.bg.Position             = UDim2.fromOffset(bx - 1, by - 1)
            b.bg.Size                 = UDim2.fromOffset(barW + 2, bh + 2)
            b.bg.Visible              = true
            b.fill.Position           = UDim2.fromOffset(bx, by + (bh - barH))
            b.fill.Size               = UDim2.fromOffset(barW, barH)
            b.fill.Visible            = true
            b.uig.Enabled             = props.Gradient ~= false

            if props.ShowDistance then
                local cam = isSubject(player) and player:CameraPosition() or worldCam
                local d = refs.primary
                    and math.floor((cam - refs.primary.Position).Magnitude) or 0
                b.distText.Text     = tostring(d) .. "m"
                b.distText.Size     = props.DistanceSize or 13
                b.distText.Position = Vector2.new(pos.X + size.X/2, pos.Y + size.Y + 2)
                b.distText.Visible  = true
            else
                b.distText.Visible = false
            end

            if props.ShowWeapon then
                local wn = GetWeaponName(player, refs.character, props.WeaponPath)
                if wn ~= b._lastW then b.weapText.Text = "[" .. wn .. "]"; b._lastW = wn end
                local yOff = props.ShowDistance and 16 or 2
                b.weapText.Size     = props.WeaponSize or 13
                b.weapText.Position = Vector2.new(pos.X + size.X/2, pos.Y + size.Y + yOff)
                b.weapText.Visible  = true
            else
                b.weapText.Visible = false
            end
            goto next
            ::hide::
            b.bg.Visible = false; b.fill.Visible = false
            b.distText.Visible = false; b.weapText.Visible = false
            ::next::
        end
    end

    system.UpdateVisible = function(self, s) props.Visible = s end
    system.UpdateGradientColors = function(self, c) props.GradientColors = c; for _, b in pairs(objects) do b.uig.Color = buildSequence(c) end end
    system.UpdateGradient      = function(self, s) props.Gradient = s end
    system.UpdateBarTransparency   = function(self, a) props.BarTransparency   = a end
    system.UpdateBackgroundAlpha   = function(self, a) props.BackgroundAlpha   = a end
    system.UpdateBackgroundColor   = function(self, c) props.BackgroundColor   = c end
    system.UpdateBarWidth          = function(self, w) props.BarWidth          = w end
    system.UpdateTeamCheck         = function(self, s) props.IgnoreTeammates   = s end
    system.UpdateTeammatesOnly     = function(self, s) props.TeammatesOnly     = s end
    system.Destroy = function(self)
        for p in pairs(objects) do removeFor(p) end
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeHighlight
--============================================================
function DrawingLibrary:MakeHighlight(targetOrProperties, properties)
    if type(targetOrProperties) == "table" and not properties then
        local p = targetOrProperties
        local hl = Instance.new("Highlight")
        hl.Adornee             = p.Adornee
        hl.Parent              = p.Parent or getRoot()
        hl.FillColor           = p.FillColor or Color3.new(1,1,1)
        hl.OutlineColor        = p.OutlineColor or Color3.new(1,1,1)
        hl.FillTransparency    = p.FillTransparency or 0.5
        hl.OutlineTransparency = p.OutlineTransparency or 0
        hl.DepthMode           = p.DepthMode or Enum.HighlightDepthMode.AlwaysOnTop
        hl.Enabled             = p.Enabled ~= false
        return RegisterSystem({
            _enabled = false, _destroyed = false,
            Object = hl,
            Destroy = function(self) if self.Object then self.Object:Destroy() end; self._destroyed = true end,
            Remove  = function(self) self:Destroy() end,
        })
    end

    if type(targetOrProperties) ~= "string" then return end
    local target = targetOrProperties
    local props  = properties or {}
    local highlights = {}
    local conns = {}
    local system = CreateSystem(props)

    local function setupHighlight(player)
        if player == LocalPlayer and not props.ShowLocal then return end
        local function onChar(char)
            if highlights[player] then highlights[player]:Destroy() end
            local hl = Instance.new("Highlight")
            hl.Adornee             = char
            hl.Parent              = props.Parent or getRoot()
            hl.FillColor           = props.FillColor or Color3.new(1,1,1)
            hl.OutlineColor        = props.OutlineColor or Color3.new(1,1,1)
            hl.FillTransparency    = props.FillTransparency or 0.5
            hl.OutlineTransparency = props.OutlineTransparency or 0
            hl.DepthMode           = props.DepthMode or Enum.HighlightDepthMode.AlwaysOnTop
            hl.Enabled             = props.Enabled ~= false
            highlights[player]     = hl
        end
        if player.Character then onChar(player.Character) end
        table.insert(conns, player.CharacterAdded:Connect(onChar))
    end

    local lower = string.lower(target)
    if lower == "all" then
        for _, p in ipairs(Players:GetPlayers()) do setupHighlight(p) end
        table.insert(conns, Players.PlayerAdded:Connect(setupHighlight))
    elseif lower ~= "preview" then
        local p = Players:FindFirstChild(target)
        if p then setupHighlight(p) end
    end
    TrackSubjects(DrawingLibrary, target, props, setupHighlight)

    system._render = function(self)
        for player, hl in pairs(highlights) do
            if not hl.Parent then continue end
            local enabled = props.Enabled ~= false
            if props.IgnoreTeammates and player.Team ~= nil
               and player.Team == LocalPlayer.Team then enabled = false end
            if props.TeamColors then
                local team  = player.Team
                local color = (team and props.TeamColors[team.Name])
                    or props.TeamColors.Default or Color3.new(1,1,1)
                hl.FillColor    = color
                hl.OutlineColor = color
            end
            hl.Enabled = enabled
        end
    end

    system.UpdateVisible = function(self, s) props.Enabled = s end
    system.UpdateColor   = function(self, c) props.FillColor = c end
    system.UpdateTeamCheck = function(self, s) props.IgnoreTeammates = s end
    system.Destroy = function(self)
        for _, c in ipairs(conns) do safeDisconnect(c) end
        for _, hl in pairs(highlights) do if hl.Parent then hl:Destroy() end end
        highlights = {}
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end
    return RegisterSystem(system)
end

--============================================================
-- MakeCircle / MakeFov
--============================================================
function DrawingLibrary:MakeCircle(properties)
    local p = properties or {}
    local c = Drawing.new("Circle")
    c.Visible      = p.Visible      or false
    c.Color        = p.Color        or Color3.new(1,1,1)
    c.Thickness    = p.Thickness    or 1
    c.Transparency = p.Transparency or 1
    c.Filled       = p.Filled       or false
    c.Position     = p.Position     or Vector2.new(0,0)
    c.Radius       = p.Radius       or 50
    c.NumSides     = p.NumSides     or 50
    return RegisterSystem({
        _enabled = false, _destroyed = false,
        Object = c,
        UpdateVisible = function(self, s) self.Object.Visible = s end,
        UpdateRadius  = function(self, r) self.Object.Radius  = r end,
        UpdateColor   = function(self, col) self.Object.Color = col end,
        Destroy = function(self) safeRemove(self.Object); self._destroyed = true end,
        Remove  = function(self) self:Destroy() end,
    })
end

function DrawingLibrary:MakeFov(properties)
    local props = properties or {}
    local radius   = props.Radius or 100
    local isMobile = UserInputService.TouchEnabled and not UserInputService.MouseEnabled

    local circle = Drawing.new("Circle")
    circle.Color        = props.Color or Color3.new(1,1,1)
    circle.Thickness    = props.Thickness or 1
    circle.Transparency = props.Transparency or 1
    circle.Filled       = false
    circle.Radius       = radius
    circle.NumSides     = props.NumSides or 64
    circle.Visible      = props.Visible or false

    local frame = Instance.new("Frame")
    frame.BorderSizePixel        = 0
    frame.BackgroundColor3       = Color3.new(1,1,1)
    frame.BackgroundTransparency = props.FillTransparency or 0.7
    frame.Size    = UDim2.fromOffset(radius*2, radius*2)
    frame.Visible = false
    frame.ZIndex  = 2
    frame.Parent  = getGradGui()
    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(1, 0)
    corner.Parent = frame
    local uig = Instance.new("UIGradient")
    uig.Color = buildSequence(props.GradientColors or {
        Color3.fromRGB(255,0,0), Color3.fromRGB(0,255,0), Color3.fromRGB(0,0,255) })
    uig.Parent = frame

    local system = CreateSystem(props)
    local spin = 0

    system._render = function(self, dt)
        if not circle then return end
        local center
        if isMobile then
            local vp = Camera.ViewportSize
            center = Vector2.new(vp.X / 2, vp.Y / 2)
        else
            center = UserInputService:GetMouseLocation()
        end
        local r = circle.Radius
        circle.Position = center
        frame.Position  = UDim2.fromOffset(center.X - r, center.Y - r)
        frame.Size      = UDim2.fromOffset(r*2, r*2)
        frame.Visible   = props.Gradient ~= false and props.Fill ~= false and props.Visible
        circle.Visible  = props.Visible
        if props.GradientSpin ~= false and props.GradientSpeed then
            spin = (spin + dt * props.GradientSpeed) % 360
            uig.Rotation = spin
        end
    end

    system.Circle = circle
    system.Frame  = frame
    system.UpdateVisible = function(self, s) props.Visible = s; circle.Visible = s end
    system.UpdateRadius  = function(self, r) circle.Radius = r; radius = r end
    system.UpdateColor   = function(self, c) circle.Color  = c end
    system.UpdateGradientColors = function(self, cols) uig.Color = buildSequence(cols); props.GradientColors = cols end
    system.Destroy = function(self)
        safeRemove(circle); frame:Destroy()
        self._destroyed = true
    end
    system.Remove = function(self) self:Destroy() end

    -- Backwards-compat GetClosestPlayer
    function system.GetClosestPlayer(self)
        local closest, shortest = nil, circle.Radius
        for _, player in ipairs(Players:GetPlayers()) do
            if player == LocalPlayer then goto skip end
            local refs = GetPlayerRefs(player)
            if not refs or not refs.head then goto skip end
            if props.IgnoreTeammates and player.Team ~= nil
               and player.Team == LocalPlayer.Team then goto skip end
            local sp, on = Camera:WorldToViewportPoint(refs.head.Position)
            if on then
                local d = (Vector2.new(sp.X, sp.Y) - circle.Position).Magnitude
                if d < shortest then shortest = d; closest = player end
            end
            ::skip::
        end
        return closest
    end

    return RegisterSystem(system)
end

--============================================================
-- Config save/load
--============================================================
local ConfigRegistry = {}
function DrawingLibrary:SaveConfig()
    local t = {}
    for name, system in pairs(ConfigRegistry) do
        t[name] = system._props
    end
    return t
end
function DrawingLibrary:LoadConfig(cfg)
    for name, props in pairs(cfg or {}) do
        local system = ConfigRegistry[name]
        if not system then goto continue end
        for k, v in pairs(props) do system._props[k] = v end
        ::continue::
    end
end

--============================================================
-- ClearAll  (proper lifecycle cleanup)
--============================================================
function DrawingLibrary:ClearAll()
    for _, system in ipairs(self._systems) do
        if system.Destroy then pcall(system.Destroy, system) end
    end
    self._systems = {}
    for _, conn in pairs(self.ESPConnections) do safeDisconnect(conn) end
    self.ESPConnections = {}
    for _, d in pairs(self.Drawings) do
        if d.Destroy then pcall(d.Destroy, d) elseif d.Remove then pcall(d.Remove, d) end
    end
    self.Drawings = {}
    for _, i in pairs(self.Instances) do
        if i.Destroy then pcall(i.Destroy, i) end
    end
    self.Instances = {}
end

return DrawingLibrary
