## Minimal bindings to libcurl-impersonate (https://github.com/lexiforest/curl-impersonate),
## the curl build that presents a real browser's TLS and HTTP/2 fingerprint. It's the same
## library curl_cffi (and so twifork) uses; x.com rejects plain TLS stacks on its GraphQL API.
##
## The library is loaded at runtime on first use (std/dynlib), so a program that imports this
## module still starts when the library isn't installed; only requests fail.
##
## Requests run on a curl "multi" handle that is driven from asyncdispatch, so they don't
## block the event loop, and connections (TLS sessions, HTTP/2) are reused across requests.

import std/[asyncdispatch, dynlib, os, strutils, tables]

type
  CurlCode* = cint
  CurlEasy = pointer
  CurlMulti = pointer
  CurlSlist = pointer

  CurlMsg {.bycopy.} = object
    msg: cint
    easy: CurlEasy
    data: pointer ## union { void*; CURLcode }: the code is in the low 32 bits

  CurlError* = object of CatchableError

  WriteCb = proc (p: cstring, size, nmemb: csize_t, ud: pointer): csize_t {.cdecl.}

const
  # curl.h option numbers (LONG = 0, OBJECTPOINT = 10000, FUNCTIONPOINT = 20000)
  optUrl = 10002.cint
  optWriteData = 10001.cint
  optWriteFunction = 20011.cint
  optHeaderData = 10029.cint
  optHeaderFunction = 20079.cint
  optHttpHeader = 10023.cint
  optCopyPostFields = 10165.cint
  optPostFieldSize = 60.cint
  optPost = 47.cint
  optHttpGet = 80.cint
  optCustomRequest = 10036.cint
  optFollowLocation = 52.cint
  optTimeoutMs = 155.cint
  optConnectTimeoutMs = 156.cint
  optNoSignal = 99.cint
  optAcceptEncoding = 10102.cint
  infoResponseCode = 0x200002.cint
  curlmsgDone = 1.cint

type
  FnGlobalInit = proc (flags: clong): CurlCode {.cdecl.}
  FnEasyInit = proc (): CurlEasy {.cdecl.}
  FnEasyCleanup = proc (h: CurlEasy) {.cdecl.}
  FnEasySetopt = proc (h: CurlEasy, opt: cint): CurlCode {.cdecl, varargs.}
  FnEasyGetinfo = proc (h: CurlEasy, info: cint): CurlCode {.cdecl, varargs.}
  FnEasyStrerror = proc (code: CurlCode): cstring {.cdecl.}
  FnEasyImpersonate = proc (h: CurlEasy, target: cstring, defaultHeaders: cint): CurlCode {.cdecl.}
  FnSlistAppend = proc (list: CurlSlist, s: cstring): CurlSlist {.cdecl.}
  FnSlistFree = proc (list: CurlSlist) {.cdecl.}
  FnMultiInit = proc (): CurlMulti {.cdecl.}
  FnMultiAdd = proc (m: CurlMulti, h: CurlEasy): cint {.cdecl.}
  FnMultiRemove = proc (m: CurlMulti, h: CurlEasy): cint {.cdecl.}
  FnMultiPerform = proc (m: CurlMulti, running: ptr cint): cint {.cdecl.}
  FnMultiInfoRead = proc (m: CurlMulti, left: ptr cint): ptr CurlMsg {.cdecl.}

var
  lib: LibHandle
  globalInit: FnGlobalInit
  easyInit: FnEasyInit
  easyCleanup: FnEasyCleanup
  easySetopt: FnEasySetopt
  easyGetinfo: FnEasyGetinfo
  easyStrerror: FnEasyStrerror
  easyImpersonate: FnEasyImpersonate
  slistAppend: FnSlistAppend
  slistFree: FnSlistFree
  multiInit: FnMultiInit
  multiAdd: FnMultiAdd
  multiRemove: FnMultiRemove
  multiPerform: FnMultiPerform
  multiInfoRead: FnMultiInfoRead
  multi: CurlMulti
  finished: Table[CurlEasy, CurlCode]

proc candidates(): seq[string] =
  let env = getEnv("CURL_IMPERSONATE_LIB")
  if env.len > 0: result.add env
  when defined(macosx):
    result.add ["libcurl-impersonate.4.dylib", "libcurl-impersonate.dylib",
      "/opt/homebrew/opt/curl-impersonate/lib/libcurl-impersonate.4.dylib",
      "/usr/local/opt/curl-impersonate/lib/libcurl-impersonate.4.dylib"]
  else:
    result.add ["libcurl-impersonate.so.4", "libcurl-impersonate.so",
      "/usr/local/lib/libcurl-impersonate.so.4", "/usr/lib/libcurl-impersonate.so.4"]

proc load() =
  if lib != nil: return
  for path in candidates():
    lib = loadLib(path)
    if lib != nil: break
  if lib == nil:
    raise newException(CurlError,
      "libcurl-impersonate not found (brew install curl-impersonate, or set " &
      "CURL_IMPERSONATE_LIB to the library's path)")
  proc sym(T: typedesc, name: string): T =
    let p = lib.symAddr(name)
    if p == nil: raise newException(CurlError, "libcurl-impersonate lacks " & name)
    cast[T](p)
  globalInit = sym(FnGlobalInit, "curl_global_init")
  easyInit = sym(FnEasyInit, "curl_easy_init")
  easyCleanup = sym(FnEasyCleanup, "curl_easy_cleanup")
  easySetopt = sym(FnEasySetopt, "curl_easy_setopt")
  easyGetinfo = sym(FnEasyGetinfo, "curl_easy_getinfo")
  easyStrerror = sym(FnEasyStrerror, "curl_easy_strerror")
  easyImpersonate = sym(FnEasyImpersonate, "curl_easy_impersonate")
  slistAppend = sym(FnSlistAppend, "curl_slist_append")
  slistFree = sym(FnSlistFree, "curl_slist_free_all")
  multiInit = sym(FnMultiInit, "curl_multi_init")
  multiAdd = sym(FnMultiAdd, "curl_multi_add_handle")
  multiRemove = sym(FnMultiRemove, "curl_multi_remove_handle")
  multiPerform = sym(FnMultiPerform, "curl_multi_perform")
  multiInfoRead = sym(FnMultiInfoRead, "curl_multi_info_read")
  discard globalInit(3) # CURL_GLOBAL_DEFAULT
  multi = multiInit()

