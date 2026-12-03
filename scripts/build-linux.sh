#!/usr/bin/env bash
# Build native Flutter Linux desktop (GTK), tarball, .deb, and local install.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="${HOME}/development/flutter/bin:${PATH}"

OUT="$ROOT/server/public/downloads"
INSTALL_DIR="${PRIVET_INSTALL_DIR:-$HOME/Apps/privet}"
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
STAMP="${PRIVET_BUILD:-$(date -u +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"

# PRIVET_SKIP_DOWNLOADS=1 → install ~/Apps/privet only (skip .deb/.tar.gz).
# Desktop app MUST always use production API — never localhost (breaks web peers).
SKIP_DOWNLOADS="${PRIVET_SKIP_DOWNLOADS:-0}"
PRIVET_API_DEFINE="${PRIVET_API:-https://messenger.banderdog.com}"
case "$PRIVET_API_DEFINE" in
  *127.0.0.1*|*localhost*)
    echo "Refusing Linux build with localhost API ($PRIVET_API_DEFINE)." >&2
    echo "The Ubuntu app must use https://messenger.banderdog.com so it sees web users." >&2
    echo "Omit PRIVET_API (production is the default). Local web stays on deploy-web.sh :7777." >&2
    exit 1
    ;;
esac

cd "$ROOT/app"
# tray_manager needs ayatana-appindicator3 headers; local_notifier needs
# libnotify headers. Prefer system -dev; otherwise use the repo-local extract
# under .local-build-deps (no sudo).
LOCAL_PC="$ROOT/.local-build-deps/pkgconfig"
need_local_pc=0
if ! pkg-config --exists ayatana-appindicator3-0.1 2>/dev/null && \
   ! pkg-config --exists appindicator3-0.1 2>/dev/null; then
  need_local_pc=1
fi
if ! pkg-config --exists libnotify 2>/dev/null; then
  need_local_pc=1
fi
if [[ "$need_local_pc" -eq 1 ]]; then
  if [[ -d "$LOCAL_PC" ]]; then
    export PKG_CONFIG_PATH="$LOCAL_PC${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    echo "Using local ayatana-appindicator / libnotify pkg-config at $LOCAL_PC"
  else
    echo "Missing desktop native -dev headers for tray_manager / local_notifier." >&2
    echo "Install: sudo apt-get install -y libayatana-appindicator3-dev libnotify-dev" >&2
    echo "Or recreate .local-build-deps (see agent notes)." >&2
    exit 1
  fi
fi
if ! pkg-config --exists ayatana-appindicator3-0.1 2>/dev/null && \
   ! pkg-config --exists appindicator3-0.1 2>/dev/null; then
  echo "Missing ayatana-appindicator3 for tray_manager." >&2
  echo "Install: sudo apt-get install -y libayatana-appindicator3-dev" >&2
  exit 1
fi
if ! pkg-config --exists libnotify 2>/dev/null; then
  echo "Missing libnotify for local_notifier." >&2
  echo "Install: sudo apt-get install -y libnotify-dev" >&2
  exit 1
fi
flutter pub get

# Linux flutter_webrtc: cache receiver tracks on getTransceivers/OnTrack so
# mediaStreamAddTrack can resolve mid-call camera upgrades. Do not look up via
# receivers() inside MediaTrackForId — that re-entrant path crashed the app.
WEBRTC_CC="$(find "$HOME/.pub-cache/hosted" -path '*flutter_webrtc-*/common/cpp/src/flutter_peerconnection.cc' 2>/dev/null | sort | tail -1 || true)"
if [[ -n "$WEBRTC_CC" ]]; then
  python3 - "$WEBRTC_CC" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
changed = False

