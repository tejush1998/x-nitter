## xclient: the parts of twifork that x-nitter uses, in Nim, running in-process
## (they used to run in a Python script, scraper.py, started for every call).
##
##   - home timeline (For You), several pages
##   - like / unlike a tweet
##   - look up a user and whether you follow them
##   - follow / unfollow
##
## Requests go through libcurl-impersonate (see xclient/curl) so X sees Chrome 124's
## TLS fingerprint, as it does with curl_cffi. One XClient keeps its cookies and its
## transaction-id keys between calls, so only the first call pays for the handshake.
##
## Built as a program, this file is a small CLI with scraper.py's old flags and JSON output,
## handy for checking X calls by hand, plus `xclient sessions` to write sessions.jsonl.

import std/[asyncdispatch, json, strutils, times, uri, tables]
import xclient/[curl, consts, transaction, parse]

export CurlError

proc nativeAvailable*(): bool =
  ## False when libcurl-impersonate isn't installed.
  curl.available()

type
  XClientError* = object of CatchableError
  XClientAuthError* = object of XClientError     ## cookies expired or account restricted
  XClientNotFound* = object of XClientError      ## the user doesn't exist
  XClientRateLimited* = object of XClientError

  UserState* = object
    userId*: string
    username*: string
    following*: bool

  XClient* = ref object
    cookies: OrderedTable[string, string]  ## cookies for x.com, by name
    keys: TransactionKeys
    keysAt: float
    handshake: Future[void]

const keysTtl = 6 * 3600.0  # X rotates the ondemand chunk every few days

proc newXClient*(authToken, ct0: string): XClient =
  result = XClient()
  result.cookies["auth_token"] = authToken
  result.cookies["ct0"] = ct0

proc ct0(c: XClient): string = c.cookies.getOrDefault("ct0")

proc isXHost(url: string): bool =
  let host = parseUri(url).hostname
  host == "x.com" or host.endsWith(".x.com")

proc cookieHeader(c: XClient): string =
  var parts: seq[string]
  for k, v in c.cookies: parts.add k & "=" & v
  parts.join("; ")

proc absorbCookies(c: XClient, url: string, resp: Response) =
  ## Keep cookies X sets (it can rotate ct0), for x.com hosts only.
  if not isXHost(url): return
  for (k, v) in resp.headers:
    if k != "set-cookie": continue
    let first = v.split(';')[0]
    let eq = first.find('=')
    if eq <= 0: continue
    let name = first[0 ..< eq].strip
    let value = first[eq + 1 .. ^1].strip
    let lower = v.toLowerAscii
    if value.len == 0 or "max-age=0" in lower or "1970" in lower:
      if name notin ["auth_token", "ct0"]: c.cookies.del name
    else:
      c.cookies[name] = value

proc send(c: XClient, meth, url: string, headers: seq[(string, string)],
    body = ""): Future[Response] {.async.} =
  var h = headers
  if isXHost(url): h.add ("Cookie", c.cookieHeader)
  result = await request(meth, url, h, body, impersonateTarget)
  c.absorbCookies(url, result)

# ---------------------------------------------------------------- handshake

proc doHandshake(c: XClient) {.async.} =
  let hdrs = @[("Accept-Language", "en-US,en;q=0.9"), ("Cache-Control", "no-cache"),
               ("Referer", "https://x.com"), ("User-Agent", userAgent)]
  let home = await c.send("GET", "https://x.com", hdrs)
  try:
    let chunk = await c.send("GET", onDemandChunkUrl(home.body), hdrs)
    c.keys = deriveKeys(home.body, chunk.body)
    c.keysAt = epochTime()
  except SessionError as e:
    raise newException(XClientAuthError, e.msg)
  except TransactionError as e:
    raise newException(XClientError, "Transaction-id handshake failed: " & e.msg)

proc ensureKeys(c: XClient, force = false) {.async.} =
  if force: c.keysAt = 0
  if c.keysAt > 0 and epochTime() - c.keysAt < keysTtl: return
  if c.handshake.isNil or c.handshake.finished:
    c.handshake = c.doHandshake()
  await c.handshake

# ---------------------------------------------------------------- API requests

proc apiHeaders(c: XClient, form: bool): seq[(string, string)] =
  @[("authorization", "Bearer " & bearerToken),
    ("content-type", if form: "application/x-www-form-urlencoded" else: "application/json"),
    ("X-Twitter-Auth-Type", "OAuth2Session"),
    ("X-Twitter-Active-User", "yes"),
    ("Referer", "https://x.com/"),
    ("User-Agent", userAgent),
    ("Accept-Language", language),
    ("X-Twitter-Client-Language", language),
    ("X-Csrf-Token", c.ct0)]

