#!/bin/sh
# The Azahar core's gate.
#
# Written against ~/chimera/docs/gates.md, and the ways a gate has already been
# watched to go green on a broken thing:
#
#   * a DEAD machine finishes instantly and every digest agrees with itself,
#     so the machine legs assert the picture is alive first;
#   * an END-STATE digest misses a machine that ran differently and arrived
#     at the same place, so flavors are compared as a per-frame digest STREAM;
#   * a guest build that failed was silently packaged as the PREVIOUS binary,
#     so the package leg checks core.wbx is newer than its sources;
#   * a comparison that cannot fail proves nothing, so every leg that says
#     "the same" or "it reached the machine" runs a negative control beside it.
#
# The machine legs need games, which cannot ship: put decrypted dumps (or links
# to them) in tests/roms-local, or point AZAHAR_ROMS at a folder holding them.
# One program needs no game: tests/homebrew, built with devkitARM (DEVKITARM)
# or named by AZAHAR_HOMEBREW, goes through the same machine legs, and is what
# CI runs.
# The names the legs look for: darkwitch.cci, drancia.cci, cars2.3ds,
# mlss.3ds, aikatsu.3ds. A game that is not there is SKIPPED, visibly; a gate that ran no
# machine at all still proves the build and the declarations.
#
# Usage: ./run-gate.sh [-r <chimera root>] [-m <minibox dir>] [-q]
#        -q: skip the rebuild (the binaries in build/ and waterbox/bin are used)
set -eu
# a refusal's arguments follow its key, each after a unit separator (0x1F);
# sh has no $'\x1f', so printf makes it
us="$(printf '\037')"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
chimera_root="${CHIMERA_ROOT:-$HOME/chimera}"
mb="${MINIBOX_DIR:-$chimera_root/extern/chimera-common-minibox}"
roms="${AZAHAR_ROMS:-$root/tests/roms-local}"
quick=0
while getopts "r:m:q" opt; do
	case "$opt" in
		r) chimera_root="$OPTARG" ;;
		m) mb="$OPTARG" ;;
		q) quick=1 ;;
		*) exit 2 ;;
	esac
done

work="$root/build/gate"
# A game runs only in a project (Chimera, 2026-10-26): crun_game <package>
# <game> <movie> [chimera-run's options] makes one of the game and the movie,
# with any --settings and --firmware given, and runs it with the rest.
crun_quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }
crun_game() {
	cg_pkg="$1" cg_game="$2" cg_movie="$3" cg_made=""
	shift 3
	cg_n=$#
	while [ "$cg_n" -gt 0 ]; do
		case "$1" in
			--settings) cg_made="$cg_made --settings $(crun_quote "$2")"; shift 2; cg_n=$((cg_n - 2)); continue ;;
			--settings=*) cg_made="$cg_made --settings $(crun_quote "${1#--settings=}")"; shift; cg_n=$((cg_n - 1)); continue ;;
			--firmware) cg_made="$cg_made --firmware $(crun_quote "$2")"; set -- "$@" "$1" "$2"; shift 2; cg_n=$((cg_n - 2)); continue ;;
			--firmware=*) cg_made="$cg_made --firmware $(crun_quote "${1#--firmware=}")"; set -- "$@" "$1"; shift; cg_n=$((cg_n - 1)); continue ;;
		esac
		set -- "$@" "$1"; shift; cg_n=$((cg_n - 1))
	done
	cg_dir="$(mktemp -d "$work/project.XXXXXX")"
	eval "\"\$run\" --new-project \"\$cg_dir/game.chimeraProject\" \"\$cg_pkg\" \"\$cg_game\" \"\$cg_movie\" $cg_made" \
		> "$cg_dir/make.log" 2>&1 || { echo "chimera-run: no project made: $(tail -1 "$cg_dir/make.log")" >&2; return 2; }
	"$run" --project "$cg_dir/game.chimeraProject" "$cg_pkg" --files "$(dirname "$cg_game")" "$@"
}
rm -rf "$work"; mkdir -p "$work"
native="$here/obj-native/run-native"
wbxrun="$here/bin/run-wbx"
core="$here/bin/core.wbx"
run="$chimera_root/build/meson-linux/chimera-run"
pkg="$root/build/package/azahar.chimeraCore"

pass=0; fail=0; skip=0
report() {
	case "$1" in
		PASS) pass=$((pass+1)) ;;
		FAIL) fail=$((fail+1)) ;;
		SKIP) skip=$((skip+1)) ;;
	esac
	printf '%-6s %-52s %s\n' "$1" "$2" "${3:-}"
}
finish() {
	printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
	[ "$pass" -eq 0 ] && { echo "NOTHING RAN"; exit 1; }
	[ "$fail" -eq 0 ] || exit 1
	exit 0
}
stream() { awk '/^frame/' "$1"; }
field() { echo "$1" | awk -v f="$2" '{for (i=1;i<=NF;i++) if ($i==f) {print $(i+1); exit}}'; }
last() { stream "$1" | tail -1; }
# alive <file>: the run reported at least one frame. A comparison of two
# streams must ask this first: two runs that both died at Init print the same
# nothing (or the same host chatter), and "the same" would then pass on a
# machine that never started - which is what the savestate legs did the day
# the sandbox's memory layout fell behind the package's (2026-10-09).
alive() { [ "$(stream "$1" | wc -l)" -ge 1 ]; }
# same <a> <b>: the two runs reported the same frames. What is compared is the
# stream and not the file: the sandbox's host says a line of its own on the
# same descriptor the first time the guest allocates invisible memory, and a
# run in two hosts says it twice.
same() { [ "$(stream "$1")" = "$(stream "$2")" ]; }

# ---------------------------------------------------------------- 1. build
if [ "$quick" -eq 0 ]; then
	if sh "$here/build-native.sh" > "$work/native.log" 2>&1 && make -C "$here" -f native.mk MB="$mb" > "$work/native-mk.log" 2>&1; then
		report PASS "the native reference and harness build"
	else
		report FAIL "the native reference and harness build" "see build/gate/native.log"
	fi
	if sh "$here/build-package.sh" -r "$chimera_root" -m "$mb" -o "$root/build/package" > "$work/package.log" 2>&1; then
		report PASS "package builds" "$(grep -o 'sha1 [0-9a-f]*' "$work/package.log")"
	else
		report FAIL "package builds" "see build/gate/package.log"
	fi
else
	report SKIP "the builds (-q)" "using what build/ and waterbox/bin hold"
fi
stale=""
for src in "$here"/azahar-driver.cpp "$here"/azahar-surfaces.cpp "$here"/wbx-entry.cpp "$here"/chimera-fs.cpp "$here"/zip-read.cpp "$here"/guest-syscalls.cpp; do
	[ "$core" -nt "$src" ] || stale="$stale $(basename "$src")"
done
if [ -f "$core" ] && [ -z "$stale" ]; then
	report PASS "core.wbx is not stale"
else
	report FAIL "core.wbx is not stale" "older than:$stale"
fi

# The declarations are what gen-config.py writes: nobody hand-edits one of the
# three files and leaves the generator (and the panel it mirrors) behind.
mkdir -p "$work/gen"
python3 "$here/gen-config.py" "$work/gen"
drift=""
for f in waterbox.config file_slots.json default_keybinds.json; do
	cmp -s "$work/gen/$f" "$here/$f" || drift="$drift $f"
done
if [ -z "$drift" ]; then
	report PASS "the declarations are gen-config.py's"
else
	report FAIL "the declarations are gen-config.py's" "differs:$drift (run waterbox/gen-config.py)"
fi

# A gamepad's sticks through the default bindings (chimera#720): Chimera hands
# a core a pad's y axes negative upwards, as SDL reads them, and the core
# takes its sticks with up positive, so each y binding multiplies by -1. The
# check works the values out as Chimera does (tests/check-pad-sticks.py) for
# each stick pushed up, down, left and right.
if sticks="$(python3 -I "$here/tests/check-pad-sticks.py" "$here" 2>&1)"; then
	report PASS "a pad's sticks reach the console as pushed" "$sticks"
else
	report FAIL "a pad's sticks reach the console as pushed" "$sticks"
fi

