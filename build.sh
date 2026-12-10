#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-0.8.0}"
ARCH="${ARCH:-x86_64}"
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"

BUILD_DIR="$ROOT/build"
DIST_DIR="$ROOT/dist"
APPDIR="$ROOT/AppDir"
DEPS_DIR="$ROOT/.deps"
UI_DIR="$DEPS_DIR/ui"

BIN="$BUILD_DIR/r2box"
ICON="$ROOT/r2box.png"

# The pinned, tested toolchain. Both values are part of the release contract:
# ui-old is the only branch compatible with this app, and the patch below is
# written against exactly this revision of the V compiler's gg/fontstash.
UI_BASE_COMMIT="4f9625ff995e539ee570f2523908f46b82a92582"
UI_PATCH="$ROOT/patches/ui-0.5.3.patch"
V_EXPECTED="V 0.5.3"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

command -v v >/dev/null 2>&1 || fail "V compiler not found in PATH."
command -v git >/dev/null 2>&1 || fail "git not found in PATH (needed for 'v install --locked' and 'git apply')."
[[ -f "$ROOT/main.v" ]] || fail "main.v not found in $ROOT"
[[ -f "$ICON" ]] || fail "r2box.png not found in $ROOT"
[[ -f "$UI_PATCH" ]] || fail "patches/ui-0.5.3.patch not found in $ROOT"

V_VERSION="$(v version 2>&1 | head -1)"
if [[ "$V_VERSION" != "$V_EXPECTED"* ]]; then
  if [[ "${ALLOW_V_MISMATCH:-0}" == "1" ]]; then
    echo "WARNING: V is '${V_VERSION}', expected '${V_EXPECTED}' (continuing: ALLOW_V_MISMATCH=1)" >&2
  else
    fail "V is '${V_VERSION}', expected '${V_EXPECTED}'. The ui patch targets that exact compiler; set ALLOW_V_MISMATCH=1 to override."
  fi
fi

APPIMAGETOOL=""
# Search order: PATH, then a copy owned by this project's environment, then ~/.local/bin.
# The copy under ~/.local/opt exists so a R2Box build does not depend on another project's tree.
for candidate in "$(command -v appimagetool 2>/dev/null || true)" \
                 "$HOME/.local/opt/appimagetool/appimagetool" \
                 "$HOME/.local/bin/appimagetool"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    APPIMAGETOOL="$candidate"
    break
  fi
done
if [[ -z "$APPIMAGETOOL" ]]; then
  fail "appimagetool not found (looked on PATH, ~/.local/opt/appimagetool/, ~/.local/bin/)."
fi

echo "==> Resolving pinned ui@${UI_BASE_COMMIT:0:8} into .deps (global ~/.vmodules is never touched)"
rm -rf "$DEPS_DIR"
mkdir -p "$DEPS_DIR"
if ! VMODULES="$DEPS_DIR" v install --locked; then
  fail "'v install --locked' failed; .deps/ui is not usable, refusing to continue."
fi

[[ -d "$UI_DIR/.git" ]] || fail ".deps/ui is not a git checkout; refusing to patch."

INSTALLED_COMMIT="$(git -C "$UI_DIR" rev-parse HEAD 2>/dev/null || true)"
if [[ "$INSTALLED_COMMIT" != "$UI_BASE_COMMIT" ]]; then
  fail ".deps/ui is at '${INSTALLED_COMMIT:-unknown}', expected '$UI_BASE_COMMIT'. Refusing to apply the patch to a different revision."
fi

if [[ -n "$(git -C "$UI_DIR" status --porcelain)" ]]; then
  fail ".deps/ui has local modifications right after install; refusing to patch on top of unknown state."
fi

echo "==> Applying patches/ui-0.5.3.patch"
if ! git -C "$UI_DIR" apply --check "$UI_PATCH"; then
  fail "patch does not apply cleanly to $UI_BASE_COMMIT; refusing a partial patch."
fi
if ! git -C "$UI_DIR" apply "$UI_PATCH"; then
  fail "patch application failed after a successful --check; aborting."
fi

PATCH_SHA="$(sha256sum "$UI_PATCH" | cut -d' ' -f1)"

