import std/[asyncdispatch, json, os, strutils, times, logging, options]
import ws

import ../config/config
import ../paths
import ../twitch/auth
import ../twitch/gateway
import ../twitch/helix

type
  ChatMessage* = object
    username*: string
    content*: string
    args*: string
    channel*: string
    badges*: seq[string]
    isBot*: bool
    messageId*: string
    ## Message ID (event.message_id): needed for !vanish (Helix DELETE)

  MessageHandler* = proc (msg: ChatMessage) {.async.}

  EventSubMessageType* = enum
    emtUnknown
    emtSessionWelcome
    emtSessionKeepalive
    emtSessionReconnect
    emtNotification
    emtRevocation

  TwitchChat* = ref object
    broadcasterId*: string
    botId*: string
    token*: TokenSet
    config*: BotConfig
    kind*: TokenKind
    onMessage*: proc (msg: ChatMessage) {.async.}
    shuttingDown*: bool
    sessionId*: string
    # internal state
    ws*: WebSocket
    lastMessageAt*: float
    keepaliveTimeoutSec*: float
    reconnectBackoffMs*: int
    ## Consecutive subscribe failures: drives the reconnect backoff, so a
    ## permanent HTTP 429 does not turn into a fixed-rate retry storm.
    subscribeFailures*: int
    listenActive*: bool
    watchdogActive*: bool

var
  ## `var` (not `const`) so tests can point it at a local mock
  WsUrl* = "wss://eventsub.wss.twitch.tv/ws"
  ## `var` for the same reason: tests point it at a temporary file.
  OwnSubIdPath* = paths.stateDir() / "eventsub_own.json"

const
  DefaultKeepaliveTimeoutSec* = 10.0
  DefaultReconnectBackoffMs* = 3000
  ## Ceiling of the subscribe-failure backoff (5 minutes).
  MaxReconnectBackoffMs* = 300_000
  ## Gateway feed: poll interval, consecutive misses that end a session, and
  ## how many sessions to try before settling on the direct connection.
  GatewayPollIntervalMs* = 1000
  GatewayPollMisses* = 6
  GatewaySessions* = 2

# --- Construction ---------------------------------------------------------------

proc newTwitchChat*(
    broadcasterId: string,
    botId: string,
    token: TokenSet,
    config: BotConfig,
    kind: TokenKind = tkBroadcaster
): TwitchChat =
  ## Creates a new TwitchChat instance
  result = TwitchChat(
    broadcasterId: broadcasterId,
    botId: botId,
    token: token,
    config: config,
    kind: kind,
    shuttingDown: false,
    sessionId: "",
    lastMessageAt: epochTime(),
    keepaliveTimeoutSec: DefaultKeepaliveTimeoutSec,
    reconnectBackoffMs: DefaultReconnectBackoffMs
  )

# --- Parsing --------------------------------------------------------------------

proc parseWsPacket*(payload: string): JsonNode =
  ## EventSub WSS packets have two lines: "evt_type: <type>" and then
  ## the JSON payload. Returns only the JSON (tolerant if the packet
  ## is already pure JSON, useful for tests).
  let idx = payload.find("\n")
  if idx >= 0 and payload[0 .. idx].startsWith("evt_type: "):
    result = parseJson(payload.substr(idx + 1))
  else:
    result = parseJson(payload)

proc parseEventType*(data: JsonNode): EventSubMessageType =
  ## Determines the EventSub message type from metadata.message_type
  let mt =
    if data.hasKey("metadata") and data["metadata"].hasKey("message_type"):
      data["metadata"]["message_type"].getStr
    else:
      ""
  case mt
  of "session_welcome": result = emtSessionWelcome
  of "session_keepalive": result = emtSessionKeepalive
  of "session_reconnect": result = emtSessionReconnect
  of "notification": result = emtNotification
  of "revocation": result = emtRevocation
  else: result = emtUnknown

proc parseChatMessage*(chat: TwitchChat, event: JsonNode): ChatMessage =
  ## Extracts a ChatMessage from a notification event (payload.event)
  var badges: seq[string] = @[]
  let badgesNode = event["badges"]
  if badgesNode != nil and badgesNode.kind == JObject:
    for k in badgesNode.keys:
      badges.add(k)
  let messageId =
    if event.hasKey("message_id"):
      event["message_id"].getStr
    else:
      ""
  result = ChatMessage(
    username: event["chatter_user_login"].getStr,
    content: event["message"]["text"].getStr,
    args: "",
    channel: event["broadcaster_user_login"].getStr,
    badges: badges,
    isBot: badges.contains("bot"),
    messageId: messageId,
  )

