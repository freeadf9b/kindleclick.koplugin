--[[--
Capability and platform detection for Kindle models.

Bluetooth control here depends on Amazon's LIPC properties and the WMT
transport. Those exist on 2024+ Kindles with 5.20.1+ firmware, but the risky
maintenance action (rebuilding the transport through upstart) must stay hidden
unless the device actually exposes that plumbing. Never hardcode a model
allowlist: probe what is present and degrade instead.
--]]

local Device = require("device")

local Platform = {}
local cached

local function fileExists(path)
    local file = io.open(path, "rb")
    if not file then return false end
    file:close()
    return true
end

local function readFile(path)
    local file = io.open(path, "r")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
end

local function shell(command)
    local handle = io.popen(command .. " 2>/dev/null")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text
end

local function detect()
    local info = {}
    info.model = Device.model or "unknown"
    local version = readFile("/etc/version.txt") or ""
    info.firmware = version:match("(%d+%.%d+%.%d+[%w%.]*)") or "unknown"
    info.kernel = (readFile("/proc/sys/kernel/osrelease") or ""):match("^%s*(.-)%s*$") or "unknown"
    info.stpbt = fileExists("/dev/stpbt")
    info.jobs = {}
    local list = shell("initctl list") or ""
    for name in list:gmatch("([%w_]+)%s+start/running") do
        info.jobs[name] = true
    end
    info.transport = info.stpbt
        and info.jobs.acsbtfd == true
        and info.jobs.btmanagerd == true
        and fileExists("/etc/upstart/acsbtfd.conf")
    return info
end

function Platform.info()
    if not cached then cached = detect() end
    return cached
end

-- Only devices that expose /dev/stpbt plus the upstart jobs can run the
-- experimental transport rebuild. Everywhere else the menu item is hidden.
function Platform.canRebuildTransport()
    return Platform.info().transport == true
end

function Platform.describe()
    local info = Platform.info()
    local jobs = {}
    for name in pairs(info.jobs) do jobs[#jobs + 1] = name end
    table.sort(jobs)
    return string.format("model=%s firmware=%s kernel=%s stpbt=%s jobs=%s",
        info.model, info.firmware, info.kernel, tostring(info.stpbt),
        table.concat(jobs, ","))
end

return Platform
