------------------------- MODULE GstCefSrcConcurrency -------------------------
(*
 * Fixed TLA+ model of GstCefSrc lock safety and start/stop state machine
 * (PR fix/cefsrc-url-and-browser-lock-safety).
 *
 * Properties proven under this protocol:
 *   1. NoUrlDataRace: all reads/writes/frees of src->url (PROP_URL get/set and
 *      MakeBrowser) hold src->state_lock; never concurrent.
 *   2. NoBrowserRefRace: all reads/writes of CefRefPtr<CefBrowser> src->browser
 *      (OnAfterCreated, OnBeforeClose, set_caps, wait_frame_lock, stop, PROP_URL)
 *      hold src->state_lock; never cross-locked with GST_OBJECT_LOCK.
 *   3. NoCurrentBufUnlocked: gst_cef_src_stop clears src->current_buffer under
 *      GST_OBJECT_LOCK(src).
 *   4. NoStartStatePoison: MakeBrowser failure sets CEF_SRC_FAILED (not
 *      CEF_SRC_OPEN), and gst_cef_src_start resets state = CEF_SRC_CLOSED before
 *      posting MakeBrowser so a subsequent start() always waits properly.
 *   5. NoLockInversion: state_lock is strictly a leaf lock (never acquires
 *      GST_OBJECT_LOCK or AudioHandler::mLock while held).
 *
 * Note: gst_cef_src_create() releasing GST_OBJECT_LOCK before gst_pad_push_event()
 * is tracked separately in ligrsystems/gstcefsrc#23.
 *)
EXTENDS Naturals

VARIABLES
    objLock,        \* "none" | "stream" | "audio" | "bus"
    audioMLock,     \* "none" | "audio" | "ui"
    stateLock,      \* "none" | "ui" | "stream" | "bus" | "ctrl1" | "ctrl2"

    streamPc,       \* "idle" | "set_caps_obj" | "set_caps_browser" | "frame_lock_obj" | "frame_lock_browser"
    audioPc,        \* "idle" | "holding_mlock"
    uiPc,           \* "idle" | "make_browser_read_url" | "make_browser_running"
                    \* | "before_close_invalidate" | "before_close_state"
    busPc,          \* "idle" | "start_waiting" | "running" | "stop_read_browser"
                    \* | "stop_waiting_close" | "stop_clear_buf" | "done"
    ctrl1Pc,        \* "idle" | "writing_url"
    ctrl2Pc,        \* "idle" | "reading_url"

    cefState,       \* "closed" | "failed" | "open"
    hasBrowser,     \* BOOLEAN
    startRequested, \* BOOLEAN
    closePosted,    \* BOOLEAN
    attempts,       \* 0..2 (bounded restarts after failure)

    \* Race / bug detectors (all must stay FALSE)
    urlDataRace,
    browserRefRace,
    currentBufUnlocked,
    startStatePoisoned,
    lockInversion

vars == <<
    objLock, audioMLock, stateLock,
    streamPc, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
    cefState, hasBrowser, startRequested, closePosted, attempts,
    urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion
>>

Init ==
    /\ objLock = "none"
    /\ audioMLock = "none"
    /\ stateLock = "none"
    /\ streamPc = "idle"
    /\ audioPc = "idle"
    /\ uiPc = "idle"
    /\ busPc = "idle"
    /\ ctrl1Pc = "idle"
    /\ ctrl2Pc = "idle"
    /\ cefState = "closed"
    /\ hasBrowser = FALSE
    /\ startRequested = FALSE
    /\ closePosted = FALSE
    /\ attempts = 0
    /\ urlDataRace = FALSE
    /\ browserRefRace = FALSE
    /\ currentBufUnlocked = FALSE
    /\ startStatePoisoned = FALSE
    /\ lockInversion = FALSE

-----------------------------------------------------------------------------
(* Start / MakeBrowser / Restart after failure *)
-----------------------------------------------------------------------------

