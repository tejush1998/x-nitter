import std/[asyncdispatch, base64, httpclient, random, strutils, sequtils, times]
import nimcrypto
import experimental/parser/tid

randomize()

const defaultKeyword = "obfiowerehiring";
const pairsUrl =
  "https://raw.githubusercontent.com/fa0311/x-client-transaction-id-pair-dict/refs/heads/main/pair.json";

var
  cachedPairs: seq[TidPair] = @[]
  lastCached = 0
  # refresh every hour
  ttlSec = 60 * 60

proc getPair(): Future[TidPair] {.async.} =
  if cachedPairs.len == 0 or int(epochTime()) - lastCached > ttlSec:
    let client = newAsyncHttpClient()
    defer: client.close()

    # Bounded, so a slow GitHub can't stall the page that triggers the hourly
    # refresh; on failure the previous pairs stay in use until the next try.
    let started = epochTime()
    try:
      let respFut = client.get(pairsUrl)
      if await withTimeout(respFut, 5000):
        let resp = respFut.read()
        let bodyFut = resp.body
        if resp.status == $Http200 and await withTimeout(bodyFut, 5000):
          cachedPairs = parseTidPairs(bodyFut.read())
          lastCached = int(epochTime())
      if lastCached < int(started):
        echo "[tid] couldn't refresh transaction-id pairs from GitHub within 5s",
          (if cachedPairs.len > 0: "; keeping the old ones" else: "")
        if cachedPairs.len > 0: lastCached = int(epochTime()) - ttlSec + 300  # retry in 5 min
    except CatchableError as e:
      echo "[tid] pair refresh failed: ", e.msg
      if cachedPairs.len > 0: lastCached = int(epochTime()) - ttlSec + 300

  if cachedPairs.len == 0:
    raise newException(ValueError, "Failed to fetch x-client-transaction-id pairs")

  return sample(cachedPairs)

proc encodeSha256(text: string): array[32, byte] =
  let
    data = cast[ptr byte](addr text[0])
    dataLen = uint(len(text))
    digest = sha256.digest(data, dataLen)
  return digest.data

proc encodeBase64[T](data: T): string =
  return encode(data).replace("=", "")

proc decodeBase64(data: string): seq[byte] =
  return cast[seq[byte]](decode(data))

proc genTid*(path: string): Future[string] {.async.} =
  let 
    pair = await getPair()

    timeNow = int(epochTime() - 1682924400)
    timeNowBytes = @[
      byte(timeNow and 0xff),
      byte((timeNow shr 8) and 0xff),
      byte((timeNow shr 16) and 0xff),
      byte((timeNow shr 24) and 0xff)
    ]

    data = "GET!" & path & "!" & $timeNow & defaultKeyword & pair.animationKey
    hashBytes = encodeSha256(data)
    keyBytes = decodeBase64(pair.verification)
    bytesArr = keyBytes & timeNowBytes & hashBytes[0 ..< 16] & @[3'u8]
    randomNum = byte(rand(256))
    tid = @[randomNum] & bytesArr.mapIt(it xor randomNum)

  return encodeBase64(tid)
