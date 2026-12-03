#!/usr/bin/env bash
# Build Flutter web (same-origin) on this machine and upload to Kamatera.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="${HOME}/development/flutter/bin:${PATH}"

REMOTE_HOST="${PRIVET_REMOTE_HOST:-root@78.138.46.160}"
REMOTE_DIR="${PRIVET_REMOTE_DIR:-/home/alex/privet/server}"

preserve_static_extras() {
  local stage="$1"
  rm -rf "$stage"
  mkdir -p "$stage"
  # downloads/ and install/ stay in place. Copying them aside blows the /tmp
  # quota (each Android APK is ~500MB, and old releases are kept).
  if [[ -f "$ROOT/server/public/version.json" ]]; then
    cp -a "$ROOT/server/public/version.json" "$stage/version.json"
  fi
}

restore_static_extras() {
  local stage="$1"
  if [[ -f "$stage/version.json" ]]; then
    cp -a "$stage/version.json" "$ROOT/server/public/version.json"
  fi
  rm -rf "$stage"
}

STAGE="$(mktemp -d)"
preserve_static_extras "$STAGE"

STAMP="$(date -u +%Y%m%d-%H%M%S)"
VERSION_INFO="$(python3 - "$ROOT/app/pubspec.yaml" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
for line in text.splitlines():
    if line.startswith("version:"):
        raw = line.split(":", 1)[1].strip()
        if "+" in raw:
            ver, build = raw.split("+", 1)
        else:
            ver, build = raw, "0"
        print(f"{ver} {build}")
        break
else:
    raise SystemExit("version not found")
PY
)"
read -r VERSION BUILD_NUMBER <<< "$VERSION_INFO"

cd "$ROOT/app"
# Same-origin: browser uses https://messenger.banderdog.com (no localhost API).
flutter build web --release \
  --pwa-strategy=none \
  --dart-define=PRIVET_BUILD="$STAMP" \
  --dart-define=PRIVET_VERSION="$VERSION" \
  --dart-define=PRIVET_BUILD_NUMBER="$BUILD_NUMBER" \
  --no-wasm-dry-run

rsync -a --delete \
  --exclude 'downloads/' \
  --exclude 'install/' \
  --exclude 'habitation/' \
  "$ROOT/app/build/web/" "$ROOT/server/public/"
rm -f "$ROOT/server/public/flutter_service_worker.js"
restore_static_extras "$STAGE"

printf '%s\n' "$STAMP" > "$ROOT/server/public/BUILD_STAMP.txt"
python3 - <<PY
from pathlib import Path
import re, shutil
stamp = "$STAMP"
root = Path("$ROOT/server/public")

# Ensure custom PWA assets survive Flutter publish (also copied from app/web/).
src_web = Path("$ROOT/app/web")
for name in ("sw.js", "pwa-install.js", "manifest.json"):
    src = src_web / name
    if src.is_file():
        shutil.copy2(src, root / name)

# Stamp service worker cache version.
sw = root / "sw.js"
if sw.is_file():
    sw.write_text(sw.read_text().replace("__PRIVET_BUILD__", stamp))

# The freshly built Flutter shell lands at public/index.html — relocate it to
# /app/ so the marketing landing page can own the site root.
shell = (root / "index.html").read_text()
# Stamp every flutter_bootstrap.js reference (preload hint + the loader's
# s.src=) so the cache-buster never stays as the literal BUILD_STAMP placeholder.
shell = re.sub(
    r"flutter_bootstrap\.js(\?v=[^'\"]+)?",
    f"flutter_bootstrap.js?v={stamp}",
    shell,
)
# Prefer absolute PWA asset URLs after relocate under /app/.
shell = shell.replace('href="manifest.json"', 'href="/manifest.json"')
shell = shell.replace("href='manifest.json'", "href='/manifest.json'")
shell = re.sub(
    r'src="pwa-install\.js"',
    'src="/pwa-install.js"',
    shell,
)
shell = re.sub(
    r"src='pwa-install\.js'",
    "src='/pwa-install.js'",
    shell,
)
app_dir = root / "app"
app_dir.mkdir(exist_ok=True)
(app_dir / "index.html").write_text(shell)

# Landing page (source-controlled) becomes the public site root.
# Stamp download card versions from pubspec so the marketing site
# never lags behind the shipped release.
landing_src = Path("$ROOT/server/landing/index.html")
landing_html = landing_src.read_text()
landing_html = re.sub(r"v\d+\.\d+\.\d+", f"v{'$VERSION'}", landing_html)
landing_src.write_text(landing_html)
(root / "index.html").write_text(landing_html)

