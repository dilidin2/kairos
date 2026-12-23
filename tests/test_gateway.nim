import std/[unittest, asyncdispatch, asyncnet, net, json, os, strutils, options]

import ../src/kairosbot/twitch/gateway
import ../src/kairosbot/twitch/chat
import ../src/kairosbot/twitch/auth
import ../src/kairosbot/config/config

# Keep the owned-subscription id file out of the real state dir.
chat.OwnSubIdPath = getTempDir() / "kairos_test_gateway_own_sub.json"

# --- Stub gateway ---------------------------------------------------------------

var stubResponder: proc (path: string): string {.closure.} =
  proc (path: string): string = "{}"

proc respond(client: AsyncSocket, body: string) {.async.} =
  let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" &
      "Content-Length: " & $body.len & "\r\nConnection: close\r\n\r\n" & body
  await client.send(reply)
  client.close()

proc stubHandle(client: AsyncSocket) {.async.} =
  try:
    var data = ""
    var path = ""
    while data.find("\r\n\r\n") < 0:
      let chunk = await client.recv(4096)
      if chunk.len == 0:
        break
      data &= chunk
    let head = data.find("\r\n")
    let line = if head < 0: data else: data[0 ..< head]
    let parts = line.split(' ')
    if parts.len > 1:
      path = parts[1]
    await respond(client, stubResponder(path))
  except CatchableError:
    client.close()

proc stubAcceptLoop(server: AsyncSocket) {.async.} =
  while true:
    let client = await server.accept()
    asyncCheck stubHandle(client)

proc stub(responder: proc (path: string): string {.closure.}): Future[int] {.async.} =
  ## Serves canned bodies on an ephemeral port and returns that port.
  stubResponder = responder
  let server = newAsyncSocket(buffered = false)
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(port = Port(0), address = "127.0.0.1")
  server.listen()
  result = int(server.getLocalAddr()[1])
  asyncCheck stubAcceptLoop(server)

proc feedStub(events: seq[JsonNode]): Future[int] {.async.} =
  ## `/v1/info` says yes, `/v1/chat` serves `events` once and then nothing.
  var pending = events
  result = await stub(proc (path: string): string =
    if path.contains("/v1/info"):
      return """{"chatGateway":true,"connected":true}"""
    let batch = pending
    pending = @[]
    var entries = newSeq[JsonNode]()
    for i, event in batch:
      entries.add(%*{"seq": i + 1, "event": event})
    return $(%*{"events": entries, "cursor": batch.len, "dropped": false})
  )

# --- probe ----------------------------------------------------------------------

proc testProbe() {.async.} =
  let port = await stub(proc (path: string): string = """{"chatGateway":true}""")
  check await gateway.probe("http://127.0.0.1:" & $port)

  let liar = await stub(proc (path: string): string = """{"chatGateway":false}""")
  check not await gateway.probe("http://127.0.0.1:" & $liar)

  let stranger = await stub(proc (path: string): string = """{"hello":"world"}""")
  check not await gateway.probe("http://127.0.0.1:" & $stranger)

  # Nothing listening: a dead gateway must not look alive.
  check not await gateway.probe("http://127.0.0.1:1")

# --- poll -----------------------------------------------------------------------

proc testPoll() {.async.} =
  let port = await feedStub(@[
    %*{"chatter_user_login": "alice", "message": {"text": "ciao"}},
    %*{"chatter_user_login": "bob", "message": {"text": "hey"}},
  ])
  let base = "http://127.0.0.1:" & $port

  let maybe = await gateway.poll(0, base)
  require maybe.isSome
  let batch = maybe.get()
  check batch.events.len == 2
  check batch.events[0]["chatter_user_login"].getStr == "alice"
  check batch.cursor == 2
  check not batch.dropped

  # Drained: the stub serves nothing more.
  let drained = await gateway.poll(2, base)
  require drained.isSome
  let empty = drained.get()
  check empty.events.len == 0
  check empty.cursor == 2

proc testPollDeadGateway() {.async.} =
  check (await gateway.poll(0, "http://127.0.0.1:1")).isNone

proc testCursorNeverRewinds() {.async.} =
  let port = await stub(proc (path: string): string =
    """{"events":[],"cursor":0,"dropped":true}"""
  )
  let stale = await gateway.poll(42, "http://127.0.0.1:" & $port)
  require stale.isSome
  let batch = stale.get()
  check batch.cursor == 42
  check batch.dropped

# --- listen task ----------------------------------------------------------------

proc testGatewayListenDelivers() {.async.} =
  ## A gateway message must reach the same handler the socket path uses. The
  ## events carry every field a real `channel.chat.message` carries; the bot's
  ## own messages are filtered further down, in the command router, exactly as
  ## on the direct path.
  let port = await feedStub(@[
    %*{
      "broadcaster_user_id": "host",
      "broadcaster_user_login": "host",
      "chatter_user_id": "bot",
      "chatter_user_login": "bot",
      "chatter_user_name": "Bot",
      "badges": newJObject(),
      "message_id": "m1",
      "message": %*{"text": "!hello me"},
    },
    %*{
      "broadcaster_user_id": "host",
      "broadcaster_user_login": "host",
      "chatter_user_id": "9",
      "chatter_user_login": "alice",
      "chatter_user_name": "Alice",
      "badges": newJObject(),
      "message_id": "m2",
      "message": %*{"text": "!hello"},
    },
  ])
  GatewayUrl = "http://127.0.0.1:" & $port

  var chat = newTwitchChat(
    broadcasterId = "host",
    botId = "bot",
    token = TokenSet(accessToken: "t", refreshToken: "r"),
    config = BotConfig(),
  )
  var seen: seq[string] = @[]
  chat.onMessage = proc (msg: ChatMessage) {.async.} =
    seen.add(msg.username & ":" & msg.content)
    chat.shuttingDown = true

  await gatewayListenTask(chat)
  check seen == @["bot:!hello me", "alice:!hello"]

when isMainModule:
  waitFor testProbe()
  waitFor testPoll()
  waitFor testPollDeadGateway()
  waitFor testCursorNeverRewinds()
  waitFor testGatewayListenDelivers()
  echo "OK"