## Compares the ported handshake math with twifork's, on a saved x.com page and chunk:
##   nim r tests/ttransaction.nim home.html ondemand.js
import std/os
import ../src/xclient/transaction
let html = readFile(paramStr(1))
let js = readFile(paramStr(2))
echo onDemandChunkUrl(html)
let (row, rest) = keyByteIndices(js)
echo "indices ", @[row] & rest
echo "anim ", deriveKeys(html, js).animationKey
