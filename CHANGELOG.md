# Changelog

All notable changes to **Clarify (`clarify.koplugin`)** are documented in this file.

## [1.0.0] — 2026-12-29

Initial public release of **Clarify (`clarify.koplugin`)**.

### Highlights
- **Two complementary actions (`Clarify` & `Phrasing`):**
  - **`Clarify`** explains what a highlighted passage means in context using book title, author, chapter, reading progress `%`, established earlier story/premises, and surrounding text (`~1,200` chars before / `~150` after for Latin & Cyrillic; `~450` before / `~60` after for Japanese, Chinese, and Korean; tight sentence-bounded `after` on PDF when mid-sentence) without spoiling later sections. Also hooks KOReader's single-word Dictionary popup where supported.
  - **`Phrasing`** sits right beside **`Clarify`** on short single-line selections (`≤ 80` Latin/Cyrillic or `≤ 30` CJK/Hangul chars; auto-hidden on longer paragraphs) to unpack *why* an expression is worded that way—collocations, idioms, four-character compounds, register/tone, and partial-expression reconstruction across selection edges.
- **1-tap mode switch, follow-ups & native Save to Note:**
  - Compact `TextViewer` popup (`88% × 62%`) with 2 follow-up chips, **`Ask…`** custom follow-ups (up to 5 turns), **`Save`** (attaches `[Clarify]` and `[Phrasing]` blocks side by side to KOReader's native EPUB/PDF highlight notes without overwriting manual notes), **`Lang`** quick picker, and 1-tap **`Clarify` ↔ `Phrasing`** switching on short selections (`Close` on longer paragraphs; always closeable via top-right `×` or tapping outside).
- **9 output languages (`Book` + 8 languages):**
  - Defaults to the book's language (`Book`), with a 2-column quick picker for **Book (Auto), English (`EN`), Vietnamese (`VI`), Japanese (`JA`), Chinese Simplified (`ZH`), Korean (`KO`), French (`FR`), German (`DE`), and Russian (`RU`)** and a 12-entry per-mode/language session cache.
- **3-way one-time API key setup (`keysetup.lua` lazy-loaded):**
  - **Scan QR (Phone / PC):** Temporary local Wi-Fi server (`ports 8091–8099`, 6-char token, Kindle `iptables` cleanup, 180s auto-timeout, zero key logging) with both QR code and short LAN URL.
  - **Type on device:** Native `InputDialog` right from KOReader.
  - **USB / SSH:** Plain `koreader/settings/clarify.lua` config file (preserved across plugin updates; automatically migrates legacy `askreader.lua` settings).
- **Built for older e-ink devices (verified on Kindle Paperwhite 3, KOReader `v2026.03`):**
  - Non-blocking forked HTTPS subprocess (`verify = "peer"`, TLS 1.2+, 64 KB response cap, 23s watchdog, API key redaction, deferred Wi-Fi teardown).
  - Rolling default model (`gemini-flash-lite-latest`) with `7s` fast-fail + 1 automatic fresh-socket retry on stalled Wi-Fi wake or transient `503`, plus 1-tap **Retry** (and **Set API key…** on HTTP `401`/`403`).
  - Toggleable **`Loading style: Card / Compact`** under **Tools → Clarify** with a custom 1-bit pixel 3-star sparkle cluster (`ClarifySparkWidget`, zero extra font assets) and `0.1s` completion flash.
  - Clean 4-row **Tools → Clarify** menu with live **API status** test.
  - `62/62` automated LuaJIT 2.1 unit & integration tests.
