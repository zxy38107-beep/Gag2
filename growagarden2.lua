-- Grow a Garden 2 | Auto-Farm + Discord Webhook Notifier
-- Full replacement. Paste and execute.

local Players           = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService        = game:GetService("RunService")
local TweenService      = game:GetService("TweenService")
local UserInputService  = game:GetService("UserInputService")
local HttpService       = game:GetService("HttpService")

local player    = Players.LocalPlayer
local character = player.Character or player.CharacterAdded:Wait()
local rootPart  = character:WaitForChild("HumanoidRootPart")

-- ── REMOTES ──────────────────────────────────────────────────────────────────
local Remotes = ReplicatedStorage:WaitForChild("Remotes", 10)
local function getRemote(name)
    local r = Remotes and Remotes:FindFirstChild(name)
    if not r then warn("[GAG] Remote not found: " .. name) end
    return r
end

-- ── CONFIG ───────────────────────────────────────────────────────────────────
local CONFIG = {
    FARM_DELAY      = 0.5,
    WALK_TO_PLOTS   = true,
    SELL_ON_FULL    = true,
    SELECTED_SEED   = "Auto",
    WEBHOOK_URL     = "",        -- paste your Discord webhook URL here
    WEBHOOK_ENABLED = false,
    NOTIFY_ON_SELL  = true,      -- ping on every sell cycle
    NOTIFY_ON_START = true,      -- ping when farm starts/stops
    NOTIFY_INTERVAL = 5,         -- also ping every N sell cycles (0 = off)
}

-- ── STATE ────────────────────────────────────────────────────────────────────
local running      = false
local cycleCount   = 0
local startTime    = 0
local harvested    = 0
local sold         = 0
local sellCycles   = 0
local webhookLog   = {}          -- last 4 webhook send results for the log panel

-- ── HELPERS ──────────────────────────────────────────────────────────────────
local function tpTo(pos)
    if rootPart then
        rootPart.CFrame = CFrame.new(pos + Vector3.new(0, 3, 0))
        task.wait(0.15)
    end
end

local function fireRemote(name, ...)
    local r = getRemote(name)
    if r then
        if r:IsA("RemoteEvent")    then r:FireServer(...)         end
        if r:IsA("RemoteFunction") then return r:InvokeServer(...) end
    end
end

local function getPlots()
    local plots  = {}
    local folder = workspace:FindFirstChild("Plots")
                or workspace:FindFirstChild("Farm")
                or workspace:FindFirstChild("Gardens")
    if folder then
        for _, p in ipairs(folder:GetDescendants()) do
            if p:IsA("BasePart") and (
                p.Name:lower():find("plot") or
                p.Name:lower():find("tile") or
                p.Name:lower():find("soil")) then
                table.insert(plots, p)
            end
        end
    end
    return plots
end

local function getBestSeed()
    local gui = player.PlayerGui:FindFirstChild("InventoryGui")
              or player.PlayerGui:FindFirstChild("Inventory")
    if not gui then return nil end
    local best, bestCount = nil, 0
    for _, item in ipairs(gui:GetDescendants()) do
        if item:IsA("TextLabel") and item.Text:find("Seed") then
            local count = tonumber(item.Text:match("%d+")) or 0
            if count > bestCount then
                bestCount = count
                best = item.Text:match("([%a%s]+)Seed") or item.Text
            end
        end
    end
    return best
end

local function fmtTime(s)
    local m = math.floor(s / 60)
    return string.format("%02d:%02d", m, s % 60)
end

local function timestamp()
    return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

-- ── WEBHOOK ──────────────────────────────────────────────────────────────────
local logUpdateCallback = nil  -- set by UI after build

local function pushLog(msg, ok)
    table.insert(webhookLog, 1, {msg = msg, ok = ok, t = os.clock()})
    if #webhookLog > 4 then table.remove(webhookLog) end
    if logUpdateCallback then logUpdateCallback() end
end

