#!/usr/bin/env bash
# =============================================================================
# wine-patch.sh — automate the Wine "TLS-callback hang" fix
#                (3DXChat hanging on Wine 8.4+, e.g. 11.21)
#
# Background (short version)
# --------------------------
# On Wine 8.4 and newer, Wine's loader calls the TLS callbacks of every DLL it
# loads. GameAssembly.dll (the IL2CPP/anti-tamper module of 3DXChat) has a
# TLS callback that deadlocks under the Wine loader lock:
# the game burns one CPU core at ~100%, no window appears, Player.log stays
# 0 bytes. Wine 8.1-8.3 did not call those callbacks, which is why old Wine
# "just worked". This script rebuilds Wine's ntdll.dll with a small patch that
# can skip the TLS callbacks of named DLLs — activated by an environment
# variable, so the patched DLL is inert (exact stock behavior) until you set
# that variable. (WineHQ bug 57162; patch from the m3dr-unix-patcher project.)
#
# What the script does
# --------------------
#   1. Detects the Bottles bottles and lets you pick one (interactive menu,
#      or pass the bottle name as the first argument). Note: a bottle you
#      just created in Bottles may not be found until it has been run once
#      — if your new bottle is missing, run it in Bottles first.
#   2. Reads the Wine version from that bottle's runner (e.g. 11.21).
#   3. Downloads the matching official Wine source from WineHQ:
#      https://dl.winehq.org/wine/source/<major>.x/wine-<version>.tar.xz
#   4. Applies the "skip TLS callbacks" patch to dlls/ntdll/loader.c.
#   5. Configures once (x86_64-only, minimal) and builds ONLY that DLL:
#      make dlls/ntdll/x86_64-windows/ntdll.dll   (~1-2 minutes).
#   6. Backs up the runner's stock ntdll.dll as ntdll.dll.stock, then
#      atomically installs the patched DLL in its place.
#   7. Prints a report with the Bottles GUI steps that activate the fix.
#
# Safety
# ------
#   - The patched ntdll.dll does NOTHING different until you set
#     WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll in the bottle (report shows how).
#   - Reverting: remove the environment variable (no DLL restore needed), or
#     copy ntdll.dll.stock back over ntdll.dll.
#   - This script never touches game files, bottle.yml or the bottle prefix.
#     It replaces exactly ONE file inside the Wine runner, with a backup.
#   - The replacement is done with cp-to-temp + mv (atomic rename), so it is
#     safe even if a Wine process from this runner is still running.
#
# Usage
# -----
#   ./wine-patch.sh                interactive: pick a bottle from a menu
#   ./wine-patch.sh <bottle>       non-interactive: patch the given bottle
#   ./wine-patch.sh --list         only list the detected bottles, then exit
#   ./wine-patch.sh --help         show help
#
# Environment overrides
#   BOTTLES_ROOT     Bottles flatpak data root
#                    (default: /run/media/johnny/Linux Stuff/apps/bottles/
#                     .var/app/com.usebottles.bottles/data/bottles)
#   WINE_PATCH_WORK  source/build work directory (default: $HOME/.cache/wine-patch)
#
# Requirements (checked at startup): cc/gcc, make, bison, flex, patch, curl,
# tar, xz, sha256sum. The work directory needs roughly 500 MB free.
# =============================================================================

set -euo pipefail

# ------------------------------- configuration -------------------------------
BOTTLES_ROOT="${BOTTLES_ROOT:-/run/media/johnny/Linux Stuff/apps/bottles/.var/app/com.usebottles.bottles/data/bottles}"
BOTTLES_DIR="$BOTTLES_ROOT/bottles"
RUNNERS_DIR="$BOTTLES_ROOT/runners"
WORK="${WINE_PATCH_WORK:-$HOME/.cache/wine-patch}"

# The builtin DLLs live in the RUNNER, not in the bottle prefix:
#   <runner>/lib/wine/x86_64-windows/ntdll.dll
# (drive_c/windows/system32/ in the prefix holds NATIVE Windows DLLs, not ntdll.)

