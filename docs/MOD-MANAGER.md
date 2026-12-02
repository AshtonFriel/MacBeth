# Native Mod Manager

MacBeth ships a built-in, MO2-style mod manager for all four games (Fallout 3, Fallout: New
Vegas, Skyrim 32-bit LE and Oblivion). It is opened with the **`Mods…`** button in each launcher
(`macos/OptionsFallout.m`, `macos/OptionsSkyrim.m`, `macos/OptionsOblivion.m`) and lives entirely
outside the app bundle, so installing mods never changes a signed `.app`.

| Component | File | Role |
|---|---|---|
| Manager UI, archive install, conflicts, profiles | `macos/FNVModManager.{h,m}` | modal window, `modlist.json` persistence, VFS configuration |
| Host VFS overlay | `upstream/recomp/host/shims_files.c` | overlay resolution for every Win32 file call |
| FOMOD parser & wizard | `macos/FNVFomodInstaller.{h,m}` | `ModuleConfig.xml` / `info.xml`, install plans |
| Load-order sorter | `macos/FNVPluginSorter.{h,m}` | `TES4` headers, LOOT v0.26 masterlist, topological sort |
| Nexus Mods client | `macos/FNVNexusClient.{h,m}`, `macos/FNVApp.m`, `tools/build.py` | API v1, `nxm://` handling, downloads |
| Modlist interchange | `macos/FNVModlistIO.{h,m}` | `.macbethlist.json`, Wabbajack / Collections inspection |

## Design philosophy & why native VFS instead of symlinks

The obvious way to add mods to a `.app` is to copy files into
`<App>.app/Contents/Resources/GameData/Data/` or to symlink a mod folder over the vanilla tree.
Both break things that matter on macOS:

* **The bundle is signed.** `quick-install.sh` ad-hoc signs every bundle; writing into
  `Contents/Resources/GameData/Data/` changes the on-disk content, and
  `codesign --verify --deep --strict` then reports the app as modified. Gatekeeper and any later
  re-sign/notarize pass no longer see a pristine app. Symlinking a *directory* into the bundle has
  the same effect, and nested symlinks can also break `Contents/Resources` copying during rebuilds.
* **Duplication.** Per-profile mod folders mean N copies of the same 2 GB texture pack for N
  profiles, and a rebuild of the `.app` has to walk them all.
* **Runtime writes.** The engines write into `Data/` (loose INI overrides, generated textures and
  logs). If that directory is read-only or part of the signature, those writes either fail or dirty
  the bundle.

MacBeth therefore resolves mods **at the Win32 call boundary**, not on disk. The manager only
publishes state: an ordered list of mod directories, an `overwrite/` directory, a plugin load
order, and two optional per-profile redirects. `shims_files.c` then answers `CreateFileA/W`,
`GetFileAttributes*`, `FindFirstFile*`, `FindNextFile*` and the INI calls by walking
`overwrite/` → each mod layer in ascending priority → the vanilla `Data/` tree.

Consequences:

* The bundle stays byte-identical; `codesign --verify --deep --strict` passes with mods installed.
* Profiles share one `mods/` tree and cost a few kilobytes each (`modlist.json`, `plugins.txt`).
* Anything the game creates under `Data/` is **copy-on-write** into `overwrite/`, which is itself
  the highest-priority layer and can be inspected, cleared, or promoted into a new mod.

## Storage layout

Everything user-owned lives under `~/Library/Application Support/MacBeth/`:

```
~/Library/Application Support/MacBeth/
├── Mods/
│   └── <Game>/                        # FalloutNV, Fallout3, Skyrim, Oblivion
│       ├── active_profile.txt         # one profile name per line
│       ├── mods/                      # shared by every profile
│       │   ├── <identifier>/          # one extracted archive, Data/-relative layout
│       │   └── ...
│       ├── overwrite/                 # copy-on-write target for runtime Data/ writes
│       └── profiles/
│           └── <Name>/
│               ├── modlist.json       # ordered mod entries, enabled flags, FOMOD choices
│               ├── plugins.txt        # plugin load order for this profile
│               ├── Saves/             # only when "profile-specific saves" is enabled
│               └── ini/               # only when "profile-specific INIs" is enabled
├── Downloads/
│   └── <Game>/                        # cached archives (Nexus downloads, manual drops)
├── LOOT/
│   └── <Game>/
│       ├── masterlist.yaml            # cached official LOOT v0.26 masterlist
│       └── userlist.json              # user rules, override the masterlist
├── nexus.json                         # Nexus API key + nxm:// preference, mode 0600
└── LosslessScaling/
    └── Lossless.dll                   # optional LSFG frame-generation DLL
```

