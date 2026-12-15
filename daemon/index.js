import { chmodSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync, unlinkSync } from 'node:fs'
import { spawn } from 'node:child_process'
import { hostname, release } from 'node:os'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import makeWASocket, {
  DisconnectReason,
  fetchLatestBaileysVersion,
  jidNormalizedUser,
  makeCacheableSignalKeyStore,
  useMultiFileAuthState,
  USyncQuery,
  USyncUser
} from 'baileys'
import QRCode from 'qrcode'

import { authDir, ensureDirs, mediaDir, pidFile, qrPngFileFor, qrTxtFile, socketPath, stateDir } from './lib/paths.js'
import { logger, waLogger } from './lib/logger.js'
import { Store, normalizeJid, pinRank } from './lib/store.js'
import { scanAppState } from './lib/appstate.js'
import { Notifier } from './lib/notify.js'
import { Bus } from './lib/server.js'
import { extractMedia, isGroupJid, isIgnorableChat, isMediaPlaceholder, isSilent, messageText, messageType, prettyJid, reactionDetails } from './lib/message.js'
import { existingMediaPath, MediaCache, pathField, writeVideoThumbnail } from './lib/media.js'
import {
  applyChatNotificationPreferences,
  isChatMuted,
  muteExpiryDelayMs,
  shouldNotifyChat
} from './lib/preferences.js'
import { watchPluginState as observePluginState } from './lib/plugin-state.js'
import { isDaemonProcess } from './lib/pid.js'

const RECONNECT_BASE_MS = 2000
const RECONNECT_MAX_MS = 60000
// WhatsApp hands out a batch of ~6 QR refs and then closes the socket with 408.
// That is the normal rhythm of pairing, not a failure, so the next batch is one
// quick reconnect away rather than an exponential backoff.
const PAIRING_RETRY_MS = 1500
// 515 means "handshake done, reconnect now" and arrives right after a successful
// scan. Waiting here would stall the login the user just completed.
const RESTART_RETRY_MS = 250
// Pairing does not run forever. Without this the daemon regenerates a QR every
// 20s for as long as it is enabled, hammering WhatsApp's pairing endpoint for an
// account that may never be linked.
const PAIRING_WINDOW_MS = Math.max(
  15000,
  Number(process.env.OMARCHY_WHATSAPP_PAIRING_WINDOW_MS) || 5 * 60 * 1000
)
const MAX_QR_PER_PAIRING = 32
const PRINT_QR = process.env.OMARCHY_WHATSAPP_PRINT_QR === '1'

// Messages predating this run are backlog, not news: they were already
// notified by the phone, so replaying them as toasts on every daemon start
// would be noise.
const startedAt = Math.floor(Date.now() / 1000)

// proto.WebMessageInfo.Status: 0 error, 1 pending, 2 server, 3 delivered, 4 read, 5 played.
const MSG_PENDING = 1
const MSG_SERVER_ACK = 2
const MSG_DELIVERED = 3
const MSG_READ = 4
const MSG_PLAYED = 5
const MAX_AUDIO_BYTES = 16 * 1024 * 1024
const MAX_DOCUMENT_BYTES = 2 * 1024 * 1024 * 1024
const MAX_VIDEO_BYTES = 100 * 1024 * 1024
// Only MP4 plays reliably in every WhatsApp client; other containers go as documents.
const VIDEO_EXTENSIONS = new Set(['mp4', 'm4v'])

const store = new Store()
const notifier = new Notifier()
const media = new MediaCache()
const bus = new Bus(socketPath)

let sock = null
let connection = 'idle'
let qrVersion = 0
let hasQr = false
let currentQrPng = ''
// Pairing window bookkeeping, plus the live creds so a 401 can be told apart
// from "this pairing attempt was rejected".
let pairingStartedAt = 0
let qrCount = 0
let pairingStopped = true
let pairingWanted = false
let creds = null
let needsLogin = false
let lastError = ''
// Shown next to the login QR after a pairing failed and was reset.
let loginNotice = ''
let reconnectAttempts = 0
let reconnectTimer = null
let connecting = false
let stopping = false
let connectGen = 0
let chatsFlushTimer = null
let lastStateJson = ''
let resolvingNames = false
let refreshInFlight = false
const groupNames = new Map()
const wantedChats = new Set()
/** @type {Map<string, NodeJS.Timeout>} */
const muteExpiryTimers = new Map()
// The panel filters by list client-side, so it needs the whole chat pool, not
// just the first screenful.
const CHAT_POOL = 300
const LIST_SYNC_DEBOUNCE_MS = 2000
let appStateKeys = null
let listSyncTimer = null
let listSyncInFlight = null
const APP_STATE_COLLECTIONS = [
  'critical_block',
  'critical_unblock_low',
  'regular_high',
  'regular_low',
  'regular'
]

function clearMuteExpiry(jid) {
  const timer = muteExpiryTimers.get(jid)
  if (!timer) return
  clearTimeout(timer)
  muteExpiryTimers.delete(jid)
}

// Timed mutes must refresh the bar badge when they elapse, even with no new
// WhatsApp event. Always mutes (-1) never arm a timer.
function scheduleMuteExpiry(chat) {
  if (!chat?.jid) return
  clearMuteExpiry(chat.jid)
  const delay = muteExpiryDelayMs(chat)
  if (delay === null) return
  if (delay === 0) {
    chat.muted = false
    return
  }
  const timer = setTimeout(() => {
    muteExpiryTimers.delete(chat.jid)
    const current = store.chat(chat.jid)
    if (!current || isChatMuted(current)) return
    current.muted = false
    store.markDirty()
    pushState()
    pushChatsSoon()
  }, Math.min(delay, 2_147_483_647))
  timer.unref?.()
  muteExpiryTimers.set(chat.jid, timer)
}

// Baileys timestamps arrive as number | Long | string depending on where in the
// protocol they came from.
function toTs(value) {
  if (value === null || value === undefined) return 0
  if (typeof value === 'number') return Math.floor(value)
  if (typeof value === 'string') return Math.floor(Number(value) || 0)
  if (typeof value.toNumber === 'function') return Math.floor(value.toNumber())
  if (typeof value.low === 'number') return Math.floor(value.low)
  return 0
}

function isLinked() {
  return !!(creds?.registered || creds?.me?.id || store.me?.id)
}

function state() {
  return {
    t: 'state',
    connection,
    needsLogin,
    hasQr,
    qrVersion,
    qrPng: hasQr ? currentQrPng : '',
    pairingStopped,
    linked: isLinked(),
    me: store.me,
    unread: store.totalUnread(),
    lastError,
    loginNotice,
    daemonPid: process.pid
  }
}

function snapshot() {
  return { ...state(), t: 'state', chats: store.chatList(CHAT_POOL), lists: store.lists }
}

function pushState() {
  const next = state()
  const key = JSON.stringify(next)
  if (key === lastStateJson) return
  lastStateJson = key
  bus.broadcast(next)
}

function chatsFrame(limit = CHAT_POOL) {
  return { t: 'chats', chats: store.chatList(limit), lists: store.lists, unread: store.totalUnread() }
}

function pushChats(limit = CHAT_POOL) {
  bus.broadcast(chatsFrame(limit))
}

// Re-read pins, favourites, and chat lists from WhatsApp's app state. Calls
// made while a scan runs share it.
function syncLists() {
  if (listSyncInFlight) return listSyncInFlight
  const target = sock
  if (!target || connection !== 'open' || !appStateKeys) return Promise.resolve(false)
  listSyncInFlight = scanAppState(target, appStateKeys, logger)
    .then((result) => {
      if (sock !== target) return false
      const pinned = store.applyAppState(result)
      for (const jid of pinned) resolveGroupName(jid)
      logger.info({
        pins: result.pins ? [...result.pins.values()].filter((ts) => ts > 0).length : null,
        favorites: result.favorites?.length ?? null,
        lists: result.labels?.length ?? null
      }, 'appstate: lists synced')
      pushChats()
      return true
    })
    .catch((err) => {
      logger.warn({ err: err?.message }, 'appstate: list sync failed')
      return false
    })
    .finally(() => { listSyncInFlight = null })
  return listSyncInFlight
}

