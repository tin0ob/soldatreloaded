#!/usr/bin/env bash
# The netcode's scenes on a ping of 150 (tests/netlab/strips_test.odin), and the maps' polygons'
# (tests/netlab/polygons_test.odin), each drawn as one picture of its key frames:
# docs/netcode-strips/<scene>.png, to be committed.
#
#   scripts/netcode-strips.sh                  run them all and draw them
#   scripts/netcode-strips.sh race_02_gun ...     those alone
#   scripts/netcode-strips.sh --keep           and keep them as the "before" of the next runs,
#                                              which then draw <scene>_compare.png too
#
# What they measured is in results.txt beside them, and what changed since the kept ones is said
# at the end. The runs themselves and the _compare pictures are in build/netlab/strips, which git
# leaves out. Drawing needs a display, though nothing shows on it, and ImageMagick makes the
# pictures small.
set -euo pipefail
cd "$(dirname "$0")/.."

pictures=docs/netcode-strips
out=build/netlab/strips # the runs, and the pictures as they are drawn
before=build/netlab/strips-before
keep=
scenes=()
for arg in "$@"; do
	case "$arg" in
	--keep) keep=1 ;;
	--commit) ;; # what it asked for is now always done
	-*) sed -n '2,14s/^# \{0,1\}//p' "$0"; exit 1 ;;
	*) scenes+=("$arg") ;;
	esac
done
all=
if [ ${#scenes[@]} = 0 ]; then
	all=1
	mapfile -t scenes < <(sed -n '/^@(test)/{n;s/^\([a-z0-9_]*\) ::.*/\1/p}' tests/netlab/strips_test.odin tests/netlab/polygons_test.odin)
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

# 256 colours and no date in them, so the same scene is the same file. Drawn of every scene, those
# no longer there go; of some, only theirs change.
mkdir -p "$pictures"
[ -z "$all" ] || rm -f "$pictures"/*.png
if command -v magick > /dev/null; then
	for scene in "${scenes[@]}"; do
		magick "$out/$scene.png" +dither -colors 256 -strip -define png:exclude-chunks=date,time \
			-define png:compression-level=9 "PNG8:$pictures/$scene.png" && rm "$out/$scene.png" &
	done
	wait
	for scene in "${scenes[@]}"; do
		[ ! -e "$out/$scene.png" ] || { echo "$out/$scene.png could not be made small"; exit 1; }
	done
else
	for scene in "${scenes[@]}"; do mv "$out/$scene.png" "$pictures/"; done
	echo "without ImageMagick the pictures are as they were drawn: too big to commit"
fi
if [ -n "$all" ] || [ ! -e "$pictures/results.txt" ]; then
	cp "$out/results.txt" "$pictures/results.txt"
else # these scenes' lines in place of their old ones, a new scene's at the end
	awk '
		/^[^ ]/ { scene = $0 }
		NR == FNR { new[scene] = new[scene] $0 "\n"; if (/^[^ ]/) order[++n] = scene; next }
		!(scene in new) { print; next }
		/^[^ ]/ { printf "%s", new[scene]; done[scene] = 1 }
		END { for (i = 1; i <= n; i++) if (!(order[i] in done)) printf "%s", new[order[i]] }
	' "$out/results.txt" "$pictures/results.txt" > "$out/results.all"
	mv "$out/results.all" "$pictures/results.txt"
fi
echo "in $pictures"