# Cache-bust the Flutter engine bundle reference.
boot = root / "flutter_bootstrap.js"
bt = boot.read_text()
bt = bt.replace(
    '"mainJsPath":"main.dart.js"',
    f'"mainJsPath":"main.dart.js?v={stamp}"',
)
bt = re.sub(
    r'"mainJsPath":"main\.dart\.js\?v=[^"]+"',
    f'"mainJsPath":"main.dart.js?v={stamp}"',
    bt,
)
boot.write_text(bt)
print(f"landing at /, chat at /app/ (v={stamp})")
PY

echo "Uploading to ${REMOTE_HOST}:${REMOTE_DIR} ..."
rsync -az --delete \
  --exclude 'data/' \
  --exclude 'node_modules/' \
  --exclude '.env' \
  --exclude 'ecosystem.config.cjs' \
  "$ROOT/server/src/" "${REMOTE_HOST}:${REMOTE_DIR}/src/"

rsync -az \
  "$ROOT/server/package.json" \
  "$ROOT/server/package-lock.json" \
  "${REMOTE_HOST}:${REMOTE_DIR}/"

if [[ -f "$ROOT/server/.env" ]]; then
  rsync -az "$ROOT/server/.env" "${REMOTE_HOST}:${REMOTE_DIR}/.env"
  echo "Uploaded server/.env (GEMINI_API_KEY for AI)"
fi

rsync -az --delete \
  --exclude 'downloads/' \
  --exclude 'install/' \
  --exclude 'habitation/' \
  "$ROOT/server/public/" "${REMOTE_HOST}:${REMOTE_DIR}/public/"

# Always ship install + the current release + version.json.
# Do not sync the whole downloads archive: each old APK is ~500MB and the
# production disk is 20GB. Upload one copy of each artifact, then hardlink
# the versioned filename on the server (identical SHA256SUMS entries).
rsync -az "$ROOT/server/public/install/" "${REMOTE_HOST}:${REMOTE_DIR}/public/install/"
# habitation/ is a small standalone side app (not part of the Flutter web build);
# the --delete syncs above would otherwise wipe it from the site.
if [[ -d "$ROOT/server/public/habitation" ]]; then
  rsync -az "$ROOT/server/public/habitation/" "${REMOTE_HOST}:${REMOTE_DIR}/public/habitation/"
fi
DL="$ROOT/server/public/downloads"
ssh -o BatchMode=yes "$REMOTE_HOST" "mkdir -p '${REMOTE_DIR}/public/downloads'"
CURRENT_DOWNLOADS=(
  "$DL/privet-android.apk"
  "$DL/privet-linux-amd64.deb"
  "$DL/privet-linux-x64.tar.gz"
  "$DL/Privet-Setup.exe"
)
if [[ -f "$DL/SHA256SUMS.txt" ]]; then
  CURRENT_DOWNLOADS+=("$DL/SHA256SUMS.txt")
fi
rsync -az "${CURRENT_DOWNLOADS[@]}" "${REMOTE_HOST}:${REMOTE_DIR}/public/downloads/"
if [[ -f "$ROOT/server/public/version.json" ]]; then
  rsync -az "$ROOT/server/public/version.json" "${REMOTE_HOST}:${REMOTE_DIR}/public/version.json"
fi

ssh -o BatchMode=yes "$REMOTE_HOST" bash -s <<REMOTE
set -euo pipefail
cd "${REMOTE_DIR}/public/downloads"
for f in privet-android-*.apk privet_*.deb Privet-Setup-*.exe; do
  [[ -e "\$f" ]] || continue
  case "\$f" in
    privet-android-${VERSION}.apk|privet_${VERSION}_amd64.deb|Privet-Setup-${VERSION}.exe) continue ;;
  esac
  rm -f "\$f"
done
[[ -f privet-android.apk ]] && ln -f privet-android.apk "privet-android-${VERSION}.apk"
[[ -f privet-linux-amd64.deb ]] && ln -f privet-linux-amd64.deb "privet_${VERSION}_amd64.deb"
[[ -f Privet-Setup.exe ]] && ln -f Privet-Setup.exe "Privet-Setup-${VERSION}.exe"
df -h /
REMOTE

ssh -o BatchMode=yes "$REMOTE_HOST" bash -s <<REMOTE
set -euo pipefail
# Match PM2 interpreter (native modules must match Node ABI).
export PATH="/root/.nvm/versions/node/v26.2.0/bin:\${PATH}"
cd "$REMOTE_DIR"
node -v
npm ci --omit=dev
pm2 restart privet
pm2 describe privet | head -20
REMOTE

echo "Deployed to https://messenger.banderdog.com/  stamp=${STAMP}"
echo "Confirm green badge v41 next to Privet."
