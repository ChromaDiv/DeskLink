#!/bin/sh
# Development helper: copies the host side to a computer and installs it. ./deploy.sh my-pc
set -e
cd "$(dirname "$0")"
tar cf - desklink desklink-stream.c wayland.c install.sh test-client.py test-wayland.py | ssh "$1" 'mkdir -p ~/.local/share/desklink && cd ~/.local/share/desklink && tar xf - && sh install.sh'
