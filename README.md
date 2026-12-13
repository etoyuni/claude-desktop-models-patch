# Claude Desktop Model ID Validation Patch (macOS)

[Русский](README.ru.md)

A single bash script that patches Claude Desktop on macOS to remove the local
model ID validation for third-party Gateway / Mantle providers. After the
patch, a provider can use its real model ID, such as `glm-5.2`, instead of a
route that must look like an Anthropic model name.

The script only touches local validation logic inside the app bundle. It does
not create a gateway, does not request, store or upload API keys, and does not
modify network traffic.

This project is not affiliated with Anthropic. It is not part of Claude
Desktop, Claude Code or Claude Web. Use it at your own risk and check that it
complies with the terms of the software and model services you use.

## Requirements

- macOS with Claude Desktop installed (`/Applications/Claude.app` or
  `~/Applications/Claude.app`)
- `python3` (system Command Line Tools build or Homebrew build, both work)
- stock macOS tools: `codesign`, `PlistBuddy`, `osascript` — nothing to install

Tested with Claude Desktop 7.37095.0 on macOS arm64.

## Usage

```sh
curl -fLO https://raw.githubusercontent.com/etoyuni/claude-desktop-models-patch/main/Patch-Claude-ThirdParty-Models-macOS.sh
chmod +x Patch-Claude-ThirdParty-Models-macOS.sh

./Patch-Claude-ThirdParty-Models-macOS.sh             # status only (default)
./Patch-Claude-ThirdParty-Models-macOS.sh --apply     # patch
./Patch-Claude-ThirdParty-Models-macOS.sh --revert    # restore from backups
```

Options:

| Option | Description |
|---|---|
| `--apply` | Apply the patch |
| `--revert` | Restore the original files |
| `--app PATH` | Use a non-default Claude Desktop location |
| `--dry-run` | With `--apply`: report what would be done, change nothing |
| `--skip-launch` | Do not (re)launch Claude Desktop after patching |

Recommended order:

1. Enable Developer Mode in Claude Desktop settings and open the
   models / providers page once.
2. Run the script with no arguments; the status should report
   `needs-patch` for both archives.
3. Run `--apply`. The script quits Claude Desktop, patches, re-signs and
   relaunches the app.
4. Add or re-save your provider in the models / providers page with its real
   model ID.

Example for a Claude-compatible gateway:

```
Provider:        Gateway
Base URL:        https://ascengate.me
Auth scheme:     bearer
Model ID:        glm-5.2
Display name:    GLM-5.2
```

## How it works

On macOS the model ID validation lives in two bundled archives:
`Contents/Resources/app.asar` and `Contents/Resources/ion-dist.asar`. The
script replaces the validation function so that it always succeeds:

```
function ix(e){return Qb(e)?{ok:!0}:{ok:!1,reason:"expected a gateway model route ..."}}
```

becomes

```
function ix(e){return{ok:!0}}            (padded with spaces to the original length)
```

The replacement is byte-length preserving, so asar file offsets and the asar
header size stay untouched. On top of that, macOS adds several protection
layers that the script handles:

1. Per-file integrity hashes stored in each asar header are recomputed for
   the patched files.
2. The `ElectronAsarIntegrity` hashes in `Contents/Info.plist` (SHA256 of the
   asar header JSON) are updated.
3. The `__DATA_CONST,__asar_integrity` digest embedded in the Electron
   Framework binary is recalculated from the updated plist values.
4. The app bundle is re-signed with an ad-hoc signature, because the original
   Developer ID signature no longer matches the modified files.
5. If macOS App Management (TCC) blocks writes inside `/Applications`, the
   script patches a clone of the bundle and swaps the bundles with directory
   renames, keeping the untouched original as a backup.

## Backups and restore

Everything is stored in `~/.claude-desktop-tweak-models/backups/<App>/`:

- `app.asar`, `ion-dist.asar`, `Info.plist`, `Electron Framework` — file-level
  backups
- `bundle-original/` — the untouched original app bundle with the original
  signature (used when App Management blocks direct writes)

`--revert` restores the original state. If the script reports
`No known validation snippet was found`, Claude Desktop changed its bundled
code and the matching rules in the script need an update.

## Notes and limitations

- Claude Desktop auto-updates replace the patched files. Re-run
  `--apply` after every update.
- The ad-hoc signature replaces the original Anthropic Developer ID
  signature. The app runs normally, but items previously saved in the
  keychain may become unavailable, so a one-time re-login in the app may be
  required.
- The script does not enable Developer Mode and does not configure providers;
  both are done in Claude Desktop's own UI.
- Only the gateway/mantle model ID validation is patched; nothing else in the
  app is modified.

## Credits

This project is based on
[Guojiz/claude-desktop-tweak-models](https://github.com/Guojiz/claude-desktop-tweak-models).
That repository targets Claude Desktop on Windows (PowerShell scripts);
this repository is the macOS port of the same patch.