# ------------------------------- helpers -------------------------------------
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
info() { printf '  %s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
sha256() { sha256sum "$1" | cut -d' ' -f1; }

usage() {
  cat <<EOF
Usage: $(basename "$0") [bottle-name | --list | --help]

Patches the ntdll.dll of a Bottles Wine runner with the m3dr
"skip TLS callbacks" fix (workaround for 3DXChat hanging
on Wine 8.4+; WineHQ bug 57162). The fix is inert until the bottle gets
the environment variable WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll.

Arguments:
  bottle-name   Patch this bottle directly (case-insensitive; skips the menu).
  --list        List the detected bottles (with their runners/versions) and exit.
  -h, --help    Show this help and exit.

Environment overrides:
  BOTTLES_ROOT    Bottles flatpak data root
                  (default: $BOTTLES_ROOT)
  WINE_PATCH_WORK Source/build work directory (default: $WORK)
EOF
}

# --------------------------- embedded patch ----------------------------------
# The m3dr "skip TLS callbacks" diff (3 changes in dlls/ntdll/loader.c).
# Written verbatim to the work directory at runtime and applied with patch -p1.
# Note: the m3dr project also ships an OPTIONAL second diff
# (aligned-dll-cache.diff, a memory optimization for big DLLs). It is NOT
# needed for this hang fix and is intentionally not applied here.
DIFF_CONTENT=""
IFS= read -r -d '' DIFF_CONTENT <<'PATCH_EOF' || true
--- a/dlls/ntdll/loader.c
+++ b/dlls/ntdll/loader.c
@@ -88,6 +88,7 @@
 static const WCHAR system_path[] = L"C:\\windows\\system32;C:\\windows\\system;C:\\windows";
 
 static BOOL is_prefix_bootstrap;  /* are we bootstrapping the prefix? */
+static WCHAR skip_tls_modules[256];  /* WINE_SKIP_TLS_CALLBACKS: DLL names whose TLS callbacks are not called */
 static BOOL imports_fixup_done = FALSE;  /* set once the imports have been fixed up, before attaching them */
 static BOOL process_detaching = FALSE;  /* set on process detach to avoid deadlocks with thread detach */
 static int free_lib_count;   /* recursion depth of LdrUnloadDll calls */
@@ -1667,6 +1668,31 @@
 }
 
 /*************************************************************************
+ *              skip_tls_callbacks
+ *
+ * Whether the TLS callbacks of a DLL must not be called. WINE_SKIP_TLS_CALLBACKS
+ * holds a list of DLL base names (separated by ',', ';' or spaces). Wine 8.1-8.3
+ * called no TLS callbacks of DLLs; some anti-tamper callbacks only work that way.
+ */
+static BOOL skip_tls_callbacks( const WINE_MODREF *wm )
+{
+    const WCHAR *p = skip_tls_modules, *end;
+    ULONG len;
+
+    while (*p)
+    {
+        while (*p == ',' || *p == ';' || *p == ' ') p++;
+        for (end = p; *end && *end != ',' && *end != ';' && *end != ' '; end++) ;
+        len = end - p;
+        if (len && !RtlCompareUnicodeStrings( p, len, wm->ldr.BaseDllName.Buffer,
+                                              wm->ldr.BaseDllName.Length / sizeof(WCHAR), TRUE ))
+            return TRUE;
+        p = end;
+    }
+    return FALSE;
+}
+
+/*************************************************************************
  *              MODULE_InitDLL
  */
 static NTSTATUS MODULE_InitDLL( WINE_MODREF *wm, UINT reason, LPVOID lpReserved )
@@ -1680,7 +1706,14 @@
     /* Skip calls for modules loaded with special load flags */
 
     if (wm->ldr.Flags & LDR_DONT_RESOLVE_REFS) return STATUS_SUCCESS;
