import 'dart:async';
import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop_single_instance_io.dart' show shutdown;
import 'desktop_window_present_io.dart';
import 'web_notifications_io.dart'
    show ensureDesktopFocusHooks, setDesktopWindowVisible;

bool get isSupported =>
    !kIsWeb && (Platform.isLinux || Platform.isWindows);

const _kWinFullscreen = 'privet_win_fullscreen';
const _kWinMaximized = 'privet_win_maximized';
const _kWinX = 'privet_win_x';
const _kWinY = 'privet_win_y';
const _kWinW = 'privet_win_w';
const _kWinH = 'privet_win_h';

Future<void> initDesktopTray() async {
  if (!isSupported) return;
  await windowManager.ensureInitialized();
  // IMPORTANT: waitUntilReadyToShow() always unmaximizes / leaves fullscreen
  // first. Restore placement must run AFTER it, or maximize never sticks.
  await windowManager.waitUntilReadyToShow();
  await windowManager.setPreventClose(true);
  await _DesktopTrayHost.instance.restoreWindowPlacement();
  ensureDesktopFocusHooks();
  _DesktopTrayHost.instance.attach();
  await _DesktopTrayHost.instance.ensureTray();
  // GTK may map the window at default size on first-frame; re-apply once
  // more after the view is up so maximize/fullscreen survive cold start.
  unawaited(_DesktopTrayHost.instance.restoreWindowPlacement(delayed: true));
}

Future<void> showDesktopWindow({String? activationToken}) =>
    _DesktopTrayHost.instance.showWindow(activationToken: activationToken);

Future<void> hideDesktopToTray() => _DesktopTrayHost.instance.hideToTray();

Future<void> quitDesktopApp() => _DesktopTrayHost.instance.quit();

Future<void> setDesktopTrayUnreadCount(int count) =>
    _DesktopTrayHost.instance.setUnreadCount(count);

class _DesktopTrayHost with WindowListener, TrayListener {
  _DesktopTrayHost._();
  static final instance = _DesktopTrayHost._();

  bool _attached = false;
  bool _trayReady = false;
  bool _menuReady = false;
  bool _quitting = false;
  String? _iconPath;
  String? _unreadIconPath;
  int _unreadCount = 0;
  bool _showingUnreadIcon = false;
  Menu? _trayMenu;
  /// Serializes icon swaps — overlapping setIcon/destroy races leave the
  /// Windows tray stuck on the default glyph.
  Future<void> _chromeChain = Future.value();
  Timer? _persistDebounce;
  bool _restoringWindow = false;
  /// While true, ignore resize/unmaximize noise (hide-to-tray, restore).
  bool _suppressPersist = false;
  /// Last intentional placement we want to keep across hide/quit.
  bool _savedFullscreen = false;
  bool _savedMaximized = false;

  void attach() {
    if (_attached) return;
    _attached = true;
    windowManager.addListener(this);
    trayManager.addListener(this);
  }

