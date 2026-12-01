# x-time X API layer. The timeline, likes and follows go through xclient
# (Nim over libcurl-impersonate, in-process, with a browser TLS fingerprint).
# Native Nim HTTPS only for the auth check (settings.json) — x.com
# soft-blocks Nim's TLS fingerprint on graphql endpoints.
import std/[json, asyncfutures, asyncdispatch, httpclient, strutils, os, uri]
import zippy
import ../consts
import ../tid
import ./xstore
import ../../xclient/src/xclient

type
  XCredentials* = object
    authToken*: string
    ct0*: string

  XAuthError* = object of CatchableError
  XActionError* = object of CatchableError
  XNotFoundError* = object of CatchableError

  UserInfo* = object
    userId*: string
    username*: string
    following*: bool

const userAgentVal = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/142.0.0.0 Safari/537.36"

# nil-safe JSON navigation
proc jget*(n: JsonNode, key: string): JsonNode =
  if n.isNil: nil else: n{key}

proc jget*(n: JsonNode, idx: int): JsonNode =
  if n.isNil or n.kind != JArray or idx < 0 or idx >= n.len: nil else: n[idx]

proc jstr*(n: JsonNode, default = ""): string =
  if n.isNil or n.kind != JString: default else: n.getStr()

proc jint*(n: JsonNode, default = 0): int =
  if n.isNil: default
  elif n.kind == JInt: n.getInt()
  elif n.kind == JString:
    try: parseInt(n.getStr()) except: default
  else: default

proc jbool*(n: JsonNode, default = false): bool =
  if n.isNil or n.kind != JBool: default else: n.getBool()

# ---------------------------------------------------------------- cookies

proc loadCredentials*(): XCredentials =
  result.authToken = getEnv("AUTH_TOKEN")
  result.ct0 = getEnv("CT0")
  if result.authToken.len > 0 and result.ct0.len > 0: return
  let path = "cookies.json"
  if not fileExists(path):
    raise newException(XAuthError,
      "No cookies: set AUTH_TOKEN + CT0 env vars or create cookies.json")
  let raw = parseFile(path)
  case raw.kind
  of JObject:
    if result.authToken.len == 0:
      result.authToken = jget(raw, "auth_token").jstr()
    if result.ct0.len == 0:
      result.ct0 = jget(raw, "ct0").jstr()
  of JArray:
    for item in raw:
      let name = jget(item, "name").jstr()
      let value = jget(item, "value").jstr()
      case name
      of "auth_token":
        if result.authToken.len == 0: result.authToken = value
      of "ct0":
        if result.ct0.len == 0: result.ct0 = value
      else: discard
  else:
    raise newException(XAuthError, "cookies.json: unexpected format")
  if result.authToken.len == 0 or result.ct0.len == 0:
    raise newException(XAuthError, "cookies.json: missing auth_token or ct0")

# ---------------------------------------------------------------- native auth check