-    if (wm->ldr.TlsIndex == -1) call_tls_callbacks( wm->ldr.DllBase, reason );
+    if (wm->ldr.TlsIndex == -1)
+    {
+        if (!skip_tls_modules[0] || !skip_tls_callbacks( wm ))
+            call_tls_callbacks( wm->ldr.DllBase, reason );
+        else if (reason == DLL_PROCESS_ATTACH)
+            MESSAGE( "wine: not calling TLS callbacks of %s (WINE_SKIP_TLS_CALLBACKS)\n",
+                     debugstr_us( &wm->ldr.BaseDllName ) );
+    }
     if (!entry) return STATUS_SUCCESS;
 
     if (TRACE_ON(relay))
@@ -4199,6 +4232,16 @@
     is_prefix_bootstrap =
         RtlQueryEnvironmentVariable_U( NULL, &bootstrap_mode_str, &val_str ) != STATUS_VARIABLE_NOT_FOUND;
 
+    {
+        UNICODE_STRING skip_tls_str = RTL_CONSTANT_STRING( L"WINE_SKIP_TLS_CALLBACKS" );
+
+        val_str.Buffer = skip_tls_modules;
+        val_str.MaximumLength = sizeof(skip_tls_modules) - sizeof(WCHAR);
+        if (RtlQueryEnvironmentVariable_U( NULL, &skip_tls_str, &val_str ))
+            val_str.Length = 0;
+        skip_tls_modules[val_str.Length / sizeof(WCHAR)] = 0;
+    }
+
     InitializeObjectAttributes( &attr, &session_manager_str, OBJ_CASE_INSENSITIVE, 0, NULL );
     if (!NtOpenKey( &hkey, KEY_QUERY_VALUE, &attr ))
     {
PATCH_EOF

# ------------------------------- argument parsing ----------------------------
CASE="${1:-}"
case "$CASE" in
  -h|--help) usage; exit 0 ;;
esac

# --------------------------- dependency check --------------------------------
step "Checking build dependencies"
MISSING=""
for t in cc gcc make bison flex patch curl tar xz sha256sum nproc; do
  command -v "$t" >/dev/null 2>&1 || MISSING="$MISSING $t"
done
# cc and gcc: at least one must exist
if ! command -v cc >/dev/null 2>&1 && ! command -v gcc >/dev/null 2>&1; then
  MISSING="$MISSING cc-or-gcc"
fi
MISSING="$(echo "$MISSING" | tr -s ' ' | sed 's/^ //;s/ $//')"
if [ -n "$MISSING" ]; then
  echo "Missing required tools:$MISSING" >&2
  if command -v xbps-install >/dev/null 2>&1; then
    echo "On Void Linux, install them with:" >&2
    echo "  xbps-install -S gcc make bison flex patch curl" >&2
  elif command -v pacman >/dev/null 2>&1; then
    echo "On Arch/Artix Linux, install them with:" >&2
    echo "  sudo pacman -S --needed gcc make bison flex patch curl" >&2
  else
    echo "Install them with your distribution's package manager." >&2
  fi
  exit 1
fi
info "All build tools present."

# --------------------------- bottle detection --------------------------------
step "Detecting Bottles bottles"
[ -d "$BOTTLES_DIR" ] || fail "Bottles data directory not found: $BOTTLES_DIR
(If your Bottles data lives elsewhere, set BOTTLES_ROOT=/path/to/.../bottles)"

# Parallel arrays: bottle dir names, display names, runner names, wine versions
declare -a B_NAMES=() B_DISPLAY=() B_RUNNERS=() B_VERSIONS=()
SKIPPED=""