// The phone keys list entries by LID for contacts where it has one.
function appStateJid(jid) {
  const canonical = store.canonicalJid(jid) || normalizeJid(jid)
  if (isGroupJid(canonical)) return canonical
  for (const [from, to] of store.aliases) {
    if (from.endsWith('@lid') && store.canonicalJid(to) === canonical) return from
  }
  return canonical
}

// Lists live in the "regular" app-state collection, which Baileys keeps in
// sync, so its own addChatLabel / removeChatLabel can write them.
async function setListMember(jid, listId, member) {
  if (!sock || connection !== 'open') throw new Error('Not connected to WhatsApp')
  const target = appStateJid(jid)
  if (member) await sock.addChatLabel(target, listId)
  else await sock.removeChatLabel(target, listId)
  store.setListMembership(listId, target, member)
  pushChats()
  syncListsSoon()
}

function syncListsSoon(delay = LIST_SYNC_DEBOUNCE_MS) {
  if (listSyncTimer) clearTimeout(listSyncTimer)
  listSyncTimer = setTimeout(() => {
    listSyncTimer = null
    syncLists()
  }, delay)
  listSyncTimer.unref?.()
}

function pushChatsSoon() {
  if (chatsFlushTimer) return
  chatsFlushTimer = setTimeout(() => {
    chatsFlushTimer = null
    pushChats()
  }, 300)
  chatsFlushTimer.unref?.()
}

// Forget the stored app-state versions so the next sync starts from version 0
// and fetches full snapshots. Later syncs only fetch patches after the stored
// version, so a snapshot that was never applied (for example contact names
// after pairing) would otherwise never come back.
async function resetAppStateVersions() {
  if (!appStateKeys) return
  const cleared = Object.fromEntries(APP_STATE_COLLECTIONS.map((name) => [name, null]))
  await appStateKeys.set({ 'app-state-sync-version': cleared })
}

async function pullLatestFromWhatsApp({ full = false } = {}) {
  if (!sock || connection !== 'open') return false
  if (full) await resetAppStateVersions()
  if (typeof sock.resyncAppState === 'function') {
    await sock.resyncAppState(APP_STATE_COLLECTIONS, false)
  }
  if (typeof sock.cleanDirtyBits === 'function') {
    await sock.cleanDirtyBits('account_sync')
  }
  return true
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms))
}

function senderNameFor(chatJid, message) {
  if (message.key?.fromMe) return store.me?.name || 'You'
  const participant = message.key?.participant || message.participant
  if (isGroupJid(chatJid) && participant) {
    return store.lookupName(participant)
      || store.lookupName(message.key?.participantAlt || message.key?.participantPn)
      || message.pushName
      || prettyJid(participant)
  }
  return store.lookupName(chatJid) || message.pushName || prettyJid(chatJid)
}

function learnAliasesFromMessage(raw) {
  const key = raw?.key || {}
  if (key.remoteJid && (key.remoteJidAlt || key.senderPn)) {
    store.alias(key.remoteJid, key.remoteJidAlt || key.senderPn)
  }
  if (key.senderLid && key.senderPn) store.alias(key.senderLid, key.senderPn)
  // Baileys 7 renamed participantPn to participantAlt; older stored keys keep the old name.
  const participantPn = key.participantAlt || key.participantPn
  if (key.participant && participantPn) store.alias(key.participant, participantPn)
  if (key.participantLid && participantPn) store.alias(key.participantLid, participantPn)
}

function storedToWaContent(message) {
  if (!message) return undefined
  if (message.media) {
    const node = { mimetype: message.media.mimetype }
    if (message.text && !isMediaPlaceholder(message.text)) node.caption = message.text
    if (message.media.kind === 'sticker') return { stickerMessage: node }
    if (message.media.kind === 'audio') return { audioMessage: node }
    if (message.media.kind === 'video') return message.media.ptv ? { ptvMessage: node } : { videoMessage: node }
    return { imageMessage: node }
  }
  if (!message.text) return undefined
  return { conversation: message.text }
}

async function getStoredMessage(key) {
  if (!key?.id) return undefined
  const retry = store.retryMessage(key)
  if (retry) return retry
  const found = store.findMessage(key.remoteJid, key.id)
  return storedToWaContent(found)
}

const RECENT_APPEND_WINDOW_S = 5 * 60

function isRecentIncoming(message) {
  const ts = message?.ts || 0
  return ts >= Math.max(0, startedAt - RECENT_APPEND_WINDOW_S)
}

// Convert a raw Baileys message into the flat shape the panel renders and the
// store persists.
function publicMessage(message) {
  if (!message) return message
  const { media, retryMessage: _retryMessage, ...rest } = message
  if (media?.kind) rest.mediaKind = media.kind
  return rest
}

function asStatus(value) {
  if (typeof value === 'number' && Number.isFinite(value)) return value
  if (value && typeof value.toNumber === 'function') {
    const n = value.toNumber()
    return Number.isFinite(n) ? n : 0
  }
  const n = Number(value)
  return Number.isFinite(n) ? n : 0
}

function statusFromReceipt(receipt) {
  if (!receipt || typeof receipt !== 'object') return 0
  const type = receipt.receiptType || receipt.type
  if (receipt.readTimestamp || type === 'read' || type === 'read-self') return MSG_READ
  if (type === 'played') return MSG_PLAYED
  if (type === 'sender') return MSG_SERVER_ACK
  if (receipt.receiptTimestamp || type === undefined || type === 'inactive' || type === 'peer_msg') {
    return MSG_DELIVERED
  }
  return 0
}

function applyMessageStatus(jid, id, status) {
  const next = asStatus(status)
  if (!id || next < MSG_PENDING) return false
  const canonical = store.canonicalJid(jid) || normalizeJid(jid) || jid
  const found = store.findMessage(canonical, id)
  if (!found) return false
  if (next <= (found.status || 0)) return false
  found.status = next
  store.markDirty()
  const chatJid = store.canonicalJid(found.key?.remoteJid) || found.key?.remoteJid || canonical
  bus.broadcast({ t: 'messageStatus', jid: chatJid, id, status: next })
  if (chatJid !== canonical) {
    bus.broadcast({ t: 'messageStatus', jid: canonical, id, status: next })
  }
  return true
}

function flatten(chatJid, message) {
  const ts = toTs(message.messageTimestamp)
  const attachment = extractMedia(message.message)
  const id = message.key?.id || `${ts}-${Math.random().toString(36).slice(2, 8)}`
  const flat = {
    id,
    ts,
    fromMe: !!message.key?.fromMe,
    text: attachment ? (attachment.caption || messageText(message.message)) : messageText(message.message),
    type: messageType(message.message),
    senderName: senderNameFor(chatJid, message),
    senderJid: message.key?.participant ? jidNormalizedUser(message.key.participant) : '',
    status: asStatus(message.status),
    key: {
      remoteJid: message.key?.remoteJid || chatJid,
      id: message.key?.id || '',
      fromMe: !!message.key?.fromMe,
      participant: message.key?.participant || undefined
    }
  }
  if (attachment) {
    const { caption, thumbnail, ...payload } = attachment
    flat.media = payload
    flat[pathField(payload.kind)] = existingMediaPath({ id, media: payload })
    if (payload.kind === 'video') flat.videoThumbPath = writeVideoThumbnail(id, thumbnail)
  }
  return flat
}

