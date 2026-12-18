import QtQuick 2.0
import Nemo.Notifications 1.0

// The "now playing" pop-up: a short banner with the song's title and artist, like the lockscreen
// media info, for a glance while the app is in the background. Transient, so it never piles up in
// the notification list; one object, so a new song replaces the previous banner. Loaded by a
// Loader in harbour-fintune.qml, so a device without Nemo.Notifications just goes without.
Notification {
    id: banner
    appName: "FinTune"
    appIcon: "harbour-fintune"
    isTransient: true

    function announce(title, artist) {
        var head = title || qsTr("Now playing")
        banner.summary = head
        banner.body = artist || ""
        banner.previewSummary = head
        banner.previewBody = artist || ""
        banner.publish()
        console.log("FinTune: now-playing pop-up published, id " + banner.replacesId)
    }
}