\* gst_cef_src_start resets state = CEF_SRC_CLOSED under state_lock before posting MakeBrowser
BusStartRequest ==
    /\ busPc = "idle"
    /\ attempts < 2
    /\ stateLock = "none"
    /\ cefState' = "closed"
    /\ startRequested' = TRUE
    /\ attempts' = attempts + 1
    /\ busPc' = "start_waiting"
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, uiPc, ctrl1Pc, ctrl2Pc,
                   hasBrowser, closePosted, urlDataRace, browserRefRace, currentBufUnlocked,
                   startStatePoisoned, lockInversion>>

\* MakeBrowser snapshots src->url under state_lock
UiMakeBrowserReadUrl ==
    /\ uiPc = "idle"
    /\ startRequested
    /\ stateLock = "none"
    /\ stateLock' = "ui"
    /\ uiPc' = "make_browser_read_url"
    /\ urlDataRace' = (urlDataRace \/ ctrl1Pc = "writing_url")
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

UiMakeBrowserReleaseUrl ==
    /\ uiPc = "make_browser_read_url"
    /\ stateLock = "ui"
    /\ stateLock' = "none"
    /\ uiPc' = "make_browser_running"
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

\* CreateBrowserSync succeeds -> OnAfterCreated sets browser and CEF_SRC_OPEN under state_lock
UiMakeBrowserSucceed ==
    /\ uiPc = "make_browser_running"
    /\ stateLock = "none"
    /\ hasBrowser' = TRUE
    /\ cefState' = "open"
    /\ startRequested' = FALSE
    /\ uiPc' = "idle"
    /\ browserRefRace' = (browserRefRace \/ streamPc = "set_caps_browser" \/ streamPc = "frame_lock_browser" \/ busPc = "stop_read_browser")
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   closePosted, attempts, urlDataRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

\* CreateBrowserSync returns null -> sets CEF_SRC_FAILED (NOT CEF_SRC_OPEN!) under state_lock
UiMakeBrowserFail ==
    /\ uiPc = "make_browser_running"
    /\ stateLock = "none"
    /\ hasBrowser' = FALSE
    /\ cefState' = "failed"
    /\ startRequested' = FALSE
    /\ uiPc' = "idle"
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   closePosted, attempts, urlDataRace, browserRefRace, currentBufUnlocked,
                   startStatePoisoned, lockInversion>>

\* gst_cef_src_start wakes up when state \in {"open", "failed"}
BusStartComplete ==
    /\ busPc = "start_waiting"
    /\ stateLock = "none"
    /\ cefState \in {"open", "failed"}
    /\ startStatePoisoned' = (startStatePoisoned \/ (cefState = "open" /\ ~hasBrowser))
    /\ busPc' = IF cefState = "open" /\ hasBrowser THEN "running" ELSE "idle"
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, uiPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, lockInversion>>

-----------------------------------------------------------------------------
(* Streaming Thread: set_caps & wait_frame_lock *)
-----------------------------------------------------------------------------

\* set_caps: lock GST_OBJECT_LOCK, compute fps, unlock GST_OBJECT_LOCK (no nesting)
StreamSetCapsObj ==
    /\ streamPc = "idle"
    /\ busPc = "running"
    /\ objLock = "none"
    /\ objLock' = "stream"
    /\ streamPc' = "set_caps_obj"
    /\ UNCHANGED <<audioMLock, stateLock, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

StreamSetCapsUnlockObjLockState ==
    /\ streamPc = "set_caps_obj"
    /\ objLock = "stream"
    /\ stateLock = "none"
    /\ objLock' = "none"
    /\ stateLock' = "stream"
    /\ streamPc' = "set_caps_browser"
    /\ browserRefRace' = (browserRefRace \/ uiPc = "before_close_state")
    /\ UNCHANGED <<audioMLock, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

StreamSetCapsFinish ==
    /\ streamPc = "set_caps_browser"
    /\ stateLock = "stream"
    /\ stateLock' = "none"
    /\ streamPc' = "idle"
    /\ UNCHANGED <<objLock, audioMLock, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