async function resolveGroupName(jid) {
  if (!isGroupJid(jid) || groupNames.has(jid) || !sock) return
  groupNames.set(jid, true)
  try {
    const metadata = await sock.groupMetadata(jid)
    if (metadata?.subject) {
      store.rememberName(jid, metadata.subject)
      pushChats()
    }
  } catch (err) {
    logger.debug({ err, jid }, 'group metadata lookup failed')
  }
}

function ingest(chatJid, raw) {
  if (isIgnorableChat(chatJid)) return null
  if (isSilent(raw.message)) return null

  learnAliasesFromMessage(raw)
  const hintedPn = raw?.key?.remoteJidAlt || raw?.key?.senderPn
  if (hintedPn) store.alias(chatJid, hintedPn)
  const canonicalTarget = store.canonicalJid(chatJid) || store.canonicalJid(hintedPn) || chatJid
  if (String(canonicalTarget).endsWith('@lid')) scheduleLidResolve(canonicalTarget)

  const message = flatten(canonicalTarget, raw)
  if (!message.ts) message.ts = Math.floor(Date.now() / 1000)

  const prior = store.findMessage(canonicalTarget, message.id)
  const existed = !!prior
  // A redelivery must not move the message in time or bump the chat to the top.
  if (prior?.ts) message.ts = prior.ts

  store.upsertMessage(canonicalTarget, message)
  const chat = store.touchChat(canonicalTarget, message)

  if (!chat.isGroup && !raw.key?.fromMe && raw.pushName) {
    store.rememberPushName(canonicalTarget, raw.pushName)
  }

  const participant = raw.key?.participant || raw.participant
  if (chat.isGroup && !raw.key?.fromMe && participant && raw.pushName) {
    store.rememberPushName(participant, raw.pushName)
  }

  resolveGroupName(canonicalTarget)

  if (message.fromMe) store.setUnread(canonicalTarget, 0)

  const chatKey = normalizeJid(canonicalTarget)
  if (message.media && !message[pathField(message.media.kind)] && (wantedChats.has(chatKey) || wantedChats.has(canonicalTarget))) {
    media.enqueue(canonicalTarget, message)
  }
  return { message, canonicalTarget, existed }
}

function ingestReaction(chatJid, raw) {
  const details = reactionDetails(raw?.message)
  if (!details || isIgnorableChat(chatJid)) return null

  learnAliasesFromMessage(raw)
  const canonicalTarget = store.canonicalJid(chatJid) || normalizeJid(chatJid) || chatJid
  const sender = raw.key?.fromMe
    ? store.me?.id
    : raw.key?.participant || raw.participant || raw.key?.remoteJid
  if (!sender) return null

  const target = store.applyReaction(canonicalTarget, details.id, {
    emoji: details.text,
    senderJid: jidNormalizedUser(sender),
    senderName: senderNameFor(canonicalTarget, raw),
    fromMe: raw.key?.fromMe === true
  })
  if (!target) return null
  const targetChat = store.canonicalJid(target.key?.remoteJid) || canonicalTarget
  return { target, canonicalTarget: targetChat }
}

function applyChatMetadata(rawChats) {
  let unreadChanged = false
  for (const raw of rawChats || []) {
    const jid = raw?.id
    if (!jid || isIgnorableChat(jid)) continue
    const canonical = store.canonicalJid(jid) || normalizeJid(jid) || jid
    if (raw.pnJid) store.alias(canonical, raw.pnJid)
    if (raw.lidJid) store.alias(canonical, raw.lidJid)
    const chat = store.chat(canonical)
    if (raw.name) store.rememberName(canonical, raw.name)

    if (raw.unreadCount !== undefined && raw.unreadCount !== null) {
      let count = 0
      if (typeof raw.unreadCount === 'number') {
        // In WhatsApp protocol, unreadCount = -1 means "marked as unread" on another device
        count = raw.unreadCount < 0 ? 1 : raw.unreadCount
      }
      if (chat.unread !== count) {
        store.setUnread(canonical, count)
        unreadChanged = true
      }
      chat.lastUnreadSync = Date.now()
    } else if (raw.unread === true || raw.markedUnread === true) {
      if (chat.unread === 0) {
        store.setUnread(canonical, 1)
        unreadChanged = true
      }
      chat.lastUnreadSync = Date.now()
    } else if (raw.unread === false || raw.read === true) {
      if (chat.unread !== 0) {
        store.setUnread(canonical, 0)
        unreadChanged = true
      }
      chat.lastUnreadSync = Date.now()
    }

    if (raw.conversationTimestamp !== undefined) {
      const ts = toTs(raw.conversationTimestamp)
      if (ts > (chat.lastTs || 0)) chat.lastTs = ts
    }
    applyChatNotificationPreferences(chat, raw)
    if (raw.muteEndTime !== undefined) scheduleMuteExpiry(chat)
    // A message and its app-state preference update can be delivered in the
    // same buffered batch. If the message queued a toast first, honor the
    // newly synced mute/archive state before the coalesce timer fires.
    if (chat.archived || isChatMuted(chat)) {
      notifier.cancel(chat.jid)
      notifier.cancel(canonical)
      if (canonical !== jid) notifier.cancel(jid)
    }
    if (raw.pinned !== undefined) chat.pinned = pinRank(raw.pinned)
  }
  store.applyNamesToChats()
  store.markDirty()
  return unreadChanged
}

function asLidJid(value) {
  if (!value) return ''
  const raw = String(value)
  if (raw.includes('@')) return normalizeJid(raw)
  return `${raw}@lid`
}

const pendingLidResolves = new Set()

function scheduleLidResolve(jid) {
  const lid = asLidJid(jid)
  if (!lid.endsWith('@lid')) return
  if (store.canonicalJid(lid).endsWith('@s.whatsapp.net')) return
  if (pendingLidResolves.has(lid)) return
  pendingLidResolves.add(lid)
  resolveOneLid(lid)
    .catch((err) => logger.debug({ err, jid: lid }, 'lid resolve failed'))
    .finally(() => pendingLidResolves.delete(lid))
}

async function resolveOneLid(lid) {
  if (!sock || connection !== 'open') return
  const query = new USyncQuery().withContactProtocol().withLIDProtocol()
  query.withUser(new USyncUser().withLid(lid).withId(lid))
  const result = await sock.executeUSyncQuery(query)
  let merged = false
  for (const row of result?.list || []) {
    const resolvedLid = asLidJid(row.lid || (String(row.id || '').endsWith('@lid') ? row.id : ''))
    const pn = String(row.id || '').endsWith('@s.whatsapp.net') ? row.id : ''
    if (resolvedLid && pn) {
      store.alias(resolvedLid, pn)
      merged = true
    }
  }
  if (merged) {
    store.applyNamesToChats()
    pushChats()
  }
}

async function resolveContactLids() {
  if (!sock || connection !== 'open' || resolvingNames) return
  resolvingNames = true
  try {
    const phones = [...store.names.keys()].filter((jid) => jid.endsWith('@s.whatsapp.net'))
    for (let i = 0; i < phones.length; i += 25) {
      if (!sock || connection !== 'open') return
      try {
        const rows = await sock.onWhatsApp(...phones.slice(i, i + 25))
        for (const row of rows || []) {
          if (row?.jid && row?.lid) store.alias(row.jid, asLidJid(row.lid))
        }
      } catch (err) {
        logger.debug({ err }, 'contact lid lookup failed')
        break
      }
    }

    const unknownLids = store.sortedChats()
      .filter((chat) => chat.jid.endsWith('@lid') && !store.lookupName(chat.jid))
      .slice(0, 50)
    if (unknownLids.length) {
      try {
        const query = new USyncQuery().withContactProtocol().withLIDProtocol()
        for (const chat of unknownLids) {
          query.withUser(new USyncUser().withLid(chat.jid).withId(chat.jid))
        }
        const result = await sock.executeUSyncQuery(query)
        for (const row of result?.list || []) {
          const lid = asLidJid(row.lid || (String(row.id || '').endsWith('@lid') ? row.id : ''))
          const pn = String(row.id || '').endsWith('@s.whatsapp.net') ? row.id : ''
          if (lid && pn) store.alias(lid, pn)
        }
      } catch (err) {
        logger.debug({ err }, 'lid usync failed')
      }
    }

    if (store.applyNamesToChats()) {
      logger.info({ names: store.names.size, aliases: store.aliases.size }, 'resolved contact names')
      pushChats()
    }
  } finally {
    resolvingNames = false
  }
}

