#!/bin/sh
# Development helper: build, replace /Applications/DeskLink.app and start it in the background.
set -e
cd "$(dirname "$0")"
./build-app.sh | tail -1
pkill -x DeskLink || true; sleep 0.5
ditto build/DeskLink.app /Applications/DeskLink.app
open -g /Applications/DeskLink.app