proc available*(): bool =
  ## Whether libcurl-impersonate can be loaded on this machine.
  try:
    load()
    true
  except CurlError:
    false

type
  Response* = object
    status*: int
    body*: string
    headers*: seq[(string, string)] ## lowercased names, in order received

  Sink = ref object
    body: string
    headerLines: seq[string]

proc onWrite(p: cstring, size, nmemb: csize_t, ud: pointer): csize_t {.cdecl.} =
  let n = int(size * nmemb)
  let sink = cast[Sink](ud)
  if n > 0:
    let start = sink.body.len
    sink.body.setLen(start + n)
    copyMem(addr sink.body[start], p, n)
  csize_t(n)

proc onHeader(p: cstring, size, nmemb: csize_t, ud: pointer): csize_t {.cdecl.} =
  let n = int(size * nmemb)
  let sink = cast[Sink](ud)
  var line = newString(n)
  if n > 0: copyMem(addr line[0], p, n)
  # a new status line (redirect, 100-continue) starts a fresh header block
  if line.startsWith("HTTP/"): sink.headerLines.setLen(0)
  else: sink.headerLines.add line.strip(leading = false)
  csize_t(n)

proc check(code: CurlCode, what: string) =
  if code != 0:
    raise newException(CurlError, what & ": " & $easyStrerror(code))

proc request*(meth, url: string, headers: seq[(string, string)] = @[],
    body = "", impersonate = "chrome124", timeoutMs = 30000,
    followRedirects = false): Future[Response] {.async.} =
  ## One HTTP request through libcurl-impersonate. `headers` are sent on top of the
  ## browser's own default headers (a header with the same name replaces the default).
  load()
  let h = easyInit()
  if h == nil: raise newException(CurlError, "curl_easy_init failed")
  var list: CurlSlist = nil
  let sink = Sink()
  GC_ref(sink)
  try:
    check easyImpersonate(h, impersonate.cstring, 1), "impersonate " & impersonate
    check easySetopt(h, optUrl, url.cstring), "url"
    # Sends Chrome's Accept-Encoding and makes curl decode the body (the library call
    # doesn't turn this on; the curl_chrome* wrapper scripts do it with --compressed).
    check easySetopt(h, optAcceptEncoding, cstring"gzip, deflate, br, zstd"), "encoding"
    check easySetopt(h, optNoSignal, clong(1)), "nosignal"
    check easySetopt(h, optTimeoutMs, clong(timeoutMs)), "timeout"
    check easySetopt(h, optConnectTimeoutMs, clong(min(timeoutMs, 15000))), "connect timeout"
    check easySetopt(h, optFollowLocation, clong(if followRedirects: 1 else: 0)), "follow"
    check easySetopt(h, optWriteFunction, cast[WriteCb](onWrite)), "write fn"
    check easySetopt(h, optWriteData, cast[pointer](sink)), "write data"
    check easySetopt(h, optHeaderFunction, cast[WriteCb](onHeader)), "header fn"
    check easySetopt(h, optHeaderData, cast[pointer](sink)), "header data"
    for (k, v) in headers:
      list = slistAppend(list, cstring(k & ": " & v))
    if list != nil:
      check easySetopt(h, optHttpHeader, list), "headers"
    case meth.toUpperAscii
    of "GET": check easySetopt(h, optHttpGet, clong(1)), "get"
    of "POST":
      check easySetopt(h, optPost, clong(1)), "post"
      check easySetopt(h, optPostFieldSize, clong(body.len)), "post size"
      check easySetopt(h, optCopyPostFields, body.cstring), "post body"
    else:
      check easySetopt(h, optCustomRequest, meth.cstring), "method"
      if body.len > 0:
        check easySetopt(h, optPostFieldSize, clong(body.len)), "body size"
        check easySetopt(h, optCopyPostFields, body.cstring), "body"

    if multiAdd(multi, h) != 0: raise newException(CurlError, "curl_multi_add_handle failed")
    var code: CurlCode
    while true:
      var running: cint
      discard multiPerform(multi, addr running)
      var left: cint
      while true:
        let msg = multiInfoRead(multi, addr left)
        if msg == nil: break
        if msg.msg == curlmsgDone:
          finished[msg.easy] = CurlCode(cast[uint](msg.data) and 0xffffffff'u)
      if finished.hasKey(h):
        code = finished[h]
        finished.del(h)
        break
      await sleepAsync(2)
    discard multiRemove(multi, h)
    check code, meth & " " & url

    var status: clong
    discard easyGetinfo(h, infoResponseCode, addr status)
    result.status = int(status)
    result.body = move sink.body
    for line in sink.headerLines:
      let i = line.find(':')
      if i > 0:
        result.headers.add (line[0 ..< i].strip.toLowerAscii, line[i + 1 .. ^1].strip)
  finally:
    if list != nil: slistFree(list)
    easyCleanup(h)
    GC_unref(sink)