local function sendWebhook(eventType, extra)
    if not CONFIG.WEBHOOK_ENABLED or CONFIG.WEBHOOK_URL == "" then return end

    local uptime  = running and fmtTime(os.time() - startTime) or "00:00"
    local totalH  = harvested + sold

    -- embed color by event
    local colors = {
        start   = 0x2ecc71,
        stop    = 0xe74c3c,
        sell    = 0xf1c40f,
        summary = 0x3498db,
    }

    local embed = {
        title       = "🌱 Grow a Garden — " .. eventType:upper(),
        color       = colors[eventType] or 0x2ecc71,
        timestamp   = timestamp(),
        footer      = { text = "GAG Auto-Farm v2 · " .. player.Name },
        fields      = {
            { name = "👤 Player",    value = player.Name,        inline = true  },
            { name = "⟳ Cycles",    value = tostring(cycleCount), inline = true  },
            { name = "🌾 Harvested", value = tostring(totalH),   inline = true  },
            { name = "💰 Sold",      value = tostring(sold),     inline = true  },
            { name = "⏱ Uptime",    value = uptime,             inline = true  },
            { name = "🌿 Seed",      value = CONFIG.SELECTED_SEED, inline = true },
        },
    }

    if extra then
        table.insert(embed.fields, { name = "📝 Note", value = extra, inline = false })
    end

    local payload = HttpService:JSONEncode({ embeds = { embed } })

    -- fire in background so it never stalls the farm loop
    task.spawn(function()
        local ok, err = pcall(function()
            HttpService:PostAsync(CONFIG.WEBHOOK_URL, payload, Enum.HttpContentType.ApplicationJson)
        end)
        if ok then
            pushLog("✓ " .. eventType .. " sent", true)
        else
            pushLog("✗ " .. (tostring(err):sub(1, 38)), false)
        end
    end)
end

-- ── CORE ACTIONS ─────────────────────────────────────────────────────────────
local function tryPlant(plot)
    local seed = CONFIG.SELECTED_SEED == "Auto" and getBestSeed() or CONFIG.SELECTED_SEED
    if not seed then return end
    if CONFIG.WALK_TO_PLOTS then tpTo(plot.Position) end
    fireRemote("PlantSeed", plot, seed)
    fireRemote("Plant",     plot, seed)
    fireRemote("PlantCrop", plot, seed)
end

local function tryWater(plot)
    if CONFIG.WALK_TO_PLOTS then tpTo(plot.Position) end
    fireRemote("WaterPlot",  plot)
    fireRemote("Water",      plot)
    fireRemote("WaterCrop",  plot)
end

local function tryHarvest(plot)
    local attr = plot:GetAttribute("Stage")
              or plot:GetAttribute("GrowthStage")
              or plot:GetAttribute("Grown")
    local ready = (attr == "Grown") or (attr == true)
               or (type(attr) == "number" and attr >= 3)
    if not ready then return end
    if CONFIG.WALK_TO_PLOTS then tpTo(plot.Position) end
    fireRemote("Harvest",     plot)
    fireRemote("HarvestCrop", plot)
    fireRemote("PickCrop",    plot)
    harvested += 1
end

local function trySell()
    fireRemote("SellAll"); fireRemote("Sell"); fireRemote("SellCrops")
    local stand = workspace:FindFirstChild("SellArea")
               or workspace:FindFirstChild("ShopStand")
               or workspace:FindFirstChild("Merchant")
    if stand then tpTo(stand.Position); task.wait(0.2); fireRemote("SellAll") end
    sold      += harvested
    harvested  = 0
    sellCycles += 1

    if CONFIG.NOTIFY_ON_SELL then
        sendWebhook("sell", "Sell cycle #" .. sellCycles)
    elseif CONFIG.NOTIFY_INTERVAL > 0 and sellCycles % CONFIG.NOTIFY_INTERVAL == 0 then
        sendWebhook("summary", "Interval summary — every " .. CONFIG.NOTIFY_INTERVAL .. " sells")
    end
end

