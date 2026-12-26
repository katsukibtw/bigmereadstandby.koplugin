local Guard = require("bigmereadstandby_guard")
local UIManager = require("ui/uimanager")
local logger = require("logger")

-- ReaderUI and FileManager share one timer and one refresh per lock.
local Refresh = {}
local enabled, paused = false, false
local phase = "awake"
local poll_interval, settle_time = 2, 1

-- Bigme switches to non-interactive when it starts showing the overlay.
-- Waiting for Android's activity pause alone can miss the nine-second
-- transition. Use KOReader timers only, with no wake lock or alarm.
local function checkPower()
    if not enabled then return end
    local ok, interactive = pcall(Guard.isInteractive)
    if ok and interactive == true then
        phase = "awake"
    elseif ok and interactive == false then
        if phase == "awake" then
            phase = "settling"
            UIManager:scheduleIn(settle_time, checkPower)
            return
        elseif phase == "settling" then
            phase = "refreshed"
            local ran, refreshed = pcall(Guard.refreshStandby)
            if ran and refreshed then
                logger.info("Bigme Read standby: requested GC16 on lock")
            else
                logger.warn("Bigme Read standby: could not request GC16 on lock")
            end
        end
    end
    if not paused then UIManager:scheduleIn(poll_interval, checkPower) end
end

function Refresh.configure(active)
    if active == enabled then return end
    UIManager:unschedule(checkPower)
    enabled, paused, phase = active, false, "awake"
    if enabled then UIManager:scheduleIn(poll_interval, checkPower) end
end

function Refresh.suspend()
    if not enabled or paused then return end
    paused = true
    -- Keep an already scheduled confirmation. Otherwise check once for a
    -- lock that began just before pause. Switching apps is also a pause.
    if phase ~= "settling" then
        UIManager:unschedule(checkPower)
        if phase == "awake" then checkPower() end
    end
end

function Refresh.resume()
    if not enabled then return end
    UIManager:unschedule(checkPower)
    paused, phase = false, "awake"
    UIManager:scheduleIn(poll_interval, checkPower)
end

return Refresh