  /// Apply last-session bounds / maximized / fullscreen.
  Future<void> restoreWindowPlacement({bool delayed = false}) async {
    if (!isSupported) return;
    if (delayed) {
      await Future<void>.delayed(const Duration(milliseconds: 180));
      if (_quitting) return;
    }
    _restoringWindow = true;
    _suppressPersist = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final w = prefs.getDouble(_kWinW);
      final h = prefs.getDouble(_kWinH);
      final x = prefs.getDouble(_kWinX);
      final y = prefs.getDouble(_kWinY);
      final fullscreen = prefs.getBool(_kWinFullscreen) ?? false;
      final maximized = prefs.getBool(_kWinMaximized) ?? false;
      _savedFullscreen = fullscreen;
      _savedMaximized = maximized;

      // Restore normal bounds first (also the unmaximize size).
      if (w != null && h != null && w >= 640 && h >= 480) {
        try {
          if (await windowManager.isFullScreen()) {
            await windowManager.setFullScreen(false);
          }
          if (await windowManager.isMaximized()) {
            await windowManager.unmaximize();
          }
          await windowManager.setBounds(
            Rect.fromLTWH(x ?? 80, y ?? 60, w, h),
          );
        } catch (e, st) {
          debugPrint('DesktopTray: setBounds failed: $e\n$st');
        }
      }
      if (fullscreen) {
        try {
          await windowManager.setFullScreen(true);
        } catch (e, st) {
          debugPrint('DesktopTray: setFullScreen failed: $e\n$st');
        }
      } else if (maximized) {
        try {
          await windowManager.maximize();
        } catch (e, st) {
          debugPrint('DesktopTray: maximize failed: $e\n$st');
        }
      }
    } catch (e, st) {
      debugPrint('DesktopTray: restoreWindowPlacement failed: $e\n$st');
    } finally {
      _restoringWindow = false;
      // Keep suppress briefly so GTK state-change echoes don't wipe prefs.
      Future<void>.delayed(const Duration(milliseconds: 500), () {
        if (!_quitting) _suppressPersist = false;
      });
    }
  }

  void _schedulePersistWindow() {
    if (_restoringWindow || _suppressPersist || _quitting) return;
    _persistDebounce?.cancel();
    _persistDebounce = Timer(const Duration(milliseconds: 350), () {
      unawaited(persistWindowPlacement());
    });
  }

  Future<void> persistWindowPlacement() async {
    if (!isSupported || _suppressPersist) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final fullscreen = await windowManager.isFullScreen();
      final maximized = await windowManager.isMaximized();
      _savedFullscreen = fullscreen;
      _savedMaximized = maximized && !fullscreen;
      await prefs.setBool(_kWinFullscreen, _savedFullscreen);
      await prefs.setBool(_kWinMaximized, _savedMaximized);
      // Keep last windowed size — don't overwrite with screen-size bounds.
      if (!fullscreen && !maximized) {
        final b = await windowManager.getBounds();
        if (b.width >= 640 && b.height >= 480) {
          await prefs.setDouble(_kWinX, b.left);
          await prefs.setDouble(_kWinY, b.top);
          await prefs.setDouble(_kWinW, b.width);
          await prefs.setDouble(_kWinH, b.height);
        }
      }
    } catch (e, st) {
      debugPrint('DesktopTray: persistWindowPlacement failed: $e\n$st');
    }
  }

  /// Snapshot placement while the window is still visible/maximized, then
  /// freeze prefs so hide-driven unmaximize cannot overwrite them.
  Future<void> _persistThenFreeze() async {
    _persistDebounce?.cancel();
    await persistWindowPlacement();
    _suppressPersist = true;
  }

  /// Built once — rebuilding the GTK/AppIndicator menu on every unread tick
  /// assigns new item ids and breaks Quit clicks on an open menu.
  Menu _contextMenu() {
    return _trayMenu ??= Menu(
      items: [
        MenuItem(
          key: 'show',
          label: 'Open Privet',
          onClick: (_) => showWindow(),
        ),
        MenuItem.separator(),
        MenuItem(
          key: 'quit',
          label: 'Quit Privet',
          onClick: (_) => quit(),
        ),
      ],
    );
  }

  Future<void> _ensureContextMenu() async {
    if (_menuReady) return;
    try {
      await trayManager.setContextMenu(_contextMenu());
      _menuReady = true;
    } catch (e, st) {
      debugPrint('DesktopTray: setContextMenu failed: $e\n$st');
    }
  }

  Future<void> ensureTray() async {
    if (_trayReady) return;
    try {
      _iconPath = await _resolveIconPath(unread: false);
      _unreadIconPath = await _resolveIconPath(unread: true);
      await _replaceTrayIcon(_setIconArgument(unread: false));
      _showingUnreadIcon = false;
      await _applyUnreadChrome(force: true);
      _trayReady = true;
    } catch (e, st) {
      debugPrint('DesktopTray: tray init failed: $e\n$st');
    }
  }

  Future<void> setUnreadCount(int count) async {
    if (!isSupported) return;
    final next = count < 0 ? 0 : count;
    if (_trayReady && next == _unreadCount) return;
    _unreadCount = next;
    final done = Completer<void>();
    final prev = _chromeChain;
    _chromeChain = done.future;
    try {
      await prev;
      await ensureTray();
      if (!_trayReady) return;
      await _applyUnreadChrome();
    } finally {
      done.complete();
    }
  }

  /// Windows [tray_manager] always prefixes `data/flutter_assets/`. Pass the
  /// bundled relative asset so LoadImage hits the ICO next to the exe.
  String _setIconArgument({required bool unread}) {
    if (Platform.isWindows) {
      return unread
          ? 'assets/icons/tray-unread.ico'
          : 'assets/icons/tray.ico';
    }
    if (unread) return _unreadIconPath ?? _iconPath!;
    return _iconPath!;
  }

  Future<void> _replaceTrayIcon(String iconArg) async {
    // NIM_MODIFY often leaves the previous glyph in the Windows tray.
    // Delete + re-add is the reliable refresh. Skip destroy on first
    // create — the native nid is still uninitialized.
    if (Platform.isWindows && _trayReady) {
      try {
        await trayManager.destroy();
      } catch (e, st) {
        debugPrint('DesktopTray: destroy before setIcon failed: $e\n$st');
      }
      _menuReady = false;
    }
    await trayManager.setIcon(iconArg);
    await _ensureContextMenu();
  }

  Future<void> _applyUnreadChrome({bool force = false}) async {
    final hasUnread = _unreadCount > 0;

    if (force || hasUnread != _showingUnreadIcon) {
      try {
        await _replaceTrayIcon(_setIconArgument(unread: hasUnread));
        _showingUnreadIcon = hasUnread;
      } catch (e, st) {
        debugPrint('DesktopTray: setIcon failed: $e\n$st');
      }
    }

    final tip = hasUnread ? 'Privet — unread messages' : 'Privet';
    if (Platform.isWindows) {
      try {
        await trayManager.setToolTip(tip);
      } catch (_) {}
    }
    if (Platform.isLinux) {
      try {
        await trayManager.setTitle('');
      } catch (_) {}
    }
  }

  Future<String> _resolveIconPath({required bool unread}) async {
    final cached = unread ? _unreadIconPath : _iconPath;
    if (cached != null) return cached;

    final fileName = unread
        ? (Platform.isWindows ? 'tray-unread.ico' : 'tray-unread.png')
        : (Platform.isWindows ? 'tray.ico' : 'tray.png');
    final assetName = unread
        ? (Platform.isWindows
            ? 'assets/icons/tray-unread.ico'
            : 'assets/icons/tray-unread.png')
        : (Platform.isWindows
            ? 'assets/icons/tray.ico'
            : 'assets/icons/tray.png');

    // Prefer the dedicated tray asset (zoomed mark). Do not fall back to the
    // full app icon first — its padding makes the tray glyph look tiny.
    try {
      final exe = Platform.resolvedExecutable;
      final beside = [
        if (Platform.isLinux) ...[
          p.join(p.dirname(exe), 'data', 'flutter_assets', 'assets', 'icons',
              fileName),
          p.join(p.dirname(exe), fileName),
        ],
        if (Platform.isWindows) ...[
          p.join(p.dirname(exe), 'data', 'flutter_assets', 'assets', 'icons',
              fileName),
          if (!unread) p.join(p.dirname(exe), 'app_icon.ico'),
        ],
      ];
      for (final path in beside) {
        if (await File(path).exists()) return path;
      }
    } catch (_) {}

    // Fall back: extract bundled asset to a stable cache file.
    final data = await rootBundle.load(assetName);
    final bytes = data.buffer.asUint8List();
    final dir = await getApplicationSupportDirectory();
    final file = File(p.join(dir.path, fileName));
    if (!await file.exists() || (await file.length()) != bytes.length) {
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes, flush: true);
    }
    return file.path;
  }

  Future<void> showWindow({String? activationToken}) async {
    if (_quitting) return;
    await ensureTray();
    await raiseDesktopWindow(activationToken: activationToken);
    // Hide-to-tray can clear maximized on Linux; put it back from prefs.
    if (_savedMaximized || _savedFullscreen) {
      try {
        if (_savedFullscreen) {
          await windowManager.setFullScreen(true);
        } else if (_savedMaximized && !await windowManager.isMaximized()) {
          await windowManager.maximize();
        }
      } catch (e, st) {
        debugPrint('DesktopTray: re-apply placement on show failed: $e\n$st');
      }
    }
    setDesktopWindowVisible(true);
    _suppressPersist = false;
  }

  Future<void> hideToTray() async {
    if (_quitting) return;
    // Capture maximized/fullscreen BEFORE hide — GTK often emits unmaximize
    // when the window is hidden, which would otherwise wipe prefs.
    await _persistThenFreeze();
    await ensureTray();
    // Drop from the taskbar while in tray (Windows); Linux ignores harmlessly.
    if (Platform.isWindows) {
      try {
        await windowManager.setSkipTaskbar(true);
      } catch (e, st) {
        debugPrint('DesktopTray: setSkipTaskbar(true) failed: $e\n$st');
      }
    }
    setDesktopWindowVisible(false);
    await windowManager.hide();
    // Re-stamp the glyph after hide: Windows can drop a NIM_MODIFY that
    // happened while the HWND was still in the taskbar.
    if (Platform.isWindows) {
      final done = Completer<void>();
      final prev = _chromeChain;
      _chromeChain = done.future;
      try {
        await prev;
        await _applyUnreadChrome(force: true);
      } finally {
        done.complete();
      }
    }
  }

  Future<void> quit() async {
    if (_quitting) return;
    _quitting = true;
    // Persist while still visible, then freeze against destroy teardown.
    await _persistThenFreeze();
    windowManager.removeListener(this);
    trayManager.removeListener(this);
    await shutdown();
    try {
      await windowManager.setPreventClose(false);
    } catch (_) {}
    try {
      if (_trayReady) {
        await trayManager.destroy();
        _trayReady = false;
      }
    } catch (_) {}
    try {
      await windowManager.destroy();
    } catch (_) {}
    exit(0);
  }

  @override
  void onWindowClose() {
    if (_quitting) return;
    unawaited(hideToTray());
  }

  @override
  void onWindowResize() => _schedulePersistWindow();

  @override
  void onWindowMove() => _schedulePersistWindow();

  @override
  void onWindowMaximize() {
    // Persist immediately — power-off / kill soon after maximize must stick.
    if (_restoringWindow || _suppressPersist || _quitting) return;
    _persistDebounce?.cancel();
    unawaited(persistWindowPlacement());
  }

  @override
  void onWindowUnmaximize() => _schedulePersistWindow();

  @override
  void onWindowEnterFullScreen() {
    if (_restoringWindow || _suppressPersist || _quitting) return;
    _persistDebounce?.cancel();
    unawaited(persistWindowPlacement());
  }

  @override
  void onWindowLeaveFullScreen() => _schedulePersistWindow();

  @override
  void onTrayIconMouseDown() {
    if (_quitting) return;
    if (Platform.isLinux) {
      // AppIndicator owns left-click → native GTK menu (Quit lives there).
      return;
    }
    // Windows / macOS: left-click raises the window; right-click opens menu.
    unawaited(showWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    if (_quitting) return;
    if (Platform.isWindows) {
      unawaited(trayManager.popUpContextMenu());
    }
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        unawaited(showWindow());
      case 'quit':
        unawaited(quit());
    }
  }
}
