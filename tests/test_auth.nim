import std/[unittest, os, times, json, options, asyncdispatch]

import ../src/kairosbot/twitch/auth

const TestDataDir = "test_data_auth"

proc cleanTestDir() =
  if dirExists(TestDataDir):
    for f in walkFiles(TestDataDir & "/*"):
      removeFile(f)
    removeDir(TestDataDir)

# --- Tests ------------------------------------------------------------------------

suite "Auth":

  test "tokenPath returns the shared store files":
    StoreDir = TestDataDir
    check tokenPath(tkBroadcaster) == TestDataDir / "broadcaster.json"
    check tokenPath(tkBot) == TestDataDir / "bot.json"
    StoreDir = "data"

  test "saveToken/loadToken roundtrip (store format)":
    cleanTestDir()
    StoreDir = TestDataDir
    let t = TokenSet(
      accessToken: "at", refreshToken: "rt", expiresAt: 1234567890.0,
      scope: @["user:read:chat", "user:write:chat"],
      userLogin: "acc", userId: "42"
    )
    saveToken(tkBroadcaster, t)
    check fileExists(tokenPath(tkBroadcaster))

    let loaded = loadToken(tkBroadcaster)
    check loaded.isSome()
    check loaded.get().accessToken == "at"
    check loaded.get().refreshToken == "rt"
    check abs(loaded.get().expiresAt - 1234567890.0) < 1.0
    check loaded.get().scope == @["user:read:chat", "user:write:chat"]
    check loaded.get().userLogin == "acc"
    check loaded.get().userId == "42"

    # the file on disk uses the twitch-auth store format: expires_at in
    # epoch MILLISECONDS, scopes as a space-separated string
    let raw = parseFile(tokenPath(tkBroadcaster))
    check raw["expires_at"].getInt == 1234567890000
    check raw["scopes"].getStr == "user:read:chat user:write:chat"
    cleanTestDir()
    StoreDir = "data"

  test "loadToken on a missing file returns none":
    cleanTestDir()
    StoreDir = TestDataDir
    check loadToken(tkBot).isNone()
    cleanTestDir()
    StoreDir = "data"

  test "isTokenExpired: futuro, passato, margine":
    let now = epochTime()
    check not isTokenExpired(TokenSet(expiresAt: now + 3600))
    check isTokenExpired(TokenSet(expiresAt: now - 100))
    check isTokenExpired(TokenSet(expiresAt: now + 30))  # within the 60s margin

  test "tokenKindToString":
    check tokenKindToString(tkBroadcaster) == "broadcaster"
    check tokenKindToString(tkBot) == "bot"

  test "authenticate: valid stored token, no CLI needed":
    cleanTestDir()
    StoreDir = TestDataDir
    let t = TokenSet(
      accessToken: "valid", refreshToken: "rt", expiresAt: epochTime() + 7200,
      scope: @["a"], userLogin: "acc", userId: "1")
    saveToken(tkBroadcaster, t)
    let got = waitFor(authenticate(tkBroadcaster))
    check got.accessToken == "valid"
    cleanTestDir()
    StoreDir = "data"

  test "authenticate: missing token raises when the CLI is unavailable":
    # PATH emptied: `twitch-auth` cannot be found, so the shell exits 127 and
    # authenticate must raise OAuthError instead of hanging or crashing.
    cleanTestDir()
    StoreDir = TestDataDir
    let oldPath = getEnv("PATH", "")
    putEnv("PATH", "")
    defer: putEnv("PATH", oldPath)
    var caught = false
    try:
      discard waitFor(authenticate(tkBot))
    except OAuthError:
      caught = true
    check caught
    cleanTestDir()
    StoreDir = "data"

  test "authenticate: expired token raises when the CLI is unavailable":
    cleanTestDir()
    StoreDir = TestDataDir
    let old = TokenSet(
      accessToken: "scaduto", refreshToken: "rt-vecchio", expiresAt: epochTime() - 100,
      scope: @["a"], userLogin: "acc", userId: "1")
    saveToken(tkBot, old)
    let oldPath = getEnv("PATH", "")
    putEnv("PATH", "")
    defer: putEnv("PATH", oldPath)
    var caught = false
    try:
      discard waitFor(authenticate(tkBot))
    except OAuthError:
      caught = true
    check caught
    cleanTestDir()
    StoreDir = "data"