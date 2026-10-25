#!/bin/bash
#
# bundle-backend.sh — assemble the self-contained Python backend inside MVDemixer.app
#
# Copies the repo venv + its Python.framework + backend sources + model + a
# static ffmpeg into $TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Resources/backend.
#
# The 1.3GB venv is NEVER committed to git; this script copies it at build time.
# Idempotent and incremental (rsync); the install_name_tool surgery is skipped
# when already applied.
#
# As an Xcode Run Script phase it uses $SRCROOT / $TARGET_BUILD_DIR /
# $CONTENTS_FOLDER_PATH. Standalone:
#   REPO_ROOT=/path/to/repo DEST_DIR=/path/to/MVDemixer.app ./bundle-backend.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"

if [ -n "${DEST_DIR:-}" ]; then
    BACKEND="$DEST_DIR"
elif [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${CONTENTS_FOLDER_PATH:-}" ]; then
    BACKEND="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Resources/backend"
else
    echo "error: set DEST_DIR, or run as an Xcode Run Script phase" >&2
    exit 1
fi

VENV_SRC="$REPO_ROOT/venv"
if [ ! -x "$VENV_SRC/bin/python" ]; then
    echo "error: backend venv not found at $VENV_SRC" >&2
    echo "See SETUP.md for the one-time backend setup." >&2
    exit 1
fi

VENV="$BACKEND/venv"
FW="$BACKEND/Python.framework/Versions"
LIB="$BACKEND/lib"
BIN="$BACKEND/bin"
mkdir -p "$BACKEND" "$LIB" "$BIN"

PYVER="$("$VENV_SRC/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
echo "[bundle-backend] repo=$REPO_ROOT dest=$BACKEND python=$PYVER"

# --- 1. venv (incremental) -------------------------------------------------
echo "[bundle-backend] rsync venv..."
rsync -a --delete \
    --exclude '__pycache__/' --exclude '*.pyc' --exclude '*.pyo' \
    "$VENV_SRC/" "$VENV/"

# --- 2. Python.framework (the venv's stdlib lives here) --------------------
FW_BIN_REAL="$(readlink -f "$VENV_SRC/bin/python$PYVER")"
FW_ROOT="$(cd "$(dirname "$FW_BIN_REAL")/../../.." && pwd)"   # .../Python.framework
echo "[bundle-backend] rsync Python.framework from $FW_ROOT..."
rsync -a --delete --exclude 'Headers' "$FW_ROOT/Versions/$PYVER/" "$FW/$PYVER/"

# The venv's bin/python was a symlink into /opt/homebrew (sandbox-blocked,
# and absent on user machines). Replace it with a real copy of the framework
# binary and repoint its framework load to the in-bundle copy.
# The venv's bin/python is a symlink into /opt/homebrew. cp FOLLOWS dest
# symlinks by default, so remove it first — otherwise we'd overwrite the
# Homebrew binary itself (this actually happened once; brew reinstall fixed it).
rm -f "$VENV/bin/python$PYVER"
cp -f "$FW/$PYVER/bin/python$PYVER" "$VENV/bin/python$PYVER"
ln -sf "python$PYVER" "$VENV/bin/python3"
ln -sf "python$PYVER" "$VENV/bin/python"
ABS_FW_PY="$(otool -L "$VENV/bin/python$PYVER" | grep 'Python\.framework' | grep -v '@executable_path' | awk '{print $1}' | head -1)"
if [ -z "$ABS_FW_PY" ]; then
    echo "error: could not find the absolute Python.framework load in $VENV/bin/python$PYVER" >&2
    otool -L "$VENV/bin/python$PYVER" >&2
    exit 1
fi
if [ -n "$ABS_FW_PY" ] && ! otool -L "$VENV/bin/python$PYVER" | grep -q '@executable_path'; then
    install_name_tool -change "$ABS_FW_PY" \
        "@executable_path/../../Python.framework/Versions/$PYVER/Python" \
        "$VENV/bin/python$PYVER"
    echo "[bundle-backend] repointed python binary at bundled framework"
fi
# Keep pyvenv.cfg honest (absolute homebrew paths must not ship)
sed -i '' "s|^home = .*|home = $FW/bin|" "$VENV/pyvenv.cfg" 2>/dev/null || true

# --- 3. Homebrew dylibs needed by the framework's extension modules --------
# (_ssl -> openssl, _hashlib -> libcrypto, _decimal -> mpdecimal,
#  _lzma -> xz, _sqlite3 -> sqlite). Staged into backend/lib and referenced
#  relatively so the sandbox is happy.
declare -a DEP_SRCS=(
    "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib"
    "/opt/homebrew/opt/openssl@3/lib/libcrypto.3.dylib"
    "/opt/homebrew/opt/mpdecimal/lib/libmpdec.4.dylib"
    "/opt/homebrew/opt/xz/lib/liblzma.5.dylib"
    "/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib"
)
for src in "${DEP_SRCS[@]}"; do
    if [ ! -f "$src" ]; then
        echo "error: missing $src (Homebrew package removed?)" >&2
        exit 1
    fi
    cp -f "$src" "$LIB/"
done
for lib in "$LIB"/*.dylib; do
    base="$(basename "$lib")"
    install_name_tool -id "@executable_path/../../lib/$base" "$lib"
    for ref in $(otool -L "$lib" | awk '/\/opt\/homebrew\// {print $1}'); do
        rbase="$(basename "$ref")"
        if [ ! -f "$LIB/$rbase" ]; then
            echo "error: chained dep $rbase of $base was not staged" >&2
            exit 1
        fi
        install_name_tool -change "$ref" "@loader_path/$rbase" "$lib"
    done
done
# Point the framework's lib-dynload modules at the staged libs.
for so in "$FW/$PYVER/lib/python$PYVER/lib-dynload"/*.so; do
    for ref in $(otool -L "$so" | awk '/\/opt\/homebrew\// {print $1}'); do
        rbase="$(basename "$ref")"
        if [ ! -f "$LIB/$rbase" ]; then
            echo "error: $so needs $rbase, which was not staged" >&2
            exit 1
        fi
        install_name_tool -change "$ref" "@executable_path/../../lib/$rbase" "$so"
    done
done

# install_name_tool invalidates code signatures, and the macOS kernel
# SIGKILLs binaries with broken signatures. Re-sign ad-hoc now; the final
# .app gets its real signature (with entitlements) at the end of the build.
echo "[bundle-backend] re-signing patched binaries (ad-hoc)..."
codesign --force -s - "$VENV/bin/python$PYVER" 2>/dev/null
for f in "$LIB"/*.dylib "$FW/$PYVER/lib/python$PYVER/lib-dynload"/*.so; do
    codesign --force -s - "$f" 2>/dev/null || true
done

# Homebrew's venv/bin/python$PYVER is a 52KB shim that re-execs
# Python.framework/.../Resources/Python.app/Contents/MacOS/Python.
# Under the App Sandbox that re-exec dies with DYLD "Library not loaded"
# (the shim target carried an absolute /opt/homebrew LC_LOAD_DYLIB).
# Swap in the real binary so the venv's pyvenv.cfg is honored and no
# re-exec occurs. Idempotent: skips if already the real binary.
if otool -L "$VENV/bin/python$PYVER" 2>/dev/null | grep -q "@loader_path/../../../../Python"; then
    REALPY="$FW/$PYVER/Resources/Python.app/Contents/MacOS/Python"
    cp "$REALPY" "$VENV/bin/python$PYVER.new" && mv "$VENV/bin/python$PYVER.new" "$VENV/bin/python$PYVER"
    install_name_tool -change "@loader_path/../../../../Python" \
        "@loader_path/../../Python.framework/Versions/$PYVER/Python" \
        "$VENV/bin/python$PYVER"
    codesign --force -s - "$VENV/bin/python$PYVER" 2>/dev/null || true
fi

# The framework ships two more python binaries with the same absolute ref:
# Versions/$PYVER/bin/python$PYVER and Resources/Python.app/.../MacOS/Python.
# (The latter is what crashed with DYLD "Library not loaded" in the sandbox
# before this fix — something in the spawn chain execs it.)
for pybin in "$FW/$PYVER/bin/python$PYVER" \
             "$FW/$PYVER/Resources/Python.app/Contents/MacOS/Python"; do
    [ -f "$pybin" ] || continue
    for ref in $(otool -L "$pybin" | tail -n +2 | awk '/\/opt\/homebrew\// {print $1}'); do
        case "$pybin" in
            */bin/python*) new="@loader_path/../Python" ;;
            *) new="@loader_path/../../../../Python" ;;
        esac
        install_name_tool -change "$ref" "$new" "$pybin"
    done
    codesign --force -s - "$pybin" 2>/dev/null || true
