#!/usr/bin/env bash
# The netplay (apps/netplay): a game on this machine against neural bots, everyone on a
# simulated line of their own. Builds it, the game and the netview (for the moments marked in
# it), and opens it; what follows goes to
# it (-start to start at once).
#
#   scripts/netplay.sh
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p build
# two builds of one program at once spoil each other's files, and fail to link
if command -v flock >/dev/null; then
	exec 9>build/netplay.lock
	flock -n 9 || { echo "another netplay.sh is building: waiting for it"; flock 9; }
fi
if [ ! -f build/clipmp4/libclipmp4.a ]; then
	echo "building the clips' library, this once..."
	scripts/build-clipmp4.sh >/dev/null
fi
flags="-L$PWD/build/clipmp4"
[ "$(uname -s)" = Darwin ] || flags="$flags -Wl,--allow-multiple-definition"
# One after the other, so Ctrl-C stops them. Not optimised, which takes over a minute: right for
# a few bots, but with fifteen the server falls behind and the pings go far over what is set
# (then build the netplay with -o:speed).
echo "building the game..."
odin build apps/client -ignore-warnings -out:build/client "-extra-linker-flags:$flags"
echo "building the netplay..."
odin build apps/netplay -out:build/netplay
echo "building the netview..."
odin build apps/netview -out:build/netview
echo "opening it"
exec build/netplay "$@" 9>&-