while IFS= read -r -d '' dir; do
  name="$(basename "$dir")"
  yml="$dir/bottle.yml"
  if [ ! -f "$yml" ]; then
    SKIPPED="$SKIPPED  $name (no bottle.yml — not a configured bottle)"
    continue
  fi
  runner="$(sed -n 's/^[[:space:]]*Runner:[[:space:]]*//p' "$yml" | head -n1 | sed 's/[[:space:]]*$//')"
  if [ -z "$runner" ]; then
    SKIPPED="$SKIPPED  $name (no Runner configured in bottle.yml)"
    continue
  fi
  display="$(sed -n 's/^[[:space:]]*Name:[[:space:]]*//p' "$yml" | head -n1 | sed 's/[[:space:]]*$//')"
  [ -n "$display" ] || display="$name"
  version="$(printf '%s' "$runner" | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)"
  if [ -z "$version" ]; then
    SKIPPED="$SKIPPED  $name (cannot parse a Wine version from runner '$runner')"
    continue
  fi
  if [ ! -d "$RUNNERS_DIR/$runner" ]; then
    SKIPPED="$SKIPPED  $name (runner directory not found: $RUNNERS_DIR/$runner)"
    continue
  fi
  B_NAMES+=("$name"); B_DISPLAY+=("$display"); B_RUNNERS+=("$runner"); B_VERSIONS+=("$version")
done < <(find "$BOTTLES_DIR" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)

if [ ${#B_NAMES[@]} -eq 0 ]; then
  echo "No usable bottles found under: $BOTTLES_DIR" >&2
  [ -n "$SKIPPED" ] && printf 'Skipped:\n%s\n' "$SKIPPED" >&2
  cat >&2 <<'TIP'
Tip: a newly created bottle may not be found until it has been run once.
     If your bottle is missing, open it in Bottles, run it (or any program
     in it) once, then re-run this script.
TIP
  exit 1
fi

printf 'Detected bottles:\n'
for i in "${!B_NAMES[@]}"; do
  printf '  %2d) %-22s runner: %-34s Wine %s\n' "$((i+1))" "${B_DISPLAY[$i]}" "${B_RUNNERS[$i]}" "${B_VERSIONS[$i]}"
done
if [ -n "$SKIPPED" ]; then
  printf '\nNot patchable (skipped):\n%s\n' "$SKIPPED"
fi

# --list: stop here
if [ "$CASE" = "--list" ]; then
  exit 0
fi

# --------------------------- bottle selection --------------------------------
SEL=-1
if [ -n "$CASE" ]; then
  # Non-interactive: match the given name (case-insensitive), against dir names
  # and against the bottle.yml Name: fields.
  for i in "${!B_NAMES[@]}"; do
    if [ "${B_NAMES[$i]}" = "$CASE" ] || [ "${B_DISPLAY[$i]}" = "$CASE" ] \
       || [ "$(printf '%s' "${B_NAMES[$i]}" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$CASE" | tr 'A-Z' 'a-z')" ] \
       || [ "$(printf '%s' "${B_DISPLAY[$i]}" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$CASE" | tr 'A-Z' 'a-z')" ]; then
      SEL=$i
    fi
  done
  if [ "$SEL" -lt 0 ]; then
    fail "No bottle matching '$CASE'. Use --list to see the detected bottles."
  fi
else
  while true; do
    printf '\nSelect a bottle [1-%d, q to quit]: ' "${#B_NAMES[@]}"
    if ! read -r choice; then
      fail "No input (stdin closed); pass the bottle name as an argument instead."
    fi
    case "$choice" in
      q|Q|quit) echo "Aborted."; exit 0 ;;
      '') continue ;;
      *[!0-9]*) echo "Please enter a number (1-${#B_NAMES[@]})."; continue ;;
    esac
    if [ "$choice" -ge 1 ] 2>/dev/null && [ "$choice" -le "${#B_NAMES[@]}" ] 2>/dev/null; then
      SEL=$((choice-1))
      break
    fi
    echo "Number out of range (1-${#B_NAMES[@]})."
  done
fi

BNAME="${B_DISPLAY[$SEL]}"
BRUNNER="${B_RUNNERS[$SEL]}"
BVER="${B_VERSIONS[$SEL]}"
BPATH="$BOTTLES_DIR/${B_NAMES[$SEL]}"
RUNNER_PATH="$RUNNERS_DIR/$BRUNNER"
TARGET_DLL="$RUNNER_PATH/lib/wine/x86_64-windows/ntdll.dll"
STOCK_DLL="$RUNNER_PATH/lib/wine/x86_64-windows/ntdll.dll.stock"