`active_profile.txt` names the profile whose `modlist.json` feeds the VFS; `mods/` itself is never
per-profile. Deleting a profile only removes its `profiles/<Name>/` directory, and a legacy
top-level `modlist.json` (from the first preview builds) is migrated into `profiles/Default/` once.

## Implementation breakdown

### Phase 1 — Host VFS layer (`upstream/recomp/host/shims_files.c`, `script_ext.c`)

The overlay is a small piece of global state behind a `pthread_rwlock_t`, because the engines call
the shims from several threads (main, render, streaming):

```c
static char g_vfs_mods[VFS_MAX_MODS][VFS_PATH_MAX];   // ascending priority: the last wins
static char g_vfs_overwrite[VFS_PATH_MAX];            // write target, highest-priority layer
static char g_vfs_plugins[VFS_MAX_PLUGINS][VFS_NAME_MAX];
static int  g_vfs_loose_newer;
```

* **Resolution order.** `overwrite/` first, then mod layers in ascending priority, then vanilla
  `Data/`. `host_vfs_add_mod_dir()` appends, so the last directory added by the manager wins — the
  same convention MO2 uses for its priority list.
* **Copy-on-write writes.** A write to a path that resolves into a lower layer is redirected into
  the structurally identical path under `overwrite/`, creating intermediate directories as needed.
  Reads never copy.
