--[[--
Stubbed KOReader runtime modules and pure-Lua JSON codec for running automated tests under LuaJIT.
--]]

local M = {}

--------------------------------------------------------------------------------
-- Minimal RFC 8259 JSON encoder / decoder (for rapidjson stub)
--------------------------------------------------------------------------------
local json = {}

local escape_map = {
    ['"'] = '\\"',
    ['\\'] = '\\\\',
    ['\b'] = '\\b',
    ['\f'] = '\\f',
    ['\n'] = '\\n',
    ['\r'] = '\\r',
    ['\t'] = '\\t',
}

local function encode_string(s)
    return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
        return escape_map[c] or string.format("\\u%04x", c:byte())
    end) .. '"'
end

local function is_array(t)
    local max_i = 0
    local count = 0
    for k, _ in pairs(t) do
        if type(k) ~= "number" or k <= 0 or math.floor(k) ~= k then
            return false
        end
        if k > max_i then max_i = k end
        count = count + 1
    end
    return max_i == count
end

function json.encode(val)
    local tv = type(val)
    if tv == "nil" then
        return "null"
    elseif tv == "boolean" then
        return val and "true" or "false"
    elseif tv == "number" then
        return tostring(val)
    elseif tv == "string" then
        return encode_string(val)
    elseif tv == "table" then
        if is_array(val) then
            local parts = {}
            for i = 1, #val do
                parts[i] = json.encode(val[i])
            end
            return "[" .. table.concat(parts, ",") .. "]"
        else
            local parts = {}
            for k, v in pairs(val) do
                table.insert(parts, encode_string(tostring(k)) .. ":" .. json.encode(v))
            end
            return "{" .. table.concat(parts, ",") .. "}"
        end
    end
    error("Unsupported JSON type: " .. tv)
end

local function skip_ws(s, i)
    return s:match("^%s*()", i)
end

local parse_value

local function parse_string(s, i)
    i = i + 1 -- skip opening quote
    local out = {}
    local len = #s
    while i <= len do
        local c = s:sub(i, i)
        if c == '"' then
            return table.concat(out), i + 1
        elseif c == "\\" then
            i = i + 1
            local esc = s:sub(i, i)
            if esc == '"' or esc == "\\" or esc == "/" then
                table.insert(out, esc)
            elseif esc == "b" then
                table.insert(out, "\b")
            elseif esc == "f" then
                table.insert(out, "\f")
            elseif esc == "n" then
                table.insert(out, "\n")
            elseif esc == "r" then
                table.insert(out, "\r")
            elseif esc == "t" then
                table.insert(out, "\t")
            elseif esc == "u" then
                local hex = s:sub(i + 1, i + 4)
                local cp = tonumber(hex, 16)
                if not cp then error("Invalid \\u escape") end
                if cp < 0x80 then
                    table.insert(out, string.char(cp))
                elseif cp < 0x800 then
                    table.insert(out, string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64)))
                else
                    table.insert(out, string.char(
                        0xE0 + math.floor(cp / 4096),
                        0x80 + (math.floor(cp / 64) % 64),
                        0x80 + (cp % 64)
                    ))
                end
                i = i + 4
            else
                error("Invalid escape sequence: \\" .. esc)
            end
            i = i + 1
        else
            table.insert(out, c)
            i = i + 1
        end
    end
    error("Unterminated JSON string")
end

local function parse_number(s, i)
    local num_str, next_i = s:match("^(%-?%d+%.?%d*[eE]?[%+%-]?%d*)()", i)
    local n = tonumber(num_str)
    if not n then error("Invalid JSON number at " .. i) end
    return n, next_i
end

local function parse_array(s, i)
    i = skip_ws(s, i + 1)
    local arr = {}
    if s:sub(i, i) == "]" then
        return arr, i + 1
    end
    while true do
        local val
        val, i = parse_value(s, i)
        table.insert(arr, val)
        i = skip_ws(s, i)
        local c = s:sub(i, i)
        if c == "]" then
            return arr, i + 1
        elseif c == "," then
            i = skip_ws(s, i + 1)
        else
            error("Expected ',' or ']' in JSON array at " .. i)
        end
    end
end

