local Device = require("device")
if not Device:isAndroid() then return { disabled = true } end

local FileManagerBookInfo = require("apps/filemanager/filemanagerbookinfo")
local Guard = require("bigmereadstandby_guard")
local InfoMessage = require("ui/widget/infomessage")
local PathChooser = require("ui/widget/pathchooser")
local PowerGuard = require("bigmereadstandby_power_guard")
local Publisher = require("bigmereadstandby_publisher")
local Refresh = require("bigmereadstandby_refresh")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local android = require("android")
local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")
local ffi_util = require("ffi/util")
local _ = require("gettext")
local T = ffi_util.template
local realpath = ffi_util.realpath

local settings_prefix = "bigme_standby_"
local supports_refresh = Device.firmware_rev == 27 and android.prop
    and (android.prop.model or ""):lower() == "bigme read"
local modes = {
    { key = "cover", text = _("Book cover") },
    { key = "stats", text = _("Book cover and reading stats") },
    { key = "image", text = _("Single image") },
    { key = "random", text = _("Random image from folder") },
    { key = "generated", text = _("Generated image") },
}

local Standby = WidgetContainer:extend{ name = "bigmereadstandby" }

local function number(value)
    return type(value) == "number" and value == value and math.abs(value) < math.huge and value or nil
end

local function progressPercent(ui)
    local reader = ui.rolling or ui.paging
    local percent = reader and reader.getLastPercent and number(reader:getLastPercent())
    if not percent and ui.view and ui.view.footer then
        percent = number(ui.view.footer.percent_finished)
    end
    if not percent and ui.doc_settings then
        percent = number(ui.doc_settings:readSetting("percent_finished"))
    end
    return math.max(0, math.min(100, math.floor((percent or 0) * 100 + 0.5)))
end

local function durationLabel(seconds)
    local minutes = math.max(1, math.floor(seconds / 60 + 0.5))
    if minutes < 60 then return T(_("%1 min"), minutes) end
    return T(_("%1 h %2 min"), math.floor(minutes / 60), minutes % 60)
end

local function bookText(ui)
    local percent = progressPercent(ui)
    local progress = T(_("%1% read"), percent)
    local page = ui.view and ui.view.state and number(ui.view.state.page)
    local pages = number(ui.document:getPageCount())
    if page and pages and page >= 1 and page <= pages then
        progress = progress .. "   ·   " .. T(_("Page %1 of %2"), page, pages)
    end
    local stats = ui.statistics
    if not stats or stats.settings and stats.settings.is_enabled == false then return progress end
    local read = (number(stats.book_read_time) or 0) + (number(stats.mem_read_time) or 0)
    if read <= 0 then return progress end
    local duration = T(_("%1 read"), durationLabel(read))
    local average = number(stats.avg_time)
    if page and pages and page >= 1 and pages > page and average and average > 0 then
        duration = duration .. "   ·   " .. T(_("About %1 left"), durationLabel((pages - page) * average))
    end
    return progress, duration
end

local function showMessage(message, seconds)
    UIManager:show(InfoMessage:new{ text = message, timeout = seconds })
end

function Standby:setting(key, default)
    return G_reader_settings:readSetting(settings_prefix .. key, default)
end

function Standby:save(key, value)
    G_reader_settings:saveSetting(settings_prefix .. key, value)
    G_reader_settings:flush()
end

function Standby:init()
    self.storage = android.getExternalStoragePath() or "/mnt/sdcard"
    self.pictures = self.storage:gsub("/+$", "") .. "/Pictures"
    self.pictures = realpath(self.pictures) or self.pictures
    self.output = self.pictures .. "/standy.png"
    PowerGuard.configure(self:setting("android_guard", false) and Guard.isInteractive or nil)
    Refresh.configure(supports_refresh and self:setting("refresh_on_lock", false) or false)
    if self.ui.menu then self.ui.menu:registerToMainMenu(self) end
end

function Standby:sourcePath(mode)
    if mode == "generated" then
        return self:setting("generated_path", self.storage .. "/cover.jpg")
    end
    return self:setting(mode .. "_path")
end