# 1) Cache tracks in GetTransceivers
old_gt = """void FlutterPeerConnection::GetTransceivers(
    RTCPeerConnection* pc,
    std::unique_ptr<MethodResultProxy> result) {
  std::shared_ptr<MethodResultProxy> result_ptr(result.release());
  EncodableMap map;
  EncodableList info;
  auto transceivers = pc->transceivers();
  for (scoped_refptr<RTCRtpTransceiver> transceiver :
       transceivers.std_vector()) {
    info.push_back(EncodableValue(transceiverToMap(transceiver)));
  }
  map[EncodableValue("transceivers")] = EncodableValue(info);
  result_ptr->Success(EncodableValue(map));
}"""
new_gt = """void FlutterPeerConnection::GetTransceivers(
    RTCPeerConnection* pc,
    std::unique_ptr<MethodResultProxy> result) {
  std::shared_ptr<MethodResultProxy> result_ptr(result.release());
  EncodableMap map;
  EncodableList info;
  auto transceivers = pc->transceivers();
  for (scoped_refptr<RTCRtpTransceiver> transceiver :
       transceivers.std_vector()) {
    info.push_back(EncodableValue(transceiverToMap(transceiver)));
    // Cache receiver tracks so mediaStreamAddTrack can resolve them later.
    // Unified-plan mid-call upgrades often never put these in remote_streams_,
    // and looking them up via receivers() inside MediaTrackForId can crash.
    if (transceiver.get() != nullptr) {
      auto receiver = transceiver->receiver();
      if (receiver.get() != nullptr) {
        auto track = receiver->track();
        if (track.get() != nullptr) {
          base_->local_tracks_[track->id().std_string()] = track;
        }
      }
    }
  }
  map[EncodableValue("transceivers")] = EncodableValue(info);
  result_ptr->Success(EncodableValue(map));
}"""
if 'Cache receiver tracks so mediaStreamAddTrack' not in text and old_gt in text:
    text = text.replace(old_gt, new_gt, 1)
    changed = True

# 2) Register OnTrack streams + cache track
old_ot = """void FlutterPeerConnectionObserver::OnTrack(
    scoped_refptr<RTCRtpTransceiver> transceiver) {
  auto receiver = transceiver->receiver();
  EncodableMap params;
  EncodableList streams_info;
  auto streams = receiver->streams();
  for (scoped_refptr<RTCMediaStream> item : streams.std_vector()) {
    streams_info.push_back(EncodableValue(mediaStreamToMap(item, id_)));
  }
  params[EncodableValue("event")] = "onTrack";
  params[EncodableValue("streams")] = EncodableValue(streams_info);
  params[EncodableValue("track")] =
      EncodableValue(mediaTrackToMap(receiver->track()));
  params[EncodableValue("receiver")] =
      EncodableValue(rtpReceiverToMap(receiver));
  params[EncodableValue("transceiver")] =
      EncodableValue(transceiverToMap(transceiver));

  event_channel_->Success(EncodableValue(params));
}"""
new_ot = """void FlutterPeerConnectionObserver::OnTrack(
    scoped_refptr<RTCRtpTransceiver> transceiver) {
  auto receiver = transceiver->receiver();
  EncodableMap params;
  EncodableList streams_info;
  auto streams = receiver->streams();
  for (scoped_refptr<RTCMediaStream> item : streams.std_vector()) {
    // Register so videoRendererSetSrcObject / MediaTrackForId can resolve them.
    remote_streams_[item->id().std_string()] = item;
    streams_info.push_back(EncodableValue(mediaStreamToMap(item, id_)));
  }
  auto track = receiver->track();
  if (track.get() != nullptr && base_ != nullptr) {
    base_->local_tracks_[track->id().std_string()] = track;
  }
  params[EncodableValue("event")] = "onTrack";
  params[EncodableValue("streams")] = EncodableValue(streams_info);
  params[EncodableValue("track")] =
      EncodableValue(mediaTrackToMap(track));
  params[EncodableValue("receiver")] =
      EncodableValue(rtpReceiverToMap(receiver));
  params[EncodableValue("transceiver")] =
      EncodableValue(transceiverToMap(transceiver));

  event_channel_->Success(EncodableValue(params));
}"""
if 'Register so videoRendererSetSrcObject' not in text and old_ot in text:
    text = text.replace(old_ot, new_ot, 1)
    changed = True

# 3) Strip any receivers()-inside-MediaTrackForId crash patch
crash = """  // Unified-plan: receiver tracks from a SendOnly→SendRecv upgrade often
  // never land in remote_streams_ (onTrack may not re-fire). Android resolves
  // these via getTransceiversTrack — mirror that here so mediaStreamAddTrack
  // can bind mid-call camera enable on Linux/desktop.
  if (peerconnection_ != nullptr) {
    auto receivers = peerconnection_->receivers();
    for (scoped_refptr<RTCRtpReceiver> receiver : receivers.std_vector()) {
      auto track = receiver->track();
      if (track != nullptr && track->id().std_string() == id) {
        return track;
      }
    }
  }
"""
safe = """  // Receiver tracks are cached into base_->local_tracks_ from OnTrack /
  // GetTransceivers (see those sites). Do not call receivers() here — that
  // re-entrant lookup during mediaStreamAddTrack crashed the Linux app.
"""
if crash in text:
    text = text.replace(crash, safe, 1)
    changed = True