# --- Handlers per message type ----------------------------------------------

proc withFreshToken*(chat: TwitchChat,
                    call: proc (accessToken: string): Future[void] {.async.}): Future[void] {.async.} =
  ## Runs `call` with the current access token; on TokenExpiredError it
  ## asks the twitch-auth CLI to refresh the shared store, reloads the token,
  ## then retries ONCE with the new one
  try:
    await call(chat.token.accessToken)
  except TokenExpiredError:
    # expired token: refresh through the shared CLI and retry ONCE
    warn "Token expired, refreshing via twitch-auth..."
    let code = runAuthCli("refresh " & tokenKindToString(chat.kind))
    if code == 127:
      raise newException(TokenExpiredError,
        "twitch-auth CLI not found on PATH: kairos cannot refresh the token. " &
        "Install it and put it on PATH, e.g. ~/.local/bin/twitch-auth")
    if code != 0:
      raise newException(TokenExpiredError,
        "twitch-auth refresh failed (exit " & $code & ")")
    let reloaded = loadToken(chat.kind)
    if not reloaded.isSome:
      raise newException(TokenExpiredError,
        "no token in the shared store after refresh")
    chat.token = reloaded.get()
    await call(chat.token.accessToken)

# --- Owned subscription bookkeeping ------------------------------------------

proc readOwnSubId*(): string =
  ## The subscription id this process recorded, "" when the file is missing,
  ## unreadable or corrupt.
  if not fileExists(OwnSubIdPath):
    return ""
  try:
    return parseFile(OwnSubIdPath){"subscriptionId"}.getStr
  except CatchableError:
    return ""

proc writeOwnSubId*(id: string) =
  ## Records the id of the subscription this process owns, so a crash or a
  ## `kill -9` cannot leave one of Twitch's 3 slots per type+condition
  ## occupied with no way to find it again.
  try:
    createDir(OwnSubIdPath.parentDir)
    writeFile(OwnSubIdPath, $(%*{"subscriptionId": id}))
  except CatchableError as exc:
    warn "Could not record the EventSub subscription id: " & exc.msg

proc clearOwnSubId*() =
  ## Forgets the recorded id. Used when the subscription is already gone.
  try:
    if fileExists(OwnSubIdPath):
      removeFile(OwnSubIdPath)
  except CatchableError:
    discard

func reconnectDelayMs*(chat: TwitchChat): int =
  ## Reconnect delay: doubles with consecutive subscribe failures and stops
  ## at `MaxReconnectBackoffMs`. A socket that connects but cannot subscribe
  ## must slow down, or a full subscription cap becomes a retry storm.
  let exponent = min(max(1, chat.subscribeFailures) - 1, 7) # 2^7 is past the cap
  result = min(chat.reconnectBackoffMs * (1 shl exponent), MaxReconnectBackoffMs)

proc freeOwnSubscriptions*(chat: TwitchChat) {.async.} =
  ## Deletes the subscription a previous run of this process left behind
  ## (crash, `kill -9`), so its slot is free again.
  ##
  ## Only our own recorded id is ever deleted. Listing the subscriptions and
  ## deleting the ones that look abandoned cuts the live feed of every other
  ## bot listening to the same channel: that is how one bot used to silence
  ## another.
  let id = readOwnSubId()
  clearOwnSubId()
  if id.len == 0:
    return
  try:
    await withFreshToken(chat, proc (token: string) {.async.} =
      await deleteEventSubSubscription(token, id))
    info "Freed EventSub subscription left by a previous run (" & id & ")"
  except CatchableError as exc:
    warn "Could not free EventSub subscription " & id & ": " & exc.msg
proc handleSessionWelcome*(chat: TwitchChat, data: JsonNode) {.async.} =
  ## session_welcome: saves the session_id and subscribes to channel.chat.message
  ## (from here, not before: the session_id only exists after the welcome)
  chat.sessionId = data["payload"]["session"]["id"].getStr
  info "EventSub session_id: " & chat.sessionId

  var subId = ""
  try:
    await withFreshToken(chat, proc (token: string) {.async.} =
      subId = await subscribeToChatMessages(
        token,
        chat.broadcasterId, chat.botId, chat.sessionId))
    if subId.len == 0:
      raise newException(CatchableError,
        "subscribe response carried no subscription id")
    chat.subscribeFailures = 0
    info "channel.chat.message subscription succeeded (sub_id=" & subId & ")"
    # A re-subscribe mints a new id: free the superseded one, or every
    # reconnect spends one of the 3 slots until this process locks itself out.
    let superseded = readOwnSubId()
    writeOwnSubId(subId)
    if superseded.len > 0 and superseded != subId:
      try:
        await withFreshToken(chat, proc (token: string) {.async.} =
          await deleteEventSubSubscription(token, superseded))
        info "Freed superseded EventSub subscription (" & superseded & ")"
      except CatchableError as exc:
        warn "Could not free superseded EventSub subscription " &
            superseded & ": " & exc.msg
  except CatchableError as e:
    # A failure is usually HTTP 429 "maximum subscriptions with type and
    # condition exceeded": the 3 slots are held by other processes, and
    # deleting one of them would cut a healthy peer's feed. Slow down and
    # retry instead (see `reconnectDelayMs`).
    chat.subscribeFailures += 1
    error "Subscribe failed: " & e.msg
    if chat.ws != nil:
      chat.ws.hangup()