local function parse_object(s, i)
    i = skip_ws(s, i + 1)
    local obj = {}
    if s:sub(i, i) == "}" then
        return obj, i + 1
    end
    while true do
        if s:sub(i, i) ~= '"' then
            error("Expected string key in JSON object at " .. i)
        end
        local key
        key, i = parse_string(s, i)
        i = skip_ws(s, i)
        if s:sub(i, i) ~= ":" then
            error("Expected ':' in JSON object at " .. i)
        end
        i = skip_ws(s, i + 1)
        local val
        val, i = parse_value(s, i)
        obj[key] = val
        i = skip_ws(s, i)
        local c = s:sub(i, i)
        if c == "}" then
            return obj, i + 1
        elseif c == "," then
            i = skip_ws(s, i + 1)
        else
            error("Expected ',' or '}' in JSON object at " .. i)
        end
    end
end

parse_value = function(s, i)
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == '"' then
        return parse_string(s, i)
    elseif c == "{" then
        return parse_object(s, i)
    elseif c == "[" then
        return parse_array(s, i)
    elseif s:sub(i, i + 3) == "true" then
        return true, i + 4
    elseif s:sub(i, i + 4) == "false" then
        return false, i + 5
    elseif s:sub(i, i + 3) == "null" then
        return nil, i + 4
    elseif c:match("[%-%d]") then
        return parse_number(s, i)
    end
    error("Unexpected token in JSON at " .. i .. ": " .. s:sub(i, i + 10))
end

function json.decode(s)
    if type(s) ~= "string" then
        error("Expected JSON string")
    end
    local val, next_i = parse_value(s, 1)
    next_i = skip_ws(s, next_i)
    if next_i <= #s then
        error("Trailing characters in JSON at " .. next_i)
    end
    return val
end

M.json = json