local function farmLoop()
    startTime = os.time()
    if CONFIG.NOTIFY_ON_START then sendWebhook("start") end
    while running do
        cycleCount += 1
        for _, plot in ipairs(getPlots()) do
            if not running then break end
            tryPlant(plot);   task.wait(CONFIG.FARM_DELAY)
            tryWater(plot);   task.wait(CONFIG.FARM_DELAY)
            tryHarvest(plot); task.wait(CONFIG.FARM_DELAY)
        end
        if CONFIG.SELL_ON_FULL and cycleCount % 5 == 0 then trySell() end
        task.wait(1)
    end
    if CONFIG.NOTIFY_ON_START then
        sendWebhook("stop", "Final uptime: " .. fmtTime(os.time() - startTime))
    end
end

-- ══════════════════════════════════════════════════════════════════════════════
-- UI
-- ══════════════════════════════════════════════════════════════════════════════
local C = {
    bg        = Color3.fromRGB(13,  17,  15),
    surface   = Color3.fromRGB(20,  28,  23),
    border    = Color3.fromRGB(35,  55,  40),
    accent    = Color3.fromRGB(52, 199,  89),
    accentDim = Color3.fromRGB(30, 120,  55),
    red       = Color3.fromRGB(220,  60,  60),
    yellow    = Color3.fromRGB(220, 180,  40),
    text      = Color3.fromRGB(220, 235, 220),
    subtext   = Color3.fromRGB(110, 140, 115),
    muted     = Color3.fromRGB(55,   75,  60),
    discord   = Color3.fromRGB(88, 101, 242),
    discordDim= Color3.fromRGB(55,  65, 160),
}

local function corner(p, px)
    local c = Instance.new("UICorner", p)
    c.CornerRadius = UDim.new(0, px or 8); return c
end
local function stroke(p, col, th)
    local s = Instance.new("UIStroke", p)
    s.Color = col or C.border; s.Thickness = th or 1
    s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border; return s
end

local gui = Instance.new("ScreenGui", player.PlayerGui)
gui.Name = "GAG_UI_v3"; gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

-- ── TABS: FARM / WEBHOOK ──────────────────────────────────────────────────────
local win = Instance.new("Frame", gui)
win.Size             = UDim2.new(0, 280, 0, 380)
win.Position         = UDim2.new(0.5, -140, 0, 24)
win.BackgroundColor3 = C.bg
win.BorderSizePixel  = 0
win.ClipDescendants  = true
corner(win, 12); stroke(win, C.border)

-- drag
local dragging, dragStart, winStart = false
win.InputBegan:Connect(function(i)
    if i.UserInputType == Enum.UserInputType.MouseButton1 then
        dragging = true; dragStart = i.Position; winStart = win.Position
    end
end)
win.InputEnded:Connect(function(i)
    if i.UserInputType == Enum.UserInputType.MouseButton1 then dragging = false end
end)
UserInputService.InputChanged:Connect(function(i)
    if dragging and i.UserInputType == Enum.UserInputType.MouseMovement then
        local d = i.Position - dragStart
        win.Position = UDim2.new(winStart.X.Scale, winStart.X.Offset + d.X,
                                 winStart.Y.Scale, winStart.Y.Offset + d.Y)
    end
end)

-- ── HEADER ───────────────────────────────────────────────────────────────────
local header = Instance.new("Frame", win)
header.Size = UDim2.new(1, 0, 0, 46); header.BackgroundColor3 = C.surface
header.BorderSizePixel = 0; corner(header, 12)
local hFill = Instance.new("Frame", header)
hFill.Size = UDim2.new(1,0,0,12); hFill.Position = UDim2.new(0,0,1,-12)
hFill.BackgroundColor3 = C.surface; hFill.BorderSizePixel = 0
Instance.new("Frame", header).Size = UDim2.new(1,0,0,1)
local hLine = header:FindFirstChildOfClass("Frame")

for i, col in ipairs({Color3.fromRGB(255,90,80), Color3.fromRGB(255,190,40), C.accent}) do
    local dot = Instance.new("Frame", header)
    dot.Size = UDim2.new(0,10,0,10)
    dot.Position = UDim2.new(0, 10 + (i-1)*16, 0.5, -5)
    dot.BackgroundColor3 = col; dot.BorderSizePixel = 0; corner(dot, 5)