done

# libpython dylibs reference the framework by absolute Homebrew path. Nothing
# in our backend loads them (the python binary links the framework's Python
# directly), but rewrite anyway so the stray-link scan is clean.
for lp in "$FW/$PYVER/lib/libpython$PYVER.dylib" \
          "$FW/$PYVER/lib/python$PYVER/config-$PYVER-darwin/libpython$PYVER.dylib"; do
    [ -f "$lp" ] || continue
    # Tidy the stale absolute install-ID too (nothing loads it, but keep the
    # binary self-describing).
    install_name_tool -id "@rpath/$(basename "$lp")" "$lp" 2>/dev/null || true
    for ref in $(otool -L "$lp" | tail -n +2 | awk '/\/opt\/homebrew\// {print $1}'); do
        case "$lp" in
            */lib/libpython*) new="@loader_path/../Python" ;;
            *) new="@loader_path/../../../Python" ;;
        esac
        install_name_tool -change "$ref" "$new" "$lp"
    done
    codesign --force -s - "$lp" 2>/dev/null || true
done

# --- 4. backend sources + model --------------------------------------------
cp -f "$REPO_ROOT/api.py" "$REPO_ROOT/app.py" "$REPO_ROOT/inference.py" "$REPO_ROOT/models.py" "$BACKEND/"
rsync -a --delete --exclude '__pycache__/' "$REPO_ROOT/demucs4/" "$BACKEND/demucs4/"
mkdir -p "$BACKEND/models"
cp -f "$REPO_ROOT/models/97d170e1-dbb4db15.th" "$REPO_ROOT/models/97d170e1-a778de4a.th" "$REPO_ROOT/models/97d170e1-e41a5468.th" "$BACKEND/models/" 2>/dev/null || cp -f "$REPO_ROOT/models/97d170e1-dbb4db15.th" "$BACKEND/models/"

