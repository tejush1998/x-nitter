## Parses a saved HomeTimeline response the way the client does:
##   nim r tests/tparse.nim raw.json out.json
import std/[json, os]
import ../src/xclient/parse
let page = timelinePage(parseFile(paramStr(1)))
writeFile(paramStr(2), $(%*{"tweets": page.tweets, "cursor": page.cursor}))