end

local titleLbl = Instance.new("TextLabel", header)
titleLbl.Size = UDim2.new(1, -90, 1, 0); titleLbl.Position = UDim2.new(0, 64, 0, 0)
titleLbl.BackgroundTransparency = 1; titleLbl.Text = "🌱  Grow a Garden"
titleLbl.TextColor3 = C.text; titleLbl.Font = Enum.Font.GothamBold
titleLbl.TextSize = 14; titleLbl.TextXAlignment = Enum.TextXAlignment.Left

local minBtn = Instance.new("TextButton", header)
minBtn.Size = UDim2.new(0,26,0,26); minBtn.Position = UDim2.new(1,-34,0.5,-13)
minBtn.BackgroundColor3 = C.muted; minBtn.Text = "−"
minBtn.TextColor3 = C.subtext; minBtn.Font = Enum.Font.GothamBold
minBtn.TextSize = 16; minBtn.BorderSizePixel = 0; corner(minBtn, 6)

-- ── TAB BAR ──────────────────────────────────────────────────────────────────
local tabBar = Instance.new("Frame", win)
tabBar.Size = UDim2.new(1, -24, 0, 30)
tabBar.Position = UDim2.new(0, 12, 0, 52)
tabBar.BackgroundTransparency = 1

local activeTab = "farm"
local tabPages  = {}
local tabBtns   = {}

local function makeTab(name, icon, xOff)
    local btn = Instance.new("TextButton", tabBar)
    btn.Size = UDim2.new(0, 118, 0, 30)
    btn.Position = UDim2.new(0, xOff, 0, 0)
    btn.BackgroundColor3 = C.muted
    btn.Text = icon .. "  " .. name
    btn.TextColor3 = C.subtext
    btn.Font = Enum.Font.GothamBold
    btn.TextSize = 11
    btn.BorderSizePixel = 0
    corner(btn, 7)
    return btn
end

tabBtns.farm    = makeTab("Farm", "🌾", 0)
tabBtns.webhook = makeTab("Webhook", "🔔", 122)

-- page containers
local function makePage()
    local p = Instance.new("Frame", win)
    p.Size = UDim2.new(1, 0, 0, 280)
    p.Position = UDim2.new(0, 0, 0, 88)
    p.BackgroundTransparency = 1
    p.Visible = false
    return p
end

tabPages.farm    = makePage()
tabPages.webhook = makePage()

local function switchTab(name)
    activeTab = name
    for k, page in pairs(tabPages) do
        page.Visible = (k == name)
    end
    for k, btn in pairs(tabBtns) do
        if k == name then
            btn.BackgroundColor3 = k == "webhook" and C.discord or C.accent
            btn.TextColor3 = Color3.fromRGB(10, 20, 12)
        else
            btn.BackgroundColor3 = C.muted
            btn.TextColor3 = C.subtext
        end
    end
end

tabBtns.farm.MouseButton1Click:Connect(function()    switchTab("farm")    end)
tabBtns.webhook.MouseButton1Click:Connect(function() switchTab("webhook") end)

-- ══════════════════════════════════════════════════════════════════════════════
-- FARM PAGE
-- ══════════════════════════════════════════════════════════════════════════════
local fp = tabPages.farm

-- status pill
local pillWrap = Instance.new("Frame", fp)
pillWrap.Size = UDim2.new(1, -24, 0, 30); pillWrap.Position = UDim2.new(0, 12, 0, 6)
pillWrap.BackgroundColor3 = C.surface; pillWrap.BorderSizePixel = 0
corner(pillWrap, 8); stroke(pillWrap, C.border)

local statusDot = Instance.new("Frame", pillWrap)
statusDot.Size = UDim2.new(0,8,0,8); statusDot.Position = UDim2.new(0,12,0.5,-4)
statusDot.BackgroundColor3 = C.muted; statusDot.BorderSizePixel = 0; corner(statusDot, 4)