# --- 5. static ffmpeg -------------------------------------------------------
FFMPEG_SRC="$SCRIPT_DIR/bin/ffmpeg"
if [ ! -x "$FFMPEG_SRC" ]; then
    echo "[bundle-backend] downloading static ffmpeg..."
    ARCH="$(uname -m)"
    tmpd="$(mktemp -d)"
    if [ "$ARCH" = "arm64" ]; then
        curl -sSL -o "$tmpd/ff.zip" "https://www.osxexperts.net/ffmpeg9arm.zip"
        want="arm64"
    else
        curl -sSL -o "$tmpd/ff.zip" "https://evermeet.cx/ffmpeg/ffmpeg-7.1.zip"
        want="x86_64"
    fi
    unzip -o -q "$tmpd/ff.zip" -d "$tmpd/ff"
    found="$(find "$tmpd/ff" -name ffmpeg -type f | head -1)"
    if [ -z "$found" ] || ! file "$found" | grep -q "$want"; then
        echo "error: downloaded ffmpeg is not a $want binary" >&2
        exit 1
    fi
    mkdir -p "$SCRIPT_DIR/bin"
    cp -f "$found" "$SCRIPT_DIR/bin/ffmpeg"
    chmod +x "$SCRIPT_DIR/bin/ffmpeg"
    rm -rf "$tmpd"
fi
cp -f "$FFMPEG_SRC" "$BIN/ffmpeg"
chmod +x "$BIN/ffmpeg"
codesign --force -s - "$BIN/ffmpeg" 2>/dev/null || true

# --- 6. verify --------------------------------------------------------------
echo "[bundle-backend] smoke-testing bundled python..."
export MVDEMIXER_BUNDLE_VENV="$VENV"
"$VENV/bin/python" -c "
import os, sys
v = os.environ['MVDEMIXER_BUNDLE_VENV']
assert os.path.realpath(sys.prefix) == os.path.realpath(v), sys.prefix
import ssl, hashlib, sqlite3, lzma, decimal, ctypes, json
print('stdlib ok, prefix=' + sys.prefix)
"
echo "[bundle-backend] scanning for stray absolute Homebrew links..."
strays=""
while IFS= read -r f; do
    if otool -L "$f" 2>/dev/null | grep -q '/opt/homebrew'; then
        strays="$strays $f"
    fi
done < <(find "$VENV" "$FW" -name '*.so' -o -name '*.dylib')
if [ -n "$strays" ]; then
    echo "error: absolute Homebrew refs remain in:$strays" >&2
    exit 1
fi
"$BIN/ffmpeg" -hide_banner -version 2>&1 | head -1
echo "[bundle-backend] done: $(du -sh "$BACKEND" | cut -f1) staged at $BACKEND"