function Standby:renderAndPublish(mode, keep_random)
    local dark = self:setting("dark", false)
    local fill = self:setting("crop", false)
    local image, title, progress, duration, path
    if mode == "cover" or mode == "stats" then
        if not self.ui.document then return nil, _("Open a book first.") end
        local props = self.ui.doc_props or {}
        title = props.display_title or props.title or _("Current book")
        if mode == "stats" then progress, duration = bookText(self.ui) end
        image = FileManagerBookInfo:getCoverImage(self.ui.document)
    else
        path = self:sourcePath(mode)
        if mode == "random" then
            if keep_random and self.random_path then
                image = Publisher.readImage(self.random_path)
            end
            if image then
                path = self.random_path
            else
                image, path = Publisher.randomImage(path, self.random_path, self.output)
            end
        elseif path and realpath(path) ~= (realpath(self.output) or self.output) then
            image = Publisher.readImage(path)
        end
        if not image then return nil, _("Choose a readable PNG, JPEG or WebP source in the standby menu.") end
    end
    local bitmap, err = Publisher.compose(image, title, progress, duration, dark, fill, {
        grayscale = self:setting("grayscale", true),
        dithering = self:setting("dithering", false),
        algorithm = self:setting("dither_algorithm", "floyd"),
        strength = self:setting("dither_strength", 100),
    })
    if not bitmap then return nil, err end
    local ok, published
    ok, published, err = pcall(Publisher.write, self.pictures, bitmap)
    bitmap:free()
    if not ok then return nil, published end
    if not published then return nil, err end
    if mode == "random" then self.random_path = path end
    return true
end

function Standby:publish(force, keep_random)
    if not self:setting("publish", false) then return true end
    local mode = self:setting("mode", "stats")
    local progress
    local ok, result, detail = pcall(function()
        if mode == "stats" and self.ui.document then
            progress = progressPercent(self.ui)
            if not force and progress == self.published_percent then return true end
        end
        return self:renderAndPublish(mode, keep_random)
    end)
    if ok and result then
        self.published_percent = progress
        self.publish_error = nil
        return true
    end
    local failure = tostring((ok and detail or result) or _("Unknown image error."))
    if failure ~= self.publish_error then logger.warn("Bigme Read standby:", failure) end
    self.publish_error = failure
    return nil, failure
end

function Standby:cancelUpdate()
    if self.pending_update then
        UIManager:unschedule(self.pending_update)
        self.pending_update = nil
    end
end

function Standby:scheduleUpdate(force)
    self:cancelUpdate()
    self.pending_update = function()
        self.pending_update = nil
        self:publish(force)
    end
    UIManager:scheduleIn(0.5, self.pending_update)
end

function Standby:onReaderReady()
    if self:setting("publish", false) then self:scheduleUpdate(true) end
end

function Standby:onPageUpdate()
    if self:setting("publish", false) and self:setting("mode", "stats") == "stats" then
        self:scheduleUpdate(self.published_percent == nil)
    end
end

Standby.onPosUpdate = Standby.onPageUpdate

function Standby:onSuspend()
    Refresh.suspend()
end

function Standby:onResume()
    Refresh.resume()
    if not self:setting("publish", false) then return end
    local mode = self:setting("mode", "stats")
    if mode == "image" or mode == "generated" then self:scheduleUpdate(true) end
end

function Standby:onCloseDocument()
    self:cancelUpdate()
end

function Standby:onCloseWidget()
    self:cancelUpdate()
end

function Standby:stopPlugin()
    self:cancelUpdate()
    Refresh.configure(false)
    PowerGuard.configure(nil)
end

function Standby:publishNow(keep_random)
    self:cancelUpdate()
    local ok, err = self:publish(true, keep_random)
    if not ok then
        showMessage(T(_("Standby image was not updated. %1"), err))
    end
    return ok
end

function Standby:pickSource(mode)
    local folder = mode == "random"
    local current = self:sourcePath(mode)
    local start = current and (folder and current or current:match("^(.+)/[^/]+$"))
    if not start or lfs.attributes(start, "mode") ~= "directory" then start = self.storage end
    UIManager:show(PathChooser:new{
        path = start,
        select_directory = folder,
        select_file = not folder,
        show_files = not folder,
        file_filter = not folder and Publisher.isImage or nil,
        onConfirm = function(path)
            self.random_path = nil
            self:save(mode .. "_path", path)
            self:save("mode", mode)
            if self:setting("publish", false) then self:publishNow() end
        end,
    })
end