local statusTxt = Instance.new("TextLabel", pillWrap)
statusTxt.Size = UDim2.new(1,-32,1,0); statusTxt.Position = UDim2.new(0,28,0,0)
statusTxt.BackgroundTransparency = 1; statusTxt.Text = "Idle — waiting for start"
statusTxt.TextColor3 = C.subtext; statusTxt.Font = Enum.Font.Gotham
statusTxt.TextSize = 11; statusTxt.TextXAlignment = Enum.TextXAlignment.Left

-- stat cards
local function statCard(parent, icon, lText, xOff, yOff)
    local card = Instance.new("Frame", parent)
    card.Size = UDim2.new(0,114,0,52); card.Position = UDim2.new(0, xOff, 0, yOff)
    card.BackgroundColor3 = C.surface; card.BorderSizePixel = 0
    corner(card, 8); stroke(card, C.border)

    local ico = Instance.new("TextLabel", card)
    ico.Size = UDim2.new(0,26,0,26); ico.Position = UDim2.new(0,8,0,13)
    ico.BackgroundColor3 = C.muted; ico.Text = icon; ico.TextSize = 13
    ico.Font = Enum.Font.GothamBold; ico.TextColor3 = C.accent
    ico.TextXAlignment = Enum.TextXAlignment.Center; ico.BorderSizePixel = 0; corner(ico,6)

    local lbl = Instance.new("TextLabel", card)
    lbl.Size = UDim2.new(0,72,0,14); lbl.Position = UDim2.new(0,40,0,6)
    lbl.BackgroundTransparency=1; lbl.Text=lText; lbl.TextColor3=C.subtext
    lbl.Font=Enum.Font.Gotham; lbl.TextSize=10; lbl.TextXAlignment=Enum.TextXAlignment.Left

    local val = Instance.new("TextLabel", card)
    val.Size = UDim2.new(0,72,0,18); val.Position = UDim2.new(0,40,0,22)
    val.BackgroundTransparency=1; val.Text="0"; val.TextColor3=C.text
    val.Font=Enum.Font.GothamBold; val.TextSize=15
    val.TextXAlignment=Enum.TextXAlignment.Left
    return val
end

local cycleVal   = statCard(fp, "⟳",  "Cycles",    12, 44)
local harvestVal = statCard(fp, "🌾", "Harvested", 140, 44)

-- uptime
local upWrap = Instance.new("Frame", fp)
upWrap.Size = UDim2.new(1,-24,0,36); upWrap.Position = UDim2.new(0,12,0,106)
upWrap.BackgroundColor3 = C.surface; upWrap.BorderSizePixel = 0
corner(upWrap, 8); stroke(upWrap, C.border)

local upTitle = Instance.new("TextLabel", upWrap)
upTitle.Size = UDim2.new(0.5,0,1,0); upTitle.Position = UDim2.new(0,12,0,0)
upTitle.BackgroundTransparency=1; upTitle.Text="⏱  Uptime"
upTitle.TextColor3=C.subtext; upTitle.Font=Enum.Font.Gotham; upTitle.TextSize=11
upTitle.TextXAlignment=Enum.TextXAlignment.Left

local upVal = Instance.new("TextLabel", upWrap)
upVal.Size = UDim2.new(0.5,0,1,0); upVal.Position = UDim2.new(0.5,0,0,0)
upVal.BackgroundTransparency=1; upVal.Text="00:00"
upVal.TextColor3=C.accent; upVal.Font=Enum.Font.GothamBold; upVal.TextSize=14
upVal.TextXAlignment=Enum.TextXAlignment.Right