if changed:
    path.write_text(text)
    print(f'patched {path}')
else:
    print(f'flutter_webrtc already patched ({path})')
PY
else
  echo "WARNING: could not locate flutter_webrtc to patch" >&2
fi

# glibc-compat fix: the build machine (Ubuntu 24.04, glibc 2.39, GCC 13)
# emits references that don't exist on Ubuntu 22.04 (glibc 2.35, GCC 11):
#   - __isoc23_strtol / __isoc23_sscanf / __isoc23_strtoul  (GLIBC_2.38)
#     ← glibc headers redirect when _GNU_SOURCE + new C23 mode; we pin
#     __GLIBC_USE_C2X_STRTOL=0 via a forced header (features.h has an include
#     guard, so it sticks) for the plugin's own code.
#   - _ZSt21ios_base_library_initv  (GLIBCXX_3.4.32)    ← GCC 13 libstdc++
#     headers emit it; statically linking libstdc++ into the plugin removes
#     the runtime dependency on the distro's libstdc++ version.
#   - arc4random (GLIBC_2.36) / __isoc23_strtoul (GLIBC_2.38)  ← pulled in
#     by the statically-linked GCC 13 libstdc++.a internals; we provide local
#     shim definitions so they resolve inside the plugin.
# Only libflutter_webrtc_plugin.so is affected; every other bundle lib already
# stays within glibc 2.34 / GLIBCXX_3.4.29 (present on Ubuntu 22.04).
WEBRTC_LINUX_CMAKE="$(find "$HOME/.pub-cache/hosted" -path '*flutter_webrtc-*/linux/CMakeLists.txt' 2>/dev/null | sort | tail -1 || true)"
if [[ -n "$WEBRTC_LINUX_CMAKE" ]]; then
  PLUGIN_LINUX_DIR="$(dirname "$WEBRTC_LINUX_CMAKE")"
  cat >"$PLUGIN_LINUX_DIR/privet_compat_no_c23.h" <<'HDR'
#ifndef PRIVET_COMPAT_NO_C23_H
#define PRIVET_COMPAT_NO_C23_H
// Force the pre-2.38 strtol/sscanf ABI. glibc 2.38+ headers redirect these
// to __isoc23_* symbols when _GNU_SOURCE is defined. features.h is include-
// guarded, so this include-first header pins __GLIBC_USE_C2X_STRTOL=0 for all
// subsequent libc headers in this translation unit, keeping the GLIBC_2.2.5
// symbols that exist on Ubuntu 22.04 (glibc 2.35).
#include <features.h>
#undef __GLIBC_USE_C2X_STRTOL
#define __GLIBC_USE_C2X_STRTOL 0
#endif
HDR
  cat >"$PLUGIN_LINUX_DIR/privet_compat_shims.cc" <<'SHIM'
#include <stdint.h>
#include <stdlib.h>
#include <sys/random.h>
#include <time.h>

extern "C" {

// glibc 2.36+ symbol, absent on Ubuntu 22.04 (glibc 2.35). The statically
// linked GCC 13 libstdc++ (random_device) references it; getrandom has been
// available since glibc 2.25, so this is a drop-in entropy source.
unsigned int arc4random(void) {
  uint32_t v = 0;
  if (getrandom(&v, sizeof(v), 0) == sizeof(v)) return v;
  v = (uint32_t)rand();
  v ^= (uint32_t)(clock() << 16);
  v ^= (uint32_t)(uintptr_t)&v;
  return v ? v : 0x9e3779b9u;
}

// glibc 2.38+ symbol, absent on Ubuntu 22.04. libstdc++ uses it for numeric
// string conversion; plain strtoul is ABI-equivalent for those call sites.
unsigned long int __isoc23_strtoul(const char* nptr, char** endptr, int base) {
  return strtoul(nptr, endptr, base);
}

}
SHIM
  python3 - "$WEBRTC_LINUX_CMAKE" "$PLUGIN_LINUX_DIR" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
plugin_dir = sys.argv[2]
text = path.read_text()
if 'privet_compat_no_c23.h' in text:
    print(f'flutter_webrtc glibc-compat already patched ({path})')
