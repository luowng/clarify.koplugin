#!/usr/bin/env python3
"""
Kindle PW3 KOReader UI Simulator for clarify.koplugin.
Executes the real clarify.koplugin/gemini.lua prompt builder and response parser via LuaJIT,
and calls live Gemini (gemini-flash-lite-latest) using GEMINI_API_KEY from env.
Zero API keys are stored on disk.
"""
import http.server
import json
import os
import socketserver
import ssl
import subprocess
import time
import urllib.error
import urllib.request

PORT = int(os.environ.get("SIM_PORT", "8765"))
ROOT_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
LUAJIT = "/opt/homebrew/bin/luajit"
CA_FILE = next(
    (p for p in ("/opt/homebrew/etc/ca-certificates/cert.pem", "/etc/ssl/cert.pem") if os.path.exists(p)),
    None,
)
SSL_CTX = ssl.create_default_context(cafile=CA_FILE) if CA_FILE else ssl.create_default_context()

LUA_PRELUDE = f"""
package.path = "{ROOT_DIR}/clarify.koplugin/?.lua;{ROOT_DIR}/tests/?.lua;" .. package.path
local Stubs = require("stubs")
Stubs.install()
local Gemini = require("gemini")
"""

LUA_PREP = LUA_PRELUDE + r"""
local inp = Stubs.json.decode(io.read("*a"))
local text, was_truncated = Gemini.truncateHighlight(inp.highlight or "", Gemini.MAX_HIGHLIGHT_CHARS)
local sys_prompt = Gemini.buildSystemPrompt(inp.ctx or {}, inp.target_language or Gemini.DEFAULT_TARGET_LANGUAGE)
local user_msg = Gemini.buildInitialUserMessage(text, inp.ctx or {})
io.write(Stubs.json.encode({
    truncated_text = text,
    was_truncated = was_truncated,
    system_prompt = sys_prompt,
    initial_user_msg = user_msg,
    default_model = Gemini.DEFAULT_MODEL,
    fallback_model = Gemini.DEFAULT_FALLBACK_MODEL,
    max_chars = Gemini.MAX_HIGHLIGHT_CHARS,
    max_turns = Gemini.MAX_FOLLOWUP_TURNS,
}))
"""

LUA_PARSE = LUA_PRELUDE + r"""
local raw = io.read("*a")
local res = Gemini.parseGeminiPayload(raw)
io.write(Stubs.json.encode(res))
"""

def run_lua(script, stdin_bytes):
    out = subprocess.check_output([LUAJIT, "-e", script], input=stdin_bytes)
    return json.loads(out.decode("utf-8"))

def call_gemini_live(api_key, models, system_prompt, contents):
    last_err = None
    for idx, model in enumerate(models):
        url = f"https://generativelanguage.googleapis.com/v1beta/models/{model}:generateContent"
        tcfg = {"thinkingBudget": 0} if "gemini-2.5" in model.lower() else {"thinkingLevel": "minimal"}
        payload = {
            "systemInstruction": {"parts": [{"text": system_prompt}]},
            "contents": contents,
            "generationConfig": {
                "maxOutputTokens": 512,
                "responseMimeType": "application/json",
                "thinkingConfig": tcfg,
            },
        }
        body = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=body,
            headers={
                "x-goog-api-key": api_key,
                "Content-Type": "application/json",
                "Accept": "application/json",
                "Accept-Encoding": "identity",
            },
            method="POST",
        )
        t0 = time.monotonic()
        try:
            with urllib.request.urlopen(req, timeout=15, context=SSL_CTX) as resp:
                raw = resp.read(65537)
                dt = time.monotonic() - t0
                if len(raw) > 65536:
                    return {"ok": False, "error_code": "RESPONSE_TOO_LARGE", "message": "Response exceeded 64 KB cap.", "latency_s": round(dt, 2)}
                parsed = run_lua(LUA_PARSE, raw)
                meta = {}
                try:
                    meta = json.loads(raw.decode("utf-8")).get("usageMetadata", {})
                except Exception:
                    pass
                parsed["model_used"] = model
                parsed["latency_s"] = round(dt, 2)
                parsed["req_bytes"] = len(body)
                parsed["resp_bytes"] = len(raw)
                parsed["tokens_in"] = meta.get("promptTokenCount")
                parsed["tokens_out"] = meta.get("candidatesTokenCount")
                return parsed
        except urllib.error.HTTPError as e:
            raw = e.read()
            dt = time.monotonic() - t0
            last_err = {
                "ok": False,
                "http_status": e.code,
                "model_used": model,
                "latency_s": round(dt, 2),
                "message": f"Gemini returned HTTP {e.code} on {model}.",
            }
            if e.code in (429, 404, 503) and idx < len(models) - 1:
                continue
            return last_err
        except Exception as e:
            dt = time.monotonic() - t0
            return {
                "ok": False,
                "error_code": "NETWORK_ERROR",
                "model_used": model,
                "latency_s": round(dt, 2),
                "message": f"Network error: {e}",
            }
    return last_err or {"ok": False, "message": "Request failed."}

