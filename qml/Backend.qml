import QtQuick 2.0
import io.thp.pyotherside 1.5
import "logic.js" as Logic

// Non-visual wrapper around the Python module. All calls are async and run off
// the UI thread (PyOtherSide worker), which is what we want for yt-dlp subprocess
// calls that take a few seconds.
Item {
    id: backend

    // True once we've confirmed a working yt-dlp is present.
    property bool ready: false
    property bool pyReady: false         // youfish (engine) imported and callable
    property bool fastLaneReady: false   // pyFast (the playback lane) imported and callable
    property bool trackLaneReady: false  // pyTrack (per-track-start small calls) imported and callable
    property bool ytmReady: false        // ytm (YouTube Music metadata) imported and callable
    property string ytdlpVersion: ""
    // The device's /etc/hw-release (NAME, ID, MER_HA_DEVICE, ...); {} until read.
    property var hwRelease: ({})
    property bool updating: false
    property bool installing: false      // downloading yt-dlp into the app data dir
    property real installPct: -1
    // Fast resolve: run yt-dlp IN-PROCESS (imported zipapp) for the token-free hot resolve —
    // removes the ~1.3s per-track spawn tax. Not a setting — automatic wherever the device
    // python can run it (see fastResolvePythonOk); the binary stays the fallback.
    property bool fastResolveInstalled: false// the importable yt-dlp zipapp is present
    property string fastResolveVersion: ""   // installed zipapp version
    property bool fastResolveInstalling: false
    property real fastResolvePct: -1
    property string fastResolveStatusMsg: ""
    property bool fastResolvePythonOk: true  // device python new enough for the zipapp (>=3.10)
    property string fastResolvePythonVersion: ""  // the device python, for the why-not text
    property bool denoInstalling: false  // downloading Deno (the PO provider's runtime) into bin/
    property real denoPct: -1
    property string denoStatusMsg: ""
    property string playerClient: ""     // yt-dlp youtube player_client ("" = auto)
    property string ytdlpChannel: "stable" // yt-dlp update channel: "stable" | "nightly"
    property string innertubeVersion: ""   // live WEB_REMIX client version (self-healing identity)
    property bool innertubeLive: false     // true once auto-detected from the site (else default)
    property bool homeBackdrop: true     // blurred now-playing art behind the home carousels
    property bool eqEnabled: false       // 10-band equalizer on/off
    property var  eqBands: [0,0,0,0,0,0,0,0,0,0]  // per-band gain (dB), applied by the C++ player
    property real boostGain: 1.0         // volume boost (linear, 1.0 = none) above system max
    property bool normalizeVolume: false // even out per-track loudness (YouTube loudnessDb → gain)
    property real normMaxBoostDb: 12.0   // ceiling on normalization boost (0 = attenuate-only)
    property bool autoplay: true         // keep playing related songs (radio) when the queue ends
    property bool skipDisliked: false    // auto-skip disliked songs during autoplay
    property bool trackBanner: false     // pop-up with title + artist when a song starts in the background
    property var  dislikedIds: []        // videoIds you've disliked (for skip-disliked)
    property var downloads: []           // completed downloads [{id,title,kind,path}]

    // SponsorBlock: skip community-marked segments. sbActions maps a category → "skip" (auto) or
    // "manual" (tap-to-skip button); an absent category is off. Applied client-side by the player.
    property bool sponsorBlock: true
    property var  sbActions: ({"sponsor": "skip", "selfpromo": "skip", "interaction": "skip"})

    // PO-token provider (bgutil) — opt-in, user-installed Deno sidecar (see SettingsPage).
    property bool potInstalled: false
    property bool potEnabled: false      // installed AND switched on → used by yt-dlp
    property bool potDeno: false         // a Deno runtime is present (required to install/run)
    property bool potRunning: false      // the token server is currently listening
    property bool potInstalling: false   // clone + deno install in progress
    property string potStatusMsg: ""     // latest setup progress / result line
    property string potTag: ""           // pinned provider version
    property bool potResponding: false   // server actually ANSWERS HTTP → "working" (vs just port-open)
    property string potServerVersion: "" // version the running provider reports (from its /ping)
    property string potLastError: ""     // why the provider last failed to start / respond (diagnostics)
    property string potDenoPath: ""      // where Deno was found ("" = not found)
    property bool potDenoManaged: false  // the Deno in use is OUR downloaded copy → we can update it
    property bool arm32: false           // 32-bit ARM userland: no Deno/PO-token provider, stable yt-dlp only

    // Download folder — where downloaded tracks are written. downloadDir is the configured value
    // ("" = the app's own folder); downloadDirEffective is the absolute path actually in use.
    property string downloadDir: ""
    property string downloadDirEffective: ""

    // --- YouTube Music (ytm.py) account/login state ---
    property bool ytmLoggedIn: false     // signed in → personalized home + library
    property bool ytmLoginActive: false  // a device-login flow is in progress
    property string ytmLoginCode: ""     // the code the user types at google.com/device
    property string ytmLoginUrl: ""      // where to type it
    property string ytmLoginMsg: ""      // latest login status / error line
    // Authoritative session state from verifySession: "" = never signed in, "live" = Google accepts
    // it, "expired" = credentials stored but rejected (needs re-import). Drives the visual indicator.
    property string ytmSessionState: ""
    property string ytmAccount: ""       // signed-in account name (from the last successful verify)
    // Account/channel selector: the logins + channels (incl. brand accounts) in the imported
    // session, and the display name of the one currently in use.
    property var ytmAccounts: []         // [{name,handle,thumb,authuser,page_id,datasync_id,selected}]
    property string ytmSelectedName: ""  // display name of the selected identity ("" = default)

    // forId = the video id the result is for, so a late answer for a track the user already
    // moved off can be dropped instead of playing (or skipping) the wrong one.
    signal resolved(var info, string forId)
    signal resolveError(string message, string forId)
    signal updateFinished(bool ok, string message)
    signal downloadProgress(string videoId, string kind, real percent)
    signal downloadFinished(string videoId, string kind, bool ok, string message)

    // --- YouTube Music results (from ytm.py) ---
    signal musicResults(var items)
    signal musicError(string message)
    signal musicHomeLoaded(var shelves, bool loggedIn)
    signal ytmLoginFinished(bool ok, string message)

    function resolve(videoId) {
        // The engine is audio-only, so no flags: one yt-dlp pass on the common path.
        // Ride the fast lane: the main worker's queue serializes every py/ytm call, so a slow
        // browse/home fetch (or a dammed background job) would make a track tap wait its turn.
        var lane = backend.fastLaneReady ? pyFast : py
        lane.call("youfish.resolve", [videoId], function(res) {
            if (res && res.ok) backend.resolved(res.info, videoId)
            else backend.resolveError(res ? res.error : qsTr("resolve failed"), videoId)
        })
    }

    // Warm the NEXT track's stream info while the current one plays. prefetch_resolve returns
    // instantly and resolves on a PYTHON background thread into the engine's resolve cache — so
    // the eventual resolve() is a cache hit AND the shared PyOtherSide worker never blocks on a
    // multi-second prefetch (a py.call'd resolve would queue every UI call behind it).
    function prefetchResolve(videoId) {
        // Python-side it returns instantly (work moves to a python thread), but the CALL still
        // queues — behind a busy main worker the warm-up would fire late. Fast lane.
        var lane = backend.fastLaneReady ? pyFast : py
        lane.call("youfish.prefetch_resolve", [videoId], function() {})
    }

    // Free the proxy's download streams for a track we've moved away from (skip/advance). The
    // idle reaper would get there anyway; this just stops the bandwidth immediately.
    function releasePlayback(videoId) {
        if (!videoId) return
        var lane = backend.trackLaneReady ? pyTrack : py     // per-track-start call: own lane
        lane.call("youfish.release_playback", [videoId], function() {})
    }

    // What a pasted link without an id (an @handle) opens → caller callback ({ok, target, …}).
    function musicResolveLink(url, callback) {
        py.call("ytm.resolve_link", [url], function(res) { callback(res || {}) })
    }

    // Song radio (autoplay continuation) for a videoId → caller callback.
    function musicRadio(videoId, callback) {
        py.call("ytm.get_radio", [videoId, 25], function(res) { callback(res || {}) })
    }

    // Lyrics (LRCLIB) for a track → caller callback ({ok, synced:[{t,line}], plain, ...}).
    // Checks the offline cache first (saved alongside a download), so a downloaded track shows
    // synced lyrics with no network; falls back to a live fetch otherwise.
    function musicLyrics(videoId, title, artist, durationSec, callback) {
        py.call("ytm.cached_lyrics", [videoId || ""], function(hit) {
            if (hit && hit.ok) { callback(hit); return }
            py.call("ytm.get_lyrics", [title || "", artist || "", durationSec || 0],
                    function(res) { callback(res || {}) })
        })
    }
    // Fetch + store a track's lyrics for offline use (fired when its audio download completes).
    function musicCacheLyrics(videoId, title, artist, durationSec) {
        if (!videoId) return
        py.call("ytm.cache_lyrics",
                [videoId, title || "", artist || "", durationSec || 0], function() {})
    }

    // --- YouTube Music: search / home / account (ytm.py) ---

    // Combined music search — songs + artists + albums + playlists (works logged out).
    // Emits musicResults / musicError.
    function musicSearch(query) {
        if (!query) return
        py.call("ytm.search", [query, 40], function(res) {
            // error first: an empty items array is truthy, which would hide {items: [], error}
            var r = Logic.searchOutcome(res)
            if (r.items) backend.musicResults(r.items)
            else backend.musicError(r.error || qsTr("search failed"))
        })
    }

    // Home shelves — personalized when signed in, generic otherwise. Emits musicHomeLoaded.
    function musicHome() {
        py.call("ytm.get_home", [], function(res) {
            if (!res) { backend.musicError(qsTr("couldn't load home")); return }
            backend.ytmLoggedIn = !!res.logged_in
            backend.musicHomeLoaded(res.shelves || [], !!res.logged_in)
        })
    }

    // The last-cached home shelves (instant, from disk) → caller callback, for an immediate
    // render on launch while musicHome() refreshes in the background.
    function musicHomeCached(callback) {
        py.call("ytm.cached_home", [], function(res) { callback(res || { shelves: [] }) })
    }

    // Like / Dislike / clear a song's rating (requires sign-in). rating: LIKE|DISLIKE|INDIFFERENT.
    function musicRate(videoId, rating) {
        if (!videoId) return
        py.call("ytm.rate_song", [videoId, rating], function() { backend.loadDisliked() })
    }

    function ytmAccountStatus() {
        py.call("ytm.account_status", [], function(res) {
            if (res) backend.ytmLoggedIn = !!res.logged_in
        })
    }

    // Authoritative sign-in check: confirms Google still ACCEPTS the stored session (an idle session
    // gets silently rejected while account_status still reports "signed in"). Only overrides
    // ytmLoggedIn on a CONCLUSIVE result (res.checked) so a transient network error doesn't flip it.
    // Callback gets {ok, account, checked}. Reports the account name on success.
    function verifySession(callback) {
        py.call("ytm.verify_session", [], function(res) {
            var st = Logic.sessionFromVerify(res)
            if (st) {
                backend.ytmLoggedIn = st.loggedIn
                backend.ytmSessionState = st.state
                backend.ytmAccount = st.account
            }
            // res.checked === false is INCONCLUSIVE (offline) — leave the last known state alone.
            if (callback) callback(res || {})
        })
    }

    // --- Play history (recently-played tracks) ---
    function musicRecordPlay(track) {
        if (!track || !track.videoId) return
        var lane = backend.trackLaneReady ? pyTrack : py     // per-track-start call: own lane
        lane.call("ytm.record_play", [track.videoId, track.title || "", track.subtitle || "",
                                     track.thumb || "", track.artistId || ""], function() {})
    }
    function musicHistory(callback) {
        py.call("ytm.play_history", [200], function(list) { callback(list || []) })
    }
    function musicClearHistory(callback) {
        py.call("ytm.clear_play_history", [], function(res) { if (callback) callback(res || {}) })
    }

    // Tracks of a playlist / album / mix page → the caller's callback (page-scoped). `params`
    // (optional) targets an artist "Show all songs" endpoint.
    function musicPlaylist(browseId, params, callback) {
        py.call("ytm.get_playlist", [browseId, 2000, params || ""],
                function(res) { callback(res || {}) })
    }

    // Full artist page (top songs + Albums/Singles/Videos carousels) → the caller's callback.
    function musicArtist(browseId, callback) {
        py.call("ytm.get_artist", [browseId], function(res) { callback(res || {}) })
    }

    // Your library playlists (requires sign-in) → the caller's callback.
    function musicLibrary(callback) {
        py.call("ytm.get_library_playlists", [], function(res) { callback(res || {}) })
    }

    // Add a track to one of your playlists (auth) → the caller's callback ({ok, error?}).
    function musicAddToPlaylist(playlistId, videoId, callback) {
        py.call("ytm.add_to_playlist", [playlistId || "", videoId || ""],
                function(res) { callback(res || {}) })
    }

    // Begin OAuth device login. The code + URL arrive via the ytm_login_code event
    // (see onReceived); ytm_login_done reports the outcome.
    function ytmLoginBegin() {
        if (backend.ytmLoginActive) return
        backend.ytmLoginActive = true
        backend.ytmLoginCode = ""
        backend.ytmLoginUrl = ""
        backend.ytmLoginMsg = qsTr("Requesting a code…")
        py.call("ytm.login_begin", [], function() {})
    }

    function ytmLogout() {
        py.call("ytm.logout", [], function() {
            backend.ytmLoggedIn = false
            backend.ytmLoginCode = ""
            backend.ytmLoginUrl = ""
            backend.ytmLoginMsg = ""
            backend.ytmSessionState = ""
            backend.ytmAccount = ""
            backend.ytmAccounts = []
            backend.ytmSelectedName = ""
        })
    }

    // --- Account / channel selector (multiple Google logins + brand accounts) ---
    // Enumerate the identities in the imported session → backend.ytmAccounts. Callback gets the
    // raw {ok, accounts, error?} so a page can show an error.
    function ytmListAccounts(callback) {
        py.call("ytm.list_accounts", [], function(res) {
            backend.ytmAccounts = (res && res.ok && res.accounts) ? res.accounts : []
            if (callback) callback(res || {})
        })
    }
    // Switch the active identity, then re-verify so the account name + personalized home/library
    // refresh for the new channel. `a` is an entry from ytmAccounts.
    function ytmSelectAccount(a, callback) {
        if (!a) { if (callback) callback({}); return }
        py.call("ytm.select_account",
                [a.authuser || "0", a.page_id || "", a.datasync_id || "", a.name || ""],
                function(res) {
            if (res && res.ok) {
                backend.ytmSelectedName = res.name || ""
                backend.ytmAccount = res.name || backend.ytmAccount
                backend.verifySession(function() {})   // confirm + refresh for the new identity
            }
            if (callback) callback(res || {})
        })
    }
    // The currently-selected identity's display name → backend.ytmSelectedName (for the Settings row).
    function ytmSelectedAccount(callback) {
        py.call("ytm.selected_account", [], function(res) {
            if (res) backend.ytmSelectedName = res.name || ""
            if (callback) callback(res || {})
        })
    }

    // Import the signed-in session straight from the Sailfish browser's cookie jar — no
    // copy-paste (FinTune is unsandboxed, so it can read the browser's cookies). Requires the
    // user to be signed in to music.youtube.com in the Sailfish browser.
    function ytmImportBrowserLogin() {
        backend.ytmLoginMsg = qsTr("Importing from browser…")
        py.call("ytm.import_browser_login", [], function(res) {
            var outcome = Logic.importOutcome(res)
            if (outcome === "stale") {
                // Cookies imported, but Google rejects the session — the browser session is stale.
                backend.ytmLoggedIn = false
                backend.ytmSessionState = "expired"
                backend.ytmAccount = ""
                backend.ytmLoginMsg = res.warning || qsTr("Imported, but the session looks signed out.")
                backend.ytmLoginFinished(false, backend.ytmLoginMsg)
            } else if (outcome === "ok") {
                backend.ytmLoggedIn = true
                backend.ytmSessionState = "live"
                backend.ytmAccount = res.account || ""
                backend.ytmAccounts = []          // fresh session → re-enumerate on demand
                backend.ytmSelectedName = ""      // and back to the default identity
                backend.ytmLoginMsg = res.account
                    ? qsTr("Signed in as %1.").arg(res.account)
                    : qsTr("Imported %n cookie(s).", "", res.count || 0)
                backend.ytmLoginFinished(true, "")
            } else {
                backend.ytmLoginMsg = (res && res.error) ? res.error : qsTr("Import failed.")
                backend.ytmLoginFinished(false, backend.ytmLoginMsg)
            }
        })
    }

    // Re-run the yt-dlp presence/version check (called on launch and on demand).
    function recheck() {
        py.call("youfish.ytdlp_version", [], function(v) {
            backend.ytdlpVersion = v || ""
            backend.ready = (v && v.length > 0)
        })
    }

    // --- Settings (persisted by Python) ---
    function loadSettings() {
        py.call("youfish.get_settings", [], function(s) {
            if (!s) return
            backend.playerClient = s.player_client || ""
            backend.ytdlpChannel = s.ytdlp_channel || "stable"
            backend.homeBackdrop = (s.home_backdrop === undefined) ? true : !!s.home_backdrop
            backend.eqEnabled = !!s.eq_enabled
            if (s.eq_bands && s.eq_bands.length === 10)
                backend.eqBands = s.eq_bands
            backend.boostGain = s.boost_gain || 1.0
            backend.normalizeVolume = !!s.normalize_volume
            backend.normMaxBoostDb = (s.norm_max_boost_db === undefined) ? 12.0 : s.norm_max_boost_db
            backend.autoplay = (s.autoplay === undefined) ? true : !!s.autoplay
            backend.skipDisliked = !!s.skip_disliked
            backend.trackBanner = !!s.track_banner
            backend.sponsorBlock = (s.sponsorblock === undefined) ? true : !!s.sponsorblock
            if (s.sponsorblock_actions && typeof s.sponsorblock_actions === "object")
                backend.sbActions = s.sponsorblock_actions
        })
    }

    function setAutoplay(on) {
        py.call("youfish.set_setting", ["autoplay", !!on], function(s) {
            if (s) backend.autoplay = (s.autoplay === undefined) ? true : !!s.autoplay
        })
    }
    function setSkipDisliked(on) {
        py.call("youfish.set_setting", ["skip_disliked", !!on], function(s) {
            if (s) backend.skipDisliked = !!s.skip_disliked
        })
    }
    function setTrackBanner(on) {
        py.call("youfish.set_setting", ["track_banner", !!on], function(s) {
            if (s) backend.trackBanner = !!s.track_banner
        })
    }

    // --- SponsorBlock: master switch, per-category action, and the per-track segment fetch ---
    function setSponsorBlock(on) {
        py.call("youfish.set_setting", ["sponsorblock", !!on], function(s) {
            if (s) backend.sponsorBlock = !!s.sponsorblock
        })
    }
    // Set one category's action ("skip"|"manual"|"off") and persist the whole map. Writing the full
    // dict (set_setting replaces a key wholesale) keeps it in one atomic write.
    function setSponsorAction(category, action) {
        if (!category) return
        var m = {}
        var cur = backend.sbActions || {}
        for (var k in cur) m[k] = cur[k]     // shallow copy so the property change is observed
        if (action === "skip" || action === "manual") m[category] = action
        else delete m[category]              // "off" = simply absent
        backend.sbActions = m                // optimistic; mirrored back below
        py.call("youfish.set_setting", ["sponsorblock_actions", m], function(s) {
            if (s && s.sponsorblock_actions && typeof s.sponsorblock_actions === "object")
                backend.sbActions = s.sponsorblock_actions
        })
    }
    // SponsorBlock segments for a track → caller callback ([{start,end,category}], seconds). Falls
    // back to segments cached on the downloaded copy when offline (handled Python-side).
    function sponsorSegments(videoId, callback) {
        var lane = backend.trackLaneReady ? pyTrack : py     // per-track-start call: own lane
        lane.call("youfish.sponsor_segments", [videoId], function(res) {
            callback(res && res.ok ? (res.segments || []) : [])
        })
    }
    // Disliked videoIds (updated by rate_song); loaded at startup and after each rating.
    function loadDisliked() {
        py.call("ytm.disliked_ids", [], function(list) { backend.dislikedIds = list || [] })
    }

    // Equalizer + volume boost: persist + mirror. The C++ player is driven from these in main.qml.
    function setEqEnabled(on) {
        py.call("youfish.set_setting", ["eq_enabled", !!on], function(s) {
            if (s) backend.eqEnabled = !!s.eq_enabled
        })
    }
    function setEqBands(bands) {
        py.call("youfish.set_setting", ["eq_bands", bands], function(s) {
            if (s && s.eq_bands && s.eq_bands.length === 10)
                backend.eqBands = s.eq_bands
        })
    }
    function setBoostGain(gain) {
        py.call("youfish.set_setting", ["boost_gain", gain], function(s) {
            if (s) backend.boostGain = s.boost_gain || 1.0
        })
    }

    // Volume normalization: even out loudness between tracks using YouTube's per-track loudnessDb
    // (fetched at playtime, applied as a gain by the C++ player). Persist + mirror.
    function setNormalizeVolume(on) {
        py.call("youfish.set_setting", ["normalize_volume", !!on], function(s) {
            if (s) backend.normalizeVolume = !!s.normalize_volume
        })
    }
    // A track's loudnessDb from InnerTube /player (null when the field is absent). Called per track
    // by the player when normalization is on; callback(dbOrNull).
    function trackLoudness(videoId, callback) {
        var lane = backend.trackLaneReady ? pyTrack : py     // per-track-start call: own lane
        lane.call("ytm.player_loudness", [videoId], function(res) {
            callback(res && res.ok ? res.loudness_db : null)
        })
    }
    // Persist + mirror the "max boost" knob (dB). 0 = attenuate-only, 12 = full two-way.
    function setNormMaxBoostDb(db) {
        py.call("youfish.set_setting", ["norm_max_boost_db", db], function(s) {
            if (s && s.norm_max_boost_db !== undefined) backend.normMaxBoostDb = s.norm_max_boost_db
        })
    }

    // Blurred now-playing art behind the home carousels (UI taste setting).
    function setHomeBackdrop(on) {
        py.call("youfish.set_setting", ["home_backdrop", !!on], function(s) {
            if (s) backend.homeBackdrop = !!s.home_backdrop
        })
    }

    // Generic string setting (player_client). Mirrors the saved value back onto the property.
    function setSetting(key, value) {
        py.call("youfish.set_setting", [key, value], function(s) {
            if (!s) return
            backend.playerClient = s.player_client || ""
            backend.ytdlpChannel = s.ytdlp_channel || "stable"
        })
    }

    // --- Downloads (background, progress via pyotherside events) ---
    // Download a music track for offline play (audio), carrying its artist/cover so the Downloads
    // list and player keep them. track = {videoId,title,subtitle,thumb,artistId}.
    function downloadTrack(track) {
        if (!track || !track.videoId) return
        py.call("youfish.download",
                [track.videoId, track.title || "", "audio",
                 { subtitle: track.subtitle || "", thumb: track.thumb || "",
                   artistId: track.artistId || "" }],
                function() {})
    }
    // Batch "Download all" for a playlist/album. The engine skips already-downloaded/duplicate
    // tracks and returns {queued:[videoId,...], skipped:n}; downloads run serially + paced there.
    function downloadPlaylist(tracks, callback) {
        py.call("youfish.download_many", [tracks || []], function(res) {
            if (callback) callback(res || { queued: [], skipped: 0 })
        })
    }
    function loadDownloads() {
        py.call("youfish.list_downloads", [], function(list) { backend.downloads = list || [] })
    }
    function deleteDownload(videoId, kind) {
        py.call("youfish.delete_download", [videoId, kind], function(res) {
            if (res && res.downloads) backend.downloads = res.downloads
        })
        py.call("ytm.clear_cached_lyrics", [videoId], function() {})   // drop its offline lyrics too
    }
    // Where downloads are written: load the current folder, or set/reset it (folder picker in
    // Settings). setDownloadDir validates writability in Python and reports {ok, error?}.
    function loadDownloadLocation() {
        py.call("youfish.download_location", [], function(r) {
            if (!r) return
            backend.downloadDir = r.configured || ""
            backend.downloadDirEffective = r.effective || ""
        })
    }
    function setDownloadDir(path, callback) {
        py.call("youfish.set_download_dir", [path || ""], function(r) {
            if (r) {
                backend.downloadDir = r.configured || ""
                backend.downloadDirEffective = r.effective || ""
            }
            if (callback) callback(r || {})
        })
    }

    // Download yt-dlp into the app data dir (the sandbox-reachable location). Progress +
    // completion arrive as pyotherside events (see onReceived), reusing updateFinished.
    // The fast-resolve zipapp rides along on a capable device — it's a standard companion,
    // not an option — so a fresh install comes up with the in-process path ready.
    function installYtdlp() {
        if (backend.installing) return
        backend.installing = true
        backend.installPct = 0
        py.call("youfish.install_ytdlp", [], function() {})
        if (backend.fastResolvePythonOk && !backend.fastResolveInstalled)
            installFastResolve()
    }

    // Self-update yt-dlp via its own `-U`. Can take a while (downloads the binary).
    function updateYtdlp() {
        if (backend.updating) return
        backend.updating = true
        py.call("youfish.ytdlp_update", [], function(res) {
            backend.updating = false
            if (res && res.version) {
                backend.ytdlpVersion = res.version
                backend.ready = res.version.length > 0
            }
            backend.updateFinished(!!(res && res.ok),
                res ? (res.output || res.error || "") : qsTr("update failed"))
        })
    }

    // Download Deno (the PO provider's runtime) into our own bin/ — so the provider needs no
    // manual runtime install. ~40 MB one-time fetch; progress/result arrive as pyotherside events.
    // Also serves as "Update Deno" for a managed copy (it just refetches the latest).
    function installDeno() {
        if (backend.denoInstalling) return
        backend.denoInstalling = true
        backend.denoPct = 0
        backend.denoStatusMsg = ""
        py.call("youfish.install_deno", [], function() {})
    }

    // --- Fast resolve: in-process yt-dlp. Status + install (no on/off — it's automatic) ---
    function loadFastResolveStatus() {
        py.call("youfish.fast_resolve_status", [], function(s) {
            if (!s) return
            backend.fastResolveInstalled = !!s.installed
            backend.fastResolveVersion = s.version || ""
            backend.fastResolvePythonOk = (s.python_ok === undefined) ? true : !!s.python_ok
            backend.fastResolvePythonVersion = s.python_version || ""
        })
    }
    // Fetch the small importable yt-dlp zipapp. Progress/result arrive as pyotherside
    // events (see onReceived), mirroring installYtdlp.
    function installFastResolve() {
        if (backend.fastResolveInstalling) return
        backend.fastResolveInstalling = true
        backend.fastResolvePct = 0
        backend.fastResolveStatusMsg = qsTr("Downloading the importable yt-dlp…")
        py.call("youfish.install_ytdlp_zipapp", [], function() {})
    }

    // --- PO-token provider (bgutil): opt-in setup + on/off, all driven from Python ---
    function loadPotStatus() {
        py.call("youfish.pot_status", [], function(s) {
            if (!s) return
            backend.potInstalled = !!s.installed
            backend.potEnabled = !!s.enabled
            backend.potDeno = !!s.deno
            backend.potDenoPath = s.deno_path || ""
            backend.potDenoManaged = !!s.deno_managed
            backend.arm32 = !!s.arm32
            backend.potRunning = !!s.running
            backend.potResponding = !!s.responding
            backend.potServerVersion = s.server_version || ""
            backend.potLastError = s.last_error || ""
            backend.potTag = s.tag || ""
        })
    }
    function startPotProvider() {
        // Nudge the PO-token sidecar up if it isn't already listening. prewarm() is idempotent
        // (a no-op when the server is up) and starts it on a persistent background thread.
        py.call("youfish.prewarm", [], function() {})
    }
    // Full copy-pasteable health report for the provider + its deps → caller callback. The report
    // action actively (re)starts the server, so refresh the status props afterward — otherwise the
    // top status line stays stale ("server not started") while the report already says "working".
    function potDiagnostics(callback) {
        py.call("youfish.pot_diagnostics", [], function(res) {
            backend.loadPotStatus()
            if (callback) callback(res || {})
        })
    }
    function installPotProvider() {
        if (backend.potInstalling) return
        backend.potInstalling = true
        backend.potStatusMsg = qsTr("Starting…")
        py.call("youfish.install_pot_provider", [], function() {})
    }
    // Resolve the latest provider release from GitHub + (re)install it. User-initiated, so the
    // sidecar only moves in step with the yt-dlp plugin on an explicit tap — never silently.
    function updatePotProvider() {
        if (backend.potInstalling) return
        backend.potInstalling = true
        backend.potStatusMsg = qsTr("Checking for the latest provider…")
        py.call("youfish.update_pot_provider", [], function() {})
    }
    function setPotEnabled(on) {
        py.call("youfish.set_pot_enabled", [!!on], function(s) {
            if (!s) return
            backend.potInstalled = !!s.installed
            backend.potEnabled = !!s.enabled
            backend.potRunning = !!s.running
            backend.potResponding = !!s.responding
            backend.potLastError = s.last_error || ""
        })
    }

    // Live InnerTube client identity (self-healing) — surfaced in Settings so the auto-detect is
    // verifiable. Reading it also nudges a background refresh when the cached version is stale.
    function loadInnertubeIdentity() {
        py.call("ytm.innertube_identity", [], function(r) {
            if (!r) return
            backend.innertubeVersion = r.version || ""
            backend.innertubeLive = (r.source === "live")
        })
    }

    // Session keep-alive: while signed in and the app is running (foreground OR background audio
    // playback — SFOS keeps the process alive during playback), periodically make one authed call.
    // verifySession hits account_menu, whose success path folds Google's cookie rotations back into
    // the store (_absorb_rotations) — so this both KEEPS the session fresh off our own traffic and
    // refreshes the indicator. Can't help while the app is fully closed/suspended (nothing runs then).
    Timer {
        interval: 15 * 60 * 1000     // 15 min — well inside the rotating-token lifetime
        repeat: true
        running: backend.ytmReady && backend.ytmLoggedIn
        onTriggered: backend.verifySession()
    }

    Python {
        id: py
        Component.onCompleted: {
            addImportPath(Qt.resolvedUrl("../python").toString().replace("file://", ""))
            importModule("youfish", function() {
                backend.pyReady = true
                // First: it only starts background threads (visitor id, POT server, delayed zipapp
                // import), so queued behind the loads below it would just start them later.
                py.call("youfish.prewarm", [], function() {})
                backend.recheck()
                backend.loadSettings()
                backend.loadDownloads()
                backend.loadDownloadLocation()
                backend.loadPotStatus()
                backend.loadFastResolveStatus()
                py.call("youfish.hw_release", [], function(r) { backend.hwRelease = r || {} })
            })
            // The YouTube Music metadata layer (separate module, same worker).
            importModule("ytm", function() {
                backend.ytmReady = true
                backend.ytmAccountStatus()          // fast, presence-based (may be optimistically stale)
                backend.verifySession()             // then correct it against what Google actually accepts
                backend.loadDisliked()
                backend.loadInnertubeIdentity()
            })
        }
        // Background-download progress/completion events from the Python thread.
        onReceived: {
            if (data[0] === "download_progress")
                backend.downloadProgress(data[1], data[2], data[3])
            else if (data[0] === "download_done") {
                backend.downloadFinished(data[1], data[2], data[3], data[4])
                backend.loadDownloads()
            }
            else if (data[0] === "ytdlp_install_progress")
                backend.installPct = data[1]
            else if (data[0] === "ytdlp_install_done") {
                backend.installing = false
                backend.installPct = -1
                if (data[3] && data[3].length > 0) {
                    backend.ytdlpVersion = data[3]
                    backend.ready = true
                }
                backend.updateFinished(!!data[1], data[2])
            }
            else if (data[0] === "ytdlp_zipapp_progress")
                backend.fastResolvePct = data[1]
            else if (data[0] === "ytdlp_zipapp_done") {
                backend.fastResolveInstalling = false
                backend.fastResolvePct = -1
                backend.fastResolveStatusMsg = data[2]
                if (data[3] && data[3].length > 0)
                    backend.fastResolveVersion = data[3]
                backend.loadFastResolveStatus()   // refresh installed/version from disk truth
            }
            else if (data[0] === "deno_install_progress")
                backend.denoPct = data[1]
            else if (data[0] === "deno_install_done") {
                backend.denoInstalling = false
                backend.denoPct = -1
                backend.denoStatusMsg = data[2]
                backend.loadPotStatus()   // refresh potDeno — the provider setup unlocks once found
            }
            else if (data[0] === "pot_install_progress")
                backend.potStatusMsg = data[1]
            else if (data[0] === "pot_install_done") {
                backend.potInstalling = false
                backend.potStatusMsg = data[2]
                backend.loadPotStatus()
            }
            // YouTube Music OAuth device login.
            else if (data[0] === "ytm_login_code") {
                backend.ytmLoginCode = data[1]
                backend.ytmLoginUrl = data[2]
                backend.ytmLoginMsg = qsTr("Enter this code to sign in.")
            }
            else if (data[0] === "ytm_login_done") {
                backend.ytmLoginActive = false
                backend.ytmLoginCode = ""
                if (data[1]) {
                    backend.ytmLoggedIn = true
                    backend.ytmLoginMsg = qsTr("Signed in.")
                } else {
                    backend.ytmLoginMsg = data[2] || qsTr("Login failed.")
                }
                backend.ytmLoginFinished(!!data[1], data[2] || "")
            }
        }
        onError: console.log("python error: " + traceback)
    }

    // The playback fast lane: a second PyOtherSide element = its OWN worker thread (the
    // interpreter underneath is shared, so module state and caches are the same objects).
    // Every py.call above shares py's single queue, where one slow job dams everything
    // behind it — resolve()/prefetchResolve() ride here instead, so starting a track never
    // waits behind browse/home fetches. youfish is built for cross-thread use (per-thread
    // YoutubeDL; the prefetch threads already exercise it). Declared AFTER py so
    // pyotherside.send events keep arriving at py's onReceived whichever instance
    // pyotherside routes them to. ytm stays on py — only playback rides here.
    Python {
        id: pyFast
        Component.onCompleted: {
            addImportPath(Qt.resolvedUrl("../python").toString().replace("file://", ""))
            // Same module as py — python's import lock guarantees exactly one full module
            // initialization no matter which element's import wins the race.
            importModule("youfish", function() { backend.fastLaneReady = true })
        }
        onError: console.log("python error (fast lane): " + traceback)
    }

    // The per-track lane: the small calls every track start makes (player_loudness, the play
    // recording, release of the previous track's streams, SponsorBlock segments). pyFast is no
    // good for them — a yt-dlp-fallback resolve can occupy it for many seconds — and py is worse
    // (home/library loads). Each is a quick request/JSON-write, so one more worker thread is
    // plenty. Declared after py/pyFast for the same pyotherside.send reason as pyFast. Needs
    // both modules: youfish for the engine calls, ytm for loudness + history.
    Python {
        id: pyTrack
        Component.onCompleted: {
            addImportPath(Qt.resolvedUrl("../python").toString().replace("file://", ""))
            importModule("youfish", function() {
                importModule("ytm", function() { backend.trackLaneReady = true })
            })
        }
        onError: console.log("python error (track lane): " + traceback)
    }
}