else:
    include_flag = '-include%s/privet_compat_no_c23.h' % plugin_dir
    text = text.replace(
        '  "flutter_webrtc_plugin.cc"',
        '  "flutter_webrtc_plugin.cc"\n'
        '  "%s/privet_compat_shims.cc"' % plugin_dir,
        1,
    )
    text = text.replace(
        "set_target_properties(${PLUGIN_NAME} PROPERTIES\n  CXX_VISIBILITY_PRESET hidden)",
        "set_target_properties(${PLUGIN_NAME} PROPERTIES\n  CXX_VISIBILITY_PRESET hidden)\n"
        "# glibc-compat: pin __GLIBC_USE_C2X_STRTOL=0 (avoids __isoc23_* refs that\n"
        "# require glibc 2.38, absent on Ubuntu 22.04) and statically link libstdc++\n"
        "# so the plugin does not depend on the distro's libstdc++ version\n"
        "# (GCC 13's GLIBCXX_3.4.32 does not exist on Ubuntu 22.04).\n"
        "target_compile_options(${PLUGIN_NAME} PRIVATE \"%s\")\n"
        "target_link_options(${PLUGIN_NAME} PRIVATE -static-libstdc++ -static-libgcc)"
        % include_flag,
        1,
    )
    path.write_text(text)
    print(f'patched glibc-compat {path}')
PY
else
  echo "WARNING: could not locate flutter_webrtc linux CMakeLists to patch" >&2
fi

# audioplayers_linux throws a const char* from AudioPlayer's constructor when
# GStreamer's playbin element is missing (blacklisted registry). That throw is
# outside the method-call try/catch, so the process abort()s as soon as a chat
# builds a voice player. Catch it and return a method error instead.
AUDIO_PLUGIN_CC="$(find "$HOME/.pub-cache/hosted" -path '*audioplayers_linux-*/linux/audioplayers_linux_plugin.cc' 2>/dev/null | sort | tail -1 || true)"
if [[ -n "$AUDIO_PLUGIN_CC" ]]; then
  python3 - "$AUDIO_PLUGIN_CC" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
old = '''static void audioplayers_linux_plugin_create_player(
    const std::string& playerId) {
  g_autoptr(FlStandardMethodCodec) eventCodec = fl_standard_method_codec_new();
  auto eventChannel = fl_event_channel_new(
      binaryMessenger, ("xyz.luan/audioplayers/events/" + playerId).c_str(),
      FL_METHOD_CODEC(eventCodec));

  auto player = std::make_unique<AudioPlayer>(playerId, methods, eventChannel);
  audioPlayers.insert(std::make_pair(playerId, std::move(player)));
}'''
new = '''static bool audioplayers_linux_plugin_create_player(
    const std::string& playerId,
    std::string* error_out) {
  try {
    g_autoptr(FlStandardMethodCodec) eventCodec =
        fl_standard_method_codec_new();
    auto eventChannel = fl_event_channel_new(
        binaryMessenger, ("xyz.luan/audioplayers/events/" + playerId).c_str(),
        FL_METHOD_CODEC(eventCodec));

    auto player =
        std::make_unique<AudioPlayer>(playerId, methods, eventChannel);
    audioPlayers.insert(std::make_pair(playerId, std::move(player)));
    return true;
  } catch (const gchar* error) {
    // Missing playbin throws a string literal. Leave it uncaught and the
    // process abort()s the whole messenger when a chat opens.
    if (error_out) *error_out = error ? error : "Audio player failed";
    return false;
  } catch (const std::exception& error) {
    if (error_out) *error_out = error.what();
    return false;
  } catch (...) {
    if (error_out) *error_out = "Audio player failed";
    return false;
  }
}'''
old_call = '''  if (strcmp(method, "create") == 0) {
    audioplayers_linux_plugin_create_player(playerId);
    response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(fl_value_new_int(1)));
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }'''
new_call = '''  if (strcmp(method, "create") == 0) {
    std::string create_error;
    if (!audioplayers_linux_plugin_create_player(playerId, &create_error)) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "LinuxAudioError", create_error.c_str(), nullptr));
      fl_method_call_respond(method_call, response, nullptr);
      return;
    }
    response =
        FL_METHOD_RESPONSE(fl_method_success_response_new(fl_value_new_int(1)));
    fl_method_call_respond(method_call, response, nullptr);
    return;
  }'''
