#!/bin/bash
#
# bundle-backend.sh — assemble the self-contained Python backend inside unMixer.app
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
#   REPO_ROOT=/path/to/repo DEST_DIR=/path/to/unMixer.app ./bundle-backend.sh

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
# $FW must be created too: the section 2 rsync target is
# $FW/$PYVER, two levels below $BACKEND, and the system rsync does
# not create missing intermediate directories — a clean build
# (fresh DerivedData) failed there while incremental builds, where
# the framework was already staged, masked it.
mkdir -p "$BACKEND" "$LIB" "$BIN" "$FW" "$VENV"

PYVER="$("$VENV_SRC/bin/python" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
echo "[bundle-backend] repo=$REPO_ROOT dest=$BACKEND python=$PYVER"

# --- 0. Nested-code signing ------------------------------------------------
# App Store validation (ITMS-90296) requires every executable inside the
# bundle to carry com.apple.security.app-sandbox=true. Xcode does not
# re-sign arbitrary files under Contents/Resources, and the ad-hoc
# re-signs below carried no entitlements — the Release archive shipped
# adhoc/linker-signed nested executables with no entitlements at all.
# Helpers launched by the sandboxed app inherit its sandbox only when
# signed with BOTH app-sandbox and inherit (Apple: Embedding a Helper
# Tool in a Sandboxed App). Libraries (.dylib/.so, including the
# framework Python binary) get identity-only signatures: entitlements
# belong on main executables, not on loaded libraries.
HELPER_ENTITLEMENTS="$SCRIPT_DIR/backend-helper.entitlements"
if [ ! -f "$HELPER_ENTITLEMENTS" ]; then
    echo "error: helper entitlements not found at $HELPER_ENTITLEMENTS" >&2
    exit 1
fi
# Signing identity: the build's identity in Release; ad-hoc when building
# unsigned (Debug, CODE_SIGNING_ALLOWED=NO) or when Xcode provides none.
# SIGNED_BUILD=1 only for a genuinely signed build (Release archive).
# Debug builds (CODE_SIGNING_ALLOWED=NO) and standalone runs get ad-hoc
# identity-only signatures: an ad-hoc helper carrying sandbox+inherit
# entitlements traps in libsecinit when launched outside a sandboxed
# parent, so Debug helpers must NOT carry entitlements — the app is
# unsigned there and the backend runs as an ordinary child process.
# Conversely, a signed build with no usable identity is a hard error:
# silently ad-hoc-signing a Release build would ship another 90296.
if [ "${CODE_SIGNING_ALLOWED:-}" = "NO" ]; then
    SIGN_IDENTITY="-"
    SIGNED_BUILD=0
else
    SIGN_IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-${CODE_SIGN_IDENTITY:-}}"
    if [ -z "$SIGN_IDENTITY" ] || [ "$SIGN_IDENTITY" = "-" ]; then
        if [ -n "${TARGET_BUILD_DIR:-}" ]; then
            echo "error: signed build but no code-signing identity available (EXPANDED_CODE_SIGN_IDENTITY/CODE_SIGN_IDENTITY empty) — refusing to ad-hoc sign a Release build" >&2
            exit 1
        fi
        echo "[bundle-backend] warning: no signing identity (standalone run) — ad-hoc signatures only" >&2
        SIGN_IDENTITY="-"
        SIGNED_BUILD=0
    else
        SIGNED_BUILD=1
    fi
fi
echo "[bundle-backend] signing nested code with identity: $SIGN_IDENTITY (signed build: $SIGNED_BUILD)"

