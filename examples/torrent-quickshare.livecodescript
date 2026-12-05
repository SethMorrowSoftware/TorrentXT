script "quickShareApp"

-- torrent-quickshare.livecodescript - the SIMPLEST possible TorrentXT demo:
-- drag a file onto the window, get a short code, send the code to a friend;
-- they paste it in and the file transfers straight from your machine to theirs.
-- No server, no upload, no size limit - it is plain peer-to-peer BitTorrent with
-- the DHT finding the peers, wrapped in a one-card stack.
--
-- HOW TO USE: open OXT, make a one-card stack, paste THIS into the STACK script
-- (Object > Stack Script), then close+reopen. It builds its own UI and starts a
-- TorrentXT session. Needs only the loaded org.openxtalk.library.torrent.
--
-- THE DEMO (two machines, both running this stack):
--   1. On machine A, drag a file onto the drop area (or click it to choose one).
--      A 40-character SHARE CODE appears. Click Copy and send it to machine B.
--   2. On machine B, paste the code into "Receive a file" and click Download.
--   3. The file transfers A -> B while A keeps this window open. Watch the
--      Transfers list fill in on both ends.
-- The code is the torrent's content address (its info-hash): it both names the
-- file and lets the DHT introduce the two machines, so no tracker or server is
-- needed. Keep the sending window open until your friend has the whole file.
--
-- OPTIONAL ENCRYPTION: type a passphrase before dropping a file and it is
-- encrypted end-to-end with SodiumXT (libsodium): the key is derived with Argon2id
-- and the file is sealed with crypto_secretstream. Only the CIPHERTEXT (under a
-- neutral .enc name) ever hits the swarm; the real filename and the salt ride
-- inside the (now longer) share code, and the passphrase - which you give your
-- friend separately - is what unlocks the bytes. The receiver types the same
-- passphrase; it is checked UP FRONT against a small authenticator in the code,
-- so a wrong passphrase is caught immediately and nothing is downloaded. On a
-- correct passphrase the file downloads, unlocks automatically, and the encrypted
-- .enc copy is cleaned up so only the real file is left. The encryption features
-- REQUIRE the SodiumXT extension (org.openxtalk.library.sodium); plain sharing
-- works without it.
--
-- Single-thread playbook: a 250 ms poll drains events and a 1 s loop repaints the
-- Transfers list. The heavy bytes move on libtorrent's own threads, never script.
--
-- HONESTY (the suite convention): the torrent surface this demo drives is
-- engine-proven through the member harness (tests/torrent-selftest.livecodescript,
-- 101/101 on Windows 2026-08-17, 08-20 and 08-24, 106/106 on 2026-09-24; the
-- ledger is in torrentxt/CLAUDE.md), but no dated engine pass of THIS demo is recorded
-- there, and its UI was unified onto the suite kit 2026-08-14 - the rebuilt
-- chrome is verified statically; needs an OXT re-pass. (This paragraph used
-- to cite "demo passes recorded in torrentxt/CLAUDE.md"; the ledger holds
-- harness and transport rows only.) The clearweb socket + UPnP + local-IP layers below keep their own
-- standing NEEDS-AN-ON-ENGINE-PASS notes (flagged VERIFY at each site), and
-- every ox* call still needs the on-engine pass with a live Tor daemon.
--
-- THE LOOK is the suite UI kit, carried verbatim between the marker lines
-- (master: tools/ui-kit.livecodescript; the drift gate holds every copy
-- byte-identical). Change the look in the master, never here.

-- ---- stack-local state -------------------------------------------------------
local sSession          -- the live session handle (0/empty = none)
local sPolling          -- "true" while the poll/repaint loops are armed
local sShareCode        -- the most recent file's share code (plain hash or BTXQS1:)
local sCanEncrypt       -- "true" if SodiumXT (libsodium) is installed + working
local sEncryptWhy       -- why the probe said no (empty while healthy); an ABI
                        --   skew names itself here, and qsEncryptAdvice reads it
local sPendingKey       -- array: info-hash -> 32-byte file key, for a download to decrypt
local sPendingName      -- array: info-hash -> original filename, for that download
local sXferName         -- array: info-hash -> real name to SHOW locally (swarm sees .enc)
local sTempEnc          -- array: info-hash -> temp .enc path we made (cleaned on close)
-- Fleet-audit fixes: a pasted code can wait forever for metadata (dead code,
-- offline friend, cold DHT), so each magnet add gets ONE spoken diagnosis
-- after its window (nothing is aborted); and every oxWrite goes through
-- qsOxWriteChecked, which logs the FIRST failure per stream.
local sMetaWait         -- array: torrent handle -> ms clock when the add started
local sMetaHinted       -- array: torrent handle -> "true" once the hint was given
local sOxWriteFailed    -- array: stream -> "true" once its first oxWrite failure logged

-- OnionXT (optional Tor anonymity, Model C). When the Tor toggle is on, a file's
-- bytes travel over an OnionXT onion stream (both IPs hidden) and NO torrent is
-- created. All of this is inert unless sHasOnion. See the ox* wiring below.
local sHasOnion         -- "true" if OnionXT loads AND SodiumXT works (probed once)
local sTorReady         -- "true" if Tor is bootstrapped + ready (LIVE cache; re-checked at use)
local sTorSend          -- "true" while the "Send privately over Tor" toggle is armed
local sWebServe         -- "true" while the "Serve as web download" checkbox is on
local sOnionTriedTB     -- "true" once we have retried the Tor Browser control port pair
local sActiveShare      -- array: the one live anon share (service, path, name, enc, salt, verify, ...)
local sOnionXfers       -- array: stream handle -> {name,dir,enc,total,got,state} for the transfers view
-- per send-stream state (keyed by the stream handle)
local sTxPath           -- array: stream -> path of the file we are streaming out
local sTxOffset         -- array: stream -> bytes sent so far (progress)
local sTxTotal          -- array: stream -> total bytes to send
local sTxDeadline       -- array: stream -> the milliseconds of the last send (idle watchdog)
local sTxReq            -- array: stream -> inbound request bytes accumulated before we start
local sTxMode           -- array: stream -> "btxo" (app protocol) or "http" (browser)
local sTxRaw            -- array: stream -> "true" for an HTTP body (raw bytes, no framing)
-- per receive-stream state (keyed by the stream handle)
local sRxBuf            -- array: stream -> reassembly buffer (drained + compacted each call)
local sRxState          -- array: stream -> "header" / "body" / "done"
local sRxTmp            -- array: stream -> temp output path we are writing into
local sRxName           -- array: stream -> real (sanitized) filename to save as
local sRxEnc            -- array: stream -> nonzero if the payload is a SodiumXT .enc
local sRxTotal          -- array: stream -> total payload bytes expected
local sRxGot            -- array: stream -> payload bytes written so far
local sRxKey            -- array: stream -> 32-byte file key (encrypted receive), else empty
local sRxSave           -- array: stream -> save folder for this receive
local sRxDeadline       -- array: stream -> the milliseconds of the last data (idle watchdog)
-- Folder web-server state (Model C, but for a whole FOLDER). When a FOLDER is
-- dropped with Tor on, we do not create a torrent and do not use the single-file
-- BTXO transfer; instead we serve the folder as a browsable web page over the onion
-- (an auto directory listing + streamed, Range-capable file downloads), so a visitor
-- just opens http://<onion>/ in Tor Browser. A folder web server needs CONCURRENT
-- connections (page, icons, downloads), so this path keeps per-stream state and does
-- NOT use the single-file busy gate. Keyed by the OnionXT stream handle.
local sFsReq            -- array: stream -> accumulated inbound HTTP request bytes
local sFsServed         -- array: stream -> "true" once we have begun answering it
local sFsTxPath         -- array: stream -> disk path of the file being streamed out
local sFsTxPos          -- array: stream -> next byte offset to read (0-based; honours a Range)
local sFsTxRemaining    -- array: stream -> bytes still to send (respects a Range)
local sFsTxName         -- array: stream -> the file's leaf name (for the log)
local sFsTxDeadline     -- array: stream -> the milliseconds of the last activity (watchdog)
local sFsMethod         -- array: stream -> the current request's method (HEAD must send no body)
-- Dynamic routes (the light xTalk backend). A hosted web app can call back into
-- this stack: sHttpRoutes maps METHOD + path to the name of an xTalk handler that
-- answers the request (see qsHttpRoute / qsHttpReply below). Works over BOTH
-- transports; on the direct web link a route sits under the token, e.g.
-- http://<ip>:<port>/<token>/_qs/info. Keyed by qsRouteKey, case-exact since
-- 2026-09-25: a table keyed by the path text answered GET /_EDIT out of the /_edit
-- route on the engine, which folds array keys (qsRouteKey says why).
local sHttpRoutes       -- array: qsRouteKey(method, path) -> handler name in this script
-- The optional live WEB EDITOR (Phase C). Turns the served folder read-WRITE from a
-- browser, so it is deliberately locked down: OFF by default; a SodiumXT (Argon2id)
-- edit password; a random per-login session token; and - the hard rule - editing is
-- LAN-ONLY (a request from a non-local peer, or any Tor request, is refused), while
-- the site itself stays publicly shareable. Every write path is confined to the
-- served root by qsEditSafePath (the security linchpin, adversarially golden-tested).
local sEditOn           -- "true" when the editor is enabled for this session
local sEditSalt         -- Argon2id salt for the edit password
local sEditVerify       -- sxSecretBox verifier: proves a login password is correct
local sEditSession      -- the current valid edit-session token (random hex), or empty
-- Clearweb (direct, non-Tor) web sharing. A plain LiveCode socket HTTP server serves
-- a file/folder to any browser at http://<ip>:<port>/<token>/... . TorrentXT's
-- libtorrent opens the router port automatically (btMapPort / UPnP-NAT-PMP) and
-- discovers the public IP (the externalIp event), so no manual port forwarding is
-- needed when the router cooperates; the LAN link always works. The <token> (a random
-- capability string) means an open port is not an open directory to port-scanners.
-- Uses LiveCode's own sockets (accept/read/write/close), mirroring OnionXT's proven
-- on-engine idiom. NEEDS AN ON-ENGINE PASS - the socket + UPnP + local-IP layers are
-- the most engine-dependent code here (flagged VERIFY at each site).
local sWebShare         -- "true" while the "Share via web link" toggle is armed
local sCwActive         -- "true" while a clearweb share is live
-- sCwActive is EMPTY until the first share starts (nothing initialises it), so every
-- guard reads `is not "true"`, never `not sCwActive`: `not` of an empty value is not a
-- boolean, and whether the engine throws on it is unrecorded. qsStop runs qsStopClearweb
-- BEFORE btStopSession, so a throw there would have skipped the session teardown for
-- anyone who closed the demo without ever sharing a web link. nocloud made the same
-- change at all its sites on 2026-08-14 (6471f5f); this copy caught up 2026-09-24.
local sCwKind           -- "file" or "folder"
local sCwRoot           -- the shared folder (no trailing slash), for a folder share
local sCwFilePath       -- the shared file's full path, for a file share
local sCwFileName       -- the shared file's leaf name, for a file share
local sCwName           -- display name (file leaf or folder leaf)
local sCwToken          -- the random capability token that gates every request
local sCwPort           -- the TCP port the listener + the port-map use
local sCwMapId          -- the btMapPort mapping id (0 = none/no UPnP)
local sCwMapped         -- "true" once a portMapped event confirms the router opened it
local sCwExtIp          -- the discovered public IP (from the externalIp event), or empty
local sCwLanIp          -- the best-effort LAN IP for the local link
-- per-connection state, keyed by the LiveCode socket id
local sCwReq            -- array: socket -> accumulated inbound HTTP request bytes
local sCwServed         -- array: socket -> "true" once we have begun answering it
local sCwTxPath         -- array: socket -> disk path of the file being streamed out
local sCwTxPos          -- array: socket -> next byte offset to read (0-based; honours a Range)
local sCwTxRemaining    -- array: socket -> bytes still to send (respects a Range)
local sCwTxName         -- array: socket -> the file's leaf name (for the log)
local sCwMethod         -- array: socket -> the current request's method (HEAD must send no body)

-- Optional end-to-end encryption (mirrors the channels demo), via SodiumXT
-- (libsodium). A passphrase turns a share into ciphertext under a NEUTRAL name:
-- the swarm only ever sees the .enc blob, the real filename and the Argon2id salt
-- ride inside the share code, and the passphrase (shared separately) is what
-- actually unlocks the bytes. Requires the org.openxtalk.library.sodium extension.
constant kCodePrefix = "BTXQS1:" -- marks an encrypted share code (vs a bare hash)
-- a fixed token sealed with the file key and carried in the share code, so the
-- receiver can verify the passphrase LOCALLY before downloading anything (a wrong
-- passphrase never pulls a useless .enc to disk).
constant kQsVerify = "BTXQSVERIFY"

-- ---- OnionXT (optional Tor anonymity) constants ------------------------------
-- Model C: with the Tor toggle on, the file's bytes ride an OnionXT onion stream
-- (both IPs hidden) and NO torrent is created. Requires the OnionXT extension +
-- SodiumXT + a LOCAL Tor daemon. Every ox* call is against OnionXT's published
-- ABI; verified statically here, needs an on-engine OXT pass with a running Tor
-- daemon (the project convention). See the suite's docs/ONIONXT-INTEGRATION-PLAN.md.
constant kTorCodePrefix = "BTXTOR1:"   -- marks an anonymous (Tor) share code
constant kOnionMagic = "BTXO"          -- 4 ASCII bytes: file-stream frame sync + go request
constant kOnionVer = 1                 -- stream protocol version
constant kOnionVPort = 80              -- the onion service's advertised virtual port
constant kOnionChunk = 65536           -- 64 KiB: max payload bytes in one data frame
constant kFlagEnc = 1                  -- header flags bit0: payload is a SodiumXT .enc
constant kOnionPumpTick = 15           -- ms between send-pump frames (never a tight loop)
constant kOnionSendTimeout = 30000     -- ms idle watchdog, sender
constant kOnionRecvTimeout = 60000     -- ms idle watchdog, receiver (Tor is slow)
constant kOnionPublishTimeout = 90000  -- ms to wait for the onion descriptor to upload
constant kOnionMaxName = 1024          -- reject a header nameLen beyond this (anti-DoS)
constant kOnionMaxTotal = 8589934592   -- 8 GiB payload ceiling; reject a larger header
constant kFsMaxReq = 262144            -- web server: refuse an HTTP request (head + body) > 256 KB
constant kCwTokenBytes = 16            -- clearweb capability token: 16 random bytes (128 bits)
constant kEditTokenBytes = 24          -- live-editor session token: 24 random bytes (192 bits)
constant kEditVerify = "BTXEDIT1"      -- plaintext sealed under the edit key to prove a login
constant kEditMaxDepth = 32            -- editor file listing: recursion depth ceiling (anti-loop)
constant kEditMaxFileBytes = 262144    -- editor: biggest file it will read/save (256 KB; a save
                                       -- is additionally bounded by kFsMaxReq at the transport)
constant kAnonSizeWarn = 268435456     -- 256 MiB: warn (never block) above this, anon path
constant kTorSocksPort = "9050"        -- system/standalone tor
constant kTorControlPort = "9051"
constant kTorSocksPortTB = "9150"      -- Tor Browser
constant kTorControlPortTB = "9151"

-- Bump when the generated UI changes; qsBuild rebuilds the controls on a mismatch
-- so updating the script in a SAVED stack picks up the new layout (passphrase
-- fields and all) instead of keeping the old controls around.
constant kQsUiVersion = "qs-kit2-1"
-- seconds a magnet-style download may sit without metadata before the one-time
-- diagnosis line is logged (the download itself keeps waiting)
constant kQsMetaHintSecs = 60

-- ==== SUITE UI KIT v2 BEGIN (verbatim copy; master: tools/ui-kit.livecodescript; gate: tools/check-ui-kit-drift.py) ====
-- The family look as one carried block: the kit owns colors, chrome, and
-- control construction; the adopting demo owns layout (explicit rects) and
-- logic. Builders are idempotent (create-if-missing), so a rebuild on
-- reopen is safe. Do not edit this block in place: change the master and
-- re-carry it.
constant kUiBg = "240,242,246"
constant kUiCard = "255,255,255"
constant kUiCardLine = "225,229,236"
constant kUiAccent = "44,90,160"
constant kUiAccentText = "255,255,255"
constant kUiAccentSub = "199,216,241"
constant kUiInk = "28,34,46"
constant kUiInkSoft = "95,104,118"
constant kUiMuted = "138,146,158"
constant kUiOk = "23,128,63"
constant kUiWarn = "150,110,40"
constant kUiBad = "176,58,46"
constant kUiFieldLine = "203,210,222"
constant kUiCodeBg = "244,246,250"
constant kUiCodeLine = "210,217,229"

-- The platform's own terminal face for codes, keys, tables and logs, so
-- the monospace surfaces look native instead of typewriter-Courier. A
-- missing face substitutes the engine default - a soft, safe failure.
function uiMonoFont
   if the platform is "MacOS" then
      return "Menlo"
   else if the platform is "Win32" then
      return "Consolas"
   end if
   return "DejaVu Sans Mono"
end uiMonoFont

