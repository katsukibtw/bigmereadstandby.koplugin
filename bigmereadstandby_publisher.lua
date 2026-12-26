local Blitbuffer = require("ffi/blitbuffer")
local Font = require("ui/font")
local RenderImage = require("ui/renderimage")
local TextWidget = require("ui/widget/textwidget")
local ffi = require("ffi")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")

require("ffi/posix_h")
ffi.cdef[[int mkstemp(char *template);]]

local Publisher = {}
local WIDTH, HEIGHT = 758, 1024
local STATS_HEIGHT = 172
local MAX_FILE_BYTES = 16 * 1024 * 1024
local MAX_PIXELS = 20 * 1024 * 1024
local PNG_SIGNATURE = "\137PNG\r\n\026\n"
local PNG_END = "\000\000\000\000IEND\174\066\096\130"
local original_saved_key = "bigme_standby_original_saved"

local function writeAtomically(path, write)
    local template = path .. ".tmp.XXXXXX"
    local name = ffi.new("char[?]", #template + 1, template)
    local fd = ffi.C.mkstemp(name)
    if fd < 0 then
        return nil, _("Cannot create a temporary file in Pictures. Check KOReader's storage access.")
    end
    ffi.C.close(fd)
    local temporary = ffi.string(name)
    local ok, written, err = pcall(write, temporary)
    if ok and written then
        written, err = os.rename(temporary, path)
        if written then return true end
    end
    os.remove(temporary)
    return nil, ok and err or written
end

local function copyFile(source, target)
    local input, err = io.open(source, "rb")
    if not input then return nil, err end
    local output
    output, err = io.open(target, "wb")
    if not output then
        input:close()
        return nil, err
    end
    local written = true
    while written do
        local chunk
        chunk, err = input:read(65536)
        if not chunk then break end
        written, err = output:write(chunk)
    end
    input:close()
    local closed, close_err = output:close()
    if not written or err then return nil, err end
    return closed, close_err
end

local function saveOriginal(pictures, path)
    if G_reader_settings:isTrue(original_saved_key) then return true end
    local saved = pictures .. "/.bigmeread-standby-original"
    local saved_mode = lfs.symlinkattributes(saved, "mode")
    if saved_mode and saved_mode ~= "file" then
        return nil, _("The original-image backup path is occupied.")
    end
    if not saved_mode and lfs.symlinkattributes(path, "mode") == "file" then
        local ok, err = writeAtomically(saved, function(temporary)
            return copyFile(path, temporary)
        end)
        if not ok then return nil, err end
    end
    G_reader_settings:saveSetting(original_saved_key, true)
    G_reader_settings:flush()
    return true
end

function Publisher.write(pictures, bitmap)
    if lfs.attributes(pictures, "mode") ~= "directory" then
        local made, err = lfs.mkdir(pictures)
        if not made and lfs.attributes(pictures, "mode") ~= "directory" then
            return nil, err
        end
    end
    local path = pictures .. "/standy.png"
    local mode = lfs.symlinkattributes(path, "mode")
    if mode and mode ~= "file" then
        return nil, _("Pictures/standy.png is occupied by something other than a regular file.")
    end
    return writeAtomically(path, function(temporary)
        local ok, err = bitmap:writePNG(temporary)
        if ok == false then return nil, err end
        local file
        file, err = io.open(temporary, "rb")
        if not file then return nil, err end
        local header = file:read(8)
        local footer = file:seek("end", -12) and file:read(12)
        file:close()
        if header ~= PNG_SIGNATURE or footer ~= PNG_END then
            return nil, _("KOReader did not write a complete PNG.")
        end
        return saveOriginal(pictures, path)
    end)
end

function Publisher.isImage(name)
    local extension = name:lower():match("%.([^./]+)$")
    return extension == "png" or extension == "jpg" or extension == "jpeg" or extension == "webp"
end

local function completeImage(data)
    if data:sub(1, 8) == PNG_SIGNATURE then return data:sub(-12) == PNG_END end
    if data:sub(1, 2) == "\255\216" then return data:sub(-2) == "\255\217" end
    if data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP" then
        local a, b, c, d = data:byte(5, 8)
        return a + b * 256 + c * 65536 + d * 16777216 + 8 == #data
    end
    return false
end

function Publisher.readImage(path)
    if not path or lfs.attributes(path, "mode") ~= "file" then return end
    local file = io.open(path, "rb")
    if not file then return end
    local size = file:seek("end")
    local data = size and size > 0 and size <= MAX_FILE_BYTES and file:seek("set") and file:read(size)
    file:close()
    if not data or #data ~= size or not completeImage(data) then return end
    return RenderImage:renderImageData(data, #data, false)
end

function Publisher.randomImage(folder, previous, output)
    if not folder or lfs.attributes(folder, "mode") ~= "directory" then return end
    local paths = {}
    local iter, handle = lfs.dir(folder)
    for i = 1, 4096 do
        local name = iter(handle)
        if not name then break end
        if name:sub(1, 1) ~= "." and Publisher.isImage(name) then
            local path = folder .. "/" .. name
            if path ~= previous and path ~= output and lfs.symlinkattributes(path, "mode") == "file" then
                paths[#paths + 1] = path
            end
        end
        if i == 4096 then handle:close() end
    end
    for _ = 1, math.min(8, #paths) do
        local index = math.random(#paths)
        local path = table.remove(paths, index)
        local ok, image = pcall(Publisher.readImage, path)
        if ok and image then return image, path end
    end
    local image = Publisher.readImage(previous)
    if image then return image, previous end
end

-- Sixteen evenly spaced E-Ink levels per channel. Blend the result with
-- the original sample so reduced strength also softens the dot pattern.
local bayer = {
     0,  8,  2, 10,
    12,  4, 14,  6,
     3, 11,  1,  9,
    15,  7, 13,  5,
}

local function dither(canvas, left, top, width, height, options)
    local channels = options.grayscale == false and 4 or 1
    local pixels = ffi.cast("uint8_t *", canvas.data)
    local stride = tonumber(canvas.stride)
    local strength = math.max(0, math.min(100, tonumber(options.strength) or 100)) / 100
    local ordered = options.algorithm == "bayer"
    local current, following
    if not ordered then
        -- One extra sample at each edge absorbs error outside the image.
        current = ffi.new("float[?]", width + 2)
        following = ffi.new("float[?]", width + 2)
    end
    -- RGB32 stores alpha last. Only process the three color channels.
    for channel = 0, math.min(channels, 3) - 1 do
        if current then ffi.fill(current, ffi.sizeof(current)) end
        for y = 0, height - 1 do
            local row = pixels + (top + y) * stride + left * channels + channel
            if following then ffi.fill(following, ffi.sizeof(following)) end
            for x = 0, width - 1 do
                local index = x * channels
                local original = row[index]
                local level
                if ordered then
                    local threshold = (bayer[(y % 4) * 4 + x % 4 + 1] + 0.5) / 16
                    level = math.floor(original / 17 + threshold) * 17
                else
                    local value = original + current[x + 1]
                    level = math.max(0, math.min(255, math.floor(value / 17 + 0.5) * 17))
                    local error_unit = (value - level) / 16
                    current[x + 2] = current[x + 2] + error_unit * 7
                    following[x] = following[x] + error_unit * 3
                    following[x + 1] = following[x + 1] + error_unit * 5
                    following[x + 2] = following[x + 2] + error_unit
                end
                row[index] = math.floor(original + (level - original) * strength + 0.5)
            end
            current, following = following, current
        end
    end
end

local function paintImage(canvas, source, height, fill, options)
    local w, h = source:getWidth(), source:getHeight()
    if w < 1 or h < 1 or w * h > MAX_PIXELS then
        return nil, _("The image is too large to prepare on this reader.")
    end
    local area = source
    local width = WIDTH
    local target_height = height
    if fill then
        local crop_width = math.max(1, math.min(w, math.floor(h * WIDTH / height + 0.5)))
        local crop_height = math.max(1, math.min(h, math.floor(w * height / WIDTH + 0.5)))
        area = source:viewport(math.floor((w - crop_width) / 2), math.floor((h - crop_height) / 2),
            crop_width, crop_height)
    else
        local scale = math.min(WIDTH / w, height / h)
        width = math.max(1, math.floor(w * scale + 0.5))
        target_height = math.max(1, math.floor(h * scale + 0.5))
    end
    local scaled = RenderImage:scaleBlitBuffer(area, width, target_height, false)
    if not scaled then return nil, _("KOReader could not scale the image.") end
    local image_width, image_height = scaled:getWidth(), scaled:getHeight()
    if image_width > WIDTH or image_height > height then
        if scaled ~= area then scaled:free() end
        return nil, _("The scaled image exceeds the standby area.")
    end
    local left = math.floor((WIDTH - image_width) / 2)
    local top = math.floor((height - image_height) / 2)
    canvas:alphablitFrom(scaled, left, top)
    if scaled ~= area then scaled:free() end
    if options.dithering then
        dither(canvas, left, top, image_width, image_height, options)
    end
    return true
end

local function paintText(canvas, text, y, size, color, bold)
    local widget = TextWidget:new{
        text = text,
        max_width = WIDTH - 64,
        face = Font:getFace("cfont", size),
        fgcolor = color,
        bold = bold,
        padding = 0,
    }
    widget:paintTo(canvas, math.floor((WIDTH - widget:getWidth()) / 2), y)
    widget:free()
end

function Publisher.compose(source, title, progress, duration, dark, fill, options)
    options = options or {}
    local white, black = Blitbuffer.COLOR_WHITE, Blitbuffer.COLOR_BLACK
    local background = dark and black or white
    local foreground = dark and white or black
    local format = options.grayscale == false and Blitbuffer.TYPE_BBRGB32 or Blitbuffer.TYPE_BB8
    local bitmap = Blitbuffer.new(WIDTH, HEIGHT, format)
    local stats_overlay = progress and source and fill
    local image_height = progress and not stats_overlay and HEIGHT - STATS_HEIGHT or HEIGHT
    local ok, ready, err = pcall(function()
        bitmap:fill(background)
        if source then
            local painted, paint_err = paintImage(bitmap, source, image_height, fill, options)
            if not painted then return nil, paint_err end
        elseif not progress then
            paintText(bitmap, title, math.floor(image_height / 2) - 25, 36, foreground, true)
        end
        if progress then
            local stats_top = source and HEIGHT - STATS_HEIGHT or math.floor((HEIGHT - STATS_HEIGHT) / 2)
            if stats_overlay then
                local card_height = duration and 160 or 116
                stats_top = HEIGHT - card_height - 18
                bitmap:paintRect(20, stats_top, WIDTH - 40, card_height, background)
            else
                bitmap:paintRect(32, stats_top + 10, WIDTH - 64, 2, foreground)
            end
            paintText(bitmap, title, stats_top + 25, 30, foreground, true)
            paintText(bitmap, progress, stats_top + 72, 26, foreground, false)
            if duration then
                paintText(bitmap, duration, stats_top + 115, 24, foreground, false)
            end
        end
        return true
    end)
    if source then source:free() end
    if ok and ready then return bitmap end
    bitmap:free()
    return nil, ok and err or ready
end

return Publisher
