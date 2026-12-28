--[[--
Gemini HTTPS client for Clarify (KOReader plugin).

Uses only KOReader-bundled modules:
  - ssl, ssl.https (LuaSec, patched in koreader-base for data/ca-bundle.crt & hostname check)
  - socket, ltn12 (LuaSocket)
  - socketutil (KOReader timeout helpers)
  - rapidjson (KOReader bundled JSON codec)
  - datastorage, libs/libkoreader-lfs, logger
--]]

local M = {}

M.DEFAULT_MODEL = "gemini-flash-lite-latest"
M.DEFAULT_FALLBACK_MODEL = ""
M.DEFAULT_OUTPUT_LANGUAGE = "auto"
M.DEFAULT_TARGET_LANGUAGE = "auto"
M.DEFAULT_LOADING_STYLE = "card"
M.API_KEY_PLACEHOLDER = "PASTE_YOUR_GOOGLE_AI_STUDIO_KEY_HERE"

M.MODE_CLARIFY = "clarify"
M.MODE_PHRASING = "phrasing"
M.MODE_API_TEST = "api_test"

M.OUTPUT_LANGUAGE_MODES = {
    { id = "auto",       short = "Book", menu = "Book language (default)", picker = "Book (Auto)",     code = nil },
    { id = "English",    short = "EN",   menu = "English",                 picker = "English (EN)",    code = "en" },
    { id = "Vietnamese", short = "VI",   menu = "Vietnamese",              picker = "Vietnamese (VI)", code = "vi" },
    { id = "Japanese",   short = "JA",   menu = "Japanese",                picker = "Japanese (JA)",   code = "ja" },
    { id = "Chinese",    short = "ZH",   menu = "Chinese (Simplified)",    picker = "Chinese (ZH)",    code = "zh" },
    { id = "Korean",     short = "KO",   menu = "Korean",                  picker = "Korean (KO)",     code = "ko" },
    { id = "French",     short = "FR",   menu = "French",                  picker = "French (FR)",     code = "fr" },
    { id = "German",     short = "DE",   menu = "German",                  picker = "German (DE)",     code = "de" },
    { id = "Russian",    short = "RU",   menu = "Russian",                 picker = "Russian (RU)",    code = "ru" },
}

