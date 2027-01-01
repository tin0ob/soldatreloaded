#!/usr/bin/env bash
# The netcode's scenes on a ping of 150 (tests/netlab/strips_test.odin), each drawn as one
# picture of its key frames: build/netlab/strips/<scene>.png.
#
#   scripts/netcode-strips.sh                  run them all and draw them
#   scripts/netcode-strips.sh race_02_gun ...     those alone
#   scripts/netcode-strips.sh --keep           and keep them as the "before" of the next runs,
#                                              which then draw <scene>_compare.png too
#   scripts/netcode-strips.sh --commit         and put them in docs/netcode-strips, to be
#                                              committed (needs ImageMagick, to make them small)
#
# What they measured is in build/netlab/strips/results.txt, and what changed since the kept
# ones is said at the end. Drawing needs a display, though nothing shows on it.
set -euo pipefail
cd "$(dirname "$0")/.."

out=build/netlab/strips
before=build/netlab/strips-before
keep=
committed=
scenes=()
for arg in "$@"; do
	case "$arg" in
	--keep) keep=1 ;;
	--commit) committed=docs/netcode-strips ;;
	-*) sed -n '2,14s/^# \{0,1\}//p' "$0"; exit 1 ;;
	*) scenes+=("$arg") ;;
	esac
done
all=
if [ ${#scenes[@]} = 0 ]; then
	all=1
	mapfile -t scenes < <(sed -n '/^@(test)/{n;s/^\([a-z0-9_]*\) ::.*/\1/p}' tests/netlab/strips_test.odin)
fi

mkdir -p build "$out"
rm -f "$out"/*.strip "$out"/*.events "$out"/*.nettrace "$out"/*.png "$out"/results.txt
names=$(printf 'netlab_test.%s,' "${scenes[@]}")
odin test tests/netlab -define:NETLAB_STRIPS=true -define:ODIN_TEST_NAMES="${names%,}" -out:build/netlab-strips-test
odin build apps/netview -out:build/netview
for scene in "${scenes[@]}"; do
	echo "$scene"
	sed -n 's/^found\t\([a-z]*\)\t/  \1\t/p' "$out/$scene.strip"
done > "$out/results.txt"

if [ -n "$keep" ]; then
	build/netview -strips:"$out"
	mkdir -p "$before"
	rm -f "$before"/*.png "$before"/results.txt
	cp "$out"/*.png "$out"/results.txt "$before"/
	echo "kept in $before"
elif [ -d "$before" ]; then
	build/netview -strips:"$out" -before:"$before"
	echo "since the kept ones:"
	diff -U1 "$before/results.txt" "$out/results.txt" | tail -n +3 || true
else
	build/netview -strips:"$out"
fi
grep -c '^  bad' "$out/results.txt" | sed 's/$/ measures are bad/' || true

# To commit: 256 colours and no date in them, so the same scene is the same file. Drawn of
# every scene, those no longer there go; of some, only theirs change.
if [ -n "$committed" ]; then
	mkdir -p "$committed"
	[ -z "$all" ] || rm -f "$committed"/*.png
	for scene in "${scenes[@]}"; do
		magick "$out/$scene.png" +dither -colors 256 -strip -define png:exclude-chunks=date,time \
			-define png:compression-level=9 "PNG8:$committed/$scene.png" &
	done
	wait
	[ -z "$all" ] || cp "$out/results.txt" "$committed/results.txt"
	echo "in $committed"
fi
