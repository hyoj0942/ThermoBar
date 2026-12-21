#!/bin/zsh
# swift test with Command Line Tools only: point the compiler and loader at CLT's Testing.framework.
set -euo pipefail
cd ${0:A:h:h}
FW=/Library/Developer/CommandLineTools/Library/Developer/Frameworks
LIB=/Library/Developer/CommandLineTools/Library/Developer/usr/lib
if [[ -d /Applications/Xcode.app ]]; then exec swift test "$@"; fi
exec swift test -Xswiftc -F -Xswiftc $FW -Xlinker -F -Xlinker $FW \
  -Xlinker -rpath -Xlinker $FW -Xlinker -rpath -Xlinker $LIB "$@"