M.ENDPOINT_TEMPLATE = "https://generativelanguage.googleapis.com/v1beta/models/%s:generateContent"
M.MAX_RESPONSE_BYTES = 65536 -- 64 KB hard cap (512 MB PW3 RAM safety)
M.PRIMARY_TIMEOUT_SEC = 10      -- 10s budget for primary model when fallback_model is configured
M.FIRST_ATTEMPT_TIMEOUT_SEC = 7 -- 7s fast-fail on attempt 1 when using single model (auto-retries once on fresh socket)
M.FALLBACK_TIMEOUT_SEC = 10     -- 10s budget for fallback model
M.TOTAL_WALL_CLOCK_SEC = 20     -- 20s total child budget
M.BLOCK_TIMEOUT_SEC = 10        -- per-socket block timeout (clamped to attempt budget)
M.DNS_RETRY_DELAY_SEC = 1       -- single 1s retry for transient DNS/connect right after Wi-Fi wake
M.RETRY_503_DELAY_SEC = 0.5     -- brief pause before single auto-retry on transient HTTP 503
M.MAX_HIGHLIGHT_CHARS = 20000
M.MAX_CONTEXT_HIGHLIGHT_CHARS = 1500
M.MAX_CONTEXT_BEFORE_CHARS = 1200
M.MAX_CONTEXT_BEFORE_CJK_CHARS = 450
M.MAX_CONTEXT_AFTER_CHARS = 150
M.MAX_CONTEXT_AFTER_CJK_CHARS = 60
M.MAX_PDF_CONTEXT_AFTER_CHARS = 40
M.MAX_PDF_CONTEXT_AFTER_CJK_CHARS = 20
M.MAX_PHRASING_CHARS = 80       -- hide Phrasing on multi-sentence/paragraph Latin selections
M.MAX_PHRASING_CJK_CHARS = 30   -- hide Phrasing on long CJK/Hangul selections
M.MAX_CHIP_CHARS = 28           -- keep 1-tap chips compact on 6" PW3 ButtonTable
M.MAX_CHIP_ACCEPT_CHARS = 48    -- reject full sentences masquerading as chips
M.MAX_OUTPUT_TOKENS = 512
M.PHRASING_MAX_OUTPUT_TOKENS = 640
M.API_TEST_MAX_OUTPUT_TOKENS = 192
M.MAX_FOLLOWUP_TURNS = 5

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function escapeLuaPattern(s)
    return (s:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

function M.redactApiKey(text, api_key)
    if type(text) ~= "string" then
        return ""
    end
    if type(api_key) == "string" and #api_key > 0 then
        text = text:gsub(escapeLuaPattern(api_key), "[REDACTED]")
    end
    return text
end

function M.isApiKeyConfigured(api_key)
    local cleaned = trim(api_key)
    if cleaned == "" then
        return false
    end
    if cleaned == M.API_KEY_PLACEHOLDER then
        return false
    end
    return true
end

--- UTF-8 character-safe truncation to max_chars codepoints (keeps leading prefix).
function M.truncateHighlight(text, max_chars)
    max_chars = max_chars or M.MAX_HIGHLIGHT_CHARS
    if type(text) ~= "string" then
        return "", false
    end
    local count = 0
    local i = 1
    local len = #text
    while i <= len do
        local b = text:byte(i)
        local char_len = 1
        if b >= 0xF0 then
            char_len = 4
        elseif b >= 0xE0 then
            char_len = 3
        elseif b >= 0xC0 then
            char_len = 2
        end
        if count == max_chars then
            return text:sub(1, i - 1), true
        end
        count = count + 1
        i = i + char_len
    end
    return text, false
end

--- Count UTF-8 codepoints in a string safely.
function M.countUtf8Chars(text)
    if type(text) ~= "string" or text == "" then
        return 0
    end
    local count = 0
    local i = 1
    local len = #text
    while i <= len do
        local b = text:byte(i)
        local char_len = 1
        if b >= 0xF0 then
            char_len = 4
        elseif b >= 0xE0 then
            char_len = 3
        elseif b >= 0xC0 then
            char_len = 2
        end
        count = count + 1
        i = i + char_len
    end
    return count
end

--- UTF-8 character-safe tail truncation (keeps the LAST max_chars codepoints).
function M.truncateTailUtf8(text, max_chars)
    max_chars = max_chars or M.MAX_CONTEXT_BEFORE_CHARS
    if type(text) ~= "string" or text == "" or max_chars <= 0 then
        return "", false
    end
    local starts = {}
    local i = 1
    local len = #text
    while i <= len do
        table.insert(starts, i)
        local b = text:byte(i)
        local char_len = 1
        if b >= 0xF0 then
            char_len = 4
        elseif b >= 0xE0 then
            char_len = 3
        elseif b >= 0xC0 then
            char_len = 2
        end
        i = i + char_len
    end
    local total = #starts
    if total <= max_chars then
        return text, false
    end
    local cut_byte = starts[total - max_chars + 1]
    return text:sub(cut_byte), true
end

--- Detect whether text or language code is CJK (Japanese/Chinese/Korean) for tighter spoiler bounds.
function M.isCjkText(text, lang_code)
    if type(lang_code) == "string" and lang_code ~= "" then
        local primary = trim(lang_code):lower():match("^([a-z]+)")
        if primary == "ja" or primary == "jp" or primary == "jpn"
            or primary == "zh" or primary == "zho" or primary == "chi"
            or primary == "ko" or primary == "kor"
        then
            return true
        end
    end
    if type(text) ~= "string" or text == "" then
        return false
    end
    -- Check for UTF-8 3-byte CJK / Kana (0xE3..0xE9) and Korean Hangul Syllables (U+AC00..U+D7AF: 0xEA B0..0xED 9E).
    local i = 1
    local len = #text
    local cjk_hits = 0
    while i <= len do
        local b = text:byte(i)
        if (i + 2) <= len and (
            (b >= 0xE3 and b <= 0xE9)
            or b == 0xEB
            or b == 0xEC
            or (b == 0xEA and text:byte(i + 1) >= 0xB0)
            or (b == 0xED and text:byte(i + 1) <= 0x9E)
        ) then
            cjk_hits = cjk_hits + 1
            if cjk_hits >= 2 then
                return true
            end
            i = i + 3
        elseif b == 0xF0 and (i + 3) <= len and text:byte(i + 1) >= 0xA0 and text:byte(i + 1) <= 0xBF then
            -- Supplementary CJK Ideographs (Planes 2-3: U+20000..U+3FFFF).
            cjk_hits = cjk_hits + 1
            if cjk_hits >= 2 then
                return true
            end
            i = i + 4
        elseif b >= 0xF0 then
            i = i + 4
        elseif b >= 0xE0 then
            i = i + 3
        elseif b >= 0xC0 then
            i = i + 2
        else
            i = i + 1
        end
    end
    return false
end

--- Return true only when selection is short & single-paragraph enough for Phrasing (expression/collocation) lookup.
function M.isShortEnoughForPhrasing(text, lang_code)
    if type(text) ~= "string" then
        return false
    end
    local cleaned = trim(text)
    if cleaned == "" then
        return false
    end
    if cleaned:find("[\r\n]") then
        return false
    end
    local limit = M.isCjkText(cleaned, lang_code) and M.MAX_PHRASING_CJK_CHARS or M.MAX_PHRASING_CHARS
    return M.countUtf8Chars(cleaned) <= limit
end

--- Strip stray Markdown formatting so e-ink TextViewer displays crisp plain text.
function M.stripMarkdown(text)
    if type(text) ~= "string" then
        return ""
    end
    local s = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    -- Remove fenced code delimiters while keeping inner text.
    s = s:gsub("```[%w_%-]*\n?", "")
    -- Convert markdown links [label](url) -> label.
    s = s:gsub("%[([^%]]+)%]%([^%)]+%)", "%1")
    -- Remove inline code backticks.
    s = s:gsub("`([^`]+)`", "%1")
    -- Remove bold markers (**text** and __text__).
    s = s:gsub("%*%*(.-)%*%*", "%1")
    s = s:gsub("__(.-)__", "%1")
    -- Remove italic *text* (only when non-space inside).
    s = s:gsub("%*([^%s%*][^%*]-)%*", "%1")
    -- Clean line-level markdown headings and list bullets.
    local lines = {}
    for line in (s .. "\n"):gmatch("(.-)\n") do
        line = line:gsub("^%s*#+%s+", "")
        line = line:gsub("^%s*[%-%*]%s+", "• ")
        line = line:gsub("^%s*>%s?", "")
        table.insert(lines, line)
    end
    s = table.concat(lines, "\n")
    -- Collapse 3+ consecutive newlines to 2.
    s = s:gsub("\n\n\n+", "\n\n")
    return trim(s)
end

local ISO_LANG_NAMES = {
    en = "English",
    eng = "English",
    ja = "Japanese",
    jp = "Japanese",
    jpn = "Japanese",
    vi = "Vietnamese",
    vie = "Vietnamese",
    fr = "French",
    fra = "French",
    fre = "French",
    de = "German",
    deu = "German",
    ger = "German",
    es = "Spanish",
    spa = "Spanish",
    zh = "Chinese",
    zho = "Chinese",
    chi = "Chinese",
    ko = "Korean",
    kor = "Korean",
    it = "Italian",
    pt = "Portuguese",
    ru = "Russian",
    rus = "Russian",
}

function M.normalizeLoadingStyle(style)
    local cleaned = trim(style):lower()
    if cleaned == "compact" then
        return "compact"
    end
    return "card"
end

function M.normalizeOutputLanguage(lang)
    local cleaned = trim(lang):lower()
    if cleaned == "" or cleaned == "auto" or cleaned == "book" then
        return "auto"
    elseif cleaned == "en" or cleaned == "eng" or cleaned == "english" then
        return "English"
    elseif cleaned == "vi" or cleaned == "vn" or cleaned == "vie" or cleaned == "vietnamese" then
        return "Vietnamese"
    elseif cleaned == "ja" or cleaned == "jp" or cleaned == "jap" or cleaned == "jpn" or cleaned == "japanese" then
        return "Japanese"
    elseif cleaned == "zh" or cleaned == "zh-cn" or cleaned == "zh_cn" or cleaned == "zh-hans"
        or cleaned == "zho" or cleaned == "chi" or cleaned == "cn" or cleaned == "chinese"
        or cleaned == "simplified chinese"
    then
        return "Chinese"
    elseif cleaned == "ko" or cleaned == "kr" or cleaned == "kor" or cleaned == "korean" then
        return "Korean"
    elseif cleaned == "fr" or cleaned == "fra" or cleaned == "fre" or cleaned == "french" then
        return "French"
    elseif cleaned == "de" or cleaned == "deu" or cleaned == "ger" or cleaned == "german" then
        return "German"
    elseif cleaned == "ru" or cleaned == "rus" or cleaned == "russian" then
        return "Russian"
    end
    return trim(lang)
end

function M.nextOutputLanguage(current)
    local norm = M.normalizeOutputLanguage(current)
    for i, mode in ipairs(M.OUTPUT_LANGUAGE_MODES) do
        if mode.id == norm then
            local next_mode = M.OUTPUT_LANGUAGE_MODES[(i % #M.OUTPUT_LANGUAGE_MODES) + 1]
            return next_mode.id
        end
    end
    return "English"
end

function M.getLanguageShortLabel(lang)
    local norm = M.normalizeOutputLanguage(lang)
    for _, mode in ipairs(M.OUTPUT_LANGUAGE_MODES) do
        if mode.id == norm then
            return mode.short
        end
    end
    return norm:sub(1, 6)
end

function M.resolveLanguageNameFromCode(raw_code)
    local cleaned = trim(raw_code)
    if cleaned == "" then
        return nil
    end
    local primary = cleaned:lower():match("^([a-z]+)")
    if primary and ISO_LANG_NAMES[primary] then
        return ISO_LANG_NAMES[primary]
    end
    return cleaned
end

function M.resolveViewerLangCode(output_language, book_language)
    local norm = M.normalizeOutputLanguage(output_language)
    for _, mode in ipairs(M.OUTPUT_LANGUAGE_MODES) do
        if mode.id == norm then
            if mode.code then
                return mode.code
            end
            break
        end
    end
    if type(book_language) == "string" and trim(book_language) ~= "" then
        return trim(book_language)
    end
    return nil
end

--- Build the adaptive Reading Unblock system instruction.
function M.buildSystemPrompt(context, output_language)
    context = context or {}
    local norm_lang = M.normalizeOutputLanguage(output_language)
    local book_lang_name = M.resolveLanguageNameFromCode(context.language)

    local pos_parts = {}
    if context.title and context.title ~= "" then
        table.insert(pos_parts, "Book: " .. context.title)
    end
    if context.authors and context.authors ~= "" then
        table.insert(pos_parts, "Author: " .. context.authors)
    end
    if book_lang_name then
        table.insert(pos_parts, "Book language: " .. book_lang_name)
    end
    if context.chapter and context.chapter ~= "" then
        table.insert(pos_parts, "Current chapter: " .. context.chapter)
    end
    if type(context.progress_pct) == "number" then
        table.insert(pos_parts, string.format("Reading progress: ~%d%% into the book", context.progress_pct))
    end

    local boundary_block = ""
    if #pos_parts > 0 then
        boundary_block = "\nReader's current position (" .. table.concat(pos_parts, "; ") .. "). "
            .. "Actively draw on established plot, characters, prior scenes, experiments, and premises from EARLIER in this book up to this point whenever relevant—never default to a generic textbook or dictionary definition when earlier events in the book explain what is really happening. "
            .. "Strict spoiler boundary: NEVER reveal plot events, twists, or character fates from AFTER this point."
    else
        boundary_block = "\nDraw on established story context up to this point rather than generic dictionary definitions when relevant, and never spoil plot events, twists, or later developments of the book."
    end

    local lang_rule
    local translate_target
    if norm_lang == "auto" then
        if book_lang_name then
            lang_rule = "Write BOTH 'answer' and 'followups' in the book's language (" .. book_lang_name
                .. "; if the book metadata is wrong, match the main language of the highlighted passage)."
            translate_target = book_lang_name
        else
            lang_rule = "Write BOTH 'answer' and 'followups' in the same language as the book / highlighted passage."
            translate_target = "the same language as the rest of the book"
        end
    else
        local prompt_lang = (norm_lang == "Chinese") and "Simplified Chinese" or norm_lang
        lang_rule = "Write BOTH 'answer' and 'followups' strictly in " .. prompt_lang .. "."
        translate_target = prompt_lang
    end

    return "You are a concise e-reader reading companion on a 6-inch e-ink screen. "
        .. "The reader highlighted a passage because reading flow paused. "
        .. "Infer WHY they paused from the passage and book context, and resolve it directly in one pass:\n"
        .. "- Story or plot moment (including dramatic irony, subtext, or a character's misunderstanding): connect it directly to earlier established events, plans, or character arcs in this book up to the reader's current position—avoid generic medical/textbook definitions when the book's own prior events explain what is really going on.\n"
        .. "- Dense, archaic, or jargon-heavy prose: give a clear plain-language paraphrase and subtext.\n"
        .. "- Historical, cultural, literary, or character reference: identify it clearly and why it matters here (spoiler-safe).\n"
        .. "- Idiom or metaphor: explain its figurative meaning in this context.\n"
        .. "- Foreign phrase: give a natural translation into " .. translate_target .. " plus brief nuance.\n"
        .. boundary_block .. "\n"
        .. "Rules:\n"
        .. "1. Output language: " .. lang_rule .. "\n"
        .. "2. Keep 'answer' concise: 60 to 110 words (or ~140 to 260 characters for Japanese/Chinese), plain text only (NO markdown, NO asterisks, NO headings). Focus on what is happening and what the passage means in the book; avoid word-by-word phrasing comparisons.\n"
        .. "3. Respond ONLY with a valid JSON object of the exact shape:\n"
        .. "{\"answer\": \"<concise plain text>\", \"followups\": [\"<2-4 words>\", \"<2-4 words>\"]}\n"
        .. "4. 'followups' MUST contain exactly 2 ultra-short (2-4 words or short phrase each) follow-up chips: "
        .. "target the 2 most contextually important unfamiliar terms, allusions, figures, or concepts from the passage or your answer "
        .. "that the reader is most likely to wonder about next (avoid generic fillers like 'Tell me more' or 'Explain further')."
end

--- Build the multilingual Phrasing-in-Context system instruction (why it is expressed *like this* in this passage).
function M.buildPhrasingSystemPrompt(context, output_language)
    context = context or {}
    local norm_lang = M.normalizeOutputLanguage(output_language)
    local book_lang_name = M.resolveLanguageNameFromCode(context.language)

    local pos_parts = {}
    if context.title and context.title ~= "" then
        table.insert(pos_parts, "Book: " .. context.title)
    end
    if context.authors and context.authors ~= "" then
        table.insert(pos_parts, "Author: " .. context.authors)
    end
    if book_lang_name then
        table.insert(pos_parts, "Book language: " .. book_lang_name)
    end
    if context.chapter and context.chapter ~= "" then
        table.insert(pos_parts, "Current chapter: " .. context.chapter)
    end
    if type(context.progress_pct) == "number" then
        table.insert(pos_parts, string.format("Reading progress: ~%d%% into the book", context.progress_pct))
    end

    local boundary_block = ""
    if #pos_parts > 0 then
        boundary_block = "\nReader's current position (" .. table.concat(pos_parts, "; ") .. "). "
            .. "Strict spoiler boundary: NEVER reveal plot events, twists, or character fates from AFTER this point."
    else
        boundary_block = "\nNever spoil plot events, twists, or later developments of the book."
    end

    local lang_rule
    if norm_lang == "auto" then
        if book_lang_name then
            lang_rule = "Write BOTH 'answer' and 'followups' in the book's language (" .. book_lang_name
                .. "; if the book metadata is wrong, match the main language of the highlighted passage)."
        else
            lang_rule = "Write BOTH 'answer' and 'followups' in the same language as the book / highlighted passage."
        end
    else
        local prompt_lang = (norm_lang == "Chinese") and "Simplified Chinese" or norm_lang
        lang_rule = "Write BOTH 'answer' and 'followups' strictly in " .. prompt_lang .. "."
    end

    return "You are a concise literary & linguistic reading companion on a 6-inch e-ink screen. "
        .. "Assume the reader roughly understands the highlighted text; explain WHY it is worded this exact way in this passage and what would be lost with ordinary wording.\n"
        .. "Write natural, flowing plain prose only—never output labels, headings, bullet lists, markdown, meta-notes like 'N/A', or stiff openers like 'The basic meaning is...'. "
        .. "Do not retell the plot or write a textbook grammar lecture.\n"
        .. "If the highlight is only a fragment of a larger idiom, four-character compound, or collocation extending into the immediate edge of Preceding or Following text, weave in the full expression right away and focus on how the highlighted piece works inside it.\n"
        .. "When the expression has literal roots or imagery (such as an idiom, compound, or collocation), unpack those concrete components in one crisp sentence. "
        .. "Then directly contrast it with one concrete plainer, more direct, or more conventional wording in the passage's original language (adding a brief gloss if the output language differs) and show exactly what disappears without the author's choice: imagery, politeness/register, social distance, or unspoken subtext in this scene. "
        .. "When the line is deliberately plain or stark, skip imagery and focus strictly on its brevity, punctuation, rhythm, or silence—never invent a metaphor that is not there.\n"
        .. "On any follow-up turn, answer the reader's specific question directly without repeating this pattern."
        .. boundary_block .. "\n"
        .. "Rules:\n"
        .. "1. Output language: " .. lang_rule .. "\n"
        .. "2. Keep 'answer' concise: 75 to 115 words (or ~170 to 260 characters for Japanese/Chinese), plain text only (NO markdown, NO asterisks, NO headings, NO labels).\n"
        .. "3. Respond ONLY with a valid JSON object of the exact shape:\n"
        .. "{\"answer\": \"<concise plain text>\", \"followups\": [\"<2-4 words>\", \"<2-4 words>\"]}\n"
        .. "4. 'followups' MUST contain exactly 2 ultra-short (2-4 words) concrete phrasing chips—"
        .. "such as contrasting another near-synonym from the source language (e.g. 'vs <word>'), unpacking a specific kanji/word inside the expression, or everyday usage examples (never vague fillers like 'Analyze tone' or 'More context')."
end

--- Build a minimal system prompt for the user-initiated API status test.
function M.buildApiTestSystemPrompt(output_language)
    local norm_lang = M.normalizeOutputLanguage(output_language)
    local target_lang = "English"
    if norm_lang ~= "auto" then
        target_lang = (norm_lang == "Chinese") and "Simplified Chinese" or norm_lang
    end
    return "This is a quick API connection test from a KOReader e-reader plugin. "
        .. "Reply in " .. target_lang .. " with ONE short plain-text sentence confirming that the Gemini API is working normally and the user can close this window. "
        .. "Respond ONLY with valid JSON: {\"answer\": \"<one short sentence>\", \"followups\": []}."
end

--- Build the first user turn containing metadata, highlighted text, and optional surrounding context.
function M.buildInitialUserMessage(highlight_text, context, mode)
    context = context or {}
    local lines = {}
    if context.title and context.title ~= "" then
        table.insert(lines, "Book: " .. context.title)
    end
    if context.authors and context.authors ~= "" then
        table.insert(lines, "Author: " .. context.authors)
    end
    if context.chapter and context.chapter ~= "" then
        table.insert(lines, "Chapter: " .. context.chapter)
    end
    if type(context.progress_pct) == "number" then
        table.insert(lines, string.format("Progress: ~%d%%", context.progress_pct))
    end
    if #lines > 0 then
        table.insert(lines, "")
    end
    table.insert(lines, "Highlighted passage:")
    table.insert(lines, highlight_text or "")

    local before_ctx = type(context.surrounding_before) == "string" and trim(context.surrounding_before) or ""
    local after_ctx = type(context.surrounding_after) == "string" and trim(context.surrounding_after) or ""
    if before_ctx ~= "" or after_ctx ~= "" then
        table.insert(lines, "")
        if mode == M.MODE_PHRASING then
            table.insert(lines, "Surrounding context (use this to understand the scene and to recognize if the highlighted words are part of a larger expression spanning the edge; do not spoil beyond the highlighted passage):")
        else
            table.insert(lines, "Surrounding context (for disambiguation only; focus your explanation on the highlighted passage and do not spoil beyond it):")
        end
        if before_ctx ~= "" then
            table.insert(lines, "Preceding text: " .. before_ctx)
        end
        if after_ctx ~= "" then
            table.insert(lines, "Following text: " .. after_ctx)
        end
    end

    return table.concat(lines, "\n")
end

--- Resolve KOReader's bundled CA certificate file (data/ca-bundle.crt per luasec ca_bundle.patch).
function M.resolveCaFile(deps)
    deps = deps or {}
    local ssl = deps.ssl
    if not ssl then
        local ok, mod = pcall(require, "ssl")
        if ok then ssl = mod end
    end
    if ssl and type(ssl.get_system_ca) == "function" then
        local ca = ssl.get_system_ca()
        if type(ca) == "string" and ca ~= "" then
            return ca
        end
    end

    local lfs = deps.lfs
    if not lfs then
        local ok, mod = pcall(require, "libs/libkoreader-lfs")
        if ok then lfs = mod end
    end
    local datastorage = deps.datastorage
    if not datastorage then
        local ok, mod = pcall(require, "datastorage")
        if ok then datastorage = mod end
    end

    local candidates = {}
    if datastorage and type(datastorage.getDataDir) == "function" then
        table.insert(candidates, datastorage:getDataDir() .. "/data/ca-bundle.crt")
    end
    table.insert(candidates, "data/ca-bundle.crt")
    table.insert(candidates, "/etc/ssl/certs/ca-certificates.crt")
    table.insert(candidates, "/etc/ssl/cert.pem")

    if lfs and type(lfs.attributes) == "function" then
        for _, path in ipairs(candidates) do
            if lfs.attributes(path, "mode") == "file" then
                return path
            end
        end
    end
    return nil
end

--- Create an LTN12 sink that enforces both a 64 KB byte cap and a wall-clock deadline.
function M.makeBoundedSink(chunks, max_bytes, deadline_ts, clock_fn)
    chunks = chunks or {}
    max_bytes = max_bytes or M.MAX_RESPONSE_BYTES
    clock_fn = clock_fn or os.time
    local total_bytes = 0

    return function(chunk, err)
        if chunk == nil then
            return 1
        end
        if deadline_ts and clock_fn() > deadline_ts then
            return nil, "sink timeout"
        end
        total_bytes = total_bytes + #chunk
        if total_bytes > max_bytes then
            return nil, "response_too_large"
        end
        table.insert(chunks, chunk)
        return 1
    end
end

function M.isTransientNetworkError(err)
    if type(err) ~= "string" then
        return false
    end
    local lower = err:lower()
    if lower:find("response_too_large", 1, true)
        or lower:find("sink timeout", 1, true)
        or lower:find("wantread", 1, true)
        or lower:find("wantwrite", 1, true)
        or lower:find("certificate", 1, true)
        or lower:find("verify", 1, true)
        or lower:find("hostname", 1, true)
        or lower:find("ssl", 1, true)
    then
        return false
    end
    local transient_markers = {
        "host not found",
        "name resolution",
        "temporary failure",
        "nodename",
        "no address",
        "network is unreachable",
        "no route to host",
        "connection refused",
        "connection reset",
        "closed",
    }
    for _, marker in ipairs(transient_markers) do
        if lower:find(marker, 1, true) then
            return true
        end
    end
    return false
end

local function isTimeoutError(err)
    if type(err) ~= "string" then
        return false
    end
    local lower = err:lower()
    return lower:find("sink timeout", 1, true) ~= nil
        or lower:find("timeout", 1, true) ~= nil
        or lower:find("wantread", 1, true) ~= nil
        or lower:find("wantwrite", 1, true) ~= nil
end

local function isTlsError(err)
    if type(err) ~= "string" then
        return false
    end
    local lower = err:lower()
    return lower:find("certificate", 1, true) ~= nil
        or lower:find("verify", 1, true) ~= nil
        or lower:find("hostname", 1, true) ~= nil
        or lower:find("tlsv", 1, true) ~= nil
        or lower:find("ssl", 1, true) ~= nil
end

local function isSafetyReason(reason)
    if type(reason) ~= "string" then
        return false
    end
    return reason == "SAFETY"
        or reason == "RECITATION"
        or reason == "BLOCKLIST"
        or reason == "PROHIBITED_CONTENT"
        or reason == "SPII"
end

local function extractApiErrorMessage(raw_body, rapidjson)
    if type(raw_body) ~= "string" or raw_body == "" then
        return nil
    end
    local ok, decoded = pcall(rapidjson.decode, raw_body)
    if ok and type(decoded) == "table" and type(decoded.error) == "table" and type(decoded.error.message) == "string" then
        return decoded.error.message
    end
    return nil
end

local function sanitizeFollowups(raw_followups)
    if type(raw_followups) ~= "table" then
        return {}
    end
    local result = {}
    local seen = {}
    for _, item in ipairs(raw_followups) do
        if type(item) == "string" then
            local cleaned = trim(M.stripMarkdown(item):gsub("%s+", " "))
            if cleaned ~= "" then
                -- Count UTF-8 codepoints to guard against runaway sentences crushing PW3 ButtonTable.
                local _, over_accept = M.truncateHighlight(cleaned, M.MAX_CHIP_ACCEPT_CHARS)
                if not over_accept then
                    local short, over_chip = M.truncateHighlight(cleaned, M.MAX_CHIP_CHARS)
                    if over_chip then
                        cleaned = trim(short) .. "…"
                    end
                    if cleaned ~= "" and not seen[cleaned:lower()] then
                        seen[cleaned:lower()] = true
                        table.insert(result, cleaned)
                        if #result == 2 then
                            break
                        end
                    end
                end
            end
        end
    end
    return result
end

--- Parse a 200 OK Gemini generateContent JSON payload safely.
function M.parseGeminiPayload(raw_body, deps)
    deps = deps or {}
    local rapidjson = deps.rapidjson or require("rapidjson")

    if type(raw_body) ~= "string" or trim(raw_body) == "" then
        return {
            ok = false,
            error_code = "EMPTY_RESPONSE",
            message = "Gemini returned an empty response. Please try again.",
        }
    end

    local ok, decoded = pcall(rapidjson.decode, raw_body)
    if not ok or type(decoded) ~= "table" then
        return {
            ok = false,
            error_code = "INVALID_JSON",
            message = "Could not parse the response from Gemini. Please try again.",
        }
    end

    -- Prompt-level safety / policy block (require string to ignore rapidjson.null C function).
    if type(decoded.promptFeedback) == "table"
        and type(decoded.promptFeedback.blockReason) == "string"
        and decoded.promptFeedback.blockReason ~= ""
    then
        local reason = decoded.promptFeedback.blockReason
        return {
            ok = false,
            error_code = "SAFETY",
            block_reason = reason,
            message = "Gemini blocked this passage due to safety filters (" .. reason .. ").",
        }
    end

    local candidates = decoded.candidates
    local candidate = type(candidates) == "table" and candidates[1] or nil
    if type(candidate) ~= "table" then
        return {
            ok = false,
            error_code = "EMPTY_RESPONSE",
            message = "Gemini returned no answer for this selection.",
        }
    end

    -- Normalize finishReason to string or nil so rapidjson.null never breaks Trapper serialization.
    local finish_reason = type(candidate.finishReason) == "string" and candidate.finishReason or nil
    if isSafetyReason(finish_reason) then
        return {
            ok = false,
            error_code = "SAFETY",
            finish_reason = finish_reason,
            message = "Gemini blocked this response due to safety filters (" .. tostring(finish_reason) .. ").",
        }
    end

    -- Collect non-thought text parts only (filter out part.thought == true).
    local text_parts = {}
    local content = candidate.content
    if type(content) == "table" and type(content.parts) == "table" then
        for _, part in ipairs(content.parts) do
            if type(part) == "table" and part.thought ~= true and type(part.text) == "string" and part.text ~= "" then
                table.insert(text_parts, part.text)
            end
        end
    end

    local combined_text = trim(table.concat(text_parts, "\n"))
    if combined_text == "" then
        if finish_reason == "MAX_TOKENS" then
            return {
                ok = false,
                error_code = "MAX_TOKENS",
                finish_reason = finish_reason,
                message = "The response hit the token limit before producing an answer. Try highlighting a shorter passage.",
            }
        end
        return {
            ok = false,
            error_code = "EMPTY_RESPONSE",
            finish_reason = finish_reason,
            message = "Gemini returned an empty answer for this selection.",
        }
    end

    -- Attempt to parse structured JSON { answer = "...", followups = { "...", "..." } }.
    local json_candidate = combined_text
    local fenced = json_candidate:match("^```%w*%s*(.-)%s*```$")
    if fenced then
        json_candidate = fenced
    end

    local answer_text
    local followups
    local used_fallback_parse = false

    local fallback_chip = (deps and type(deps.fallback_chip) == "string" and deps.fallback_chip ~= "")
        and deps.fallback_chip or "Simpler"
    local allow_empty_followups = (deps and deps.allow_empty_followups == true) or false

    local j_ok, structured = pcall(rapidjson.decode, json_candidate)
    if j_ok and type(structured) == "table" and type(structured.answer) == "string" and trim(structured.answer) ~= "" then
        answer_text = M.stripMarkdown(structured.answer)
        followups = sanitizeFollowups(structured.followups)
        if #followups == 0 and not allow_empty_followups then
            followups = { fallback_chip }
        end
    else
        -- Malformed JSON fallback: render raw text + static fallback chip.
        answer_text = M.stripMarkdown(combined_text)
        followups = allow_empty_followups and {} or { fallback_chip }
        used_fallback_parse = true
    end

    local truncated = (finish_reason == "MAX_TOKENS")
    if truncated then
        answer_text = answer_text .. "\n\n[Response truncated at token limit]"
    end

    return {
        ok = true,
        answer = answer_text,
        raw_model_text = combined_text,
        followups = followups,
        finish_reason = finish_reason,
        truncated = truncated,
        used_fallback_parse = used_fallback_parse,
    }
end

local function normalizeModelName(name)
    local cleaned = trim(name)
    cleaned = cleaned:gsub("^models/", "")
    return cleaned
end

local function buildThinkingConfig(model)
    local lower = (model or ""):lower()
    -- Legacy Gemini 2.5 models use numeric thinkingBudget; Gemini 3.x / *-latest use thinkingLevel.
    if lower:find("gemini%-2%.5") then
        return { thinkingBudget = 0 }
    end
    return { thinkingLevel = "minimal" }
end

local function buildRequestPayload(opts, rapidjson, model)
    local gen_config = {
        maxOutputTokens = opts.max_output_tokens or M.MAX_OUTPUT_TOKENS,
        responseMimeType = "application/json",
    }
    if opts.disable_thinking ~= false then
        gen_config.thinkingConfig = buildThinkingConfig(model)
    end

    local payload = {
        contents = opts.contents,
        generationConfig = gen_config,
    }
    if opts.system_prompt and opts.system_prompt ~= "" then
        payload.systemInstruction = {
            parts = {
                { text = opts.system_prompt },
            },
        }
    end
    local ok, encoded = pcall(rapidjson.encode, payload)
    if not ok or type(encoded) ~= "string" then
        return nil, tostring(encoded or "JSON encoding failed")
    end
    return encoded, nil
end

local function doHttpsPost(url, api_key, body_json, deadline_ts, deps)
    local https = deps.https or require("ssl.https")
    local ltn12 = deps.ltn12 or require("ltn12")
    local socketutil = deps.socketutil or require("socketutil")
    local clock_fn = deps.clock or os.time

    local remaining = deadline_ts - clock_fn()
    if remaining <= 0 then
        return nil, "sink timeout", nil
    end

    local cafile = M.resolveCaFile(deps)
    if not cafile then
        return nil, "certificate bundle not found", nil
    end

    local block_timeout = math.min(M.BLOCK_TIMEOUT_SEC, math.max(1, remaining))
    local total_timeout = math.max(1, remaining)
    socketutil:set_timeout(block_timeout, total_timeout)

    local chunks = {}
    local sink = M.makeBoundedSink(chunks, deps.max_response_bytes or M.MAX_RESPONSE_BYTES, deadline_ts, clock_fn)

    local headers = {
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(#body_json),
        ["Accept"] = "application/json",
        ["Accept-Encoding"] = "identity",
    }
    if type(api_key) == "string" and api_key ~= "" then
        headers["x-goog-api-key"] = api_key
    end

    local req = {
        url = url,
        method = "POST",
        headers = headers,
        source = ltn12.source.string(body_json),
        sink = sink,
        redirect = false,
        protocol = "any",
        options = { "all", "no_sslv2", "no_sslv3", "no_tlsv1", "no_tlsv1_1" },
        verify = "peer",
        cafile = cafile,
    }

    local ok, res, code_or_err, resp_headers, status_line = pcall(https.request, req)
    socketutil:reset_timeout()

    if not ok then
        return nil, tostring(res), nil
    end
    if not res or type(code_or_err) ~= "number" then
        return nil, tostring(code_or_err or "network error"), nil
    end

    return code_or_err, table.concat(chunks), resp_headers, status_line, cafile
end

local function mapTransportError(err_str, api_key)
    local safe_err = M.redactApiKey(tostring(err_str or "unknown error"), api_key)
    local lower = safe_err:lower()

    if lower:find("response_too_large", 1, true) then
        return {
            ok = false,
            error_code = "RESPONSE_TOO_LARGE",
            message = "Response exceeded the 64 KB safety limit and was aborted.",
        }
    end
    if lower:find("sink timeout", 1, true)
        or lower:find("timeout", 1, true)
        or lower:find("wantread", 1, true)
        or lower:find("wantwrite", 1, true)
    then
        return {
            ok = false,
            error_code = "TIMEOUT",
            message = "Request timed out. Check Wi-Fi signal and tap Retry.",
        }
    end
    if isTlsError(safe_err) then
        return {
            ok = false,
            error_code = "TLS_ERROR",
            message = "Secure HTTPS verification failed (" .. safe_err .. "). Check Kindle clock and KOReader CA bundle.",
        }
    end
    return {
        ok = false,
        error_code = "NETWORK_ERROR",
        message = "Network error while contacting Gemini (" .. safe_err .. ").",
    }
end

local function mapHttpError(code, raw_body, model, rapidjson, api_key)
    local detail = extractApiErrorMessage(raw_body, rapidjson)
    if detail then
        detail = M.redactApiKey(detail, api_key)
    end

    if code == 400 then
        return {
            ok = false,
            error_code = "HTTP_400",
            http_status = 400,
            message = "Gemini rejected the request (HTTP 400). Check model name or settings in koreader/settings/clarify.lua."
                .. (detail and ("\nDetails: " .. detail) or ""),
        }
    elseif code == 401 or code == 403 then
        return {
            ok = false,
            error_code = "AUTH_ERROR",
            http_status = code,
            message = "Gemini API key was rejected (HTTP " .. tostring(code) .. "). Check api_key in koreader/settings/clarify.lua.",
        }
    elseif code == 404 then
        return {
            ok = false,
            error_code = "MODEL_NOT_FOUND",
            http_status = 404,
            message = "Gemini model '" .. tostring(model) .. "' was not found (HTTP 404). Update model in koreader/settings/clarify.lua.",
        }
    elseif code == 429 then
        return {
            ok = false,
            error_code = "RATE_LIMIT",
            http_status = 429,
            message = "Gemini rate limit reached (HTTP 429). Wait a minute and try again.",
        }
    elseif code == 503 then
        return {
            ok = false,
            error_code = "SERVER_UNAVAILABLE",
            http_status = 503,
            message = "Gemini service is temporarily busy (HTTP 503). Please try again shortly.",
        }
    end

    return {
        ok = false,
        error_code = "HTTP_ERROR",
        http_status = code,
        message = "Gemini returned HTTP " .. tostring(code) .. "." .. (detail and ("\nDetails: " .. detail) or ""),
    }
end

--- Send a generateContent request to Gemini with bounded sink, 15s cap, 1s DNS retry, and 1 fallback model.
function M.request(opts, deps)
    opts = opts or {}
    deps = deps or {}

    local rapidjson = deps.rapidjson or require("rapidjson")
    local logger = deps.logger or require("logger")
    local clock_fn = deps.clock or os.time
    local sleep_fn = deps.sleep
    if not sleep_fn then
        local ok, socket = pcall(require, "socket")
        if ok and socket and socket.sleep then
            sleep_fn = socket.sleep
        else
            local ok2, ffiutil = pcall(require, "ffi/util")
            sleep_fn = (ok2 and ffiutil and ffiutil.sleep) or function() end
        end
    end

    local api_key = trim(opts.api_key)
    if not M.isApiKeyConfigured(api_key) then
        return {
            ok = false,
            error_code = "MISSING_API_KEY",
            message = "No Gemini API key configured. Edit koreader/settings/clarify.lua and paste your Gemini API key.",
        }
    end

    local primary_model = normalizeModelName(opts.model)
    if primary_model == "" then
        primary_model = M.DEFAULT_MODEL
    end
    local fallback_model = normalizeModelName(opts.fallback_model)

    local models = { primary_model }
    if fallback_model ~= "" and fallback_model ~= primary_model then
        table.insert(models, fallback_model)
    end

    local total_budget = opts.total_timeout or M.TOTAL_WALL_CLOCK_SEC
    local primary_budget = opts.primary_timeout or M.PRIMARY_TIMEOUT_SEC
    local first_attempt_budget = opts.first_attempt_timeout or M.FIRST_ATTEMPT_TIMEOUT_SEC
    local deadline_ts = clock_fn() + total_budget
    local dns_retried = false
    local same_model_retried = false
    local last_error = nil
    local fallback_status = nil
    local on_progress = type(deps.on_progress) == "function" and deps.on_progress or nil
    local connecting_status = (type(opts.connecting_status) == "string" and opts.connecting_status ~= "")
        and opts.connecting_status or "Connecting…"
    local asking_status = (type(opts.asking_status) == "string" and opts.asking_status ~= "")
        and opts.asking_status or "Asking Gemini…"

    local function emitProgress(step, model_name, status_text, failed_flag)
        if on_progress then
            pcall(on_progress, {
                step = step,
                model = model_name,
                status = status_text,
                failed = failed_flag and true or false,
            })
        end
    end

    for idx, model in ipairs(models) do
        local body_json, encode_err = buildRequestPayload(opts, rapidjson, model)
        if not body_json then
            logger.warn("Clarify: failed to encode request:", M.redactApiKey(encode_err, api_key))
            return {
                ok = false,
                error_code = "ENCODE_ERROR",
                message = "Could not encode the highlighted text for Gemini. Try selecting a cleaner span of text.",
            }
        end

        local url = string.format(M.ENDPOINT_TEMPLATE, model)
        local is_fallback = (idx > 1)
        local single_model_mode = (#models == 1)
        if not is_fallback then
            emitProgress(1, model, connecting_status, false)
        end

        local attempt_cap
        if single_model_mode then
            attempt_cap = first_attempt_budget
        elseif idx == 1 then
            attempt_cap = primary_budget
        else
            attempt_cap = deadline_ts - clock_fn()
        end
        local attempt_deadline = math.min(deadline_ts, clock_fn() + math.max(1, attempt_cap))
        local should_retry_same_model = true
        local retry_status = nil

        while should_retry_same_model do
            should_retry_same_model = false

            if clock_fn() >= deadline_ts then
                return {
                    ok = false,
                    error_code = "TIMEOUT",
                    model_used = model,
                    message = "Request timed out. Check Wi-Fi signal and tap Retry.",
                }
            end

            local step2_status = retry_status or (is_fallback and (fallback_status or "Trying backup model…") or asking_status)
            local step2_failed = (retry_status ~= nil) or is_fallback
            emitProgress(2, model, step2_status, step2_failed)
            local code, body_or_err = doHttpsPost(url, api_key, body_json, attempt_deadline, deps)

            if code == nil then
                local err_str = tostring(body_or_err)
                logger.warn("Clarify: transport error on", model, ":", M.redactApiKey(err_str, api_key))

                if single_model_mode then
                    local is_transient_dns = M.isTransientNetworkError(err_str)
                    local is_to = isTimeoutError(err_str)
                    if not same_model_retried and (is_transient_dns or is_to) and (deadline_ts - clock_fn()) > 2 then
                        same_model_retried = true
                        if is_transient_dns then
                            sleep_fn(M.DNS_RETRY_DELAY_SEC)
                            retry_status = "Connection lost · Retrying…"
                        else
                            retry_status = "No response · Retrying…"
                        end
                        attempt_deadline = deadline_ts
                        should_retry_same_model = true
                    else
                        last_error = mapTransportError(err_str, api_key)
                        last_error.model_used = model
                        return last_error
                    end
                elseif not dns_retried and M.isTransientNetworkError(err_str) then
                    local remaining_attempt = attempt_deadline - clock_fn()
                    if remaining_attempt > M.DNS_RETRY_DELAY_SEC + 1 then
                        dns_retried = true
                        sleep_fn(M.DNS_RETRY_DELAY_SEC)
                        should_retry_same_model = true
                    else
                        last_error = mapTransportError(err_str, api_key)
                        last_error.model_used = model
                        return last_error
                    end
                elseif isTimeoutError(err_str) and idx < #models and (deadline_ts - clock_fn()) > 2 then
                    -- Primary model timed out: automatically fall back to backup model!
                    fallback_status = "Primary timed out · Trying backup…"
                    last_error = mapTransportError(err_str, api_key)
                    last_error.model_used = model
                else
                    last_error = mapTransportError(err_str, api_key)
                    last_error.model_used = model
                    return last_error
                end
            elseif code == 200 then
                emitProgress(3, model, "Reading answer…", step2_failed)
                local parsed = M.parseGeminiPayload(body_or_err, {
                    rapidjson = rapidjson,
                    fallback_chip = opts.fallback_chip,
                    allow_empty_followups = opts.allow_empty_followups,
                })
                parsed.model_used = model
                return parsed
            else
                logger.warn("Clarify: HTTP", tostring(code), "from", model)
                last_error = mapHttpError(code, body_or_err, model, rapidjson, api_key)
                last_error.model_used = model

                if single_model_mode and code == 503 and not same_model_retried and (deadline_ts - clock_fn()) > 2 then
                    same_model_retried = true
                    sleep_fn(M.RETRY_503_DELAY_SEC)
                    retry_status = "Server busy · Retrying…"
                    attempt_deadline = deadline_ts
                    should_retry_same_model = true
                else
                    -- Fail fast on 400 / 401 / 403 or any non-fallback status.
                    local can_fallback = (code == 429 or code == 404 or code == 503)
                        and idx < #models
                        and (deadline_ts - clock_fn()) > 2

                    if not can_fallback then
                        return last_error
                    end
                    fallback_status = "Primary HTTP " .. tostring(code) .. " · Trying backup…"
                    -- Continue outer loop to try fallback_model.
                end
            end
        end
    end

    return last_error or {
        ok = false,
        error_code = "NETWORK_ERROR",
        message = "Could not complete request to Gemini.",
    }
end

--- Lightweight live API status test initiated explicitly by the user from Tools -> Clarify -> API status.
function M.requestApiTest(opts, deps)
    opts = opts or {}
    deps = deps or {}

    local gettime_fn = deps.gettime
    if not gettime_fn then
        local ok_s, sock = pcall(require, "socket")
        if ok_s and type(sock) == "table" and type(sock.gettime) == "function" then
            gettime_fn = sock.gettime
        else
            gettime_fn = deps.clock or os.time
        end
    end

    local start_t = gettime_fn()
    local req_opts = {
        api_key = opts.api_key,
        model = opts.model,
        fallback_model = opts.fallback_model,
        disable_thinking = opts.disable_thinking,
        max_output_tokens = opts.max_output_tokens or M.API_TEST_MAX_OUTPUT_TOKENS,
        first_attempt_timeout = opts.first_attempt_timeout,
        total_timeout = opts.total_timeout,
        connecting_status = "Testing API…",
        asking_status = "Testing API…",
        allow_empty_followups = true,
        system_prompt = M.buildApiTestSystemPrompt(opts.output_language),
        contents = {
            {
                role = "user",
                parts = { { text = "Connection test." } },
            },
        },
    }
    local res = M.request(req_opts, deps)
    if type(res) == "table" then
        res.elapsed_sec = math.max(0, gettime_fn() - start_t)
    end
    return res
end

--- Milestone 0 hardware probe: verifies LuaSec verify="peer" + CA bundle against generativelanguage.googleapis.com.
function M.probeTls(opts, deps)
    opts = opts or {}
    deps = deps or {}

    local rapidjson = deps.rapidjson or require("rapidjson")
    local clock_fn = deps.clock or os.time

    local start_ts = clock_fn()
    local deadline_ts = start_ts + (opts.total_timeout or M.TOTAL_WALL_CLOCK_SEC)
    local cafile = M.resolveCaFile(deps)
    if not cafile then
        return {
            ok = false,
            tls_verified = false,
            cafile = nil,
            elapsed_sec = clock_fn() - start_ts,
            message = "FAIL: Could not find KOReader's CA certificate bundle (expected data/ca-bundle.crt).",
        }
    end

    local model = normalizeModelName(opts.model)
    if model == "" then
        model = M.DEFAULT_MODEL
    end
    local api_key = trim(opts.api_key)
    local has_key = M.isApiKeyConfigured(api_key)

    local sleep_fn = deps.sleep
    if not sleep_fn then
        local ok_s, sock = pcall(require, "socket")
        if ok_s and sock and sock.sleep then
            sleep_fn = sock.sleep
        else
            local ok_f, ffiutil = pcall(require, "ffi/util")
            sleep_fn = (ok_f and ffiutil and ffiutil.sleep) or function() end
        end
    end

    local url = string.format(M.ENDPOINT_TEMPLATE, model)
    local body_json, encode_err = buildRequestPayload({
        contents = {
            {
                role = "user",
                parts = { { text = "Reply with JSON: {\"answer\":\"Milestone 0 OK\",\"followups\":[\"Done\",\"Next\"]}" } },
            },
        },
        max_output_tokens = 64,
        disable_thinking = opts.disable_thinking,
    }, rapidjson, model)
    if not body_json then
        return {
            ok = false,
            tls_verified = false,
            cafile = cafile,
            error_code = "ENCODE_ERROR",
            elapsed_sec = clock_fn() - start_ts,
            message = "FAIL: Could not encode Milestone 0 probe (" .. tostring(encode_err) .. ").",
        }
    end

    local code, body_or_err = doHttpsPost(url, has_key and api_key or nil, body_json, deadline_ts, deps)
    if code == nil and M.isTransientNetworkError(tostring(body_or_err)) and (deadline_ts - clock_fn()) > M.DNS_RETRY_DELAY_SEC + 1 then
        sleep_fn(M.DNS_RETRY_DELAY_SEC)
        code, body_or_err = doHttpsPost(url, has_key and api_key or nil, body_json, deadline_ts, deps)
    end
    local elapsed = clock_fn() - start_ts

    if code == nil then
        local mapped = mapTransportError(body_or_err, api_key)
        return {
            ok = false,
            tls_verified = false,
            cafile = cafile,
            error_code = mapped.error_code,
            elapsed_sec = elapsed,
            message = "FAIL: " .. mapped.message,
        }
    end

    if has_key and code == 200 then
        local parsed = M.parseGeminiPayload(body_or_err, { rapidjson = rapidjson })
        return {
            ok = parsed.ok,
            tls_verified = true,
            api_verified = parsed.ok,
            http_status = 200,
            cafile = cafile,
            model = model,
            elapsed_sec = elapsed,
            message = parsed.ok
                and ("PASS: Verified TLS (verify=peer) + Gemini API 200 OK via " .. model .. ".")
                or ("TLS PASS (HTTP 200), payload warning: " .. tostring(parsed.message)),
        }
    end

    -- Even without an API key (or with an invalid key), receiving an HTTP 400/401/403
    -- over verify="peer" proves DNS + TCP + TLS 1.2+ + SNI + CA verification succeeded.
    if not has_key and (code == 400 or code == 401 or code == 403) then
        return {
            ok = true,
            tls_verified = true,
            api_verified = false,
            http_status = code,
            cafile = cafile,
            model = model,
            elapsed_sec = elapsed,
            message = "PASS: Verified TLS (verify=peer) reached Google Gemini (HTTP " .. tostring(code)
                .. " without API key). Add api_key to koreader/settings/clarify.lua to test full inference.",
        }
    end

    local mapped = mapHttpError(code, body_or_err, model, rapidjson, api_key)
    return {
        ok = false,
        tls_verified = true,
        api_verified = false,
        http_status = code,
        cafile = cafile,
        model = model,
        error_code = mapped.error_code,
        elapsed_sec = elapsed,
        message = "TLS PASS, API error: " .. mapped.message,
    }
end

return M
