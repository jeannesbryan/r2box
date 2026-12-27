# R2Box

R2Box is an experimental desktop client for Cloudflare R2 and S3-compatible object storage, written in [V](https://vlang.io/) with [V UI](https://github.com/vlang/ui).

> [!WARNING]
> **R2Box is experimental software. Expect bugs.**
> It is a personal/open-source experiment built on a young GUI toolkit and is not intended to be treated as a production-grade replacement for mature S3 clients. Back up important data, use appropriately scoped credentials, and test destructive operations carefully.

R2Box focuses on a small desktop workflow: connect, browse, upload, download, inspect, copy, move/rename, and delete. R2Box also supports sequential transfer queues, cancellation, and retrying failed transfers

## Features

*   **Connection & Browser:** Cloudflare R2 / S3-compatible endpoint support, prefix/folder-style navigation, local filtering, S3 continuation-token pagination, and detailed object metadata inspection.
*   **Upload:** Internal local file picker, drag-and-drop support, multi-file staging, sequential background upload worker, multipart uploads for larger files, queue cancellation, and failed upload retries.
*   **Download:** XDG-aware Downloads directory integration, range/chunk downloads (5 MiB chunks), background worker, `.part` temporary files preventing silent overwrites, queue cancellation, and retries.
*   **Safety:** Deletion requires typing `DELETE`. Upload, copy, and move refuse to replace an existing remote object until the same action is repeated. Cancelled downloads retain their `.part` files if data was written. Failed downloads remove the `.part` file. Only one transfer (upload, download, copy, move, or delete) is active at a time.

## Platform & Toolchain

**Current target:** Ubuntu-based Linux, x86_64, X11.
R2Box may work elsewhere, but other distributions, architectures, Wayland sessions, and desktop environments are not currently claimed as supported targets.

**glibc requirement:** the released binary needs **glibc 2.38 or newer** and bundles no shared libraries of its own. It runs on Ubuntu 24.04 and later; it will not start on Debian 12, Ubuntu 22.04 or anything older. This is inherited from the build host and has been true since 0.7.0.

**Development environment is intentionally pinned:**
*   **V:** 0.5.3 (Do not run `v up` if you want to reproduce the tested build).
*   **V UI:** the `ui-old` branch at revision `4f9625ff995e539ee570f2523908f46b82a92582`. The `ui` module on the default branch of `github.com/vlang/ui` is a different, declarative framework and is not compatible with R2Box.

The pin is declared in `v.mod` (`dependencies: ['ui@4f9625f...']`) and in `v.mod.lock`.

### The ui patch (why the pin alone is not enough)

`ui-old@4f9625f` compiles against V 0.5.3 but does not run against it. In V 0.5.3 the
promoted-method call `gui.dd.run()` on an embedded struct inside a sum-type payload is
lowered to a compound literal, so sokol initialises a temporary copy: `gg.Context.ft`
stays nil and the first `add_font` call crashes with `invalid memory access`. The same
crash happens in the toolkit's own `examples/calculator.v`, so it is not caused by R2Box.

`patches/ui-0.5.3.patch` carries the three-line fix: one call site now goes through
`gui.gg` (the real object) instead of the embedded copy, and two `usize(...)` casts in
`extra_draw.v` become `uint(...)` so the tree is clean for `-prod`. The base commit,
the patch hash, and the hash of every patched file are recorded in `BUILD-INFO.txt`.

> [!IMPORTANT]
> Order matters: restore the pinned revision with `v install --locked` **first**, then
> apply the patch. `v.mod.lock` hashes refer to the pristine checkout, so `v install
> --locked` refuses to run against an already patched tree ("uncommitted changes").
> `build.sh` does both, in that order, into `.deps/`.

## File Picker & Queue Behavior

*   **Single-Selection:** R2Box intentionally uses a single-selection ListBox in its internal file picker for stability against the pinned V UI revision. To stage multiple files, either open the picker repeatedly or drag-and-drop from your OS file manager.
*   **Sequential Queues:** R2Box does not run multiple uploads/downloads in parallel. Failed jobs are retained in memory and can be retried. Download retries currently restart from zero and do not resume an existing `.part`.

## Building & Installation

### 1. Build Dependencies (Ubuntu-based)
```bash
sudo apt update
sudo apt install -y git build-essential make libxi-dev libxcursor-dev mesa-common-dev libgl-dev libxrandr-dev libasound2-dev libegl-dev libfreetype6-dev xclip
```
*(Note: `xclip` is currently required for explicit clipboard Paste buttons on X11).*

### 2. Install Pinned V
```bash
mkdir -p ~/.local/opt ~/.local/bin
git clone https://github.com/vlang/v ~/.local/opt/v
cd ~/.local/opt/v
git checkout 0.5.3
make
ln -sf ~/.local/opt/v/v ~/.local/bin/v
export PATH="$HOME/.local/bin:$PATH"
```

`ui` does **not** need to be installed globally. `build.sh` resolves it from `v.mod.lock`
into `.deps/` (git-ignored) and patches that copy, so `~/.vmodules` is never touched by a
R2Box build.

### 3. Build R2Box
```bash
git clone https://github.com/jeannesbryan/r2box.git
cd r2box
./build.sh 0.8.1     # production binary + AppImage
./dist/R2Box-0.8.1-x86_64.AppImage
```

To produce just the binary, run the same three dependency steps by hand:
```bash
VMODULES="$PWD/.deps" v install --locked
git -C .deps/ui apply patches/ui-0.5.3.patch
VMODULES="$PWD/.deps" v -prod -o build/r2box main.v
```

## AppImage Packaging

`build.sh` performs the whole packaging pipeline: it resolves the pinned `ui` into `.deps/`, checks the pinned revision and applies `patches/ui-0.5.3.patch` (fail-closed: a different
revision or a hunk that does not apply aborts the build), verifies `main.v` is already `v fmt` clean (`v fmt -verify`: the build never reformats the tree it is building, so the artifact stays tied to a commit), builds the production binary, checks the dynamic libraries, assembles a fresh `AppDir` (binary, icon, `AppRun`, `.desktop`, `.DirIcon`), smoke-tests `AppRun`, writes `BUILD-INFO.txt` with the V version, `ui` base revision, patch hashes and `ui` file hashes, and finally runs `appimagetool`.
```bash
./build.sh 0.8.1          # version defaults to the release in the script
```

It requires `v`, `git` and `appimagetool`. `appimagetool` is looked up on `PATH`, then at `~/.local/opt/appimagetool/appimagetool`, then at `~/.local/bin/appimagetool`. The resulting image lands in `dist/R2Box-<version>-x86_64.AppImage`, with the provenance file beside it in `dist/BUILD-INFO-<version>.txt`.

*(Note: The runtime AppImage does not bundle `xclip`, which must remain installed natively).*

## Known Limitations

*   Clipboard Paste buttons depend on host `xclip`.
*   Failed/retry state is not persisted across application restarts.
*   Cancel cannot interrupt an HTTP request at an arbitrary instruction; it takes effect at cooperative checkpoints.
*   Copy/move stream in bounded 5 MiB chunks through a multipart upload, so they are no longer limited by available RAM; they still have no Cancel button and no progress bar (progress is reported in the status line).
*   Delete, and the existence checks that guard overwrite, still run on the UI thread, so a very slow network can briefly freeze the window.
*   HTTP (`http://`) endpoints are accepted only for localhost. Remote storage must use HTTPS.
*   Changing endpoint, keys, or bucket and clicking Connect / Refresh resets folder prefix and pagination.
*   Listing a bucket happens in the background; if it fails, the previously loaded page stays on screen and the error is reported in the status line.
*   Presigned URL generation is not currently exposed in the UI.

## Project Status

R2Box is an experiment in building a small native-ish Linux object-storage client with V. It is useful but should be treated as software under active experimentation rather than production infrastructure.