-- toggles
local function mkToggle(parent, text, initVal, yOff, key)
    local row = Instance.new("Frame", parent)
    row.Size=UDim2.new(1,-24,0,26); row.Position=UDim2.new(0,12,0,yOff)
    row.BackgroundTransparency=1

    local lbl = Instance.new("TextLabel", row)
    lbl.Size=UDim2.new(0.75,0,1,0); lbl.BackgroundTransparency=1; lbl.Text=text
    lbl.TextColor3=C.subtext; lbl.Font=Enum.Font.Gotham; lbl.TextSize=11
    lbl.TextXAlignment=Enum.TextXAlignment.Left

    local track = Instance.new("TextButton", row)
    track.Size=UDim2.new(0,40,0,20); track.Position=UDim2.new(1,-40,0.5,-10)
    track.BackgroundColor3=initVal and C.accent or C.muted
    track.Text=""; track.BorderSizePixel=0; corner(track,10)

    local thumb = Instance.new("Frame", track)
    thumb.Size=UDim2.new(0,16,0,16)
    thumb.Position=initVal and UDim2.new(1,-18,0.5,-8) or UDim2.new(0,2,0.5,-8)
    thumb.BackgroundColor3=Color3.fromRGB(255,255,255)
    thumb.BorderSizePixel=0; corner(thumb,8)

    local state=initVal
    track.MouseButton1Click:Connect(function()
        state=not state; CONFIG[key]=state
        TweenService:Create(thumb,TweenInfo.new(0.15),
            {Position=state and UDim2.new(1,-18,0.5,-8) or UDim2.new(0,2,0.5,-8)}):Play()
        TweenService:Create(track,TweenInfo.new(0.15),
            {BackgroundColor3=state and C.accent or C.muted}):Play()
    end)
end

mkToggle(fp, "Walk to plots", CONFIG.WALK_TO_PLOTS, 152, "WALK_TO_PLOTS")
mkToggle(fp, "Auto-sell",     CONFIG.SELL_ON_FULL,  184, "SELL_ON_FULL")

-- main button
local mainBtn = Instance.new("TextButton", fp)
mainBtn.Size=UDim2.new(1,-24,0,36); mainBtn.Position=UDim2.new(0,12,1,-42)
mainBtn.BackgroundColor3=C.accent; mainBtn.Text="▶  Start Farming"
mainBtn.TextColor3=Color3.fromRGB(10,30,15); mainBtn.Font=Enum.Font.GothamBold
mainBtn.TextSize=14; mainBtn.BorderSizePixel=0; corner(mainBtn,9)

local pulseLoop
local function startPulse()
    pulseLoop = task.spawn(function()
        while not running do
            TweenService:Create(mainBtn,TweenInfo.new(0.9,Enum.EasingStyle.Sine,
                Enum.EasingDirection.InOut,0,true),{BackgroundColor3=C.accentDim}):Play()
            task.wait(1.8)
        end
    end)
end
startPulse()

mainBtn.MouseButton1Click:Connect(function()
    running = not running
    if running then
        if pulseLoop then task.cancel(pulseLoop) end
        mainBtn.BackgroundColor3=C.red; mainBtn.Text="⏹  Stop Farming"
        mainBtn.TextColor3=Color3.fromRGB(255,220,220)
        statusDot.BackgroundColor3=C.accent
        statusTxt.Text="Running — farm active"; statusTxt.TextColor3=C.accent
        task.spawn(farmLoop)
    else
        mainBtn.BackgroundColor3=C.accent; mainBtn.Text="▶  Start Farming"
        mainBtn.TextColor3=Color3.fromRGB(10,30,15)
        statusDot.BackgroundColor3=C.muted
        statusTxt.Text="Idle — waiting for start"; statusTxt.TextColor3=C.subtext
        startPulse()
    end
end)

-- ══════════════════════════════════════════════════════════════════════════════
-- WEBHOOK PAGE
-- ══════════════════════════════════════════════════════════════════════════════
local wp = tabPages.webhook

-- url input box
local urlLabel = Instance.new("TextLabel", wp)
urlLabel.Size=UDim2.new(1,-24,0,16); urlLabel.Position=UDim2.new(0,12,0,8)
urlLabel.BackgroundTransparency=1; urlLabel.Text="Discord Webhook URL"
urlLabel.TextColor3=C.subtext; urlLabel.Font=Enum.Font.GothamBold
urlLabel.TextSize=11; urlLabel.TextXAlignment=Enum.TextXAlignment.Left

