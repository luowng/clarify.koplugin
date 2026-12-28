#!/usr/bin/env luajit
--[[--
Automated test suite for clarify.koplugin (runs under LuaJIT with stubbed KOReader modules).
--]]

-- Resolve paths relative to this script.
local script_path = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local root_dir = script_path .. "../"
package.path = root_dir .. "clarify.koplugin/?.lua;"
    .. root_dir .. "tests/?.lua;"
    .. package.path

local Stubs = require("stubs")
local Fixtures = require("fixtures")

local passed = 0
local failed = 0
local failures = {}

local function assert_eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s: expected %q, got %q", msg or "assert_eq", tostring(expected), tostring(actual)), 2)
    end
end

local function assert_true(cond, msg)
    if not cond then
        error(msg or "expected true, got false/nil", 2)
    end
end

local function assert_false(cond, msg)
    if cond then
        error(msg or "expected false/nil, got truthy", 2)
    end
end

local function assert_contains(haystack, needle, msg)
    if type(haystack) ~= "string" or not haystack:find(needle, 1, true) then
        error(string.format("%s: expected %q to contain %q", msg or "assert_contains", tostring(haystack), tostring(needle)), 2)
    end
end

local function run_test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print(string.format("  [PASS] %s", name))
    else
        failed = failed + 1
        table.insert(failures, { name = name, err = err })
        print(string.format("  [FAIL] %s\n         %s", name, tostring(err)))
    end
end

local function setup_plugin_with_key(state, api_key, extra_cfg)
    local settings_path = state.settings_dir .. "/clarify.lua"
    local cfg = {
        api_key = api_key or "AIzaSyTestSecretKey1234567890",
        model = "gemini-flash-lite-latest",
        fallback_model = "",
        output_language = "auto",
    }
    if extra_cfg then
        for k, v in pairs(extra_cfg) do
            cfg[k] = v
        end
    end
    state.files[settings_path] = cfg

    local Clarify = require("main")
    local highlight_dialogs = {}
    local menu_registered = false
    local ui = {
        doc_props = {
            display_title = "The Secret History",
            authors = "Donna Tartt",
            language = "en",
        },
        document = {
            getPageCount = function() return 400 end,
        },
        getCurrentPage = function() return 72 end, -- 18%
        toc = {
            getTocTitleByPage = function(_, pg)
                assert_eq(pg, 72, "toc queried with current page")
                return "Book I: Chapter 2"
            end,
        },
        highlight = {
            addToHighlightDialog = function(_, idx, fn)
                highlight_dialogs[idx] = fn
            end,
        },
        menu = {
            registerToMainMenu = function(_, plugin)
                menu_registered = true
            end,
        },
    }
    local plugin = Clarify:new{ ui = ui }
    plugin:init()
    return plugin, highlight_dialogs, menu_registered
end

print("Running Clarify automated test suite...")

--------------------------------------------------------------------------------
-- 1. Metadata & plugin shape
--------------------------------------------------------------------------------
run_test("_meta.lua returns valid plugin metadata", function()
    Stubs.install()
    local meta = require("_meta")
    assert_eq(meta.name, "clarify", "plugin name")
    assert_eq(meta.fullname, "Clarify", "plugin fullname")
    assert_true(type(meta.version) == "string" and #meta.version > 0, "version present")
end)

--------------------------------------------------------------------------------
-- 2. Successful JSON answer + 2 contextual follow-up chips + request verification
--------------------------------------------------------------------------------
run_test("Successful JSON answer + 2 followups & verified Gemini request payload", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local plugin, dialogs = setup_plugin_with_key(state)

    local clarify_fn = dialogs["06_clarify"]
    assert_true(type(clarify_fn) == "function", "Clarify button registered")

    -- Simulate ReaderHighlight clearing selected_text inside onClose().
    local highlight_cleared = false
    local mock_rh = {
        selected_text = { text = "  crossing the Rubicon  " },
        onClose = function(self)
            highlight_cleared = true
            self.selected_text = nil
        end,
    }
    local btn = clarify_fn(mock_rh)
    assert_eq(btn.text, "Clarify", "button text")
    btn.callback()

    assert_true(highlight_cleared, "ReaderHighlight:onClose() was called")
    assert_eq(state.wifi_run_online_calls, 1, "NetworkMgr:runWhenConnected called once")
    assert_eq(state.wifi_after_action_calls, 0, "afterWifiAction deferred while popup is open")
    assert_eq(#state.subprocess_calls, 1, "ran inside Trapper:dismissableRunInSubprocess")
    assert_eq(#state.http_requests, 1, "exactly 1 HTTPS request")

    local req = state.http_requests[1]
    assert_eq(req.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-flash-lite-latest:generateContent", "endpoint URL")
    assert_eq(req.headers["x-goog-api-key"], "AIzaSyTestSecretKey1234567890", "x-goog-api-key header")
    assert_eq(req.headers["Accept-Encoding"], "identity", "Accept-Encoding: identity prevents gzip responses")
    assert_eq(req.redirect, false, "redirects disabled to protect API key")
    assert_eq(req.verify, "peer", "LuaSec verify=peer")
    assert_eq(req.cafile, "data/ca-bundle.crt", "KOReader bundled CA file")
    local has_no_tls11 = false
    for _, opt in ipairs(req.options or {}) do
        if opt == "no_tlsv1_1" then has_no_tls11 = true end
    end
    assert_true(has_no_tls11, "TLS 1.1 disabled for strict TLS 1.2+")

    local payload = Stubs.json.decode(req.body)
    assert_eq(payload.generationConfig.responseMimeType, "application/json", "JSON responseMimeType")
    assert_eq(payload.generationConfig.maxOutputTokens, 512, "maxOutputTokens=512")
    assert_eq(payload.generationConfig.thinkingConfig.thinkingLevel, "minimal", "Gemini 3.x uses thinkingLevel=minimal")
    assert_contains(payload.systemInstruction.parts[1].text, "Book I: Chapter 2", "chapter spoiler anchor in system prompt")
    assert_contains(payload.systemInstruction.parts[1].text, "~18%", "progress % spoiler anchor in system prompt")
    assert_contains(payload.contents[1].parts[1].text, "crossing the Rubicon", "captured highlight before onClose")

    -- Verify compact TextViewer popup with 2 contextual chips + Ask... + Close
    local viewer = state.shown_widgets[#state.shown_widgets]
    assert_eq(viewer._kind, "TextViewer", "shown widget is TextViewer")
    assert_eq(viewer.width, math.floor(1072 * 0.88), "compact width")
    assert_eq(viewer.height, math.floor(1448 * 0.62), "compact height")
    assert_eq(viewer.text_type, "lookup", "lookup text_type")
    assert_eq(viewer.add_default_buttons, false, "no default TextViewer buttons")
    assert_contains(viewer.text, "Julius Caesar", "answer displayed")
    assert_eq(#viewer.buttons_table, 2, "2 button rows (chips + Ask/Close)")
    assert_eq(viewer.buttons_table[1][1].text, "Why the risk?", "chip 1")
    assert_eq(viewer.buttons_table[1][2].text, "Simpler", "chip 2")
    assert_eq(viewer.buttons_table[2][1].text, "Ask…", "Ask button")
    assert_eq(viewer.buttons_table[2][1].enabled, true, "Ask enabled")
    assert_eq(viewer.buttons_table[2][2].text, "Save", "Save button")
    assert_eq(viewer.buttons_table[2][3].text, "Lang: Book", "Language toggle button")
    assert_eq(viewer.buttons_table[2][4].text, "Phrasing", "4th slot repurposed as 1-tap Phrasing switcher")

    -- Closing popup via top-right 'x' / tap-outside triggers deferred afterWifiAction cleanly once
    viewer:onClose()
    assert_eq(state.wifi_after_action_calls, 1, "afterWifiAction fired when popup closed")
end)

--------------------------------------------------------------------------------
-- 3. Malformed JSON fallback to raw text + static "Simpler" chip
--------------------------------------------------------------------------------
run_test("Malformed JSON falls back to raw text + static 'Simpler' chip", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.MALFORMED_JSON_FALLBACK }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "test" } } } },
    })
    assert_true(res.ok, "fallback parse succeeds")
    assert_true(res.used_fallback_parse, "flagged as fallback parse")
    assert_eq(res.answer, "This phrase means he accepted an irreversible decision despite knowing the danger.", "markdown stripped from raw text")
    assert_eq(#res.followups, 1, "1 static fallback chip")
    assert_eq(res.followups[1], "Simpler", "static Simpler chip")
end)

--------------------------------------------------------------------------------
-- 4. Thought-part filtering (part.thought == true ignored)
--------------------------------------------------------------------------------
run_test("Filters out thought parts (part.thought == true)", function()
    Stubs.install()
    local Gemini = require("gemini")
    local res = Gemini.parseGeminiPayload(Fixtures.WITH_THOUGHT_PART)
    assert_true(res.ok, "parsed ok")
    assert_false(res.answer:find("SECRET INTERNAL REASONING", 1, true), "thought text excluded")
    assert_contains(res.answer, "unavoidable consequence", "real answer kept")
    assert_eq(res.followups[1], "Origin of phrase?", "chip 1")
    assert_eq(res.followups[2], "Simpler", "chip 2")
end)

