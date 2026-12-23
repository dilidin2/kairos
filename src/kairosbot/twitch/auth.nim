import std/[json, times, strutils, os, logging, sequtils, options, asyncdispatch]

import ../data/persistence

type
  TokenKind* = enum
    tkBroadcaster
    tkBot

  TokenSet* = ref object
    accessToken*: string
    refreshToken*: string
    expiresAt*: float   # absolute (epoch) timestamp of the expiry, in seconds
    scope*: seq[string]
    userLogin*: string
    userId*: string

  OAuthError* = object of CatchableError
    ## Raised when the shared twitch-auth store/CLI cannot provide a token

const
  ## Safety margin: the token is considered expired 60s early
  TokenExpiryMarginSec* = 60.0

proc defaultStoreDir(): string =
  ## Default location of the shared fleet token store (XDG state dir).
  let base =
    if getEnv("XDG_STATE_HOME").len > 0: getEnv("XDG_STATE_HOME")
    else: getHomeDir() / ".local" / "state"
  base / "argus" / "tokens"

var
  ## Shared fleet token store (owned by the twitch-auth crate). `var` (not
  ## `const`) so tests can redirect it.
  StoreDir* = defaultStoreDir()

const FleetClientIdFallback* = "3mi35lx57w9ln6c9ife3a62jg4gyxn"

proc fleetClientId*(): string =
  ## Fleet-wide Twitch client ID. Same resolution order as the twitch-auth
  ## crate: TWITCH_CLIENT_ID env var first, then the shared argus env file
  ## (~/.local/state/argus/.env), then the hardcoded fallback. Helix rejects
  ## tokens whose issuing client differs from the Client-Id header (401
  ## "Client ID and OAuth token do not match"), so this must match the
  ## client the fleet store tokens were issued by.
  let envVal = getEnv("TWITCH_CLIENT_ID")
  if envVal.len > 0:
    return envVal
  let envFile = StoreDir.parentDir / ".env"
  if fileExists(envFile):
    for line in readFile(envFile).splitLines():
      let t = line.strip()
      if t.startsWith("TWITCH_CLIENT_ID="):
        let v = t["TWITCH_CLIENT_ID=".len .. ^1].strip(chars = {'"', '\''})
        if v.len > 0:
          return v
  return FleetClientIdFallback

# --- Shared store I/O -----------------------------------------------------------
# The store format is owned by the twitch-auth crate:
#   {access_token, refresh_token, expires_at (epoch MILLISECONDS),
#    scopes (space-separated string), user_login, user_id}

proc tokenPath*(kind: TokenKind): string =
  ## The shared store file for the given account
  let name =
    if kind == tkBroadcaster: "broadcaster.json"
    else: "bot.json"
  result = StoreDir / name

proc loadToken*(kind: TokenKind): Option[TokenSet] =
  ## Loads the token from the shared store, if it exists and is parseable
  let node = loadJson(tokenPath(kind))
  if node.hasKey("access_token") and node["access_token"].kind == JString:
    var scopes: seq[string] = @[]
    if node.hasKey("scopes") and node["scopes"].kind == JString:
      scopes = node["scopes"].getStr.split(' ').filterIt(it.len > 0)
    result = some(TokenSet(
      accessToken: node["access_token"].getStr,
      refreshToken: node["refresh_token"].getStr,
      expiresAt: node["expires_at"].getFloat / 1000.0,
      scope: scopes,
      userLogin: node["user_login"].getStr,
      userId: node["user_id"].getStr
    ))
  else:
    result = none(TokenSet)

proc saveToken*(kind: TokenKind, token: TokenSet) =
  ## Writes the token to the shared store (atomic). Used by tests seeding a
  ## token; the running bot never writes: refresh is owned by twitch-auth.
  let node = %*{
    "access_token": token.accessToken,
    "refresh_token": token.refreshToken,
    "expires_at": int(token.expiresAt * 1000.0),
    "scopes": token.scope.join(" "),
    "user_login": token.userLogin,
    "user_id": token.userId
  }
  atomicWriteJson(tokenPath(kind), node)

proc isTokenExpired*(token: TokenSet): bool =
  ## Checks whether the token is expired (with a safety margin)
  result = epochTime() >= token.expiresAt - TokenExpiryMarginSec

proc tokenKindToString*(kind: TokenKind): string =
  ## Converts TokenKind to the account name used by the twitch-auth CLI
  result =
    if kind == tkBroadcaster: "broadcaster"
    else: "bot"

# --- Authentication via the shared CLI -------------------------------------------

proc runAuthCli*(args: string): int {.raises: [].} =
  ## Runs `twitch-auth <args>`; returns the exit code. A missing binary
  ## surfaces as a shell error exit (127), never as an exception.
  try:
    result = execShellCmd("twitch-auth " & args)
  except CatchableError:
    result = 127

proc authCliAvailable*(): bool {.raises: [].} =
  ## True when the twitch-auth CLI is on PATH. Checked without running it, so
  ## a broken install cannot start a side effect.
  try:
    findExe("twitch-auth") != ""
  except CatchableError:
    false

proc requireAuthCli*() =
  ## Fails at startup instead of mid-stream.
  ##
  ## kairos never refreshes a token by itself: it shells out to this CLI when
  ## the token expires, which in practice means during a live stream. Without
  ## the binary the bot would run happily until the first expiry and then die
  ## on air, so an unusable install is refused up front.
  if not authCliAvailable():
    stderr.writeLine "kairos: twitch-auth CLI not found on PATH. kairos cannot " &
      "log in or refresh tokens without it, and would stop at the first token " &
      "expiry, in the middle of a stream. Install it and put it on PATH, " &
      "for example ~/.local/bin/twitch-auth."
    quit(1)

proc authenticate*(kind: TokenKind): Future[TokenSet] {.async.} =
  ## Authentication through the shared twitch-auth store. kairos does NO
  ## OAuth itself:
  ## 1. no token in the store  -> `twitch-auth login <account>` (Device Flow)
  ## 2. token expired          -> `twitch-auth refresh <account>`
  ## 3. then the store is read again.
  ## The CLI must be on PATH (it ships as its own GitHub release asset).
  if not fileExists(tokenPath(kind)):
    info "No token in the shared store, asking twitch-auth to log in (",
         tokenKindToString(kind), ")"
    let code = runAuthCli("login " & tokenKindToString(kind))
    if code == 127:
      raise newException(OAuthError,
        "twitch-auth CLI not found on PATH. Install it with: " &
        "cargo install --git https://github.com/dilidin2/twitch-auth")
    if code != 0:
      raise newException(OAuthError,
        "twitch-auth login failed (exit " & $code &
        "); install the twitch-auth CLI and put it on PATH")
  var opt = loadToken(kind)
  if opt.isSome and isTokenExpired(opt.get()):
    info tokenKindToString(kind) & " token expired, asking twitch-auth to refresh"
    let code = runAuthCli("refresh " & tokenKindToString(kind))
    if code == 127:
      raise newException(OAuthError,
      "twitch-auth CLI not found on PATH. Install it with: " &
      "cargo install --git https://github.com/dilidin2/twitch-auth")
    if code != 0:
      raise newException(OAuthError,
        "twitch-auth refresh failed (exit " & $code & "); re-login required: " &
        "twitch-auth login " & tokenKindToString(kind))
    opt = loadToken(kind)
  if not opt.isSome:
    raise newException(OAuthError,
      "twitch-auth CLI could not provide a token for " & tokenKindToString(kind))
  return opt.get()