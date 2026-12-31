#!/bin/sh
# Runs the tests with only the command line tools installed; with Xcode, plain "swift test" works.
cd "$(dirname "$0")"
F="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
L="/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
exec swift test -Xswiftc -F"$F" -Xlinker -F"$F" -Xlinker -rpath -Xlinker "$F" -Xlinker -rpath -Xlinker "$L" "$@"
