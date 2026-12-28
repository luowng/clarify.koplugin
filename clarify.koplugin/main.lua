--[[--
Clarify: Highlighted-passage explanation plugin for KOReader (Gemini API).

Verified KOReader APIs used:
  - ReaderHighlight:addToHighlightDialog (frontend/apps/reader/modules/readerhighlight.lua)
  - ReaderUI.doc_props / :getCurrentPage() / document:getPageCount() (frontend/apps/reader/readerui.lua)
  - ReaderToc:getTocTitleByPage() (frontend/apps/reader/modules/readertoc.lua)
  - NetworkMgr:runWhenConnected() / :afterWifiAction() (frontend/ui/network/manager.lua)
  - ffi/util: runInSubProcess / writeToFD / getNonBlockingReadSize / terminateSubProcess / isSubProcessDone (koreader-base/ffi/util.lua)
  - Trapper:wrap() / :dismissableRunInSubprocess() for Milestone 0 (frontend/ui/trapper.lua)
  - TextViewer with compact width/height, buttons_table, native onTapClose (frontend/ui/widget/textviewer.lua)
  - InputContainer / FrameContainer / CenterContainer / HorizontalGroup / VerticalGroup / TextBoxWidget / ButtonTable (frontend/ui/widget/*)
  - InputDialog (frontend/ui/widget/inputdialog.lua)
  - InfoMessage (frontend/ui/widget/infomessage.lua)
  - LuaSettings + DataStorage:getSettingsDir() (frontend/luasettings.lua, datastorage.lua)
--]]

local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ButtonTable = require("ui/widget/buttontable")
local CenterContainer = require("ui/widget/container/centercontainer")
local DataStorage = require("datastorage")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextViewer = require("ui/widget/textviewer")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local util = require("util")
local _ = require("gettext")

-- Load plugin siblings relative to this plugin directory to avoid global package.loaded collisions.
local PLUGIN_DIR
do
    local src = debug.getinfo(1, "S").source
    PLUGIN_DIR = type(src) == "string" and src:match("^@(.*/)") or nil
end

local Gemini
do
    if PLUGIN_DIR then
        local ok, mod = pcall(dofile, PLUGIN_DIR .. "gemini.lua")
        if ok and type(mod) == "table" then
            Gemini = mod
        end
    end
    if not Gemini then
        Gemini = require("gemini")
    end
end

-- Lazy-load keysetup.lua ONLY when the user starts QR/LAN API key setup (0 extra RAM during reading).
local function loadKeySetup()
    if type(package.loaded["clarify_keysetup"]) == "table" then
        return package.loaded["clarify_keysetup"]
    end
    if PLUGIN_DIR then
        local ok, mod = pcall(dofile, PLUGIN_DIR .. "keysetup.lua")
        if ok and type(mod) == "table" then
            package.loaded["clarify_keysetup"] = mod
            return mod
        end
        logger.warn("Clarify: failed to load keysetup.lua:", tostring(mod))
    end
    local ok, mod = pcall(require, "keysetup")
    if ok and type(mod) == "table" then
        package.loaded["clarify_keysetup"] = mod
        return mod
    end
    return nil
end

local function getSettingsPath()
    return DataStorage:getSettingsDir() .. "/clarify.lua"
end

local function getLegacySettingsPath()
    return DataStorage:getSettingsDir() .. "/askreader.lua"
end
local MILESTONE0_CANCEL_SLEEP_SEC = 10
local PROGRESS_POLL_INTERVAL_SEC = 0.2
local COMPLETION_FLASH_SEC = 0.1 -- brief 0.1s flash so 3/3 pills & 3/3 filled stars visibly paint without noticeable lag
local PARENT_WATCHDOG_SEC = 23 -- 3s grace above child's 10s primary + 10s fallback budget
local STAR_STAGE2_SEC = 2      -- advance 3-star cluster to 2/3 filled after 2s wait
local HEARTBEAT_START_SEC = 4
local HEARTBEAT_STEP_SEC = 2

--------------------------------------------------------------------------------
-- Compact Centered PW3 E-Ink Progress Card (3-Step Pills + Retry on 1st failure)
--------------------------------------------------------------------------------
local function scalePx(screen, px)
    if screen and type(screen.scaleBySize) == "function" then
        return math.max(1, math.floor(screen:scaleBySize(px) + 0.5))
    end
    return math.max(1, math.floor(px * 1.875 + 0.5))
end

--- 1-bit pixel 4-point spark drawn directly via Blitbuffer:paintRect (zero font-glyph dependency on PW3).
--- fill_level: 0 = hollow outline, 1 = bottom half solid + top half outline, 2 = fully solid black.
local ClarifySparkWidget = WidgetContainer:extend{
    spark_size = 24,
    fill_level = 2,
}

function ClarifySparkWidget:getSize()
    local s = self.spark_size or 24
    return Geom:new{ w = s, h = s }
end

function ClarifySparkWidget:paintTo(bb, x, y)
    if not bb or type(bb.paintRect) ~= "function" then
        return
    end
    local s = math.max(5, self.spark_size or 24)
    local half = math.floor(s / 2)
    local cx = x + half
    local cy = y + half
    local level = self.fill_level or 0
    local stroke = math.max(1, math.floor(s / 14))

    for dy = -half, half do
        local ratio = 1 - (math.abs(dy) / math.max(1, half))
        local span = math.floor((ratio ^ 1.5) * half + 0.5)
        local row_y = cy + dy
        local row_x = cx - span
        local row_w = span * 2 + 1
        local fill_row = (level >= 2) or (level == 1 and dy >= 0)
        if fill_row or span <= stroke then
            bb:paintRect(row_x, row_y, row_w, 1, Blitbuffer.COLOR_BLACK)
        else
            bb:paintRect(row_x, row_y, stroke, 1, Blitbuffer.COLOR_BLACK)
            bb:paintRect(cx + span - stroke + 1, row_y, stroke, 1, Blitbuffer.COLOR_BLACK)
        end
    end
end

local ClarifyProgressDialog = InputContainer:extend{
    modal = true,
    loading_style = "card", -- "card" | "compact"
    model_name = "",
    step = 1,               -- 1 = Connecting, 2 = Asking/Backup, 3 = Reading, 0 = Error
    status_text = "",
    heartbeat_tick = 0,
    show_retry = false,
    show_set_key = false,
    is_error = false,
    flush_events_on_show = false,
    on_cancel = nil,
    on_retry = nil,
    on_set_key = nil,
}

function ClarifyProgressDialog:init()
    local screen = Device.screen
    local screen_w = screen:getWidth()
    local screen_h = screen:getHeight()
    self._closed = false

    if Device.isTouchDevice and Device:isTouchDevice() then
        self.ges_events = self.ges_events or {}
        self.ges_events.TapClose = {
            GestureRange:new{
                ges = "tap",
                range = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h },
            },
        }
    end
    self:buildLayout()
end

local function computeStarFillCount(dlg)
    if dlg.is_error then
        return 0
    end
    local step_n = dlg.step or 1
    if step_n >= 3 then
        return 3
    elseif step_n == 2 then
        if (dlg.heartbeat_tick or 0) >= 1 or dlg.show_retry then
            return 2
        end
        return 1
    end
    return 0
end

function ClarifyProgressDialog:buildLayout()
    local screen = Device.screen
    local screen_w = screen:getWidth()
    local screen_h = screen:getHeight()

    if self[1] and type(self[1].free) == "function" then
        self[1]:free()
    end

    local is_compact = (self.loading_style == "compact")
    local compact_minimal = is_compact and (not self.show_retry) and (not self.is_error)
    local min_dim = math.min(screen_w, screen_h)
    local border = Size.border.window

    -- Shared 3-star sparkle cluster (small left · big center · small right) with 4 states:
    -- 0 filled (3 hollow) -> 1 filled (2 hollow) -> 2 filled (1 hollow) -> 3 filled (all solid).
    local function buildThreeStarCluster(sat_dp, main_dp, gap_dp)
        local sat_sz = scalePx(screen, sat_dp)
        if (sat_sz % 2) == 0 then sat_sz = sat_sz + 1 end
        local main_sz = scalePx(screen, main_dp)
        if (main_sz % 2) == 0 then main_sz = main_sz + 1 end
        local gap = scalePx(screen, gap_dp)
        local filled = computeStarFillCount(self)
        local left_fill = (filled >= 1) and 2 or 0
        local center_fill = (filled >= 2) and 2 or 0
        local right_fill = (filled >= 3) and 2 or 0
        return HorizontalGroup:new{
            align = "center",
            ClarifySparkWidget:new{ spark_size = sat_sz, fill_level = left_fill },
            HorizontalSpan:new{ width = gap },
            ClarifySparkWidget:new{ spark_size = main_sz, fill_level = center_fill },
            HorizontalSpan:new{ width = gap },
            ClarifySparkWidget:new{ spark_size = sat_sz, fill_level = right_fill },
        }, main_sz
    end

    local function buildActionButtons(inner_w)
        local rows = {
            {
                {
                    text = _("Retry"),
                    callback = function()
                        self:triggerRetry()
                    end,
                },
            },
        }
        if self.show_set_key and type(self.on_set_key) == "function" then
            table.insert(rows, {
                {
                    text = _("Set API key…"),
                    callback = function()
                        self:triggerSetKey()
                    end,
                },
            })
        end
        return ButtonTable:new{
            width = inner_w,
            buttons = rows,
            zero_sep = true,
            show_parent = self,
        }
    end

    if compact_minimal then
        -- Sleek capsule pill holding ONLY the 3-star cluster (4 states: 3 hollow -> 2 hollow -> 1 hollow -> full).
        local cluster, main_sz = buildThreeStarCluster(9, 15, 7)
        local pad_x = scalePx(screen, 14)
        local pad_y = scalePx(screen, 7)
        local pill_h = main_sz + 2 * pad_y + 2 * border
        local pill_radius = math.max(Size.radius.window, math.floor(pill_h / 2))

        self.frame = FrameContainer:new{
            background = Blitbuffer.COLOR_WHITE,
            radius = pill_radius,
            bordersize = border,
            padding = 0,
            padding_left = pad_x,
            padding_right = pad_x,
            padding_top = pad_y,
            padding_bottom = pad_y,
            margin = 0,
            cluster,
        }
        self[1] = CenterContainer:new{
            dimen = Geom:new{ w = screen_w, h = screen_h },
            self.frame,
        }
        return
    end

    local card_w = math.floor(min_dim * 0.68)
    local pad = Size.padding.large
    local inner_w = math.max(120, card_w - 2 * pad - 2 * border)

    local status_w = TextBoxWidget:new{
        text = self.status_text or "",
        face = Font:getFace("x_smallinfofont"),
        alignment = "center",
        width = inner_w,
    }
    local hint_w = TextBoxWidget:new{
        text = self.is_error and _("Tap outside to close") or _("Tap outside to cancel"),
        face = Font:getFace("xx_smallinfofont"),
        alignment = "center",
        width = inner_w,
    }

    local vgroup
    if is_compact then
        -- Compact pill expanded to show retrying/error status and action buttons.
        local cluster = buildThreeStarCluster(9, 15, 7)
        vgroup = VerticalGroup:new{
            align = "center",
            cluster,
            VerticalSpan:new{ width = Size.padding.default },
            status_w,
        }
    else
        -- Standard Card style: same 3-star progressive cluster + model + 3-step pills.
        local sparkle_row = buildThreeStarCluster(7, 15, 6)
        local model_w = TextBoxWidget:new{
            text = self.model_name or "",
            face = Font:getFace("xx_smallinfofont"),
            alignment = "center",
            width = inner_w,
        }

        local pill_gap = Size.padding.default
        local pill_border = Size.border.thin
        local pill_w = math.max(24, math.floor((inner_w - 2 * pill_gap) / 3))
        local pill_h = math.max(10, math.floor(Size.padding.default * 1.1))
        local pill_inner_w = math.max(4, pill_w - 2 * pill_border)
        local pill_inner_h = math.max(4, pill_h - 2 * pill_border)

        local pills_group = HorizontalGroup:new{ align = "center" }
        for i = 1, 3 do
            local filled = (not self.is_error) and (self.step or 0) >= i
            local pill = FrameContainer:new{
                padding = 0,
                margin = 0,
                bordersize = pill_border,
                radius = Size.radius.default,
                background = filled and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
                WidgetContainer:new{
                    dimen = Geom:new{ w = pill_inner_w, h = pill_inner_h },
                },
            }
            table.insert(pills_group, pill)
            if i < 3 then
                table.insert(pills_group, HorizontalSpan:new{ width = pill_gap })
            end
        end

        vgroup = VerticalGroup:new{
            align = "center",
            sparkle_row,
            VerticalSpan:new{ width = Size.span.vertical_default },
            model_w,
            VerticalSpan:new{ width = Size.padding.large },
            pills_group,
            VerticalSpan:new{ width = Size.padding.default },
            status_w,
        }
    end

    if self.show_retry then
        table.insert(vgroup, VerticalSpan:new{ width = Size.padding.large })
        table.insert(vgroup, buildActionButtons(inner_w))
    end

    table.insert(vgroup, VerticalSpan:new{ width = Size.padding.default })
    table.insert(vgroup, hint_w)

    self.frame = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        radius = Size.radius.window,
        bordersize = border,
        padding = pad,
        margin = 0,
        vgroup,
    }
    self[1] = CenterContainer:new{
        dimen = Geom:new{ w = screen_w, h = screen_h },
        self.frame,
    }
