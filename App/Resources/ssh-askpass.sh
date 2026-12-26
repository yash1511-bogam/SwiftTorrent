#!/bin/sh
# Gives SSH the password when it asks, from the pipe Swirl offers it in.
exec /bin/cat "$SWIRL_PIPE"
