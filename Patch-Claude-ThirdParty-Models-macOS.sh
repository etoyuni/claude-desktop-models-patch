#!/bin/bash
# Patch-Claude-ThirdParty-Models-macOS.sh
#
# macOS port of Guojiz/claude-desktop-tweak-models
# (https://github.com/Guojiz/claude-desktop-tweak-models).
#
# Relaxes Claude Desktop's local model-ID validation for Gateway / Mantle
# third-party providers so a provider can use its real model name (e.g.
# glm-5.2) instead of a route that must look like an Anthropic model.
#
# What it does:
#   1. Patches the validation function inside Resources/app.asar and
#      Resources/ion-dist.asar with a byte-length-preserving replacement
#      (the same trick the Windows patch uses), so asar file offsets and
#      the asar header size stay untouched.
#   2. Recomputes the per-file integrity hashes stored in each asar header
#      so Electron's embedded asar integrity validation still passes.
#   3. Updates the ElectronAsarIntegrity hashes in Contents/Info.plist.
#   4. Updates the __DATA_CONST,__asar_integrity digest embedded in the
#      Electron Framework binary (newer Electron builds validate the
#      plist dictionary against this digest).
#   5. Re-signs the app bundle with an ad-hoc signature, because the
#      original Developer ID signature no longer matches the patched files.
#
# App Management (TCC): macOS blocks writes INSIDE app bundles under
# /Applications even for root. When that happens, the script patches a
# clone of the bundle and swaps the bundles with directory renames
# (renames are allowed). The untouched original bundle is kept at
# ~/.claude-desktop-tweak-models/backups/<App>/bundle-original/.
# Alternatively, grant your terminal the App Management permission in
# System Settings -> Privacy & Security and the script will patch in place.
#
# The app must be re-patched after every Claude Desktop update.
# This script never reads, stores, or uploads any API key.
#
# Usage:
#   ./Patch-Claude-ThirdParty-Models-macOS.sh              # detect (default)
#   ./Patch-Claude-ThirdParty-Models-macOS.sh --apply     # apply patch
#   ./Patch-Claude-ThirdParty-Models-macOS.sh --revert    # restore backups
#   ./Patch-Claude-ThirdParty-Models-macOS.sh --apply --dry-run
#   ./Patch-Claude-ThirdParty-Models-macOS.sh --apply --app /Applications/Claude.app
#   ./Patch-Claude-ThirdParty-Models-macOS.sh --apply --skip-launch
set -euo pipefail

MODE="detect"
APP=""
DRY_RUN=""
SKIP_LAUNCH=0
BACKUP_ROOT="$HOME/.claude-desktop-tweak-models/backups"
PY_HELPER="$(mktemp -t claude_tweak.XXXXXX).py"

for arg in "$@"; do
  case "$arg" in
    --apply) MODE="apply" ;;
    --revert) MODE="revert" ;;
    --dry-run) DRY_RUN=1 ;;
    --skip-launch) SKIP_LAUNCH=1 ;;
    --app) shift_next=1 ;;
    --app=*) APP="${arg#--app=}" ;;
    *) if [ "${shift_next:-0}" = "1" ]; then APP="$arg"; shift_next=0; else
         echo "Unknown argument: $arg" >&2; exit 1
       fi ;;
  esac
done

cleanup() { rm -f "$PY_HELPER" 2>/dev/null || true; }
trap cleanup EXIT

# ---------------------------------------------------------------- embedded python
cat > "$PY_HELPER" << 'PYEOF'
#!/usr/bin/env python3
"""Claude Desktop (macOS) asar patcher.

Commands (argv[1]):
  detect <asar>...                print JSON status for each archive
  patch  <asar>...                patch archives, print JSON result
  digest <plist> <framework>      update __asar_integrity digest from plist
  restore <backup_dir> <asar>...  copy backups over archives
"""
import hashlib
import json
import re
import shutil
import struct
import sys

REASON = (b'expected a gateway model route referencing an Anthropic model '
          b'(e.g. claude-sonnet-4-5, anthropic/claude-*). Name routes to '
          b'match the underlying model.')

REASON_RE = re.escape(REASON)