function applyContacts(contacts) {
  for (const contact of contacts || []) {
    if (!contact?.id && !contact?.lid && !contact?.jid) continue
    const ids = [contact.id, contact.lid, contact.jid].filter(Boolean).map((id) => normalizeJid(id) || id)
    for (let i = 1; i < ids.length; i++) store.alias(ids[0], ids[i])
    const addressBookName = contact.name || contact.verifiedName
    const pushName = contact.notify
    if (addressBookName) {
      for (const id of ids) store.rememberContactName(id, addressBookName)
    } else if (pushName) {
      for (const id of ids) store.rememberPushName(id, pushName)
    }
  }
  store.applyNamesToChats()
}

// Open a pairing window. Every QR the daemon shows is counted against it, so an
// unlinked account cannot keep the pairing endpoint busy indefinitely.
function startPairing(reason) {
  pairingWanted = true
  pairingStopped = false
  pairingStartedAt = Date.now()
  qrCount = 0
  logger.info({ reason }, 'pairing: window open')
}

// Stop refreshing and drop the QR rather than leave an expired code on screen
// pretending to be scannable. Login in the panel or `omarchy-whatsapp login`
// both reopen the window.
function stopPairing() {
  const shown = qrCount
  pairingWanted = false
  pairingStopped = true
  pairingStartedAt = 0
  qrCount = 0
  connectGen += 1
  connecting = false
  cancelReconnect()
  clearQr()
  connection = 'idle'
  needsLogin = true
  logger.info({ qrCount: shown }, 'pairing: no scan within the window, pausing QR refresh')
  pushState()
  destroySocket('pairing paused')
}

async function writeQr(qr) {
  if (pairingStopped) return
  if (pairingStartedAt === 0) startPairing('first qr')

  qrCount += 1
  if (qrCount > MAX_QR_PER_PAIRING || Date.now() - pairingStartedAt > PAIRING_WINDOW_MS) {
    stopPairing()
    return
  }

  const version = qrVersion + 1
  const target = qrPngFileFor(version)
  try {
    await QRCode.toFile(target, qr, { margin: 2, width: 512, color: { dark: '#000000ff', light: '#ffffffff' } })
    // A readable QR is a linkable account, so keep it owner-only even though
    // the state directory is already 0700.
    chmodSync(target, 0o600)
    const terminal = await QRCode.toString(qr, { type: 'terminal', small: true })
    writeFileSync(qrTxtFile, terminal, { mode: 0o600 })
    if (PRINT_QR) process.stdout.write(`\n${terminal}\n`)

    const previous = currentQrPng
    currentQrPng = target
    hasQr = true
    qrVersion = version
    connection = 'qr'
    needsLogin = true
    pushState()
    if (previous && previous !== target) removeFile(previous)
    logger.info('login: scan the QR from the WhatsApp bar panel or run `omarchy-whatsapp login`')
  } catch (err) {
    logger.error({ err }, 'login: could not render QR')
  }
}

function removeFile(path) {
  try {
    unlinkSync(path)
  } catch {
    // Nothing to clear.
  }
}

function clearQr() {
  hasQr = false
  if (currentQrPng) removeFile(currentQrPng)
  currentQrPng = ''
  removeFile(qrTxtFile)
}

function cancelReconnect() {
  if (!reconnectTimer) return
  clearTimeout(reconnectTimer)
  reconnectTimer = null
}

function destroySocket(reason) {
  const old = sock
  sock = null
  if (!old) return
  try {
    old.ev?.removeAllListeners?.()
  } catch {
    // Already gone.
  }
  try {
    old.end(reason ? new Error(reason) : undefined)
  } catch {
    // Already closed.
  }
  try {
    old.ws?.close?.()
  } catch {
    // Already closed.
  }
}

// `delayOverride` covers the disconnects that are part of normal operation
// (QR batch ended, post-pair restart). Those must not consume the backoff
// budget reserved for genuine network trouble.
function scheduleReconnect(delayOverride, options) {
  if (stopping || reconnectTimer || connecting) return
  if (pairingStopped && !isLinked()) return
  const countsAsFailure = !options || options.countsAsFailure !== false
  const delay = delayOverride !== undefined
    ? delayOverride
    : Math.min(RECONNECT_MAX_MS, RECONNECT_BASE_MS * 2 ** Math.min(reconnectAttempts, 5))
  if (countsAsFailure) reconnectAttempts += 1
  logger.info({ delay, reason: options?.reason || 'failure' }, 'connection: reconnecting')
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null
    connect().catch((err) => {
      logger.error({ err }, 'connection: reconnect failed')
      scheduleReconnect()
    })
  }, delay)
  reconnectTimer.unref?.()
}