proc handleSessionKeepalive*(chat: TwitchChat, data: JsonNode) =
  ## session_keepalive: heartbeat, updates the timestamp
  chat.lastMessageAt = epochTime()

proc handleSessionReconnect*(chat: TwitchChat, data: JsonNode) {.async.} =
  ## session_reconnect: opens the NEW connection towards reconnect_url and keeps
  ## the old one until the new one receives its session_welcome,
  ## then closes the old one. Subscriptions migrate on their own.
  let url = data["payload"]["session"]["reconnect_url"].getStr
  info "session_reconnect: migrating to a new session"

  let oldWs = chat.ws
  let newWs = await newWebSocket(url)
  try:
    while true:
      let payload = await newWs.receiveStrPacket()
      if payload.strip().len == 0:
        continue
      let node = parseWsPacket(payload)
      if parseEventType(node) == emtSessionWelcome:
        chat.sessionId = node["payload"]["session"]["id"].getStr
        info "New EventSub session active: " & chat.sessionId
        break
  except CatchableError:
    newWs.hangup()
    raise
  # swap: close the old one, the listen loop will continue on chat.ws
  oldWs.close()
  chat.ws = newWs

proc handleNotification*(chat: TwitchChat, data: JsonNode) =
  ## notification: extracts the message and invokes the onMessage handler
  let msg = parseChatMessage(chat, data["payload"]["event"])
  debug "Chat message from ", msg.username, ": ", msg.content
  if chat.onMessage != nil:
    asyncCheck: chat.onMessage(msg)

proc handleRevocation*(chat: TwitchChat, data: JsonNode) =
  ## revocation: subscription revoked, logs the details
  let sub = data["payload"]["subscription"]
  warn "EventSub subscription revoked: type=" & sub["type"].getStr &
       " status=" & sub["status"].getStr

proc handleMessage*(chat: TwitchChat, data: JsonNode) {.async.} =
  ## Handles a message received from EventSub
  chat.lastMessageAt = epochTime()
  case parseEventType(data):
  of emtSessionWelcome:
    await handleSessionWelcome(chat, data)
  of emtSessionKeepalive:
    handleSessionKeepalive(chat, data)
  of emtSessionReconnect:
    await handleSessionReconnect(chat, data)
  of emtNotification:
    handleNotification(chat, data)
  of emtRevocation:
    handleRevocation(chat, data)
  of emtUnknown:
    warn "Unknown EventSub message_type: " &
         data["metadata"]["message_type"].getStr

# --- Sending messages --------------------------------------------------------------

proc sendMessage*(chat: TwitchChat, text: string) {.async.} =
  ## Sends a message to chat via Helix (delegates to helix.sendChatMessage)
  await withFreshToken(chat, proc (token: string) {.async.} =
    await sendChatMessage(token, chat.broadcasterId, chat.botId, text))
  info "Sent to chat: ", text

# --- Listen loop and watchdog --------------------------------------------------

proc watchdogTask(chat: TwitchChat) {.async.} =
  ## Parallel timer: if NO message (of any kind) arrives
  ## within keepaliveTimeoutSec, the network is probably dead silently:
  ## force a reconnection by closing the socket.
  while not chat.shuttingDown:
    await sleepAsync(1000)
    let ws = chat.ws
    if ws != nil and ws.readyState == Open:
      # 2x THRESHOLD: the server sends the keepalive at t≈K (K = default
      # 10s interval, from keepalive_timeout_seconds in the welcome). With a
      # threshold = K the watchdog would RACE with the keepalive (which can
      # arrive at t=10.1s while the watchdog fires at t=10.0s). With 2K the
      # keepalive "saves" the connection with a wide margin; a dead connection
      # is detected within 2K.
      if epochTime() - chat.lastMessageAt > chat.keepaliveTimeoutSec * 2:
        warn "EventSub keepalive expired, forcing reconnection"
        ws.hangup()