proc genXHeaders*(cred: XCredentials, isForm: bool,
    legacyBearer: bool, urlPath: string,
    sendTid = false): Future[HttpHeaders] {.async.} =
  var pairs = @[
    ("accept", "*/*"),
    ("accept-encoding", "gzip, deflate"),
    ("accept-language", "en-US,en;q=0.9"),
    ("origin", "https://x.com"),
    ("user-agent", userAgentVal),
    ("x-twitter-active-user", "yes"),
    ("x-twitter-client-language", "en"),
    ("priority", "u=1, i"),
    ("x-twitter-auth-type", "OAuth2Session"),
    ("x-csrf-token", cred.ct0),
    ("cookie", "auth_token=" & cred.authToken & "; ct0=" & cred.ct0),
    ("referer", "https://x.com/"),
    ("sec-ch-ua", """"Google Chrome";v="142", "Chromium";v="142", "Not A(Brand";v="24""""),
    ("sec-ch-ua-mobile", "?0"),
    ("sec-ch-ua-platform", "Windows"),
    ("sec-fetch-dest", "empty"),
    ("sec-fetch-mode", "cors"),
    ("sec-fetch-site", "same-origin"),
    ("authorization", if legacyBearer: bearerToken2 else: bearerToken)
  ]
  if isForm:
    pairs.add(("content-type", "application/x-www-form-urlencoded"))
  else:
    pairs.add(("content-type", "application/json"))
  result = newHttpHeaders(pairs, titleCase = true)
  if sendTid:
    result["x-client-transaction-id"] = await genTid(urlPath)

proc clip(s: string, n: int): string =
  if s.len > n: s[0 ..< n] else: s

proc xRequest(meth: HttpMethod, url: string, cred: XCredentials,
    body = "", isForm = false, legacyBearer = false, sendTid = false,
    timeoutMs = 30000): Future[tuple[status: int, text: string]] {.async.} =
  let headers = await genXHeaders(cred, isForm, legacyBearer,
    parseUri(url).path, sendTid)
  let client = newAsyncHttpClient(userAgent = "", headers = headers,
    maxRedirects = 0)
  try:
    let reqFut = client.request(url, meth, body)
    var resp: AsyncResponse
    if not await withTimeout(reqFut, timeoutMs):
      raise newException(XActionError, "X API timeout after " & $timeoutMs & "ms")
    resp = reqFut.read()
    let bodyFut = resp.body
    var text: string
    if not await withTimeout(bodyFut, timeoutMs):
      raise newException(XActionError, "X API timeout reading response body")
    text = bodyFut.read()
    # Nim doesn't auto-decompress when we set Accept-Encoding ourselves
    if resp.headers.getOrDefault("content-encoding") == "gzip" and text.len >= 2:
      try: text = zippy.uncompress(text, dfGzip)
      except: discard
    result = (resp.code.int, text)
  finally:
    try: client.close()
    except: discard

proc verifyCredentials*(cred: XCredentials) {.async.} =
  ## Raises XAuthError if cookies are expired/invalid.
  ## (verify_credentials.json is retired; settings.json works but requires tid)
  let (status, text) = await xRequest(HttpGet,
    "https://x.com/i/api/1.1/account/settings.json", cred, sendTid = true)
  if status == 401 or status == 403:
    raise newException(XAuthError,
      "Cookies are expired or invalid. Re-export auth_token + ct0 from your browser.")
  if status != 200:
    raise newException(XActionError,
      "Auth check failed (" & $status & ": " & clip(text, 200) & ")")

# ---------------------------------------------------------------- xclient

var
  nativeClient: XClient
  nativeCred: XCredentials
  nativeChecked: bool

proc native(cred: XCredentials): XClient =
  ## One long-lived client, so cookies and transaction keys survive between calls.
  if not nativeChecked:
    nativeChecked = true
    if nativeAvailable():
      echo "[xtime] X client: xclient (libcurl-impersonate)"
    else:
      echo "[xtime] libcurl-impersonate not found: scrapes, likes and follows will fail"
  if not nativeAvailable():
    raise newException(XActionError,
      "libcurl-impersonate isn't installed (macOS: brew install curl-impersonate; " &
      "Linux: a release from github.com/lexiforest/curl-impersonate, or set " &
      "CURL_IMPERSONATE_LIB to the library's path)")
  if nativeClient.isNil or cred != nativeCred:
    nativeClient = newXClient(cred.authToken, cred.ct0)
    nativeCred = cred
  nativeClient

template mapNativeErrors(what: string, body: untyped) =
  try:
    body
  except XClientAuthError as e: raise newException(XAuthError, e.msg)
  except XClientNotFound as e: raise newException(XNotFoundError, e.msg)
  except XClientError as e: raise newException(XActionError, what & ": " & e.msg)
  except CurlError as e: raise newException(XActionError, what & ": " & e.msg)

# ---------------------------------------------------------------- public API

proc toTweets(j: JsonNode): seq[Tweet] =
  if j.kind != JArray:
    raise newException(XActionError, "xclient: unexpected timeline shape")
  for item in j:
    var links: seq[string] = @[]
    case jget(item, "links").kind
    of JArray:
      for u in jget(item, "links"):
        if u.kind == JString: links.add u.getStr()
    of JString:
      let parsed = jget(item, "links").getStr()
      if parsed.len > 2:
        try:
          let arr = parseJson(parsed)
          for u in arr: links.add u.getStr()
        except: discard
    else: discard
    var media: seq[string] = @[]
    case jget(item, "media").kind
    of JArray:
      for m in jget(item, "media"):
        if m.kind == JString: media.add m.getStr()
    of JString:
      let parsed = jget(item, "media").getStr()
      if parsed.len > 2:
        try:
          let arr = parseJson(parsed)
          for m in arr: media.add m.getStr()
        except: discard
    else: discard
    result.add Tweet(
      id: jget(item, "id").jstr(),
      text: jget(item, "text").jstr(),
      authorId: jget(item, "author_id").jstr(),
      authorName: jget(item, "author_name").jstr(),
      authorUsername: jget(item, "author_username").jstr(),
      createdAt: jget(item, "created_at").jstr(),
      likeCount: jget(item, "like_count").jint(0),
      retweetCount: jget(item, "retweet_count").jint(0),
      replyCount: jget(item, "reply_count").jint(0),
      viewCount: jget(item, "view_count").jint(0),
      links: links,
      media: media,
      promoted: jget(item, "promoted").jstr() in ["True", "true", "1"],
      raw: jget(item, "raw").jstr()
    )

proc fetchHomeTimeline*(cred: XCredentials, count: int, pages: int,
    seen: seq[string]): Future[seq[Tweet]] {.async.} =
  var items: seq[JsonNode]
  mapNativeErrors "Timeline fetch failed":
    items = await native(cred).homeTimeline(count, max(1, pages), seen)
  return toTweets(%items)

proc favoriteTweet*(cred: XCredentials, tweetId: string, unlike: bool) {.async.} =
  mapNativeErrors "Like request failed":
    await native(cred).setLiked(tweetId, not unlike)

proc userByScreenName*(cred: XCredentials, username: string): Future[UserInfo] {.async.} =
  ## Following-check.
  var s: UserState
  mapNativeErrors "User lookup failed for @" & username:
    s = await native(cred).userState(username)
  return UserInfo(userId: s.userId, username: s.username, following: s.following)

proc followUser*(cred: XCredentials, username: string,
    unfollow: bool): Future[UserInfo] {.async.} =
  ## Follow/unfollow; returns resulting following state.
  var s: UserState
  mapNativeErrors (if unfollow: "Unfollow failed for @" else: "Follow failed for @") & username:
    s = await native(cred).setFollowing(username, not unfollow)
  return UserInfo(userId: s.userId, username: s.username, following: s.following)
