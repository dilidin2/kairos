## The fleet chat gateway client (ADR-002).
##
## Argus holds the single `channel.chat.message` subscription the whole fleet
## shares and serves the messages over localhost. Twitch allows three
## subscriptions per type and condition and the fleet shares one client id and
## one bot identity, so four direct consumers cannot all hold it: the fourth
## is answered with HTTP 429 forever.
##
## This module is the client side. It is optional: when the gateway does not
## answer, kairos keeps its own EventSub connection and works standalone.

import std/[asyncdispatch, httpclient, json, options, uri, logging]

const
  DefaultGatewayUrl* = "http://127.0.0.1:8320"

type
  GatewayBatch* = object
    ## Raw EventSub `payload.event` objects, oldest first.
    events*: seq[JsonNode]
    ## The cursor to ask from next.
    cursor*: BiggestInt
    ## The cursor we sent fell off the front of the feed: messages were
    ## missed and cannot be recovered.
    dropped*: bool

var
  ## `var` (not `const`) so tests can point it at a local stub
  GatewayUrl* = DefaultGatewayUrl

## True when a gateway answers /v1/info and says it is the chat gateway.
proc probe*(url: string = GatewayUrl): Future[bool] {.async.} =
  let client = newAsyncHttpClient()
  defer: client.close()
  try:
    let body = parseJson(await client.getContent(url & "/v1/info"))
    result = body.hasKey("chatGateway") and body["chatGateway"].getBool()
  except CatchableError:
    # A gateway that does not answer is simply not there.
    discard

## Everything after `cursor`. `none` means the gateway did not answer.
proc poll*(cursor: BiggestInt, url: string = GatewayUrl): Future[Option[GatewayBatch]] {.async.} =
  let client = newAsyncHttpClient()
  defer: client.close()
  try:
    let query = encodeQuery([("cursor", $cursor)])
    let body = parseJson(await client.getContent(url & "/v1/chat?" & query))
    var events: seq[JsonNode] = @[]
    if body.hasKey("events"):
      for entry in body["events"]:
        if entry.hasKey("event"):
          events.add(entry["event"])
    var next = cursor
    if body.hasKey("cursor"):
      # A stale reply must never rewind the feed.
      next = max(cursor, body["cursor"].getBiggestInt())
    some(GatewayBatch(
      events: events,
      cursor: next,
      dropped: body.hasKey("dropped") and body["dropped"].getBool(),
    ))
  except CatchableError as exc:
    debug "Chat gateway poll failed: " & exc.msg
    none(GatewayBatch)