proc listenTask(chat: TwitchChat) {.async.} =
  ## Outer loop: connect → listen until the connection drops →
  ## reconnect. The listenActive flag prevents duplicate tasks on the
  ## same instance in case of close-together reconnections.
  if chat.listenActive:
    return
  chat.listenActive = true
  defer:
    chat.listenActive = false

  # Startup cleanup: a previous run of this process (crash, `kill -9`) can
  # leave its own subscription registered, and that slot counts against
  # Twitch's cap of 3 per type+condition. Only the id we wrote ourselves is
  # deleted: other bots' subscriptions are never touched.
  await freeOwnSubscriptions(chat)

  while not chat.shuttingDown:
    var ws = chat.ws
    if ws == nil or ws.readyState != Open:
      try:
        ws = await newWebSocket(WsUrl)
        chat.ws = ws
        chat.lastMessageAt = epochTime()
        info "Connected to the EventSub WebSocket"
      except CatchableError as e:
        warn "EventSub connection failed: " & e.msg
        await sleepAsync(reconnectDelayMs(chat))
        continue

    # listen while the connection holds (or is not swapped by the reconnect)
    while not chat.shuttingDown and chat.ws == ws:
      try:
        let payload = await ws.receiveStrPacket()
        # the server sends an empty packet on connection: skip it
        if payload.strip().len == 0:
          continue
        await chat.handleMessage(parseWsPacket(payload))
      except WebSocketClosedError, IOError, OSError:
        break
      except CatchableError as e:
        warn "EventSub read error: " & e.msg
        break

    # cleanup of the finished connection (unless swapped by session_reconnect)
    if chat.ws == ws:
      ws.hangup()
      chat.ws = nil
    # otherwise handleSessionReconnect already closed the old one and swapped chat.ws

    if not chat.shuttingDown:
      await sleepAsync(reconnectDelayMs(chat))

proc gatewayListenTask*(chat: TwitchChat) {.async.} =
  ## Pulls the feed from the fleet gateway and hands it to the same handler
  ## the socket path uses (ADR-002).
  ##
  ## Two sessions are tried before kairos falls back to its own EventSub
  ## connection: a gateway that blinks must not silence the bot for good.
  for _ in 1 .. GatewaySessions:
    var cursor = 0.BiggestInt
    var misses = 0
    while not chat.shuttingDown:
      let batch = await gateway.poll(cursor)
      if batch.isNone:
        inc misses
        if misses >= GatewayPollMisses:
          warn "Chat gateway stopped answering"
          break
        await sleepAsync(GatewayPollIntervalMs)
        continue
      misses = 0

      let data = batch.get
      if data.dropped:
        warn "Chat gateway dropped messages, resuming from cursor " & $data.cursor
      for event in data.events:
        # Rebuilt in the shape the socket delivers, so one parser and one
        # filter serve both sources.
        handleNotification(chat, %*{"payload": %*{"event": event}})
      cursor = data.cursor

      # Drain without waiting while the feed is busy; idle feeds are polled
      # once a second.
      if data.events.len == 0:
        await sleepAsync(GatewayPollIntervalMs)

    if chat.shuttingDown:
      return

  info "Falling back to our own EventSub subscription"
  asyncCheck listenTask(chat)

proc connect*(chat: TwitchChat) {.async.} =
  ## Connects to the EventSub WebSocket and starts the listen loop + watchdog
  ##
  ## The fleet chat gateway wins when it answers (ADR-002): it holds the one
  ## `channel.chat.message` subscription every bot shares, so kairos does not
  ## have to hold its own. Without it, the direct connection below is the
  ## standalone path.
  if await gateway.probe():
    info "Chat gateway at " & gateway.GatewayUrl & " is up, using it instead of our own subscription"
    # Gateway mode holds no subscription, so an id left behind by an earlier
    # run of this process only wastes one of Twitch's slots.
    await freeOwnSubscriptions(chat)
    asyncCheck gatewayListenTask(chat)
    return

  chat.ws = await newWebSocket(WsUrl)
  chat.lastMessageAt = epochTime()
  info "Connected to " & WsUrl
  if not chat.watchdogActive:
    chat.watchdogActive = true
    asyncCheck watchdogTask(chat)
  asyncCheck listenTask(chat)

proc disconnect*(chat: TwitchChat) {.async.} =
  ## Disconnects from the EventSub WebSocket and stops the tasks
  chat.shuttingDown = true
  let ws = chat.ws
  if ws != nil:
    ws.close()
    chat.ws = nil