changed = False
if old in text:
    text = text.replace(old, new, 1)
    changed = True
if old_call in text:
    text = text.replace(old_call, new_call, 1)
    changed = True
if '#include <exception>' not in text:
    text = text.replace('#include <map>\n', '#include <exception>\n#include <map>\n', 1)
    changed = True
if changed:
    path.write_text(text)
    print(f'patched {path}')
else:
    print(f'audioplayers_linux already patched ({path})')
PY
else
  echo "WARNING: could not locate audioplayers_linux to patch" >&2
fi

flutter build linux --release \
  --dart-define=PRIVET_BUILD="$STAMP" \
  --dart-define=PRIVET_VERSION="$VERSION" \
  --dart-define=PRIVET_BUILD_NUMBER="$BUILD_NUMBER" \
  --dart-define=PRIVET_API="$PRIVET_API_DEFINE"

BUNDLE="$ROOT/app/build/linux/x64/release/bundle"
test -x "$BUNDLE/privet"

# Brand app icon (not the default Flutter logo).
ICON_SRC=""
for candidate in \
  "$ROOT/packaging/assets/privet-app.png" \
  "$ROOT/server/public/icons/privet-app.png" \
  "$ROOT/app/web/icons/privet-app.png" \
  "$INSTALL_DIR/privet.png"
do
  if [[ -f "$candidate" ]]; then ICON_SRC="$candidate"; break; fi
done
if [[ -z "$ICON_SRC" ]]; then
  echo "Missing privet-app.png — generate one before packaging." >&2
  exit 1
fi

install_icon_theme() {
  local src="$1"
  python3 - "$src" <<'PY'
import os, sys
from PIL import Image
src = sys.argv[1]
img = Image.open(src).convert('RGBA')
home = os.path.expanduser('~')
for s in (16, 24, 32, 48, 64, 128, 256, 512):
    d = os.path.join(home, f'.local/share/icons/hicolor/{s}x{s}/apps')
    os.makedirs(d, exist_ok=True)
    img.resize((s, s), Image.Resampling.LANCZOS).save(os.path.join(d, 'privet.png'), 'PNG')
os.makedirs(os.path.join(home, '.local/share/icons'), exist_ok=True)
img.save(os.path.join(home, '.local/share/icons/privet.png'), 'PNG')
os.makedirs(os.path.join(home, '.local/share/pixmaps'), exist_ok=True)
img.save(os.path.join(home, '.local/share/pixmaps/privet.png'), 'PNG')
PY
}

# --- Relocatable tarball for /downloads ---
STAGE="$(mktemp -d)"
mkdir -p "$STAGE/privet"
cp -a "$BUNDLE/." "$STAGE/privet/"
cp "$ICON_SRC" "$STAGE/privet/privet.png"
cat >"$STAGE/privet/README.txt" <<EOF
Privet for Linux (native) v${VERSION}
=====================================
Run: ./privet

This is a native GTK desktop app (not a browser window).
Talks to https://messenger.banderdog.com by default.

Optional menu launcher:
  mkdir -p ~/.local/share/applications
  cp privet.png ~/.local/share/icons/privet.png 2>/dev/null || true
  cat > ~/.local/share/applications/privet.desktop <<DESK
[Desktop Entry]
Name=Privet
Comment=Privet messenger
Exec=\$(pwd)/privet
Icon=\$(pwd)/privet.png
Terminal=false
Type=Application
Categories=Network;InstantMessaging;
StartupWMClass=com.privet.privet
DESK
  chmod +x ~/.local/share/applications/privet.desktop
EOF

TAR_OUT="$OUT/privet-linux-x64.tar.gz"
DEB_OUT="$OUT/privet_${VERSION}_amd64.deb"
DEB_STABLE="$OUT/privet-linux-amd64.deb"

if [[ "$SKIP_DOWNLOADS" != "1" ]]; then
tar -C "$STAGE" -czf "$TAR_OUT" privet
rm -rf "$STAGE"
echo "Wrote $TAR_OUT ($(du -h "$TAR_OUT" | cut -f1))"

# --- Debian package ---
DEB_ROOT="$(mktemp -d)"
PKG_DIR="$DEB_ROOT/privet_${VERSION}_amd64"
mkdir -p \
  "$PKG_DIR/DEBIAN" \
  "$PKG_DIR/usr/lib/privet" \
  "$PKG_DIR/usr/bin" \
  "$PKG_DIR/usr/share/applications" \
  "$PKG_DIR/usr/share/icons/hicolor/512x512/apps" \
  "$PKG_DIR/usr/share/doc/privet"

