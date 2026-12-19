local android = require("android")

local Guard = {}

-- Query on gesture dispatch only. A failed query must leave input usable.
function Guard.isInteractive()
    local activity = android.app and android.app.activity
    if not android.jni or not activity then return nil end
    return android.jni:context(activity.vm, function(jni)
        local env = jni.env
        local api = env[0]
        if api.PushLocalFrame(env, 8) < 0 then
            api.ExceptionClear(env)
            return nil
        end
        local ok, interactive = pcall(function()
            local name = api.NewStringUTF(env, "power")
            if name == nil then return nil end
            local power = jni:callObjectMethod(activity.clazz, "getSystemService",
                "(Ljava/lang/String;)Ljava/lang/Object;", name)
            if power == nil or api.ExceptionCheck(env) ~= 0 then return nil end
            return jni:callBooleanMethod(power, "isInteractive", "()Z")
        end)
        local exception = api.ExceptionCheck(env) ~= 0
        if exception then api.ExceptionClear(env) end
        api.PopLocalFrame(env, nil)
        if ok and not exception then return interactive end
    end)
end

return Guard