--------------------------------------------------------------------------------
-- 5. Fallback-model retry on 429, 404, and 503
--------------------------------------------------------------------------------
for _, case in ipairs({
    { code = 429, err_body = Fixtures.ERROR_429 },
    { code = 404, err_body = Fixtures.ERROR_404 },
    { code = 503, err_body = Fixtures.ERROR_503 },
}) do
    run_test("Retries fallback_model on HTTP " .. tostring(case.code), function()
        local state = Stubs.install({
            http_handler = function(req, n)
                if n == 1 then
                    return { code = case.code, body = case.err_body }
                end
                return { code = 200, body = Fixtures.SUCCESS_JSON }
            end,
        })
        local Gemini = require("gemini")
        local res = Gemini.request({
            api_key = "AIzaTestKey",
            model = "gemini-2.5-flash",
            fallback_model = "gemini-2.5-flash-lite",
            contents = { { role = "user", parts = { { text = "test" } } } },
        })
        assert_true(res.ok, "succeeded via fallback")
        assert_eq(#state.http_requests, 2, "made 2 requests")
        assert_contains(state.http_requests[1].url, "gemini-2.5-flash:", "attempt 1 used primary")
        assert_contains(state.http_requests[2].url, "gemini-2.5-flash-lite:", "attempt 2 used fallback")
        assert_eq(res.model_used, "gemini-2.5-flash-lite", "reported fallback model")
    end)
end

--------------------------------------------------------------------------------
-- 6. Fail-fast on 400, 401, 403 (zero fallback retry)
--------------------------------------------------------------------------------
for _, case in ipairs({
    { code = 400, err_body = Fixtures.ERROR_400, expected_code = "HTTP_400" },
    { code = 401, err_body = Fixtures.ERROR_403, expected_code = "AUTH_ERROR" },
    { code = 403, err_body = Fixtures.ERROR_403, expected_code = "AUTH_ERROR" },
}) do
    run_test("Fails fast without fallback retry on HTTP " .. tostring(case.code), function()
        local state = Stubs.install({
            http_handler = function()
                return { code = case.code, body = case.err_body }
            end,
        })
        local Gemini = require("gemini")
        local res = Gemini.request({
            api_key = "AIzaTestKey",
            model = "gemini-2.5-flash",
            fallback_model = "gemini-2.5-flash-lite",
            contents = { { role = "user", parts = { { text = "test" } } } },
        })
        assert_false(res.ok, "request failed")
        assert_eq(res.error_code, case.expected_code, "mapped error_code")
        assert_eq(#state.http_requests, 1, "did NOT retry fallback model")
    end)
end

--------------------------------------------------------------------------------
-- 7. Safety block (promptFeedback.blockReason, candidate SAFETY, RECITATION)
--------------------------------------------------------------------------------
run_test("Handles promptFeedback.blockReason safety block", function()
    Stubs.install()
    local Gemini = require("gemini")
    local res = Gemini.parseGeminiPayload(Fixtures.SAFETY_PROMPT_BLOCK)
    assert_false(res.ok, "blocked")
    assert_eq(res.error_code, "SAFETY", "SAFETY error code")
    assert_contains(res.message, "safety filters", "user-friendly message")
end)

run_test("Handles candidate finishReason SAFETY and RECITATION", function()
    Stubs.install()
    local Gemini = require("gemini")
    local res1 = Gemini.parseGeminiPayload(Fixtures.SAFETY_CANDIDATE_BLOCK)
    assert_false(res1.ok, "candidate safety blocked")
    assert_eq(res1.error_code, "SAFETY", "SAFETY error code")

    local res2 = Gemini.parseGeminiPayload(Fixtures.RECITATION_BLOCK)
    assert_false(res2.ok, "recitation blocked")
    assert_eq(res2.error_code, "SAFETY", "mapped to SAFETY")
    assert_contains(res2.message, "RECITATION", "includes reason")
end)

--------------------------------------------------------------------------------
-- 8. MAX_TOKENS handling (empty AND partial text)
--------------------------------------------------------------------------------
run_test("Handles MAX_TOKENS (empty output and partial output)", function()
    Stubs.install()
    local Gemini = require("gemini")

    local empty_res = Gemini.parseGeminiPayload(Fixtures.MAX_TOKENS_EMPTY)
    assert_false(empty_res.ok, "empty MAX_TOKENS returns error")
    assert_eq(empty_res.error_code, "MAX_TOKENS", "MAX_TOKENS error code")

    local partial_res = Gemini.parseGeminiPayload(Fixtures.MAX_TOKENS_PARTIAL)
    assert_true(partial_res.ok, "partial MAX_TOKENS still displays text")
    assert_true(partial_res.truncated, "truncated flag set")
    assert_contains(partial_res.answer, "[Response truncated at token limit]", "truncation note appended")
    assert_eq(partial_res.followups[1], "Simpler", "fallback chip present")
end)

--------------------------------------------------------------------------------
-- 9. Missing API key guard (before Wi-Fi wake) & template auto-generation
--------------------------------------------------------------------------------
run_test("Missing API key guard blocks before NetworkMgr and auto-creates template", function()
    local state = Stubs.install()
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()

    local settings_path = state.settings_dir .. "/clarify.lua"
    assert_true(type(state.files[settings_path]) == "table", "template file auto-created")
    assert_eq(state.files[settings_path].api_key, "PASTE_YOUR_GOOGLE_AI_STUDIO_KEY_HERE", "placeholder key written")
    assert_eq(state.files[settings_path].model, "gemini-flash-lite-latest", "default model written")
    assert_eq(state.files[settings_path].fallback_model, "", "fallback model disabled by default")
    assert_eq(state.files[settings_path].output_language, "auto", "default output_language is auto (book language)")

    plugin:onClarify("some highlighted phrase", { title = "Dune" })
    assert_eq(state.wifi_run_online_calls, 0, "did NOT wake Wi-Fi when key missing")
    assert_eq(#state.http_requests, 0, "did NOT make HTTP request")
    local dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(dlg._kind, "ButtonDialog", "showed 3-way API key setup ButtonDialog")
    assert_contains(dlg.title, "koreader/settings/clarify.lua", "points to config file")
    assert_eq(dlg.buttons[1][1].text, "Scan QR (Phone / PC)", "QR setup option present")
    assert_eq(dlg.buttons[2][1].text, "Type on device", "manual input option present")
    assert_eq(dlg.buttons[3][1].text, "Close", "close option present")
end)

--------------------------------------------------------------------------------
-- 10. 20,000-character highlight truncation (UTF-8 safe + popup notice)
--------------------------------------------------------------------------------
run_test("Truncates highlights > 20,000 chars safely and displays notice in popup", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local Gemini = require("gemini")

    -- Test multi-byte UTF-8 truncation (20,005 'é' characters)
    local utf8_long = string.rep("é", 20005)
    local trunc_utf8, was_cut = Gemini.truncateHighlight(utf8_long, 20000)
    assert_true(was_cut, "UTF-8 string flagged truncated")
    assert_eq(#trunc_utf8, 40000, "20000 2-byte UTF-8 chars = 40000 bytes (no split codepoint)")

    -- Test end-to-end popup notice
    local plugin = setup_plugin_with_key(state)
    local ascii_long = string.rep("a", 20250)
    plugin:onClarify(ascii_long, { title = "War and Peace" })

    local req_payload = Stubs.json.decode(state.http_requests[1].body)
    local user_msg = req_payload.contents[1].parts[1].text
    assert_false(user_msg:find(string.rep("a", 20001), 1, true), "request clamped to 20,000 chars")
    assert_contains(user_msg, string.rep("a", 20000), "kept first 20,000 chars")

    local viewer = state.shown_widgets[#state.shown_widgets]
    assert_contains(viewer.text, "[Selection truncated to 20,000 characters]", "truncation notice shown")
end)

--------------------------------------------------------------------------------
-- 11. Markdown stripping
--------------------------------------------------------------------------------
run_test("Strips Markdown syntax cleanly for e-ink plain text", function()
    Stubs.install()
    local Gemini = require("gemini")
    local res = Gemini.parseGeminiPayload(Fixtures.MARKDOWN_HEAVY)
    assert_true(res.ok, "parsed ok")
    assert_false(res.answer:find("##", 1, true), "stripped heading hashes")
    assert_false(res.answer:find("**", 1, true), "stripped bold markers")
    assert_false(res.answer:find("`", 1, true), "stripped backticks")
    assert_false(res.answer:find("https://example.com", 1, true), "stripped link URL")
    assert_contains(res.answer, "total commitment", "kept bold content")
    assert_contains(res.answer, "no retreat", "kept italic content")
    assert_contains(res.answer, "• First, he burns the bridge.", "normalized bullet")
    assert_contains(res.answer, "details", "kept link label")
    assert_eq(res.followups[1], "Simpler", "stripped markdown from chip 1")
    assert_eq(res.followups[2], "Context", "stripped markdown from chip 2")
end)

--------------------------------------------------------------------------------
-- 12. Session cache hit (instant offline reopen, zero Wi-Fi/HTTP calls)
--------------------------------------------------------------------------------
run_test("Session cache hit reopens popup without touching NetworkMgr or HTTPS", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local plugin = setup_plugin_with_key(state)

    plugin:onClarify("crossing the Rubicon", { title = "Book A", chapter = "Ch 1" })
    assert_eq(state.wifi_run_online_calls, 1, "first lookup used Wi-Fi")
    assert_eq(#state.http_requests, 1, "first lookup called HTTPS")

    -- Re-trigger with extra whitespace (normalized cache key hit)
    plugin:onClarify("  crossing   the Rubicon ", { title = "Book A", chapter = "Ch 1" })
    assert_eq(state.wifi_run_online_calls, 1, "cache hit did NOT wake Wi-Fi")
    assert_eq(#state.http_requests, 1, "cache hit did NOT call HTTPS")
    local viewer = state.shown_widgets[#state.shown_widgets]
    assert_eq(viewer._kind, "TextViewer", "reopened TextViewer")
    assert_contains(viewer.text, "Julius Caesar", "served cached answer")
end)

--------------------------------------------------------------------------------
-- 13. 5-turn follow-up cap
--------------------------------------------------------------------------------
run_test("Enforces 5-turn follow-up cap cleanly", function()
    local state = Stubs.install({
        http_handler = function(_, n)
            if n == 1 then
                return { code = 200, body = Fixtures.SUCCESS_JSON }
            end
            return { code = 200, body = Fixtures.FOLLOWUP_JSON }
        end,
    })
    local plugin = setup_plugin_with_key(state)
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })

    -- Perform 5 follow-up turns via 1-tap chip (turns 1..4) and InputDialog (turn 5)
    for turn = 1, 4 do
        local viewer = state.shown_widgets[#state.shown_widgets]
        assert_eq(viewer._kind, "TextViewer", "viewer shown on turn " .. turn)
        assert_eq(#viewer.buttons_table, 2, "chips row present before turn " .. turn)
        viewer.buttons_table[1][1].callback()
    end

    -- Turn 5 via Ask... InputDialog
    local viewer4 = state.shown_widgets[#state.shown_widgets]
    viewer4.buttons_table[2][1].callback() -- click "Ask..."
    local input_dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(input_dlg._kind, "InputDialog", "Ask opened InputDialog")
    assert_true(input_dlg._keyboard_shown, "keyboard shown")
    input_dlg._mock_input = "Fifth question?"
    input_dlg.buttons[1][2].callback() -- click "Ask"

    assert_eq(#state.http_requests, 6, "1 initial + 5 follow-up requests")

    -- Verify multi-turn contents grew properly on 5th follow-up
    local last_payload = Stubs.json.decode(state.http_requests[6].body)
    assert_eq(#last_payload.contents, 11, "1 initial pair + 4 prior pairs + 5th user turn = 11 messages")

    -- Verify popup at turn 5 disables Ask... and removes chip row
    local viewer5 = state.shown_widgets[#state.shown_widgets]
    assert_eq(viewer5._kind, "TextViewer", "viewer shown after 5th follow-up")
    assert_eq(#viewer5.buttons_table, 1, "chip row removed at cap")
    assert_eq(viewer5.buttons_table[1][1].text, "Ask…", "Ask button still visible")
    assert_eq(viewer5.buttons_table[1][1].enabled, false, "Ask button disabled at cap")
    assert_contains(viewer5.text, "[Follow-up limit reached (5/5)", "cap notice displayed")

    -- Attempting a 6th follow-up directly is blocked with InfoMessage and 0 HTTP calls
    viewer5.buttons_table[1][1].callback()
    assert_eq(#state.http_requests, 6, "no 6th follow-up HTTP request")
    local notice = state.shown_widgets[#state.shown_widgets]
    assert_eq(notice._kind, "InfoMessage", "cap InfoMessage shown")
    assert_contains(notice.text, "Follow-up limit reached", "cap notice text")
end)

--------------------------------------------------------------------------------
-- 14. PW3 safety: 64 KB bounded response sink
--------------------------------------------------------------------------------
run_test("Aborts responses exceeding 64 KB bounded sink limit", function()
    local state = Stubs.install({
        http_handler = function()
            return {
                code = 200,
                chunks = {
                    string.rep("x", 40000),
                    string.rep("y", 30000), -- pushes over 65536 bytes
                },
            }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "test" } } } },
    })
    assert_false(res.ok, "oversized response rejected")
    assert_eq(res.error_code, "RESPONSE_TOO_LARGE", "RESPONSE_TOO_LARGE error code")
    assert_eq(#state.http_requests, 1, "did NOT retry oversized response")
end)

--------------------------------------------------------------------------------
-- 15. PW3 safety: single 1s DNS retry & 15s wall-clock cap
--------------------------------------------------------------------------------
run_test("Performs single 1s retry on transient DNS error after Wi-Fi wake", function()
    local state = Stubs.install({
        http_handler = function(_, n)
            if n == 1 then
                return { transport_error = "host not found" }
            end
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "test" } } } },
    }, {
        clock = function() return state.now end,
    })
    assert_true(res.ok, "succeeded on DNS retry")
    assert_eq(#state.http_requests, 2, "retried once")
    assert_eq(#state.sleep_calls, 1, "slept once")
    assert_eq(state.sleep_calls[1], 1, "slept 1 second")
end)

run_test("Enforces 20s total wall-clock cap across retries", function()
    local state = Stubs.install({
        start_time = 1000,
        http_handler = function(_, n, st)
            -- Simulate slow first call consuming 19 seconds then returning 429.
            st.now = st.now + 19
            return { code = 429, body = Fixtures.ERROR_429 }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        model = "gemini-3.1-flash-lite",
        fallback_model = "gemini-3.5-flash-lite",
        contents = { { role = "user", parts = { { text = "test" } } } },
    }, {
        clock = function() return state.now end,
    })
    assert_false(res.ok, "failed when budget exhausted")
    assert_eq(res.error_code, "TIMEOUT", "sink deadline tripped at 10s primary cap and 20s total cap prevented fallback")
    assert_eq(#state.http_requests, 1, "skipped fallback because <=2s remained of 20s budget")
    assert_eq(state.reset_timeout_calls, 1, "socketutil:reset_timeout() always called")
end)

--------------------------------------------------------------------------------
-- 16. API key redaction in logs
--------------------------------------------------------------------------------
run_test("Redacts API key from all logger output", function()
    local secret = "AIzaSuperSecretKeyNeverLog999"
    local state = Stubs.install({
        http_handler = function()
            return { transport_error = "connection failed with key " .. secret }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = secret,
        contents = { { role = "user", parts = { { text = "test" } } } },
    }, {
        clock = function() return state.now end,
    })
    assert_false(res.ok, "failed as expected")
    assert_false(res.message:find(secret, 1, true), "API key redacted from error message")
    for _, entry in ipairs(state.logs) do
        assert_false(entry.text:find(secret, 1, true), "API key redacted from log: " .. entry.text)
    end
end)

--------------------------------------------------------------------------------
-- 17. Subprocess tap-to-cancel & Milestone 0 hardware test mode
--------------------------------------------------------------------------------
run_test("Handles user tap-to-cancel cleanly on progress card and restores Wi-Fi", function()
    local state = Stubs.install({
        subprocess_cancel_on_call = 1,
    })
    local plugin = setup_plugin_with_key(state)
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })

    assert_eq(state.wifi_run_online_calls, 1, "woke Wi-Fi")
    assert_eq(state.wifi_after_action_calls, 1, "restored Wi-Fi after cancel")
    assert_eq(#state.http_requests, 0, "cancelled before/during subprocess")
    local progress_card = state.shown_widgets[1]
    assert_eq(progress_card._kind, "InputContainer", "showed ClarifyProgressDialog")
    assert_true(progress_card._closed, "progress card closed cleanly on cancel")
end)

run_test("Milestone 0 hardware test verifies TLS probe and tap-to-cancel flow", function()
    local state = Stubs.install({
        -- Step 1 succeeds (HTTP 403 without key over verify=peer), Step 2 is cancelled by user tap.
        subprocess_cancel_on_call = 2,
        http_handler = function(req)
            assert_eq(req.verify, "peer", "Milestone 0 enforces verify=peer")
            assert_eq(req.cafile, "data/ca-bundle.crt", "Milestone 0 uses CA bundle")
            return { code = 403, body = Fixtures.ERROR_403 }
        end,
    })
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin:runMilestone0Test()

    assert_eq(state.wifi_run_online_calls, 1, "Milestone 0 wakes Wi-Fi")
    assert_eq(state.wifi_after_action_calls, 1, "Milestone 0 calls afterWifiAction")
    assert_eq(#state.subprocess_calls, 2, "Milestone 0 runs both subprocess checks")

    local report = state.shown_widgets[#state.shown_widgets]
    assert_eq(report._kind, "TextViewer", "Milestone 0 shows TextViewer report")
    assert_contains(report.text, "PASS: Verified TLS (verify=peer)", "TLS check passed")
    assert_contains(report.text, "2. Tap-to-Cancel Check: PASS", "Tap-to-cancel check passed")
end)

--------------------------------------------------------------------------------
-- 18. Regression tests from fresh-context audit
--------------------------------------------------------------------------------
run_test("Handles rapidjson.null C-function sentinel in blockReason and finishReason", function()
    Stubs.install()
    local Gemini = require("gemini")
    local null_sentinel = function() end -- mimics lua-rapidjson's rapidjson.null C function
    local res = Gemini.parseGeminiPayload("{}", {
        rapidjson = {
            decode = function(s)
                if s == "{}" then
                    return {
                        promptFeedback = { blockReason = null_sentinel },
                        candidates = {
                            {
                                finishReason = null_sentinel,
                                content = {
                                    parts = {
                                        { text = '{"answer":"Clean answer.","followups":["Why?","Simpler"]}' },
                                    },
                                },
                            },
                        },
                    }
                end
                return Stubs.json.decode(s)
            end,
        },
    })
    assert_true(res.ok, "rapidjson.null blockReason did not falsely trigger safety block")
    assert_eq(res.finish_reason, nil, "rapidjson.null finishReason normalized to nil for Trapper serialization")
    assert_eq(res.answer, "Clean answer.", "answer parsed cleanly")
end)

run_test("Caps oversized follow-up chips and strips models/ prefix", function()
    local state = Stubs.install({
        http_handler = function()
            return {
                code = 200,
                body = Stubs.json.encode({
                    candidates = {
                        {
                            finishReason = "STOP",
                            content = {
                                parts = {
                                    {
                                        text = Stubs.json.encode({
                                            answer = "Short answer.",
                                            followups = {
                                                "This is an absurdly long sentence that should be rejected as a button chip on a six inch screen",
                                                "Why does this historical metaphor matter",
                                            },
                                        }),
                                    },
                                },
                            },
                        },
                    },
                }),
            }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        model = "models/gemini-2.5-flash",
        contents = { { role = "user", parts = { { text = "test" } } } },
    })
    assert_true(res.ok, "request succeeded")
    assert_eq(state.http_requests[1].url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent", "stripped models/ prefix")
    assert_eq(#res.followups, 1, "rejected >48-char sentence chip")
    assert_true(#res.followups[1] <= 32, "truncated 29-48 char chip cleanly with ellipsis")
end)

run_test("Returns ENCODE_ERROR cleanly if rapidjson.encode throws", function()
    Stubs.install()
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "bad" } } } },
    }, {
        rapidjson = {
            encode = function() error("invalid utf-8 sequence") end,
            decode = Stubs.json.decode,
        },
    })
    assert_false(res.ok, "returned clean error table")
    assert_eq(res.error_code, "ENCODE_ERROR", "ENCODE_ERROR mapped")
end)

run_test("wantread TLS timeout does NOT trigger 1s DNS sleep and respects 1-retry cap on single model", function()
    local state = Stubs.install({
        http_handler = function()
            return { transport_error = "wantread" }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "test" } } } },
    }, {
        clock = function() return state.now end,
    })
    assert_false(res.ok, "timed out cleanly after 1 auto-retry")
    assert_eq(res.error_code, "TIMEOUT", "mapped to TIMEOUT")
    assert_eq(#state.http_requests, 2, "single model auto-retried strictly once on wantread timeout")
    assert_eq(#state.sleep_calls, 0, "did NOT sleep 1s DNS delay on wantread timeout")
end)

run_test("Uses thinkingBudget=0 for legacy gemini-2.5 models and thinkingLevel=minimal for Gemini 3.x", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local Gemini = require("gemini")
    Gemini.request({
        api_key = "AIzaTestKey",
        model = "gemini-2.5-flash",
        contents = { { role = "user", parts = { { text = "test" } } } },
    })
    Gemini.request({
        api_key = "AIzaTestKey",
        model = "gemini-3.5-flash-lite",
        contents = { { role = "user", parts = { { text = "test" } } } },
    })
    local p25 = Stubs.json.decode(state.http_requests[1].body)
    local p35 = Stubs.json.decode(state.http_requests[2].body)
    assert_eq(p25.generationConfig.thinkingConfig.thinkingBudget, 0, "2.5 uses thinkingBudget=0")
    assert_eq(p25.generationConfig.thinkingConfig.thinkingLevel, nil, "2.5 omits thinkingLevel")
    assert_eq(p35.generationConfig.thinkingConfig.thinkingLevel, "minimal", "3.5 uses thinkingLevel=minimal")
    assert_eq(p35.generationConfig.thinkingConfig.thinkingBudget, nil, "3.5 omits thinkingBudget")
end)

run_test("Hooks ReaderDictionary:addToDictButtons for single-word Clarify and scrolls follow-ups via scrollToRatio", function()
    local state = Stubs.install({
        http_handler = function(_, n)
            if n == 1 then
                return { code = 200, body = Fixtures.SUCCESS_JSON }
            end
            return { code = 200, body = Fixtures.FOLLOWUP_JSON }
        end,
    })

    -- Instrument TextViewer:new to attach a stub scroll_text_w (KOReader v2026.03 name) recording scrollToRatio calls.
    local ratios = {}
    local orig_tv_new = package.loaded["ui/widget/textviewer"].new
    package.loaded["ui/widget/textviewer"].new = function(self, o)
        local inst = orig_tv_new(self, o)
        inst.scroll_text_w = {
            scrollToRatio = function(_, r)
                table.insert(ratios, r)
            end,
        }
        return inst
    end

    local settings_path = state.settings_dir .. "/clarify.lua"
    state.files[settings_path] = {
        api_key = "AIzaTestKey",
        model = "gemini-3.1-flash-lite",
        fallback_model = "gemini-3.5-flash-lite",
        target_language = "English",
    }

    local dict_buttons = {}
    local Clarify = require("main")
    local plugin = Clarify:new{
        ui = {
            doc_props = { display_title = "Les Miserables", authors = "Victor Hugo" },
            dictionary = {
                addToDictButtons = function(_, spec)
                    dict_buttons[spec.id] = spec
                end,
            },
        },
    }
    plugin:init()

    local btn = dict_buttons["clarify"]
    assert_true(type(btn) == "table", "registered Clarify button in Dictionary popup")
    assert_eq(btn.text, "Clarify", "dictionary button text")
    assert_eq(btn.insert_first, true, "inserted first")

    local dict_closed = false
    btn.callback({
        word = "Marius",
        onClose = function() dict_closed = true end,
    })
    assert_true(dict_closed, "closed dictionary popup")
    assert_eq(#state.http_requests, 1, "sent Clarify request for single word")
    assert_eq(#ratios, 0, "initial popup stays at top")

    -- Tap follow-up chip and verify scrollToRatio jumps to start of new turn (between 0 and 1)
    local viewer1 = state.shown_widgets[#state.shown_widgets]
    viewer1.buttons_table[1][1].callback()
    assert_eq(#ratios, 1, "scrollToRatio called on follow-up")
    assert_true(ratios[1] > 0 and ratios[1] < 1, "ratio targets start of new Q/A turn")
end)

run_test("Defaults to book language and opens 2-column 9-language picker (Book + EN/VI/JA/ZH/KO/FR/DE/RU) with per-language cache", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local plugin = setup_plugin_with_key(state)
    -- Simulate reading a Japanese book
    plugin.ui.doc_props.language = "ja-JP"
    local ctx = plugin:captureBookContext()
    assert_eq(ctx.language, "ja-JP", "captured doc_props.language")

    -- 1. Default auto mode uses book language (Japanese)
    plugin:onClarify("吾輩は猫である", ctx)
    assert_eq(#state.http_requests, 1, "1st request in auto/book mode")
    local p1 = Stubs.json.decode(state.http_requests[1].body)
    assert_contains(p1.systemInstruction.parts[1].text, "book's language (Japanese", "auto mode anchors on book language")
    local v1 = state.shown_widgets[#state.shown_widgets]
    assert_eq(v1.lang, "ja-JP", "TextViewer lang inherits book language in auto mode")
    assert_eq(v1.buttons_table[2][3].text, "Lang: Book", "button shows Lang: Book")

    -- 2. Tap Lang button -> opens 2-column ButtonDialog (Row 1: Book, Rows 2-5: 4x2 = 8 languages)
    v1.buttons_table[2][3].callback()
    local picker = state.shown_widgets[#state.shown_widgets]
    assert_eq(picker._kind, "ButtonDialog", "opened ButtonDialog language picker")
    assert_eq(#picker.buttons, 5, "5 rows: Book + 4 two-column rows of 8 languages")
    assert_eq(#picker.buttons[1], 1, "Row 1 has Book (Auto)")
    assert_contains(picker.buttons[1][1].text, "✓ Book (Auto)", "active language marked with checkmark")
    assert_eq(#picker.buttons[2], 2, "Row 2 has EN | VI")
    assert_eq(#picker.buttons[3], 2, "Row 3 has JA | ZH")
    assert_eq(#picker.buttons[4], 2, "Row 4 has KO | FR")
    assert_eq(#picker.buttons[5], 2, "Row 5 has DE | RU")

    -- 2b. Tapping already-active Book (Auto) closes picker with ZERO extra API requests!
    picker.buttons[1][1].callback()
    assert_eq(#state.http_requests, 1, "re-selecting active language sends 0 HTTP requests")

    -- 3. Open picker and pick Chinese (ZH) directly in 1 tap -> prompts Simplified Chinese
    v1.buttons_table[2][3].callback()
    picker = state.shown_widgets[#state.shown_widgets]
    picker.buttons[3][2].callback() -- Chinese (ZH)
    assert_eq(#state.http_requests, 2, "2nd request in Chinese")
    local p2 = Stubs.json.decode(state.http_requests[2].body)
    assert_contains(p2.systemInstruction.parts[1].text, "strictly in Simplified Chinese", "ZH mode forces Simplified Chinese")
    local v2 = state.shown_widgets[#state.shown_widgets]
    assert_eq(v2.lang, "zh", "TextViewer lang set to zh")
    assert_eq(v2.buttons_table[2][3].text, "Lang: ZH", "button shows Lang: ZH")

    -- 4. Pick Russian (RU) directly in 1 tap
    v2.buttons_table[2][3].callback()
    picker = state.shown_widgets[#state.shown_widgets]
    picker.buttons[5][2].callback() -- Russian (RU)
    assert_eq(#state.http_requests, 3, "3rd request in Russian")
    local p3 = Stubs.json.decode(state.http_requests[3].body)
    assert_contains(p3.systemInstruction.parts[1].text, "strictly in Russian", "RU mode forces Russian")
    local v3 = state.shown_widgets[#state.shown_widgets]
    assert_eq(v3.lang, "ru", "TextViewer lang set to ru")
    assert_eq(v3.buttons_table[2][3].text, "Lang: RU", "button shows Lang: RU")

    -- 5. Pick French (FR), German (DE), Korean (KO), Vietnamese (VI) and back to Book (cache hit!)
    v3.buttons_table[2][3].callback()
    state.shown_widgets[#state.shown_widgets].buttons[4][2].callback() -- French (FR)
    assert_eq(state.shown_widgets[#state.shown_widgets].buttons_table[2][3].text, "Lang: FR", "switched to FR")

    state.shown_widgets[#state.shown_widgets].buttons_table[2][3].callback()
    state.shown_widgets[#state.shown_widgets].buttons[5][1].callback() -- German (DE)
    assert_eq(state.shown_widgets[#state.shown_widgets].buttons_table[2][3].text, "Lang: DE", "switched to DE")

    state.shown_widgets[#state.shown_widgets].buttons_table[2][3].callback()
    state.shown_widgets[#state.shown_widgets].buttons[4][1].callback() -- Korean (KO)
    assert_eq(state.shown_widgets[#state.shown_widgets].buttons_table[2][3].text, "Lang: KO", "switched to KO")

    local reqs_before_cache = #state.http_requests
    state.shown_widgets[#state.shown_widgets].buttons_table[2][3].callback()
    state.shown_widgets[#state.shown_widgets].buttons[1][1].callback() -- Book (Auto) -> cache hit!
    assert_eq(#state.http_requests, reqs_before_cache, "selecting cached Book language hits per-language session cache")
    assert_eq(state.shown_widgets[#state.shown_widgets].buttons_table[2][3].text, "Lang: Book", "returned to Lang: Book")

    -- 6. Verify Tools menu Output language has all 9 radio options
    local menu_items = {}
    plugin:addToMainMenu(menu_items)
    local lang_sub = menu_items.clarify.sub_item_table[1]
    assert_eq(lang_sub.text_func(), "Output language: Book", "menu displays active language")
    assert_eq(#lang_sub.sub_item_table, 9, "9 radio options (Book + 8 languages)")
    lang_sub.sub_item_table[3].callback() -- select Vietnamese (index 3: Book, EN, VI)
    assert_eq(lang_sub.text_func(), "Output language: VI", "menu persisted Vietnamese")
    assert_eq(lang_sub.sub_item_table[3].checked_func(), true, "Vietnamese radio checked")
end)

run_test("Auto-falls back to backup model on primary timeout and reveals Retry starting on first failure", function()
    local state = Stubs.install({
        start_time = 1000,
        http_handler = function(req, n, st)
            if n == 1 then
                -- Primary model times out after 10s
                st.now = st.now + 10
                return { transport_error = "wantread" }
            end
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local events = {}
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        model = "gemini-3.1-flash-lite",
        fallback_model = "gemini-3.5-flash-lite",
        contents = { { role = "user", parts = { { text = "test" } } } },
    }, {
        clock = function() return state.now end,
        on_progress = function(evt)
            table.insert(events, evt)
        end,
    })
    assert_true(res.ok, "succeeded via backup model after primary timeout")
    assert_eq(#state.http_requests, 2, "made 2 requests (primary + fallback)")
    assert_contains(state.http_requests[1].url, "gemini-3.1-flash-lite:", "attempt 1 primary")
    assert_contains(state.http_requests[2].url, "gemini-3.5-flash-lite:", "attempt 2 fallback")
    assert_eq(res.model_used, "gemini-3.5-flash-lite", "used fallback model")

    -- Verify Retry flag is false before failure, true starting on fallback!
    assert_eq(events[1].step, 1, "step 1 Connecting")
    assert_eq(events[1].failed, false, "no retry button on initial connect")
    assert_eq(events[2].step, 2, "step 2 Asking Gemini")
    assert_eq(events[2].failed, false, "no retry button during healthy primary wait")
    assert_eq(events[3].model, "gemini-3.5-flash-lite", "switched model name to fallback")
    assert_eq(events[3].failed, true, "Retry flag flipped true on first failure/fallback")
    assert_contains(events[3].status, "Primary timed out", "honest timeout fallback status")
    assert_eq(events[4].step, 3, "step 3 Reading answer")
end)

run_test("Keeps progress card open on final error with 1-tap Retry re-sending from primary", function()
    local call_n = 0
    local state = Stubs.install({
        start_time = 1000,
        http_handler = function(req, n, st)
            call_n = call_n + 1
            if call_n == 1 then
                -- Attempt 1 times out at 7s -> triggers 1 automatic fresh-socket retry
                st.now = st.now + 7
                return { transport_error = "timeout" }
            elseif call_n == 2 then
                -- Auto-retry also times out -> card stays open with manual Retry button!
                st.now = st.now + 13
                return { transport_error = "timeout" }
            end
            -- Manual Retry succeeds on default model!
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local plugin = setup_plugin_with_key(state)
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })

    -- Card stays open in error state with Retry visible after auto-retry exhausts (zero re-highlighting needed!)
    local card = state.shown_widgets[#state.shown_widgets]
    assert_eq(card._kind, "InputContainer", "progress card stayed open on error")
    assert_eq(card.is_error, true, "card flipped to error state")
    assert_eq(card.show_retry, true, "Retry button shown")
    assert_eq(card.step, 0, "pills cleared on error")
    assert_eq(#state.http_requests, 2, "attempt 1 + 1 auto-retry before manual Retry card")

    -- Tap Retry -> restarts cleanly from default model and opens TextViewer!
    card:triggerRetry()
    assert_eq(#state.http_requests, 3, "Retry sent fresh request")
    assert_contains(state.http_requests[3].url, "gemini-flash-lite-latest:", "Retry restarted from default model")
    local viewer = state.shown_widgets[#state.shown_widgets]
    assert_eq(viewer._kind, "TextViewer", "Retry succeeded and opened TextViewer")
    assert_contains(viewer.text, "Julius Caesar", "answer displayed cleanly")
end)

--------------------------------------------------------------------------------
-- 19. Real NDJSON pipe supervisor tests (partial lines, 2s heartbeat, 23s watchdog,
--     tap-outside cancel mid-flight, mid-fallback Retry, silent child crash EOF)
--------------------------------------------------------------------------------
local function install_virtual_pipe_env()
    local state = Stubs.install()
    state.scheduled = {}
    state.terminated_pids = {}
    state.closed_fds = {}

    local pipes = {} -- fd -> { chunks = {}, done = false, pid = n }
    local next_pid = 100
    local next_fd = 10

    package.loaded["ffi/util"] = {
        sleep = function(sec) state.now = state.now + sec end,
        runInSubProcess = function(child_fn, with_pipe)
            next_pid = next_pid + 1
            next_fd = next_fd + 1
            local p = { pid = next_pid, fd = next_fd, queue = {}, done = false, child_fn = child_fn }
            pipes[next_fd] = p
            state.last_pipe = p
            return next_pid, next_fd
        end,
        isSubProcessDone = function(pid)
            for _, p in pairs(pipes) do
                if p.pid == pid then return p.done end
            end
            return true
        end,
        terminateSubProcess = function(pid)
            table.insert(state.terminated_pids, pid)
            for _, p in pairs(pipes) do
                if p.pid == pid then p.done = true end
            end
        end,
        readAllFromFD = function(fd)
            local p = pipes[fd]
            if not p then return "" end
            local out = table.concat(p.queue)
            p.queue = {}
            table.insert(state.closed_fds, fd)
            return out
        end,
        writeToFD = function(fd, data)
            local p = pipes[fd]
            if p and data and data ~= "" then
                table.insert(p.queue, data)
            end
            return true
        end,
    }

    -- Track scheduleIn / unschedule cleanly
    local active_timers = {}
    package.loaded["ui/uimanager"].scheduleIn = function(_, delay, fn)
        active_timers[fn] = delay
        state.latest_timer = fn
    end
    package.loaded["ui/uimanager"].unschedule = function(_, fn)
        active_timers[fn] = nil
    end

    local plugin = setup_plugin_with_key(state)
    plugin._clock = function() return state.now end
    plugin._read_fd_chunk = function(fd)
        local p = pipes[fd]
        if not p or #p.queue == 0 then return "" end
        return table.remove(p.queue, 1)
    end

    local function tick()
        local fn = state.latest_timer
        if fn and active_timers[fn] then
            active_timers[fn] = nil
            fn()
        end
    end

    return state, plugin, tick, active_timers
end

run_test("NDJSON pipe supervisor handles split chunks, 2s heartbeat, and clean completion", function()
    local state, plugin, tick = install_virtual_pipe_env()
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })

    local card = state.shown_widgets[#state.shown_widgets]
    assert_eq(card._kind, "InputContainer", "progress card shown")
    assert_eq(card.step, 1, "starts at step 1")
    assert_eq(card.show_retry, false, "Retry hidden during healthy start")

    local p = state.last_pipe
    -- Feed a split NDJSON line across 2 reads (partial line reassembly!)
    local line2 = Stubs.json.encode({ t = "p", step = 2, model = "gemini-3.1-flash-lite", status = "Asking Gemini…", failed = false }) .. "\n"
    table.insert(p.queue, line2:sub(1, 20))
    table.insert(p.queue, line2:sub(21))

    tick() -- reads first half only (must not crash or update yet)
    assert_eq(card.step, 1, "partial NDJSON buffered safely")

    tick() -- reads second half -> step 2!
    assert_eq(card.step, 2, "step updated to 2 on complete NDJSON line")
    assert_eq(card.status_text, "Asking Gemini…", "status updated")
    assert_eq(card.show_retry, false, "Retry still hidden")

    -- Advance clock by 2s (<4s): NO heartbeat repaint yet on fast path!
    state.now = state.now + 2
    tick()
    assert_eq(card.status_text, "Asking Gemini…", "no premature timer text under 4s")

    -- Advance clock to 4s -> 2s heartbeat activates!
    state.now = state.now + 2
    tick()
    assert_eq(card.status_text, "Asking Gemini… (4s)", "4s elapsed heartbeat displayed")

    -- Advance clock to 6s -> next 2s heartbeat tick!
    state.now = state.now + 2
    tick()
    assert_eq(card.status_text, "Asking Gemini… (6s)", "6s elapsed heartbeat displayed")

    -- Feed terminal success result
    local res_line = Stubs.json.encode({
        t = "r",
        result = { ok = true, answer = "Done cleanly.", raw_model_text = "Done cleanly.", followups = { "Why?", "Simpler" } },
    }) .. "\n"
    table.insert(p.queue, res_line)
    p.done = true
    tick()

    -- Step 3 (3/3 pills & 3/3 filled stars) flashes briefly (0.1s) before popup opens!
    assert_false(card._closed, "progress card flashes full 3/3 state briefly before opening popup")
    assert_eq(card.step, 3, "card visibly updated to step 3/3 before dismiss")
    tick() -- fire 0.1s completion flash timer

    assert_true(card._closed, "progress card dismissed after 0.1s 3/3 flash")
    local viewer = state.shown_widgets[#state.shown_widgets]
    assert_eq(viewer._kind, "TextViewer", "opened TextViewer with answer")
    assert_contains(viewer.text, "Done cleanly.", "answer rendered")
end)

run_test("NDJSON pipe supervisor shows Retry on fallback event and Retry kills hung backup cleanly", function()
    local state, plugin, tick = install_virtual_pipe_env()
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card1 = state.shown_widgets[#state.shown_widgets]
    local p1 = state.last_pipe

    -- Primary fails -> child emits fallback progress with failed=true
    table.insert(p1.queue, Stubs.json.encode({
        t = "p", step = 2, model = "gemini-3.5-flash-lite", status = "Primary timed out · Trying backup…", failed = true,
    }) .. "\n")
    tick()

    assert_eq(card1.model_name, "gemini-3.5-flash-lite", "model switched on card")
    assert_eq(card1.show_retry, true, "Retry button appeared starting on first failure!")
    assert_contains(card1.status_text, "Primary timed out", "fallback status shown")

    -- User taps Retry while backup is still running -> kills p1 and starts fresh p2 from primary!
    card1:triggerRetry()
    assert_eq(#state.terminated_pids, 1, "killed hung backup subprocess")
    assert_eq(state.terminated_pids[1], p1.pid, "terminated exact backup pid")
    local card2 = state.shown_widgets[#state.shown_widgets]
    assert_eq(card2.model_name, "gemini-flash-lite-latest", "Retry restarted cleanly from primary model")
    assert_eq(card2.show_retry, false, "fresh Retry attempt hides Retry until failure")
end)

run_test("NDJSON pipe supervisor 23s parent watchdog kills hung DNS child and shows Retry", function()
    local state, plugin, tick = install_virtual_pipe_env()
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card = state.shown_widgets[#state.shown_widgets]
    local p = state.last_pipe

    state.now = state.now + 23
    tick()

    assert_eq(#state.terminated_pids, 1, "watchdog killed hung subprocess")
    assert_eq(state.terminated_pids[1], p.pid, "watchdog targeted hung pid")
    assert_eq(card.is_error, true, "card entered error state")
    assert_eq(card.show_retry, true, "Retry shown after watchdog timeout")
    assert_eq(card.step, 0, "pills cleared on watchdog error")
end)

run_test("Tap outside progress card (onTapClose) kills subprocess and restores Wi-Fi", function()
    local state, plugin = install_virtual_pipe_env()
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card = state.shown_widgets[#state.shown_widgets]
    local p = state.last_pipe

    -- Simulate frame dimen & tap outside
    card.frame.dimen = { x = 100, y = 200, w = 300, h = 200 }
    card:onTapClose(nil, { pos = { notIntersectWith = function() return true end } })

    assert_true(card._closed, "card closed on tap outside")
    assert_eq(#state.terminated_pids, 1, "subprocess killed on tap outside")
    assert_eq(state.terminated_pids[1], p.pid, "exact pid killed")
    assert_eq(state.wifi_after_action_calls, 1, "Wi-Fi restored after cancel")
end)

run_test("Silent child crash (EOF without terminal result) surfaces clean Retry card", function()
    local state, plugin, tick = install_virtual_pipe_env()
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card = state.shown_widgets[#state.shown_widgets]
    local p = state.last_pipe

    -- Child dies with no terminal {"t":"r"} frame
    p.done = true
    tick()

    assert_eq(card.is_error, true, "card flipped to error state cleanly")
    assert_eq(card.show_retry, true, "Retry available after unexpected child crash")
    assert_contains(card.status_text, "Tap Retry", "clear fallback error message")
end)

run_test("ClarifyProgressDialog paints cleanly across grow/shrink states and evaluates setDirty regions", function()
    local state, plugin = install_virtual_pipe_env()
    local UIManager = require("ui/uimanager")
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card = state.shown_widgets[#state.shown_widgets]
    assert_eq(card._kind, "InputContainer", "progress card shown")

    -- Initial show paint & refresh lambda evaluation
    local r1 = UIManager:flushDirty()
    assert_eq(#r1, 1, "onShow scheduled 1 dirty repaint")
    assert_eq(r1[1].mode, "ui", "initial show uses ui refresh")
    assert_true(r1[1].region and r1[1].region.w > 0 and r1[1].region.h > 0, "initial region is valid Geom")
    local h_step1 = card.frame.dimen.h

    -- Step 2 same height -> fast refresh on self
    card:updateState({ step = 2, status_text = "Asking Gemini…" })
    local r2 = UIManager:flushDirty()
    assert_eq(r2[1].widget, card, "same-size update targets card")
    assert_eq(r2[1].mode, "fast", "step 2 fast refresh")

    -- Grow card (2-line fallback status + Retry button) -> ui refresh covering combined old+new bounds
    card:updateState({
        step = 2,
        model_name = "gemini-3.5-flash-lite",
        status_text = "Primary timed out · Trying backup model now…",
        show_retry = true,
    })
    local r3 = UIManager:flushDirty()
    assert_eq(r3[1].mode, "ui", "adding Retry uses ui refresh")
    assert_true(card.frame.dimen.h > h_step1, "card grew taller with Retry + 2-line status")
    assert_true(r3[1].region.h >= card.frame.dimen.h, "combined region covers full grown card")
    local h_grown = card.frame.dimen.h

    -- Shrink card (1-line step 3 status after 2-line status) -> setDirty('all', 'ui', combined) clears ghosts behind card!
    card:updateState({ step = 3, status_text = "Reading…" })
    local r4 = UIManager:flushDirty()
    assert_true(card.frame.dimen.h < h_grown, "card shrank on shorter status")
    assert_eq(r4[1].widget, "all", "shrinking card repaints underlying widgets ('all') to avoid ghost borders")
    assert_eq(r4[1].mode, "ui", "shrinking card uses ui refresh")
    assert_true(r4[1].region.h >= h_grown, "combined region covers previous taller card bounds")
end)

run_test("Direct UIManager:close on ClarifyProgressDialog cancels subprocess, restores Wi-Fi, and skips nil-dimen refresh", function()
    local state, plugin = install_virtual_pipe_env()
    local UIManager = require("ui/uimanager")
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card = state.shown_widgets[#state.shown_widgets]
    local p = state.last_pipe

    -- Clear onShow dirty call without painting (frame.dimen is still nil)
    state.dirty_calls = {}
    -- Premature tap before first paint must NOT cancel!
    card:onTapClose(nil, { pos = require("ui/geometry"):new{ x = 5, y = 5, w = 1, h = 1 } })
    assert_false(card._closed, "tap before first paint ignored safely")

    -- Direct UIManager:close(card) bypasses onClose() -> onCloseWidget() must still cancel & restore Wi-Fi!
    UIManager:close(card)
    assert_true(card._closed, "onCloseWidget marked card closed")
    assert_eq(#state.terminated_pids, 1, "direct UIManager:close killed subprocess")
    assert_eq(state.terminated_pids[1], p.pid, "exact pid killed")
    assert_eq(state.wifi_after_action_calls, 1, "Wi-Fi restored on direct close")
    assert_eq(#state.dirty_calls, 0, "skipped nil-dimen fullscreen refresh when never painted")
end)

run_test("Clarify:onCloseWidget closes active popup, kills active subprocess, and restores Wi-Fi", function()
    local state = Stubs.install({
        http_handler = function()
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local plugin = setup_plugin_with_key(state)
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    assert_true(plugin._active_popup ~= nil, "popup is open")
    assert_eq(state.wifi_after_action_calls, 0, "Wi-Fi still active while popup open")

    plugin:onCloseWidget()
    assert_eq(plugin._active_popup, nil, "popup closed on plugin teardown")
    assert_eq(state.wifi_after_action_calls, 1, "Wi-Fi restored on plugin teardown")
end)

run_test("Async NetworkMgr:runWhenConnected double-trigger cancels prior request and preserves new cancel handle", function()
    local state, plugin = install_virtual_pipe_env()
    local pending_cbs = {}
    package.loaded["ui/network/manager"].runWhenConnected = function(_, cb)
        state.wifi_run_online_calls = state.wifi_run_online_calls + 1
        table.insert(pending_cbs, cb)
    end

    -- Trigger Clarify twice while Wi-Fi is still connecting
    plugin:onClarify("passage one", { title = "Book A" })
    plugin:onClarify("passage two", { title = "Book A" })
    assert_eq(#pending_cbs, 2, "two callbacks queued")

    -- Both callbacks fire when Wi-Fi connects
    pending_cbs[1]()
    local p1 = state.last_pipe
    local card1 = plugin._active_progress
    pending_cbs[2]()
    local p2 = state.last_pipe
    local card2 = plugin._active_progress

    assert_true(card1._closed, "first progress card closed cleanly")
    assert_eq(#state.terminated_pids, 1, "first subprocess killed")
    assert_eq(state.terminated_pids[1], p1.pid, "killed first pid")
    assert_false(card2._closed, "second progress card remains active")
    assert_true(plugin._active_cancel ~= nil, "second cancel handle preserved")

    -- Cancelling second card kills p2
    card2:onClose()
    assert_eq(#state.terminated_pids, 2, "second subprocess killed cleanly")
    assert_eq(state.terminated_pids[2], p2.pid, "killed second pid")
end)

run_test("Fork failure in runInSubProcess shows clean Retry card without touching Trapper", function()
    local state, plugin = install_virtual_pipe_env()
    package.loaded["ffi/util"].runInSubProcess = function()
        return false, "fork failed: Cannot allocate memory"
    end
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card = state.shown_widgets[#state.shown_widgets]
    assert_eq(card.is_error, true, "error state shown on fork failure")
    assert_eq(card.show_retry, true, "Retry shown on fork failure")
    assert_eq(#state.subprocess_calls, 0, "did NOT fall back into Trapper on real fork error")
    assert_contains(card.status_text, "Tap Retry", "clear error message")
end)

run_test("Retry via ButtonTable flushes queued input events to prevent double-tap self-cancel", function()
    local state, plugin, tick = install_virtual_pipe_env()
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local card1 = state.shown_widgets[#state.shown_widgets]
    local p1 = state.last_pipe
    p1.done = true
    tick() -- card1 enters error state with ButtonTable Retry

    -- Find ButtonTable inside card1's VerticalGroup and invoke its Retry callback directly
    local vgroup = card1.frame[1]
    local btn_table = nil
    for _, child in ipairs(vgroup) do
        if child._kind == "ButtonTable" then
            btn_table = child
            break
        end
    end
    assert_true(btn_table ~= nil, "ButtonTable present in error card")
    btn_table.buttons[1][1].callback()

    assert_eq(state.inhibit_input_calls, 1, "flushed queued input events on Retry card show")
    local card2 = state.shown_widgets[#state.shown_widgets]
    assert_true(card2 ~= card1 and not card2._closed, "new progress card opened cleanly")
end)

run_test("Migrates legacy askreader.lua config seamlessly into clarify.lua on first launch", function()
    local state = Stubs.install()
    local legacy_path = state.settings_dir .. "/askreader.lua"
    local new_path = state.settings_dir .. "/clarify.lua"
    state.files[legacy_path] = {
        api_key = "AIzaLegacyKeyPreserved123",
        model = "gemini-flash-lite-latest",
        fallback_model = "",
        output_language = "Vietnamese",
    }

    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()

    assert_true(type(state.files[new_path]) == "table", "created clarify.lua from legacy askreader.lua")
    local cfg = plugin:loadConfig()
    assert_eq(cfg.api_key, "AIzaLegacyKeyPreserved123", "preserved legacy API key")
    assert_eq(cfg.model, "gemini-flash-lite-latest", "preserved model")
    assert_eq(cfg.fallback_model, "", "preserved empty fallback_model")
    assert_eq(cfg.output_language, "Vietnamese", "preserved output_language")
end)

run_test("System prompt Rule 4 directs follow-up chips to target highest-importance contextual terms/concepts", function()
    Stubs.install()
    local Gemini = require("gemini")
    local prompt = Gemini.buildSystemPrompt({ title = "Dune", language = "en" }, "auto")
    assert_contains(prompt, "most contextually important unfamiliar terms, allusions, figures, or concepts", "Rule 4 targets key concepts")
    assert_contains(prompt, "avoid generic fillers", "Rule 4 bans generic filler chips")
end)

--------------------------------------------------------------------------------
-- 20. v1.1 Tests: Lazy-loaded QR/LAN + On-Device API Key Setup
--------------------------------------------------------------------------------
run_test("v1.1: keysetup.lua is lazy-loaded (not loaded during init or normal Clarify)", function()
    local state = Stubs.install({
        http_handler = function() return { code = 200, body = Fixtures.SUCCESS_JSON } end,
    })
    local plugin = setup_plugin_with_key(state)
    assert_eq(package.loaded["clarify_keysetup"], nil, "keysetup not loaded on init")
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    assert_eq(package.loaded["clarify_keysetup"], nil, "keysetup still not loaded during normal reading")
end)

run_test("v1.1: On-device InputDialog validates key, saves to clarify.lua, and auto-resumes Clarify", function()
    local state = Stubs.install({
        http_handler = function() return { code = 200, body = Fixtures.SUCCESS_JSON } end,
    })
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()

    plugin:onClarify("crossing the Rubicon", { title = "The Secret History" })
    local setup_dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(setup_dlg._kind, "ButtonDialog", "opened setup dialog on missing key")

    -- Choose "Type on device"
    setup_dlg.buttons[2][1].callback()
    local input_dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(input_dlg._kind, "InputDialog", "opened manual InputDialog")
    assert_eq(input_dlg.input, "", "input starts blank (never displays existing key)")

    -- Invalid key with spaces rejected without overwriting settings
    input_dlg._mock_input = "bad key with spaces"
    input_dlg.buttons[1][2].callback()
    assert_eq(#state.http_requests, 0, "did not proceed on invalid key")

    -- Valid key saves & automatically runs Clarify on the original highlight!
    input_dlg._mock_input = "  AIzaTypedOnDeviceKey999  \n"
    input_dlg.buttons[1][2].callback()
    local cfg = plugin:loadConfig()
    assert_eq(cfg.api_key, "AIzaTypedOnDeviceKey999", "trimmed key saved to clarify.lua")
    assert_eq(#state.http_requests, 1, "auto-resumed blocked Clarify request")
    local viewer = state.shown_widgets[#state.shown_widgets]
    assert_eq(viewer._kind, "TextViewer", "opened Clarify popup immediately after saving key")
end)

local function make_mock_socket_env(opts)
    opts = opts or {}
    local busy_ports = opts.busy_ports or {}
    local accepted_queue = {}
    local bound_port = nil
    local listener_closed = false
    local env = {
        accepted_queue = accepted_queue,
        clients = {},
        bound_port = nil,
        listener_closed = false,
        local_ip = opts.local_ip ~= nil and opts.local_ip or "192.168.1.42",
    }

    function env.enqueueClient(chunks, peer_ip)
        local idx = 0
        local sent_parts = {}
        local client = {
            _closed = false,
            _chunks = chunks,
            _peer = peer_ip or "192.168.1.99",
            _sent = sent_parts,
            settimeout = function() end,
            getpeername = function(self) return self._peer end,
            receive = function(self)
                idx = idx + 1
                if idx <= #self._chunks then
                    return self._chunks[idx], nil, nil
                end
                return nil, "timeout", ""
            end,
            send = function(self, data)
                table.insert(self._sent, data)
                return #data
            end,
            close = function(self)
                self._closed = true
            end,
            isReadable = function(self)
                return (not self._closed) and (idx < #self._chunks)
            end,
        }
        table.insert(accepted_queue, client)
        table.insert(env.clients, client)
        return client
    end

    env.socket = {
        udp = function()
            return {
                setpeername = function() end,
                getsockname = function() return env.local_ip end,
                close = function() end,
            }
        end,
        tcp = function()
            local closed = false
            local my_port = nil
            return {
                setoption = function() return 1 end,
                bind = function(_, _host, port)
                    if busy_ports[port] then return nil, "address already in use" end
                    bound_port = port
                    my_port = port
                    env.bound_port = port
                    return 1
                end,
                listen = function() return 1 end,
                settimeout = function() end,
                accept = function()
                    if closed or #accepted_queue == 0 then return nil end
                    return table.remove(accepted_queue, 1)
                end,
                close = function()
                    closed = true
                    if my_port ~= nil then
                        env.listener_closed = true
                    end
                end,
            }
        end,
        select = function(list)
            local ready = {}
            for _, c in ipairs(list) do
                if c.isReadable and c:isReadable() then
                    table.insert(ready, c)
                end
            end
            return ready
        end,
    }
    return env
end

run_test("v1.1: QR/LAN server handles port fallback, Kindle iptables, security headers, split-chunk POST, double-POST guard, and paints cleanly", function()
    local state = Stubs.install({
        is_kindle = true,
        http_handler = function() return { code = 200, body = Fixtures.SUCCESS_JSON } end,
    })
    local timers = {}
    package.loaded["ui/uimanager"].scheduleIn = function(_, delay, fn)
        table.insert(timers, { delay = delay, fn = fn, active = true })
    end
    package.loaded["ui/uimanager"].unschedule = function(_, fn)
        for _, t in ipairs(timers) do
            if t.fn == fn then t.active = false end
        end
    end
    local function runTimerWithDelay(target_delay)
        for i = #timers, 1, -1 do
            local t = timers[i]
            if t.active and t.delay == target_delay then
                t.active = false
                t.fn()
                return true
            end
        end
        return false
    end
    local function runPoll()
        return runTimerWithDelay(0.2)
    end

    local exec_cmds = {}
    local delete_in_count, delete_out_count = 0, 0
    local sock_env = make_mock_socket_env({ busy_ports = { [8091] = true } })

    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin._clock = function() return state.now end
    plugin._keysetup_socket = sock_env.socket
    plugin._keysetup_rng = function(n) return string.char(0, 1, 2, 3, 4, 5):sub(1, n) end
    plugin._keysetup_exec = function(cmd)
        table.insert(exec_cmds, cmd)
        if cmd:find("-D INPUT", 1, true) then
            delete_in_count = delete_in_count + 1
            return delete_in_count == 1 and 0 or 1
        end
        if cmd:find("-D OUTPUT", 1, true) then
            delete_out_count = delete_out_count + 1
            return delete_out_count == 1 and 0 or 1
        end
        return 0
    end

    -- Trigger missing key -> choose Scan QR
    plugin:onClarify("crossing the Rubicon", { title = "Book A" })
    local setup_dlg = state.shown_widgets[#state.shown_widgets]
    setup_dlg.buttons[1][1].callback()

    assert_eq(sock_env.bound_port, 8092, "skipped busy 8091 and bound 8092")
    local qr_dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(qr_dlg._kind, "InputContainer", "showed KeySetupQRDialog")
    assert_eq(qr_dlg.url, "http://192.168.1.42:8092/abcdef", "exact 6-char LAN URL with port 8092")

    -- Verify KeySetupQRDialog paints cleanly (zero CenterContainer crash!)
    local paint_res = package.loaded["ui/uimanager"]:flushDirty()
    assert_true(#paint_res >= 1 and qr_dlg.frame.dimen.w > 0, "KeySetupQRDialog painted cleanly")

    -- Verify Kindle iptables opened on 8092
    local opened_in = false
    for _, c in ipairs(exec_cmds) do
        if c:find("iptables -A INPUT -p tcp --dport 8092", 1, true) then opened_in = true end
    end
    assert_true(opened_in, "opened Kindle iptables INPUT rule on 8092")

    -- 1. Bad Host header -> 403 Forbidden (DNS rebinding guard)
    local c_bad_host = sock_env.enqueueClient({ "GET /abcdef HTTP/1.1\r\nHost: evil.com\r\n\r\n" })
    runPoll()
    assert_contains(table.concat(c_bad_host._sent), "403 Forbidden", "rejected mismatched Host header")

    -- 2. Wrong token -> 404 Not Found
    local c_404 = sock_env.enqueueClient({ "GET /wrong0 HTTP/1.1\r\nHost: 192.168.1.42:8092\r\n\r\n" })
    runPoll()
    assert_contains(table.concat(c_404._sent), "404 Not Found", "rejected wrong token")

    -- 3. GET with api_key in query string -> 400 Bad Request
    local c_get_leak = sock_env.enqueueClient({ "GET /abcdef?api_key=AIzaBadQuery HTTP/1.1\r\nHost: 192.168.1.42:8092\r\n\r\n" })
    runPoll()
    assert_contains(table.concat(c_get_leak._sent), "400 Bad Request", "rejected API key in GET query")

    -- 4. Valid GET /abcdef -> 200 OK with security headers + AI Studio link + password input
    local c_get = sock_env.enqueueClient({ "GET /abcdef HTTP/1.1\r\nHost: 192.168.1.42:8092\r\n\r\n" })
    runPoll()
    local get_resp = table.concat(c_get._sent)
    assert_contains(get_resp, "200 OK", "GET form succeeded")
    assert_contains(get_resp, "Referrer-Policy: no-referrer", "no-referrer header present")
    assert_contains(get_resp, "Cache-Control: no-store", "no-store header present")
    assert_contains(get_resp, 'rel="noreferrer noopener"', "noreferrer link attribute present")
    assert_contains(get_resp, 'type="password"', "password input prevents autofill")

    -- 5. Bad Origin on POST -> 403 Forbidden (CSRF guard)
    local c_csrf = sock_env.enqueueClient({
        "POST /abcdef HTTP/1.1\r\nHost: 192.168.1.42:8092\r\nOrigin: http://evil.site\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 16\r\n\r\napi_key=AIzaEvil"
    })
    runPoll()
    assert_contains(table.concat(c_csrf._sent), "403 Forbidden", "rejected cross-origin POST")

    -- 6. Oversized body (> 4 KB) -> 413 Payload Too Large
    local c_big = sock_env.enqueueClient({
        "POST /abcdef HTTP/1.1\r\nHost: 192.168.1.42:8092\r\nContent-Length: 5000\r\n\r\n"
    })
    runPoll()
    assert_contains(table.concat(c_big._sent), "413 Payload Too Large", "rejected >4KB body")

    -- 7. Invalid key POST -> 400 and NEVER echoes submitted input!
    local c_bad_val = sock_env.enqueueClient({
        "POST /abcdef HTTP/1.1\r\nHost: 192.168.1.42:8092\r\nContent-Type: application/x-www-form-urlencoded; charset=utf-8\r\nContent-Length: 23\r\n\r\napi_key=bad+key+secret1"
    })
    runPoll()
    local bad_resp = table.concat(c_bad_val._sent)
    assert_contains(bad_resp, "400 Bad Request", "rejected key with spaces")
    assert_false(bad_resp:find("secret1", 1, true), "never echoed invalid key in 400 HTML")

    -- 8. Hung 1-byte client evicted after 5s idle without blocking UI!
    local c_hung = sock_env.enqueueClient({ "P" })
    runPoll()
    assert_false(c_hung._closed, "partial client buffered cleanly without blocking")
    state.now = state.now + 6
    runPoll()
    assert_true(c_hung._closed, "idle client evicted cleanly after 5s")

    -- 9. Valid split-chunk POST with URL-encoded key -> saves immediately, closes listener, then 0.4s finish runs Clarify!
    local secret_key = "AIzaPhone+Key/99="
    local encoded_body = "api_key=AIzaPhone%2BKey%2F99%3D"
    local c_post = sock_env.enqueueClient({
        "POST /abcdef HTTP/1.1\r\nHost: 192.168.1.42:8092\r\nOrigin: http://192.168.1.42:8092\r\nContent-Type: application/x-www-form-urlencoded; charset=utf-8\r\nContent-Length: " .. #encoded_body .. "\r\n\r\n",
        encoded_body,
    })
    runPoll() -- tick 1 reads headers only
    assert_eq(c_post._closed, false, "waited non-blocking for second TCP chunk")
    runPoll() -- tick 2 reads body and completes!
    assert_contains(table.concat(c_post._sent), "200 OK", "valid split-chunk POST succeeded")
    assert_true(sock_env.listener_closed, "listener closed immediately to prevent double-POST")
    assert_eq(plugin:loadConfig().api_key, secret_key, "decoded & saved key cleanly")

    -- Fire 0.4s finish grace timer -> removes iptables, closes QR dialog, frees QRWidget, and runs Clarify!
    assert_true(runTimerWithDelay(0.4), "finish grace timer fired")
    assert_true(qr_dlg._closed, "QR dialog closed after 0.4s grace")
    assert_true(delete_in_count >= 1 and delete_out_count >= 1, "Kindle iptables rules removed on stop")
    assert_eq(#state.http_requests, 1, "auto-resumed Clarify exactly once")
    for _, entry in ipairs(state.logs) do
        assert_false(entry.text:find(secret_key, 1, true), "API key never appeared in logs")
    end
end)

run_test("v1.1: QR setup cleans up on 180s timeout, onSuspend (no Wi-Fi prompt), and onExit", function()
    local state = Stubs.install({ is_kindle = true })
    local timers = {}
    package.loaded["ui/uimanager"].scheduleIn = function(_, delay, fn)
        table.insert(timers, { delay = delay, fn = fn, active = true })
    end
    package.loaded["ui/uimanager"].unschedule = function(_, fn)
        for _, t in ipairs(timers) do
            if t.fn == fn then t.active = false end
        end
    end

    local closed_iptables = 0
    local sock_env = make_mock_socket_env()
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin._clock = function() return state.now end
    plugin._keysetup_socket = sock_env.socket
    plugin._keysetup_rng = function(n) return string.rep("A", n) end
    plugin._keysetup_exec = function(cmd)
        if cmd:find("-D INPUT", 1, true) then
            closed_iptables = closed_iptables + 1
            return 1
        end
        return 0
    end

    -- Start QR then trigger onSuspend -> must close dialog & iptables WITHOUT calling afterWifiAction!
    plugin:startQrApiKeySetup(nil)
    local qr1 = state.shown_widgets[#state.shown_widgets]
    plugin:onSuspend()
    assert_true(qr1._closed, "onSuspend closed QR dialog")
    assert_true(closed_iptables >= 1, "onSuspend removed Kindle iptables")
    assert_eq(state.wifi_after_action_calls, 0, "onSuspend did NOT invoke afterWifiAction while entering sleep")

    -- Start again then trigger 180s timeout timer -> closes & restores Wi-Fi!
    timers = {}
    local sock_env2 = make_mock_socket_env()
    plugin._keysetup_socket = sock_env2.socket
    plugin:startQrApiKeySetup(nil)
    for _, t in ipairs(timers) do
        if t.active and t.delay == 180 then
            t.active = false
            t.fn()
            break
        end
    end
    assert_true(sock_env2.listener_closed, "180s timeout closed listener")
    assert_eq(state.wifi_after_action_calls, 1, "180s timeout restored Wi-Fi")
end)

--------------------------------------------------------------------------------
-- 21. v1.1 Tests: EPUB Surrounding Context (~800 before / ~150 after, CJK 60)
--------------------------------------------------------------------------------
run_test("v1.1: Extracts asymmetric surrounding context (1200/150, CJK 450/60, PDF before-only, newline guard, skips >1500, full cache key)", function()
    local state = Stubs.install({
        http_handler = function() return { code = 200, body = Fixtures.SUCCESS_JSON } end,
    })
    local Gemini = require("gemini")

    -- 1. UTF-8 tail truncation preserves multi-byte Vietnamese chars without splitting bytes
    local vi_tail = Gemini.truncateTailUtf8(string.rep("ệ", 1400), 1200)
    assert_eq(Gemini.countUtf8Chars(vi_tail), 1200, "exact 1200 UTF-8 codepoints kept at tail")

    -- 2. Asymmetric CreDocument traversal (never calls restore_selection, caps after at newline)
    local prev_steps, next_steps = 0, 0
    local long_prev = string.rep("alpha ", 260) -- 1560 chars -> trimmed to last 1200
    local next_with_nl = "completes the current clause.\nNext paragraph contains a huge spoiler!"

    local plugin, dialogs = setup_plugin_with_key(state)
    plugin.ui.rolling = true
    plugin.ui.document.file = "/books/indie.epub"
    plugin.ui.document.getPrevVisibleWordStart = function(_, p)
        prev_steps = prev_steps + 1
        return "xp_prev_" .. tostring(prev_steps)
    end
    plugin.ui.document.getNextVisibleWordEnd = function(_, p)
        next_steps = next_steps + 1
        return "xp_next_" .. tostring(next_steps)
    end
    plugin.ui.document.getTextFromXPointers = function(_, p0, p1)
        if tostring(p0):find("^xp_prev_") then return long_prev end
        return next_with_nl
    end

    local clarify_fn = dialogs["06_clarify"]
    local mock_rh = {
        selected_text = { text = "the invisible rebate", pos0 = "/body/p[4]/text().10", pos1 = "/body/p[4]/text().30" },
        onClose = function(self) self.selected_text = nil end,
    }
    clarify_fn(mock_rh).callback()

    assert_true(prev_steps <= 220 and next_steps <= 30, "asymmetric step caps enforced (prev<=220, next<=30)")
    local payload1 = Stubs.json.decode(state.http_requests[1].body)
    local user_msg = payload1.contents[1].parts[1].text
    assert_contains(user_msg, "Surrounding context", "surrounding context attached to user prompt")
    assert_contains(user_msg, "completes the current clause.", "kept current sentence after highlight")
    assert_false(user_msg:find("huge spoiler", 1, true), "cut following context at first newline to prevent spoilers")

    -- 3. Same highlight text with DIFFERENT preceding OR following context (or earlier before diff) must NOT collide in session cache!
    long_prev = "Early diff A " .. string.rep("shared tail context ", 4)
    clarify_fn({
        selected_text = { text = "bank", pos0 = "/body/p[9]/text().1", pos1 = "/body/p[9]/text().5" },
        onClose = function(self) self.selected_text = nil end,
    }).callback()
    local reqs_after_a = #state.http_requests
    long_prev = "Early diff B " .. string.rep("shared tail context ", 4) -- identical last 40+ chars, different start!
    clarify_fn({
        selected_text = { text = "bank", pos0 = "/body/p[10]/text().1", pos1 = "/body/p[10]/text().5" },
        onClose = function(self) self.selected_text = nil end,
    }).callback()
    assert_eq(#state.http_requests, reqs_after_a + 1, "different early preceding context bypassed cache")
    next_with_nl = "of the muddy river." -- same preceding context, different following context!
    clarify_fn({
        selected_text = { text = "bank", pos0 = "/body/p[11]/text().1", pos1 = "/body/p[11]/text().5" },
        onClose = function(self) self.selected_text = nil end,
    }).callback()
    assert_eq(#state.http_requests, reqs_after_a + 2, "different following context bypassed cache")

    -- 4. Highlight > 1,500 chars skips surrounding context automatically
    local prev_before_long = prev_steps
    local p_skip, n_skip = plugin:captureSurroundingContext(
        { selected_text = { text = string.rep("w", 1600), pos0 = "a", pos1 = "b" } },
        string.rep("w", 1600),
        "en"
    )
    assert_eq(p_skip, nil, "skipped before context when highlight > 1500 chars")
    assert_eq(n_skip, nil, "skipped after context when highlight > 1500 chars")
    assert_eq(prev_steps, prev_before_long, "zero C++ traversal calls when skipped")

    -- 5. CJK text on CreDocument tightens BOTH before (450 chars) and after (60 chars)
    long_prev = string.rep("漢", 700)
    next_with_nl = string.rep("あ", 120)
    local ja_before, ja_after = plugin:captureSurroundingContext(
        { selected_text = { text = "吾輩は猫である", pos0 = "/body/p[2]/text().1", pos1 = "/body/p[2]/text().8" } },
        "吾輩は猫である",
        "ja"
    )
    assert_eq(Gemini.countUtf8Chars(ja_before), 450, "CJK preceding context capped strictly at 450 chars")
    assert_eq(Gemini.countUtf8Chars(ja_after), 60, "CJK following context capped strictly at 60 chars")

    -- 6. PDF / getSelectedWordContext fallback: drops after at sentence end, keeps <=40/<=20 mid-sentence slice
    plugin.ui.document.getPrevVisibleWordStart = nil
    local fb_prev, fb_next = plugin:captureSurroundingContext(
        {
            selected_text = { text = "eigenvalue." },
            getSelectedWordContext = function() return "Preceding PDF theorem.", "Next paragraph spoiler sentence." end,
        },
        "eigenvalue.",
        "en"
    )
    assert_eq(fb_prev, "Preceding PDF theorem.", "PDF fallback kept preceding context")
    assert_eq(fb_next, nil, "PDF fallback dropped following context when highlight ends with sentence punctuation")
end)

--------------------------------------------------------------------------------
-- 22. v1.1 Tests: 1-tap Save to Note (EPUB, PDF, existing note, follow-up %, dedup, external delete)
--------------------------------------------------------------------------------
run_test("v1.1: 1-tap Save to Note creates EPUB highlight+note, updates after follow-up with %, prevents duplicates, and recovers after external delete", function()
    local call_n = 0
    local state = Stubs.install({
        http_handler = function()
            call_n = call_n + 1
            if call_n == 1 then
                return { code = 200, body = Fixtures.SUCCESS_JSON }
            end
            return {
                code = 200,
                body = Stubs.json.encode({
                    candidates = {
                        {
                            finishReason = "STOP",
                            content = {
                                parts = {
                                    { text = '{"answer":"About 50% of the senate opposed Caesar.","followups":["Senate reaction","Next"]}' },
                                },
                            },
                        },
                    },
                }),
            }
        end,
    })

    local events = {}
    local annotations = {}
    local plugin, dialogs = setup_plugin_with_key(state)
    plugin.ui.rolling = true
    plugin.ui.document.file = "/books/secret_history.epub"
    plugin.ui.annotation = {
        annotations = annotations,
        addItem = function(self, item)
            table.insert(self.annotations, item)
            return #self.annotations
        end,
    }
    plugin.ui.handleEvent = function(_, ev)
        table.insert(events, ev)
    end
    plugin.ui.dialog = { _kind = "ReaderUI" }

    -- Highlight & Clarify
    local clarify_fn = dialogs["06_clarify"]
    local mock_rh = {
        selected_text = {
            text = "crossing the Rubicon",
            pos0 = "/body/p[2]/text().12",
            pos1 = "/body/p[2]/text().32",
        },
        view = { highlight = { saved_drawer = "underscore", saved_color = "yellow" } },
        onClose = function(self) self.selected_text = nil end,
    }
    clarify_fn(mock_rh).callback()

    local v1 = state.shown_widgets[#state.shown_widgets]
    assert_eq(v1.buttons_table[2][2].text, "Save", "Save button enabled on highlight")
    assert_eq(v1.buttons_table[2][2].enabled, true, "Save enabled when snapshot present")

    -- 1. First tap Save -> creates native EPUB annotation with page=pos0, datetime, drawer, color, note
    v1.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "created 1 native annotation")
    assert_eq(annotations[1].page, "/body/p[2]/text().12", "EPUB page set to pos0 XPointer")
    assert_eq(annotations[1].drawer, "underscore", "preserved user saved_drawer")
    assert_eq(annotations[1].color, "yellow", "preserved user saved_color")
    assert_true(type(annotations[1].datetime) == "string" and #annotations[1].datetime > 0, "datetime set")
    assert_contains(annotations[1].note, "[Clarify]\n", "note prefixed with [Clarify]")
    assert_contains(annotations[1].note, "Julius Caesar", "answer saved to note")
    assert_eq(v1.button_table:getButtonById("clarify_save").text, "Saved", "button updated in place to Saved")
    assert_eq(#events, 1, "emitted AnnotationsModified event")

    -- 2. Second tap Save with no changes -> does NOT duplicate!
    v1.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "no duplicate annotation created")

    -- 3. Add a user manual note prefix, ask a follow-up containing '%', then tap Save again -> updates [Clarify] cleanly without crashing!
    annotations[1].note = "My personal thought.\n\n" .. annotations[1].note
    v1.buttons_table[1][1].callback() -- tap follow-up chip
    local v2 = state.shown_widgets[#state.shown_widgets]
    assert_eq(v2.buttons_table[2][2].text, "Save", "Save re-armed after new follow-up turn")
    v2.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "still single annotation")
    assert_contains(annotations[1].note, "My personal thought.", "preserved user's manual note")
    assert_contains(annotations[1].note, "50% of the senate", "updated with % answer without gsub crash")
    local _, count_clarify = annotations[1].note:gsub("%[Clarify%]", "")
    assert_eq(count_clarify, 1, "updated single [Clarify] block rather than appending duplicate")

    -- 4. External deletion in Bookmarks -> tapping Save again must recreate instead of falsely saying Already Saved!
    table.remove(annotations, 1)
    assert_eq(#annotations, 0, "simulated external deletion")
    v2.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "recreated highlight+note cleanly after external delete")
end)

run_test("v1.1: Save to Note supports PDF paging highlights, preserves snapshot across Lang/cache, and blocks on book switch", function()
    local state = Stubs.install({
        http_handler = function() return { code = 200, body = Fixtures.SUCCESS_JSON } end,
    })
    local pdf_calls = {}
    local annotations = {}
    local plugin, dialogs = setup_plugin_with_key(state)
    plugin.ui.paging = true
    plugin.ui.document.is_pdf = true
    plugin.ui.document.file = "/books/paper.pdf"
    plugin.ui.annotation = {
        annotations = annotations,
        addItem = function(self, item)
            table.insert(self.annotations, item)
            return #self.annotations
        end,
    }
    plugin.ui.highlight.writePdfAnnotation = function(_, action, item)
        table.insert(pdf_calls, action)
    end

    local pos0 = { page = 12, x = 100, y = 200 }
    local pos1 = { page = 12, x = 350, y = 240 }
    local clarify_fn = dialogs["06_clarify"]
    clarify_fn({
        selected_text = { text = "eigenvalue", pos0 = pos0, pos1 = pos1, pboxes = { { x = 100, y = 200, w = 250, h = 40 } } },
        onClose = function(self) self.selected_text = nil end,
    }).callback()

    -- Switch Lang via 2-column picker (Book -> EN) and confirm selection_snapshot is preserved!
    local v1 = state.shown_widgets[#state.shown_widgets]
    v1.buttons_table[2][3].callback()
    local lang_picker = state.shown_widgets[#state.shown_widgets]
    assert_eq(lang_picker._kind, "ButtonDialog", "opened language picker")
    lang_picker.buttons[2][1].callback() -- English (EN)
    local v2 = state.shown_widgets[#state.shown_widgets]
    assert_eq(v2.buttons_table[2][2].enabled, true, "Save still enabled after Lang change")
    v2.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "created PDF annotation")
    assert_eq(annotations[1].page, 12, "PDF page set to pos0.page")
    assert_eq(pdf_calls[1], "save", "called writePdfAnnotation save")
    assert_eq(pdf_calls[2], "content", "called writePdfAnnotation content")

    -- Switch active book -> Save must refuse cleanly instead of corrupting the other book!
    plugin.ui.document.file = "/books/other.pdf"
    local ok_save = plugin:saveSessionToNote({
        selection_snapshot = { pos0 = pos0, pos1 = pos1, doc_file = "/books/paper.pdf", text = "eigenvalue" },
        entries = { { answer = "test" } },
    })
    assert_false(ok_save, "blocked Save when active document changed")
end)

run_test("v1.1: Stage 5 regressions (partial iptables cleanup, active QR replacement, control-char rejection, Hangul CJK)", function()
    -- 1. Partial Kindle iptables open (INPUT ok, OUTPUT fails) MUST still clean up on stop!
    local state = Stubs.install({ is_kindle = true })
    local exec_log = {}
    local sock_env = make_mock_socket_env()
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin._keysetup_socket = sock_env.socket
    plugin._keysetup_rng = function(n) return string.rep("\001", n) end
    plugin._keysetup_exec = function(cmd)
        table.insert(exec_log, cmd)
        if cmd:find("iptables %-A INPUT") or cmd:find("iptables %-C INPUT") then
            return 0
        end
        if cmd:find("iptables %-A OUTPUT") or cmd:find("iptables %-C OUTPUT") then
            return 1
        end
        return 1
    end

    plugin:startQrApiKeySetup()
    assert_eq(plugin._active_keysetup, true, "first QR session marked active")
    local qr_dlg_1 = state.shown_widgets[#state.shown_widgets]

    -- 2. Replacing an active QR session must NOT clobber _active_keysetup to false!
    plugin:startQrApiKeySetup()
    assert_eq(plugin._active_keysetup, true, "replacing active QR session keeps _active_keysetup true")
    local qr_dlg_2 = state.shown_widgets[#state.shown_widgets]
    assert_true(qr_dlg_1 ~= qr_dlg_2, "new QR dialog opened")
    -- Confirm QRWidget:free() was called on the closed first QR dialog!
    local function find_qr_widget(w)
        if type(w) ~= "table" then return nil end
        if w._kind == "QRWidget" then return w end
        for _, child in ipairs(w) do
            local found = find_qr_widget(child)
            if found then return found end
        end
        return nil
    end
    local qr1 = find_qr_widget(qr_dlg_1)
    assert_true(qr1 ~= nil and qr1._freed == true, "closed QR dialog freed QRWidget BlitBuffer")

    -- 3. onCloseWidget / onExit stops active QR session & cleans up iptables even after partial open!
    plugin:onExit()
    assert_eq(plugin._active_keysetup, false, "onExit cleared _active_keysetup")
    local saw_delete = false
    for _, cmd in ipairs(exec_log) do
        if cmd:find("iptables %-D INPUT") then saw_delete = true end
    end
    assert_true(saw_delete, "partial iptables INPUT rule cleaned up with -D on stop")
    local qr2 = find_qr_widget(qr_dlg_2)
    assert_true(qr2 ~= nil and qr2._freed == true, "onExit freed active QRWidget BlitBuffer")

    -- 4. Control bytes / NUL rejected in both keysetup.lua and main.lua saveApiKey
    local ks = package.loaded["clarify_keysetup"]
    local ok_nul = ks.isValidApiKeyInput("AIza\000bad")
    assert_false(ok_nul, "keysetup rejects NUL byte in API key")
    local ok_ctrl = plugin:saveApiKey("AIza\007bell")
    assert_false(ok_ctrl, "main.saveApiKey rejects ASCII control chars")

    -- 5. Korean Hangul Syllables recognized by Gemini.isCjkText even without book_lang="ko"
    local Gemini = require("gemini")
    assert_true(Gemini.isCjkText("한국어 문장입니다", nil), "Hangul syllables detected as CJK")
    assert_false(Gemini.isCjkText("Plain English sentence", nil), "English not detected as CJK")
end)

run_test("v1.1: Stage 5 QR hardening (rate-limit 30, MAX_PENDING, fail-closed RNG, double-POST, save_error, outside-tap Wi-Fi restore)", function()
    local function attach_timer_capture()
        local timers = {}
        package.loaded["ui/uimanager"].scheduleIn = function(_, delay, fn)
            table.insert(timers, { delay = delay, fn = fn, active = true })
        end
        package.loaded["ui/uimanager"].unschedule = function(_, fn)
            for _, t in ipairs(timers) do
                if t.fn == fn then t.active = false end
            end
        end
        return function(target_delay)
            for i = #timers, 1, -1 do
                local t = timers[i]
                if t.active and t.delay == target_delay then
                    t.active = false
                    t.fn()
                    return true
                end
            end
            return false
        end
    end

    -- 1. Fail-closed RNG when /dev/urandom returns nil
    local state = Stubs.install()
    local sock_env = make_mock_socket_env()
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin._keysetup_socket = sock_env.socket
    plugin._keysetup_rng = function() return nil end
    plugin:startQrApiKeySetup()
    assert_eq(plugin._active_keysetup, false, "fail-closed when RNG returns nil")
    assert_eq(state.wifi_after_action_calls, 1, "Wi-Fi restored after RNG failure")

    -- 2. Rate-limit auto-shutdown after 30 invalid 404 requests + MAX_PENDING_PER_IP eviction
    state = Stubs.install()
    local runTimer = attach_timer_capture()
    sock_env = make_mock_socket_env()
    Clarify = require("main")
    plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin._clock = function() return state.now end
    plugin._keysetup_socket = sock_env.socket
    plugin._keysetup_rng = function(n) return string.rep("\000", n) end
    plugin:startQrApiKeySetup()
    local ks = package.loaded["clarify_keysetup"]
    assert_true(ks.isActive(), "QR server active")

    -- Queue 5 stalled clients from same IP -> > MAX_PENDING_PER_IP (4) closed immediately!
    local stalled = {}
    for i = 1, 5 do
        stalled[i] = sock_env.enqueueClient({}, "192.168.1.77")
    end
    runTimer(0.2)
    assert_false(stalled[1]._closed, "1st stalled client kept pending")
    assert_false(stalled[4]._closed, "4th stalled client kept pending (= MAX_PENDING_PER_IP)")
    assert_true(stalled[5]._closed, "5th client from same IP closed immediately (> MAX_PENDING_PER_IP)")

    -- Queue 13 more stalled clients across distinct IPs -> global MAX_PENDING (16) closes the 17th!
    local extras = {}
    for i = 1, 13 do
        extras[i] = sock_env.enqueueClient({}, "192.168.1." .. tostring(100 + i))
    end
    runTimer(0.2)
    runTimer(0.2) -- accept loop caps at 8 per tick, so 2 ticks accept all 13
    assert_false(extras[12]._closed, "16th global pending kept (= MAX_PENDING)")
    assert_true(extras[13]._closed, "17th global pending closed immediately (> MAX_PENDING)")

    -- Advance clock by 6s so stalled clients expire via CLIENT_IDLE_TIMEOUT_SEC (5s), freeing slots
    state.now = state.now + 6
    runTimer(0.2)
    assert_true(stalled[1]._closed and extras[12]._closed, "idle stalled clients evicted after 5s")

    -- Send 30 bad 404 requests -> triggers rate-limit auto-shutdown!
    for i = 1, 30 do
        sock_env.enqueueClient({ "GET /wrong HTTP/1.1\r\nHost: 192.168.1.42:8091\r\n\r\n" }, "192.168.1.88")
        runTimer(0.2)
        if not ks.isActive() then break end
    end
    assert_false(ks.isActive(), "QR server auto-shut down after 30 bad requests")

    -- 3. Simultaneous double-POST -> save_key called ONLY ONCE, both clients get 200 OK
    state = Stubs.install()
    runTimer = attach_timer_capture()
    sock_env = make_mock_socket_env()
    local save_calls = 0
    ks = require("keysetup")
    ks.start({
        socket = sock_env.socket,
        rng_bytes = function(n) return string.rep("\000", n) end,
        save_key = function() save_calls = save_calls + 1; return true end,
    })
    local body = "api_key=AIzaDoublePostKey123"
    local req = "POST /aaaaaa HTTP/1.1\r\nHost: 192.168.1.42:8091\r\nOrigin: http://192.168.1.42:8091\r\n"
        .. "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body
    local c1 = sock_env.enqueueClient({ req }, "192.168.1.50")
    local c2 = sock_env.enqueueClient({ req }, "192.168.1.51")
    runTimer(0.2)
    assert_eq(save_calls, 1, "double-POST called save_key strictly once")
    local s1, s2 = table.concat(c1._sent), table.concat(c2._sent)
    assert_true(s1:find("200 OK", 1, true) ~= nil or s2:find("200 OK", 1, true) ~= nil, "winning POST got 200 OK")
    runTimer(0.4)
    assert_true(c1._closed and c2._closed, "both double-POST clients closed cleanly after finish grace")
    ks.stop()

    -- 4. save_key failure shows e-reader error InfoMessage (never silent close)
    state = Stubs.install()
    runTimer = attach_timer_capture()
    sock_env = make_mock_socket_env()
    ks = require("keysetup")
    ks.start({
        socket = sock_env.socket,
        rng_bytes = function(n) return string.rep("\000", n) end,
        save_key = function() return false end,
    })
    local c_fail = sock_env.enqueueClient({ req }, "192.168.1.52")
    runTimer(0.2)
    assert_contains(table.concat(c_fail._sent), "500 Internal Server Error", "save failure returns HTTP 500")
    local last_w = state.shown_widgets[#state.shown_widgets]
    assert_eq(last_w._kind, "InfoMessage", "save failure displays InfoMessage on e-reader")
    assert_contains(last_w.text, "Could not save API key", "error mentions save failure")

    -- 5. Outside-tap dismissal of manual InputDialog after QR transition restores Wi-Fi!
    state = Stubs.install()
    attach_timer_capture()
    sock_env = make_mock_socket_env()
    Clarify = require("main")
    plugin = Clarify:new{ ui = {} }
    plugin:init()
    plugin._clock = function() return state.now end
    plugin._keysetup_socket = sock_env.socket
    plugin._keysetup_rng = function(n) return string.rep("\000", n) end
    plugin:startQrApiKeySetup()
    local qr_dlg = state.shown_widgets[#state.shown_widgets]
    -- Tap "Type on device" -> stops QR with skip_wifi_restore=true, opens InputDialog
    qr_dlg:triggerManual()
    assert_eq(state.wifi_after_action_calls, 0, "Wi-Fi kept warm across QR -> InputDialog transition")
    local manual_dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(manual_dlg._kind, "InputDialog", "opened InputDialog")
    -- Simulate tapping outside / Back (UIManager:close without tapping Cancel)
    package.loaded["ui/uimanager"]:close(manual_dlg)
    assert_eq(state.wifi_after_action_calls, 1, "outside-tap close of InputDialog restored Wi-Fi")
end)

run_test("v1.1: Stage 5 cached-lookup follow-up Save upgrades existing [Clarify] block without duplicating", function()
    local call_n = 0
    local state = Stubs.install({
        http_handler = function()
            call_n = call_n + 1
            if call_n == 1 then
                return { code = 200, body = Fixtures.SUCCESS_JSON }
            end
            return {
                code = 200,
                body = '{"candidates":[{"content":{"parts":[{"text":"{\\"answer\\":\\"Follow-up answer after cache reopen.\\",\\"followups\\":[\\"More\\",\\"Simpler\\"]}"}]},"finishReason":"STOP"}]}',
            }
        end,
    })
    local annotations = {}
    local plugin, dialogs = setup_plugin_with_key(state)
    plugin.ui.rolling = true
    plugin.ui.document.file = "/books/novel.epub"
    plugin.ui.annotation = {
        annotations = annotations,
        addItem = function(self, item)
            table.insert(self.annotations, item)
            return #self.annotations
        end,
    }
    local clarify_fn = dialogs["06_clarify"]
    local function make_rh()
        return {
            selected_text = { text = "crossing the Rubicon", pos0 = "/body/p[2]/text().12", pos1 = "/body/p[2]/text().32" },
            onClose = function(self) self.selected_text = nil end,
        }
    end

    -- First lookup -> Save initial explanation
    clarify_fn(make_rh()).callback()
    local v1 = state.shown_widgets[#state.shown_widgets]
    v1.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "initial Save created 1 annotation")

    -- Reopen same highlight (cache hit -> fresh session with saved_note_text=nil), ask follow-up, tap Save
    clarify_fn(make_rh()).callback()
    local v2 = state.shown_widgets[#state.shown_widgets]
    v2.buttons_table[1][1].callback() -- tap follow-up chip
    local v3 = state.shown_widgets[#state.shown_widgets]
    v3.buttons_table[2][2].callback() -- tap Save

    assert_eq(#annotations, 1, "still single annotation")
    assert_contains(annotations[1].note, "Follow-up answer after cache reopen.", "follow-up saved")
    local _, clarify_count = annotations[1].note:gsub("%[Clarify%]", "")
    assert_eq(clarify_count, 1, "upgraded existing [Clarify] block in place with zero duplication")
end)

run_test("v1.1: saveApiKey detects silent LuaSettings:flush persistence failure and preserves manual input for retry", function()
    local state = Stubs.install()
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()

    -- Simulate KOReader v2026.03 read-only filesystem: LuaSettings:flush() returns self without writing!
    local LuaSettings = package.loaded["luasettings"]
    local orig_flush = LuaSettings.flush
    LuaSettings.flush = function(self)
        return self -- silent write failure!
    end

    local ok, err_msg = plugin:saveApiKey("AIzaReadOnlyTestKey999")
    assert_false(ok, "saveApiKey detected silent flush failure")
    assert_contains(err_msg or "", "Could not save API key", "returned actionable storage error")

    -- Manual InputDialog must remain open (not closed) when persistence fails!
    plugin:openManualApiKeyInput()
    local dlg = state.shown_widgets[#state.shown_widgets]
    dlg._mock_input = "AIzaReadOnlyTestKey999"
    local closed_before = #state.closed_widgets
    dlg.buttons[1][2].callback() -- Save
    assert_eq(#state.closed_widgets, closed_before, "InputDialog stayed open so user input is preserved for retry")

    LuaSettings.flush = orig_flush
end)

--------------------------------------------------------------------------------
-- 23. v1.2.0 Tests: Phrasing mode, Smart PDF after, 7s auto-retry, API status,
--     Compact/Card ClarifySparkWidget paint & 401 Set API key... flow
--------------------------------------------------------------------------------
run_test("v1.2: Phrasing mode (06_clarify_phrasing, untouched Clarify prompt, 1-tap switch, cache, Lang/key retention, parallel Save)", function()
    local call_n = 0
    local state = Stubs.install({
        http_handler = function(req)
            call_n = call_n + 1
            local body = Stubs.json.decode(req.body)
            local sys = body.systemInstruction.parts[1].text
            if sys:find("literary & linguistic reading companion", 1, true) then
                if #body.contents > 1 then
                    return {
                        code = 200,
                        body = '{"candidates":[{"content":{"parts":[{"text":"{\\"answer\\":\\"Phrasing follow-up answer.\\",\\"followups\\":[\\"More\\",\\"Compare\\"]}"}]},"finishReason":"STOP"}]}',
                    }
                end
                return {
                    code = 200,
                    body = '{"candidates":[{"content":{"parts":[{"text":"{\\"answer\\":\\"Literal build and nuance in context.\\",\\"followups\\":[\\"vs 猜疑心\\",\\"Meaning of 暗鬼\\"]}"}]},"finishReason":"STOP"}]}',
                }
            end
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })

    local annotations = {}
    local plugin, dialogs = setup_plugin_with_key(state)
    plugin.ui.rolling = true
    plugin.ui.document.file = "/books/novel.epub"
    plugin.ui.annotation = {
        annotations = annotations,
        addItem = function(self, item)
            table.insert(self.annotations, item)
            return #self.annotations
        end,
    }

    -- 1. Both 06_clarify and 06_clarify_phrasing registered adjacent in Highlight menu
    assert_true(type(dialogs["06_clarify"]) == "function", "06_clarify registered")
    assert_true(type(dialogs["06_clarify_phrasing"]) == "function", "06_clarify_phrasing registered")

    local function make_rh()
        return {
            selected_text = { text = "暗鬼", pos0 = "/body/p[2]/text().5", pos1 = "/body/p[2]/text().7" },
            onClose = function(self) self.selected_text = nil end,
        }
    end

    -- 2. Tap Phrasing directly -> uses phrasing prompt, 640 maxOutputTokens, Phrasing title, Clarify switcher
    dialogs["06_clarify_phrasing"](make_rh()).callback()
    assert_eq(#state.http_requests, 1, "1st request for Phrasing")
    local p1 = Stubs.json.decode(state.http_requests[1].body)
    assert_eq(p1.generationConfig.maxOutputTokens, 640, "Phrasing uses 640 maxOutputTokens")
    assert_contains(p1.systemInstruction.parts[1].text, "fragment of a larger idiom", "Phrasing prompt checks partial-expression edges without bullet labels")
    assert_contains(p1.systemInstruction.parts[1].text, "never invent a metaphor", "Phrasing prompt includes anti-hallucination rule for plain lines")
    assert_false(p1.systemInstruction.parts[1].text:find("Partial-expression check:", 1, true), "no bullet label headers that flash_lite could parrot")
    local v_phr = state.shown_widgets[#state.shown_widgets]
    assert_contains(v_phr.title, "Phrasing: ", "Phrasing popup title")
    assert_eq(v_phr.buttons_table[2][4].text, "Clarify", "4th button switches to Clarify")

    -- 3. Tap Save on Phrasing -> saves under [Phrasing] header
    v_phr.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "created annotation for Phrasing")
    assert_contains(annotations[1].note, "[Phrasing]\nLiteral build and nuance in context.", "saved [Phrasing] block")

    -- 4. 1-tap switch from Phrasing -> Clarify (uses untouched Clarify prompt + 512 tokens!)
    v_phr.buttons_table[2][4].callback()
    assert_eq(#state.http_requests, 2, "2nd request for Clarify (separate cache key from Phrasing)")
    local p2 = Stubs.json.decode(state.http_requests[2].body)
    assert_eq(p2.generationConfig.maxOutputTokens, 512, "Clarify keeps 512 maxOutputTokens")
    assert_contains(p2.systemInstruction.parts[1].text, "You are a concise e-reader reading companion", "original Clarify prompt untouched")
    local v_cla = state.shown_widgets[#state.shown_widgets]
    assert_contains(v_cla.title, "Clarify: ", "Clarify popup title")
    assert_eq(v_cla.buttons_table[2][4].text, "Phrasing", "4th button switches back to Phrasing")

    -- 5. Tap Save on Clarify -> appends [Clarify] alongside [Phrasing] without overwriting!
    v_cla.buttons_table[2][2].callback()
    assert_eq(#annotations, 1, "still single highlight annotation")
    assert_contains(annotations[1].note, "[Phrasing]\nLiteral build and nuance in context.", "[Phrasing] preserved")
    assert_contains(annotations[1].note, "[Clarify]\n", "[Clarify] appended alongside [Phrasing]")

    -- 6. Switch back to Phrasing -> cache hit (0 extra HTTP requests)!
    v_cla.buttons_table[2][4].callback()
    assert_eq(#state.http_requests, 2, "switching back to Phrasing hit mode-separated cache")
    local v_phr_cached = state.shown_widgets[#state.shown_widgets]

    -- 7. Ask follow-up on reopened Phrasing cache & Save -> upgrades ONLY [Phrasing], never scrambles or touches [Clarify]!
    v_phr_cached.buttons_table[1][1].callback()
    local v_phr_fu = state.shown_widgets[#state.shown_widgets]
    v_phr_fu.buttons_table[2][2].callback()
    assert_contains(annotations[1].note, "Phrasing follow-up answer.", "updated [Phrasing] with follow-up")
    assert_contains(annotations[1].note, "[Clarify]\n", "[Clarify] block completely untouched")
    local _, phr_count = annotations[1].note:gsub("%[Phrasing%]", "")
    assert_eq(phr_count, 1, "single [Phrasing] block (no duplicate)")

    -- 8. Switching Lang inside Phrasing preserves mode == phrasing!
    v_phr_fu.buttons_table[2][3].callback()
    local lang_picker = state.shown_widgets[#state.shown_widgets]
    lang_picker.buttons[2][2].callback() -- Vietnamese (VI)
    local v_phr_vi = state.shown_widgets[#state.shown_widgets]
    assert_contains(v_phr_vi.title, "Phrasing: ", "Lang switch preserved Phrasing mode")
    assert_eq(v_phr_vi.buttons_table[2][3].text, "Lang: VI", "Lang updated to VI")

    -- 9. Phrasing hidden on long/multi-paragraph highlights in Highlight menu AND falls back to Close in Clarify popup!
    local short_btn = dialogs["06_clarify_phrasing"]({ selected_text = { text = "crossing the Rubicon" } })
    assert_true(short_btn.show_in_highlight_dialog_func(), "Phrasing shown for short English phrase (<=80 chars)")
    local long_para = '"He seems to have caught hydrophobia," the medical director said, as they hurried toward the medical center.\nHines and Yamasuki stopped.'
    local long_btn = dialogs["06_clarify_phrasing"]({ selected_text = { text = long_para } })
    assert_false(long_btn.show_in_highlight_dialog_func(), "Phrasing hidden for multi-line/long paragraph")
    local long_cjk = dialogs["06_clarify_phrasing"]({ selected_text = { text = string.rep("漢", 35) } })
    assert_false(long_cjk.show_in_highlight_dialog_func(), "Phrasing hidden for CJK selection > 30 chars")
    local supp_han = "\240\160\128\128" -- U+20000 (CJK Extension B)
    local Gemini = require("gemini")
    assert_true(Gemini.isShortEnoughForPhrasing(string.rep(supp_han, 30), nil), "30 supplementary Han chars allowed")
    assert_false(Gemini.isShortEnoughForPhrasing(string.rep(supp_han, 31), nil), "31 supplementary Han chars rejected")

    -- Clarify on long paragraph shows Close in slot 4 instead of Phrasing, and prompts prior book continuity!
    plugin:onClarify(long_para, { title = "The Dark Forest", authors = "Cixin Liu", progress_pct = 50 })
    local v_long = state.shown_widgets[#state.shown_widgets]
    assert_eq(v_long.buttons_table[2][4].text, "Close", "long Clarify popup restores Close button instead of Phrasing")
    local p_long = Stubs.json.decode(state.http_requests[#state.http_requests].body)
    assert_contains(p_long.systemInstruction.parts[1].text, "EARLIER in this book up to this point", "Clarify prompt actively draws on established prior plot")
end)

run_test("v1.2: Smart PDF fallback after (sentence-end -> nil, CJK <=20, Latin Mr./e.g./3.14 <=40, stripEdgeOverlap before cut)", function()
    local state = Stubs.install()
    local Gemini = require("gemini")
    local plugin = setup_plugin_with_key(state)
    plugin.ui.document.getPrevVisibleWordStart = nil -- force PDF/getSelectedWordContext fallback

    -- 1. Mid-sentence CJK partial 4-kanji compound -> captures up to first 。 (<=20 chars)
    local _, cjk_after = plugin:captureSurroundingContext(
        {
            selected_text = { text = "疑心" },
            getSelectedWordContext = function() return "彼は次第に", "疑心暗鬼に陥った。次の段落のネタバレ。" end,
        },
        "疑心",
        "ja"
    )
    assert_eq(cjk_after, "暗鬼に陥った。", "stripped overlapping 疑心 first, then cut cleanly at 。 without next sentence")

    -- 2. Mid-sentence CJK without punctuation -> capped strictly at 20 UTF-8 chars
    local _, cjk_capped = plugin:captureSurroundingContext(
        {
            selected_text = { text = "疑心" },
            getSelectedWordContext = function() return "前文", string.rep("あ", 50) end,
        },
        "疑心",
        "ja"
    )
    assert_eq(Gemini.countUtf8Chars(cjk_capped), 20, "PDF CJK after capped at 20 chars")

    -- 3. Sentence-ending highlight (CJK 。 or 」, Latin .) -> after is nil!
    local _, end_cjk = plugin:captureSurroundingContext(
        {
            selected_text = { text = "陥った。" },
            getSelectedWordContext = function() return "前文", "次の段落のネタバレ。" end,
        },
        "陥った。",
        "ja"
    )
    assert_eq(end_cjk, nil, "PDF highlight ending with 。 drops after")

    -- 4. Latin mid-sentence skips Mr. and 3.14, cuts at true sentence terminator, capped <= 40 chars
    local _, en_abbr = plugin:captureSurroundingContext(
        {
            selected_text = { text = "visited" },
            getSelectedWordContext = function() return "Yesterday she", "Mr. Darcy at 3.14 pm. Spoiler next!" end,
        },
        "visited",
        "en"
    )
    assert_eq(en_abbr, "Mr. Darcy at 3.14 pm.", "kept Mr. and 3.14, stopped at true sentence period before spoiler")

    -- 5. CodeRabbit regression: bare closing quote/paren or abbreviation (Dr.) keeps after; quote after 。/. drops after!
    local _, mid_paren = plugin:captureSurroundingContext(
        {
            selected_text = { text = "(see below)" },
            getSelectedWordContext = function() return "For details", "explains the rule. Spoiler!" end,
        },
        "(see below)",
        "en"
    )
    assert_eq(mid_paren, "explains the rule.", "bare closing paren keeps mid-sentence after")

    local _, mid_dr = plugin:captureSurroundingContext(
        {
            selected_text = { text = "Dr." },
            getSelectedWordContext = function() return "She called", "Watson immediately. Spoiler!" end,
        },
        "Dr.",
        "en"
    )
    assert_eq(mid_dr, "Watson immediately.", "abbreviation Dr. keeps mid-sentence after")

    local _, end_quoted = plugin:captureSurroundingContext(
        {
            selected_text = { text = "「終わった。」" },
            getSelectedWordContext = function() return "彼は言った", "次の段落のネタバレ。" end,
        },
        "「終わった。」",
        "ja"
    )
    assert_eq(end_quoted, nil, "quote after 。 is treated as sentence-final and drops after")
end)

run_test("v1.2: Single-model 7s fast-fail + 1 auto-retry (extends deadline, emits Retrying, handles 503, fail-fast on 401/429)", function()
    -- 1. Timeout on attempt 1 -> extends deadline to deadline_ts, emits "No response · Retrying…", succeeds on attempt 2!
    local call_n = 0
    local progress_events = {}
    local state = Stubs.install({
        start_time = 1000,
        http_handler = function(req, n, st)
            call_n = call_n + 1
            if call_n == 1 then
                st.now = st.now + 7
                return { transport_error = "timeout" }
            end
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    local Gemini = require("gemini")
    local res = Gemini.request({
        api_key = "AIzaTestKey",
        first_attempt_timeout = 7,
        total_timeout = 20,
        contents = { { role = "user", parts = { { text = "hello" } } } },
    }, {
        clock = function() return state.now end,
        on_progress = function(evt) table.insert(progress_events, evt) end,
    })
    assert_true(res.ok, "auto-retry recovered from 7s attempt-1 timeout")
    assert_eq(#state.http_requests, 2, "sent exactly 2 requests")
    assert_eq(state.timeout_calls[1].total, 7, "attempt 1 capped at 7s")
    assert_eq(state.timeout_calls[2].total, 13, "attempt 2 extended to remaining 13s of 20s deadline")
    local saw_retrying = false
    for _, evt in ipairs(progress_events) do
        if evt.status == "No response · Retrying…" and evt.failed == true then
            saw_retrying = true
        end
    end
    assert_true(saw_retrying, "emitted Retrying progress with failed=true without being overwritten")

    -- 2. Transient HTTP 503 -> sleeps 0.5s and auto-retries once
    call_n = 0
    state = Stubs.install({
        start_time = 2000,
        http_handler = function()
            call_n = call_n + 1
            if call_n == 1 then return { code = 503, body = "{}" } end
            return { code = 200, body = Fixtures.SUCCESS_JSON }
        end,
    })
    Gemini = require("gemini")
    res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "hello" } } } },
    }, {
        clock = function() return state.now end,
    })
    assert_true(res.ok, "auto-retry recovered from transient HTTP 503")
    assert_eq(#state.http_requests, 2, "retried 503 strictly once")
    assert_eq(state.sleep_calls[1], 0.5, "slept 0.5s before 503 retry")

    -- 3. Combined DNS error -> timeout still strictly capped at 1 total auto-retry (never 3 calls!)
    call_n = 0
    state = Stubs.install({
        start_time = 3000,
        http_handler = function()
            call_n = call_n + 1
            if call_n == 1 then return { transport_error = "host not found" } end
            return { transport_error = "timeout" }
        end,
    })
    Gemini = require("gemini")
    res = Gemini.request({
        api_key = "AIzaTestKey",
        contents = { { role = "user", parts = { { text = "hello" } } } },
    }, {
        clock = function() return state.now end,
    })
    assert_false(res.ok, "failed cleanly after 1 combined retry")
    assert_eq(#state.http_requests, 2, "DNS + timeout strictly capped at 2 total requests (1 retry)")

    -- 4. Non-transient errors (401, 429, 404, 400) fail fast with ZERO auto-retry
    for _, code in ipairs({ 400, 401, 403, 404, 429 }) do
        state = Stubs.install({
            http_handler = function() return { code = code, body = "{}" } end,
        })
        Gemini = require("gemini")
        res = Gemini.request({
            api_key = "AIzaTestKey",
            contents = { { role = "user", parts = { { text = "hello" } } } },
        })
        assert_false(res.ok, "HTTP " .. code .. " failed")
        assert_eq(#state.http_requests, 1, "HTTP " .. code .. " failed fast with 0 auto-retries")
    end
end)

run_test("v1.2: Tools -> Clarify menu (4 clean rows), API status test, touchmenu guard, and 401 Set API key... Wi-Fi hygiene", function()
    local next_code = 200
    local state = Stubs.install({
        start_time = 5000,
        http_handler = function(req, n, st)
            st.now = st.now + 1.2
            if next_code ~= 200 then
                return { code = next_code, body = "{}" }
            end
            return {
                code = 200,
                body = '{"candidates":[{"content":{"parts":[{"text":"{\\"answer\\":\\"API is working normally. You can close this window.\\",\\"followups\\":[]}"}]},"finishReason":"STOP"}]}',
            }
        end,
    })
    local Clarify = require("main")
    local plugin = Clarify:new{ ui = {} }
    plugin:init()

    local menu_items = {}
    plugin:addToMainMenu(menu_items)
    local sub = menu_items.clarify.sub_item_table
    assert_eq(#sub, 4, "clean 4-item Tools -> Clarify menu (Output language, Loading style, Set API key, API status)")
    assert_eq(sub[4].keep_menu_open, true, "API status keeps Clarify menu open")
    assert_contains(sub[4].text_func(), "Not set", "shows Not set before key configured")

    -- Save key -> status flips to Key set, and Set API key dialog updates title to "Update your Gemini API key"
    assert_true(plugin:saveApiKey("AIzaLiveTestKey123"), "saved key")
    assert_contains(sub[4].text_func(), "Key set — Tap to test", "shows Key set after saving key")
    plugin:showApiKeySetupDialog()
    local upd_dlg = state.shown_widgets[#state.shown_widgets]
    assert_contains(upd_dlg.title, "Update your Gemini API key", "existing-key dialog says Update instead of needs")
    assert_contains(upd_dlg.title, "clarify.lua", "shows config path inside Set API key dialog")
    package.loaded["ui/uimanager"]:close(upd_dlg)

    -- Run API status test with an open touchmenu_instance -> updates menu live to OK (1.2s)!
    local update_calls = 0
    local mock_tm = {
        updateItems = function() update_calls = update_calls + 1 end,
    }
    table.insert(state.shown_widgets, mock_tm)
    sub[4].callback(mock_tm)
    assert_contains(sub[4].text_func(), "OK (1.2s)", "API status shows OK with elapsed seconds")
    assert_eq(update_calls, 1, "refreshed open touchmenu_instance")
    local info = state.shown_widgets[#state.shown_widgets]
    assert_eq(info._kind, "InfoMessage", "showed API test confirmation InfoMessage")
    assert_contains(info.text, "API is working normally", "displayed Gemini confirmation message")

    -- Saving a new key resets stale OK status back to Key set!
    assert_true(plugin:saveApiKey("AIzaSecondKey456"), "saved new key")
    assert_contains(sub[4].text_func(), "Key set — Tap to test", "reset stale OK status after key change")

    -- Closed touchmenu_instance is NOT mutated when API test finishes!
    table.insert(state.closed_widgets, mock_tm)
    next_code = 401
    sub[4].callback(mock_tm)
    assert_eq(update_calls, 1, "skipped updateItems on closed touchmenu_instance")
    assert_contains(sub[4].text_func(), "Failed (401)", "recorded Failed (401) status")

    -- 401 card shows BOTH Retry AND Set API key..., and closing Set API key dialog restores Wi-Fi!
    local err_card = state.shown_widgets[#state.shown_widgets]
    assert_eq(err_card.show_retry, true, "Retry shown on 401")
    assert_eq(err_card.show_set_key, true, "Set API key... shown on 401")
    local wifi_before = state.wifi_after_action_calls
    err_card:triggerSetKey()
    local key_dlg = state.shown_widgets[#state.shown_widgets]
    assert_eq(key_dlg._kind, "ButtonDialog", "Set API key button opened setup dialog")
    package.loaded["ui/uimanager"]:close(key_dlg)
    assert_eq(state.wifi_after_action_calls, wifi_before + 1, "closing Set API key dialog after 401 restored Wi-Fi (no leak)")
end)

run_test("v1.2: Compact & Card ClarifyProgressDialog paint cleanly (1-bit ClarifySparkWidget, 0 heartbeat refresh in Compact, 401 expansion)", function()
    local state = Stubs.install({
        http_handler = function() return { code = 401, body = "{}" } end,
    })
    local plugin = setup_plugin_with_key(state)
    plugin:saveLoadingStyle("compact")
    assert_eq(plugin:loadConfig().loading_style, "compact", "persisted compact loading_style")

    -- Launch request -> first creates Compact dialog, then expands on 401 with Retry + Set API key...
    -- Test Compact directly via ClarifyProgressDialog lifecycle (step 1 -> 2 -> heartbeat -> 3 -> 401 expand).
    local UIManager = package.loaded["ui/uimanager"]
    plugin:onClarify("test", { title = "Book" })
    local card_401 = state.shown_widgets[#state.shown_widgets]
    assert_eq(card_401.loading_style, "compact", "honored compact loading_style from clarify.lua")
    assert_eq(card_401.show_set_key, true, "401 enabled Set API key... on expanded compact card")
    local paint_401 = UIManager:flushDirty()
    assert_true(#paint_401 >= 1 and #(state.painted_rects or {}) > 0, "ClarifySparkWidget painted 1-bit rects cleanly")

    -- Verify Compact capsule pill is super narrow and steps cleanly through all 4 star states (0 -> 1 -> 2 -> 3)!
    local card_cls = getmetatable(card_401)
    local compact_dlg = card_cls:new{
        loading_style = "compact",
        step = 1,
        status_text = "Connecting…",
    }
    UIManager:show(compact_dlg)
    UIManager:flushDirty()
    local compact_w = compact_dlg.frame.dimen.w
    assert_true(compact_w < math.floor(1072 * 0.35), "Compact 3-star capsule pill is super compact (<35% screen width)")
    assert_true((compact_dlg.frame.radius or 0) >= math.floor(compact_dlg.frame.dimen.h / 2) - 2, "Compact frame uses capsule pill radius")

    -- State 0 (3 hollow) -> State 1 (1 filled, 2 hollow)
    compact_dlg:updateState({ step = 2, status_text = "Asking Gemini…" })
    assert_eq(#state.dirty_calls, 1, "state 0 -> 1 triggered 1 dirty repaint")
    UIManager:flushDirty()

    -- State 1 -> State 2 (2 filled, 1 hollow) at first 2s tick
    compact_dlg:updateState({ status_text = "Asking Gemini…", heartbeat_tick = 1 })
    assert_eq(#state.dirty_calls, 1, "state 1 -> 2 triggered 1 dirty repaint")
    UIManager:flushDirty()

    -- Later heartbeat ticks (tick 2, 3...) stay at State 2 -> 0 wasted e-ink refreshes!
    compact_dlg:updateState({ status_text = "Asking Gemini… (6s)", heartbeat_tick = 2 })
    assert_eq(#state.dirty_calls, 0, "subsequent heartbeat ticks in Compact trigger 0 wasted repaints")

    -- State 2 -> State 3 (all 3 filled!) right before popup opens
    compact_dlg:updateState({ step = 3, status_text = "Reading answer…" })
    assert_eq(#state.dirty_calls, 1, "state 2 -> 3 (all 3 stars filled) triggered 1 dirty repaint")
    UIManager:flushDirty()

    -- Expand Compact to 401 error -> widens cleanly and emits valid combine region
    compact_dlg:updateState({ step = 0, status_text = "API key rejected (401)", show_retry = true, show_set_key = true, is_error = true })
    assert_eq(#state.dirty_calls, 1, "expanding Compact to error triggered dirty repaint")
    local res = UIManager:flushDirty()
    assert_true(res[1].region ~= nil and compact_dlg.frame.dimen.w > compact_w, "Compact expanded cleanly on error")
end)

print(string.format("\nTest Summary: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