step "Selected bottle"
info "Bottle:   $BNAME  (directory: ${B_NAMES[$SEL]})"
info "Runner:   $BRUNNER  (Wine $BVER)"
info "Prefix:   $BPATH"

# Target DLL sanity check (fail early, before any downloading/building)
if [ ! -f "$TARGET_DLL" ]; then
  fail "ntdll.dll not found in the runner: $TARGET_DLL
The runner layout does not match what this script expects
(<runner>/lib/wine/x86_64-windows/ntdll.dll)."
fi
if [ ! -w "$TARGET_DLL" ] || [ ! -w "$RUNNER_PATH/lib/wine/x86_64-windows" ]; then
  fail "No write permission on $RUNNER_PATH/lib/wine/x86_64-windows — cannot install the patched DLL there."
fi

# NOTE for Wine older than 8.4: the regression only exists from 8.4 on.
if [ "$BVER" != "8.4" ] && [ "$(printf '%s\n' "$BVER" "8.4" | sort -V | head -n1)" = "$BVER" ]; then
  echo
  echo "NOTE: Wine $BVER predates the TLS-callback regression (introduced in Wine 8.4)."
  echo "      A game that hangs on 8.4+ usually already works fine on $BVER, so this"
  echo "      patch is optional there. The patched DLL stays inert unless you set"
  echo "      WINE_SKIP_TLS_CALLBACKS anyway."
  if [ -t 0 ]; then
    printf 'Patch this bottle anyway? [y/N]: '
    if ! read -r ans; then ans=""; fi
    case "$ans" in
      y|Y|yes|Yes) ;;
      *) echo "Aborted."; exit 0 ;;
    esac
  fi
fi

# --------------------------- Wine source -------------------------------------
step "Preparing Wine $BVER source"
mkdir -p "$WORK/downloads"
TARBALL="$WORK/downloads/wine-$BVER.tar.xz"
if [ ! -f "$TARBALL" ]; then
  SRC_URL="https://dl.winehq.org/wine/source/${BVER%%.*}.x/wine-$BVER.tar.xz"
  info "Downloading $SRC_URL"
  if ! curl -fL --retry 2 --connect-timeout 15 -o "$TARBALL.part" "$SRC_URL"; then
    rm -f "$TARBALL.part"
    fail "Could not download the Wine $BVER source from WineHQ.
Check whether that version exists:
  https://dl.winehq.org/wine/source/${BVER%%.*}.x/
(You can also pre-place the tarball yourself at: $TARBALL)"
  fi
  mv "$TARBALL.part" "$TARBALL"
else
  info "Using cached source tarball: $TARBALL"
fi

# --------------------------- patch + build -----------------------------------
DIFF_FILE="$WORK/skip-tls-callbacks.diff"
printf '%s' "$DIFF_CONTENT" > "$DIFF_FILE"
DIFF_SHA="$(sha256 "$DIFF_FILE")"

SRC_DIR="$WORK/src/wine-$BVER"
BUILD_DIR="$WORK/build/wine-$BVER"
STAMP_FILE="$WORK/stamp-wine-$BVER"
DLL_OUT="$BUILD_DIR/dlls/ntdll/x86_64-windows/ntdll.dll"

if [ -f "$DLL_OUT" ] && [ -f "$STAMP_FILE" ] && [ "$(cat "$STAMP_FILE")" = "$DIFF_SHA" ]; then
  step "Building patched ntdll.dll"
  info "Found a matching earlier build (same Wine version + same patch) — reusing it."
