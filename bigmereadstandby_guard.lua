local android = require("android")
local ffi = require("ffi")

local Guard = {}

-- Keep exceptions inside the callback so JNI:context can detach its thread.
local function withActivity(action)
    local activity = android.app and android.app.activity
    if not android.jni or activity == nil or activity.clazz == nil then return nil end
    return android.jni:context(activity.vm, function(jni)
        local env = jni.env
        local api = env[0]
        if api.PushLocalFrame(env, 8) < 0 then
            api.ExceptionClear(env)
            return nil
        end
        local ok, result = pcall(action, jni, activity.clazz, api, env)
        local exception = api.ExceptionOccurred(env) ~= nil
        if exception then api.ExceptionClear(env) end
        api.PopLocalFrame(env, nil)
        if ok and not exception then return result end
    end)
end

-- A failed query must leave input usable and must never count as a lock.
function Guard.isInteractive()
    return withActivity(function(jni, activity, api, env)
        local name = api.NewStringUTF(env, "power")
        if name == nil then return nil end
        local power = jni:callObjectMethod(activity, "getSystemService",
            "(Ljava/lang/String;)Ljava/lang/Object;", name)
        if power == nil or api.ExceptionOccurred(env) ~= nil then return nil end
        return jni:callBooleanMethod(power, "isInteractive", "()Z")
    end)
end

-- Bigme's Activity$1 receiver uses the one-argument PhoneWindow overload
-- (GC16). Refresh the composed display without posting a KOReader frame.
function Guard.refreshStandby()
    if not android.app or android.app.window == nil then return nil end
    return withActivity(function(jni, activity, api, env)
        local window = jni:callObjectMethod(activity, "getWindow", "()Landroid/view/Window;")
        if window == nil or api.ExceptionOccurred(env) ~= nil then return nil end
        local cls = api.GetObjectClass(env, window)
        if cls == nil then return nil end
        local refresh = api.GetMethodID(env, cls, "forceGlobalRefresh", "(Z)V")
        if refresh == nil or api.ExceptionOccurred(env) ~= nil then return nil end
        local args = ffi.new("jvalue[1]")
        args[0].z = 1
        api.CallVoidMethodA(env, window, refresh, args)
        return true
    end)
end

return Guard