end

function ClarifyProgressDialog:updateState(patch)
    if self._closed then
        return
    end
    local prev_show_retry = self.show_retry
    local prev_compact_minimal = (self.loading_style == "compact") and (not self.show_retry) and (not self.is_error)
    local prev_stars = computeStarFillCount(self)
    local any_changed = false
    local card_visual_changed = false
    for _, key in ipairs({ "model_name", "step", "status_text", "heartbeat_tick", "show_retry", "show_set_key", "is_error" }) do
        if patch[key] ~= nil and self[key] ~= patch[key] then
            self[key] = patch[key]
            any_changed = true
            if key ~= "heartbeat_tick" then
                card_visual_changed = true
            end
        end
    end
    if not any_changed then
        return
    end
    local next_stars = computeStarFillCount(self)
    local next_compact_minimal = (self.loading_style == "compact") and (not self.show_retry) and (not self.is_error)
    local visual_changed
    if prev_compact_minimal and next_compact_minimal then
        -- Compact pill only repaints when one of its 4 star states actually changes (0 wasted refreshes).
        visual_changed = (next_stars ~= prev_stars)
    else
        visual_changed = card_visual_changed or (next_stars ~= prev_stars)
    end
    if not visual_changed then
        return
    end
    local prev_dimen = self.frame and self.frame.dimen
    if prev_dimen and type(prev_dimen.copy) == "function" then
        prev_dimen = prev_dimen:copy()
    end
    self:buildLayout()
    local new_size = self.frame and type(self.frame.getSize) == "function" and self.frame:getSize() or nil
    local size_changed_non_monotonic = prev_dimen and new_size
        and ((new_size.h or 0) < (prev_dimen.h or 0) or (new_size.w or 0) < (prev_dimen.w or 0))
    local expanded_from_compact = prev_compact_minimal and (not next_compact_minimal)
    local mode = (size_changed_non_monotonic or expanded_from_compact or self.show_retry ~= prev_show_retry or self.is_error) and "ui" or "fast"
    if UIManager.setDirty then
        -- When the card shrinks (or switches geometry), repaint underlying widgets ("all") so stale borders are cleared.
        local target = size_changed_non_monotonic and "all" or self
        UIManager:setDirty(target, function()
            local cur = self.frame and self.frame.dimen or nil
            if prev_dimen and cur and type(prev_dimen.combine) == "function" then
                return mode, prev_dimen:combine(cur)
            end
            return mode, cur or prev_dimen
        end)
    end
end

function ClarifyProgressDialog:onShow()
    if UIManager.setDirty then
        UIManager:setDirty(self, function()
            return "ui", self.frame and self.frame.dimen or nil
        end)
    end
    if self.flush_events_on_show and Device.input and type(Device.input.inhibitInputUntil) == "function" then
        Device.input:inhibitInputUntil(true)
    end
    return true
end

function ClarifyProgressDialog:onCloseWidget()
    if not self._closed then
        self._closed = true
        if type(self.on_cancel) == "function" then
            self.on_cancel()
        end
    end
    if UIManager.setDirty and self.frame and self.frame.dimen then
        UIManager:setDirty(nil, function()
            return "ui", self.frame.dimen
        end)
    end
end

function ClarifyProgressDialog:onTapClose(_, ges_ev)
    if not (self.frame and self.frame.dimen) then
        -- Card has not painted yet; ignore premature taps instead of accidentally cancelling.
        return true
    end
    if ges_ev and ges_ev.pos and type(ges_ev.pos.notIntersectWith) == "function" then
        if ges_ev.pos:notIntersectWith(self.frame.dimen) then
            self:onClose()
        end
    else
        self:onClose()
    end
    return true
end

function ClarifyProgressDialog:triggerRetry()
    if self._closed then
        return
    end
    self._closed = true
    UIManager:close(self)
    if type(self.on_retry) == "function" then
        self.on_retry()
    end
end

function ClarifyProgressDialog:triggerSetKey()
    if self._closed then
        return
    end
    self._closed = true
    UIManager:close(self)
    if type(self.on_set_key) == "function" then
        self.on_set_key()
    end
end

function ClarifyProgressDialog:onClose()
    if self._closed then
        return true
    end
    self._closed = true
    UIManager:close(self)
    if type(self.on_cancel) == "function" then
        self.on_cancel()
    end
    return true
end

function ClarifyProgressDialog:dismissQuietly()
    if self._closed then
        return
    end
    self._closed = true
    UIManager:close(self)
end

local Clarify = WidgetContainer:extend{
    name = "clarify",
    is_doc_only = false,
}