# function NAME(ARG){return CHK(ARG)?{ok:!0}:{ok:!1,reason:"..."}}
FUNC_RE = re.compile(
    rb'function ([A-Za-z_$][\w$]*)\(([A-Za-z_$][\w$]*)\)'
    rb'\{return [A-Za-z_$][\w$]*\(\2\)\?\{ok:!0\}:'
    rb'\{ok:!1,reason:"' + REASON_RE + rb'"\}\}')

# case"gateway":case"mantle":return function(ARG){...}(REF)  (IIFE form)
IIFE_RE = re.compile(
    rb'case"gateway":case"mantle":return function\(([A-Za-z_$][\w$]*)\)'
    rb'\{return [A-Za-z_$][\w$]*\(\1\)\?\{ok:!0\}:'
    rb'\{ok:!1,reason:"' + REASON_RE + rb'"\}\}\([A-Za-z_$][\w$]*\)')

PATCHED_MARKER = re.compile(rb'function \w+\(\w\)\{return\{ok:!0\}\} {20,}')


def sha256_hex(b):
    return hashlib.sha256(b).hexdigest()


def read_header(data):
    pickle_len = struct.unpack('<I', data[4:8])[0]
    str_len = struct.unpack('<I', data[12:16])[0]
    header_json = data[16:16 + str_len]
    return 8 + pickle_len, str_len, header_json


def file_integrity(content, block_size):
    blocks = [sha256_hex(content[i:i + block_size])
              for i in range(0, len(content), block_size)]
    if not blocks:
        blocks = [sha256_hex(b'')]
    return sha256_hex(content), blocks


def walk_files(node, path=''):
    for name, e in node.get('files', {}).items():
        p = f'{path}/{name}'
        if 'files' in e:
            yield from walk_files(e, p)
        elif 'offset' in e:
            yield p, e


def detect_asar(asar_path):
    data = open(asar_path, 'rb').read()
    if FUNC_RE.search(data) or IIFE_RE.search(data):
        return {'status': 'needs-patch'}
    if PATCHED_MARKER.search(data):
        return {'status': 'already-patched'}
    return {'status': 'no-match'}


def patch_asar(asar_path):
    data = bytearray(open(asar_path, 'rb').read())
    header_size, str_len, header_json = read_header(data)

    func_matches = list(FUNC_RE.finditer(bytes(data)))
    iife_matches = list(IIFE_RE.finditer(bytes(data)))
    if not func_matches and not iife_matches:
        if PATCHED_MARKER.search(bytes(data)):
            return {'status': 'already-patched', 'hash': None}
        return {'status': 'no-match', 'hash': None}

    hdr = json.loads(header_json)
    entries = {p: e for p, e in walk_files(hdr)}
    patched_files = set()

    for m in func_matches:
        repl = b'function %s(%s){return{ok:!0}}' % (m.group(1), m.group(2))
        pad = len(m.group(0)) - len(repl)
        if pad < 0:
            raise RuntimeError(f'replacement longer than original in {asar_path}')
        data[m.start():m.end()] = repl + b' ' * pad
        for p, e in entries.items():
            off = header_size + int(e['offset'])
            if off <= m.start() < off + e['size']:
                patched_files.add(p)

    for m in iife_matches:
        repl = b'case"gateway":case"mantle":return{ok:!0}'
        pad = len(m.group(0)) - len(repl)
        if pad < 0:
            raise RuntimeError(f'replacement longer than original in {asar_path}')
        data[m.start():m.end()] = repl + b' ' * pad
        for p, e in entries.items():
            off = header_size + int(e['offset'])
            if off <= m.start() < off + e['size']:
                patched_files.add(p)

    # Recompute per-file integrity hashes in the asar header (same-length
    # hex swap, header size and all file offsets stay unchanged).
    new_json = header_json
    for p in patched_files:
        e = entries[p]
        off = header_size + int(e['offset'])
        content = bytes(data[off:off + e['size']])
        new_hash, new_blocks = file_integrity(content, e['integrity']['blockSize'])
        replacements = {e['integrity']['hash']: new_hash}
        for ob, nb in zip(e['integrity']['blocks'], new_blocks):
            replacements.setdefault(ob, nb)
        for old, new in replacements.items():
            old, new = old.encode(), new.encode()
            if old == new:
                continue
            if new_json.count(old) == 0:
                raise RuntimeError(f'hash {old[:12]}... not found in header of {asar_path}')
            new_json = new_json.replace(old, new)

    if len(new_json) != str_len:
        raise RuntimeError(f'header JSON length changed for {asar_path}')
    json.loads(new_json)
    data[16:16 + str_len] = new_json

    tmp = asar_path + '.tweak-tmp'
    with open(tmp, 'wb') as f:
        f.write(data)
    import os
    os.replace(tmp, asar_path)

    return {
        'status': 'patched',
        'files': sorted(patched_files),
        'functions': len(func_matches),
        'iife': len(iife_matches),
        'header_hash': sha256_hex(new_json),
    }