cp -a "$BUNDLE/." "$PKG_DIR/usr/lib/privet/"
cp "$ICON_SRC" "$PKG_DIR/usr/share/icons/hicolor/512x512/apps/privet.png"
# Smaller icon sizes for menus
python3 - "$ICON_SRC" "$PKG_DIR/usr/share/icons/hicolor" <<'PY'
import os, sys
from PIL import Image
src, root = sys.argv[1], sys.argv[2]
img = Image.open(src).convert('RGBA')
for s in (16, 24, 32, 48, 64, 128, 256):
    d = os.path.join(root, f'{s}x{s}/apps')
    os.makedirs(d, exist_ok=True)
    img.resize((s, s), Image.Resampling.LANCZOS).save(os.path.join(d, 'privet.png'), 'PNG')
PY

cat >"$PKG_DIR/usr/bin/privet" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
APP_DIR="/usr/lib/privet"
# Conda/Anaconda injects Mesa-only EGL vendor dirs → llvmpipe (software GL).
# That makes Flutter paint at a few fps on an otherwise fine NVIDIA GPU.
unset __EGL_VENDOR_LIBRARY_DIRS
unset LIBGL_ALWAYS_SOFTWARE
unset GDK_GL
# Stay on native Wayland. Forcing GDK_BACKEND=x11 puts Flutter on XWayland,
# where each frame is read back on the GTK thread (gdk_cairo_draw_from_gl).
# Mutter then paints "(Not Responding)" because _NET_WM_PING goes unanswered.
if [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]]; then
  unset GDK_BACKEND
fi
if [[ -e /dev/nvidia0 || -e /proc/driver/nvidia/version ]]; then
  export __GLX_VENDOR_LIBRARY_NAME=nvidia
  export __EGL_VENDOR_LIBRARY_DIRS=/usr/share/glvnd/egl_vendor.d
  # GLX-only. On Wayland these pin buffer swaps to the GTK thread.
  if [[ "${XDG_SESSION_TYPE:-}" != "wayland" ]]; then
    export __GL_THREADED_OPTIMIZATIONS="${__GL_THREADED_OPTIMIZATIONS:-0}"
    export __GL_SYNC_TO_VBLANK="${__GL_SYNC_TO_VBLANK:-0}"
    unset __GL_MaxFramesAllowed
  fi
fi
# Detect OpenGL version. Flutter's opengl renderer requires GL ≥ 3.0.
# Ancient GPUs like Radeon HD 2xxx (GL 2.0) will crash — fall back to software.
_detect_gl() {
  if command -v glxinfo >/dev/null 2>&1; then
    local ver
    ver="$(glxinfo 2>/dev/null | grep 'OpenGL version' | grep -oP '\d+\.\d+' | head -1 || true)"
    if [[ -n "$ver" ]]; then
      local major="${ver%%.*}"
      if [[ "$major" -lt 3 ]]; then
        echo "Privet: OpenGL $ver too old for hardware rendering (need 3.0+)."
        echo "Privet: Falling back to software renderer. Video calls will show black."
        echo "Privet: Install Mesa drivers or use a newer GPU for hardware video."
        return 1
      fi
    fi
  fi
  return 0
}
if [[ -z "${FLUTTER_LINUX_RENDERER:-}" ]]; then
  if _detect_gl; then
    export FLUTTER_LINUX_RENDERER=opengl
  else
    export FLUTTER_LINUX_RENDERER=software
  fi
fi
cd "$APP_DIR"
exec "$APP_DIR/privet" "$@"
EOF
chmod 755 "$PKG_DIR/usr/bin/privet"
chmod 755 "$PKG_DIR/usr/lib/privet/privet"

cat >"$PKG_DIR/usr/share/applications/privet.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Name=Privet
Comment=Privet messenger
Exec=privet
Icon=privet
Terminal=false
Type=Application
Categories=Network;InstantMessaging;
StartupWMClass=com.privet.privet
EOF

cat >"$PKG_DIR/usr/share/doc/privet/copyright" <<'EOF'
Privet messenger
Copyright (c) Privet contributors
EOF