async function connect() {
  if (connecting || stopping) return
  if (!isLinked() && !pairingWanted) {
    needsLogin = true
    pairingStopped = true
    connection = 'idle'
    pushState()
    return
  }

  connecting = true
  connectGen += 1
  const gen = connectGen
  lastError = ''
  if (!isLinked()) {
    connection = 'connecting'
    pushState()
  }

  try {
    destroySocket('replaced')
    await sleep(400)
    if (stopping || gen !== connectGen) {
      if (gen === connectGen) connecting = false
      return
    }

    const { state: authState, saveCreds } = await useMultiFileAuthState(authDir)
    creds = authState.creds
    if (!isLinked() && !pairingWanted) {
      needsLogin = true
      pairingStopped = true
      connection = 'idle'
      connecting = false
      pushState()
      return
    }

    const { version } = await fetchLatestBaileysVersion().catch(() => ({ version: undefined }))
    if (stopping || gen !== connectGen) {
      if (gen === connectGen) connecting = false
      return
    }

    appStateKeys = makeCacheableSignalKeyStore(authState.keys, waLogger)
    sock = makeWASocket({
      version,
      auth: {
        creds: authState.creds,
        keys: appStateKeys
      },
      logger: waLogger,
      // The phone keeps pushing its own notifications while this device stays
      // "offline", so the user never loses phone alerts by linking Omarchy.
      markOnlineOnConnect: false,
      // WhatsApp displays the first two values as the linked-device name. Do
      // not claim Ubuntu: Omarchy runs on several Linux distributions.
      browser: [hostname(), 'Omarchy', release()],
      syncFullHistory: false,
      generateHighQualityLinkPreview: false,
      fireInitQueries: true,
      connectTimeoutMs: 30000,
      defaultQueryTimeoutMs: 30000,
      // Link previews and media thumbnails are never rendered here.
      shouldSyncHistoryMessage: () => true,
      // Lets Baileys retry / poll-decrypt using messages we already stored.
      getMessage: getStoredMessage
    })
    const thisSocket = sock

    sock.ev.on('creds.update', (update) => {
      if (sock !== thisSocket) return
      saveCreds(update)
      creds = { ...creds, ...update }
    })

    sock.ev.on('connection.update', (update) => {
      if (sock !== thisSocket) return
      const { connection: next, lastDisconnect, qr } = update
      if (qr) writeQr(qr)

      if (next === 'open') {
        connecting = false
        connection = 'open'
        needsLogin = false
        pairingWanted = false
        pairingStopped = false
        pairingStartedAt = 0
        qrCount = 0
        reconnectAttempts = 0
        lastError = ''
        loginNotice = ''
        clearQr()
        const user = thisSocket.user
        store.me = user
          ? { id: jidNormalizedUser(user.id), name: user.name || user.verifiedName || prettyJid(user.id) }
          : store.me
        if (user?.lid && user?.id) store.alias(user.id, user.lid)
        store.markDirty()
        logger.info({ me: store.me?.id }, 'connection: open')
        pushState()
        pushChats()
        setTimeout(() => {
          pullLatestFromWhatsApp()
            .catch((err) => logger.debug({ err }, 'startup resync failed'))
            .finally(() => {
              pushState()
              pushChats()
            })
          resolveContactLids().catch((err) => logger.debug({ err }, 'contact resolve failed'))
        }, 800).unref?.()
        syncListsSoon(4000)
        return
      }

      if (next === 'close') {
        const statusCode = lastDisconnect?.error?.output?.statusCode
        lastError = lastDisconnect?.error?.message || ''
        connecting = false
        if (sock === thisSocket) sock = null

        if (statusCode === DisconnectReason.loggedOut) {
          // 401 means two very different things. If this device was actually
          // paired, the phone unlinked it and the credentials are dead. If it
          // was never paired, the server merely rejected this pairing attempt —
          // wiping there would throw away the chat cache for nothing.
          // QR-linked sessions have creds.me but never get creds.registered, so
          // outside an open pairing window creds.me counts as paired too.
          // Inside the window a creds.me without a finished link is the
          // half-paired case handled below.
          const pairingOpen = pairingWanted && !pairingStopped
          if (creds?.registered || (creds?.me?.id && !pairingOpen)) {
            logger.warn('connection: device unlinked from the phone, clearing credentials')
            wipeAuth()
            creds = null
            needsLogin = true
            pairingWanted = false
            pairingStopped = true
            connection = 'idle'
            clearQr()
            pushState()
            pushChats()
          } else if (pairingWanted && !pairingStopped && creds?.me?.id) {
            // The phone scanned a code but WhatsApp then refused to finish the
            // link. The half-paired credentials can never succeed, and retrying
            // with them keeps the server from issuing a new QR, so start over.
            logger.warn('connection: pairing was rejected after the scan, resetting for a fresh QR')
            rmSync(authDir, { recursive: true, force: true })
            ensureDirs()
            creds = null
            loginNotice = 'Pairing was rejected by WhatsApp. Scan the new QR code to link again.'
            needsLogin = true
            clearQr()
            pushState()
            pushChats()
            scheduleReconnect(PAIRING_RETRY_MS, { reason: 'pairing reset', countsAsFailure: false })
          } else if (pairingWanted && !pairingStopped) {
            logger.warn('connection: pairing attempt rejected, retrying')
            needsLogin = true
            pushState()
            scheduleReconnect(PAIRING_RETRY_MS, { reason: 'pairing rejected', countsAsFailure: false })
          } else {
            needsLogin = true
            connection = 'idle'
            pushState()
          }
          return
        }

        if (pairingStopped && !isLinked()) {
          // Stay 'idle' rather than 'close': nothing is retrying, so reporting a
          // closed connection would read as a fault instead of a paused pairing.
          connection = 'idle'
          pushState()
          return
        }

        // Both of these are routine, not faults.
        if (statusCode === DisconnectReason.restartRequired) {
          logger.info('connection: restart required, reconnecting immediately')
          scheduleReconnect(RESTART_RETRY_MS, { reason: 'restart required', countsAsFailure: false })
          return
        }

        if (needsLogin && pairingWanted && statusCode === DisconnectReason.timedOut) {
          // Baileys uses 408 for both "QR refs ended" and "connection lost";
          // while unlinked and mid-pairing it is always the former.
          logger.info('connection: QR batch ended, requesting a fresh one')
          scheduleReconnect(PAIRING_RETRY_MS, { reason: 'qr batch ended', countsAsFailure: false })
          return
        }

        if (statusCode === DisconnectReason.connectionReplaced) {
          logger.warn('connection: session replaced, waiting before retry')
          scheduleReconnect(8000, { reason: 'session replaced' })
          return
        }

        logger.warn({ statusCode, lastError }, 'connection: closed')
        scheduleReconnect()
      }
    })

    sock.ev.on('messaging-history.set', ({ chats, contacts, messages, isLatest }) => {
      if (sock !== thisSocket) return
      const before = store.totalUnread()
      applyContacts(contacts)
      applyChatMetadata(chats)
      for (const raw of messages || []) {
        const jid = raw?.key?.remoteJid
        if (jid) ingest(jid, raw)
      }
      logger.info({ chats: chats?.length || 0, messages: messages?.length || 0, isLatest }, 'history sync')
      for (const [jid, list] of store.messages) {
        if (!wantedChats.has(jid) && !wantedChats.has(normalizeJid(jid))) continue
        for (const message of list) {
          if (message.media && !existingMediaPath(message)) media.enqueue(jid, message)
        }
      }
      pushChatsSoon()
      if (store.totalUnread() !== before) pushState()
    })

    // Another device changed app state (pin, favourite, list edit, ...).
    // Baileys skips favourites and lists, so re-read them ourselves.
    sock.ws.on('CB:notification,type:server_sync', () => {
      if (sock === thisSocket) syncListsSoon()
    })

    sock.ev.on('chats.upsert', (chats) => {
      if (sock !== thisSocket) return
      const before = store.totalUnread()
      applyChatMetadata(chats)
      pushChatsSoon()
      if (store.totalUnread() !== before) pushState()
    })

    sock.ev.on('chats.update', (updates) => {
      if (sock !== thisSocket) return
      const before = store.totalUnread()
      const unreadChanged = applyChatMetadata(updates)
      pushChatsSoon()
      if (unreadChanged || store.totalUnread() !== before) pushState()
    })

    sock.ev.on('chats.delete', (jids) => {
      if (sock !== thisSocket) return
      for (const jid of jids || []) {
        store.chats.delete(jid)
        store.messages.delete(jid)
      }
      store.markDirty()
      pushChatsSoon()
    })

    sock.ev.on('chats.phoneNumberShare', ({ lid, jid }) => {
      if (sock !== thisSocket) return
      if (lid && jid) {
        store.alias(lid, jid)
        store.applyNamesToChats()
        pushChatsSoon()
      }
    })

    sock.ev.on('contacts.upsert', (contacts) => {
      if (sock !== thisSocket) return
      applyContacts(contacts)
      pushChatsSoon()
    })

    sock.ev.on('contacts.update', (contacts) => {
      if (sock !== thisSocket) return
      applyContacts(contacts)
      pushChatsSoon()
    })

    sock.ev.on('groups.update', (updates) => {
      if (sock !== thisSocket) return
      for (const update of updates || []) {
        if (update?.id && update.subject) store.rememberName(update.id, update.subject)
      }
      pushChatsSoon()
    })

    sock.ev.on('messages.upsert', ({ messages, type }) => {
      if (sock !== thisSocket) return
      const before = store.totalUnread()
      let ingested = false
      let reactionChanged = false
      for (const raw of messages || []) {
        const jid = raw?.key?.remoteJid
        if (!jid) continue
        const reaction = ingestReaction(jid, raw)
        if (reaction) {
          reactionChanged = true
          bus.broadcast({
            t: 'messageReaction',
            jid: reaction.canonicalTarget,
            message: publicMessage(reaction.target)
          })
          continue
        }
        const result = ingest(jid, raw)
        if (!result) continue
        ingested = true
        const { message, canonicalTarget, existed } = result
        const live = type === 'notify' || (!existed && isRecentIncoming(message))
        if (live && !existed && !message.fromMe) {
          const chat = store.chat(canonicalTarget)
          const currentUnread = chat.unread || 0
          const now = Date.now()
          if (currentUnread === 0) store.setUnread(canonicalTarget, 1)
          else if (!(currentUnread === 1 && chat.lastUnreadSync && (now - chat.lastUnreadSync < 5000))) {
            store.bumpUnread(canonicalTarget)
          }
          chat.lastUnreadSync = now
          if (message.ts >= startedAt) {
            const title = chat.isGroup ? (chat.name || 'Group') : (message.senderName || chat.name)
            const body = chat.isGroup ? `${message.senderName}: ${message.text}` : message.text
            notifier.queue({
              jid: canonicalTarget,
              title,
              body,
              shouldNotify: () => shouldNotifyChat(store.chat(canonicalTarget))
            })
          }
        }
        if (!live) continue
        if (message.media && !message[pathField(message.media.kind)]) media.enqueue(canonicalTarget, message)
        bus.broadcast({
          t: 'message',
          jid: canonicalTarget,
          message: publicMessage(message),
          chat: store.publicChat(canonicalTarget),
          unread: store.totalUnread()
        })
      }
      const unreadChanged = store.totalUnread() !== before
      if (ingested) pushChatsSoon()
      if (reactionChanged) pushChatsSoon()
      if (unreadChanged) pushState()
    })

    sock.ev.on('messages.update', (updates) => {
      if (sock !== thisSocket) return
      const before = store.totalUnread()
      let unreadCleared = false
      for (const update of updates || []) {
        const jid = update?.key?.remoteJid || update?.remoteJid
        if (!jid) continue
        const canonical = store.canonicalJid(jid) || normalizeJid(jid) || jid

        const u = update.update || update
        if (u.readTimestamp || u.status === 3 || u.status === 4 || u.type === 'read-self') {
          store.setUnread(canonical, 0)
          unreadCleared = true
        }

        const id = update?.key?.id || update?.id
        if (!id) continue
        const status = asStatus(u.status) || (u.readTimestamp ? MSG_READ : 0)
        applyMessageStatus(canonical, id, status)
      }
      if (unreadCleared || store.totalUnread() !== before) {
        pushChatsSoon()
        pushState()
      }
    })

    sock.ev.on('message-receipt.update', (updates) => {
      if (sock !== thisSocket) return
      const before = store.totalUnread()
      let unreadCleared = false
      for (const update of updates || []) {
        const jid = update?.key?.remoteJid
        if (!jid) continue
        const canonical = store.canonicalJid(jid) || normalizeJid(jid) || jid

        const receipt = update.receipt || {}
        const receiptType = receipt.receiptType || receipt.type
        const isReadReceipt = receipt.readTimestamp || receiptType === 'read' || receiptType === 'read-self'

        if (isReadReceipt) {
          store.setUnread(canonical, 0)
          unreadCleared = true
        }

        const id = update?.key?.id
        if (!id) continue
        applyMessageStatus(canonical, id, statusFromReceipt(receipt))
      }
      if (unreadCleared || store.totalUnread() !== before) {
        pushChatsSoon()
        pushState()
      }
    })
  } catch (err) {
    if (gen !== connectGen) return
    connecting = false
    lastError = String(err?.message || err)
    logger.error({ err }, 'connection: setup failed')
    pushState()
    scheduleReconnect()
  }
}