local urlBox = Instance.new("TextBox", wp)
urlBox.Size=UDim2.new(1,-24,0,34); urlBox.Position=UDim2.new(0,12,0,28)
urlBox.BackgroundColor3=C.surface; urlBox.BorderSizePixel=0
urlBox.Text=CONFIG.WEBHOOK_URL; urlBox.PlaceholderText="https://discord.com/api/webhooks/..."
urlBox.TextColor3=C.text; urlBox.PlaceholderColor3=C.muted
urlBox.Font=Enum.Font.Gotham; urlBox.TextSize=10
urlBox.ClearTextOnFocus=false; urlBox.ClipsDescendants=true
corner(urlBox,8); stroke(urlBox,C.border)

urlBox.FocusLost:Connect(function()
    CONFIG.WEBHOOK_URL = urlBox.Text
end)

-- enable toggle (full-width)
local whRow = Instance.new("Frame", wp)
whRow.Size=UDim2.new(1,-24,0,34); whRow.Position=UDim2.new(0,12,0,72)
whRow.BackgroundColor3=C.surface; whRow.BorderSizePixel=0
corner(whRow,8); stroke(whRow,C.border)

local whLbl = Instance.new("TextLabel", whRow)
whLbl.Size=UDim2.new(0.7,0,1,0); whLbl.Position=UDim2.new(0,12,0,0)
whLbl.BackgroundTransparency=1; whLbl.Text="Enable Notifications"
whLbl.TextColor3=C.text; whLbl.Font=Enum.Font.GothamBold
whLbl.TextSize=12; whLbl.TextXAlignment=Enum.TextXAlignment.Left

local whTrack = Instance.new("TextButton", whRow)
whTrack.Size=UDim2.new(0,44,0,22); whTrack.Position=UDim2.new(1,-54,0.5,-11)
whTrack.BackgroundColor3=C.discordDim; whTrack.Text=""; whTrack.BorderSizePixel=0; corner(whTrack,11)

local whThumb = Instance.new("Frame", whTrack)
whThumb.Size=UDim2.new(0,18,0,18); whThumb.Position=UDim2.new(0,2,0.5,-9)
whThumb.BackgroundColor3=Color3.fromRGB(255,255,255); whThumb.BorderSizePixel=0; corner(whThumb,9)

local whState = false
whTrack.MouseButton1Click:Connect(function()
    whState=not whState; CONFIG.WEBHOOK_ENABLED=whState
    TweenService:Create(whThumb,TweenInfo.new(0.15),
        {Position=whState and UDim2.new(1,-20,0.5,-9) or UDim2.new(0,2,0.5,-9)}):Play()
    TweenService:Create(whTrack,TweenInfo.new(0.15),
        {BackgroundColor3=whState and C.discord or C.discordDim}):Play()
end)

-- notify options (two mini toggles)
local function miniToggle(parent, text, initVal, yOff, key)
    local row = Instance.new("Frame", parent)
    row.Size=UDim2.new(1,-24,0,22); row.Position=UDim2.new(0,12,0,yOff)
    row.BackgroundTransparency=1

    local lbl = Instance.new("TextLabel", row)
    lbl.Size=UDim2.new(0.78,0,1,0); lbl.BackgroundTransparency=1
    lbl.Text=text; lbl.TextColor3=C.subtext; lbl.Font=Enum.Font.Gotham
    lbl.TextSize=10; lbl.TextXAlignment=Enum.TextXAlignment.Left

    local t = Instance.new("TextButton", row)
    t.Size=UDim2.new(0,36,0,18); t.Position=UDim2.new(1,-36,0.5,-9)
    t.BackgroundColor3=initVal and C.discord or C.muted
    t.Text=""; t.BorderSizePixel=0; corner(t,9)

    local th = Instance.new("Frame", t)
    th.Size=UDim2.new(0,14,0,14)
    th.Position=initVal and UDim2.new(1,-16,0.5,-7) or UDim2.new(0,2,0.5,-7)
    th.BackgroundColor3=Color3.fromRGB(255,255,255); th.BorderSizePixel=0; corner(th,7)

    local s=initVal
    t.MouseButton1Click:Connect(function()
        s=not s; CONFIG[key]=s
        TweenService:Create(th,TweenInfo.new(0.15),
            {Position=s and UDim2.new(1,-16,0.5,-7) or UDim2.new(0,2,0.5,-7)}):Play()
        TweenService:Create(t,TweenInfo.new(0.15),
            {BackgroundColor3=s and C.discord or C.muted}):Play()
    end)