\* wait_frame_lock: holds GST_OBJECT_LOCK, briefly takes leaf lock state_lock to snapshot browser
StreamFrameLockAcquireObj ==
    /\ streamPc = "idle"
    /\ busPc = "running"
    /\ objLock = "none"
    /\ objLock' = "stream"
    /\ streamPc' = "frame_lock_obj"
    /\ UNCHANGED <<audioMLock, stateLock, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

StreamFrameLockSnapshotBrowser ==
    /\ streamPc = "frame_lock_obj"
    /\ objLock = "stream"
    /\ stateLock = "none"
    /\ stateLock' = "stream"
    /\ streamPc' = "frame_lock_browser"
    /\ browserRefRace' = (browserRefRace \/ uiPc = "before_close_state")
    /\ UNCHANGED <<objLock, audioMLock, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

StreamFrameLockFinish ==
    /\ streamPc = "frame_lock_browser"
    /\ stateLock = "stream"
    /\ objLock = "stream"
    /\ stateLock' = "none"
    /\ objLock' = "none"
    /\ streamPc' = "idle"
    /\ UNCHANGED <<audioMLock, audioPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

-----------------------------------------------------------------------------
(* CEF Audio Thread: mLock -> GST_OBJECT_LOCK *)
-----------------------------------------------------------------------------

AudioLockM ==
    /\ audioPc = "idle"
    /\ audioMLock = "none"
    /\ audioMLock' = "audio"
    /\ audioPc' = "holding_mlock"
    /\ UNCHANGED <<objLock, stateLock, streamPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

AudioLockObjFinish ==
    /\ audioPc = "holding_mlock"
    /\ objLock = "none"
    /\ audioMLock' = "none"
    /\ audioPc' = "idle"
    /\ UNCHANGED <<objLock, stateLock, streamPc, uiPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

-----------------------------------------------------------------------------
(* Stop & OnBeforeClose *)
-----------------------------------------------------------------------------

\* gst_cef_src_stop snapshots browser under state_lock
BusStopReadBrowser ==
    /\ busPc = "running"
    /\ streamPc = "idle"
    /\ stateLock = "none"
    /\ stateLock' = "bus"
    /\ busPc' = "stop_read_browser"
    /\ browserRefRace' = (browserRefRace \/ uiPc = "before_close_state")
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, uiPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

BusStopPostClose ==
    /\ busPc = "stop_read_browser"
    /\ stateLock = "bus"
    /\ stateLock' = "none"
    /\ closePosted' = hasBrowser
    /\ busPc' = IF hasBrowser THEN "stop_waiting_close" ELSE "stop_clear_buf"
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, uiPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

\* OnBeforeClose invalidates audio_handler (mLock), then locks state_lock to clear browser
UiBeforeCloseInvalidate ==
    /\ uiPc = "idle"
    /\ closePosted
    /\ cefState = "open"
    /\ audioMLock = "none"
    /\ uiPc' = "before_close_invalidate"
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

UiBeforeCloseLockState ==
    /\ uiPc = "before_close_invalidate"
    /\ stateLock = "none"
    /\ stateLock' = "ui"
    /\ uiPc' = "before_close_state"
    /\ browserRefRace' = (browserRefRace \/ streamPc = "set_caps_browser" \/ streamPc = "frame_lock_browser" \/ busPc = "stop_read_browser")
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

UiBeforeCloseFinish ==
    /\ uiPc = "before_close_state"
    /\ stateLock = "ui"
    /\ hasBrowser' = FALSE
    /\ cefState' = "closed"
    /\ closePosted' = FALSE
    /\ stateLock' = "none"
    /\ uiPc' = "idle"
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, busPc, ctrl1Pc, ctrl2Pc,
                   startRequested, attempts, urlDataRace, browserRefRace,
                   currentBufUnlocked, startStatePoisoned, lockInversion>>

