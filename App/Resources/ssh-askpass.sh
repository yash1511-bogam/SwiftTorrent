#!/bin/sh
# Gives SSH the password when it asks, from the pipe SwiftTorrent offers it in.
exec /bin/cat "$SWIFTTORRENT_PIPE"