proc clip(s: string, n = 300): string =
  if s.len > n: s[0 ..< n] & "…" else: s

proc api(c: XClient, meth, url: string, body = "", form = false,
    retried = false): Future[JsonNode] {.async.} =
  ## An authenticated API call. Returns the parsed JSON body; raises on HTTP errors.
  await c.ensureKeys()
  var h = c.apiHeaders(form)
  h.add ("X-Client-Transaction-Id", c.keys.generateId(meth, parseUri(url).path))
  let resp = await c.send(meth, url, h, body)
  # A 404 on a valid endpoint usually means stale transaction keys: redo the handshake once.
  if resp.status == 404 and not retried:
    await c.ensureKeys(force = true)
    return await c.api(meth, url, body, form, retried = true)
  var parsed: JsonNode = nil
  try: parsed = parseJson(resp.body)
  except CatchableError: discard
  if not parsed.isNil and parsed.kind == JObject:
    let errs = parsed.getOrDefault("errors")
    if not errs.isNil and errs.kind == JArray and errs.len > 0 and errs[0].kind == JObject:
      let code = errs[0].getOrDefault("code").getInt(0)
      let msg = errs[0].getOrDefault("message").getStr("")
      if code == 326:
        raise newException(XClientAuthError,
          "Your account is locked. Visit https://x.com/account/access to unlock it.")
      if code in [37, 64] and "suspend" in msg.toLowerAscii:
        raise newException(XClientAuthError, "Your account is suspended: " & msg)
  case resp.status
  of 200 .. 299: discard
  of 401:
    raise newException(XClientAuthError,
      "Cookies are expired or invalid. Re-export auth_token + ct0 from your browser.")
  of 429:
    raise newException(XClientRateLimited, "Rate limited by X. Wait a bit before trying again.")
  else:
    raise newException(XClientError,
      "status: " & $resp.status & ", message: \"" & clip(resp.body) & "\"")
  if parsed.isNil:
    raise newException(XClientError, "X returned a non-JSON response: " & clip(resp.body))
  parsed

proc q(v: JsonNode | string): string =
  when v is string: encodeUrl(v, usePlus = false) else: encodeUrl($v, usePlus = false)

# ---------------------------------------------------------------- public API

proc verify*(c: XClient) {.async.} =
  ## Raises XClientAuthError if the cookies don't work.
  discard await c.api("GET", settingsUrl)

proc homeTimeline*(c: XClient, count = 20, pages = 3,
    seen: seq[string] = @[]): Future[seq[JsonNode]] {.async.} =
  ## The For You timeline, one JSON object per tweet (scraper.py's old output format).
  var cursor = ""
  for _ in 0 ..< max(1, pages):
    var vars = %*{"count": count, "includePromotedContent": true,
      "latestControlAvailable": true, "requestContext": "launch",
      "withCommunity": true, "seenTweetIds": seen}
    if cursor.len > 0: vars["cursor"] = %cursor
    let url = homeTimelineUrl & "?variables=" & q(vars) & "&features=" & q(features)
    let page = try: timelinePage(await c.api("GET", url))
               except ValueError as e: raise newException(XClientError, e.msg)
    result.add page.tweets
    cursor = page.cursor
    if cursor.len == 0: break

proc setLiked*(c: XClient, tweetId: string, liked = true) {.async.} =
  let endpoint = if liked: favoriteTweetUrl else: unfavoriteTweetUrl
  let url = endpoint & "?variables=" & q(%*{"tweet_id": tweetId})
  let body = await c.api("POST", url, "{}")
  let errs = body.getOrDefault("errors")
  if not errs.isNil and errs.kind == JArray:
    var msgs: seq[string]
    for e in errs:
      # 139: already liked / not liked; it raced the like state, so it counts as done
      if e.getOrDefault("code").getInt(0) != 139:
        msgs.add e.getOrDefault("message").getStr($e)
    if msgs.len > 0:
      raise newException(XClientError, "Like failed: " & msgs.join("; "))

proc lookupUser(c: XClient, username: string): Future[JsonNode] {.async.} =
  let vars = %*{"screen_name": username, "withSafetyModeUserFields": false}
  let url = userByScreenNameUrl & "?variables=" & q(vars) & "&features=" &
    q(userFeatures) & "&fieldToggles=" & q("""{"withAuxiliaryUserLabels":false}""")
  let user = userFromResponse(await c.api("GET", url))
  if user.isNil:
    raise newException(XClientNotFound, "User @" & username & " not found on X.")
  user

proc userState*(c: XClient, username: string): Future[UserState] {.async.} =
  let user = await c.lookupUser(username)
  UserState(userId: user.getOrDefault("rest_id").getStr, username: username,
    following: isFollowing(user))

