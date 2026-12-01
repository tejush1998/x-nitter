# xclient

The parts of twifork (a fork of the twikit Python library) that x-nitter uses, ported to Nim. X Zen's
X calls run inside the server through this package; they used to start a Python script (`scraper.py`)
for every call.

| Call | X endpoint |
|---|---|
| `homeTimeline(count, pages, seen)` | GraphQL `HomeTimeline` (For You) |
| `setLiked(tweetId, liked)` | GraphQL `FavoriteTweet` / `UnfavoriteTweet` |
| `userState(username)` | GraphQL `UserByScreenName` (includes whether you follow them) |
| `setFollowing(username, follow)` | v1.1 `friendships/create` / `destroy` |
| `verify()` | v1.1 `account/settings` |

How it maps to twifork:

- `src/xclient/curl.nim`: requests go through **libcurl-impersonate** (the library under curl_cffi), so X
  sees Chrome 124's TLS fingerprint. It's loaded at runtime; if it's missing, the server still starts and
  the four calls fail with an install hint.
- `src/xclient/transaction.nim`: the `X-Client-Transaction-Id` handshake and id generation
  (twikit/x_client_transaction). The keys are cached for 6 hours and refreshed on a 404.
- `src/xclient/parse.nim`: tweet parsing (twifork's tweet_from_data plus the old `scraper.py` output
  format). It keeps two quirks of that format for now: `links` is always empty and `promoted` always false.
- `src/xclient/consts.nim`: endpoints, bearer token and feature flags, copied from twifork.

## Setup

    brew install curl-impersonate          # macOS; on Linux use a release from lexiforest/curl-impersonate

Set `CURL_IMPERSONATE_LIB=/path/to/libcurl-impersonate.so` if it's somewhere unusual.

## Command line

    nim c -d:release -o:xclient/bin/xclient xclient/src/xclient.nim
    xclient/bin/xclient --pages 1                # one page of the For You timeline, as JSON
    xclient/bin/xclient --following nasa
    xclient/bin/xclient sessions                 # writes sessions.jsonl (replaces make_sessions.mjs)

The CLI reads `AUTH_TOKEN` and `CT0` from the environment (or `--cookies cookies.json`). The server
doesn't need it: it compiles the package in.

## Tests

    nim r xclient/tests/ttransaction.nim home.html ondemand.js   # compare with twifork on a saved page
    nim r xclient/tests/tparse.nim raw.json out.json             # parse a saved HomeTimeline response