function wipeAuth() {
  try {
    rmSync(authDir, { recursive: true, force: true })
  } catch (err) {
    logger.warn({ err }, 'auth: wipe failed')
  }
  ensureDirs()
  store.clear()
  groupNames.clear()
  try {
    rmSync(mediaDir, { recursive: true, force: true })
  } catch {
    // Cache may already be gone.
  }
}

// Mark a chat read on this device and across the account, then drop any toast
// still waiting in the coalesce window.
async function markRead(jid) {
  notifier.cancel(jid)
  store.setUnread(jid, 0)
  pushChats()
  pushState()
  if (!sock || connection !== 'open' || connecting) return

  const list = store.messages.get(jid) || []
  const unreadKeys = list.filter((m) => !m.fromMe).slice(-20).map((m) => m.key).filter((k) => k?.id)
  if (unreadKeys.length) {
    try {
      await sock.readMessages(unreadKeys)
    } catch (err) {
      logger.debug({ err, jid }, 'read receipts failed')
    }
  }

  const newest = list[list.length - 1]
  if (newest?.key?.id) {
    try {
      await sock.chatModify(
        { markRead: true, lastMessages: [{ key: newest.key, messageTimestamp: newest.ts }] },
        jid
      )
    } catch (err) {
      logger.debug({ err, jid }, 'chatModify markRead failed')
    }
  }
}

async function refreshMissingMedia(jid, list) {
  if (!sock || connection !== 'open') return
  if (typeof sock.requestPlaceholderResend !== 'function') return
  const missing = list.filter((message) => (
    ['imageMessage', 'stickerMessage', 'audioMessage', 'videoMessage', 'ptvMessage'].includes(message.type)
    && !message.media
    && message.key?.id
  ))
  for (const message of missing.slice(-12)) {
    try {
      await sock.requestPlaceholderResend(message.key)
    } catch (err) {
      logger.debug({ err, id: message.id }, 'media: placeholder resend failed')
    }
  }
}

