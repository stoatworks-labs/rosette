#!/usr/bin/env bash
#
# Everything, in the order that fails fastest.
#
# Each check answers a question none of the others can:
#
#   shaders       does every shader compile, through a real GLSL compiler,
#                 before a host has to find out. A shader that will not
#                 compile presents to an operator as "the effect does
#                 nothing", with the real message buried in the log.
#   build         a fresh universal Release build, which is what ships
#   suites        the plugin's physical claims, measured: the spot functions
#                 against their GLSL, printed area against the dot-gain
#                 curve, a lattice's angle and pitch off its own dot
#                 centroids, a registration offset off the same, the
#                 overprint arithmetic, the round trip, the press wander,
#                 the audio path and transparency (--alpha: a clip with
#                 alpha prints as the opaque clip would, faded by its alpha
#                 and nothing else) -- and the GPU against the OpenFX build's
#                 CPU print pass (--cpu), which needs a GPU and says so --
#                 and the host's side of the contract: the GL state a host
#                 hands over is the state it gets back (--glstate), and a
#                 constructor takes microseconds, the first one too (--ctor),
#                 and the preview and output of one instant are one picture
#                 even before the clock's unit is settled (--views)
#   repeat        an instant drawn three times (Resolume's preview, output
#                 and thumbnails) is the picture one draw makes, byte for
#                 byte -- and so is twelve, a stopped clock, because nothing
#                 here may move when no time has passed
#   log folder    the diagnostics log is made on the first line logged and
#                 not by the constructor, and a quote in its path is a path
#   presets       is every preset row the right width and kind
#   demo          is the browser demo still running the plugin's own GLSL --
#                 demo/plugin.js carries a second copy of every shader,
#                 because a browser cannot include a C++ file, and two copies
#                 of a shader is the arrangement that drifts invisibly: both
#                 sides keep working and quietly stop being the same effect
#   sweep         does every control change the picture
#   registration  does the bundle contain a plugin at all -- a file-scope
#                 CFFGLPluginInfo nothing names, which a linker may drop
#                 while still producing a bundle that loads and exports
#                 plugMain
#   lipo          is the macOS build really universal, or did CMake latch
#                 the architecture list before -DCMAKE_OSX_ARCHITECTURES
#                 arrived and report success anyway
#   plist         does CFBundleExecutable name the binary that is actually
#                 on disk -- if it does not, codesign reports "code object
#                 is not signed at all" about a *nested* object and mentions
#                 neither the plist nor the cause
#   codesign      the exact command the release job runs, against a copy
#   oxbow         the name, id and type a HOST sees, which nothing else here
#                 reaches
#   openfx        the OpenFX bundle: its plist names the binary on disk, it is
#                 universal, it exports OfxGetPlugin, it ad-hoc signs, and a
#                 host (ofxprobe) loads it from THIS build, renders through it
#                 and applies a preset through it -- and, where an ofxprobe
#                 with `--quirks fusion` is to hand, renders with no frame
#                 rate from the host (stricter than Resolve's Fusion page,
#                 which leaves it off the clips but gives the effect's)
#   bench         the render cost, for the record. Not pass/fail -- there is
#                 no threshold worth asserting on somebody else's GPU -- but
#                 a verify run leaves a timing on the record, which is what
#                 turns "it feels slower" into a comparison.
#
# The last six are release-job work done locally on purpose. A check that
# only runs in CI, after a tag, is a check that will catch you after the tag.
#
set -uo pipefail

cd "$(dirname "$0")/.."

# resolume-ofx-bridge, for ofxprobe. It sits beside this repo's checkout --
# and from a git worktree `..` is the worktrees folder, not Projects/resolume,
# so the main checkout is found through git's common dir as well.
# ROSETTE_BRIDGE overrides both, and OFXPROBE the probe itself.
BRIDGE="${ROSETTE_BRIDGE:-}"
if [ -z "$BRIDGE" ]; then
	for candidate in "../resolume-ofx-bridge" \
	                 "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")/../resolume-ofx-bridge"; do
		if [ -d "$candidate/build" ]; then
			BRIDGE="$candidate"
			break
		fi
	done
fi
BRIDGE="${BRIDGE:-../resolume-ofx-bridge}"