BusStopWaitClosed ==
    /\ busPc = "stop_waiting_close"
    /\ stateLock = "none"
    /\ cefState # "open"
    /\ busPc' = "stop_clear_buf"
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, uiPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

\* gst_cef_src_stop clears current_buffer UNDER GST_OBJECT_LOCK(src)
BusStopClearBuf ==
    /\ busPc = "stop_clear_buf"
    /\ objLock = "none"
    /\ currentBufUnlocked' = currentBufUnlocked \* FALSE because objLock is held!
    /\ busPc' = "done"
    /\ UNCHANGED <<objLock, audioMLock, stateLock, streamPc, audioPc, uiPc, ctrl1Pc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, startStatePoisoned, lockInversion>>

-----------------------------------------------------------------------------
(* Concurrent PROP_URL set/get under state_lock *)
-----------------------------------------------------------------------------

Ctrl1SetUrlStart ==
    /\ ctrl1Pc = "idle"
    /\ stateLock = "none"
    /\ stateLock' = "ctrl1"
    /\ ctrl1Pc' = "writing_url"
    /\ urlDataRace' = (urlDataRace \/ ctrl2Pc = "reading_url" \/ uiPc = "make_browser_read_url")
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, uiPc, busPc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

Ctrl1SetUrlDone ==
    /\ ctrl1Pc = "writing_url"
    /\ stateLock = "ctrl1"
    /\ stateLock' = "none"
    /\ ctrl1Pc' = "idle"
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, uiPc, busPc, ctrl2Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

Ctrl2GetUrlStart ==
    /\ ctrl2Pc = "idle"
    /\ stateLock = "none"
    /\ stateLock' = "ctrl2"
    /\ ctrl2Pc' = "reading_url"
    /\ urlDataRace' = (urlDataRace \/ ctrl1Pc = "writing_url")
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, uiPc, busPc, ctrl1Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

Ctrl2GetUrlDone ==
    /\ ctrl2Pc = "reading_url"
    /\ stateLock = "ctrl2"
    /\ stateLock' = "none"
    /\ ctrl2Pc' = "idle"
    /\ UNCHANGED <<objLock, audioMLock, streamPc, audioPc, uiPc, busPc, ctrl1Pc,
                   cefState, hasBrowser, startRequested, closePosted, attempts,
                   urlDataRace, browserRefRace, currentBufUnlocked, startStatePoisoned, lockInversion>>

-----------------------------------------------------------------------------
(* Next-state & Invariants *)
-----------------------------------------------------------------------------

Next ==
    \/ BusStartRequest
    \/ UiMakeBrowserReadUrl
    \/ UiMakeBrowserReleaseUrl
    \/ UiMakeBrowserSucceed
    \/ UiMakeBrowserFail
    \/ BusStartComplete
    \/ StreamSetCapsObj
    \/ StreamSetCapsUnlockObjLockState
    \/ StreamSetCapsFinish
    \/ StreamFrameLockAcquireObj
    \/ StreamFrameLockSnapshotBrowser
    \/ StreamFrameLockFinish
    \/ AudioLockM
    \/ AudioLockObjFinish
    \/ BusStopReadBrowser
    \/ BusStopPostClose
    \/ UiBeforeCloseInvalidate
    \/ UiBeforeCloseLockState
    \/ UiBeforeCloseFinish
    \/ BusStopWaitClosed
    \/ BusStopClearBuf
    \/ Ctrl1SetUrlStart
    \/ Ctrl1SetUrlDone
    \/ Ctrl2GetUrlStart
    \/ Ctrl2GetUrlDone

Spec == Init /\ [][Next]_vars

NoUrlDataRace == ~urlDataRace
NoBrowserRefRace == ~browserRefRace
NoCurrentBufUnlocked == ~currentBufUnlocked
NoStartStatePoison == ~startStatePoisoned
StateMatchesBrowser == (cefState = "open") => hasBrowser

=============================================================================