sign_helper() {
    # Mach-O main executable: sandbox + inherit entitlements.
    codesign --force --sign "$SIGN_IDENTITY" --entitlements "$HELPER_ENTITLEMENTS" "$1"
}
sign_plain() {
    # Library / dylib / .so: identity only, no entitlements.
    codesign --force --sign "$SIGN_IDENTITY" "$1"
}
check_guard() {
    # Signed builds: both helper entitlements must be present.
    # Ad-hoc builds: the signature itself must at least verify.
    if [ "$SIGNED_BUILD" = 1 ]; then
        ent="$(codesign -d --entitlements :- "$1" 2>/dev/null || true)"
        case "$ent" in
            *com.apple.security.app-sandbox*com.apple.security.inherit*) ;;
            *) echo "error: $1 lacks helper entitlements" >&2; exit 1 ;;
        esac
    else
        codesign -v "$1" 2>/dev/null || { echo "error: $1 signature invalid" >&2; exit 1; }
    fi
}

validate_framework_links() {
    # Exact relative targets; a wrong target fails the build.
    [ "$(readlink "$BACKEND/Python.framework/Versions/Current")" = "$PYVER" ] || { echo "error: Versions/Current is not $PYVER" >&2; exit 1; }
    [ "$(readlink "$BACKEND/Python.framework/Python")" = "Versions/Current/Python" ] || { echo "error: framework Python link wrong" >&2; exit 1; }
    [ "$(readlink "$BACKEND/Python.framework/Resources")" = "Versions/Current/Resources" ] || { echo "error: framework Resources link wrong" >&2; exit 1; }
    [ "$(readlink "$BACKEND/Python.framework/Headers")" = "Versions/Current/Headers" ] || { echo "error: framework Headers link wrong" >&2; exit 1; }
    [ "$(readlink "$BACKEND/Python.framework/Versions/$PYVER/Headers")" = "include/python$PYVER" ] || { echo "error: framework version Headers link wrong" >&2; exit 1; }
    # site-packages must resolve inside the bundle to an existing dir.
    resolved="$(readlink -f "$BACKEND/Python.framework/Versions/$PYVER/lib/python$PYVER/site-packages")"
    [ -d "$resolved" ] || { echo "error: site-packages dangling: $resolved" >&2; exit 1; }
    case "$resolved" in
        "$BACKEND"/*) ;;
        *) echo "error: site-packages escapes bundle: $resolved" >&2; exit 1 ;;
    esac
    # Every symlink in the staged backend must exist and stay inside it.
    while IFS= read -r -d '' l; do
        [ -e "$l" ] || { echo "error: dangling symlink: $l" >&2; exit 1; }
        t="$(readlink -f "$l")"
        case "$t" in
            "$BACKEND"/*) ;;
            *) echo "error: symlink escapes bundle: $l -> $t" >&2; exit 1 ;;
        esac
    done < <(find "$BACKEND" -type l -print0)
}
validate_exec_bits() {
    # After pruning/chmod, only Mach-O code may carry an exec bit.
    while IFS= read -r -d '' f; do
        kind="$(file -b "$f" 2>/dev/null || echo "")"
        case "$kind" in
            *Mach-O*) ;;
            *) echo "error: non-Mach-O executable-bit file remains: $f ($kind)" >&2; exit 1 ;;
        esac
    done < <(find "$BACKEND" -type f -perm -111 -print0)
}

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
# SIGKILLs binaries with broken signatures. Re-sign now (identity from
# the signing setup above); the final pass in 5b re-signs everything
# with helper entitlements after all rewrites — Xcode does not re-sign
# files under Contents/Resources.
echo "[bundle-backend] re-signing patched binaries..."
sign_plain "$VENV/bin/python$PYVER" 2>/dev/null || true
for f in "$LIB"/*.dylib "$FW/$PYVER/lib/python$PYVER/lib-dynload"/*.so; do
    sign_plain "$f" 2>/dev/null || true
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
    sign_plain "$VENV/bin/python$PYVER" 2>/dev/null || true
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
    sign_plain "$pybin" 2>/dev/null || true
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
    sign_plain "$lp" 2>/dev/null || true
done

# --- 4. backend sources + model --------------------------------------------
cp -f "$REPO_ROOT/api.py" "$REPO_ROOT/app.py" "$REPO_ROOT/inference.py" "$REPO_ROOT/models.py" "$BACKEND/"
rsync -a --delete --exclude '__pycache__/' "$REPO_ROOT/demucs4/" "$BACKEND/demucs4/"
mkdir -p "$BACKEND/models"
cp -f "$REPO_ROOT/models/97d170e1-dbb4db15.th" "$REPO_ROOT/models/97d170e1-a778de4a.th" "$REPO_ROOT/models/97d170e1-e41a5468.th" "$BACKEND/models/" 2>/dev/null || cp -f "$REPO_ROOT/models/97d170e1-dbb4db15.th" "$BACKEND/models/"

# --- 5. static ffmpeg -------------------------------------------------------
# Audit batch 4 (H4): the download is pinned to an exact version AND a
# SHA-256, verified BEFORE the binary is used or signed. The old code
# fetched a floating "latest" archive (the arm64 URL did not even name
# a version) and re-signed whatever arrived, which laundered an
# unverified binary into a trusted one. A hash mismatch fails the
# build closed — there is no fallback download and no signing of an
# unverified file. Pins recorded from downloads verified on the build
# machine (archive contents checked after hashing).
FFMPEG_ARM_VERSION="6.1.1"   # eugeneware/ffmpeg-static release b6.1.1
FFMPEG_ARM_URL="https://github.com/eugeneware/ffmpeg-static/releases/download/b6.1.1/ffmpeg-darwin-arm64.gz"
FFMPEG_ARM_SHA256="8923876afa8db5585022d7860ec7e589af192f441c56793971276d450ed3bbfa"
FFMPEG_ARM_BIN_SHA256="a90e3db6a3fd35f6074b013f948b1aa45b31c6375489d39e572bea3f18336584"
FFMPEG_X64_VERSION="7.1"
FFMPEG_X64_URL="https://evermeet.cx/ffmpeg/ffmpeg-7.1.zip"
FFMPEG_X64_SHA256="5a1303c7babaffff3c32c141ff49c7f44bd3b3b3e7dcea992fd7d04b6558ef43"
FFMPEG_X64_BIN_SHA256="31b54ce40088787bc967d9938863a28a6bed0fdf54c42f51f04e1e178b35d536"

verify_sha256() {
    # $1 = file, $2 = expected sha256. Fail closed on any mismatch.
    local actual
    actual="$(shasum -a 256 "$1" | awk '{print $1}')"
    if [ "$actual" != "$2" ]; then
        echo "error: SHA-256 mismatch for $1 (expected $2, got $actual); refusing to bundle or sign it" >&2
        exit 1
    fi
}

FFMPEG_SRC="$SCRIPT_DIR/bin/ffmpeg"
if [ ! -x "$FFMPEG_SRC" ]; then
    echo "[bundle-backend] downloading pinned static ffmpeg..."
    ARCH="$(uname -m)"
    tmpd="$(mktemp -d)"
    if [ "$ARCH" = "arm64" ]; then
        curl -sSL -o "$tmpd/ff.gz" "$FFMPEG_ARM_URL"
        verify_sha256 "$tmpd/ff.gz" "$FFMPEG_ARM_SHA256"
        gzip -dc "$tmpd/ff.gz" > "$tmpd/ffmpeg"
        found="$tmpd/ffmpeg"
        want="arm64"
    else
        curl -sSL -o "$tmpd/ff.zip" "$FFMPEG_X64_URL"
        verify_sha256 "$tmpd/ff.zip" "$FFMPEG_X64_SHA256"
        unzip -o -q "$tmpd/ff.zip" -d "$tmpd/ff"
        found="$(find "$tmpd/ff" -name ffmpeg -type f | head -1)"
        want="x86_64"
    fi
    if [ -z "$found" ] || ! file "$found" | grep -q "$want"; then
        echo "error: downloaded ffmpeg is not a $want binary" >&2
        exit 1
    fi
    mkdir -p "$SCRIPT_DIR/bin"
    cp -f "$found" "$SCRIPT_DIR/bin/ffmpeg"
    chmod +x "$SCRIPT_DIR/bin/ffmpeg"
    rm -rf "$tmpd"
fi
# Audit batch 4 round 2 (H4): the BINARY is pinned too, not just
# the archive - verified here, after download/unzip (or for a binary
# left by an earlier build), always before the copy below and any
# signing. Fail closed on mismatch.
case "$(uname -m)" in
    arm64) verify_sha256 "$FFMPEG_SRC" "$FFMPEG_ARM_BIN_SHA256" ;;
    *)     verify_sha256 "$FFMPEG_SRC" "$FFMPEG_X64_BIN_SHA256" ;;
esac
cp -f "$FFMPEG_SRC" "$BIN/ffmpeg"
chmod +x "$BIN/ffmpeg"
sign_plain "$BIN/ffmpeg" 2>/dev/null || true

# --- 5.5. App Store bundle hygiene -------------------------------------------
# Second upload rejection (ITMS-90332/90291/90292/90284, build 2):
# (1) The staged Python.framework is not a well-formed framework: section 2
#     rsyncs only Versions/$PYVER/ and excludes Headers, so the staged
#     copy has no Versions/Current and no top-level Python/Resources/
#     Headers links. Reconstruct them here, relative and resolving
#     inside the bundle, mirroring the standard framework layout.
# (2) Homebrew's framework site-packages symlink resolves outside the
#     backend dir to a path that does not exist in the bundle
#     (ITMS-90332). Repoint it at the venv's real site-packages, the
#     only package set in the bundle.
# (3) Prune files never needed at runtime from the STAGED copy only,
#     and strip the executable bit from every remaining non-Mach-O
#     file: App Store validation treats any executable-bit file as an
#     executable that must be signed with the provisioning certificate
#     (ITMS-90284 named .py/.sh/console scripts). Only Mach-O
#     executables and libraries keep their bits. Nothing is deleted
#     from the source venv/framework.
echo "[bundle-backend] pruning dead weight + fixing framework layout..."
FW_DIR="$BACKEND/Python.framework"
FW_VER="$FW_DIR/Versions/$PYVER"
# (1) Framework symlinks (relative, idempotent; ln -sfn replaces).
ln -sfn "$PYVER" "$FW_DIR/Versions/Current"
ln -sfn "Versions/Current/Python" "$FW_DIR/Python"
ln -sfn "Versions/Current/Resources" "$FW_DIR/Resources"
ln -sfn "Versions/Current/Headers" "$FW_DIR/Headers"
ln -sfn "include/python$PYVER" "$FW_VER/Headers"
# (2) site-packages: replace the dangling Homebrew-relative link.
rm -f "$FW_VER/lib/python$PYVER/site-packages"
ln -sfn "../../../../../venv/lib/python$PYVER/site-packages" \
    "$FW_VER/lib/python$PYVER/site-packages"
# (3a) Delete never-executed tooling from the staged copy only.
#      Evidence: BackendManager executes only venv/bin/python and
#      backend/bin/ffmpeg by path; model runners use external venvs;
#      no code imports test/turtledemo/lib2to3 or invokes pip/idle/2to3.
rm -rf \
    "$FW_VER/lib/python$PYVER/test" \
    "$FW_VER/lib/python$PYVER/turtledemo" \
    "$FW_VER/lib/python$PYVER/lib2to3" \
    "$FW_VER/share/doc" \
    "$FW_VER/bin/2to3-$PYVER" "$FW_VER/bin/idle$PYVER" \
    "$FW_VER/bin/pip3" "$FW_VER/bin/pip3.$PYVER" \
    "$FW_VER/bin/pydoc$PYVER" "$FW_VER/bin/python$PYVER-config" \
    "$FW_VER/lib/python$PYVER/config-$PYVER-darwin/install-sh" \
    "$FW_VER/lib/python$PYVER/config-$PYVER-darwin/makesetup" \
    "$FW_VER/lib/python$PYVER/config-$PYVER-darwin/python-config.py"
#      Console scripts in venv/bin: keep only the python entry points
#      (python3.12 binary + python/python3 symlinks). Everything else
#      is a pip-installed wrapper never executed by path at runtime
#      (packages are imported as modules: demucs, fastapi/uvicorn, ...).
find "$VENV/bin" -maxdepth 1 -type f -perm -111 ! -name 'python*' -delete
#      Stale code-signature seals created during builds go stale after
#      any prune/rewrite; individual Mach-O signatures are re-applied
#      in section 7 and Xcode re-seals the app bundle on signing.
rm -rf "$FW_VER/_CodeSignature" \
       "$FW_VER/Resources/Python.app/Contents/_CodeSignature"
# (3b) Strip exec bits from every remaining non-Mach-O regular file.
while IFS= read -r -d '' f; do
    kind="$(file -b "$f" 2>/dev/null || echo "")"
    case "$kind" in
        *Mach-O*) ;;
        *) chmod a-x "$f" ;;
    esac
done < <(find "$BACKEND" -type f -perm -111 -print0)
validate_framework_links
validate_exec_bits
echo "[bundle-backend] pruned staged backend to $(du -sh "$BACKEND" | cut -f1)"

# --- 6. verify (execution checks BEFORE helper-entitlement signing) ---
# An entitled helper traps in libsecinit when launched outside a
# sandboxed parent, so the smoke test and ffmpeg probe run here,
# while the helpers are still plain-signed. Entitlements are applied
# in section 7 and verified with codesign only, never by execution.
echo "[bundle-backend] smoke-testing bundled python..."
export UNMIXER_BUNDLE_VENV="$VENV"
"$VENV/bin/python" -c "
import os, sys
v = os.environ['UNMIXER_BUNDLE_VENV']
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
# --- 7. Sign ALL nested Mach-O code (final, authoritative) --------------
# Must run AFTER every install_name_tool rewrite and copy above, and
# AFTER every execution check in section 6: rewriting invalidates
# signatures, and entitled helpers trap when launched standalone.
# In signed builds, executables get helper entitlements (app-sandbox +
# inherit) and libraries get identity-only signatures; in ad-hoc/Debug
# builds everything gets identity-only signatures so the backend still
# runs under an unsigned parent (see SIGNED_BUILD in section 0).
# Enumeration is by Mach-O file type, not by name, so helpers ITMS-90296
# did not name are covered too. Strict: a signing failure here fails the
# build instead of shipping another entitlement-less executable.
echo "[bundle-backend] signing nested Mach-O code..."
helper_count=0
lib_count=0
while IFS= read -r -d '' f; do
    kind="$(file -b "$f" 2>/dev/null || echo "")"
    case "$kind" in
        *executable*)
            if [ "$SIGNED_BUILD" = 1 ]; then
                sign_helper "$f"
            else
                sign_plain "$f"
            fi
            helper_count=$((helper_count + 1))
            ;;
        *"dynamically linked shared library"*|*bundle*)
            sign_plain "$f"
            lib_count=$((lib_count + 1))
            ;;
    esac
done < <(find "$BACKEND" -type f \( -perm -111 -o -name '*.dylib' -o -name '*.so' \) -print0)
echo "[bundle-backend] signed $helper_count helper executables + $lib_count libraries"
# Regression guard: the exact paths ITMS-90296 named must carry both
# helper entitlements. Fail the build if any does not.
for rel in \
    "Python.framework/Versions/$PYVER/Resources/Python.app/Contents/MacOS/Python" \
    "Python.framework/Versions/$PYVER/bin/python$PYVER" \
    "bin/ffmpeg" \
    "venv/bin/python$PYVER"; do
    check_guard "$BACKEND/$rel"
done
for f in "$BACKEND/venv/lib/python$PYVER/site-packages/torch/bin/protoc"* \
         "$BACKEND/venv/lib/python$PYVER/site-packages/torch/bin/torch_shm_manager"; do
    [ -f "$f" ] || continue
    check_guard "$f"
done

validate_framework_links
validate_exec_bits
echo "[bundle-backend] done: $(du -sh "$BACKEND" | cut -f1) staged at $BACKEND"