function Standby:addToMainMenu(items)
    local source_items = {}
    for _, mode in ipairs(modes) do
        source_items[#source_items + 1] = {
            text = mode.text,
            radio = true,
            checked_func = function() return self:setting("mode", "stats") == mode.key end,
            callback = function()
                if mode.key == "image" or mode.key == "generated" or mode.key == "random" then
                    self:pickSource(mode.key)
                else
                    self:save("mode", mode.key)
                    if self:setting("publish", false) and self.ui.document then self:publishNow() end
                end
            end,
        }
    end
    local enabled = function() return self:setting("publish", false) end
    local function updateRendering(key, value)
        self:save(key, value)
        if enabled() then self:publishNow(true) end
    end
    local function choice(text, key, value, default)
        return {
            text = text,
            radio = true,
            checked_func = function() return self:setting(key, default) == value end,
            callback = function() updateRendering(key, value) end,
        }
    end
    local strengths = {}
    for percent = 25, 100, 25 do
        strengths[#strengths + 1] = choice(percent .. "%", "dither_strength", percent, 100)
    end
    local dithering = function() return self:setting("dithering", false) end
    items.bigme_read_standby = {
        text = _("Bigme Read standby"),
        sub_item_table = {
            {
                text = _("Publish standby image"),
                checked_func = enabled,
                callback = function()
                    self:save("publish", not enabled())
                    if enabled() then self:publishNow() else self:cancelUpdate() end
                end,
            },
            { text = _("Image source"), sub_item_table = source_items },
            {
                text = _("Black background"),
                checked_func = function() return self:setting("dark", false) end,
                callback = function()
                    self:save("dark", not self:setting("dark", false))
                    if enabled() then self:publishNow() end
                end,
            },
            {
                text = _("Fill screen"),
                help_text = _("Center-crop the image to the screen edges. Reading stats appear over the cover."),
                checked_func = function() return self:setting("crop", false) end,
                callback = function()
                    self:save("crop", not self:setting("crop", false))
                    if enabled() then self:publishNow() end
                end,
            },
            {
                text = _("Render cover in grayscale"),
                help_text = _("Convert the published cover or custom image to shades of gray."),
                checked_func = function() return self:setting("grayscale", true) end,
                callback = function() updateRendering("grayscale", not self:setting("grayscale", true)) end,
            },
            {
                text = _("Dithering"),
                checked_func = dithering,
                callback = function() updateRendering("dithering", not dithering()) end,
            },
            {
                text = _("Dithering settings"),
                enabled_func = dithering,
                sub_item_table = {
                    choice(_("Floyd–Steinberg"), "dither_algorithm", "floyd", "floyd"),
                    choice(_("Bayer (4×4)"), "dither_algorithm", "bayer", "floyd"),
                    {
                        text_func = function()
                            return T(_("Strength: %1%"), self:setting("dither_strength", 100))
                        end,
                        sub_item_table = strengths,
                    },
                },
            },
            {
                text = _("Publish now"),
                enabled_func = enabled,
                callback = function()
                    if self:publishNow() then showMessage(_("Published Pictures/standy.png"), 2) end
                end,
            },
            {
                text = _("Full screen refresh on lock"),
                help_text = _("Request one full E Ink refresh after the standby image appears. Checks Android power state every two seconds while KOReader is active."),
                enabled_func = function() return supports_refresh end,
                checked_func = function() return self:setting("refresh_on_lock", false) end,
                callback = function()
                    local active = not self:setting("refresh_on_lock", false)
                    if active then
                        local ok, interactive = pcall(Guard.isInteractive)
                        if not supports_refresh or not ok or interactive ~= true then
                            showMessage(_("Could not verify the Bigme Read power state. Full refresh on lock stays off."))
                            return
                        end
                    end
                    self:save("refresh_on_lock", active)
                    Refresh.configure(active)
                end,
            },
            {
                text = _("Guard using Android power state"),
                help_text = _("Check Android’s interactive state on each gesture. Timing depends on the firmware."),
                checked_func = function() return self:setting("android_guard", false) end,
                callback = function()
                    local active = not self:setting("android_guard", false)
                    if active then
                        local ok, interactive = pcall(Guard.isInteractive)
                        if not ok or interactive ~= true then
                            showMessage(_("Android did not report an interactive reader. The guard stays off."))
                            return
                        end
                    end
                    PowerGuard.configure(active and Guard.isInteractive or nil)
                    self:save("android_guard", active)
                end,
            },
        },
    }
end

return Standby