--------------------------------------------------------------------------------
-- Install fresh stubbed KOReader modules for each test
--------------------------------------------------------------------------------
function M.install(opts)
    opts = opts or {}

    local state = {
        files = {},             -- virtual filesystem: path -> content/table
        logs = {},              -- captured log lines
        shown_widgets = {},     -- widgets passed to UIManager:show
        closed_widgets = {},    -- widgets passed to UIManager:close
        dirty_calls = {},       -- recorded UIManager:setDirty calls + resolved refresh regions
        inhibit_input_calls = 0,
        http_requests = {},     -- captured https.request calls
        http_handler = opts.http_handler,
        wifi_run_online_calls = 0,
        wifi_after_action_calls = 0,
        subprocess_calls = {},
        subprocess_cancel_on_call = opts.subprocess_cancel_on_call, -- optional index or function
        timeout_calls = {},
        reset_timeout_calls = 0,
        now = opts.start_time or 1000,
        sleep_calls = {},
        ca_file = opts.ca_file ~= nil and opts.ca_file or "data/ca-bundle.crt",
        settings_dir = opts.settings_dir or "/virtual/koreader/settings",
        data_dir = opts.data_dir or "/virtual/koreader",
    }

    -- Clear previously loaded plugin modules so each test gets clean state.
    package.loaded["gemini"] = nil
    package.loaded["main"] = nil
    package.loaded["_meta"] = nil
    package.loaded["keysetup"] = nil
    package.loaded["clarify_keysetup"] = nil

    package.loaded["gettext"] = function(s) return s end
    package.loaded["rapidjson"] = json

    package.loaded["logger"] = {
        dbg = function(...)
            table.insert(state.logs, { level = "dbg", text = table.concat({ ... }, " ") })
        end,
        info = function(...)
            table.insert(state.logs, { level = "info", text = table.concat({ ... }, " ") })
        end,
        warn = function(...)
            table.insert(state.logs, { level = "warn", text = table.concat({ ... }, " ") })
        end,
        err = function(...)
            table.insert(state.logs, { level = "err", text = table.concat({ ... }, " ") })
        end,
    }

    package.loaded["util"] = {
        cleanupSelectedText = function(text)
            if type(text) ~= "string" then return "" end
            return (text:gsub("^%s+", ""):gsub("%s+$", ""))
        end,
        fixUtf8 = function(text)
            return text
        end,
    }

    package.loaded["datastorage"] = {
        getDataDir = function() return state.data_dir end,
        getSettingsDir = function() return state.settings_dir end,
    }

    package.loaded["libs/libkoreader-lfs"] = {
        attributes = function(path, attr)
            if state.files[path] ~= nil then
                if attr == "mode" then return "file" end
                return { mode = "file" }
            end
            if path == state.ca_file then
                if attr == "mode" then return "file" end
                return { mode = "file" }
            end
            return nil
        end,
    }

    -- LuaSettings backed by state.files[path]
    local LuaSettings = {}
    LuaSettings.__index = LuaSettings
    function LuaSettings:open(path)
        local data = {}
        if type(state.files[path]) == "table" then
            for k, v in pairs(state.files[path]) do
                data[k] = v
            end
        end
        return setmetatable({ file = path, data = data }, LuaSettings)
    end
    function LuaSettings:readSetting(key, default)
        if self.data[key] == nil then
            return default
        end
        return self.data[key]
    end
    function LuaSettings:saveSetting(key, val)
        self.data[key] = val
        return self
    end
    function LuaSettings:nilOrTrue(key)
        return self.data[key] == nil or self.data[key] == true
    end
    function LuaSettings:flush()
        local copy = {}
        for k, v in pairs(self.data) do
            copy[k] = v
        end
        state.files[self.file] = copy
        return self
    end
    package.loaded["luasettings"] = LuaSettings

    package.loaded["device"] = {
        isTouchDevice = function() return true end,
        isKindle = function() return opts.is_kindle == true end,
        input = {
            inhibitInputUntil = function()
                state.inhibit_input_calls = state.inhibit_input_calls + 1
            end,
        },
        screen = {
            getWidth = function() return 1072 end,
            getHeight = function() return 1448 end,
            getSize = function() return { w = 1072, h = 1448 } end,
            scaleBySize = function(_, px) return math.floor((px or 0) * 300 / 160 + 0.5) end,
        },
    }

    package.loaded["ffi/blitbuffer"] = {
        COLOR_BLACK = 0,
        COLOR_WHITE = 15,
    }

    package.loaded["ui/size"] = {
        padding = { default = 5, large = 10 },
        margin = { small = 2, default = 5 },
        border = { thin = 1, window = 2 },
        radius = { default = 4, window = 8 },
        span = { horizontal_default = 5, vertical_default = 5 },
    }

    package.loaded["ui/font"] = {
        getFace = function(_, name, size)
            return { name = name, size = size or 18 }
        end,
    }

    -- Virtual non-fork ffi/util stub (falls back cleanly to Trapper in-process test mode,
    -- while keeping sleep/terminate/reap hooks observable).
    package.loaded["ffi/util"] = {
        sleep = function(sec)
            table.insert(state.sleep_calls, sec)
            state.now = state.now + sec
        end,
        runInSubProcess = nil,
    }

    package.loaded["ltn12"] = {
        source = {
            string = function(str)
                local sent = false
                return function()
                    if sent then return nil end
                    sent = true
                    return str
                end
            end,
        },
        sink = {
            table = function(t)
                t = t or {}
                return function(chunk)
                    if chunk then table.insert(t, chunk) end
                    return 1
                end, t
            end,
        },
    }

    package.loaded["socket"] = {
        sleep = function(sec)
            table.insert(state.sleep_calls, sec)
            state.now = state.now + sec
        end,
        gettime = function()
            return state.now
        end,
    }

    package.loaded["socketutil"] = {
        TIMEOUT_CODE = "timeout",
        SSL_WANTREAD_CODE = "wantread",
        SSL_WANTWRITE_CODE = "wantwrite",
        SINK_TIMEOUT_CODE = "sink timeout",
        set_timeout = function(self, block_t, total_t)
            table.insert(state.timeout_calls, { block = block_t, total = total_t })
            return block_t, total_t
        end,
        reset_timeout = function(self)
            state.reset_timeout_calls = state.reset_timeout_calls + 1
        end,
    }

    package.loaded["ssl"] = {
        get_system_ca = function()
            return state.ca_file
        end,
    }

    package.loaded["ssl.https"] = {
        request = function(req)
            -- Read full body from req.source
            local body_chunks = {}
            if req.source then
                while true do
                    local c = req.source()
                    if not c then break end
                    table.insert(body_chunks, c)
                end
            end
            local body_str = table.concat(body_chunks)
            local recorded = {
                url = req.url,
                method = req.method,
                headers = req.headers,
                body = body_str,
                redirect = req.redirect,
                verify = req.verify,
                cafile = req.cafile,
                protocol = req.protocol,
                options = req.options,
            }
            table.insert(state.http_requests, recorded)

            if not state.http_handler then
                return nil, "no http_handler configured"
            end

            local resp = state.http_handler(recorded, #state.http_requests, state)
            if resp.transport_error then
                return nil, resp.transport_error
            end

            -- Deliver response chunks through req.sink to exercise bounded sink & deadline!
            local chunks = resp.chunks or { resp.body or "" }
            if req.sink then
                for _, chunk in ipairs(chunks) do
                    local ok_s, s_err = req.sink(chunk)
                    if not ok_s then
                        return nil, s_err
                    end
                end
                local ok_end, end_err = req.sink(nil)
                if not ok_end then
                    return nil, end_err
                end
            end
            return 1, resp.code or 200, resp.headers or {}, resp.status or "HTTP/1.1 200 OK"
        end,
    }

    package.loaded["ui/network/manager"] = {
        runWhenConnected = function(self, cb)
            state.wifi_run_online_calls = state.wifi_run_online_calls + 1
            if cb then cb() end
        end,
        runWhenOnline = function(self, cb)
            state.wifi_run_online_calls = state.wifi_run_online_calls + 1
            if cb then cb() end
        end,
        afterWifiAction = function(self, cb)
            state.wifi_after_action_calls = state.wifi_after_action_calls + 1
            if cb then cb() end
        end,
    }

    package.loaded["ui/trapper"] = {
        wrap = function(self, fn)
            fn()
            return true
        end,
        dismissableRunInSubprocess = function(self, task_fn, trap_text)
            local idx = #state.subprocess_calls + 1
            table.insert(state.subprocess_calls, { index = idx, trap_text = trap_text })
            local should_cancel = false
            if type(state.subprocess_cancel_on_call) == "number" then
                should_cancel = (state.subprocess_cancel_on_call == idx)
            elseif type(state.subprocess_cancel_on_call) == "function" then
                should_cancel = state.subprocess_cancel_on_call(idx, trap_text)
            end
            if should_cancel then
                return false
            end
            return true, task_fn()
        end,
    }

    package.loaded["ui/uimanager"] = {
        show = function(self, widget)
            table.insert(state.shown_widgets, widget)
            if widget and type(widget.onShow) == "function" then
                widget:onShow()
            end
        end,
        close = function(self, widget)
            table.insert(state.closed_widgets, widget)
            if widget and type(widget.onCloseWidget) == "function" then
                widget:onCloseWidget()
            end
        end,
        isWidgetShown = function(self, widget)
            if not widget or widget._closed then
                return false
            end
            local is_shown = false
            for _, w in ipairs(state.shown_widgets) do
                if w == widget then is_shown = true end
            end
            if not is_shown then return false end
            for _, w in ipairs(state.closed_widgets) do
                if w == widget then return false end
            end
            return true
        end,
        setDirty = function(self, widget, refreshtype, refreshregion)
            table.insert(state.dirty_calls, {
                widget = widget,
                refreshtype = refreshtype,
                refreshregion = refreshregion,
            })
        end,
        flushDirty = function(self)
            -- Mirror real KOReader UIManager:_repaint: paint dirty widgets first, then evaluate refresh lambdas.
            state.painted_rects = state.painted_rects or {}
            local mock_bb = {
                paintRect = function(_, x, y, w, h, color)
                    table.insert(state.painted_rects, { x = x, y = y, w = w, h = h, color = color })
                end,
            }
            local results = {}
            for _, entry in ipairs(state.dirty_calls) do
                if type(entry.widget) == "table" and type(entry.widget.paintTo) == "function" then
                    entry.widget:paintTo(mock_bb, 0, 0)
                elseif entry.widget == "all" then
                    for _, w in ipairs(state.shown_widgets) do
                        if type(w) == "table" and not w._closed and type(w.paintTo) == "function" then
                            w:paintTo(mock_bb, 0, 0)
                        end
                    end
                end
                local mode, region = entry.refreshtype, entry.refreshregion
                if type(mode) == "function" then
                    mode, region = mode()
                end
                table.insert(results, {
                    widget = entry.widget,
                    mode = mode,
                    region = region,
                })
            end
            state.dirty_calls = {}
            return results
        end,
        scheduleIn = function(_, _, fn)
            table.insert(state.scheduled or {}, fn)
        end,
        unschedule = function() end,
    }

    local function makeWidgetClass(kind)
        local cls = { _kind = kind }
        cls.__index = cls
        function cls:extend(o)
            o = o or {}
            setmetatable(o, self)
            self.__index = self
            o.__index = o
            return o
        end
        function cls:new(o)
            o = o or {}
            o._kind = kind
            setmetatable(o, self)
            if type(o.init) == "function" and kind == "InputContainer" then
                o:init()
            end
            return o
        end
        return cls
    end

    local Geom = makeWidgetClass("Geom")
    function Geom:new(o)
        o = o or {}
        o.x = o.x or 0
        o.y = o.y or 0
        o.w = o.w or 0
        o.h = o.h or 0
        o._kind = "Geom"
        setmetatable(o, self)
        return o
    end
    function Geom:copy()
        return Geom:new{ x = self.x, y = self.y, w = self.w, h = self.h }
    end
    function Geom:area()
        return (self.w or 0) * (self.h or 0)
    end
    function Geom:combine(other)
        local x1 = math.min(self.x, other.x)
        local y1 = math.min(self.y, other.y)
        local x2 = math.max(self.x + self.w, other.x + other.w)
        local y2 = math.max(self.y + self.h, other.y + other.h)
        return Geom:new{ x = x1, y = y1, w = x2 - x1, h = y2 - y1 }
    end
    function Geom:notIntersectWith(rect_b)
        if not rect_b or rect_b:area() == 0 then return true end
        if (self.x >= (rect_b.x + rect_b.w))
            or (self.y >= (rect_b.y + rect_b.h))
            or (rect_b.x >= (self.x + self.w))
            or (rect_b.y >= (self.y + self.h))
        then
            return true
        end
        return false
    end

    local WidgetContainer = makeWidgetClass("WidgetContainer")
    function WidgetContainer:getSize()
        if self.dimen then return self.dimen end
        if self[1] and self[1].getSize then return self[1]:getSize() end
        return Geom:new{ x = 0, y = 0, w = 0, h = 0 }
    end
    function WidgetContainer:paintTo(bb, x, y)
        if self[1] == nil then return end
        self[1]:paintTo(bb, x, y)
    end
    function WidgetContainer:free()
        for _, child in ipairs(self) do
            if type(child) == "table" and type(child.free) == "function" then
                child:free()
            end
        end
    end

    local InputContainer = WidgetContainer:extend{ _kind = "InputContainer" }
    function InputContainer:new(o)
        o = o or {}
        o._kind = "InputContainer"
        setmetatable(o, self)
        -- Mirror InputContainer:_init()
        if not o.key_events then o.key_events = {} end
        if not o.ges_events then o.ges_events = {} end
        if type(o.init) == "function" then
            o:init()
        end
        return o
    end

    -- Mirror real KOReader CenterContainer:paintTo: requires BOTH self[1] AND self.dimen!
    local CenterContainer = WidgetContainer:extend{ _kind = "CenterContainer" }
    function CenterContainer:paintTo(bb, x, y)
        local content_size = self[1]:getSize()
        local x_pos = x + math.floor((self.dimen.w - content_size.w) / 2)
        local y_pos = y + math.floor((self.dimen.h - content_size.h) / 2)
        self[1]:paintTo(bb, x_pos, y_pos)
    end

    local FrameContainer = WidgetContainer:extend{ _kind = "FrameContainer" }
    function FrameContainer:getSize()
        local cs = self[1]:getSize()
        local pad = self.padding or 0
        local pad_l = self.padding_left or pad
        local pad_r = self.padding_right or pad
        local pad_t = self.padding_top or pad
        local pad_b = self.padding_bottom or pad
        local border = self.bordersize or 0
        local margin = self.margin or 0
        return Geom:new{
            w = (cs.w or 0) + (margin + border) * 2 + pad_l + pad_r,
            h = (cs.h or 0) + (margin + border) * 2 + pad_t + pad_b,
        }
    end
    function FrameContainer:paintTo(bb, x, y)
        local sz = self:getSize()
        if not self.dimen then
            self.dimen = Geom:new{ x = x, y = y, w = sz.w, h = sz.h }
        else
            self.dimen.x = x
            self.dimen.y = y
        end
        if self[1] then self[1]:paintTo(bb, x, y) end
    end

    local HorizontalGroup = WidgetContainer:extend{ _kind = "HorizontalGroup" }
    function HorizontalGroup:getSize()
        local w, h = 0, 0
        for _, child in ipairs(self) do
            local sz = child:getSize()
            w = w + (sz.w or 0)
            if (sz.h or 0) > h then h = sz.h end
        end
        return Geom:new{ w = w, h = h }
    end
    function HorizontalGroup:paintTo(bb, x, y)
        self:getSize()
        for _, child in ipairs(self) do
            child:paintTo(bb, x, y)
        end
    end

    local VerticalGroup = WidgetContainer:extend{ _kind = "VerticalGroup" }
    function VerticalGroup:getSize()
        local w, h = 0, 0
        for _, child in ipairs(self) do
            local sz = child:getSize()
            if (sz.w or 0) > w then w = sz.w end
            h = h + (sz.h or 0)
        end
        return Geom:new{ w = w, h = h }
    end
    function VerticalGroup:paintTo(bb, x, y)
        self:getSize()
        for _, child in ipairs(self) do
            child:paintTo(bb, x, y)
        end
    end

    local HorizontalSpan = makeWidgetClass("HorizontalSpan")
    function HorizontalSpan:getSize() return Geom:new{ w = self.width or 0, h = 0 } end
    function HorizontalSpan:paintTo() end

    local VerticalSpan = makeWidgetClass("VerticalSpan")
    function VerticalSpan:getSize() return Geom:new{ w = 0, h = self.width or 0 } end
    function VerticalSpan:paintTo() end

    local TextBoxWidget = makeWidgetClass("TextBoxWidget")
    function TextBoxWidget:getSize()
        -- Approximate wrapped height so multi-line status updates actually grow/shrink card height in tests!
        local w = self.width or 100
        local text_len = type(self.text) == "string" and #self.text or 0
        local lines = math.max(1, math.ceil(text_len / 24))
        return Geom:new{ w = w, h = lines * 24 }
    end
    function TextBoxWidget:paintTo() end

    local ButtonTable = makeWidgetClass("ButtonTable")
    function ButtonTable:getSize() return Geom:new{ w = self.width or 100, h = 44 } end
    function ButtonTable:paintTo() end

    local QRWidget = makeWidgetClass("QRWidget")
    function QRWidget:getSize() return Geom:new{ w = self.width or 200, h = self.height or 200 } end
    function QRWidget:paintTo() end
    function QRWidget:free() self._freed = true end

    local Event = makeWidgetClass("Event")
    function Event:new(name, ...)
        return { name = name, args = { ... } }
    end

    package.loaded["ui/event"] = Event
    package.loaded["ui/widget/container/widgetcontainer"] = WidgetContainer
    package.loaded["ui/widget/container/inputcontainer"] = InputContainer
    package.loaded["ui/widget/container/centercontainer"] = CenterContainer
    package.loaded["ui/widget/container/framecontainer"] = FrameContainer
    package.loaded["ui/widget/horizontalgroup"] = HorizontalGroup
    package.loaded["ui/widget/horizontalspan"] = HorizontalSpan
    package.loaded["ui/widget/verticalgroup"] = VerticalGroup
    package.loaded["ui/widget/verticalspan"] = VerticalSpan
    package.loaded["ui/widget/textboxwidget"] = TextBoxWidget
    package.loaded["ui/widget/buttontable"] = ButtonTable
    package.loaded["ui/widget/buttondialog"] = makeWidgetClass("ButtonDialog")
    package.loaded["ui/widget/qrwidget"] = QRWidget
    package.loaded["ui/geometry"] = Geom
    package.loaded["ui/gesturerange"] = makeWidgetClass("GestureRange")
    package.loaded["ui/widget/infomessage"] = makeWidgetClass("InfoMessage")
    local TextViewer = makeWidgetClass("TextViewer")
    local orig_tv_new = TextViewer.new
    function TextViewer:new(o)
        local inst = orig_tv_new(self, o)
        local by_id = {}
        for _, row in ipairs(inst.buttons_table or {}) do
            for _, entry in ipairs(row) do
                if entry.id then
                    local btn_obj = {
                        id = entry.id,
                        text = entry.text,
                        width = 180,
                        dimen = Geom:new{ x = 0, y = 0, w = 180, h = 44 },
                        setText = function(b, new_txt)
                            b.text = new_txt
                            entry.text = new_txt
                        end,
                        refresh = function(b)
                            b._refreshed = (b._refreshed or 0) + 1
                        end,
                    }
                    by_id[entry.id] = btn_obj
                end
            end
        end
        inst.button_table = {
            button_by_id = by_id,
            getButtonById = function(_, id) return by_id[id] end,
        }
        return inst
    end
    function TextViewer:onClose()
        package.loaded["ui/uimanager"]:close(self)
        if self.close_callback then
            self.close_callback()
        end
        return true
    end
    package.loaded["ui/widget/textviewer"] = TextViewer

    local InputDialog = makeWidgetClass("InputDialog")
    function InputDialog:onShowKeyboard()
        self._keyboard_shown = true
    end
    function InputDialog:getInputText()
        return self._mock_input or self.input or ""
    end
    package.loaded["ui/widget/inputdialog"] = InputDialog

    return state
end

return M