-- The window chrome every adopter shares: stack size, page ground, the
-- title band, and the one status line under it (write it with uiStatus).
-- pBandH is optional (default 30); a taller band leaves room for an
-- adopter's tagline or status pill, placed by the adopter.
command uiChrome pTitle, pWidth, pHeight, pBandH
   local tFH
   if pBandH is empty then
      put 30 into pBandH
   end if
   set the width of this stack to pWidth
   set the height of this stack to pHeight
   -- The page ground has NO text colour, on purpose: every control on the
   -- card inherits one, and a native push button's face is the theme's -
   -- dark in the dark appearance - so kUiInk here would put dark words on
   -- it. Each builder below that puts words on a colour of the kit's sets
   -- their colour itself (tools/check-ui-kit-text-colour.py holds that).
   set the backgroundColor of this card to kUiBg
   set the title of this stack to pTitle
   uiGfx "uiBand", "0,0," & pWidth & "," & pBandH
   set the style of graphic "uiBand" to "rectangle"
   set the filled of graphic "uiBand" to true
   set the backgroundColor of graphic "uiBand" to kUiAccent
   set the lineSize of graphic "uiBand" to 0
   uiLabel "uiTitle", "  " & pTitle, "0,0," & pWidth & "," & pBandH, 15
   set the foregroundColor of field "uiTitle" to kUiAccentText
   set the textStyle of field "uiTitle" to "bold"
   -- center the title on the band midline by MEASURED height (never guess
   -- font metrics - the family's OXT passes clipped hand-sized labels)
   put the formattedHeight of field "uiTitle" into tFH
   if tFH > 0 and tFH < pBandH then
      set the height of field "uiTitle" to tFH
      set the top of field "uiTitle" to ((pBandH - tFH) div 2)
   end if
   uiLabel "uiStatus", empty, "16," & (pBandH + 4) & "," & (pWidth - 16) & "," & (pBandH + 22), 11
end uiChrome

-- The status line, colored by what it reports: "ok", "warn", "bad", or
-- anything else for neutral/muted. Demos route probe results through this
-- so a stack that cannot run says so in red, at the top, immediately.
command uiStatus pText, pKind
   -- PIN THE STACK, THEN CHECK THE FIELD EXISTS. Both halves were missing and
   -- both are load-bearing on a TIMER-driven call.
   --
   -- An unqualified `field "uiStatus"` resolves against the DEFAULTSTACK, not
   -- against the stack whose script is running. Inside openStack those are the
   -- same thing, which is why every demo's startup status line always worked.
   -- A handler arriving from `send ... in` has no such guarantee: with a second
   -- stack in front, the write lands in the wrong stack or resolves to nothing.
   --
   -- THE PIN RESTS ON THE DOCUMENTED RESOLUTION RULE, NOT ON A THROW WE SAW.
   -- This comment used to cite enet-lan-chat's once-a-second dashboard throwing
   -- "Chunk: error in object expression" REPEATEDLY on 2026-08-18, and dht-chat
   -- hiding the same fault behind a guard. Neither half held up: that throw was
   -- the ARGUMENT at the call site (`the number of keys of sPeers`, which does
   -- not parse - OXT-ENGINE-NOTES 1.7) and never reached uiStatus at all, and
   -- the guard credited to the kit was dht-chat's own wxSetStatus wrapper - the
   -- master had no existence check until the same commit that added this pin.
   -- What a guarded call site WOULD do if the defaultStack diverged is fail
   -- silently, which is the argument for a gate rather than for more guards.
   -- See OXT-ENGINE-NOTES 5.3, now classed DOCUMENTED.
   --
   -- The pin is holde-em's idiom, engine-proven there, and its comment names
   -- this exact hazard. The existence check stays as well: a demo may call the
   -- status line before its chrome is built, and a cosmetic line must never
   -- take down a poll chain.
   set the defaultStack to the short name of this stack
   if there is no field "uiStatus" then
      exit uiStatus
   end if
   put pText into field "uiStatus"
   if pKind is "ok" then
      set the foregroundColor of field "uiStatus" to kUiOk
   else if pKind is "warn" then
      set the foregroundColor of field "uiStatus" to kUiWarn
   else if pKind is "bad" then
      set the foregroundColor of field "uiStatus" to kUiBad
   else
      set the foregroundColor of field "uiStatus" to kUiInkSoft
   end if
end uiStatus

-- A static caption at a FIXED rect (idempotent, borderless, transparent).
-- Use uiWrap instead when the text may wrap or the exact height matters.
command uiLabel pName, pText, pRect, pSize
   if there is no field pName then
      create field
      set the name of the last field to pName
   end if
   set the rect of field pName to pRect
   set the lockText of field pName to true
   set the borderWidth of field pName to 0
   set the opaque of field pName to false
   set the threeD of field pName to false
   set the textSize of field pName to pSize
   set the foregroundColor of field pName to kUiInk
   put pText into field pName
end uiLabel

-- A caption FIT to its measured text height (top pinned). The fit does
-- double duty: it prevents clipping (hand-sized rects clipped text on a
-- real Windows pass), and it makes `the height of field` equal the TEXT
-- height, which midline centering relies on. GUARD: only resize on a sane
-- measurement - a 0/blank formattedHeight (possible before the window is
-- fully realized) would collapse the label. Empty labels are skipped
-- (they receive their text later).
command uiWrap pName, pText, pRect, pSize
   local tOldDelim, tTop, tFH
   uiLabel pName, pText, pRect, pSize
   if pText is not empty then
      put the itemDelimiter into tOldDelim
      set the itemDelimiter to comma
      put item 2 of pRect into tTop
      set the itemDelimiter to tOldDelim
      put the formattedHeight of field pName into tFH
      if tFH > 0 then
         set the height of field pName to tFH
         set the top of field pName to tTop
      end if
   end if
end uiWrap

-- A small, muted caption (hints, toggle descriptions, empty states).
command uiCap pName, pText, pRect
   uiWrap pName, pText, pRect, 10
   set the foregroundColor of field pName to kUiMuted
end uiCap

-- A numbered bold section header with a hairline divider placed below the
-- label's ACTUAL (fit-to-text) bottom, so it tracks the real header
-- height on any platform's line metrics.
command uiSection pName, pText, pRect
   local tOldDelim, tL, tR, tB
   uiWrap pName, pText, pRect, 13
   set the textStyle of field pName to "bold"
   put the itemDelimiter into tOldDelim
   set the itemDelimiter to comma
   put item 1 of pRect into tL
   put item 3 of pRect into tR
   set the itemDelimiter to tOldDelim
   put the bottom of field pName into tB
   uiGfx (pName & "Line"), (tL & comma & (tB + 1) & comma & tR & comma & (tB + 2))
   set the style of graphic (pName & "Line") to "rectangle"
   set the filled of graphic (pName & "Line") to true
   set the backgroundColor of graphic (pName & "Line") to kUiCardLine
   set the lineSize of graphic (pName & "Line") to 0
end uiSection

-- A one-line entry field, mono and flat ("modern input" chrome instead of
-- the engine's sunken-3D default), because hex, addresses and paths are
-- what this suite's demos edit.
command uiInput pName, pRect
   if there is no field pName then
      create field
      set the name of the last field to pName
   end if
   set the rect of field pName to pRect
   set the lockText of field pName to false
   set the traversalOn of field pName to true
   set the threeD of field pName to false
   set the borderWidth of field pName to 1
   set the borderColor of field pName to kUiFieldLine
   set the opaque of field pName to true
   -- SAY THE TEXT COLOUR. Left unset it is the system theme's, and a dark
   -- theme's is white: white words on the white this builder paints (seen on
   -- Windows, 2026-11-20, in a log and under two checkboxes).
   set the foregroundColor of field pName to kUiInk
   set the backgroundColor of field pName to kUiCard
   -- 4-item margins form ONLY: OXT ignored the single-number form on a
   -- real engine pass
   set the margins of field pName to "6,6,6,6"
   set the textSize of field pName to 11
   set the textFont of field pName to uiMonoFont()
end uiInput

-- A read-only output/log area: mono, flat, scrolling, hairline-bordered.
command uiArea pName, pRect
   if there is no field pName then
      create field
      set the name of the last field to pName
   end if
   set the rect of field pName to pRect
   set the lockText of field pName to true
   set the traversalOn of field pName to false
   set the threeD of field pName to false
   set the borderWidth of field pName to 1
   set the borderColor of field pName to kUiCardLine
   set the opaque of field pName to true
   set the backgroundColor of field pName to kUiCard
   -- and its words, for uiInput's reason: never the theme's
   set the foregroundColor of field pName to kUiInk
   set the margins of field pName to "6,6,6,6"
   set the vScrollbar of field pName to true
   set the textSize of field pName to 10
   set the textFont of field pName to uiMonoFont()
end uiArea

-- A row-selectable table: uiArea plus list behavior and tab stops
-- ("230,340"-style comma lists). Pair it with a uiLabel header carrying
-- the same tabStops, set by the adopter.
command uiTable pName, pRect, pTabStops
   uiArea pName, pRect
   set the listBehavior of field pName to true
   if pTabStops is not empty then
      set the tabStops of field pName to pTabStops
   end if
end uiTable

command uiButton pName, pLabel, pRect
   if there is no button pName then
      create button
      set the name of the last button to pName
   end if
   set the rect of button pName to pRect
   set the label of button pName to pLabel
end uiButton

-- A script-managed checkbox: autoHilite OFF because the family drives
-- toggle state from script locals (a mode the environment cannot honour
-- must never stay silently armed - the quickshare pill lesson), so the
-- hilite is set explicitly by the adopter's state machine.
command uiCheckbox pName, pLabel, pRect
   uiButton pName, pLabel, pRect
   set the style of button pName to "checkbox"
   set the autoHilite of button pName to false
   -- its label sits on the adopter's card, which the kit paints white: the
   -- theme's text colour (white, under a dark theme) must not reach it
   set the foregroundColor of button pName to kUiInk
end uiCheckbox

-- Create-or-reuse a named graphic: the chrome layer (cards, pills,
-- dividers, drop targets). Created BEFORE the controls that sit on it, so
-- it stays behind them in z-order. roundRect + antialiased by default;
-- callers restyle.
command uiGfx pName, pRect
   if there is no graphic pName then
      create graphic
      set the name of the last graphic to pName
   end if
   set the rect of graphic pName to pRect
   set the style of graphic pName to "roundRect"
   set the antialiased of graphic pName to true
end uiGfx

-- A dashboard card: a rounded, hairline-bordered, softly shadowed panel
-- placed BEHIND a group of controls. It only groups visually; clicks on
-- it fall through to the adopter's `default: pass mouseUp`.
command uiPanel pName, pRect
   local tShadow, tErr
   uiGfx pName, pRect
   set the roundRadius of graphic pName to 14
   set the filled of graphic pName to true
   set the backgroundColor of graphic pName to kUiCard
   set the lineSize of graphic pName to 1
   -- a graphic strokes its outline in the foregroundColor; borderColor is
   -- set too so whichever the engine honours, the hairline lands
   set the foregroundColor of graphic pName to kUiCardLine
   set the borderColor of graphic pName to kUiCardLine
   -- soft drop shadow is an LC-9-era feature, so it is a PURE
   -- enhancement: an engine without it just skips it (the try) and the
   -- hairline still separates the card from the page
   try
      put "90,98,114" into tShadow["color"]
      put 30 into tShadow["opacity"]
      put 10 into tShadow["size"]
      put 0 into tShadow["spread"]
      put 2 into tShadow["distance"]
      put 90 into tShadow["angle"]
      set the dropShadow of graphic pName to tShadow
   catch tErr
   end try
end uiPanel

-- A status pill: rounded chip + centered label, colored by state kind -
-- "ok" green, "wait" amber, "bad" red, anything else the muted on-band
-- blue. The adopter repaints it from ONE place so its handlers cannot
-- disagree about the colors (the nocloud Tor-pill discipline).
command uiPill pName, pText, pRect, pKind
   local tOldDelim, tTop, tBot, tFH
   put the itemDelimiter into tOldDelim
   set the itemDelimiter to comma
   put item 2 of pRect into tTop
   put item 4 of pRect into tBot
   set the itemDelimiter to tOldDelim
   uiGfx (pName & "Bg"), pRect
   set the roundRadius of graphic (pName & "Bg") to (tBot - tTop)
   set the filled of graphic (pName & "Bg") to true
   set the lineSize of graphic (pName & "Bg") to 0
   if pKind is "ok" then
      set the backgroundColor of graphic (pName & "Bg") to "205,240,214"
   else if pKind is "wait" then
      set the backgroundColor of graphic (pName & "Bg") to "250,240,199"
   else if pKind is "bad" then
      set the backgroundColor of graphic (pName & "Bg") to "243,215,213"
   else
      set the backgroundColor of graphic (pName & "Bg") to "31,64,116"
   end if
   uiLabel pName, pText, pRect, 10
   set the textAlign of field pName to "center"
   if pKind is "ok" then
      set the foregroundColor of field pName to "22,101,52"
   else if pKind is "wait" then
      set the foregroundColor of field pName to "133,98,14"
   else if pKind is "bad" then
      set the foregroundColor of field pName to "135,44,38"
   else
      set the foregroundColor of field pName to kUiAccentSub
   end if
   -- center the label on the chip midline by measured height
   put the formattedHeight of field pName into tFH
   if tFH > 0 and tFH < (tBot - tTop) then
      set the height of field pName to tFH
      set the top of field pName to (tTop + ((tBot - tTop - tFH) div 2))
   end if
end uiPill

-- Click-to-copy feedback: flash the button's label to "Copied!" for
-- 1200 ms, then restore the real label (stashed in uRealLabel).
command uiCopyFlash pBtn
   if there is no button pBtn then
      exit uiCopyFlash
   end if
   if the uRealLabel of button pBtn is empty then
      set the uRealLabel of button pBtn to the label of button pBtn
   end if
   set the label of button pBtn to "Copied!"
   send ("uiCopyFlashReset" && quote & pBtn & quote) to me in 1200 milliseconds
end uiCopyFlash

command uiCopyFlashReset pBtn
   -- Pinned for the same reason uiStatus is: this one arrives 1200ms later by
   -- `send`, so the defaultStack is whatever is current THEN, not the stack
   -- that flashed the button. Its existence guard means the failure is silent
   -- rather than loud - the label just never comes back, or comes back on
   -- another stack's button - which is why it needed finding rather than
   -- reporting itself.
   set the defaultStack to the short name of this stack
   if there is no button pBtn then
      exit uiCopyFlashReset
   end if
   if the uRealLabel of button pBtn is not empty then
      set the label of button pBtn to the uRealLabel of button pBtn
   end if
end uiCopyFlashReset

-- The honesty/custody footer every demo carries: what the stack is, what
-- it is not, and its engine-evidence state.
command uiFooter pText, pRect
   uiWrap "uiFooter", pText, pRect, 11
   set the textStyle of field "uiFooter" to "italic"
   set the foregroundColor of field "uiFooter" to kUiMuted
end uiFooter
-- ---- contextual menus -------------------------------------------------------
--
-- A RIGHT-CLICK MENU, as one hidden popup button per menu.
--
-- The engine's contextual menu is a BUTTON whose style is "menu" and whose
-- menuMode is "popup": its text is the item list, one per line, `popup`
-- shows it at a point, and choosing an item sends `menuPick` with the item's
-- LABEL. The button needs no script - with no handler of its own the message
-- walks the hierarchy and arrives at the card and then the stack, which is
-- where an adopter's router already lives.
--
-- OPT-IN, AND THAT IS DELIBERATE. This block is carried byte-identical by
-- every demo in the suite, so a kit that BUILT a menu would change eighteen
-- stacks to serve one. Nothing here runs unless an adopter calls
-- uiContextMenu, and a demo that never does is unchanged in behaviour.
--
-- NONE OF THIS HAS RUN ON AN ENGINE. `popup`, `menuMode` and `menuPick` are
-- documented LiveCode and OpenXTalk is a fork of it, but this suite has never
-- exercised a menu and the headless runners model no mouse button at all - so
-- an adopter's right-click handler belongs in a `try`, and losing the menu
-- must never cost the ordinary click. uiPopupMenu answers whether it worked
-- rather than throwing, so the caller can decide.

command uiContextMenu pName, pItems
   -- One hidden popup button, created once and refilled on every call so a
   -- menu can change with the screen it belongs to. The rect is small and
   -- inside the window because a stack's controls are measured by
   -- tools/check-stack-size.py whether they are visible or not.
   if there is no button pName then
      -- THE KIT'S OWN IDIOM, and not `create button pName`. Every other
      -- builder in this block creates the control unnamed and then names the
      -- last one, which is the spelling the family's headless runners model
      -- and the one every adopter has already been through an engine with.
      create button
      set the name of the last button to pName
   end if
   set the style of button pName to "menu"
   set the menuMode of button pName to "popup"
   set the text of button pName to pItems
   set the rect of button pName to "2,2,18,18"
   set the visible of button pName to false
end uiContextMenu

function uiPopupMenu pName
   -- WHICH menu, recorded before it opens. menuPick carries the item's label
   -- and nothing else, so an adopter with two menus would otherwise have to
   -- keep every label in the stack globally unique - a constraint that is
   -- invisible until the day two screens both want "Copy".
   --
   -- Answers true or false rather than throwing: on an engine without popup
   -- menus the right thing is for the click to do nothing, not for the
   -- adopter's mouseDown to die.
   local tError
   if there is no button pName then
      return false
   end if
   set the uUiMenu of this stack to pName
   try
      popup button pName at the clickLoc
   catch tError
      set the uUiMenu of this stack to empty
      return false
   end try
   return true
end uiPopupMenu

function uiMenuSource
   -- The name of the menu the last menuPick came from.
   return the uUiMenu of this stack
end uiMenuSource

-- ==== SUITE UI KIT v2 END ====

-- ---- lifecycle ---------------------------------------------------------------
on preOpenStack
   -- build before first paint (fleet-audit fix): the first open used to flash
   -- an unstyled window because only openStack built the UI
   qsBuild
end preOpenStack

on openStack
   qsBuild
   qsStart
   -- LAST, not first: the check reads the state qsStart establishes.
   qsScRun
end openStack

on closeStack
   qsStop
end closeStack

-- A quit (Cmd-Q / Alt-F4 / Dock) does not always deliver closeStack, and this
-- is the stack with the MOST to leak: onion services, the socket listener, the
-- UPnP port mapping, and temp .enc files. qsStop is idempotent, so arriving
-- here after closeStack already ran is a safe no-op (fleet-audit fix).
on shutdownRequest
   qsStop
   pass shutdownRequest
end shutdownRequest

-- ---- OS file drag-and-drop ---------------------------------------------------
-- These bubble up from whatever control is under the pointer to this stack
-- script, so a drop anywhere on the window works. Click-to-choose (the drop
-- area is also a button) is the guaranteed fallback if a platform does not
-- deliver OS file drops.
on dragEnter
   set the acceptDrop to true
   if there is a field "qsDrop" then
      set the backgroundColor of field "qsDrop" to "225,238,255"
   end if
end dragEnter

on dragMove
   set the acceptDrop to true
end dragMove

on dragLeave
   if there is a field "qsDrop" then
      set the backgroundColor of field "qsDrop" to kUiCodeBg
   end if
end dragLeave

on dragDrop
   local tFiles
   if there is a field "qsDrop" then
      set the backgroundColor of field "qsDrop" to kUiCodeBg
   end if
   put the dragData["files"] into tFiles
   if tFiles is empty then
      pass dragDrop
   end if
   -- one file at a time keeps the demo simple; the first dropped item wins
   qsShareFile (line 1 of tFiles)
end dragDrop

on mouseUp
   switch the short name of the target
      case "qsDrop"
         qsBrowseFile
         break
      case "qsCopy"
         qsCopyCode
         break
      case "qsGet"
         qsGetFile
         break
      case "qsTorToggle"
         qsToggleTor
         break
      case "qsWebShareToggle"
         qsToggleWebShare
         break
      case "qsWebCheck"
         qsToggleWeb
         break
      case "qsEditToggle"
         qsToggleEdit
         break
      case "qsWebCopy"
         qsCopyWebLink
         break
      default
         pass mouseUp
   end switch
end mouseUp

-- ---- self-building UI (idempotent; rebuilds on a UI-version bump) ------------
command qsBuild
   -- a normal re-open with a matching version + the passphrase fields present is
   -- a fast no-op; a script update that changed the layout rebuilds from scratch.
   if the uUiVersion of this stack is kQsUiVersion and there is a field "qsSendPass" then
      exit qsBuild
   end if
   qsClearGeneratedUI
   lock screen
   -- the kit chrome at the retuned 620x640. The 40px band matches the old one
   -- and leaves room for the Tor pill on its right (the adopter places band
   -- extras - kit rule 1); the OS title keeps its established name.
   uiChrome "Quick Share - send a file with a code", 620, 640, 40
   set the title of this stack to "TorrentXT - Quick Share"
   -- the kit's status line: this layout was retuned edge-to-edge for 640
   -- recently and its control rects are PRESERVED, so there is no free strip
   -- under the band - the one status line lives where the status line always
   -- did, between the transfers table and the log. Geometry is the caller's
   -- (kit rule 1); the semantics (uiStatus, semantic colors) stay the kit's.
   set the rect of field "uiStatus" to "24,554,596,574"
   uiLabel "qsTagline", "Send with a code, privately over Tor, or via a direct web link.", "24,46,244,74", 9
   set the foregroundColor of field "qsTagline" to kUiInkSoft
   -- the live Tor status pill sits in the band and is created + repainted ONLY
   -- by qsOnionPill (via the kit's uiPill), so its states cannot disagree.
   -- The two OPTIONAL transport toggles (mutually exclusive; each two-state,
   -- script-managed - uiCheckbox turns autoHilite off for exactly this).
   -- Neither on = the classic BitTorrent code.
   uiCheckbox "qsTorToggle", "Send privately over Tor", "250,48,418,72"
   uiCheckbox "qsWebShareToggle", "Share via web link", "424,48,600,72"
   -- SEND: an OPTIONAL passphrase (set it BEFORE dropping to encrypt), the drop
   -- area, then the resulting code.
   uiLabel "qsSendPassCap", "Lock with a passphrase (optional):", "24,76,300,96", 10
   uiInput "qsSendPass", "304,74,596,98"
   -- the drop target: a kit input restyled as a big quiet prose area (locked,
   -- centered, prose face, code-box fill - the drag highlight restores to it)
   uiInput "qsDrop", "24,104,596,168"
   set the lockText of field "qsDrop" to true
   set the traversalOn of field "qsDrop" to false
   set the backgroundColor of field "qsDrop" to kUiCodeBg
   set the textAlign of field "qsDrop" to "center"
   set the textSize of field "qsDrop" to 13
   set the textFont of field "qsDrop" to empty
   set the foregroundColor of field "qsDrop" to kUiInkSoft
   set the text of field "qsDrop" to (return & "Drag a file or folder here to share" & return & "(a folder becomes a browsable page - or, if it has index.html, a hosted web app)")
   -- OPTIONAL: also serve a plaintext Tor share as a browser web download. Only a
   -- plaintext file shared over Tor is served this way; the URL appears at the right.
   uiCheckbox "qsWebCheck", "Serve as web download", "24,170,220,192"
   uiInput "qsWebLink", "226,170,520,192"
   set the lockText of field "qsWebLink" to true
   set the traversalOn of field "qsWebLink" to false
   set the textSize of field "qsWebLink" to 9
   set the backgroundColor of field "qsWebLink" to kUiCodeBg
   set the borderColor of field "qsWebLink" to kUiCodeLine
   uiButton "qsWebCopy", "Copy", "526,170,596,192"
   uiLabel "qsSharing", "", "24,196,596,216", 10
   set the textStyle of field "qsSharing" to "bold"
   uiLabel "qsCodeCap", "Your share code - give this to your friend:", "24,222,596,240", 10
   -- the code boxes get the quiet code-box fill so they read as "copyable
   -- output", not editable input (the family's channels-demo convention)
   uiInput "qsCode", "24,242,490,276"
   set the lockText of field "qsCode" to true
   set the traversalOn of field "qsCode" to false
   set the textSize of field "qsCode" to 12
   set the backgroundColor of field "qsCode" to kUiCodeBg
   set the borderColor of field "qsCode" to kUiCodeLine
   uiButton "qsCopy", "Copy", "500,244,596,274"
   -- OPTIONAL live web editor (LAN-only). Tick it and set an edit password to make the
   -- web-shared FOLDER editable from a browser on your own network (visit the shared
   -- link with /_edit on the end). Off by default; needs SodiumXT for the password.
   uiCheckbox "qsEditToggle", "Enable web editing", "24,284,214,306"
   uiLabel "qsEditPassCap", "Edit password:", "220,286,318,306", 10
   uiInput "qsEditPass", "322,284,486,306"
   uiLabel "qsEditHint", "LAN only", "492,286,596,306", 9
   set the foregroundColor of field "qsEditHint" to kUiWarn
   set the textAlign of field "qsEditHint" to "right"
   -- RECEIVE: paste a code, an optional passphrase (only if it is locked), download
   uiSection "qsRecvSec", "Receive a file", "24,316,596,338"
   uiLabel "qsRecvCap", "Paste a code a friend sent you, then click Download:", "24,344,596,362", 10
   uiInput "qsRecvCode", "24,366,490,398"
   uiButton "qsGet", "Download", "500,366,596,398"
   uiLabel "qsRecvPassCap", "Passphrase (only if the file is locked):", "24,404,300,424", 10
   uiInput "qsRecvPass", "304,402,596,426"
   -- TRANSFERS: see it working
   uiSection "qsXferSec", "Transfers", "24,438,596,460"
   uiLabel "qsXferHead", "Name" & tab & "Direction" & tab & "Progress", "24,464,596,482", 9
   set the tabStops of field "qsXferHead" to "210,330"
   set the textFont of field "qsXferHead" to uiMonoFont()
   uiTable "qsXfers", "24,486,596,550", "210,330"
   -- a small activity log
   uiArea "qsLog", "24,580,596,632"
   -- the pill must exist before qsAddTips sets its tooltip (it used to be
   -- built inline here; now qsOnionPill creates it via uiPill)
   qsOnionPill
   qsAddTips
   set the uUiVersion of this stack to kQsUiVersion
   unlock screen
end qsBuild

-- Delete every generated control (named "qs...") top-down so a kQsUiVersion bump
-- can rebuild the UI from scratch in a saved stack without leaving stale controls
-- behind. Controls the user added (not named "qs...") are left untouched.
command qsClearGeneratedUI
   local tI
   lock screen
   repeat with tI = the number of fields of this card down to 1
      if the short name of field tI of this card begins with "qs" then
         delete field tI of this card
      end if
   end repeat
   repeat with tI = the number of buttons of this card down to 1
      if the short name of button tI of this card begins with "qs" then
         delete button tI of this card
      end if
   end repeat
   -- the Tor pill's chip is a qs-prefixed GRAPHIC (uiPill makes qsTorPillBg);
   -- clear those too so a version bump rebuilds the band clean
   repeat with tI = the number of graphics of this card down to 1
      if the short name of graphic tI of this card begins with "qs" then
         delete graphic tI of this card
      end if
   end repeat
   unlock screen
end qsClearGeneratedUI

-- The label/section/field/button/list builders that used to live here
-- collapsed onto the suite UI kit above (uiLabel/uiSection/uiInput/uiButton/
-- uiTable/uiArea/uiCheckbox); only genuinely quickshare-local helpers survive.

command qsAddTips
   set the tooltip of field "qsSendPass" to "Leave blank to share normally. Type a passphrase to ENCRYPT the file; tell your friend the passphrase separately."
   set the tooltip of field "qsDrop" to "Drag a file here, or click to choose one, to share it."
   set the tooltip of field "qsCode" to "Your file's share code. Click Copy and send it to your friend."
   set the tooltip of button "qsCopy" to "Copy the share code to the clipboard."
   set the tooltip of field "qsRecvCode" to "Paste the code a friend gave you here."
   set the tooltip of field "qsRecvPass" to "If your friend locked the file, type the passphrase they gave you here BEFORE clicking Download."
   set the tooltip of button "qsGet" to "Download the file for that code into your Quick Share folder."
   set the tooltip of field "qsXfers" to "Files you are sending and receiving, with live progress."
   set the tooltip of button "qsTorToggle" to "Off = normal peer-to-peer. On = send over Tor: both IP addresses are hidden and NO torrent is created (best for small, sensitive files). Add a passphrase to also encrypt and authenticate. Drag a FOLDER (instead of a file) to serve it as a browsable Tor web page - open the link in Tor Browser."
   set the tooltip of button "qsWebShareToggle" to "On = serve the file or folder over the plain web: the recipient just opens a link in any browser, no app needed. TorrentXT opens your router port automatically (UPnP); the link has a secret token so only people you send it to can reach it. Fast, but your IP is visible and the download is not encrypted - use Tor for privacy."
   set the tooltip of button "qsWebCheck" to "Only for a PLAINTEXT file shared over Tor: also let anyone with Tor Browser download it at a web link (both IPs stay hidden; the file is not encrypted and the sender is not verified). Leave the passphrase empty to use this."
   set the tooltip of field "qsWebLink" to "The browser download link for this share. Open it in Tor Browser, or click Copy to send it."
   set the tooltip of button "qsWebCopy" to "Copy the web download link to the clipboard."
   set the tooltip of button "qsEditToggle" to "Make the web-shared FOLDER editable from a browser - but ONLY from a device on your own local network (never over the internet or Tor). Set an edit password first. Visit the shared link with /_edit added on the end to open the editor. Needs SodiumXT (org.openxtalk.library.sodium)."
   set the tooltip of field "qsEditPass" to "A password you choose to unlock the live editor. Anyone on your LAN who opens the /_edit page must type it before they can change files. Needs SodiumXT installed."
   set the tooltip of field "qsEditHint" to "The live editor only answers devices on your local network; internet and Tor visitors can view the site but never reach the editor."
   set the tooltip of field "qsTorPill" to "Status of your local Tor connection. 'ready' means anonymous sends and receives will work."
end qsAddTips

-- ---- session + loops ---------------------------------------------------------
command qsStart
   -- THE CAPABILITY PROBES RUN FIRST, BEFORE THE TORRENT SESSION, and the
   -- ordering is a PORT (2026-08-27) of nocloud's 2026-08-24 fix - its
   -- qsStart carries the full story. They used to sit below the session
   -- block, whose failure path exits this handler - so another open
   -- torrent stack holding the one session meant qsCanEncrypt() never
   -- ran, sCanEncrypt stayed EMPTY (falsy), and the Tor pill and the
   -- passphrase captions said "needs SodiumXT" on a machine with SodiumXT
   -- installed and working. libsodium and OnionXT have nothing to do with
   -- libtorrent; nothing about them may depend on a session starting.
   -- qsHasOnion() reads sCanEncrypt, so the crypto probe leads.
   put qsCanEncrypt() into sCanEncrypt
   put qsHasOnion() into sHasOnion
   btStartSession
   put the result into sSession
   if sSession is 0 or sSession is empty then
      qsLog "Could not start a session (is another TorrentXT stack open?):" && btLastError()
      qsLog "Sharing and downloading are OFF until that is resolved. This is a TorrentXT problem and says nothing about your other extensions:" && qsCapabilityLine()
      uiStatus "No session (another TorrentXT stack open?) - see the log.", "bad"
      put 0 into sSession
      -- paint the Tor pill from the probes we DID take, so the window
      -- describes what is actually installed rather than defaulting to
      -- "missing" (the exact lie the ordering above exists to prevent)
      qsOnionPill
      exit qsStart
   end if
   btSetBool sSession, "enable_dht", true
   btSetBool sSession, "enable_lsd", true
   -- UPnP + NAT-PMP: let libtorrent open a router port automatically for the clearweb
   -- direct-link feature (btMapPort). On by default in libtorrent, but set explicitly
   -- so the port mappers are certainly active.
   btSetBool sSession, "enable_upnp", true
   btSetBool sSession, "enable_natpmp", true
   btDhtAddBootstrap sSession, "router.bittorrent.com", 6881
   btDhtAddBootstrap sSession, "router.utorrent.com", 6881
   btDhtAddBootstrap sSession, "dht.transmissionbt.com", 6881
   put "true" into sPolling
   put "false" into sTorSend
   put "false" into sWebServe
   put "false" into sWebShare
   -- the built-in demo route: a hosted app (or curl) can GET /_qs/info for live
   -- share metadata as JSON - the pattern to copy for your own routes. Register
   -- more with qsHttpRoute "POST", "/api/thing", "myHandler" (handler in this
   -- script: on myHandler pConn, pRequest ... qsHttpReply pConn, 200, ...).
   put empty into sHttpRoutes
   qsHttpRoute "GET", "/_qs/info", "qsInfoRoute"
   -- the live web editor (Phase C). Always registered, but every handler refuses unless
   -- the editor is enabled AND the caller is LAN-local (see qsEditReachable), so these
   -- routes are invisible (404) to Tor and to public clearweb visitors.
   put "false" into sEditOn
   put empty into sEditSalt
   put empty into sEditVerify
   put empty into sEditSession
   qsHttpRoute "GET", "/_edit", "qsEditPageRoute"
   qsHttpRoute "POST", "/_edit/login", "qsEditLoginRoute"
   qsHttpRoute "GET", "/_edit/api/list", "qsEditListRoute"
   qsHttpRoute "GET", "/_edit/api/read", "qsEditReadRoute"
   qsHttpRoute "PUT", "/_edit/api/write", "qsEditWriteRoute"
   if sHasOnion then
      qsOnionStart
   else
      qsOnionPill
   end if
   if sCanEncrypt then
      qsLog "Ready. Drag a file to share it, or paste a code to download. Tip: type a passphrase first to ENCRYPT a file end-to-end."
   else
      qsLog "Ready. Drag a file to share it, or paste a code to download. (Encryption is unavailable -" && qsEncryptAdvice() & ")"
   end if
   uiStatus "Ready - drag a file to share, or paste a code to download.", "ok"
   send "qsPollOnce" to me in 0 milliseconds
   send "qsDashOnce" to me in 800 milliseconds
end qsStart

command qsStop
   local tKey, tErr
   put "false" into sPolling
   qsOnionStop
   qsStopClearweb
   if sSession is not empty and sSession is not 0 then
      btStopSession sSession
   end if
   put empty into sSession
   -- the session is stopped (so we are no longer seeding them); remove any temp
   -- .enc files we created for encrypted shares so they do not pile up.
   repeat for each key tKey in sTempEnc
      try
         if there is a file sTempEnc[tKey] then
            delete file sTempEnc[tKey]
         end if
      catch tErr
      end try
   end repeat
   put empty into sTempEnc
   put empty into sOnionXfers
end qsStop

command qsPollOnce
   local tEvents, tEvent
   -- pin the stack: a `send ... in` tick has no defaultStack guarantee, and every
   -- control this reaches is named unqualified (OXT-ENGINE-NOTES 5.3)
   set the defaultStack to the short name of this stack
   if sPolling is not "true" then
      exit qsPollOnce
   end if
   if sSession is 0 or sSession is empty then
      exit qsPollOnce
   end if
   put btPoll(sSession) into tEvents
   repeat for each element tEvent in tEvents
      qsHandleEvent tEvent
   end repeat
   send "qsPollOnce" to me in 250 milliseconds
end qsPollOnce

command qsDashOnce
   local tNow, tWaitKey, tS, tWaitName, tWaitHash
   -- pin the stack: a `send ... in` tick has no defaultStack guarantee, and every
   -- control this reaches is named unqualified (OXT-ENGINE-NOTES 5.3)
   set the defaultStack to the short name of this stack
   if sPolling is not "true" then
      exit qsDashOnce
   end if
   qsRefreshXfers
   -- the metadata watchdog (fleet-audit fix): a pasted code with no metadata
   -- after the window gets ONE spoken diagnosis; nothing is removed and the
   -- download keeps waiting - the friend may simply be offline until later.
   put the milliseconds into tNow
   repeat for each key tWaitKey in sMetaWait
      if sMetaHinted[tWaitKey] is not "true" and (tNow - sMetaWait[tWaitKey]) > (kQsMetaHintSecs * 1000) then
         put "true" into sMetaHinted[tWaitKey]
         put btTorrentStatus(tWaitKey) into tS
         put tS["name"] into tWaitName
         put toLower(tS["infoHashV1"]) into tWaitHash
         if tWaitHash is not empty and sXferName[tWaitHash] is not empty then
            put sXferName[tWaitHash] into tWaitName
         end if
         if tWaitName is empty then
            put "that code" into tWaitName
         end if
         qsLog "* still no details for" && quote & tWaitName & quote && "after" && kQsMetaHintSecs && "s - dead code/magnet? your friend offline? DHT still bootstrapping? UDP blocked? Still trying."
      end if
   end repeat
   send "qsDashOnce" to me in 1000 milliseconds
end qsDashOnce

-- ---- sending: turn a dropped/chosen file into a seeded torrent + a code ------
-- Without a passphrase this is the original flow: package the file and seed it,
-- the code IS its info-hash. With a passphrase we encrypt the file to a temp .enc
-- first and seed THAT (a neutral name, ciphertext bytes); the code then carries
-- the hash plus the real filename so the receiver can name + unlock it.
command qsShareFile pPath
   local tData, tH, tHash, tParent, tName, tPass
   local tEncPath, tEncParent, tErr, tSalt, tKey, tVerifier
   if sSession is 0 then
      qsLog "No session - reopen the stack."
      exit qsShareFile
   end if
   if pPath is empty then
      exit qsShareFile
   end if
   -- separator-agnostic: normalise to "/" so the parent split works on Windows too
   replace "\" with "/" in pPath
   if the last char of pPath is "/" then
      delete the last char of pPath
   end if
   if there is no file pPath and there is no folder pPath then
      qsLog "Could not find that file:" && pPath
      exit qsShareFile
   end if
   set the itemDelimiter to "/"
   put the last item of pPath into tName
   put item 1 to -2 of pPath into tParent
   if tParent is empty then
      put "/" into tParent
   end if
   put qsTrim(field "qsSendPass") into tPass
   -- starting any NON-web share replaces a running clearweb server (so switching
   -- transports does not leave its listener + port mapping orphaned)
   if sCwActive is "true" and sWebShare is not "true" then
      qsStopClearweb
   end if
   -- Direct web link (clearweb) branch: serve the file/folder over a plain LiveCode
   -- socket HTTP server the recipient opens in any browser. No torrent, no Tor. A
   -- dropped passphrase does not apply (a browser cannot decrypt); the unguessable
   -- link token is the access control.
   if sWebShare is "true" then
      if tPass is not empty then
         qsLog "A direct web link is served to a plain browser, which cannot decrypt - sharing UNENCRYPTED. Use Tor + a passphrase for a private, encrypted transfer."
      end if
      qsStartClearweb pPath, tName
      exit qsShareFile
   end if
   -- FIRST-PRIORITY anonymous branch: with the Tor toggle on, the bytes ride an
   -- onion stream and NO torrent is created (mutual-exclusion invariant, section 3).
   if sTorSend is "true" then
      if not sHasOnion then
         qsLog "Turn off 'Send privately over Tor', or install OnionXT + SodiumXT + a local Tor daemon."
         exit qsShareFile
      end if
      if not qsOnionReadyNow() then
         qsLog "Tor is still connecting - watch the pill, then drop the file again."
         exit qsShareFile
      end if
      if there is a folder pPath then
         -- a FOLDER over Tor is served as a browsable web page (no encryption: a
         -- browser cannot decrypt, so this is cleartext over the onion). A dropped
         -- passphrase does not apply to a folder share.
         if tPass is not empty then
            qsLog "A folder is shared as a browsable Tor web page, which a browser cannot decrypt - sharing it UNENCRYPTED (both IPs still hidden). Drop a single file to encrypt."
         end if
         qsStartOnionFolder pPath, tName
         exit qsShareFile
      end if
      qsStartOnionShare pPath, tName, tPass
      exit qsShareFile
   end if
   if tPass is not empty and not sCanEncrypt then
      qsLog "Cannot encrypt, so sharing WITHOUT a passphrase -" && qsEncryptAdvice()
      put empty into tPass
   end if
   if tPass is empty then
      -- plaintext share (original behaviour): seed the file as-is
      qsLog "Packaging" && quote & tName & quote & "..."
      put btCreateTorrent(pPath, 0, 0, qsTracker()) into tData
      if tData is empty then
         qsLog "Could not package that file:" && btLastError()
         exit qsShareFile
      end if
      put btAddTorrentFile(sSession, tData, tParent) into tH
      if tH is 0 then
         qsLog "Could not start sharing:" && btLastError()
         exit qsShareFile
      end if
      put btInfoHash(tH) into tHash
      if tHash is empty then
         qsLog "Almost - the code is not ready yet. Drop the file again in a moment."
         exit qsShareFile
      end if
      put tHash into sShareCode
      set the text of field "qsCode" to tHash
      set the text of field "qsSharing" to ("Sharing " & quote & tName & quote & " (not encrypted) - keep this window open so your friend can download.")
      qsLog "Got a code for" && quote & tName & quote & ". Click Copy and send it to your friend."
   else
      -- encrypted share: derive a key from the passphrase + a fresh random salt
      -- (the salt rides in the share code), encrypt to a temp .enc with SodiumXT,
      -- then seed the ciphertext.
      put qsTempEncPath() into tEncPath
      put sxRandomBytes(16) into tSalt
      put sxPwHash(textEncode(tPass, "UTF-8"), tSalt, 32, "2", sxPwMemInteractive()) into tKey
      -- a small authenticator so the receiver can check the passphrase up front
      put sxSecretBox(textEncode(kQsVerify, "ASCII"), tKey) into tVerifier
      qsLog "Encrypting" && quote & tName & quote & "- the app may pause briefly on a large file..."
      put qsEncryptFile(pPath, tEncPath, tKey) into tErr
      if tErr is not empty then
         qsLog "Could not encrypt" && quote & tName & quote & ":" && tErr
         exit qsShareFile
      end if
      set the itemDelimiter to "/"
      put item 1 to -2 of tEncPath into tEncParent
      if tEncParent is empty then
         put "/" into tEncParent
      end if
      put btCreateTorrent(tEncPath, 0, 0, qsTracker()) into tData
      if tData is empty then
         qsLog "Could not package the encrypted file:" && btLastError()
         exit qsShareFile
      end if
      put btAddTorrentFile(sSession, tData, tEncParent) into tH
      if tH is 0 then
         qsLog "Could not start sharing:" && btLastError()
         exit qsShareFile
      end if
      put btInfoHash(tH) into tHash
      if tHash is empty then
         qsLog "Almost - the code is not ready yet. Drop the file again in a moment."
         exit qsShareFile
      end if
      put tName into sXferName[toLower(tHash)]    -- show the REAL name locally
      put tEncPath into sTempEnc[toLower(tHash)]  -- clean up on close
      put qsMakeCode(tHash, tName, tSalt, tVerifier) into sShareCode
      set the text of field "qsCode" to sShareCode
      set the text of field "qsSharing" to ("Sharing " & quote & tName & quote & " ENCRYPTED - send the code AND tell your friend the passphrase separately.")
      qsLog "Encrypted" && quote & tName & quote & ". Send the code (Copy) AND the passphrase - your friend needs both."
   end if
end qsShareFile

command qsBrowseFile
   answer file "Choose a file to share:"
   if it is empty then
      exit qsBrowseFile
   end if
   qsShareFile it
end qsBrowseFile

command qsCopyCode
   if field "qsCode" is empty then
      qsLog "Share a file first to get a code."
      exit qsCopyCode
   end if
   set the clipboardData["text"] to field "qsCode"
   qsLog "Code copied. Send it to your friend by email, chat, anywhere."
end qsCopyCode

-- ---- receiving: a code becomes a download ------------------------------------
-- A plain code is a magnet or a bare info-hash (the original flow). A code that
-- begins with the BTXQS1: prefix is a LOCKED share: it carries the info-hash and
-- the real filename, and needs the passphrase. We stash the passphrase + name
-- against the hash so qsMaybeDecryptFinished can unlock the .enc when it lands.
command qsGetFile
   local tCode, tMag, tH, tHash, tName, tPass, tRest, tB64, tB64Salt, tB64Verify, tSalt, tKey
   if sSession is 0 then
      qsLog "No session - reopen the stack."
      exit qsGetFile
   end if
   put qsTrim(field "qsRecvCode") into tCode
   if tCode is empty then
      qsLog "Paste a code from your friend first."
      exit qsGetFile
   end if
   put qsTrim(field "qsRecvPass") into tPass
   -- an anonymous (Tor) share code routes through the onion path, checked first
   if tCode begins with kTorCodePrefix then
      qsReceiveOnion tCode
      exit qsGetFile
   end if
   if tCode begins with kCodePrefix then
      -- locked share code: BTXQS1:<hash>:<base64 name>:<base64 salt>:<base64 verifier>
      if not sCanEncrypt then
         qsLog "This code is locked, but this machine cannot decrypt it -" && qsEncryptAdvice()
         exit qsGetFile
      end if
      if tPass is empty then
         qsLog "This code is LOCKED - type the passphrase your friend gave you, then click Download."
         exit qsGetFile
      end if
      put char ((the number of chars of kCodePrefix) + 1) to -1 of tCode into tRest
      set the itemDelimiter to ":"
      put item 1 of tRest into tHash
      put item 2 of tRest into tB64
      put item 3 of tRest into tB64Salt
      put item 4 of tRest into tB64Verify
      put toLower(tHash) into tHash
      if (the number of chars of tHash is not 40 and the number of chars of tHash is not 64) or not qsIsHex(tHash) then
         qsLog "That locked code looks damaged (bad hash)."
         exit qsGetFile
      end if
      if tB64Salt is empty then
         qsLog "That locked code is missing its salt (was it made by an older version?)."
         exit qsGetFile
      end if
      put textDecode(base64Decode(tB64), "UTF-8") into tName
      if tName is empty then
         put ("shared-file-" & tHash) into tName
      end if
      -- derive the same key the sender used (passphrase + the salt from the code)
      put base64Decode(tB64Salt) into tSalt
      put sxPwHash(textEncode(tPass, "UTF-8"), tSalt, 32, "2", sxPwMemInteractive()) into tKey
      -- CHECK THE PASSPHRASE NOW, before downloading anything: if the verifier in
      -- the code does not open with this key, the passphrase is wrong, so we ask
      -- again and never pull the .enc to disk. (Older codes have no verifier; those
      -- fall back to verify-on-finish.)
      if tB64Verify is not empty and not qsKeyOpensVerifier(tKey, tB64Verify) then
         qsLog "That passphrase does not match this file. Check it and click Download again."
         answer "That passphrase does not match this locked file." & return & return & \
            "Check the passphrase your friend gave you and try again." with "OK"
         select the text of field "qsRecvPass"
         exit qsGetFile
      end if
      put tKey into sPendingKey[tHash]
      put tName into sPendingName[tHash]
      put tName into sXferName[tHash]            -- show the real name while it downloads
      put "magnet:?xt=urn:btih:" & tHash & "&tr=" & qsTracker() into tMag
      put btAddMagnet(sSession, tMag, qsSaveFolder()) into tH
      if tH is 0 then
         qsLog "Could not start the download:" && btLastError()
         exit qsGetFile
      end if
      -- arm the one-shot metadata watchdog (cleared by metadataReceived)
      put the milliseconds into sMetaWait[tH]
      delete variable sMetaHinted[tH]
      put empty into field "qsRecvCode"
      qsLog "Downloading the locked file" && quote & tName & quote & " to" && qsSaveFolder() & " - it unlocks automatically when complete."
   else
      -- accept a full magnet link, or a bare 40-hex (v1) / 64-hex (v2) info-hash
      if tCode begins with "magnet:" then
         put tCode into tMag
      else
         put toLower(tCode) into tCode
         if (the number of chars of tCode is not 40 and the number of chars of tCode is not 64) or not qsIsHex(tCode) then
            qsLog "That does not look like a share code (it should be 40 characters)."
            exit qsGetFile
         end if
         put "magnet:?xt=urn:btih:" & tCode & "&tr=" & qsTracker() into tMag
      end if
      put btAddMagnet(sSession, tMag, qsSaveFolder()) into tH
      if tH is 0 then
         qsLog "Could not start the download:" && btLastError()
         exit qsGetFile
      end if
      -- arm the one-shot metadata watchdog (cleared by metadataReceived)
      put the milliseconds into sMetaWait[tH]
      delete variable sMetaHinted[tH]
      put empty into field "qsRecvCode"
      qsLog "Downloading to" && qsSaveFolder() & ". Watch the Transfers list - your friend must be online."
   end if
end qsGetFile

-- True when pText is non-empty and every char is 0-9 or a-f (callers lowercase
-- first). A share code used to be checked for LENGTH only, and libtorrent 2.0.x's
-- magnet parser ignores from_hex's failure (2.1.1 checks it), so on the Linux and mac
-- builds a 40-character non-hex code made btAddMagnet join a garbage swarm instead of
-- refusing (found 2026-09-24 while pinning register #17). Verified statically; needs
-- an OXT pass.
function qsIsHex pText
   local tI
   if pText is empty then
      return false
   end if
   repeat with tI = 1 to the number of chars of pText
      if offset(char tI of pText, "0123456789abcdef") is 0 then
         return false
      end if
   end repeat
   return true
end qsIsHex

-- ---- transfers view + events -------------------------------------------------
command qsRefreshXfers
   local tCount, tI, tH, tS, tRows, tPct, tDown, tUp, tLineNum, tD, tNodes, tStat, tKind
   local tIH, tDisp, tDir, tK, tE
   if sSession is 0 or sSession is empty then
      exit qsRefreshXfers
   end if
   put btTorrentCount(sSession) into tCount
   put "" into tRows
   put 0 into tDown
   put 0 into tUp
   put 0 into tLineNum
   repeat with tI = 0 to (tCount - 1)
      put btTorrentHandleAt(sSession, tI) into tH
      if tH is 0 then
         next repeat
      end if
      put btTorrentStatus(tH) into tS
      add 1 to tLineNum
      put (the round of (tS["progress"] * 1000) / 10) into tPct
      -- show the REAL name for an encrypted transfer (the swarm sees the .enc
      -- name); mark it "(locked)" so it is obvious it is end-to-end encrypted.
      put toLower(tS["infoHashV1"]) into tIH
      put tS["name"] into tDisp
      put qsRole(tS["state"]) into tDir
      if tIH is not empty and sXferName[tIH] is not empty then
         put sXferName[tIH] into tDisp
         put tDir && "(locked)" into tDir
      end if
      put qsTrunc(tDisp, 26) & tab & tDir & tab & qsBar(tPct) & return after tRows
      add tS["downloadRate"] to tDown
      add tS["uploadRate"] to tUp
   end repeat
   -- append anonymous (Tor) transfers; they have NO torrent handle, so the torrent
   -- loop above never sees them. Same "name TAB dir TAB bar" row format.
   repeat for each key tK in sOnionXfers
      put sOnionXfers[tK] into tE
      put tE["dir"] & " via Tor" into tDir
      if tE["enc"] is "true" then
         put tDir && "(locked)" into tDir
      end if
      if tE["state"] is "connecting" or tE["total"] is 0 then
         put qsTrunc(tE["name"], 26) & tab & tDir & tab & "connecting..." & return after tRows
      else if tE["state"] is "done" then
         put qsTrunc(tE["name"], 26) & tab & tDir & tab & "done" & return after tRows
      else if tE["state"] is "error" then
         put qsTrunc(tE["name"], 26) & tab & tDir & tab & "stopped" & return after tRows
      else
         put (the round of (tE["got"] / tE["total"] * 1000) / 10) into tPct
         put qsTrunc(tE["name"], 26) & tab & tDir & tab & qsBar(tPct) & return after tRows
      end if
      add 1 to tLineNum
   end repeat
   -- a folder web share has no torrent and no per-file transfer rows; show one status
   -- line so the Transfers panel is not misleadingly empty while it is serving.
   if sActiveShare["kind"] is "folder" and sActiveShare["revealed"] is "true" then
      put qsTrunc(sActiveShare["name"], 26) & tab & "web via Tor" & tab & "serving (open the link)" & return after tRows
      add 1 to tLineNum
   end if
   if sCwActive is "true" then
      put qsTrunc(sCwName, 26) & tab & "direct web" & tab & "serving (open the link)" & return after tRows
      add 1 to tLineNum
   end if
   if the last char of tRows is return then
      delete the last char of tRows
   end if
   if tLineNum is 0 then
      put "   Nothing yet. Drag a file to share, or paste a code to download." into tRows
   end if
   lock screen
   set the text of field "qsXfers" to tRows
   unlock screen
   put btDhtState(sSession) into tD
   put tD["nodes"] into tNodes
   -- the one status line is the kit's (green once the DHT actually has nodes)
   if tNodes is a number and tNodes > 0 then
      put ("Connected - DHT: " & tNodes & " nodes") into tStat
      put "ok" into tKind
   else
      put "Connecting to the network..." into tStat
      put "" into tKind
   end if
   uiStatus (tStat & "        sending " & (qsBytes(tUp) & "/s") & "    receiving " & (qsBytes(tDown) & "/s")), tKind
end qsRefreshXfers

command qsHandleEvent pEvent
   local tHandle
   switch pEvent["name"]
      case "torrentAdded"
         qsRefreshXfers
         break
      case "metadataReceived"
         -- the metadata watchdog is satisfied; forget its pending entry
         put pEvent["torrent"] into tHandle
         delete variable sMetaWait[tHandle]
         delete variable sMetaHinted[tHandle]
         qsLog "Got the details for" && pEvent["torrentName"] & " - downloading the file now..."
         break
      case "torrentFinished"
         -- a locked download decrypts itself here (a no-op for a plain download)
         qsMaybeDecryptFinished pEvent["torrent"]
         qsLog "Download complete. Saved in" && qsSaveFolder() & "."
         qsRefreshXfers
         break
      case "externalIp"
         -- libtorrent discovered our public IP (from UPnP, the DHT, or a tracker). Use
         -- it to build the internet link even if the router did not open the port - the
         -- user can forward it manually; qsCwStatusText explains the state.
         put pEvent["externalIp"] into sCwExtIp
         if sCwActive is "true" then
            qsLog "Your public IP is " & pEvent["externalIp"] & "."
            qsCwShowLinks
         end if
         break
      case "portMapped"
         -- the router confirmed the mapping: the internet link is now live.
         if sCwActive is "true" then
            put "true" into sCwMapped
            qsLog "Router opened port " & pEvent["externalPort"] & " via " & pEvent["transport"] & " - the internet link is live."
            qsCwShowLinks
         end if
         break
      case "portMapError"
         if sCwActive is "true" then
            qsLog "Router refused to open the port automatically. To share over the internet, forward port " & sCwPort & " (TCP) to " & sCwLanIp & " in your router settings, then use the internet link above; otherwise use Tor. The local-network link still works."
            qsCwShowLinks
         end if
         break
      default
         break
   end switch
end qsHandleEvent

-- ---- small helpers -----------------------------------------------------------
function qsTracker
   return "udp://tracker.opentrackr.org:1337/announce"
end qsTracker

function qsSaveFolder
   local tBase, tErr
   put specialFolderPath("documents") into tBase
   if tBase is empty then
      put specialFolderPath("desktop") into tBase
   end if
   put tBase & "/TorrentXT Quick Share" into tBase
   if there is no folder tBase then
      try
         create folder tBase
      catch tErr
      end try
   end if
   return tBase
end qsSaveFolder

-- map a libtorrent state to a plain-language direction for the demo
function qsRole pState
   switch pState
      case 3
         return "receiving"
      case 4
      case 5
         return "sending"
      case 1
      case 2
      case 7
         return "preparing"
      default
         return "waiting"
   end switch
end qsRole

-- a 10-segment ASCII progress bar, e.g. [####------] 42%  (monospaced field)
function qsBar pPct
   local tFilled
   put trunc(pPct / 10) into tFilled
   if tFilled < 0 then
      put 0 into tFilled
   end if
   if tFilled > 10 then
      put 10 into tFilled
   end if
   return "[" & (char 1 to tFilled of "##########") & \
      (char 1 to (10 - tFilled) of "----------") & "]" && pPct & "%"
end qsBar

function qsBytes pBytes
   local tUnits, tVal, tI, tOldDelim, tUnit
   if pBytes is empty or pBytes is not a number then
      return "0 B"
   end if
   put "B,KiB,MiB,GiB,TiB" into tUnits
   put pBytes into tVal
   put 1 into tI
   -- Save and restore the itemDelimiter around the one span that reads items. The
   -- bare `set ... to comma` this function had until 2026-09-24 was read then as
   -- clobbering any caller mid-parse, on the premise that the delimiter is
   -- engine-global; engine note 2.3 has since OBSERVED it handler-local on Windows
   -- and Linux (both directions; no Mac run), so there it reached no caller. The
   -- restore keeps the rest of this handler on what it found and costs nothing.
   put the itemDelimiter into tOldDelim
   set the itemDelimiter to comma
   repeat while tVal >= 1024 and tI < the number of items of tUnits
      put tVal / 1024 into tVal
      add 1 to tI
   end repeat
   put item tI of tUnits into tUnit
   set the itemDelimiter to tOldDelim
   return (the round of (tVal * 10) / 10) && tUnit
end qsBytes

function qsTrunc pText, pLen
   if the number of chars of pText <= pLen then
      return pText
   end if
   return (char 1 to (pLen - 1) of pText) & "..."
end qsTrunc

function qsTrim pText
   local tT
   put pText into tT
   repeat while tT begins with space or tT begins with tab or tT begins with return
      delete char 1 of tT
   end repeat
   repeat while tT ends with space or tT ends with tab or tT ends with return
      delete the last char of tT
   end repeat
   return tT
end qsTrim

-- ---- optional end-to-end encryption (SodiumXT / libsodium) -------------------
-- Is SodiumXT installed and working? A real secretbox round-trip with a random
-- key (fast - no Argon2id), wrapped in a try so a missing org.openxtalk.library.
-- sodium is a clean "no". Probed once at start so the passphrase fields can fail
-- closed rather than erroring.
function qsCanEncrypt
   local tKey, tBox, tOut, tErr
   put empty into sEncryptWhy
   try
      put sxRandomBytes(32) into tKey
      put sxSecretBox(textEncode("probe", "ASCII"), tKey) into tBox
      put sxSecretBoxOpen(tBox, tKey) into tOut
   catch tErr
      -- WHY IT FAILED IS NOT ALWAYS "NOT INSTALLED" (ported 2026-08-27
      -- from nocloud, with the probes-before-session ordering): the .lcb
      -- compares _sxt_abi_version() against kSXTABIVersion on EVERY sx*
      -- call and throws "SodiumXT ABI mismatch ... Reinstall the packaged
      -- extension." from the FIRST one, so a MIXED package (a .lcb at one
      -- ABI beside a binary at another - sodiumxt/CLAUDE.md's documented
      -- footgun) would otherwise read as a plain missing extension. Keep
      -- the first line: qsEncryptAdvice decides what to say, and
      -- "reinstall" is a different instruction from "install".
      put line 1 of tErr into sEncryptWhy
      return "false"
   end try
   -- ANSWER IN THE SPELLING THE DECLARATION PROMISES ("true"/"false"), not a
   -- bare boolean. Every read of sCanEncrypt in THIS file is boolean-context,
   -- so both spellings work here - but the same probe in nocloud (the
   -- spun-out descendant, 144 shared handlers) grew one read that compares
   -- `is not "true"`, and that read painted "install SodiumXT" on a machine
   -- where SodiumXT was installed and working. Reported 2026-08-24, fixed
   -- there; normalised here so the class cannot reappear the next time a
   -- string comparison is added on either side of the lineage.
   if textDecode(tOut, "ASCII") is "probe" then
      return "true"
   end if
   put "the secretbox round trip did not return its plaintext" into sEncryptWhy
   return "false"
end qsCanEncrypt

-- Did the probe fail because the extension is MISSING, or because it is
-- installed and mismatched? A skew names itself in the throw; anything
-- else (including a plain `handler not found`) reads as absent.
function qsEncryptSkewed
   return (sEncryptWhy contains "ABI" or sEncryptWhy contains "Reinstall")
end qsEncryptSkewed

-- The one sentence every "cannot encrypt" site should use, so the advice
-- can never contradict itself across the log, the captions and the pill.
function qsEncryptAdvice
   if qsEncryptSkewed() then
      return "SodiumXT is installed but its ABI does not match this package - REINSTALL the packaged extension (" & sEncryptWhy & ")."
   end if
   return "SodiumXT (org.openxtalk.library.sodium) is not installed."
end qsEncryptAdvice

-- What the startup probes actually found, in one line. Used wherever
-- something ELSE has failed (the torrent session, say) and the log would
-- otherwise leave a reader to infer the extension state from a caption -
-- the inference that made a TorrentXT session failure read as a missing
-- SodiumXT (nocloud's 2026-08-24 report, twice from a real install; this
-- demo shared the bug until the same fix was ported on 2026-08-27).
function qsCapabilityLine
   local tOut
   if sCanEncrypt then
      put "SodiumXT OK" into tOut
   else
      put "SodiumXT NO (" & qsEncryptAdvice() & ")" into tOut
   end if
   if qsOnionOnMobile() then
      return tOut & "; Tor: not available on this device (private transfers need a desktop running a local tor daemon)"
   end if
   if sHasOnion then
      return tOut & "; OnionXT OK (the Tor daemon is probed separately - watch the pill)"
   end if
   -- this demo is the recorded NON-embed (tools/sync-demo-embeds.py
   -- NOT_EMBEDDED): OnionXT arrives by `start using`, so "not in the
   -- message path" can mean not-in-use just as well as needs-SodiumXT
   return tOut & "; OnionXT not in the message path (put the onionxt stack in use for Tor; it also needs SodiumXT)"
end qsCapabilityLine

-- A small helper: base64 with the line breaks stripped so a code stays one line.
function qsB64 pData
   local tB64
   put base64Encode(pData) into tB64
   replace numToChar(13) with "" in tB64
   replace numToChar(10) with "" in tB64
   return tB64
end qsB64

-- Build the locked share code: a prefix, the .enc info-hash, the original filename,
-- the Argon2id salt, and a passphrase verifier (all base64'd). The colon is a safe
-- delimiter because neither a hex hash nor base64 ever contains one.
function qsMakeCode pHash, pName, pSalt, pVerifier
   return kCodePrefix & pHash & ":" & qsB64(textEncode(pName, "UTF-8")) & ":" & \
      qsB64(pSalt) & ":" & qsB64(pVerifier)
end qsMakeCode

-- Does pKey open the passphrase verifier carried in a share code? Used to check
-- the passphrase BEFORE downloading, so a wrong one never fetches a .enc.
function qsKeyOpensVerifier pKey, pB64Verify
   local tOut, tErr
   try
      put sxSecretBoxOpen(base64Decode(pB64Verify), pKey) into tOut
   catch tErr
      return false
   end try
   return (textDecode(tOut, "ASCII") is kQsVerify)
end qsKeyOpensVerifier

-- a unique temp path with a NEUTRAL name (the torrent name leaks nothing)
function qsTempEncPath
   local tBase
   put specialFolderPath("temporary") into tBase
   if tBase is empty then
      put specialFolderPath("documents") into tBase
   end if
   return tBase & "/btxshare-" & the milliseconds & "-" & random(999999) & ".enc"
end qsTempEncPath

-- Encrypt/decrypt a file with the 32-byte key pKey via SodiumXT (libsodium
-- secretstream, streamed entirely C-side so the bytes never enter a Data, with
-- per-chunk authentication). Returns "" on success, else an error string.
function qsEncryptFile pSrc, pDst, pKey
   local tErr
   try
      if there is a file pDst then
         delete file pDst
      end if
      sxEncryptFile pSrc, pDst, pKey
   catch tErr
      return tErr
   end try
   return ""
end qsEncryptFile

function qsDecryptFile pSrc, pDst, pKey
   local tErr
   try
      sxDecryptFile pSrc, pDst, pKey
   catch tErr
      return tErr
   end try
   return ""
end qsDecryptFile

-- When a LOCKED download finishes, decrypt the .enc to its real name beside it.
-- A no-op for a plain download (nothing stashed against its info-hash). The .enc
-- is left in place so the receiver keeps seeding it to the swarm.
command qsMaybeDecryptFinished pTorrent
   local tS, tHash, tSave, tEncName, tEncPath, tOut, tErr
   put btTorrentStatus(pTorrent) into tS
   put toLower(tS["infoHashV1"]) into tHash
   if tHash is empty or sPendingKey[tHash] is empty then
      exit qsMaybeDecryptFinished
   end if
   put tS["savePath"] into tSave
   put tS["name"] into tEncName            -- the neutral .enc filename
   put tSave & "/" & tEncName into tEncPath
   put tSave & "/" & sPendingName[tHash] into tOut
   qsLog "Unlocking" && quote & sPendingName[tHash] & quote & "- the app may pause briefly on a large file..."
   put qsDecryptFile(tEncPath, tOut, sPendingKey[tHash]) into tErr
   -- drop the torrent and DELETE the .enc so no encrypted blob is left in the
   -- user's folder. btRemoveTorrent (deleteFiles = true) removes the .enc; the
   -- decrypted real file is not part of the torrent, so it stays.
   btRemoveTorrent sSession, pTorrent, true
   if tErr is not empty then
      qsLog "Could not unlock" && quote & sPendingName[tHash] & quote & ":" && tErr & " (the encrypted copy was removed)."
   else
      qsLog "Unlocked to" && quote & sPendingName[tHash] & quote & "in" && tSave & ". (Encrypted copy cleaned up.)"
   end if
   put empty into sPendingKey[tHash]
   put empty into sPendingName[tHash]
end qsMaybeDecryptFinished

-- ==== OnionXT: optional Tor anonymity (Model C) ==============================
-- The whole block below is inert unless sHasOnion. It NEVER touches libtorrent:
-- an anonymous transfer creates no torrent and makes no DHT call (the mutual-
-- exclusion invariant). Every ox* handler is OnionXT's published ABI; this is
-- verified statically (tools/check-livecodescript.py) and NEEDS an on-engine OXT
-- pass with a running Tor daemon before any runtime claim. See the suite's
-- docs/ONIONXT-INTEGRATION-PLAN.md and its VERIFY register (section 12.3).

-- Is OnionXT installed AND SodiumXT working? OnionXT depends on SodiumXT, so both
-- must be present for any anonymous transfer (even a plaintext one). A guarded
-- oxVersion() probe, mirroring qsCanEncrypt. VERIFY: oxVersion resolves only when
-- the OnionXT extension is loaded.
function qsHasOnion
   local tV, tErr
   -- a phone or tablet never gets this far: no ox* call at all where a local tor
   -- daemon cannot run (qsOnionOnMobile; the pill names the reason)
   if qsOnionOnMobile() then
      return false
   end if
   if not sCanEncrypt then
      return false
   end if
   try
      put oxVersion() into tV
   catch tErr
      return false
   end try
   return (tV is not empty)
end qsHasOnion

-- Mobile is unsupported for the Tor path (ONIONXT-INTEGRATION-PLAN 3.2 and 13.3): a
-- phone or tablet cannot run the user-controlled local tor daemon, with an open
-- control port, that the path needs. The design gave that its own fail-closed
-- reason, "not available on this device"; until 2026-09-24 nothing checked the
-- platform, so a mobile engine landed in "Tor: no daemon" (or "no extension"),
-- whose advice - start tor, install OnionXT - cannot be followed there. `the
-- platform` answers "iphone" on iOS and "android" on Android (LiveCode's
-- documented values). Verified statically; needs an OXT pass on a mobile engine.
function qsOnionOnMobile
   return (the platform is "iphone" or the platform is "android")
end qsOnionOnMobile

-- Live, authoritative Tor readiness, re-read at the moment of use (never trust the
-- cached sTorReady for a go/no-go). oxIsReady() is true only at 100% bootstrap.
function qsOnionReadyNow
   if not sHasOnion then
      return false
   end if
   return oxIsReady()
end qsOnionReadyNow

-- Bring up the OnionXT control connection at the tail of qsStart (only when
-- sHasOnion). Non-blocking: bootstrap takes tens of seconds and is surfaced by the
-- status callback + the 1 s dash pill. Registers our callbacks and dispatch owner
-- first, then connects on the stock tor control port (9051); the status callback
-- retries the Tor Browser port pair (9151) once on an auth failure.
command qsOnionStart
   if not sHasOnion then
      exit qsOnionStart
   end if
   put "false" into sOnionTriedTB
   oxSetCallbackOwner the long id of me
   oxSetStatusCallback "qsOnionStatus"
   oxSetPeerCallback "qsOnionPeer"
   oxSetControlPort kTorControlPort
   oxSetSocksPort kTorSocksPort
   oxConnectControl
   if the result is not empty then
      qsOnionTryTB
   end if
   qsOnionPill
end qsOnionStart

-- Retry the control connection on the Tor Browser port pair, exactly once.
-- The retry's result is checked (fleet-audit fix): this is the LAST attempt,
-- so a silent failure here left only the pill to notice - one log line names
-- the outcome and what to do about it.
command qsOnionTryTB
   local tR
   if sOnionTriedTB is "true" then
      exit qsOnionTryTB
   end if
   put "true" into sOnionTriedTB
   oxSetControlPort kTorControlPortTB
   oxSetSocksPort kTorSocksPortTB
   oxConnectControl
   put the result into tR
   if tR is not empty then
      qsLog "No Tor control port answered on 127.0.0.1:9051 or 9151 (" & tR & ") - start Tor (or Tor Browser) and reopen this stack to use the private-send features."
   end if
end qsOnionTryTB

-- OnionXT status callback (dispatched with pKind, pInfo). Coalesced bootstrap and
-- event updates on the main thread. Keep it short - it runs on the shared thread.
command qsOnionStatus pKind, pInfo
   -- PIN (2026-09-09): this handler is registered as a library callback, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if pKind is "control" then
      if pInfo is "authenticated" then
         qsLog "Tor control connected - bootstrapping (this can take a minute)..."
      else if (pInfo is "authfailed" or pInfo is "error") then
         qsOnionTryTB
      end if
   else if pKind is "serviceReady" then
      qsOnionServicePublished pInfo
   end if
   put qsOnionReadyNow() into sTorReady
   qsOnionPill
end qsOnionStatus

-- Our onion service descriptor uploaded: build and reveal the share code now (an
-- address handed out earlier would just fail to resolve). One active share, so the
-- serviceReady event is unambiguous. VERIFY: pInfo semantics for serviceReady.
command qsOnionServicePublished pInfo
   local tOnion, tCode
   if sActiveShare["service"] is empty then
      exit qsOnionServicePublished
   end if
   if sActiveShare["revealed"] is "true" then
      exit qsOnionServicePublished
   end if
   put oxServiceAddress(sActiveShare["service"]) into tOnion
   if tOnion is empty then
      exit qsOnionServicePublished
   end if
   if sActiveShare["kind"] is "folder" then
      -- a folder is browser-only: the "code" AND the web link are both the onion URL
      put tOnion into sActiveShare["onion"]
      put "true" into sActiveShare["revealed"]
      put ("http://" & tOnion & "/") into sShareCode
      set the text of field "qsCode" to ("http://" & tOnion & "/")
      set the text of field "qsWebLink" to ("http://" & tOnion & "/")
      set the text of field "qsSharing" to ("Serving the folder " & quote & sActiveShare["name"] & quote & " over Tor - both IPs hidden. Open the link in Tor Browser to browse and download; keep this window open.")
      qsLog "Tor web page published. Open  http://" & tOnion & "/  in Tor Browser to browse the folder. Copy the link to send it."
      exit qsOnionServicePublished
   end if
   put qsMakeTorCode(tOnion, sActiveShare["name"], sActiveShare["salt"], sActiveShare["verify"]) into tCode
   put tCode into sShareCode
   put tOnion into sActiveShare["onion"]
   set the text of field "qsCode" to tCode
   put "true" into sActiveShare["revealed"]
   if sActiveShare["enc"] is kFlagEnc then
      set the text of field "qsSharing" to ("Sharing " & quote & sActiveShare["name"] & quote & " ENCRYPTED over Tor - both IPs hidden. Send the code AND the passphrase; keep this window open. An interrupted transfer restarts from the beginning.")
      qsLog "Private Tor address published. Click Copy and send the code to your friend."
   else if sActiveShare["web"] is "true" then
      -- plaintext + web download on: also hand out the browser URL (Tor Browser)
      set the text of field "qsWebLink" to ("http://" & tOnion & "/")
      set the text of field "qsSharing" to ("Sharing " & quote & sActiveShare["name"] & quote & " over Tor (not encrypted) - both IPs hidden, sender not verified. App users: the code above. Browser: the Web link on the right.")
      qsLog "Tor address published. App code is above; browser download link (Tor Browser): http://" & tOnion & "/"
   else
      -- plaintext, app-only: a browser hitting the onion gets a 'web download off' page
      set the text of field "qsWebLink" to ""
      set the text of field "qsSharing" to ("Sharing " & quote & sActiveShare["name"] & quote & " over Tor (not encrypted) - both IPs hidden, but the sender is not verified. Send the code above; keep this window open. (Tick 'Serve as web download' to also allow a Tor Browser link.)")
      qsLog "Private Tor address published. Click Copy and send the code to your friend."
   end if
end qsOnionServicePublished

-- Repaint the live pill AND drive the toggle's disabled/hilite state. A mode the
-- environment cannot honor never stays silently armed (sTorSend forced off).
-- The pill is the kit's uiPill (chip + centered label), painted ONLY here so
-- its states can never disagree; the kinds map the states semantically:
-- ready = "ok" (green), connecting = "wait" (amber), and every cannot-run
-- state (no extension / needs SodiumXT / no daemon) = "bad" (red). The long
-- start-Tor guidance moved to the log (qsOnionTryTB) - a chip cannot carry a
-- sentence, and the tooltip still explains the pill.
command qsOnionPill
   local tState, tKind
   if there is no button "qsTorToggle" then
      exit qsOnionPill
   end if
   if qsOnionOnMobile() then
      -- the design's distinct reason (qsOnionOnMobile): nothing to install, nothing
      -- to start, so neither "no extension" nor "no daemon" may be what it says
      put "Tor: not on this device" into tState
      put "bad" into tKind
      set the disabled of button "qsTorToggle" to true
      set the tooltip of button "qsTorToggle" to "Not available on this device: sending over Tor needs a desktop running a local tor daemon. Normal sharing works here."
   else if not sHasOnion then
      if sCanEncrypt then
         put "Tor: no extension" into tState
      else
         put "Tor: needs SodiumXT" into tState
      end if
      put "bad" into tKind
      set the disabled of button "qsTorToggle" to true
   else if not oxIsControlAuthenticated() then
      put "Tor: no daemon" into tState
      put "bad" into tKind
      set the disabled of button "qsTorToggle" to true
   else if not oxIsReady() then
      put ("Tor: connecting " & oxBootstrapProgress() & "%") into tState
      put "wait" into tKind
      set the disabled of button "qsTorToggle" to false
   else
      put "Tor: ready" into tState
      put "ok" into tKind
      set the disabled of button "qsTorToggle" to false
   end if
   if (the disabled of button "qsTorToggle") and (sTorSend is "true") then
      put "false" into sTorSend
      set the hilite of button "qsTorToggle" to false
   end if
   uiPill "qsTorPill", tState, "430,8,612,32", tKind
end qsOnionPill

-- Flip the send-over-Tor toggle (managed two-state; autoHilite is off).
command qsToggleTor
   if the disabled of button "qsTorToggle" then
      exit qsToggleTor
   end if
   if sTorSend is "true" then
      put "false" into sTorSend
      set the hilite of button "qsTorToggle" to false
   else
      put "true" into sTorSend
      set the hilite of button "qsTorToggle" to true
      -- Tor and the direct web link are mutually exclusive transports
      put "false" into sWebShare
      if there is a button "qsWebShareToggle" then
         set the hilite of button "qsWebShareToggle" to false
      end if
   end if
end qsToggleTor

-- Flip the "Share via web link" (clearweb) toggle. Mutually exclusive with Tor.
command qsToggleWebShare
   if sWebShare is "true" then
      put "false" into sWebShare
      set the hilite of button "qsWebShareToggle" to false
   else
      put "true" into sWebShare
      set the hilite of button "qsWebShareToggle" to true
      put "false" into sTorSend
      if there is a button "qsTorToggle" then
         set the hilite of button "qsTorToggle" to false
      end if
   end if
end qsToggleWebShare

-- Tear down the onion subsystem on close, BEFORE btStopSession. All idempotent.
command qsOnionStop
   local tK, tErr
   if not sHasOnion then
      exit qsOnionStop
   end if
   repeat for each key tK in sOnionXfers
      try
         oxCloseStream tK
      catch tErr
      end try
   end repeat
   -- close any live folder-server connections too (they are not in sOnionXfers)
   repeat for each key tK in sFsReq
      try
         oxCloseStream tK
      catch tErr
      end try
   end repeat
   if sActiveShare["service"] is not empty then
      try
         oxRemoveService sActiveShare["service"]
      catch tErr
      end try
   end if
   try
      oxDisconnectControl
   catch tErr
   end try
   repeat for each key tK in sRxTmp
      try
         if sRxTmp[tK] is not empty and there is a file sRxTmp[tK] then
            delete file sRxTmp[tK]
         end if
      catch tErr
      end try
   end repeat
end qsOnionStop

-- Reduce an attacker-chosen name (share code OR stream header) to a safe filename
-- LEAF: basename only, no drive/colon, no leading dots, no separators or controls
-- surviving. Empty result becomes "shared-file". Applied before opening any temp
-- and before the final move - closes path traversal / arbitrary write.
function qsSafeLeaf pName
   local tN, tCh, tOut
   put pName into tN
   replace "\" with "/" in tN
   set the itemDelimiter to "/"
   put the last item of tN into tN
   if tN contains ":" then
      set the itemDelimiter to ":"
      put the last item of tN into tN
   end if
   repeat while tN begins with "."
      delete char 1 of tN
   end repeat
   put "" into tOut
   repeat for each char tCh in tN
      if charToNum(tCh) >= 32 and tCh is not "/" and tCh is not "\" then
         put tCh after tOut
      end if
   end repeat
   put tOut into tN
   if tN is empty or tN is ".." or tN is "." then
      return "shared-file"
   end if
   return tN
end qsSafeLeaf

-- Build a BTXTOR1 anonymous share code: prefix, onion, then base64 name/salt/verify
-- (empty salt/verify for a plaintext share). Colons are safe delimiters: neither a
-- v3 .onion nor base64 ever contains ':'.
function qsMakeTorCode pOnion, pName, pSalt, pVerifier
   return kTorCodePrefix & pOnion & ":" & qsB64(textEncode(qsSafeLeaf(pName), "UTF-8")) & ":" & \
      qsB64(pSalt) & ":" & qsB64(pVerifier)
end qsMakeTorCode

-- Byte size of a file WITHOUT loading it whole into memory. Written when 'the
-- detailedFiles' was thought unsupported (it is a misspelling of 'the detailed
-- files', which works: engine note 1.8), so we open the file and count in bounded 4 MiB
-- chunks: O(file size) I/O but O(1) memory. Used for the header totalLen and the
-- large-file warning (both small-file cases in practice). Empty if unreadable.
function qsFileSize pPath
   local tSize
   put 0 into tSize
   open file pPath for binary read
   if the result is not empty then
      return empty
   end if
   repeat
      read from file pPath for 4194304
      if it is empty then
         exit repeat
      end if
      add the number of bytes in it to tSize
   end repeat
   close file pPath
   return tSize
end qsFileSize

-- A pseudo-random high loopback port for OnionXT to bind its internal listener to.
-- A collision surfaces as an oxCreateService error string, and the caller reports it.
function qsPickPort
   return (20000 + random(40000))
end qsPickPort

-- Build the stream header: magic(4) ver(1) flags(1) nameLen(u16 BE) name(UTF-8)
-- totalLen(u64 BE as hi:u32 then lo:u32). Binary discipline throughout.
function qsOnionHeader pName, pEnc, pTotal
   local tNameB, tFlags, tHi, tLo, tOut
   put textEncode(qsSafeLeaf(pName), "UTF-8") into tNameB
   put 0 into tFlags
   if pEnc is kFlagEnc then
      put kFlagEnc into tFlags
   end if
   put (pTotal div 4294967296) into tHi
   put (pTotal mod 4294967296) into tLo
   put kOnionMagic into tOut
   put numToByte(kOnionVer) after tOut
   put numToByte(tFlags) after tOut
   put binaryEncode("n", the number of bytes in tNameB) after tOut
   put tNameB after tOut
   put binaryEncode("NN", tHi, tLo) after tOut
   return tOut
end qsOnionHeader

-- Decode a big-endian unsigned u16 / u32 from raw bytes (matches the golden test).
function qsBEu16 pBytes
   return (byteToNum(byte 1 of pBytes) * 256 + byteToNum(byte 2 of pBytes))
end qsBEu16

function qsBEu32 pBytes
   local tA, tB, tC, tD
   put byteToNum(byte 1 of pBytes) into tA
   put byteToNum(byte 2 of pBytes) into tB
   put byteToNum(byte 3 of pBytes) into tC
   put byteToNum(byte 4 of pBytes) into tD
   return (((tA * 256 + tB) * 256 + tC) * 256 + tD)
end qsBEu32

-- SEND entry: turn a dropped file into a fresh, unlinkable onion service and (once
-- the descriptor uploads) reveal a BTXTOR1 code. Reuses the existing SodiumXT path
-- when a passphrase is set. NO torrent is created.
command qsStartOnionShare pPath, pName, pPass
   local tTotal, tSalt, tKey, tVerifier, tEncPath, tEncFlag, tStreamFile
   local tSvc, tPort, tSafe, tErr
   put qsFileSize(pPath) into tTotal
   if tTotal is empty or tTotal < 0 then
      qsLog "Could not read that file's size."
      exit qsStartOnionShare
   end if
   if tTotal > kAnonSizeWarn then
      answer ("This file is large for an anonymous Tor transfer and will be slow." & return & \
         "For big media, share it on the public swarm instead (that reveals your IP).") with "Cancel" or "Send over Tor anyway"
      if it is not "Send over Tor anyway" then
         exit qsStartOnionShare
      end if
   end if
   put qsSafeLeaf(pName) into tSafe
   put "" into tSalt
   put "" into tVerifier
   put 0 into tEncFlag
   put pPath into tStreamFile
   if pPass is not empty and sCanEncrypt then
      put sxRandomBytes(16) into tSalt
      put sxPwHash(textEncode(pPass, "UTF-8"), tSalt, 32, "2", sxPwMemInteractive()) into tKey
      put sxSecretBox(textEncode(kQsVerify, "ASCII"), tKey) into tVerifier
      put qsTempEncPath() into tEncPath
      put tEncPath into sTempEnc[tEncPath]
      qsLog "Encrypting " & quote & tSafe & quote & " before the private transfer - the app may pause briefly on a large file..."
      put qsEncryptFile(pPath, tEncPath, tKey) into tErr
      if tErr is not empty then
         qsLog "Could not encrypt " & quote & tSafe & quote & ":" && tErr
         try
            if there is a file tEncPath then
               delete file tEncPath
            end if
         catch tErr
         end try
         exit qsStartOnionShare
      end if
      put tEncPath into tStreamFile
      put kFlagEnc into tEncFlag
   else if pPass is not empty then
      qsLog "Sending over Tor WITHOUT encryption (your IP is still hidden, but the sender is not verified) -" && qsEncryptAdvice()
   end if
   -- one active anon share at a time: tear down any previous service + temp
   if sActiveShare["service"] is not empty then
      -- if a receiver is mid-transfer, abort it FIRST so the file handle is closed
      -- before we delete the .enc it is reading (defined cleanup ordering)
      if sActiveShare["stream"] is not empty then
         qsOnionServeAbort sActiveShare["stream"]
      end if
      try
         oxRemoveService sActiveShare["service"]
      catch tErr
      end try
      if sActiveShare["encTmp"] is not empty then
         try
            if there is a file sActiveShare["encTmp"] then
               delete file sActiveShare["encTmp"]
            end if
         catch tErr
         end try
      end if
   end if
   put empty into sActiveShare
   put qsPickPort() into tPort
   oxCreateServiceFromSeed sxRandomBytes(32), kOnionVPort, tPort
   put the result into tSvc
   if tSvc is not an integer then
      qsLog "Could not publish a Tor address:" && tSvc
      if tEncFlag is kFlagEnc then
         try
            if there is a file tEncPath then
               delete file tEncPath
            end if
         catch tErr
         end try
      end if
      exit qsStartOnionShare
   end if
   put "file" into sActiveShare["kind"]
   put tStreamFile into sActiveShare["path"]
   put tSafe into sActiveShare["name"]
   put tEncFlag into sActiveShare["enc"]
   put tSalt into sActiveShare["salt"]
   put tVerifier into sActiveShare["verify"]
   put tPort into sActiveShare["port"]
   put tSvc into sActiveShare["service"]
   put sWebServe into sActiveShare["web"]
   put "false" into sActiveShare["revealed"]
   put "false" into sActiveShare["busy"]
   if tEncFlag is kFlagEnc then
      put tEncPath into sActiveShare["encTmp"]
      put qsFileSize(tEncPath) into sActiveShare["total"]
   else
      put tTotal into sActiveShare["total"]
   end if
   set the text of field "qsCode" to ""
   set the text of field "qsWebLink" to ""
   set the text of field "qsSharing" to ("Publishing a private Tor address for " & quote & tSafe & quote & " - this can take up to a minute...")
   qsLog "Publishing a private Tor service for " & quote & tSafe & quote & "..."
   -- arm the publish watchdog against THIS service handle, so a later share's
   -- watchdog (a rapid second drop) never tears down this one by mistake
   send ("qsOnionPublishWatchdog " & tSvc) to me in kOnionPublishTimeout milliseconds
end qsStartOnionShare

-- SEND entry for a FOLDER: publish an onion and serve the folder as a browsable web
-- page (auto directory listing + streamed, Range-capable downloads). NO torrent, NO
-- encryption (a browser cannot decrypt), NO single-file BTXO transfer - a visitor
-- just opens the printed http://<onion>/ in Tor Browser. One active share at a time.
command qsStartOnionFolder pPath, pName
   local tSvc, tPort, tSafe, tRoot, tErr
   put qsSafeLeaf(pName) into tSafe
   put pPath into tRoot
   replace "\" with "/" in tRoot
   if the last char of tRoot is "/" then
      delete the last char of tRoot
   end if
   -- one active anon share at a time: tear down any previous service + temp. Removing
   -- the service also closes any live folder-server streams (their closed event
   -- cleans the per-stream state).
   if sActiveShare["service"] is not empty then
      if sActiveShare["stream"] is not empty then
         qsOnionServeAbort sActiveShare["stream"]
      end if
      try
         oxRemoveService sActiveShare["service"]
      catch tErr
      end try
      if sActiveShare["encTmp"] is not empty then
         try
            if there is a file sActiveShare["encTmp"] then
               delete file sActiveShare["encTmp"]
            end if
         catch tErr
         end try
      end if
   end if
   put empty into sActiveShare
   put qsPickPort() into tPort
   oxCreateServiceFromSeed sxRandomBytes(32), kOnionVPort, tPort
   put the result into tSvc
   if tSvc is not an integer then
      qsLog "Could not publish a Tor address:" && tSvc
      exit qsStartOnionFolder
   end if
   put "folder" into sActiveShare["kind"]
   put tRoot into sActiveShare["root"]
   put tSafe into sActiveShare["name"]
   put 0 into sActiveShare["enc"]
   put tPort into sActiveShare["port"]
   put tSvc into sActiveShare["service"]
   put "true" into sActiveShare["web"]
   put "false" into sActiveShare["revealed"]
   set the text of field "qsCode" to ""
   set the text of field "qsWebLink" to ""
   set the text of field "qsSharing" to ("Publishing a private Tor address for the folder " & quote & tSafe & quote & " - this can take up to a minute...")
   qsLog "Publishing a private Tor web page for the folder " & quote & tSafe & quote & "..."
   send ("qsOnionPublishWatchdog " & tSvc) to me in kOnionPublishTimeout milliseconds
end qsStartOnionFolder

-- If the descriptor never uploads in time, tear the half-built service down.
command qsOnionPublishWatchdog pService
   local tErr
   if sActiveShare["service"] is empty then
      exit qsOnionPublishWatchdog
   end if
   if sActiveShare["service"] is not pService then
      exit qsOnionPublishWatchdog   -- superseded by a newer share; clean no-op
   end if
   if sActiveShare["revealed"] is "true" then
      exit qsOnionPublishWatchdog
   end if
   try
      oxRemoveService sActiveShare["service"]
   catch tErr
   end try
   if sActiveShare["encTmp"] is not empty then
      try
         if there is a file sActiveShare["encTmp"] then
            delete file sActiveShare["encTmp"]
         end if
      catch tErr
      end try
   end if
   put empty into sActiveShare
   set the text of field "qsSharing" to ""
   qsLog "Tor could not publish the private address in time. Make sure the pill says 'ready', then try again."
end qsOnionPublishWatchdog

-- A receiver dialed our service: OnionXT hands us a fresh inbound stream. Register
-- its stream callback and wait for the 4-byte magic request before we push. One
-- active receiver at a time for QuickShare (a sequential retry reuses the code).
command qsOnionPeer pStream, pService, pPeerAddr
   if sActiveShare["service"] is empty then
      oxCloseStream pStream
      exit qsOnionPeer
   end if
   -- a FOLDER share is a concurrent browsable web server: each connection is its own
   -- per-stream state (no single-file busy gate), so a page + its icons + downloads
   -- are all served at once.
   if sActiveShare["kind"] is "folder" then
      qsFsPeer pStream
      exit qsOnionPeer
   end if
   if sActiveShare["busy"] is "true" then
      oxCloseStream pStream
      exit qsOnionPeer
   end if
   put "true" into sActiveShare["busy"]
   put pStream into sActiveShare["stream"]
   -- do not seed a transfers row yet: only a real file transfer (the BTXO app
   -- protocol, or an HTTP GET /download) gets a row, so a browser's index or
   -- favicon hit leaves no noise in the Transfers list.
   put "" into sTxReq[pStream]
   put "" into sTxMode[pStream]
   put "" into sTxRaw[pStream]
   put the milliseconds into sTxDeadline[pStream]
   oxSetStreamCallback pStream, "qsOnionServeStream"
   send ("qsOnionSendWatchdog " & pStream) to me in kOnionSendTimeout milliseconds
end qsOnionPeer

-- Sender's per-stream handler. Auto-detects the caller from the first byte: the
-- app sends the "BTXO" magic (framed protocol); a browser sends "GET "/"HEAD "
-- (HTTP). Anything else is junk from a local process and is dropped.
command qsOnionServeStream pStream, pEvent, pData
   local tFirst, tCrlf2
   -- PIN (2026-09-09): this handler is registered as a library callback, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if pEvent is "data" then
      if sActiveShare["stream"] is not pStream then
         exit qsOnionServeStream
      end if
      if sOnionXfers[pStream]["state"] is "active" then
         exit qsOnionServeStream   -- a transfer is already running; ignore extra inbound
      end if
      put pData after sTxReq[pStream]
      put the milliseconds into sTxDeadline[pStream]
      if the number of bytes in sTxReq[pStream] < 1 then
         exit qsOnionServeStream
      end if
      if sTxMode[pStream] is empty then
         put byte 1 of sTxReq[pStream] into tFirst
         if tFirst is "G" or tFirst is "H" then
            put "http" into sTxMode[pStream]
         else if tFirst is "B" then
            if the number of bytes in sTxReq[pStream] < 4 then
               exit qsOnionServeStream
            end if
            if (byte 1 to 4 of sTxReq[pStream]) is not kOnionMagic then
               oxCloseStream pStream
               qsOnionServeAbort pStream
               exit qsOnionServeStream
            end if
            put "btxo" into sTxMode[pStream]
         else
            oxCloseStream pStream
            qsOnionServeAbort pStream
            exit qsOnionServeStream
         end if
      end if
      if sTxMode[pStream] is "btxo" then
         qsOnionBeginSend pStream
      else
         -- HTTP: serve once the whole request header block (CRLF CRLF) has arrived
         put (numToByte(13) & numToByte(10) & numToByte(13) & numToByte(10)) into tCrlf2
         if sTxReq[pStream] contains tCrlf2 then
            qsOnionServeHttp pStream
         else if the number of bytes in sTxReq[pStream] > 16384 then
            oxCloseStream pStream
            qsOnionServeAbort pStream
         end if
      end if
   else if pEvent is "closed" or pEvent is "error" then
      if sOnionXfers[pStream]["state"] is "active" then
         qsOnionServeAbort pStream   -- peer dropped mid-transfer
      end if
   end if
end qsOnionServeStream

-- Open the file, send the header, and arm the frame pump.
command qsOnionBeginSend pStream
   local tHeader
   put sActiveShare["name"] into sOnionXfers[pStream]["name"]
   put "sending" into sOnionXfers[pStream]["dir"]
   if sActiveShare["enc"] is kFlagEnc then
      put "true" into sOnionXfers[pStream]["enc"]
   else
      put "" into sOnionXfers[pStream]["enc"]
   end if
   put sActiveShare["total"] into sOnionXfers[pStream]["total"]
   put 0 into sOnionXfers[pStream]["got"]
   put "active" into sOnionXfers[pStream]["state"]
   open file sActiveShare["path"] for binary read
   if the result is not empty then
      qsLog "Could not open the file to send:" && the result
      qsOnionServeAbort pStream
      exit qsOnionBeginSend
   end if
   put sActiveShare["path"] into sTxPath[pStream]
   put 0 into sTxOffset[pStream]
   put sActiveShare["total"] into sTxTotal[pStream]
   put the milliseconds into sTxDeadline[pStream]
   put qsOnionHeader(sActiveShare["name"], sActiveShare["enc"], sActiveShare["total"]) into tHeader
   oxWrite pStream, tHeader
   if the result is not empty then
      qsLog "Private send failed (header):" && the result
      qsOnionServeAbort pStream
      exit qsOnionBeginSend
   end if
   send ("qsOnionSendPump " & pStream) to me in kOnionPumpTick milliseconds
end qsOnionBeginSend

-- One frame per tick (never a tight loop). Sequential reads advance the file.
command qsOnionSendPump pStream
   local tSlice
   if sTxPath[pStream] is empty then
      exit qsOnionSendPump
   end if
   -- NOTE: no writability gate here. An earlier oxStreamState-based backpressure
   -- gate could misread a live stream (a "connected" state contains "connect") and
   -- STALL forever, so the send watchdog then falsely closed the connection and the
   -- file body never arrived (the browser saw "connection lost"). We pace with the
   -- kOnionPumpTick timer + oxWrite's error return instead; a real backpressure gate
   -- needs the on-engine oxStreamState VERIFY (what does an open stream report?).
   read from file sTxPath[pStream] for kOnionChunk
   put it into tSlice
   if tSlice is empty then
      -- BTXO ends with a zero-length terminator; HTTP relies on Content-Length
      if sTxRaw[pStream] is not "true" then
         oxWrite pStream, binaryEncode("N", 0)
      end if
      close file sTxPath[pStream]
      put "done" into sOnionXfers[pStream]["state"]
      qsLog "Sent " & quote & sActiveShare["name"] & quote & " over Tor."
      oxCloseStream pStream
      qsOnionServeCleanup pStream
      exit qsOnionSendPump
   end if
   if sTxRaw[pStream] is "true" then
      oxWrite pStream, tSlice
   else
      oxWrite pStream, (binaryEncode("N", the number of bytes in tSlice) & tSlice)
   end if
   if the result is not empty then
      qsLog "Private send failed:" && the result
      qsOnionServeAbort pStream
      exit qsOnionSendPump
   end if
   add (the number of bytes in tSlice) to sTxOffset[pStream]
   put sTxOffset[pStream] into sOnionXfers[pStream]["got"]
   put the milliseconds into sTxDeadline[pStream]
   send ("qsOnionSendPump " & pStream) to me in kOnionPumpTick milliseconds
end qsOnionSendPump

-- Clear per-stream send state and free the share for the next sequential receiver.
command qsOnionServeCleanup pStream
   local tErr
   try
      close file sTxPath[pStream]
   catch tErr
   end try
   put empty into sTxPath[pStream]
   put empty into sTxOffset[pStream]
   put empty into sTxTotal[pStream]
   put empty into sTxDeadline[pStream]
   put empty into sTxReq[pStream]
   put empty into sTxMode[pStream]
   put empty into sTxRaw[pStream]
   if sActiveShare["stream"] is pStream then
      put "false" into sActiveShare["busy"]
      put empty into sActiveShare["stream"]
   end if
end qsOnionServeCleanup

command qsOnionServeAbort pStream
   if sOnionXfers[pStream] is not empty then
      put "error" into sOnionXfers[pStream]["state"]
   end if
   oxCloseStream pStream
   qsOnionServeCleanup pStream
end qsOnionServeAbort

-- Idle watchdog for a serve stream, armed at accept. Keyed off sActiveShare's
-- current stream (which cleanup clears) so it works before a transfer row exists
-- and no-ops once the stream is done/superseded.
command qsOnionSendWatchdog pStream
   if sActiveShare["stream"] is not pStream then
      exit qsOnionSendWatchdog
   end if
   if (the milliseconds - sTxDeadline[pStream]) > kOnionSendTimeout then
      qsLog "The private transfer stalled - closing it."
      qsOnionServeAbort pStream
      exit qsOnionSendWatchdog
   end if
   send ("qsOnionSendWatchdog " & pStream) to me in kOnionSendTimeout milliseconds
end qsOnionSendWatchdog

-- ---- serve a browser over HTTP (plaintext shares only) ----------------------
-- A plaintext Tor share ALSO answers a plain browser: open http://<onion>/ in Tor
-- Browser and download it, no app needed. IP-anonymous (Tor), but NOT encrypted
-- and the sender is not verified - only plaintext shares are ever served this way
-- (a browser cannot decrypt a SodiumXT .enc). Routes: "/" = an index page with a
-- Download link; "/download" = the file bytes; anything else (favicon, ...) = 404.
command qsOnionServeHttp pStream
   local tReq, tMethod, tPath, tHead, tFn, tCrlf
   put (numToChar(13) & numToChar(10)) into tCrlf
   put textDecode(sTxReq[pStream], "UTF-8") into tReq
   put word 1 of tReq into tMethod
   put word 2 of tReq into tPath
   if sActiveShare["enc"] is kFlagEnc then
      qsOnionHttpText pStream, "200 OK", "text/html; charset=utf-8", qsHtmlEncrypted(), tMethod
      exit qsOnionServeHttp
   end if
   if sActiveShare["web"] is not "true" then
      qsOnionHttpText pStream, "403 Forbidden", "text/html; charset=utf-8", qsHtmlDisabled(), tMethod
      exit qsOnionServeHttp
   end if
   if tPath is "/download" then
      put qsSafeLeaf(sActiveShare["name"]) into tFn
      replace quote with "" in tFn
      replace ";" with "" in tFn
      put ("HTTP/1.1 200 OK" & tCrlf & "Content-Type: application/octet-stream" & tCrlf & \
         "Content-Length: " & sActiveShare["total"] & tCrlf & \
         "Content-Disposition: attachment; filename=" & quote & tFn & quote & tCrlf & \
         "Connection: close" & tCrlf & tCrlf) into tHead
      -- seed a real transfer row (only /download counts as a transfer)
      put tFn into sOnionXfers[pStream]["name"]
      put "sending" into sOnionXfers[pStream]["dir"]
      put "" into sOnionXfers[pStream]["enc"]
      put sActiveShare["total"] into sOnionXfers[pStream]["total"]
      put 0 into sOnionXfers[pStream]["got"]
      put "active" into sOnionXfers[pStream]["state"]
      oxWrite pStream, textEncode(tHead, "UTF-8")
      if the result is not empty then
         qsOnionServeAbort pStream
         exit qsOnionServeHttp
      end if
      if tMethod is "HEAD" then
         put "done" into sOnionXfers[pStream]["state"]
         oxCloseStream pStream
         qsOnionServeCleanup pStream
         exit qsOnionServeHttp
      end if
      open file sActiveShare["path"] for binary read
      if the result is not empty then
         qsOnionServeAbort pStream
         exit qsOnionServeHttp
      end if
      put sActiveShare["path"] into sTxPath[pStream]
      put "true" into sTxRaw[pStream]
      put the milliseconds into sTxDeadline[pStream]
      send ("qsOnionSendPump " & pStream) to me in kOnionPumpTick milliseconds
      exit qsOnionServeHttp
   end if
   if tPath is "/" then
      qsOnionHttpText pStream, "200 OK", "text/html; charset=utf-8", qsHtmlIndex(), tMethod
      exit qsOnionServeHttp
   end if
   qsOnionHttpText pStream, "404 Not Found", "text/plain; charset=utf-8", "Not found.", tMethod
end qsOnionServeHttp

-- Send a small text/html HTTP response and close (used for the index, the
-- encrypted notice, and 404s - never for the file body).
command qsOnionHttpText pStream, pStatus, pType, pBody, pMethod
   local tData, tHead, tCrlf, tBody
   put (numToChar(13) & numToChar(10)) into tCrlf
   put textEncode(pBody, "UTF-8") into tData
   put ("HTTP/1.1 " & pStatus & tCrlf & "Content-Type: " & pType & tCrlf & \
      "Content-Length: " & (the number of bytes in tData) & tCrlf & "Connection: close" & tCrlf & tCrlf) into tHead
   -- the single-file path's twin of qsFsSendText's HEAD rule (2026-09-24): the index
   -- page, the encrypted notice, the web-download-off page and the 404 all used to
   -- send their body to a HEAD. pMethod is the request line's first word, passed by
   -- qsOnionServeHttp; /download already stopped after its head for a HEAD.
   -- Verified statically; needs an OXT + live-Tor pass.
   if pMethod is "HEAD" then
      put "" into tBody
   else
      put tData into tBody
   end if
   oxWrite pStream, (textEncode(tHead, "UTF-8") & tBody)
   oxCloseStream pStream
   qsOnionServeCleanup pStream
end qsOnionHttpText

-- The download landing page (single-quoted HTML attributes so the LiveCode string
-- literals never contain a double quote). Shows the name, size, a Download button,
-- and the honest "anonymous but not encrypted" notice.
function qsHtmlIndex
   local tName, tSize
   put qsSafeLeaf(sActiveShare["name"]) into tName
   replace "&" with "&amp;" in tName
   replace "<" with "&lt;" in tName
   replace ">" with "&gt;" in tName
   put qsBytes(sActiveShare["total"]) into tSize
   return ("<!doctype html><html><head><meta charset='utf-8'>" & \
      "<meta name='viewport' content='width=device-width,initial-scale=1'>" & \
      "<title>Download</title></head>" & \
      "<body style='font-family:system-ui,sans-serif;max-width:34em;margin:3em auto;padding:0 1em'>" & \
      "<h2>" & tName & "</h2><p>" & tSize & " - shared privately over Tor.</p>" & \
      "<p><a href='/download' download style='display:inline-block;padding:.6em 1.2em;" & \
      "background:#2c5aa0;color:#fff;text-decoration:none;border-radius:6px'>Download</a></p>" & \
      "<p style='color:#888;font-size:.9em'>This transfer is anonymous - both IP addresses are hidden by " & \
      "Tor - but it is NOT encrypted, and the sender is not cryptographically verified.</p></body></html>")
end qsHtmlIndex

function qsHtmlEncrypted
   return ("<!doctype html><html><head><meta charset='utf-8'><title>Encrypted</title></head>" & \
      "<body style='font-family:system-ui,sans-serif;max-width:34em;margin:3em auto;padding:0 1em'>" & \
      "<h2>This file is encrypted</h2><p>It cannot be downloaded in a browser. Ask the sender for the " & \
      "app share code and the passphrase.</p></body></html>")
end qsHtmlEncrypted

-- ==== the FOLDER web server (Model C, a browsable page over the onion) ========
-- When the active share is a FOLDER, serve sActiveShare["root"] as a browsable web
-- page over the onion: an auto directory listing, index.html precedence, a
-- trailing-slash redirect, MIME by extension, and STREAMED, Range-capable downloads
-- (resumable + seekable). Concurrency-safe: every browser connection is its own
-- per-stream state, and the pump opens/seeks/reads/closes the file within a single
-- tick (no yield between), so two browsers can pull the SAME file without sharing a
-- cursor (LiveCode keys a file handle by path and no-ops a second open). Read-only
-- (GET/HEAD); ".." is refused after URL-decoding; file names are HTML-escaped; a
-- dot-leading segment does not exist (404, and never listed) and neither does a
-- reserved /_qs or /_edit path no route answered (2026-09-27, qsHasDotSegment and
-- qsHttpReservedPath; verified statically; needs an OXT + live-Tor pass). This
-- is the standalone Onion File Server folded into Quick Share. Verified STATICALLY +
-- by tests/fileserver_golden.py; the one unproven primitive is `seek to N in file`
-- in qsFsPump (flagged VERIFY), used for every download so any base error is a loud,
-- first-test-obvious failure, not silent corruption.

command qsFsPeer pStream
   put "" into sFsReq[pStream]
   put "false" into sFsServed[pStream]
   put "" into sFsMethod[pStream]          -- no method parsed yet (qsFsServePath sets it)
   put the milliseconds into sFsTxDeadline[pStream]
   oxSetStreamCallback pStream, "qsFsStream"
   send ("qsFsWatchdog " & pStream) to me in kOnionSendTimeout milliseconds
end qsFsPeer

-- Accumulate the request until it is COMPLETE: the CRLFCRLF header terminator has
-- arrived AND, if the head declares a Content-Length (a POST to a route), the whole
-- body too. The kFsMaxReq cap bounds head + body together (abuse guard).
command qsFsStream pStream, pEvent, pData
   -- PIN (2026-09-09): this handler is registered as a library callback, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if pEvent is "data" then
      if sFsServed[pStream] is "true" then
         exit qsFsStream
      end if
      put pData after sFsReq[pStream]
      put the milliseconds into sFsTxDeadline[pStream]
      if the number of bytes in sFsReq[pStream] > kFsMaxReq then
         put "true" into sFsServed[pStream]
         qsFsSendText pStream, "413 Payload Too Large", "text/plain; charset=utf-8", "Request too large."
         exit qsFsStream
      end if
      if qsHttpReqComplete(sFsReq[pStream]) then
         put "true" into sFsServed[pStream]
         qsFsHandle pStream
      end if
   else if pEvent is "closed" or pEvent is "error" then
      qsFsCleanup pStream
   end if
end qsFsStream

command qsFsHandle pStream
   local tHeaders
   put qsHttpParse(sFsReq[pStream]) into tHeaders
   qsFsServePath pStream, tHeaders
end qsFsHandle

-- ==== the light HTTP backend (request framing, routes, replies) ==============
-- Shared by BOTH transports (onion + clearweb). A request is parsed into an array
-- (__method / __path / __query / __body + lowercased headers); a registered dynamic
-- route (qsHttpRoute) is answered by an xTalk handler in this script via qsHttpReply.
-- The connection is an opaque token "ox:<stream>" or "cw:<socket>" so a route handler
-- and qsHttpReply stay transport-neutral.

-- 1-based byte index of the first CR of the CRLFCRLF that ends the header block, or 0
-- if the head is not fully received yet. Byte discipline (no char/line on binary),
-- mirroring OnionXT's proven onion-httpd.
function qsHttpHeaderEnd pData
   local tN, tI, tB1, tB2, tB3, tB4
   put the number of bytes in pData into tN
   if tN < 4 then
      return 0
   end if
   repeat with tI = 1 to tN - 3
      put byteToNum(byte tI of pData) into tB1
      if tB1 is 13 then
         put byteToNum(byte (tI + 1) of pData) into tB2
         put byteToNum(byte (tI + 2) of pData) into tB3
         put byteToNum(byte (tI + 3) of pData) into tB4
         if tB2 is 10 and tB3 is 13 and tB4 is 10 then
            return tI
         end if
      end if
   end repeat
   return 0
end qsHttpHeaderEnd

-- Is the request fully received? The head must have arrived, and if it declares a
-- Content-Length (a POST to a route) the whole body too. GET/HEAD have no body.
function qsHttpReqComplete pData
   local tHeadEnd, tHeaders, tContentLen, tBodyStart, tHave
   put qsHttpHeaderEnd(pData) into tHeadEnd
   if tHeadEnd is 0 then
      return false
   end if
   put qsHttpParseHead(byte 1 to (tHeadEnd - 1) of pData) into tHeaders
   put tHeaders["content-length"] into tContentLen
   if tContentLen is empty or tContentLen is not an integer then
      return true
   end if
   put tHeadEnd + 4 into tBodyStart
   put (the number of bytes in pData) - tBodyStart + 1 into tHave
   return (tHave >= tContentLen)
end qsHttpReqComplete

-- Parse the head block (request line + header lines, ASCII) into an array: __method /
-- __path / __query, plus lowercased header names -> values. Save/restore delimiters.
function qsHttpParseHead pHeadBytes
   local tText, tSaved, tSavedID, tReqLine, tResource, tI, tLine, tColon, tName, tValue, tOut
   put textDecode(pHeadBytes, "UTF-8") into tText
   put the lineDelimiter into tSaved
   put the itemDelimiter into tSavedID
   set the lineDelimiter to (numToChar(13) & numToChar(10))
   put line 1 of tText into tReqLine
   put toUpper(word 1 of tReqLine) into tOut["__method"]
   put word 2 of tReqLine into tResource
   set the itemDelimiter to "?"
   put item 1 of tResource into tOut["__path"]
   if the number of items of tResource > 1 then
      put item 2 to -1 of tResource into tOut["__query"]
   end if
   repeat with tI = 2 to the number of lines of tText
      put line tI of tText into tLine
      if tLine is empty then
         next repeat
      end if
      put offset(":", tLine) into tColon
      if tColon > 1 then
         put toLower(qsTrim(char 1 to (tColon - 1) of tLine)) into tName
         put qsTrim(char (tColon + 1) to -1 of tLine) into tValue
         -- "__" is our reserved pseudo-field namespace (__method/__path/__query/__body);
         -- never let a client header shadow one. (Real HTTP header names never start "__".)
         if tName begins with "__" then
            next repeat
         end if
         put tValue into tOut[tName]
      end if
   end repeat
   set the lineDelimiter to tSaved
   set the itemDelimiter to tSavedID
   return tOut
end qsHttpParseHead

-- Full parse: the head plus the raw body bytes, CAPPED to the declared Content-Length
-- (so trailing/pipelined bytes never bleed into __body). __body is RAW bytes (a POST
-- body may be binary), the head is text.
function qsHttpParse pData
   local tHeadEnd, tOut, tContentLen, tBodyStart, tBodyEnd
   put qsHttpHeaderEnd(pData) into tHeadEnd
   if tHeadEnd is 0 then
      put qsHttpParseHead(pData) into tOut     -- defensive: no terminator seen
      put "" into tOut["__body"]
      return tOut
   end if
   put qsHttpParseHead(byte 1 to (tHeadEnd - 1) of pData) into tOut
   put "" into tOut["__body"]
   put tOut["content-length"] into tContentLen
   if tContentLen is an integer and tContentLen > 0 then
      put tHeadEnd + 4 into tBodyStart
      if tBodyStart <= the number of bytes in pData then
         put tBodyStart + tContentLen - 1 into tBodyEnd
         if tBodyEnd > the number of bytes in pData then
            put the number of bytes in pData into tBodyEnd
         end if
         put byte tBodyStart to tBodyEnd of pData into tOut["__body"]
      end if
   end if
   return tOut
end qsHttpParse

-- Register a dynamic route: pHandler is a command in THIS script, called as
-- pHandler pConn, pRequest (pRequest is the parsed array; reply with qsHttpReply).
-- Keyed by qsRouteKey (case-exact). The value stays the bare handler name: nothing in
-- this demo walks the table (nocloud's does, for Allow, so its entries carry their
-- method and path as well).
command qsHttpRoute pMethod, pPath, pHandler
   put pHandler into sHttpRoutes[qsRouteKey(pMethod, pPath)]
end qsHttpRoute

-- ---- route-table keys: CASE-EXACT, on purpose (2026-09-25; nocloud's, ported the
-- same day, as its qsRouteLookupKey was on 2026-09-24) ----------------------------------
-- HTTP paths are case-sensitive (RFC 3986 6.2.2.1: only the scheme and host fold). The
-- table was keyed by the TEXT "METHOD /path", and the engine folds array KEYS unless the
-- caseSensitive (a handler-local property) is true - tA["A"] and tA["a"] are ONE element
-- (the suite's engine note 2.7, OBSERVED 2026-09-15) - so GET /_EDIT reached the
-- /_edit route and a HEAD to /_QS/INFO fell back to /_qs/info. Nothing failed OPEN (the
-- editor's handlers gate themselves on qsEditReachable, whatever the path's case), but a
-- path the server never declared was answered by a route. A mixed-case /_Edit now
-- misses the table and falls to the static pipeline, whose reserved-namespace guard
-- (qsHttpReservedPath, nocloud's of 2026-08-17, ported here 2026-09-27) answers it a
-- 404; until that port it was served like any other undeclared path.

-- The lowercase hex of pText's UTF-8 bytes: an array key no case fold can merge with
-- another, because its only letters are a-f and always lower case. A pure-script loop
-- rather than binaryDecode("H*"): tools/check-script-vectors.py runs this handler through
-- an interpreter that models no binaryDecode, and a route key is a few dozen bytes.
-- Pure; tests/fileserver_golden.py mirrors it as hex_key() (nocloud's golden too).
function qsHexKey pText
   local tBytes, tDigits, tHex, tI, tN
   put "0123456789abcdef" into tDigits
   put textEncode(pText, "UTF-8") into tBytes
   put empty into tHex
   repeat with tI = 1 to the number of bytes of tBytes
      put byteToNum(byte tI of tBytes) into tN
      put (char (tN div 16 + 1) of tDigits) & (char (tN mod 16 + 1) of tDigits) after tHex
   end repeat
   return tHex
end qsHexKey

-- The route-table key for pMethod + pPath: the hex (qsHexKey) of "METHOD /path", the method
-- upper-cased first. Methods fold ON PURPOSE (a "get" has always matched GET here, and the
-- serve paths' method tests fold too); paths do not. Pure; golden: route_key().
function qsRouteKey pMethod, pPath
   return qsHexKey(toUpper(pMethod) & space & pPath)
end qsRouteKey

-- The route-table key a request DISPATCHES to, or empty when pTable has no route for it -
-- the one place HEAD is turned back into GET (ported 2026-09-24 from nocloud's
-- 2026-08-17 qsRouteLookupKey). Every method looks up its own key; a HEAD that finds no
-- HEAD route of its own (an explicit one wins - it may want to answer differently) falls
-- back to the GET key, because HEAD is GET-without-a-body. Until the port both serve
-- paths built the key from the literal method, so a HEAD missed the table and fell
-- through to the static pipeline, where a route path has no file and no "." in its leaf:
-- qsSiteSpaTarget handed back index.html, so on a shared folder with one, HEAD /_qs/info
-- answered 200 text/html while GET /_qs/info answered JSON. The body is suppressed
-- downstream (qsFsSendText / qsCwSendText), so the fallback reply carries the GET's
-- headers and no bytes. Since 2026-09-25 the keys are case-exact (qsRouteKey) and this
-- READS the table itself, so tools/check-script-vectors.py drives the read the engine
-- folds against tests/fileserver_golden.py's route_lookup_key(). Verified statically;
-- needs an OXT pass.
function qsRouteLookupKey pMethod, pPath, pTable
   local tMethod, tKey
   -- an empty table (sHttpRoutes before qsStart registers the first route) routes nothing
   if pTable is not an array then
      return empty
   end if
   put toUpper(pMethod) into tMethod
   put qsRouteKey(tMethod, pPath) into tKey
   if pTable[tKey] is not empty then
      return tKey
   end if
   if tMethod is "HEAD" then
      put qsRouteKey("GET", pPath) into tKey
      if pTable[tKey] is not empty then
         return tKey
      end if
   end if
   return empty
end qsRouteLookupKey

-- Call a route handler; a throw or a missing handler becomes a clean 500 (so a buggy
-- route never crashes the poll loop or leaves the connection hung).
command qsHttpDispatch pConn, pHandler, pRequest
   local tErr
   try
      dispatch pHandler to me with pConn, pRequest
      if the result is "unhandled" then
         qsHttpReply pConn, 500, "text/plain; charset=utf-8", ("Route handler not found: " & pHandler)
      end if
   catch tErr
      qsHttpReply pConn, 500, "text/plain; charset=utf-8", ("Route handler error: " & tErr)
   end try
end qsHttpDispatch

-- Reply from a route handler, transport-neutral. pConn is "ox:<stream>" (onion) or
-- "cw:<socket>" (clearweb); we route to the matching one-shot text sender, which sets
-- Content-Length, closes, and cleans up.
command qsHttpReply pConn, pCode, pType, pBody
   local tKind, tId, tStatus
   put char 1 to 3 of pConn into tKind
   put char 4 to -1 of pConn into tId
   put pCode & space & qsHttpReason(pCode) into tStatus
   if tKind is "ox:" then
      qsFsSendText tId, tStatus, pType, pBody
   else
      qsCwSendText tId, tStatus, pType, pBody
   end if
end qsHttpReply

function qsHttpReason pCode
   if pCode is 200 then
      return "OK"
   else if pCode is 201 then
      return "Created"
   else if pCode is 204 then
      return "No Content"
   else if pCode is 400 then
      return "Bad Request"
   else if pCode is 401 then
      return "Unauthorized"
   else if pCode is 403 then
      return "Forbidden"
   else if pCode is 404 then
      return "Not Found"
   else if pCode is 405 then
      return "Method Not Allowed"
   else if pCode is 409 then
      return "Conflict"
   else if pCode is 413 then
      return "Payload Too Large"
   else if pCode is 500 then
      return "Internal Server Error"
   end if
   return "OK"
end qsHttpReason

-- Escape a string for a JSON value (backslash FIRST, then the rest).
function qsJsonEscape pText
   local tOut, tBack
   put numToChar(92) into tBack           -- a single backslash
   put pText into tOut
   replace tBack with (tBack & tBack) in tOut
   replace quote with (tBack & quote) in tOut
   replace numToChar(13) with (tBack & "r") in tOut
   replace numToChar(10) with (tBack & "n") in tOut
   replace numToChar(9) with (tBack & "t") in tOut
   return tOut
end qsJsonEscape

-- The built-in demo route (registered in qsStart): GET /_qs/info returns a little live
-- share metadata as JSON. Copy this shape for your own routes.
command qsInfoRoute pConn, pRequest
   local tJson, tName, tMode, tQ
   put "" into tName
   put "none" into tMode
   if sCwActive is "true" then
      put sCwName into tName
      put "clearweb" into tMode
   else if sActiveShare["kind"] is "folder" then
      put sActiveShare["name"] into tName
      put "tor" into tMode
   end if
   put quote into tQ
   put "{" & tQ & "app" & tQ & ":" & tQ & "TorrentXT Quick Share" & tQ & "," & \
      tQ & "mode" & tQ & ":" & tQ & qsJsonEscape(tMode) & tQ & "," & \
      tQ & "share" & tQ & ":" & tQ & qsJsonEscape(tName) & tQ & "," & \
      tQ & "method" & tQ & ":" & tQ & qsJsonEscape(pRequest["__method"]) & tQ & "}" into tJson
   qsHttpReply pConn, 200, "application/json; charset=utf-8", tJson
end qsInfoRoute

-- ============================================================================
-- THE LIVE WEB EDITOR (Phase C). LAN-ONLY, password-gated, OFF by default. See the
-- editor state locals up top for the trust model. Its routes are registered once in
-- qsStart and are always present; every one gates on qsEditReachable first, so a Tor
-- visitor or a public clearweb peer just gets a 404 and never learns an editor exists.
-- SodiumXT (sx*) is required for the password - without it the editor cannot be enabled
-- (it fails closed). Writes are confined to the served folder by qsEditSafePath.
-- ----------------------------------------------------------------------------

-- Is this connection from the local network (so it MAY reach the editor)? The only
-- trustworthy signal is the TCP peer address the engine hands us, which a remote
-- attacker cannot forge across the internet - NEVER a request header. Tor (ox:) is by
-- definition remote, so it is always refused. For clearweb (cw:) the connection token
-- carries the accepted-socket id "<ip>:<port>"; the peer ip is up to the first colon.
function qsEditIsLocal pConn
   local tKind, tId, tIp, tSavedID, tA, tB
   put char 1 to 3 of pConn into tKind
   if tKind is not "cw:" then
      return false                    -- Tor, and anything unexpected: not local
   end if
   put char 4 to -1 of pConn into tId
   if tId begins with "::1" then
      return true                     -- IPv6 loopback ("::1:<port>")
   end if
   -- The rest assumes an IPv4 "<ip>:<port>" peer id (what OXT's TCP listener yields on a
   -- LAN). A globally-routable IPv6 peer (2xxx.., fe80.., fc00..) has a non-numeric first
   -- field, so it falls through to false = REMOTE - a safe default. IPv6 LAN peers other
   -- than loopback are therefore not recognised as local (refused, never wrongly allowed).
   put the itemDelimiter into tSavedID
   set the itemDelimiter to ":"
   put item 1 of tId into tIp         -- "<ip>:<port>[|n]" -> the ip
   set the itemDelimiter to "."
   put item 1 of tIp into tA
   put item 2 of tIp into tB
   set the itemDelimiter to tSavedID
   if tA is not a number then
      return false
   end if
   -- Deliberately STRICTER than qsIsPrivateIp: a true LAN / loopback only. Carrier-NAT
   -- space (100.64/10) is the ISP's SHARED range, not your home network, so it is NOT
   -- treated as local for the editor - even though qsIsPrivateIp (used only to decide
   -- whether to SHOW an internet link) accepts it. Loopback 127/8, RFC-1918 10/8 +
   -- 172.16-31/12 + 192.168/16, and link-local 169.254/16 are the local ranges.
   if tA is 10 or tA is 127 then
      return true
   end if
   if tA is 192 and tB is 168 then
      return true
   end if
   if tA is 169 and tB is 254 then
      return true
   end if
   if tA is 172 and tB is a number and tB >= 16 and tB <= 31 then
      return true
   end if
   return false
end qsEditIsLocal

-- The disk root the editor may read/write: the CURRENTLY-shared clearweb FOLDER. A
-- single-file share or no active folder share -> empty (editing unavailable). Editing
-- is tied to the clearweb folder server because that is the only surface a LAN browser
-- can reach.
function qsEditServedRoot
   if sCwActive is "true" and sCwKind is "folder" then
      return sCwRoot
   end if
   return ""
end qsEditServedRoot

-- Is the editor even reachable for this connection? It must be ENABLED, SodiumXT must
-- be present, there must be a served folder, AND the peer must be local. The outer
-- gate: when false the route answers 404 (invisible to the caller), never hinting an
-- editor could exist.
function qsEditReachable pConn
   if sEditOn is not "true" then
      return false
   end if
   if not sCanEncrypt then
      return false
   end if
   if qsEditServedRoot() is empty then
      return false
   end if
   return qsEditIsLocal(pConn)
end qsEditReachable

-- Does pKey open the edit verifier (proving the login password was correct)? Mirrors
-- qsKeyOpensVerifier; a wrong key makes sxSecretBoxOpen throw, which we catch as false.
function qsEditKeyOpens pKey
   local tOut, tErr
   if sEditVerify is empty then
      return false
   end if
   try
      put sxSecretBoxOpen(sEditVerify, pKey) into tOut
   catch tErr
      return false
   end try
   return (textDecode(tOut, "ASCII") is kEditVerify)
end qsEditKeyOpens

-- Is this request authorised to EDIT? Reachable (enabled + local + served folder) AND
-- carrying the current session token in the x-edit-token header. The token is minted
-- only by a correct-password login, so this is the write gate.
function qsEditAuthed pConn, pRequest
   if not qsEditReachable(pConn) then
      return false
   end if
   if sEditSession is empty then
      return false
   end if
   -- As TEXT, a letter on each side, exactly as qsCwServe's capability gate:
   -- bare `is` compares two number-like texts as NUMBERS (suite engine note
   -- 2.11), so on a session whose hex token reads as digits-e-digits and
   -- overflows, an `x-edit-token: 1e999` header would have passed this WRITE
   -- gate. Found by the family checker's check 23 (2026-09-25), which the
   -- capability-gate sweep had missed; nocloud's twin took the same fix.
   return (("t" & pRequest["x-edit-token"]) is ("t" & sEditSession))
end qsEditAuthed

-- Enable the editor with a login password. Derives an Argon2id key from the password +
-- a fresh random salt, seals a known marker under it as the verifier, and stores salt +
-- verifier (never the password or the key). Any existing session is invalidated, so
-- changing the password forces a re-login. Requires SodiumXT; returns "" on success or
-- an error string. KDF params (opslimit "2", interactive memory) match the share-code
-- path - keep them identical across the demo.
function qsEditEnable pPassword
   local tSalt, tKey, tErr
   if not sCanEncrypt then
      return "The live editor needs SodiumXT (org.openxtalk.library.sodium) for its password. Install it, then try again."
   end if
   if pPassword is empty then
      return "Set an edit password first."
   end if
   try
      put sxRandomBytes(16) into tSalt
      put sxPwHash(textEncode(pPassword, "UTF-8"), tSalt, 32, "2", sxPwMemInteractive()) into tKey
      put sxSecretBox(textEncode(kEditVerify, "ASCII"), tKey) into sEditVerify
   catch tErr
      return ("Could not set up the editor: " & tErr)
   end try
   put tSalt into sEditSalt
   put "" into sEditSession            -- force a fresh login under the new password
   put "true" into sEditOn
   return ""
end qsEditEnable

-- The LAN editor URL, logged when the editor is on AND a folder is web-shared (a single
-- file or no clearweb folder means there is nothing to edit yet - say so instead).
command qsEditShowLink
   if sEditOn is not "true" then
      exit qsEditShowLink
   end if
   if qsEditServedRoot() is empty then
      qsLog "Editing is armed - it becomes reachable once you share a FOLDER via web link (not a single file)."
      exit qsEditShowLink
   end if
   if sCwLanIp is empty then
      qsLog ("Editor: open http://YOUR-LAN-IP:" & sCwPort & "/" & sCwToken & "/_edit on a device on this network.")
   else
      qsLog ("Editor: open http://" & sCwLanIp & ":" & sCwPort & "/" & sCwToken & "/_edit on this network.")
   end if
end qsEditShowLink

-- Disable the editor and forget everything about it: no session, no salt, no verifier.
command qsEditDisable
   put "false" into sEditOn
   put "" into sEditSalt
   put "" into sEditVerify
   put "" into sEditSession
end qsEditDisable

-- POST /_edit/login : the request body is the candidate password (raw UTF-8 bytes). On
-- a correct password we mint a NEW random session token (invalidating any prior one)
-- and return it as plain text for the browser to keep and send back in x-edit-token. A
-- wrong password -> 401, with no hint about which half was wrong.
command qsEditLoginRoute pConn, pRequest
   local tPass, tKey, tErr, tToken
   if not qsEditReachable(pConn) then
      qsHttpReply pConn, 404, "text/plain; charset=utf-8", "Not found."
      exit qsEditLoginRoute
   end if
   put textDecode(pRequest["__body"], "UTF-8") into tPass
   if tPass is empty then
      qsHttpReply pConn, 400, "text/plain; charset=utf-8", "Missing password."
      exit qsEditLoginRoute
   end if
   try
      put sxPwHash(textEncode(tPass, "UTF-8"), sEditSalt, 32, "2", sxPwMemInteractive()) into tKey
   catch tErr
      qsHttpReply pConn, 500, "text/plain; charset=utf-8", "Login failed."
      exit qsEditLoginRoute
   end try
   if not qsEditKeyOpens(tKey) then
      qsHttpReply pConn, 401, "text/plain; charset=utf-8", "Wrong password."
      exit qsEditLoginRoute
   end if
   put qsMakeToken(kEditTokenBytes) into tToken
   put tToken into sEditSession
   qsHttpReply pConn, 200, "text/plain; charset=utf-8", tToken
end qsEditLoginRoute

-- Uniform refusal for an authenticated editor API: 404 when the editor is not even
-- reachable for this caller (keep it invisible), 401 when it IS reachable but the
-- request has no valid session (the browser should re-login).
command qsEditDeny pConn
   if qsEditReachable(pConn) then
      qsHttpReply pConn, 401, "text/plain; charset=utf-8", "Not logged in."
   else
      qsHttpReply pConn, 404, "text/plain; charset=utf-8", "Not found."
   end if
end qsEditDeny

-- One URL-decoded query-string value, or empty. Splits on & (as lines) then = (as
-- items) using DIFFERENT delimiters so neither loop rescans the other's separator -
-- no mid-loop delimiter change (an xTalk footgun).
function qsQueryParam pQuery, pName
   local tLine, tSavedID, tSavedLD, tRet
   put "" into tRet
   put the lineDelimiter into tSavedLD
   put the itemDelimiter into tSavedID
   set the lineDelimiter to "&"
   set the itemDelimiter to "="
   repeat for each line tLine in pQuery
      if item 1 of tLine is pName then
         if the number of items of tLine >= 2 then
            put urlDecode(item 2 to -1 of tLine) into tRet
         end if
         exit repeat
      end if
   end repeat
   set the lineDelimiter to tSavedLD
   set the itemDelimiter to tSavedID
   return tRet
end qsQueryParam

-- GET /_edit : the editor page itself. Reachable (enabled + local + served folder)
-- callers get the self-contained HTML; everyone else gets a 404. The page carries the
-- login form, so it needs no session yet.
command qsEditPageRoute pConn, pRequest
   if not qsEditReachable(pConn) then
      qsHttpReply pConn, 404, "text/plain; charset=utf-8", "Not found."
      exit qsEditPageRoute
   end if
   qsHttpReply pConn, 200, "text/html; charset=utf-8", qsEditHtml()
end qsEditPageRoute

-- GET /_edit/api/list : newline-separated relative paths of every file under the
-- served folder (forward slashes). Auth required.
command qsEditListRoute pConn, pRequest
   if not qsEditAuthed(pConn, pRequest) then
      qsEditDeny pConn
      exit qsEditListRoute
   end if
   qsHttpReply pConn, 200, "text/plain; charset=utf-8", qsEditFileList(qsEditServedRoot())
end qsEditListRoute

-- GET /_edit/api/read?path=REL : the file's bytes as text/plain (UTF-8). Auth
-- required; the path is confined to the served root by qsEditSafePath, and a file
-- bigger than the editor cap is refused (a browser textarea is for text/code).
command qsEditReadRoute pConn, pRequest
   local tRel, tDisk, tData
   if not qsEditAuthed(pConn, pRequest) then
      qsEditDeny pConn
      exit qsEditReadRoute
   end if
   put qsQueryParam(pRequest["__query"], "path") into tRel
   put qsEditSafePath(qsEditServedRoot(), tRel) into tDisk
   if tDisk is empty then
      qsHttpReply pConn, 400, "text/plain; charset=utf-8", "Bad path."
      exit qsEditReadRoute
   end if
   if there is no file tDisk then
      qsHttpReply pConn, 404, "text/plain; charset=utf-8", "No such file."
      exit qsEditReadRoute
   end if
   put "" into tData
   open file tDisk for binary read
   if the result is not empty then
      qsHttpReply pConn, 500, "text/plain; charset=utf-8", "Could not open the file."
      exit qsEditReadRoute
   end if
   -- read in chunks and stop the moment we cross the cap (avoids reading a huge file
   -- twice just to size it; a browser textarea is for text/code, not big binaries)
   repeat
      read from file tDisk for 65536
      if it is empty then
         exit repeat
      end if
      put it after tData
      if the number of bytes in tData > kEditMaxFileBytes then
         close file tDisk
         qsHttpReply pConn, 413, "text/plain; charset=utf-8", "This file is too large to edit in the browser."
         exit qsEditReadRoute
      end if
   end repeat
   close file tDisk
   qsHttpReply pConn, 200, "text/plain; charset=utf-8", tData
end qsEditReadRoute

-- PUT /_edit/api/write?path=REL : replace (or create) the file with the request body.
-- Auth required; qsEditSafePath confines the target to the served root. The body is
-- already bounded by kFsMaxReq at the transport, and we re-check the editor cap.
command qsEditWriteRoute pConn, pRequest
   local tRel, tSegs, tDisk, tBody, tErr
   if not qsEditAuthed(pConn, pRequest) then
      qsEditDeny pConn
      exit qsEditWriteRoute
   end if
   put qsQueryParam(pRequest["__query"], "path") into tRel
   put qsEditSafePath(qsEditServedRoot(), tRel) into tDisk
   if tDisk is empty then
      qsHttpReply pConn, 400, "text/plain; charset=utf-8", "Bad path."
      exit qsEditWriteRoute
   end if
   -- refuse writing a hidden (dot-leading) file or folder (2026-09-27, nocloud's
   -- round-5 editor rule): the listing never shows one and the serve paths 404 it, so a
   -- save there is a file nobody can see, and this also refuses a trailing "." segment.
   -- Reading one (qsEditReadRoute) is unchanged: the editor is LAN-only and
   -- password-gated, and keeps its own rules (qsEditSafePath).
   -- The check reads the path with qsEditSafePath's separators: that handler turns
   -- every "\" into "/", so "\.env" or "sub\.hidden\x.txt" WRITES a dot path, and
   -- qsHasDotSegment splits on "/" alone - read raw, it saw one segment starting "\"
   -- and let both through (nocloud's copy too; found by the same day's review, pinned
   -- by the editor rows of tools/check-script-vectors.py; verified statically; needs
   -- an OXT pass).
   put tRel into tSegs
   replace "\" with "/" in tSegs
   if qsHasDotSegment(tSegs) then
      qsHttpReply pConn, 400, "text/plain; charset=utf-8", "Hidden (dot) paths cannot be written through the editor."
      exit qsEditWriteRoute
   end if
   if there is a folder tDisk then
      qsHttpReply pConn, 409, "text/plain; charset=utf-8", "That path is a folder."
      exit qsEditWriteRoute
   end if
   put pRequest["__body"] into tBody
   if the number of bytes in tBody > kEditMaxFileBytes then
      qsHttpReply pConn, 413, "text/plain; charset=utf-8", "That file is too large to save through the editor."
      exit qsEditWriteRoute
   end if
   -- REPLACE the file wholesale, without leaning on what `open file ... for binary
   -- write` does to a longer existing file. Until 2026-09-24 this comment said it does
   -- NOT truncate here (overwriting from offset 0 and keeping any longer tail); the
   -- LiveCode reference and engine source say it DOES, and no run has settled it on OXT
   -- (engine note 6.14). Delete first - the same guard qsEncryptFile uses - which is
   -- right under both readings, so the saved bytes are exactly the new content.
   if there is a file tDisk then
      delete file tDisk
   end if
   open file tDisk for binary write
   if the result is not empty then
      qsHttpReply pConn, 500, "text/plain; charset=utf-8", "Could not open the file for writing."
      exit qsEditWriteRoute
   end if
   write tBody to file tDisk
   put the result into tErr
   close file tDisk
   if tErr is not empty then
      qsHttpReply pConn, 500, "text/plain; charset=utf-8", ("Write failed: " & tErr)
      exit qsEditWriteRoute
   end if
   qsHttpReply pConn, 200, "text/plain; charset=utf-8", "Saved."
end qsEditWriteRoute

-- Every file under pRoot, as newline-separated forward-slash relative paths. Recursion
-- is depth-bounded (kEditMaxDepth) so a directory symlink loop cannot run away.
function qsEditFileList pRoot
   return qsEditListDir(pRoot, "", 0)
end qsEditFileList

function qsEditListDir pRoot, pRel, pDepth
   local tSaved, tFiles, tFolders, tName, tOut, tChildRel, tDiskDir
   put "" into tOut
   if pRel is empty then
      put pRoot into tDiskDir
   else
      put pRoot & "/" & pRel into tDiskDir
   end if
   put the defaultFolder into tSaved
   set the defaultFolder to tDiskDir
   put the files into tFiles
   put the folders into tFolders
   set the defaultFolder to tSaved
   repeat for each line tName in tFiles
      if tName is empty then
         next repeat
      end if
      if pRel is empty then
         put tName & return after tOut
      else
         put pRel & "/" & tName & return after tOut
      end if
   end repeat
   if pDepth >= kEditMaxDepth then
      return tOut
   end if
   repeat for each line tName in tFolders
      if tName is "." or tName is ".." or tName is empty then
         next repeat
      end if
      if pRel is empty then
         put tName into tChildRel
      else
         put pRel & "/" & tName into tChildRel
      end if
      put qsEditListDir(pRoot, tChildRel, pDepth + 1) after tOut
   end repeat
   return tOut
end qsEditListDir

-- The self-contained editor page: no external assets (CSP/offline safe), all HTML
-- attributes single-quoted and all JS single-quoted so the string never needs a double
-- quote. The JS derives its API base from location.pathname (which ends in /_edit,
-- token prefix and all), logs in for a session token, lists files, and reads/saves via
-- plain-text endpoints so there is no JSON to parse.
function qsEditHtml
   return ("<!doctype html><html><head><meta charset='utf-8'>" & \
      "<meta name='viewport' content='width=device-width,initial-scale=1'>" & \
      "<title>TorrentXT Live Editor</title><style>" & \
      "*{box-sizing:border-box}body{margin:0;font-family:system-ui,-apple-system,sans-serif;color:#1c2430;background:#fff;height:100vh;display:flex;flex-direction:column}" & \
      "#bar{padding:.6em .9em;border-bottom:1px solid #e5e8ee;display:flex;gap:.8em;align-items:baseline;flex:0 0 auto}" & \
      "#bar b{font-size:1.05em}#msg{font-size:.85em}.muted{color:#8a909a}" & \
      "#login{max-width:24em;margin:3em auto;padding:0 1em}#login input{width:100%;padding:.5em;font-size:1em;margin:.4em 0}" & \
      "#app{flex:1 1 auto;display:flex;min-height:0}" & \
      "#files{flex:0 0 15em;overflow:auto;border-right:1px solid #e5e8ee;padding:.4em}" & \
      "#files .f{padding:.3em .4em;font-size:.86em;cursor:pointer;border-radius:4px;word-break:break-all}" & \
      "#files .f:hover{background:#eef2f8}#files .f.on{background:#2c5aa0;color:#fff}" & \
      "#pane{flex:1 1 auto;display:flex;flex-direction:column;min-width:0}" & \
      "#tools{padding:.4em;display:flex;gap:.4em;border-bottom:1px solid #e5e8ee}" & \
      "#tools input{flex:1 1 auto;padding:.4em;font-family:ui-monospace,monospace}" & \
      "button{padding:.4em .8em;cursor:pointer;border:1px solid #b9c1cd;background:#f6f8fb;border-radius:5px}button:hover{background:#eef2f8}" & \
      "#ed{flex:1 1 auto;width:100%;border:0;padding:.7em;font-family:ui-monospace,SFMono-Regular,Consolas,monospace;font-size:.9em;resize:none;outline:none;line-height:1.45}" & \
      "@media(prefers-color-scheme:dark){body{background:#12151a;color:#dfe4ea}#bar,#files,#tools{border-color:#2a2f38}" & \
      "#files .f:hover{background:#20242c}#tools input,#ed{background:#12151a;color:#dfe4ea}" & \
      "button{background:#20242c;color:#dfe4ea;border-color:#39404b}button:hover{background:#2a2f38}}" & \
      "</style></head><body>" & \
      "<div id='bar'><b>TorrentXT Live Editor</b><span id='msg' class='muted'>LAN-only. Changes are written to the shared folder.</span></div>" & \
      "<div id='login'><p>This folder is shared live. Enter the edit password to make changes.</p>" & \
      "<input id='pw' type='password' placeholder='edit password' autofocus>" & \
      "<button id='unlock'>Unlock</button></div>" & \
      "<div id='app' style='display:none'><div id='files'></div>" & \
      "<div id='pane'><div id='tools'>" & \
      "<input id='path' placeholder='path/to/file.html' spellcheck='false'>" & \
      "<button id='save'>Save</button><button id='new'>New</button><button id='reload'>Refresh</button></div>" & \
      "<textarea id='ed' spellcheck='false' placeholder='Select a file on the left, or type a path and Save to create one.'></textarea>" & \
      "</div></div>" & \
      "<script>(function(){" & \
      "var base=location.pathname.slice(0,location.pathname.lastIndexOf('/_edit'))+'/_edit';" & \
      "var token='';var cur='';" & \
      "var msg=document.getElementById('msg');" & \
      "function say(t){msg.textContent=t;}" & \
      "function api(p,o){o=o||{};o.headers=o.headers||{};if(token)o.headers['x-edit-token']=token;return fetch(base+p,o);}" & \
      "function unlock(){var pw=document.getElementById('pw').value;" & \
      "fetch(base+'/login',{method:'POST',body:pw}).then(function(r){if(!r.ok){say('Login failed. Check the password.');return null;}return r.text();})" & \
      ".then(function(t){if(!t)return;token=t;document.getElementById('login').style.display='none';document.getElementById('app').style.display='flex';list();})" & \
      ".catch(function(){say('Network error.');});}" & \
      "function list(){api('/api/list').then(function(r){return r.text();}).then(function(t){" & \
      "var box=document.getElementById('files');box.innerHTML='';var n=0;" & \
      "t.split('\n').forEach(function(name){name=name.trim();if(!name)return;n++;" & \
      "var d=document.createElement('div');d.className='f';d.textContent=name;" & \
      "d.onclick=function(){open1(name);};box.appendChild(d);});" & \
      "say(n+' file(s). Click one to edit.');}).catch(function(){say('Could not list files.');});}" & \
      "function mark(name){var fs=document.getElementById('files').children;for(var i=0;i<fs.length;i++){fs[i].className=(fs[i].textContent===name)?'f on':'f';}}" & \
      "function open1(name){api('/api/read?path='+encodeURIComponent(name)).then(function(r){if(!r.ok){say('Could not open '+name);return null;}return r.text();})" & \
      ".then(function(t){if(t===null)return;cur=name;document.getElementById('path').value=name;document.getElementById('ed').value=t;mark(name);say('Editing '+name);});}" & \
      "function save(){var p=document.getElementById('path').value.trim();if(!p){say('Enter a file path first.');return;}" & \
      "api('/api/write?path='+encodeURIComponent(p),{method:'PUT',body:document.getElementById('ed').value}).then(function(r){" & \
      "return r.text().then(function(t){if(r.ok){say('Saved '+p);if(p!==cur){cur=p;list();}}else{say('Save failed: '+t);}});}).catch(function(){say('Network error.');});}" & \
      "function newFile(){cur='';document.getElementById('path').value='';document.getElementById('ed').value='';mark('');document.getElementById('path').focus();say('New file - type a path, then Save.');}" & \
      "document.getElementById('unlock').onclick=unlock;" & \
      "document.getElementById('pw').addEventListener('keydown',function(e){if(e.key==='Enter')unlock();});" & \
      "document.getElementById('save').onclick=save;" & \
      "document.getElementById('new').onclick=newFile;" & \
      "document.getElementById('reload').onclick=list;" & \
      "})();</script></body></html>")
end qsEditHtml

-- ---- the static pipeline's two refusals (ported 2026-09-27 from nocloud) ----------
-- This demo and nocloud share QuickShare's server code but, until 2026-09-27, not
-- these two guards (torrentxt/CLAUDE.md, "The Quick Share lineage"): the folder server
-- answered /.git/config and /.env over Tor and the web link, and its listing showed
-- dot-folders, against the shared folder's privacy promise; and a mixed-case /_Edit that
-- named no route fell to the static pipeline, which looked for a real "_Edit" folder in
-- the share and, failing that, answered the SPA fallback's index.html at 200 for a path
-- this server reserves. Both handlers are nocloud's, byte for byte in their code.

-- Round-5 hardening (nocloud's): does any "/"-separated SEGMENT of a decoded path
-- start with a dot? The static pipelines (listing + serving, BOTH transports) treat
-- such paths as nonexistent - sharing a website folder must never leak .git, .env,
-- editor droppings and friends over an anonymous link (the classic static-host
-- mistake). 404, never 403: hidden means "does not exist". The LAN-gated,
-- password-gated editor keeps its own rules (qsEditSafePath): it may list and read a
-- dotfile, and refuses only to WRITE one (qsEditWriteRoute). Pure; mirrored by
-- has_dot_segment() in tests/fileserver_golden.py, and driven against it by
-- tools/check-script-vectors.py.
function qsHasDotSegment pPath
   local tSeg, tSavedID
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   repeat for each item tSeg in pPath
      if tSeg is not empty and char 1 of tSeg is "." then
         set the itemDelimiter to tSavedID
         return true
      end if
   end repeat
   set the itemDelimiter to tSavedID
   return false
end qsHasDotSegment

-- Is pPath inside a RESERVED server namespace? /_qs (the observability endpoint) and
-- /_edit (the LAN editor) belong to the ROUTE layer alone: the static pipeline must never
-- resolve one off disk or through the SPA fallback, so qsFsServePath and qsCwServe answer
-- a request there that named no route (a method the table does not declare, a typo, a
-- path in another case) with a 404, never a real "_qs" folder in somebody's share nor
-- index.html. Prefix-exact on purpose: "/_qsx" and "/_editor" are ordinary paths.
-- CASE-FOLDED on purpose: "/_QS/info" and "/_Edit" are reserved too. The route table is
-- case-exact (qsRouteKey), so this guard is STRICTER than the table: it refuses a
-- mixed-case prefix no route answers, which is the safe side, and toLower makes the fold
-- the same on the engine (whose `is` and `begins with` fold anyway) as in the golden and
-- the execution gate's interpreter (which compare exactly). This demo has no user routes,
-- so nocloud's other two callers (qsUserPathValid, qsRouteMatch) have no twin here.
-- Pure; golden: reserved_path().
function qsHttpReservedPath pPath
   local tLow
   put toLower(pPath) into tLow
   if tLow is "/_qs" or tLow begins with "/_qs/" then
      return true
   end if
   if tLow is "/_edit" or tLow begins with "/_edit/" then
      return true
   end if
   return false
end qsHttpReservedPath

-- Route: a folder (listing or its index.html, with a trailing-slash redirect), a
-- file (streamed, Range-aware), else 404. Only GET/HEAD; ".." refused. The static
-- half answers a 404 for a reserved namespace (qsHttpReservedPath) above the 503,
-- and a 404 for any dot-leading segment (qsHasDotSegment) below it, in nocloud's
-- order (its qsHttpServeStatic); qsCwServe's folder branch makes the same two refusals.
command qsFsServePath pStream, pHeaders
   local tRaw, tPath, tDisk, tIndex, tMethod, tRoot, tSpa, tRouteKey
   put pHeaders["__method"] into tMethod
   put tMethod into sFsMethod[pStream]       -- a HEAD reply must carry no body (qsFsSendText)
   put pHeaders["__path"] into tRaw          -- still %xx-encoded; used for the redirect Location
   put urlDecode(tRaw) into tPath            -- real chars for disk mapping
   if tPath is empty then
      put "/" into tPath
   end if
   -- traversal guard AFTER decoding, before any disk touch AND before route dispatch
   replace "\" with "/" in tPath
   if tPath contains ".." then
      qsFsSendText pStream, "403 Forbidden", "text/plain; charset=utf-8", "Forbidden."
      exit qsFsServePath
   end if
   -- ANCHORED at the share root (2026-09-27): the disk path below is tRoot & tPath, and
   -- tRoot carries no trailing slash, so a request line whose target does not start
   -- with "/" (Tor Browser never sends one; a raw client can: `GET -old/x HTTP/1.1`)
   -- named a SIBLING folder whose name begins with the share's - "/home/u/Site" &
   -- "-old/x" - and served its files and its listing, no ".." needed. Every path is
   -- read from the share's root, as tests/fileserver_golden.py's serve_static always
   -- modelled it. Found by the review of the dotfile port, pinned by
   -- tools/check-script-vectors.py's serve rows over a real sibling folder; verified
   -- statically; needs an OXT + live-Tor pass.
   if char 1 of tPath is not "/" then
      put "/" before tPath
   end if
   -- a registered dynamic route answers FIRST (any method, so a POST works); only
   -- then does the static GET/HEAD pipeline apply. Hand the handler the decoded path.
   -- A HEAD finds the GET route unless a HEAD one is declared (qsRouteLookupKey), which
   -- answers the key that dispatches, or empty; the path matches case-exactly.
   put qsRouteLookupKey(tMethod, tPath, sHttpRoutes) into tRouteKey
   if tRouteKey is not empty then
      put tPath into pHeaders["__path"]
      qsHttpDispatch ("ox:" & pStream), sHttpRoutes[tRouteKey], pHeaders
      exit qsFsServePath
   end if
   if tMethod is not "GET" and tMethod is not "HEAD" then
      qsFsSendText pStream, "405 Method Not Allowed", "text/plain; charset=utf-8", "Only GET and HEAD are supported."
      exit qsFsServePath
   end if
   -- the reserved namespaces are the route layer's alone (qsHttpReservedPath has
   -- why); above the 503, so the answer does not change with whether a folder is shared
   if qsHttpReservedPath(tPath) then
      qsFsSendText pStream, "404 Not Found", "text/html; charset=utf-8", qsFsNotFound(tPath)
      exit qsFsServePath
   end if
   put sActiveShare["root"] into tRoot
   if tRoot is empty then
      qsFsSendText pStream, "503 Service Unavailable", "text/plain; charset=utf-8", "No folder is being shared."
      exit qsFsServePath
   end if
   -- dotfiles do not exist to a visitor (qsHasDotSegment has why): 404, never 403
   if qsHasDotSegment(tPath) then
      qsFsSendText pStream, "404 Not Found", "text/html; charset=utf-8", qsFsNotFound(tPath)
      exit qsFsServePath
   end if
   put tRoot & tPath into tDisk
   if there is a folder tDisk then
      if the last char of tPath is not "/" then
         qsFsSendRedirect pStream, (tRaw & "/")
         exit qsFsServePath
      end if
      put tDisk & "index.html" into tIndex    -- tDisk ends with "/" here
      if there is a file tIndex then
         qsFsServeFile pStream, tIndex, "index.html", pHeaders
      else
         qsFsSendText pStream, "200 OK", "text/html; charset=utf-8", qsFsListing(tDisk, tPath)
      end if
      exit qsFsServePath
   end if
   if there is a file tDisk then
      qsFsServeFile pStream, tDisk, tPath, pHeaders
      exit qsFsServePath
   end if
   -- unresolved: a SPA route falls back to index.html; otherwise a real 404
   put qsSiteSpaTarget(tRoot, tPath) into tSpa
   if tSpa is not empty then
      qsFsServeFile pStream, tSpa, "index.html", pHeaders
   else
      qsFsSendText pStream, "404 Not Found", "text/html; charset=utf-8", qsFsNotFound(tPath)
   end if
end qsFsServePath

-- Serve a file: size it, honour a Range, write the HTTP head, then arm the pump. The
-- file is NEVER read whole into memory.
command qsFsServeFile pStream, pDisk, pForMime, pHeaders
   local tSize, tRange, tStart, tEnd, tLen, tStatus, tHead, tCrlf, tType, tSavedID
   put qsFileSize(pDisk) into tSize
   if tSize is empty then
      qsFsSendText pStream, "404 Not Found", "text/plain; charset=utf-8", "Not found."
      exit qsFsServeFile
   end if
   put (numToChar(13) & numToChar(10)) into tCrlf
   put qsFsMime(pForMime) into tType
   put qsFsParseRange(pHeaders["range"], tSize) into tRange
   if tRange is "unsatisfiable" then
      put ("HTTP/1.1 416 Range Not Satisfiable" & tCrlf & "Content-Range: bytes */" & tSize & tCrlf & \
         "Content-Length: 0" & tCrlf & "Connection: close" & tCrlf & tCrlf) into tHead
      oxWrite pStream, textEncode(tHead, "UTF-8")
      oxCloseStream pStream
      qsFsCleanup pStream
      exit qsFsServeFile
   end if
   if tRange is empty then
      put 0 into tStart
      put (tSize - 1) into tEnd
      put "200 OK" into tStatus
   else
      put the itemDelimiter into tSavedID
      set the itemDelimiter to ","
      put item 1 of tRange into tStart
      put item 2 of tRange into tEnd
      set the itemDelimiter to tSavedID
      put "206 Partial Content" into tStatus
   end if
   put (tEnd - tStart + 1) into tLen
   put ("HTTP/1.1 " & tStatus & tCrlf & "Content-Type: " & tType & tCrlf & \
      "Accept-Ranges: bytes" & tCrlf & "Content-Length: " & tLen & tCrlf) into tHead
   if tStatus begins with "206" then
      put ("Content-Range: bytes " & tStart & "-" & tEnd & "/" & tSize & tCrlf) after tHead
   end if
   put ("Connection: close" & tCrlf & tCrlf) after tHead
   oxWrite pStream, textEncode(tHead, "UTF-8")
   if the result is not empty then
      qsFsAbort pStream
      exit qsFsServeFile
   end if
   put qsFsLeaf(pForMime) into sFsTxName[pStream]
   qsLog "Serving " & quote & sFsTxName[pStream] & quote & " (" & qsBytes(tLen) & ") over Tor - " & tStatus
   if pHeaders["__method"] is "HEAD" then
      oxCloseStream pStream
      qsFsCleanup pStream
      exit qsFsServeFile
   end if
   put pDisk into sFsTxPath[pStream]
   put tStart into sFsTxPos[pStream]
   put tLen into sFsTxRemaining[pStream]
   put the milliseconds into sFsTxDeadline[pStream]
   send ("qsFsPump " & pStream) to me in kOnionPumpTick milliseconds
end qsFsServeFile

-- One slice per tick. The file is opened/seeked/read/closed within this single tick
-- (no yield between), so concurrent downloads of the same file never share a cursor.
-- No writability gate (the false-stall lesson): pace on the timer + oxWrite's error.
command qsFsPump pStream
   local tWant, tSlice, tErr
   if sFsTxPath[pStream] is empty then
      exit qsFsPump
   end if
   put kOnionChunk into tWant
   if sFsTxRemaining[pStream] < tWant then
      put sFsTxRemaining[pStream] into tWant
   end if
   if tWant <= 0 then
      qsFsFinish pStream
      exit qsFsPump
   end if
   open file sFsTxPath[pStream] for binary read
   if the result is not empty then
      qsFsAbort pStream
      exit qsFsPump
   end if
   -- VERIFY (on-engine): `seek to N in file` sets the read cursor N bytes from the
   -- START (0-based), so the next read returns bytes [N..].
   seek to sFsTxPos[pStream] in file sFsTxPath[pStream]
   read from file sFsTxPath[pStream] for tWant
   put it into tSlice
   try
      close file sFsTxPath[pStream]
   catch tErr
   end try
   if tSlice is empty then
      qsFsFinish pStream
      exit qsFsPump
   end if
   oxWrite pStream, tSlice
   if the result is not empty then
      qsFsAbort pStream
      exit qsFsPump
   end if
   add (the number of bytes in tSlice) to sFsTxPos[pStream]
   subtract (the number of bytes in tSlice) from sFsTxRemaining[pStream]
   put the milliseconds into sFsTxDeadline[pStream]
   send ("qsFsPump " & pStream) to me in kOnionPumpTick milliseconds
end qsFsPump

command qsFsFinish pStream
   qsLog "Served " & quote & sFsTxName[pStream] & quote & " over Tor."
   oxCloseStream pStream
   qsFsCleanup pStream
end qsFsFinish

command qsFsSendText pStream, pStatus, pType, pBody
   local tData, tHead, tCrlf, tBody
   put (numToChar(13) & numToChar(10)) into tCrlf
   put textEncode(pBody, "UTF-8") into tData
   put ("HTTP/1.1 " & pStatus & tCrlf & "Content-Type: " & pType & tCrlf & \
      "Content-Length: " & (the number of bytes in tData) & tCrlf & "Connection: close" & tCrlf & tCrlf) into tHead
   -- a HEAD reply reports the Content-Length a GET would get but sends NO body
   -- (nocloud's 2026-08-17 fix, ported 2026-09-24). A Tor reply always closes its
   -- stream, so a body here desyncs nothing - it is a spec violation plus a body
   -- pushed down an onion circuit to a client that discards it unread, on the
   -- slowest transport this demo has. It reached every non-file Tor reply of the
   -- folder server: listings, 404s, 403s and /_qs/info. (qsFsServeFile already
   -- handled HEAD for files.) Verified statically; needs an OXT + live-Tor pass.
   if sFsMethod[pStream] is "HEAD" then
      put "" into tBody
   else
      put tData into tBody
   end if
   oxWrite pStream, (textEncode(tHead, "UTF-8") & tBody)
   oxCloseStream pStream
   qsFsCleanup pStream
end qsFsSendText

command qsFsSendRedirect pStream, pLocation
   local tHead, tCrlf
   put (numToChar(13) & numToChar(10)) into tCrlf
   put ("HTTP/1.1 301 Moved Permanently" & tCrlf & "Location: " & pLocation & tCrlf & \
      "Content-Length: 0" & tCrlf & "Connection: close" & tCrlf & tCrlf) into tHead
   oxWrite pStream, textEncode(tHead, "UTF-8")
   oxCloseStream pStream
   qsFsCleanup pStream
end qsFsSendRedirect

command qsFsCleanup pStream
   delete variable sFsReq[pStream]
   delete variable sFsServed[pStream]
   delete variable sFsTxPath[pStream]
   delete variable sFsTxPos[pStream]
   delete variable sFsTxRemaining[pStream]
   delete variable sFsTxName[pStream]
   delete variable sFsTxDeadline[pStream]
   delete variable sFsMethod[pStream]
end qsFsCleanup

command qsFsAbort pStream
   oxCloseStream pStream
   qsFsCleanup pStream
end qsFsAbort

-- Idle watchdog per connection. No-ops once the connection is done/cleaned.
command qsFsWatchdog pStream
   if sFsReq[pStream] is empty and sFsTxPath[pStream] is empty then
      exit qsFsWatchdog
   end if
   if (the milliseconds - sFsTxDeadline[pStream]) > kOnionSendTimeout then
      qsFsAbort pStream
      exit qsFsWatchdog
   end if
   send ("qsFsWatchdog " & pStream) to me in kOnionSendTimeout milliseconds
end qsFsWatchdog

-- Build the directory-listing page. Uses `the files` / `the folders` (the one-word
-- `the detailedFiles` is a misspelling of `the detailed files`: engine note 1.8). Names are
-- HTML-escaped and path-encoded; links are relative so a subfolder browses in.
-- Per-file sizes are omitted (`the detailed files` could give them cheaply; this
-- lister reads names only); the size is in each file's Content-Length.
-- The browsable directory page (used by BOTH transports). A card with a header
-- (folder icon + path + item-count pill), one rounded row per entry with a
-- type-coloured icon, and a brand footer. Per-file sizes are omitted on purpose (OXT
-- has no cheap size call - sizing every file would read each one just to draw a page);
-- each file's size is in its Content-Length. Rows are built first so the header can
-- show the final count. A dot-leading name (a file or a folder) is never listed: the
-- serve paths 404 it (qsHasDotSegment), and a row a visitor cannot open would still
-- name what the share holds (2026-09-27, nocloud's round-5 rule).
function qsFsListing pDiskFolder, pUrlPath
   local tSaved, tFiles, tFolders, tName, tRows, tOut, tCount, tHeading
   put the defaultFolder into tSaved
   set the defaultFolder to pDiskFolder
   put the files into tFiles
   put the folders into tFolders
   set the defaultFolder to tSaved
   put "" into tRows
   put 0 into tCount
   if pUrlPath is not "/" then
      put "<li class='up'><a href='../'><svg class='ic'><use href='#i-up'/></svg><span class='nm'>Up a level</span></a></li>" after tRows
   end if
   repeat for each line tName in tFolders
      if tName is "." or tName is ".." or tName is empty then
         next repeat
      end if
      if char 1 of tName is "." then
         next repeat      -- hidden entries stay hidden (matches the 404 guard)
      end if
      put "<li class='dir t-dir'><a href='" & qsFsPathEncode(tName) & "/'>" & \
         "<svg class='ic'><use href='#i-dir'/></svg><span class='nm'>" & qsFsHtmlEscape(tName) & "</span></a></li>" after tRows
      add 1 to tCount
   end repeat
   repeat for each line tName in tFiles
      if tName is empty then
         next repeat
      end if
      if char 1 of tName is "." then
         next repeat      -- hidden entries stay hidden (matches the 404 guard)
      end if
      put "<li class='file t-" & qsFsIcon(tName, false) & "'><a href='" & qsFsPathEncode(tName) & "'>" & \
         "<svg class='ic'><use href='#i-" & qsFsIcon(tName, false) & "'/></svg><span class='nm'>" & qsFsHtmlEscape(tName) & "</span></a></li>" after tRows
      add 1 to tCount
   end repeat
   if pUrlPath is "/" then
      put "Home" into tHeading
   else
      put qsFsHtmlEscape(pUrlPath) into tHeading
   end if
   put qsFsPageTop("Index of " & qsFsHtmlEscape(pUrlPath)) into tOut
   put qsFsIconSprite() after tOut
   put "<main class='card'><header class='hd'><svg class='fi'><use href='#i-dir'/></svg>" & \
      "<h1>" & tHeading & "</h1><span class='cnt'>" & tCount & " item(s)</span></header>" after tOut
   put "<ul class='fl'>" & tRows & "</ul>" after tOut
   put "<footer class='ft'><svg class='ic'><use href='#i-dl'/></svg>" & \
      "<span>Shared with <b>TorrentXT</b> - downloads resume if interrupted.</span></footer></main>" after tOut
   put qsFsPageBottom() after tOut
   return tOut
end qsFsListing

-- Classify a file (or folder) into an icon/colour type token used by the listing:
-- one of dir/img/vid/aud/code/doc/zip/pdf/file. Mirrors qsFsMime's extension families;
-- the extension is the last dot-item, lowercased. Item delimiter is saved + restored
-- around the whole lookup (it is set to '.' then ',' internally), with a SINGLE exit so
-- it can never leak. Pinned by fs_icon() in tests/fileserver_golden.py.
function qsFsIcon pName, pIsDir
   local tExtn, tSavedID, tType
   if pIsDir then
      return "dir"
   end if
   put "file" into tType
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "."
   put toLower(the last item of pName) into tExtn
   set the itemDelimiter to ","
   if tExtn is among the items of "png,jpg,jpeg,gif,webp,svg,ico,avif,bmp,heic" then
      put "img" into tType
   else if tExtn is among the items of "mp4,m4v,webm,mov,mkv,avi" then
      put "vid" into tType
   else if tExtn is among the items of "mp3,ogg,oga,wav,flac,m4a,aac" then
      put "aud" into tType
   else if tExtn is among the items of "html,htm,css,js,mjs,json,xml,yml,yaml,wasm,map,ts,tsx,jsx,py,rb,go,rs,c,h,cpp,sh" then
      put "code" into tType
   else if tExtn is among the items of "txt,md,log,csv,doc,docx,rtf,odt" then
      put "doc" into tType
   else if tExtn is among the items of "zip,tar,gz,tgz,rar,7z,bz2,xz" then
      put "zip" into tType
   else if tExtn is "pdf" then
      put "pdf" into tType
   end if
   set the itemDelimiter to tSavedID
   return tType
end qsFsIcon

-- The icon set as a hidden inline SVG sprite (defined once per page; each row references
-- a symbol with <use>). Feather-style line icons; they inherit stroke + colour from the
-- .ic / .t-* CSS, so the same geometry recolours per type and adapts to dark mode.
function qsFsIconSprite
   return ("<svg xmlns='http://www.w3.org/2000/svg' width='0' height='0' style='position:absolute' aria-hidden='true'>" & \
      "<symbol id='i-dir' viewBox='0 0 24 24'><path d='M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z'/></symbol>" & \
      "<symbol id='i-file' viewBox='0 0 24 24'><path d='M13 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V9z'/><polyline points='13 2 13 9 20 9'/></symbol>" & \
      "<symbol id='i-img' viewBox='0 0 24 24'><rect x='3' y='3' width='18' height='18' rx='2'/><circle cx='8.5' cy='8.5' r='1.5'/><path d='M21 15l-5-5L5 21'/></symbol>" & \
      "<symbol id='i-vid' viewBox='0 0 24 24'><polygon points='23 7 16 12 23 17 23 7'/><rect x='1' y='5' width='15' height='14' rx='2'/></symbol>" & \
      "<symbol id='i-aud' viewBox='0 0 24 24'><path d='M9 18V5l12-2v13'/><circle cx='6' cy='18' r='3'/><circle cx='18' cy='16' r='3'/></symbol>" & \
      "<symbol id='i-code' viewBox='0 0 24 24'><polyline points='16 18 22 12 16 6'/><polyline points='8 6 2 12 8 18'/></symbol>" & \
      "<symbol id='i-doc' viewBox='0 0 24 24'><path d='M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z'/><polyline points='14 2 14 8 20 8'/><line x1='16' y1='13' x2='8' y2='13'/><line x1='16' y1='17' x2='8' y2='17'/></symbol>" & \
      "<symbol id='i-pdf' viewBox='0 0 24 24'><path d='M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8z'/><polyline points='14 2 14 8 20 8'/><line x1='16' y1='13' x2='8' y2='13'/><line x1='16' y1='17' x2='8' y2='17'/></symbol>" & \
      "<symbol id='i-zip' viewBox='0 0 24 24'><path d='M21 8v13H3V8'/><rect x='1' y='3' width='22' height='5'/><line x1='10' y1='12' x2='14' y2='12'/></symbol>" & \
      "<symbol id='i-up' viewBox='0 0 24 24'><polyline points='9 14 4 9 9 4'/><path d='M20 20v-7a4 4 0 0 0-4-4H4'/></symbol>" & \
      "<symbol id='i-dl' viewBox='0 0 24 24'><path d='M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4'/><polyline points='7 10 12 15 17 10'/><line x1='12' y1='15' x2='12' y2='3'/></symbol>" & \
      "<symbol id='i-warn' viewBox='0 0 24 24'><circle cx='12' cy='12' r='10'/><line x1='12' y1='8' x2='12' y2='12'/><line x1='12' y1='16' x2='12.01' y2='16'/></symbol>" & \
      "</svg>")
end qsFsIconSprite

function qsFsNotFound pPath
   return (qsFsPageTop("Not found") & qsFsIconSprite() & \
      "<main class='card'><header class='hd'><svg class='fi' style='color:#dc2626'><use href='#i-warn'/></svg>" & \
      "<h1>Not found</h1></header><div class='msg'>There is nothing at " & qsFsHtmlEscape(pPath) & \
      " in this share.<br><br><a href='/'>Back to the top</a></div></main>" & qsFsPageBottom())
end qsFsNotFound

-- Single-page-app fallback (auto, no configuration). When a request does not resolve
-- to a real file or folder, and the served folder is a WEBSITE (has index.html at its
-- root), and the requested path looks like a client-side ROUTE (its last segment has
-- no ".", so it is not a missing asset such as app.js or logo.png), serve the root
-- index.html so the app's own router handles the route - the standard behaviour of a
-- static host for a SPA. Returns the index.html disk path, or empty for "send a real
-- 404". Safe: pRelPath already passed the ".." guard, and we serve a FIXED file (root
-- index.html), never a path-derived one, so there is no traversal here. A folder with
-- no root index.html is a plain file share and never falls back (returns empty). A
-- missing ASSET (a path whose leaf has an extension) always gets a real 404.
function qsSiteSpaTarget pRoot, pRelPath
   local tIndex, tLeaf, tSavedID, tRel
   put pRoot & "/index.html" into tIndex
   if there is no file tIndex then
      return ""
   end if
   put pRelPath into tRel
   replace "\" with "/" in tRel
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   put the last item of tRel into tLeaf
   set the itemDelimiter to tSavedID
   if tLeaf contains "." then
      return ""
   end if
   return tIndex
end qsSiteSpaTarget

-- THE editor security linchpin. Resolve a browser-supplied relative path to an
-- absolute disk path *confined to the served root*, or return empty to refuse. It
-- rejects anything that could climb out or reach an absolute location before it
-- ever touches the disk: any ".." (dot-dot in any segment), any ":" (a Windows
-- drive or a scheme like http:), and any control byte (NUL / CR / LF / tab, which
-- could smuggle a second path or fool the OS). Then it rebuilds the path from clean
-- segments only - "" and "." are dropped, a bare ".." aborts - so the result is
-- always pRoot followed by ordinary names. Mirrored byte-for-byte by edit_safe_path
-- in tests/fileserver_golden.py, which pins ~20 adversarial vectors; change both
-- together or the confinement guarantee drifts. NOTE this is LEXICAL confinement: the
-- returned string is guaranteed under pRoot, but if the sharer placed a SYMLINK inside
-- the shared folder pointing elsewhere, the OS follows it on open. The editor never
-- CREATES links (a save always writes a regular file), so this is only reachable via a
-- link the sharer put there themselves - on a LAN-only, password-gated surface. Don't
-- share a folder containing links you would not want followed.
function qsEditSafePath pRoot, pRelPath
   local tRel, tSeg, tOut, tSavedID, tCh, tBad
   put pRelPath into tRel
   replace "\" with "/" in tRel
   if tRel contains ".." then
      return ""
   end if
   if tRel contains ":" then
      return ""
   end if
   put false into tBad
   repeat for each char tCh in tRel
      if charToNum(tCh) < 32 then
         put true into tBad
      end if
   end repeat
   if tBad then
      return ""
   end if
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   put "" into tOut
   repeat for each item tSeg in tRel
      if tSeg is empty or tSeg is "." then
         next repeat
      end if
      if tSeg is ".." then
         set the itemDelimiter to tSavedID
         return ""
      end if
      put "/" & tSeg after tOut
   end repeat
   set the itemDelimiter to tSavedID
   if tOut is empty then
      return ""
   end if
   return pRoot & tOut
end qsEditSafePath

-- Shared page chrome. Single-quoted HTML attributes so the string literals never
-- contain a double quote. Light + dark, mobile-friendly, no external assets.
-- Shared page chrome (folder listing, 404, web-download-off). Single-quoted HTML
-- attributes so the string literal never needs a double quote. A centred card with a
-- gradient header, rounded rows, type-coloured icons, and a brand footer; light + dark,
-- mobile-friendly, fully self-contained (no external asset - required over Tor and CSP).
function qsFsPageTop pTitle
   return ("<!doctype html><html><head><meta charset='utf-8'>" & \
      "<meta name='viewport' content='width=device-width,initial-scale=1'>" & \
      "<title>" & pTitle & "</title><style>" & \
      "*{box-sizing:border-box}" & \
      "body{font-family:system-ui,-apple-system,sans-serif;margin:0;padding:2.2em 1em;color:#1c2430;background:#f4f6fa;-webkit-font-smoothing:antialiased}" & \
      ".card{max-width:52em;margin:0 auto;background:#fff;border:1px solid #e6e9f0;border-radius:14px;box-shadow:0 1px 3px rgba(20,30,50,.06),0 10px 34px rgba(20,30,50,.05);overflow:hidden}" & \
      ".hd{display:flex;align-items:center;gap:.7em;padding:1.05em 1.25em;border-bottom:1px solid #eef1f6;background:linear-gradient(180deg,#fbfcfe,#f5f8fc)}" & \
      ".hd .fi{width:26px;height:26px;color:#2c5aa0;flex:0 0 auto;fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round}" & \
      ".hd h1{font-size:1.05em;margin:0;font-weight:640;letter-spacing:.2px;word-break:break-all}" & \
      ".hd .cnt{margin-left:auto;font-size:.76em;color:#5b6472;background:#eef2f8;border:1px solid #e2e8f2;padding:.18em .62em;border-radius:999px;white-space:nowrap}" & \
      "ul.fl{list-style:none;margin:0;padding:.4em}" & \
      "ul.fl li a{display:flex;align-items:center;gap:.72em;padding:.5em .72em;border-radius:9px;color:inherit;text-decoration:none;transition:background .12s}" & \
      "ul.fl li a:hover{background:#f1f5fb}" & \
      "ul.fl li .nm{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}" & \
      "ul.fl li.dir .nm{font-weight:600;color:#2c5aa0}" & \
      "ul.fl li.up a{color:#8a909a}ul.fl li.up .nm{font-size:.9em}" & \
      ".ic{width:20px;height:20px;flex:0 0 auto;fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round}" & \
      ".t-dir .ic{color:#e8a317}.t-img .ic{color:#22a06b}.t-vid .ic{color:#8b5cf6}.t-aud .ic{color:#ec4899}" & \
      ".t-code .ic{color:#3b82f6}.t-doc .ic{color:#64748b}.t-zip .ic{color:#b45309}.t-pdf .ic{color:#dc2626}.t-file .ic{color:#94a3b8}" & \
      ".ft{display:flex;align-items:center;gap:.5em;padding:.85em 1.25em;border-top:1px solid #eef1f6;background:#fafbfd;color:#8a909a;font-size:.82em}" & \
      ".ft .ic{width:15px;height:15px;color:#2c5aa0}.ft b{font-weight:600;color:#2c5aa0}" & \
      ".msg{padding:1.4em 1.25em;color:#5b6472;line-height:1.55}.msg a{color:#2c5aa0}" & \
      "@media(prefers-color-scheme:dark){" & \
      "body{background:#0e1116;color:#dfe4ea}" & \
      ".card{background:#161a20;border-color:#262c35;box-shadow:0 1px 3px rgba(0,0,0,.3),0 12px 38px rgba(0,0,0,.32)}" & \
      ".hd{background:linear-gradient(180deg,#1a1f26,#161a20);border-color:#242a33}" & \
      ".hd .fi{color:#7ea6e0}.hd .cnt{background:#20262f;border-color:#2b323c;color:#aab2bf}" & \
      "ul.fl li a:hover{background:#1e242c}ul.fl li.dir .nm{color:#7ea6e0}" & \
      ".ft{background:#141820;border-color:#242a33;color:#828a96}.ft .ic,.ft b{color:#7ea6e0}" & \
      ".msg{color:#aab2bf}.msg a{color:#7ea6e0}}" & \
      "</style></head><body>")
end qsFsPageTop

function qsFsPageBottom
   return "</body></html>"
end qsFsPageBottom

-- The leaf (basename) of a path, for the log.
function qsFsLeaf pPath
   local tOut, tSavedID
   put pPath into tOut
   replace "\" with "/" in tOut
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   put the last item of tOut into tOut
   set the itemDelimiter to tSavedID
   return tOut
end qsFsLeaf

-- Parse a single HTTP byte-range against a known total. Returns "start,end"
-- (inclusive, 0-based), "" (no/ignored range -> whole file), or "unsatisfiable"
-- (valid but out of bounds -> 416). Matches tests/fileserver_golden.py.
function qsFsParseRange pRange, pTotal
   local tSpec, tStart, tEnd, tSavedID
   if pRange is empty then
      return ""
   end if
   if not (pRange begins with "bytes=") then
      return ""
   end if
   put char 7 to -1 of pRange into tSpec       -- after "bytes="
   if tSpec contains "," then
      return ""                                 -- multi-range: serve the whole file
   end if
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "-"
   put item 1 of tSpec into tStart
   put item 2 of tSpec into tEnd
   set the itemDelimiter to tSavedID
   if tStart is empty then
      if tEnd is empty or tEnd is not an integer then
         return "unsatisfiable"
      end if
      put (pTotal - tEnd) into tStart
      if tStart < 0 then
         put 0 into tStart
      end if
      put (pTotal - 1) into tEnd
   else
      if tStart is not an integer then
         return "unsatisfiable"
      end if
      if tEnd is empty then
         put (pTotal - 1) into tEnd
      else if tEnd is not an integer then
         return "unsatisfiable"
      end if
   end if
   if tStart > tEnd or tStart < 0 or tStart >= pTotal then
      return "unsatisfiable"
   end if
   if tEnd >= pTotal then
      put (pTotal - 1) into tEnd
   end if
   return tStart & "," & tEnd
end qsFsParseRange

-- Map a file extension to a MIME type. Unknown -> octet-stream (the browser
-- downloads it); known media/text/image types render inline.
function qsFsMime pPath
   local tSavedID, tExtn
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "."
   put toLower(the last item of pPath) into tExtn
   set the itemDelimiter to tSavedID
   if tExtn is "html" or tExtn is "htm" then
      return "text/html; charset=utf-8"
   else if tExtn is "css" then
      return "text/css; charset=utf-8"
   else if tExtn is "js" then
      return "application/javascript; charset=utf-8"
   else if tExtn is "json" then
      return "application/json; charset=utf-8"
   else if tExtn is "txt" or tExtn is "md" or tExtn is "log" then
      return "text/plain; charset=utf-8"
   else if tExtn is "png" then
      return "image/png"
   else if tExtn is "jpg" or tExtn is "jpeg" then
      return "image/jpeg"
   else if tExtn is "gif" then
      return "image/gif"
   else if tExtn is "webp" then
      return "image/webp"
   else if tExtn is "svg" then
      return "image/svg+xml"
   else if tExtn is "ico" then
      return "image/x-icon"
   else if tExtn is "pdf" then
      return "application/pdf"
   else if tExtn is "mp4" or tExtn is "m4v" then
      return "video/mp4"
   else if tExtn is "webm" then
      return "video/webm"
   else if tExtn is "mp3" then
      return "audio/mpeg"
   else if tExtn is "ogg" or tExtn is "oga" then
      return "audio/ogg"
   else if tExtn is "wav" then
      return "audio/wav"
   else if tExtn is "zip" then
      return "application/zip"
   else if tExtn is "wasm" then
      return "application/wasm"
   else if tExtn is "mjs" then
      return "application/javascript; charset=utf-8"
   else if tExtn is "xml" then
      return "application/xml; charset=utf-8"
   else if tExtn is "map" then
      return "application/json; charset=utf-8"
   else if tExtn is "webmanifest" then
      return "application/manifest+json"
   else if tExtn is "woff" then
      return "font/woff"
   else if tExtn is "woff2" then
      return "font/woff2"
   else if tExtn is "ttf" then
      return "font/ttf"
   else if tExtn is "otf" then
      return "font/otf"
   else if tExtn is "eot" then
      return "application/vnd.ms-fontobject"
   else if tExtn is "avif" then
      return "image/avif"
   else if tExtn is "csv" then
      return "text/csv; charset=utf-8"
   end if
   return "application/octet-stream"
end qsFsMime

-- Encode a name for a URL PATH segment ("+" -> "%20" so a space is a path space).
function qsFsPathEncode pName
   local tEnc
   put urlEncode(pName) into tEnc
   replace "+" with "%20" in tEnc
   return tEnc
end qsFsPathEncode

-- Escape a value for HTML so a crafted file name cannot inject markup ("&" first).
function qsFsHtmlEscape pText
   local tOut
   put pText into tOut
   replace "&" with "&amp;" in tOut
   replace "<" with "&lt;" in tOut
   replace ">" with "&gt;" in tOut
   replace quote with "&quot;" in tOut
   replace "'" with "&#39;" in tOut
   return tOut
end qsFsHtmlEscape

-- ==== the CLEARWEB web server (a direct browser link, no Tor) =================
-- Serves the shared file/folder over a plain LiveCode socket HTTP server, so the
-- recipient just opens http://<ip>:<port>/<token>/... in ANY browser - no app, no
-- Tor. TorrentXT's libtorrent opens the router port automatically (btMapPort /
-- UPnP-NAT-PMP) and reports the public IP (the externalIp event); the LAN link always
-- works. The <token> (random capability string) gates every request, so an open port
-- is not an open directory to port-scanners. Reuses the qsFs* pure helpers
-- (parse/route/listing/range/mime/escape); only the I/O differs - LiveCode sockets,
-- mirroring OnionXT's proven on-engine accept/read/write/close idiom.
--
-- NEEDS AN ON-ENGINE PASS: the socket, UPnP, and local-IP calls are the most
-- engine-dependent code in this demo. Each such site is flagged VERIFY.

command qsStartClearweb pPath, pName
   local tErr, tPort
   if sSession is 0 or sSession is empty then
      qsLog "No session - reopen the stack."
      exit qsStartClearweb
   end if
   if sCwActive is "true" then
      qsStopClearweb            -- one active clearweb share at a time
   end if
   replace "\" with "/" in pPath
   if the last char of pPath is "/" then
      delete the last char of pPath
   end if
   if there is a folder pPath then
      put "folder" into sCwKind
      put pPath into sCwRoot
      put "" into sCwFilePath
      put "" into sCwFileName
   else if there is a file pPath then
      put "file" into sCwKind
      put "" into sCwRoot
      put pPath into sCwFilePath
      put qsFsLeaf(pPath) into sCwFileName
   else
      qsLog "Could not find that file or folder to share on the web."
      exit qsStartClearweb
   end if
   put qsSafeLeaf(pName) into sCwName
   put qsMakeToken() into sCwToken
   put qsPickPort() into tPort
   put tPort into sCwPort
   -- VERIFY (on-engine): `accept connections on port N with message` starts a TCP
   -- listener (bound to ALL interfaces, so LAN + WAN clients reach it); `the result`
   -- is empty on success, else the bind error (usually the port is in use). Mirrors
   -- OnionXT's oxStartService listener.
   accept connections on port tPort with message "qsCwAccept"
   if the result is not empty then
      qsLog "Could not start the web server on port " & tPort & " (" & the result & "). Drop it again to try another port."
      exit qsStartClearweb
   end if
   put "true" into sCwActive
   put 0 into sCwMapId
   put "false" into sCwMapped
   put empty into sCwExtIp
   put qsLanIp() into sCwLanIp
   -- Ask the router to open the port automatically (UPnP / NAT-PMP via libtorrent).
   -- Best-effort and NON-FATAL: this is only for the INTERNET link - the LAN link
   -- works without it - so any failure (an older native library without the port-map
   -- ABI, UPnP off, no mapper) must never break the share. Wrap it so a throw or a 0
   -- both just mean "no automatic internet link". A portMapped / portMapError /
   -- externalIp event arrives later through the poll loop and fills in the link.
   put 0 into sCwMapId
   try
      put btMapPort(sSession, tPort, tPort, true) into sCwMapId
   catch tErr
      put 0 into sCwMapId
   end try
   if sCwMapId is 0 then
      qsLog "Could not ask the router to open the port automatically (UPnP/NAT-PMP off or unsupported). The local-network link works now; for the internet, forward port " & tPort & " (TCP) to this computer manually, or use Tor."
   else
      qsLog "Asked the router to open port " & tPort & " automatically - waiting for it to confirm (a portMapped or portMapError follows)."
   end if
   -- Find our public IP so the internet link can show a real address. libtorrent only
   -- reports it (the externalIp event) once it sees peer/tracker traffic, which a
   -- torrent-less clearweb session never has - so we ask a lightweight HTTP echo. This
   -- also returns the TRUE internet-facing IP, making carrier-NAT detection accurate.
   qsCwFetchPublicIp
   qsCwShowLinks       -- qsCwStatusText (inside) sets the Sharing line for the state
   qsLog "Web share started for " & quote & sCwName & quote & " on port " & tPort & ". On the same network the link works right away."
   qsEditShowLink      -- if the editor is armed and this is a folder, point to /_edit
end qsStartClearweb

command qsStopClearweb
   local tK, tErr, tRc
   if sCwActive is not "true" then
      exit qsStopClearweb
   end if
   qsCwSafeClose sCwPort        -- VERIFY: closing the port-id socket stops accepting
   repeat for each key tK in sCwReq
      qsCwSafeClose tK
      qsCwClean tK
   end repeat
   if sCwMapId is not 0 and sSession is not 0 and sSession is not empty then
      try
         put btUnmapPort(sSession, sCwMapId) into tRc
      catch tErr
      end try
   end if
   put "false" into sCwActive
   put 0 into sCwMapId
   put empty into sCwToken
   put empty into sCwRoot
   put empty into sCwFilePath
   set the text of field "qsCode" to ""
   set the text of field "qsWebLink" to ""
   set the text of field "qsSharing" to ""
   qsLog "Web share stopped."
end qsStopClearweb

-- A browser connected. Stream the request in (`read ... with message`, re-armed per
-- delivery - OnionXT's proven pattern) and answer once the header block arrives.
command qsCwAccept pSocketID
   if sCwActive is not "true" then
      qsCwSafeClose pSocketID
      exit qsCwAccept
   end if
   put "" into sCwReq[pSocketID]
   put "false" into sCwServed[pSocketID]
   put "" into sCwMethod[pSocketID]        -- no method parsed yet (qsCwServe sets it)
   read from socket pSocketID with message "qsCwData"
end qsCwAccept

command qsCwData pSocketID, pData
   -- PIN (2026-09-09): this handler is named by `with message`, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if sCwServed[pSocketID] is empty then
      exit qsCwData            -- not one of ours (or already cleaned up)
   end if
   if sCwServed[pSocketID] is "true" then
      exit qsCwData            -- already answering; ignore trailing bytes
   end if
   put pData after sCwReq[pSocketID]
   if the number of bytes in sCwReq[pSocketID] > kFsMaxReq then
      put "true" into sCwServed[pSocketID]
      qsCwSendText pSocketID, "413 Payload Too Large", "text/plain; charset=utf-8", "Request too large."
      exit qsCwData
   end if
   if qsHttpReqComplete(sCwReq[pSocketID]) then
      put "true" into sCwServed[pSocketID]
      qsCwServe pSocketID
   else
      read from socket pSocketID with message "qsCwData"   -- more head/body to come
   end if
end qsCwData

-- Parse, check the capability token (the first path segment), then route: for a file
-- share only the one file is reachable; for a folder share, browse within the root.
command qsCwServe pSocketID
   local tHeaders, tMethod, tRaw, tPath, tTok, tRest, tDisk, tIndex, tSavedID, tSpa, tRouteKey
   put qsHttpParse(sCwReq[pSocketID]) into tHeaders
   put tHeaders["__method"] into tMethod
   put tMethod into sCwMethod[pSocketID]   -- a HEAD reply must carry no body (qsCwSendText)
   put tHeaders["__path"] into tRaw
   put urlDecode(tRaw) into tPath
   replace "\" with "/" in tPath
   if tPath contains ".." then
      qsCwSendText pSocketID, "403 Forbidden", "text/plain; charset=utf-8", "Forbidden."
      exit qsCwServe
   end if
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   put item 2 of tPath into tTok            -- /<token>/... ; item 1 is "" (leading /)
   -- The rest is the TEXT after the token's item, never items joined back up
   -- (2026-09-27): the engine ignores ONE trailing delimiter when it counts items (the
   -- suite's engine note 2.2, OBSERVED), so `item 3 to -1` of "/<token>/docs/" is
   -- "docs" and the folder's trailing slash was lost - every clearweb subfolder
   -- answered a redirect to ".../docs//", and its "Up a level" link redirected back
   -- there. Found by tools/check-script-vectors.py's serve rows, the day they first
   -- held this handler to the golden's capability_route, which always said "/docs/".
   -- The offset counts item 1 as well as the token: a request target need not start
   -- with "/" (a raw client's `GET X/<token>/f HTTP/1.1`), and an offset from the
   -- token's length alone then began the rest INSIDE the token, "<its last char>/f",
   -- which sCwRoot & tRest (no trailing slash) turned into a sibling folder named like
   -- the share (the same day's review). So the rest starts at the "/" after the token,
   -- or is empty. Verified statically; needs an OXT pass.
   put char ((the number of chars of item 1 of tPath) + (the number of chars of tTok) + 2) \
      to -1 of tPath into tRest
   set the itemDelimiter to tSavedID
   if tRest is empty then
      put "/" into tRest
   end if
   -- The token is compared as TEXT: a letter on each side keeps `is` off its
   -- number path. Bare `is` turns both operands into numbers when both parse
   -- (C strtod, no range check; suite engine note 2.11, from the engine
   -- source, not yet observed), and a hex token that is digits-e-digits
   -- overflows to +inf, as do "1e999" and "inf" in a request: on about one
   -- share in 1.2 million, `/1e999/` would have passed this gate
   -- (2026-09-25). Case still folds, which admits only this token in
   -- another case.
   if ("t" & tTok) is not ("t" & sCwToken) then
      qsCwSendText pSocketID, "404 Not Found", "text/plain; charset=utf-8", "Not found."
      exit qsCwServe
   end if
   -- a registered dynamic route (under the token) answers FIRST, any method. Give the
   -- handler the app-relative path (token stripped) so a route is transport-neutral.
   -- A HEAD finds the GET route unless a HEAD one is declared (qsRouteLookupKey), which
   -- answers the key that dispatches, or empty; the path matches case-exactly.
   put qsRouteLookupKey(tMethod, tRest, sHttpRoutes) into tRouteKey
   if tRouteKey is not empty then
      put tRest into tHeaders["__path"]
      qsHttpDispatch ("cw:" & pSocketID), sHttpRoutes[tRouteKey], tHeaders
      exit qsCwServe
   end if
   if tMethod is not "GET" and tMethod is not "HEAD" then
      qsCwSendText pSocketID, "405 Method Not Allowed", "text/plain; charset=utf-8", "Only GET and HEAD are supported."
      exit qsCwServe
   end if
   if sCwKind is "file" then
      -- only the one shared file is reachable: "/<token>/" or "/<token>/<name>"
      if tRest is "/" or tRest is ("/" & sCwFileName) then
         qsCwServeFile pSocketID, sCwFilePath, sCwFileName, tHeaders
      else
         qsCwSendText pSocketID, "404 Not Found", "text/plain; charset=utf-8", "Not found."
      end if
      exit qsCwServe
   end if
   -- folder share: route tRest within sCwRoot (mirrors qsFsServePath, its two
   -- refusals included: a reserved namespace, then a dot-leading segment, each a 404)
   if qsHttpReservedPath(tRest) then
      qsCwSendText pSocketID, "404 Not Found", "text/html; charset=utf-8", qsFsNotFound(tRest)
      exit qsCwServe
   end if
   if qsHasDotSegment(tRest) then
      qsCwSendText pSocketID, "404 Not Found", "text/html; charset=utf-8", qsFsNotFound(tRest)
      exit qsCwServe
   end if
   put sCwRoot & tRest into tDisk
   if there is a folder tDisk then
      if the last char of tRest is not "/" then
         qsCwSendRedirect pSocketID, (tRaw & "/")
         exit qsCwServe
      end if
      put tDisk & "index.html" into tIndex
      if there is a file tIndex then
         qsCwServeFile pSocketID, tIndex, "index.html", tHeaders
      else
         qsCwSendText pSocketID, "200 OK", "text/html; charset=utf-8", qsFsListing(tDisk, tRest)
      end if
      exit qsCwServe
   end if
   if there is a file tDisk then
      qsCwServeFile pSocketID, tDisk, tRest, tHeaders
      exit qsCwServe
   end if
   -- unresolved: a SPA route falls back to index.html; otherwise a real 404
   put qsSiteSpaTarget(sCwRoot, tRest) into tSpa
   if tSpa is not empty then
      qsCwServeFile pSocketID, tSpa, "index.html", tHeaders
   else
      qsCwSendText pSocketID, "404 Not Found", "text/html; charset=utf-8", qsFsNotFound(tRest)
   end if
end qsCwServe

-- Serve a file over the socket: size it, honour a Range, write the head, then pump the
-- body. The file is opened/seeked/read/closed within each pump tick (concurrency-safe).
command qsCwServeFile pSocketID, pDisk, pForMime, pHeaders
   local tSize, tRange, tStart, tEnd, tLen, tStatus, tHead, tCrlf, tType, tSavedID
   put qsFileSize(pDisk) into tSize
   if tSize is empty then
      qsCwSendText pSocketID, "404 Not Found", "text/plain; charset=utf-8", "Not found."
      exit qsCwServeFile
   end if
   put (numToChar(13) & numToChar(10)) into tCrlf
   put qsFsMime(pForMime) into tType
   put qsFsParseRange(pHeaders["range"], tSize) into tRange
   if tRange is "unsatisfiable" then
      qsCwWriteClose pSocketID, textEncode(("HTTP/1.1 416 Range Not Satisfiable" & tCrlf & \
         "Content-Range: bytes */" & tSize & tCrlf & "Content-Length: 0" & tCrlf & \
         "Connection: close" & tCrlf & tCrlf), "UTF-8")
      exit qsCwServeFile
   end if
   if tRange is empty then
      put 0 into tStart
      put (tSize - 1) into tEnd
      put "200 OK" into tStatus
   else
      put the itemDelimiter into tSavedID
      set the itemDelimiter to ","
      put item 1 of tRange into tStart
      put item 2 of tRange into tEnd
      set the itemDelimiter to tSavedID
      put "206 Partial Content" into tStatus
   end if
   put (tEnd - tStart + 1) into tLen
   put ("HTTP/1.1 " & tStatus & tCrlf & "Content-Type: " & tType & tCrlf & \
      "Accept-Ranges: bytes" & tCrlf & "Content-Length: " & tLen & tCrlf) into tHead
   if tStatus begins with "206" then
      put ("Content-Range: bytes " & tStart & "-" & tEnd & "/" & tSize & tCrlf) after tHead
   end if
   put ("Connection: close" & tCrlf & tCrlf) after tHead
   write textEncode(tHead, "UTF-8") to socket pSocketID
   if the result is not empty then
      qsCwClose pSocketID
      exit qsCwServeFile
   end if
   put qsFsLeaf(pForMime) into sCwTxName[pSocketID]
   qsLog "Web: serving " & quote & sCwTxName[pSocketID] & quote & " (" & qsBytes(tLen) & ") - " & tStatus
   if pHeaders["__method"] is "HEAD" then
      qsCwClose pSocketID
      exit qsCwServeFile
   end if
   put pDisk into sCwTxPath[pSocketID]
   put tStart into sCwTxPos[pSocketID]
   put tLen into sCwTxRemaining[pSocketID]
   qsCwPump pSocketID
end qsCwServeFile

-- One slice per call, paced by the socket write-completion callback (qsCwWrote) for
-- natural backpressure - no unbounded buffering of a big file. The file is
-- opened/seeked/read/closed within this call (no yield), so concurrent downloads of
-- the same file never share a cursor.
command qsCwPump pSocketID
   local tWant, tSlice, tErr
   if sCwTxPath[pSocketID] is empty then
      exit qsCwPump
   end if
   put kOnionChunk into tWant
   if sCwTxRemaining[pSocketID] < tWant then
      put sCwTxRemaining[pSocketID] into tWant
   end if
   if tWant <= 0 then
      qsCwFinish pSocketID
      exit qsCwPump
   end if
   open file sCwTxPath[pSocketID] for binary read
   if the result is not empty then
      qsCwClose pSocketID
      exit qsCwPump
   end if
   -- VERIFY (on-engine): `seek to N in file` sets the read cursor N bytes from the
   -- START (0-based), so the next read returns bytes [N..].
   seek to sCwTxPos[pSocketID] in file sCwTxPath[pSocketID]
   read from file sCwTxPath[pSocketID] for tWant
   put it into tSlice
   try
      close file sCwTxPath[pSocketID]
   catch tErr
   end try
   if tSlice is empty then
      qsCwFinish pSocketID
      exit qsCwPump
   end if
   add (the number of bytes in tSlice) to sCwTxPos[pSocketID]
   subtract (the number of bytes in tSlice) from sCwTxRemaining[pSocketID]
   -- VERIFY (on-engine): `write ... to socket ... with message` calls the handler when
   -- the slice has been sent, giving backpressure. Mirrors OnionXT's write idiom.
   write tSlice to socket pSocketID with message "qsCwWrote"
   if the result is not empty then
      qsCwClose pSocketID
   end if
end qsCwPump

command qsCwWrote pSocketID
   -- PIN (2026-09-09): this handler is named by `with message`, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if sCwTxPath[pSocketID] is empty then
      exit qsCwWrote           -- already finished/cleaned
   end if
   qsCwPump pSocketID
end qsCwWrote

command qsCwFinish pSocketID
   qsLog "Web: sent " & quote & sCwTxName[pSocketID] & quote & "."
   qsCwClose pSocketID
end qsCwFinish

-- Small text/redirect responses: write, then close only AFTER the write flushes (a
-- raw socket may drop unsent bytes if closed immediately, so we close in the
-- write-completion handler).
command qsCwSendText pSocketID, pStatus, pType, pBody
   local tData, tHead, tCrlf, tBody
   put (numToChar(13) & numToChar(10)) into tCrlf
   put textEncode(pBody, "UTF-8") into tData
   put ("HTTP/1.1 " & pStatus & tCrlf & "Content-Type: " & pType & tCrlf & \
      "Content-Length: " & (the number of bytes in tData) & tCrlf & "Connection: close" & tCrlf & tCrlf) into tHead
   -- a HEAD reply carries the GET's Content-Length and NO body. nocloud's clearweb
   -- sender has had this test from the start (on a kept-alive connection an unread
   -- body is mis-read as the next response's framing); this demo closes after every
   -- response, so here it is the spec plus wasted bytes, and the test arrived with
   -- the 2026-09-24 HEAD port. (qsCwServeFile already handled HEAD for files.)
   if sCwMethod[pSocketID] is "HEAD" then
      put "" into tBody
   else
      put tData into tBody
   end if
   qsCwWriteClose pSocketID, (textEncode(tHead, "UTF-8") & tBody)
end qsCwSendText

command qsCwSendRedirect pSocketID, pLocation
   local tHead, tCrlf
   put (numToChar(13) & numToChar(10)) into tCrlf
   put ("HTTP/1.1 301 Moved Permanently" & tCrlf & "Location: " & pLocation & tCrlf & \
      "Content-Length: 0" & tCrlf & "Connection: close" & tCrlf & tCrlf) into tHead
   qsCwWriteClose pSocketID, textEncode(tHead, "UTF-8")
end qsCwSendRedirect

command qsCwWriteClose pSocketID, pBytes
   write pBytes to socket pSocketID with message "qsCwWroteClose"
   if the result is not empty then
      qsCwClose pSocketID
   end if
end qsCwWriteClose

command qsCwWroteClose pSocketID
   qsCwClose pSocketID
end qsCwWroteClose

command qsCwClose pSocketID
   qsCwSafeClose pSocketID
   qsCwClean pSocketID
end qsCwClose

-- Idempotent close (mirrors OnionXT's oxSafeCloseSocket): only close an id the engine
-- still lists, so a stale id is a clean no-op.
command qsCwSafeClose pSocketID
   if pSocketID is empty then
      exit qsCwSafeClose
   end if
   if pSocketID is among the lines of the openSockets then
      close socket pSocketID
   end if
end qsCwSafeClose

command qsCwClean pSocketID
   delete variable sCwReq[pSocketID]
   delete variable sCwServed[pSocketID]
   delete variable sCwTxPath[pSocketID]
   delete variable sCwTxPos[pSocketID]
   delete variable sCwTxRemaining[pSocketID]
   delete variable sCwTxName[pSocketID]
   delete variable sCwMethod[pSocketID]
end qsCwClean

-- Stack-level socket messages. Act only on OUR clearweb sockets; pass anything else
-- along so OnionXT's own sockets are unaffected.
on socketClosed pSocketID
   if sCwServed[pSocketID] is not empty then
      qsCwClean pSocketID
   else
      pass socketClosed
   end if
end socketClosed

on socketError pSocketID, pError
   if sCwServed[pSocketID] is not empty then
      qsCwClean pSocketID
   else
      pass socketError
   end if
end socketError

on socketTimeout pSocketID
   if sCwServed[pSocketID] is not empty then
      qsCwClose pSocketID
   else
      pass socketTimeout
   end if
end socketTimeout

-- A random capability token, hex (URL-safe). Uses SodiumXT's CSPRNG when present;
-- else OXT's random() (weaker, but still an unguessable demo link). pBytes is the
-- entropy in bytes; empty defaults to the clearweb token size.
function qsMakeToken pBytes
   local tRaw, tHex, tI, tByte, tN
   put pBytes into tN
   if tN is not a number or tN < 1 then
      put kCwTokenBytes into tN
   end if
   put "" into tRaw
   if sCanEncrypt then
      put sxRandomBytes(tN) into tRaw
   else
      repeat tN times
         put numToByte(random(256) - 1) after tRaw
      end repeat
   end if
   put "" into tHex
   repeat with tI = 1 to the number of bytes in tRaw
      put byteToNum(byte tI of tRaw) into tByte
      put char ((tByte div 16) + 1) of "0123456789abcdef" after tHex
      put char ((tByte mod 16) + 1) of "0123456789abcdef" after tHex
   end repeat
   return tHex
end qsMakeToken

-- Best-effort LAN IP for the local link. VERIFY (on-engine): platform-dependent;
-- hostNameToAddress of the machine's own name usually returns its LAN IP(s); take the
-- first non-loopback one. Empty -> the UI shows a "YOUR-IP" placeholder.
function qsLanIp
   local tIps, tIp, tErr
   try
      put hostNameToAddress(the hostName) into tIps
      repeat for each line tIp in tIps
         if tIp is not empty and not (tIp begins with "127.") then
            return tIp
         end if
      end repeat
   catch tErr
   end try
   return ""
end qsLanIp

-- Build + show the clearweb link(s): the internet link (if we have the public IP) as
-- the primary, and the local-network link. Both are copyable (qsCopy / qsWebCopy).
command qsCwShowLinks
   local tPath, tLan, tWan
   if sCwActive is not "true" then
      exit qsCwShowLinks
   end if
   if sCwKind is "folder" then
      put "/" & sCwToken & "/" into tPath
   else
      put "/" & sCwToken & "/" & qsFsPathEncode(sCwFileName) into tPath
   end if
   put "" into tLan
   put "" into tWan
   if sCwLanIp is not empty then
      put ("http://" & sCwLanIp & ":" & sCwPort & tPath) into tLan
   end if
   -- Show the internet link whenever we know a PUBLIC IP - if the router opened the
   -- port it works immediately, otherwise it works once the user forwards the port
   -- (qsCwStatusText explains which). A private / carrier-NAT address is never a
   -- usable internet link, so it is not shown.
   if sCwExtIp is not empty and not qsIsPrivateIp(sCwExtIp) then
      put ("http://" & sCwExtIp & ":" & sCwPort & tPath) into tWan
   end if
   -- the primary link (qsCode, with the Copy button) is the internet link when we have
   -- one, else the LAN link; the other goes in qsWebLink.
   if tWan is not empty then
      set the text of field "qsCode" to tWan
      set the text of field "qsWebLink" to tLan
   else if tLan is not empty then
      set the text of field "qsCode" to tLan
      set the text of field "qsWebLink" to tLan
   else
      set the text of field "qsCode" to ("http://YOUR-IP:" & sCwPort & tPath)
      set the text of field "qsWebLink" to "(could not detect your IP; use the local link or Tor)"
   end if
   qsCwStatusText
end qsCwShowLinks

-- Explain, in the Sharing line, exactly what works: the internet link is live (router
-- opened the port), needs a manual forward (router would not), impossible (carrier
-- NAT), or still detecting the public IP.
command qsCwStatusText
   local tMsg
   if sCwActive is not "true" then
      exit qsCwStatusText
   end if
   if sCwExtIp is not empty and not qsIsPrivateIp(sCwExtIp) then
      if sCwMapped is "true" then
         put ("Internet link is LIVE (top link) - your router opened the port automatically. Anyone can open it in a browser; keep this window open.") into tMsg
      else
         put ("Internet link is shown above, but your router did not open the port automatically. Forward port " & sCwPort & " (TCP) to this computer (" & sCwLanIp & ") in your router's settings, then it works. On the same network, the local link works right now.") into tMsg
      end if
   else if sCwExtIp is not empty then
      put ("A direct internet link is not possible here - your connection uses carrier-grade NAT (shared public IP " & sCwExtIp & "). Use the local-network link, or share over Tor (which always reaches the internet).") into tMsg
   else
      put ("Local-network link is live. Looking up your public IP for an internet link... if none appears you are likely behind carrier NAT - use Tor for internet sharing.") into tMsg
   end if
   set the text of field "qsSharing" to tMsg
end qsCwStatusText

-- Is pIp a private / loopback / carrier-NAT address (so it can never be a usable
-- internet link)? RFC 1918 (10/8, 172.16-31/12, 192.168/16), CGNAT (100.64-127/10),
-- link-local (169.254/16), loopback (127/8).
function qsIsPrivateIp pIp
   local tA, tB, tSavedID
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "."
   put item 1 of pIp into tA
   put item 2 of pIp into tB
   set the itemDelimiter to tSavedID
   if tA is not a number then
      return false
   end if
   if tA is 10 or tA is 127 then
      return true
   end if
   if tA is 192 and tB is 168 then
      return true
   end if
   if tA is 169 and tB is 254 then
      return true
   end if
   if tA is 172 and tB is a number and tB >= 16 and tB <= 31 then
      return true
   end if
   if tA is 100 and tB is a number and tB >= 64 and tB <= 127 then
      return true
   end if
   return false
end qsIsPrivateIp

-- Fetch our public (internet-facing) IP from a lightweight HTTP echo, so the internet
-- link can show a real address even when libtorrent never reports one. ASYNCHRONOUS
-- (load URL ... with message) so a slow/unreachable echo never freezes the single UI
-- thread; the reply lands in qsCwIpReply. Non-fatal - if it fails, the LAN link and
-- the "forward the port / look up your IP" guidance still stand. VERIFY (on-engine):
-- the load URL / with-message flow and that plain-HTTP URL access is available.
command qsCwFetchPublicIp
   local tErr
   try
      load URL "http://api.ipify.org/" with message "qsCwIpReply"
   catch tErr
   end try
end qsCwFetchPublicIp

command qsCwIpReply pUrl, pStatus
   local tIp, tErr, tSavedID, tOk
   -- PIN (2026-09-09): this handler is named by `with message`, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if pStatus is not "cached" then
      try
         unload URL pUrl
      catch tErr
      end try
      exit qsCwIpReply           -- "error"/other: leave the IP unset; guidance stands
   end if
   put qsTrim(URL pUrl) into tIp
   try
      unload URL pUrl
   catch tErr
   end try
   if sCwActive is not "true" then
      exit qsCwIpReply
   end if
   -- validate it really looks like an IPv4 (reject an HTML error page etc.)
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "."
   put (the number of items of tIp is 4 and item 1 of tIp is a number and item 4 of tIp is a number) into tOk
   set the itemDelimiter to tSavedID
   if not tOk then
      exit qsCwIpReply
   end if
   put tIp into sCwExtIp
   qsCwShowLinks
end qsCwIpReply

-- RECEIVE entry: parse a BTXTOR1 code, verify the passphrase locally BEFORE dialing,
-- then dial the onion and wire the receiver state machine.
command qsReceiveOnion pCode
   local tRest, tOnion, tB64, tB64Salt, tB64Verify, tName, tPass, tSalt, tKey, tStream, tErr
   if qsOnionOnMobile() then
      qsLog "This is a private Tor share, and private Tor transfers are not available on this device (a phone or tablet cannot run the local tor daemon they need). Open the code on a desktop, or ask your friend to share it normally."
      exit qsReceiveOnion
   end if
   if not sHasOnion then
      qsLog "This is a private Tor share, but the Tor path is unavailable here:" && qsCapabilityLine() && "Ask your friend to share it normally, or fix the piece named there and run a local Tor daemon."
      exit qsReceiveOnion
   end if
   put char ((the number of chars of kTorCodePrefix) + 1) to -1 of pCode into tRest
   set the itemDelimiter to ":"
   put item 1 of tRest into tOnion
   put item 2 of tRest into tB64
   put item 3 of tRest into tB64Salt
   put item 4 of tRest into tB64Verify
   if not oxIsValidAddress(tOnion) then
      qsLog "That Tor code has a malformed address."
      exit qsReceiveOnion
   end if
   put qsSafeLeaf(textDecode(base64Decode(tB64), "UTF-8")) into tName
   if tName is empty then
      put "shared-file" into tName
   end if
   put qsTrim(field "qsRecvPass") into tPass
   put "" into tKey
   if tB64Verify is not empty then
      if not sCanEncrypt then
         qsLog "This code is locked, but this machine cannot decrypt it -" && qsEncryptAdvice()
         exit qsReceiveOnion
      end if
      if tPass is empty then
         qsLog "This code is LOCKED - type the passphrase your friend gave you, then click Download."
         exit qsReceiveOnion
      end if
      if tB64Salt is empty then
         qsLog "That locked code is missing its salt."
         exit qsReceiveOnion
      end if
      put base64Decode(tB64Salt) into tSalt
      put "" into tKey
      try
         put sxPwHash(textEncode(tPass, "UTF-8"), tSalt, 32, "2", sxPwMemInteractive()) into tKey
      catch tErr
         qsLog "That locked code has a malformed salt."
         exit qsReceiveOnion
      end try
      if not qsKeyOpensVerifier(tKey, tB64Verify) then
         answer ("That passphrase does not match this locked file." & return & return & \
            "Check the passphrase your friend gave you and try again.") with "OK"
         select the text of field "qsRecvPass"
         exit qsReceiveOnion
      end if
   else
      answer ("This Tor code is not encrypted." & return & return & \
         "Your IP address stays hidden, but the sender is NOT verified - anyone who intercepts the code could substitute a file. Ask your friend for a passphrase for a verified transfer.") with "Cancel" or "Download anyway"
      if it is not "Download anyway" then
         exit qsReceiveOnion
      end if
   end if
   if not qsOnionReadyNow() then
      qsLog "Tor is still connecting - watch the pill, then click Download again."
      exit qsReceiveOnion
   end if
   oxDial tOnion, kOnionVPort
   put the result into tStream
   if tStream is not an integer then
      qsLog "Could not open a Tor connection to that address:" && tStream
      exit qsReceiveOnion
   end if
   put "header" into sRxState[tStream]
   put "" into sRxBuf[tStream]
   put tKey into sRxKey[tStream]
   put tName into sRxName[tStream]
   put qsSaveFolder() into sRxSave[tStream]
   put 0 into sRxGot[tStream]
   put the milliseconds into sRxDeadline[tStream]
   put tName into sOnionXfers[tStream]["name"]
   put "receiving" into sOnionXfers[tStream]["dir"]
   if tB64Verify is not empty then
      put "true" into sOnionXfers[tStream]["enc"]
   else
      put "" into sOnionXfers[tStream]["enc"]
   end if
   put 0 into sOnionXfers[tStream]["total"]
   put 0 into sOnionXfers[tStream]["got"]
   put "connecting" into sOnionXfers[tStream]["state"]
   oxSetStreamCallback tStream, "qsOnionRecvStream"
   send ("qsOnionRecvWatchdog " & tStream) to me in kOnionRecvTimeout milliseconds
   put empty into field "qsRecvCode"
   qsLog "Connecting privately over Tor to fetch " & quote & tName & quote & "..."
end qsReceiveOnion

-- Receiver's per-stream handler: send the request on open, feed data to the state
-- machine, abort a partial transfer on close/error.
command qsOnionRecvStream pStream, pEvent, pData
   -- PIN (2026-09-09): this handler is registered as a library callback, so the defaultStack is
   -- whatever stack is in front when it runs, not this one. Every
   -- unqualified control reference below, and in everything it calls,
   -- resolves against that stack instead. Engine notes 5.3.
   set the defaultStack to the short name of this stack
   if pEvent is "open" then
      oxWrite pStream, kOnionMagic
      put the milliseconds into sRxDeadline[pStream]
   else if pEvent is "data" then
      qsOnionRecvData pStream, pData
   else if pEvent is "closed" or pEvent is "error" then
      if sRxState[pStream] is not "done" and sRxState[pStream] is not empty then
         qsOnionRecvAbort pStream, "The sender went offline before the transfer finished. Try the code again."
      end if
   end if
end qsOnionRecvStream

-- ---- the receiver's free-disk pre-check (design 3.3, built 2026-09-24) ---------
-- The design asked each receiver to check free space against totalLen, doubled when
-- encrypted, before opening its temp file; neither did until 2026-09-24, so a short
-- disk surfaced as "Could not write the received data to disk" partway through (that
-- abort stays as the backstop). Verified statically; needs an OXT + live-Tor pass,
-- and diskSpace() itself has no engine record in this suite yet.

-- Free bytes on the disk holding pFolder, or EMPTY when that cannot be measured.
-- diskSpace() answers for the disk that holds THE DEFAULTFOLDER (LiveCode's documented
-- behaviour), so point the defaultFolder at the nearest folder that exists (the save
-- folder may not have been created yet) and put it back before returning, whatever
-- happened. Unmeasurable is not a refusal: the write-failure abort still catches a
-- disk that fills, and failing every transfer on a platform whose diskSpace() answers
-- nothing would turn a guard into an outage.
function qsFreeBytesAt pFolder
   local tSaved, tDir, tSavedID, tAvail, tErr, tI
   put the defaultFolder into tSaved
   put pFolder into tDir
   replace "\" with "/" in tDir
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   -- bounded walk up to the nearest existing folder (no real path is 64 deep)
   repeat with tI = 1 to 64
      if tDir is empty then
         exit repeat
      end if
      if there is a folder tDir then
         exit repeat
      end if
      delete the last item of tDir
   end repeat
   set the itemDelimiter to tSavedID
   if tDir is empty then
      return empty
   end if
   if there is no folder tDir then
      return empty
   end if
   put empty into tAvail
   try
      set the defaultFolder to tDir
      if the result is empty then
         put diskSpace() into tAvail
      end if
   catch tErr
      put empty into tAvail
   end try
   set the defaultFolder to tSaved
   -- nested guards, right whether or not `or` short-circuits (engine
   -- note 2.5: it does)
   if tAvail is not a number then
      return empty
   end if
   if tAvail < 0 then
      return empty
   end if
   return tAvail
end qsFreeBytesAt

-- Empty when the transfer fits, else the refusal to show. The temp lands beside
-- pTempPath and the result in pSaveFolder; both disks are checked, each against the
-- whole need (totalLen, times two when pEnc says encrypted: the .enc and its
-- decrypted copy coexist until the temp is deleted). On one disk - the usual case -
-- that is exactly the design's rule; across two it over-asks, which fails closed.
function qsOnionDiskShortfall pTotal, pEnc, pTempPath, pSaveFolder
   local tNeed, tTmpDir, tSavedID, tAvail, tWhy
   put pTotal into tNeed
   put "" into tWhy
   if pEnc is not 0 and pEnc is not empty then
      put pTotal * 2 into tNeed
      put " (twice the file's size: an encrypted file is unlocked beside its download)" into tWhy
   end if
   if tNeed <= 0 then
      return empty
   end if
   put pTempPath into tTmpDir
   replace "\" with "/" in tTmpDir
   put the itemDelimiter into tSavedID
   set the itemDelimiter to "/"
   delete the last item of tTmpDir
   set the itemDelimiter to tSavedID
   put qsFreeBytesAt(tTmpDir) into tAvail
   if tAvail is not empty then
      if tAvail < tNeed then
         return "Not enough free disk space for this transfer: it needs about " & qsBytes(tNeed) & tWhy & \
            ", and only " & qsBytes(tAvail) & " is free on the disk holding " & tTmpDir & \
            ". Nothing was downloaded - free some space, then try the code again."
      end if
   end if
   put qsFreeBytesAt(pSaveFolder) into tAvail
   if tAvail is not empty then
      if tAvail < tNeed then
         return "Not enough free disk space for this transfer: it needs about " & qsBytes(tNeed) & tWhy & \
            ", and only " & qsBytes(tAvail) & " is free on the disk holding " & pSaveFolder & \
            ". Nothing was downloaded - free some space, then try the code again."
      end if
   end if
   return empty
end qsOnionDiskShortfall

-- The receive state machine (section 3.3): reassemble the header, then drain
-- length-prefixed frames into a temp file, draining+compacting the buffer each call
-- so the payload never dwells whole in a Data.
command qsOnionRecvData pStream, pData
   local tNameLen, tName, tHi, tLo, tTotal, tFlags, tLen, tPayload, tShort
   if sRxState[pStream] is empty or sRxState[pStream] is "done" then
      exit qsOnionRecvData   -- already finished/cleared; ignore any trailing bytes
   end if
   put pData after sRxBuf[pStream]
   put the milliseconds into sRxDeadline[pStream]
   if sRxState[pStream] is "header" then
      if the number of bytes in sRxBuf[pStream] < 8 then
         exit qsOnionRecvData
      end if
      if (byte 1 to 4 of sRxBuf[pStream]) is not kOnionMagic then
         qsOnionRecvAbort pStream, "Unexpected data on the Tor stream (bad magic)."
         exit qsOnionRecvData
      end if
      if byteToNum(byte 5 of sRxBuf[pStream]) is not kOnionVer then
         qsOnionRecvAbort pStream, "Unsupported Tor stream version."
         exit qsOnionRecvData
      end if
      put byteToNum(byte 6 of sRxBuf[pStream]) into tFlags
      put qsBEu16(byte 7 to 8 of sRxBuf[pStream]) into tNameLen
      if tNameLen > kOnionMaxName then
         qsOnionRecvAbort pStream, "Tor stream header looks malformed (name too long)."
         exit qsOnionRecvData
      end if
      if the number of bytes in sRxBuf[pStream] < (8 + tNameLen + 8) then
         exit qsOnionRecvData
      end if
      put textDecode(byte 9 to (8 + tNameLen) of sRxBuf[pStream], "UTF-8") into tName
      put qsBEu32(byte (9 + tNameLen) to (12 + tNameLen) of sRxBuf[pStream]) into tHi
      put qsBEu32(byte (13 + tNameLen) to (16 + tNameLen) of sRxBuf[pStream]) into tLo
      put (tHi * 4294967296 + tLo) into tTotal
      if tTotal > kOnionMaxTotal then
         qsOnionRecvAbort pStream, "Refusing an oversized Tor transfer."
         exit qsOnionRecvData
      end if
      if sRxKey[pStream] is not empty and (tFlags bitAnd kFlagEnc) is 0 then
         qsOnionRecvAbort pStream, "This share was supposed to be encrypted but arrived unencrypted - do not trust it."
         exit qsOnionRecvData
      end if
      if (tFlags bitAnd kFlagEnc) is not 0 and sRxKey[pStream] is empty then
         qsOnionRecvAbort pStream, "This file is encrypted but the code had no passphrase - ask your friend to re-share."
         exit qsOnionRecvData
      end if
      put (tFlags bitAnd kFlagEnc) into sRxEnc[pStream]
      if tName is not empty then
         put qsSafeLeaf(tName) into sRxName[pStream]
      end if
      put tTotal into sRxTotal[pStream]
      put tTotal into sOnionXfers[pStream]["total"]
      put 0 into sRxGot[pStream]
      put qsTempEncPath() into sRxTmp[pStream]
      -- design 3.3: refuse up front a transfer this machine cannot hold, BEFORE the
      -- temp opens, rather than meet a full disk on a write halfway through
      put qsOnionDiskShortfall(tTotal, sRxEnc[pStream], sRxTmp[pStream], sRxSave[pStream]) into tShort
      if tShort is not empty then
         qsOnionRecvAbort pStream, tShort
         exit qsOnionRecvData
      end if
      open file sRxTmp[pStream] for binary write
      if the result is not empty then
         qsOnionRecvAbort pStream, "Could not open a temp file to receive into."
         exit qsOnionRecvData
      end if
      delete byte 1 to (16 + tNameLen) of sRxBuf[pStream]
      put "body" into sRxState[pStream]
      put "active" into sOnionXfers[pStream]["state"]
   end if
   repeat while sRxState[pStream] is "body"
      if the number of bytes in sRxBuf[pStream] < 4 then
         exit repeat
      end if
      put qsBEu32(byte 1 to 4 of sRxBuf[pStream]) into tLen
      if tLen is 0 then
         delete byte 1 to 4 of sRxBuf[pStream]
         put "done" into sRxState[pStream]
         exit repeat
      end if
      if tLen > kOnionChunk then
         qsOnionRecvAbort pStream, "Tor stream frame too large - aborting."
         exit qsOnionRecvData
      end if
      if the number of bytes in sRxBuf[pStream] < (4 + tLen) then
         exit repeat
      end if
      put byte 5 to (4 + tLen) of sRxBuf[pStream] into tPayload
      write tPayload to file sRxTmp[pStream]
      if the result is not empty then
         qsOnionRecvAbort pStream, "Could not write the received data to disk:" && the result
         exit qsOnionRecvData
      end if
      add tLen to sRxGot[pStream]
      put sRxGot[pStream] into sOnionXfers[pStream]["got"]
      delete byte 1 to (4 + tLen) of sRxBuf[pStream]
   end repeat
   -- belt and suspenders: finish on the byte count even if the terminator frame is
   -- lost or a close event races it, so a fully-received file is never discarded.
   if sRxState[pStream] is "body" and sRxGot[pStream] >= sRxTotal[pStream] then
      put "done" into sRxState[pStream]
   end if
   if sRxState[pStream] is "done" then
      qsOnionRecvFinish pStream
   end if
end qsOnionRecvData

-- Transfer complete: verify the byte count, decrypt or move into the save folder.
command qsOnionRecvFinish pStream
   local tSave, tOut, tErr, tErr2
   close file sRxTmp[pStream]
   if sRxGot[pStream] is not sRxTotal[pStream] then
      qsOnionRecvAbort pStream, "The transfer ended early (incomplete) - nothing was saved."
      exit qsOnionRecvFinish
   end if
   put sRxSave[pStream] into tSave
   put tSave & "/" & qsSafeLeaf(sRxName[pStream]) into tOut
   if sRxEnc[pStream] is not 0 then
      put qsDecryptFile(sRxTmp[pStream], tOut, sRxKey[pStream]) into tErr
      try
         if there is a file sRxTmp[pStream] then
            delete file sRxTmp[pStream]
         end if
      catch tErr2
      end try
      if tErr is not empty then
         put "error" into sOnionXfers[pStream]["state"]
         qsLog "Downloaded over Tor but could not unlock " & quote & sRxName[pStream] & quote & ":" && tErr
         qsOnionRecvClear pStream
         oxCloseStream pStream
         exit qsOnionRecvFinish
      end if
   else
      put qsMoveFile(sRxTmp[pStream], tOut) into tErr
      if tErr is not empty then
         put "error" into sOnionXfers[pStream]["state"]
         qsLog "Downloaded over Tor but could not save the file:" && tErr
         qsOnionRecvClear pStream
         oxCloseStream pStream
         exit qsOnionRecvFinish
      end if
   end if
   put "done" into sOnionXfers[pStream]["state"]
   qsLog "Received " & quote & sRxName[pStream] & quote & " over Tor into" && tSave & "."
   qsOnionRecvClear pStream
   oxCloseStream pStream
end qsOnionRecvFinish

command qsOnionRecvClear pStream
   put empty into sRxBuf[pStream]
   put empty into sRxState[pStream]
   put empty into sRxTmp[pStream]
   put empty into sRxName[pStream]
   put empty into sRxEnc[pStream]
   put empty into sRxTotal[pStream]
   put empty into sRxGot[pStream]
   put empty into sRxKey[pStream]
   put empty into sRxSave[pStream]
   put empty into sRxDeadline[pStream]
end qsOnionRecvClear

command qsOnionRecvAbort pStream, pMsg
   local tErr
   try
      close file sRxTmp[pStream]
   catch tErr
   end try
   if sRxTmp[pStream] is not empty then
      try
         if there is a file sRxTmp[pStream] then
            delete file sRxTmp[pStream]
         end if
      catch tErr
      end try
   end if
   put "error" into sOnionXfers[pStream]["state"]
   qsLog pMsg
   qsOnionRecvClear pStream
   oxCloseStream pStream
end qsOnionRecvAbort

-- Idle watchdog for a receive stream (also catches a dead peer that sends nothing).
command qsOnionRecvWatchdog pStream
   if sRxState[pStream] is empty or sRxState[pStream] is "done" then
      exit qsOnionRecvWatchdog
   end if
   if (the milliseconds - sRxDeadline[pStream]) > kOnionRecvTimeout then
      qsOnionRecvAbort pStream, "The private (Tor) download stalled - closing it. Try the code again."
      exit qsOnionRecvWatchdog
   end if
   send ("qsOnionRecvWatchdog " & pStream) to me in kOnionRecvTimeout milliseconds
end qsOnionRecvWatchdog

-- Move a finished plaintext temp to its real name (rename avoids a full read).
function qsMoveFile pSrc, pDst
   local tErr
   try
      if there is a file pDst then
         delete file pDst
      end if
      rename file pSrc to pDst
   catch tErr
      return tErr
   end try
   return ""
end qsMoveFile

-- Flip the "Serve as web download" checkbox (managed two-state; autoHilite off).
command qsToggleWeb
   if sWebServe is "true" then
      put "false" into sWebServe
      set the hilite of button "qsWebCheck" to false
   else
      put "true" into sWebServe
      set the hilite of button "qsWebCheck" to true
   end if
end qsToggleWeb

-- Flip the "Enable web editing" checkbox (managed two-state; autoHilite off). ON arms
-- the LAN-only editor from the edit password (a fresh Argon2id key + verifier); OFF
-- forgets the password and any live login session. Anything that would leave it half-on
-- (no SodiumXT, blank password, KDF error) reports and leaves the box unchecked.
command qsToggleEdit
   local tPass, tErr
   if sEditOn is "true" then
      qsEditDisable
      set the hilite of button "qsEditToggle" to false
      qsLog "Live web editing turned OFF."
      exit qsToggleEdit
   end if
   if not sCanEncrypt then
      set the hilite of button "qsEditToggle" to false
      qsLog "Live editing needs SodiumXT (org.openxtalk.library.sodium) for its password. Install it, then try again."
      exit qsToggleEdit
   end if
   put field "qsEditPass" into tPass
   if tPass is empty then
      set the hilite of button "qsEditToggle" to false
      qsLog "Type an edit password first, then tick 'Enable web editing'."
      exit qsToggleEdit
   end if
   put qsEditEnable(tPass) into tErr
   if tErr is not empty then
      set the hilite of button "qsEditToggle" to false
      qsLog tErr
      exit qsToggleEdit
   end if
   set the hilite of button "qsEditToggle" to true
   qsLog "Live web editing is ON (LAN devices only)."
   qsEditShowLink
end qsToggleEdit

command qsCopyWebLink
   if field "qsWebLink" is empty then
      qsLog "No web link yet - share a plaintext file over Tor with 'Serve as web download' ticked."
      exit qsCopyWebLink
   end if
   set the clipboardData["text"] to field "qsWebLink"
   qsLog "Web link copied. Anyone with Tor Browser can open it to download."
end qsCopyWebLink

-- Shown to a browser when the sender did NOT tick 'Serve as web download'.
function qsHtmlDisabled
   return (qsFsPageTop("Not available") & qsFsIconSprite() & \
      "<main class='card'><header class='hd'><svg class='fi' style='color:#e8a317'><use href='#i-warn'/></svg>" & \
      "<h1>Web download is off</h1></header><div class='msg'>The sender shared this file for the app only. " & \
      "Ask them for the share code, or to tick 'Serve as web download'.</div></main>" & qsFsPageBottom())
end qsHtmlDisabled

command qsLog pMsg
   if there is no field "qsLog" then
      exit qsLog
   end if
   put the time & "  " & pMsg & return after field "qsLog"
   if the number of lines of field "qsLog" > 200 then
      delete line 1 to (the number of lines of field "qsLog" - 200) of field "qsLog"
   end if
   set the vScroll of field "qsLog" to the formattedHeight of field "qsLog"
end qsLog

-- ---- the boot self-check ------------------------------------------------------
-- The plumbing is CARRIED (master: tools/demo-selfcheck.livecodescript; gate:
-- tools/check-demo-selfcheck-drift.py). What this file owns is the list of
-- assertions below - what is true about THIS demo at boot.
-- ==== DEMO SELF-CHECK v1 BEGIN (verbatim copy; master: tools/demo-selfcheck.livecodescript; gate: tools/check-demo-selfcheck-drift.py) ====
-- The sentinel is a CONSTANT so the probe compares against one spelling; a
-- literal repeated at the write and the read is a check that can pass while
-- disagreeing with itself.
constant kScProbe = "self-check: delayed write reached the status line"
local sScLines          -- the whole block, kept so a Copy button has something
local sScPassed, sScFailed, sScSkipped
local sScLogField       -- the adopting demo's own log field, set by scBegin

command scBegin pLogField
   put pLogField into sScLogField
   put empty into sScLines
   put 0 into sScPassed
   put 0 into sScFailed
   put 0 into sScSkipped
   scLine "== boot self-check (nothing is hosted, connected, or bound) =="
end scBegin

-- Each line is LOGGED as it is made, not accumulated and flushed at the end.
-- The first draft did both - a flush after the synchronous half and another
-- after the probe - which printed every synchronous line twice.
command scLine pText
   put pText & return after sScLines
   -- pin the stack: scFinish reaches here from a `send ... in` tick, and the
   -- field is named unqualified (OXT-ENGINE-NOTES 5.3)
   set the defaultStack to the short name of this stack
   if sScLogField is empty or there is no field sScLogField then
      exit scLine
   end if
   put pText & return after field sScLogField
   set the vscroll of field sScLogField to the formattedHeight of field sScLogField
end scLine

command scAssert pName, pOk
   if pOk then
      add 1 to sScPassed
      scLine "PASS  " & pName
   else
      add 1 to sScFailed
      scLine "FAIL  " & pName
   end if
end scAssert

-- SKIP, never FAIL, for an absent extension: a missing member is an
-- environment, and only a present-and-broken member is a defect.
command scSkip pName, pReason
   add 1 to sScSkipped
   scLine "SKIP  " & pName & " (" & pReason & ")"
end scSkip

-- An empty value prints as nothing, which reads as a missing check rather than
-- an answer of empty; every observed value in a self-check goes through here.
-- This is the playLoudness lesson (OXT-ENGINE-NOTES 5.4) as a helper: a check
-- that reports only its own name costs a whole engine pass to diagnose.
function scShow pValue
   if pValue is empty then
      return "empty"
   end if
   return pValue
end scShow

-- Returns the comma-list of control names in pList that do not exist, or empty.
-- The adopter passes EVERY control name its own script references, derived from
-- the source rather than hand-picked: a missing control is not cosmetic, it is
-- the "Chunk: error in object expression" class, and finding it at boot beats
-- finding it when somebody clicks.
function scMissing pList
   local tName, tMissing, tC, tFound
   set the defaultStack to the short name of this stack
   repeat for each item tName in pList
      -- ALL FOUR CONTROL TYPES. The kit builds fields (uiLabel/uiWrap/uiCap/
      -- uiSection/uiInput/uiArea/uiTable), buttons (uiButton/uiCheckbox) AND
      -- GRAPHICS (uiGfx/uiPanel/uiPill). The first version of this asked only
      -- about fields and buttons, so every uiPill a demo builds - the Tor
      -- pills in both Quick Shares, for one - reported as a missing control on
      -- a stack where it exists.
      --
      -- AND IMAGES (2026-08-31), for the same reason one step further out. A
      -- demo may build a control the KIT does not: coinxt's wallet paints a
      -- QR into an image, which is the only way a BMP this family builds
      -- becomes something a phone can read. Registered and built, it reported
      -- as missing - found by coinxt/tools/check-wallet-boot.py, which boots
      -- the stack headlessly, so this one cost no engine time. The lesson is
      -- the one this block already carries twice: the list of types a demo
      -- can build is not the list of types the KIT builds.
      --
      -- AND EVERY CARD (2026-08-29). Unqualified `there is a field X` answers
      -- for the CURRENT card only (engine notes 5.6) - OBSERVED when
      -- riptide's five-card boot reported all 63 off-card controls missing
      -- from a stack where every one existed. A single-card demo walks its
      -- one card here, exactly the old behaviour.
      put false into tFound
      repeat with tC = 1 to the number of cards of this stack
         if there is a field tName of card tC \
               or there is a button tName of card tC \
               or there is a graphic tName of card tC \
               or there is an image tName of card tC then
            put true into tFound
            exit repeat
         end if
      end repeat
      if not tFound then
         put tName & comma after tMissing
      end if
   end repeat
   if tMissing is empty then
      return empty
   end if
   return char 1 to -2 of tMissing
end scMissing

-- Call LAST in <pfx>ScRun. It arms the probe below; 400ms lands it before the
-- usual 800ms dashboard tick, so nothing races for the status line.
--
-- SAY THAT THE REPORT IS UNFINISHED, for the reason the suite harness carries a
-- RUN NOT FINISHED trailer: a report that simply stops reads exactly like a
-- report that ended, and the difference cost that harness a round trip on
-- 2026-08-19. One line is cheaper than the ambiguity.
command scArmProbe
   scLine "      ...one delayed-write check still to come; the count line " \
         & "below it is the end of the block"
   send "scTickProbe" to me in 400 milliseconds
end scArmProbe

-- THE ONE CHECK THAT NEEDS A TIMER.
--
-- OXT-ENGINE-NOTES 5.3 says an unqualified control reference inside a delayed
-- handler resolves against THE DEFAULTSTACK, not the stack whose script is
-- running - and that entry is classed DOCUMENTED, not OBSERVED, because this
-- tree has never actually watched the unpinned form fail. It also names the run
-- that would settle it: open a second stack in front and let a `send ... in`
-- handler write an unqualified field.
--
-- So this probe READS the defaultStack before pinning and PRINTS what it found.
-- On an ordinary run that line is context. On a run with another window in front
-- it is the measurement 5.3 is missing, taken for free and at no risk, because
-- the pin lands immediately afterwards and the write is verified.
command scTickProbe
   local tWas, tPrev, tPrevColor, tGot, tErr
   put the defaultStack into tWas
   set the defaultStack to the short name of this stack
   if there is no field "uiStatus" then
      scSkip "a delayed handler writes the status line", "the chrome is not built"
      scFinish
      exit scTickProbe
   end if
   -- RESTORE THE COLOUR TOO, not just the text. uiStatus takes a KIND, and
   -- handing it back "ok" would repaint a "bad" line green - so a stack whose
   -- extension is missing would end this probe claiming to be fine.
   put field "uiStatus" into tPrev
   put the foregroundColor of field "uiStatus" into tPrevColor
   try
      uiStatus kScProbe, empty
      put field "uiStatus" into tGot
   catch tErr
      put "THREW:" && tErr into tGot
   end try
   uiStatus tPrev, empty
   set the foregroundColor of field "uiStatus" to tPrevColor
   scAssert "a delayed handler writes the status line " \
         & "(defaultStack on entry: " & scShow(tWas) & ")", (tGot is kScProbe)
   scFinish
end scTickProbe

command scFinish
   scLine "      " & sScPassed & " passed, " & sScFailed & " failed, " \
         & sScSkipped & " skipped - select this block and copy it into the " \
         & "OXT pass record"
   if sScFailed is 0 then
      scLine "      boot self-check GREEN (this is the single-machine claim; " \
            & "the live legs are the runbook's)"
      exit scFinish
   end if
   scLine "      boot self-check has FAILURES above - report them before " \
         & "running any live leg"
   -- ONLY ON FAILURE does this touch the status line, and the asymmetry is
   -- deliberate. Green, the demo's own "Ready ..." line is the more useful
   -- thing to be reading and the detail is in the log a few lines up. Red, the
   -- log may be on a tab nobody has clicked - so the one surface a person is
   -- certainly looking at has to say so. Fail loud, pass quiet.
   uiStatus "Boot self-check: " & sScFailed & " FAILED (see the log)", "bad"
end scFinish
-- ==== DEMO SELF-CHECK v1 END ====

-- Every control name this script names OR builds, derived from the source
-- rather than hand-picked. Both halves are needed: the first draft matched
-- only `field "x"` references and missed five of datachannel-loopback's eight,
-- because that demo reaches its two logs through a variable. A missing control
-- is not cosmetic - it is the "Chunk: error in object expression" class, found
-- at boot instead of when somebody clicks.
constant kQsScControls = "qsCode,qsCodeCap,qsCopy,qsDrop,qsEditHint,qsEditPass,qsEditPassCap,qsEditToggle,qsGet,qsLog,qsRecvCap,qsRecvCode,qsRecvPass,qsRecvPassCap,qsRecvSec,qsSendPass,qsSendPassCap,qsSharing,qsTagline,qsTorPill,qsTorToggle,qsWebCheck,qsWebCopy,qsWebLink,qsWebShareToggle,qsXferHead,qsXferSec,qsXfers,uiStatus,uiTitle"

command qsScRun
   local tMissing, tPort, tErr
   scBegin "qsLog"
   put scMissing(kQsScControls) into tMissing
   scAssert "all 30 controls this script names exist (missing: " \
         & scShow(tMissing) & ")", (tMissing is empty)
   scAssert "nothing shared yet (sShareCode is " & scShow(sShareCode) & ")", \
         (sShareCode is empty)

   if sSession is empty or sSession is 0 then
      scSkip "the torrentxt session surface", "no session - the extension is absent, or another TorrentXT stack " \
            & "holds THE session (runbook trap 5.1)"
   else
      put btListenPort(sSession) into tPort
      scAssert "the session is listening (handle " & scShow(sSession) \
            & ", port " & scShow(tPort) & ")", (tPort > 0)
      put btLastError() into tErr
      scAssert "btLastError is empty after a clean boot (" & scShow(tErr) & ")", \
            (tErr is empty)
      scAssert "the poll and repaint loops are armed", (sPolling is "true")
   end if

   -- The optional layers REPORT rather than assert: a build without SodiumXT
   -- shares in the clear and a build without OnionXT has no Tor toggle, and
   -- both are smaller demos rather than broken ones. Printing which is which
   -- is what makes a pasted result readable a week later.
   scLine "      optional layers: passphrase lock " & scShow(sCanEncrypt) \
         & ", OnionXT (Model C) " & scShow(sHasOnion)
   scArmProbe
end qsScRun
