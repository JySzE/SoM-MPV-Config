-- Version 1.4
-- 11/29/26

local MAX_LINES = 2

local IGNORE_CODECS = {
    ass = true,
    ssa = true,
    hdmv_pgs_subtitle = true,
    dvd_subtitle = true,
}

local SUB_TEXT_PROP = "sub-text/ass"
do
    local _, err = mp.get_property("sub-text/ass")
    if err == "property not found" then SUB_TEXT_PROP = "sub-text-ass" end
end

local LEGACY_A = { [1] = 1, [2] = 2, [3] = 3, [5] = 7, [6] = 8, [7] = 9, [9] = 4, [10] = 5, [11] = 6 }

local function is_ignored_codec(track)
    local codec = track and track.codec
    return codec ~= nil and IGNORE_CODECS[codec] == true
end

local function flatten_lines(text)
    local lines = {}
    for raw_line in text:gmatch("[^\r\n]+") do
        local l = raw_line:gsub("^%s+", ""):gsub("%s+$", "")
        if l:gsub("{[^}]*}", ""):match("%S") then lines[#lines + 1] = l end
    end
    if #lines == 0 then return nil end
    if #lines > MAX_LINES then
        local merged, rest = {}, {}
        for i = 1, MAX_LINES - 1 do merged[i] = lines[i] end
        for i = math.max(MAX_LINES, 1), #lines do rest[#rest + 1] = lines[i] end
        merged[MAX_LINES] = table.concat(rest, " ")
        lines = merged
    end
    return table.concat(lines, "\n")
end

local function filter_block(block)
    local kept = {}
    for raw_tag in block:gmatch("\\[^\\]*") do
        local tag = raw_tag:gsub("%s+$", "")
        if tag:match("^\\[ibus]%d*$") then kept[#kept + 1] = tag end
    end
    if #kept == 0 then return "" end
    return "{" .. table.concat(kept) .. "}"
end

-- returns alignment (1-9, or nil if untagged) and text with styling tags kept
local function parse_event(raw)
    local an
    for block in raw:gmatch("{([^}]*)}") do
        local n = block:match("\\an(%d)")
        if n then
            an = tonumber(n)
        else
            local a = block:match("\\a(%d%d?)")
            if a then an = LEGACY_A[tonumber(a)] end
        end
        if an then break end -- libass uses the first alignment tag only
    end
    if an and (an < 1 or an > 9) then an = nil end
    local text = raw:gsub("{([^}]*)}", filter_block)
                    :gsub("\\h", " ")
                    :gsub("\\n", " ")
                    :gsub("\\N", "\n")
    return an, text
end

local osd_active = false

local FILL_COLOR, FILL_ALPHA       = "F2F2F2", "00"
local OUTLINE_COLOR, OUTLINE_ALPHA = "000000", "00"
local SHADOW_COLOR, SHADOW_ALPHA   = "000000", "73"

local function build_style_tags(osd_w, osd_h, ml, mt, mr, mb, an_override)
    local video_h = osd_h - mt - mb
    local scale = video_h / 720

    local sub_scale = mp.get_property_number("sub-scale", 1.0)
    local sub_pos   = mp.get_property_number("sub-pos", 100.0)

    local font       = mp.get_property("sub-font", "Gandhi Sans")
    local font_size  = mp.get_property_number("sub-font-size", 48) * scale * sub_scale
    local bold       = mp.get_property_bool("sub-bold", true) and "\\b1" or "\\b0"
    local italic     = mp.get_property_bool("sub-italic", false) and "\\i1" or "\\i0"
    local bord       = mp.get_property_number("sub-outline-size", 2.4) * scale * sub_scale
    local shad       = mp.get_property_number("sub-shadow-offset", 1) * scale * sub_scale
    local blur       = mp.get_property_number("sub-blur", 0)
    local spacing    = mp.get_property_number("sub-spacing", 0) * scale * sub_scale
    local margin_x   = mp.get_property_number("sub-margin-x", 80) * scale
    local margin_y   = mp.get_property_number("sub-margin-y", 50) * scale

    local col, row
    if an_override then
        col = (an_override - 1) % 3
        row = an_override >= 7 and 7 or (an_override >= 4 and 4 or 1)
    else
        local align_x = mp.get_property("sub-align-x", "center")
        local align_y = mp.get_property("sub-align-y", "bottom")
        col = ({ left = 0, center = 1, right = 2 })[align_x] or 1
        row = ({ bottom = 1, center = 4, top = 7 })[align_y] or 1
    end
    local an = row + col

    local pos_x
    if col == 0 then pos_x = margin_x
    elseif col == 2 then pos_x = osd_w - margin_x
    else pos_x = osd_w / 2 end

    local pos_y
    if not an_override and sub_pos ~= 100.0 then
        pos_y = (osd_h * sub_pos) / 100.0
    elseif row == 7 then
        pos_y = margin_y + mt
    elseif row == 4 then
        pos_y = osd_h / 2
    else
        pos_y = osd_h - margin_y - mb
    end

    return string.format(
        "{\\pos(%d,%d)\\an%d\\fn%s\\fs%.1f%s%s\\bord%.2f\\shad%.2f\\blur%.2f\\fsp%.2f" ..
        "\\c&H%s&\\1a&H%s&\\3c&H%s&\\3a&H%s&\\4c&H%s&\\4a&H%s&}",
        pos_x, pos_y, an, font, font_size, bold, italic, bord, shad, blur, spacing,
        FILL_COLOR, FILL_ALPHA,
        OUTLINE_COLOR, OUTLINE_ALPHA,
        SHADOW_COLOR, SHADOW_ALPHA
    )
end

local function render_osd_text(_, ass_text)
    local w, h = mp.get_osd_size()
    if not w or w == 0 then w, h = 1280, 720 end
    local ml, mt, mr, mb = mp.get_osd_margins()
    ml, mt, mr, mb = ml or 0, mt or 0, mr or 0, mb or 0
    if not ass_text or ass_text == "" then
        mp.set_osd_ass(w, h, "")
        return
    end

    local reset = string.format("{%s%s\\u0\\s0}",
        mp.get_property_bool("sub-bold", true) and "\\b1" or "\\b0",
        mp.get_property_bool("sub-italic", false) and "\\i1" or "\\i0")

    local groups, order = {}, {}
    for raw in ass_text:gmatch("[^\n]+") do
        local an, text = parse_event(raw)
        local key = an or 0
        if not groups[key] then
            groups[key] = {}
            order[#order + 1] = key
        end
        groups[key][#groups[key] + 1] = text .. reset
    end

    local out = {}
    for _, key in ipairs(order) do
        local flattened = flatten_lines(table.concat(groups[key], "\n"))
        if flattened then
            local tags = build_style_tags(w, h, ml, mt, mr, mb, key ~= 0 and key or nil)
            out[#out + 1] = tags .. flattened:gsub("\n", "\\N")
        end
    end
    mp.set_osd_ass(w, h, table.concat(out, "\n"))
end

local function set_osd_mode(enabled)
    if enabled == osd_active then return end
    osd_active = enabled
    if enabled then
        mp.set_property("sub-visibility", "no")
        mp.observe_property(SUB_TEXT_PROP, "string", render_osd_text)
    else
        mp.unobserve_property(render_osd_text)
        local w, h = mp.get_osd_size()
        if w and w > 0 then mp.set_osd_ass(w, h, "") end
        mp.set_property("sub-visibility", "yes")
    end
end

local function update_mode()
    local track_list = mp.get_property_native("track-list")
    if not track_list then return end
    local sid = mp.get_property_number("sid")
    local active
    for _, track in ipairs(track_list) do
        if track.type == "sub" and track.id == sid then active = track break end
    end
    if active and not is_ignored_codec(active) then
        set_osd_mode(true)
    else
        set_osd_mode(false)
    end
end

mp.observe_property("track-list", "native", update_mode)
mp.observe_property("sid", "native", update_mode)

for _, prop in ipairs({ "sub-scale", "sub-pos", "sub-margin-y", "sub-margin-x" }) do
    mp.observe_property(prop, "native", function()
        if osd_active then
            local current_text = mp.get_property(SUB_TEXT_PROP)
            if current_text then render_osd_text(nil, current_text) end
        end
    end)
end

mp.register_event("end-file", function()
    set_osd_mode(false)
end)

mp.register_event("shutdown", function()
    set_osd_mode(false)
end)