else
  step "Extracting, patching and building (first run: ~2 minutes)"
  rm -rf "$SRC_DIR" "$BUILD_DIR"
  mkdir -p "$SRC_DIR" "$BUILD_DIR"

  info "Extracting $TARBALL"
  tar -xJf "$TARBALL" --strip-components=1 -C "$SRC_DIR" \
    || fail "Failed to extract $TARBALL (corrupt download? delete it and re-run)."

  info "Applying skip-tls-callbacks.diff"
  if ! (cd "$SRC_DIR" && patch -p1 --no-backup-if-mismatch < "$DIFF_FILE"); then
    fail "The patch does not apply cleanly to the Wine $BVER source.
Its context was written for the Wine 11.x loader.c. If you really need this
version patched, adjust dlls/ntdll/loader.c by hand (see the diff comments)."
  fi
  grep -q "WINE_SKIP_TLS_CALLBACKS" "$SRC_DIR/dlls/ntdll/loader.c" \
    || fail "Patch verification failed: WINE_SKIP_TLS_CALLBACKS not found in loader.c."

  # Configure flags: proven minimal x86_64-only set (from the m3dr build recipe).
  # --enable-archs exists on modern Wine; older Wine uses --enable-win64.
  if (cd "$SRC_DIR" && ./configure --help 2>/dev/null | grep -q -- "--enable-archs"); then
    ARCH_FLAG="--enable-archs=x86_64"
  else
    ARCH_FLAG="--enable-win64"
  fi
  info "Configuring (one-time, ~40 s)"
  if ! (cd "$BUILD_DIR" && "$SRC_DIR/configure" "$ARCH_FLAG" --disable-tests \
        --without-x --without-freetype --without-wayland --without-vulkan --without-gstreamer \
        --without-pulse --without-alsa --without-gnutls --without-dbus --without-cups --without-sane \
        --without-usb --without-v4l2 --without-krb5 --without-netapi --without-opencl --without-pcap \
        --without-sdl --without-udev --without-capi --without-gphoto --without-pcsclite \
        --without-fontconfig --without-ffmpeg --without-oss --without-coreaudio --without-opengl \
        --without-xshm > configure.log 2>&1); then
    tail -n 30 "$BUILD_DIR/configure.log" >&2
    fail "Wine configure failed (full log: $BUILD_DIR/configure.log)"
  fi

  info "Building dlls/ntdll/x86_64-windows/ntdll.dll only (~15 s)"
  JOBS="$(nproc 2>/dev/null || echo 4)"
  if ! make -C "$BUILD_DIR" -j"$JOBS" dlls/ntdll/x86_64-windows/ntdll.dll > "$BUILD_DIR/make.log" 2>&1; then
    tail -n 30 "$BUILD_DIR/make.log" >&2
    fail "Building ntdll.dll failed (full log: $BUILD_DIR/make.log)"
  fi
  echo "$DIFF_SHA" > "$STAMP_FILE"
fi

# --------------------------- verify the built DLL ----------------------------
step "Verifying the built DLL"
[ -f "$DLL_OUT" ] || fail "Build finished but $DLL_OUT does not exist."
if ! grep -a -q "WINE_SKIP_TLS_CALLBACKS" "$DLL_OUT"; then
  fail "Verification failed: the built ntdll.dll does not contain the patch string.
Aborting — the runner was NOT touched."
fi
NEW_SHA="$(sha256 "$DLL_OUT")"
NEW_SIZE="$(stat -c %s "$DLL_OUT")"
OLD_SHA="$(sha256 "$TARGET_DLL")"
info "Patched ntdll.dll: $NEW_SIZE bytes, sha256 $NEW_SHA"
info "Current (stock)  : $(stat -c %s "$TARGET_DLL") bytes, sha256 $OLD_SHA"

# --------------------------- install (backup + atomic replace) ---------------
step "Installing the patched ntdll.dll"
if [ ! -f "$STOCK_DLL" ]; then
  cp -p "$TARGET_DLL" "$STOCK_DLL"
  info "Stock backup created: $STOCK_DLL"
else
  info "Stock backup already exists and is kept as-is: $STOCK_DLL"
fi

