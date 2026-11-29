#!/bin/sh
# CI check of the built app: runs a whole pretend-keyboard reset against
# pretend bootloader drives and takes screenshots along the way. The app knows
# only a made-up keyboard then (Targets.pretend).
#   ./smoke.sh <folder for the screenshots>
set -eu
cd "$(dirname "$0")"
shots="$1"
work="$(mktemp -d)"
mkdir -p "$shots" "$work/firmware" "$work/volumes"
app="build/Keyboard Writer.app/Contents/MacOS/KeyboardWriter"

for name in "pretend_dongle extra_shield-fake_alpha__zmk-zmk" pretend_left \
    pretend_right-fake_beta__zmk-zmk settings_reset-fake_beta__zmk-zmk settings_reset-fake_alpha__zmk-zmk; do
    echo "$name" > "$work/firmware/$name.uf2"
done
# A long name, to see it wrap.
zip="$work/Pretend firmware with a name so long that it needs a good deal more than one line and even more than two of them.zip"
(cd "$work/firmware" && zip -q "$zip" ./*.uf2)

shot() { screencapture -x "$shots/$1.png" || echo "no screenshot: $1"; }

# plug <drive name> <INFO_UF2.TXT text> <file expected>: a board that restarts once it has the file
plug() {
    mkdir "$work/volumes/$1"
    echo "$2" > "$work/volumes/$1/INFO_UF2.TXT"
    for _ in $(seq 100); do
        if [ -f "$work/volumes/$1/$3.uf2" ]; then
            rm -r "$work/volumes/$1"
            echo "flashed: $3"
            sleep 2  # stay away long enough for the app to see it restart
            return
        fi
        sleep 0.2
    done
    echo "FAILED: $3 never arrived on $1" >&2
    exit 1
}

# With no firmware named it asks the config repo for its builds. That needs
# the network (and GITHUB_TOKEN, on CI's shared machines), so it is only a
# picture, not a check.
"$app" --volumes "$work/volumes" --keyboard pretend &
builds=$!
sleep 8
shot 0-builds
kill $builds

"$app" --firmware "$zip" --volumes "$work/volumes" --keyboard pretend --leave-out right &
setup=$!
sleep 4
shot 1-setup
kill $setup

"$app" --firmware "$zip" --volumes "$work/volumes" --keyboard pretend --reset --start &
run=$!
trap 'kill $run 2>/dev/null || true' EXIT
sleep 4
shot 2-dongle
plug FAKE-ALPHA "Model: fakeboard-alpha" settings_reset-fake_alpha__zmk-zmk
plug FAKE-ALPHA "Model: fakeboard-alpha" "pretend_dongle extra_shield-fake_alpha__zmk-zmk"
sleep 2
shot 3-left

# the wrong board must be left alone
mkdir "$work/volumes/FAKE-ALPHA"
echo "Model: fakeboard-alpha" > "$work/volumes/FAKE-ALPHA/INFO_UF2.TXT"
sleep 2
shot 4-wrong-board
[ "$(ls "$work/volumes/FAKE-ALPHA")" = "INFO_UF2.TXT" ] || { echo "FAILED: copied onto the wrong board" >&2; exit 1; }
rm -r "$work/volumes/FAKE-ALPHA"

plug FAKE-BETA "Model: fakeboard-beta" settings_reset-fake_beta__zmk-zmk
sleep 2
shot 5-left-again
plug FAKE-BETA "Model: fakeboard-beta" pretend_left
plug FAKE-BETA "Model: fakeboard-beta" settings_reset-fake_beta__zmk-zmk
plug FAKE-BETA "Model: fakeboard-beta" pretend_right-fake_beta__zmk-zmk
sleep 2
shot 6-finished
kill -0 $run || { echo "FAILED: the app is no longer running" >&2; exit 1; }
echo "smoke test passed"