async function handleCommand(payload, reply) {
  const { t, id } = payload
  switch (t) {
    case 'hello':
      reply(snapshot())
      return

    case 'ping':
      reply({ t: 'pong', id })
      return

    case 'chats':
      reply(chatsFrame(Math.max(payload.limit || 0, CHAT_POOL)))
      return

    case 'refresh': {
      const limit = Math.max(payload.limit || 0, CHAT_POOL)
      const messageLimit = payload.messageLimit || 60
      const jid = payload.jid ? String(payload.jid) : ''
      if (!refreshInFlight && sock && connection === 'open') {
        refreshInFlight = true
        try {
          await pullLatestFromWhatsApp({ full: payload.full === true })
          await syncLists()
        } catch (err) {
          logger.debug({ err }, 'refresh: whatsapp sync failed')
        } finally {
          refreshInFlight = false
        }
      }
      const frame = chatsFrame(limit)
      const { unread } = frame
      pushState()
      bus.broadcast(frame)
      if (jid) {
        const canonical = store.canonicalJid(jid) || jid
        const list = store.messageList(canonical, messageLimit)
        wantedChats.add(canonical)
        wantedChats.add(normalizeJid(jid))
        reply({
          t: 'messages',
          jid,
          chat: store.publicChat(canonical),
          messages: list.map(publicMessage),
          unread
        })
        for (const message of list) {
          if (message.media && !existingMediaPath(message)) media.enqueue(canonical, message)
        }
      } else {
        reply(frame)
      }
      return
    }

    case 'listMember': {
      try {
        await setListMember(String(payload.jid || ''), String(payload.listId || ''), payload.member === true)
        reply(chatsFrame())
      } catch (err) {
        logger.warn({ err: err?.message }, 'list change failed')
        reply({ t: 'error', for: 'listMember', message: err?.message || 'List change failed' })
      }
      return
    }

    case 'pinMove': {
      const jid = payload.jid ? String(payload.jid) : ''
      const delta = Number(payload.delta) || 0
      if (jid && delta && store.movePin(jid, delta)) pushChats()
      reply(chatsFrame())
      return
    }

    case 'messages':
      if (!payload.jid) throw new Error('messages: jid required')
      {
        const canonical = store.canonicalJid(payload.jid) || payload.jid
        const list = store.messageList(canonical, payload.limit || 60)
        wantedChats.add(canonical)
        wantedChats.add(normalizeJid(payload.jid))
        reply({
          t: 'messages',
          jid: payload.jid,
          chat: store.publicChat(canonical),
          messages: list.map(publicMessage)
        })
        for (const message of list) {
          if (message.media && !existingMediaPath(message)) media.enqueue(canonical, message)
        }
        refreshMissingMedia(canonical, list).catch((err) => {
          logger.debug({ err, jid: canonical }, 'media: history refresh failed')
        })
      }
      return

    case 'send': {
      const rawJid = payload.jid
      const text = String(payload.text || '')
      if (!rawJid) throw new Error('send: jid required')
      if (!text.trim()) throw new Error('send: empty message')
      if (!sock || connection !== 'open') throw new Error('send: not connected to WhatsApp')

      const canonical = store.canonicalJid(rawJid) || rawJid
      const routingJid = store.routingJid(rawJid) || rawJid
      const options = {}
      if (payload.quoted) {
        const list = store.messages.get(canonical) || []
        const quoted = list.find((m) => m.id === payload.quoted)
        if (quoted?.key) options.quoted = { key: quoted.key, message: { conversation: quoted.text } }
      }

      const sent = await sock.sendMessage(routingJid, { text }, options)
      if (sent) {
        // generateWAMessage stamps PENDING. relayMessage has already succeeded
        // here, so the server has the stanza — show a single tick immediately.
        if (asStatus(sent.status) < MSG_SERVER_ACK) sent.status = MSG_SERVER_ACK
        const res = ingest(routingJid, sent)
        if (res) {
          const { message, canonicalTarget } = res
          if ((message.status || 0) < MSG_SERVER_ACK) {
            message.status = MSG_SERVER_ACK
            store.upsertMessage(canonicalTarget, message)
          }
          store.rememberRetryMessage(canonicalTarget, message.id, sent.message)
          bus.broadcast({ t: 'message', jid: rawJid, message: publicMessage(message), chat: store.publicChat(canonicalTarget), unread: store.totalUnread() })
          applyMessageStatus(canonicalTarget, message.id, MSG_SERVER_ACK)
          pushChats()
        }
      }
      reply({ t: 'ack', id, ok: true, jid: rawJid })
      return
    }

    case 'sendVoiceNote': {
      const rawJid = payload.jid
      const path = String(payload.path || '')
      if (!rawJid) throw new Error('sendVoiceNote: jid required')
      if (!path.startsWith('/')) throw new Error('sendVoiceNote: an absolute file path is required')
      if (!sock || connection !== 'open') throw new Error('sendVoiceNote: not connected to WhatsApp')
      let size = 0
      try { size = statSync(path).size } catch { throw new Error('sendVoiceNote: recording is unavailable') }
      if (!size) throw new Error('sendVoiceNote: recording is empty')
      if (size > MAX_AUDIO_BYTES) throw new Error('sendVoiceNote: recordings must be 16 MB or smaller')
      const canonical = store.canonicalJid(rawJid) || rawJid
      const routingJid = store.routingJid(rawJid) || rawJid
      const sent = await sock.sendMessage(routingJid, {
        audio: { url: path },
        mimetype: 'audio/ogg; codecs=opus',
        ptt: true
      })
      if (sent) {
        if (asStatus(sent.status) < MSG_SERVER_ACK) sent.status = MSG_SERVER_ACK
        const res = ingest(rawJid, sent)
        if (res) {
          const { message, canonicalTarget } = res
          if ((message.status || 0) < MSG_SERVER_ACK) {
            message.status = MSG_SERVER_ACK
            store.markDirty()
          }
          store.rememberRetryMessage(canonicalTarget, message.id, sent.message)
          bus.broadcast({ t: 'message', jid: canonicalTarget, message: publicMessage(message), chat: store.publicChat(canonicalTarget) })
        }
      }
      reply({ t: 'sent', jid: canonical })
      return
    }

    case 'sendFile': {
      const rawJid = payload.jid
      const path = String(payload.path || '')
      if (!rawJid) throw new Error('sendFile: jid required')
      if (!path.startsWith('/')) throw new Error('sendFile: an absolute file path is required')
      if (!sock || connection !== 'open') throw new Error('sendFile: not connected to WhatsApp')
      let file
      try { file = statSync(path) } catch { throw new Error('sendFile: file is unavailable') }
      if (!file.isFile()) throw new Error('sendFile: selected path is not a file')
      if (!file.size) throw new Error('sendFile: file is empty')
      if (file.size > MAX_DOCUMENT_BYTES) throw new Error('sendFile: files must be 2 GB or smaller')

      const extension = path.split('.').pop().toLowerCase()
      const mimetypes = {
        '7z': 'application/x-7z-compressed', aac: 'audio/aac', bz2: 'application/x-bzip2',
        c: 'text/x-c', conf: 'text/plain', cpp: 'text/x-c++', csv: 'text/csv', doc: 'application/msword',
        docx: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        flac: 'audio/flac', gif: 'image/gif', gz: 'application/gzip', h: 'text/x-c', html: 'text/html',
        jpeg: 'image/jpeg', jpg: 'image/jpeg', json: 'application/json', log: 'text/plain', m4a: 'audio/mp4',
        md: 'text/markdown', mp3: 'audio/mpeg', mp4: 'video/mp4', odg: 'application/vnd.oasis.opendocument.graphics',
        odp: 'application/vnd.oasis.opendocument.presentation', ods: 'application/vnd.oasis.opendocument.spreadsheet',
        odt: 'application/vnd.oasis.opendocument.text', oga: 'audio/ogg', ogg: 'audio/ogg', opus: 'audio/ogg; codecs=opus',
        pdf: 'application/pdf', png: 'image/png', ppt: 'application/vnd.ms-powerpoint',
        pptx: 'application/vnd.openxmlformats-officedocument.presentationml.presentation', rtf: 'application/rtf',
        svg: 'image/svg+xml', tar: 'application/x-tar', tif: 'image/tiff', tiff: 'image/tiff', txt: 'text/plain',
        wav: 'audio/wav', webp: 'image/webp', xls: 'application/vnd.ms-excel',
        xlsx: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet', xml: 'application/xml',
        zip: 'application/zip'
      }
      const canonical = store.canonicalJid(rawJid) || rawJid
      const routingJid = store.routingJid(rawJid) || rawJid
      const asVideo = VIDEO_EXTENSIONS.has(extension) && file.size <= MAX_VIDEO_BYTES
      const sent = await sock.sendMessage(routingJid, asVideo
        ? { video: { url: path }, mimetype: 'video/mp4' }
        : {
            document: { url: path },
            fileName: path.split('/').pop(),
            mimetype: Object.hasOwn(mimetypes, extension) ? mimetypes[extension] : 'application/octet-stream'
          })
      if (sent) {
        if (asStatus(sent.status) < MSG_SERVER_ACK) sent.status = MSG_SERVER_ACK
        const res = ingest(rawJid, sent)
        if (res) {
          const { message, canonicalTarget } = res
          if ((message.status || 0) < MSG_SERVER_ACK) {
            message.status = MSG_SERVER_ACK
            store.markDirty()
          }
          store.rememberRetryMessage(canonicalTarget, message.id, sent.message)
          bus.broadcast({ t: 'message', jid: canonicalTarget, message: publicMessage(message), chat: store.publicChat(canonicalTarget) })
        }
      }
      reply({ t: 'sent', jid: canonical })
      return
    }

    case 'downloadMedia': {
      const rawJid = payload.jid
      const messageId = String(payload.id || '')
      if (!rawJid || !messageId) throw new Error('downloadMedia: chat and message are required')
      const canonical = store.canonicalJid(rawJid) || rawJid
      const target = store.findMessage(canonical, messageId)
      if (!target?.media) throw new Error('downloadMedia: media is no longer available locally')
      if (!existingMediaPath(target) && (!sock || connection !== 'open')) {
        throw new Error('downloadMedia: not connected to WhatsApp')
      }
      media.enqueue(canonical, target, { fetch: true })
      reply({ t: 'ack', id, ok: true, jid: rawJid })
      return
    }

    case 'react': {
      const rawJid = payload.jid
      const messageId = String(payload.id || '')
      const emoji = String(payload.emoji || '')
      if (!rawJid || !messageId || !emoji) throw new Error('react: chat, message, and emoji are required')
      if (!sock || connection !== 'open') throw new Error('react: not connected to WhatsApp')
      const canonical = store.canonicalJid(rawJid) || rawJid
      const target = store.findMessage(canonical, messageId)
      if (!target?.key?.id) throw new Error('react: message is no longer available locally')
      const routingJid = store.routingJid(rawJid) || rawJid
      await sock.sendMessage(routingJid, { react: { text: emoji, key: target.key } })
      const updated = store.applyReaction(canonical, messageId, {
        emoji,
        senderJid: store.me?.id || 'self@s.whatsapp.net',
        senderName: store.me?.name || 'You',
        fromMe: true
      })
      if (updated) bus.broadcast({ t: 'messageReaction', jid: canonical, message: publicMessage(updated) })
      reply({ t: 'ack', id, ok: true, jid: rawJid })
      return
    }

    case 'read':
      if (!payload.jid) throw new Error('read: jid required')
      await markRead(payload.jid)
      reply({ t: 'ack', id, ok: true, jid: payload.jid })
      return

    case 'typing': {
      if (!payload.jid || !sock || connection !== 'open') {
        reply({ t: 'ack', id, ok: false })
        return
      }
      const presence = payload.state === 'paused' ? 'paused' : 'composing'
      try {
        await sock.sendPresenceUpdate(presence, store.routingJid(payload.jid) || payload.jid)
      } catch (err) {
        logger.debug({ err }, 'presence update failed')
      }
      reply({ t: 'ack', id, ok: true })
      return
    }

    // Notification clicks land here: the daemon is already the fan-out point to
    // every bar panel, so it tells them which chat to open.
    case 'focus':
      if (!payload.jid) throw new Error('focus: jid required')
      bus.broadcast({ t: 'focus', jid: payload.jid })
      reply({ t: 'ack', id, ok: true, jid: payload.jid })
      return

    case 'pair': {
      const phone = String(payload.phone || '').replace(/[^\d]/g, '')
      if (!phone) throw new Error('pair: phone number required')
      if (!sock) throw new Error('pair: socket not ready')
      const code = await sock.requestPairingCode(phone)
      reply({ t: 'pairCode', id, code })
      return
    }

    case 'login':
      if (isLinked() && connection === 'open') {
        reply({ t: 'ack', id, ok: true, already: true })
        return
      }
      reconnectAttempts = 0
      cancelReconnect()
      startPairing('user login')
      connecting = false
      await connect()
      reply({ t: 'ack', id, ok: true })
      return

    case 'reconnect':
      reconnectAttempts = 0
      cancelReconnect()
      if (!isLinked()) startPairing('manual reconnect')
      connecting = false
      await connect()
      reply({ t: 'ack', id, ok: true })
      return

    case 'logout':
      try {
        await sock?.logout()
      } catch (err) {
        logger.debug({ err }, 'logout call failed, clearing local state anyway')
      }
      cancelReconnect()
      destroySocket('logout')
      wipeAuth()
      creds = null
      needsLogin = true
      pairingWanted = false
      pairingStopped = true
      connection = 'idle'
      connecting = false
      clearQr()
      pushState()
      pushChats()
      reply({ t: 'ack', id, ok: true })
      return

    default:
      reply({ t: 'error', for: String(t || ''), id, message: `unknown command: ${t}` })
  }
}

