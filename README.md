# 3DXChat hanging on Wine newer than 8.3 — cause and fix

> Working draft (English) for the 3DXForum post. Everything marked *(verified)* was
> measured on 2026-12-29 (CET) on: Artix Linux (Hyprland/Wayland), Bottles (Flatpak),
> Kron4ek Wine 11.21, NVIDIA RTX 5070 (12 GB), Unity 2021.3.45f2.



<p align="center">
    <img src="assets/tux.png" width="250"  height="250" />
</p>

**TL;DR**

3DXChat simply won't start on any Wine version newer than 8.3. It's not the game
and not your hardware — it's a bug in Wine itself. Wine 8.3 was the last version
that worked; from 8.4 on, a change in how Wine loads DLLs deadlocks the game on
startup.

The good news: you don't have to downgrade. The fix is to rebuild one Wine file
(`ntdll.dll`) with a tiny patch and set one environment variable — about a minute
to build, and the game starts and plays. Verified on Wine 11.21.

---

## What went wrong

### The problem

On Wine newer than 8.3, 3DXChat's launcher starts just fine — it's the game itself
that never gets going. The game process launches, so it looks like something is
happening, but it deadlocks before it can draw a single frame. No window ever
appears, one CPU core spins, and `Player.log` stays at 0 bytes.

To the user it looks like a crash. In reality it's a deadlock: the game is running,
it's just stuck before it can show anything. On Wine 8.3 this doesn't happen —
that's the last version where the game actually starts. *(verified)*

### The cause

Wine's loader calls the **TLS callbacks** (Thread Local Storage callbacks — not
Transport Layer Security) of every DLL it loads. The game's `GameAssembly.dll` —
the anti-tamper module — has a TLS callback that deadlocks the game: every
thread blocks, and no window ever appears.

- This is tracked upstream as a Wine bug (see Sources). Tracing the Wine
  history pinned the breaking loader change at 8.4+. *(verified)*
- The older Wine loader did **not** call those DLL TLS callbacks at all — an
  accident of the old loader, which is exactly why Wine 8.3 "just worked".

> **Short version (for the post):** *"3DXChat hangs on every Wine newer than
> 8.3 because Wine's loader deadlocks on the game's anti-tamper TLS callbacks.
> Wine 8.3 didn't call them — that's why it 'just worked'."*

---

## Applying the fix

The repo ships `wine-patch.sh`, which does the whole fix automatically: it
downloads the matching Wine source, compiles the patched `ntdll.dll`, and
installs it into your bottle. Nothing to download or compile by hand.

### Requirements (build tools)

Here is the base list of dependencies. The patch script checks for them itself
and tells you what's missing:
- **C compiler** — `gcc` (or `cc`)
- **make**, **bison**, **flex** — the build tools
- **patch** — applies the fix to the Wine source
- **curl** — downloads the matching Wine source
- **tar** + **xz** — unpack the source tarball
- **coreutils** — `sha256sum` and `nproc` (on virtually every Linux)

This is how you install the dependencies for the most used Linux distributions:
- **Arch / Artix:** `sudo pacman -S --needed gcc make bison flex patch curl`
- **Void:** `xbps-install -S gcc make bison flex patch curl`
- **Debian / Ubuntu:** `sudo apt install build-essential bison flex patch curl tar xz-utils`
- **Fedora:** `sudo dnf install gcc make bison flex patch curl tar xz`

The work directory needs roughly **500 MB** free.

### Get and run the patch

```bash
git clone https://github.com/johnnymast/3dxchat-winefix.git
cd 3dxchat-winefix
./wine-patch.sh
```

`wine-patch.sh` is in the repo root and already executable — no `chmod`
needed. Run it and it takes care of the rest.

## After the patch

The patched `ntdll.dll` does nothing on its own — `WINE_SKIP_TLS_CALLBACKS`
is the switch. With it set, the listed DLLs skip their TLS callbacks; without
it, Wine runs exactly like normal. That makes the fix safe and reversible: to
undo it, just unset the variable — no need to restore the DLL.

So to turn the fix on, we add that variable to the bottle in Bottles.

*(Screenshots: placeholders below — actual shots to be added.)*

1. Open Bottles → click your bottle (the 3DXChat bottle).
2. Go to **Settings / Preferences**.
3. Find the **"Environment Variables"** section (in the **System** part of the
   preferences).
4. Add a variable — **Name:** `WINE_SKIP_TLS_CALLBACKS`, **Value:**
   `GameAssembly.dll`.
5. Save → the bottle launches from now on with the env var set.

[screenshot 1] Settings → Environment Variables (empty, before adding).
[screenshot 2] Environment Variables with `WINE_SKIP_TLS_CALLBACKS = GameAssembly.dll` added.
[screenshot 3] (optional) game launch after adding, with the log line
`wine: not calling TLS callbacks of "GameAssembly.dll"` as proof the switch works.