proc setFollowing*(c: XClient, username: string,
    follow = true): Future[UserState] {.async.} =
  let user = await c.lookupUser(username)
  let id = user.getOrDefault("rest_id").getStr
  var form: seq[string]
  for k in ["include_profile_interstitial_type", "include_blocking", "include_blocked_by",
      "include_followed_by", "include_want_retweets", "include_mute_edge", "include_can_dm",
      "include_can_media_tag", "include_ext_is_blue_verified", "include_ext_verified_type",
      "include_ext_profile_image_shape", "skip_status"]:
    form.add k & "=1"
  form.add "user_id=" & encodeUrl(id)
  discard await c.api("POST", if follow: createFriendshipsUrl else: destroyFriendshipsUrl,
    form.join("&"), form = true)
  UserState(userId: id, username: username, following: follow)

# ---------------------------------------------------------------- command line

when isMainModule:
  import std/[os, parseopt, sequtils]

  proc loadCookieFile(path: string): (string, string) =
    let raw = parseFile(path)
    if raw.kind == JObject:
      return (raw{"auth_token"}.getStr, raw{"ct0"}.getStr)
    for item in raw:
      case item{"name"}.getStr
      of "auth_token": result[0] = item{"value"}.getStr
      of "ct0": result[1] = item{"value"}.getStr
      else: discard

  proc writeSessions() =
    ## AUTH_TOKEN + CT0 -> sessions.jsonl for Nitter (replaces make_sessions.mjs).
    let token = getEnv("AUTH_TOKEN")
    let ct0 = getEnv("CT0")
    if token.len == 0 or ct0.len == 0:
      quit "AUTH_TOKEN and CT0 must be set (export them, or load .env first)", 1
    let line = $(%*{"kind": "cookie", "auth_token": token, "ct0": ct0,
      "username": "local", "id": "1"})
    writeFile("sessions.jsonl", line & "\n")
    echo "wrote sessions.jsonl (1 session)"

  proc main(): int =
    var cookiesPath = "cookies.json"
    var count = 20
    var pages = 3
    var seen: seq[string]
    var like, follow, unfollow, following, outPath = ""
    var unlike = false
    var p = initOptParser(commandLineParams(), longNoVal = @["unlike"])
    for kind, key, val in p.getopt():
      case kind
      of cmdArgument:
        if key == "sessions":
          writeSessions()
          return 0
      else:
        case key
        of "cookies": cookiesPath = val
        of "count": count = parseInt(val)
        of "pages": pages = parseInt(val)
        of "seen": seen = val.split(',').filterIt(it.len > 0)
        of "like": like = val
        of "unlike": unlike = true
        of "follow": follow = val
        of "unfollow": unfollow = val
        of "following": following = val
        of "out": outPath = val
        else:
          stderr.writeLine "unknown option --" & key
          return 1

    let errFile = getEnv("XN_ERRFILE")
    proc fail(msg: string, code: int): int =
      stderr.writeLine msg
      if errFile.len > 0: writeFile(errFile, msg)
      code

    var token = getEnv("AUTH_TOKEN")
    var ct0 = getEnv("CT0")
    if token.len == 0 and ct0.len == 0:
      try: (token, ct0) = loadCookieFile(cookiesPath)
      except IOError:
        return fail("Cookie file '" & cookiesPath & "' not found and AUTH_TOKEN/CT0 not " &
          "set in .env. Export auth_token + ct0 from a logged-in browser session.", 2)
      except JsonParsingError:
        return fail("Cookie file '" & cookiesPath & "' is not valid JSON.", 2)
    if token.len == 0 or ct0.len == 0:
      return fail("Both 'auth_token' and 'ct0' are required (in .env as AUTH_TOKEN/CT0, " &
        "or in cookies.json).", 2)

    let c = newXClient(token, ct0)
    var payload: JsonNode
    try:
      if like.len > 0:
        waitFor c.setLiked(like, not unlike)
        payload = %*{"ok": true, "liked": not unlike}
      elif following.len > 0:
        let s = waitFor c.userState(following)
        payload = %*{"ok": true, "username": following, "following": s.following}
      elif follow.len > 0 or unfollow.len > 0:
        let name = if follow.len > 0: follow else: unfollow
        let s = waitFor c.setFollowing(name, follow.len > 0)
        payload = %*{"ok": true, "username": name, "following": s.following}
      else:
        payload = %(waitFor c.homeTimeline(count, pages, seen))
    except XClientAuthError as e: return fail(e.msg, 2)
    except XClientError as e: return fail(e.msg, 1)
    except CurlError as e: return fail("Request failed: " & e.msg, 1)

    if outPath.len > 0: writeFile(outPath, $payload) else: echo $payload
    0

  quit main()
