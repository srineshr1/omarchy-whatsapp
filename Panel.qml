import QtQuick
import QtQuick.Controls
import QtMultimedia
import Quickshell
import Quickshell.Wayland
import Quickshell.Io
import qs.Commons
import qs.Ui
import "Model.js" as Model

// The WhatsApp surface: chat list, conversation, inline reply, and the QR
// pairing screen. Loaded by BarWidget.qml, which injects `bar`, `anchorItem`,
// `hostWidget`, and the shared `client`.
Panel {
  id: root
  moduleName: "io.github.ricky.whatsapp"
  manageIpc: false

  property var anchorItem: null
  property var hostWidget: null
  property var client: null
  property string pluginDir: ""

  // "chats" | "chat"; the login screen replaces both while unlinked.
  property string view: "chats"
  property string activeJid: ""
  property var activeChat: null
  property var messages: []
  property int cursorIndex: 0
  property string statusLine: ""
  property bool pinToLatest: true
  property bool logoutConfirmOpen: false
  property bool refreshing: false
  property string peekImagePath: ""
  // Which chat list tab is showing: "all", "unread", "favorites", "groups",
  // "archived", or "list:<id>" for one of the user's own WhatsApp lists.
  property string activeList: "all"
  // Archived chats live behind their own row, as on the phone, instead of
  // mingling with the normal lists.
  readonly property bool archivedMode: root.activeList === "archived"
  // The list to return to when the archive is left.
  property string archiveReturnList: "all"
  // List picker (l): which chat it edits and where its cursor is.
  property bool listPickerOpen: false
  property string listPickerJid: ""
  property int listPickerIndex: 0
  readonly property var customLists: root.client ? (root.client.lists || []) : []
  property string peekVideoPath: ""
  // A video the user pressed play on while it was still downloading.
  property string pendingVideoId: ""
  readonly property bool peekActive: peekImagePath.length > 0 || peekVideoPath.length > 0

  readonly property var chats: client ? client.chats : []
  readonly property bool daemonOnline: client ? client.daemonOnline : false
  readonly property bool needsLogin: client ? client.needsLogin === true : false
  readonly property bool pairingPaused: client ? client.pairingStopped === true : false
  readonly property bool hasQr: client ? client.hasQr === true : false
  readonly property bool linked: client ? client.signedIn : false
  readonly property bool showLogin: needsLogin
  readonly property string fontFamily: root.bar ? root.bar.fontFamily : Style.font.family
  // Popup content must use the theme foreground. barForeground can switch to
  // a wallpaper-contrast color when the bar is transparent, which may be dark
  // even though the popup surface remains dark.
  readonly property color foreground: root.bar ? root.bar.foreground : Color.foreground
  readonly property color secondaryForeground: Qt.darker(root.foreground, 1.5)
  readonly property int chatLimit: root.setting("chatLimit", 40)
  readonly property int messageLimit: root.setting("messageLimit", 60)
  property bool sendRecordedAudio: false
  property string reactionTargetId: ""
  property real reactionMenuX: 0
  property real reactionMenuY: 0

  Timer {
    id: reactionDismissTimer
    interval: 500
    onTriggered: root.reactionTargetId = ""
  }

  MediaPlayer {
    id: voicePlayer
    audioOutput: AudioOutput { volume: 1.0 }
  }

  CaptureSession {
    audioInput: AudioInput { }
    recorder: voiceRecorder
  }

  MediaRecorder {
    id: voiceRecorder
    mediaFormat.fileFormat: MediaFormat.Ogg
    mediaFormat.audioCodec: MediaFormat.AudioCodec.Opus
    audioBitRate: 64000
    onRecorderStateChanged: {
      if (recorderState !== MediaRecorder.StoppedState || !root.sendRecordedAudio) return
      root.sendRecordedAudio = false
      if (actualLocation && String(actualLocation).length > 0) root.sendVoiceNote(actualLocation)
    }
    onErrorOccurred: function (error, errorString) {
      root.sendRecordedAudio = false
      root.statusLine = errorString || "Microphone recording failed"
    }
  }

  function open() { root.controller.show() }
  function close() { root.controller.hide() }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.hostWidget || root, direction)
    return false
  }

  // The "Archived" entry sits at the top of the main chat list, so the cursor
  // can reach it as row -1 while opening the panel still lands on the newest
  // conversation. Like the phone, it is not repeated under a filter chip.
  readonly property bool archiveRowVisible: !root.archivedMode && root.activeListId === "all"
    && root.archivedChats.length > 0

  function chatAt(index) {
    var list = root.visibleChats
    if (index < 0 || index >= list.length) return null
    return list[index]
  }

  // WhatsApp's own filter row: the built-in filters, then the user's lists.
  readonly property var listTabs: {
    var tabs = [
      { id: "all", name: "All" },
      { id: "unread", name: "Unread" },
      { id: "favorites", name: "Favourites" },
      { id: "groups", name: "Groups" }
    ]
    var custom = root.client ? (root.client.lists || []) : []
    for (var i = 0; i < custom.length; i++)
      tabs.push({ id: "list:" + custom[i].id, name: custom[i].name })
    return tabs
  }

  readonly property int activeListIndex: {
    if (root.archivedMode) return -1
    for (let i = 0; i < root.listTabs.length; i++)
      if (root.listTabs[i].id === root.activeList) return i
    return 0
  }

  readonly property string activeListId: {
    if (root.archivedMode) return "archived"
    var index = root.activeListIndex
    return index >= 0 ? root.listTabs[index].id : "all"
  }

  function chatInList(chat, listId) {
    if (!chat) return false
    if (chat.archived === true)
      return listId === "archived" && ((chat.lastTs || 0) > 0 || (chat.unread || 0) > 0 || (chat.pinned || 0) > 0)
    if (listId === "archived") return false
    if (listId === "unread") return (chat.unread || 0) > 0
    if (listId === "favorites") return chat.favorite === true
    if (listId === "groups") return chat.isGroup === true
    if (listId.indexOf("list:") === 0)
      return (chat.lists || []).indexOf(listId.slice(5)) !== -1
    // "All": list members the daemon only knows from app state have no
    // messages yet; keep them out unless pinned.
    return (chat.lastTs || 0) > 0 || (chat.unread || 0) > 0 || (chat.pinned || 0) > 0
  }

  readonly property var visibleChats: {
    var epoch = root.client ? root.client.chatsEpoch : 0
    var list = root.chats || []
    if (epoch < 0) return []
    var listId = root.activeListId
    list = list.filter(function (chat) { return root.chatInList(chat, listId) })
    return list.slice(0, Math.max(1, root.chatLimit))
  }

  // Archived conversations stay out of the normal lists and live behind their
  // own row, the way WhatsApp shows them. A chat only appears there once it
  // has history to show, matching the "All" tab's rule.
  readonly property var archivedChats: {
    var epoch = root.client ? root.client.chatsEpoch : 0
    var list = root.chats || []
    if (epoch < 0) return []
    return list.filter(function (chat) { return root.chatInList(chat, "archived") })
  }

  readonly property int archivedUnread: {
    var total = 0
    for (let i = 0; i < root.archivedChats.length; i++)
      total += Math.max(0, root.archivedChats[i].unread || 0)
    return total
  }

  // Keep the cursor inside the rows that actually exist: the Archived entry
  // above the chats (-1) and the chats themselves.
  function clampCursor() {
    var count = root.visibleChats.length
    if (count === 0) {
      root.cursorIndex = root.archiveRowVisible ? -1 : 0
      return
    }
    var floor = root.archiveRowVisible ? -1 : 0
    if (root.cursorIndex < floor) root.cursorIndex = floor
    if (root.cursorIndex > count - 1) root.cursorIndex = count - 1
  }

  onVisibleChatsChanged: root.clampCursor()

  // The Archived row only exists while there is something to put behind it.
  onArchiveRowVisibleChanged: root.clampCursor()

  // Leave the archive when its last chat is unarchived (a new message can do
  // that on the phone), so the panel never sits on an empty hidden list.
  onArchivedChatsChanged: {
    if (root.archivedMode && root.archivedChats.length === 0) root.closeArchive()
  }

  function selectList(index) {
    var count = root.listTabs.length
    if (count === 0) return
    var next = ((index % count) + count) % count
    root.activeList = root.listTabs[next].id
    root.cursorIndex = 0
    root.clampCursor()
    chatList.positionViewAtBeginning()
    listStrip.positionViewAtIndex(next, ListView.Contain)
  }

  function cycleList(direction) {
    // Tab from the archive goes back to the list it was opened from.
    if (root.archivedMode) {
      root.closeArchive()
      return
    }
    root.selectList(root.activeListIndex + direction)
  }

  function openArchive() {
    if (root.archivedMode || root.archivedChats.length === 0) return
    root.archiveReturnList = root.activeListId
    root.activeList = "archived"
    root.cursorIndex = 0
    Qt.callLater(function () { if (chatList) chatList.positionViewAtBeginning() })
  }

  function closeArchive() {
    var target = root.archiveReturnList || "all"
    root.activeList = target
    // On "All" land on the Archived row itself, so the way back is where the
    // user left; under a filter chip that row is not shown, so start at the top.
    root.cursorIndex = root.activeListId === "all" && root.archivedChats.length > 0 ? -1 : 0
    Qt.callLater(function () {
      if (listStrip) listStrip.positionViewAtIndex(Math.max(0, root.activeListIndex), ListView.Contain)
      if (chatList) chatList.positionViewAtBeginning()
    })
  }

  // Point the panel at a chat without touching read state. Used by the focus
  // broadcast: a notification must not clear the unread badge before the panel
  // is actually on screen. onOpenedChanged marks it read once it is.
  function prepareChat(jid) {
    if (!jid || !root.client) return
    root.activeJid = jid
    root.activeChat = null
    root.messages = []
    root.pinToLatest = true
    root.view = "chat"
    // A notification can point at an archived chat; coming back from it should
    // land in the archive instead of a list that no longer shows the chat.
    var chat = root.findChat(jid)
    if (chat && chat.archived === true && !root.archivedMode) openArchive()
    else if (chat && chat.archived !== true && root.archivedMode) closeArchive()
    root.client.loadMessages(jid, root.messageLimit)
  }

  function findChat(jid) {
    var list = root.chats || []
    for (let i = 0; i < list.length; i++)
      if (list[i] && list[i].jid === jid) return list[i]
    return null
  }

  // User-initiated open: marks the chat read and puts the cursor in the reply box.
  function selectChat(jid) {
    root.prepareChat(jid)
    if (!root.client) return
    root.client.markRead(jid)
    Qt.callLater(function () { composer.forceActiveFocus() })
  }

  function back() {
    root.view = "chats"
    root.activeJid = ""
    root.activeChat = null
    root.messages = []
    composer.text = ""
    Qt.callLater(function () { keyCatcher.forceActiveFocus() })
  }

  function requestLogout() {
    logoutConfirm.selectedIndex = 1
    root.logoutConfirmOpen = true
    Qt.callLater(function () { logoutConfirm.forceActiveFocus() })
  }

  function cancelLogout() {
    root.logoutConfirmOpen = false
    Qt.callLater(function () { keyCatcher.forceActiveFocus() })
  }

  function confirmLogout() {
    root.logoutConfirmOpen = false
    if (root.client) root.client.logout()
    root.back()
    root.statusLine = ""
  }

  function moveCursor(delta) {
    if (root.view !== "chats") return
    var count = root.visibleChats.length
    var floor = root.archiveRowVisible ? -1 : 0
    if (count === 0 && !root.archiveRowVisible) return
    var ceiling = count > 0 ? count - 1 : floor
    var next = root.cursorIndex + delta
    if (next < floor) next = floor
    if (next > ceiling) next = ceiling
    root.cursorIndex = next
    if (next >= 0) chatList.positionViewAtIndex(next, ListView.Contain)
  }

  // Shift+Up/Down: move the pinned chat under the cursor within the pinned
  // group. The order is kept by the daemon and only affects this panel.
  function movePinnedChat(delta) {
    if (root.view !== "chats" || !root.client) return
    if (root.archivedMode) return
    var chat = root.chatAt(root.cursorIndex)
    var target = root.chatAt(root.cursorIndex + delta)
    if (!chat || !target || (chat.pinned || 0) <= 0 || (target.pinned || 0) <= 0) return
    if (!root.client.movePin(chat.jid, delta)) return
    root.cursorIndex = root.cursorIndex + delta
    chatList.positionViewAtIndex(root.cursorIndex, ListView.Contain)
  }

  function openListPicker() {
    if (root.view !== "chats" || root.archivedMode) return
    var chat = root.chatAt(root.cursorIndex)
    if (!chat) return
    if (root.customLists.length === 0) {
      root.statusLine = "No lists yet; create one on your phone"
      return
    }
    root.listPickerJid = chat.jid
    root.listPickerIndex = 0
    root.listPickerOpen = true
    Qt.callLater(function () { listPicker.forceActiveFocus() })
  }

  function closeListPicker() {
    root.listPickerOpen = false
    Qt.callLater(function () { keyCatcher.forceActiveFocus() })
  }

  function pickerChat() {
    var list = root.chats || []
    for (var i = 0; i < list.length; i++)
      if (list[i].jid === root.listPickerJid) return list[i]
    return null
  }

  function toggleListMembership(index) {
    var list = root.customLists[index]
    var chat = root.pickerChat()
    if (!list || !chat || !root.client) return
    var member = (chat.lists || []).indexOf(list.id) !== -1
    root.statusLine = (member ? "Removing from " : "Adding to ") + list.name + "\u2026"
    if (!root.client.setListMember(chat.jid, list.id, !member)) root.statusLine = "Daemon offline"
  }

  function activateCursor() {
    if (root.view !== "chats") return
    if (root.archiveRowVisible && root.cursorIndex < 0) {
      root.openArchive()
      return
    }
    var chat = root.chatAt(root.cursorIndex)
    if (chat) root.selectChat(chat.jid)
  }

  function sendReply() {
    var text = composer.text
    if (!text || !text.trim().length) return
    if (!root.client || !root.client.ready) {
      root.statusLine = "Not connected to WhatsApp"
      return
    }
    if (root.client.sendMessage(root.activeJid, text)) {
      composer.text = ""
      root.statusLine = ""
      typingTimer.stop()
      root.client.setTyping(root.activeJid, "paused")
    }
  }

  function localPath(url) {
    var text = String(url || "")
    if (text.indexOf("file://") !== 0) return ""
    return decodeURIComponent(text.substring(7))
  }

  function sendVoiceNote(url) {
    var path = root.localPath(url)
    if (!path || !root.client || !root.client.ready || !root.activeJid) {
      root.statusLine = "Cannot send voice note while disconnected"
      return
    }
    root.statusLine = "Sending voice note…"
    if (!root.client.sendVoiceNote(root.activeJid, path)) root.statusLine = "Could not send voice note"
  }

  function sendFile(path) {
    var local = root.localPath(path) || String(path || "")
    if (!local.startsWith("/") || !root.client || !root.client.ready || !root.activeJid) {
      root.statusLine = "Cannot attach file while disconnected"
      return
    }
    root.statusLine = "Sending file…"
    if (!root.client.sendFile(root.activeJid, local)) root.statusLine = "Could not attach file"
  }

  function closePeek() {
    root.peekImagePath = ""
    root.peekVideoPath = ""
  }

  function playVideo(message) {
    if (!message) return
    if (message.videoPath) {
      root.peekVideoPath = message.videoPath
      return
    }
    if (!root.client || !root.client.downloadMedia(root.activeJid, message.id)) {
      root.statusLine = "Cannot download video while disconnected"
      return
    }
    root.pendingVideoId = message.id
    root.statusLine = "Downloading video…"
  }

  function toggleRecording() {
    if (voiceRecorder.recorderState === MediaRecorder.RecordingState) {
      root.statusLine = "Sending voice note…"
      root.sendRecordedAudio = true
      voiceRecorder.stop()
      return
    }
    var runtime = Quickshell.env("XDG_RUNTIME_DIR") || "/tmp"
    voiceRecorder.outputLocation = Qt.resolvedUrl("file://" + runtime + "/omarchy-whatsapp-" + Date.now() + ".ogg")
    root.statusLine = "Recording… click the stop button to send"
    voiceRecorder.record()
  }

  function sendReaction(messageId, emoji) {
    if (!root.client || !root.client.ready || !root.activeJid) return
    if (!root.client.react(root.activeJid, messageId, emoji)) root.statusLine = "Could not send reaction"
    root.reactionTargetId = ""
  }

  function openWebClient() {
    webLauncher.running = true
  }

  function finishRefresh() {
    refreshWatchdog.stop()
    root.refreshing = false
    if (root.statusLine === "Refreshing\u2026") root.statusLine = ""
  }

  function refreshChats() {
    // The archived list is a fixed snapshot; Refresh only applies to the
    // inbox or an open conversation.
    if (root.archivedMode && root.view === "chats") return
    if (!root.client || root.showLogin || root.refreshing) return
    if (!root.client.linkUp) {
      root.statusLine = "Daemon offline"
      return
    }
    root.refreshing = true
    root.statusLine = "Refreshing\u2026"
    var ok = root.client.refreshInbox(
      root.view === "chat" ? root.activeJid : "",
      root.chatLimit,
      root.messageLimit
    )
    if (!ok) {
      root.refreshing = false
      root.statusLine = "Not connected"
      return
    }
    refreshWatchdog.restart()
  }

  function patchMessage(messageId, fields) {
    var list = root.messages.slice()
    for (var i = 0; i < list.length; i++) {
      if (list[i].id === messageId) {
        var next = Object.assign({}, list[i], fields)
        if (fields.status !== undefined)
          next.status = Math.max(list[i].status || 0, fields.status || 0)
        list[i] = next
        var atEnd = messageList.atYEnd || root.pinToLatest
        var y = messageList.contentY
        root.messages = list
        Qt.callLater(function () {
          if (atEnd) {
            root.pinToLatest = true
            messageList.positionViewAtEnd()
          } else {
            messageList.contentY = y
          }
        })
        return true
      }
    }
    return false
  }

  function appendMessage(message) {
    if (!message) return
    if (root.patchMessage(message.id, message)) return
    var list = root.messages.slice()
    list.push(message)
    root.pinToLatest = true
    root.messages = list
    Qt.callLater(function () { messageList.positionViewAtEnd() })
  }

  onOpenedChanged: {
    if (!root.opened) return
    root.statusLine = ""
    if (root.client) {
      root.client.refresh()
      root.client.requestChats(root.chatLimit)
      if (root.view === "chat" && root.activeJid) {
        root.client.loadMessages(root.activeJid, root.messageLimit)
        root.client.markRead(root.activeJid)
        Qt.callLater(function () { composer.forceActiveFocus() })
      }
    }
  }

  Connections {
    target: root.client
    enabled: root.client !== null

    function onMessagesLoaded(jid, chat, messages) {
      if (jid !== root.activeJid) return
      root.activeChat = chat
      root.pinToLatest = true
      root.messages = messages || []
      Qt.callLater(function () { messageList.positionViewAtEnd() })
      if (root.refreshing) root.finishRefresh()
    }

    function onChatsChanged() {
      if (root.refreshing && root.view !== "chat") root.finishRefresh()
      if (/^(Adding to|Removing from)/.test(root.statusLine)) root.statusLine = ""
    }

    function onMessageArrived(jid, message, chat) {
      if (jid !== root.activeJid) return
      if (chat) root.activeChat = chat
      root.appendMessage(message)
      // The conversation is on screen, so the message is read the moment it
      // lands rather than sitting as an unread the user has already seen.
      if (root.opened && root.client && root.client.ready) root.client.markRead(jid)
    }

    function onMessageReaction(jid, message) {
      if (jid !== root.activeJid || !message) return
      root.patchMessage(message.id, { reactions: message.reactions || [] })
    }

    function onMediaSendCompleted(jid) {
      if (jid === root.activeJid && (root.statusLine === "Sending file…" || root.statusLine === "Sending voice note…"))
        root.statusLine = ""
    }

    function onMessageStatusChanged(jid, messageId, status) {
      // Receipt JIDs are often a LID or device-suffixed form that does not
      // equal activeJid. Apply by message id in the open thread.
      root.patchMessage(messageId, { status: status })
    }

    function onMessageMedia(jid, messageId, mediaPath, mediaKind) {
      if (jid !== root.activeJid || !mediaPath) return
      var field = mediaKind === "audio" ? "audioPath" : mediaKind === "video" ? "videoPath" : "imagePath"
      var fields = {}
      fields[field] = mediaPath
      root.patchMessage(messageId, fields)
      if (mediaKind === "video" && messageId === root.pendingVideoId) {
        root.pendingVideoId = ""
        if (root.statusLine === "Downloading video…") root.statusLine = ""
        root.peekVideoPath = mediaPath
      }
    }

    function onMediaFailed(jid, messageId, mediaKind, reason) {
      if (messageId !== root.pendingVideoId) return
      root.pendingVideoId = ""
      root.statusLine = "Could not play video: " + reason
    }

    function onCommandFailed(command, message) {
      if (command === "send" || command === "listMember") root.statusLine = message
      if (command === "sendFile" || command === "sendVoiceNote") root.statusLine = message
      if (command === "downloadMedia") {
        root.pendingVideoId = ""
        root.statusLine = message
      }
      if (command === "refresh") {
        root.refreshing = false
        refreshWatchdog.stop()
        if (message && message.indexOf("unknown command") !== -1 && root.client) {
          root.client.requestChats(root.chatLimit)
          if (root.view === "chat" && root.activeJid)
            root.client.loadMessages(root.activeJid, root.messageLimit)
          root.statusLine = ""
          return
        }
        root.statusLine = message || "Refresh failed"
      }
    }
  }

  Process {
    id: linkLauncher
    property string targetUrl: ""
    command: ["xdg-open", targetUrl]
    function open(url) {
      targetUrl = url
      running = true
    }
  }

  Process {
    id: webLauncher
    command: [root.pluginDir + "/bin/omarchy-whatsapp-open", root.setting("webAppUrl", "https://web.whatsapp.com")]
  }

  Process {
    id: daemonStarter
    command: ["systemctl", "--user", "start", "omarchy-whatsapp.service"]
    onExited: function (exitCode) {
      if (exitCode !== 0 && root.client) root.client.startDaemon()
    }
  }

  // Coalesces keystrokes into one "composing" presence, then one "paused" a
  // few seconds after the user stops.
  Timer {
    id: typingTimer
    interval: 3000
    repeat: false
    onTriggered: if (root.client && root.activeJid) root.client.setTyping(root.activeJid, "paused")
  }

  Timer {
    id: refreshWatchdog
    interval: 8000
    repeat: false
    onTriggered: root.finishRefresh()
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.hostWidget || root
    bar: root.bar
    open: root.opened
    // KeyboardPanel gives this target focus after it has finished opening.
    // A conversation should be ready to type into immediately.
    focusTarget: root.view === "chat" ? composer : keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(400))
    contentHeight: panel.fittedContentHeight(content.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      // Composer, logout confirm, and image peek own keys while they are up.
      blocked: composer.activeFocus || root.logoutConfirmOpen || root.peekActive || root.listPickerOpen

      onCloseRequested: {
        if (root.peekActive) root.closePeek()
        else if (root.logoutConfirmOpen) root.cancelLogout()
        else if (root.view === "chat") root.back()
        else if (root.archivedMode) root.closeArchive()
        else root.close()
      }
      // Tab walks the chat lists, like the filter chips in WhatsApp.
      onTabRequested: function (direction) {
        if (root.view === "chats" && !root.showLogin) root.cycleList(direction)
        else root.switchPanel(direction)
      }
      onMoveRequested: function (dx, dy) { root.moveCursor(dy) }
      onActivateRequested: root.activateCursor()
      onTextKey: function (text) {
        if (text === "r" || text === "R") root.refreshChats()
        else if ((text === "a" || text === "A") && root.view === "chats" && !root.showLogin) {
          if (root.archivedMode) root.closeArchive()
          else root.openArchive()
        }
      }

      // PanelKeyCatcher reports Shift+Up/Down as plain Up/Down and takes "l"
      // as "move right", so these are shortcuts, which run before item key
      // handling.
      Shortcut {
        sequences: ["Shift+Up", "Shift+K"]
        enabled: root.opened && root.view === "chats" && !keyCatcher.blocked
        onActivated: root.movePinnedChat(-1)
      }
      Shortcut {
        sequences: ["Shift+Down", "Shift+J"]
        enabled: root.opened && root.view === "chats" && !keyCatcher.blocked
        onActivated: root.movePinnedChat(1)
      }
      Shortcut {
        sequence: "L"
        enabled: root.opened && root.view === "chats" && !keyCatcher.blocked
        onActivated: root.openListPicker()
      }

      Column {
        id: content
        width: parent.width
        spacing: Style.space(8)

        // ── Header ───────────────────────────────────────────────────────
        Item {
          width: parent.width
          implicitHeight: Math.max(headerText.implicitHeight, backButton.height, headerActions.implicitHeight)

          Rectangle {
            id: backButton
            visible: !root.showLogin && (root.view === "chat" || root.archivedMode)
            width: Style.space(26)
            height: Style.space(26)
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            radius: 0
            color: backMouse.containsMouse
              ? Style.hoverFillFor(root.foreground, root.bar ? root.bar.urgent : Color.accent)
              : Style.normalFillFor(root.foreground, Color.accent)
            border.color: root.foreground
            border.width: 1

            Text {
              anchors.centerIn: parent
              text: "\uf060"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.icon
            }

            MouseArea {
              id: backMouse
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onClicked: root.view === "chat" ? root.back() : root.closeArchive()
            }
          }

          Column {
            id: headerText
            anchors.left: backButton.visible ? backButton.right : parent.left
            anchors.leftMargin: backButton.visible ? Style.space(8) : 0
            anchors.verticalCenter: parent.verticalCenter
            anchors.right: headerActions.left
            anchors.rightMargin: Style.space(8)
            spacing: Style.space(1)

            Text {
              width: parent.width
              text: root.view === "chat"
                ? Model.chatTitle(root.activeChat || { jid: root.activeJid, name: "" })
                : !root.showLogin && root.archivedMode ? "Archived" : "WhatsApp"
              color: root.foreground
              font.family: root.fontFamily
              font.pixelSize: Style.font.subtitle
              font.bold: true
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              text: {
                if (root.statusLine.length > 0) return root.statusLine
                if (root.view === "chat") return ""
                if (root.needsLogin && root.client && root.client.loginNotice.length > 0) return root.client.loginNotice
                if (root.needsLogin) return root.hasQr ? "Scan the QR code" : ""
                var unread = root.archivedMode ? root.archivedUnread : (root.client ? root.client.unread : 0)
                return unread > 0 ? unread + " unread" : ""
              }
              visible: text.length > 0
              color: root.statusLine.length > 0 ? (root.bar ? root.bar.urgent : Color.urgent) : root.secondaryForeground
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              elide: Text.ElideRight
            }
          }

          Row {
            id: headerActions
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            PanelActionButton {
              // Refresh is a no-op on the archived list, so keep it out of the
              // header there just like the list-editing controls.
              visible: !root.showLogin && !(root.view === "chats" && root.archivedMode)
              iconText: "\uf021"
              tooltipText: root.view === "chat" ? "Refresh this conversation" : "Refresh chats"
              enabled: root.linked && !root.refreshing
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.refreshChats()
            }

            PanelActionButton {
              iconText: "\uf24d"
              tooltipText: "Open the full WhatsApp Web client"
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: {
                root.openWebClient()
                root.close()
              }
            }

            PanelActionButton {
              visible: !root.showLogin && root.view === "chats"
              iconText: "\uf011"
              tooltipText: "Log out of WhatsApp"
              foreground: root.foreground
              hoverColor: root.bar ? root.bar.urgent : Color.urgent
              fontFamily: root.fontFamily
              onClicked: root.requestLogout()
            }
          }
        }

        PanelSeparator { foreground: root.foreground }

        // ── Login ────────────────────────────────────────────────────────
        Column {
          width: parent.width
          spacing: Style.space(8)
          visible: root.showLogin

          Image {
            id: qrImage
            visible: root.hasQr && qrImage.status === Image.Ready
            width: Math.min(parent.width, Style.space(220))
            height: width
            anchors.horizontalCenter: parent.horizontalCenter
            fillMode: Image.PreserveAspectFit
            source: root.hasQr && root.client && root.client.qrPng
              ? Qt.resolvedUrl("file://" + root.client.qrPng)
              : ""
          }

          Text {
            width: parent.width
            visible: root.hasQr
            horizontalAlignment: Text.AlignHCenter
            text: "WhatsApp \u2192 Linked devices \u2192 Link a device"
            color: root.secondaryForeground
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            wrapMode: Text.WordWrap
          }

          Text {
            width: parent.width
            visible: !root.hasQr && root.client && root.client.pendingLogin
            horizontalAlignment: Text.AlignHCenter
            text: "Getting QR code\u2026"
            color: root.secondaryForeground
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          Button {
            anchors.horizontalCenter: parent.horizontalCenter
            visible: !root.hasQr
            text: "Login"
            foreground: root.foreground
            fontFamily: root.fontFamily
            bordered: true
            onClicked: {
              if (!root.daemonOnline) daemonStarter.running = true
              if (root.client) root.client.startLogin()
            }
          }
        }

        // ── Chat list ────────────────────────────────────────────────────
        Column {
          width: parent.width
          spacing: Style.space(4)
          visible: !root.showLogin && root.view === "chats"

          ListView {
            id: listStrip
            width: parent.width
            height: Style.space(24)
            // The phone hides the filter row behind the archived list.
            visible: !root.archivedMode
            orientation: ListView.Horizontal
            spacing: Style.space(4)
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            interactive: contentWidth > width
            model: root.listTabs
            currentIndex: root.activeListIndex

            delegate: Rectangle {
              id: listChip
              required property var modelData
              required property int index
              readonly property bool active: listChip.index === root.activeListIndex

              width: chipLabel.implicitWidth + Style.space(16)
              height: ListView.view.height
              radius: height / 2
              color: listChip.active
                ? Style.selectedFillFor(root.foreground, root.bar ? root.bar.urgent : Color.accent)
                : chipMouse.containsMouse
                  ? Style.hoverFillFor(root.foreground, root.bar ? root.bar.urgent : Color.accent)
                  : Style.normalFillFor(root.foreground, Color.accent)
              border.color: listChip.active ? (root.bar ? root.bar.urgent : Color.accent) : "transparent"
              border.width: 1

              Text {
                id: chipLabel
                anchors.centerIn: parent
                text: listChip.modelData.name
                color: listChip.active ? root.foreground : root.secondaryForeground
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: listChip.active
              }

              MouseArea {
                id: chipMouse
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: root.selectList(listChip.index)
              }
            }
          }

          // Archived conversations, collapsed behind one row like the phone's
          // archived list: the first entry under the filter chips, at cursor
          // index -1 so the newest conversation is still where the cursor opens.
          CursorSurface {
            id: archiveRow
            width: parent.width
            visible: root.archiveRowVisible
            implicitHeight: archiveText.implicitHeight + Style.space(10)
            height: implicitHeight
            foreground: root.foreground
            accent: root.bar ? root.bar.urgent : Color.accent
            hasCursor: root.cursorIndex < 0

            Row {
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              Text {
                id: archiveText
                width: Math.max(0, parent.width - archiveTrailing.width - Style.space(6))
                text: "Archived"
                textFormat: Text.PlainText
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
                elide: Text.ElideRight
              }

              Row {
                id: archiveTrailing
                anchors.verticalCenter: parent.verticalCenter
                spacing: Style.space(6)

                Rectangle {
                  id: archiveBadge
                  anchors.verticalCenter: parent.verticalCenter
                  visible: root.archivedUnread > 0
                  implicitWidth: archiveBadgeLabel.implicitWidth + Style.space(8)
                  implicitHeight: archiveBadgeLabel.implicitHeight + Style.space(2)
                  width: implicitWidth
                  height: implicitHeight
                  radius: height / 2
                  color: root.bar ? root.bar.urgent : Color.urgent

                  Text {
                    id: archiveBadgeLabel
                    anchors.centerIn: parent
                    text: Model.badgeText(root.archivedUnread)
                    textFormat: Text.PlainText
                    color: Color.background
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    font.bold: true
                  }
                }

                Text {
                  id: archiveChevron
                  anchors.verticalCenter: parent.verticalCenter
                  text: "\uf054"
                  textFormat: Text.PlainText
                  color: root.secondaryForeground
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                }
              }
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onContainsMouseChanged: if (containsMouse) root.cursorIndex = -1
              onClicked: root.openArchive()
            }
          }

          Text {
            width: parent.width
            // With only archived chats left, the Archived row alone says it.
            visible: root.visibleChats.length === 0 && !root.archiveRowVisible
            text: root.archivedMode
              ? "No archived chats."
              : root.activeListId === "all" ? "No conversations yet." : "No chats in this list."
            textFormat: Text.PlainText
            color: root.secondaryForeground
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            wrapMode: Text.WordWrap
          }

          ListView {
            id: chatList
            width: parent.width
            visible: root.visibleChats.length > 0
            height: Math.min(contentHeight, Style.space(300))
            model: root.visibleChats
            clip: true
            boundsBehavior: Flickable.StopAtBounds
            interactive: contentHeight > height
            currentIndex: root.cursorIndex
            spacing: Style.space(1)
            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }

            delegate: Item {
              id: chatSlot
              required property var modelData
              required property int index

              // The last pinned chat carries a divider below it, outside the
              // row so the cursor highlight never covers it.
              readonly property bool lastPinned: {
                if ((chatSlot.modelData.pinned || 0) <= 0) return false
                var next = root.visibleChats[chatSlot.index + 1]
                return next !== undefined && (next.pinned || 0) <= 0
              }

              width: ListView.view.width
              height: chatRow.height + (chatSlot.lastPinned ? pinDivider.height + Style.space(6) : 0)

              PanelSeparator {
                id: pinDivider
                visible: chatSlot.lastPinned
                anchors.bottom: parent.bottom
                anchors.bottomMargin: Style.space(2)
                anchors.left: parent.left
                anchors.right: parent.right
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(8)
                width: undefined
                foreground: root.foreground
                strength: 0.25
              }

              CursorSurface {
                id: chatRow
                readonly property var modelData: chatSlot.modelData
                readonly property int index: chatSlot.index

                width: parent.width
                implicitHeight: rowText.implicitHeight + Style.space(10)
                height: implicitHeight
                foreground: root.foreground
                accent: root.bar ? root.bar.urgent : Color.accent
                hasCursor: root.cursorIndex === chatRow.index

                Column {
                  id: rowText
                  anchors.left: parent.left
                  anchors.right: rowMeta.left
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.leftMargin: Style.space(8)
                  anchors.rightMargin: Style.space(6)
                  spacing: Style.space(1)

                  Text {
                    width: parent.width
                    text: Model.chatTitle(chatRow.modelData)
                    color: root.foreground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    font.bold: (chatRow.modelData.unread || 0) > 0
                    elide: Text.ElideRight
                  }

                  Text {
                    width: parent.width
                    text: Model.truncate(Model.chatPreview(chatRow.modelData), 64)
                    color: root.secondaryForeground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    elide: Text.ElideRight
                  }
                }

                Column {
                  id: rowMeta
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                  anchors.rightMargin: Style.space(8)
                  spacing: Style.space(2)
                  width: Math.max(badge.implicitWidth, stamp.implicitWidth)

                  Text {
                    id: stamp
                    anchors.right: parent.right
                    text: {
                      var stampText = Model.chatTimestamp(chatRow.modelData.lastTs)
                      if ((chatRow.modelData.pinned || 0) <= 0) return stampText
                      return stampText.length > 0 ? stampText + " \uf08d" : "\uf08d"
                    }
                    color: root.secondaryForeground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                  }

                  Rectangle {
                    id: badge
                    anchors.right: parent.right
                    visible: (chatRow.modelData.unread || 0) > 0
                    implicitWidth: badgeLabel.implicitWidth + Style.space(8)
                    implicitHeight: badgeLabel.implicitHeight + Style.space(2)
                    width: implicitWidth
                    height: implicitHeight
                    radius: height / 2
                    color: root.bar ? root.bar.urgent : Color.urgent

                    Text {
                      id: badgeLabel
                      anchors.centerIn: parent
                      text: Model.badgeText(chatRow.modelData.unread)
                      color: Color.background
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: true
                    }
                  }
                }

                MouseArea {
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onContainsMouseChanged: if (containsMouse) root.cursorIndex = chatRow.index
                  onClicked: root.selectChat(chatRow.modelData.jid)
                }
              }
            }
          }
        }

        // ── Key hints ────────────────────────────────────────────────────
        Text {
          width: parent.width
          visible: !root.showLogin && root.view === "chats"
          horizontalAlignment: Text.AlignHCenter
          textFormat: Text.PlainText
          text: root.archivedMode
            ? "esc back to chats"
            : root.archivedChats.length > 0
              ? "tab lists \u00b7 a archived \u00b7 \u21e7\u2191\u2193 pins \u00b7 l lists \u00b7 r refresh"
              : "tab lists \u00b7 \u21e7\u2191\u2193 reorder pins \u00b7 l edit lists \u00b7 r refresh"
          color: root.secondaryForeground
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          elide: Text.ElideRight
        }

        // ── Conversation ─────────────────────────────────────────────────
        Column {
          width: parent.width
          spacing: Style.space(6)
          visible: !root.showLogin && root.view === "chat"

          ListView {
            id: messageList
            width: parent.width
            height: Style.space(300)
            model: root.messages
            clip: true
            spacing: Style.space(4)
            boundsBehavior: Flickable.StopAtBounds
            ScrollBar.vertical: ScrollBar { policy: ScrollBar.AsNeeded }
            onMovementEnded: root.pinToLatest = atYEnd
            onContentHeightChanged: if (root.pinToLatest) Qt.callLater(function () { messageList.positionViewAtEnd() })

            delegate: Column {
              id: messageRow
              required property var modelData
              required property int index

              width: ListView.view.width
              spacing: Style.space(3)

              readonly property var previous: messageRow.index > 0 ? root.messages[messageRow.index - 1] : null
              readonly property bool showDay: !messageRow.previous
                || !Model.sameDay(messageRow.previous.ts, messageRow.modelData.ts)

              Text {
                width: parent.width
                visible: messageRow.showDay
                horizontalAlignment: Text.AlignHCenter
                text: Model.dayLabel(messageRow.modelData.ts)
                color: root.secondaryForeground
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
              }

              Item {
                id: bubbleRow
                width: parent.width
                implicitHeight: bubble.height
                height: implicitHeight

                readonly property real pad: Style.space(8)
                // Each label's width comes from its own natural (unwrapped)
                // implicitWidth, and the bubble from those labels. Anchoring the
                // content to both bubble edges instead would make the bubble's
                // width depend on content that depends on the bubble: a binding
                // loop, which collapses every bubble to a few pixels.
                readonly property real maxInner: Math.max(Style.space(60), bubbleRow.width * 0.82 - bubbleRow.pad * 2)
                readonly property bool hasImage: !!messageRow.modelData.imagePath
                  && String(messageRow.modelData.imagePath).length > 0
                readonly property bool hasAudio: !!messageRow.modelData.audioPath
                  && String(messageRow.modelData.audioPath).length > 0
                readonly property bool hasVideo: messageRow.modelData.mediaKind === "video"
                readonly property bool showBody: {
                  var text = messageRow.modelData.text || ""
                  if (!text.length) return false
                  if ((bubbleRow.hasImage || bubbleRow.hasVideo) && Model.isMediaPlaceholder(text)) return false
                  return true
                }
                readonly property bool showSender: !messageRow.modelData.fromMe
                  && root.activeChat !== null
                  && root.activeChat.isGroup === true

                Rectangle {
                  id: bubble
                  width: bubbleContent.width + bubbleRow.pad * 2
                  height: bubbleContent.implicitHeight + bubbleRow.pad
                  anchors.right: messageRow.modelData.fromMe ? parent.right : undefined
                  anchors.left: messageRow.modelData.fromMe ? undefined : parent.left
                  radius: Style.cornerRadius > 0 ? Style.cornerRadius : Style.space(6)
                  color: messageRow.modelData.fromMe
                    ? Style.selectedFillFor(root.foreground, root.bar ? root.bar.urgent : Color.accent)
                    : Style.normalFillFor(root.foreground, Color.accent)

                  Column {
                    id: bubbleContent
                    x: bubbleRow.pad
                    y: bubbleRow.pad / 2
                    spacing: Style.space(1)
                    width: Math.max(
                      bubbleRow.showSender ? senderLabel.width : 0,
                      bubbleRow.hasImage ? photo.width : 0,
                      bubbleRow.hasVideo ? videoTile.width : 0,
                      bubbleRow.hasAudio ? audioControl.width : 0,
                      reactionsRow.visible ? reactionsRow.implicitWidth : 0,
                      bodyLabel.visible ? bodyLabel.width : 0,
                      Math.min(metaLabel.implicitWidth, bubbleRow.maxInner))

                    Text {
                      id: senderLabel
                      visible: bubbleRow.showSender
                      width: Math.min(implicitWidth, bubbleRow.maxInner)
                      text: messageRow.modelData.senderName || ""
                      color: root.bar ? root.bar.urgent : Color.accent
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                      font.bold: true
                      elide: Text.ElideRight
                    }

                    Image {
                      id: photo
                      visible: bubbleRow.hasImage && photo.status !== Image.Error
                      width: Math.min(bubbleRow.maxInner, Style.space(220))
                      height: photo.sourceSize.height > 0
                        ? Math.min(Style.space(200), photo.sourceSize.height * (width / Math.max(1, photo.sourceSize.width)))
                        : Style.space(140)
                      fillMode: Image.PreserveAspectFit
                      asynchronous: true
                      cache: true
                      source: bubbleRow.hasImage
                        ? Qt.resolvedUrl("file://" + messageRow.modelData.imagePath)
                        : ""

                      MouseArea {
                        id: photoMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.peekImagePath = messageRow.modelData.imagePath

                        Rectangle {
                          anchors.fill: parent
                          color: photoMouse.containsMouse ? "#20ffffff" : "transparent"
                          radius: Style.cornerRadius > 0 ? Style.cornerRadius : Style.space(4)

                          Text {
                            anchors.centerIn: parent
                            visible: photoMouse.containsMouse
                            text: "\uf00e"
                            font.family: root.fontFamily
                            font.pixelSize: Style.font.title
                            color: "#ffffff"
                          }
                        }
                      }
                    }

                    Rectangle {
                      id: videoTile
                      readonly property bool loading: root.pendingVideoId === messageRow.modelData.id
                      visible: bubbleRow.hasVideo
                      width: Math.min(bubbleRow.maxInner, Style.space(220))
                      height: videoPoster.status === Image.Ready && videoPoster.sourceSize.width > 0
                        ? Math.min(Style.space(200), videoPoster.sourceSize.height * (width / videoPoster.sourceSize.width))
                        : width * 9 / 16
                      radius: Style.cornerRadius > 0 ? Style.cornerRadius : Style.space(4)
                      color: "#40000000"
                      clip: true

                      Image {
                        id: videoPoster
                        anchors.fill: parent
                        fillMode: Image.PreserveAspectCrop
                        asynchronous: true
                        cache: true
                        source: messageRow.modelData.videoThumbPath
                          ? Qt.resolvedUrl("file://" + messageRow.modelData.videoThumbPath)
                          : ""
                      }

                      Rectangle {
                        anchors.centerIn: parent
                        width: Style.space(40)
                        height: width
                        radius: width / 2
                        color: videoMouse.containsMouse ? "#c0000000" : "#90000000"

                        Text {
                          anchors.centerIn: parent
                          // Play glyph sits optically left of centre in most Nerd Fonts.
                          anchors.horizontalCenterOffset: videoTile.loading ? 0 : Style.space(2)
                          text: videoTile.loading ? "\uf110" : "\uf04b"
                          font.family: root.fontFamily
                          font.pixelSize: Style.font.title
                          color: "#ffffff"
                        }
                      }

                      MouseArea {
                        id: videoMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.playVideo(messageRow.modelData)
                      }
                    }

                    Row {
                      id: audioControl
                      visible: bubbleRow.hasAudio
                      spacing: Style.space(5)

                      PanelActionButton {
                        iconText: voicePlayer.playbackState === MediaPlayer.PlayingState
                          && voicePlayer.source.toString() === Qt.resolvedUrl("file://" + messageRow.modelData.audioPath).toString()
                          ? "\uf04c" : "\uf04b"
                        tooltipText: "Play audio"
                        foreground: root.foreground
                        fontFamily: root.fontFamily
                        onClicked: {
                          var source = Qt.resolvedUrl("file://" + messageRow.modelData.audioPath)
                          if (voicePlayer.playbackState === MediaPlayer.PlayingState && voicePlayer.source.toString() === source.toString()) voicePlayer.stop()
                          else {
                            voicePlayer.source = source
                            voicePlayer.play()
                          }
                        }
                      }

                      Text {
                        anchors.verticalCenter: parent.verticalCenter
                        text: "Audio"
                        color: root.foreground
                        font.family: root.fontFamily
                        font.pixelSize: Style.font.body
                      }
                    }

                    Text {
                      id: bodyLabel
                      visible: bubbleRow.showBody
                      width: Math.min(implicitWidth, bubbleRow.maxInner)
                      textFormat: Text.StyledText
                      text: Model.formatMessageText(messageRow.modelData.text, root.bar ? root.bar.urgent : Color.accent)
                      color: root.foreground
                      linkColor: root.bar ? root.bar.urgent : Color.accent
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.body
                      wrapMode: Text.Wrap
                      onLinkActivated: function (link) {
                        if (link) {
                          if (!Qt.openUrlExternally(link)) linkLauncher.open(link)
                        }
                      }

                      MouseArea {
                        anchors.fill: parent
                        acceptedButtons: Qt.NoButton
                        hoverEnabled: true
                        cursorShape: bodyLabel.hoveredLink.length > 0 ? Qt.PointingHandCursor : Qt.IBeamCursor
                      }
                    }

                    Text {
                      id: metaLabel
                      width: parent.width
                      horizontalAlignment: Text.AlignRight
                      text: {
                        var stampText = Model.messageTimestamp(messageRow.modelData.ts)
                        if (!messageRow.modelData.fromMe) return stampText
                        return stampText + " " + Model.statusGlyph(messageRow.modelData.status)
                      }
                      color: messageRow.modelData.fromMe && Model.statusIsRead(messageRow.modelData.status)
                        ? (root.bar ? root.bar.urgent : Color.accent)
                        : root.secondaryForeground
                      font.family: root.fontFamily
                      font.pixelSize: Style.font.caption
                    }

                    Row {
                      id: reactionsRow
                      visible: (messageRow.modelData.reactions || []).length > 0
                      spacing: Style.space(3)

                      Repeater {
                        model: Model.reactionGroups(messageRow.modelData.reactions || [])
                        delegate: Rectangle {
                          required property var modelData
                          width: reactionLabel.implicitWidth + Style.space(10)
                          height: Style.space(22)
                          radius: height / 2
                          color: Style.normalFillFor(root.foreground, Color.accent)
                          border.color: Qt.rgba(root.foreground.r, root.foreground.g, root.foreground.b, 0.28)
                          border.width: 1

                          Text {
                            id: reactionLabel
                            anchors.centerIn: parent
                            text: modelData.emoji + (modelData.count > 1 ? " " + modelData.count : "")
                            color: root.foreground
                            font.family: root.fontFamily
                            font.pixelSize: Style.font.caption
                          }
                        }
                      }
                    }
                  }

                }

                HoverHandler {
                  id: bubbleHover
                  onHoveredChanged: {
                    if (hovered) reactionDismissTimer.stop()
                    else reactionDismissTimer.restart()
                  }
                }

                Rectangle {
                  id: reactionButton
                  visible: bubbleHover.hovered || reactionButtonMouse.containsMouse
                    || root.reactionTargetId === messageRow.modelData.id
                  width: Math.max(Style.space(22), Style.font.icon + Style.spacing.sm * 2)
                  height: width
                  x: Math.min(bubble.x + bubble.width + Style.space(2), bubbleRow.width - width)
                  y: bubble.y + (bubble.height - height) / 2
                  radius: Style.cornerRadius
                  color: reactionButtonMouse.containsMouse
                    ? Style.hoverFillFor(root.secondaryForeground, root.secondaryForeground)
                    : "transparent"

                  Text {
                    anchors.centerIn: parent
                    text: "\uf118"
                    color: reactionButtonMouse.containsMouse ? root.foreground : root.secondaryForeground
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.icon
                  }

                  MouseArea {
                    id: reactionButtonMouse
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onContainsMouseChanged: {
                      if (containsMouse) reactionDismissTimer.stop()
                      else if (!bubbleHover.hovered && !reactionPaletteHover.containsMouse) reactionDismissTimer.restart()
                    }
                    onClicked: {
                      root.reactionTargetId = root.reactionTargetId === messageRow.modelData.id ? "" : messageRow.modelData.id
                      reactionDismissTimer.stop()
                    }
                  }
                }

                Item {
                  id: reactionPalette
                  visible: root.reactionTargetId === messageRow.modelData.id
                  z: 10
                  width: reactionEmojiRow.implicitWidth
                  height: reactionEmojiRow.implicitHeight
                  x: Math.max(0, Math.min(reactionButton.x + reactionButton.width / 2 - width / 2, bubbleRow.width - width))
                  y: reactionButton.y - height - Style.space(3)

                  MouseArea {
                    id: reactionPaletteHover
                    anchors.fill: parent
                    hoverEnabled: true
                    acceptedButtons: Qt.NoButton
                    onContainsMouseChanged: {
                      if (containsMouse) reactionDismissTimer.stop()
                      else if (!bubbleHover.hovered && !reactionButtonMouse.containsMouse) reactionDismissTimer.restart()
                    }
                  }

                  Row {
                    id: reactionEmojiRow
                    spacing: Style.space(2)

                    Repeater {
                      model: ["👍", "❤️", "😂", "😮", "😢", "🙏"]
                      delegate: PanelActionButton {
                        required property string modelData
                        iconText: modelData
                        tooltipText: "React " + modelData
                        foreground: root.foreground
                        fontFamily: root.fontFamily
                        onClicked: root.sendReaction(messageRow.modelData.id, modelData)
                      }
                    }
                  }
                }
              }
            }
          }

          Text {
            width: parent.width
            visible: root.messages.length === 0
            text: "No messages loaded yet."
            color: root.secondaryForeground
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }

          // ── Inline reply ───────────────────────────────────────────────
          Item {
            width: parent.width
            implicitHeight: Math.max(composer.implicitHeight, attachButton.implicitHeight, microphoneButton.implicitHeight)

            PanelActionButton {
              id: attachButton
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              iconText: "\uf0c6"
              tooltipText: "Attach file"
              enabled: root.linked
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: if (!filePicker.running) filePicker.running = true
            }

            TextField {
              id: composer
              anchors.left: attachButton.right
              anchors.leftMargin: Style.space(6)
              anchors.right: microphoneButton.left
              anchors.rightMargin: Style.space(6)
              anchors.verticalCenter: parent.verticalCenter
              foreground: root.foreground
              accent: root.bar ? root.bar.urgent : Color.accent
              placeholderText: root.linked ? "Reply\u2026" : "Not connected"
              enabled: root.linked
              onAccepted: root.sendReply()
              onTextChanged: {
                if (!root.client || !root.activeJid || !text.length) return
                if (!typingTimer.running) root.client.setTyping(root.activeJid, "composing")
                typingTimer.restart()
              }
              Keys.onEscapePressed: function (event) {
                if (composer.text.length > 0) composer.text = ""
                else root.back()
                event.accepted = true
              }
            }

            PanelActionButton {
              id: microphoneButton
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              iconText: voiceRecorder.recorderState === MediaRecorder.RecordingState ? "\uf04d" : "\uf130"
              tooltipText: voiceRecorder.recorderState === MediaRecorder.RecordingState ? "Stop and send voice note" : "Record voice note"
              enabled: root.linked
              foreground: root.foreground
              fontFamily: root.fontFamily
              onClicked: root.toggleRecording()
            }
          }

          Process {
            id: filePicker
            command: [root.pluginDir + "/bin/omarchy-whatsapp-pick-file"]
            stdout: StdioCollector { id: filePickerOutput; waitForEnd: true }
            onExited: function(exitCode) {
              var path = String(filePickerOutput.text || "").trim()
              if (exitCode === 0 && path.length > 0) root.sendFile(path)
            }
          }

        }
      }

      // ── List picker (l) ────────────────────────────────────────────────
      Rectangle {
        id: listPicker
        visible: root.listPickerOpen
        anchors.fill: parent
        z: 10
        color: Qt.rgba(Color.background.r, Color.background.g, Color.background.b, 0.94)
        focus: root.listPickerOpen

        Keys.onPressed: function (event) {
          var count = root.customLists.length
          if (event.key === Qt.Key_Escape || event.text === "l" || event.text === "q") {
            root.closeListPicker()
          } else if (event.key === Qt.Key_Down || event.text === "j") {
            root.listPickerIndex = Math.min(count - 1, root.listPickerIndex + 1)
          } else if (event.key === Qt.Key_Up || event.text === "k") {
            root.listPickerIndex = Math.max(0, root.listPickerIndex - 1)
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter || event.key === Qt.Key_Space) {
            root.toggleListMembership(root.listPickerIndex)
          } else {
            return
          }
          event.accepted = true
        }

        MouseArea { anchors.fill: parent; onClicked: root.closeListPicker() }

        Column {
          anchors.centerIn: parent
          width: Math.min(parent.width - Style.space(40), Style.space(260))
          spacing: Style.space(4)

          Text {
            width: parent.width
            text: {
              var chat = root.pickerChat()
              return "Lists for " + (chat ? Model.chatTitle(chat) : "")
            }
            color: root.foreground
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            font.bold: true
            elide: Text.ElideRight
          }

          Repeater {
            model: root.customLists

            CursorSurface {
              id: pickerRow
              required property var modelData
              required property int index
              readonly property bool member: {
                var chat = root.pickerChat()
                return chat !== null && (chat.lists || []).indexOf(pickerRow.modelData.id) !== -1
              }

              width: parent.width
              height: pickerLabel.implicitHeight + Style.space(10)
              foreground: root.foreground
              accent: root.bar ? root.bar.urgent : Color.accent
              hasCursor: root.listPickerIndex === pickerRow.index

              Text {
                id: pickerLabel
                anchors.left: parent.left
                anchors.leftMargin: Style.space(8)
                anchors.verticalCenter: parent.verticalCenter
                text: (pickerRow.member ? "\uf14a  " : "\uf096  ") + pickerRow.modelData.name
                color: root.foreground
                font.family: root.fontFamily
                font.pixelSize: Style.font.body
              }

              MouseArea {
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onContainsMouseChanged: if (containsMouse) root.listPickerIndex = pickerRow.index
                onClicked: root.toggleListMembership(pickerRow.index)
              }
            }
          }

          Text {
            width: parent.width
            horizontalAlignment: Text.AlignHCenter
            text: "\u21b5 toggle  \u00b7  esc done"
            color: root.secondaryForeground
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
          }
        }
      }

      ConfirmDialog {
        id: logoutConfirm
        anchors.fill: parent
        opened: root.logoutConfirmOpen
        z: 10
        focus: opened
        message: "Log out and unlink this device?"
        confirmText: "Log out"
        foreground: root.foreground
        fontFamily: root.fontFamily
        onCanceled: root.cancelLogout()
        onConfirmed: root.confirmLogout()

        Keys.onPressed: function (event) {
          if (handleKey(event)) event.accepted = true
        }
      }
    }
  }

  // ── Desktop Screen-Centered Image Peek Window ───────────────────────
  PanelWindow {
    id: imagePeekOverlay
    visible: root.peekActive
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    exclusionMode: ExclusionMode.Ignore
    WlrLayershell.namespace: "omarchy-whatsapp-peek"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: root.peekActive ? WlrKeyboardFocus.Exclusive : WlrKeyboardFocus.None

    onVisibleChanged: {
      if (visible) {
        Qt.callLater(function () { peekKeyCatcher.forceActiveFocus() })
      }
    }

    Rectangle {
      anchors.fill: parent
      color: Qt.rgba(0, 0, 0, 0.82)

      MouseArea {
        anchors.fill: parent
        onClicked: root.closePeek()
      }
    }

    Item {
      id: peekKeyCatcher
      anchors.fill: parent
      focus: root.peekActive

      Keys.onEscapePressed: function (event) {
        root.closePeek()
        event.accepted = true
      }
      Keys.onSpacePressed: function (event) {
        if (!peekVideo.visible) return
        peekVideo.togglePlayback()
        event.accepted = true
      }
      Keys.onLeftPressed: function (event) {
        if (!peekVideo.visible) return
        peekVideo.seek(Math.max(0, peekVideo.position - 5000))
        event.accepted = true
      }
      Keys.onRightPressed: function (event) {
        if (!peekVideo.visible) return
        peekVideo.seek(Math.min(peekVideo.duration, peekVideo.position + 5000))
        event.accepted = true
      }

      Item {
        anchors.centerIn: parent
        width: Math.min(parent.width * 0.85, Style.space(950))
        height: Math.min(parent.height * 0.85, Style.space(850))

        Image {
          id: peekImage
          visible: root.peekImagePath.length > 0
          anchors.centerIn: parent
          width: Math.min(parent.width, sourceSize.width > 0 ? sourceSize.width : parent.width)
          height: Math.min(parent.height, sourceSize.height > 0 ? sourceSize.height : parent.height)
          fillMode: Image.PreserveAspectFit
          asynchronous: true
          source: peekImage.visible ? Qt.resolvedUrl("file://" + root.peekImagePath) : ""

          MouseArea {
            anchors.fill: parent
            onClicked: function (event) { event.accepted = true }
          }
        }

        Video {
          id: peekVideo
          visible: root.peekVideoPath.length > 0
          anchors.fill: parent
          anchors.bottomMargin: peekProgress.height + Style.space(8)
          fillMode: VideoOutput.PreserveAspectFit
          autoPlay: true
          source: root.peekVideoPath.length > 0 ? Qt.resolvedUrl("file://" + root.peekVideoPath) : ""

          function togglePlayback() {
            if (playbackState === MediaPlayer.PlayingState) pause()
            else play()
          }

          MouseArea {
            anchors.fill: parent
            onClicked: peekVideo.togglePlayback()
          }

          Text {
            anchors.centerIn: parent
            visible: peekVideo.playbackState !== MediaPlayer.PlayingState
            text: "\uf04b"
            font.family: root.fontFamily
            font.pixelSize: Style.font.title * 2
            color: "#ffffff"
          }
        }

        Item {
          id: peekProgress
          visible: peekVideo.visible
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.bottom: parent.bottom
          height: Style.space(20)

          Text {
            id: peekTime
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: Model.formatDuration(peekVideo.position) + " / " + Model.formatDuration(peekVideo.duration)
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            color: "#ffffff"
          }

          Rectangle {
            id: peekTrack
            anchors.left: parent.left
            anchors.right: peekTime.left
            anchors.rightMargin: Style.space(10)
            anchors.verticalCenter: parent.verticalCenter
            height: Style.space(4)
            radius: height / 2
            color: "#50ffffff"

            Rectangle {
              width: peekVideo.duration > 0 ? parent.width * peekVideo.position / peekVideo.duration : 0
              height: parent.height
              radius: parent.radius
              color: root.bar ? root.bar.urgent : Color.accent
            }
          }

          MouseArea {
            anchors.fill: peekTrack
            anchors.topMargin: -Style.space(8)
            anchors.bottomMargin: -Style.space(8)
            cursorShape: Qt.PointingHandCursor
            onClicked: function (event) {
              if (peekVideo.duration > 0) peekVideo.seek(peekVideo.duration * event.x / peekTrack.width)
            }
          }
        }
      }
    }
  }
}