cat >"$PKG_DIR/DEBIAN/control" <<EOF
Package: privet
Version: ${VERSION}
Section: net
Priority: optional
Architecture: amd64
Maintainer: Privet <privet@local>
Depends: libgtk-3-0 | libgtk-3-0t64, libglib2.0-0 | libglib2.0-0t64, libstdc++6, libc6, libayatana-appindicator3-1 | libappindicator3-1
Description: Privet messenger (native Linux desktop)
 Native Flutter/GTK client for Privet. Connects to
 https://messenger.banderdog.com by default.
 Close hides to the system tray; use Quit Privet to exit.
EOF

# Ensure RPATH-friendly permissions on bundled libs
find "$PKG_DIR/usr/lib/privet" -type f -name '*.so*' -exec chmod 755 {} +
find "$PKG_DIR/usr/lib/privet" -type d -exec chmod 755 {} +

fakeroot dpkg-deb --build "$PKG_DIR" "$DEB_OUT"
# Same path, or hard-linked aliases of one another — skip the copy.
if [[ "$DEB_OUT" != "$DEB_STABLE" ]] && ! [[ "$DEB_OUT" -ef "$DEB_STABLE" ]]; then
  cp -f "$DEB_OUT" "$DEB_STABLE"
fi
rm -rf "$DEB_ROOT"
echo "Wrote $DEB_OUT ($(du -h "$DEB_OUT" | cut -f1))"
echo "Wrote $DEB_STABLE"
else
  rm -rf "$STAGE"
  echo "Skipped download packages (PRIVET_SKIP_DOWNLOADS=1, API=$PRIVET_API_DEFINE)"
fi

# --- Local install under ~/Apps/privet ---
mkdir -p "$INSTALL_DIR"
rsync -a --delete \
  --exclude 'README.txt' \
  --exclude 'privet.png' \
  --exclude 'privet-launch.sh' \
  --exclude 'whisper' \
  --exclude 'whisper/**' \
  "$BUNDLE/" "$INSTALL_DIR/"
cp "$ICON_SRC" "$INSTALL_DIR/privet.png"

# On-device Whisper tiny for voice STT (optional; skip with PRIVET_SKIP_WHISPER=1).
if [[ "${PRIVET_SKIP_WHISPER:-0}" != "1" ]]; then
  if ! "$ROOT/scripts/install-whisper-linux.sh"; then
    echo "Warning: Whisper install failed — voice STT will fall back to Gemini." >&2
  fi
fi
cat >"$INSTALL_DIR/README.txt" <<EOF
Privet for Linux (native) v${VERSION}
=====================================
Run: $INSTALL_DIR/privet
Build: $STAMP
EOF
chmod +x "$INSTALL_DIR/privet"

install_icon_theme "$INSTALL_DIR/privet.png"

# Small wrapper so NVIDIA+Wayland hosts get a reliable X11 window.
cat >"$INSTALL_DIR/privet-launch.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "\${HOME:-$INSTALL_DIR}"
# Always drop Conda/Mesa-swrast EGL overrides — they force llvmpipe.
unset __EGL_VENDOR_LIBRARY_DIRS
unset LIBGL_ALWAYS_SOFTWARE
unset GDK_GL
# Stay on native Wayland. Forcing GDK_BACKEND=x11 puts Flutter on XWayland,
# where each frame is read back on the GTK thread (gdk_cairo_draw_from_gl).
# Mutter then paints "(Not Responding)" because _NET_WM_PING goes unanswered.
if [[ "\${XDG_SESSION_TYPE:-}" == "wayland" ]]; then
  unset GDK_BACKEND
fi
if [[ -e /dev/nvidia0 || -e /proc/driver/nvidia/version ]]; then
  export __GLX_VENDOR_LIBRARY_NAME=nvidia
  export __EGL_VENDOR_LIBRARY_DIRS=/usr/share/glvnd/egl_vendor.d
  # GLX-only. On Wayland these pin buffer swaps to the GTK thread.
  if [[ "\${XDG_SESSION_TYPE:-}" != "wayland" ]]; then
    export __GL_THREADED_OPTIMIZATIONS="\${__GL_THREADED_OPTIMIZATIONS:-0}"
    export __GL_SYNC_TO_VBLANK="\${__GL_SYNC_TO_VBLANK:-0}"
    unset __GL_MaxFramesAllowed
  fi