# No Nintendo key in the package: Azahar's built-in key blob is compiled out.
# The control: the same symbol listing names the core's own hook, so an empty
# grep means "not there", not "nm read nothing".
if grep -q -- '-DENABLE_BUILTIN_KEYBLOB=OFF' "$here/configure-flags.sh" \
	&& ! nm "$core" 2>/dev/null | grep -q 'default_keys_enc' \
	&& nm "$core" 2>/dev/null | grep -q 'Chimera_InputRead'; then
	report PASS "the core carries no key blob" "control: the core's own symbols are listed"
else
	report FAIL "the core carries no key blob"
fi

# ------------------------------------------------------------ 2. machines
# workdir <dir> <game> [settings json]: the files a project would mount
workdir() {
	d="$1"; rm -rf "$d"; mkdir -p "$d"
	ln -s "${gamedir:-$roms}/$2" "$d/$2"
	printf '{"game":["%s"]}' "$2" > "$d/slots"
	[ -n "${3:-}" ] && printf '%s' "$3" > "$d/settings"
	true
}

# the panel the core binds is the panel the package declares
panelcheck() {
	python3 - "$here/waterbox.config" "$1" <<'PY'
import json, re, sys
cfg = json.load(open(sys.argv[1]))
lines = open(sys.argv[2]).read().splitlines()
got = [re.match(r"panel \d+ '(.*)' ", l).group(1) for l in lines if l.startswith("panel ")]
axes = [l for l in lines if l.startswith("axis ")]
want = cfg["input"]["buttons"]
if got != want:
    sys.exit(f"core: {got}\ndeclared: {want}")
if len(axes) != len(cfg["input"]["axes"]):
    sys.exit(f"core has {len(axes)} axes, the package declares {len(cfg['input']['axes'])}")
live = sum(1 for l in lines if l.startswith("panel ") and l.endswith("active"))
print(f"{len(got)} buttons ({live} live), {len(axes)} axes")
PY
}

# The test script's own 3DS program (tests/homebrew), which needs no game and
# is what a public CI runner boots (chimera issue 260): built here with
# devkitARM when DEVKITARM is set, or taken already built from
# AZAHAR_HOMEBREW. It goes through every check below like a game.
hbdir="$work/homebrew"
mkdir -p "$hbdir"
if [ -n "${AZAHAR_HOMEBREW:-}" ] && [ -f "$AZAHAR_HOMEBREW" ]; then
	cp "$AZAHAR_HOMEBREW" "$hbdir/chimera-test.3dsx"
elif [ -n "${DEVKITARM:-}" ] && [ -x "$DEVKITARM/bin/arm-none-eabi-gcc" ]; then
	make -s -C "$root/tests/homebrew" OUT="$hbdir" > "$work/homebrew.log" 2>&1 || true
fi

ran_any=0
for game in chimera-test.3dsx darkwitch.cci drancia.cci mlss.3ds cars2.3ds; do
	name="${game%.*}"
	gamedir="$roms"
	[ "$game" = chimera-test.3dsx ] && gamedir="$hbdir"
	if [ ! -f "$gamedir/$game" ]; then
		if [ "$game" = chimera-test.3dsx ]; then
			report SKIP "$name: every machine leg" "needs devkitARM (DEVKITARM) to build tests/homebrew, or AZAHAR_HOMEBREW=<chimera-test.3dsx>$( [ -s "$work/homebrew.log" ] && echo "; the build said: $(tail -1 "$work/homebrew.log")")"
		else
			report SKIP "$name: every machine leg" "no $game in $roms"
		fi
		continue
	fi
	ran_any=1
	w="$work/$name"
	workdir "$w" "$game"

	"$wbxrun" "$core" "$w" --frames 1 --list-panel > "$work/$name.panel" 2>&1 || true
	if out="$(panelcheck "$work/$name.panel" 2>&1)"; then
		report PASS "$name: the panel is the declared one" "$out"
	else
		report FAIL "$name: the panel is the declared one" "$(echo "$out" | head -1)"
	fi

	# native == sandbox, over an exercised run, as a stream; the native run
	# twice (deterministic), and idle (the input reaches the machine - the
	# control that says the stream comparison can tell two runs apart)
	"$native" "$w" --frames 600 --report 30 --exercise > "$work/$name.n" 2>"$work/$name.ne" &
	"$native" "$w" --frames 600 --report 30 --exercise > "$work/$name.n2" 2>/dev/null &
	"$native" "$w" --frames 600 --report 30 > "$work/$name.ni" 2>/dev/null &
	MALLOC_PERTURB_=85 "$native" "$w" --frames 600 --report 30 --exercise > "$work/$name.nh" 2>/dev/null &
	"$wbxrun" "$core" "$w" --frames 600 --report 30 --exercise > "$work/$name.w" 2>"$work/$name.we" &
	wait
	pics="$(stream "$work/$name.n" | awk '{print $7}' | sort -u | wc -l)"
	if [ "$(stream "$work/$name.n" | wc -l)" -ne 20 ] || [ "$pics" -lt 3 ]; then
		report FAIL "$name: the machine is alive" "$(stream "$work/$name.n" | wc -l) reports, $pics distinct pictures"
	else
		report PASS "$name: the machine is alive" "$pics distinct pictures in 600 frames"
	fi
	if alive "$work/$name.n" && same "$work/$name.n" "$work/$name.n2"; then
		report PASS "$name: native is deterministic (600 frames)"
	else
		report FAIL "$name: native is deterministic (600 frames)"
	fi
	# the machine never reads the host's heap: glibc fills every fresh block
	# with a pattern under MALLOC_PERTURB_, and an emulator that copies an
	# uninitialised host byte into the guest digests differently (patch 0013
	# was found this way: Cars 2 differed from frame 27)
	if alive "$work/$name.nh" && same "$work/$name.n" "$work/$name.nh"; then
		report PASS "$name: nothing the host's heap held reaches the machine"
	else
		report FAIL "$name: nothing the host's heap held reaches the machine" \
			"first difference: $(diff "$work/$name.n" "$work/$name.nh" 2>&1 | awk 'NR==2' | cut -c1-60)"
	fi
	if alive "$work/$name.n" && same "$work/$name.n" "$work/$name.w"; then
		report PASS "$name: native == sandbox (600 frames, exercised)"
	else
		report FAIL "$name: native == sandbox (600 frames, exercised)" \
			"first difference: $(diff "$work/$name.n" "$work/$name.w" 2>&1 | awk 'NR==2' | cut -c1-60)"
	fi
	if alive "$work/$name.ni" && alive "$work/$name.n" && ! same "$work/$name.ni" "$work/$name.n"; then
		report PASS "$name: the input reaches the machine" "negative control: an idle run digests differently"
	else
		report FAIL "$name: the input reaches the machine" "an exercised run digests like an idle one"
	fi

	# lag: both directions in one run - the frames before the game has its
	# controls mapped are lag, and once it reads them some frames are not
	first="$(stream "$work/$name.n" | head -1)"; end="$(last "$work/$name.n")"
	lag0="$(field "$first" lag)"; lagN="$(field "$end" lag)"
	if [ -n "$lag0" ] && [ "$lag0" -gt 0 ] && [ "$lagN" -lt 600 ]; then
		report PASS "$name: lag frames are counted" "$lag0 of the first 30 (booting), $lagN of 600"
	else
		report FAIL "$name: lag frames are counted" "first 30: $lag0, all 600: $lagN"
	fi

	# savestates: around every frame, and into a new host. The exercised
	# stream above is the reference; the controls are the input leg's.
	"$wbxrun" "$core" "$w" --frames 300 --report 30 --exercise > "$work/$name.p" 2>/dev/null &
	"$wbxrun" "$core" "$w" --frames 300 --report 30 --exercise --rerecord > "$work/$name.r" 2>"$work/$name.re" &
	"$wbxrun" "$core" "$w" --frames 300 --report 30 --exercise --session > "$work/$name.s" 2>/dev/null &
	wait
	if alive "$work/$name.p" && same "$work/$name.p" "$work/$name.r"; then
		report PASS "$name: save+load around every frame changes nothing" "$(grep -o 'stateBytes=[0-9]*' "$work/$name.re")"
	else
		report FAIL "$name: save+load around every frame changes nothing"
	fi
	if alive "$work/$name.p" && same "$work/$name.p" "$work/$name.s"; then
		report PASS "$name: a state reopens in a new host"
	else
		report FAIL "$name: a state reopens in a new host"
	fi
