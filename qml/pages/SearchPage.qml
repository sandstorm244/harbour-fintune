import QtQuick 2.0
import Sailfish.Silica 1.0
import "../logic.js" as Logic

// Music search — works signed out. Tap a result to play it through the audio engine.
// The SearchField is kept OUTSIDE the ListView: as a list header it lost active focus on every
// results update (the view re-lays-out its header), which dismissed the keyboard mid-typing.
Page {
    id: page
    allowedOrientations: Orientation.All

    property var results: []
    property bool searching: false
    property string errorText: ""
    property string query: ""
    // A pasted YouTube link instead of a query (logic.js linkTarget): no search runs, Enter opens it.
    readonly property var link: Logic.linkTarget(query)
    property bool opening: false

    function openLink() {
        if (!page.link || page.opening)
            return
        var q = page.query
        page.opening = true
        if (page.link.target) {
            app.openLinkTarget(page.link, function() { page.opening = false })
            return
        }
        // No id in the link (an @handle): YouTube's resolver says what it is.
        app.backend.musicResolveLink(q.trim(), function(res) {
            if (page.query !== q) { page.opening = false; return }   // the text changed meanwhile
            if (res.ok) {
                app.openLinkTarget(res, function() { page.opening = false })
            } else {
                page.opening = false
                page.errorText = qsTr("That link doesn't point to a song, album, playlist or artist.")
            }
        })
    }

    Connections {
        target: app.backend
        onMusicResults: {
            page.searching = false
            if (page.link)
                return    // a search that was in flight before a link was pasted
            page.errorText = ""
            page.results = items
        }
        onMusicError: {
            page.searching = false
            page.errorText = message
        }
    }

    // Debounce so we don't fire a request on every keystroke.
    Timer {
        id: debounce
        interval: 450
        onTriggered: {
            var q = page.query.trim()
            if (q.length === 0 || page.link) { page.results = []; page.searching = false; return }
            page.searching = true
            app.backend.musicSearch(q)
        }
    }

    SearchField {
        id: searchField
        anchors { top: parent.top; left: parent.left; right: parent.right }
        placeholderText: qsTr("Search or paste a link")
        inputMethodHints: Qt.ImhNoAutoUppercase | Qt.ImhNoPredictiveText
        EnterKey.iconSource: page.link ? "image://theme/icon-m-enter-accept" : "image://theme/icon-m-enter-close"
        EnterKey.onClicked: { if (page.link) page.openLink(); else focus = false }
        onTextChanged: { page.query = text; page.errorText = ""; debounce.restart() }
        Component.onCompleted: forceActiveFocus()
    }

    SilicaListView {
        id: list
        anchors {
            top: searchField.bottom; bottom: parent.bottom
            left: parent.left; right: parent.right
        }
        clip: true
        bottomMargin: app.npActive ? Theme.itemSizeMedium : 0

        header: Column {
            width: list.width
            BusyIndicator {
                anchors.horizontalCenter: parent.horizontalCenter
                size: BusyIndicatorSize.Medium
                running: page.searching || page.opening
                visible: running
            }
            Label {
                x: Theme.horizontalPageMargin
                width: parent.width - 2 * Theme.horizontalPageMargin
                visible: !!page.link && !page.opening && page.errorText.length === 0
                text: qsTr("Press Enter to open this link.")
                color: Theme.secondaryHighlightColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.fontSizeSmall
            }
            Label {
                x: Theme.horizontalPageMargin
                width: parent.width - 2 * Theme.horizontalPageMargin
                visible: page.errorText.length > 0
                text: page.errorText
                color: Theme.errorColor
                wrapMode: Text.Wrap
                font.pixelSize: Theme.fontSizeSmall
            }
        }

        model: page.results

        delegate: ListItem {
            id: item
            contentHeight: Theme.itemSizeLarge
            property bool isSong: !!(modelData.videoId && modelData.videoId.length)
            property bool isBrowse: !!(modelData.browseId && modelData.browseId.length)
            enabled: item.isSong || item.isBrowse
            // A song plays; an artist opens the artist page; an album/playlist opens its tracklist.
            onClicked: app.openBrowse(modelData)

            // Long-press actions — songs only.
            menu: item.isSong ? songMenu : null
            Component {
                id: songMenu
                ContextMenu {
                    MenuItem { text: qsTr("Play next"); onClicked: app.queueInsertNext(modelData) }
                    MenuItem { text: qsTr("Add to queue"); onClicked: app.queueAppend(modelData) }
                    MenuItem { text: qsTr("Add to playlist"); onClicked: app.addToPlaylist(modelData) }
                    MenuItem {
                        text: app.isDownloaded(modelData.videoId) ? qsTr("Remove download") : qsTr("Download")
                        onClicked: app.isDownloaded(modelData.videoId)
                                   ? app.backend.deleteDownload(modelData.videoId, "audio")
                                   : app.downloadTrack(modelData)
                    }
                    MenuItem { text: qsTr("Like")
                        onClicked: app.backend.musicRate(modelData.videoId, "LIKE") }
                    MenuItem { text: qsTr("Dislike")
                        onClicked: app.backend.musicRate(modelData.videoId, "DISLIKE") }
                }
            }

            Image {
                id: art
                anchors {
                    left: parent.left; leftMargin: Theme.horizontalPageMargin
                    verticalCenter: parent.verticalCenter
                }
                width: Theme.itemSizeMedium; height: width
                fillMode: Image.PreserveAspectCrop
                clip: true
                asynchronous: true
                sourceSize: Qt.size(width, height)   // #9: decode to the display box, not full res
                source: modelData.thumb || ""
                Rectangle {
                    anchors.fill: parent
                    visible: art.status !== Image.Ready
                    color: Theme.rgba(Theme.highlightBackgroundColor, 0.25)
                }
            }

            // Type tag on the right for non-song results, so the combined feed stays scannable.
            Label {
                id: kindLbl
                visible: modelData.kind && modelData.kind !== "song"
                anchors {
                    right: parent.right; rightMargin: Theme.horizontalPageMargin
                    verticalCenter: parent.verticalCenter
                }
                text: modelData.kind === "artist" ? qsTr("Artist")
                      : modelData.kind === "album" ? qsTr("Album")
                      : modelData.kind === "playlist" ? qsTr("Playlist") : ""
                font.pixelSize: Theme.fontSizeExtraSmall
                color: Theme.secondaryColor
            }

            Column {
                anchors {
                    left: art.right; leftMargin: Theme.paddingMedium
                    right: kindLbl.visible ? kindLbl.left : parent.right
                    rightMargin: Theme.paddingMedium
                    verticalCenter: parent.verticalCenter
                }
                Label {
                    width: parent.width
                    text: modelData.title || ""
                    truncationMode: TruncationMode.Fade
                    color: item.highlighted ? Theme.highlightColor : Theme.primaryColor
                }
                Label {
                    width: parent.width
                    visible: !!(modelData.subtitle && modelData.subtitle.length)
                    text: modelData.subtitle || ""
                    truncationMode: TruncationMode.Fade
                    font.pixelSize: Theme.fontSizeExtraSmall
                    color: Theme.secondaryColor
                }
            }
        }

        ViewPlaceholder {
            enabled: !page.searching && page.results.length === 0
                     && page.query.trim().length === 0
            text: qsTr("Search YouTube Music")
            hintText: qsTr("Songs, artists, albums — no sign-in needed to play.")
        }

        VerticalScrollDecorator { }
    }
}
