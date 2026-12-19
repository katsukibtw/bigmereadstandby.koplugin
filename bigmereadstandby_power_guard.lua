local Device = require("device")
local UIManager = require("ui/uimanager")

local PowerGuard = {}
local check_power
local previous_handler
local guarded_handler

function PowerGuard.configure(power_query)
    check_power = power_query
    if check_power and not guarded_handler then
        previous_handler = UIManager.sendEvent
        local original = previous_handler
        guarded_handler = function(manager, event)
            if check_power and type(event) == "table" and event.handler == "onGesture" then
                local ok, interactive = pcall(check_power)
                if ok and interactive == false then
                    -- Discard the gesture and its pending hold/double-tap callbacks.
                    -- The normal Android input and activity lifecycle stay active.
                    if Device.input and Device.input.resetState then
                        pcall(Device.input.resetState, Device.input)
                    end
                    return
                end
            end
            return original(manager, event)
        end
        UIManager.sendEvent = guarded_handler
    elseif not check_power and guarded_handler and UIManager.sendEvent == guarded_handler then
        UIManager.sendEvent = previous_handler
        guarded_handler = nil
        previous_handler = nil
    end
end

return PowerGuard