done
gamedir="$roms"

# ------------------------------------------ 3. input, touch, save data (Drancia)
# Drancia Saga's title menu reads the D-pad and the touch screen: at frame
# 700 the menu is up. Down moves the cursor; a touch of the bottom screen
# reaches the machine; the SAME touch on the top screen - outside the touch
# panel - must reach nothing (the negative control, and the rule the Touch
# axes declare).
if [ -f "$roms/drancia.cci" ]; then
	w="$work/drancia"
	"$native" "$w" --frames 760 --report 760 > "$work/in.idle" 2>/dev/null &
	"$native" "$w" --frames 760 --report 760 --press 5:700:6 > "$work/in.down" 2>/dev/null &
	"$native" "$w" --frames 760 --report 760 --press 14:700:6 --axis 4:32768:700:6 --axis 5:45466:700:6 > "$work/in.touch" 2>/dev/null &
	"$native" "$w" --frames 760 --report 760 --press 14:700:6 --axis 4:32768:700:6 --axis 5:16384:700:6 > "$work/in.touchtop" 2>/dev/null &
	wait
	idle="$(last "$work/in.idle")"
	if [ -n "$idle" ] && [ "$(field "$idle" vid)" != "" ] && \
		[ "$(field "$(last "$work/in.down")" 400x480)" != "$(field "$idle" 400x480)" ]; then
		report PASS "drancia: Down moves the menu cursor" "the picture changes, against an idle run"
	else
		report FAIL "drancia: Down moves the menu cursor"
	fi
	if [ "$(field "$(last "$work/in.touch")" ram)" != "$(field "$idle" ram)" ] && \
		[ "$(last "$work/in.touchtop")" = "$idle" ]; then
		report PASS "drancia: a touch reaches the machine" "on the bottom screen it does; on the top screen it is nothing"
	else
		report FAIL "drancia: a touch reaches the machine" \
			"bottom: $(field "$(last "$work/in.touch")" ram) top: $(field "$(last "$work/in.touchtop")" ram) idle: $(field "$idle" ram)"
	fi

	# save data: what the game writes comes out; that zip goes back in and
	# comes out the same; the machine that starts from it is not the one that
	# starts from nothing; and a file that is not a save zip is refused
	rm -rf "$work/sd1" "$work/sd2"
	"$native" "$w" --frames 400 --report 400 --savedata-out "$work/sd1" > /dev/null 2>&1 || true
	n1="$(find "$work/sd1" -type f 2>/dev/null | wc -l)"
	(cd "$work/sd1" && python3 -c "
import os, zipfile
with zipfile.ZipFile('$work/save.zip', 'w', zipfile.ZIP_DEFLATED) as z:
    for r, d, fs in sorted(os.walk('sdmc')):
        for f in sorted(fs):
            z.write(os.path.join(r, f))
") 2>/dev/null || true
	ws="$work/drancia-save"
	workdir "$ws" drancia.cci
	cp "$work/save.zip" "$ws/save.zip" 2>/dev/null || true
	printf '{"game":["drancia.cci"],"savedata":["save.zip"]}' > "$ws/slots"
	"$native" "$ws" --frames 1 --report 1 --savedata-out "$work/sd2" > /dev/null 2>&1 || true
	if [ "$n1" -gt 0 ] && diff -r "$work/sd1" "$work/sd2" > /dev/null 2>&1; then
		report PASS "drancia: save data goes out and back in unchanged" "$n1 files under sdmc/"
	else
		report FAIL "drancia: save data goes out and back in unchanged" "$n1 files out"
	fi
	"$native" "$ws" --frames 120 --report 120 > "$work/sv.with" 2>/dev/null || true
	"$native" "$w" --frames 120 --report 120 > "$work/sv.without" 2>/dev/null || true
	if alive "$work/sv.with" && alive "$work/sv.without" && [ "$(field "$(last "$work/sv.with")" ram)" != "$(field "$(last "$work/sv.without")" ram)" ]; then
		report PASS "drancia: the game starts from its save data" "against the same boot without it"
	else
		report FAIL "drancia: the game starts from its save data"
	fi
	printf 'not a zip' > "$ws/save.zip"
	if "$native" "$ws" --frames 1 --report 1 > "$work/sv.bad" 2>&1; then
		report FAIL "drancia: a file that is not a save zip is refused" "it booted"
	elif grep -q "error.save_not_zip" "$work/sv.bad"; then
		report PASS "drancia: a file that is not a save zip is refused" "$(grep -o 'error.save_not_zip.*' "$work/sv.bad" | head -1)"
	else
		report FAIL "drancia: a file that is not a save zip is refused" "$(tail -1 "$work/sv.bad")"
	fi

	# settings that are the machine: the clock at power-on changes what the
	# console computes; the default spelled out changes nothing (control)
	printf '{"rtc_start":946684800}' > "$w/settings"
	"$native" "$w" --frames 120 --report 120 > "$work/rtc.default" 2>/dev/null || true
	printf '{"rtc_start":1262304000}' > "$w/settings"
	"$native" "$w" --frames 120 --report 120 > "$work/rtc.2010" 2>/dev/null || true
	rm -f "$w/settings"
	if [ "$(last "$work/rtc.default")" = "$(last "$work/sv.without")" ] && \
		[ "$(field "$(last "$work/rtc.2010")" ram)" != "$(field "$(last "$work/sv.without")" ram)" ]; then
		report PASS "drancia: the clock at power-on is part of the machine" "2010 differs; the default spelled out does not"
	else
		report FAIL "drancia: the clock at power-on is part of the machine"
	fi
	# the model: an old 3DS has no ZL, ZR or C-Stick
	printf '{"model":"old3ds"}' > "$w/settings"
	"$native" "$w" --frames 1 --report 1 --list-panel > "$work/old.panel" 2>/dev/null || true
	rm -f "$w/settings"
	if grep -q "panel 12 'ZL' -" "$work/old.panel" && grep -q "axis 2 -" "$work/old.panel" && \
		grep -q "panel 12 'ZL' active" "$work/drancia.panel"; then
		report PASS "drancia: an old 3DS has no ZL, ZR or C-Stick" "a New 3DS has them"
	else
		report FAIL "drancia: an old 3DS has no ZL, ZR or C-Stick"
	fi
else
	report SKIP "drancia: input, touch, save data and settings legs" "no drancia.cci in $roms"
fi

# ------------------------------------------------ 3c. .cia files are installed
# A .cia is installed on the machine's SD card when it starts, as Azahar does,
# and the game starts from there; more .cia files (downloadable content, an
# update) go in a slot of their own. No .cia of a game is ours to keep, so
# this leg makes its own from drancia.cci: a decrypted installable of the same
# program (tests/cia/make-test-cia.py --ncsd), and the content and the update
# are made up. Retail .cia files carry encrypted content, which Azahar's
# installer refuses; that refusal is checked with a made-up one too.
if [ -f "$roms/drancia.cci" ] && [ -x "$native" ]; then
	mk="$root/tests/cia/make-test-cia.py"
	c="$work/cia"; rm -rf "$c"; mkdir -p "$c"
	python3 -I "$mk" "$c/drancia.cia" --ncsd "$roms/drancia.cci" > /dev/null
	python3 -I "$mk" "$c/dlc.cia" --title-id 0004008C0016E000 > /dev/null
	python3 -I "$mk" "$c/update.cia" --title-id 0004000E0016E000 --version 2 > /dev/null
	python3 -I "$mk" "$c/encrypted.cia" --title-id 0004000000123400 --encrypted > /dev/null
	printf 'not a cia' > "$c/bad.cia"
	ciadir() { # ciadir <dir> <slots json> <file>...
		cd_="$1"; cs_="$2"; shift 2
		rm -rf "$cd_"; mkdir -p "$cd_"
		for f_ in "$@"; do ln -s "$f_" "$cd_/$(basename "$f_")"; done
		printf '%s' "$cs_" > "$cd_/slots"
	}
	ciadir "$work/cia-game" '{"game":["drancia.cia"]}' "$c/drancia.cia"
	ciadir "$work/cia-all" '{"game":["drancia.cia"],"install":["dlc.cia","update.cia"]}' "$c/drancia.cia" "$c/dlc.cia" "$c/update.cia"
	"$native" "$work/cia-game" --frames 760 --report 760 > "$work/cia.n" 2> "$work/cia.ne" &
	"$native" "$work/cia-all" --frames 300 --report 30 --exercise > "$work/cia-all.n" 2> "$work/cia-all.ne" &
	"$native" "$work/cia-all" --frames 300 --report 30 --exercise > "$work/cia-all.n2" 2> /dev/null &
	"$wbxrun" "$core" "$work/cia-all" --frames 300 --report 30 --exercise > "$work/cia-all.w" 2> "$work/cia-all.we" &
	"$native" "$work/cia-game" --frames 760 --report 760 --savedata-out "$work/cia.sd" > /dev/null 2>&1 &
	wait
	idle="$(last "$work/in.idle")"
	# the game that starts from its .cia is the one that starts from the
	# .cci: the same picture at frame 760 (the control: the same game a
	# button press later is another picture, so the digest tells them apart)
	pic="$(field "$(last "$work/cia.n")" 400x480)"
	if [ -n "$pic" ] && [ -n "$idle" ] && [ "$pic" = "$(field "$idle" 400x480)" ] \
		&& [ "$pic" != "$(field "$(last "$work/in.down")" 400x480)" ]; then
		report PASS "cia: the game starts from its .cia" "the .cci's picture at frame 760"
	else
		report FAIL "cia: the game starts from its .cia" "$(tail -1 "$work/cia.ne")"
	fi
	if grep -q "installed dlc.cia" "$work/cia-all.ne" && grep -q "installed update.cia" "$work/cia-all.ne" \
		&& grep -q "installed drancia.cia" "$work/cia-all.ne"; then
		report PASS "cia: the game, the content and the update are installed" "in the slot's order"
	else
		report FAIL "cia: the game, the content and the update are installed" "$(tail -2 "$work/cia-all.ne" | tr '\n' ' ')"
	fi
	if alive "$work/cia-all.n" && same "$work/cia-all.n" "$work/cia-all.n2"; then
		report PASS "cia: installing is deterministic" "two native runs, 300 frames"
	else
		report FAIL "cia: installing is deterministic"
	fi
	if alive "$work/cia-all.n" && same "$work/cia-all.n" "$work/cia-all.w"; then
		report PASS "cia: native == sandbox with installs" "300 frames, exercised"
	else
		report FAIL "cia: native == sandbox with installs" "first difference: $(diff "$work/cia-all.n" "$work/cia-all.w" 2>&1 | awk 'NR==2' | cut -c1-60)"
	fi
	# the installs are not the game's save data: what Export Save Data holds
	# is what the .cci's run held (the control: the export is not empty, and
	# the same files, so a leak of the installed .app would add one)
	n2="$(find "$work/cia.sd" -type f 2>/dev/null | wc -l)"
	if [ "$n2" -gt 0 ] && [ "$n2" -eq "${n1:-0}" ] && [ -z "$(find "$work/cia.sd" -name '*.app' -o -name '*.tmd')" ]; then
		report PASS "cia: Export Save Data leaves the installed files out" "$n2 files, as the .cci's run"
	else
		report FAIL "cia: Export Save Data leaves the installed files out" "$n2 files, the .cci's run had ${n1:-?}"
	fi
	# a refusal says why, and does not boot
	refuse() { # refuse <name> <slots json> <key> <file>...
		rn_="$1"; rs_="$2"; rk_="$3"; shift 3
		ciadir "$work/cia-$rn_" "$rs_" "$@"
		if "$native" "$work/cia-$rn_" --frames 1 --report 1 > "$work/cia-$rn_.out" 2>&1; then
			report FAIL "cia: $rn_ is refused" "it booted"
		elif grep -q "$rk_" "$work/cia-$rn_.out"; then
			report PASS "cia: $rn_ is refused" "$rk_"
		else
			report FAIL "cia: $rn_ is refused" "$(tail -1 "$work/cia-$rn_.out")"
		fi
	}
	refuse notacia '{"game":["bad.cia"]}' "error.cia_install" "$c/bad.cia"
	refuse encrypted '{"game":["encrypted.cia"]}' "error.cia_install" "$c/encrypted.cia"
	refuse content-as-game '{"game":["dlc.cia"]}' "error.cia_not_game" "$c/dlc.cia"
	refuse bad-install '{"game":["drancia.cia"],"install":["bad.cia"]}' "error.cia_install" "$c/drancia.cia" "$c/bad.cia"
	refuse twice '{"game":["drancia.cia"],"install":["drancia.cia"]}' "error.cia_twice" "$c/drancia.cia"
else
	report SKIP "cia: the .cia legs" "no drancia.cci in $roms, or no native build"
fi

# ------------------------------ 3b. a save-data commit takes the console's time
# chimera#345: a game that shows a window while it saves can ask the window to
# close before it has finished opening when the commit answers at once, and
# then wait for it forever. Committing save data waits the console time the
# savedata_commit_ms setting holds (default 100 ms, patch 0016).
#
# The test program commits once before its first frame and keeps the result
# and the console ticks it waited in memory, behind the tag COMMITPROBE.
probe() {
	python3 - "$1" <<'PY'
import mmap, struct, sys
with open(sys.argv[1], "rb") as f:
    m = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    i = m.find(b"COMMITPROBE\0")
    if i < 0:
        print("none none")
    else:
        r, t = struct.unpack_from("<II", m, i + 12)
        print(f"{r:08x} {t}")
PY
}
if [ -f "$hbdir/chimera-test.3dsx" ]; then
	wc="$work/commit"
	got=""
	for ms in default 0 250; do
		rm -rf "$wc"; mkdir -p "$wc"
		cp "$hbdir/chimera-test.3dsx" "$wc/"
		printf '{"game":["chimera-test.3dsx"]}' > "$wc/slots"
		[ "$ms" = default ] || printf '{"savedata_commit_ms":%s}' "$ms" > "$wc/settings"
		"$native" "$wc" --frames 20 --report 20 --dump-domain FCRAM "$wc/fcram.bin" > "$wc/out.log" 2>&1 || true
		got="$got $ms:$( [ -f "$wc/fcram.bin" ] && probe "$wc/fcram.bin" | tr ' ' ':' )"
	done
	rm -rf "$wc"
	# 268111856 console ticks a second: 100 ms is 26811185 ticks, 250 ms is
	# 67027964; the call itself adds well under a millisecond (268111)
	if echo "$got" | python3 -c "
import sys
want = {'default': (26811185, 26811185 + 268111), '0': (0, 268111), '250': (67027964, 67027964 + 268111)}
seen = dict(w.split(':', 1) for w in sys.stdin.read().split())
for k, (lo, hi) in want.items():
    r, _, t = seen.get(k, 'none:none').partition(':')
    if r != '00000000' or not t.isdigit() or not lo <= int(t) < hi:
        sys.exit(1)
"; then
		report PASS "chimera-test: a commit takes the set console time" "setting:result:ticks$got"
	else
		report FAIL "chimera-test: a commit takes the set console time" "setting:result:ticks$got"
	fi
else
	report SKIP "chimera-test: a commit takes the set console time" "no chimera-test.3dsx (see the machine legs)"
fi

# Aikatsu! My No.1 Stage! on its first start: with the default the window
# closes, "Initialized" is answered with A, and the game goes on to its next
# screen; with commits answered at once (0) the same run stays on the
# "Initializing" window, and A does nothing there.
pic() { stream "$1" | awk -v f="$2" '$2 == f {for (i=1;i<=NF;i++) if ($i=="vid") {print $(i+2); exit}}'; }
if [ -f "$roms/aikatsu.3ds" ]; then
	for ms in default 0; do
		wa="$work/aikatsu-$ms"
		workdir "$wa" aikatsu.3ds
		[ "$ms" = default ] || printf '{"savedata_commit_ms":%s}' "$ms" > "$wa/settings"
		"$native" "$wa" --frames 2000 --report 50 --press 0:1700:6 > "$work/aikatsu.$ms" 2>&1 || true
	done
	d1="$(pic "$work/aikatsu.default" 1650)"; d2="$(pic "$work/aikatsu.default" 2000)"
	z1="$(pic "$work/aikatsu.0" 1650)"; z2="$(pic "$work/aikatsu.0" 2000)"
	if [ -n "$d1" ] && [ -n "$z1" ] && [ "$d1" != "$d2" ] && [ "$z1" = "$z2" ] && [ "$d1" != "$z1" ]; then
		report PASS "aikatsu: the first start gets past its save window" "default: $d1 -> $d2 after A; commit 0: stays $z1"
	else
		report FAIL "aikatsu: the first start gets past its save window" "default: $d1 -> $d2; commit 0: $z1 -> $z2"
	fi
else
	report SKIP "aikatsu: the first start gets past its save window" "no aikatsu.3ds in $roms"
fi

# -------------------------------------------------- 4. content the core refuses
# Cars 2's dump says "encrypted" in its NCCH header but holds plaintext; it
# boots above. A dump whose ExeFS really is encrypted must still be refused:
# made here from Cars 2's first 8 MiB with the ExeFS header scrambled (the
# rest of the file sparse, so its size is still a cartridge's).
if [ -f "$roms/cars2.3ds" ]; then
	wf="$work/fake"
	rm -rf "$wf"; mkdir -p "$wf"
	python3 - "$roms/cars2.3ds" "$wf/fake.3ds" <<'PY'
import os, struct, sys
src = open(sys.argv[1], 'rb').read(8 << 20)
off = struct.unpack_from('<I', src, 0x120)[0] * 0x200
exefs = off + struct.unpack_from('<I', src, off + 0x1A0)[0] * 0x200
out = bytearray(src)
for i in range(0x200):
    out[exefs + i] = (i * 151 + 89) & 0xFF
with open(sys.argv[2], 'wb') as f:
    f.write(out)
    f.truncate(os.path.getsize(sys.argv[1]))  # sparse: the rest reads as zeros
PY
	printf '{"game":["fake.3ds"]}' > "$wf/slots"
	if "$native" "$wf" --frames 1 > "$work/fake.out" 2>&1; then
		report FAIL "an encrypted dump is refused" "it booted"
	elif grep -q "error.encrypted" "$work/fake.out"; then
		report PASS "an encrypted dump is refused" "and Cars 2's plaintext one is not (above)"
	else
		report FAIL "an encrypted dump is refused" "$(tail -1 "$work/fake.out")"
	fi
else
	report SKIP "an encrypted dump is refused" "no cars2.3ds to make one from"
fi

# -------------------------------------------------------------- 5. the engine
# The package through chimera-run, a movie of the live panel: Drancia's menu,
# Down pressed at 700, and a picture taken at the end.
if [ -f "$roms/drancia.cci" ] && [ -x "$run" ] && [ -f "$pkg" ]; then
	python3 - "$work/engine.movie" <<'PY'
import sys
lines = []
for f in range(760):
    b = ['.'] * 15
    if 699 <= f < 705:
        b[5] = 'D'
    lines.append('|' + ''.join('%5d,' % v for v in (0, 0, 0, 0, 32768, 32768)) + ''.join(b) + '|')
open(sys.argv[1], 'w').write('\n'.join(lines) + '\n')
PY
	if crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --screenshot 759="$work/engine.tga" \
		> "$work/engine.out" 2>&1 && grep -q '^frames=760' "$work/engine.out" && [ -s "$work/engine.tga" ]; then
		report PASS "drancia: 760 frames in the engine" "a Down press at 700, through a movie"
	else
		report FAIL "drancia: 760 frames in the engine" "see build/gate/engine.out"
	fi
else
	report SKIP "the engine leg" "no drancia.cci, chimera-run or package"
fi

# ------------------------------------- 5b. the game's memory, as Lua functions
# The core's own Lua functions (Chimera issue 711): the game's memory at its
# own addresses. Where Drancia's run ends, --check-functions calls
# read_virtual with its example (the start of the game's code) and the state
# is the same after it, byte for byte; the 16 bytes read there are bytes the
# FCRAM domain holds, as the game's code is in the console's memory; address
# 0, which nothing maps, reads nil; past 32 bits is refused; write_virtual's
# bytes are read back. The opengl-hw leg below reads where the renderer keeps
# copies of what the GPU draws.
if [ -f "$roms/drancia.cci" ] && [ -x "$run" ] && [ -f "$pkg" ]; then
	crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --dump FCRAM="$work/fn-fcram.bin" \
		--call-function read_virtual '[1048576, 16]' --call-function read_virtual '[0, 4]' \
		--call-function write_virtual '[1048576, "0102030405060708"]' --call-function read_virtual '[1048576, 8]' \
		--check-functions > "$work/fn.out" 2>&1 || true
	if python3 - "$work/fn.out" "$work/fn-fcram.bin" <<'PY'
import sys
lines = [l.split() for l in open(sys.argv[1], errors="replace") if l.startswith("function ")]
got = [l[2:] for l in lines if l[1] == "read_virtual"]
wrote = [l[2:] for l in lines if l[1] == "write_virtual"]
fcram = open(sys.argv[2], "rb").read()
checks = open(sys.argv[1], errors="replace").read()
ok = (len(got) == 3 and got[0][0] == "bytes" and len(got[0][1]) == 32 and bytes.fromhex(got[0][1]) in fcram
      and got[1] == ["nil"] and wrote == [["bool", "true"]] and got[2] == ["bytes", "0102030405060708"]
      and "check-function read_virtual ok: the machine is as it was" in checks)
sys.exit(0 if ok else "read %s, wrote %s" % (got, wrote))
PY
	then
		report PASS "drancia: the game's memory through core.read_virtual" "the code's bytes are FCRAM's; nothing at 0; a write read back; a read leaves the state as it was"
	else
		report FAIL "drancia: the game's memory through core.read_virtual" "see build/gate/fn.out"
	fi
	if crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --call-function read_virtual '[4294967296, 16]' > "$work/fn-past.out" 2>&1; then
		report FAIL "a read past 32 bits is refused" "see build/gate/fn-past.out"
	elif grep -q "That is not an address of the game's memory" "$work/fn-past.out"; then
		report PASS "a read past 32 bits is refused" "in the core's own words"
	else
		report FAIL "a read past 32 bits is refused" "see build/gate/fn-past.out"
	fi
else
	report SKIP "the game's memory through Lua functions" "no drancia.cci, chimera-run or package"
fi

# ---------------------------------------- 5c. the game's memory, as a bus
# The same memory as a bus, "Game Memory" (Chimera issue 711): what Chimera's
# memory tools and Lua's memory library read. Where Drancia's run ends: 16
# bytes of the game's code as the bus gives them are what read_virtual gives;
# a RAM search of the bus covers what is mapped and nothing else (ranges the
# core names, fewer bytes than the 4 GiB); and, under opengl-hw in the leg
# below, a state saved after reading the whole bus is the state saved before
# it, byte for byte.
if [ -f "$roms/drancia.cci" ] && [ -x "$run" ] && [ -f "$pkg" ]; then
	crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --dump "Game Memory@100000+10=$work/bus-code.bin" \
		--call-function read_virtual '[1048576, 16]' --ram-search-bench "Game Memory" > "$work/bus.out" 2>&1 || true
	code=$(awk '/^function read_virtual bytes/ { print $4; exit }' "$work/bus.out")
	dumped=$(od -An -tx1 -v "$work/bus-code.bin" 2>/dev/null | tr -d ' \n')
	if [ -n "$code" ] && [ "$code" = "$dumped" ]; then
		report PASS "drancia: the Game Memory bus reads what read_virtual reads" "16 bytes of the game's code"
	else
		report FAIL "drancia: the Game Memory bus reads what read_virtual reads" "bus $dumped, function $code; see build/gate/bus.out"
	fi
	if grep -Eq "^ram-search-bench Game Memory: [1-9][0-9]* live ranges, [0-9]+ of 4294967296 bytes searched, every candidate live" "$work/bus.out"; then
		report PASS "drancia: a RAM search of Game Memory is of what is mapped" "$(grep -o '[0-9]* live ranges, [0-9]* of' "$work/bus.out" | head -1) 4 GiB"
	else
		report FAIL "drancia: a RAM search of Game Memory is of what is mapped" "see build/gate/bus.out"
	fi
fi

# ------------------------------------------------ 5d. turbo states (homebrew)
# Chimera's Turbo seek runs frames without drawing them and stores states on
# the way: each must be the same bytes as a state stored after the same frames
# drawn (chimera-run --check-turbo-states). The test program's top screen
# changes every frame; Down is held from frame 300.
if [ -f "$hbdir/chimera-test.3dsx" ] && [ -x "$run" ] && [ -f "$pkg" ]; then
	python3 - "$work/turbo.movie" <<'PY'
import sys
lines = []
for f in range(600):
    b = ['.'] * 15
    if 299 <= f < 305:
        b[5] = 'D'
    lines.append('|' + ''.join('%5d,' % v for v in (0, 0, 0, 0, 32768, 32768)) + ''.join(b) + '|')
open(sys.argv[1], 'w').write('\n'.join(lines) + '\n')
PY
	if crun_game "$pkg" "$hbdir/chimera-test.3dsx" "$work/turbo.movie" --check-turbo-states 200,400,600 \
		> "$work/turbo.out" 2>&1 && [ "$(grep -c '^turbo-states frame [0-9]*: the same' "$work/turbo.out")" -eq 3 ]; then
		report PASS "chimera-test: turbo states" "states at frames 200, 400 and 600 are the same bytes drawn or not"
	else
		report FAIL "chimera-test: turbo states" "$(grep -m1 'differs' "$work/turbo.out"); see build/gate/turbo.out"
	fi
else
	report SKIP "chimera-test: turbo states" "needs the test program, chimera-run and the package"
fi
# The same on the card's renderer (opengl-hw), through the GPU bridge: Mesa's
# llvmpipe where there is no card. After every load the bridge gives the core
# a new GL context, so this also holds the context id out of the state
# (g_glContext, ECL_INVISIBLE).
if [ -f "$hbdir/chimera-test.3dsx" ] && [ -x "$run" ] && [ -f "$pkg" ]; then
	if crun_game "$pkg" "$hbdir/chimera-test.3dsx" "$work/turbo.movie" --gpu --settings '{"renderer":"opengl-hw"}' \
		--check-turbo-states 200,400,600 > "$work/turbo-gl.out" 2>&1 \
		&& ! grep -q "^chimera gl: no context" "$work/turbo-gl.out" \
		&& [ "$(grep -c '^turbo-states frame [0-9]*: the same' "$work/turbo-gl.out")" -eq 3 ]; then
		report PASS "chimera-test: turbo states (opengl-hw)" "the same at frames 200, 400 and 600 on the GPU bridge"
	elif grep -q "^chimera gl: no context" "$work/turbo-gl.out"; then
		# with no context the renderer falls back to software, and the check
		# above proved nothing about the bridge
		report SKIP "chimera-test: turbo states (opengl-hw)" "this computer gives the GPU bridge no GL context"
	else
		report FAIL "chimera-test: turbo states (opengl-hw)" "$(grep -m1 'differs\|chimera-run: ' "$work/turbo-gl.out" | cut -c1-110); see build/gate/turbo-gl.out"
	fi
else
	report SKIP "chimera-test: turbo states (opengl-hw)" "needs the test program, chimera-run and the package"
fi

# ------------------------------------------------ 6. the GPU bridge (opengl-hw)
# The OpenGL renderer through miniBox's GPU bridge, on the headless EGL context
# the host half makes (Mesa's llvmpipe here, which is what makes the legs
# repeatable on any machine). Both flavors go through the same generated
# wrappers and dispatcher; they differ only by the sandbox.
gpurun() { CHIMERA_GPU=1 "$@"; }
for game in darkwitch.cci drancia.cci; do
	name="${game%.*}"
	if [ ! -f "$roms/$game" ]; then
		report SKIP "$name: the GPU legs" "no $game in $roms"
		continue
	fi
	g="$work/gl-$name"
	workdir "$g" "$game" '{"renderer":"opengl-hw"}'
	gpurun "$native" "$g" --frames 600 --report 30 --exercise > "$work/gl-$name.n" 2>"$work/gl-$name.ne" &
	gpurun "$wbxrun" "$core" "$g" --frames 600 --report 30 --exercise > "$work/gl-$name.w" 2>"$work/gl-$name.we" &
	# no bridge handed over: the same settings fall back to the software renderer
	"$native" "$g" --frames 600 --report 30 --exercise > "$work/gl-$name.nobridge" 2>"$work/gl-$name.nbe" &
	wait
	pics="$(stream "$work/gl-$name.n" | awk '{print $7}' | sort -u | wc -l)"
	if grep -q "^gpu bridge: .*Core Profile" "$work/gl-$name.we" && ! grep -q "software renderer" "$work/gl-$name.we" \
		&& [ "$pics" -ge 3 ] && ! same "$work/gl-$name.n" "$work/$name.n"; then
		report PASS "$name: the GPU draws it (opengl-hw)" "$pics pictures, and not the software renderer's stream"
	else
		report FAIL "$name: the GPU draws it (opengl-hw)" "$pics pictures; see build/gate/gl-$name.we"
	fi
	if alive "$work/gl-$name.n" && same "$work/gl-$name.n" "$work/gl-$name.w"; then
		report PASS "$name: GPU native == sandbox (600 frames, exercised)"
	else
		report FAIL "$name: GPU native == sandbox (600 frames, exercised)" \
			"first difference: $(diff "$work/gl-$name.n" "$work/gl-$name.w" 2>&1 | awk 'NR==2' | cut -c1-60)"
	fi
	if alive "$work/$name.n" && same "$work/gl-$name.nobridge" "$work/$name.n" && grep -q "no GPU bridge" "$work/gl-$name.nbe"; then
		report PASS "$name: with no bridge, opengl-hw draws in software" "and says so"
	else
		report FAIL "$name: with no bridge, opengl-hw draws in software"
	fi
	# a load moves the context id (the host mints a new one, as chimera does):
	# the renderer is thrown away and made again from the console's memory
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise > "$work/gl-$name.p" 2>/dev/null &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise --rerecord > "$work/gl-$name.r" 2>"$work/gl-$name.re" &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise --session > "$work/gl-$name.s" 2>"$work/gl-$name.se" &
	wait
	if alive "$work/gl-$name.p" && same "$work/gl-$name.p" "$work/gl-$name.r"; then
		report PASS "$name: GPU: a rebuild after every frame's load changes nothing" "300 frames"
	else
		report FAIL "$name: GPU: a rebuild after every frame's load changes nothing"
	fi
	if alive "$work/gl-$name.p" && same "$work/gl-$name.p" "$work/gl-$name.s"; then
		report PASS "$name: GPU: a state reopens in a new host and draws on"
	else
		report FAIL "$name: GPU: a state reopens in a new host and draws on"
	fi
	if grep -q "no case for" "$work/gl-$name.we" "$work/gl-$name.re" "$work/gl-$name.se"; then
		report FAIL "$name: GPU: every call the renderer makes is answered" "$(grep -h 'no case for' "$work/gl-$name.we" "$work/gl-$name.re" | head -1)"
	else
		report PASS "$name: GPU: every call the renderer makes is answered"
	fi
done
if [ -f "$roms/drancia.cci" ] && [ -x "$run" ] && [ -f "$pkg" ]; then
	if crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --gpu --settings '{"renderer":"opengl-hw"}' \
		--screenshot 759="$work/engine-gl.tga" > "$work/engine-gl.out" 2>&1 \
		&& grep -q '^frames=760' "$work/engine-gl.out" && [ -s "$work/engine-gl.tga" ]; then
		report PASS "drancia: 760 frames in the engine on the GPU" "$(grep -o 'Core Profile.*' "$work/engine-gl.out" | head -1 | cut -c1-40)"
	else
		report FAIL "drancia: 760 frames in the engine on the GPU" "see build/gate/engine-gl.out"
	fi
	# Reading where the renderer keeps copies of what the GPU draws (VRAM, the
	# linear heap) must not have it write them back (Chimera issue 711; Azahar's
	# own ReadBlock would): the first of those the game maps is read, 64 KiB,
	# where the run ends, and a state saved after the read is the state saved
	# before it, byte for byte. Both are of one run: two runs on the GPU need not
	# leave the same state (the renderer keeps which context it drew on). The
	# control: two states saved with nothing between them are the same.
	crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --gpu --settings '{"renderer":"opengl-hw"}' \
		--call-function read_virtual '[520093696, 4096]' --call-function read_virtual '[335544320, 4096]' \
		--call-function read_virtual '[805306368, 4096]' > "$work/fn-gl-probe.out" 2>&1 || true
	glat=$(awk '/^function read_virtual/ { n++; if ($3 == "bytes" && !found) { found = 1; print (n == 1 ? 520093696 : n == 2 ? 335544320 : 805306368) } }' "$work/fn-gl-probe.out")
	if [ -z "$glat" ]; then
		report FAIL "drancia: a read of what the GPU draws leaves the machine (opengl-hw)" "nothing mapped at VRAM or the linear heaps; see build/gate/fn-gl-probe.out"
	else
		crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --gpu --settings '{"renderer":"opengl-hw"}' \
			--save-state 759="$work/fn-gl-a0.state" --final-state "$work/fn-gl-a1.state" > "$work/fn-gl-a.out" 2>&1 || true
		crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --gpu --settings '{"renderer":"opengl-hw"}' \
			--save-state 759="$work/fn-gl-b0.state" --call-function read_virtual "[$glat, 65536]" \
			--final-state "$work/fn-gl-b1.state" > "$work/fn-gl-b.out" 2>&1 || true
		if [ -s "$work/fn-gl-a0.state" ] && cmp -s "$work/fn-gl-a0.state" "$work/fn-gl-a1.state" \
			&& grep -q "^function read_virtual bytes" "$work/fn-gl-b.out" && [ -s "$work/fn-gl-b0.state" ] \
			&& cmp -s "$work/fn-gl-b0.state" "$work/fn-gl-b1.state"; then
			report PASS "drancia: a read of what the GPU draws leaves the machine (opengl-hw)" "64 KiB at $(printf '0x%08X' "$glat"), the state byte for byte"
		else
			report FAIL "drancia: a read of what the GPU draws leaves the machine (opengl-hw)" "see build/gate/fn-gl-a.out and fn-gl-b.out"
		fi
		# the whole Game Memory bus read, every mapped page, the cached ones too:
		# a state saved after it is the state saved before it
		crun_game "$pkg" "$roms/drancia.cci" "$work/engine.movie" --gpu --settings '{"renderer":"opengl-hw"}' \
			--save-state 759="$work/fn-gl-c0.state" --final-buses "$work/fn-gl-buses.txt" --final-state "$work/fn-gl-c1.state" > "$work/fn-gl-c.out" 2>&1 || true
		if grep -q "^Game Memory [0-9a-f]* 4294967296$" "$work/fn-gl-buses.txt" 2>/dev/null && [ -s "$work/fn-gl-c0.state" ] \
			&& cmp -s "$work/fn-gl-c0.state" "$work/fn-gl-c1.state"; then
			report PASS "drancia: reading all of Game Memory leaves the machine (opengl-hw)" "the state byte for byte"
		else
			report FAIL "drancia: reading all of Game Memory leaves the machine (opengl-hw)" "see build/gate/fn-gl-c.out"
		fi
	fi
fi

# ------------------------------------- 7. the picture's shape, and the user name
# chimera#223. Screen Layout, Swap Screens, Upright Screens, Large Screen
# Proportion and Linear Filtering are declared the picture only, and a
# declaration like that is a claim about memory: every run below must leave
# the RAM the stacked run leaves, while the picture changes. Azahar's
# internal resolution, its texture filters and its forced texture sampling
# were measured the same way, changed the RAM, and are not offered.
#
# pic <stream line> -> "WxH hash"
pic() { echo "$1" | awk '{for (i=1;i<=NF;i++) if ($i=="vid") {print $(i+1), $(i+2); exit}}'; }
if [ -f "$roms/drancia.cci" ]; then
	# lay <name> <settings> [harness arguments]: 760 frames of the title menu
	lay() {
		n="$1"; workdir "$work/lay-$n" drancia.cci "$2"; shift 2
		"$native" "$work/lay-$n" --frames 760 --report 760 "$@" > "$work/lay-$n.n" 2>"$work/lay-$n.ne"
	}
	lay stacked '{}' &
	lay side '{"layout":"side-by-side"}' &
	lay large '{"layout":"large"}' &
	lay bottom '{"layout":"single","swap_screens":true}' &
	wait
	lay upright '{"upright":true}' &
	lay large2 '{"layout":"large","large_screen_proportion":2}' &
	# The menu's touch (section 3): the middle of the bottom screen, 93 rows
	# down. Stacked that is the picture's (200, 333); side by side the bottom
	# screen starts at x 400, so it is (560, 93) of 720x240. The Touch axes are
	# a place in the picture, so the two runs name the same place on the panel
	# and must leave the same machine.
	lay touch-stacked '{}' --press 14:700:6 --axis 4:32768:700:6 --axis 5:45466:700:6 &
	lay touch-side '{"layout":"side-by-side"}' --press 14:700:6 --axis 4:50973:700:6 --axis 5:25396:700:6 &
	wait
	base="$(last "$work/lay-stacked.n")"
	bad=""
	for want in "side 720x240" "large 480x240" "bottom 320x240" "upright 480x400" "large2 560x240"; do
		n="${want% *}"; size="${want#* }"
		line="$(last "$work/lay-$n.n")"
		[ -n "$line" ] && [ "$(field "$line" ram)" = "$(field "$base" ram)" ] \
			&& [ "$(field "$line" vid)" = "$size" ] && [ "$(pic "$line")" != "$(pic "$base")" ] \
			|| bad="$bad $n($(field "$line" vid) ram $(field "$line" ram))"
	done
	if [ -n "$base" ] && [ "$(field "$base" vid)" = "400x480" ] && [ -z "$bad" ]; then
		report PASS "drancia: a layout is the picture only (software)" "five layouts, each its own size, the RAM the stacked run's"
	else
		report FAIL "drancia: a layout is the picture only (software)" "stacked ram $(field "$base" ram);$bad"
	fi
	ts="$(last "$work/lay-touch-stacked.n")"; td="$(last "$work/lay-touch-side.n")"
	if [ -n "$ts" ] && [ "$(field "$ts" ram)" = "$(field "$td" ram)" ] && [ "$(field "$ts" ram)" != "$(field "$base" ram)" ]; then
		report PASS "drancia: a touch is a place in the picture" "the same point of the bottom screen, stacked and side by side, leaves the same machine"
	else
		report FAIL "drancia: a touch is a place in the picture" "stacked $(field "$ts" ram) side $(field "$td" ram) idle $(field "$base" ram)"
	fi
	"$wbxrun" "$core" "$work/lay-upright" --frames 760 --report 760 > "$work/lay-upright.w" 2>/dev/null
	if alive "$work/lay-upright.n" && same "$work/lay-upright.n" "$work/lay-upright.w"; then
		report PASS "drancia: a layout, native == sandbox" "upright, 760 frames"
	else
		report FAIL "drancia: a layout, native == sandbox" "$(last "$work/lay-upright.w" | cut -c1-70)"
	fi
	# a value this build does not know is refused, not defaulted
	lay nolayout '{"layout":"diagonal"}' || true
	lay longname '{"username":"elevenchars"}' || true
	if grep -q "error.no_layout${us}diagonal" "$work/lay-nolayout.ne" && [ ! -s "$work/lay-nolayout.n" ] \
		&& grep -q "error.bad_user_name" "$work/lay-longname.ne" && [ ! -s "$work/lay-longname.n" ]; then
		report PASS "drancia: a layout or a name it cannot give is refused" "and says which"
	else
		report FAIL "drancia: a layout or a name it cannot give is refused" "$(tail -1 "$work/lay-nolayout.ne" | cut -c1-60)"
	fi
else
	report SKIP "drancia: the layout legs" "no drancia.cci in $roms"
fi

# The user name is the console's own setting, and Cars 2 reads it: a name
# changes that game's memory, and Azahar's default spelled out does not.
if [ -f "$roms/cars2.3ds" ]; then
	for u in none:'{}' azahar:'{"username":"AZAHAR"}' chimera:'{"username":"Chimera"}'; do
		n="${u%%:*}"
		workdir "$work/name-$n" cars2.3ds "${u#*:}"
		"$native" "$work/name-$n" --frames 600 --report 600 > "$work/name-$n.n" 2>/dev/null &
	done
	wait
	none="$(field "$(last "$work/name-none.n")" ram)"
	if [ -n "$none" ] && [ "$(field "$(last "$work/name-azahar.n")" ram)" = "$none" ] \
		&& [ "$(field "$(last "$work/name-chimera.n")" ram)" != "$none" ]; then
		report PASS "cars2: the user name is part of the machine" "another name changes the RAM; the default spelled out does not"
	else
		report FAIL "cars2: the user name is part of the machine" "default $none AZAHAR $(field "$(last "$work/name-azahar.n")" ram) Chimera $(field "$(last "$work/name-chimera.n")" ram)"
	fi
else
	report SKIP "cars2: the user name is part of the machine" "no cars2.3ds in $roms"
fi

# The same claims of the OpenGL renderer, which draws the layout itself.
if [ -f "$roms/darkwitch.cci" ]; then
	glay() {
		n="$1"; workdir "$work/glay-$n" darkwitch.cci "$2"; shift 2
		gpurun "$native" "$work/glay-$n" --frames 900 --report 900 "$@" > "$work/glay-$n.n" 2>"$work/glay-$n.ne"
	}
	glay stacked '{"renderer":"opengl-hw"}' &
	glay large '{"renderer":"opengl-hw","layout":"large","swap_screens":true}' &
	glay nearest '{"renderer":"opengl-hw","layout":"large","swap_screens":true,"linear_filter":false}' &
	wait
	g1="$(last "$work/glay-stacked.n")"; gl="$(last "$work/glay-large.n")"; gn="$(last "$work/glay-nearest.n")"
	if grep -q "^gpu bridge: .*Core Profile" "$work/glay-large.ne" && [ -n "$g1" ] \
		&& [ "$(field "$gl" ram)" = "$(field "$g1" ram)" ] && [ "$(field "$gn" ram)" = "$(field "$g1" ram)" ] \
		&& [ "$(field "$gl" vid)" = "420x240" ] && [ "$(pic "$gl")" != "$(pic "$gn")" ]; then
		report PASS "darkwitch: GPU: a layout and its filter are the picture only" "large and swapped, 420x240; linear filtering off changes the picture and not the RAM"
	else
		report FAIL "darkwitch: GPU: a layout and its filter are the picture only" "ram $(field "$g1" ram) / $(field "$gl" ram) / $(field "$gn" ram), $(field "$gl" vid)"
	fi
	# and a load does not undo it: the renderer made again after every frame's
	# load draws into the same layout
	g="$work/glay-large"
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise > "$work/glay.p" 2>/dev/null &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise --rerecord > "$work/glay.r" 2>/dev/null &
	wait
	if alive "$work/glay.p" && same "$work/glay.p" "$work/glay.r" && [ "$(field "$(last "$work/glay.p")" vid)" = "420x240" ]; then
		report PASS "darkwitch: GPU: a layout, a load every frame changes nothing" "large and swapped, 300 frames in the sandbox"
	else
		report FAIL "darkwitch: GPU: a layout, a load every frame changes nothing"
	fi
else
	report SKIP "darkwitch: the GPU's layout legs" "no darkwitch.cci in $roms"
fi

# ------------------------------------------------ 8. internal resolution
# chimera#223. Above 1x the OpenGL renderer draws larger than the console, and
# two things follow that these tests hold it to.
# It is the machine, and declared so: what was drawn goes back into the
# console's memory scaled down, which is other bytes than a 1x frame leaves.
# And a state has to hold the larger pictures themselves (azahar-surfaces.cpp):
# the renderer is made again after every load, and from the console's memory
# alone it would draw on from the scaled-down ones. So a run loaded around
# every frame, and one moved into a new host half way, must be the run that
# never stopped - and the same loads with the core NOT told a state is coming
# (--no-state-saving) must not be, or the test has stopped testing anything.
if [ -f "$roms/darkwitch.cci" ]; then
	g="$work/gl2x"
	workdir "$g" darkwitch.cci '{"renderer":"opengl-hw","internal_resolution":"2x"}'
	gpurun "$native" "$g" --frames 300 --report 30 --exercise > "$work/gl2x.n" 2>"$work/gl2x.ne" &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise > "$work/gl2x.p" 2>"$work/gl2x.pe" &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise --rerecord > "$work/gl2x.r" 2>"$work/gl2x.re" &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise --rerecord --no-state-saving > "$work/gl2x.c" 2>/dev/null &
	gpurun "$wbxrun" "$core" "$g" --frames 300 --report 30 --exercise --session > "$work/gl2x.s" 2>"$work/gl2x.se" &
	wait
	# the RAM of every reported frame, not of the last one: at frame 300 this
	# game's memory happens to be the same at both resolutions
	rams() { stream "$1" | awk '{print $2, $4}'; }
	two="$(last "$work/gl2x.p")"
	if grep -q "^gpu bridge: .*Core Profile" "$work/gl2x.pe" && [ "$(field "$two" vid)" = "800x960" ] \
		&& alive "$work/gl-darkwitch.p" && [ "$(rams "$work/gl2x.p")" != "$(rams "$work/gl-darkwitch.p")" ]; then
		report PASS "darkwitch: GPU at 2x: the picture is 800x960" "and the RAM is not the 1x run's: the resolution is part of the machine"
	else
		report FAIL "darkwitch: GPU at 2x: the picture is 800x960" "$(field "$two" vid); or the RAM is the 1x run's at every reported frame"
	fi
	if alive "$work/gl2x.n" && same "$work/gl2x.n" "$work/gl2x.p"; then
		report PASS "darkwitch: GPU at 2x: native == sandbox (300 frames, exercised)"
	else
		report FAIL "darkwitch: GPU at 2x: native == sandbox (300 frames, exercised)"
	fi
	if alive "$work/gl2x.p" && same "$work/gl2x.p" "$work/gl2x.r"; then
		report PASS "darkwitch: GPU at 2x: a load every frame changes nothing" "the state holds the surfaces"
	else
		report FAIL "darkwitch: GPU at 2x: a load every frame changes nothing" \
			"first difference: $(diff "$work/gl2x.p" "$work/gl2x.r" 2>&1 | awk 'NR==2' | cut -c1-60)"
	fi
	if alive "$work/gl2x.c" && ! same "$work/gl2x.p" "$work/gl2x.c"; then
		report PASS "darkwitch: GPU at 2x: untold, the same loads change the run" "the control: this is what the surfaces in the state are for"
	else
		report FAIL "darkwitch: GPU at 2x: untold, the same loads change the run" "the loads no longer show the difference: find a scene that does"
	fi
	if alive "$work/gl2x.p" && same "$work/gl2x.p" "$work/gl2x.s"; then
		report PASS "darkwitch: GPU at 2x: a state reopens in a new host and draws on"
	else
		report FAIL "darkwitch: GPU at 2x: a state reopens in a new host and draws on"
	fi
	if grep -q "no case for" "$work/gl2x.pe" "$work/gl2x.re" "$work/gl2x.se"; then
		report FAIL "darkwitch: GPU at 2x: every call the renderer makes is answered" "$(grep -h 'no case for' "$work/gl2x.pe" "$work/gl2x.re" "$work/gl2x.se" | head -1)"
	else
		report PASS "darkwitch: GPU at 2x: every call the renderer makes is answered"
	fi
	# a resolution this build does not offer is refused, not defaulted
	workdir "$work/gl9x" darkwitch.cci '{"renderer":"opengl-hw","internal_resolution":"9x"}'
	gpurun "$native" "$work/gl9x" --frames 30 --report 30 > "$work/gl9x.n" 2>"$work/gl9x.ne" || true
	if grep -q "error.no_resolution${us}9x" "$work/gl9x.ne" && [ ! -s "$work/gl9x.n" ]; then
		report PASS "darkwitch: a resolution it cannot give is refused" "and says which"
	else
		report FAIL "darkwitch: a resolution it cannot give is refused" "$(tail -1 "$work/gl9x.ne" | cut -c1-60)"
	fi
else
	report SKIP "darkwitch: the internal resolution legs" "no darkwitch.cci in $roms"
fi

[ "$ran_any" -eq 1 ] || echo "no game in $roms: the machine legs were skipped (see the header of this script)"
finish