end

miniToggle(wp, "Ping on start / stop",  CONFIG.NOTIFY_ON_START, 116, "NOTIFY_ON_START")
miniToggle(wp, "Ping on every sell",    CONFIG.NOTIFY_ON_SELL,  144, "NOTIFY_ON_SELL")

-- test fire button
local testBtn = Instance.new("TextButton", wp)
testBtn.Size=UDim2.new(1,-24,0,32); testBtn.Position=UDim2.new(0,12,0,174)
testBtn.BackgroundColor3=C.discord; testBtn.Text="🔔  Send Test Ping"
testBtn.TextColor3=Color3.fromRGB(220,225,255); testBtn.Font=Enum.Font.GothamBold
testBtn.TextSize=13; testBtn.BorderSizePixel=0; corner(testBtn,8)

testBtn.MouseButton1Click:Connect(function()
    if CONFIG.WEBHOOK_URL == "" then
        pushLog("✗ No URL set", false)
        return
    end
    sendWebhook("summary", "Manual test ping from GUI")
end)

-- ── LOG PANEL ─────────────────────────────────────────────────────────────────
local logWrap = Instance.new("Frame", wp)
logWrap.Size=UDim2.new(1,-24,0,76); logWrap.Position=UDim2.new(0,12,0,214)
logWrap.BackgroundColor3=C.surface; logWrap.BorderSizePixel=0
corner(logWrap,8); stroke(logWrap,C.border)

local logTitle = Instance.new("TextLabel", logWrap)
logTitle.Size=UDim2.new(1,0,0,18); logTitle.Position=UDim2.new(0,10,0,4)
logTitle.BackgroundTransparency=1; logTitle.Text="Recent sends"
logTitle.TextColor3=C.muted; logTitle.Font=Enum.Font.Gotham
logTitle.TextSize=10; logTitle.TextXAlignment=Enum.TextXAlignment.Left

local logLines = {}
for i = 1, 4 do
    local l = Instance.new("TextLabel", logWrap)
    l.Size=UDim2.new(1,-16,0,12)
    l.Position=UDim2.new(0,8,0,20+(i-1)*13)
    l.BackgroundTransparency=1; l.Text=""
    l.TextColor3=C.subtext; l.Font=Enum.Font.Code
    l.TextSize=10; l.TextXAlignment=Enum.TextXAlignment.Left
    logLines[i] = l
end

logUpdateCallback = function()
    for i, entry in ipairs(webhookLog) do
        if logLines[i] then
            logLines[i].Text = entry.msg
            logLines[i].TextColor3 = entry.ok and C.accent or C.red
        end
    end
end

-- ── MINIMIZE ─────────────────────────────────────────────────────────────────
local minimized = false
minBtn.MouseButton1Click:Connect(function()
    minimized = not minimized
    TweenService:Create(win, TweenInfo.new(0.25, Enum.EasingStyle.Quart),
        {Size = minimized and UDim2.new(0,280,0,46) or UDim2.new(0,280,0,380)}):Play()
    minBtn.Text = minimized and "+" or "−"
end)

-- ── LIVE TICK ────────────────────────────────────────────────────────────────
RunService.Heartbeat:Connect(function()
    cycleVal.Text   = tostring(cycleCount)
    harvestVal.Text = tostring(harvested + sold)
    if running then upVal.Text = fmtTime(os.time() - startTime) end
end)

-- boot on farm tab
switchTab("farm")
print("[GAG v3] Loaded  .")