* **Case-insensitive, deduplicated listings.** `FindFirstFileA/W` and `FindFirstFileExW` merge the
  layers into one enumeration, folding names with the same case-insensitive comparison the engines
  use and reporting a path at most once (a mod file that shadows a vanilla file appears once, with
  the mod's metadata).
* **Virtual `FILETIME` for load order.** The Gamebryo/Creation engines order archives and loose
  files by modification time. Mod files keep whatever mtime their archive had, so the shim reports
  a synthetic `FILETIME` instead: for `.esp`/`.esm` files, `2020-01-01T00:00:00Z + index × 60 s`
  where `index` is the position in the published load order. That makes plugin ordering
  deterministic and independent of file timestamps (used by FO3/FNV/Oblivion; Skyrim's loader
  reads `plugins.txt` directly).
* **Loose-file mtime boost.** With *Archive Invalidation* enabled, non-plugin, non-`.bsa` files
  that come from a mod layer or `overwrite/` and whose real mtime is older than
  `2025-01-01T00:00:00Z` are reported at that floor, so Auto Archive Invalidation keeps a loose
  mod texture ahead of the vanilla `.bsa` entry instead of being shadowed by it.
* **`.mohidden`.** A file named `<name>.mohidden` is skipped by every enumeration and lookup — the
  MO2 convention — which is how *Browse & Hide Files…* removes a single file from a mod without
  deleting it.
* **Per-profile redirection.** `FNV_SAVES_DIR` remaps `My Games/<Game>/Saves[/<rest>]` and
  `FNV_PROFILE_INI_DIR` remaps `My Games/<Game>/<leaf>.ini`. Because `normalize_win_path()` handles
  reads, writes, `CreateFile`, `GetFileAttributes`, `FindFirstFile` and the profile INI calls, a
  single redirect covers all of them. Both variables are unset by default, preserving the historical
  shared layout.
* `script_ext.c` (the native script-extender subset behind FNV's experimental NVSE mode) resolves
  its `Data/Config` INIs case-insensitively against the host `Data/` root through its own
  `resolve_ci_component()` walk, so it is unaffected by overlay state and always reads the unpacked
  vanilla files.

### Phase 2 — Archive extraction, normalization & guided FOMOD

`FNVModManager.m` installs an archive in two steps: extract into a staging directory, then decide
what the *virtual `Data/` root* of the package is.

* **Extraction.** `/usr/bin/bsdtar -xf` handles `.zip`, `.7z`, `.tar.*` and most `.rar` files.
  When it fails, `7zz` / `7z` are tried, then `unar` (from `PATH` or the usual Homebrew prefixes),
  which covers RAR5 and solid archives that libarchive refuses.
* **`Data/` root normalization.** MO2-style unwrapping: if the package contains a single top-level
  folder, or a `Data/` folder (at the root or one level down), or the extracted content is already
  `Data/`-relative, the root is adjusted so the mod's files end up relative to the virtual `Data/`
  tree. Nothing is copied into the bundle.
* **x86 DLL detection.** Extraction scans for `*.dll` and PE headers and stores the result as
  `hasX86Dll`; the mod list badges those rows `⚠️ DLL` so the limitation is visible before enabling
  the mod.
* **Guided FOMOD wizard (`FNVFomodInstaller`).** Parses `fomod/ModuleConfig.xml` plus an optional
  sibling `info.xml`, decoding UTF-8, UTF-16 (with and without BOM) and Windows-1252. The parser
  supports all five group types (`SelectExactlyOne`, `SelectAtMostOne`, `SelectAtLeastOne`,
  `SelectAny`, `SelectAll`), `fileDependency` (resolved through a caller-supplied
  file-state block against the current VFS view: missing / inactive / active), `flagDependency`,
  nested dependency expressions (`And`/`Or`/`Not`), and `conditionalFileInstalls` with glob
  patterns. Selected files are merged in `priority` order, resolving source paths
  case-insensitively and merging directories.
* **Choice recording & replay.** The plan keeps `selectedChoices`
  (`stepKey → groupKey → [plugin names]`); `.macbethlist.json` stores it, and
  `+replayPlanForPackageRoot:…selectedChoices:` reproduces the exact install headlessly — what
  makes a modlist portable and a reinstall from a cached archive deterministic.

### Phase 3 — Plugin load order & LOOT v0.26 sorter (`FNVPluginSorter.{h,m}`)

Sorting is Foundation-only and offline-first:

1. **TES4 header parsing** (`FNVModManager.m`, `FNVParseTes4`). Reads the first `TES4` record:
   master flag from the record flags, the `MAST` sub-records in order, `CNAM` author and `SNAM`
   description. The record header is 20 bytes for Oblivion and 24 bytes for Fallout 3 / New Vegas /
   Skyrim; the parser probes for the `HEDR` signature at offset 20 and 24 and falls back to the
   caller's per-game default when the probe is inconclusive. Bounded to 8 MB per plugin so a
   corrupt file cannot stall the UI.
2. **Offline baseline.** A stable Kahn topological sort over three strict tiers — pinned base
   master, masters, regular plugins — with `TES4` `MAST` dependencies as hard edges and the
   canonical official DLC order (`FNVSortOfficialOrder`) as the tie-breaker inside a tier. This
   alone fixes the mistakes that actually break saves: master after plugin, DLC out of order.
3. **LOOT v0.26 masterlist.** A native, line-oriented YAML reader (no YAML library) that handles
   anchors and aliases, `groups` with `after`, `plugins` with `after` / `req` / `inc` / `msg`,
   plugin-name regex rules, block scalars and comments. It only materialises metadata for plugins
   that are actually installed, so a multi-megabyte masterlist stays cheap.
4. **Tri-state conditions.** LOOT conditions (`version()`, `file()`, `active()`, `game_version()`,
   `and` / `or` / `not`) evaluate to true / false / unknown; unknown rules are skipped rather than
   guessed.
5. **Cache and rules.** *Update LOOT* downloads the official masterlist to
   `~/Library/Application Support/MacBeth/LOOT/<Game>/masterlist.yaml` (20 s timeout, HTTP 200
   check, sanity check, atomic write). `userlist.json` in the same directory holds per-plugin
   overrides (`after`, `group`), which are applied on top of the masterlist; a rule that would
   create a cycle is dropped with a warning instead of producing an unsortable graph. With no
   cached masterlist the sort still runs offline on TES4 dependencies + official order.

### Phase 3A — Nexus Mods integration (`FNVNexusClient.{h,m}`, `FNVApp.m`, `tools/build.py`)

* **API v1.** `/v1/users/validate`, `/v1/games/<domain>/mods/<id>` and
  `/v1/games/<domain>/mods/<id>/files/<fileid>/download_link.json`, with the `apikey` header.
  Every entry point is synchronous (`NSURLSession` on a background delegate queue plus a semaphore)
  so it can be driven from the modal manager without fighting the run loop; all JSON parsing is
  pure and covered offline.
* **Key storage.** A Personal API key — or an MO2 key — is validated before use and stored `0600`
  in `~/Library/Application Support/MacBeth/nexus.json` (atomic write; other keys in the file are
  preserved). `MACBETH_NEXUS_CONFIG` redirects the file for tests and portable installs.
* **`nxm://` scheme.** `tools/build.py` writes `CFBundleURLTypes` / `nxm` into each
  `Info.plist`, so "Mod Manager Download" on the Nexus website opens MacBeth.
* **Cross-app handoff.** A link names a game domain (`newvegas`, `fallout3`, `oblivion`,
  `skyrim`). `+applicationURLForGameDir:` locates the installed MacBeth `.app` for that game via
  Launch Services; if it is a **different** app, the URL is forwarded to it (`openURL:`) and the
  receiving app handles it. Clicking a Skyrim download while in Fallout: New Vegas therefore lands
  in `Skyrim.app` with no manual copy-paste.
* **Handler switcher.** The settings panel lists every `.app` registered for `nxm://`, can set the
  system handler (`-[NSWorkspace setDefaultApplicationAtURL:toOpenURLsWithScheme:]`, macOS 12+) and
  can unregister one via `lsregister -u`.
* **Downloads.** A modal progress window drives an `NSURLSessionDownloadTask` into
  `Downloads/<Game>/` (run-loop safe, cancellable), then installs the archive through the normal
  extraction path. `+isRemoteVersion:newerThanLocal:` does natural numeric comparison for update
  checks, and a cached archive can be reinstalled without re-downloading.

### Phase 3B — Modlists & compatibility inspector (`FNVModlistIO.{h,m}`)

* **`.macbethlist.json`, schema v1.** `format: "macbeth-modlist"`, `version: 1`, the game and
  profile name, `archiveInvalidation`, the ordered mod entries (identifier, display name, enabled,
  archive name, SHA-256, Nexus mod/file ids, version, author, `hasX86Dll`, recorded FOMOD choices)
  and the plugin list. Export writes sorted-key pretty JSON.
* **Streaming SHA-256.** 64 KiB chunks through `CC_SHA256`; archives are matched by exact or
  case-insensitive file name first, then by a SHA-256 scan over the files present in
  `Downloads/<Game>/`, so a renamed download still resolves.
* **Wabbajack / Nexus Collections inspector.** Parses a `.wabbajack` package, a raw Wabbajack JSON,
  a Nexus `collection.json`, and `.7z`/`.zip` archives containing either (via `/usr/bin/bsdtar`,
  no network). Every entry gets an ARM64 verdict: compatible, *ships a Windows x86 DLL / script
  extender / injector*, or *needs a binary patch or external tool* — plus a count of items already
  present in `Downloads/<Game>/`. The inspector reports; it does not install a foreign modlist
  blindly.

### Phase 3C — MO2 productivity features

* **Search filters** on both lists (`modsSearchField`, `pluginsSearchField`), matching on name and
  keeping the selection/cursor row stable while filtering.
* **Category separators.** A row in the priority list that is never installed; it exists to group
  mods visually and is skipped by `applyVFSForGameDir:`.
* **Browse & Hide Files…** browses one mod's file list, marks files that lose a conflict, and
  renames a file to `<name>.mohidden` (and back) to hide it from the game.
* **Overwrite pull-down** showing the staged file count, with *Open Overwrite Folder*, *Create Mod
  from Overwrite…* (moves the staged files into a new mod) and *Clear Overwrite…*.
* **Per-profile Saves / INI isolation** wired to `FNV_SAVES_DIR` / `FNV_PROFILE_INI_DIR`; INIs are
  seeded non-destructively from the shared folder, so a profile never clobbers another profile's
  edits.

## Automated verification suite

All five suites are self-contained: they compile the real implementation against a synthetic
fixture root and need no game files, no network access and no built `.app`.

| Suite | Command | Coverage | Checks |
|---|---|---|---|
| VFS overlay | `python3 tests/vfs_overlay_test.py` | layer resolution, `overwrite/` CoW, case-insensitive dedup, virtual `FILETIME`, `.mohidden`, `FNV_SAVES_DIR` / `FNV_PROFILE_INI_DIR` | 85 |
| FOMOD parser | `python3 tests/fomod_parser_test.py` | `ModuleConfig.xml` / `info.xml` encodings, group types, dependency flags, `conditionalFileInstalls`, priority merge, choice replay | 67 |
| Plugin sorter | `python3 tests/plugin_sorter_test.py` | `TES4` header parse (20/24-byte), DLC order, Kahn tiers, LOOT YAML (anchors, groups, `after`/`req`/`inc`, messages, regex), tri-state conditions, `userlist.json`, cycle handling | 113 |
| Nexus client | `python3 tests/nexus_client_test.py` | `nxm://` and web URL parsing, domain/gameDir mapping, archive-name mod-id guessing, version comparison, `nexus.json` `0600` permissions, JSON parsers | 157 |
| Modlist IO | `python3 tests/modlist_io_test.py` | `.macbethlist.json` round-trip, streaming SHA-256, cached-archive resolution, Wabbajack / Collection inspection, x86-DLL flagging | 120 |

**Total: 542 checks.** The four Objective-C suites print `N checks, 0 failures`; the VFS suite
prints one `PASS`/`FAIL` line per check. All five exit non-zero on failure, so they compose into
`bash tests/run.sh` and CI as-is.

## Possible future improvements (Phase 4+)

* **Batch Nexus downloads.** Turn a `.macbethlist.json` or an inspected Nexus Collection into a
  queue: a single-click multi-file download for Premium keys, and a sequential browser-opener flow
  for free accounts, both landing in `Downloads/<Game>/` so the existing install path can replay
  the list without further interaction.
* **BSA browser & virtual BSA-vs-loose conflicts.** Enumerate archive contents, and report when a
  loose mod file overrides an asset packed inside a vanilla or mod `.bsa`, the case Archive
  Invalidation exists to handle and the one place where "which file actually wins" is currently
  invisible in the UI.
* **File-level diff & preview inside Browse & Hide Files…** Show both contenders for a contested
  path with a size/hash diff, plus a preview for the common modding formats (DDS/PNG with
  `ImageIO`, INI/text inline) so hiding a file does not require Finder.
* **Native ReShade / post-process shader pipeline.** A MacBeth-owned post-process stage in
  `FNVPostProcess.m` for the shader stacks that today only exist as Windows `d3d9.dll` wrappers
  (an upcoming graphics-modding track; unrelated to the VFS).
* **FOMOD C# scripted installers.** Some legacy FO3/FNV packages ship `fomod/script.cs` instead of
  declarative XML. A curated-recipe fallback for the common ones, or an opt-in helper that runs the
  script's file-selection logic, would cover them.
* **Import from Mod Organizer 2 / Vortex.** Point at an existing Windows MO2 instance and migrate
  `mods/`, `modlist.txt` and `plugins.txt` into `Mods/<Game>/mods/` + a profile, dropping (with a
  report) the entries that only make sense with x86 native code.
* **Conflict-aware plugin merging / record viewer.** An ESL/ESP merge or an xEdit-style record
  conflict view for the load order the sorter already produces — the step after ordering is
  usually deciding which of two records should win.
