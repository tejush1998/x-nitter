# Package

version       = "0.1.0"
author        = "tejush1998"
description   = "The parts of twifork x-nitter uses (home timeline, likes, follows), in Nim over libcurl-impersonate"
license       = "AGPL-3.0"
srcDir        = "src"
bin           = @["xclient"]

# Dependencies

requires "nim >= 2.0.0"
requires "nimcrypto >= 0.6.0"
# Runtime: libcurl-impersonate (brew install curl-impersonate, or a release build on Linux)
