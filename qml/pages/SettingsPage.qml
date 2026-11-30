import QtQuick 2.0
import Sailfish.Silica 1.0

Page {
    id: page

    property string serverInput: ""
    property string tokenInput: ""
    property string testResult: ""
    property bool testOk: false
    property bool testing: false

    Component.onCompleted: {
        page.serverInput = client.serverUrl()
        page.tokenInput = client.token()
    }

    Connections {
        target: client

        onHealthResult: {
            page.testing = false
            if (ok) {
                var data = JSON.parse(json)
                page.testOk = true
                page.testResult = (data.version || "bridge") + " · " + (data.projects || 0) + " " + qsTr("projects reachable")
            } else {
                page.testOk = false
                page.testResult = error
            }
        }
    }

    SilicaFlickable {
        id: flick
        anchors.fill: parent
        contentWidth: width
        contentHeight: header.height + col.implicitHeight + Theme.paddingLarge

        // SilicaFlickable (Flickable) has NO `header` property — assigning
        // one is a hard QML error ("Cannot assign to non-existent property
        // header") that aborts page loading ("Could not load page").
        // Official Silica pattern (see Silica's own ColorPickerPage.qml):
        // the header is a plain child item, the body anchors below it, and
        // contentHeight = header.height + body.
        // (Only SilicaListView/ListView has a real `header` property.)
        PageHeader {
            id: header
            title: qsTr("Settings")
            IconButton {
                icon.source: "image://theme/icon-m-back"
                onClicked: pageStack.pop()
            }
        }

        Column {
            id: col
            anchors {
                top: header.bottom
                topMargin: Theme.paddingMedium
                left: parent.left
                leftMargin: Theme.horizontalPageMargin
                right: parent.right
                rightMargin: Theme.horizontalPageMargin
            }
            width: parent.width - 2 * Theme.horizontalPageMargin
            spacing: Theme.paddingMedium

            Label {
                text: qsTr("Bridge server")
                color: Theme.secondaryColor
            }
            TextField {
                text: page.serverInput
                onTextChanged: page.serverInput = text
                // NOTE: no inputMethodHints here — on SFOS 5.x (Qt 5.6) the QML
                // `Qt` object only exposes Qt.ImhNone / Qt.ImhHiddenText; any
                // other Qt.Imh* value is undefined (non-fatal warning, lost hint).
            }

            Label {
                text: qsTr("Token")
                color: Theme.secondaryColor
            }
            TextField {
                text: page.tokenInput
                onTextChanged: page.tokenInput = text
                // Mask the token. SFOS 5.x (Qt 5.6): use echoMode (the Qt 5.14+
                // 'password' property does not exist on this stack).
                echoMode: TextInput.Password
            }

            Button {
                text: qsTr("Save")
                onClicked: {
                    client.setServerUrl(page.serverInput)
                    client.setToken(page.tokenInput)
                }
            }

            Button {
                text: page.testing ? qsTr("Testing…") : qsTr("Test connection")
                enabled: !page.testing
                onClicked: {
                    client.setServerUrl(page.serverInput)
                    client.setToken(page.tokenInput)
                    page.testing = true
                    page.testResult = ""
                    client.testConnection()
                }
            }

            Label {
                text: page.testResult
                visible: page.testResult !== ""
                wrapMode: Text.Wrap
                width: parent.width
                color: page.testOk ? Theme.highlightColor : Theme.errorColor
            }

            Label {
                text: qsTr("Font size")
                color: Theme.secondaryColor
            }

            // Chat text scale, persisted immediately (no Save button needed).
            // Range 0.8–1.6 in 0.1 steps; Client clamps to 0.5–2.0 anyway.
            //
            // NOTE: this is SILICA's Slider (import Sailfish.Silica), NOT
            // QtQuick.Controls' Slider. Silica's API is value/
            // minimumValue/maximumValue/stepSize and it has NO
            // pressed/moved/released signals — using Controls-style
            // "from"/"to"/"onMoved" is a hard load-time error
            // ("Cannot assign to non-existent property onMoved") that kills
            // the whole page ("Page loading failed"). Use onValueChanged.
            Row {
                width: parent.width
                spacing: Theme.paddingMedium
                Slider {
                    id: fontSlider
                    anchors.verticalCenter: parent.verticalCenter
                    width: parent.width - 100
                    minimumValue: 0.8
                    maximumValue: 1.6
                    stepSize: 0.1
                    value: client.fontScale
                    // Property ASSIGNMENT, NOT a method call: setFontScale() is
                    // only the Q_PROPERTY WRITE handler, not Q_INVOKABLE, so in
                    // Qt5 QML `client.setFontScale(v)` is "not a function". The
                    // property-set path (`client.fontScale = v`) is what works.
                    onValueChanged: client.fontScale = value
                }
                Label {
                    anchors.verticalCenter: parent.verticalCenter
                    text: Math.round(client.fontScale * 100) + "%"
                    color: Theme.secondaryColor
                }
            }

            // Live preview at the exact size the chat view will use.
            Label {
                text: qsTr("Aa — sample chat text at the selected size")
                width: parent.width
                wrapMode: Text.Wrap
                font.pixelSize: Theme.fontSizeLarge * client.fontScale
            }

            Label {
                text: qsTr("The bridge runs on the machine where Bionic runs (default port 8443), e.g. its LAN or Tailscale IP: http://<bridge-host>:8443")
                color: Theme.secondaryColor
                wrapMode: Text.Wrap
                width: parent.width
            }
        }
    }
}
