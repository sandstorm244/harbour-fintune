import QtQuick 2.0
import Sailfish.Silica 1.0
import FinTune 1.0
import "pages"
import "cover"
import "logic.js" as Logic

// FinTune — native YouTube Music for Sailfish OS.
//
// One hidden VideoPlayer is the app-wide *audio engine*: music playback survives page
// navigation, and Now Playing + the docked mini-player are just views of its state. We
// feed the resolved AUDIO track as the player's single source (audioUrl empty → the
// engine's muxed/single-source path), so nothing decodes video for a song.
ApplicationWindow {
    id: app

    property alias backend: backend
    property alias nowPlaying: nowPlaying
    property alias player: player     // the audio engine, so pages (Now Playing) can bind to it

    // --- App-wide "now playing" state (the source of truth; views bind to it) ---
    property bool   npActive: false
    property string npId: ""
    property string npTitle: ""
    property string npArtist: ""
    property string npArtistId: ""      // artist channel browseId (UC…), "" if unknown → not tappable
    property string npThumb: ""
    property string npRating: ""        // "LIKE" | "DISLIKE" | "" — set this session by the player buttons
    property bool   npResolving: false
    property string npError: ""
    property var    npInfo: null        // last resolved stream info (audio ladder + muxed)
    property int    npAudioIdx: 0        // current step in npInfo.audio_urls
    property bool   npTriedMuxed: false  // guard so we fall back to itag 18 at most once
    property bool   npReresolved: false  // one fresh re-resolve per track before we give up on it

    // SponsorBlock for the current track: the fetched segments ([{start,end,category}], seconds)
    // and the segment currently waiting on a manual tap-to-skip button (null = none). Cleared and
    // re-fetched per track in startCurrentQueueItem.
    property var    npSponsorSegments: []
    property var    npManualSeg: null
    property string npNormPending: ""       // track whose loudness waits on its resolve result
    property var    npLoudnessDb: null      // current track's YouTube loudnessDb (null = unknown)

    // Play queue — albums / playlists / mixes; a single-song tap is a 1-item queue so next/prev
    // and (later) radio autoplay apply uniformly.
    property var    playQueue: []        // [{videoId,title,subtitle,thumb}]
    property int    playQueueIndex: -1
    property bool   hasNext: app.playQueueIndex >= 0 && app.playQueueIndex + 1 < app.playQueue.length
    property bool   hasPrev: app.playQueueIndex > 0

    // Prefetch + radio: the NEXT track is pre-resolved into the PYTHON engine's cache
    // (prefetchNext), so a skip/advance's resolve() is an instant cache hit; radioLoading guards
    // the autoplay-continuation fetch; npFailStreak bounds auto-skipping so an all-failing queue
    // can't spin forever.
    property bool   radioLoading: false
    property string radioTailSeed: ""       // last seed prefetchRadioTail asked about (don't re-ask)
    property bool   radioTailAdvance: false // the queue ran dry while that fetch was still out
    property int    npFailStreak: 0

    // Repeat mode: 0 off (queue ends → song radio), 1 repeat-all (queue wraps to the top),
    // 2 repeat-one (current track replays). Only the automatic end-of-track advance honours it;
    // tapping next/prev always moves through the queue.
    property int    repeatMode: 0

    // Shuffle: when on, the queue's UNPLAYED tail is randomized (history + current stay put).
    // unshuffledQueue snapshots the pre-shuffle order so toggling off restores the original
    // order of whatever's still ahead. Both are plain state; next/prev/jump/QueuePage walk
    // playQueue by index and so are shuffle-order-agnostic for free.
    property bool   shuffle: false
    property var    unshuffledQueue: []

    // Downloads: in-flight progress by videoId ({title, pct}), for the Downloads view; plus a
    // small transient toast for start/finish feedback.
    property var    dlActive: ({})
    property string toastText: ""

    initialPage: Component { HomePage { } }

    cover: Component {
        CoverPage {
            active: nowPlaying.active
            title: nowPlaying.title
            channel: nowPlaying.channel
            thumb: nowPlaying.thumb
            playing: nowPlaying.playing
            onToggle: nowPlaying.toggleRequested()
        }
    }

    allowedOrientations: defaultAllowedOrientations

    // The hidden audio engine. Never shown — Now Playing renders album art instead.
    // audioOnly: build no video branch, so an audio-only song reaches PLAYING (a video sink
    // with no data would otherwise hang the pipeline).
    VideoPlayer {
        id: player
        visible: false
        width: 0; height: 0
        audioOnly: true
    }

    // Stereo speakers that follow rotation (Jolla Phone 2026 only, its own speakers only):
    // swap left/right in one landscape, mono upright. logic.js speakerChannelMode decides.
    readonly property string orientationName: orientation === Orientation.LandscapeInverted ? "landscape-inverted"
                                             : orientation === Orientation.Landscape ? "landscape"
                                             : orientation === Orientation.PortraitInverted ? "portrait-inverted"
                                             : "portrait"
    readonly property int speakerChannels: Logic.speakerChannelMode(
        Logic.speakerSwapDevice(backend.hwRelease), orientationName, player.audioDevice)
    onSpeakerChannelsChanged: {
        console.log("FinTune: speaker channels " + ["normal", "swapped", "mono"][speakerChannels]
                    + " (" + orientationName + ", " + player.audioDevice + ")")
        player.setChannelMode(speakerChannels)
    }

    // Thin mirror of the app state for MPRIS + the cover (which bind to `nowPlaying`).
    QtObject {
        id: nowPlaying
        property bool active: app.npActive
        property string title: app.npTitle
        property string channel: app.npArtist
        property string thumb: app.npThumb
        property bool playing: player.playing
        property bool hasNext: app.npActive        // radio always continues → next is available
        property bool hasPrev: app.hasPrev
        property int duration: player.duration
        property int position: player.position
        signal toggleRequested()
        signal stopRequested()
        signal nextRequested()
        signal prevRequested()
    }
    Connections {
        target: nowPlaying
        onToggleRequested: app.togglePlay()
        onNextRequested: app.playNext()
        onPrevRequested: app.playPrev()
    }

    Backend { id: backend }

    // Push equalizer + volume-boost settings onto the audio engine. The C++ player keeps them
    // across pipeline rebuilds, so we only re-apply when the settings change (and once on load).
    function applyAudio() {
        player.setEqEnabled(backend.eqEnabled)
        var b = backend.eqBands
        for (var i = 0; i < 10 && i < b.length; i++)
            player.setEqBand(i, b[i])
        player.setBoost(backend.boostGain)
    }
    Connections {
        target: backend
        onEqEnabledChanged: app.applyAudio()
        onEqBandsChanged: app.applyAudio()
        onBoostGainChanged: app.applyAudio()
        // Toggling normalization mid-playback re-applies to the current track at once.
        onNormalizeVolumeChanged: app.applyNormalization(app.npId, app.npResolving ? null : app.npInfo)
        // Moving the max-boost knob recomputes from the stored level — no re-fetch.
        onNormMaxBoostDbChanged: app.reapplyNormGain()
    }
    Component.onCompleted: app.applyAudio()

    // "Now playing" pop-up (Settings → Show each new song): when a new song starts while the app
    // is in the background. Logic.trackBanner decides; the Loader keeps a device without the
    // Nemo.Notifications plugin working, just without the pop-up.
    property string bannerAnnouncedId: ""
    function checkTrackBanner() {
        var r = Logic.trackBanner(app.bannerAnnouncedId, app.npId, player.playing,
                                  backend.trackBanner, Qt.application.active)
        if (r.announcedId !== app.bannerAnnouncedId)     // once per song, with the reason
            console.log("FinTune: pop-up " + (r.show ? "shown" : "skipped")
                        + " (setting " + (backend.trackBanner ? "on" : "off")
                        + ", app " + (Qt.application.active ? "in front" : "in background")
                        + ", notifier " + (trackNotifier.item ? "loaded" : "missing") + ")")
        app.bannerAnnouncedId = r.announcedId
        if (r.show && trackNotifier.item)
            trackNotifier.item.announce(app.npTitle, app.npArtist)
    }
    onNpIdChanged: app.checkTrackBanner()
    Connections {
        target: player
        onPlayingChanged: app.checkTrackBanner()
    }
    Loader {
        id: trackNotifier
        source: Qt.resolvedUrl("TrackNotifier.qml")
        onStatusChanged: {
            if (status === Loader.Error)
                console.log("FinTune: Nemo.Notifications unavailable — no now-playing pop-up")
            else if (status === Loader.Ready)
                console.log("FinTune: now-playing notifier ready")
        }
    }

    // MPRIS (lockscreen) controls.
    MprisControls {
        np: nowPlaying
        title: nowPlaying.title
        duration: nowPlaying.duration
        artUrl: nowPlaying.thumb
        artist: nowPlaying.channel
    }

    // --- Playback control (drives the global player) ---

    // Play a single track (becomes a 1-item queue). item = {videoId, title, subtitle, thumb}.
    // Picking a lone song also seeds its radio so "Up next" fills in and playback keeps going
    // (albums/playlists are their own queue, so they don't get this — radio only kicks in once
    // they run dry).
    function playSong(item) {
        if (item && item.videoId) {
            app.playQueueList([item], 0)
            app.seedRadio(item.videoId)
        }
    }

    // Fetch a song's radio and append it to the (single-song) queue WITHOUT advancing — the seed
    // stays playing while its continuation fills in behind it. Guards against a different queue
    // having been started in the meantime (async callback race).
    function seedRadio(videoId) {
        if (!videoId || app.radioLoading || !backend.autoplay)
            return
        app.radioLoading = true
        var snap = Logic.radioSnapshot(app.playQueue, "")      // the one-song queue playSong set
        backend.musicRadio(videoId, function(res) {
            app.radioLoading = false
            // Bail if the user has since started a different / longer queue (album, another song).
            if (Logic.radioStale(snap, app.playQueue, app.npId))
                return
            var q = app.withRadio(res)
            if (q.length > app.playQueue.length) {
                app.playQueue = q
                app.prefetchNext()                 // warm up the next track for a gapless hand-off
            }
        })
    }

    // Play a list of tracks from startIndex (albums, playlists, mixes). The rest stay queued
    // so it auto-advances and next/prev work.
    function playQueueList(items, startIndex) {
        if (!items || items.length === 0)
            return
        app.npFailStreak = 0
        app.playQueue = items
        app.playQueueIndex = Logic.clampIndex(startIndex, items.length)
        if (app.shuffle) {                     // shuffle on → randomize the unplayed tail now
            app.unshuffledQueue = items.slice() // and remember this list's order for un-shuffle
            app.shuffleTail()
        }
        app.startCurrentQueueItem(true)
    }

    // Load the current queue item's metadata and start it — from the prefetch cache if we have it
    // (instant), else via a live resolve. `openNp` brings Now Playing forward (true on a manual
    // tap; false on auto-advance so we don't yank the user off whatever they're browsing).
    function startCurrentQueueItem(openNp) {
        var it = app.playQueue[app.playQueueIndex]
        if (!it || !it.videoId)
            return
        if (app.npId && app.npId !== it.videoId)
            backend.releasePlayback(app.npId)   // stop the old track's proxy streams right away
        app.npId = it.videoId
        app.npTitle = it.title || ""
        app.npArtist = it.subtitle || ""
        app.npArtistId = it.artistId || ""
        app.npThumb = it.thumb || ""
        app.npRating = ""                      // rating state is per-track (set by the player buttons)
        app.npActive = true
        app.npError = ""
        app.npReresolved = false               // fresh re-resolve budget for the new track
        app.loadSponsorSegments(it.videoId)    // SponsorBlock segments for this track (async/local)
        app.applyNormalization(it.videoId, null)   // per-track loudness gain (local copy, else from the resolve)
        backend.musicRecordPlay(it)            // remember it in the play history
        player.stop()
        var localPath = app.localPathFor(it.videoId)
        if (localPath) {                       // offline copy → play the file, no network at all
            app.npResolving = false
            app.applyResolved({ audio_urls: [app.fileUri(localPath)], http_ua: "" })
        } else {
            // A prefetched track (prefetchNext) is already in the engine's resolve cache, so
            // this resolve() returns instantly for it; anything else resolves live.
            app.npResolving = true
            backend.resolve(it.videoId)        // resolved() → applyResolved()
        }
        if (openNp)
            openNowPlaying()
        app.prefetchNext()                     // warm up the following track
    }

    // The queue index Next lands on (skip-disliked hops over disliked tracks), or -1.
    function nextQueueIndex() {
        return Logic.nextIndex(app.playQueue, app.playQueueIndex, backend.skipDisliked,
                               backend.dislikedIds)
    }

    // The queue plus a radio answer's tracks (shuffled when shuffle is on; duplicates and, with
    // skip-disliked, disliked tracks dropped).
    function withRadio(res) {
        var tracks = (res && res.tracks) ? res.tracks : []
        if (app.shuffle)                           // shuffle on → don't fill in fixed radio order
            tracks = Logic.shuffled(tracks)
        return Logic.mergeRadio(app.playQueue, tracks, backend.skipDisliked, backend.dislikedIds)
    }

    function playNext() {
        if (app.hasNext) {
            var idx = app.nextQueueIndex()
            if (idx >= 0) {
                app.playQueueIndex = idx
                app.startCurrentQueueItem(false)
                return
            }
            // everything after the current track was disliked → fall through to wrap / radio
        }
        if (Logic.afterQueueEnd(app.repeatMode, app.playQueue.length) === "wrap") {
            app.playQueueIndex = 0             // repeat-all → wrap to the top of the queue
            if (app.shuffle)
                app.shuffleTail(-1)            // reshuffle the whole queue for the new pass
            app.startCurrentQueueItem(false)
        } else {
            app.startRadioContinuation()       // queue dry → keep playing with song radio
        }
    }

    // Restart the current track from the beginning (repeat-one). Reuses the already-resolved
    // stream info — no re-resolve — and rebuilds the pipeline from step 0 of the audio ladder.
    function replayCurrent() {
        if (!app.npInfo) { app.startCurrentQueueItem(false); return }
        app.npAudioIdx = 0
        app.npTriedMuxed = false
        app.npError = ""
        app.playCurrentStep()
    }
    function playPrev() {
        if (app.hasPrev) {
            app.playQueueIndex -= 1
            app.startCurrentQueueItem(false)
        }
    }

    // Jump to a specific queue position (from the Up-next view).
    function playQueueJump(index) {
        if (index >= 0 && index < app.playQueue.length && index !== app.playQueueIndex) {
            app.playQueueIndex = index
            app.startCurrentQueueItem(false)
        }
    }

    // Insert a track right after the current one (Play next). Nothing playing → just play it.
    function queueInsertNext(track) {
        if (!track || !track.videoId)
            return
        if (!app.npActive) { app.playSong(track); return }
        app.playQueue = Logic.insertNext(app.playQueue, app.playQueueIndex, track)
        app.prefetchNext()
    }

    // Append a track to the end of the queue (Add to queue).
    function queueAppend(track) {
        if (!track || !track.videoId)
            return
        if (!app.npActive) { app.playSong(track); return }
        var q = app.playQueue.slice()
        q.push(track)
        app.playQueue = q
    }

    // Remove a queued track (not the one currently playing) and keep the index pointing right.
    function queueRemove(index) {
        var r = Logic.removeAt(app.playQueue, index, app.playQueueIndex)
        if (!r)
            return
        app.playQueueIndex = r.index
        app.playQueue = r.queue
        if (app.npActive)
            app.prefetchNext()             // the next track may have changed: warm the right one
    }

    // --- Shuffle ---
    // Fisher-Yates the unplayed tail (everything AFTER `fromIndex`, default the current index),
    // leaving history + the current track pinned. Reassigns playQueue so QML sees the change.
    function shuffleTail(fromIndex) {
        var pivot = (fromIndex === undefined) ? app.playQueueIndex : fromIndex
        app.playQueue = Logic.shuffleTail(app.playQueue, pivot)
    }

    // Toggle shuffle. ON: snapshot the current order, then randomize the tail. OFF: restore the
    // tail (tracks still ahead) to the snapshot's relative order, keeping history + current where
    // they are and appending anything added while shuffled (e.g. radio) that isn't in the snapshot.
    function setShuffle(on) {
        on = !!on
        if (on === app.shuffle)
            return
        app.shuffle = on
        if (on) {
            app.unshuffledQueue = app.playQueue.slice()
            app.shuffleTail()
        } else {
            app.playQueue = Logic.unshuffle(app.playQueue, app.playQueueIndex, app.unshuffledQueue)
            app.unshuffledQueue = []
        }
        app.prefetchNext()   // the next track just changed
    }

    // --- SponsorBlock ---
    // Community-marked segments (sponsor, self-promo, non-music, …) to skip or flag while playing.
    // Loaded per track in startCurrentQueueItem into app.npSponsorSegments, then acted on by the
    // sponsorSkipTimer poll near the player Connections.


    // SponsorBlock segments cached on a downloaded copy (stashed at download time), for offline
    // skip. Empty if this track isn't downloaded or had no segments when it was.
    function localSponsorSegments(videoId) {
        return Logic.localSponsorSegments(backend.downloads, videoId)
    }

    // Load a track's segments into app.npSponsorSegments. Downloaded copy with cached segments →
    // use them (no network); otherwise fetch live, guarding the async result against the track
    // having changed underneath us.
    function loadSponsorSegments(videoId) {
        app.npManualSeg = null
        if (!backend.sponsorBlock || !videoId) {
            app.npSponsorSegments = []
            return
        }
        var local = app.localSponsorSegments(videoId)
        if (local.length > 0) {
            app.npSponsorSegments = local
            return
        }
        app.npSponsorSegments = []
        backend.sponsorSegments(videoId, function(segs) {
            if (app.npId === videoId)                 // still the current track?
                app.npSponsorSegments = segs || []
        })
    }

    // Poll hook (sponsorSkipTimer): if the playhead sits inside a segment, auto-skip it or expose
    // a manual skip button (Logic.sponsorDecision). app.npManualSeg drives the Now Playing button —
    // set only while inside a manual-action segment, cleared otherwise.
    function checkSponsorSkip() {
        var segs = app.npSponsorSegments
        if (!backend.sponsorBlock || !segs || segs.length === 0)
            return
        var d = Logic.sponsorDecision(segs, player.position / 1000.0, backend.sponsorBlock,
                                      backend.sbActions)
        app.npManualSeg = d.manual
        if (d.skip)
            player.seek(Math.round(d.skip.end * 1000))
    }

    // Tapped the manual "Skip" button in Now Playing → jump past the flagged segment.
    function skipManualSeg() {
        var s = app.npManualSeg
        if (!s)
            return
        app.npManualSeg = null
        player.seek(Math.round(s.end * 1000))
    }

    // --- Volume normalization ---
    // YouTube reports a per-track loudnessDb (how far the master sits above/below its target). We
    // turn that into a playback gain (10^(-dB/20)) so tracks play at a consistent level; the C++
    // player applies it via a dedicated volume element. Unity (1.0) = no change.
    function gainForLoudness(db) {
        return Logic.gainForLoudness(db, backend.normMaxBoostDb)   // capped by the "max boost" knob
    }

    // Recompute the current track's normalization gain from its stored loudnessDb + current
    // settings, WITHOUT re-fetching — used when the Normalize toggle or the max-boost knob changes.
    function reapplyNormGain() {
        player.setNormGain(Logic.normGain(backend.normalizeVolume, app.npLoudnessDb,
                                          backend.normMaxBoostDb))
    }

    // loudnessDb cached on a downloaded copy (see download()), for offline normalization. Returns
    // a number, or undefined when this track isn't downloaded / had no loudness data.
    function localLoudnessDb(videoId) {
        return Logic.localLoudnessDb(backend.downloads, videoId)
    }

    // Set the player's per-track normalization gain: reset to unity first (so a track with no data
    // doesn't inherit the previous gain), then apply a cached or freshly-fetched loudnessDb. The
    // async result is guarded against the track having changed underneath us.
    // `info` is the track's resolve result when we have it: the InnerTube fast path carries
    // loudness_db in it, which saves the separate ytm.player_loudness request. With info == null
    // (track start) the lookup is deferred to applyResolved() so that decision can be made there.
    function applyNormalization(videoId, info) {
        app.npLoudnessDb = null                        // forget the previous track's level
        player.setNormGain(1.0)                        // reset per track
        app.npNormPending = ""
        var src = Logic.normSource(backend.normalizeVolume, videoId,
                                   app.localLoudnessDb(videoId), info)
        if (src.source === "off")
            return
        if (src.source === "local" || src.source === "resolve") {
            app.npLoudnessDb = src.db
            app.reapplyNormGain()
            return
        }
        if (src.source === "pending") {                // resolve in flight → decide when it lands
            app.npNormPending = videoId
            return
        }
        backend.trackLoudness(videoId, function(db) {
            if (app.npId === videoId && typeof db === "number") {
                app.npLoudnessDb = db
                app.reapplyNormGain()
            }
        })
    }

    function togglePlay() {
        if (player.playing) player.pause()
        else player.play()
    }

    // Open the playlist picker to add a track to one of the user's playlists.
    function addToPlaylist(track) {
        if (!track || !track.videoId)
            return
        if (!backend.ytmLoggedIn) { app.showToast(qsTr("Sign in to use playlists")); return }
        pageStack.push(Qt.resolvedUrl("pages/PlaylistPickerPage.qml"), { track: track })
    }

    // Like / dislike the current track (from the player buttons). Tapping the already-active one
    // clears the rating. Needs sign-in (the buttons disable themselves when signed out).
    function rateCurrent(rating) {
        if (!app.npId)
            return
        var r = Logic.rateToggle(app.npRating, rating)
        app.npRating = r.rating
        backend.musicRate(app.npId, r.send)
        app.showToast(r.toast === "liked" ? qsTr("Liked")
                      : r.toast === "disliked" ? qsTr("Disliked")
                      : r.toast === "like-removed" ? qsTr("Like removed") : qsTr("Dislike removed"))
    }

    // --- Downloads (offline audio) ---

    // Turn a filesystem path into a valid file:// URI (percent-encode each segment so spaces and
    // brackets in the download filename don't break GStreamer's uridecodebin).
    function fileUri(path) { return Logic.fileUri(path) }

    // Local file for a videoId if it's been downloaded (audio), else "".
    function localPathFor(videoId) { return Logic.localPath(backend.downloads, videoId) }
    function isDownloaded(videoId) { return app.localPathFor(videoId).length > 0 }

    // Start an offline audio download of a track (no-op if already downloaded).
    function downloadTrack(track) {
        if (!track || !track.videoId || app.isDownloaded(track.videoId))
            return
        backend.downloadTrack(track)
        app.dlActive = Logic.dlStarted(app.dlActive, track, qsTr("track"))
        app.showToast(qsTr("Downloading %1…").arg(track.title || qsTr("track")))
    }

    // Download a whole playlist/album. The engine queues them serially with pacing and reports
    // exactly which ids were queued (already-downloaded ones skipped); we mark just those pending
    // in dlActive so nothing gets stuck showing progress it'll never receive.
    function downloadAll(tracks) {
        if (!tracks || tracks.length === 0)
            return
        backend.downloadPlaylist(tracks, function(res) {
            var ids = (res && res.queued) ? res.queued : []
            var skipped = (res && res.skipped) ? res.skipped : 0
            app.dlActive = Logic.dlQueued(app.dlActive, tracks, ids, qsTr("track"))
            var toast = Logic.dlQueuedToast(ids.length, skipped)
            if (toast === "queued-skipped")
                app.showToast(qsTr("Queued %n song(s) (%1 already saved)…", "", ids.length).arg(skipped))
            else if (toast === "queued")
                app.showToast(qsTr("Queued %n song(s)…", "", ids.length))
            else
                app.showToast(qsTr("All songs already downloaded"))
        })
    }

    // Play a downloaded entry ({id,title,subtitle,thumb,artistId,path}) — a 1-item queue; the
    // local-file branch in startCurrentQueueItem picks up the offline copy.
    function playLocalDownload(entry) {
        if (!entry || !entry.id)
            return
        app.playQueueList([{ videoId: entry.id, title: entry.title || "",
                             subtitle: entry.subtitle || "", thumb: entry.thumb || "",
                             artistId: entry.artistId || "" }], 0)
    }

    function showToast(msg) {
        app.toastText = msg
        toastTimer.restart()
    }
    Timer { id: toastTimer; interval: 2500; onTriggered: app.toastText = "" }

    // More-page ACTION dispatcher (see MorePage.qml). No action rows in FinTune yet; the stub keeps
    // the converged MorePage's app.moreAction(key) reference safe if one is ever added.
    function moreAction(key) { }

    // Download progress / completion → update the in-flight map + toast. The completed list is
    // refreshed by Backend's own event handler (loadDownloads on download_done).
    Connections {
        target: backend
        onDownloadProgress: {                  // (videoId, kind, percent)
            if (kind !== "audio")
                return
            app.dlActive = Logic.dlProgress(app.dlActive, videoId, percent, qsTr("Downloading"))
        }
        onDownloadFinished: {                   // (videoId, kind, ok, message)
            var fin = Logic.dlFinished(app.dlActive, videoId)
            var was = fin.was                   // its title/artist, before we drop it from the map
            app.dlActive = fin.active
            if (kind === "audio") {
                app.showToast(ok ? qsTr("Downloaded") : qsTr("Download failed: %1").arg(message))
                if (ok)                          // stash its lyrics alongside the audio, for offline
                    app.backend.musicCacheLyrics(videoId, was ? was.title : "",
                                                 was ? was.subtitle : "", 0)
            }
        }
    }

    // Upscale a YouTube Music / Google art URL to a larger square. List thumbnails arrive small
    // (and get disk-cached); the Now Playing page asks for a big, crisp version instead.
    function artUrl(url, size) { return Logic.artUrl(url, size) }

    // Open the artist (channel) page for a browseId.
    function openArtist(browseId, name) {
        if (!browseId)
            return
        pageStack.push(Qt.resolvedUrl("pages/ArtistPage.qml"),
                       { browseId: browseId, artistName: name || "" })
    }

    // Route a tapped card/result to the right place: a song plays, an artist opens the artist
    // page, anything else (album / playlist / mix) opens its tracklist.
    function openBrowse(item) {
        var target = Logic.browseTarget(item)
        if (target === "song")
            app.playSong(item)
        else if (target === "artist")
            app.openArtist(item.browseId, item.title)
        else if (target === "playlist")
            pageStack.push(Qt.resolvedUrl("pages/PlaylistPage.qml"),
                { browseId: item.browseId, playlistTitle: item.title || "",
                  thumb: item.thumb || "" })
    }

    // Open a link pasted into Search (logic.js linkTarget). A song plays like a tapped search
    // result; its radio answer is asked first because it carries the song's own title, artist and
    // art, which a bare link doesn't. Playlists, albums and artists fill in their titles on load.
    function openLinkTarget(t, onDone) {
        if (t.target === "song") {
            backend.musicRadio(t.videoId, function(res) {
                var seed = Logic.trackById((res && res.tracks) || [], t.videoId)
                app.playSong(seed || { videoId: t.videoId, title: "", subtitle: "", thumb: "" })
                if (onDone) onDone()
            })
            return
        }
        app.openBrowse({ browseId: t.browseId, kind: t.target === "artist" ? "artist" : "", title: "" })
        if (onDone) onDone()
    }

    // Bring the Now Playing page forward without stacking duplicates.
    function openNowPlaying() {
        if (pageStack.currentPage && pageStack.currentPage.objectName === "nowPlaying")
            return
        pageStack.push(Qt.resolvedUrl("pages/NowPlayingPage.qml"))
    }

    Connections {
        target: backend
        // Drop answers for a track we've since moved off (tap A then B, or Next).
        onResolved: if (forId === app.npId) app.applyResolved(info)
        onResolveError: {
            if (forId !== app.npId)
                return
            app.npResolving = false
            app.skipFailedTrack()              // couldn't even resolve → move on
        }
    }

    // Start playing a resolved track (from a live resolve or the prefetch cache).
    function applyResolved(info) {
        app.npResolving = false
        app.npInfo = info
        if (app.npNormPending !== "" && app.npNormPending === app.npId)
            app.applyNormalization(app.npId, info)     // loudness from the resolve, or the fallback fetch
        app.npAudioIdx = 0
        app.npTriedMuxed = false
        app.playCurrentStep()
    }

    // Prefetch the NEXT queued track's stream info while the current one plays, so advancing is
    // instant. The engine dedups repeat prefetches, caches with a URL-expiry-derived TTL, and
    // runs on its own background thread — the UI's Python worker never blocks on this.
    function prefetchNext() {
        app.prefetchRadioTail()
        if (!app.hasNext)
            return
        // The track playNext() will actually land on: it hops over disliked ones when
        // "skip disliked" is on, so warming the literal next entry would waste a resolve.
        // A downloaded track plays from its local file and never resolves — nothing to warm.
        var id = Logic.prefetchId(app.playQueue, app.nextQueueIndex(), backend.downloads)
        if (id)
            backend.prefetchResolve(id)
    }

    // When the NEXT track is the last one in the queue, fetch its song radio now and append it
    // (without advancing), so the queue already continues when that track starts — instead of
    // paying a radio round-trip after the last track ends. Not under repeat-all / repeat-one (the
    // queue wraps / replays, radio is never reached); remembered per seed so a radio that returns
    // nothing new isn't re-asked on every prefetch.
    function prefetchRadioTail() {
        var seed = Logic.radioTailSeed(app.playQueue, app.playQueueIndex, app.radioLoading,
                                       backend.autoplay, app.repeatMode, app.radioTailSeed)
        if (!seed)
            return
        var snap = Logic.radioSnapshot(app.playQueue, "")
        app.radioTailSeed = seed
        app.radioTailAdvance = false
        app.radioLoading = true
        backend.musicRadio(seed, function(res) {
            app.radioLoading = false
            var advance = app.radioTailAdvance
            app.radioTailAdvance = false
            // The queue changed under the request (new queue, reorder, another append) → drop it.
            if (Logic.radioStale(snap, app.playQueue, app.npId))
                return
            var q = app.withRadio(res)
            if (q.length > app.playQueue.length) {
                app.playQueue = q
                if (advance) {                     // the last track already ended: carry on now
                    app.playQueueIndex += 1
                    app.startCurrentQueueItem(false)
                }
            }
        })
    }

    // Queue ran dry → continue with the current track's song radio (YouTube Music autoplay).
    function startRadioContinuation() {
        // The tail prefetch for this very track is still out: let its answer advance the queue.
        var act = Logic.continuationAction(app.radioLoading, app.npId, app.radioTailSeed,
                                           backend.autoplay)
        if (act === "wait") {
            app.radioTailAdvance = true
            return
        }
        if (act !== "fetch")
            return
        var seed = app.npId
        var snap = Logic.radioSnapshot(app.playQueue, seed)
        app.radioLoading = true
        backend.musicRadio(seed, function(res) {
            app.radioLoading = false
            // The queue / current track changed under the request (new album, skip) → drop it.
            if (Logic.radioStale(snap, app.playQueue, app.npId))
                return
            var q = app.withRadio(res)
            if (q.length > app.playQueue.length) {
                app.playQueue = q
                app.playQueueIndex += 1
                app.startCurrentQueueItem(false)
            }
            // else: radio gave nothing new → playback stops at the end.
        })
    }

    // A track failed to play at all (audio ladder + muxed exhausted, or resolve failed). Skip to
    // the next, but bound the streak so an all-failing queue doesn't spin forever.
    function skipFailedTrack() {
        app.npFailStreak += 1
        if (Logic.failAction(app.npFailStreak) === "next")
            app.playNext()
        else
            app.npError = qsTr("Couldn't play the next few tracks — stopped.")
    }

    // Walk the audio ladder (best codec first), then the muxed progressive stream (itag 18), then
    // give up. YouTube SABR-gates a codec per-video, so if one audio URL 403s we advance to the
    // next. Adaptive audio plays with audioOnly (no video decode); the muxed step turns audioOnly
    // off so the itag-18 video pad is consumed (no demuxer stall) while we play just its audio.
    function playCurrentStep() {
        var info = app.npInfo
        if (!info)
            return
        var step = Logic.ladderStep(info, app.npAudioIdx, app.npTriedMuxed, app.npReresolved,
                                    app.npId.length > 0)
        player.stop()
        player.userAgent = info.http_ua
        player.audioUrl = ""
        if (step.action === "audio") {
            player.audioOnly = true
            player.videoUrl = step.url
            player.play()
        } else if (step.action === "muxed") {
            app.npTriedMuxed = true
            player.audioOnly = false
            player.videoUrl = step.url
            player.play()
        } else if (step.action === "reresolve") {
            // Ladder + muxed exhausted. Before giving up, get ONE fresh resolve of THIS track —
            // its URLs may have gone fully stale (resumed after a long pause, or the proxy's
            // per-URL 403 refresh couldn't keep up). Fresh URLs, restart the ladder from the top.
            // Runs while backgrounded too, so music self-heals without the user looking.
            app.npReresolved = true
            app.npAudioIdx = 0
            app.npTriedMuxed = false
            app.npResolving = true
            backend.resolve(app.npId)      // resolved() → applyResolved() → playCurrentStep()
        } else {
            app.skipFailedTrack()          // fresh resolve didn't help either → skip the track
        }
    }

    Connections {
        target: player
        // A fetch/decode error → try the next rung of the ladder. playCurrentStep() ends by
        // skipping the track once everything's exhausted, so this can't loop forever.
        onErrorOccurred: {
            app.npAudioIdx += 1
            app.npError = ""
            app.playCurrentStep()
        }
        // Track finished → repeat-one replays it; otherwise advance the queue (album/playlist),
        // wrap on repeat-all, or start radio when it runs dry.
        onEnded: {
            if (Logic.endAction(app.repeatMode) === "replay")
                app.replayCurrent()
            else
                app.playNext()
        }
        // A track that actually starts playing clears the fail streak + any transient error.
        onPlayingChanged: if (player.playing) {
            app.npFailStreak = 0
            app.npReresolved = false       // played OK → allow a fresh re-resolve on a later stall
            app.npError = ""
        }
    }

    // SponsorBlock: poll the playhead while a track with segments is playing and act on any we're
    // inside. Polling (vs reacting to onPositionChanged) keeps a steady cadence regardless of how
    // often the engine emits position, and defers seek() out of the position signal — no re-entrancy.
    Timer {
        id: sponsorSkipTimer
        interval: 300
        repeat: true
        running: player.playing && backend.sponsorBlock
                 && app.npSponsorSegments && app.npSponsorSegments.length > 0
        onTriggered: app.checkSponsorSkip()
    }

    // --- Docked mini-player: floats over every page, tap to open Now Playing ---
    Item {
        id: miniPlayer
        z: 1000
        anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
        height: Theme.itemSizeMedium
        // Hidden while the full Now Playing page is up (redundant there), and on pages that opt out
        // via hideDock (More + its utility pages) so it can't cover their fixed bottom controls.
        visible: app.npActive
                 && !(pageStack.currentPage && pageStack.currentPage.objectName === "nowPlaying")
                 && !(pageStack.currentPage && pageStack.currentPage.hideDock === true)

        Rectangle {
            anchors.fill: parent
            color: Theme.overlayBackgroundColor
            opacity: 0.95
        }
        Rectangle {                   // thin accent line along the top edge
            anchors { left: parent.left; right: parent.right; top: parent.top }
            height: Math.max(2, Math.round(2 * Theme.pixelRatio))
            color: Theme.highlightColor
        }
        MouseArea {
            anchors.fill: parent
            onClicked: app.openNowPlaying()
        }
        Image {
            id: mpArt
            anchors {
                left: parent.left; leftMargin: Theme.horizontalPageMargin
                verticalCenter: parent.verticalCenter
            }
            width: Theme.itemSizeSmall; height: width
            fillMode: Image.PreserveAspectCrop
            clip: true
            asynchronous: true
            sourceSize: Qt.size(width, height)   // #9: decode to the display box, not full res
            source: app.npThumb
            Rectangle {               // placeholder tint when there's no art yet
                anchors.fill: parent
                visible: mpArt.status !== Image.Ready
                color: Theme.rgba(Theme.highlightBackgroundColor, 0.3)
            }
        }
        Column {
            anchors {
                left: mpArt.right; leftMargin: Theme.paddingMedium
                right: mpPlay.left; rightMargin: Theme.paddingMedium
                verticalCenter: parent.verticalCenter
            }
            Label {
                width: parent.width
                text: app.npTitle
                truncationMode: TruncationMode.Fade
                font.pixelSize: Theme.fontSizeSmall
                color: Theme.primaryColor
            }
            Label {
                width: parent.width
                text: app.npResolving ? qsTr("Loading…") : app.npArtist
                truncationMode: TruncationMode.Fade
                font.pixelSize: Theme.fontSizeExtraSmall
                color: Theme.secondaryColor
            }
        }
        IconButton {
            id: mpPlay
            anchors {
                right: parent.right; rightMargin: Theme.horizontalPageMargin
                verticalCenter: parent.verticalCenter
            }
            icon.source: player.playing ? "image://theme/icon-m-pause"
                                        : "image://theme/icon-m-play"
            enabled: !app.npResolving
            onClicked: app.togglePlay()
        }
    }

    // Transient download toast — sits just above the mini-player.
    Rectangle {
        id: toast
        z: 1100
        visible: app.toastText.length > 0
        anchors {
            left: parent.left; right: parent.right
            bottom: parent.bottom
            bottomMargin: miniPlayer.visible ? miniPlayer.height : 0
        }
        height: toastLabel.paintedHeight + 2 * Theme.paddingMedium
        color: Theme.rgba(Theme.highlightDimmerColor, 0.95)
        Label {
            id: toastLabel
            anchors {
                left: parent.left; right: parent.right
                verticalCenter: parent.verticalCenter
                leftMargin: Theme.horizontalPageMargin
                rightMargin: Theme.horizontalPageMargin
            }
            text: app.toastText
            wrapMode: Text.Wrap
            font.pixelSize: Theme.fontSizeSmall
            color: Theme.primaryColor
        }
    }
}