def update_digest(plist_path, framework_path):
    """Update __DATA_CONST,__asar_integrity digest in the Electron Framework."""
    import subprocess
    SENTINEL = b'AGbevlPCksUGKNL8TSn7wGmJEuJsXb2A'
    with open(framework_path, 'r+b') as f:
        blob = f.read()
        off = blob.find(SENTINEL)
        if off == -1:
            print(json.dumps({'status': 'no-slot'}))
            return
        used, version = blob[off + 32], blob[off + 33]
        if used != 1:
            print(json.dumps({'status': 'disabled'}))
            return
        if version != 1:
            raise RuntimeError(f'unknown asar integrity digest version {version}')

        out = subprocess.run(
            ['plutil', '-convert', 'json', '-o', '-', plist_path],
            capture_output=True, check=True).stdout
        integrity = json.loads(out).get('ElectronAsarIntegrity')
        if not integrity:
            raise RuntimeError('ElectronAsarIntegrity missing in Info.plist')

        h = hashlib.sha256()
        for k in sorted(integrity.keys()):
            e = integrity[k]
            h.update(k.encode())
            h.update(e['algorithm'].encode())
            h.update(e['hash'].encode())
        digest = h.digest()
        if blob[off + 34:off + 66] == digest:
            print(json.dumps({'status': 'unchanged'}))
            return
        f.seek(off + 34)
        f.write(digest)
        print(json.dumps({'status': 'updated', 'digest': digest.hex()}))


def main():
    cmd = sys.argv[1]
    if cmd == 'detect':
        print(json.dumps({a: detect_asar(a) for a in sys.argv[2:]}))
    elif cmd == 'patch':
        results = {}
        for a in sys.argv[2:]:
            results[a] = patch_asar(a)
        print(json.dumps(results))
    elif cmd == 'digest':
        update_digest(sys.argv[2], sys.argv[3])
    elif cmd == 'restore':
        backup_dir, asars = sys.argv[2], sys.argv[3:]
        for a in asars:
            backup = backup_dir + '/' + a.rsplit('/', 1)[-1]
            shutil.copy2(backup, a)
        print(json.dumps({'status': 'restored', 'count': len(asars)}))


if __name__ == '__main__':
    main()
PYEOF

# ---------------------------------------------------------------- helpers
log() { printf '%s\n' "$*"; }

find_app() {
  if [ -n "$APP" ]; then
    [ -d "$APP" ] || { log "ERROR: app not found: $APP"; exit 1; }
    echo "$APP"
    return
  fi
  for candidate in /Applications/Claude.app ~/Applications/Claude.app; do
    if [ -d "$candidate" ]; then
      echo "$candidate"
      return
    fi
  done
  mdfind "kMDItemCFBundleIdentifier == 'com.anthropic.claudefordesktop'" 2>/dev/null | head -1
}

quit_claude() {
  osascript -e 'tell application "Claude" to quit' 2>/dev/null || true
  for _ in $(seq 1 20); do
    pgrep -x Claude >/dev/null 2>&1 || return 0
    sleep 0.5
  done
  pkill -f "Claude.app/Contents/" 2>/dev/null || true
  sleep 1
}

require_plist_hash_update() {
  # Only archives that already have an ElectronAsarIntegrity entry need one.
  /usr/libexec/PlistBuddy -c "Print :ElectronAsarIntegrity:$2" "$1" >/dev/null 2>&1
}

resign() {
  local target="$1"
  log "Re-signing $target with an ad-hoc signature..."
  codesign --force --deep --sign - "$target" 2>&1 | grep -v "^$" || true
  if codesign --verify "$target" 2>/dev/null; then
    log "Code signature is valid (ad-hoc)."
  else
    log "WARNING: codesign verification failed."
  fi
}