HTML_PAGE = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Kindle PW3 KOReader Simulator — Clarify</title>
<style>
  :root {
    --eink-bg: #f6f6f3;
    --eink-ink: #111111;
    --eink-muted: #555555;
    --eink-border: #111111;
    --eink-soft: #e6e6e1;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    background: #1b1d21;
    color: #e8eaed;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    display: flex;
    justify-content: center;
    align-items: flex-start;
    gap: 28px;
    padding: 24px;
    min-height: 100vh;
  }

  /* Kindle Paperwhite 3 Device Shell (1072x1448 aspect = 460x622 viewport) */
  .pw3-bezel {
    background: #151515;
    border-radius: 26px;
    padding: 26px 26px 46px 26px;
    box-shadow: 0 24px 60px rgba(0,0,0,0.6), inset 0 1px 1px rgba(255,255,255,0.12);
    display: flex;
    flex-direction: column;
    align-items: center;
    flex-shrink: 0;
  }
  .pw3-screen {
    width: 460px;
    height: 622px;
    background: var(--eink-bg);
    color: var(--eink-ink);
    position: relative;
    overflow: hidden;
    border: 2px solid #000;
    display: flex;
    flex-direction: column;
    user-select: text;
  }
  .pw3-brand {
    margin-top: 16px;
    font-size: 15px;
    letter-spacing: 3px;
    color: #666;
    font-weight: 500;
    user-select: none;
  }

  /* KOReader Reader Page */
  .kr-topbar {
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding: 6px 14px;
    font-size: 11px;
    color: var(--eink-muted);
    border-bottom: 1px solid #d8d8d2;
    user-select: none;
  }
  .kr-page {
    flex: 1;
    padding: 18px 22px;
    overflow-y: auto;
    font-family: "Georgia", "Bookerly", "Times New Roman", serif;
    font-size: 15.5px;
    line-height: 1.56;
    text-align: justify;
  }
  .kr-page h2 {
    font-size: 17px;
    margin: 0 0 12px 0;
    font-weight: 700;
    text-align: left;
  }
  .kr-page p {
    margin: 0 0 12px 0;
    text-indent: 1.2em;
  }
  .kr-page p:first-of-type { text-indent: 0; }
  .kr-page ::selection { background: #c9c9c3; color: #000; }
  .kr-footer {
    display: flex;
    justify-content: space-between;
    padding: 5px 14px;
    font-size: 11px;
    color: var(--eink-muted);
    border-top: 1px solid #d8d8d2;
    user-select: none;
  }

  /* Overlay backdrop (tap outside to dismiss) */
  .kr-backdrop {
    position: absolute;
    inset: 0;
    background: rgba(0, 0, 0, 0.14);
    display: none;
    justify-content: center;
    align-items: center;
    z-index: 20;
  }
  .kr-backdrop.open { display: flex; }

  /* KOReader Highlight Dialog */
  .kr-hl-dialog {
    width: 310px;
    background: var(--eink-bg);
    border: 2px solid var(--eink-border);
    border-radius: 8px;
    overflow: hidden;
    box-shadow: 0 6px 20px rgba(0,0,0,0.22);
    user-select: none;
  }
  .kr-hl-grid {
    display: grid;
    grid-template-columns: 1fr 1fr;
  }
  .kr-hl-btn {
    background: var(--eink-bg);
    color: var(--eink-ink);
    border: 0;
    border-bottom: 1px solid #bbb;
    border-right: 1px solid #bbb;
    padding: 12px 8px;
    font-size: 13.5px;
    font-weight: 600;
    cursor: pointer;
  }
  .kr-hl-btn:nth-child(2n) { border-right: 0; }
  .kr-hl-btn:hover { background: var(--eink-soft); }
  .kr-hl-btn.primary { background: #111; color: #fff; }
  .kr-hl-btn.primary:hover { background: #333; }

  /* KOReader Dictionary Popup (single word) */
  .kr-dict-popup {
    width: 380px;
    background: var(--eink-bg);
    border: 2px solid var(--eink-border);
    border-radius: 8px;
    overflow: hidden;
    box-shadow: 0 8px 24px rgba(0,0,0,0.26);
  }
  .kr-titlebar {
    display: flex;
    justify-content: space-between;
    align-items: center;
    padding: 9px 12px;
    border-bottom: 1.5px solid var(--eink-border);
    font-weight: 700;
    font-size: 13.5px;
    user-select: none;
  }
  .kr-x {
    background: none;
    border: 0;
    font-size: 18px;
    line-height: 1;
    cursor: pointer;
    color: var(--eink-ink);
    padding: 0 4px;
  }

  /* Compact Clarify TextViewer (exact 88% width x 62% height of PW3 screen!) */
  .kr-textviewer {
    width: 88%;
    height: 62%;
    background: var(--eink-bg);
    border: 2px solid var(--eink-border);
    border-radius: 8px;
    display: flex;
    flex-direction: column;
    overflow: hidden;
    box-shadow: 0 10px 28px rgba(0,0,0,0.28);
  }
  .kr-tv-body {
    flex: 1;
    padding: 12px 14px;
    overflow-y: auto;
    font-size: 13.5px;
    line-height: 1.48;
    white-space: pre-wrap;
  }
  .kr-tv-buttons {
    border-top: 1.5px solid var(--eink-border);
    user-select: none;
  }
  .kr-btn-row {
    display: flex;
    border-bottom: 1px solid #bbb;
  }
  .kr-btn-row:last-child { border-bottom: 0; }
  .kr-tv-btn {
    flex: 1;
    background: var(--eink-bg);
    color: var(--eink-ink);
    border: 0;
    border-right: 1px solid #bbb;
    padding: 10px 6px;
    font-size: 12.5px;
    font-weight: 600;
    cursor: pointer;
    text-align: center;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }
  .kr-tv-btn:last-child { border-right: 0; }
  .kr-tv-btn:hover:not(:disabled) { background: var(--eink-soft); }
  .kr-tv-btn:disabled { color: #999; cursor: not-allowed; }

  /* TrapWidget / InfoMessage */
  .kr-trap {
    background: var(--eink-bg);
    border: 2px solid var(--eink-border);
    border-radius: 8px;
    padding: 16px 22px;
    font-size: 14px;
    font-weight: 600;
    text-align: center;
    cursor: pointer;
    max-width: 82%;
    box-shadow: 0 8px 24px rgba(0,0,0,0.22);
    user-select: none;
  }

  /* InputDialog */
  .kr-input-dlg {
    width: 82%;
    background: var(--eink-bg);
    border: 2px solid var(--eink-border);
    border-radius: 8px;
    overflow: hidden;
    box-shadow: 0 8px 24px rgba(0,0,0,0.28);
  }
  .kr-input-dlg input {
    width: calc(100% - 24px);
    margin: 12px;
    padding: 9px 10px;
    font-size: 13.5px;
    border: 1.5px solid #111;
    border-radius: 4px;
    background: #fff;
    color: #111;
    outline: none;
  }

  /* Side Controls & Telemetry Panel */
  .side-panel {
    width: 340px;
    display: flex;
    flex-direction: column;
    gap: 14px;
  }
  .card {
    background: #25282e;
    border: 1px solid #353942;
    border-radius: 12px;
    padding: 14px 16px;
  }
  .card h3 {
    margin: 0 0 10px 0;
    font-size: 14px;
    color: #fff;
  }
  .card p, .card li {
    font-size: 12.5px;
    line-height: 1.5;
    color: #c4c8d0;
    margin: 4px 0;
  }
  .pill-row {
    display: flex;
    flex-wrap: wrap;
    gap: 6px;
    margin-top: 6px;
  }
  .pill {
    background: #323640;
    color: #e8eaed;
    border: 1px solid #484e5c;
    border-radius: 6px;
    padding: 6px 10px;
    font-size: 12px;
    cursor: pointer;
  }
  .pill:hover, .pill.active { background: #4a5568; border-color: #90cdf4; }
  .telemetry {
    font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
    font-size: 11.5px;
    background: #17191d;
    padding: 10px;
    border-radius: 8px;
    color: #9ae6b4;
    white-space: pre-wrap;
    min-height: 84px;
  }
</style>
</head>
<body>

<div class="pw3-bezel">
  <div class="pw3-screen" id="screen">
    <div class="kr-topbar">
      <span id="bookTitleTop">Clarify Sample Anthology</span>
      <span id="wifiBadge">Wi-Fi: Auto</span>
    </div>

    <div class="kr-page" id="pageContent"></div>

    <div class="kr-footer">
      <span id="chapterFooter">Chapter 1: The Period</span>
      <span id="pageFooter">Page 1 / 100 (1%)</span>
    </div>

    <!-- Highlight menu backdrop -->
    <div class="kr-backdrop" id="hlBackdrop" onclick="closeBackdrop(event, 'hlBackdrop')">
      <div class="kr-hl-dialog" onclick="event.stopPropagation()">
        <div class="kr-hl-grid">
          <button class="kr-hl-btn primary" onclick="triggerClarifyFromHighlight()">Clarify</button>
          <button class="kr-hl-btn" onclick="closeAllOverlays()">Highlight</button>
          <button class="kr-hl-btn" onclick="openDictFromSelection()">Dictionary</button>
          <button class="kr-hl-btn" onclick="closeAllOverlays()">Wikipedia</button>
          <button class="kr-hl-btn" onclick="closeAllOverlays()">Translate</button>
          <button class="kr-hl-btn" onclick="closeAllOverlays()">Search</button>
        </div>
      </div>
    </div>

    <!-- Single-word Dictionary popup backdrop -->
    <div class="kr-backdrop" id="dictBackdrop" onclick="closeBackdrop(event, 'dictBackdrop')">
      <div class="kr-dict-popup" onclick="event.stopPropagation()">
        <div class="kr-titlebar">
          <span id="dictTitle">Dictionary</span>
          <button class="kr-x" onclick="closeAllOverlays()">&times;</button>
        </div>
        <div class="kr-tv-body" id="dictBody" style="max-height:170px;"></div>
        <div class="kr-tv-buttons">
          <div class="kr-btn-row">
            <button class="kr-tv-btn" style="background:#111;color:#fff;" onclick="triggerClarifyFromDict()">Clarify</button>
            <button class="kr-tv-btn" onclick="closeAllOverlays()">Highlight</button>
            <button class="kr-tv-btn" onclick="closeAllOverlays()">Close</button>
          </div>
        </div>
      </div>
    </div>

    <!-- Thinking TrapWidget backdrop (click anywhere to cancel!) -->
    <div class="kr-backdrop" id="trapBackdrop" onclick="cancelActiveRequest()">
      <div class="kr-trap" id="trapText">Thinking… (tap to cancel)</div>
    </div>

    <!-- Compact Clarify TextViewer Popup (88% x 62%) -->
    <div class="kr-backdrop" id="tvBackdrop" onclick="closeBackdrop(event, 'tvBackdrop')">
      <div class="kr-textviewer" onclick="event.stopPropagation()">
        <div class="kr-titlebar">
          <span id="tvTitle">Clarify</span>
          <button class="kr-x" onclick="closePopup()">&times;</button>
        </div>
        <div class="kr-tv-body" id="tvBody"></div>
        <div class="kr-tv-buttons" id="tvButtons"></div>
      </div>
    </div>

    <!-- Follow-up InputDialog -->
    <div class="kr-backdrop" id="inputBackdrop" onclick="closeBackdrop(event, 'inputBackdrop')">
      <div class="kr-input-dlg" onclick="event.stopPropagation()">
        <div class="kr-titlebar">
          <span>Follow-up question</span>
          <button class="kr-x" onclick="closeInputDialog()">&times;</button>
        </div>
        <input id="followupInput" type="text" placeholder="Ask about this passage…" onkeydown="if(event.key==='Enter') submitCustomFollowup()">
        <div class="kr-tv-buttons">
          <div class="kr-btn-row">
            <button class="kr-tv-btn" onclick="closeInputDialog()">Cancel</button>
            <button class="kr-tv-btn" style="font-weight:700;" onclick="submitCustomFollowup()">Ask</button>
          </div>
        </div>
      </div>
    </div>
  </div>
  <div class="pw3-brand">kindle</div>
</div>

<div class="side-panel">
  <div class="card">
    <h3>How to Test (PW3 Simulator)</h3>
    <ul style="padding-left:18px;margin:0;">
      <li><b>Select any phrase, sentence, or full page</b> with your mouse to open KOReader's highlight menu → click <b>Clarify</b>.</li>
      <li><b>Double-click any single word</b> to open KOReader's Dictionary popup → click <b>Clarify</b>.</li>
      <li>Click the <b>2 follow-up chips</b>, try <b>Ask…</b> (5-turn cap), or <b>click outside the popup</b> to dismiss.</li>
      <li>Re-select the same text to see the <b>instant offline session cache</b>.</li>
    </ul>
  </div>

  <div class="card">
    <h3>Switch Sample Page</h3>
    <div class="pill-row">
      <button class="pill active" onclick="loadChapter(0, this)">Ch 1: Dickens (Full page)</button>
      <button class="pill" onclick="loadChapter(1, this)">Ch 2: Idioms &amp; French</button>
      <button class="pill" onclick="loadChapter(2, this)">Ch 3: Rovelli Physics</button>
    </div>
    <div class="pill-row" style="margin-top:10px;">
      <button class="pill" onclick="selectEntirePage()">Select Whole Page &amp; Clarify</button>
    </div>
  </div>

  <div class="card">
    <h3>Live Plugin Telemetry (Real <code>gemini.lua</code>)</h3>
    <div class="telemetry" id="telemetry">Ready. Highlight any text on the Kindle screen to run askreader.koplugin/gemini.lua live.</div>
  </div>
</div>

<script>
const CHAPTERS = [
  {
    title: "A Tale of Two Cities",
    authors: "Charles Dickens",
    chapter: "Book I: Chapter 1 - The Period",
    progress_pct: 1,
    page: "Page 1 / 380 (1%)",
    paragraphs: [
      "It was the best of times, it was the worst of times, it was the age of wisdom, it was the age of foolishness, it was the epoch of belief, it was the epoch of incredulity, it was the season of Light, it was the season of Darkness, it was the spring of hope, it was the winter of despair, we had everything before us, we had nothing before us, we were all going direct to Heaven, we were all going direct the other way—in short, the period was so far like the present period, that some of its noisiest authorities insisted on its being received, for good or for evil, in the superlative degree of comparison only.",
      "There were a king with a large jaw and a queen with a plain face, on the throne of England; there were a king with a large jaw and a queen with a fair face, on the throne of France. In both countries it was clearer than crystal to the lords of the State preserves of loaves and fishes, that things in general were settled for ever.",
      "It was the year of Our Lord one thousand seven hundred and seventy-five. Spiritual revelations were conceded to England at that favoured period, as at this. Mrs. Southcott had recently attained her five-and-twentieth blessed birthday, of whom a prophetic private in the Life Guards had heralded the sublime appearance by announcing that arrangements were made for the swallowing up of London and Westminster. Even the Cock-lane ghost had been laid only a round dozen of years, after rapping out its messages, as the spirits of this very year last past (supernaturally deficient in originality) rapped out theirs."
    ]
  },
  {
    title: "The Secret History",
    authors: "Donna Tartt",
    chapter: "Book I: Chapter 2",
    progress_pct: 18,
    page: "Page 72 / 400 (18%)",
    paragraphs: [
      "He knew that mailing the letter meant crossing the Rubicon. His later apology rang hollow—an olive branch offered only after the point of no return had already passed.",
      "She smiled bitterly at the sudden l'esprit de l'escalier that struck her on the cab ride home. He was a man of Pyrrhic victories and quiet regrets, carrying himself with the stiff decorum of a Victorian diplomat whose treaty had already expired."
    ]
  },
  {
    title: "The Order of Time",
    authors: "Carlo Rovelli",
    chapter: "Chapter 2: The Loss of Direction",
    progress_pct: 24,
    page: "Page 48 / 200 (24%)",
    paragraphs: [
      "In thermodynamics, time's asymmetry appears not in the fundamental equations of motion—which run equally well forward or backward—but in the statistical drift from low-entropy order toward high-entropy equilibrium.",
      "A broken teacup never leaps back onto the table, not because any microscopic law forbids the reverse trajectory of its molecules, but because the number of disordered arrangements vastly outnumbers the ordered ones. Memory itself relies on this gradient: we remember yesterday rather than tomorrow because forming a record in a brain or a ledger always dissipates heat into the surrounding environment, paying an entropic tax for every certainty we carry forward."
    ]
  }
];

let currentChapter = CHAPTERS[0];
let pendingSelection = "";
let activeSession = null;
let lastLookupCache = null;
let activeAbort = null;
let wifiPending = false;

function logTelemetry(txt) {
  document.getElementById("telemetry").textContent = txt;
}

function loadChapter(idx, btn) {
  currentChapter = CHAPTERS[idx];
  document.querySelectorAll(".side-panel .pill").forEach(b => b.classList.remove("active"));
  if (btn) btn.classList.add("active");
  document.getElementById("bookTitleTop").textContent = currentChapter.title;
  document.getElementById("chapterFooter").textContent = currentChapter.chapter;
  document.getElementById("pageFooter").textContent = currentChapter.page;
  const page = document.getElementById("pageContent");
  page.innerHTML = `<h2>${currentChapter.chapter}</h2>` + currentChapter.paragraphs.map(p => `<p>${p}</p>`).join("");
  closeAllOverlays();
}

function closeAllOverlays() {
  ["hlBackdrop", "dictBackdrop", "trapBackdrop", "tvBackdrop", "inputBackdrop"].forEach(id => {
    document.getElementById(id).classList.remove("open");
  });
}

function closeBackdrop(ev, id) {
  if (ev.target.id === id) {
    if (id === "tvBackdrop") closePopup();
    else document.getElementById(id).classList.remove("open");
  }
}

function closePopup() {
  document.getElementById("tvBackdrop").classList.remove("open");
  activeSession = null;
  if (wifiPending) {
    wifiPending = false;
    document.getElementById("wifiBadge").textContent = "Wi-Fi: Off (auto)";
  }
}

function closeInputDialog() {
  document.getElementById("inputBackdrop").classList.remove("open");
}

// Mouse selection -> Highlight menu; Double click -> Single-word Dictionary popup
const pageEl = document.getElementById("pageContent");
pageEl.addEventListener("dblclick", () => {
  const sel = window.getSelection().toString().trim();
  if (sel && !sel.includes(" ")) {
    pendingSelection = sel;
    document.getElementById("dictTitle").textContent = sel;
    document.getElementById("dictBody").textContent = `(Offline KOReader Dictionary lookup for "${sel}")\n\nTap "Clarify" below to ask AskReader for in-context meaning in ${currentChapter.title}.`;
    closeAllOverlays();
    document.getElementById("dictBackdrop").classList.add("open");
  }
});

pageEl.addEventListener("mouseup", () => {
  setTimeout(() => {
    if (document.getElementById("dictBackdrop").classList.contains("open")) return;
    const sel = window.getSelection().toString().trim();
    if (sel.length >= 2) {
      pendingSelection = sel;
      closeAllOverlays();
      document.getElementById("hlBackdrop").classList.add("open");
    }
  }, 40);
});

function selectEntirePage() {
  pendingSelection = currentChapter.paragraphs.join("\n\n");
  closeAllOverlays();
  runClarify(pendingSelection);
}

function openDictFromSelection() {
  document.getElementById("dictTitle").textContent = pendingSelection.slice(0, 28);
  document.getElementById("dictBody").textContent = `(Offline Dictionary preview for "${pendingSelection.slice(0, 40)}")`;
  closeAllOverlays();
  document.getElementById("dictBackdrop").classList.add("open");
}

function triggerClarifyFromHighlight() {
  const text = pendingSelection;
  window.getSelection().removeAllRanges();
  closeAllOverlays();
  runClarify(text);
}

function triggerClarifyFromDict() {
  const text = pendingSelection;
  window.getSelection().removeAllRanges();
  closeAllOverlays();
  runClarify(text);
}

function cancelActiveRequest() {
  if (activeAbort) {
    activeAbort.abort();
    activeAbort = null;
  }
  document.getElementById("trapBackdrop").classList.remove("open");
  logTelemetry("Cancelled by tap (Trapper:dismissableRunInSubprocess killed cleanly).");
}

function normalizeKey(text, ctx) {
  return `${ctx.title}|${ctx.chapter}|${text.replace(/\s+/g, " ").trim()}`;
}

async function runClarify(highlightText) {
  const ctx = {
    title: currentChapter.title,
    authors: currentChapter.authors,
    chapter: currentChapter.chapter,
    progress_pct: currentChapter.progress_pct
  };
  const cacheKey = normalizeKey(highlightText, ctx);
  if (lastLookupCache && lastLookupCache.cacheKey === cacheKey) {
    activeSession = {
      highlightText: lastLookupCache.highlightText,
      wasTruncated: lastLookupCache.wasTruncated,
      systemPrompt: lastLookupCache.systemPrompt,
      contents: JSON.parse(JSON.stringify(lastLookupCache.contents)),
      entries: [{ answer: lastLookupCache.answer }],
      followups: [...lastLookupCache.followups],
      turns: 0
    };
    logTelemetry("SESSION CACHE HIT (0ms, offline — zero Wi-Fi wake, zero API call!)");
    renderPopup(activeSession, false);
    return;
  }

  document.getElementById("wifiBadge").textContent = "Wi-Fi: Online";
  wifiPending = true;
  document.getElementById("trapBackdrop").classList.add("open");
  activeAbort = new AbortController();

  try {
    const resp = await fetch("/api/clarify", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ highlight: highlightText, ctx }),
      signal: activeAbort.signal
    });
    const data = await resp.json();
    document.getElementById("trapBackdrop").classList.remove("open");
    activeAbort = null;

    if (!data.ok) {
      logTelemetry(`ERROR (${data.error_code || data.http_status}): ${data.message}`);
      alert(data.message);
      return;
    }

    const baseContents = [
      { role: "user", parts: [{ text: data.initial_user_msg }] },
      { role: "model", parts: [{ text: data.raw_model_text || data.answer }] }
    ];
    lastLookupCache = {
      cacheKey,
      highlightText: data.truncated_text,
      wasTruncated: data.was_truncated,
      systemPrompt: data.system_prompt,
      contents: baseContents,
      answer: data.answer,
      followups: data.followups || ["Simpler"]
    };

    activeSession = {
      highlightText: data.truncated_text,
      wasTruncated: data.was_truncated,
      systemPrompt: data.system_prompt,
      contents: JSON.parse(JSON.stringify(baseContents)),
      entries: [{ answer: data.answer }],
      followups: data.followups || ["Simpler"],
      turns: 0
    };

    logTelemetry(
      `Model: ${data.model_used}\n` +
      `Latency: ${data.latency_s}s | JSON fallback: ${!!data.used_fallback_parse}\n` +
      `Payload: ${data.req_bytes} B in / ${data.resp_bytes} B out (64 KB cap)\n` +
      `Tokens: ${data.tokens_in} in / ${data.tokens_out} out | Words: ${data.answer.split(/\s+/).length}\n` +
      `Selection: ${highlightText.length} chars (20,000 cap)`
    );
    renderPopup(activeSession, false);
  } catch (e) {
    if (e.name !== "AbortError") {
      document.getElementById("trapBackdrop").classList.remove("open");
      logTelemetry("Fetch error: " + e.message);
    }
  }
}

function formatEntries(session, maxEntries) {
  const parts = [];
  if (session.wasTruncated) parts.push("[Selection truncated to 20,000 characters]");
  const lim = maxEntries || session.entries.length;
  for (let i = 0; i < Math.min(lim, session.entries.length); i++) {
    const e = session.entries[i];
    if (e.question) parts.push(`Q: ${e.question}\n\nA: ${e.answer}`);
    else parts.push(e.answer);
  }
  if (!maxEntries && session.turns >= 5) {
    parts.push("[Follow-up limit reached (5/5). Close and highlight again to start a new thread.]");
  }
  return parts.join("\n\n");
}

function renderPopup(session, isFollowup) {
  const preview = session.highlightText.replace(/\s+/g, " ").trim();
  const shortPrev = preview.length > 32 ? preview.slice(0, 32) + "…" : preview;
  document.getElementById("tvTitle").textContent = "Clarify: " + shortPrev;

  const fullText = formatEntries(session);
  const bodyEl = document.getElementById("tvBody");
  bodyEl.textContent = fullText;

  const btnBox = document.getElementById("tvButtons");
  btnBox.innerHTML = "";
  const canFollowup = session.turns < 5;

  if (canFollowup && session.followups && session.followups.length > 0) {
    const row = document.createElement("div");
    row.className = "kr-btn-row";
    session.followups.slice(0, 2).forEach(chip => {
      const b = document.createElement("button");
      b.className = "kr-tv-btn";
      b.textContent = chip;
      b.onclick = () => submitFollowup(chip);
      row.appendChild(b);
    });
    btnBox.appendChild(row);
  }

  const row2 = document.createElement("div");
  row2.className = "kr-btn-row";
  const askBtn = document.createElement("button");
  askBtn.className = "kr-tv-btn";
  askBtn.textContent = "Ask…";
  askBtn.disabled = !canFollowup;
  askBtn.onclick = () => {
    document.getElementById("followupInput").value = "";
    document.getElementById("inputBackdrop").classList.add("open");
    document.getElementById("followupInput").focus();
  };
  const closeBtn = document.createElement("button");
  closeBtn.className = "kr-tv-btn";
  closeBtn.textContent = "Close";
  closeBtn.onclick = closePopup;
  row2.appendChild(askBtn);
  row2.appendChild(closeBtn);
  btnBox.appendChild(row2);

  document.getElementById("tvBackdrop").classList.add("open");

  if (isFollowup && session.entries.length > 1) {
    const earlier = formatEntries(session, session.entries.length - 1);
    const ratio = Math.min(1, earlier.length / fullText.length);
    bodyEl.scrollTop = Math.floor(bodyEl.scrollHeight * ratio);
  } else {
    bodyEl.scrollTop = 0;
  }
}

function submitCustomFollowup() {
  const q = document.getElementById("followupInput").value.trim();
  if (!q) return;
  closeInputDialog();
  submitFollowup(q);
}

async function submitFollowup(question) {
  if (!activeSession || activeSession.turns >= 5) return;
  const nextContents = [
    ...activeSession.contents,
    { role: "user", parts: [{ text: question }] }
  ];

  document.getElementById("trapBackdrop").classList.add("open");
  activeAbort = new AbortController();

  try {
    const resp = await fetch("/api/followup", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ system_prompt: activeSession.systemPrompt, contents: nextContents }),
      signal: activeAbort.signal
    });
    const data = await resp.json();
    document.getElementById("trapBackdrop").classList.remove("open");
    activeAbort = null;

    if (!data.ok) {
      logTelemetry(`FOLLOW-UP ERROR: ${data.message}`);
      alert(data.message);
      return;
    }

    activeSession.contents = [
      ...nextContents,
      { role: "model", parts: [{ text: data.raw_model_text || data.answer }] }
    ];
    activeSession.entries.push({ question, answer: data.answer });
    activeSession.turns += 1;
    activeSession.followups = data.followups || ["Simpler"];

    logTelemetry(
      `Follow-up Turn ${activeSession.turns}/5 | Model: ${data.model_used}\n` +
      `Latency: ${data.latency_s}s | JSON fallback: ${!!data.used_fallback_parse}\n` +
      `Payload: ${data.req_bytes} B in / ${data.resp_bytes} B out\n` +
      `Tokens: ${data.tokens_in} in / ${data.tokens_out} out | Words: ${data.answer.split(/\s+/).length}`
    );
    renderPopup(activeSession, true);
  } catch (e) {
    if (e.name !== "AbortError") {
      document.getElementById("trapBackdrop").classList.remove("open");
      logTelemetry("Fetch error: " + e.message);
    }
  }
}