fi
# Detect OpenGL version. Flutter's opengl renderer requires GL >= 3.0.
# Ancient GPUs like Radeon HD 2xxx (GL 2.0) will crash — fall back to software.
_detect_gl() {
  if command -v glxinfo >/dev/null 2>&1; then
    local ver
    ver="\$(glxinfo 2>/dev/null | grep 'OpenGL version' | grep -oP '\d+\.\d+' | head -1 || true)"
    if [[ -n "\$ver" ]]; then
      local major="\${ver%%.*}"
      if [[ "\$major" -lt 3 ]]; then
        echo "Privet: OpenGL \$ver too old for hardware rendering (need 3.0+)."
        echo "Privet: Falling back to software renderer. Video calls will show black."
        echo "Privet: Install Mesa drivers or use a newer GPU for hardware video."
        return 1
      fi
    fi
  fi
  return 0
}
if [[ -z "\${FLUTTER_LINUX_RENDERER:-}" ]]; then
  if _detect_gl; then
    export FLUTTER_LINUX_RENDERER=opengl
  else
    export FLUTTER_LINUX_RENDERER=software
  fi
fi
# A poisoned GStreamer registry blacklists playbin. audioplayers then throws
# from its player constructor and aborts the process when a chat opens.
# Rebuild the user cache before start if the element is missing.
if command -v gst-inspect-1.0 >/dev/null 2>&1; then
  if ! gst-inspect-1.0 playbin >/dev/null 2>&1; then
    echo "Privet: GStreamer playbin missing; rebuilding plugin registry."
    rm -f "\$HOME/.cache/gstreamer-1.0/registry.x86_64.bin"
    gst-inspect-1.0 playbin >/dev/null 2>&1 || true
  fi
fi
exec "$INSTALL_DIR/privet" "\$@"
EOF
chmod +x "$INSTALL_DIR/privet-launch.sh"

# Shadow /usr/bin/privet (stale .deb) so `privet` on PATH runs this install.
# ~/.local/bin is ahead of /usr/bin on typical Ubuntu PATHs.
mkdir -p "$HOME/.local/bin"
cat >"$HOME/.local/bin/privet" <<EOF
#!/usr/bin/env bash
exec "$INSTALL_DIR/privet-launch.sh" "\$@"
EOF
chmod +x "$HOME/.local/bin/privet"

# Absolute Icon= path so GNOME never falls back to a generic gear.
mkdir -p "$HOME/.local/share/applications"
cat >"$HOME/.local/share/applications/privet.desktop" <<EOF
[Desktop Entry]
Version=1.0
Name=Privet
Comment=Privet messenger
Exec=$INSTALL_DIR/privet-launch.sh
Icon=$INSTALL_DIR/privet.png
Terminal=false
Type=Application
Categories=Network;InstantMessaging;
StartupWMClass=com.privet.privet
EOF
chmod +x "$HOME/.local/share/applications/privet.desktop"
update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" 2>/dev/null || true

echo "Installed native app → $INSTALL_DIR/privet (v${VERSION}, build ${STAMP}, API=$PRIVET_API_DEFINE)"
echo "Menu entry → ~/.local/share/applications/privet.desktop"
if [[ "$SKIP_DOWNLOADS" != "1" ]]; then
  # Dart defines land in libapp.so (not the thin privet launcher ELF).
  APP_SO="$BUNDLE/lib/libapp.so"
  if [[ ! -f "$APP_SO" ]]; then
    echo "ERROR: missing $APP_SO" >&2
    exit 1
  fi
  # Avoid `rg -q` / `grep -q` under `pipefail`: early exit SIGPIPEs strings
  # and the pipeline can fail even when the needle is present.
  if strings "$APP_SO" | grep -F '127.0.0.1:7777' >/dev/null; then
    echo "ERROR: libapp.so contains 127.0.0.1:7777 — refusing to publish." >&2
    exit 1
  fi
  if ! strings "$APP_SO" | grep -F 'messenger.banderdog.com' >/dev/null; then
    echo "ERROR: libapp.so missing production host — refusing to publish." >&2
    exit 1
  fi
  ls -lah "$TAR_OUT" "$DEB_OUT" "$DEB_STABLE" "$INSTALL_DIR/privet" "$INSTALL_DIR/privet.png"
  chmod +x "$ROOT/scripts/write-version-json.sh"
  "$ROOT/scripts/write-version-json.sh"
else
  ls -lah "$INSTALL_DIR/privet" "$INSTALL_DIR/privet.png"
fi