asars_of() { echo "$1/Contents/Resources/app.asar" "$1/Contents/Resources/ion-dist.asar"; }

# patch_core <app_path>
# Patches asars + Info.plist + framework digest, re-signs. Assumes the app
# is not running and the path is writable.
patch_core() {
  local target="$1"
  local resources="$target/Contents/Resources"
  local plist="$target/Contents/Info.plist"
  local framework="$target/Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework"
  local asars=()
  local a
  for a in $(asars_of "$target"); do
    [ -f "$a" ] && asars+=("$a")
  done
  [ "${#asars[@]}" -gt 0 ] || { log "ERROR: no asar archives found in $resources"; exit 1; }

  log "Patching asar archives (length-preserving in-place replacement)..."
  local result_json
  result_json="$(python3 "$PY_HELPER" patch "${asars[@]}")"
  log "$result_json"

  log "Updating ElectronAsarIntegrity hashes in Info.plist..."
  for a in "${asars[@]}"; do
    local name key new_hash
    name="$(basename "$a")"
    key="Resources/$name"
    new_hash="$(echo "$result_json" | python3 -c "import json,sys; r=json.load(sys.stdin); print(r['$a'].get('header_hash') or '')")"
    if [ -n "$new_hash" ] && require_plist_hash_update "$plist" "$key"; then
      /usr/libexec/PlistBuddy -c "Set :ElectronAsarIntegrity:$key:hash $new_hash" "$plist"
      log "  $key -> $new_hash"
    fi
  done

  if [ -f "$framework" ]; then
    log "Updating Electron Framework asar-integrity digest..."
    python3 "$PY_HELPER" digest "$plist" "$framework"
  fi

  resign "$target"
}

bundle_writable() {
  local resources="$1/Contents/Resources"
  if touch "$resources/.claude-tweak-probe" 2>/dev/null; then
    rm -f "$resources/.claude-tweak-probe"
    return 0
  fi
  return 1
}

APP_PATH="$(find_app)"
[ -n "$APP_PATH" ] || { log "ERROR: Claude Desktop was not found. Install it, open it once, then rerun."; exit 1; }
BACKUP_DIR="$BACKUP_ROOT/$(basename "$APP_PATH" .app)"
BUNDLE_BACKUP="$BACKUP_DIR/bundle-original"

log "Claude app: $APP_PATH"
log "Mode: $MODE${DRY_RUN:+ (dry run)}"

# ---------------------------------------------------------------- detect
if [ "$MODE" = "detect" ]; then
  ASARS=()
  for a in $(asars_of "$APP_PATH"); do
    [ -f "$a" ] && ASARS+=("$a")
  done
  python3 "$PY_HELPER" detect "${ASARS[@]}"
  exit 0
fi

# ---------------------------------------------------------------- revert
if [ "$MODE" = "revert" ]; then
  if [ -d "$BUNDLE_BACKUP" ]; then
    log "Quitting Claude Desktop..."
    quit_claude
    log "Restoring the original app bundle (App Management-safe swap)..."
    local_old="$(mktemp -d "${TMPDIR:-/tmp}/claude-tweak-swap.XXXXXX")"
    mv "$APP_PATH" "$local_old/old"
    mv "$BUNDLE_BACKUP/$(basename "$APP_PATH")" "$APP_PATH"
    rm -rf "$local_old"
    log "Original bundle restored (with the original Developer ID signature)."
  elif [ -d "$BACKUP_DIR" ]; then
    if ! bundle_writable "$APP_PATH"; then
      log "ERROR: macOS App Management blocks writes inside $APP_PATH and no original-bundle backup exists."
      log "Grant your terminal the App Management permission (System Settings -> Privacy & Security -> App Management) and rerun."
      exit 1
    fi
    log "Quitting Claude Desktop..."
    quit_claude
    ASARS=()
    for a in $(asars_of "$APP_PATH"); do
      [ -f "$a" ] && ASARS+=("$a")
    done
    python3 "$PY_HELPER" restore "$BACKUP_DIR" "${ASARS[@]}" >/dev/null
    [ -f "$BACKUP_DIR/Info.plist" ] && cp "$BACKUP_DIR/Info.plist" "$APP_PATH/Contents/Info.plist"
    FRAMEWORK="$APP_PATH/Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework"
    if [ -f "$BACKUP_DIR/Electron Framework" ] && [ -f "$FRAMEWORK" ]; then
      cp "$BACKUP_DIR/Electron Framework" "$FRAMEWORK"
    fi
    resign "$APP_PATH"
  else
    log "ERROR: no backups found: $BACKUP_DIR"
    exit 1
  fi
  log "Restored. Launching Claude Desktop..."
  if [ "$SKIP_LAUNCH" = "0" ]; then open "$APP_PATH"; fi
  exit 0
