import QtQuick 2.0
import Sailfish.Silica 1.0

Page {
    id: page

    // ---------------- data contract ----------------
    // The bridge emits entries with kind: user | assistant | reasoning |
    // tool_call | tool_result | system | approval. This page groups them into
    // "views": user/assistant bubbles, "thinking" cards (reasoning),
    // "toolgroup" cards (consecutive tool_call + tool_result runs) and
    // "line" (system / approval).

    property string projectId: ""
    property string sessionId: ""

    property string sessionName: ""
    property bool sessionActive: false
    property bool loading: true
    property string errorText: ""

    property bool hasPending: false
    property string approvalTitle: ""
    property string approvalDesc: ""
    property bool approvalSending: false
    property string approvalStatus: ""

    // Expanded state survives model rebuilds, keyed by entry signature.
    property var expandedSigs: ({})

    ListModel { id: entryModel }

    // Choice buttons for a pending approval (value + label), populated from
    // the bridge's pendingApproval.choices on each transcript refresh.
    ListModel { id: choiceModel }

    // ---------------- theme ----------------
    // SOLID per-theme palette (neutral grays, Bionic-style) — verified on
    // the emulator: solid colors composite exactly as written, but
    // semi-transparent (Theme.rgba) colors composite DARKER than their
    // nominal alpha on this stack, so alpha-tinted surfaces are not
    // predictable. Key the palette on the system theme:
    //   Theme.colorScheme === 0  →  LightOnDark  (dark system)
    //   Theme.colorScheme === 1  →  DarkOnLight  (light system)
    // (0 = LightOnDark is the raw enum value; Theme.LightOnDark also works
    // — stock ApplicationWindow.qml does exactly this comparison.)
    //
    // GOTCHA (learned the hard way, cost a phone round-trip): the first
    // attempt used `Theme.colorScheme === Theme.Dark` — that constant does
    // NOT exist, so the comparison was always false and the page silently
    // rendered the light palette in every theme. The working constants are
    // LightOnDark / DarkOnLight only.
    readonly property bool darkMode: Theme.colorScheme === 0
    property color bgColor: darkMode ? "#18181B" : "#FCFCFC"
    property color fgColor: darkMode ? "#F5F5F6" : "#18181B"
    property color mutedColor: darkMode ? "#A1A1AA" : "#52525B"
    // User bubble: dark purple + white text in BOTH themes — deliberately
    // distinct from the assistant's neutral-gray bubble so it's obvious who
    // is who at a glance.
    property color userBubbleColor: "#4A2E63"
    property color userTextColor: "#FFFFFF"
    property color assistBubbleColor: darkMode ? "#202024" : "#F0F0F1"
    property color cardBgColor: darkMode ? "#1F1F23" : "#F5F5F6"
    property color cardBorderColor: darkMode ? "#3A3A41" : "#D9D9DE"
    property color brandColor: "#7171E8"

    // Gap between stacked elements inside the approval card's free-form
    // choice block.
    readonly property int ffGap: 10
    // NOTE (0.1.0-32): the approval card no longer does manual row-offset
    // math with fixed constants (buttonRowH / ffLabelH / ffInputH /
    // ffSubmitH / ffBlockH / choiceH / choiceOffset / choicesTotal are all
    // GONE). Fixed constants chronically under-allocated rows at non-default
    // font scales, so the next delegate's opaque background overlapped the
    // card (dead input, clipped Submit). The card is now a real Column whose
    // every height is a measured implicit height — same pattern as the chat
    // body itself (Column + Repeater, proven since 0.1.0-30).

    // ---------------- user font scale ----------------
    // Settings → Font size (persisted by Client in QSettings, default 1.0,
    // clamped 0.5–2.0). All chat text sizes derive from the Theme sizes ×
    // this scale, so the small/medium/large hierarchy is preserved and the
    // binding updates live while the user drags the slider.
    readonly property real fontScale: client.fontScale
    readonly property int fontLarge: Math.round(Theme.fontSizeLarge * fontScale)
    readonly property int fontMedium: Math.round(Theme.fontSizeMedium * fontScale)
    readonly property int fontSmall: Math.round(Theme.fontSizeSmall * fontScale)

    // ---------------- copy + follow-latest state ----------------
    // "Copied to clipboard" toast (bottom-center). Driven by copyToastText.
    property string copyToastText: ""

    // ---------------- prompt-sending (M3b) state ----------------
    property bool sending: false
    property string sendStatus: ""
    property string lastPrompt: ""

    // atBottomNow: read the live scroll position (all valid Flickable props).
    // Used to decide whether to keep following the newest message after a
    // poll refresh, so a user reading older messages isn't yanked back down.
    function atBottomNow() {
        var maxScroll = list.contentHeight - list.height
        return maxScroll <= 1 || list.contentY >= maxScroll - 1
    }

    // firstLoad: on the FIRST open, put the newest message's first line at the
    // TOP of the viewport (so a long latest reply reads from its start, not
    // just its tail). After that, only keep following the bottom if the user
    // was already there.
    property bool firstLoad: true
    // True while the pending scroll should top-align the newest message (set on
    // the first open; cleared on each later follow refresh). Drives the timer
    // below.
    property bool pendingTopAlignLast: false
    // Rendered height of the LAST delegate (the newest message), reported by
    // the delegate via onHeightChanged (see delegate below). itemAt() is NOT
    // usable for this on this stack: it returns null until the dynamic-height
    // items have fully laid out, so we track the height directly instead.
    property int lastItemHeight: 0
    // Bounded retry counter for the top-align measure (layout may need a few
    // event-loop passes; see topAlignMeasureTimer).
    property int __taTries: 0

    // lastEntriesSig: a signature of the last transcript we rendered. A poll
    // that returns an IDENTICAL transcript is a no-op and must NOT re-clear /
    // re-append the model (that reflow + the follow-latest re-pin is what made
    // the view "jump up and down" while open). Only a real change re-renders.
    property string lastEntriesSig: ""

    // lastApprovalSig: signature of the pending-approval payload currently in
    // choiceModel. The choice model must NOT be rebuilt on every poll — see
    // onTranscriptResult below (a rebuild destroys the card's TextField and
    // kills its focus mid-typing).
    property string lastApprovalSig: ""

    // Delayed scroll: calling positionViewAtEnd()/positionViewAt() right after
    // populating the model is unreliable — the dynamic-height items aren't laid
    // out yet (contentHeight is still stale/estimated), so the view lands at the
    // TOP. Qt.callLater fires BEFORE the layout pass, so it has the same problem.
    // A short single-shot Timer fires on a later event-loop pass, by which time
    // the Column has real item heights and the position sticks.
    Timer {
        id: scrollBottomTimer
        interval: 250
        repeat: false
        triggeredOnStart: false
        onTriggered: {
            // First open: top-align the NEWEST message (see scrollToNewestTop)
            // so the user reads a long latest reply from its start. Later
            // refreshes: keep the previous "pin to the very bottom" follow
            // behaviour (only reached when the user was already at the bottom,
            // per the refresh handler).
            if (page.pendingTopAlignLast && entryModel.count > 0)
                page.scrollToNewestTop()
            else
                list.contentY = Math.max(0, list.contentHeight - list.height)
        }
    }

    // NOTE: the chat body is a SilicaFlickable (release 30) — it exposes a
    // writable contentY but NOT positionViewAtEnd()/positionViewAt(index) (those
    // are ListView-only) and NOT firstVisibleIndex. itemAt() is ALSO unreliable
    // for the LAST item: it returns null until the dynamic-height delegates have laid
    // out, so measuring it there fails on a tall newest message (verified:
    // measuredH=0 on a 120-line reply). Instead the delegate reports its own
    // rendered height to page.lastItemHeight (see the delegate below,
    // onHeightChanged), and we top-align from THAT. contentHeight -
    // lastItemHeight == the height of all the OTHER items == the top of the
    // last item, so it is correct as soon as lastItemHeight is non-zero (even
    // mid-layout of the last item). We retry a few times (bounded) until the
    // last delegate has a height, so a long reply top-aligns from its start.
    Timer {
        id: topAlignMeasureTimer
        interval: 80
        repeat: false
        triggeredOnStart: false
        onTriggered: page.topAlignLastToViewportTop()
    }

    function scrollToNewestTop() {
        page.__taTries = 0
        // Flickable has no positionViewAtEnd(); snap to the very bottom so the
        // newest delegate is laid out and reports its height.
        list.contentY = Math.max(0, list.contentHeight - list.height)
        topAlignMeasureTimer.restart()
    }

    // Put the newest (last) delegate's TOP at the viewport top. Uses the
    // delegate-reported page.lastItemHeight (see above), not itemAt().
    function topAlignLastToViewportTop() {
        var h = page.lastItemHeight
        if (h > 0) {
            if (h < list.height) {
                // Newest message FITS on screen → scroll fully down so its
                // bottom sits at the viewport bottom (no dead space below).
                list.contentY = Math.max(0, list.contentHeight - list.height)
            } else {
                // Taller than the viewport → top-align it (its start readable).
                list.contentY = Math.max(0, list.contentHeight - h)
            }
        } else if (page.__taTries < 40) {
            // Layout not ready yet (last delegate still has no height). Keep the
            // last item in view and retry on a later event-loop pass.
            page.__taTries++
            list.contentY = Math.max(0, list.contentHeight - list.height)
            topAlignMeasureTimer.restart()
        }
    }

    function showCopied(msg) {
        page.copyToastText = msg
        copyToast.opacity = 1
        copyToastTimer.restart()
    }

    // Copy the item's text to the system clipboard. Prefer the plain-text form
    // (model.text) so the clipboard holds clean text, not HTML markup.
    function copyItemText(plain, rich) {
        var t = (plain !== "" ? plain : (rich !== "" ? rich : ""))
        if (t === "") {
            page.showCopied(qsTr("Nothing to copy"))
            return
        }
        var res = client.copyToClipboard(t)
        page.showCopied(res.indexOf("OK") === 0
                        ? qsTr("Copied to clipboard")
                        : qsTr("Clipboard unavailable"))
    }

    // ---------------- helpers ----------------

    function formatDuration(ms) {
        var s = Math.floor(Number(ms || 0) / 1000)
        var h = Math.floor(s / 3600)
        var m = Math.floor((s % 3600) / 60)
        var sec = s % 60
        if (h > 0)
            return h + "h " + m + "m"
        if (m > 0)
            return m + "m " + sec + "s"
        return sec + "s"
    }

    function setExpanded(sig, value) {
        if (sig === "" || sig === undefined)
            return
        if (value)
            page.expandedSigs[sig] = true
        else
            delete page.expandedSigs[sig]
    }

    function formatToolCalls(calls) {
        var out = ""
        for (var i = 0; i < calls.length; i++) {
            var c = calls[i]
            out += c.tool
            if (c.args && c.args.length > 0)
                out += "\n" + c.args
            if (c.result && c.result.length > 0)
                out += "\n—\n" + c.result
            if (i < calls.length - 1)
                out += "\n\n"
        }
        return out
    }

    function buildItems(entries) {
        var items = []
        var i = 0
        while (i < entries.length) {
            var e = entries[i]
            var kind = e.kind || ""
            if (kind === "tool_call" || kind === "tool_result") {
                var calls = []
                var cur = null
                while (i < entries.length
                       && (entries[i].kind === "tool_call" || entries[i].kind === "tool_result")) {
                    if (entries[i].kind === "tool_call") {
                        cur = { tool: entries[i].tool || "tool",
                                args: entries[i].args || "",
                                result: "" }
                        calls.push(cur)
                    } else {
                        // tool_result (possibly orphaned by window slicing)
                        if (cur) {
                            cur.result = entries[i].text || ""
                        } else {
                            cur = { tool: "result", args: "", result: entries[i].text || "" }
                            calls.push(cur)
                        }
                    }
                    i++
                }
                var first = calls.length > 0 ? calls[0] : null
                items.push({
                    "view": "toolgroup",
                    "count": calls.length,
                    "text": formatToolCalls(calls),
                    "sig": "tg|" + calls.length + "|" + (first ? first.tool : "")
                           + "|" + (first ? String(first.args).slice(0, 32) : "")
                })
                continue
            }
            if (kind === "reasoning") {
                items.push({
                    "view": "thinking",
                    "text": e.text || "",
                    "sig": "th|" + i + "|" + String(e.text || "").slice(0, 32)
                })
                i++
                continue
            }
            if (kind === "user") {
                items.push({ "view": "user", "text": e.text || "", "html": e.html || "" })
                i++
                continue
            }
            if (kind === "assistant") {
                // Bionic's entry order stores the assistant reply FIRST and the
                // reasoning (thinking) right after it, so the thinking would
                // render below the reply. Bionic's convention (and the user)
                // wants thinking ABOVE the reply → emit the leading reasoning
                // card(s) before the assistant bubble, then consume them.
                var j = i + 1
                var lead = []
                while (j < entries.length && entries[j].kind === "reasoning") {
                    lead.push(entries[j].text || "")
                    j++
                }
                for (var r = 0; r < lead.length; r++) {
                    items.push({ "view": "thinking", "text": lead[r],
                                 "sig": "th|" + i + "|" + r + "|" + String(lead[r]).slice(0, 32) })
                }
                items.push({ "view": "assistant", "text": e.text || "", "html": e.html || "" })
                i = j
                continue
            }
            if (kind === "compacted") {
                // Expandable card: summary text (markdown) + "worked for" line.
                items.push({
                    "view": "compacted",
                    "text": e.summary || "",
                    "html": e.summaryHtml || "",
                    "subline": e.workedForMs ? formatDuration(e.workedForMs) : "",
                    "sig": "cp|" + i + "|" + String(e.summary || "").slice(0, 32)
                })
                i++
                continue
            }
            if (kind === "approval") {
                var title = e.title || qsTr("Approval")
                var desc = e.description || ""
                if (e.answered) {
                    items.push({ "view": "line",
                                 "text": title + (desc !== "" ? " — " + desc : "")
                                        + " — " + qsTr("answered"),
                                 "highlight": false })
                } else {
                    // Pending approval → interactive card in the CONTENT list
                    // (not the header). The header does not reflow to fit
                    // dynamically-appearing children on this Qt 5.6 stack, so the
                    // buttons must live where per-item height is explicit.
                    items.push({ "view": "approval",
                                 "title": title,
                                 "desc": desc,
                                 "sig": "ap|" + i })
                }
                i++
                continue
            }
            items.push({ "view": "line", "text": e.text || "", "highlight": false })
            i++
        }
        return items
    }

    // Action endpoints (prompt / approve): the bridge answers HTTP 200 even
    // when the CDP action FAILED, reporting the failure in the body
    // (top-level ok:false, detail in cdp.error — e.g. "Bionic CDP
    // unreachable"). The C++ client only knows the transport result (HTTP
    // 2xx), so HTTP success alone is NOT success for actions: inspect the
    // body. A body without an explicit ok:false counts as success (keeps
    // older/mock bridges working).
    function actionOutcome(json) {
        var out = { ok: true, error: "", queued: false }
        if (json === undefined || json === null || json === "")
            return out
        var d = null
        try { d = JSON.parse(json) } catch (e) { return out }
        if (!d || typeof d !== "object")
            return out
        if (d.ok === false) {
            out.ok = false
            out.error = (d.cdp && d.cdp.error) ? String(d.cdp.error)
                       : (d.error ? String(d.error) : "")
        }
        if (d.cdp && d.cdp.send)
            out.queued = !!(d.cdp.send.queued)
        return out
    }

    function refresh() {
        // Guard: never fetch with empty ids (the timer is always-on, see below,
        // and this also covers any early fire before the ids are set).
        if (page.projectId === "" || page.sessionId === "")
            return
        client.fetchTranscript(page.projectId, page.sessionId, 150)
    }

    // ---------------- diff-based model update (release 30) ----------------
    // The chat body is now a Flickable + Column + Repeater (see below), so
    // EVERY delegate is live at all times. A full clear()+append() on every
    // 2.5s poll would tear down and rebuild every item (flicker/jank on the
    // phone while the agent is streaming). Instead, update in place:
    //   - set(i) only for rows whose content actually changed
    //   - append new tail rows
    //   - remove stale tail rows
    // `expanded` is deliberately NOT compared: it is the user's live UI state
    // (card.cardExpanded), synced from expandedSigs at row creation; a model
    // refresh must not clobber a card the user just expanded/collapsed.
    function modelRow(it) {
        return {
            "view": it.view,
            "text": it.text || "",
            "html": it.html || "",
            "subline": it.subline || "",
            "count": it.count || 0,
            "sig": it.sig || "",
            "highlight": it.highlight === true,
            "expanded": (it.sig !== "" && page.expandedSigs[it.sig] === true),
            "title": it.title || "",
            "desc": it.desc || ""
        }
    }
    function rowChanged(cur, it) {
        if (!cur)
            return true
        return cur.view !== it.view
            || cur.text !== (it.text || "")
            || cur.html !== (it.html || "")
            || cur.subline !== (it.subline || "")
            || cur.count !== (it.count || 0)
            || cur.sig !== (it.sig || "")
            || cur.highlight !== (it.highlight === true)
            || cur.title !== (it.title || "")
            || cur.desc !== (it.desc || "")
    }
    function applyItems(items) {
        var oldCount = entryModel.count
        var newCount = items.length
        var minLen = Math.min(oldCount, newCount)
        var i
        for (i = 0; i < minLen; i++) {
            if (page.rowChanged(entryModel.get(i), items[i]))
                entryModel.set(i, page.modelRow(items[i]))
        }
        for (i = minLen; i < newCount; i++)
            entryModel.append(page.modelRow(items[i]))
        if (oldCount > newCount)
            entryModel.remove(newCount, oldCount - newCount)
    }

    function sendApproval(choice) {
        if (page.approvalSending || choice === "")
            return
        page.approvalSending = true
        page.approvalStatus = qsTr("Sending to Bionic…")
        client.approveChoice(page.projectId, page.sessionId, choice)
    }

    // Free-form choice ("No, tell the agent to do something else"): send the
    // typed instruction so the bridge can drive Bionic's instruction editor +
    // Submit over CDP.
    function sendApprovalFreeForm(choice, text) {
        if (page.approvalSending || choice === "" || text.trim() === "")
            return
        page.approvalSending = true
        page.approvalStatus = qsTr("Sending to Bionic…")
        client.approveChoice(page.projectId, page.sessionId, choice, text)
    }

    // Send a prompt to the agent (M3b). Clears the composer, POSTs to the
    // bridge /prompt route (which drives Bionic's own composer over CDP), and
    // refreshes the transcript on success so the new turn shows up.
    function doSend() {
        var t = compText.text.trim()
        if (t === "" || page.sending)
            return
        page.lastPrompt = t
        page.sending = true
        page.sendStatus = qsTr("Sending…")
        compText.text = ""
        client.sendPrompt(page.projectId, page.sessionId, t)
    }

    Component.onCompleted: refresh()

    // Soft polling: always-on (running: true), matching ProjectsPage and
    // SessionsPage. IMPORTANT — two bugs fixed here (both reported on phone):
    //   1. "chat open but nothing auto-updates": the timer was gated on
    //      page.sessionActive, which goes false the moment the agent finishes a
    //      turn; that stops the timer, and since the timer is what re-detects
    //      the agent coming back to life, it deadlocks. So it must NOT gate on
    //      the bridge's `active` hint.
    //   2. `running: page.active` was tried as the "only while visible" gate,
    //      but on this Qt 5.6 / Silica stack page.active did not reliably track
    //      the topmost page (the timer never fired while the chat was showing,
    //      confirmed by the mock log: 319 projects + 396 sessions polls, but
    //      only 4 transcript requests). The other pages use running: true and
    //      poll fine, so we do the same. refresh() guards against empty ids.
    // Cost is one small GET every 2.5s on Tailscale — soft. The page is destroyed
    // when popped, so the timer stops with it.
    Timer {
        id: pollTimer
        interval: 2500
        repeat: true
        running: true
        onTriggered: page.refresh()
    }

    Connections {
        target: client

        onTranscriptResult: {
            page.loading = false
            if (!ok) {
                page.errorText = error
                return
            }
            page.errorText = ""
            var data = JSON.parse(json)
            if (data.session) {
                page.sessionName = data.session.name || ""
                page.sessionActive = !!data.session.active
            }
            var ap = data.pendingApproval
            page.hasPending = !!ap
            // Rebuild the choice model ONLY when the approval actually changed.
            // Rebuilding every poll (clear + append) destroys and recreates the
            // choice delegates every 2.5s — killing whatever the user was doing
            // mid-card: a just-focused instruction TextField lost focus and the
            // VKB closed within one poll ("can't interact with that input box").
            var apSig = (page.sessionId || "") + "#" + JSON.stringify(ap || null)
            if (apSig !== page.lastApprovalSig) {
                page.lastApprovalSig = apSig
                choiceModel.clear()
                if (ap) {
                    page.approvalTitle = ap.title || ""
                    page.approvalDesc = ap.description || ""
                    var cs = ap.choices || []
                    for (var ci = 0; ci < cs.length; ci++) {
                        var cv = cs[ci]
                        choiceModel.append({ "value": cv.value || "",
                                             "label": cv.label || cv.value || "",
                                             "freeForm": (cv.freeForm ? true : false),
                                             "placeholder": (cv.freeForm && cv.freeForm.placeholder) ? cv.freeForm.placeholder : "" })
                    }
                } else {
                    page.approvalTitle = ""
                    page.approvalDesc = ""
                }
            }
            if (!page.approvalSending)
                page.approvalStatus = ""
            var entries = data.entries || []
            // Change detection: a poll that returns an IDENTICAL transcript is a
            // no-op and must leave the UI exactly where it is. Re-clearing +
            // re-appending the same items (then re-pinning to the bottom) is what
            // made the view "jump up and down" while open. The session id is
            // folded in so switching sessions always re-renders (even to one with
            // identical-looking content).
            var sig = (page.sessionId || "") + "#" + JSON.stringify(entries)
            if (sig !== page.lastEntriesSig) {
                var items = page.buildItems(entries)
                // Capture scroll state before we mutate the model, so a refresh
                // only re-pins to the newest message if the user was already there.
                var wasAtBottom = page.atBottomNow()
                page.applyItems(items)
                page.lastEntriesSig = sig
                var first = page.firstLoad; page.firstLoad = false
                if (first || wasAtBottom) {
                    // First open → top-align the newest message. Later refreshes
                    // (only when the user was already at the bottom) → pin to
                    // the very bottom to follow the live tail.
                    page.pendingTopAlignLast = first
                    scrollBottomTimer.restart()
                }
            }
        }

        onApproveResult: {
            page.approvalSending = false
            if (ok) {
                // HTTP 200 is NOT proof the CDP action happened — the bridge
                // reports failures in the body (see actionOutcome).
                var act = page.actionOutcome(json)
                if (!act.ok) {
                    page.approvalStatus = act.error !== "" ? act.error : qsTr("Failed")
                    return
                }
                page.approvalStatus = qsTr("Sent to Bionic.")
                page.refresh()
            } else {
                page.approvalStatus = error !== "" ? error : qsTr("Failed")
            }
        }

        onPromptResult: {
            page.sending = false
            if (ok) {
                // HTTP 200 is NOT proof the CDP action happened — the bridge
                // reports failures in the body (see actionOutcome).
                var act = page.actionOutcome(json)
                if (!act.ok) {
                    page.sendStatus = act.error !== "" ? act.error : qsTr("Failed to send")
                    // Put the text back so the user can retry.
                    if (compText.text === "")
                        compText.text = page.lastPrompt
                    return
                }
                // A queued prompt (agent already running) is added to Bionic's
                // send queue; a sent prompt starts a new turn right away. The
                // bridge reports which via cdp.send.queued.
                page.sendStatus = act.queued ? qsTr("Queued — Bionic is busy, this runs next.")
                                             : qsTr("Sent to Bionic.")
                page.refresh()
            } else {
                page.sendStatus = error !== "" ? error : qsTr("Failed to send")
                // Put the text back so the user can retry.
                if (compText.text === "")
                    compText.text = page.lastPrompt
            }
        }
    }

    // ---------------- UI ----------------

    // "Copied to clipboard" toast: a transient pill at the bottom center that
    // fades out via copyToastTimer. Silica has no built-in toast, so a small
    // opacity-animated pill is the lightweight, dependency-free approach.
    Item {
        id: copyToast
        // Must paint ABOVE the chat body + ListView (both declared after this
        // item). Without an explicit z the toast is drawn behind the last
        // bubble and is invisible even when its opacity is raised.
        z: 10
        anchors { bottom: composer.top; bottomMargin: 12; horizontalCenter: parent.horizontalCenter }
        height: 56
        width: copyToastLabel.implicitWidth + 48
        opacity: 0
        visible: opacity > 0.01

        Rectangle {
            anchors.fill: parent
            radius: 28
            color: page.darkMode ? "#2C2C33" : "#1E1E22"
            border.color: page.darkMode ? "#4A4A52" : "#000000"
            border.width: 1
        }
        Label {
            id: copyToastLabel
            anchors.centerIn: parent
            text: page.copyToastText
            color: "#FFFFFF"
            font.pixelSize: page.fontMedium
        }
        Behavior on opacity { NumberAnimation { duration: 200 } }
        Timer {
            id: copyToastTimer
            interval: 1400
            onTriggered: copyToast.opacity = 0
        }
    }

    // Chat-body background: solid per-theme color so bubbles and cards sit
    // on a predictable surface regardless of the system wallpaper.
    Rectangle {
        anchors.fill: parent
        color: page.bgColor
    }

    // RELEASE 30 (fixes "scrolling doesn't work for really long chats" +
    // "items don't show until a slight scroll"): the chat body was a
    // SilicaListView whose dynamic-height delegates are measured LAZILY —
    // off-viewport items keep a one-shot size from before the wrapped text
    // settled, so on long chats the list's contentHeight is under-reported
    // (scrolling dies in the middle of the chat) and items render
    // blank/misplaced until a scroll forces their real layout. A Flickable +
    // Column + Repeater lays out EVERY delegate live: contentHeight is always
    // the true content height, items never overlap, and text that finishes
    // wrapping reflows everything below it. Standard pre-5.14 QML list
    // pattern. Repeater over a ListModel is the proven-safe variant on this
    // stack (see the approval card's choice Repeater; only JS-array Repeater
    // models are broken — QML-GOTCHAS.md).
    // NOTE: `header:` is NOT valid on a Flickable (that is the documented
    // white-screen trap), so the PageHeader lives inside the Column — same
    // scroll-away behaviour as the old list header.
    SilicaFlickable {
        id: list
        anchors { top: parent.top; left: parent.left; right: parent.right; bottom: composer.top }
        contentWidth: width
        contentHeight: chatColumn.height
        clip: true

        Column {
            id: chatColumn
            width: parent.width
            spacing: 0

            PageHeader {
                width: chatColumn.width
                title: page.sessionName !== "" ? page.sessionName : qsTr("Session")
                description: page.errorText !== "" ? qsTr("Connection error")
                          : (page.hasPending ? qsTr("Awaiting approval")
                          : (page.sessionActive ? qsTr("Agent active")
                          : (page.loading ? qsTr("Connecting…") : qsTr("Idle"))))
                IconButton {
                    icon.source: "image://theme/icon-m-back"
                    onClicked: pageStack.pop()
                }
            }

            // NOTE: the pending-approval card is rendered in the CONTENT below
            // (the `approval` delegate), not next to the PageHeader.

            Repeater {
                model: entryModel

                delegate: Item {
                    id: delegate
                    width: chatColumn.width
            height: (model.view === "user" || model.view === "assistant")
                   ? (model.view === "user" ? userBubble.implicitHeight : assistBubble.implicitHeight) + 10
                   : (model.view === "thinking" || model.view === "toolgroup"
                      || model.view === "compacted")
                     ? card.implicitHeight + 8
                     : (model.view === "approval"
                        ? approvalCard.implicitHeight + 12
                        : lineItem.implicitHeight + 10)

            property real mside: 14

            // Report this delegate's rendered height to the page while it is the
            // LAST delegate (the newest message), so the first-open scroll can
            // top-align it. itemAt() is unreliable here (returns null until the
            // dynamic-height items have laid out); onHeightChanged fires as the
            // text wraps/sets, so we catch the height the moment it settles.
            function syncLastHeight() {
                if (index === entryModel.count - 1)
                    page.lastItemHeight = height
            }
            Component.onCompleted: syncLastHeight()
            onHeightChanged: syncLastHeight()

            // ---------- user bubble (right) ----------
            // Mirrors the card's PROVEN layout exactly: background uses
            // anchors.fill:parent; the button and text anchor to `parent` (not to
            // the sibling background, which on the user side carried an
            // anchors.right+width conflict); the text uses anchors{left,top}+
            // width:parent.width-2*pad — the same combination the card's
            // cardContent uses and which wraps reliably on this Qt 5.6 engine.
            Item {
                id: userBubble
                visible: model.view === "user"
                width: parent.width - 2 * parent.mside
                anchors { left: parent.left; top: parent.top; leftMargin: parent.mside }
                implicitHeight: uCopyBtn.height + 14 + 8 + uText.implicitHeight + 14
                height: implicitHeight

                Rectangle {
                    id: uBg
                    anchors.fill: parent
                    radius: 18
                    color: page.userBubbleColor
                }
                // Icon-only copy button (top-right). Plain Silica Button (not
                // IconButton) so it fires under the tap stack; anchored to parent
                // like the card's action buttons.
                Button {
                    id: uCopyBtn
                    anchors { right: parent.right; top: parent.top; topMargin: 14; rightMargin: 14 }
                    width: 44
                    height: 40
                    // Backdrop height = implicitHeight (Silica Button) — hug the icon.
                    implicitHeight: 40
                    text: ""
                    icon.source: "image://theme/icon-m-clipboard"
                    color: page.userTextColor
                    onClicked: page.copyItemText(model.text, model.html)
                }
                Text {
                    id: uText
                    anchors {
                        left: parent.left
                        top: uCopyBtn.bottom
                        topMargin: 8
                        leftMargin: 14
                    }
                    width: parent.width - 28
                    text: model.html !== "" ? model.html : model.text
                    textFormat: model.html !== "" ? Text.RichText : Text.PlainText
                    color: page.userTextColor
                    font.pixelSize: page.fontLarge
                    wrapMode: Text.Wrap
                }
            }

            // ---------- assistant bubble (left) ----------
            // Same proven layout as the user bubble above and the card: background
            // anchors.fill:parent, button+text anchored to parent, text width from
            // parent.width. (Anchoring to the sibling background is what broke it.)
            Item {
                id: assistBubble
                visible: model.view === "assistant"
                width: parent.width - 2 * parent.mside
                anchors { left: parent.left; top: parent.top; leftMargin: parent.mside }
                implicitHeight: aCopyBtn.height + 14 + 8 + aText.implicitHeight + 14
                height: implicitHeight

                Rectangle {
                    id: aBg
                    anchors.fill: parent
                    radius: 18
                    color: page.assistBubbleColor
                }
                Button {
                    id: aCopyBtn
                    anchors { left: parent.left; top: parent.top; topMargin: 14; leftMargin: 14 }
                    width: 44
                    height: 40
                    // See uCopyBtn: keep the backdrop hugging the icon.
                    implicitHeight: 40
                    text: ""
                    icon.source: "image://theme/icon-m-clipboard"
                    color: page.fgColor
                    onClicked: page.copyItemText(model.text, model.html)
                }
                Text {
                    id: aText
                    anchors {
                        left: parent.left
                        top: aCopyBtn.bottom
                        topMargin: 8
                        leftMargin: 14
                    }
                    width: parent.width - 28
                    text: model.html !== "" ? model.html : model.text
                    textFormat: model.html !== "" ? Text.RichText : Text.PlainText
                    color: page.fgColor
                    font.pixelSize: page.fontLarge
                    wrapMode: Text.Wrap
                }
            }

            // ---------- thinking / toolgroup card ----------
            Item {
                id: card
                visible: model.view === "thinking" || model.view === "toolgroup" || model.view === "compacted"
                width: parent.width - 2 * parent.mside
                anchors { left: parent.left; top: parent.top; leftMargin: parent.mside }
                property int cardPad: 10
                property bool cardExpanded: model.expanded === true
                implicitHeight: headerRow.implicitHeight + cardPad * 2
                               + (cardExpanded ? (cardContent.implicitHeight + cardPad
                                                  + collapseRow.implicitHeight + cardPad) : 0)
                height: implicitHeight

                Rectangle {
                    anchors.fill: parent
                    radius: 10
                    color: page.cardBgColor
                    border.color: page.cardBorderColor
                    border.width: 1
                }

                Item {
                    id: headerRow
                    anchors {
                        left: parent.left
                        top: parent.top
                        leftMargin: parent.cardPad
                        topMargin: parent.cardPad
                    }
                    width: parent.width - 2 * parent.cardPad
                    implicitHeight: Math.max(headerLabel.implicitHeight + 4
                                             + (sublineLabel.visible ? sublineLabel.implicitHeight + 2 : 0),
                                             expandBtn.height)
                    height: implicitHeight

                    Label {
                        id: headerLabel
                        anchors.left: parent.left
                        // Leave room for the Copy icon + Expand button on the right.
                        width: parent.width - 268
                        // Qt 5.6: qsTr() returns a QVariant — bare qsTr and string
                        // concatenation are safe, but calling methods on it (or
                        // wrapping in String()) throws and the label renders empty.
                        // Uppercase literals + concatenation = the proven pattern.
                        text: model.view === "thinking"
                             ? qsTr("THINKING")
                             : (model.view === "compacted" ? qsTr("COMPACTED")
                             : (model.count === 1 ? qsTr("1 TOOL CALL")
                                                  : model.count + " " + qsTr("TOOL CALLS")))
                        color: page.mutedColor
                        font.pixelSize: page.fontSmall
                        font.letterSpacing: 0.03
                        elide: Text.ElideRight
                    }

                    Label {
                        id: sublineLabel
                        anchors { left: parent.left; top: headerLabel.bottom; topMargin: 2 }
                        width: parent.width - 268
                        text: model.subline !== "" ? qsTr("Worked for ") + model.subline : ""
                        visible: model.subline !== ""
                        color: page.mutedColor
                        font.pixelSize: page.fontSmall
                        elide: Text.ElideRight
                    }

                    // Row of actions on the right: Copy + Expand/Collapse.
                    // Both are Silica Buttons (NOT MouseAreas) so each runs a
                    // DragFilter and hands a drag back to the list — a flick that
                    // STARTS on either button still scrolls. A plain MouseArea
                    // grabs the touch, which is exactly why the old whole-card
                    // MouseArea made scrolling impossible.
                    Item {
                        id: cardActions
                        anchors { right: parent.right; verticalCenter: parent.verticalCenter }
                        width: uCopy.width + 10 + expandBtn.width
                        height: expandBtn.height

                        // Copy the card's text (thinking / tool output / compaction
                        // summary) to the clipboard. Icon-only (no "Copy" label,
                        // which clipped at high font scale). Plain Silica Button
                        // (not IconButton) so it fires under the tap stack.
                        Button {
                            id: uCopy
                            anchors { left: parent.left; verticalCenter: parent.verticalCenter }
                            width: 48
                            height: 44
                            // Backdrop = implicitHeight; cap it to the button so the
                            // highlight hugs the icon ("backdrop higher than needed").
                            implicitHeight: 44
                            text: ""
                            icon.source: "image://theme/icon-m-clipboard"
                            color: page.brandColor
                            onClicked: page.copyItemText(model.text, model.html)
                        }

                        Button {
                            id: expandBtn
                            anchors { right: parent.right; verticalCenter: parent.verticalCenter }
                            width: 200
                            height: 44
                            // Backdrop = implicitHeight; cap to button height.
                            implicitHeight: 44
                            text: card.cardExpanded ? qsTr("Collapse") : qsTr("Expand")
                            color: page.brandColor
                            onClicked: {
                                card.cardExpanded = !card.cardExpanded
                                page.setExpanded(model.sig, card.cardExpanded)
                            }
                        }
                    }

                }

                Text {
                    id: cardContent
                    visible: card.cardExpanded && (model.text !== "" || model.html !== "")
                    anchors {
                        left: parent.left
                        top: headerRow.bottom
                        topMargin: parent.cardPad
                        leftMargin: parent.cardPad
                    }
                    width: parent.width - 2 * parent.cardPad
                    // Compaction summaries are real content the user came to read →
                    // full foreground color; thinking/tool output stays muted.
                    text: model.html !== "" ? model.html : model.text
                    textFormat: model.html !== "" ? Text.RichText : Text.PlainText
                    color: model.view === "compacted" ? page.fgColor : page.mutedColor
                    font.pixelSize: page.fontMedium
                    wrapMode: Text.Wrap
                }

                Item {
                    id: collapseRow
                    visible: card.cardExpanded
                    anchors {
                        right: parent.right
                        top: cardContent.visible ? cardContent.bottom : headerRow.bottom
                        topMargin: parent.cardPad
                        rightMargin: parent.cardPad
                    }
                    implicitHeight: collapseBtn.height
                    height: implicitHeight
                    width: collapseBtn.width

                    // Real Button (see expandBtn above for why not a MouseArea).
                    Button {
                        id: collapseBtn
                        anchors.left: parent.left
                        width: 200
                        height: 44
                        // Backdrop = implicitHeight; cap to button height.
                        implicitHeight: 44
                        text: qsTr("Collapse")
                        color: page.brandColor
                        onClicked: {
                            card.cardExpanded = false
                            page.setExpanded(model.sig, false)
                        }
                    }
                }

                // NOTE: the card body is deliberately NOT a tap target. Toggling
                // happens only via the expandBtn (header) and collapseBtn
                // (bottom) Buttons, so a touch anywhere else on the card —
                // including the start of a scroll — passes through to the list.
                // Do not re-add a whole-card MouseArea: it grabs the touch and
                // every scroll gesture starting on the card toggles the card
                // instead of scrolling (reported on phone, 0.1.0-12).
            }

            // ---------- approval card (interactive approve / deny) ----------
            // Lives in the CONTENT list; the card is a real Column of measured
            // implicit heights (see apCol below — 0.1.0-32). Historical note:
            // the FIRST version died because `Theme.controlHeight` does NOT
            // exist on this Qt 5.6 / Silica stack (NaN row math pushed the
            // buttons off-screen); its fixed-constant replacement then
            // under-allocated at non-default font scales. Both failure modes
            // are gone with measured-height Columns.
            Item {
                id: approvalCard
                visible: model.view === "approval"
                width: parent.width - 2 * parent.mside
                anchors { left: parent.left; top: parent.top; leftMargin: parent.mside }

                property int apPad: 12
                implicitHeight: apCol.implicitHeight + 2 * apPad
                height: implicitHeight

                Rectangle {
                    anchors.fill: parent
                    radius: 12
                    color: page.darkMode ? "#26262E" : "#ECECF6"
                    border.color: page.brandColor
                    border.width: 1
                }

                // Vertical stack of title / desc / choices / status — a REAL
                // Column (0.1.0-32). The previous hand-rolled offset layout
                // (y = running sum of fixed constants) chronically under-
                // allocated rows at non-default font scales, so the next
                // delegate's opaque background overlapped the card (dead input,
                // clipped Submit). The chat body itself has used Column +
                // Repeater since 0.1.0-30, so the pattern is proven on this
                // stack. Every height below is a MEASURED implicit height —
                // no constants.
                Column {
                    id: apCol
                    x: parent.apPad
                    y: parent.apPad
                    width: parent.width - 2 * parent.apPad
                    spacing: 10

                    Label {
                        id: apTitle
                        width: parent.width
                        text: qsTr("Approval pending: ") + model.title
                        wrapMode: Text.Wrap
                        color: page.fgColor
                        font.pixelSize: page.fontLarge
                    }

                    Label {
                        id: apDesc
                        width: parent.width
                        visible: model.desc !== ""
                        text: model.desc
                        wrapMode: Text.Wrap
                        color: page.mutedColor
                        font.pixelSize: page.fontMedium
                    }

                    Repeater {
                        model: choiceModel

                        delegate: Column {
                            width: apCol.width
                            spacing: page.ffGap

                            // Plain button choice (Allow / Allow once / …). Natural
                            // Silica height — no explicit height anywhere.
                            Button {
                                visible: !model.freeForm
                                anchors { left: parent.left; right: parent.right }
                                text: model.label
                                enabled: !page.approvalSending
                                onClicked: page.sendApproval(model.value)
                            }

                            // Free-form choice: label + instruction input + Submit.
                            Column {
                                visible: model.freeForm
                                width: parent.width
                                spacing: page.ffGap

                                Label {
                                    id: ffLabel
                                    width: parent.width
                                    text: model.label
                                    elide: Text.ElideRight
                                    color: page.fgColor
                                    font.pixelSize: page.fontMedium
                                }

                                // NOTE (0.1.0-32): this was a Silica TextArea. Taps on a
                                // TextArea inside the chat's SilicaFlickable NEVER reach
                                // the field on this Qt 5.6/Silica stack (the composer —
                                // OUTSIDE the flickable — focuses fine; the field here was
                                // dead, verified on the emulator), and forceFocus() does
                                // not exist on TextArea (TypeError) while forceActiveFocus()
                                // focuses the wrapper WITHOUT opening the VKB. The proven
                                // combination is a Silica TextField (same component the
                                // SettingsPage uses successfully) + a MouseArea overlay
                                // that forceFocus()es it on press.
                                Item {
                                    id: ffWrap
                                    width: parent.width
                                    height: ffInput.implicitHeight

                                    TextField {
                                        id: ffInput
                                        anchors.fill: parent
                                        text: ""
                                        placeholderText: (model.placeholder !== ""
                                                           ? model.placeholder
                                                           : qsTr("Tell the agent what to do instead…"))
                                        color: page.fgColor
                                        font.pixelSize: page.fontMedium
                                        // Keep the field one line: the instruction is short.
                                        inputMethodHints: Qt.ImhNoAutoUppercase | Qt.ImhNoPredictiveText
                                                            | Qt.ImhPreferLowercase
                                    }

                                    // Declared AFTER the field → on top of it: catches the
                                    // press (which otherwise dies in the flickable) and
                                    // forceFocus()es the field (which also opens the VKB).
                                    // Gestures that START on the field won't scroll — the
                                    // same trade-off as the composer bar.
                                    MouseArea {
                                        anchors.fill: parent
                                        onPressed: {
                                            if (ffInput.forceFocus)
                                                ffInput.forceFocus()
                                            else
                                                ffInput.forceActiveFocus()
                                            if (!Qt.inputMethod.visible)
                                                Qt.inputMethod.show()
                                        }
                                    }
                                }

                                // Full-width Submit: a right-aligned 160px button clipped
                                // its own label at font scales > 1.0 (rendered "Subm|").
                                Button {
                                    id: ffSubmit
                                    anchors { left: parent.left; right: parent.right }
                                    text: qsTr("Submit")
                                    color: page.brandColor
                                    enabled: !page.approvalSending && ffInput.text.trim().length > 0
                                    onClicked: page.sendApprovalFreeForm(model.value, ffInput.text)
                                }
                            }
                        }
                    }

                    Label {
                        id: apStatus
                        width: parent.width
                        visible: page.approvalStatus !== ""
                        text: page.approvalStatus
                        color: page.brandColor
                        font.pixelSize: page.fontMedium
                    }
                }
            }

            // ---------- system / approval line ----------
            Item {
                id: lineItem
                visible: model.view === "line"
                width: parent.width - 2 * parent.mside
                anchors { left: parent.left; top: parent.top; leftMargin: parent.mside }
                implicitHeight: lineText.implicitHeight + 4
                height: implicitHeight

                Text {
                    id: lineText
                    anchors.horizontalCenter: parent.horizontalCenter
                    width: parent.width
                    text: model.text
                    color: model.highlight ? page.brandColor : page.mutedColor
                    font.pixelSize: page.fontSmall
                    horizontalAlignment: Text.AlignHCenter
                    wrapMode: Text.Wrap
                }
            }
            }
            }
        }

        ViewPlaceholder {
            anchors.centerIn: parent
            visible: entryModel.count === 0
            text: page.errorText !== "" ? page.errorText
                                       : (page.loading ? qsTr("Loading…") : qsTr("Empty session"))
        }
    }

    // ---------------- composer (M3b: send prompts) ----------------
    // Persistent bottom bar: multi-line input + a Send button. Sends to the
    // agent via the bridge /prompt route (which drives Bionic's own composer
    // over CDP — insert the text, then click Send). The prompt lands in
    // whichever session is currently active in the Bionic desktop app.
    // Height adapts to the input (capped) so short prompts stay compact and
    // longer ones grow. implicitHeight is content-based (independent of the
    // forced height), so there is no circular binding.
    Item {
        id: composer
        anchors { left: parent.left; right: parent.right; bottom: parent.bottom }
        height: Math.max(72, Math.min(compText.implicitHeight + 16, 160))

        Rectangle {
            anchors.fill: parent
            color: page.cardBgColor
        }
        Rectangle {
            anchors { left: parent.left; right: parent.right; top: parent.top }
            height: 1
            color: page.cardBorderColor
        }

        TextArea {
            id: compText
            anchors { left: parent.left; top: parent.top; leftMargin: 12; topMargin: 10; rightMargin: 76 }
            width: parent.width - 12 - 76
            height: composer.height - 16
            text: ""
            placeholderText: qsTr("Message the agent…")
            color: page.fgColor
            font.pixelSize: page.fontMedium
            wrapMode: TextEdit.Wrap
        }

        Button {
            id: sendBtn
            anchors { right: parent.right; bottom: parent.bottom; rightMargin: 8; bottomMargin: 8 }
            width: 56
            height: 56
            text: ""
            icon.source: "image://theme/icon-m-message"
            color: page.brandColor
            enabled: compText.text.trim().length > 0 && !page.sending
            onClicked: page.doSend()
        }

        Label {
            id: sendStatusLabel
            anchors { left: parent.left; leftMargin: 12; bottom: parent.bottom; bottomMargin: 6 }
            visible: page.sendStatus !== ""
            text: page.sendStatus
            color: page.brandColor
            font.pixelSize: page.fontSmall
        }
    }
}