> **Tip (recent Bottles, v51.18+):** if the "Add variable" button does not
> appear, enter the variable as **one string**
> `WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll` (with the `=`) — the validation
> requires an `=` in the value.

**Alternative (CLI, for the more technical readers):**

```bash
bottles-cli edit -b <bottle-name> --env-var WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll
```

### Verified result (2026-12-29)

- **Stock run** (unpatched): the game hangs — no window, `Player.log` stays at
  0 bytes. *(verified)*
- **Patched run**: the game starts, and the log shows the switch working
  (`not calling TLS callbacks of "GameAssembly.dll"`). *(verified)*
- **Live test: log in and play** on the real screen → definitive end-to-end
  proof. *(verified)*

> **Short version (for the post):** *"Run wine-patch.sh, pick your bottle, add
> WINE_SKIP_TLS_CALLBACKS=GameAssembly.dll in the bottle's Environment
> Variables — and the game starts on the newest Wine."*

---

## FAQ

### Can I use a winecfg override instead of the patch?

No. Wine loads `ntdll` itself — from the runner's `lib/wine/` — before any
winecfg override applies, so an override can't change this file. You have to
replace the builtin in the runner. (winecfg overrides do work for other DLLs
like `d3d11`, `dxvk`, `opengl32` — just not `ntdll`.)

### Does the patched DLL go into the bottle's `system32`?

No. Builtin Wine DLLs live in the **runner**, not in the bottle prefix — the
patched `ntdll.dll` replaces the runner's copy at
`lib/wine/x86_64-windows/ntdll.dll` (that's exactly where `wine-patch.sh`
installs it, after backing up the stock one as `ntdll.dll.stock`). The bottle's
`system32/` folder is for the game's own files and is never the right place for
a Wine builtin: Wine's loader reads `ntdll` from the runner's `lib/wine/`
before anything in the prefix is consulted.

### Is this an add-on DLL you install next to Wine?

No — it's a **replacement**, not an addition. The fix lives inside the very
file that has the bug: the rebuilt `ntdll.dll` overwrites the runner's builtin
copy. There is no separate DLL to drop in beside Wine; you rebuild that one
file and put it back where it was.

### Do I specifically need Kron4ek installed?

No — `wine-patch.sh` is not tied to Kron4ek. It reads the Wine version from your
bottle's runner and downloads the matching official Wine source from WineHQ to
build the patched `ntdll.dll`, so any Wine build works as long as its version has
a source on WineHQ. Kron4ek (Wine-Builds) is just the provider used in the
verified test and a common Bottles default — not a requirement.

### Does the script download the Wine source code for the patch?

Yes — `wine-patch.sh` downloads the matching official Wine source from WineHQ
automatically (it reads your runner's Wine version and fetches
`wine-<version>.tar.xz`). The patch itself is embedded in the script, not
downloaded separately. The script applies the patch to the source and builds the
patched `ntdll.dll` — no manual downloads needed.

---

## The patch

If you're curious about what the patch does, below you'll find the actual patch.

The whole patch is 75 lines / 3206 bytes, three hunks:

1. **Reads** a new environment variable `WINE_SKIP_TLS_CALLBACKS` into a
   global list (`skip_tls_modules[256]`) at loader start. No env var → the
   list stays empty.
2. **Helper function** `skip_tls_callbacks()`: parses that list (DLL names
   separated by `,`, `;` or spaces) and checks case-insensitively whether the
   DLL being loaded now is in the list.
3. **The core hook in `MODULE_InitDLL()`**: stock Wine always calls all TLS
   callbacks; the patched version calls them only if (a) the list is empty (env
   var not set → exact stock behavior), or (b) the DLL is **not** in the list.
   If the DLL *is* in the list → skip the callbacks and log
   `wine: not calling TLS callbacks of GameAssembly.dll (WINE_SKIP_TLS_CALLBACKS)`.

```diff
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
```

---

## License

The repo and `wine-patch.sh` are released under the MIT License (full text below):

```text
MIT License

Copyright (c) 2027 Silentboy

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

> **Short version (for the post):** *"Repo and script: MIT (full text above). The patch and the rebuilt ntdll.dll follow Wine's LGPL 2.1+."*

- **The patch** comes from the m3dr-unix-patcher project. Its Wine-derived parts (`src/ncrypt/`, the patched `ntdll.dll` built from Wine source) are **GNU LGPL 2.1 or later**; the rest of that repository does not have a license yet.
- **The rebuilt `ntdll.dll`** you produce is built from official WineHQ source → it falls under **LGPL 2.1+** as well. Fine for personal use and for redistribution under those terms.

---

## Sources

- Wine bug report (the upstream tracker entry for this regression):
  <https://bugs.winehq.org/show_bug.cgi?id=57162>
- Patch project (m3dr-unix-patcher): <https://github.com/kinragiez/m3dr-unix-patcher>
- Kron4ek Wine-Builds (pre-built Wine binaries): <https://github.com/Kron4ek/Wine-Builds>
- Official Wine source: <https://dl.winehq.org/wine/source/>