# oxbow, the FFGL test host. It sits beside this repo's checkout -- and from
# a git worktree `..` is the worktrees folder, not Projects/resolume, so the
# main checkout is found through git's common dir as well. OXBOW names the
# binary outright.
OXBOW_REPO=""
for candidate in "../oxbow" \
                 "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")/../oxbow"; do
	if [ -d "$candidate/build" ]; then
		OXBOW_REPO="$candidate"
		break
	fi
done
OXBOW_REPO="${OXBOW_REPO:-../oxbow}"

BUILD="${BUILD:-build-universal}"
failures=0

step() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
pass() { printf '   \033[32mok\033[0m   %s\n' "$1"; }
fail() { printf '   \033[31mFAIL\033[0m %s\n' "$1"; failures=$(( failures + 1 )); }

#---------------------------------------------------------------------------
# Every shader, through a real GLSL compiler.
#
# --target-env=opengl4.5 with -fauto-map-locations: glslc targets SPIR-V,
# which demands an explicit layout( location ) on every uniform and varying.
# Those are Vulkan rules and not GLSL ones, and without the flag every shader
# "fails" for reasons that have nothing to do with the code.
#
# glslc is optional -- `brew install shaderc` -- so a machine without it skips
# rather than fails.
#---------------------------------------------------------------------------
shaders_compile() {
	local dir bad=0 n=0 shader

	if ! command -v glslc >/dev/null 2>&1; then
		printf '   skipped: glslc not installed (brew install shaderc)\n'
		return 0
	fi

	dir="$( mktemp -d )"

	python3 - "$dir" <<'SHADERS_PY'
import re, sys, pathlib
out = pathlib.Path( sys.argv[ 1 ] )

# Where this repo keeps its GLSL.
FILES = [
	"source/Shaders.cpp",
]

# Shaders the plugin assembles at run time. Mirrors PrintShaderSource() and
# SpotProbeShaderSource() in Shaders.cpp -- a name that has moved is a
# KeyError here, not a silent skip.
ASSEMBLED = {
	"PrintShader":     [ "kPrintPreamble", "kSpotLibrary", "kPrintMain" ],
	"SpotProbeShader": [ "#version 410 core\n", "kSpotLibrary", "probeMain" ],
}

# A shader may be several adjacent raw strings (MSVC caps one literal at about
# 16 KB), so everything up to the terminating semicolon is joined.
named = {}
for f in FILES:
	text = pathlib.Path( f ).read_text()
	for m in re.finditer( r'(\w+)\s*=\s*((?:\s*(?://[^\n]*\n)*\s*R"\(.*?\)")+)\s*;', text, re.S ):
		named[ m.group( 1 ) ] = "".join( re.findall( r'R"\((.*?)\)"', m.group( 2 ), re.S ) )

def emit( name, body ):
	# The vertex shader is the one that writes gl_Position; everything else is
	# a fragment shader. glslc takes the stage from the extension.
	ext = ".vert" if re.search( r"\bgl_Position\s*=", body ) else ".frag"
	( out / ( name + ext ) ).write_text( body )

def piece( p ):
	if p.startswith( "#version" ): return p
	return named[ p ]

for name, body in named.items():
	if body.lstrip().startswith( "#version" ) and "void main" in body:
		emit( name, body )

for name, parts in ASSEMBLED.items():
	emit( name, "".join( piece( p ) for p in parts ) )
SHADERS_PY

	for shader in "$dir"/*.vert "$dir"/*.frag; do
		[ -e "$shader" ] || continue
		n=$(( n + 1 ))
		if ! glslc --target-env=opengl4.5 -fauto-map-locations \
			   "$shader" -o /dev/null 2>"$dir/err"; then
			printf '   %s does not compile\n' "$( basename "$shader" )"
			sed "s|$dir/||; s|^|      |" "$dir/err"
			bad=$(( bad + 1 ))
		fi
	done

	if [ "$n" -eq 0 ]; then
		# No shaders at all is a FAILURE, not a pass. It means the extraction
		# above has lost track of where this repo keeps its GLSL, and a check
		# that silently looks at nothing is worse than no check.
		printf '   no shaders were extracted -- the extraction has gone stale\n'
		rm -rf "$dir"
		return 1
	fi

	if [ "$bad" -eq 0 ]; then
		printf '   %d shaders, all compile\n' "$n"
	fi
	rm -rf "$dir"
	return "$bad"
}

step "shaders"
if shaders_compile; then
	pass "every shader compiles"
else
	fail "a shader does not compile"
fi

#---------------------------------------------------------------------------
# A fresh universal Release build -- the one that ships. The dev build in
# build/ is arm64 only and is not what any of the binary checks below should
# be looking at.
#---------------------------------------------------------------------------
step "build"
if [ ! -d "$BUILD" ]; then
	cmake -B "$BUILD" -DCMAKE_BUILD_TYPE=Release >/dev/null 2>&1
fi
if cmake --build "$BUILD" --parallel >/dev/null 2>&1; then
	pass "universal Release build"
else
	fail "build failed -- run: cmake --build $BUILD"
	exit 1
fi

RZTEST="$BUILD/rztest"

step "suites"
for t in names defaults presets wander spot gain angle register overprint identity audio alpha cpu glstate ctor views; do
	"$RZTEST" --$t >/dev/null 2>&1
	code=$?
	if [ "$code" -eq 0 ]; then
		pass "rztest --$t"
	elif [ "$code" -eq 77 ]; then
		# --cpu compares against a GPU and exits 77 on a software renderer.
		printf '   skipped: rztest --%s (no GPU here -- it needs one)\n' "$t"
	else
		fail "rztest --$t"
	fi
done

#---------------------------------------------------------------------------
# Repeat draws. Resolume draws each instant two or more times -- the preview,
# the output, a thumbnail -- with SetTime repeating the same time. The audio
# follower used to treat a frame with no time in it as a whole release, so
# every draw after the first wiped the kick and dropped the normalising peak
# to the level: the output never showed a kick, and any sound shook the press
# at full scale. So: every frame drawn three times must leave the picture one
# draw leaves, byte for byte, with the audio throwing the press. And twelve
# draws an instant -- more than the plugin's repeat guard allows, so a
# STOPPED clock, every draw counted -- must too: nothing in this plugin may
# move when no time has passed.
#---------------------------------------------------------------------------
step "repeat draws"
rdir=$( mktemp -d )
repeat_case() {
	local name="$1"; shift
	if "$RZTEST" "$@" --out "$rdir/once.png" >/dev/null 2>&1 \
	   && "$RZTEST" "$@" --repeat 3 --out "$rdir/three.png" >/dev/null 2>&1 \
	   && "$RZTEST" "$@" --repeat 12 --out "$rdir/twelve.png" >/dev/null 2>&1; then
		if cmp -s "$rdir/once.png" "$rdir/three.png"; then
			pass "$name: drawn once and three times an instant, byte-identical"
		else
			fail "$name: drawing each instant three times changed the picture"
		fi
		if cmp -s "$rdir/once.png" "$rdir/twelve.png"; then
			pass "$name: a stopped clock (twelve draws an instant) changes nothing either"
		else
			fail "$name: twelve draws at one time changed the picture -- something moved with no time passing"
		fi
	else
		fail "$name: rztest failed to render"
	fi
}
repeat_case "the audio throwing the press" --size 640x360 --frames 45 --set "Audio Drive=1"
repeat_case "audio and wander together" --size 640x360 --frames 45 --set "Audio Drive=0.6" --set "Press Wander=0.4"
rm -rf "$rdir"

#---------------------------------------------------------------------------
# The log folder. The constructor runs while Arena may be deleting the SDK's
# prototype on another thread, so it must not touch the disk at all: the
# folder is made on the first line logged (InitGL's). It used to be made
# there by std::system( "mkdir -p '...'" ), which a quote in the path -- in
# $HOME, say -- broke, so nothing was ever logged.
#---------------------------------------------------------------------------
step "log folder"
ldir=$( mktemp -d )
ROSETTE_LOG_DIR="$ldir/constructed" "$RZTEST" --list >/dev/null 2>&1
if [ -e "$ldir/constructed" ]; then
	fail "constructing the plugin made the log folder -- that is InitGL's job"
else
	pass "constructing the plugin touches no disk"
fi
logs="$ldir/it's a \"quoted\" \$HOME/logs"
if ROSETTE_LOG_DIR="$logs" "$RZTEST" --size 64x36 --frames 1 --silent --out "$ldir/f.png" >/dev/null 2>&1 \
   && grep -q "initialised" "$logs"/rosette.*.log 2>/dev/null; then
	pass "a log folder with quotes in its path is made, and logged to"
else
	fail "nothing was logged under a path with a quote in it"
fi
rm -rf "$ldir"

step "presets"
if python3 tools/check_presets.py >/dev/null 2>&1; then
	pass "every row the right width and kind"
else
	python3 tools/check_presets.py | sed 's/^/   /'
	fail "tools/check_presets.py"
fi

#---------------------------------------------------------------------------
# Resolume's own preset menu.
#
# presets/arena.json is generated from source/Presets.h by
# tools/arena_presets_table.py, and the XML CMake compiles in is built from
# presets/arena.json by stoatworks-backend/resolume-presets. Both must be
# current. The kit lives outside this repo, so a machine without the backend
# checkout skips that half.
#---------------------------------------------------------------------------
step "Arena presets"
if python3 tools/arena_presets_table.py --check >/dev/null; then
	pass "presets/arena.json agrees with source/Presets.h"
else
	fail "presets/arena.json is stale against source/Presets.h: run tools/arena_presets_table.py"
fi
KIT="${ARENA_PRESETS_KIT:-$HOME/Projects/infrastructure/stoatworks-backend/resolume-presets/arena_presets.py}"
if [[ ! -f "$KIT" ]]; then
	printf '   skipped: no kit at %s -- presets/arena/**.xml is UNCHECKED\n' "$KIT"
elif python3 "$KIT" build . --check >/dev/null 2>&1; then
	pass "presets/arena/**.xml agrees with presets/arena.json"
else
	fail "presets/arena/**.xml is stale: run $KIT build ."
fi

step "demo"
if python3 demo/tools/check_shaders.py >/dev/null 2>&1; then
	pass "demo/plugin.js runs the plugin's own shaders"
else
	python3 demo/tools/check_shaders.py | sed 's/^/   /'
	fail "demo/tools/check_shaders.py"
fi

step "sweep"
if python3 tools/sweep.py --binary "$RZTEST" --size 480x270 >/tmp/rosette-sweep.txt 2>&1; then
	pass "$( tail -1 /tmp/rosette-sweep.txt )"
else
	echo "   *** dead controls, see /tmp/rosette-sweep.txt"
	tail -4 /tmp/rosette-sweep.txt | sed 's/^/   /'
	fail "tools/sweep.py reports a dead control"
fi

BUNDLE="$BUILD/Rosette.bundle"
BIN="$BUNDLE/Contents/MacOS/Rosette"

if [ "$(uname)" = "Darwin" ] && [ -d "$BUNDLE" ]; then
	step "registration"
	# `nm ... | grep -q X` FAILS when grep FINDS its match under
	# `set -o pipefail`: grep exits at once, nm takes SIGPIPE, and the
	# pipeline reports that failure. Capture and match instead of piping.
	syms=$(nm -gU "$BIN" 2>/dev/null)
	case "$syms" in
		*_plugMain*) pass "exports plugMain" ;;
		*) fail "no plugMain -- the bundle contains no plugin" ;;
	esac

	step "lipo"
	archs=$(lipo -archs "$BIN" 2>/dev/null)
	case "$archs" in *arm64*) pass "arm64 present" ;; *) fail "no arm64 (got: $archs)" ;; esac
	case "$archs" in *x86_64*) pass "x86_64 present" ;; *) fail "no x86_64 (got: $archs) -- a universal build was asked for" ;; esac

	step "plist"
	exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$BUNDLE/Contents/Info.plist" 2>/dev/null)
	if [ -n "$exe" ] && [ -f "$BUNDLE/Contents/MacOS/$exe" ]; then
		pass "CFBundleExecutable ($exe) is on disk"
	else
		fail "CFBundleExecutable is '$exe' but no such binary exists -- codesign will fail after the tag"
	fi
	ident=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$BUNDLE/Contents/Info.plist" 2>/dev/null)
	if [ "$ident" = "com.stoatworks.ffgl.rosette" ]; then
		pass "CFBundleIdentifier is $ident"
	else
		fail "CFBundleIdentifier is '$ident'"
	fi

	step "codesign"
	tmp=$(mktemp -d)
	cp -R "$BUNDLE" "$tmp/" 2>/dev/null
	if codesign --force --sign - --timestamp=none "$tmp/Rosette.bundle" >/dev/null 2>&1; then
		pass "ad-hoc signs (the command the release job runs)"
	else
		fail "ad-hoc signing failed"
	fi
	rm -rf "$tmp"

	step "oxbow"
	# The name, id and type as a HOST reads them. A bundle can build, export
	# plugMain and still register itself under the wrong name or the wrong
	# type, and nothing else here would notice.
	OXBOW="${OXBOW:-$OXBOW_REPO/build/oxbow}"
	if [ -x "$OXBOW" ]; then
		out=$("$OXBOW" probe "$BUNDLE" 2>&1)
		case "$out" in
			*"SW Rosette"*) pass "the host sees the name SW Rosette" ;;
			*) fail "wrong or missing name -- see: $OXBOW probe $BUNDLE" ;;
		esac
		case "$out" in
			*"RZ01"*) pass "the host sees the id RZ01" ;;
			*) fail "wrong or missing id" ;;
		esac
		case "$out" in
			*"type:        effect"*) pass "the host sees an effect" ;;
			*) fail "wrong plugin type" ;;
		esac
	else
		printf '   skipped: oxbow not built at %s\n' "$OXBOW"
	fi
fi

OFX_BUNDLE="$BUILD/Rosette.ofx.bundle"
OFX_BIN="$OFX_BUNDLE/Contents/MacOS/Rosette.ofx"

if [ "$(uname)" = "Darwin" ]; then
	step "openfx"
	if [ ! -d "$OFX_BUNDLE" ]; then
		fail "no OpenFX bundle at $OFX_BUNDLE (built with -DBUILD_OFX=OFF?)"
	else
		# cmake/InfoOFX.plist.in is copied from repo to repo, and the copy it
		# is usually made from once had the PREVIOUS plugin's name in
		# CFBundleExecutable. Nothing fails until codesign, after the tag,
		# with a message about a "subcomponent" that never mentions the plist.
		exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$OFX_BUNDLE/Contents/Info.plist" 2>/dev/null)
		if [ -n "$exe" ] && [ -f "$OFX_BUNDLE/Contents/MacOS/$exe" ]; then
			pass "CFBundleExecutable ($exe) is on disk"
		else
			fail "CFBundleExecutable is '$exe' but no such binary exists -- codesign will fail after the tag"
		fi
		ident=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$OFX_BUNDLE/Contents/Info.plist" 2>/dev/null)
		if [ "$ident" = "com.stoatworks.rosette.ofx" ]; then
			pass "CFBundleIdentifier is $ident"
		else
			fail "CFBundleIdentifier is '$ident'"
		fi

		archs=$(lipo -archs "$OFX_BIN" 2>/dev/null)
		case "$archs" in *arm64*) pass "arm64 present" ;; *) fail "no arm64 (got: $archs)" ;; esac
		case "$archs" in *x86_64*) pass "x86_64 present" ;; *) fail "no x86_64 (got: $archs)" ;; esac

		syms=$(nm -gU "$OFX_BIN" 2>/dev/null)
		case "$syms" in
			*_OfxGetPlugin*) pass "exports OfxGetPlugin" ;;
			*) fail "no OfxGetPlugin -- no host will see a plugin" ;;
		esac

		tmp=$(mktemp -d)
		cp -R "$OFX_BUNDLE" "$tmp/" 2>/dev/null
		if codesign --force --sign - --timestamp=none "$tmp/Rosette.ofx.bundle" >/dev/null 2>&1; then
			pass "ad-hoc signs (the command the release job runs)"
		else
			fail "ad-hoc signing the OpenFX bundle failed"
		fi
		rm -rf "$tmp"

		# A host, from resolume-ofx-bridge. It also scans /Library/OFX/Plugins
		# and takes the FIRST bundle carrying an identifier, so an installed
		# copy would be measured instead of this build -- hence the manifest's
		# bundlePath is checked before anything is believed.
		OFXPROBE="${OFXPROBE:-$BRIDGE/build/ofxprobe}"
		if [ -x "$OFXPROBE" ]; then
			# The manifest echoes the --dir it was given, so give it a full path.
			here=$(cd "$BUILD" && pwd)
			manifest=$("$OFXPROBE" --dir "$here" --manifest com.stoatworks.rosette 2>/dev/null)
			case "$manifest" in
				*"\"bundlePath\": \"$here/Rosette.ofx.bundle\""*) pass "a host finds com.stoatworks.rosette in this build" ;;
				*) fail "the host's com.stoatworks.rosette is not this build's -- check /Library/OFX/Plugins" ;;
			esac

			out=$("$OFXPROBE" --dir "$BUILD" --render com.stoatworks.rosette --size 640x360 2>&1)
			case "$out" in
				*"rendered 640x360"*) ;;
				*) fail "the OpenFX bundle does not render -- see: $OFXPROBE --dir $BUILD --render com.stoatworks.rosette" ;;
			esac
			changed=$(printf '%s\n' "$out" | sed -n 's/^ *\([0-9][0-9]*\) of [0-9]* bytes differ.*/\1/p')
			if [ -n "$changed" ] && [ "$changed" -gt 0 ]; then
				pass "renders, and prints ($changed bytes of the frame changed)"
			else
				fail "the OpenFX bundle renders its input unchanged"
			fi

			# Choosing a preset is a user edit; the plugin's changedParam must
			# write the row into the controls. Riso 2-Colour turns the yellow
			# and black plates off.
			out=$("$OFXPROBE" --dir "$BUILD" --render com.stoatworks.rosette --size 64x36 --edit preset=3 2>&1)
			case "$out" in
				*"plugin set plateK = 0"*) pass "a preset writes its row into the controls" ;;
				*) fail "choosing a preset changed nothing" ;;
			esac
		else
			printf '   skipped: ofxprobe not built at %s\n' "$OFXPROBE"
		fi

		# Resolve's Fusion page reports the frame rate on the effect but not
		# on its clips, and the first build, which read a clip's, let the
		# Support library's exception out of render(), which Resolve showed as
		# every frame of the comp failing. A probe with `--quirks fusion` is
		# stricter than Fusion: it withholds the effect's rate too, so this
		# renders with no host frame rate at all, on the 24 fps fallback.
		# OFXHOST names one (the fleet's extended test host); the bridge's own
		# ofxprobe is used if it has learned the flag. Skipped otherwise.
		QPROBE="${OFXHOST:-$OFXPROBE}"
		qhelp=$("$QPROBE" --help 2>&1)
		case "$qhelp" in
			*"--quirks"*)
				qargs=( --dir "$BUILD" --render com.stoatworks.rosette --size 320x180
				        --set pressWander=0.5 --time 37 )
				case "$qhelp" in *"--no-system-dirs"*) qargs=( --no-system-dirs "${qargs[@]}" ) ;; esac
				fusion=$("$QPROBE" "${qargs[@]}" --quirks fusion 2>&1)
				at24=$("$QPROBE" "${qargs[@]}" --frame-rate 24 2>&1)
				fhash=$(printf '%s\n' "$fusion" | sed -n 's/.*out hash *fnv1a64 \([0-9a-f]*\).*/\1/p')
				hash24=$(printf '%s\n' "$at24" | sed -n 's/.*out hash *fnv1a64 \([0-9a-f]*\).*/\1/p')
				case "$fusion" in
					*"rendered 320x180"*)
						if [ -n "$fhash" ] && [ "$fhash" = "$hash24" ]; then
							pass "renders with no host frame rate (--quirks fusion), exactly as at 24 fps"
						elif [ -n "$fhash" ]; then
							fail "renders with no host frame rate, but not as at 24 fps ($fhash against $hash24)"
						else
							pass "renders with no host frame rate (--quirks fusion)"
						fi ;;
					*) fail "does not render with no host frame rate -- how the first build failed in Resolve's Fusion page"
					   printf '%s\n' "$fusion" | grep -i 'fail' | sed 's/^/       /' ;;
				esac
				;;
			*) printf '   skipped: no ofxprobe with --quirks (set OFXHOST to one) -- the Fusion case is unchecked\n' ;;
		esac
	fi
fi

step "bench"
"$RZTEST" --bench --frames 60 2>&1 | sed -n '3,8p' | sed 's/^/   /'

printf '\n'
if [ "$failures" -eq 0 ]; then
	printf '\033[32mall checks passed\033[0m\n'
else
	printf '\033[31m%d check(s) failed\033[0m\n' "$failures"
fi
exit $(( failures > 0 ? 1 : 0 ))