# Informational: a Wine process from this runner may still be running. The
# atomic rename below is safe in that case (the running process keeps the
# old inode); the new DLL takes effect on the next launch.
if ps -eo pid,cmd | grep -F "$RUNNER_PATH/" | grep -v grep > /dev/null 2>&1; then
  echo "  NOTE: a process from this runner is currently running. The replacement"
  echo "        is safe; it takes effect when that process is restarted."
fi

cp "$DLL_OUT" "$TARGET_DLL.new"
mv -f "$TARGET_DLL.new" "$TARGET_DLL"        # atomic rename on the same filesystem
chmod --reference="$STOCK_DLL" "$TARGET_DLL" 2>/dev/null || true
NEW_INSTALLED_SHA="$(sha256 "$TARGET_DLL")"
[ "$NEW_INSTALLED_SHA" = "$NEW_SHA" ] || fail "Installed file does not match the build (sha mismatch)."
info "Installed: $TARGET_DLL"

# ------------------------------- report --------------------------------------
STAGING_NOTE=""
case "$BRUNNER" in
  *staging*)
    STAGING_NOTE="Staging runner: this build uses the plain Wine $BVER source.
        That is the approach verified to work (the m3dr project does the same);
        for an exact match you could build from Wine $BVER + the Wine-Staging
        patch set instead. The ntdll.dll from plain source works with the
        staging runner in practice."
    ;;
esac

cat <<EOF

==============================================================================
  PATCH REPORT — Wine TLS-callback fix (m3dr / WineHQ bug 57162)
==============================================================================
  Bottle        : $BNAME
  Runner        : $BRUNNER  (Wine $BVER)
  Patched file  : $TARGET_DLL
  Stock backup  : $STOCK_DLL  (sha256 $OLD_SHA)
  New ntdll.dll : $NEW_SIZE bytes, sha256 $NEW_INSTALLED_SHA
  Wine source   : https://dl.winehq.org/wine/source/${BVER%%.*}.x/wine-$BVER.tar.xz
  Patch applied : skip-tls-callbacks.diff (3 changes in dlls/ntdll/loader.c)
  Work directory: $WORK  (source + build; safe to delete to reclaim disk)
${STAGING_NOTE:+
  $STAGING_NOTE}

------------------------------------------------------------------------------
  BACKUP LOCATION — your stock (unpatched) ntdll.dll is saved here
------------------------------------------------------------------------------
  $STOCK_DLL
  sha256: $OLD_SHA  (identical to the runner's ntdll.dll before this patch)
  Restore it later with:
    cp "$STOCK_DLL" "$TARGET_DLL"

------------------------------------------------------------------------------
  NEXT STEP — activate the fix (the patched DLL is INERT until you do this)
------------------------------------------------------------------------------
  In the Bottles GUI:
    1. Open Bottles and select the bottle "$BNAME".
    2. Go to Settings (Preferences).
    3. Find the "Environment Variables" section (System section).
    4. Add the variable:
         Name:  WINE_SKIP_TLS_CALLBACKS
         Value: GameAssembly.dll
       (Bottles v51.18+: if the "Add variable" button demands it, enter it
        as one string  WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll)
    5. Save, then launch the game as usual.

  CLI alternative (if you have bottles-cli):
    bottles-cli edit -b "${B_NAMES[$SEL]}" --env-var WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll

  How to verify it works:
    - The game log should contain:
        wine: not calling TLS callbacks of L"GameAssembly.dll" (WINE_SKIP_TLS_CALLBACKS)
    - Player.log should no longer be 0 bytes, and the game should reach its
      login screen instead of spinning one CPU core forever.

  To revert (both are easy):
    - Remove the environment variable — the patched DLL then behaves exactly
      like stock Wine (no DLL restore needed), or
    - Restore the backup:
        cp "$STOCK_DLL" "$TARGET_DLL"

  This script did NOT touch: game files, bottle.yml, the bottle prefix, or
  any other runner. Only the one ntdll.dll above was replaced (with backup).
==============================================================================
EOF