fi

# ---------------------------------------------------------------- apply
[ "$MODE" = "apply" ] || { log "ERROR: unknown mode $MODE"; exit 1; }

ASARS=()
for a in $(asars_of "$APP_PATH"); do
  [ -f "$a" ] && ASARS+=("$a")
done
[ "${#ASARS[@]}" -gt 0 ] || { log "ERROR: no asar archives found"; exit 1; }

STATUS_JSON="$(python3 "$PY_HELPER" detect "${ASARS[@]}")"
log "Current state: $STATUS_JSON"
if echo "$STATUS_JSON" | grep -q '"needs-patch"'; then
  :
elif echo "$STATUS_JSON" | grep -q '"already-patched"'; then
  log "Already patched. Nothing to do."
  exit 0
else
  log "No known validation snippet was found. Claude Desktop may have changed; this script needs an update."
  exit 1
fi

if [ "$DRY_RUN" = "1" ]; then
  log "Dry run: would patch ${#ASARS[@]} asar archive(s), update Info.plist ElectronAsarIntegrity, update the Electron Framework integrity digest, and re-sign the app."
  exit 0
fi

log "Quitting Claude Desktop..."
quit_claude

log "Backing up original files to $BACKUP_DIR ..."
mkdir -p "$BACKUP_DIR"
for a in "${ASARS[@]}"; do
  [ -f "$BACKUP_DIR/$(basename "$a")" ] || cp "$a" "$BACKUP_DIR/"
done
[ -f "$BACKUP_DIR/Info.plist" ] || cp "$APP_PATH/Contents/Info.plist" "$BACKUP_DIR/Info.plist"
FRAMEWORK="$APP_PATH/Contents/Frameworks/Electron Framework.framework/Versions/A/Electron Framework"
if [ -f "$FRAMEWORK" ] && [ ! -f "$BACKUP_DIR/Electron Framework" ]; then
  cp "$FRAMEWORK" "$BACKUP_DIR/Electron Framework"
fi

if bundle_writable "$APP_PATH"; then
  patch_core "$APP_PATH"
else
  log "App Management (TCC) blocks writes inside the bundle; using the clone-and-swap approach..."
  CLONE_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/claude-tweak-clone.XXXXXX")"
  CLONE="$CLONE_PARENT/$(basename "$APP_PATH")"
  log "Cloning the app bundle to $CLONE ..."
  cp -R "$APP_PATH" "$CLONE"
  patch_core "$CLONE"
  log "Swapping bundles..."
  mkdir -p "$BUNDLE_BACKUP"
  if [ -d "$BUNDLE_BACKUP/$(basename "$APP_PATH")" ]; then
    # Original bundle already saved (this is a re-apply after an update):
    # move the current (outdated) bundle out of /Applications and discard it.
    mv "$APP_PATH" "$CLONE_PARENT/old"
    rm -rf "$CLONE_PARENT/old"
  else
    mv "$APP_PATH" "$BUNDLE_BACKUP/$(basename "$APP_PATH")"
    log "Original bundle saved to $BUNDLE_BACKUP/"
  fi
  mv "$CLONE" "$APP_PATH"
  rm -rf "$CLONE_PARENT"
fi

log "Done."
if [ "$SKIP_LAUNCH" = "0" ]; then
  log "Launching Claude Desktop..."
  open "$APP_PATH"
fi
log "After Claude Desktop starts, add or re-save your third-party provider (Developer Mode -> models/providers) with its real model ID, e.g. glm-5.2."
log "If Claude Desktop updates later, rerun this script: $0 --apply"