echo "==> Verifying main.v is formatted (the release tree must match the commit)"
# Deliberately does NOT reformat: an artifact built from a working tree that the build
# itself rewrote is not tied to a commit. Formatting is the author's job, before committing.
if ! v fmt -verify "$ROOT/main.v"; then
  fail "main.v is not 'v fmt' clean. Run 'v fmt -w main.v' and commit that, then rebuild."
fi
if [[ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null || true)" ]]; then
  echo "NOTE: working tree is dirty; BUILD-INFO will record the revision with a '+dirty' suffix." >&2
fi

echo "==> Building production binary against patched ui"
mkdir -p "$BUILD_DIR" "$DIST_DIR"
if ! VMODULES="$DEPS_DIR" v -prod -o "$BIN" "$ROOT/main.v"; then
  fail "production build failed."
fi
[[ -x "$BIN" ]] || fail "production build produced no binary at $BIN"

echo "==> Checking dynamic libraries"
if ldd "$BIN" | grep -q "not found"; then
  ldd "$BIN" | grep "not found" >&2
  fail "missing runtime libraries (see above)."
fi

echo "==> Creating fresh AppDir"
rm -rf "$APPDIR"
mkdir -p \
  "$APPDIR/usr/bin" \
  "$APPDIR/usr/share/applications" \
  "$APPDIR/usr/share/icons/hicolor/256x256/apps"

cp "$BIN" "$APPDIR/usr/bin/r2box"
cp "$ICON" "$APPDIR/r2box.png"
cp "$ICON" "$APPDIR/usr/share/icons/hicolor/256x256/apps/r2box.png"

cat > "$APPDIR/AppRun" <<'EOF'
#!/bin/sh
APPDIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
exec "$APPDIR/usr/bin/r2box" "$@"
EOF
chmod 755 "$APPDIR/AppRun"

cat > "$APPDIR/r2box.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=R2Box
Comment=Experimental Cloudflare R2 / S3 desktop client
Exec=r2box
Icon=r2box
Terminal=false
Categories=Network;Utility;
EOF

cp "$APPDIR/r2box.desktop" "$APPDIR/usr/share/applications/r2box.desktop"
ln -sfn r2box.png "$APPDIR/.DirIcon"

echo "==> Testing AppRun"
"$APPDIR/AppRun" &
TEST_PID=$!
sleep 2

if kill -0 "$TEST_PID" 2>/dev/null; then
  kill "$TEST_PID" 2>/dev/null || true
  wait "$TEST_PID" 2>/dev/null || true
  echo "AppRun started successfully."
else
  wait "$TEST_PID" || fail "AppRun exited with an error."
fi

R2BOX_COMMIT="unknown"
if [[ -d "$ROOT/.git" ]]; then
  R2BOX_COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
  if [[ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]]; then
    R2BOX_COMMIT="${R2BOX_COMMIT}+dirty"
  fi
fi

echo "==> Writing build provenance"
{
  echo "r2box version: ${VERSION}"
  echo "architecture: ${ARCH}"
  echo "built (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "V compiler: ${V_VERSION}"
  echo "vlang/ui base commit: ${UI_BASE_COMMIT}"
  echo "vlang/ui patch: patches/ui-0.5.3.patch sha256=${PATCH_SHA}"
  while IFS= read -r patched; do
    [[ -z "$patched" ]] && continue
    echo "vlang/ui patched file: ${patched} sha256=$(sha256sum "$UI_DIR/$patched" | cut -d' ' -f1)"
  done < <(grep '^+++ b/' "$UI_PATCH" | sed 's#^+++ b/##')
  echo "r2box git revision: ${R2BOX_COMMIT}"
} > "$APPDIR/BUILD-INFO.txt"
cp "$APPDIR/BUILD-INFO.txt" "$DIST_DIR/BUILD-INFO-${VERSION}.txt"
cat "$APPDIR/BUILD-INFO.txt"

OUTPUT="$DIST_DIR/R2Box-${VERSION}-${ARCH}.AppImage"

echo "==> Building AppImage"
ARCH="$ARCH" "$APPIMAGETOOL" "$APPDIR" "$OUTPUT" || fail "appimagetool failed."

chmod +x "$OUTPUT"

echo
echo "DONE"
echo "AppImage: $OUTPUT"
echo "sha256:   $(sha256sum "$OUTPUT" | cut -d' ' -f1)"
echo
echo "Run:"
echo "  \"$OUTPUT\""
echo
echo "NOTE: xclip is still expected on the host for R2Box Paste buttons."