loadChapter(0);
</script>
</body>
</html>
"""

class SimHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send_json(self, code, obj):
        raw = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        if self.path == "/" or self.path.startswith("/?"):
            raw = HTML_PAGE.encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        else:
            self.send_error(404)

    def do_POST(self):
        api_key = os.environ.get("GEMINI_API_KEY", "").strip()
        if not api_key:
            self._send_json(400, {"ok": False, "message": "GEMINI_API_KEY not set in simulator environment."})
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8"))

        if self.path == "/api/clarify":
            prep = run_lua(LUA_PREP, json.dumps(body).encode("utf-8"))
            contents = [{"role": "user", "parts": [{"text": prep["initial_user_msg"]}]}]
            res = call_gemini_live(api_key, [prep["default_model"], prep["fallback_model"]], prep["system_prompt"], contents)
            res["truncated_text"] = prep["truncated_text"]
            res["was_truncated"] = prep["was_truncated"]
            res["system_prompt"] = prep["system_prompt"]
            res["initial_user_msg"] = prep["initial_user_msg"]
            self._send_json(200, res)
        elif self.path == "/api/followup":
            res = call_gemini_live(
                api_key,
                ["gemini-flash-lite-latest"],
                body["system_prompt"],
                body["contents"],
            )
            self._send_json(200, res)
        else:
            self.send_error(404)

class ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True

if __name__ == "__main__":
    with ReusableTCPServer(("127.0.0.1", PORT), SimHandler) as httpd:
        print(f"PW3 KOReader Simulator running at http://127.0.0.1:{PORT}", flush=True)
        httpd.serve_forever()