local function normalizeCacheKey(highlight_text, book_context, output_language, mode)
    local cleaned = (highlight_text or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    local title = (book_context and book_context.title) or ""
    local chapter = (book_context and book_context.chapter) or ""
    local book_lang = (book_context and book_context.language) or ""
    local out_lang = Gemini.normalizeOutputLanguage(output_language)
    local norm_mode = (mode == Gemini.MODE_PHRASING) and Gemini.MODE_PHRASING or Gemini.MODE_CLARIFY
    local before_ctx = (book_context and type(book_context.surrounding_before) == "string") and book_context.surrounding_before or ""
    local after_ctx = (book_context and type(book_context.surrounding_after) == "string") and book_context.surrounding_after or ""
    return table.concat({
        norm_mode,
        title,
        chapter,
        book_lang,
        out_lang,
        tostring(#before_ctx),
        before_ctx,
        tostring(#after_ctx),
        after_ctx,
        cleaned,
    }, "\31")
end

local function truncatePreview(text, max_len)
    max_len = max_len or 36
    local single = (text or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    local short, was_cut = Gemini.truncateHighlight(single, max_len)
    if was_cut then
        return short .. "…"
    end
    return short
end

function Clarify:ensureSettingsTemplate()
    local settings_path = getSettingsPath()
    local existing = lfs.attributes(settings_path, "mode") == "file"
    if existing then
        return
    end
    local legacy_path = getLegacySettingsPath()
    if lfs.attributes(legacy_path, "mode") == "file" then
        -- Seamless one-time migration from legacy askreader.lua (preserves user's API key & preferences).
        local legacy = LuaSettings:open(legacy_path)
        local settings = LuaSettings:open(settings_path)
        local legacy_key = legacy:readSetting("api_key")
        settings:saveSetting("api_key", (type(legacy_key) == "string" and legacy_key ~= "") and legacy_key or Gemini.API_KEY_PLACEHOLDER)
        settings:saveSetting("model", legacy:readSetting("model") or Gemini.DEFAULT_MODEL)
        local legacy_fb = legacy:readSetting("fallback_model")
        settings:saveSetting("fallback_model", legacy_fb ~= nil and legacy_fb or Gemini.DEFAULT_FALLBACK_MODEL)
        settings:saveSetting("output_language", Gemini.normalizeOutputLanguage(legacy:readSetting("output_language") or Gemini.DEFAULT_OUTPUT_LANGUAGE))
        if legacy:readSetting("disable_thinking") == false then
            settings:saveSetting("disable_thinking", false)
        end
        settings:flush()
        logger.info("Clarify: migrated legacy config from", legacy_path, "to", settings_path)
        return
    end
    local settings = LuaSettings:open(settings_path)
    settings:saveSetting("api_key", Gemini.API_KEY_PLACEHOLDER)
    settings:saveSetting("model", Gemini.DEFAULT_MODEL)
    settings:saveSetting("fallback_model", Gemini.DEFAULT_FALLBACK_MODEL)
    settings:saveSetting("output_language", Gemini.DEFAULT_OUTPUT_LANGUAGE)
    settings:saveSetting("loading_style", Gemini.DEFAULT_LOADING_STYLE)
    settings:flush()
    logger.info("Clarify: created default config template at", settings_path)
end

local function sanitizeUtf8(s)
    if type(s) ~= "string" then
        return ""
    end
    if util and type(util.fixUtf8) == "function" then
        return util.fixUtf8(s, "?")
    end
    return s
end

function Clarify:loadConfig()
    self:ensureSettingsTemplate()
    local settings_path = getSettingsPath()

    -- Detect syntax errors in an existing on-disk clarify.lua so users don't get a misleading missing-key dialog.
    local fh = io.open(settings_path, "r")
    if fh then
        fh:close()
        local chunk, syntax_err = loadfile(settings_path)
        if not chunk then
            logger.warn("Clarify: syntax error in config file:", tostring(syntax_err))
            return {
                syntax_error = tostring(syntax_err),
                api_key = "",
                model = Gemini.DEFAULT_MODEL,
                fallback_model = Gemini.DEFAULT_FALLBACK_MODEL,
                output_language = Gemini.DEFAULT_OUTPUT_LANGUAGE,
                loading_style = Gemini.DEFAULT_LOADING_STYLE,
                disable_thinking = true,
            }
        end
    end

    local settings = LuaSettings:open(settings_path)
    return {
        api_key = settings:readSetting("api_key") or "",
        model = settings:readSetting("model") or Gemini.DEFAULT_MODEL,
        fallback_model = settings:readSetting("fallback_model") or Gemini.DEFAULT_FALLBACK_MODEL,
        output_language = Gemini.normalizeOutputLanguage(settings:readSetting("output_language") or Gemini.DEFAULT_OUTPUT_LANGUAGE),
        loading_style = Gemini.normalizeLoadingStyle(settings:readSetting("loading_style") or Gemini.DEFAULT_LOADING_STYLE),
        disable_thinking = settings:nilOrTrue("disable_thinking"),
    }
end

function Clarify:saveOutputLanguage(lang_id)
    local normalized = Gemini.normalizeOutputLanguage(lang_id)
    self:ensureSettingsTemplate()
    local settings = LuaSettings:open(getSettingsPath())
    settings:saveSetting("output_language", normalized)
    settings:flush()
    return normalized
end

function Clarify:saveLoadingStyle(style_id)
    local normalized = Gemini.normalizeLoadingStyle(style_id)
    self:ensureSettingsTemplate()
    local settings = LuaSettings:open(getSettingsPath())
    settings:saveSetting("loading_style", normalized)
    settings:flush()
    return normalized
end

local function validateApiKeyInput(raw)
    if type(raw) ~= "string" then
        return false, nil, _("API key cannot be empty.")
    end
    local cleaned = raw:gsub("[\r\n]", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if cleaned == "" then
        return false, nil, _("API key cannot be empty.")
    end
    if cleaned == Gemini.API_KEY_PLACEHOLDER then
        return false, nil, _("Please paste your real Google AI Studio API key.")
    end
    if #cleaned > 256 then
        return false, nil, _("API key is unexpectedly long.")
    end
    if cleaned:find("%s") then
        return false, nil, _("API key must not contain spaces.")
    end
    if cleaned:find("[^!-~]") then
        return false, nil, _("API key contains invalid characters.")
    end
    return true, cleaned, nil
end

function Clarify:saveApiKey(raw_key)
    local valid, cleaned, err_msg = validateApiKeyInput(raw_key)
    if not valid then
        return false, err_msg
    end
    local settings_path = getSettingsPath()
    self:ensureSettingsTemplate()
    -- If an existing on-disk file had a syntax error, rewrite a clean settings table with defaults + new key.
    local fh = io.open(settings_path, "r")
    local has_syntax_err = false
    if fh then
        fh:close()
        local chunk = loadfile(settings_path)
        if not chunk then
            has_syntax_err = true
        end
    end
    local settings = LuaSettings:open(settings_path)
    if has_syntax_err then
        settings:saveSetting("model", Gemini.DEFAULT_MODEL)
        settings:saveSetting("fallback_model", Gemini.DEFAULT_FALLBACK_MODEL)
        settings:saveSetting("output_language", Gemini.DEFAULT_OUTPUT_LANGUAGE)
        settings:saveSetting("loading_style", Gemini.DEFAULT_LOADING_STYLE)
    end
    settings:saveSetting("api_key", cleaned)
    local ok_flush, flush_err = pcall(function()
        settings:flush()
    end)
    if not ok_flush then
        logger.warn("Clarify: failed to flush clarify.lua:", tostring(flush_err))
        return false, _("Could not save API key to koreader/settings/clarify.lua. Check storage space or permissions.")
    end
    -- Confirm persistence on disk (KOReader v2026.03 LuaSettings:flush discards util.writeToFile errors).
    local ok_verify, persisted_key = pcall(function()
        if lfs.attributes(settings_path, "mode") ~= "file" then
            return nil
        end
        local verify = LuaSettings:open(settings_path)
        return verify and verify:readSetting("api_key") or nil
    end)
    if not ok_verify or persisted_key ~= cleaned then
        logger.warn("Clarify: clarify.lua persistence verification failed")
        return false, _("Could not save API key to koreader/settings/clarify.lua. Check storage space or permissions.")
    end
    -- Reset cached API status so menu never shows stale OK for a newly saved key.
    self._api_test_status = nil
    return true, nil
end

function Clarify:init()
    self._session_cache = {}
    self._session_cache_order = {}
    self._active_popup = nil
    self._active_progress = nil
    self._active_cancel = nil
    self._active_keysetup = false
    self._api_test_status = nil
    self._wifi_session_pending = false
    self._replacing_popup = false
    self._widget_closed = false

    -- Auto-generate settings template on first run so users have a ready-to-edit file over USB.
    pcall(function() self:ensureSettingsTemplate() end)

    if self.ui and self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end

    local function triggerHighlightLookup(this, mode)
        -- Capture selection, surrounding context, and annotation snapshot synchronously BEFORE onClose() clears selected_text.
        local raw_text = this.selected_text and this.selected_text.text or ""
        local cleaned = sanitizeUtf8(util.cleanupSelectedText(raw_text))
        local book_context = self:captureBookContext()
        local before_ctx, after_ctx = self:captureSurroundingContext(this, cleaned, book_context.language)
        book_context.surrounding_before = before_ctx
        book_context.surrounding_after = after_ctx
        local selection_snapshot = self:captureSelectionSnapshot(this, cleaned, book_context)
        this:onClose()
        self:onClarify(cleaned, book_context, nil, nil, selection_snapshot, mode)
    end

    if self.ui and self.ui.highlight and self.ui.highlight.addToHighlightDialog then
        self.ui.highlight:addToHighlightDialog("06_clarify", function(this)
            return {
                text = _("Clarify"),
                callback = function()
                    triggerHighlightLookup(this, Gemini.MODE_CLARIFY)
                end,
            }
        end)
        self.ui.highlight:addToHighlightDialog("06_clarify_phrasing", function(this)
            return {
                text = _("Phrasing"),
                show_in_highlight_dialog_func = function()
                    local raw = this.selected_text and this.selected_text.text or ""
                    local cleaned = sanitizeUtf8(util.cleanupSelectedText(raw))
                    local book_lang = self.ui and self.ui.doc_props and self.ui.doc_props.language or nil
                    return Gemini.isShortEnoughForPhrasing(cleaned, book_lang)
                end,
                callback = function()
                    triggerHighlightLookup(this, Gemini.MODE_PHRASING)
                end,
            }
        end)
    end

    -- Also hook KOReader's single-word Dictionary popup (long-pressing one word bypasses the highlight menu).
    if self.ui and self.ui.dictionary and self.ui.dictionary.addToDictButtons then
        self.ui.dictionary:addToDictButtons({
            id = "clarify",
            menu_text = _("Clarify"),
            text = _("Clarify"),
            insert_first = true,
            callback = function(dict_popup)
                local hl_mod = dict_popup.highlight
                local selected = hl_mod and hl_mod.selected_text
                local raw_text = (selected and selected.text) or dict_popup.word or ""
                local cleaned = sanitizeUtf8(util.cleanupSelectedText(raw_text))
                local book_context = self:captureBookContext()
                if hl_mod and selected then
                    local before_ctx, after_ctx = self:captureSurroundingContext(hl_mod, cleaned, book_context.language)
                    book_context.surrounding_before = before_ctx
                    book_context.surrounding_after = after_ctx
                end
                local selection_snapshot = hl_mod and self:captureSelectionSnapshot(hl_mod, cleaned, book_context) or nil
                if type(dict_popup.onClose) == "function" then
                    dict_popup:onClose()
                end
                self:onClarify(cleaned, book_context, nil, nil, selection_snapshot)
            end,
        })
    end
end

function Clarify:safeUpdateTouchMenu(tm)
    if self._widget_closed or type(tm) ~= "table" or type(tm.updateItems) ~= "function" then
        return
    end
    if UIManager.isWidgetShown and not UIManager:isWidgetShown(tm) then
        return
    end
    pcall(function()
        tm:updateItems()
    end)
end

local function formatApiErrorTag(res)
    if type(res) ~= "table" then
        return "error"
    end
    if res.error_code == "AUTH_ERROR" then
        return tostring(res.http_status or 401)
    elseif res.error_code == "RATE_LIMIT" then
        return "429"
    elseif res.error_code == "MODEL_NOT_FOUND" then
        return "404"
    elseif res.error_code == "SERVER_UNAVAILABLE" then
        return "503"
    elseif res.error_code == "TIMEOUT" then
        return "timeout"
    elseif res.error_code == "TLS_ERROR" then
        return "TLS"
    elseif res.error_code == "NETWORK_ERROR" then
        return "network"
    elseif type(res.http_status) == "number" then
        return tostring(res.http_status)
    end
    return "error"
end

function Clarify:formatApiStatusLabel()
    local cfg = self:loadConfig()
    if cfg.syntax_error then
        return _("API status: Config syntax error")
    end
    if not Gemini.isApiKeyConfigured(cfg.api_key) then
        return _("API status: Not set — Tap to set")
    end
    local st = self._api_test_status
    if type(st) == "table" then
        if st.ok then
            if type(st.elapsed) == "number" then
                return string.format(_("API status: OK (%.1fs) — Tap to retest"), st.elapsed)
            end
            return _("API status: OK — Tap to retest")
        else
            return string.format(_("API status: Failed (%s) — Tap to retry"), tostring(st.label or "error"))
        end
    end
    return _("API status: Key set — Tap to test")
end

function Clarify:addToMainMenu(menu_items)
    local lang_items = {}
    for _i, mode in ipairs(Gemini.OUTPUT_LANGUAGE_MODES) do
        table.insert(lang_items, {
            text = _(mode.menu),
            radio = true,
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg.output_language == mode.id
            end,
            callback = function()
                self:saveOutputLanguage(mode.id)
            end,
        })
    end

    local loading_style_items = {
        {
            text = _("Card (3-step pills)"),
            radio = true,
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg.loading_style ~= "compact"
            end,
            callback = function()
                self:saveLoadingStyle("card")
            end,
        },
        {
            text = _("Compact (minimal bar)"),
            radio = true,
            checked_func = function()
                local cfg = self:loadConfig()
                return cfg.loading_style == "compact"
            end,
            callback = function()
                self:saveLoadingStyle("compact")
            end,
        },
    }

    menu_items.clarify = {
        text = _("Clarify"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text_func = function()
                    local cfg = self:loadConfig()
                    return _("Output language: ") .. Gemini.getLanguageShortLabel(cfg.output_language)
                end,
                sub_item_table = lang_items,
            },
            {
                text_func = function()
                    local cfg = self:loadConfig()
                    local label = (cfg.loading_style == "compact") and _("Compact") or _("Card")
                    return _("Loading style: ") .. label
                end,
                sub_item_table = loading_style_items,
            },
            {
                text = _("Set API key…"),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:showApiKeySetupDialog(function()
                        self:safeUpdateTouchMenu(touchmenu_instance)
                        self:finishWifiSessionIfIdle()
                    end)
                end,
            },
            {
                text_func = function()
                    return self:formatApiStatusLabel()
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    local cfg = self:loadConfig()
                    if cfg.syntax_error then
                        UIManager:show(InfoMessage:new{
                            text = _("Syntax error in koreader/settings/clarify.lua.\n\n")
                                .. _("Check your quotes and commas in that file.\nDetails: ") .. cfg.syntax_error,
                        })
                        return
                    end
                    if not Gemini.isApiKeyConfigured(cfg.api_key) then
                        self:showApiKeySetupDialog(function()
                            self:safeUpdateTouchMenu(touchmenu_instance)
                            self:finishWifiSessionIfIdle()
                        end)
                        return
                    end
                    self:runApiStatusTest(touchmenu_instance)
                end,
            },
        },
    }
end

function Clarify:captureBookContext()
    local ctx = {
        title = "",
        authors = "",
        language = "",
        chapter = "",
        progress_pct = nil,
    }
    if not self.ui then
        return ctx
    end

    local props = self.ui.doc_props
    if type(props) == "table" then
        ctx.title = sanitizeUtf8(props.display_title or props.title or "")
        ctx.authors = sanitizeUtf8(props.authors or "")
        ctx.language = sanitizeUtf8(props.language or "")
    end

    local current_page = nil
    if type(self.ui.getCurrentPage) == "function" then
        local ok, pg = pcall(function() return self.ui:getCurrentPage() end)
        if ok and type(pg) == "number" and pg > 0 then
            current_page = pg
        end
    end

    local total_pages = nil
    if self.ui.document and type(self.ui.document.getPageCount) == "function" then
        local ok, cnt = pcall(function() return self.ui.document:getPageCount() end)
        if ok and type(cnt) == "number" and cnt > 0 then
            total_pages = cnt
        end
    end

    if current_page and total_pages then
        local pct = math.floor((current_page / total_pages) * 100 + 0.5)
        if pct < 0 then pct = 0 end
        if pct > 100 then pct = 100 end
        ctx.progress_pct = pct
    end

    if self.ui.toc then
        local ok, chapter
        if current_page and type(self.ui.toc.getTocTitleByPage) == "function" then
            ok, chapter = pcall(function() return self.ui.toc:getTocTitleByPage(current_page) end)
        elseif type(self.ui.toc.getTocTitleOfCurrentPage) == "function" then
            ok, chapter = pcall(function() return self.ui.toc:getTocTitleOfCurrentPage() end)
        end
        if ok and type(chapter) == "string" and chapter ~= "" then
            ctx.chapter = sanitizeUtf8(chapter)
        end
    end

    return ctx
end

local function stripEdgeOverlap(text, needle, from_end)
    if type(text) ~= "string" or type(needle) ~= "string" or text == "" or needle == "" then
        return text
    end
    if #text < #needle then
        return text
    end
    if from_end then
        if text:sub(#text - #needle + 1) == needle then
            return text:sub(1, #text - #needle)
        end
    else
        if text:sub(1, #needle) == needle then
            return text:sub(#needle + 1)
        end
    end
    return text
end

local SENTENCE_TERMINATORS = {
    "!", "?", "。", "！", "？",
}

local CLOSING_QUOTES_OR_PARENS_LIST = {
    "\"", "'", ")", "」", "』", "”", "»",
}

local CLOSING_QUOTES_OR_PARENS = {
    ["\""] = true, ["'"] = true, [")"] = true,
    ["」"] = true, ["』"] = true, ["”"] = true, ["»"] = true,
}

local COMMON_ABBREVIATIONS = {
    ["mr."] = true, ["mrs."] = true, ["ms."] = true, ["dr."] = true,
    ["st."] = true, ["prof."] = true, ["sr."] = true, ["jr."] = true,
    ["vs."] = true, ["etc."] = true, ["e.g."] = true, ["i.e."] = true,
}

local function endsWithSentencePunct(s)
    if type(s) ~= "string" then
        return false
    end
    local trimmed = s:gsub("%s+$", "")
    if trimmed == "" then
        return false
    end
    -- Strip any trailing closing quotes/parens first so bare "(see below)" or "「疑心」"
    -- is NOT misclassified as sentence-final unless preceded by a real sentence terminator.
    local stripped = true
    while stripped and trimmed ~= "" do
        stripped = false
        for _, suf in ipairs(CLOSING_QUOTES_OR_PARENS_LIST) do
            if #trimmed >= #suf and trimmed:sub(#trimmed - #suf + 1) == suf then
                trimmed = trimmed:sub(1, #trimmed - #suf):gsub("%s+$", "")
                stripped = true
                break
            end
        end
    end
    if trimmed == "" then
        return false
    end
    for _, suf in ipairs(SENTENCE_TERMINATORS) do
        if #trimmed >= #suf and trimmed:sub(#trimmed - #suf + 1) == suf then
            return true
        end
    end
    if trimmed:sub(-1) == "." then
        local word_before = trimmed:match("([%a%.]+)$")
        if word_before and COMMON_ABBREVIATIONS[word_before:lower()] then
            return false
        end
        return true
    end
    return false
end

local function nextUtf8Char(s, pos)
    local b = s:byte(pos)
    if not b then
        return nil, pos
    end
    local clen = 1
    if b >= 0xF0 then
        clen = 4
    elseif b >= 0xE0 then
        clen = 3
    elseif b >= 0xC0 then
        clen = 2
    end
    local end_pos = math.min(#s, pos + clen - 1)
    return s:sub(pos, end_pos), end_pos + 1
end

--- Cut normalized UTF-8 text at the first sentence terminator (for PDF fallback where newlines are absent),
--- skipping decimal numbers (3.14) and common abbreviations (Mr., e.g.), then clamping to max_chars.
local function truncateAtFirstSentenceUtf8(s, max_chars)
    if type(s) ~= "string" or s == "" then
        return ""
    end
    local i = 1
    local len = #s
    local cut_end = len
    while i <= len do
        local ch, next_i = nextUtf8Char(s, i)
        if not ch then
            break
        end
        local is_term = false
        if ch == "。" or ch == "！" or ch == "？" or ch == "!" or ch == "?" then
            is_term = true
        elseif ch == "." then
            local prev_byte = i > 1 and s:byte(i - 1) or nil
            local next_ch = next_i <= len and nextUtf8Char(s, next_i) or nil
            local is_decimal = prev_byte and prev_byte >= 48 and prev_byte <= 57
                and next_ch and next_ch:match("^%d$") ~= nil
            local is_boundary = (next_ch == nil) or (next_ch == " ") or (next_ch == "\t") or CLOSING_QUOTES_OR_PARENS[next_ch]
            if not is_decimal and is_boundary then
                -- Check for common abbreviations ending at this period (e.g. Mr., Dr., e.g.).
                local word_before = s:sub(1, i):match("([%a%.]+)$")
                if not (word_before and COMMON_ABBREVIATIONS[word_before:lower()]) then
                    is_term = true
                end
            end
        end

        if is_term then
            cut_end = next_i - 1
            -- Include immediately following closing quote/paren if present.
            local after_ch, after_next_i = nextUtf8Char(s, next_i)
            if after_ch and CLOSING_QUOTES_OR_PARENS[after_ch] then
                cut_end = after_next_i - 1
            end
            break
        end
        i = next_i
    end
    local cut = s:sub(1, cut_end):gsub("%s+$", "")
    local out = Gemini.truncateHighlight(cut, max_chars)
    return out
end

--- Extract asymmetric EPUB/CreDocument surrounding context (~1200 chars before + ~150 chars after;
--- ~450 before / ~60 after for CJK/Hangul). On PDF fallback (no paragraph newlines), keeps preceding
--- context plus a tight sentence-bounded following slice (<=40 Latin / <=20 CJK) only when mid-sentence.
function Clarify:captureSurroundingContext(highlight_module, highlight_text, book_lang)
    if type(highlight_text) ~= "string" or highlight_text == "" then
        return nil, nil
    end
    if Gemini.countUtf8Chars(highlight_text) > Gemini.MAX_CONTEXT_HIGHLIGHT_CHARS then
        return nil, nil
    end
    if type(highlight_module) ~= "table" or type(highlight_module.selected_text) ~= "table" then
        return nil, nil
    end

    local sel = highlight_module.selected_text
    local pos0, pos1 = sel.pos0, sel.pos1
    local is_cjk = Gemini.isCjkText(highlight_text, book_lang)
    local before_limit = is_cjk and Gemini.MAX_CONTEXT_BEFORE_CJK_CHARS or Gemini.MAX_CONTEXT_BEFORE_CHARS
    local after_limit = is_cjk and Gemini.MAX_CONTEXT_AFTER_CJK_CHARS or Gemini.MAX_CONTEXT_AFTER_CHARS

    local raw_prev, raw_next = nil, nil
    local used_pdf_fallback = false
    local doc = self.ui and self.ui.document

    -- Fast asymmetric path on KOReader CreDocument (avoids symmetric C++ loops & redundant restore_selection).
    if doc
        and pos0 and pos1
        and type(doc.getPrevVisibleWordStart) == "function"
        and type(doc.getNextVisibleWordEnd) == "function"
        and type(doc.getTextFromXPointers) == "function"
    then
        local prev_check_every = is_cjk and 3 or 20
        local ok_prev, p_text = pcall(function()
            local cur = pos0
            for step = 1, 220 do
                local prev_pos = doc:getPrevVisibleWordStart(cur)
                if not prev_pos or prev_pos == cur then
                    break
                end
                cur = prev_pos
                if (step % prev_check_every) == 0 then
                    local sample = doc:getTextFromXPointers(cur, pos0)
                    if type(sample) == "string" and Gemini.countUtf8Chars(sample) >= before_limit then
                        return sample
                    end
                end
            end
            if cur ~= pos0 then
                return doc:getTextFromXPointers(cur, pos0)
            end
            return nil
        end)
        if ok_prev and type(p_text) == "string" then
            raw_prev = p_text
        end

        local next_check_every = is_cjk and 2 or 10
        local ok_next, n_text = pcall(function()
            local cur = pos1
            for step = 1, 30 do
                local next_pos = doc:getNextVisibleWordEnd(cur)
                if not next_pos or next_pos == cur then
                    break
                end
                cur = next_pos
                if (step % next_check_every) == 0 then
                    local sample = doc:getTextFromXPointers(pos1, cur)
                    if type(sample) == "string" and Gemini.countUtf8Chars(sample) >= after_limit then
                        return sample
                    end
                end
            end
            if cur ~= pos1 then
                return doc:getTextFromXPointers(pos1, cur)
            end
            return nil
        end)
        if ok_next and type(n_text) == "string" then
            raw_next = n_text
        end
    elseif type(highlight_module.getSelectedWordContext) == "function" then
        -- Fallback for providers (e.g. PDF KoptInterface) exposing only getSelectedWordContext:
        -- keep preceding context; include a tight sentence-bounded following slice ONLY if highlight is mid-sentence.
        used_pdf_fallback = true
        local ok_ctx, p_text, n_text = pcall(highlight_module.getSelectedWordContext, highlight_module, 60)
        if ok_ctx then
            raw_prev = p_text
            if not endsWithSentencePunct(highlight_text) then
                raw_next = n_text
            else
                raw_next = nil
            end
        end
    end

    local prev_clean, next_clean = nil, nil
    if type(raw_prev) == "string" and raw_prev ~= "" then
        local s = sanitizeUtf8(raw_prev):gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        s = stripEdgeOverlap(s, highlight_text, true):gsub("%s+$", "")
        if s ~= "" then
            prev_clean = Gemini.truncateTailUtf8(s, before_limit)
        end
    end
    if type(raw_next) == "string" and raw_next ~= "" then
        local s = sanitizeUtf8(raw_next):gsub("\r\n", "\n"):gsub("\r", "\n")
        -- Never cross into the next paragraph/chapter after the highlight (strict spoiler guard).
        local first_nl = s:find("\n", 1, true)
        if first_nl then
            s = s:sub(1, first_nl - 1)
        end
        s = s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        s = stripEdgeOverlap(s, highlight_text, false):gsub("^%s+", "")
        if s ~= "" then
            if used_pdf_fallback then
                local pdf_after_limit = is_cjk and Gemini.MAX_PDF_CONTEXT_AFTER_CJK_CHARS or Gemini.MAX_PDF_CONTEXT_AFTER_CHARS
                local cut = truncateAtFirstSentenceUtf8(s, pdf_after_limit)
                if cut ~= "" then
                    next_clean = cut
                end
            else
                next_clean = Gemini.truncateHighlight(s, after_limit)
            end
        end
    end

    return prev_clean, next_clean
end

--- Capture highlight coordinates synchronously before ReaderHighlight:onClose() clears selected_text.
function Clarify:captureSelectionSnapshot(highlight_module, cleaned_text, book_context)
    if type(highlight_module) ~= "table" or type(highlight_module.selected_text) ~= "table" then
        return nil
    end
    local sel = highlight_module.selected_text
    if not sel.pos0 or not sel.pos1 then
        return nil
    end
    local hl_view = highlight_module.view and highlight_module.view.highlight
        or (self.view and self.view.highlight)
    local drawer = sel.drawer or (hl_view and hl_view.saved_drawer) or "lighten"
    local color = sel.color or (hl_view and hl_view.saved_color) or "gray"
    local is_paging = (self.ui and self.ui.paging ~= nil) or false
    local is_rolling = (self.ui and self.ui.rolling ~= nil) or (not is_paging and type(sel.pos0) == "string")
    return {
        pos0 = sel.pos0,
        pos1 = sel.pos1,
        pboxes = sel.pboxes,
        ext = sel.ext,
        text = cleaned_text,
        drawer = drawer,
        color = color,
        chapter = book_context and book_context.chapter or nil,
        doc_file = self.ui and self.ui.document and self.ui.document.file or nil,
        is_paging = is_paging,
        is_rolling = is_rolling,
    }
end

function Clarify:stopActiveKeySetup(skip_wifi_restore)
    local ks = package.loaded["clarify_keysetup"]
    local ks_active = (type(ks) == "table" and type(ks.isActive) == "function" and ks.isActive())
    if self._active_keysetup or ks_active then
        if type(ks) == "table" and type(ks.stop) == "function" then
            ks.stop({ skip_wifi_restore = skip_wifi_restore and true or false })
        else
            self._active_keysetup = false
            if not skip_wifi_restore then
                self:finishWifiSessionIfIdle()
            end
        end
    end
end

function Clarify:openManualApiKeyInput(on_saved_cb)
    local input_dialog
    local resuming = false
    input_dialog = InputDialog:new{
        title = _("Set Gemini API key"),
        input = "",
        input_hint = _("AIza..."),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(input_dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local raw = input_dialog:getInputText()
                        local ok, err_msg = self:saveApiKey(raw)
                        if not ok then
                            UIManager:show(InfoMessage:new{
                                text = err_msg or _("Invalid API key."),
                                timeout = 3,
                            })
                            return
                        end
                        local will_resume = (type(on_saved_cb) == "function" and not self._widget_closed)
                        resuming = will_resume
                        UIManager:close(input_dialog)
                        if will_resume then
                            UIManager:show(InfoMessage:new{
                                text = _("API key saved!"),
                                timeout = 1,
                            })
                            on_saved_cb()
                        else
                            UIManager:show(InfoMessage:new{
                                text = _("API key saved to koreader/settings/clarify.lua."),
                                timeout = 2,
                            })
                        end
                    end,
                },
            },
        },
    }
    local orig_on_close = input_dialog.onCloseWidget
    input_dialog.onCloseWidget = function(dlg, ...)
        local res
        if type(orig_on_close) == "function" then
            res = orig_on_close(dlg, ...)
        end
        if not resuming then
            self:finishWifiSessionIfIdle()
        end
        return res
    end
    UIManager:show(input_dialog)
    input_dialog:onShowKeyboard()
end

function Clarify:startQrApiKeySetup(on_saved_cb)
    local ks = loadKeySetup()
    if not ks then
        UIManager:show(InfoMessage:new{
            text = _("QR setup module could not be loaded. Use 'Type on device' or edit koreader/settings/clarify.lua over USB."),
        })
        return
    end

    NetworkMgr:runWhenConnected(function()
        if self._widget_closed then
            return
        end
        self._wifi_session_pending = true

        local started = ks.start({
            socket = self._keysetup_socket,
            clock = self._clock,
            exec = self._keysetup_exec,
            rng_bytes = self._keysetup_rng,
            save_key = function(cleaned_key)
                return self:saveApiKey(cleaned_key)
            end,
            on_saved = function()
                if type(on_saved_cb) == "function" and not self._widget_closed then
                    on_saved_cb()
                else
                    UIManager:show(InfoMessage:new{
                        text = _("API key saved to koreader/settings/clarify.lua."),
                        timeout = 2,
                    })
                    self:finishWifiSessionIfIdle()
                end
            end,
            on_manual = function()
                self:openManualApiKeyInput(on_saved_cb)
            end,
            on_stopped = function(stop_opts)
                self._active_keysetup = false
                if not (stop_opts and stop_opts.skip_wifi_restore) then
                    self:finishWifiSessionIfIdle()
                end
            end,
            on_error = function(msg)
                self._active_keysetup = false
                UIManager:show(InfoMessage:new{
                    text = msg,
                })
                self:finishWifiSessionIfIdle()
            end,
        })
        self._active_keysetup = started and true or false
    end)
end

function Clarify:showApiKeySetupDialog(on_saved_cb)
    self:ensureSettingsTemplate()
    local cfg = self:loadConfig()
    local has_key = (not cfg.syntax_error) and Gemini.isApiKeyConfigured(cfg.api_key)
    local path_str = getSettingsPath()
    local title_text
    if has_key then
        title_text = _("Update your Gemini API key.\n\nChoose how to enter a new key (or edit via USB:\n") .. path_str .. "):"
    else
        title_text = _("Clarify needs a Gemini API key.\n\nChoose how to enter it (or edit via USB:\n") .. path_str .. "):"
    end

    local dialog
    local transitioning = false
    dialog = ButtonDialog:new{
        title = title_text,
        buttons = {
            {
                {
                    text = _("Scan QR (Phone / PC)"),
                    callback = function()
                        transitioning = true
                        UIManager:close(dialog)
                        self:startQrApiKeySetup(on_saved_cb)
                    end,
                },
            },
            {
                {
                    text = _("Type on device"),
                    callback = function()
                        transitioning = true
                        UIManager:close(dialog)
                        self:openManualApiKeyInput(on_saved_cb)
                    end,
                },
            },
            {
                {
                    text = _("Close"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    local orig_on_close = dialog.onCloseWidget
    dialog.onCloseWidget = function(dlg, ...)
        local res
        if type(orig_on_close) == "function" then
            res = orig_on_close(dlg, ...)
        end
        if not transitioning then
            self:finishWifiSessionIfIdle()
        end
        return res
    end
    UIManager:show(dialog)
end

function Clarify:showMissingKeyDialog(on_saved_cb)
    self:showApiKeySetupDialog(on_saved_cb)
end

function Clarify:onSuspend()
    -- Close QR dialog & plug Kindle iptables without triggering Wi-Fi prompts while entering sleep.
    self:stopActiveKeySetup(true)
end

function Clarify:onExit()
    self:stopActiveKeySetup(true)
end

function Clarify:onCloseWidget()
    self._widget_closed = true
    self:stopActiveKeySetup(true)
    self:closeActivePopup(false)
    self:cancelActiveProgress(true)
end

function Clarify:finishWifiSessionIfIdle()
    if self._wifi_session_pending
        and not self._active_popup
        and not self._active_progress
        and not self._active_keysetup
    then
        self._wifi_session_pending = false
        NetworkMgr:afterWifiAction()
    end
end

local function readAvailableFromFD(fd)
    if not fd or type(ffiutil.getNonBlockingReadSize) ~= "function" then
        return ""
    end
    local chunks = {}
    local buf = ffi.new("char[?]", 4096)
    while true do
        local avail = ffiutil.getNonBlockingReadSize(fd)
        if not avail or avail <= 0 then
            break
        end
        local to_read = math.min(avail, 4096)
        local n = tonumber(ffi.C.read(fd, ffi.cast("void*", buf), to_read))
        if not n or n <= 0 then
            break
        end
        table.insert(chunks, ffi.string(buf, n))
    end
    return table.concat(chunks)
end

function Clarify:cancelActiveProgress(restore_wifi)
    if self._active_cancel then
        local fn = self._active_cancel
        self._active_cancel = nil
        pcall(fn)
    end
    if self._active_progress then
        local dlg = self._active_progress
        self._active_progress = nil
        dlg:dismissQuietly()
    end
    if restore_wifi then
        self:finishWifiSessionIfIdle()
    end
end

--- Run a Gemini request in a non-blocking subprocess with NDJSON progress streaming,
--- 3-step pill progress card, auto-fallback, 23s watchdog, tap-outside-to-cancel, and Retry.
function Clarify:runOnlineWithProgress(req_opts, on_success, retry_fn, ui_opts)
    ui_opts = ui_opts or {}
    self:cancelActiveProgress(false)

    NetworkMgr:runWhenConnected(function()
        -- Guard against async double-triggers while Wi-Fi was still connecting.
        self:cancelActiveProgress(false)
        self._wifi_session_pending = true

        local current_model = (req_opts.model and req_opts.model ~= "" and req_opts.model) or Gemini.DEFAULT_MODEL
        local base_status = (type(req_opts.connecting_status) == "string" and req_opts.connecting_status ~= "")
            and req_opts.connecting_status or _("Connecting…")
        local current_step = 1
        local heartbeat_tick = 0
        local clock_fn = self._clock or os.time
        local read_chunk_fn = self._read_fd_chunk or readAvailableFromFD
        local start_ts = clock_fn()
        local last_heartbeat_sec = 0
        local stopped = false
        local line_buf = ""
        local terminal_result = nil
        local pid, read_fd = nil, nil
        local poll_fn = nil
        local finish_timer_fn = nil
        local my_cancel = nil
        local is_api_test = (ui_opts.is_api_test == true)
        local effective_style = ui_opts.force_card and "card"
            or Gemini.normalizeLoadingStyle(ui_opts.loading_style or Gemini.DEFAULT_LOADING_STYLE)

        local progress_dlg

        local function scheduleReap(child_pid)
            if not child_pid then return end
            local reap
            reap = function()
                if not ffiutil.isSubProcessDone(child_pid) then
                    UIManager:scheduleIn(0.5, reap)
                end
            end
            UIManager:scheduleIn(0.5, reap)
        end

        local function cancelFinishTimer()
            if finish_timer_fn and UIManager.unschedule then
                UIManager:unschedule(finish_timer_fn)
            end
            finish_timer_fn = nil
        end

        local function stopSubprocess(kill_child)
            if kill_child then
                cancelFinishTimer()
            end
            if stopped then
                return
            end
            stopped = true
            if poll_fn and UIManager.unschedule then
                UIManager:unschedule(poll_fn)
            end
            if kill_child and my_cancel and self._active_cancel == my_cancel then
                self._active_cancel = nil
            end
            if kill_child and pid then
                ffiutil.terminateSubProcess(pid)
                if type(read_fd) == "number" then
                    pcall(function() ffi.C.close(read_fd) end)
                end
                read_fd = nil
                scheduleReap(pid)
            elseif type(read_fd) == "number" then
                pcall(function() ffi.C.close(read_fd) end)
                read_fd = nil
            end
        end

        local function processNDJSONChunk(raw_chunk)
            if type(raw_chunk) ~= "string" or raw_chunk == "" then
                return
            end
            line_buf = line_buf .. raw_chunk
            while true do
                local nl = line_buf:find("\n", 1, true)
                if not nl then
                    break
                end
                local line = line_buf:sub(1, nl - 1)
                line_buf = line_buf:sub(nl + 1)
                if line ~= "" then
                    local ok, msg = pcall(rapidjson.decode, line)
                    if ok and type(msg) == "table" then
                        if msg.t == "p" then
                            current_step = msg.step or current_step
                            if type(msg.model) == "string" and msg.model ~= "" then
                                current_model = msg.model
                            end
                            if type(msg.status) == "string" and msg.status ~= "" then
                                base_status = msg.status
                            end
                            last_heartbeat_sec = clock_fn() - start_ts
                            if progress_dlg then
                                progress_dlg:updateState({
                                    step = current_step,
                                    model_name = current_model,
                                    status_text = base_status,
                                    show_retry = (msg.failed == true) or progress_dlg.show_retry,
                                    is_error = false,
                                })
                            end
                        elseif msg.t == "r" and type(msg.result) == "table" then
                            terminal_result = msg.result
                        end
                    end
                end
            end
        end

        local function showErrorInCard(err_msg, err_model, err_code, err_result)
            if type(ui_opts.on_error) == "function" then
                pcall(ui_opts.on_error, err_result or { ok = false, error_code = err_code, message = err_msg })
            end
            local is_auth_err = (err_code == "AUTH_ERROR")
            if progress_dlg and not progress_dlg._closed then
                progress_dlg:updateState({
                    step = 0,
                    model_name = err_model or current_model,
                    status_text = err_msg or _("Could not get an answer from Gemini."),
                    show_retry = true,
                    show_set_key = is_auth_err,
                    is_error = true,
                })
            else
                UIManager:show(InfoMessage:new{
                    text = err_msg or _("Could not get an answer from Gemini."),
                })
                self:finishWifiSessionIfIdle()
            end
        end

        progress_dlg = ClarifyProgressDialog:new{
            loading_style = effective_style,
            model_name = current_model,
            step = 1,
            status_text = base_status,
            heartbeat_tick = 0,
            show_retry = false,
            show_set_key = false,
            is_error = false,
            flush_events_on_show = ui_opts.flush_events_on_show == true,
            on_cancel = function()
                stopSubprocess(true)
                if self._active_progress == progress_dlg then
                    self._active_progress = nil
                end
                self:finishWifiSessionIfIdle()
            end,
            on_retry = function()
                stopSubprocess(true)
                if self._active_progress == progress_dlg then
                    self._active_progress = nil
                end
                if type(retry_fn) == "function" then
                    retry_fn()
                end
            end,
            on_set_key = function()
                stopSubprocess(true)
                if self._active_progress == progress_dlg then
                    self._active_progress = nil
                end
                local set_key_cb = ui_opts.on_set_key_saved or retry_fn
                self:showApiKeySetupDialog(set_key_cb)
            end,
        }
        self._active_progress = progress_dlg
        my_cancel = function() stopSubprocess(true) end
        self._active_cancel = my_cancel
        UIManager:show(progress_dlg)

        local function invokeGemini(progress_cb)
            if is_api_test then
                return Gemini.requestApiTest(req_opts, { on_progress = progress_cb })
            end
            return Gemini.request(req_opts, { on_progress = progress_cb })
        end

        -- Fork child subprocess (with unbuffered POSIX writeToFD for NDJSON progress frames).
        local has_fork = (type(ffiutil.runInSubProcess) == "function")
        if has_fork then
            local fork_pid, fork_fd_or_err = ffiutil.runInSubProcess(function(_, child_write_fd)
                local function emitLine(obj, close_fd)
                    local ok_e, encoded = pcall(rapidjson.encode, obj)
                    if ok_e and type(encoded) == "string" then
                        ffiutil.writeToFD(child_write_fd, encoded .. "\n", close_fd and true or false)
                    elseif close_fd then
                        ffiutil.writeToFD(child_write_fd, "", true)
                    end
                end
                local ok_req, res = pcall(function()
                    return invokeGemini(function(evt)
                        emitLine({
                            t = "p",
                            step = evt.step,
                            model = evt.model,
                            status = evt.status,
                            failed = evt.failed,
                        }, false)
                    end)
                end)
                if not ok_req or type(res) ~= "table" then
                    res = {
                        ok = false,
                        error_code = "SUBPROCESS_ERROR",
                        message = "Unexpected error while contacting Gemini. Tap Retry.",
                    }
                end
                emitLine({ t = "r", result = res }, true)
            end, true)

            if not fork_pid then
                logger.warn("Clarify: runInSubProcess failed:", tostring(fork_fd_or_err))
                stopSubprocess(false)
                showErrorInCard(_("Could not start background request. Tap Retry."), current_model, "FORK_ERROR")
                return
            end
            pid, read_fd = fork_pid, fork_fd_or_err
        else
            -- Non-fork test harness fallback: run via Trapper:dismissableRunInSubprocess.
            Trapper:wrap(function()
                local completed, result = Trapper:dismissableRunInSubprocess(function()
                    return invokeGemini(function(evt)
                        processNDJSONChunk(rapidjson.encode({
                            t = "p",
                            step = evt.step,
                            model = evt.model,
                            status = evt.status,
                            failed = evt.failed,
                        }) .. "\n")
                    end)
                end, false)
                if progress_dlg._closed then
                    return
                end
                if not completed then
                    progress_dlg:onClose()
                    return
                end
                if type(result) == "table" and result.ok then
                    if self._active_progress == progress_dlg then
                        self._active_progress = nil
                    end
                    if self._active_cancel == my_cancel then
                        self._active_cancel = nil
                    end
                    progress_dlg:dismissQuietly()
                    on_success(result)
                    self:finishWifiSessionIfIdle()
                else
                    local msg = (type(result) == "table" and result.message)
                        or _("Could not get an answer from Gemini.")
                    showErrorInCard(
                        msg,
                        type(result) == "table" and result.model_used or current_model,
                        type(result) == "table" and result.error_code or nil,
                        type(result) == "table" and result or nil
                    )
                end
            end)
            return
        end

        poll_fn = function()
            if stopped then
                return
            end

            -- Drain any available NDJSON progress/result frames without blocking.
            if read_fd then
                local chunk = read_chunk_fn(read_fd)
                if chunk ~= "" then
                    processNDJSONChunk(chunk)
                end
            end

            local done = ffiutil.isSubProcessDone(pid)
            if terminal_result or done then
                -- Only call blocking readAllFromFD when child exited without delivering terminal_result yet.
                if read_fd and not terminal_result then
                    local rest = ffiutil.readAllFromFD(read_fd)
                    read_fd = nil
                    processNDJSONChunk(rest)
                end
                stopSubprocess(not done)

                if progress_dlg._closed then
                    return
                end

                if type(terminal_result) == "table" and terminal_result.ok then
                    -- Flash full 3/3 pills & 3/3 filled stars briefly (0.25s) so e-ink visibly completes before popup opens!
                    local final_res = terminal_result
                    progress_dlg:updateState({
                        step = 3,
                        status_text = _("Reading answer…"),
                        is_error = false,
                    })
                    finish_timer_fn = function()
                        finish_timer_fn = nil
                        if self._widget_closed or progress_dlg._closed then
                            return
                        end
                        if self._active_progress == progress_dlg then
                            self._active_progress = nil
                        end
                        if my_cancel and self._active_cancel == my_cancel then
                            self._active_cancel = nil
                        end
                        progress_dlg:dismissQuietly()
                        local ok_cb, cb_err = pcall(on_success, final_res)
                        if not ok_cb then
                            logger.warn("Clarify: success callback error:", tostring(cb_err))
                        end
                        self:finishWifiSessionIfIdle()
                    end
                    UIManager:scheduleIn(COMPLETION_FLASH_SEC, finish_timer_fn)
                else
                    if my_cancel and self._active_cancel == my_cancel then
                        self._active_cancel = nil
                    end
                    local msg = (type(terminal_result) == "table" and terminal_result.message)
                        or _("Could not get an answer from Gemini. Tap Retry.")
                    showErrorInCard(
                        msg,
                        type(terminal_result) == "table" and terminal_result.model_used or current_model,
                        type(terminal_result) == "table" and terminal_result.error_code or nil,
                        type(terminal_result) == "table" and terminal_result or nil
                    )
                end
                return
            end

            local elapsed = clock_fn() - start_ts
            -- Hard parent watchdog (survives synchronous DNS hangs inside child getaddrinfo).
            if elapsed >= PARENT_WATCHDOG_SEC then
                stopSubprocess(true)
                showErrorInCard(_("Request timed out. Check Wi-Fi signal and tap Retry."), current_model, "TIMEOUT")
                return
            end

            -- Advance 3-star cluster from 1/3 -> 2/3 filled at 2s; tick elapsed seconds every 2s starting at 4s.
            if current_step == 2 and heartbeat_tick == 0 and elapsed >= STAR_STAGE2_SEC and elapsed < HEARTBEAT_START_SEC then
                heartbeat_tick = 1
                progress_dlg:updateState({
                    heartbeat_tick = heartbeat_tick,
                })
            elseif current_step == 2 and elapsed >= HEARTBEAT_START_SEC and (elapsed - last_heartbeat_sec) >= HEARTBEAT_STEP_SEC then
                last_heartbeat_sec = elapsed
                heartbeat_tick = heartbeat_tick + 1
                progress_dlg:updateState({
                    status_text = string.format("%s (%ds)", base_status, elapsed),
                    heartbeat_tick = heartbeat_tick,
                })
            end

            UIManager:scheduleIn(PROGRESS_POLL_INTERVAL_SEC, poll_fn)
        end

        UIManager:scheduleIn(PROGRESS_POLL_INTERVAL_SEC, poll_fn)
    end)
end

local SESSION_CACHE_MAX = 12

function Clarify:getCachedLookup(cache_key)
    return self._session_cache and self._session_cache[cache_key] or nil
end

function Clarify:putCachedLookup(cache_key, entry)
    self._session_cache = self._session_cache or {}
    self._session_cache_order = self._session_cache_order or {}
    if not self._session_cache[cache_key] then
        table.insert(self._session_cache_order, cache_key)
        if #self._session_cache_order > SESSION_CACHE_MAX then
            local oldest = table.remove(self._session_cache_order, 1)
            self._session_cache[oldest] = nil
        end
    end
    self._session_cache[cache_key] = entry
end

function Clarify:onClarify(highlight_text, book_context, override_language, ui_opts, selection_snapshot, mode)
    if type(highlight_text) ~= "string" or highlight_text:match("^%s*$") then
        UIManager:show(InfoMessage:new{
            text = _("No text selected to clarify."),
            timeout = 3,
        })
        return
    end

    local norm_mode = (mode == Gemini.MODE_PHRASING) and Gemini.MODE_PHRASING or Gemini.MODE_CLARIFY
    local fallback_chip = (norm_mode == Gemini.MODE_PHRASING) and "Examples" or "Simpler"
    local text, was_truncated = Gemini.truncateHighlight(highlight_text, Gemini.MAX_HIGHLIGHT_CHARS)

    -- Read config first (fast local read) so output_language is part of the session cache key.
    local config = self:loadConfig()
    if config.syntax_error then
        UIManager:show(InfoMessage:new{
            text = _("Syntax error in koreader/settings/clarify.lua.\n\n")
                .. _("Check your quotes and commas in that file.\nDetails: ") .. config.syntax_error,
        })
        return
    end

    local output_language = Gemini.normalizeOutputLanguage(override_language or config.output_language)
    local cache_key = normalizeCacheKey(text, book_context, output_language, norm_mode)

    -- 1. Check in-memory session cache BEFORE touching NetworkMgr (instant offline reopen & mode/language switch-back).
    local cached = self:getCachedLookup(cache_key)
    if cached then
        local session = {
            mode = norm_mode,
            highlight_text = text,
            was_truncated = was_truncated,
            book_context = book_context,
            selection_snapshot = selection_snapshot,
            output_language = output_language,
            system_prompt = cached.system_prompt,
            contents = {
                { role = "user", parts = { { text = cached.initial_user_msg } } },
                { role = "model", parts = { { text = cached.raw_model_text } } },
            },
            entries = {
                { answer = cached.answer },
            },
            followups = cached.followups,
            turns = 0,
        }
        self:showPopup(session)
        return
    end

    -- 2. Missing API key guard BEFORE waking Wi-Fi.
    if not Gemini.isApiKeyConfigured(config.api_key) then
        self:showMissingKeyDialog(function()
            self:onClarify(highlight_text, book_context, override_language, ui_opts, selection_snapshot, norm_mode)
        end)
        return
    end

    local system_prompt
    local max_tokens
    if norm_mode == Gemini.MODE_PHRASING then
        system_prompt = Gemini.buildPhrasingSystemPrompt(book_context, output_language)
        max_tokens = Gemini.PHRASING_MAX_OUTPUT_TOKENS
    else
        system_prompt = Gemini.buildSystemPrompt(book_context, output_language)
        max_tokens = Gemini.MAX_OUTPUT_TOKENS
    end
    local initial_user_msg = Gemini.buildInitialUserMessage(text, book_context, norm_mode)
    local contents = {
        { role = "user", parts = { { text = initial_user_msg } } },
    }

    local req_opts = {
        api_key = config.api_key,
        model = config.model,
        fallback_model = config.fallback_model,
        disable_thinking = config.disable_thinking,
        max_output_tokens = max_tokens,
        fallback_chip = fallback_chip,
        system_prompt = system_prompt,
        contents = contents,
    }

    local run_ui_opts = {
        flush_events_on_show = ui_opts and ui_opts.flush_events_on_show == true or false,
        loading_style = config.loading_style,
    }

    self:runOnlineWithProgress(
        req_opts,
        function(result)
            self:putCachedLookup(cache_key, {
                system_prompt = system_prompt,
                initial_user_msg = initial_user_msg,
                answer = result.answer,
                raw_model_text = result.raw_model_text or result.answer,
                followups = result.followups or { fallback_chip },
            })

            local session = {
                mode = norm_mode,
                highlight_text = text,
                was_truncated = was_truncated,
                book_context = book_context,
                selection_snapshot = selection_snapshot,
                output_language = output_language,
                system_prompt = system_prompt,
                contents = {
                    { role = "user", parts = { { text = initial_user_msg } } },
                    { role = "model", parts = { { text = result.raw_model_text or result.answer } } },
                },
                entries = {
                    { answer = result.answer },
                },
                followups = result.followups or { fallback_chip },
                turns = 0,
            }
            self:showPopup(session)
        end,
        function()
            -- Retry from scratch starting cleanly with the primary model.
            self:onClarify(highlight_text, book_context, output_language, { flush_events_on_show = true }, selection_snapshot, norm_mode)
        end,
        run_ui_opts
    )
end

local function getNoteHeader(session)
    if session and session.mode == Gemini.MODE_PHRASING then
        return "[Phrasing]"
    end
    return "[Clarify]"
end

function Clarify:formatNoteText(session)
    local parts = {}
    for _, entry in ipairs(session.entries or {}) do
        if entry.question then
            table.insert(parts, "Q: " .. entry.question .. "\nA: " .. entry.answer)
        else
            table.insert(parts, entry.answer)
        end
    end
    return getNoteHeader(session) .. "\n" .. table.concat(parts, "\n\n")
end

--- Locate block_text inside note strictly on paragraph block boundaries (start == 1 or preceded by "\n\n",
--- and end == #note or followed by "\n\n"). Rejects turn-0 prefix matches when "\n\nQ: " follows.
local function findBoundedNoteBlock(note, block_text)
    if type(note) ~= "string" or type(block_text) ~= "string" or block_text == "" then
        return nil, nil
    end
    local search_from = 1
    while search_from <= #note do
        local s, e = note:find(block_text, search_from, true)
        if not s then
            return nil, nil
        end
        local valid_start = (s == 1) or (s > 2 and note:sub(s - 2, s - 1) == "\n\n")
        local valid_end = (e == #note) or (note:sub(e + 1, e + 2) == "\n\n")
        local followed_by_qa = (e < #note) and (note:sub(e + 1, e + 5) == "\n\nQ: ")
        if valid_start and valid_end and not followed_by_qa then
            return s, e
        end
        search_from = s + 1
    end
    return nil, nil
end

local function positionsEqual(a, b)
    if a == b then
        return true
    end
    if type(a) == "table" and type(b) == "table" then
        return a.page == b.page and a.x == b.x and a.y == b.y
    end
    return false
end

local function replacePlainSubstring(haystack, old_sub, new_sub)
    if type(haystack) ~= "string" or type(old_sub) ~= "string" or old_sub == "" then
        return nil
    end
    local s, e = haystack:find(old_sub, 1, true)
    if not s then
        return nil
    end
    return haystack:sub(1, s - 1) .. new_sub .. haystack:sub(e + 1)
end

local function updateSaveButtonLabel(viewer, label)
    if not viewer or not viewer.button_table or type(viewer.button_table.getButtonById) ~= "function" then
        return
    end
    local btn = viewer.button_table:getButtonById("clarify_save")
    if btn and type(btn.setText) == "function" then
        btn:setText(label, btn.width)
        if type(btn.refresh) == "function" then
            btn:refresh()
        end
        if UIManager.setDirty then
            UIManager:setDirty(viewer, function()
                return "ui", btn.dimen
            end)
        end
    end
end

function Clarify:saveSessionToNote(session, viewer)
    local snap = session and session.selection_snapshot
    local ann_mod = self.ui and self.ui.annotation
    if not snap or not snap.pos0 or not snap.pos1 or not ann_mod or type(ann_mod.annotations) ~= "table" then
        UIManager:show(InfoMessage:new{
            text = _("Cannot save note: highlight position is unavailable for this selection."),
            timeout = 3,
        })
        return false
    end

    local current_file = self.ui.document and self.ui.document.file or nil
    if snap.doc_file and current_file and snap.doc_file ~= current_file then
        UIManager:show(InfoMessage:new{
            text = _("Cannot save note: the active book has changed."),
            timeout = 3,
        })
        return false
    end

    local note_block = self:formatNoteText(session)
    local annotations = ann_mod.annotations

    -- Verify whether session.saved_annotation still exists in annotations (may have been deleted in Bookmarks).
    local target_ann = nil
    if session.saved_annotation then
        for _, item in ipairs(annotations) do
            if item == session.saved_annotation then
                target_ann = item
                break
            end
        end
        if not target_ann then
            session.saved_annotation = nil
            session.saved_note_text = nil
        end
    end

    -- Otherwise look for an existing highlight/note spanning the exact same pos0..pos1.
    if not target_ann then
        for _, item in ipairs(annotations) do
            if positionsEqual(item.pos0, snap.pos0) and positionsEqual(item.pos1, snap.pos1) then
                target_ann = item
                break
            end
        end
    end

    local is_pdf = snap.is_paging and self.ui.document and self.ui.document.is_pdf
    local hl_mod = self.ui.highlight
    local now_str = os.date("%Y-%m-%d %H:%M:%S")

    if target_ann then
        -- Already contains the exact current bounded [Clarify]/[Phrasing] block -> prevent duplicate save.
        if type(target_ann.note) == "string" and findBoundedNoteBlock(target_ann.note, note_block) then
            session.saved_annotation = target_ann
            session.saved_note_text = note_block
            updateSaveButtonLabel(viewer, _("Saved"))
            UIManager:show(InfoMessage:new{
                text = _("Already saved to highlight note."),
                timeout = 2,
            })
            return true
        end

        local prev_had_note = (type(target_ann.note) == "string" and target_ann.note ~= "")
        local updated_note = nil
        if prev_had_note and type(session.saved_note_text) == "string" and session.saved_note_text ~= "" then
            local bs, be = findBoundedNoteBlock(target_ann.note, session.saved_note_text)
            if bs then
                updated_note = target_ann.note:sub(1, bs - 1) .. note_block .. target_ann.note:sub(be + 1)
            end
        elseif prev_had_note and session.entries and session.entries[1] and type(session.entries[1].answer) == "string" then
            -- If a cached lookup was reopened after an earlier Save, upgrade its initial block for THIS mode in place.
            local initial_block = getNoteHeader(session) .. "\n" .. session.entries[1].answer
            local bs, be = findBoundedNoteBlock(target_ann.note, initial_block)
            if bs then
                updated_note = target_ann.note:sub(1, bs - 1) .. note_block .. target_ann.note:sub(be + 1)
            end
        end
        if updated_note then
            target_ann.note = updated_note
        elseif prev_had_note then
            target_ann.note = target_ann.note .. "\n\n" .. note_block
        else
            target_ann.note = note_block
        end
        target_ann.datetime_updated = now_str

        if is_pdf and hl_mod and type(hl_mod.writePdfAnnotation) == "function" then
            pcall(hl_mod.writePdfAnnotation, hl_mod, "content", target_ann, target_ann.note)
        end
        if type(self.ui.handleEvent) == "function" then
            if not prev_had_note then
                self.ui:handleEvent(Event:new("AnnotationsModified", {
                    target_ann,
                    nb_highlights_added = -1,
                    nb_notes_added = 1,
                }))
            else
                self.ui:handleEvent(Event:new("AnnotationsModified", { target_ann }))
            end
        end
    else
        local item = {
            page = snap.is_paging and snap.pos0.page or snap.pos0,
            pos0 = snap.pos0,
            pos1 = snap.pos1,
            text = snap.text,
            datetime = now_str,
            drawer = snap.drawer,
            color = snap.color,
            note = note_block,
            chapter = snap.chapter,
        }
        if snap.is_paging then
            item.pboxes = snap.pboxes
            item.ext = snap.ext
            if is_pdf and hl_mod and type(hl_mod.writePdfAnnotation) == "function" then
                pcall(hl_mod.writePdfAnnotation, hl_mod, "save", item)
                pcall(hl_mod.writePdfAnnotation, hl_mod, "content", item, note_block)
            end
        end
        local index = ann_mod:addItem(item)
        target_ann = item
        if self.view and self.view.footer and type(self.view.footer.maybeUpdateFooter) == "function" then
            pcall(self.view.footer.maybeUpdateFooter, self.view.footer)
        end
        if type(self.ui.handleEvent) == "function" then
            self.ui:handleEvent(Event:new("AnnotationsModified", {
                item,
                nb_notes_added = 1,
                index_modified = index,
            }))
        end
    end

    session.saved_annotation = target_ann
    session.saved_note_text = note_block
    updateSaveButtonLabel(viewer, _("Saved"))
    if UIManager.setDirty and self.ui.dialog then
        UIManager:setDirty(self.ui.dialog, "ui")
    end
    UIManager:show(InfoMessage:new{
        text = _("Saved to highlight note."),
        timeout = 2,
    })
    return true
end

function Clarify:formatSessionText(session, max_entries)
    local parts = {}
    if session.was_truncated then
        table.insert(parts, _("[Selection truncated to 20,000 characters]"))
    end
    local limit = max_entries or #session.entries
    for i = 1, math.min(limit, #session.entries) do
        local entry = session.entries[i]
        if entry.question then
            table.insert(parts, "Q: " .. entry.question .. "\n\nA: " .. entry.answer)
        else
            table.insert(parts, entry.answer)
        end
    end
    if not max_entries and session.turns >= Gemini.MAX_FOLLOWUP_TURNS then
        table.insert(parts, _("[Follow-up limit reached (5/5). Close and highlight again to start a new thread.]"))
    end
    return table.concat(parts, "\n\n")
end

function Clarify:closeActivePopup(replacing)
    if self._active_popup then
        local popup = self._active_popup
        self._replacing_popup = replacing and true or false
        if type(popup.onClose) == "function" then
            popup:onClose()
        else
            self._active_popup = nil
            UIManager:close(popup)
        end
        self._replacing_popup = false
    end
end

function Clarify:openLanguagePicker(session)
    local current = Gemini.normalizeOutputLanguage(session.output_language)
    local dialog
    local function makeBtn(mode)
        local label = mode.picker or mode.menu or mode.id
        if mode.id == current then
            label = "✓ " .. label
        end
        return {
            text = label,
            callback = function()
                UIManager:close(dialog)
                if mode.id == current then
                    return
                end
                local next_lang = self:saveOutputLanguage(mode.id)
                self:onClarify(session.highlight_text, session.book_context, next_lang, nil, session.selection_snapshot, session.mode)
            end,
        }
    end

    local modes = Gemini.OUTPUT_LANGUAGE_MODES
    local buttons = {}
    -- Row 1: Book (Auto) full-width; Rows 2-5: 2-column symmetric grid of 8 languages.
    if modes[1] then
        table.insert(buttons, { makeBtn(modes[1]) })
    end
    for i = 2, #modes, 2 do
        local row = { makeBtn(modes[i]) }
        if modes[i + 1] then
            table.insert(row, makeBtn(modes[i + 1]))
        end
        table.insert(buttons, row)
    end

    dialog = ButtonDialog:new{
        title = _("Output language"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function Clarify:showPopup(session)
    self:closeActivePopup(true)

    local can_followup = session.turns < Gemini.MAX_FOLLOWUP_TURNS
    local buttons_table = {}

    -- Row 1: Up to 2 model-generated contextual 1-tap follow-up chips.
    if can_followup and type(session.followups) == "table" and #session.followups > 0 then
        local chip_row = {}
        for i = 1, math.min(2, #session.followups) do
            local chip_text = session.followups[i]
            table.insert(chip_row, {
                text = chip_text,
                callback = function()
                    self:submitFollowup(session, chip_text)
                end,
            })
        end
        table.insert(buttons_table, chip_row)
    end

    local viewer
    local is_phrasing = (session.mode == Gemini.MODE_PHRASING)
    local other_mode = is_phrasing and Gemini.MODE_CLARIFY or Gemini.MODE_PHRASING
    local can_show_phrasing = is_phrasing
        or Gemini.isShortEnoughForPhrasing(
            session.highlight_text,
            session.book_context and session.book_context.language
        )
    local switch_label = is_phrasing and _("Clarify") or _("Phrasing")
    local lang_label = _("Lang: ") .. Gemini.getLanguageShortLabel(session.output_language)
    local can_save = (session.selection_snapshot ~= nil and session.selection_snapshot.pos0 ~= nil and session.selection_snapshot.pos1 ~= nil)
    local is_already_saved = (session.saved_note_text ~= nil and session.saved_note_text == self:formatNoteText(session))
    -- Row 2: Ask... + 1-tap Save to Note + Lang picker (9 languages) + 1-tap Clarify<->Phrasing switch (or Close on long paragraphs).
    -- Popup closes via top-right 'x' TitleBar button or tapping outside.
    local slot4_btn
    if can_show_phrasing then
        slot4_btn = {
            text = switch_label,
            callback = function()
                self:onClarify(
                    session.highlight_text,
                    session.book_context,
                    session.output_language,
                    nil,
                    session.selection_snapshot,
                    other_mode
                )
            end,
        }
    else
        slot4_btn = {
            text = _("Close"),
            callback = function()
                if viewer and type(viewer.onClose) == "function" then
                    viewer:onClose()
                else
                    self:closeActivePopup(false)
                end
            end,
        }
    end
    table.insert(buttons_table, {
        {
            text = _("Ask…"),
            enabled = can_followup,
            callback = function()
                self:openFollowupInput(session)
            end,
        },
        {
            id = "clarify_save",
            text = is_already_saved and _("Saved") or _("Save"),
            enabled = can_save,
            callback = function()
                self:saveSessionToNote(session, viewer)
            end,
        },
        {
            text = lang_label,
            callback = function()
                self:openLanguagePicker(session)
            end,
        },
        slot4_btn,
    })

    local screen = Device.screen
    local width = math.floor(screen:getWidth() * 0.88)
    local height = math.floor(screen:getHeight() * 0.62)

    local full_text = self:formatSessionText(session)
    local viewer_lang = Gemini.resolveViewerLangCode(
        session.output_language,
        session.book_context and session.book_context.language
    )
    local title_prefix = is_phrasing and _("Phrasing: ") or _("Clarify: ")
    viewer = TextViewer:new{
        title = title_prefix .. truncatePreview(session.highlight_text, 32),
        text = full_text,
        lang = viewer_lang,
        width = width,
        height = height,
        text_type = "lookup",
        show_menu = false,
        add_default_buttons = false,
        buttons_table = buttons_table,
        close_callback = function()
            if self._active_popup == viewer then
                self._active_popup = nil
            end
            if not self._replacing_popup then
                self:finishWifiSessionIfIdle()
            end
        end,
    }
    self._active_popup = viewer
    UIManager:show(viewer)
    -- After a follow-up, jump straight to the new question rather than the very bottom.
    -- KOReader v2026.03 exposes scroll_text_w; newer master builds renamed it to scroll_widget.
    local scroll_w = viewer.scroll_widget or viewer.scroll_text_w
    if session.turns > 0 and #session.entries > 1 and #full_text > 0 and scroll_w then
        if type(scroll_w.scrollToRatio) == "function" then
            local earlier = self:formatSessionText(session, #session.entries - 1)
            local ratio = math.max(0, math.min(1, #earlier / #full_text))
            scroll_w:scrollToRatio(ratio)
        elseif type(scroll_w.scrollToBottom) == "function" then
            scroll_w:scrollToBottom()
        end
    end
end

function Clarify:openFollowupInput(session)
    if session.turns >= Gemini.MAX_FOLLOWUP_TURNS then
        UIManager:show(InfoMessage:new{
            text = _("Follow-up limit reached (5 turns). Close and highlight again to start a new thread."),
            timeout = 3,
        })
        return
    end

    local input_dialog
    input_dialog = InputDialog:new{
        title = _("Follow-up question"),
        input = "",
        input_hint = _("Ask about this passage…"),
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(input_dialog)
                    end,
                },
                {
                    text = _("Ask"),
                    is_enter_default = true,
                    callback = function()
                        local question = input_dialog:getInputText()
                        if not question or question:match("^%s*$") then
                            return
                        end
                        UIManager:close(input_dialog)
                        self:submitFollowup(session, question)
                    end,
                },
            },
        },
    }
    UIManager:show(input_dialog)
    input_dialog:onShowKeyboard()
end

function Clarify:submitFollowup(session, question, ui_opts)
    if session.turns >= Gemini.MAX_FOLLOWUP_TURNS then
        UIManager:show(InfoMessage:new{
            text = _("Follow-up limit reached (5 turns). Close and highlight again to start a new thread."),
            timeout = 3,
        })
        return
    end

    local cleaned_q = sanitizeUtf8((question or ""):gsub("^%s+", ""):gsub("%s+$", ""))
    if cleaned_q == "" then
        return
    end

    local config = self:loadConfig()
    if config.syntax_error then
        UIManager:show(InfoMessage:new{
            text = _("Syntax error in koreader/settings/clarify.lua.\n\n")
                .. _("Check your quotes and commas in that file.\nDetails: ") .. config.syntax_error,
        })
        return
    end
    if not Gemini.isApiKeyConfigured(config.api_key) then
        self:showMissingKeyDialog(function()
            self:submitFollowup(session, question, ui_opts)
        end)
        return
    end

    -- Build next turn contents without mutating session until the request succeeds.
    local next_contents = {}
    for _i, turn in ipairs(session.contents) do
        table.insert(next_contents, turn)
    end
    table.insert(next_contents, {
        role = "user",
        parts = { { text = cleaned_q } },
    })

    local fallback_chip = (session.mode == Gemini.MODE_PHRASING) and "Examples" or "Simpler"
    local req_opts = {
        api_key = config.api_key,
        model = config.model,
        fallback_model = config.fallback_model,
        disable_thinking = config.disable_thinking,
        max_output_tokens = (session.mode == Gemini.MODE_PHRASING) and Gemini.PHRASING_MAX_OUTPUT_TOKENS or Gemini.MAX_OUTPUT_TOKENS,
        fallback_chip = fallback_chip,
        system_prompt = session.system_prompt,
        contents = next_contents,
    }

    local run_ui_opts = {
        flush_events_on_show = ui_opts and ui_opts.flush_events_on_show == true or false,
        loading_style = config.loading_style,
    }

    self:runOnlineWithProgress(
        req_opts,
        function(result)
            table.insert(session.contents, {
                role = "user",
                parts = { { text = cleaned_q } },
            })
            table.insert(session.contents, {
                role = "model",
                parts = { { text = result.raw_model_text or result.answer } },
            })
            table.insert(session.entries, {
                question = cleaned_q,
                answer = result.answer,
            })
            session.turns = session.turns + 1
            session.followups = result.followups or { fallback_chip }

            self:showPopup(session)
        end,
        function()
            -- Retry this follow-up question from scratch starting with primary model.
            self:submitFollowup(session, cleaned_q, { flush_events_on_show = true })
        end,
        run_ui_opts
    )
end

--- Live API status test initiated from Tools -> Clarify -> API status (keeps menu open & updates status row).
function Clarify:runApiStatusTest(touchmenu_instance, ui_opts)
    local config = self:loadConfig()
    if config.syntax_error then
        UIManager:show(InfoMessage:new{
            text = _("Syntax error in koreader/settings/clarify.lua.\n\n")
                .. _("Check your quotes and commas in that file.\nDetails: ") .. config.syntax_error,
        })
        return
    end
    if not Gemini.isApiKeyConfigured(config.api_key) then
        self:showApiKeySetupDialog(function()
            self:safeUpdateTouchMenu(touchmenu_instance)
            self:finishWifiSessionIfIdle()
        end)
        return
    end

    local req_opts = {
        api_key = config.api_key,
        model = config.model,
        fallback_model = config.fallback_model,
        output_language = config.output_language,
        disable_thinking = config.disable_thinking,
        connecting_status = _("Testing API…"),
        asking_status = _("Testing API…"),
    }

    self:runOnlineWithProgress(
        req_opts,
        function(result)
            local elapsed = type(result.elapsed_sec) == "number" and result.elapsed_sec or nil
            self._api_test_status = {
                ok = true,
                elapsed = elapsed,
                model = result.model_used or config.model,
            }
            self:safeUpdateTouchMenu(touchmenu_instance)
            local meta = string.format("Model: %s", tostring(result.model_used or config.model))
            if elapsed then
                meta = meta .. string.format(" · %.1fs", elapsed)
            end
            UIManager:show(InfoMessage:new{
                text = (result.answer or _("Gemini API is working normally. You can close this window."))
                    .. "\n\n" .. meta,
            })
        end,
        function()
            self:runApiStatusTest(touchmenu_instance, { flush_events_on_show = true })
        end,
        {
            flush_events_on_show = ui_opts and ui_opts.flush_events_on_show == true or false,
            force_card = true,
            is_api_test = true,
            on_error = function(err_res)
                self._api_test_status = {
                    ok = false,
                    label = formatApiErrorTag(err_res),
                }
                self:safeUpdateTouchMenu(touchmenu_instance)
            end,
            on_set_key_saved = function()
                self:safeUpdateTouchMenu(touchmenu_instance)
                self:finishWifiSessionIfIdle()
            end,
        }
    )
end

--- Milestone 0 hardware test: verifies subprocess LuaSec verify="peer" + tap-to-cancel on PW3.
function Clarify:runMilestone0Test()
    local config = self:loadConfig()

    NetworkMgr:runWhenConnected(function()
        Trapper:wrap(function()
            local lines = { "Clarify Milestone 0 Hardware Test", "---------------------------------" }

            -- Check 1: Subprocess HTTPS + LuaSec verify="peer" against generativelanguage.googleapis.com
            local tls_completed, probe = Trapper:dismissableRunInSubprocess(
                function()
                    return Gemini.probeTls(config)
                end,
                _("Milestone 0 (1/2): Testing TLS verify=peer to Gemini… (tap to cancel)")
            )

            if not tls_completed then
                table.insert(lines, "1. TLS & Subprocess Check: CANCELLED by user tap (subprocess cancel works!)")
            elseif type(probe) == "table" then
                table.insert(lines, "1. TLS & Subprocess Check: " .. tostring(probe.message))
                table.insert(lines, "   CA bundle: " .. tostring(probe.cafile or "<not found>"))
                table.insert(lines, "   HTTP status: " .. tostring(probe.http_status or "n/a")
                    .. " | Elapsed: " .. tostring(probe.elapsed_sec or "?") .. "s")
            else
                table.insert(lines, "1. TLS & Subprocess Check: FAIL (unexpected subprocess return)")
            end

            -- Check 2: Explicit tap-to-cancel responsiveness test (10s sleep in subprocess)
            local cancel_start = os.time()
            local sleep_completed = Trapper:dismissableRunInSubprocess(
                function()
                    local ok_sock, sock = pcall(require, "socket")
                    if ok_sock and sock and sock.sleep then
                        sock.sleep(MILESTONE0_CANCEL_SLEEP_SEC)
                    else
                        local ok_ffi, ffiutil = pcall(require, "ffi/util")
                        if ok_ffi and ffiutil and ffiutil.sleep then
                            ffiutil.sleep(MILESTONE0_CANCEL_SLEEP_SEC)
                        end
                    end
                    return "finished"
                end,
                _("Milestone 0 (2/2): Tap screen NOW to test cancel (10s)…")
            )
            local cancel_elapsed = os.time() - cancel_start

            if not sleep_completed then
                table.insert(lines, string.format("2. Tap-to-Cancel Check: PASS (cancelled cleanly in %ds)", cancel_elapsed))
            else
                table.insert(lines, string.format("2. Tap-to-Cancel Check: Not tapped (completed full %ds wait). Re-run and tap during step 2 to verify cancel.", cancel_elapsed))
            end

            NetworkMgr:afterWifiAction()

            local screen = Device.screen
            UIManager:show(TextViewer:new{
                title = _("Milestone 0 Results"),
                text = table.concat(lines, "\n\n"),
                width = math.floor(screen:getWidth() * 0.88),
                height = math.floor(screen:getHeight() * 0.62),
                text_type = "lookup",
                show_menu = false,
            })
        end)
    end)
end

return Clarify