let closePluginStateWatch = () => {}

function shutdown(signal) {
  if (stopping) return
  stopping = true
  logger.info({ signal }, 'shutting down')
  cancelReconnect()
  closePluginStateWatch()
  for (const jid of [...muteExpiryTimers.keys()]) clearMuteExpiry(jid)
  notifier.cancelAll()
  store.persist()
  bus.close()
  destroySocket('shutdown')
  setTimeout(() => process.exit(0), 200).unref?.()
}

function stopWhenPluginIsDisabled() {
  if (stopping) return
  logger.info('plugin disabled; stopping the WhatsApp service')
  const stopper = spawn(
    'systemctl',
    ['--user', 'disable', '--now', 'omarchy-whatsapp.service'],
    { detached: true, stdio: 'ignore' }
  )
  stopper.unref()
  shutdown('plugin-disabled')
}

function startPluginStateWatch() {
  closePluginStateWatch = observePluginState(stopWhenPluginIsDisabled)
}

// A killed daemon leaves versioned QR images behind. They are useless to the
// next run and each one can link the account, so clear them at startup.
function purgeStaleQrFiles() {
  try {
    for (const name of readdirSync(stateDir)) {
      if (/^qr\.\d+\.png$/.test(name)) removeFile(join(stateDir, name))
    }
  } catch (err) {
    logger.debug({ err }, 'startup: could not purge stale QR files')
  }
}

function claimPid() {
  let displaced = false
  try {
    const old = Number(readFileSync(pidFile, 'utf8'))
    if (old && old !== process.pid) {
      // After a reboot the old pid may have been reused by an unrelated process.
      if (isDaemonProcess(old, fileURLToPath(import.meta.url))) {
        logger.warn({ pid: old }, 'startup: stopping leftover daemon that would fight this session')
        try {
          process.kill(old, 'SIGTERM')
          displaced = true
        } catch {
          // Already gone.
        }
      } else {
        logger.debug({ pid: old }, 'startup: ignoring stale pid file, that pid is not a WhatsApp daemon')
      }
    }
  } catch {
    // No pid file yet.
  }
  writeFileSync(pidFile, String(process.pid), { mode: 0o600 })
  return displaced
}

async function main() {
  ensureDirs()
  startPluginStateWatch()
  if (stopping) return
  if (claimPid()) await sleep(1500)
  purgeStaleQrFiles()
  store.load()
  for (const chat of store.chats.values()) scheduleMuteExpiry(chat)

  media.getSocket = () => sock
  media.onReady = (jid, message) => {
    store.markDirty()
    const kind = message.media?.kind || 'image'
    const path = message[pathField(kind)] || ''
    bus.broadcast({ t: 'messageMedia', jid, id: message.id, path, kind })
  }
  media.onFailed = (jid, message, reason) => {
    bus.broadcast({ t: 'mediaFailed', jid, id: message.id, kind: message.media?.kind || 'image', reason })
  }

  bus.snapshot = snapshot
  bus.onCommand = handleCommand
  try {
    await bus.listen()
  } catch (err) {
    if (err.code === 'EALREADYRUNNING') {
      logger.error(err.message)
      process.exit(3)
    }
    throw err
  }

  try {
    const { state: authState } = await useMultiFileAuthState(authDir)
    creds = authState.creds
  } catch (err) {
    logger.warn({ err }, 'startup: could not read auth state')
  }

  needsLogin = !isLinked()
  pairingWanted = false
  pairingStopped = needsLogin
  connection = needsLogin ? 'idle' : 'connecting'
  pushState()

  // The window is otherwise only tested when the next QR arrives, and WhatsApp's
  // first ref lives for a minute, so the pause would land late.
  const pairingWatchdog = setInterval(() => {
    if (stopping || pairingStopped || !pairingWanted) return
    if (!needsLogin || connection === 'open') return
    if (pairingStartedAt === 0) return
    if (Date.now() - pairingStartedAt > PAIRING_WINDOW_MS) stopPairing()
  }, 5000)
  pairingWatchdog.unref?.()

  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.on(signal, () => shutdown(signal))
  process.on('uncaughtException', (err) => logger.error({ err }, 'uncaught exception'))
  process.on('unhandledRejection', (err) => logger.error({ err }, 'unhandled rejection'))

  if (!needsLogin) await connect()
}

main().catch((err) => {
  logger.error({ err }, 'daemon failed to start')
  process.exit(1)
})
