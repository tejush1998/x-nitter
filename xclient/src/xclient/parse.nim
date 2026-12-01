## Turns X's GraphQL tweet objects into the flat records scraper.py emits, following
## twifork's tweet_from_data / Tweet / User and scraper.py's extract().
##
## Two quirks of the old scraper.py output are kept for now (fixing them changes what
## gets stored and sent to the LLM, so it's a separate change):
## - `links` is always empty: extract() reads `.expanded_url` off plain dicts, which
##   never matches.
## - `promoted` is always false: extract() looks for it on `tweet.raw`, which twifork
##   doesn't have, so `raw` is `{}` too.

import std/[json, strutils, tables]

proc findFirst*(n: JsonNode, key: string): JsonNode =
  ## twifork's find_dict(obj, key, find_one=True)[0]: depth first, in key order.
  if n.isNil: return nil
  case n.kind
  of JObject:
    if n.hasKey(key): return n[key]
    for v in n.fields.values:
      let r = findFirst(v, key)
      if not r.isNil: return r
  of JArray:
    for v in n.elems:
      let r = findFirst(v, key)
      if not r.isNil: return r
  else: discard
  nil

proc obj(n: JsonNode, key: string): JsonNode =
  ## A child object, or nil when it's missing or not an object.
  if n.isNil or n.kind != JObject: return nil
  let v = n.getOrDefault(key)
  if v.isNil or v.kind != JObject: nil else: v

proc strAt(n: JsonNode, key: string): string =
  if n.isNil or n.kind != JObject: return ""
  let v = n.getOrDefault(key)
  if v.isNil or v.kind != JString: "" else: v.getStr

proc orNull(n: JsonNode): JsonNode =
  if n.isNil: newJNull() else: n

type ParsedTweet = object
  data, legacy, user: JsonNode

proc tweetFromData(data: JsonNode): (bool, ParsedTweet) =
  var t = findFirst(data, "result")
  if t.isNil or t.kind != JObject: return
  if t.strAt("__typename") == "TweetTombstone": return
  if t.hasKey("tweet"):
    t = t["tweet"]
    if t.kind != JObject: return
  let core = t.obj("core")
  if core.isNil: return
  let ur = core.obj("user_results")
  if ur.isNil or not ur.hasKey("result"): return
  if not t.hasKey("legacy"): return
  (true, ParsedTweet(data: t, legacy: t.obj("legacy"), user: ur["result"]))

proc screenName(user: JsonNode): string =
  result = user.obj("core").strAt("screen_name")
  if result.len == 0: result = user.obj("legacy").strAt("screen_name")

proc displayName(user: JsonNode): string =
  result = user.obj("core").strAt("name")
  if result.len == 0: result = user.obj("legacy").strAt("name")

proc retweeted(t: ParsedTweet): (bool, ParsedTweet) =
  let rs = t.legacy.obj("retweeted_status_result")
  if rs.isNil or rs.len == 0: return
  tweetFromData(rs)

proc fullText(t: ParsedTweet): string =
  let note = t.data.obj("note_tweet").obj("note_tweet_results")
  if not note.isNil:
    let r = note.obj("result")
    if not r.isNil and r.getOrDefault("text").kind == JString:
      return r["text"].getStr
  let (isRt, rt) = retweeted(t)
  if isRt: return fullText(rt)
  t.legacy.strAt("full_text")

proc isoDate(s: string): JsonNode =
  ## "Sat Nov 30 09:11:13 +0000 2026" -> "2026-11-30T09:11:13+00:00"
  const months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep",
    "Oct", "Nov", "Dec"]
  if s.len == 0: return newJNull()
  let p = s.splitWhitespace
  if p.len == 6 and p[4].len == 5 and p[1] in months:
    let mon = months.find(p[1]) + 1
    return %(p[5] & "-" & align($mon, 2, '0') & "-" & align(p[2], 2, '0') & "T" &
      p[3] & p[4][0 .. 2] & ":" & p[4][3 .. 4])
  %s

proc extract(t: ParsedTweet): JsonNode =
  var text = fullText(t)
  if text.len == 0: text = t.legacy.strAt("full_text")
  let (isRt, rt) = retweeted(t)
  if isRt:
    var rtText = fullText(rt)
    if rtText.len == 0: rtText = rt.legacy.strAt("full_text")
    let rtUser = screenName(rt.user)
    text = if rtUser.len > 0: "RT @" & rtUser & ": " & rtText else: rtText

  var media = newJArray()
  var entries = t.legacy.obj("extended_entities").getOrDefault("media")
  if entries.isNil or entries.kind != JArray or entries.len == 0:
    entries = t.legacy.obj("entities").getOrDefault("media")
  if not entries.isNil and entries.kind == JArray:
    for m in entries:
      if m.strAt("type") in ["photo", "video", "animated_gif"] and m.strAt("url").len > 0:
        media.add %m.strAt("url")
  if media.len == 0:
    let ext = t.legacy.obj("extended_entities").getOrDefault("media")
    if not ext.isNil and ext.kind == JArray:
      for m in ext:
        var u = m.strAt("media_url_https")
        if u.len == 0: u = m.strAt("media_url")
        if u.len > 0: media.add %u

  %*{
    "id": t.data.getOrDefault("rest_id").orNull,
    "text": text,
    "author_id": t.user.getOrDefault("rest_id").orNull,
    "author_name": displayName(t.user),
    "author_username": screenName(t.user),
    "created_at": isoDate(t.legacy.strAt("created_at")),
    "like_count": t.legacy.getOrDefault("favorite_count").orNull,
    "retweet_count": t.legacy.getOrDefault("retweet_count").orNull,
    "reply_count": t.legacy.getOrDefault("reply_count").orNull,
    "view_count": t.data.obj("views").getOrDefault("count").orNull,
    "links": newJArray(),
    "media": media,
    "promoted": false,
    "raw": newJObject()
  }

proc timelinePage*(response: JsonNode): tuple[tweets: seq[JsonNode], cursor: string] =
  ## One HomeTimeline response: the tweets in it and the cursor for the next page.
  let items = findFirst(response, "entries")
  if items.isNil or items.kind != JArray:
    raise newException(ValueError, "the response has no timeline entries")
  for item in items:
    if item.obj("content").obj("itemContent").isNil: continue
    let (ok, t) = tweetFromData(item)
    if ok: result.tweets.add extract(t)
  if items.len > 0:
    result.cursor = items[^1].obj("content").strAt("value")

proc userFromResponse*(response: JsonNode): JsonNode =
  ## data.user.result of a UserByScreenName response, or nil when the user doesn't exist.
  let r = response.obj("data").obj("user").obj("result")
  if r.isNil or r.len == 0 or r.strAt("__typename") == "UserUnavailable": nil else: r

proc isFollowing*(user: JsonNode): bool =
  for path in ["relationship_perspectives", "legacy"]:
    let v = user.obj(path).getOrDefault("following")
    if not v.isNil and v.kind == JBool and v.getBool: return true
