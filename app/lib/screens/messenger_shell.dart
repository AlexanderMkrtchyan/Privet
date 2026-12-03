import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show BoxHeightStyle, BoxWidthStyle;

import 'package:flutter/foundation.dart'
    show kIsWeb, TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../api/client.dart';
import '../models.dart';
import '../state.dart';
import '../theme.dart';
import '../util/agent_debug_log.dart';
import '../util/app_clipboard.dart';
import '../util/app_image_clipboard.dart';
import '../util/app_update.dart';
import '../util/build_info.dart';
import '../util/clipboard_files.dart';
import '../util/ai_turn.dart';
import '../util/call_history.dart';
import '../util/camera_capture.dart';
import '../util/composer_autocomplete.dart';
import '../util/emoticon_expand.dart';
import '../util/english_trainer.dart';
import '../util/greeting_style.dart';
import '../util/composer_autocorrect.dart';
import '../util/composer_media_attach.dart';
import '../util/desktop_tray.dart';
import '../util/html_clipboard_markup.dart';
import '../util/media_kind.dart';
import '../util/media_permissions.dart';
import '../util/remote_input.dart';
import '../util/storage_access.dart';
import '../util/task_event_payload.dart';
import '../util/media_ui_wake.dart';
import '../util/mobile_push_notifications.dart';
import '../util/people_search.dart';
import '../util/privet_sheet.dart';
import '../util/low_resource.dart';
import '../util/recording_bytes.dart';
import '../util/rich_text_markup.dart';
import '../util/shared_intent.dart';
import '../util/sounds.dart';
import '../util/throttle.dart';
import '../util/web_bootstrap.dart';
import '../widgets/accent_chrome.dart';
import '../widgets/avatar.dart';
import '../widgets/chat_media_folder.dart';
import '../widgets/chat_task_pane.dart';
import '../widgets/chat_wallpaper_layer.dart';
import '../widgets/chat_wallpaper_picker.dart';
import '../widgets/compact_emoji_picker.dart';
import '../widgets/composer_autocomplete_popup.dart';
import '../widgets/composer_spell_layer.dart';
import '../widgets/composer_autocorrect_controller.dart';
import '../widgets/composer_kolobok_overlay.dart';
import '../widgets/composer_selection_overlay.dart';
import '../widgets/composer_voice_bar.dart';
import '../widgets/custom_shortcodes_editor.dart';
import '../widgets/english_trainer_ui.dart';
import '../widgets/pronunciation_coach_dialog.dart';
import '../widgets/kolobok_plain_text.dart';
import '../widgets/message_bubble.dart';
import '../widgets/message_entrance.dart';
import '../widgets/selectable_markup_text.dart';
import '../widgets/message_font_picker.dart';
import '../widgets/message_tone_picker.dart';
import '../widgets/screen_share_picker.dart';
import '../widgets/settings_shell.dart';
import '../widgets/weather_chip.dart';
import '../widgets/weather_panel.dart';
import '../widgets/terminal_block_caret.dart';
import '../widgets/user_name.dart';
import '../widgets/typing_indicator.dart';
import '../widgets/update_available_banner.dart';
import '../widgets/web_attach_button.dart';
import 'call_screen.dart';

class MessengerShell extends StatefulWidget {
  const MessengerShell({super.key, required this.state});

  final PrivetState state;

  @override
  State<MessengerShell> createState() => _MessengerShellState();
}

class _MessengerShellState extends State<MessengerShell> {
  /// First frame after login is a huge tree. Show a static placeholder (not a
  /// spinner) for one frame so we never freeze an indeterminate indicator
  /// mid-arc while the inbox builds — that looked like a slideshow.
  bool _shellReady = false;

  /// Guards the "Send to…" sheet so sessionTick replays can't stack it.
  bool _sharePickerOpen = false;

  @override
  void initState() {
    super.initState();
    widget.state.sessionTick.addListener(_onSessionHints);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _shellReady = true);
      _maybeShowWelcome();
      _maybeShowLowResourceHint();
      _maybeShowNotificationsPrompt();
      // A share that cold-started the app may have set pendingShare before
      // this listener existed — sessionTick does not replay past bumps.
      if (widget.state.pendingShare != null) {
        unawaited(_maybeShowSharePicker());
      }
    });
  }

  @override
  void dispose() {
    widget.state.sessionTick.removeListener(_onSessionHints);
    super.dispose();
  }

  void _onSessionHints() {
    if (widget.state.lowResourceAutoHint) {
      _maybeShowLowResourceHint();
    }
    if (widget.state.notificationsDenied) {
      _maybeShowNotificationsPrompt();
    }
    if (widget.state.pendingShare != null) {
      unawaited(_maybeShowSharePicker());
    }
  }

  /// Opens the "Send to…" sheet for an OS share. Picking a chat routes the
  /// shared content into its composer; dismissing clears the pending share.
  Future<void> _maybeShowSharePicker() async {
    if (!mounted || _sharePickerOpen) return;
    final state = widget.state;
    final share = state.pendingShare;
    if (share == null) return;
    _sharePickerOpen = true;
    try {
      final target = await showSharePicker(context, state: state, share: share);
      if (!mounted) return;
      if (target != null) {
        await state.routeSharedDraftTo(target);
      } else {
        state.discardPendingShare();
      }
    } finally {
      _sharePickerOpen = false;
    }
  }

  void _maybeShowLowResourceHint() {
    if (!mounted || !widget.state.lowResourceAutoHint) return;
    widget.state.clearLowResourceAutoHint();
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.showSnackBar(
      SnackBar(
        content: const Text(
          'Smooth mode on — this device was dropping frames. '
          'You can change it in Profile → Low RAM & CPU mode.',
        ),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 6),
      ),
    );
  }

  /// Android 13+ shows the notification-permission dialog exactly once; if it
  /// was dismissed, calls can never ring until the user re-enables the switch
  /// in Settings. Surface that once so incoming calls actually arrive.
  Future<void> _maybeShowNotificationsPrompt() async {
    if (!mounted) return;
    final state = widget.state;
    if (!state.notificationsDenied) return;
    state.clearNotificationsDenied();
    final openSettings = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: PrivetTheme.panel,
          title: Text(
            'Notifications are off',
            style: GoogleFonts.syne(fontWeight: FontWeight.w700),
          ),
          content: Text(
            'Privet can’t ring for incoming calls until notifications are '
            'enabled. You dismissed the system prompt — open Settings to '
            'turn them back on.',
            style: TextStyle(color: PrivetTheme.mist),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Not now'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Open settings'),
            ),
          ],
        );
      },
    );
    if (openSettings == true) {
      unawaited(openMobileNotificationSettings());
    }
  }

  Future<void> _maybeShowWelcome() async {
    final creds = widget.state.welcomeCredentials;
    if (creds == null || !mounted) return;
    final link = widget.state.inviteLink();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) {
        return AlertDialog(
          backgroundColor: PrivetTheme.panel,
          title: Text(
            'Welcome to Privet',
            style: GoogleFonts.syne(fontWeight: FontWeight.w700),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Save these credentials to sign in again:',
                style: TextStyle(color: PrivetTheme.mist),
              ),
              const SizedBox(height: 14),
              SelectableText(
                'Handle: @${creds['handle']}',
                style: GoogleFonts.ibmPlexSans(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              SelectableText(
                'Password: ${creds['password']}',
                style: GoogleFonts.ibmPlexSans(fontWeight: FontWeight.w600),
              ),
              if (link != null) ...[
                const SizedBox(height: 18),
                Text(
                  'Invite a friend — they join in one tap and land in a chat with you:',
                  style: TextStyle(color: PrivetTheme.mist),
                ),
                const SizedBox(height: 8),
                SelectableText(
                  link,
                  style: GoogleFonts.ibmPlexSans(
                    fontSize: 13,
                    color: PrivetTheme.signal,
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                AppClipboard.setText(
                  '@${creds['handle']} / ${creds['password']}',
                );
              },
              child: const Text('Copy login'),
            ),
            if (link != null)
              TextButton(
                onPressed: () {
                  AppClipboard.setText(link);
                },
                child: const Text('Copy invite'),
              ),
            ElevatedButton(
              onPressed: () {
                widget.state.clearWelcomeCredentials();
                Navigator.pop(context);
              },
              child: const Text('Continue'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    if (!_shellReady) {
      return Scaffold(
        backgroundColor: PrivetTheme.ink,
        body: const SizedBox.expand(),
      );
    }
    final wide = PrivetTheme.isWide(context);

    // Cache the messenger tree as a layer so modal/dialog transitions do not
    // re-paint the entire inbox every animation frame (Linux slideshow jank).
    return RepaintBoundary(
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: (_) => state.noteUserPresence(),
        onPointerSignal: (_) => state.noteUserPresence(),
        child: Stack(
          children: [
            // Structure (inbox vs chat) only when the open conversation changes.
            ListenableBuilder(
              listenable: Listenable.merge([state.shellTick, state.callTick]),
              builder: (context, _) {
                final hasChat = state.activeConversationId != null;
                final inCall =
                    state.callSession != null || state.ringing != null;
                if (wide) {
                  return Scaffold(
                    body: Row(
                      children: [
                        SizedBox(
                          width: 360,
                          child: ListenableBuilder(
                            // Typing lives inside InboxPane's own listener so
                            // peer keystrokes don't rebuild the whole list.
                            listenable: state.inboxTick,
                            builder: (context, _) => InboxPane(state: state),
                          ),
                        ),
                        const AccentSplitLine(axis: Axis.vertical),
                        Expanded(
                          child: hasChat
                              ? ListenableBuilder(
                                  // Do not merge typingTick here — rebuilding the
                                  // full message ListView on every keystroke was
                                  // causing intermittent scroll jank on mobile.
                                  listenable: state.chatTick,
                                  builder: (context, _) => ConversationPane(
                                    key: ValueKey(state.activeConversationId),
                                    state: state,
                                  ),
                                )
                              : _EmptyChat(state: state),
                        ),
                      ],
                    ),
                  );
                }
                // Mobile: intercept the system back gesture / edge-swipe so it
                // closes the open chat (or does nothing mid-call) instead of
                // killing the app from the root route.
                return PopScope(
                  canPop: !hasChat && !inCall,
                  onPopInvokedWithResult: (didPop, result) {
                    if (didPop) return;
                    if (inCall) return; // never exit during a call
                    // Android: emoji panel mirrors the soft keyboard — system back
                    // dismisses it first. ConversationPane's PopScope closes the
                    // panel; skipping here avoids jumping to contacts in the same
                    // gesture (both nested PopScopes receive the callback).
                    if (!kIsWeb &&
                        defaultTargetPlatform == TargetPlatform.android &&
                        state.emojiPanelOpen) {
                      return;
                    }
                    if (hasChat) {
                      state.clearActiveConversation();
                    }
                  },
                  child: Scaffold(
                    body: hasChat
                        ? ListenableBuilder(
                            listenable: state.chatTick,
                            builder: (context, _) => ConversationPane(
                              key: ValueKey(state.activeConversationId),
                              state: state,
                              showBack: true,
                            ),
                          )
                        : ListenableBuilder(
                            listenable: state.inboxTick,
                            builder: (context, _) => InboxPane(state: state),
                          ),
                  ),
                );
              },
            ),
            ListenableBuilder(
              listenable: state.callTick,
              builder: (context, _) {
                final inCall =
                    state.callSession != null || state.ringing != null;
                if (!inCall) return const SizedBox.shrink();
                return Positioned.fill(child: CallOverlay(state: state));
              },
            ),
            // Windows-only floating update card (no-op on Linux/web).
            UpdateAvailableBanner.maybe(state: state),
          ],
        ),
      ),
    );
  }
}

/// "Send to…" sheet for content shared from another Android app. Returns the
/// chosen conversation id, or null when the user cancels.
Future<String?> showSharePicker(
  BuildContext context, {
  required PrivetState state,
  required SharedDraft share,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black54,
    builder: (context) => _SharePickerSheet(state: state, share: share),
  );
}

class _SharePickerSheet extends StatefulWidget {
  const _SharePickerSheet({required this.state, required this.share});

  final PrivetState state;
  final SharedDraft share;

  @override
  State<_SharePickerSheet> createState() => _SharePickerSheetState();
}

class _SharePickerSheetState extends State<_SharePickerSheet> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<Conversation> get _matches {
    final q = _query.trim().toLowerCase();
    final all = widget.state.conversations;
    if (q.isEmpty) return all;
    return all
        .where(
          (c) =>
              c.title.toLowerCase().contains(q) ||
              (c.peer?.handle.toLowerCase().contains(q) ?? false),
        )
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final matches = _matches;
    final height = MediaQuery.sizeOf(context).height;
    return SafeArea(
      child: Container(
        height: (height * 0.72).clamp(320.0, 720.0),
        decoration: BoxDecoration(
          color: PrivetTheme.panel,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 10),
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: PrivetTheme.line,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
              child: Text(
                'Send to',
                style: GoogleFonts.syne(
                  fontWeight: FontWeight.w800,
                  fontSize: 20,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: _SharePreview(share: widget.share),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
              child: TextField(
                controller: _search,
                onChanged: (v) => setState(() => _query = v),
                textInputAction: TextInputAction.search,
                decoration: InputDecoration(
                  hintText: 'Search chats',
                  isDense: true,
                  prefixIcon: const Icon(Icons.search, size: 20),
                  filled: true,
                  fillColor: PrivetTheme.panelElevated,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 4),
            Expanded(
              child: matches.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          state.conversations.isEmpty
                              ? 'No chats yet — start one from the inbox, '
                                    'then share again.'
                              : 'No chats match “$_query”.',
                          textAlign: TextAlign.center,
                          style: TextStyle(color: PrivetTheme.mist),
                        ),
                      ),
                    )
                  : ListView.builder(
                      itemCount: matches.length,
                      itemBuilder: (context, i) {
                        final c = matches[i];
                        final peerOnline =
                            c.peer != null && state.online.contains(c.peer!.id);
                        return Material(
                          color: Colors.transparent,
                          child: ListTile(
                            leading: PrivetAvatar(
                              name: c.title,
                              hue: c.peer?.avatarHue ?? (c.isGroup ? 90 : 160),
                              avatarUrl: c.peer?.avatarUrl == null
                                  ? null
                                  : state.api.absoluteMediaUrl(
                                      c.peer!.avatarUrl,
                                    ),
                              online: peerOnline,
                            ),
                            title: Text(
                              c.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: GoogleFonts.syne(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            onTap: () => Navigator.of(context).pop(c.id),
                          ),
                        );
                      },
                    ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

/// Compact preview of the shared payload shown at the top of the sheet.
class _SharePreview extends StatelessWidget {
  const _SharePreview({required this.share});

  final SharedDraft share;

  @override
  Widget build(BuildContext context) {
    final files = share.files;
    final text = share.text;
    final showText = text != null && text.trim().isNotEmpty;
    final IconData icon;
    if (files.isNotEmpty) {
      final mime = files.first.mimeType;
      icon = mime.startsWith('video/')
          ? Icons.videocam
          : mime.startsWith('audio/')
          ? Icons.audiotrack
          : mime.startsWith('image/')
          ? Icons.image
          : Icons.insert_drive_file;
    } else {
      icon = Icons.notes;
    }
    final String label;
    if (files.length == 1) {
      label = files.first.filename;
    } else if (files.isNotEmpty) {
      label = '${files.length} files';
    } else {
      label = 'Text';
    }
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: Row(
        children: [
          Icon(icon, size: 20, color: PrivetTheme.signal),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (showText)
                  Text(
                    text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: PrivetTheme.mist,
                      height: 1.3,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Active AI model badge — lives in the left sidebar under the signed-in line.
class AiModelChip extends StatelessWidget {
  const AiModelChip({super.key, required this.state});

  final PrivetState state;

  @override
  Widget build(BuildContext context) {
    if (!state.aiActive) return const SizedBox.shrink();
    return Tooltip(
      message: '${state.aiModelLabel} · # shared · #me private',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: PrivetTheme.signal.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: PrivetTheme.signal.withValues(alpha: 0.35)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.auto_awesome_rounded,
              size: 12,
              color: PrivetTheme.signal,
            ),
            const SizedBox(width: 4),
            Text(
              state.aiModelLabel,
              style: GoogleFonts.ibmPlexSans(
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: PrivetTheme.signal,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class InboxPane extends StatelessWidget {
  const InboxPane({super.key, required this.state});

  final PrivetState state;

  @override
  Widget build(BuildContext context) {
    final compact = PrivetTheme.isCompact(context);
    return ColoredBox(
      color: PrivetTheme.ink,
      child: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                compact ? 16 : 20,
                compact ? 12 : 16,
                compact ? 8 : 12,
                4,
              ),
              child: WeatherChip(
                state: state,
                compact: compact,
                // Desktop home weather already fills the right pane — hide the
                // inbox temp until a conversation is open.
                showWeather: !(DesktopTray.isSupported &&
                    PrivetTheme.isWide(context) &&
                    state.activeConversationId == null),
                brand: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: 'P',
                        style: GoogleFonts.syne(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          color: PrivetTheme.signal,
                        ),
                      ),
                      TextSpan(
                        text: 'rivet',
                        style: GoogleFonts.syne(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(compact ? 8 : 12, 0, 8, 8),
              child: Row(
                children: [
                  Tooltip(
                    message: 'Profile & settings',
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: InkWell(
                        onTap: () => _showProfile(context),
                        mouseCursor: SystemMouseCursors.click,
                        customBorder: const CircleBorder(),
                        child: Padding(
                          padding: const EdgeInsets.all(8),
                          child: state.user == null
                              ? const Icon(Icons.settings_rounded)
                              : Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    PrivetAvatar(
                                      name: state.user!.displayName,
                                      hue: state.user!.avatarHue,
                                      avatarUrl: state.user!.avatarUrl == null
                                          ? null
                                          : state.api.absoluteMediaUrl(
                                              state.user!.avatarUrl,
                                            ),
                                      size: compact ? 36 : 32,
                                    ),
                                    Positioned(
                                      right: -3,
                                      bottom: -3,
                                      child: Container(
                                        width: 16,
                                        height: 16,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: PrivetTheme.panel,
                                          shape: BoxShape.circle,
                                          border: Border.all(
                                            color: PrivetTheme.line,
                                          ),
                                        ),
                                        child: Icon(
                                          Icons.settings_rounded,
                                          size: 11,
                                          color: PrivetTheme.mist,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'People',
                    onPressed: () => _showPeople(context),
                    visualDensity: compact
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    icon: const Icon(Icons.person_add_alt_1_rounded),
                  ),
                  IconButton(
                    tooltip: 'New group',
                    onPressed: () => _showNewGroup(context),
                    visualDensity: compact
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    icon: const Icon(Icons.group_add_rounded),
                  ),
                  IconButton(
                    tooltip: 'Invite someone',
                    onPressed: () => _showInvite(context),
                    visualDensity: compact
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    icon: const Icon(Icons.link_rounded),
                  ),
                  IconButton(
                    tooltip: 'Search',
                    onPressed: () => _showSearch(context),
                    visualDensity: compact
                        ? VisualDensity.standard
                        : VisualDensity.compact,
                    icon: const Icon(Icons.search_rounded),
                  ),
                ],
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: compact ? 16 : 20),
              child: Text(
                state.user == null
                    ? ''
                    : 'Signed in as ${state.user!.displayName} · @${state.user!.handle}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: PrivetTheme.mist, fontSize: 13),
              ),
            ),
            ListenableBuilder(
              listenable: state,
              builder: (context, _) {
                if (!state.aiActive) return const SizedBox.shrink();
                return Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 16 : 20,
                    6,
                    compact ? 16 : 20,
                    0,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: AiModelChip(state: state),
                  ),
                );
              },
            ),
            const SizedBox(height: 12),
            Expanded(
              child: ListenableBuilder(
                // Peer typing only needs to refresh preview subtitles — keep
                // it off the parent shell so chat scroll isn't tied to it.
                listenable: state.typingTick,
                builder: (context, _) => ListView.builder(
                  itemCount: state.conversations.length,
                  itemBuilder: (context, i) {
                    final c = state.conversations[i];
                    final selected = c.id == state.activeConversationId;
                    final peerOnline =
                        c.peer != null && state.online.contains(c.peer!.id);
                    // Inbox preview must hide markup tags (bold/font/highlight) —
                    // message bodies now routinely carry `[font=…]` wrappers.
                    final last = c.lastMessage;
                    final lastPreview = last == null
                        ? null
                        : last.kind == 'task_event'
                        ? TaskEventPayload.preview(last.body)
                        : last.kind == 'call'
                        ? CallHistoryPayload.preview(last.body)
                        : last.body.contains('[')
                        ? markupToPlain(last.body)
                        : last.body;
                    return Material(
                      color: selected
                          ? PrivetTheme.panelElevated
                          : Colors.transparent,
                      child: InkWell(
                        onTap: () {
                          if (c.id == state.activeConversationId) {
                            // Same chat re-tapped — drop any open pane overlay
                            // (tasks / payments / reminders / media) and show chat.
                            state.reopenActiveConversation();
                          } else {
                            state.openConversation(c.id);
                          }
                        },
                        mouseCursor: SystemMouseCursors.click,
                        onSecondaryTapUp: (details) {
                          _openConversationMenu(
                            context,
                            c,
                            details.globalPosition,
                          );
                        },
                        onLongPress: () {
                          // Prefer the ink well's own box; fall back if not laid out yet.
                          final box = context.findRenderObject();
                          final Offset pos;
                          if (box is RenderBox && box.hasSize) {
                            pos = box.localToGlobal(const Offset(72, 36));
                          } else {
                            pos = const Offset(72, 120);
                          }
                          _openConversationMenu(context, c, pos);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 12,
                          ),
                          child: Row(
                            children: [
                              PrivetAvatar(
                                name: c.title,
                                hue:
                                    c.peer?.avatarHue ?? (c.isGroup ? 90 : 160),
                                avatarUrl: c.peer?.avatarUrl == null
                                    ? null
                                    : state.api.absoluteMediaUrl(
                                        c.peer!.avatarUrl,
                                      ),
                                online: peerOnline,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            c.title,
                                            style: GoogleFonts.syne(
                                              fontWeight: c.unreadCount > 0
                                                  ? FontWeight.w800
                                                  : FontWeight.w700,
                                              fontSize: 16,
                                            ),
                                          ),
                                        ),
                                        if (c.muted)
                                          Padding(
                                            padding: EdgeInsets.only(right: 4),
                                            child: Icon(
                                              Icons.notifications_off_outlined,
                                              size: 14,
                                              color: PrivetTheme.mist,
                                            ),
                                          ),
                                        if (c.isGroup)
                                          Icon(
                                            Icons.groups_rounded,
                                            size: 16,
                                            color: PrivetTheme.mist,
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 2),
                                    if (state.isTypingIn(c.id))
                                      Text(
                                        state.typingLabel(conversationId: c.id),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: PrivetTheme.signal,
                                          fontSize: 13,
                                          // Every subtitle line is a fixed 15.6px
                                          // box (13px×1.2 / 12px×1.3) so swapping
                                          // the typing indicator for the handle +
                                          // preview never changes the row height.
                                          height: 1.2,
                                          fontWeight: FontWeight.w600,
                                          fontStyle: FontStyle.italic,
                                        ),
                                      )
                                    else if (c.peer != null &&
                                        c.peer!.handle.isNotEmpty)
                                      Text(
                                        '@${c.peer!.handle}',
                                        style: TextStyle(
                                          color: PrivetTheme.signal,
                                          fontSize: 12,
                                          height: 1.3,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      )
                                    else
                                      KolobokPlainText(
                                        lastPreview ?? 'No messages yet',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: PrivetTheme.mist,
                                          fontSize: 13,
                                          height: 1.2,
                                          fontWeight: c.unreadCount > 0
                                              ? FontWeight.w600
                                              : FontWeight.w400,
                                        ),
                                      ),
                                    // Second line stays in the layout (hidden
                                    // while typing) so the item keeps two lines
                                    // worth of height at all times.
                                    if (c.peer != null &&
                                        c.peer!.handle.isNotEmpty)
                                      Visibility(
                                        visible: !state.isTypingIn(c.id),
                                        maintainSize: true,
                                        maintainState: true,
                                        maintainAnimation: true,
                                        child: KolobokPlainText(
                                          lastPreview ??
                                              'No messages yet — say hi',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: c.lastMessage == null
                                              ? TextStyle(
                                                  color: PrivetTheme.mist
                                                      .withValues(alpha: 0.7),
                                                  fontSize: 12,
                                                  height: 1.3,
                                                  fontStyle: FontStyle.italic,
                                                )
                                              : TextStyle(
                                                  color: PrivetTheme.mist,
                                                  fontSize: 12,
                                                  height: 1.3,
                                                  fontWeight: c.unreadCount > 0
                                                      ? FontWeight.w600
                                                      : FontWeight.w400,
                                                ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  if (c.lastMessage != null)
                                    Text(
                                      DateFormat.jm().format(
                                        c.lastMessage!.createdAt.toLocal(),
                                      ),
                                      style: TextStyle(
                                        color: PrivetTheme.mist,
                                        fontSize: 11,
                                      ),
                                    )
                                  else if (c.pinned)
                                    Icon(
                                      Icons.push_pin_rounded,
                                      size: 14,
                                      color: PrivetTheme.mist.withValues(
                                        alpha: 0.85,
                                      ),
                                    ),
                                  if (c.unreadCount > 0) ...[
                                    const SizedBox(height: 6),
                                    Container(
                                      constraints: const BoxConstraints(
                                        minWidth: 20,
                                        minHeight: 20,
                                      ),
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                      ),
                                      decoration: BoxDecoration(
                                        color: c.muted
                                            ? PrivetTheme.mist.withValues(
                                                alpha: 0.45,
                                              )
                                            : PrivetTheme.signal,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        c.unreadCount > 99
                                            ? '99+'
                                            : '${c.unreadCount}',
                                        style: TextStyle(
                                          color: PrivetTheme.onAccent,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ),
                                  ] else if (c.pinned &&
                                      c.lastMessage != null) ...[
                                    const SizedBox(height: 6),
                                    Icon(
                                      Icons.push_pin_rounded,
                                      size: 15,
                                      color: PrivetTheme.mist.withValues(
                                        alpha: 0.8,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showSearch(BuildContext context) async {
    await showPrivetSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: PrivetTheme.panel,
      builder: (ctx) => _SearchSheet(state: state),
    );
  }

  Future<void> _openConversationMenu(
    BuildContext context,
    Conversation chat,
    Offset globalPosition,
  ) async {
    if (!context.mounted) return;
    final me = state.user?.id;
    final canDeleteGroup = chat.isOwnedBy(me);
    final deleteLabel = chat.isGroup
        ? (canDeleteGroup ? 'Delete group' : 'Leave group')
        : 'Delete conversation';

    // Use the overlay size so the menu always has a valid RelativeRect.
    final overlay = Overlay.maybeOf(context)?.context.findRenderObject();
    final overlaySize = overlay is RenderBox && overlay.hasSize
        ? overlay.size
        : MediaQuery.sizeOf(context);
    final dx = globalPosition.dx.clamp(0.0, overlaySize.width);
    final dy = globalPosition.dy.clamp(0.0, overlaySize.height);

    String? action;
    try {
      action = await showMenu<String>(
        context: context,
        color: PrivetTheme.panelElevated,
        elevation: 8,
        position: RelativeRect.fromLTRB(
          dx,
          dy,
          overlaySize.width - dx,
          overlaySize.height - dy,
        ),
        items: [
          PopupMenuItem<String>(
            value: chat.pinned ? 'unpin' : 'pin',
            height: 44,
            child: Row(
              children: [
                Icon(
                  chat.pinned
                      ? Icons.push_pin_rounded
                      : Icons.push_pin_outlined,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Text(chat.pinned ? 'Unpin' : 'Pin chat'),
              ],
            ),
          ),
          PopupMenuItem<String>(
            value: chat.muted ? 'unmute' : 'mute',
            height: 44,
            child: Row(
              children: [
                Icon(
                  chat.muted
                      ? Icons.notifications_active_outlined
                      : Icons.notifications_off_outlined,
                  size: 20,
                ),
                const SizedBox(width: 12),
                Text(chat.muted ? 'Unmute' : 'Mute'),
              ],
            ),
          ),
          if (!chat.isGroup && chat.peer != null)
            PopupMenuItem<String>(
              value: 'block',
              height: 44,
              child: Row(
                children: const [
                  Icon(Icons.block_rounded, size: 20),
                  SizedBox(width: 12),
                  Text('Block user'),
                ],
              ),
            ),
          PopupMenuItem<String>(
            value: 'hide',
            height: 44,
            child: Row(
              children: const [
                Icon(Icons.visibility_off_outlined, size: 20),
                SizedBox(width: 12),
                Text('Hide conversation'),
              ],
            ),
          ),
          PopupMenuItem<String>(
            value: 'delete',
            height: 44,
            child: Row(
              children: [
                Icon(
                  Icons.delete_outline_rounded,
                  size: 20,
                  color: PrivetTheme.danger,
                ),
                const SizedBox(width: 12),
                Text(deleteLabel, style: TextStyle(color: PrivetTheme.danger)),
              ],
            ),
          ),
        ],
      );
    } catch (_) {
      if (context.mounted) _toast(context, 'Could not open menu');
      return;
    }

    if (action == null || !context.mounted) return;

    if (action == 'pin' || action == 'unpin') {
      try {
        await state.setPinned(chat.id, pinned: action == 'pin');
        if (context.mounted) {
          _toast(context, action == 'pin' ? 'Pinned' : 'Unpinned');
        }
      } catch (e) {
        if (context.mounted) {
          _toast(
            context,
            e is ApiException ? e.message : e.toString(),
            error: true,
          );
        }
      }
      return;
    }

    if (action == 'block' && chat.peer != null) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: PrivetTheme.panelElevated,
          title: const Text('Block user?'),
          content: Text(
            'Block @${chat.peer!.handle}? They won’t be able to message you.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Block'),
            ),
          ],
        ),
      );
      if (ok == true && context.mounted) {
        try {
          await state.blockUser(chat.peer!.id);
          if (context.mounted) _toast(context, 'Blocked');
        } catch (e) {
          if (context.mounted) {
            _toast(
              context,
              e is ApiException ? e.message : e.toString(),
              error: true,
            );
          }
        }
      }
      return;
    }

    if (action == 'mute' || action == 'unmute') {
      try {
        await state.setMuted(chat.id, muted: action == 'mute');
        if (context.mounted) {
          _toast(context, action == 'mute' ? 'Muted' : 'Unmuted');
        }
      } catch (e) {
        if (context.mounted) {
          _toast(
            context,
            e is ApiException ? e.message : e.toString(),
            error: true,
          );
        }
      }
      return;
    }

    if (action == 'hide') {
      try {
        await state.hideConversation(chat.id);
        if (context.mounted) _toast(context, 'Conversation hidden');
      } catch (e) {
        if (context.mounted) {
          _toast(
            context,
            e is ApiException ? e.message : e.toString(),
            error: true,
          );
        }
      }
      return;
    }

    if (action == 'delete') {
      // Wait until the popup route fully pops — showDialog right after
      // showMenu often fails silently on Flutter web.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!context.mounted) return;

      final confirmTitle = chat.isGroup
          ? (canDeleteGroup ? 'Delete group?' : 'Leave group?')
          : 'Delete conversation?';
      final confirmBody = chat.isGroup
          ? (canDeleteGroup
                ? '“${chat.title}” will be deleted for everyone. This cannot be undone.'
                : 'You will leave “${chat.title}”.')
          : '“${chat.title}” will be deleted for both of you.';
      final confirmAction = chat.isGroup && !canDeleteGroup
          ? 'Leave'
          : 'Delete';

      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: PrivetTheme.panel,
          title: Text(
            confirmTitle,
            style: GoogleFonts.syne(fontWeight: FontWeight.w700),
          ),
          content: Text(confirmBody, style: TextStyle(color: PrivetTheme.mist)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: PrivetTheme.danger,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(confirmAction),
            ),
          ],
        ),
      );
      if (ok != true || !context.mounted) return;
      try {
        await state.deleteConversation(chat.id);
        if (context.mounted) {
          _toast(
            context,
            chat.isGroup
                ? (canDeleteGroup ? 'Group deleted' : 'Left group')
                : 'Conversation deleted',
          );
        }
      } catch (e) {
        if (context.mounted) {
          _toast(
            context,
            e is ApiException ? e.message : e.toString(),
            error: true,
          );
        }
      }
    }
  }

  void _toast(BuildContext context, String message, {bool error = false}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: error
              ? PrivetTheme.danger
              : PrivetTheme.panelElevated,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  Future<void> _showInvite(BuildContext context) async {
    final link = state.inviteLink();
    if (link == null) return;
    final me = state.user!;
    final shareText =
        'Join me on Privet — open this link to get an account instantly and chat with @${me.handle}:\n$link';
    await showPrivetSheet<void>(
      context: context,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Invite someone',
                style: GoogleFonts.syne(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                'Send this link. They open it, get a handle + password automatically, and land in a chat with you.',
                style: GoogleFonts.ibmPlexSans(
                  color: PrivetTheme.mist,
                  fontSize: 14,
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: PrivetTheme.panelElevated,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: PrivetTheme.line),
                ),
                child: SelectableText(
                  link,
                  style: GoogleFonts.ibmPlexSans(
                    color: PrivetTheme.signal,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: () async {
                  await AppClipboard.setText(link);
                  if (!ctx.mounted) return;
                  Navigator.pop(ctx);
                  if (context.mounted) _toast(context, 'Invite link copied');
                },
                icon: const Icon(Icons.copy_rounded),
                label: const Text('Copy invite link'),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () async {
                  await AppClipboard.setText(shareText);
                  if (!ctx.mounted) return;
                  Navigator.pop(ctx);
                  if (context.mounted) {
                    _toast(context, 'Invite message copied');
                  }
                },
                icon: const Icon(Icons.chat_bubble_outline_rounded),
                label: const Text('Copy message with link'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: PrivetTheme.paper,
                  side: BorderSide(color: PrivetTheme.line),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showPeople(BuildContext context) async {
    final pasteCtrl = TextEditingController();
    var lookingUp = false;
    PrivetUser? resolved;
    String? resolveError;
    var queryText = '';
    Timer? debounce;

    void disposeSheet() {
      debounce?.cancel();
      pasteCtrl.dispose();
    }

    await showPrivetSheet<void>(
      context: context,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setModal) {
            Future<void> resolveExactHandle(String handle) async {
              // Prefer local directory match first.
              PrivetUser? local;
              for (final u in state.directory) {
                if (u.handle.toLowerCase() == handle) {
                  local = u;
                  break;
                }
              }
              if (local != null) {
                setModal(() {
                  resolved = local;
                  resolveError = null;
                  lookingUp = false;
                });
                return;
              }
              setModal(() {
                resolved = null;
                resolveError = null;
                lookingUp = true;
              });
              try {
                final info = await state.api.inviteInfo(handle);
                final id = info['id'] as String?;
                if (!sheetContext.mounted) return;
                if (id == null || id.isEmpty) {
                  setModal(() {
                    resolved = null;
                    resolveError = 'Invite not found';
                    lookingUp = false;
                  });
                  return;
                }
                setModal(() {
                  resolved = PrivetUser(
                    id: id,
                    handle: (info['handle'] as String?) ?? handle,
                    displayName: (info['displayName'] as String?) ?? handle,
                    avatarHue: (info['avatarHue'] as num?)?.toInt() ?? 160,
                    avatarUrl: info['avatarUrl'] as String?,
                  );
                  resolveError = null;
                  lookingUp = false;
                });
              } catch (e) {
                if (!sheetContext.mounted) return;
                setModal(() {
                  resolved = null;
                  resolveError = e is ApiException
                      ? e.message
                      : 'Invite not found';
                  lookingUp = false;
                });
              }
            }

            void onQueryChanged(String _) {
              debounce?.cancel();
              final raw = pasteCtrl.text;
              setModal(() {
                queryText = raw;
                resolveError = null;
                // Keep a prior exact resolve only while the field still
                // matches that handle / invite paste.
                if (resolved != null) {
                  final q = normalizePeopleQuery(raw);
                  final still =
                      looksLikeInviteUrl(raw) ||
                      q == resolved!.handle.toLowerCase();
                  if (!still) resolved = null;
                }
              });
              // Exact remote lookup only for invite links or explicit @handle.
              final trimmed = raw.trim();
              final wantsExact =
                  looksLikeInviteUrl(trimmed) || trimmed.startsWith('@');
              if (!wantsExact) {
                setModal(() => lookingUp = false);
                return;
              }
              final handle = PrivetState.parseInviteHandle(trimmed);
              if (handle == null || handle.isEmpty) {
                setModal(() {
                  resolved = null;
                  lookingUp = false;
                });
                return;
              }
              debounce = Timer(const Duration(milliseconds: 200), () {
                unawaited(resolveExactHandle(handle));
              });
            }

            Future<void> openPeer(PrivetUser peer) async {
              try {
                Navigator.pop(sheetContext);
                await state.openDm(peer);
              } catch (e) {
                if (!context.mounted) return;
                final msg = e is ApiException ? e.message : e.toString();
                _toast(context, msg, error: true);
              }
            }

            Future<void> onSubmitted() async {
              if (lookingUp) return;
              if (resolved != null) {
                await openPeer(resolved!);
                return;
              }
              final matches = filterPeople(state.directory, queryText);
              if (matches.isNotEmpty) {
                await openPeer(matches.first);
                return;
              }
              final handle = PrivetState.parseInviteHandle(queryText);
              if (handle == null || handle.isEmpty) return;
              await resolveExactHandle(handle);
              if (!sheetContext.mounted) return;
              if (resolved != null) await openPeer(resolved!);
            }

            final filtering = normalizePeopleQuery(queryText).isNotEmpty;
            final localMatches = filterPeople(state.directory, queryText);
            // Exact invite/@resolve may surface someone not yet in directory.
            final matches = <PrivetUser>[
              if (resolved != null &&
                  !localMatches.any((u) => u.id == resolved!.id))
                resolved!,
              ...localMatches,
            ];
            final blocked = filtering ? const <PrivetUser>[] : state.blocked;
            final showEmpty =
                filtering &&
                !lookingUp &&
                matches.isEmpty &&
                resolveError == null;

            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
              ),
              child: CustomScrollView(
                slivers: [
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                      child: Text(
                        'Start a chat',
                        style: GoogleFonts.syne(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                      child: TextField(
                        controller: pasteCtrl,
                        textInputAction: TextInputAction.go,
                        onChanged: onQueryChanged,
                        onSubmitted: (_) => onSubmitted(),
                        decoration: InputDecoration(
                          hintText: 'Search people, @handle, or invite link',
                          prefixIcon: const Icon(Icons.search_rounded),
                          suffixIcon: lookingUp
                              ? const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                )
                              : (pasteCtrl.text.isNotEmpty
                                    ? IconButton(
                                        tooltip: 'Clear',
                                        onPressed: () {
                                          pasteCtrl.clear();
                                          onQueryChanged('');
                                        },
                                        icon: const Icon(Icons.close_rounded),
                                      )
                                    : null),
                        ),
                      ),
                    ),
                  ),
                  if (!filtering)
                    SliverToBoxAdapter(
                      child: ListTile(
                        leading: CircleAvatar(
                          backgroundColor: PrivetTheme.signal.withValues(
                            alpha: 0.15,
                          ),
                          child: Icon(
                            Icons.ios_share_rounded,
                            color: PrivetTheme.signal,
                          ),
                        ),
                        title: const Text('Share my invite link'),
                        subtitle: const Text('Copy a one-tap join link'),
                        onTap: () {
                          Navigator.pop(sheetContext);
                          _showInvite(context);
                        },
                      ),
                    ),
                  if (!filtering)
                    const SliverToBoxAdapter(child: Divider(height: 1)),
                  if (filtering && lookingUp && matches.isEmpty)
                    const SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Center(child: CircularProgressIndicator()),
                      ),
                    )
                  else if (filtering && resolveError != null && matches.isEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
                        child: Text(
                          resolveError!,
                          style: GoogleFonts.ibmPlexSans(
                            color: PrivetTheme.danger,
                            fontSize: 14,
                          ),
                        ),
                      ),
                    )
                  else if (showEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 24, 20, 12),
                        child: Text(
                          'No people match “${normalizePeopleQuery(queryText)}”',
                          textAlign: TextAlign.center,
                          style: GoogleFonts.ibmPlexSans(
                            color: PrivetTheme.mist,
                            fontSize: 14,
                          ),
                        ),
                      ),
                    )
                  else
                    SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, i) {
                          final u = matches[i];
                          final exact =
                              resolved?.id == u.id ||
                              u.handle.toLowerCase() ==
                                  normalizePeopleQuery(queryText);
                          return ListTile(
                            leading: PrivetAvatar(
                              name: u.displayName,
                              hue: u.avatarHue,
                              avatarUrl: u.avatarUrl == null
                                  ? null
                                  : state.api.absoluteMediaUrl(u.avatarUrl),
                              online: state.online.contains(u.id),
                            ),
                            title: UserNameBlock.fromUser(u, titleSize: 15),
                            subtitle: Text(
                              filtering
                                  ? '@${u.handle}'
                                  : state.presenceLabel(u.id),
                            ),
                            trailing: exact && filtering
                                ? TextButton(
                                    onPressed: () => openPeer(u),
                                    child: const Text('Chat'),
                                  )
                                : null,
                            onTap: () => openPeer(u),
                          );
                        },
                        childCount: matches.length,
                        addAutomaticKeepAlives: false,
                        addRepaintBoundaries: true,
                      ),
                    ),
                  if (blocked.isNotEmpty) ...[
                    const SliverToBoxAdapter(child: Divider(height: 1)),
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                        child: Text(
                          'Blocked',
                          style: GoogleFonts.syne(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                    SliverList(
                      delegate: SliverChildBuilderDelegate(
                        (context, i) {
                          final u = blocked[i];
                          return ListTile(
                            leading: PrivetAvatar(
                              name: u.displayName,
                              hue: u.avatarHue,
                              avatarUrl: u.avatarUrl == null
                                  ? null
                                  : state.api.absoluteMediaUrl(u.avatarUrl),
                            ),
                            title: Text(u.displayName),
                            subtitle: Text('@${u.handle}'),
                            trailing: TextButton(
                              onPressed: () async {
                                await state.unblockUser(u.id);
                                if (sheetContext.mounted) {
                                  Navigator.pop(sheetContext);
                                }
                              },
                              child: const Text('Unblock'),
                            ),
                          );
                        },
                        childCount: blocked.length,
                        addAutomaticKeepAlives: false,
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
    disposeSheet();
  }

  Future<void> _showProfile(BuildContext context) async {
    final me = state.user;
    if (me == null) return;
    // Kick slow work off the open path — sheet reacts as results arrive.
    final versionLabelFuture = PackageInfo.fromPlatform()
        .then(
          (info) => formatPrivetVersionLabel(
            version: info.version,
            buildNumber: info.buildNumber,
          ),
        )
        .catchError((_) => formatPrivetVersionLabel());
    unawaited(state.refreshAiStatus());
    final updateStatusFuture = AppUpdate.check(baseUrl: state.api.baseUrl);
    final nameCtrl = TextEditingController(text: me.displayName);
    var enabled = state.aiEnabled && state.aiActive;
    var chatFontSize = state.chatFontSize;
    Uint8List? pendingAvatarBytes;
    String? pendingAvatarFilename;
    String pendingAvatarMime = 'image/jpeg';
    var pendingClearAvatar = false;
    var updating = false;
    var updateProgress = 0.0;
    var versionLabel = formatPrivetVersionLabel();
    var updateStatus = AppUpdateStatus.unavailable;
    var subscribedToVersion = false;
    var subscribedToUpdate = false;
    var category = SettingsCategory.profile;
    final settingsRefresh = ValueNotifier<int>(0);

    await showPrivetSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      desktopMaxWidth: 800,
      builder: (ctx) {
        return ListenableBuilder(
          listenable: Listenable.merge([state.sessionTick, state.shellTick]),
          builder: (ctx, _) {
            return StatefulBuilder(
              builder: (ctx, setSheet) {
                if (!subscribedToVersion) {
                  subscribedToVersion = true;
                  versionLabelFuture.then((label) {
                    if (ctx.mounted) setSheet(() => versionLabel = label);
                  });
                }
                if (!subscribedToUpdate) {
                  subscribedToUpdate = true;
                  updateStatusFuture.then((status) {
                    if (ctx.mounted) setSheet(() => updateStatus = status);
                  });
                }
                final active = state.activeAiProfile;
                final inUseLabel = !enabled || active == null || !active.isReady
                    ? 'Not activated — add an AI and turn it on'
                    : 'In use · ${active.displayName}';
                final previewName = nameCtrl.text.trim().isEmpty
                    ? me.displayName
                    : nameCtrl.text.trim();
                final showRemove =
                    !pendingClearAvatar &&
                    (pendingAvatarBytes != null || me.avatarUrl != null);
                final previewUrl =
                    pendingClearAvatar ||
                        pendingAvatarBytes != null ||
                        me.avatarUrl == null
                    ? null
                    : state.api.absoluteMediaUrl(me.avatarUrl);
                final masterDetail = privetPreferDesktopPopups(ctx);
                void refresh(VoidCallback fn) {
                  setSheet(fn);
                  settingsRefresh.value++;
                }

                Widget profilePane() {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: PrivetAvatar(
                          name: previewName,
                          hue: me.avatarHue,
                          avatarUrl: previewUrl,
                          avatarImage: pendingAvatarBytes == null
                              ? null
                              : MemoryImage(pendingAvatarBytes!),
                          size: 72,
                          online: true,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '@${me.handle}',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: PrivetTheme.mist),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        versionLabel.isEmpty
                            ? 'Privet'
                            : 'Privet $versionLabel',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 16),
                      TextField(
                        controller: nameCtrl,
                        decoration: const InputDecoration(
                          labelText: 'Display name',
                        ),
                        onChanged: (_) => refresh(() {}),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () async {
                                final file = await pickImageNative();
                                if (file == null) return;
                                refresh(() {
                                  pendingAvatarBytes = file.bytes;
                                  pendingAvatarFilename = file.filename;
                                  pendingAvatarMime = file.mimeType;
                                  pendingClearAvatar = false;
                                });
                              },
                              icon: const Icon(Icons.photo_camera_outlined),
                              label: const Text('Photo'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (showRemove)
                            TextButton(
                              onPressed: () {
                                refresh(() {
                                  pendingAvatarBytes = null;
                                  pendingAvatarFilename = null;
                                  pendingClearAvatar = true;
                                });
                              },
                              child: const Text('Remove'),
                            ),
                        ],
                      ),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: () async {
                            try {
                              String? uploadedAvatarUrl;
                              if (pendingAvatarBytes != null) {
                                final uploaded = await state.api.uploadBytes(
                                  bytes: pendingAvatarBytes!,
                                  filename:
                                      pendingAvatarFilename ?? 'avatar.jpg',
                                  mimeType: pendingAvatarMime,
                                );
                                uploadedAvatarUrl = uploaded.mediaUrl;
                              }
                              await state.updateProfile(
                                displayName: nameCtrl.text.trim(),
                                avatarUrl: uploadedAvatarUrl,
                                clearAvatar:
                                    pendingClearAvatar &&
                                    uploadedAvatarUrl == null,
                              );
                              if (enabled &&
                                  !(state.activeAiProfile?.isReady ?? false)) {
                                if (context.mounted) {
                                  _toast(
                                    context,
                                    'Add an AI with key + model (and base URL if needed) first',
                                    error: true,
                                  );
                                }
                                return;
                              }
                              await state.setAiEnabled(
                                enabled &&
                                    (state.activeAiProfile?.isReady ?? false),
                              );
                              if (ctx.mounted) Navigator.pop(ctx);
                            } catch (e) {
                              if (context.mounted) {
                                _toast(
                                  context,
                                  e is ApiException
                                      ? e.message
                                      : e.toString(),
                                  error: true,
                                );
                              }
                            }
                          },
                          child: const Text('Save'),
                        ),
                      ),
                    ],
                  );
                }

                Widget aiPane() {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                        decoration: BoxDecoration(
                          color: PrivetTheme.panelElevated,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: PrivetTheme.line),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(
                                  enabled &&
                                          active != null &&
                                          active.isReady
                                      ? Icons.check_circle_outline_rounded
                                      : Icons.key_off_rounded,
                                  size: 18,
                                  color: enabled &&
                                          active != null &&
                                          active.isReady
                                      ? PrivetTheme.signal
                                      : PrivetTheme.mist,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    inUseLabel,
                                    style: TextStyle(
                                      color: enabled &&
                                              active != null &&
                                              active.isReady
                                          ? PrivetTheme.paper
                                          : PrivetTheme.mist,
                                      height: 1.35,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Text(
                              'Add one or more AIs, then toggle which one is active.\n\n'
                              '• Gemini: API key (AIza…) + model\n'
                              '• OpenAI-compatible: API key + base URL + model '
                              '(OpenAI, DeepSeek, Groq, OpenRouter, Ollama, …)\n\n'
                              '• # question — shared grouped Q+A\n'
                              '• #me question — only you\n\n'
                              'Keys stay on this device.',
                              style: TextStyle(
                                color: PrivetTheme.mist,
                                height: 1.4,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      if (state.aiProfiles.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Text(
                            'No AIs yet — tap Add AI.',
                            style: TextStyle(color: PrivetTheme.mist),
                          ),
                        ),
                      for (final p in state.aiProfiles)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: RadioListTile<String>(
                                contentPadding: EdgeInsets.zero,
                                dense: true,
                                value: p.id,
                                groupValue: state.activeAiProfileId ??
                                    state.aiProfiles.first.id,
                                activeColor: PrivetTheme.signal,
                                title: Text(
                                  p.displayName,
                                  style: GoogleFonts.ibmPlexSans(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                subtitle: Text(
                                  [
                                    p.maskedKey,
                                    if (p.baseUrl.trim().isNotEmpty)
                                      p.baseUrl.trim(),
                                  ].join(' · '),
                                  style: TextStyle(
                                    color: PrivetTheme.mist,
                                    fontSize: 12,
                                  ),
                                ),
                                onChanged: (id) async {
                                  if (id == null) return;
                                  await state.setActiveAiProfile(id);
                                  refresh(() {});
                                },
                              ),
                            ),
                            IconButton(
                              tooltip: 'Edit',
                              visualDensity: VisualDensity.compact,
                              onPressed: () async {
                                await _editAiProfileDialog(ctx, existing: p);
                                refresh(() {});
                              },
                              icon: const Icon(Icons.edit_outlined, size: 20),
                            ),
                            IconButton(
                              tooltip: 'Remove',
                              visualDensity: VisualDensity.compact,
                              onPressed: () async {
                                await state.deleteAiProfile(p.id);
                                refresh(() {
                                  enabled = state.aiEnabled && state.aiActive;
                                });
                              },
                              icon: const Icon(
                                Icons.delete_outline_rounded,
                                size: 20,
                              ),
                            ),
                          ],
                        ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () async {
                            await _editAiProfileDialog(context);
                            refresh(() {});
                          },
                          icon: const Icon(Icons.add_rounded),
                          label: const Text('Add AI'),
                        ),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Enable Privet AI'),
                        subtitle: Text(
                          state.aiProfiles.isEmpty
                              ? 'Add an AI first'
                              : 'Active: ${state.aiModelLabel.isEmpty ? '—' : state.aiModelLabel}',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: enabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          if (v &&
                              !(state.activeAiProfile?.isReady ?? false)) {
                            if (context.mounted) {
                              _toast(
                                context,
                                'Add an AI with key + model (and base URL if needed) first',
                                error: true,
                              );
                            }
                            return;
                          }
                          refresh(() => enabled = v);
                        },
                      ),
                    ],
                  );
                }

                Widget notificationsPane() {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Message sound'),
                        subtitle: Text(
                          'Play a sound on new messages',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.soundEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setSoundEnabled(v);
                          refresh(() {});
                        },
                      ),
                      MessageToneSettingsRow(
                        selectedId: state.messageSoundId,
                        enabled: state.soundEnabled,
                        onSelect: (id) async {
                          await state.setMessageSoundId(id);
                          refresh(() {});
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Notification pop-ups'),
                        subtitle: Text(
                          'Show a toast when a message arrives',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.notificationsEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) => state.setNotificationsEnabled(v),
                      ),
                    ],
                  );
                }

                Widget composingPane() {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Autocomplete'),
                        subtitle: Text(
                          'Suggest emoticon shortcodes and AI commands '
                          'while typing',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.autocompleteEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setAutocompleteEnabled(v);
                          refresh(() {});
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Greeting bar'),
                        subtitle: Text(
                          'Joke, philosophy, and other drafts above the '
                          'composer. Skip (✕) turns this off until you '
                          'turn it back on here.',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.greetingButtonEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setGreetingButtonEnabled(v);
                          refresh(() {});
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('English personal trainer'),
                        subtitle: Text(
                          'AI checks English messages when you press Enter '
                          'and shows your mistakes. Stats and level review: '
                          'greeting bar → English → Coach dashboard.',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.englishTrainerEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: state.trainerAiAvailable ||
                                state.englishTrainerEnabled
                            ? (v) {
                                state.setEnglishTrainerEnabled(v);
                                refresh(() {});
                              }
                            : null,
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Autocorrect'),
                        subtitle: Text(
                          'Fix common typos and underline misspelled words',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.autocorrectEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setAutocorrectEnabled(v);
                          refresh(() {});
                        },
                      ),
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Custom shortcodes'),
                        subtitle: Text(
                          'Map :) :D :( … to any emoji (10 slots)',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        trailing: Icon(
                          Icons.chevron_right_rounded,
                          color: PrivetTheme.mist,
                        ),
                        onTap: () async {
                          await showPrivetSheet<void>(
                            context: context,
                            isScrollControlled: true,
                            backgroundColor: PrivetTheme.panel,
                            showDragHandle: true,
                            builder: (sheetCtx) {
                              return Padding(
                                padding: EdgeInsets.fromLTRB(
                                  16,
                                  16,
                                  16,
                                  16 + MediaQuery.paddingOf(sheetCtx).bottom,
                                ),
                                child: SingleChildScrollView(
                                  child: CustomShortcodesEditor(
                                    initial: state.customShortcodes,
                                    onSave: (list) {
                                      unawaited(
                                        state.setCustomShortcodesList(list),
                                      );
                                    },
                                  ),
                                ),
                              );
                            },
                          );
                          refresh(() {});
                        },
                      ),
                    ],
                  );
                }

                Widget appearancePane() {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Terminal cursor'),
                        subtitle: Text(
                          'Block caret like Ubuntu terminal / vim — '
                          'character under the cursor turns black. '
                          'Off uses a thin beam — same blink and colors',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.terminalCursorEnabled,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setTerminalCursorEnabled(v);
                          refresh(() {});
                        },
                      ),
                      const SizedBox(height: 12),
                      _ThemeModeSelector(
                        mode: state.themeMode,
                        onChanged: (m) {
                          state.setThemeMode(m);
                          refresh(() {});
                        },
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Message animation',
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'How new bubbles appear when you send or receive',
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 10),
                      _MessageEntranceStylePicker(
                        style: state.messageEntranceStyle,
                        onChanged: (s) {
                          unawaited(state.setMessageEntranceStyle(s));
                          refresh(() {});
                        },
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'Accent color',
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 10),
                      _AccentPicker(
                        selectedId: state.accentId,
                        onPick: (option) {
                          state.setAccentOption(option);
                          refresh(() {});
                        },
                      ),
                      const SizedBox(height: 20),
                      ChatWallpaperPicker(
                        selectedId: state.chatWallpaperId,
                        customBytes: state.chatWallpaperCustomBytes,
                        onSelect: (id) {
                          unawaited(state.setChatWallpaper(id));
                          refresh(() {});
                        },
                        onUpload: () async {
                          final picked = await pickImageNative();
                          if (picked == null) return;
                          var bytes = picked.bytes;
                          if (bytes.isEmpty &&
                              picked.path != null &&
                              picked.path!.isNotEmpty) {
                            final reread = await pickedBytesFromRaw(
                              bytes: null,
                              path: picked.path,
                              filename: picked.filename,
                              mimeType: picked.mimeType,
                              fileSize: picked.fileSize,
                            );
                            bytes = reread?.bytes ?? bytes;
                          }
                          if (bytes.isEmpty) return;
                          await state.setCustomChatWallpaper(bytes);
                          if (ctx.mounted) refresh(() {});
                        },
                      ),
                      const SizedBox(height: 20),
                      Text(
                        'Message font size',
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Row(
                        children: [
                          Expanded(
                            child: Slider(
                              value: chatFontSize,
                              min: 11,
                              max: 24,
                              divisions: 26,
                              label: chatFontSize.toStringAsFixed(1),
                              activeColor: PrivetTheme.signal,
                              inactiveColor: PrivetTheme.line,
                              onChanged: (v) {
                                refresh(() => chatFontSize = v);
                                unawaited(state.setChatFontSize(v));
                              },
                            ),
                          ),
                          SizedBox(
                            width: 40,
                            child: Text(
                              chatFontSize % 1 == 0
                                  ? chatFontSize.toStringAsFixed(0)
                                  : chatFontSize.toStringAsFixed(1),
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          IconButton(
                            tooltip: 'Reset to default (15)',
                            visualDensity: VisualDensity.compact,
                            onPressed: () {
                              refresh(() => chatFontSize = 15);
                              unawaited(state.setChatFontSize(15));
                            },
                            icon: const Icon(
                              Icons.restart_alt_rounded,
                              size: 20,
                            ),
                          ),
                        ],
                      ),
                      Text(
                        'Ctrl + scroll in a chat adjusts this too.',
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  );
                }

                Widget systemPane() {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Low RAM & CPU mode'),
                        subtitle: Text(
                          'Turns off UI motion, uses static emoji, smaller '
                          'images. On a GPU PC (e.g. RTX) this stays off '
                          'unless you flip it — one check at startup.',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.lowResourceMode,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setLowResourceMode(v);
                          refresh(() {});
                        },
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: const Text('Smooth motion'),
                        subtitle: Text(
                          'High-refresh animations (75 Hz screens with a '
                          'GPU). Auto-detected at startup; weak GPUs and '
                          '60 Hz displays keep the lighter paths.',
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 12,
                          ),
                        ),
                        value: state.smoothMotionMode,
                        activeThumbColor: PrivetTheme.onAccent,
                        activeTrackColor: PrivetTheme.signal,
                        onChanged: (v) {
                          state.setSmoothMotionMode(v);
                          refresh(() {});
                        },
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: TextButton.icon(
                          onPressed: () {
                            Navigator.pop(ctx);
                            state.logout();
                          },
                          icon: const Icon(Icons.logout_rounded),
                          label: const Text('Sign out'),
                        ),
                      ),
                      if (DesktopTray.isSupported) ...[
                        const SizedBox(height: 4),
                        SizedBox(
                          width: double.infinity,
                          child: TextButton.icon(
                            onPressed: () {
                              Navigator.pop(ctx);
                              unawaited(DesktopTray.quit());
                            },
                            icon: const Icon(
                              Icons.power_settings_new_rounded,
                            ),
                            label: const Text('Quit Privet'),
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      Text(
                        versionLabel.isEmpty
                            ? 'Privet'
                            : 'Privet $versionLabel',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: PrivetTheme.mist,
                          fontSize: 12,
                        ),
                      ),
                      if (updateStatus.supportsInAppUpdate &&
                          updateStatus.updateAvailable) ...[
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: updating
                                ? null
                                : () async {
                                    final latest = updateStatus.latest;
                                    final rel = latest?.windowsSetupUrl;
                                    if (rel == null || rel.isEmpty) return;
                                    final origin = state.api.baseUrl
                                        .replaceAll(RegExp(r'/+$'), '');
                                    final setupUrl = rel.startsWith('http')
                                        ? rel
                                        : '$origin${rel.startsWith('/') ? rel : '/$rel'}';
                                    refresh(() {
                                      updating = true;
                                      updateProgress = 0;
                                    });
                                    try {
                                      await AppUpdate.applyWindowsUpdate(
                                        setupUrl: setupUrl,
                                        onProgress: (p) {
                                          if (ctx.mounted) {
                                            refresh(
                                              () => updateProgress = p,
                                            );
                                          }
                                        },
                                      );
                                    } catch (e) {
                                      if (ctx.mounted) {
                                        refresh(() => updating = false);
                                        _toast(
                                          context,
                                          e.toString(),
                                          error: true,
                                        );
                                      }
                                    }
                                  },
                            icon: updating
                                ? SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      value: updateProgress > 0 &&
                                              updateProgress < 1
                                          ? updateProgress
                                          : null,
                                      color: PrivetTheme.onAccent,
                                    ),
                                  )
                                : const Icon(
                                    Icons.system_update_alt_rounded,
                                  ),
                            label: Text(
                              updating
                                  ? (updateProgress > 0 &&
                                          updateProgress < 1
                                      ? 'Downloading ${(updateProgress * 100).round()}%'
                                      : 'Installing…')
                                  : 'Update available',
                            ),
                          ),
                        ),
                        Text(
                          'Downloads and installs v${updateStatus.latest?.version ?? ''} automatically, then restarts.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: PrivetTheme.mist,
                            fontSize: 11,
                          ),
                        ),
                      ],
                    ],
                  );
                }

                Widget paneFor(SettingsCategory c) {
                  return switch (c) {
                    SettingsCategory.profile => profilePane(),
                    SettingsCategory.ai => aiPane(),
                    SettingsCategory.notifications => notificationsPane(),
                    SettingsCategory.composing => composingPane(),
                    SettingsCategory.appearance => appearancePane(),
                    SettingsCategory.system => systemPane(),
                  };
                }

                return SettingsShell(
                  masterDetail: masterDetail,
                  category: category,
                  onSelectCategory: (c) => refresh(() => category = c),
                  pane: paneFor(category),
                  onOpenCategory: masterDetail
                      ? null
                      : (c) {
                          showSettingsCategorySheet(
                            context: ctx,
                            category: c,
                            builder: (_) => ValueListenableBuilder<int>(
                              valueListenable: settingsRefresh,
                              builder: (_, __, ___) => paneFor(c),
                            ),
                          );
                        },
                );
              },
            );
          },
        );
      },
    );
    nameCtrl.dispose();
    settingsRefresh.dispose();
  }

  Future<void> _editAiProfileDialog(
    BuildContext context, {
    AiProfile? existing,
  }) async {
    final keyCtrl = TextEditingController(text: existing?.apiKey ?? '');
    final baseCtrl = TextEditingController(text: existing?.baseUrl ?? '');
    final modelCtrl = TextEditingController(text: existing?.model ?? '');
    var obscure = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDlg) {
            final looksGemini = keyCtrl.text.trim().startsWith('AIza');
            return AlertDialog(
              backgroundColor: PrivetTheme.panelElevated,
              title: Text(
                existing == null ? 'Add AI' : 'Edit AI',
                style: GoogleFonts.syne(fontWeight: FontWeight.w700),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: keyCtrl,
                      obscureText: obscure,
                      autocorrect: false,
                      enableSuggestions: false,
                      onChanged: (_) => setDlg(() {}),
                      decoration: InputDecoration(
                        labelText: 'API key',
                        helperText: looksGemini
                            ? 'Gemini key — base URL not needed'
                            : 'Any OpenAI-compatible or Gemini key',
                        prefixIcon: const Icon(Icons.key_rounded),
                        suffixIcon: IconButton(
                          onPressed: () => setDlg(() => obscure = !obscure),
                          icon: Icon(
                            obscure
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                      ),
                    ),
                    if (!looksGemini) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: baseCtrl,
                        autocorrect: false,
                        enableSuggestions: false,
                        keyboardType: TextInputType.url,
                        decoration: const InputDecoration(
                          labelText: 'Base URL',
                          hintText: 'https://api.openai.com/v1',
                          helperText:
                              'Host before /chat/completions — e.g. OpenAI, '
                              'DeepSeek, Groq, OpenRouter, Ollama',
                          prefixIcon: Icon(Icons.link_rounded),
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: modelCtrl,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText: 'Model id',
                        hintText: looksGemini
                            ? 'gemini-2.5-flash-lite'
                            : 'gpt-4o-mini',
                        helperText: 'Exact model name your key should call',
                        prefixIcon: const Icon(Icons.memory_rounded),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Save'),
                ),
              ],
            );
          },
        );
      },
    );
    if (ok == true) {
      try {
        final profile = await state.upsertAiProfile(
          id: existing?.id,
          apiKey: keyCtrl.text,
          model: modelCtrl.text,
          baseUrl: baseCtrl.text,
        );
        await state.setActiveAiProfile(profile.id);
      } catch (e) {
        if (context.mounted) {
          _toast(context, e.toString(), error: true);
        }
      }
    }
    keyCtrl.dispose();
    baseCtrl.dispose();
    modelCtrl.dispose();
  }

  Future<void> _showNewGroup(BuildContext context) async {
    final selected = <String>{};
    final titleCtrl = TextEditingController();
    final searchCtrl = TextEditingController();
    var peopleQuery = '';
    await showPrivetSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setModal) {
            final sheetH = MediaQuery.sizeOf(context).height * 0.75;
            final directory = filterPeople(state.directory, peopleQuery);
            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom,
              ),
              child: SizedBox(
                height: sheetH,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 8, 20, 8),
                      child: Text(
                        'New group',
                        style: GoogleFonts.syne(
                          fontSize: 20,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: TextField(
                        controller: titleCtrl,
                        decoration: const InputDecoration(
                          hintText: 'Group name',
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: TextField(
                        controller: searchCtrl,
                        decoration: InputDecoration(
                          hintText: 'Search people',
                          prefixIcon: const Icon(Icons.search_rounded),
                          suffixIcon: peopleQuery.isEmpty
                              ? null
                              : IconButton(
                                  tooltip: 'Clear',
                                  onPressed: () {
                                    searchCtrl.clear();
                                    setModal(() => peopleQuery = '');
                                  },
                                  icon: const Icon(Icons.close_rounded),
                                ),
                        ),
                        onChanged: (v) => setModal(() => peopleQuery = v),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: directory.isEmpty
                          ? Center(
                              child: Text(
                                peopleQuery.trim().isEmpty
                                    ? 'No people yet'
                                    : 'No people match “${normalizePeopleQuery(peopleQuery)}”',
                                style: GoogleFonts.ibmPlexSans(
                                  color: PrivetTheme.mist,
                                ),
                              ),
                            )
                          : ListView.builder(
                              itemCount: directory.length,
                              addAutomaticKeepAlives: false,
                              itemBuilder: (context, i) {
                                final u = directory[i];
                                final on = selected.contains(u.id);
                                return CheckboxListTile(
                                  value: on,
                                  onChanged: (v) {
                                    setModal(() {
                                      if (v == true) {
                                        selected.add(u.id);
                                      } else {
                                        selected.remove(u.id);
                                      }
                                    });
                                  },
                                  secondary: PrivetAvatar(
                                    name: u.displayName,
                                    hue: u.avatarHue,
                                    online: state.online.contains(u.id),
                                  ),
                                  title: UserNameBlock.fromUser(
                                    u,
                                    titleSize: 15,
                                  ),
                                  subtitle: Text('@${u.handle}'),
                                );
                              },
                            ),
                    ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          onPressed: selected.isEmpty
                              ? null
                              : () async {
                                  Navigator.pop(context);
                                  await state.createGroup(
                                    title: titleCtrl.text.trim().isEmpty
                                        ? 'Group chat'
                                        : titleCtrl.text.trim(),
                                    memberIds: selected.toList(),
                                  );
                                },
                          child: const Text('Create group'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    titleCtrl.dispose();
    searchCtrl.dispose();
  }
}

class _SearchSheet extends StatefulWidget {
  const _SearchSheet({required this.state});

  final PrivetState state;

  @override
  State<_SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends State<_SearchSheet> {
  final _controller = TextEditingController();
  SearchResults _results = SearchResults.empty();
  bool _busy = false;
  String? _error;
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onQueryChanged(String v) {
    setState(() {});
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () => _run(v));
  }

  Future<void> _run(String q) async {
    final query = q.trim();
    if (query.isEmpty) {
      setState(() {
        _results = SearchResults.empty();
        _error = null;
        _busy = false;
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final results = await widget.state.search(query);
      if (!mounted || _controller.text.trim() != query) return;
      setState(() {
        _results = results;
        _busy = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e is ApiException ? e.message : e.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottom),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.82,
        child: Column(
          children: [
            const SizedBox(height: 8),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: PrivetTheme.line,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: TextField(
                controller: _controller,
                autofocus: true,
                style: GoogleFonts.ibmPlexSans(),
                decoration: InputDecoration(
                  hintText: 'Search people and chats…',
                  prefixIcon: const Icon(Icons.search_rounded),
                  suffixIcon: _busy
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : (_controller.text.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.clear_rounded),
                                onPressed: () {
                                  _controller.clear();
                                  _run('');
                                },
                              )),
                  filled: true,
                  fillColor: PrivetTheme.panelElevated,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: PrivetTheme.line),
                  ),
                ),
                onChanged: _onQueryChanged,
              ),
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  _error!,
                  style: TextStyle(color: PrivetTheme.danger),
                ),
              ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 24),
                children: [
                  if (_results.people.isNotEmpty) ...[
                    _sectionLabel('People'),
                    for (final u in _results.people)
                      ListTile(
                        leading: PrivetAvatar(
                          name: u.displayName,
                          hue: u.avatarHue,
                          avatarUrl: u.avatarUrl == null
                              ? null
                              : widget.state.api.absoluteMediaUrl(u.avatarUrl),
                          online: widget.state.online.contains(u.id),
                        ),
                        title: UserNameBlock.fromUser(u, titleSize: 15),
                        subtitle: Text('@${u.handle}'),
                        onTap: () async {
                          Navigator.pop(context);
                          await widget.state.openDm(u);
                        },
                      ),
                  ],
                  if (_results.chats.isNotEmpty) ...[
                    _sectionLabel('Chats'),
                    for (final hit in _results.chats)
                      ListTile(
                        leading: PrivetAvatar(
                          name: hit.title,
                          hue: hit.avatarHue ?? (hit.isGroup ? 90 : 160),
                          avatarUrl: hit.avatarUrl == null
                              ? null
                              : widget.state.api.absoluteMediaUrl(
                                  hit.avatarUrl,
                                ),
                        ),
                        title: Text(hit.title),
                        subtitle: Text(
                          hit.snippet?.trim().isNotEmpty == true
                              ? hit.snippet!
                              : (hit.peerHandle != null
                                    ? '@${hit.peerHandle}'
                                    : (hit.isGroup ? 'Group' : 'Chat')),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () async {
                          Navigator.pop(context);
                          await widget.state.openConversation(
                            hit.conversationId,
                          );
                        },
                      ),
                  ],
                  if (!_busy &&
                      _controller.text.trim().isNotEmpty &&
                      _results.chats.isEmpty &&
                      _results.people.isEmpty)
                    Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        'No results',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: PrivetTheme.mist),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 16, 12, 4),
    child: Text(
      label,
      style: GoogleFonts.syne(
        fontWeight: FontWeight.w700,
        color: PrivetTheme.signal,
        fontSize: 13,
      ),
    ),
  );
}

class ConversationPane extends StatefulWidget {
  const ConversationPane({
    super.key,
    required this.state,
    this.showBack = false,
  });

  final PrivetState state;
  final bool showBack;

  @override
  State<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends State<ConversationPane>
    with SingleTickerProviderStateMixin {
  final _controller = ComposerAutocorrectController();
  final _composerFieldKey = GlobalKey();
  final _composerFocus = FocusNode();
  final _scroll = ScrollController();
  final _recorder = AudioRecorder();
  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  final _messageKeys = <String, GlobalKey>{};

  /// message.id → stable entrance id (ack rows point at the optimistic
  /// clientId so [MessageEntrance] does not restart mid-flight).
  final _entranceCanon = <String, String>{};
  String? _entranceChatId;

  /// Last frame's message ids — detect optimistic→ack swaps.
  Set<String> _prevEntranceIds = {};

  final _composerHasContent = ValueNotifier<bool>(false);
  final _draftDebounce = Debouncer(const Duration(milliseconds: 400));
  OverlayEntry? _composerCtxMenu;
  OverlayEntry? _spellingMenu;
  OverlayEntry? _composerFormatBar;
  bool _showEmoji = false;
  bool _recording = false;

  /// Ctrl/Cmd+V is delivered twice: this pane's hardware handler and the
  /// focused field's paste shortcut. Both read the clipboard asynchronously,
  /// so the slower one (rich HTML from Chrome / Google) appends a second copy.
  /// The first call wins until the paste key is released, which also drops
  /// key-repeat pastes.
  bool _composerPasteSuppressed = false;
  VoiceDraft? _draftVoice;
  /// Bumped on each new recording / discard so late STT results are ignored.
  int _voiceTranscriptGen = 0;
  Timer? _recordingTimer;
  Duration _recordingElapsed = Duration.zero;
  StreamSubscription<Amplitude>? _amplitudeSub;
  final List<double> _recordingLevels = [];
  bool _showJumpToBottom = false;
  bool _searchOpen = false;
  bool _searchBusy = false;
  List<_ChatSearchHit> _searchHits = [];
  int _searchMatchIndex = 0;
  Timer? _searchDebounce;

  /// Query that produced [_searchHits]. Highlighting uses this (not the live
  /// field text) so a pending debounce can never paint the new query with the
  /// old hit occurrence indexes.
  String _searchHitsQuery = '';

  /// Guards overlapping jump animations — a newer jump cancels the old one.
  int _scrollToSeq = 0;

  /// Message highlighted temporarily after tapping a reply quote.
  String? _focusedReplyId;
  Timer? _focusReplyTimer;
  final List<PickedBytes> _draftMedia = [];
  ChatMessage? _replyingTo;

  /// Own message currently being edited in the composer (no popup).
  ChatMessage? _editingMessage;

  /// Composer draft stashed while editing so Cancel restores it.
  String? _composerDraftBeforeEdit;
  List<ComposerSuggestion> _acSuggestions = [];
  int _acIndex = 0;
  int _acReplaceStart = 0;
  int _acReplaceEnd = 0;

  /// Greeting bar is fetching a draft (AI) or loading local pools.
  bool _greetingBusy = false;

  /// Bumps when a new greeting request starts (ignore stale responses).
  int _greetingGen = 0;

  /// Last style used for generate / regenerate (null until first tap).
  GreetingStyle? _lastGreetingStyle;

  /// Last philosopher for Philosophy regenerate (null = random again).
  String? _lastGreetingPhilosopher;

  /// Last joke category for Joke regenerate (null = random again).
  String? _lastGreetingJokeCategory;

  /// Last English mode for English regenerate (null = random again).
  String? _lastGreetingEnglishCategory;

  /// Style currently spinning (null when idle).
  GreetingStyle? _greetingBusyStyle;

  /// English trainer is checking the composer text before send.
  bool _trainerChecking = false;

  /// Sticky coach error / status — stays until the user taps X.
  TrainerNotice? _trainerNotice;

  /// User chose "Edit myself" — the next check is a retry of the same message.
  bool _trainerRetry = false;

  /// In-flight send — blocks double Enter from aborting the coach mid-check.
  bool _sendInFlight = false;

  /// Text to send after the review dialog (fixed / native), bypassing races
  /// with the composer controller.
  String? _trainerSendOverride;

  /// Last text seen for autocorrect — skip re-check on fade paint ticks.
  String _lastAutocorrectText = '';

  /// Selected snippet when replying to part of a message (quote preview).
  String? _replySnippet;
  ChatMediaFolderKind? _mediaFolder;
  bool _showTasks = false;
  int _tasksInitialTab = 0;

  /// Task to scroll to + highlight inside the Tasks pane (from tapping a
  /// task-change message). Cleared by ChatTaskPane once the reveal is done.
  String? _revealTaskId;
  String? _folderConversationId;
  String? _draftConversationId;
  int? _composerMediaAttachId;
  int? _composerTextAttachId;

  /// Optimistic until a real call/getUserMedia — never block chat open on
  /// enumerateDevices (Linux WebRTC ADM stall).
  MediaPermissionStatus _mediaPerms = const MediaPermissionStatus(
    hasMicrophone: true,
    hasCamera: true,
    micGranted: true,
    cameraGranted: true,
    canQuery: false,
    hasDisplayCapture: true,
  );

  @override
  void initState() {
    super.initState();
    _folderConversationId = widget.state.activeConversationId;
    _draftConversationId = widget.state.activeConversationId;
    _controller.attachTicker(this);
    _controller.addListener(_onComposerTextChanged);
    _controller.spellCheckEnabled = widget.state.autocorrectEnabled;
    widget.state.sessionTick.addListener(_onComposerSettingsChanged);
    _scroll.addListener(_onScrollForOlder);
    HardwareKeyboard.instance.addHandler(_onGlobalKey);
    widget.state.reopenChatTick.addListener(_onReopenChat);
    unawaited(
      ComposerAutocorrectDictionary.instance.ensureLoaded().then((_) {
        if (mounted) _controller.refreshSpelling();
      }),
    );
    _composerMediaAttachId = registerComposerMediaAttach(
      _onAnnotatedImageFromLightbox,
    );
    _composerTextAttachId = registerComposerTextAttach(_onSharedText);
    // Do NOT enumerateDevices / init WebRTC ADM on chat open — on Linux+NVIDIA
    // that stalls frame presentation for many seconds (isolate stays alive,
    // fps→0). Probe lazily when the user taps mic or call controls.
    listenMediaDeviceChanges(_refreshMediaPermissions);
    _restoreDraft();
    final surfaceId = widget.state.activeConversationId;
    if (surfaceId != null) widget.state.attachChatSurface(surfaceId);
    // Clicking a chat in the sidebar should drop you straight into the
    // composer so you can type immediately. Desktop/web only — on mobile this
    // would pop the keyboard for every chat you tap.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (PrivetTheme.isWide(context)) _composerFocus.requestFocus();
    });
  }

  /// Ctrl/Cmd+C copies the message-body selection (web CustomPaint has no
  /// native copy). Escape closes tasks / photos / files back to chat (same as
  /// the pane X / re-tapping the chat in the sidebar).
  /// Ctrl/Cmd+V while the composer is focused is owned by [PasteTextIntent]
  /// (see [_bindComposerPaste]). This handler only pastes when the composer
  /// is not focused, so the two paths cannot both insert.
  bool _onGlobalKey(KeyEvent event) {
    if (event is KeyUpEvent) {
      _releaseComposerPasteSuppression();
    }
    if (event is! KeyDownEvent) return false;

    final keys = HardwareKeyboard.instance;
    // Voice draft: Ctrl/Cmd+Enter → transcript only (same as the text chip).
    // Hardware handler so it still fires if focus quirks eat the FocusNode path.
    if (_draftVoice != null &&
        (keys.isControlPressed || keys.isMetaPressed) &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
      if (ModalRoute.of(context)?.isCurrent != true) return false;
      unawaited(_sendVoiceDraft(VoiceSendMode.textOnly));
      return true;
    }

    // Ctrl/Cmd+F — open the in-chat search and put the caret straight into the
    // field so the user can type the query immediately.
    if ((keys.isControlPressed || keys.isMetaPressed) &&
        event.logicalKey == LogicalKeyboardKey.keyF) {
      if (ModalRoute.of(context)?.isCurrent != true) return false;
      if (widget.state.activeConversationId == null) return false;
      _activateSearch(selectAll: true);
      return true;
    }

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (!_showTasks && _mediaFolder == null) return false;
      // Let dialogs / sheets / popup menus / lightboxes take Escape first.
      if (ModalRoute.of(context)?.isCurrent != true) return false;
      _onReopenChat();
      return true;
    }

    // Ctrl/Cmd+End → newest message (same as the down-arrow button).
    if ((keys.isControlPressed || keys.isMetaPressed) &&
        event.logicalKey == LogicalKeyboardKey.end) {
      if (ModalRoute.of(context)?.isCurrent != true) return false;
      _scrollToEnd();
      return true;
    }

    // Ctrl/Cmd+V — image / rich HTML / plain text via [_composerPaste].
    if ((keys.isControlPressed || keys.isMetaPressed) &&
        event.logicalKey == LogicalKeyboardKey.keyV) {
      if (ModalRoute.of(context)?.isCurrent != true) return false;
      if (widget.state.activeConversationId == null) return false;
      // Web: leave EditableText paste alone (in-app mirror / DOM paste).
      if (kIsWeb) return false;
      // Focused composer: the field shortcut inserts once. Pasting here too
      // races that read and duplicates the clipboard (common with Google HTML).
      if (_composerFocus.hasFocus) return false;
      unawaited(_composerPaste());
      return true;
    }

    // Mouse-drag select + mouseup outside often leaves an unfocused (inactive)
    // selection. Still honor Backspace/Delete against that range.
    final sel = _controller.selection;
    if (sel.isValid && !sel.isCollapsed) {
      final del =
          event.logicalKey == LogicalKeyboardKey.backspace ||
          event.logicalKey == LogicalKeyboardKey.delete;
      if (del) {
        final next = _controller.text.replaceRange(sel.start, sel.end, '');
        _controller.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: sel.start),
        );
        _composerFocus.requestFocus();
        widget.state.notifyTyping();
        return true;
      }
    }

    if (event.logicalKey != LogicalKeyboardKey.keyC) return false;
    if (!keys.isControlPressed && !keys.isMetaPressed) return false;
    // Let TextField handle its own range selection.
    if (_composerFocus.hasFocus) {
      if (sel.isValid && !sel.isCollapsed) return false;
    }
    return privetCopyActiveMessageSelection();
  }

  /// Keep composer focused after a drag-select that ends outside the field.
  void _ensureComposerSelectionFocus() {
    final sel = _controller.selection;
    if (!sel.isValid || sel.isCollapsed) return;
    if (!_composerFocus.hasFocus) {
      _composerFocus.requestFocus();
    }
  }

  /// Honest outside-tap handling: keep focus only while the composer itself
  /// has a range selection (drag ended outside the field). Otherwise unfocus
  /// so message-body select doesn't leave a blinking phantom caret, and so a
  /// later click can re-attach the web TextInput connection.
  void _onComposerTapOutside(PointerDownEvent event) {
    _dismissSpellingMenu();
    _dismissComposerFormatBar();
    final sel = _controller.selection;
    if (sel.isValid && !sel.isCollapsed) {
      _ensureComposerSelectionFocus();
      return;
    }
    _composerFocus.unfocus();
  }

  /// Keeps [_showEmoji] and [PrivetState.emojiPanelOpen] in sync for Android back.
  void _syncEmojiPanel(bool open) {
    _showEmoji = open;
    widget.state.setEmojiPanelOpen(open);
  }

  void _onComposerTap() {
    if (_showEmoji) {
      setState(() => _syncEmojiPanel(false));
    }
    if (!_composerFocus.hasFocus) {
      _composerFocus.requestFocus();
    }
    // Caret may have moved without a text change.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _syncComposerFormatBar();
        _refreshComposerAutocomplete();
      }
    });
  }

  void _dismissComposerCtxMenu() {
    _composerCtxMenu?.remove();
    _composerCtxMenu = null;
  }

  void _dismissComposerFormatBar() {
    _composerFormatBar?.remove();
    _composerFormatBar = null;
  }

  /// Shows the floating format bar whenever the composer has a range selection
  /// (and focus), hides it otherwise. Called on every controller change.
  void _syncComposerFormatBar() {
    final sel = _controller.selection;
    final hasSelection = sel.isValid && !sel.isCollapsed;
    if (!hasSelection || !_composerFocus.hasFocus) {
      _dismissComposerFormatBar();
      return;
    }
    if (_composerFormatBar != null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showComposerFormatBar();
    });
  }

  void _showComposerFormatBar() {
    _dismissComposerFormatBar();
    final overlay = Overlay.maybeOf(context);
    final fieldCtx = _composerFieldKey.currentContext;
    if (overlay == null || fieldCtx == null) return;
    final box = fieldCtx.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final origin = box.localToGlobal(Offset.zero);
    final media = MediaQuery.sizeOf(context);
    const barW = 236.0;
    const barH = 44.0;
    final left = (origin.dx + box.size.width / 2 - barW / 2).clamp(
      8.0,
      media.width - barW - 8,
    );
    final top = (origin.dy - barH - 8).clamp(8.0, media.height - barH - 8);

    _composerFormatBar = OverlayEntry(
      builder: (ctx) => Positioned(
        left: left,
        top: top,
        child: TextFieldTapRegion(
          child: _ComposerFormatBar(
            state: widget.state,
            controller: _controller,
            onBold: () => _applyComposerFormat(bold: true),
            onItalic: () => _applyComposerFormat(italic: true),
            onHighlight: (color) => _applyComposerFormat(background: color),
            onFont: (family) => _applyComposerFormat(fontFamily: family),
            onClear: _clearComposerFormat,
          ),
        ),
      ),
    );
    overlay.insert(_composerFormatBar!);
  }

  void _applyComposerFormat({
    bool? bold,
    bool? italic,
    Color? background,
    String? fontFamily,
  }) {
    final sel = _controller.selection;
    if (!sel.isValid || sel.isCollapsed) return;
    final text = _controller.text;
    final start = sel.start.clamp(0, text.length);
    final end = sel.end.clamp(0, text.length);
    if (end <= start) return;
    final desired = toggledFormatOverSelection(
      _controller.formatRuns,
      start,
      end,
      bold: bold,
      italic: italic,
      background: background,
      fontFamily: fontFamily,
    );
    final runs = applyFormatToSelection(
      _controller.formatRuns,
      start,
      end,
      desired,
    );
    _controller.setFormatRuns(runs);
    // Color picks: collapse the range so the new character color is visible
    // immediately (no leftover selection tint over the glyphs).
    if (background != null) {
      _controller.selection = TextSelection.collapsed(offset: end);
      _dismissComposerFormatBar();
    }
    _lastAutocorrectText = _controller.text;
    widget.state.notifyTyping();
  }

  void _clearComposerFormat() {
    final sel = _controller.selection;
    if (!sel.isValid || sel.isCollapsed) return;
    final text = _controller.text;
    final start = sel.start.clamp(0, text.length);
    final end = sel.end.clamp(0, text.length);
    if (end <= start) return;
    final runs = applyFormatToSelection(
      _controller.formatRuns,
      start,
      end,
      TextFormat.empty,
    );
    _controller.setFormatRuns(runs);
    _lastAutocorrectText = _controller.text;
    widget.state.notifyTyping();
  }

  /// Redacts a selected range inside an already-sent message (bold / italic /
  /// highlight). Re-serializes the body with the new format and edits it.
  Future<void> _applyMessageFormat(
    ChatMessage message,
    TextSelection selection,
    TextFormat desired,
  ) async {
    if (message.isDeleted || message.isCallHistory) return;
    final parsed = parseMarkup(message.body);
    final start = selection.start.clamp(0, parsed.plainText.length);
    final end = selection.end.clamp(0, parsed.plainText.length);
    if (end <= start) return;
    final runs = applyFormatToSelection(parsed.runs, start, end, desired);
    final next = serializeMarkup(parsed.plainText, runs);
    if (next == message.body) return;
    await widget.state.editMessage(message.id, next);
  }

  /// Try to read an image from the system clipboard and add it as a draft
  /// attachment. Falls back to text paste when no image is available.
  Future<void> _pasteImageFromSystemClipboard() async {
    try {
      final image = await readClipboardImage();
      if (image == null) {
        await _pasteFromSystemClipboard();
        return;
      }
      if (!mounted) return;
      setState(() {
        _draftMedia.add(image);
        _syncEmojiPanel(false);
      });
      _syncComposerHasContent();
      _composerFocus.requestFocus();
    } catch (_) {
      await _pasteFromSystemClipboard();
    }
  }

  Future<void> _pasteFromSystemClipboard() async {
    if (await _pasteRichHtmlFromClipboard()) return;
    final text = await AppClipboard.getText();
    if (text == null || text.isEmpty) return;
    insertTextIntoController(_controller, text);
    _composerFocus.requestFocus();
    widget.state.notifyTyping();
  }

  /// Prefer OS `text/html` when it carries real formatting (colors, lists,
  /// bold/italic, tables). Falls back to plain text when HTML is missing,
  /// plain-looking, or the conversion lost tab/column structure that
  /// `text/plain` still has (common for spreadsheet / browser table copies).
  Future<bool> _pasteRichHtmlFromClipboard() async {
    if (kIsWeb) return false;
    try {
      final html = await RemoteInput.getClipboardHtml();
      if (html == null || html.isEmpty) return false;
      if (!htmlClipboardLooksRich(html)) return false;
      final parsed = htmlToMarkup(html);
      if (parsed.plainText.isEmpty) return false;

      final plain = await AppClipboard.getText();
      if (plain != null &&
          plain.isNotEmpty &&
          htmlSelectionWasDoubled(plain, parsed.plainText)) {
        // Chrome sometimes serializes the same selection twice in text/html
        // (Google results do this). text/plain has the single copy.
        insertTextIntoController(_controller, plain);
        _composerFocus.requestFocus();
        widget.state.notifyTyping();
        return true;
      }
      if (plain != null &&
          plain.isNotEmpty &&
          plainTextLooksMoreStructured(plain, parsed.plainText)) {
        // Browser/OS plain TSV kept columns better — paste that instead.
        insertTextIntoController(_controller, plain);
        _composerFocus.requestFocus();
        widget.state.notifyTyping();
        return true;
      }

      _controller.insertParsedMarkup(parsed);
      _composerFocus.requestFocus();
      widget.state.notifyTyping();
      return true;
    } catch (_) {
      return false;
    }
  }

  bool get _pasteChordHeld {
    final keys = HardwareKeyboard.instance;
    return keys.isLogicalKeyPressed(LogicalKeyboardKey.keyV) ||
        keys.isLogicalKeyPressed(LogicalKeyboardKey.insert);
  }

  void _releaseComposerPasteSuppression() {
    if (!_pasteChordHeld) _composerPasteSuppressed = false;
  }

  /// Replaces the composer's default paste so images and rich HTML win, and
  /// so Ctrl/Cmd+V is not also inserted by [EditableText].
  Widget _bindComposerPaste(Widget child) {
    if (kIsWeb) return child;
    return Actions(
      actions: <Type, Action<Intent>>{
        PasteTextIntent: CallbackAction<PasteTextIntent>(
          onInvoke: (_) {
            unawaited(_composerPaste());
            return null;
          },
        ),
      },
      child: child,
    );
  }

  /// Paste into the composer. Web pastes from the in-app mirror only
  /// (clipboard.readText would trigger Chromium's permission bubble); native
  /// lets the OS clipboard decide — an image wins over text, then rich HTML,
  /// then plain text / in-app image fallbacks.
  Future<void> _composerPaste() async {
    if (_composerPasteSuppressed) return;
    _composerPasteSuppressed = true;
    final untilKeyUp = _pasteChordHeld;
    try {
      await _composerPasteImpl();
    } finally {
      if (!untilKeyUp || !_pasteChordHeld) {
        _composerPasteSuppressed = false;
      }
    }
  }

  Future<void> _composerPasteImpl() async {
    if (kIsWeb) {
      var text = AppClipboard.peek();
      if (text == null || text.isEmpty) {
        final selected = privetActiveMessageSelection;
        if (selected != null && selected.isNotEmpty) {
          AppClipboard.remember(selected);
          text = selected;
        }
      }
      if (text != null && text.isNotEmpty) {
        insertTextIntoController(_controller, text);
        _composerFocus.requestFocus();
        widget.state.notifyTyping();
      } else {
        await _pasteImageFromSystemClipboard();
      }
      _dismissComposerCtxMenu();
      return;
    }

    final image = await readOsClipboardImage();
    if (image != null) {
      if (!mounted) return;
      setState(() {
        _draftMedia.add(image);
        _syncEmojiPanel(false);
      });
      _syncComposerHasContent();
      _composerFocus.requestFocus();
      _dismissComposerCtxMenu();
      return;
    }
    if (await _pasteRichHtmlFromClipboard()) {
      _dismissComposerCtxMenu();
      return;
    }
    final text = await AppClipboard.getText();
    if (text != null && text.isNotEmpty) {
      insertTextIntoController(_controller, text);
      _composerFocus.requestFocus();
      widget.state.notifyTyping();
      _dismissComposerCtxMenu();
      return;
    }
    // In-app fallback: an image copied from a Privet message on a platform
    // without native image clipboard support (e.g. iOS).
    final appBytes = peekCopiedImage();
    if (appBytes != null) {
      if (!mounted) return;
      setState(() {
        _draftMedia.add(
          PickedBytes(
            bytes: appBytes,
            filename: 'paste-png-${DateTime.now().millisecondsSinceEpoch}.png',
            mimeType: 'image/png',
          ),
        );
        _syncEmojiPanel(false);
      });
      _syncComposerHasContent();
      _composerFocus.requestFocus();
    }
    _dismissComposerCtxMenu();
  }

  /// Mobile (Android/iOS) composer toolbar. Replaces the default platform
  /// toolbar's Paste with ours so an image on the system clipboard is attached
  /// as a draft instead of being silently dropped (the platform paste only
  /// inserts text). The SDK hides Paste when the clipboard has no *strings* —
  /// which is exactly the case right after copying an image — so our Paste is
  /// inserted unconditionally.
  Widget _composerContextMenu(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    final pasteItem = ContextMenuButtonItem(
      type: ContextMenuButtonType.paste,
      onPressed: () {
        editableTextState.hideToolbar();
        unawaited(_composerPaste());
      },
    );
    final items = <ContextMenuButtonItem>[];
    var pasteAdded = false;
    for (final item in editableTextState.contextMenuButtonItems) {
      if (item.type == ContextMenuButtonType.paste) {
        items.add(pasteItem);
        pasteAdded = true;
      } else if (!pasteAdded &&
          (item.type == ContextMenuButtonType.selectAll ||
              item.type == ContextMenuButtonType.lookUp ||
              item.type == ContextMenuButtonType.searchWeb ||
              item.type == ContextMenuButtonType.share)) {
        items.add(pasteItem);
        pasteAdded = true;
        items.add(item);
      } else {
        items.add(item);
      }
    }
    if (!pasteAdded) items.add(pasteItem);
    return TextFieldTapRegion(
      child: AdaptiveTextSelectionToolbar.buttonItems(
        anchors: editableTextState.contextMenuAnchors,
        buttonItems: items,
      ),
    );
  }

  void _dismissSpellingMenu() {
    _spellingMenu?.remove();
    _spellingMenu = null;
  }

  void _openComposerCtxMenu(Offset globalPos) {
    _dismissSpellingMenu();
    _dismissComposerCtxMenu();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _openComposerCtxMenuAt(globalPos);
    });
  }

  void _openComposerCtxMenuAt(Offset globalPos) {
    _dismissComposerCtxMenu();
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    final hasSelection =
        _controller.selection.isValid && !_controller.selection.isCollapsed;

    final media = MediaQuery.sizeOf(context);
    const menuW = 180.0;
    const menuH = 160.0;
    final left = globalPos.dx.clamp(8.0, media.width - menuW - 8);
    final top = globalPos.dy.clamp(8.0, media.height - menuH - 8);

    void paste() => unawaited(_composerPaste());

    void copy() {
      final sel = _controller.selection;
      if (sel.isValid && !sel.isCollapsed) {
        final text = sel.textInside(_controller.text);
        if (text.isNotEmpty) AppClipboard.setText(text);
      }
      _dismissComposerCtxMenu();
    }

    void cut() {
      final s = _controller.selection;
      if (s.isValid && !s.isCollapsed) {
        final t = s.textInside(_controller.text);
        if (t.isNotEmpty) AppClipboard.setText(t);
        final next = _controller.text.replaceRange(s.start, s.end, '');
        _controller.value = TextEditingValue(
          text: next,
          selection: TextSelection.collapsed(offset: s.start),
        );
        widget.state.notifyTyping();
      }
      _dismissComposerCtxMenu();
    }

    _composerCtxMenu = OverlayEntry(
      builder: (ctx) {
        return Stack(
          children: [
            Positioned.fill(
              child: Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) => _dismissComposerCtxMenu(),
              ),
            ),
            Positioned(
              left: left,
              top: top,
              child: TextFieldTapRegion(
                child: Material(
                  elevation: 8,
                  color: const Color(0xFF2C2C30),
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: SizedBox(
                    width: menuW,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (hasSelection)
                          _ComposerMenuItem(label: 'Cut', onPressed: cut),
                        if (hasSelection)
                          _ComposerMenuItem(label: 'Copy', onPressed: copy),
                        _ComposerMenuItem(label: 'Paste', onPressed: paste),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
    overlay.insert(_composerCtxMenu!);
  }

  void _openSpellingMenu(Offset globalPos, SpellIssue issue) {
    _dismissComposerCtxMenu();
    _dismissSpellingMenu();
    if (issue.suggestions.isEmpty) return;
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;

    final media = MediaQuery.sizeOf(context);
    const menuW = 200.0;
    final menuH = 36.0 + issue.suggestions.length * 40.0 + 8;
    final left = globalPos.dx.clamp(8.0, media.width - menuW - 8);
    final top = globalPos.dy.clamp(8.0, media.height - menuH - 8);

    void applySpell(String suggestion) {
      // Snapshot before any overlay teardown / web click-through.
      final snapshot = _controller.text;
      SpellIssue? live;
      for (final e in _controller.spellIssues) {
        if (e.start == issue.start && e.word == issue.word) {
          live = e;
          break;
        }
      }
      live ??=
          (snapshot.contains(issue.word) &&
              issue.start >= 0 &&
              issue.end <= snapshot.length &&
              snapshot.substring(issue.start, issue.end) == issue.word)
          ? issue
          : null;
      if (live == null) {
        _dismissSpellingMenu();
        return;
      }

      if (!_composerFocus.hasFocus) {
        _composerFocus.requestFocus();
      }
      var editable = _composerEditableState();

      // Flutter web: clicking the menu can wipe the DOM input under the
      // overlay. Put the draft back, then replace the typo.
      if (_controller.text != snapshot) {
        final restore = TextEditingValue(
          text: snapshot,
          selection: TextSelection.collapsed(offset: snapshot.length),
        );
        if (editable != null) {
          editable.userUpdateTextEditingValue(
            restore,
            SelectionChangedCause.toolbar,
          );
        } else {
          _controller.value = restore;
        }
        editable = _composerEditableState();
      }

      _controller.applySpellSuggestion(live, suggestion, editable: editable);
      _lastAutocorrectText = _controller.text;
      _controller.setHoveredSpellIssue(null);
      widget.state.notifyTyping();
      // Dismiss after this frame so the pointer event doesn't hit the field.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _dismissSpellingMenu();
      });
    }

    _spellingMenu = OverlayEntry(
      builder: (ctx) {
        return Stack(
          children: [
            Positioned.fill(
              child: Listener(
                // Opaque: on web, translucent lets the click reach the
                // composer under the overlay and wipe the draft.
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) => _dismissSpellingMenu(),
              ),
            ),
            Positioned(
              left: left,
              top: top,
              child: TextFieldTapRegion(
                child: Material(
                  elevation: 8,
                  color: const Color(0xFF2C2C30),
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: SizedBox(
                    width: menuW,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Padding(
                          padding: EdgeInsets.fromLTRB(16, 10, 16, 4),
                          child: Text(
                            'Spelling',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF9A9AA0),
                              letterSpacing: 0.3,
                            ),
                          ),
                        ),
                        for (final s in issue.suggestions)
                          _ComposerMenuItem(
                            label: s,
                            onPressed: () => applySpell(s),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
    overlay.insert(_spellingMenu!);
  }

  /// Flutter web needs [EditableTextState.userUpdateTextEditingValue] for
  /// reliable composer edits from overlays.
  EditableTextState? _composerEditableState() {
    final ctx = _composerFieldKey.currentContext;
    if (ctx == null) return null;
    EditableTextState? found;
    void walk(Element el) {
      if (found != null) return;
      if (el is StatefulElement && el.state is EditableTextState) {
        found = el.state as EditableTextState;
        return;
      }
      el.visitChildren(walk);
    }

    ctx.visitChildElements(walk);
    return found;
  }

  void _onComposerHover(PointerHoverEvent event) {
    final issue = spellIssueAtGlobal(
      fieldKey: _composerFieldKey,
      controller: _controller,
      globalPos: event.position,
    );
    _controller.setHoveredSpellIssue(issue);
  }

  SpellIssue? _spellClickArmed;

  void _onComposerPointerDown(PointerDownEvent event) {
    if (event.buttons == kSecondaryMouseButton) {
      _spellClickArmed = null;
      _dismissSpellingMenu();
      _controller.setHoveredSpellIssue(null);
      // Web suppresses Flutter's contextMenuBuilder, so we own the menu.
      // Desktop/mobile use _composerContextMenu (includes Select all) — do not
      // also open this overlay or two Cut/Copy/Paste menus stack.
      if (kIsWeb) _openComposerCtxMenu(event.position);
      return;
    }
    if (event.buttons != kPrimaryMouseButton) return;

    _dismissComposerCtxMenu();
    // Arm on down; open on up so the TextField (and web DOM input) finish
    // handling the click first — stacking overlays on the glyphs wiped drafts.
    final issue = spellIssueAtGlobal(
      fieldKey: _composerFieldKey,
      controller: _controller,
      globalPos: event.position,
    );
    if (issue != null && issue.suggestions.isNotEmpty) {
      _spellClickArmed = issue;
      _controller.setHoveredSpellIssue(issue);
    } else {
      _spellClickArmed = null;
      _dismissSpellingMenu();
      _controller.setHoveredSpellIssue(null);
    }
  }

  void _onComposerPointerUp(PointerUpEvent event) {
    _ensureComposerSelectionFocus();
    final armed = _spellClickArmed;
    _spellClickArmed = null;
    if (armed == null || armed.suggestions.isEmpty) return;
    // Still the same typo under the pointer?
    final again = spellIssueAtGlobal(
      fieldKey: _composerFieldKey,
      controller: _controller,
      globalPos: event.position,
    );
    if (again == null ||
        again.start != armed.start ||
        again.word != armed.word) {
      return;
    }
    if (_controller.text.isEmpty) return;
    _openSpellingMenu(event.position, again);
  }

  Widget _wrapComposerPointerLayer({required Widget child}) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        return MouseRegion(
          cursor: _controller.hoveredSpellIssue != null
              ? SystemMouseCursors.click
              : SystemMouseCursors.text,
          onHover: _onComposerHover,
          onExit: (_) {
            _spellClickArmed = null;
            if (_spellingMenu == null) {
              _controller.setHoveredSpellIssue(null);
            }
          },
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _onComposerPointerDown,
            onPointerUp: _onComposerPointerUp,
            onPointerCancel: (_) {
              _spellClickArmed = null;
              _ensureComposerSelectionFocus();
            },
            child: child,
          ),
        );
      },
    );
  }

  void _toggleEmoji() {
    if (_showEmoji) {
      setState(() => _syncEmojiPanel(false));
      // Restore the soft keyboard so the composer stays editable.
      _composerFocus.requestFocus();
      return;
    }
    // Keep the composer bar visible above the panel (WhatsApp-style). A modal
    // sheet used to cover the TextField so you couldn't see inserted emoji.
    _composerFocus.unfocus();
    setState(() => _syncEmojiPanel(true));
  }

  Widget _buildChatTitleColumn(PrivetState state, Conversation? chat) {
    final typing = state.typingUserId != null;
    final typingText = typing
        ? state.typingLabel(conversationId: chat?.id)
        : null;
    if (chat?.isGroup == true) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            chat?.title ?? 'Chat',
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
            style: GoogleFonts.syne(fontWeight: FontWeight.w700, fontSize: 18),
          ),
          Text(
            typingText ?? '${chat!.memberCount} members',
            overflow: TextOverflow.ellipsis,
            maxLines: 1,
            style: TextStyle(
              color: typing ? PrivetTheme.signal : PrivetTheme.mist,
              fontSize: 12,
              fontWeight: typing ? FontWeight.w600 : FontWeight.w400,
              fontStyle: typing ? FontStyle.italic : FontStyle.normal,
            ),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          chat?.peer?.displayName ?? chat?.title ?? 'Chat',
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
          style: GoogleFonts.syne(fontWeight: FontWeight.w700, fontSize: 18),
        ),
        Text(
          typingText ??
              [
                if (chat?.peer?.handle.isNotEmpty == true)
                  '@${chat!.peer!.handle}',
                if (chat?.peer != null) state.presenceLabel(chat!.peer!.id),
              ].whereType<String>().join(' · '),
          overflow: TextOverflow.ellipsis,
          maxLines: 1,
          style: TextStyle(
            color: typing
                ? PrivetTheme.signal
                : (chat?.peer?.handle.isNotEmpty == true
                      ? PrivetTheme.signal
                      : PrivetTheme.mist),
            fontSize: 12,
            fontWeight: FontWeight.w600,
            fontStyle: typing ? FontStyle.italic : FontStyle.normal,
          ),
        ),
      ],
    );
  }

  void _toggleSearch() {
    if (_searchOpen) {
      _closeSearch();
      return;
    }
    _activateSearch();
  }

  /// Opens the in-chat search panel and focuses its field (Ctrl/Cmd+F).
  void _activateSearch({bool selectAll = false}) {
    if (widget.state.activeConversationId == null) return;
    if (!_searchOpen) {
      setState(() => _searchOpen = true);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_searchOpen) return;
      _searchFocus.requestFocus();
      if (selectAll && _searchController.text.isNotEmpty) {
        _searchController.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _searchController.text.length,
        );
      }
    });
  }

  void _toggleMediaFolder() {
    setState(() {
      if (_mediaFolder != null) {
        _mediaFolder = null;
      } else {
        _showTasks = false;
        _mediaFolder = ChatMediaFolderKind.photos;
      }
    });
  }

  void _toggleTasks({int tab = 0}) {
    setState(() {
      _mediaFolder = null;
      if (_showTasks && _tasksInitialTab == tab) {
        _showTasks = false;
      } else {
        _tasksInitialTab = tab;
        _showTasks = true;
      }
    });
  }

  /// Tapping a task-change row in the chat opens the Tasks pane and reveals
  /// the affected task (scrolls to it, expands it, flashes it).
  void _openTaskFromEvent(ChatMessage m) {
    final payload = TaskEventPayload.tryParse(m.body);
    // Subtask events reveal the parent row so the subtask is in view once the
    // row expands.
    final target = payload?.parentId ?? payload?.taskId;
    if (target == null) return;
    setState(() {
      _mediaFolder = null;
      _tasksInitialTab = 0;
      _showTasks = true;
      _revealTaskId = target;
    });
  }

  Future<void> _showChatMoreSheet(PrivetState state, Conversation? chat) async {
    await showPrivetSheet<void>(
      context: context,
      backgroundColor: PrivetTheme.panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: PrivetTheme.line,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                ListTile(
                  leading: Icon(
                    Icons.screen_share_rounded,
                    color: _mediaPerms.screenReady
                        ? PrivetTheme.signal
                        : PrivetTheme.mist,
                  ),
                  title: const Text('Share screen'),
                  subtitle: Text(
                    _mediaPerms.canStartScreen
                        ? 'Capture display — no camera needed'
                        : 'Not supported in this browser',
                    style: TextStyle(color: PrivetTheme.mist, fontSize: 12),
                  ),
                  enabled: _mediaPerms.canStartScreen,
                  onTap: () {
                    Navigator.pop(ctx);
                    _startCall('screen');
                  },
                ),
                ListTile(
                  leading: Icon(Icons.mouse_rounded, color: PrivetTheme.signal),
                  title: const Text('Remote control'),
                  subtitle: Text(
                    'Ask to control their desktop — they must use the Privet app',
                    style: TextStyle(color: PrivetTheme.mist, fontSize: 12),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    _startCall('control');
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.folder_outlined,
                    color: PrivetTheme.signal,
                  ),
                  title: const Text('Shared media'),
                  onTap: () {
                    Navigator.pop(ctx);
                    _toggleMediaFolder();
                  },
                ),
                ListTile(
                  leading: Icon(
                    Icons.checklist_rtl_rounded,
                    color: _showTasks ? PrivetTheme.signal : PrivetTheme.mist,
                  ),
                  title: Text(_showTasks ? 'Hide tasks' : 'Tasks'),
                  subtitle: Text(() {
                    final board = state.taskBoardFor(
                      state.activeConversationId,
                    );
                    return board.isComplete
                        ? 'All done'
                        : '${board.doneCount}/${board.total} done';
                  }(), style: TextStyle(color: PrivetTheme.mist, fontSize: 12)),
                  onTap: () {
                    Navigator.pop(ctx);
                    _toggleTasks();
                  },
                ),
                if (chat?.isGroup == true)
                  ListTile(
                    leading: const Icon(Icons.group_rounded),
                    title: const Text('Manage members'),
                    onTap: () {
                      Navigator.pop(ctx);
                      _manageMembers();
                    },
                  ),
                if (chat != null && chat.isOwnedBy(state.user?.id))
                  ListTile(
                    leading: Icon(
                      Icons.delete_outline_rounded,
                      color: PrivetTheme.danger,
                    ),
                    title: Text(
                      'Delete group',
                      style: TextStyle(color: PrivetTheme.danger),
                    ),
                    onTap: () {
                      Navigator.pop(ctx);
                      _deleteGroup();
                    },
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Header center actions: pinned chips → Search → Tasks. Pinned reminders/tasks
  /// sit at the far left; folder, call, video, screen share, and remote control
  /// buttons follow this group in the desktop header row. The Tasks chip opens the
  /// task pane directly.
  List<Widget> _buildHeaderCenterActions(PrivetState state) {
    final convId = state.activeConversationId;
    if (convId == null) return const [];

    final board = state.taskBoardFor(convId);
    final tasksPinned = board.activeItems.any((t) => t.pinned);
    final reminders = state.remindersFor(convId).where((r) => !r.paid);
    final pinnedPayment = reminders
        .where((r) => r.isPayment && r.pinned)
        .firstOrNull;
    final pinnedReminder = reminders
        .where((r) => !r.isPayment && r.pinned)
        .firstOrNull;

    final chips = <Widget>[];

    if (pinnedPayment != null) {
      chips.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 0, 4, 0),
          child: ReminderHeaderChip(
            reminder: pinnedPayment,
            onTap: () => _toggleTasks(tab: 1),
            onUnpin: () => state.toggleReminderPin(pinnedPayment),
          ),
        ),
      );
    }

    if (pinnedReminder != null) {
      chips.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 0, 4, 0),
          child: ReminderHeaderChip(
            reminder: pinnedReminder,
            onTap: () => _toggleTasks(tab: 2),
            onUnpin: () => state.toggleReminderPin(pinnedReminder),
          ),
        ),
      );
    }

    if (tasksPinned) {
      final pinned = board.pinnedTask;
      chips.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(0, 0, 4, 0),
          child: TaskHeaderChip(
            board: board,
            pinnedTask: pinned,
            active: _showTasks && _tasksInitialTab == 0,
            onTap: () => _toggleTasks(tab: 0),
            onUnpin: () => state.unpinTasksFromHeader(convId),
          ),
        ),
      );
    }

    chips.add(
      _CallActionButton(
        tooltip: 'Search in chat',
        icon: _searchOpen ? Icons.search_off_rounded : Icons.search_rounded,
        active: true,
        enabled: true,
        onPressed: _toggleSearch,
      ),
    );

    // Tasks chip opens the task pane directly. Payments / reminders stay
    // reachable inside the task pane's ⋮ menu so tasks own the header.
    chips.add(_AddChipButton(onTap: () => _toggleTasks(tab: 0)));

    return chips;
  }

  List<Widget> _buildDesktopChatHeaderActions(
    PrivetState state,
    Conversation? chat,
  ) {
    return [
      ..._buildHeaderCenterActions(state),
      _CallActionButton(
        tooltip: 'Shared media',
        icon: Icons.folder_outlined,
        active: true,
        enabled: true,
        onPressed: _toggleMediaFolder,
      ),
      _CallActionButton(
        tooltip: _mediaPerms.canStartAudio
            ? (_mediaPerms.audioReady
                  ? 'Audio call'
                  : 'Allow microphone access to start audio calls')
            : 'No microphone detected — connect one to call',
        caution: !_mediaPerms.canStartAudio,
        icon: Icons.call_rounded,
        active: _mediaPerms.audioReady,
        enabled: _mediaPerms.canStartAudio,
        onPressed: () => _startCall('audio'),
      ),
      _CallActionButton(
        tooltip: !_mediaPerms.hasCamera
            ? 'No camera detected — connect one for video calls'
            : !_mediaPerms.hasMicrophone
            ? 'No microphone detected — needed for video calls'
            : _mediaPerms.videoReady
            ? 'Video call'
            : !_mediaPerms.cameraGranted
            ? 'Allow camera access to start video calls'
            : 'Allow microphone access to start video calls',
        caution: !_mediaPerms.hasCamera || !_mediaPerms.hasMicrophone,
        icon: Icons.videocam_rounded,
        active: _mediaPerms.videoReady,
        enabled: _mediaPerms.canStartVideo,
        onPressed: () => _startCall('video'),
      ),
      _CallActionButton(
        tooltip: _mediaPerms.canStartScreen
            ? 'Share screen (captures display — no camera needed)'
            : 'Screen share is not supported in this browser',
        icon: Icons.screen_share_rounded,
        active: _mediaPerms.screenReady,
        enabled: _mediaPerms.canStartScreen,
        onPressed: () => _startCall('screen'),
      ),
      _CallActionButton(
        tooltip:
            'Ask to control their desktop (they must use the Linux/Windows Privet app)',
        icon: Icons.mouse_rounded,
        active: true,
        enabled: true,
        onPressed: () => _startCall('control'),
      ),
      if (chat?.isGroup == true)
        _CallActionButton(
          tooltip: 'Manage members',
          icon: Icons.group_rounded,
          active: false,
          enabled: true,
          onPressed: _manageMembers,
        ),
      if (chat != null && chat.isOwnedBy(state.user?.id))
        _CallActionButton(
          tooltip: 'Delete group',
          icon: Icons.delete_outline_rounded,
          active: false,
          enabled: true,
          danger: true,
          onPressed: _deleteGroup,
        ),
    ];
  }

  /// Mobile: every primary action stays visible — no horizontal scroll.
  Widget _buildMobileChatHeader(PrivetState state, Conversation? chat) {
    return Row(
      children: [
        if (widget.showBack)
          IconButton(
            onPressed: state.clearActiveConversation,
            icon: const Icon(Icons.arrow_back_rounded),
          ),
        PrivetAvatar(
          name: chat?.title ?? 'Chat',
          hue: chat?.peer?.avatarHue ?? (chat?.isGroup == true ? 90 : 160),
          avatarUrl: chat?.peer?.avatarUrl == null
              ? null
              : state.api.absoluteMediaUrl(chat!.peer!.avatarUrl),
          online: chat?.peer != null && state.online.contains(chat!.peer!.id),
          size: 36,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: ListenableBuilder(
            listenable: state.typingTick,
            builder: (context, _) => _buildChatTitleColumn(state, chat),
          ),
        ),
        IconButton(
          tooltip: 'Search in chat',
          onPressed: _toggleSearch,
          icon: Icon(
            _searchOpen ? Icons.search_off_rounded : Icons.search_rounded,
          ),
        ),
        _CallActionButton(
          tooltip: _mediaPerms.canStartAudio
              ? (_mediaPerms.audioReady
                    ? 'Audio call'
                    : 'Allow microphone access to start audio calls')
              : 'No microphone detected — connect one to call',
          caution: !_mediaPerms.canStartAudio,
          icon: Icons.call_rounded,
          active: _mediaPerms.audioReady,
          enabled: _mediaPerms.canStartAudio,
          onPressed: () => _startCall('audio'),
        ),
        _CallActionButton(
          tooltip: !_mediaPerms.hasCamera
              ? 'No camera detected — connect one for video calls'
              : !_mediaPerms.hasMicrophone
              ? 'No microphone detected — needed for video calls'
              : _mediaPerms.videoReady
              ? 'Video call'
              : !_mediaPerms.cameraGranted
              ? 'Allow camera access to start video calls'
              : 'Allow microphone access to start video calls',
          caution: !_mediaPerms.hasCamera || !_mediaPerms.hasMicrophone,
          icon: Icons.videocam_rounded,
          active: _mediaPerms.videoReady,
          enabled: _mediaPerms.canStartVideo,
          onPressed: () => _startCall('video'),
        ),
        IconButton(
          tooltip: 'More',
          onPressed: () => _showChatMoreSheet(state, chat),
          icon: const Icon(Icons.more_vert_rounded),
        ),
      ],
    );
  }

  bool get _composerHasContentNow =>
      _controller.text.trim().isNotEmpty ||
      _draftMedia.isNotEmpty ||
      _draftVoice != null;

  /// Keep the in-app autocorrect/spelling layer and autocomplete popup in sync
  /// when the user flips the Composing toggles in Settings.
  void _onComposerSettingsChanged() {
    final autocorrect = widget.state.autocorrectEnabled;
    if (_controller.spellCheckEnabled != autocorrect) {
      _controller.spellCheckEnabled = autocorrect;
      _controller.refreshSpelling();
    }
    if (!widget.state.autocompleteEnabled) _clearComposerAutocomplete();
  }

  void _onComposerTextChanged() {
    if (_controller.isApplying) return;
    _syncComposerFormatBar();
    _syncComposerHasContent();
    _draftDebounce(_persistDraft);
    _controller.syncAfterEdit();
    _refreshComposerAutocomplete();
    final text = _controller.text;
    if (text != _lastAutocorrectText) {
      _dismissSpellingMenu();
    }
    if (text == _lastAutocorrectText) return;
    // Apply after this frame so Flutter web has a settled caret/selection.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _controller.isApplying) return;
      if (_controller.text != text) return; // newer edit superseded this
      _maybeApplyEmoticonExpand();
      if (!mounted || _controller.isApplying) return;
      _lastAutocorrectText = _controller.text;
      _maybeApplyAutocorrect();
    });
  }

  void _maybeApplyEmoticonExpand() {
    if (_controller.isApplying) return;
    // Parenthetical typeahead owns `(partial` tokens — don't fight it.
    if (_acSuggestions.isNotEmpty) return;

    final value = _controller.value;
    final text = value.text;
    final sel = value.selection;
    final int cursor;
    if (sel.isValid && sel.isCollapsed) {
      cursor = sel.baseOffset;
    } else if (text.isNotEmpty &&
        _looksLikeWordBoundary(text[text.length - 1])) {
      cursor = text.length;
    } else {
      return;
    }

    final expand = tryExpandEmoticonAtCursor(text, cursor);
    if (expand == null) return;

    _controller.applySilentReplacement(
      start: expand.replaceStart,
      end: expand.replaceEnd,
      replacement: expand.emoji,
      caretAfter: cursor,
    );
    _lastAutocorrectText = _controller.text;
    widget.state.notifyTyping();
  }

  void _maybeApplyAutocorrect() {
    if (!widget.state.autocorrectEnabled) return;
    if (_controller.isApplying) return;
    // Curated typos work immediately; frequency list loads in background.
    if (!ComposerAutocorrectDictionary.instance.isReady) {
      unawaited(
        ComposerAutocorrectDictionary.instance.ensureLoaded().then((_) {
          if (mounted) _maybeApplyAutocorrect();
        }),
      );
    }
    final value = _controller.value;
    final text = value.text;
    final sel = value.selection;
    // Flutter web sometimes reports an invalid selection right after a key.
    // If the buffer ends on a word boundary, treat the caret as at the end.
    final int cursor;
    if (sel.isValid && sel.isCollapsed) {
      cursor = sel.baseOffset;
    } else if (text.isNotEmpty &&
        _looksLikeWordBoundary(text[text.length - 1])) {
      cursor = text.length;
    } else {
      return;
    }
    // Emoticon / AI typeahead owns this token — don't fight it.
    if (_acSuggestions.isNotEmpty) return;
    final attempt = ComposerAutocorrectDictionary.instance.tryAutocorrect(
      text,
      cursor,
    );
    if (attempt == null) return;
    _controller.applyCorrection(attempt, caretAfter: cursor);
    _lastAutocorrectText = _controller.text;
    widget.state.notifyTyping();
  }

  bool _looksLikeWordBoundary(String ch) {
    return ch == ' ' ||
        ch == '\n' ||
        ch == '\t' ||
        ch == '.' ||
        ch == ',' ||
        ch == '!' ||
        ch == '?' ||
        ch == ';' ||
        ch == ':';
  }

  void _clearComposerAutocomplete() {
    if (_acSuggestions.isEmpty) return;
    setState(() {
      _acSuggestions = [];
      _acIndex = 0;
    });
  }

  void _refreshComposerAutocomplete() {
    if (!widget.state.autocompleteEnabled) {
      _clearComposerAutocomplete();
      return;
    }
    final value = _controller.value;
    final sel = value.selection;
    if (!sel.isValid || !sel.isCollapsed) {
      _clearComposerAutocomplete();
      return;
    }
    final match = matchComposerAutocomplete(
      value.text,
      sel.baseOffset,
      aiEnabled: widget.state.aiActive,
    );
    if (match == null || match.suggestions.isEmpty) {
      _clearComposerAutocomplete();
      return;
    }
    final same =
        _acSuggestions.length == match.suggestions.length &&
        _acReplaceStart == match.replaceStart &&
        _acReplaceEnd == match.replaceEnd &&
        _listEqualsSuggestions(_acSuggestions, match.suggestions);
    if (same) return;
    setState(() {
      _acSuggestions = match.suggestions;
      _acReplaceStart = match.replaceStart;
      _acReplaceEnd = match.replaceEnd;
      _acIndex = 0;
    });
  }

  bool _listEqualsSuggestions(
    List<ComposerSuggestion> a,
    List<ComposerSuggestion> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].label != b[i].label || a[i].insert != b[i].insert) {
        return false;
      }
    }
    return true;
  }

  void _acceptComposerAutocomplete([int? index]) {
    final i = index ?? _acIndex;
    if (i < 0 || i >= _acSuggestions.length) return;
    final suggestion = _acSuggestions[i];
    final text = _controller.text;
    final start = _acReplaceStart.clamp(0, text.length);
    final end = _acReplaceEnd.clamp(start, text.length);
    final next = text.replaceRange(start, end, suggestion.insert);
    final caret = start + suggestion.insert.length;
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: caret),
    );
    _composerFocus.requestFocus();
    widget.state.notifyTyping();
    // Listener refreshes / clears suggestions from the new text.
  }

  /// Insert a line break at the composer caret (Shift/Alt+Enter).
  void _insertComposerNewline() {
    final value = _controller.value;
    final sel = value.selection;
    final text = value.text;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;
    final next = text.replaceRange(start, end, '\n');
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + 1),
    );
    widget.state.notifyTyping();
  }

  /// Composer key handling: autocomplete, edit-last (↑), Backspace-undo, Enter-to-send.
  KeyEventResult _handleComposerKeyEvent(KeyEvent event) {
    if (_handleComposerAutocompleteKey(event)) {
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      if (_editingMessage != null) {
        _cancelEditMessage();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      if (_tryBeginEditLastOwnMessage()) {
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      if (_controller.tryUndoWithBackspace()) {
        _lastAutocorrectText = _controller.text;
        widget.state.notifyTyping();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    final keys = HardwareKeyboard.instance;
    // Ctrl/Cmd+B → bold, Ctrl/Cmd+I → italic on the composer selection.
    if (keys.isControlPressed || keys.isMetaPressed) {
      if (event.logicalKey == LogicalKeyboardKey.end) {
        _scrollToEnd();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyB) {
        _applyComposerFormat(bold: true);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.keyI) {
        _applyComposerFormat(italic: true);
        return KeyEventResult.handled;
      }
    }

    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;
    // Shift+Enter (macOS/Linux) and Alt+Enter (Windows) insert a newline.
    if (keys.isShiftPressed || keys.isAltPressed) {
      _insertComposerNewline();
      return KeyEventResult.handled;
    }
    if (_recording) return KeyEventResult.ignored;
    if (_editingMessage != null) {
      unawaited(_commitEditMessage());
      return KeyEventResult.handled;
    }
    // Voice draft: Ctrl/Cmd+Enter sends transcript only; plain Enter = both.
    if (_draftVoice != null &&
        (keys.isControlPressed || keys.isMetaPressed)) {
      unawaited(_sendVoiceDraft(VoiceSendMode.textOnly));
      return KeyEventResult.handled;
    }
    _send();
    return KeyEventResult.handled;
  }

  /// Handles Tab / arrows / Enter / Escape while the autocomplete popup is open.
  /// Returns true when the key was consumed.
  bool _handleComposerAutocompleteKey(KeyEvent event) {
    if (_acSuggestions.isEmpty) return false;
    if (event is! KeyDownEvent) return false;

    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      _clearComposerAutocomplete();
      return true;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      setState(() {
        _acIndex = (_acIndex + 1) % _acSuggestions.length;
      });
      return true;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      setState(() {
        _acIndex =
            (_acIndex - 1 + _acSuggestions.length) % _acSuggestions.length;
      });
      return true;
    }
    if (key == LogicalKeyboardKey.tab) {
      _acceptComposerAutocomplete();
      return true;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      final keys = HardwareKeyboard.instance;
      if (keys.isShiftPressed || keys.isAltPressed) return false;
      _acceptComposerAutocomplete();
      return true;
    }
    return false;
  }

  void _syncComposerHasContent() {
    final has = _composerHasContentNow;
    if (_composerHasContent.value != has) {
      _composerHasContent.value = has;
    }
  }

  Future<void> _restoreDraft() async {
    final id = widget.state.activeConversationId;
    if (id == null) return;
    final draft = await widget.state.loadDraft(id);
    if (!mounted || widget.state.activeConversationId != id) return;
    if (draft.isEmpty) return;
    _controller.removeListener(_onComposerTextChanged);
    _controller.loadMarkup(draft);
    _controller.addListener(_onComposerTextChanged);
    _composerHasContent.value = _composerHasContentNow;
    setState(() {});
  }

  void _persistDraft() {
    final id = _draftConversationId;
    if (id == null) return;
    // Don't overwrite the real draft with in-progress edit text.
    if (_editingMessage != null) return;
    widget.state.saveDraft(id, _controller.markupText);
  }

  @override
  void didUpdateWidget(covariant ConversationPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncFolderConversation();
  }

  void _syncFolderConversation() {
    final id = widget.state.activeConversationId;
    if (id != _folderConversationId) {
      _folderConversationId = id;
      _mediaFolder = null;
      _showTasks = false;
      _searchDebounce?.cancel();
      _searchOpen = false;
      _searchBusy = false;
      _searchHits = [];
      _searchMatchIndex = 0;
      _searchHitsQuery = '';
      _focusReplyTimer?.cancel();
      _focusedReplyId = null;
      _searchController.clear();
      _messageKeys.clear();
      _entranceCanon.clear();
      _entranceChatId = null;
      _prevEntranceIds = {};
      MessageEntrance.resetPlayed();
      _lastGreetingStyle = null;
      _lastGreetingPhilosopher = null;
      _lastGreetingJokeCategory = null;
      _lastGreetingEnglishCategory = null;
      _greetingBusyStyle = null;
      _greetingBusy = false;
      _greetingGen++;
    }
  }

  String _entranceIdFor(String messageId) =>
      _entranceCanon[messageId] ?? messageId;

  /// Keep entrance identity stable across optimistic→ack id swaps.
  void _syncMessageEntrance(String? chatId, List<ChatMessage> messages) {
    final currentIds = <String>{for (final m in messages) m.id};
    if (chatId != _entranceChatId) {
      _entranceChatId = chatId;
      _entranceCanon.clear();
      MessageEntrance.resetPlayed();
      // Everything already on screen is "played" so opening a chat does not
      // replay the transcript (age gate also skips old rows).
      MessageEntrance.markPlayed(currentIds);
      _prevEntranceIds = currentIds;
      return;
    }

    final removed = _prevEntranceIds.difference(currentIds);
    final added = currentIds.difference(_prevEntranceIds);
    if (removed.length == 1 && added.length == 1) {
      // Optimistic clientId → server id: keep one entrance identity.
      final oldId = removed.single;
      final newId = added.single;
      final canon = _entranceIdFor(oldId);
      _entranceCanon[newId] = canon;
      // Lookups by either id must hit the same GlobalKey / row.
      final key = _messageKeys[canon] ?? _messageKeys.remove(oldId);
      if (key != null) {
        _messageKeys[canon] = key;
        _messageKeys[newId] = key;
      }
    } else if (removed.isEmpty && added.length > 1) {
      // History / pagination catch-up — never flourish a batch insert.
      MessageEntrance.markPlayed(added.map(_entranceIdFor));
    }
    _prevEntranceIds = currentIds;
  }

  GlobalKey? _keyForMessage(String messageId) =>
      _messageKeys[_entranceIdFor(messageId)] ?? _messageKeys[messageId];

  /// The user tapped the already-active chat in the sidebar — close any open
  /// pane overlays (tasks / payments / reminders / shared media) and show the chat.
  void _onReopenChat() {
    if (!mounted) return;
    setState(() {
      _mediaFolder = null;
      _showTasks = false;
    });
    // Same-chat re-tap also drops you into the composer.
    if (PrivetTheme.isWide(context)) _composerFocus.requestFocus();
  }

  Future<void> _refreshMediaPermissions() async {
    final status = await queryMediaPermissions();
    if (!mounted) return;
    setState(() => _mediaPerms = status);
  }

  /// Lazy device probe — avoids WebRTC init on chat open (see initState).
  Future<void> _ensureMediaPermissions() async {
    if (!_mediaPerms.canQuery) {
      await _refreshMediaPermissions();
    }
  }

  bool get _voiceMicEnabled =>
      _draftVoice == null &&
      (_recording || !_mediaPerms.canQuery || _mediaPerms.canStartAudio);

  @override
  void dispose() {
    cancelMediaDeviceChanges();
    widget.state.setEmojiPanelOpen(false);
    widget.state.reopenChatTick.removeListener(_onReopenChat);
    final id = _draftConversationId;
    if (id != null) widget.state.detachChatSurface(id);
    _draftDebounce.flush(_persistDraft);
    HardwareKeyboard.instance.removeHandler(_onGlobalKey);
    _dismissComposerCtxMenu();
    _dismissSpellingMenu();
    _dismissComposerFormatBar();
    _controller.removeListener(_onComposerTextChanged);
    widget.state.sessionTick.removeListener(_onComposerSettingsChanged);
    _scroll.removeListener(_onScrollForOlder);
    _searchDebounce?.cancel();
    _focusReplyTimer?.cancel();
    unregisterComposerMediaAttach(_composerMediaAttachId);
    unregisterComposerTextAttach(_composerTextAttachId);
    _controller.dispose();
    _composerFocus.dispose();
    _scroll.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    _composerHasContent.dispose();
    _stopRecordingUi(clearLevels: true);
    _recorder.dispose();
    super.dispose();
  }

  void _onAnnotatedImageFromLightbox(PickedBytes file) {
    if (!mounted || widget.state.activeConversationId == null) return;
    _applyPickedFile(file);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _composerFocus.requestFocus();
    });
  }

  /// Stages OS-shared text into the composer ("share" → Privet → chat).
  /// [subject] (e.g. a browser tab title) is prefixed above the shared body.
  void _onSharedText(String text, {String? subject}) {
    if (!mounted) return;
    setState(() {
      final subjectLine = (subject != null && subject.trim().isNotEmpty)
          ? '$subject\n'
          : '';
      _draftVoice = null;
      _controller.loadMarkup(subjectLine + text);
      _syncEmojiPanel(false);
    });
    _syncComposerHasContent();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _composerFocus.requestFocus();
    });
  }

  void _onScrollForOlder() {
    if (!_scroll.hasClients) return;
    // reverse: true → pixels ~0 means pinned to the newest message.
    final shouldShowJump = _scroll.position.pixels > 400;
    if (shouldShowJump != _showJumpToBottom) {
      setState(() => _showJumpToBottom = shouldShowJump);
    }
    final id = widget.state.activeConversationId;
    if (id == null) return;
    if (_scroll.position.pixels >= _scroll.position.maxScrollExtent - 120) {
      unawaited(widget.state.loadOlderMessages(id));
    }
  }

  void _closeSearch() {
    _searchDebounce?.cancel();
    setState(() {
      _searchOpen = false;
      _searchBusy = false;
      _searchHits = [];
      _searchMatchIndex = 0;
      _searchHitsQuery = '';
      _searchController.clear();
    });
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 280), () {
      unawaited(_runChatSearch(value));
    });
  }

  Future<void> _runChatSearch(String raw) async {
    final chatId = widget.state.activeConversationId;
    final query = raw.trim();
    if (chatId == null) return;
    if (query.isEmpty) {
      if (!mounted) return;
      setState(() {
        _searchHits = [];
        _searchMatchIndex = 0;
        _searchHitsQuery = '';
        _searchBusy = false;
      });
      return;
    }
    setState(() => _searchBusy = true);
    try {
      final rows = await widget.state.searchInConversation(chatId, query);
      if (!mounted || widget.state.activeConversationId != chatId) return;
      if (_searchController.text.trim() != query) return;
      final hits = _expandChatSearchHits(rows, query);
      setState(() {
        _searchHits = hits;
        _searchMatchIndex = 0;
        _searchHitsQuery = hits.isEmpty ? '' : query;
        _searchBusy = false;
      });
      if (hits.isNotEmpty) {
        await _jumpToSearchMatch(0);
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _searchBusy = false);
    }
  }

  Future<void> _jumpToSearchMatch(int index) async {
    if (_searchHits.isEmpty) return;
    final safe = index.clamp(0, _searchHits.length - 1);
    final hit = _searchHits[safe];
    if (_searchMatchIndex != safe) {
      setState(() => _searchMatchIndex = safe);
    } else {
      setState(() {});
    }
    await _scrollToMessageId(hit.messageId);
  }

  /// Scrolls the reversed message list so [messageId] is visible and built.
  /// Used by search jumps and by tapping a reply quote.
  ///
  /// A reverse [ListView.builder] only mounts visible rows and its
  /// [ScrollPosition.maxScrollExtent] is an estimate for unbuilt rows, so a
  /// single fraction jump is unreliable. This walks toward the target using the
  /// real positions of currently-mounted neighbours (which tells us both the
  /// direction and the local row height), re-checking every frame until the
  /// target mounts. A newer jump cancels this one via [_scrollToSeq].
  Future<void> _scrollToMessageId(String messageId) async {
    final chatId = widget.state.activeConversationId;
    if (chatId == null) return;
    final seq = ++_scrollToSeq;

    bool loaded;
    try {
      loaded = await widget.state.ensureMessageLoaded(chatId, messageId);
    } catch (_) {
      return;
    }
    if (!mounted || seq != _scrollToSeq) return;
    if (widget.state.activeConversationId != chatId) return;
    if (!loaded) return;

    for (var attempt = 0; attempt < 80; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || seq != _scrollToSeq) return;
      if (!_scroll.hasClients) return;

      final messages =
          widget.state.messagesByChat[chatId] ?? const <ChatMessage>[];
      final dataIndex = messages.indexWhere((m) => m.id == messageId);
      if (dataIndex < 0) return;

      final keyCtx = _keyForMessage(messageId)?.currentContext;
      if (keyCtx != null && keyCtx.mounted) {
        await _revealMessageContext(messageId);
        return;
      }

      final pos = _scroll.position;
      // Find the mounted message whose cache index is closest to the target.
      final indexById = <String, int>{};
      for (var i = 0; i < messages.length; i++) {
        indexById[messages[i].id] = i;
      }
      int? nearestIndex;
      for (final entry in _messageKeys.entries) {
        final ctx = entry.value.currentContext;
        if (ctx == null || !ctx.mounted) continue;
        final idx = indexById[entry.key];
        if (idx == null) continue;
        if (nearestIndex == null ||
            (idx - dataIndex).abs() < (nearestIndex - dataIndex).abs()) {
          nearestIndex = idx;
        }
      }

      final double target;
      if (nearestIndex != null && nearestIndex != dataIndex) {
        // messages are oldest→newest; reverse list puts newer at smaller
        // scroll offsets. delta > 0 → the target is newer, scroll down.
        final perRow = _estimatedRowExtent(pos, messages.length);
        final delta = dataIndex - nearestIndex;
        final distance = (delta.abs() * perRow).clamp(
          perRow,
          math.max(perRow, pos.viewportDimension * 8),
        );
        target = delta > 0 ? pos.pixels - distance : pos.pixels + distance;
      } else {
        // Nothing mounted (first frame): fall back to a fraction jump.
        final denom = messages.length <= 1
            ? 1.0
            : (messages.length - 1).toDouble();
        final builderIndex = messages.length - 1 - dataIndex;
        target = pos.maxScrollExtent * builderIndex / denom;
      }
      final clamped = target.clamp(0.0, pos.maxScrollExtent);
      if ((clamped - pos.pixels).abs() < 1) {
        // Already at the estimated offset but the row still hasn't mounted —
        // give the list a frame to build instead of spinning on the same pixel.
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || seq != _scrollToSeq) return;
        continue;
      }
      pos.jumpTo(clamped);
    }
  }

  /// Average row height, preferring the list's own layout estimate.
  double _estimatedRowExtent(ScrollPosition pos, int count) {
    if (count <= 1) return 96;
    final max = pos.maxScrollExtent;
    final avg = max > 0 ? max / (count - 1) : 0.0;
    if (!avg.isFinite || avg <= 0) return 96;
    return avg.clamp(32.0, 320.0);
  }

  /// Fine-scrolls an already-mounted message row into a comfortable position.
  /// Two passes because bubbles grow after media/decode settles.
  Future<void> _revealMessageContext(String messageId) async {
    for (var pass = 0; pass < 2; pass++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !_scroll.hasClients) return;
      final ctx = _keyForMessage(messageId)?.currentContext;
      if (ctx == null || !ctx.mounted) return;
      final renderObject = ctx.findRenderObject();
      if (renderObject == null) return;
      await _scroll.position.ensureVisible(
        renderObject,
        alignment: 0.4,
        duration: pass == 0
            ? Duration.zero
            : privetAnim(const Duration(milliseconds: 180)),
        curve: Curves.easeOutCubic,
      );
    }
  }

  /// Tapping a reply quote: jump to the replied-to message and highlight it
  /// briefly, same visual as a search jump.
  void _focusReply(String messageId) {
    if (messageId.isEmpty) return;
    _focusReplyTimer?.cancel();
    setState(() => _focusedReplyId = messageId);
    unawaited(_scrollToMessageId(messageId));
    _focusReplyTimer = Timer(const Duration(milliseconds: 2800), () {
      if (!mounted) return;
      setState(() => _focusedReplyId = null);
    });
  }

  void _searchStep(int delta) {
    if (_searchHits.isEmpty) return;
    final next = _searchMatchIndex + delta;
    if (next < 0 || next >= _searchHits.length) return;
    unawaited(_jumpToSearchMatch(next));
  }

  /// Hits are newest-first. ↑ walks up to older matches, ↓ walks down to newer
  /// ones — matching how the chat itself moves on screen (newest at the
  /// bottom). This used to be inverted on Linux/Android/web.
  int get _searchArrowUpDelta => 1;

  int get _searchArrowDownDelta => -1;

  bool _canSearchStep(int delta) {
    if (_searchHits.isEmpty) return false;
    final next = _searchMatchIndex + delta;
    return next >= 0 && next < _searchHits.length;
  }

  _ChatSearchHit? get _currentSearchHit =>
      _searchHits.isEmpty ? null : _searchHits[_searchMatchIndex];

  Widget _searchHitLabel() {
    final hit = _currentSearchHit;
    final count = _searchHits.isEmpty
        ? '0'
        : '${_searchMatchIndex + 1}/${_searchHits.length}';
    final date = hit == null ? '' : ' · ${_dayLabel(hit.createdAt)}';
    return Text(
      '$count$date',
      style: GoogleFonts.ibmPlexSans(
        fontSize: 12,
        color: PrivetTheme.mist,
      ),
    );
  }

  Conversation? get _chat {
    final id = widget.state.activeConversationId;
    if (id == null) return null;
    for (final c in widget.state.conversations) {
      if (c.id == id) return c;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final compact = PrivetTheme.isCompact(context);
    _syncFolderConversation();
    final chat = _chat;
    final messages = state.messagesByChat[state.activeConversationId] ?? [];
    _syncMessageEntrance(state.activeConversationId, messages);
    final mediaBase = state.api.baseUrl;
    final taskMessageIds = <String>{
      for (final t in state.tasksFor(state.activeConversationId))
        if (t.messageId != null && t.messageId!.isNotEmpty) t.messageId!,
    };
    final desktopActions = _buildDesktopChatHeaderActions(state, chat);

    return PopScope(
      canPop: !_showEmoji,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_showEmoji) {
          setState(() => _syncEmojiPanel(false));
        }
      },
      child: ColoredBox(
        color: PrivetTheme.panel,
        child: Column(
          children: [
            SafeArea(
              bottom: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      compact ? 2 : 8,
                      compact ? 4 : 8,
                      compact ? 2 : 8,
                      compact ? 4 : 8,
                    ),
                    child: compact
                        ? _buildMobileChatHeader(state, chat)
                        : Row(
                            children: [
                              if (widget.showBack)
                                IconButton(
                                  onPressed: state.clearActiveConversation,
                                  icon: const Icon(Icons.arrow_back_rounded),
                                ),
                              PrivetAvatar(
                                name: chat?.title ?? 'Chat',
                                hue:
                                    chat?.peer?.avatarHue ??
                                    (chat?.isGroup == true ? 90 : 160),
                                avatarUrl: chat?.peer?.avatarUrl == null
                                    ? null
                                    : state.api.absoluteMediaUrl(
                                        chat!.peer!.avatarUrl,
                                      ),
                                online:
                                    chat?.peer != null &&
                                    state.online.contains(chat!.peer!.id),
                              ),
                              const SizedBox(width: 12),
                              ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxWidth: 200,
                                ),
                                child: ListenableBuilder(
                                  listenable: state.typingTick,
                                  builder: (context, _) =>
                                      _buildChatTitleColumn(state, chat),
                                ),
                              ),
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: SingleChildScrollView(
                                    scrollDirection: Axis.horizontal,
                                    child: Row(children: desktopActions),
                                  ),
                                ),
                              ),
                            ],
                          ),
                  ),
                  if (PrivetTheme.accentStyle == AccentStyle.tape ||
                      PrivetTheme.accentStyle == AccentStyle.larva)
                    const AccentSplitLine(axis: Axis.horizontal)
                  else
                    Container(height: 1, color: PrivetTheme.line),
                ],
              ),
            ),
            if (_searchOpen)
              Container(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: PrivetTheme.line)),
                ),
                child: compact
                    ? Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: _searchController,
                            focusNode: _searchFocus,
                            style: GoogleFonts.ibmPlexSans(fontSize: 14),
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: 'Search messages in this chat…',
                              prefixIcon: const Icon(
                                Icons.search_rounded,
                                size: 20,
                              ),
                              suffixIcon: _searchBusy
                                  ? const Padding(
                                      padding: EdgeInsets.all(12),
                                      child: SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                    )
                                  : (_searchController.text.isEmpty
                                        ? null
                                        : IconButton(
                                            icon: const Icon(
                                              Icons.clear_rounded,
                                            ),
                                            onPressed: () {
                                              _searchController.clear();
                                              _onSearchChanged('');
                                              setState(() {});
                                            },
                                          )),
                              filled: true,
                              fillColor: PrivetTheme.panelElevated,
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(10),
                                borderSide: BorderSide(color: PrivetTheme.line),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 10,
                              ),
                            ),
                            onChanged: (v) {
                              setState(() {});
                              _onSearchChanged(v);
                            },
                          ),
                          if (_searchHits.isNotEmpty)
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                _searchHitLabel(),
                                IconButton(
                                  tooltip: 'Previous match',
                                  onPressed: _canSearchStep(_searchArrowUpDelta)
                                      ? () => _searchStep(_searchArrowUpDelta)
                                      : null,
                                  icon: const Icon(
                                    Icons.keyboard_arrow_up_rounded,
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Next match',
                                  onPressed:
                                      _canSearchStep(_searchArrowDownDelta)
                                      ? () =>
                                            _searchStep(_searchArrowDownDelta)
                                      : null,
                                  icon: const Icon(
                                    Icons.keyboard_arrow_down_rounded,
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Close search',
                                  onPressed: _closeSearch,
                                  icon: const Icon(Icons.close_rounded),
                                ),
                              ],
                            )
                          else
                            Align(
                              alignment: Alignment.centerRight,
                              child: IconButton(
                                tooltip: 'Close search',
                                onPressed: _closeSearch,
                                icon: const Icon(Icons.close_rounded),
                              ),
                            ),
                        ],
                      )
                    : Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _searchController,
                              focusNode: _searchFocus,
                              style: GoogleFonts.ibmPlexSans(fontSize: 14),
                              decoration: InputDecoration(
                                isDense: true,
                                hintText: 'Search messages in this chat…',
                                prefixIcon: const Icon(
                                  Icons.search_rounded,
                                  size: 20,
                                ),
                                suffixIcon: _searchBusy
                                    ? const Padding(
                                        padding: EdgeInsets.all(12),
                                        child: SizedBox(
                                          width: 16,
                                          height: 16,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        ),
                                      )
                                    : (_searchController.text.isEmpty
                                          ? null
                                          : IconButton(
                                              icon: const Icon(
                                                Icons.clear_rounded,
                                              ),
                                              onPressed: () {
                                                _searchController.clear();
                                                _onSearchChanged('');
                                                setState(() {});
                                              },
                                            )),
                                filled: true,
                                fillColor: PrivetTheme.panelElevated,
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: BorderSide(
                                    color: PrivetTheme.line,
                                  ),
                                ),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 10,
                                ),
                              ),
                              onChanged: (v) {
                                setState(() {});
                                _onSearchChanged(v);
                              },
                            ),
                          ),
                          if (_searchHits.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            _searchHitLabel(),
                            IconButton(
                              tooltip: 'Previous match',
                              onPressed: _canSearchStep(_searchArrowUpDelta)
                                  ? () => _searchStep(_searchArrowUpDelta)
                                  : null,
                              icon: const Icon(Icons.keyboard_arrow_up_rounded),
                            ),
                            IconButton(
                              tooltip: 'Next match',
                              onPressed: _canSearchStep(_searchArrowDownDelta)
                                  ? () => _searchStep(_searchArrowDownDelta)
                                  : null,
                              icon: const Icon(
                                Icons.keyboard_arrow_down_rounded,
                              ),
                            ),
                          ],
                          IconButton(
                            tooltip: 'Close search',
                            onPressed: _closeSearch,
                            icon: const Icon(Icons.close_rounded),
                          ),
                        ],
                      ),
              ),
            if (_mediaFolder != null)
              Expanded(
                child: ChatMediaFolderPane(
                  folder: _mediaFolder!,
                  messages: messages,
                  mediaBase: mediaBase,
                  conversationId: state.activeConversationId ?? '',
                  api: state.api,
                  tasks: [
                    ...state.tasksFor(state.activeConversationId),
                    ...state.taskHistoryFor(state.activeConversationId),
                  ],
                  onClose: () => setState(() => _mediaFolder = null),
                  onSelectFolder: (kind) => setState(() {
                    _showTasks = false;
                    _mediaFolder = kind;
                  }),
                ),
              )
            else if (_showTasks && state.activeConversationId != null)
              Expanded(
                child: ChatTaskPane(
                  key: ValueKey(
                    '${state.activeConversationId}-$_tasksInitialTab',
                  ),
                  state: state,
                  conversationId: state.activeConversationId!,
                  mediaBase: mediaBase,
                  initialTab: _tasksInitialTab,
                  onClose: () => setState(() => _showTasks = false),
                  revealTaskId: _revealTaskId,
                  onRevealDone: () {
                    if (mounted) setState(() => _revealTaskId = null);
                  },
                ),
              )
            else ...[
              Expanded(
                child: Stack(
                  children: [
                    ChatWallpaperLayer(
                      wallpaperId: state.chatWallpaperId,
                      customBytes: state.chatWallpaperCustomBytes,
                    ),
                    Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerUp: (_) {
                        // Text body claims the pointer on down (child runs first).
                        // Do not clear selection for those gestures — that was wiping
                        // the Copy/Reply/Forward bar immediately after every drag.
                        if (privetMessageSelectionDragging) return;
                        if (privetMessageBodyClaimedPointer) {
                          privetMessageBodyClaimedPointer = false;
                          return;
                        }
                        privetClearMessageSelection();
                      },
                      onPointerCancel: (_) {
                        privetMessageBodyClaimedPointer = false;
                      },
                      child: ListView.builder(
                        controller: _scroll,
                        reverse: true,
                        // Prefetch a bit more off-screen so fling scroll stays
                        // smooth when message bubbles are image-heavy.
                        scrollCacheExtent: const ScrollCacheExtent.pixels(900),
                        addAutomaticKeepAlives: false,
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                        itemCount:
                            messages.length +
                            ((state.activeConversationId != null &&
                                    state.loadingOlder.contains(
                                      state.activeConversationId,
                                    ))
                                ? 1
                                : 0),
                        itemBuilder: (context, i) {
                          final loadingOlder =
                              state.activeConversationId != null &&
                              state.loadingOlder.contains(
                                state.activeConversationId,
                              );
                          if (loadingOlder && i == messages.length) {
                            return const Padding(
                              padding: EdgeInsets.symmetric(vertical: 12),
                              child: Center(
                                child: SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                              ),
                            );
                          }
                          // reverse: true → index 0 is newest (bottom); open lands on last message
                          final actualIndex = messages.length - 1 - i;
                          final m = messages[actualIndex];
                          final mine = m.sender.id == state.user?.id;
                          // Row identity must stay on the entrance/canon id so an
                          // optimistic→ack id swap does not remount the bubble
                          // (that remount was the send jerk).
                          final entranceId = _entranceIdFor(m.id);
                          final key = _messageKeys.putIfAbsent(
                            entranceId,
                            GlobalKey.new,
                          );
                          _messageKeys[m.id] = key;
                          final searchHit = _currentSearchHit;
                          final highlighted =
                              (searchHit != null && searchHit.messageId == m.id) ||
                              _focusedReplyId == m.id;
                          // Day separator sits above the first message of each day.
                          final showDaySeparator =
                              actualIndex == 0 ||
                              !_sameDay(
                                messages[actualIndex - 1].createdAt,
                                m.createdAt,
                              );
                          // Task-change rows are system notes: no reply/forward/
                          // react/edit — same treatment as call-history chips.
                          final isSystemNote = m.isCallHistory || m.isTaskEvent;
                          final bubble = MessageBubble(
                            message: m,
                            mine: mine,
                            mediaBase: mediaBase,
                            selfId: state.user?.id,
                            showSender: true,
                            highlighted: highlighted,
                            searchQuery: searchHit != null &&
                                    searchHit.messageId == m.id
                                ? _searchHitsQuery
                                : '',
                            searchOccurrence: searchHit != null &&
                                    searchHit.messageId == m.id
                                ? searchHit.occurrence
                                : null,
                            fontScale: state.chatFontSize / 15.0,
                            // Accent themes can force a chat face (hacker → Cousine).
                            // Otherwise my font applies only to my own messages.
                            defaultFontFamily:
                                PrivetTheme.accentMessageFontFamily ??
                                (mine ? state.chatFontFamily : ''),
                            onSetDefaultFont: state.setChatFontFamily,
                            readByPeer:
                                mine &&
                                (chat?.isReadByPeer(
                                      m,
                                      selfId: state.user?.id,
                                    ) ??
                                    false),
                            seenByLabel: mine && chat?.isGroup == true
                                ? _seenByShort(chat!, m, state)
                                : null,
                            addedToTask: taskMessageIds.contains(m.id),
                            onTaskEventTap: m.isTaskEvent
                                ? () => _openTaskFromEvent(m)
                                : null,
                            onReply: isSystemNote
                                ? null
                                : (msg, {selectedText}) {
                                    final snippet =
                                        (selectedText != null &&
                                            selectedText.trim().isNotEmpty)
                                        ? selectedText.trim()
                                        : null;
                                    setState(() {
                                      _replyingTo = msg;
                                      _replySnippet = snippet;
                                      _syncEmojiPanel(false);
                                    });
                                    // Selection belongs only in the reply bar, not the draft.
                                    if (snippet != null) {
                                      _controller.clear();
                                    }
                                    WidgetsBinding.instance
                                        .addPostFrameCallback((_) {
                                          if (mounted) {
                                            _composerFocus.requestFocus();
                                          }
                                        });
                                  },
                            onForward: isSystemNote
                                ? null
                                : (msg, {selectedText}) =>
                                      _forwardMessage(context, msg),
                            onSeenBy: chat?.isGroup == true
                                ? (msg) => _showSeenBy(context, chat!, msg)
                                : null,
                            onReact: isSystemNote
                                ? null
                                : (msg, emoji) =>
                                      state.toggleReaction(msg.id, emoji),
                            onAddToTask: isSystemNote
                                ? null
                                : (msg) async {
                                    await state.addMessageToTask(msg);
                                    if (!mounted) return;
                                    setState(() {
                                      _mediaFolder = null;
                                      _showTasks = true;
                                    });
                                  },
                            onOpenTasks: () => setState(() {
                              _mediaFolder = null;
                              _showTasks = true;
                            }),
                            aiActive: state.aiActive,
                            onAskAi: isSystemNote
                                ? null
                                : (msg) => _askAiAboutMessage(context, msg),
                            onEdit: mine && !isSystemNote
                                ? (msg) => _editMessage(msg)
                                : null,
                            onFormatMessage: mine && !isSystemNote
                                ? (sel, fmt) => _applyMessageFormat(m, sel, fmt)
                                : null,
                            onDelete: mine
                                ? (msg) => _deleteMessage(msg)
                                : null,
                            onReplyTap: (reply) => _focusReply(reply.id),
                          );
                          final entrance = MessageEntrance(
                            id: entranceId,
                            mine: mine,
                            createdAt: m.createdAt,
                            style: state.messageEntranceStyle,
                            child: bubble,
                          );
                          return KeyedSubtree(
                            key: ValueKey('row-$entranceId'),
                            child: KeyedSubtree(
                              key: key,
                              child: RepaintBoundary(
                                child: showDaySeparator
                                    ? Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          _DaySeparator(
                                            label: _dayLabel(m.createdAt),
                                          ),
                                          entrance,
                                        ],
                                      )
                                    : entrance,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                    // "is typing" bubble pinned to the bottom of the message
                    // area. Overlaid (not in the Column flow) so its appearance
                    // and disappearance never shift the visible messages up/down.
                    // IgnorePointer lets taps/scroll still reach the message
                    // behind it; the bubble's own padding keeps its margins.
                    ListenableBuilder(
                      listenable: state.typingTick,
                      builder: (context, _) {
                        if (state.typingUserId == null) {
                          return const SizedBox.shrink();
                        }
                        return Positioned(
                          left: 0,
                          bottom: 0,
                          child: IgnorePointer(
                            child: TypingIndicatorBubble(
                              label: chat?.isGroup == true
                                  ? state.typingLabel(conversationId: chat?.id)
                                  : null,
                            ),
                          ),
                        );
                      },
                    ),
                    // Ctrl+scroll zooms the message font. Above the list so
                    // it wins the pointer-signal resolver, but *under* the
                    // jump-to-latest button — a full-screen translucent
                    // Listener on top eats mouse clicks on older Windows
                    // (DPI / embedding hit-test bugs).
                    Positioned.fill(
                      child: Listener(
                        behavior: HitTestBehavior.translucent,
                        onPointerSignal: (e) {
                          if (!HardwareKeyboard.instance.isControlPressed) {
                            return;
                          }
                          final double dy;
                          if (e is PointerScrollEvent) {
                            dy = e.scrollDelta.dy;
                          } else if (e is PointerScaleEvent) {
                            // Web: scale = exp(-deltaY / 200) → undo that map so
                            // both platforms share the same step logic.
                            dy = -200 * math.log(e.scale);
                          } else {
                            return;
                          }
                          if (dy == 0) return;
                          final step = dy < 0 ? 0.5 : -0.5;
                          GestureBinding.instance.pointerSignalResolver
                              .register(
                                e,
                                (_) => unawaited(
                                  state.setChatFontSize(
                                    state.chatFontSize + step,
                                  ),
                                ),
                              );
                        },
                      ),
                    ),
                    Positioned(
                      right: 16,
                      bottom: 16,
                      child: RepaintBoundary(
                        child: AnimatedSlide(
                          duration: privetAnim(
                            const Duration(milliseconds: 180),
                          ),
                          offset: _showJumpToBottom
                              ? Offset.zero
                              : const Offset(0, 1.5),
                          child: AnimatedOpacity(
                            duration: privetAnim(
                              const Duration(milliseconds: 180),
                            ),
                            opacity: _showJumpToBottom ? 1 : 0,
                            child: IgnorePointer(
                              ignoring: !_showJumpToBottom,
                              child: Tooltip(
                                message: 'Jump to latest (Ctrl+End)',
                                child: Material(
                                  color: PrivetTheme.panelElevated,
                                  shape: CircleBorder(
                                    side: BorderSide(color: PrivetTheme.line),
                                  ),
                                  elevation: privetElevation(3),
                                  // Listener/onPointerDown, not InkWell onTap:
                                  // mouse tap slop is ~1px, and old Windows +
                                  // DPI scaling often cancels the tap.
                                  child: Listener(
                                    behavior: HitTestBehavior.opaque,
                                    onPointerDown: (_) => _scrollToEnd(),
                                    child: MouseRegion(
                                      cursor: SystemMouseCursors.click,
                                      child: SizedBox(
                                        width: 44,
                                        height: 44,
                                        child: Icon(
                                          Icons.keyboard_arrow_down_rounded,
                                          color: PrivetTheme.paper,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (state.uploading)
                LinearProgressIndicator(
                  minHeight: 2,
                  color: PrivetTheme.signal,
                  backgroundColor: PrivetTheme.line,
                ),
              if (_draftMedia.isNotEmpty) _buildDraftPreview(),
              if (_editingMessage != null) _buildEditBar(),
              if (_replyingTo != null) _buildReplyBar(),
              if (_acSuggestions.isNotEmpty)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 6 : 8,
                    0,
                    compact ? 6 : 8,
                    4,
                  ),
                  child: TextFieldTapRegion(
                    child: ComposerAutocompletePopup(
                      suggestions: _acSuggestions,
                      selectedIndex: _acIndex,
                      onSelect: _acceptComposerAutocomplete,
                    ),
                  ),
                ),
              if (_trainerChecking)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 10 : 14,
                    0,
                    compact ? 10 : 14,
                    4,
                  ),
                  child: const _TrainerCheckingBanner(),
                ),
              if (_trainerNotice != null)
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 6 : 8,
                    0,
                    compact ? 6 : 8,
                    4,
                  ),
                  child: TrainerNoticeBanner(
                    notice: _trainerNotice!,
                    onClose: () => setState(() => _trainerNotice = null),
                  ),
                ),
              if (_shouldShowGreetingChip(state, chat))
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 6 : 8,
                    0,
                    compact ? 6 : 8,
                    4,
                  ),
                  child: TextFieldTapRegion(
                    child: _GreetingComposerBar(
                      busy: _greetingBusy,
                      busyStyle: _greetingBusyStyle,
                      lastStyle: _lastGreetingStyle,
                      aiAvailable: state.aiActive || state.serverAiConfigured,
                      trainerEnabled: state.englishTrainerEnabled,
                      trainerStats: state.trainerStats,
                      trainerChecking: _trainerChecking,
                      onToggleTrainer: _toggleEnglishTrainer,
                      onOpenTrainer: () =>
                          showTrainerDashboard(context, widget.state),
                      onStyle: _onGreetingStyleTap,
                      onRegenerate: _lastGreetingStyle == null
                          ? null
                          : () => _onGreetingStyleTap(
                              _lastGreetingStyle!,
                              philosopher: _lastGreetingPhilosopher,
                              jokeCategory: _lastGreetingJokeCategory,
                              englishCategory: _lastGreetingEnglishCategory,
                            ),
                      onDismiss: _onGreetingChipDismiss,
                      greetingNameLabel: chat?.isGroup == true
                          ? null
                          : (state.greetingNameForPeer(
                                  userId: chat?.peer?.id,
                                  displayName: chat?.peer?.displayName,
                                ) ??
                                'Name'),
                      greetingNameIsCustom:
                          chat?.isGroup != true &&
                          state.contactGreetingName(chat?.peer?.id) != null,
                      onEditGreetingName: chat?.isGroup == true
                          ? null
                          : () => _editGreetingName(chat?.peer),
                    ),
                  ),
                ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 6 : 8,
                    compact ? 6 : 8,
                    compact ? 6 : 8,
                    compact ? 10 : 12,
                  ),
                  child: compact
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            Expanded(
                              child: Focus(
                                onKeyEvent: (node, event) =>
                                    _handleComposerKeyEvent(event),
                                child: GestureDetector(
                                  onLongPress: kIsWeb
                                      ? () {
                                          final box = context
                                              .findRenderObject();
                                          if (box is RenderBox && box.hasSize) {
                                            final center = box.localToGlobal(
                                              Offset(
                                                box.size.width / 2,
                                                box.size.height / 2,
                                              ),
                                            );
                                            _openComposerCtxMenu(center);
                                          }
                                        }
                                      : null,
                                  child: _wrapComposerPointerLayer(
                                    child: _buildComposerInput(
                                      state: state,
                                      compact: true,
                                      decoration: InputDecoration(
                                        isDense: true,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 12,
                                            ),
                                        hintText: _editingMessage != null
                                            ? 'Edit message…'
                                            : (_draftMedia.isEmpty &&
                                                      _draftVoice == null
                                                  ? state.composerPlaceholder
                                                  : 'Add a caption…'),
                                        prefixIcon: IconButton(
                                          tooltip: 'Emoji',
                                          onPressed: _toggleEmoji,
                                          icon: Icon(
                                            _showEmoji
                                                ? Icons.keyboard_rounded
                                                : Icons.emoji_emotions_outlined,
                                            color: PrivetTheme.mist,
                                          ),
                                        ),
                                        suffixIcon: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (_pronunciationButton() != null)
                                              _pronunciationButton()!,
                                            if (cameraCaptureAvailable)
                                              IconButton(
                                                tooltip: 'Take a picture',
                                                onPressed: _takePicture,
                                                icon: Icon(
                                                  Icons.photo_camera_outlined,
                                                  color: PrivetTheme.mist,
                                                ),
                                              ),
                                            WebAttachButton(
                                              tooltip: 'Attach files',
                                              onPicked: _applyPickedFile,
                                              onPressedFallback: _pickFile,
                                              onError: (e) =>
                                                  widget.state.setError(
                                                    'Could not attach file: $e',
                                                  ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            ValueListenableBuilder<bool>(
                              valueListenable: _composerHasContent,
                              builder: (context, hasContent, _) {
                                if (_recording) {
                                  return Material(
                                    color: PrivetTheme.danger.withValues(
                                      alpha: 0.16,
                                    ),
                                    borderRadius: BorderRadius.circular(14),
                                    child: InkWell(
                                      onTap: _stopRecording,
                                      mouseCursor: SystemMouseCursors.click,
                                      borderRadius: BorderRadius.circular(14),
                                      child: SizedBox(
                                        width: 48,
                                        height: 48,
                                        child: Icon(
                                          Icons.stop_rounded,
                                          color: PrivetTheme.danger,
                                        ),
                                      ),
                                    ),
                                  );
                                }
                                if (hasContent) {
                                  return _composerPrimarySendColumn();
                                }
                                return IconButton(
                                  tooltip: _voiceMicEnabled
                                      ? 'Voice message'
                                      : 'No microphone detected',
                                  onPressed: _voiceMicEnabled
                                      ? _startRecording
                                      : null,
                                  icon: const Icon(Icons.mic_rounded),
                                );
                              },
                            ),
                          ],
                        )
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            IconButton(
                              tooltip: 'Emoji',
                              onPressed: _toggleEmoji,
                              icon: Icon(
                                _showEmoji
                                    ? Icons.keyboard_rounded
                                    : Icons.emoji_emotions_outlined,
                              ),
                            ),
                            if (cameraCaptureAvailable)
                              IconButton(
                                tooltip: 'Take a picture',
                                onPressed: _takePicture,
                                icon: const Icon(Icons.photo_camera_outlined),
                              ),
                            WebAttachButton(
                              tooltip: 'Attach files',
                              onPicked: _applyPickedFile,
                              onPressedFallback: _pickFile,
                              onError: (e) => widget.state.setError(
                                'Could not attach file: $e',
                              ),
                            ),
                            Expanded(
                              child: Focus(
                                onKeyEvent: (node, event) =>
                                    _handleComposerKeyEvent(event),
                                child: GestureDetector(
                                  onLongPress: kIsWeb
                                      ? () {
                                          final box = context
                                              .findRenderObject();
                                          if (box is RenderBox && box.hasSize) {
                                            final center = box.localToGlobal(
                                              Offset(
                                                box.size.width / 2,
                                                box.size.height / 2,
                                              ),
                                            );
                                            _openComposerCtxMenu(center);
                                          }
                                        }
                                      : null,
                                  child: _wrapComposerPointerLayer(
                                    child: _buildComposerInput(
                                      state: state,
                                      compact: false,
                                      decoration: InputDecoration(
                                        hintText: _editingMessage != null
                                            ? 'Edit message…'
                                            : (_draftMedia.isEmpty &&
                                                      _draftVoice == null
                                                  ? state.composerPlaceholder
                                                  : 'Add a caption…'),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            if (_pronunciationButton() != null)
                              _pronunciationButton()!,
                            if (_draftVoice == null)
                              IconButton(
                                tooltip: _recording
                                    ? 'Stop recording'
                                    : (_voiceMicEnabled
                                          ? 'Voice message'
                                          : 'No microphone detected'),
                                onPressed: _recording
                                    ? _stopRecording
                                    : (_voiceMicEnabled
                                          ? _startRecording
                                          : null),
                                icon: Icon(
                                  _recording
                                      ? Icons.stop_rounded
                                      : Icons.mic_rounded,
                                  color:
                                      _recording ? PrivetTheme.danger : null,
                                ),
                              ),
                            const SizedBox(width: 4),
                            _composerPrimarySendColumn(recording: _recording),
                          ],
                        ),
                ),
              ),
              if (_showEmoji)
                TextFieldTapRegion(
                  child: CompactEmojiPicker(
                    // Mobile: tall enough to replace the soft keyboard; desktop
                    // keeps the compact strip under the composer.
                    height: compact
                        ? (MediaQuery.sizeOf(context).height * 0.42).clamp(
                            280.0,
                            380.0,
                          )
                        : 280,
                    textEditingController: _controller,
                    onSelected: (_) => state.notifyTyping(),
                    onEditShortcodes: () {
                      showModalBottomSheet<void>(
                        context: context,
                        isScrollControlled: true,
                        backgroundColor: PrivetTheme.panel,
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.vertical(
                            top: Radius.circular(16),
                          ),
                        ),
                        builder: (ctx) {
                          return Padding(
                            padding: EdgeInsets.fromLTRB(
                              16,
                              16,
                              16,
                              16 + MediaQuery.paddingOf(ctx).bottom,
                            ),
                            child: SingleChildScrollView(
                              child: CustomShortcodesEditor(
                                initial: state.customShortcodes,
                                onSave: (list) {
                                  unawaited(
                                    state.setCustomShortcodesList(list),
                                  );
                                },
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEditBar() {
    final preview = markupToPlain(_editingMessage!.body);
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 36,
            decoration: BoxDecoration(
              color: PrivetTheme.signal,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          Icon(Icons.edit_outlined, size: 18, color: PrivetTheme.signal),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Editing message',
                  style: GoogleFonts.syne(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: PrivetTheme.signal,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  preview,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: PrivetTheme.mist, fontSize: 12),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Cancel edit',
            onPressed: _cancelEditMessage,
            icon: const Icon(Icons.close_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _buildReplyBar() {
    final reply = _replyingTo!;
    final name = reply.sender.handle.isNotEmpty
        ? '@${reply.sender.handle}'
        : reply.sender.displayName;
    final snippet = _replySnippet?.trim();
    final preview = (snippet != null && snippet.isNotEmpty)
        ? snippet
        : reply.kind == 'call'
        ? CallHistoryPayload.preview(reply.body)
        : reply.body.isNotEmpty
        ? markupToPlain(reply.body)
        : switch (reply.kind) {
            'image' => '📷 Photo',
            'video' => '🎬 Video',
            'audio' => '🎵 Audio',
            'voice' => '🎤 Voice message',
            'file' => reply.fileName ?? '📎 File',
            'album' => '📎 ${reply.mediaItems.length} attachments',
            _ => reply.body,
          };
    final images = reply.mediaItems.where((e) => e.kind == 'image').toList();
    final firstImage = images.isNotEmpty ? images.first : null;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 36,
            decoration: BoxDecoration(
              color: PrivetTheme.signal,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          if (firstImage != null) ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.network(
                firstImage.mediaUrl.startsWith('http')
                    ? firstImage.mediaUrl
                    : '${widget.state.api.baseUrl}${firstImage.mediaUrl}',
                width: 36,
                height: 36,
                fit: BoxFit.cover,
                errorBuilder: (_, error, stack) => const SizedBox.shrink(),
              ),
            ),
            const SizedBox(width: 8),
          ],
          if (images.length > 1)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: PrivetTheme.ink,
                  borderRadius: BorderRadius.circular(6),
                ),
                alignment: Alignment.center,
                child: Text(
                  '+${images.length - 1}',
                  style: TextStyle(
                    fontSize: 10,
                    color: PrivetTheme.mist,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Replying to $name',
                  style: GoogleFonts.syne(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: PrivetTheme.signal,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  preview,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: PrivetTheme.mist, fontSize: 12),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: 'Cancel reply',
            onPressed: () => setState(() {
              _replyingTo = null;
              _replySnippet = null;
            }),
            icon: const Icon(Icons.close_rounded, size: 18),
          ),
        ],
      ),
    );
  }

  /// Native keyboard suggestion strip + autocorrect on mobile (Android/iOS),
  /// like Teams. Desktop/web rely on the in-app autocorrect + spelling layer.
  bool get _nativeComposerSuggestions =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Big send (audio+text when voice draft). Discard matches send shape above it.
  Widget _composerPrimarySendColumn({bool recording = false}) {
    final sendEnabled = !recording;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_draftVoice != null) ...[
          Tooltip(
            message: 'Discard voice message',
            child: Material(
              color: PrivetTheme.danger,
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                onTap: _discardVoiceDraft,
                mouseCursor: SystemMouseCursors.click,
                borderRadius: BorderRadius.circular(14),
                child: const SizedBox(
                  width: 48,
                  height: 48,
                  child: Icon(
                    Icons.close_rounded,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        Material(
          color: PrivetTheme.signal,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            onTap: sendEnabled ? _send : null,
            mouseCursor: sendEnabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              width: 48,
              height: 48,
              child: Icon(
                _editingMessage != null
                    ? Icons.check_rounded
                    : Icons.arrow_upward_rounded,
                color: sendEnabled
                    ? PrivetTheme.onAccent
                    : PrivetTheme.onAccent.withValues(alpha: 0.35),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildComposerInput({
    required PrivetState state,
    required bool compact,
    InputDecoration? decoration,
  }) {
    if (_recording) {
      return ComposerVoiceRecordingBar(
        embedded: true,
        elapsed: _recordingElapsed,
        levels: _recordingLevels,
        onCancel: _cancelRecording,
      );
    }
    if (_draftVoice != null) {
      return ComposerVoiceDraftBar(
        embedded: true,
        draft: _draftVoice!,
        onTranscriptChanged: _onVoiceTranscriptEdited,
        onSendText: () => unawaited(_sendVoiceDraft(VoiceSendMode.textOnly)),
        onSendAudio: () => unawaited(_sendVoiceDraft(VoiceSendMode.audioOnly)),
      );
    }
    // WYSIWYG: type in the font picked in the "Aa" menu, not just the sent
    // bubbles. Explicit [font=…] runs on selected text still win over this base.
    final baseStyle =
        Theme.of(context).textTheme.bodyLarge ?? const TextStyle();
    final accentFont = PrivetTheme.accentMessageFontFamily;
    final family = (accentFont != null && accentFont.isNotEmpty)
        ? accentFont
        : state.chatFontFamily;
    final composerStyle = family.isEmpty
        ? null
        : messageFontStyle(family, baseStyle);
    final resolvedStyle = composerStyle ?? baseStyle;
    // Material default width is 2.0 — keep it integer so canvas AA doesn't
    // soft-shadow one edge (1.5 looked like a 2px bar with a fuzzy right side).
    // Height: slightly above cap-size; +2px is the closest tidy step without
    // going back to the tall full line-box default.
    final fontSize = resolvedStyle.fontSize ?? 16;
    final fieldDecoration = _composerKolobokPadding(
      decoration,
      fontSize: fontSize,
      compact: compact,
    );
    final caretHeight = fontSize + 2;
    // Ubuntu blink (600ms on/off); each lit flash advances accent swatches.
    // Block (terminal/vim) vs thin beam — Profile → Appearance toggle.
    final caretWidth = state.terminalCursorEnabled ? fontSize * 0.55 : 2.0;
    // Kolobok overlay paints pack art over hidden Unicode glyphs in the field.
    // Selection tint is painted by [ComposerSelectionOverlay] (tight + inset)
    // so it stays consistent with message-body selection.
    // ClipRect: overlay painters (caret / selection / kolobok) draw in field
    // space. A Stack only clips layout overflow, so a scrolled caret would
    // blink over the thread or below the window.
    final field = ClipRect(
      child: Stack(
        children: [
          Theme(
            data: Theme.of(context).copyWith(
              textSelectionTheme: TextSelectionThemeData(
                cursorColor: PrivetTheme.signal,
                selectionColor: const Color(0x00000000),
                selectionHandleColor: PrivetTheme.signal,
              ),
            ),
            child: _bindComposerPaste(TextField(
              key: _composerFieldKey,
              controller: _controller,
              focusNode: _composerFocus,
              showCursor: false,
              cursorColor: PrivetTheme.signal,
              cursorHeight: caretHeight,
              cursorWidth: caretWidth,
              selectionHeightStyle: BoxHeightStyle.tight,
              selectionWidthStyle: BoxWidthStyle.tight,
              minLines: 1,
              maxLines: compact ? 5 : 6,
              keyboardType: TextInputType.multiline,
              style: composerStyle,
              textInputAction: TextInputAction.newline,
              // Mobile (Android/iOS) gets the native keyboard suggestion strip +
              // autocorrect, like Teams. Desktop/web keep the in-app autocorrect and
              // red-underline spelling overlay. Both honor the Settings toggles.
              autocorrect:
                  state.autocorrectEnabled && _nativeComposerSuggestions,
              enableSuggestions:
                  state.autocompleteEnabled && _nativeComposerSuggestions,
              contextMenuBuilder: kIsWeb
                  ? (context, editableTextState) => const SizedBox.shrink()
                  : _composerContextMenu,
              onTapOutside: _onComposerTapOutside,
              onChanged: (value) {
                if (_editingMessage != null) return;
                state.notifyTypingIfComposing(value);
              },
              onTap: _onComposerTap,
              decoration: fieldDecoration,
            )),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: ComposerSelectionOverlay(
                fieldKey: _composerFieldKey,
                controller: _controller,
              ),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: TerminalBlockCaret(
                fieldKey: _composerFieldKey,
                focusNode: _composerFocus,
                controller: _controller,
                height: caretHeight,
                width: caretWidth,
                paintUnderGlyph: state.terminalCursorEnabled,
              ),
            ),
          ),
          Positioned.fill(
            child: IgnorePointer(
              child: ComposerKolobokOverlay(
                fieldKey: _composerFieldKey,
                controller: _controller,
              ),
            ),
          ),
        ],
      ),
    );
    if (PrivetTheme.accentStyle == AccentStyle.larva) {
      return AccentChromeFrame(radius: 14, forceLong: true, child: field);
    }
    return field;
  }

  /// Grow vertical padding so 2.4em Kolobok art is not sheared at the field edge.
  InputDecoration _composerKolobokPadding(
    InputDecoration? decoration, {
    required double fontSize,
    required bool compact,
  }) {
    final minPad = kolobokInlineVerticalPad(fontSize);
    final current = decoration?.contentPadding?.resolve(
      Directionality.of(context),
    );
    final fallback = compact
        ? const EdgeInsets.symmetric(horizontal: 8, vertical: 12)
        : const EdgeInsets.fromLTRB(12, 16, 12, 16);
    final base = current ?? fallback;
    final top = math.max(base.top, minPad);
    final bottom = math.max(base.bottom, minPad);
    if (current != null && current.top == top && current.bottom == bottom) {
      return decoration ?? const InputDecoration();
    }
    return (decoration ?? const InputDecoration()).copyWith(
      contentPadding: EdgeInsets.fromLTRB(base.left, top, base.right, bottom),
    );
  }

  Widget _buildDraftPreview() {
    final drafts = _draftMedia;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 0),
      padding: const EdgeInsets.fromLTRB(10, 10, 4, 10),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 2, right: 8, bottom: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    drafts.length == 1
                        ? '1 attachment ready'
                        : '${drafts.length} attachments ready',
                    style: GoogleFonts.syne(
                      fontWeight: FontWeight.w700,
                      fontSize: 13,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () {
                    setState(() => _draftMedia.clear());
                    _syncComposerHasContent();
                  },
                  child: const Text('Clear all'),
                ),
              ],
            ),
          ),
          SizedBox(
            height: 72,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: drafts.length,
              separatorBuilder: (_, _) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final draft = drafts[index];
                final isImage = looksLikeImage(
                  mimeType: draft.mimeType,
                  filename: draft.filename,
                );
                return Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: PrivetTheme.ink,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: PrivetTheme.line),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: isImage && draft.hasPreviewBytes
                          ? Image.memory(
                              draft.bytes,
                              width: 72,
                              height: 72,
                              fit: BoxFit.cover,
                            )
                          : Center(
                              child: Icon(
                                draft.mimeType.startsWith('video/')
                                    ? Icons.videocam_rounded
                                    : draft.mimeType.startsWith('audio/')
                                    ? Icons.audiotrack_rounded
                                    : Icons.insert_drive_file_rounded,
                                color: PrivetTheme.signal,
                              ),
                            ),
                    ),
                    Positioned(
                      top: -6,
                      right: -6,
                      child: Material(
                        color: PrivetTheme.panelElevated,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: () {
                            setState(() => _draftMedia.removeAt(index));
                            _syncComposerHasContent();
                          },
                          child: const Padding(
                            padding: EdgeInsets.all(2),
                            child: Icon(Icons.close_rounded, size: 16),
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _startCall(String mode) async {
    // #region agent log
    agentDebugLog(
      hypothesisId: 'H8',
      location: 'messenger_shell.dart:_startCall',
      message: 'startCall begin',
      data: {'mode': mode},
    );
    // #endregion
    final needsCamera = mode == 'video';
    final isScreen = mode == 'screen';
    final isControl = mode == 'control';

    // Chrome drops user-activation across getUserMedia awaits — unlock call
    // AudioElements here, while the click gesture is still live.
    unlockNotificationAudio();

    await _ensureMediaPermissions();
    if (!isScreen && !isControl && !_mediaPerms.hasMicrophone) {
      widget.state.setError('No microphone detected — connect one to call');
      return;
    }

    // Firefox (and Chrome): getDisplayMedia requires transient user activation.
    // Show Privet chooser first; capture runs inside that option's click.
    MediaStream? screenStream;
    MediaStream? localStream;
    if (isControl) {
      // Controller starts with no media — host shares on Allow.
    } else if (isScreen) {
      try {
        screenStream = await showScreenSharePicker(context);
        if (screenStream == null) return; // cancelled
      } catch (e) {
        widget.state.setError('$e');
        return;
      }
    } else {
      // Always open mic (+ camera for video) on this click — browser permission
      // must appear HERE, before invite/ring. Keep the stream for the call so
      // we never re-prompt (and hang up) after the peer answers.
      var cameraFailed = false;
      try {
        localStream = await navigator.mediaDevices.getUserMedia({
          'audio': true,
          'video': needsCamera,
        });
      } catch (e) {
        if (needsCamera) {
          // Camera may be exclusively held by another app or browser tab
          // (a single physical webcam can't be opened twice on Linux/V4L2).
          // Join with audio only rather than blocking the call entirely —
          // the camera can be retried from the call screen once it's free.
          try {
            localStream = await navigator.mediaDevices.getUserMedia({
              'audio': true,
              'video': false,
            });
            cameraFailed = true;
          } catch (e2) {
            wakeUiAfterMediaDialog();
            widget.state.setError(
              'Camera and microphone permission required for video calls',
            );
            return;
          }
        } else {
          wakeUiAfterMediaDialog();
          widget.state.setError('Microphone permission required for calls');
          return;
        }
      }
      wakeUiAfterMediaDialog();
      markMediaGranted(mic: true, camera: needsCamera && !cameraFailed);
      final status = await queryMediaPermissions();
      if (!mounted) {
        await _stopStream(localStream);
        return;
      }
      setState(() => _mediaPerms = status);
      wakeUiAfterMediaDialog();
      if (cameraFailed && mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(
                'Camera is busy (maybe open in another app or browser tab) — starting with audio. Tap the camera button in the call to retry.',
              ),
              backgroundColor: PrivetTheme.panelElevated,
              behavior: SnackBarBehavior.floating,
            ),
          );
      }
    }

    final chat = _chat;
    final state = widget.state;
    if (chat == null) {
      await _stopStream(screenStream);
      await _stopStream(localStream);
      return;
    }

    if (chat.isGroup) {
      final members = await state.api.members(chat.id);
      final others = members.where((m) => m.id != state.user?.id).toList();
      if (!mounted) {
        await _stopStream(screenStream);
        await _stopStream(localStream);
        return;
      }
      final picked = await showPrivetSheet<PrivetUser>(
        context: context,
        backgroundColor: PrivetTheme.panel,
        showDragHandle: true,
        builder: (context) {
          return ListView(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                child: Text(
                  mode == 'audio'
                      ? 'Audio call'
                      : mode == 'screen'
                      ? 'Screen share'
                      : mode == 'control'
                      ? 'Remote control'
                      : 'Video call',
                  style: GoogleFonts.syne(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              ...others.map(
                (u) => ListTile(
                  leading: PrivetAvatar(
                    name: u.displayName,
                    hue: u.avatarHue,
                    online: state.online.contains(u.id),
                  ),
                  title: UserNameBlock.fromUser(u, titleSize: 15),
                  subtitle: Text(
                    state.online.contains(u.id) ? 'online' : 'offline',
                  ),
                  onTap: () => Navigator.pop(context, u),
                ),
              ),
            ],
          );
        },
      );
      if (picked != null) {
        await state.startCall(
          mode: mode,
          peer: picked,
          displayStream: screenStream,
          localStream: localStream,
        );
      } else {
        await _stopStream(screenStream);
        await _stopStream(localStream);
      }
      return;
    }

    await state.startCall(
      mode: mode,
      peer: chat.peer,
      displayStream: screenStream,
      localStream: localStream,
    );
  }

  Future<void> _stopStream(MediaStream? stream) async {
    if (stream == null) return;
    for (final t in stream.getTracks()) {
      await t.stop();
    }
    await stream.dispose();
  }

  Future<void> _deleteGroup() async {
    final chat = _chat;
    final state = widget.state;
    if (chat == null || !chat.isOwnedBy(state.user?.id)) return;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: PrivetTheme.panel,
        title: Text(
          'Delete group?',
          style: GoogleFonts.syne(fontWeight: FontWeight.w700),
        ),
        content: Text(
          '“${chat.title}” will be deleted for everyone. This cannot be undone.',
          style: TextStyle(color: PrivetTheme.mist),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: PrivetTheme.danger,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete group'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await state.deleteGroup(chat.id);
    } catch (e) {
      state.setError(e is ApiException ? e.message : e.toString());
    }
  }

  Future<void> _manageMembers() async {
    final chat = _chat;
    final state = widget.state;
    if (chat == null || !chat.isGroup) return;

    var members = await state.api.members(chat.id);
    if (!mounted) return;

    await showPrivetSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (context, setModal) {
            final memberIds = members.map((m) => m.id).toSet();
            final candidates = state.directory
                .where((u) => !memberIds.contains(u.id))
                .toList();
            final me = state.user?.id;
            final isOwner = chat.isOwnedBy(me);

            return SizedBox(
              height: MediaQuery.sizeOf(context).height * 0.72,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Members · ${members.length}',
                            style: GoogleFonts.syne(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: candidates.isEmpty
                              ? null
                              : () async {
                                  final searchCtrl = TextEditingController();
                                  var peopleQuery = '';
                                  final picked = await showPrivetSheet<PrivetUser>(
                                    context: context,
                                    backgroundColor: PrivetTheme.panelElevated,
                                    showDragHandle: true,
                                    isScrollControlled: true,
                                    builder: (ctx) => StatefulBuilder(
                                      builder: (ctx, setPick) {
                                        final filtered = filterPeople(
                                          candidates,
                                          peopleQuery,
                                        );
                                        return SizedBox(
                                          height:
                                              MediaQuery.sizeOf(ctx).height *
                                              0.6,
                                          child: Column(
                                            children: [
                                              Padding(
                                                padding:
                                                    const EdgeInsets.fromLTRB(
                                                      20,
                                                      8,
                                                      20,
                                                      8,
                                                    ),
                                                child: Text(
                                                  'Add to group',
                                                  style: GoogleFonts.syne(
                                                    fontSize: 18,
                                                    fontWeight: FontWeight.w700,
                                                  ),
                                                ),
                                              ),
                                              Padding(
                                                padding:
                                                    const EdgeInsets.fromLTRB(
                                                      20,
                                                      0,
                                                      20,
                                                      8,
                                                    ),
                                                child: TextField(
                                                  controller: searchCtrl,
                                                  autofocus: true,
                                                  decoration: InputDecoration(
                                                    hintText: 'Search people',
                                                    prefixIcon: const Icon(
                                                      Icons.search_rounded,
                                                    ),
                                                    suffixIcon:
                                                        peopleQuery.isEmpty
                                                        ? null
                                                        : IconButton(
                                                            tooltip: 'Clear',
                                                            onPressed: () {
                                                              searchCtrl
                                                                  .clear();
                                                              setPick(
                                                                () =>
                                                                    peopleQuery =
                                                                        '',
                                                              );
                                                            },
                                                            icon: const Icon(
                                                              Icons
                                                                  .close_rounded,
                                                            ),
                                                          ),
                                                  ),
                                                  onChanged: (v) => setPick(
                                                    () => peopleQuery = v,
                                                  ),
                                                ),
                                              ),
                                              Expanded(
                                                child: filtered.isEmpty
                                                    ? Center(
                                                        child: Text(
                                                          'No people match “${normalizePeopleQuery(peopleQuery)}”',
                                                          style:
                                                              GoogleFonts.ibmPlexSans(
                                                                color:
                                                                    PrivetTheme
                                                                        .mist,
                                                              ),
                                                        ),
                                                      )
                                                    : ListView.builder(
                                                        itemCount:
                                                            filtered.length,
                                                        itemBuilder: (ctx, i) {
                                                          final u = filtered[i];
                                                          return ListTile(
                                                            leading: PrivetAvatar(
                                                              name:
                                                                  u.displayName,
                                                              hue: u.avatarHue,
                                                              online: state
                                                                  .online
                                                                  .contains(
                                                                    u.id,
                                                                  ),
                                                            ),
                                                            title:
                                                                UserNameBlock.fromUser(
                                                                  u,
                                                                  titleSize: 15,
                                                                ),
                                                            subtitle: Text(
                                                              '@${u.handle}',
                                                            ),
                                                            onTap: () =>
                                                                Navigator.pop(
                                                                  ctx,
                                                                  u,
                                                                ),
                                                          );
                                                        },
                                                      ),
                                              ),
                                            ],
                                          ),
                                        );
                                      },
                                    ),
                                  );
                                  searchCtrl.dispose();
                                  if (picked == null) return;
                                  try {
                                    members = await state.addGroupMember(
                                      conversationId: chat.id,
                                      userId: picked.id,
                                    );
                                    setModal(() {});
                                  } catch (e) {
                                    state.setError(
                                      e is ApiException
                                          ? e.message
                                          : e.toString(),
                                    );
                                  }
                                },
                          icon: const Icon(Icons.person_add_alt_1_rounded),
                          label: const Text('Add'),
                        ),
                      ],
                    ),
                  ),
                  Divider(height: 1, color: PrivetTheme.line),
                  Expanded(
                    child: ListView.builder(
                      itemCount: members.length,
                      itemBuilder: (context, i) {
                        final u = members[i];
                        final isMe = u.id == me;
                        final memberIsOwner = u.id == chat.ownerId;
                        final canRemove = members.length > 2;
                        return ListTile(
                          leading: PrivetAvatar(
                            name: u.displayName,
                            hue: u.avatarHue,
                            online: state.online.contains(u.id),
                          ),
                          title: UserNameBlock.fromUser(
                            u,
                            isYou: isMe,
                            titleSize: 15,
                          ),
                          subtitle: memberIsOwner
                              ? Text(
                                  'Owner',
                                  style: TextStyle(
                                    color: PrivetTheme.mist,
                                    fontSize: 12,
                                  ),
                                )
                              : null,
                          trailing: IconButton(
                            tooltip: isMe ? 'Leave group' : 'Remove',
                            onPressed: !canRemove
                                ? null
                                : () async {
                                    final ok = await showDialog<bool>(
                                      context: context,
                                      builder: (ctx) => AlertDialog(
                                        backgroundColor: PrivetTheme.panel,
                                        title: Text(
                                          isMe
                                              ? 'Leave group?'
                                              : 'Remove @${u.handle}?',
                                          style: GoogleFonts.syne(
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                        actions: [
                                          TextButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx, false),
                                            child: const Text('Cancel'),
                                          ),
                                          ElevatedButton(
                                            onPressed: () =>
                                                Navigator.pop(ctx, true),
                                            child: Text(
                                              isMe ? 'Leave' : 'Remove',
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                    if (ok != true) return;
                                    try {
                                      members = await state.removeGroupMember(
                                        conversationId: chat.id,
                                        userId: u.id,
                                      );
                                      if (isMe && context.mounted) {
                                        Navigator.pop(sheetContext);
                                        return;
                                      }
                                      setModal(() {});
                                    } catch (e) {
                                      state.setError(
                                        e is ApiException
                                            ? e.message
                                            : e.toString(),
                                      );
                                    }
                                  },
                            icon: Icon(
                              isMe
                                  ? Icons.logout_rounded
                                  : Icons.person_remove_rounded,
                              color: canRemove ? PrivetTheme.danger : null,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  if (isOwner) ...[
                    Divider(height: 1, color: PrivetTheme.line),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                      child: SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: PrivetTheme.danger,
                            side: BorderSide(color: PrivetTheme.danger),
                          ),
                          onPressed: () async {
                            final ok = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                backgroundColor: PrivetTheme.panel,
                                title: Text(
                                  'Remove group?',
                                  style: GoogleFonts.syne(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                content: Text(
                                  '“${chat.title}” will be deleted for everyone. This cannot be undone.',
                                  style: TextStyle(color: PrivetTheme.mist),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('Cancel'),
                                  ),
                                  ElevatedButton(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: PrivetTheme.danger,
                                    ),
                                    onPressed: () => Navigator.pop(ctx, true),
                                    child: const Text('Remove group'),
                                  ),
                                ],
                              ),
                            );
                            if (ok != true) return;
                            try {
                              await state.deleteGroup(chat.id);
                              if (sheetContext.mounted) {
                                Navigator.pop(sheetContext);
                              }
                            } catch (e) {
                              state.setError(
                                e is ApiException ? e.message : e.toString(),
                              );
                            }
                          },
                          icon: const Icon(Icons.delete_forever_rounded),
                          label: const Text('Remove group'),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  String? _seenByShort(Conversation chat, ChatMessage m, PrivetState state) {
    final ids = chat.seenByUserIds(m, selfId: state.user?.id);
    if (ids.isEmpty) return null;
    if (ids.length == 1) {
      final id = ids.first;
      for (final u in state.directory) {
        if (u.id == id) return 'Seen by ${u.displayName}';
      }
      return 'Seen by 1';
    }
    return 'Seen by ${ids.length}';
  }

  Future<void> _showSeenBy(
    BuildContext context,
    Conversation chat,
    ChatMessage message,
  ) async {
    final state = widget.state;
    final ids = chat.seenByUserIds(message, selfId: state.user?.id);
    final names = <String>[];
    for (final id in ids) {
      PrivetUser? found;
      for (final u in state.directory) {
        if (u.id == id) found = u;
      }
      for (final r in chat.memberReads) {
        if (r.userId == id && found == null) {
          found = PrivetUser(
            id: id,
            handle: '',
            displayName: 'Member',
            avatarHue: 160,
          );
        }
      }
      names.add(found?.displayName ?? id);
    }
    if (!context.mounted) return;
    await showPrivetSheet<void>(
      context: context,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
            child: Text(
              'Seen by',
              style: GoogleFonts.syne(
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          if (names.isEmpty)
            const ListTile(title: Text('No one yet'))
          else
            ...names.map((n) => ListTile(title: Text(n))),
        ],
      ),
    );
  }

  Future<void> _askAiAboutMessage(
    BuildContext context,
    ChatMessage message,
  ) async {
    final state = widget.state;
    if (!state.aiActive) return;

    final who = message.sender.displayName.trim().isNotEmpty
        ? message.sender.displayName.trim()
        : (message.sender.handle.isNotEmpty
              ? '@${message.sender.handle}'
              : 'someone');
    final snippet = _messageAiSnippet(message);
    final ctrl = TextEditingController();
    final question = await showDialog<String>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: PrivetTheme.panelElevated,
          title: Text(
            'Ask AI',
            style: GoogleFonts.syne(fontWeight: FontWeight.w700),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'About message from $who',
                style: TextStyle(color: PrivetTheme.mist, fontSize: 13),
              ),
              if (snippet.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: PrivetTheme.panel,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: PrivetTheme.line),
                  ),
                  child: Text(
                    snippet.length > 160
                        ? '${snippet.substring(0, 160)}…'
                        : snippet,
                    style: GoogleFonts.ibmPlexSans(
                      fontSize: 13,
                      height: 1.35,
                      color: PrivetTheme.paper.withValues(alpha: 0.9),
                    ),
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: ctrl,
                autofocus: true,
                maxLines: 3,
                minLines: 1,
                textInputAction: TextInputAction.send,
                onSubmitted: (v) {
                  final t = v.trim();
                  if (t.isNotEmpty) Navigator.pop(ctx, t);
                },
                decoration: const InputDecoration(
                  labelText: 'Your question',
                  hintText: 'What should I know about this?',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                final t = ctrl.text.trim();
                if (t.isEmpty) return;
                Navigator.pop(ctx, t);
              },
              child: const Text('Ask'),
            ),
          ],
        );
      },
    );
    ctrl.dispose();
    if (question == null || question.trim().isEmpty) return;

    final cmd = StringBuffer('# ${question.trim()}');
    cmd.writeln();
    cmd.writeln();
    cmd.write('About this message from $who:\n$snippet');
    await state.sendAiCommand(cmd.toString());
  }

  static String _messageAiSnippet(ChatMessage message) {
    if (message.isDeleted) return '(deleted message)';
    if (message.isCallHistory) {
      return CallHistoryPayload.preview(message.body);
    }
    if (message.kind == 'ai' || message.aiLocal) {
      final payload = AiTurnPayload.tryParse(message.body);
      if (payload != null) {
        final parts = <String>[];
        final q = payload.question.trim();
        final a = payload.answer.trim();
        if (q.isNotEmpty) parts.add('Q: $q');
        if (a.isNotEmpty) parts.add('A: $a');
        if (parts.isNotEmpty) return parts.join('\n');
      }
    }
    final body = message.body.trim();
    if (body.isNotEmpty) {
      final plain = markupToPlain(body);
      return plain.length > 800 ? '${plain.substring(0, 800)}…' : plain;
    }
    switch (message.kind) {
      case 'image':
        return '(image${message.fileName != null ? ': ${message.fileName}' : ''})';
      case 'video':
        return '(video)';
      case 'voice':
        return '(voice message)';
      case 'audio':
        return '(audio)';
      case 'file':
        return message.fileName != null
            ? '(file: ${message.fileName})'
            : '(file)';
      case 'album':
        return '(album)';
      default:
        return '(message)';
    }
  }

  Future<void> _forwardMessage(
    BuildContext context,
    ChatMessage message,
  ) async {
    final state = widget.state;
    final target = await showPrivetSheet<Conversation>(
      context: context,
      backgroundColor: PrivetTheme.panel,
      showDragHandle: true,
      builder: (ctx) => ListView(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
            child: Text(
              'Forward to…',
              style: GoogleFonts.syne(
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          ...state.conversations.map(
            (c) => ListTile(
              leading: PrivetAvatar(
                name: c.title,
                hue: c.peer?.avatarHue ?? (c.isGroup ? 90 : 160),
                avatarUrl: c.peer?.avatarUrl == null
                    ? null
                    : state.api.absoluteMediaUrl(c.peer!.avatarUrl),
              ),
              title: Text(c.title),
              onTap: () => Navigator.pop(ctx, c),
            ),
          ),
        ],
      ),
    );
    if (target == null || !mounted) return;
    try {
      await state.forwardMessage(
        messageId: message.id,
        toConversationId: target.id,
      );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Forwarded to ${target.title}'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e is ApiException ? e.message : e.toString()),
            backgroundColor: PrivetTheme.danger,
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  void _applyPickedFile(PickedBytes picked) {
    final mime = picked.mimeType.isEmpty
        ? mimeForFilename(picked.filename)
        : picked.mimeType;
    setState(() {
      _draftVoice = null;
      _draftMedia.add(
        PickedBytes(
          bytes: picked.hasPreviewBytes ? picked.bytes : null,
          path: picked.path,
          filename: picked.filename,
          mimeType: mime,
          fileSize: picked.fileSize,
        ),
      );
      _syncEmojiPanel(false);
    });
    _syncComposerHasContent();
  }

  Future<void> _pickFile() async {
    // Non-web only — web uses HtmlElementView overlay (WebAttachButton).
    try {
      await requestReadMediaAccess();
      final files = await pickMultipleFilesNative();
      if (files.isEmpty) return;
      var attached = 0;
      for (final file in files) {
        _applyPickedFile(file);
        attached++;
      }
      if (attached == 0 && mounted) {
        widget.state.setError('Could not read the selected file');
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not read the selected file'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } on FileTooLargeException catch (e) {
      widget.state.setError(e.toString());
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e.toString()),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      widget.state.setError('Could not attach file: $e');
    }
  }

  /// Telegram/Teams-style "Take a picture": opens the system camera, stages the
  /// photo in the composer as a draft attachment, and lets the user caption +
  /// send. Android's manifest declares CAMERA (video calls), so the runtime
  /// grant must be held before the camera intent will open.
  Future<void> _takePicture() async {
    try {
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        final after = await requestMediaPermissions(camera: true);
        if (!after.cameraGranted) {
          if (mounted) {
            widget.state.setError(
              'Camera permission required to take a picture',
            );
          }
          return;
        }
      }
      final picked = await takePictureFromCamera();
      if (!mounted || picked == null) return; // cancelled
      _applyPickedFile(picked);
    } catch (e) {
      if (!mounted) return;
      widget.state.setError('Could not take a picture: $e');
    }
  }

  void _voiceToast(String message) {
    widget.state.setError(message);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: PrivetTheme.danger,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  void _stopRecordingUi({bool clearLevels = false}) {
    _recordingTimer?.cancel();
    _recordingTimer = null;
    unawaited(_amplitudeSub?.cancel());
    _amplitudeSub = null;
    if (clearLevels) _recordingLevels.clear();
  }

  void _discardVoiceDraft() {
    _voiceTranscriptGen++;
    setState(() => _draftVoice = null);
    _syncComposerHasContent();
  }

  void _onVoiceTranscriptEdited(String value) {
    final draft = _draftVoice;
    if (draft == null) return;
    // Replace the instance so ComposerVoiceDraftBar's didUpdateWidget fires.
    setState(() {
      _draftVoice = draft.copyWith(
        transcript: value,
        transcriptStatus: VoiceTranscriptStatus.ready,
        clearTranscriptError: true,
      );
    });
  }

  Future<void> _beginVoiceTranscription(VoiceDraft draft) async {
    final gen = ++_voiceTranscriptGen;
    if (!mounted) return;
    setState(() {
      _draftVoice = draft.copyWith(
        transcriptStatus: VoiceTranscriptStatus.loading,
        clearTranscriptError: true,
      );
    });
    try {
      final text = await widget.state.transcribeVoice(
        bytes: draft.bytes,
        filename: draft.filename,
        mimeType: draft.mimeType,
      );
      if (!mounted || gen != _voiceTranscriptGen) return;
      final current = _draftVoice;
      if (current == null || !identical(current.bytes, draft.bytes)) return;
      setState(() {
        _draftVoice = current.copyWith(
          transcript: text,
          transcriptStatus: VoiceTranscriptStatus.ready,
          clearTranscriptError: true,
        );
      });
    } catch (e) {
      if (!mounted || gen != _voiceTranscriptGen) return;
      final current = _draftVoice;
      if (current == null || !identical(current.bytes, draft.bytes)) return;
      final msg = e is StateError ? e.message : e.toString();
      setState(() {
        _draftVoice = current.copyWith(
          transcriptStatus: VoiceTranscriptStatus.failed,
          transcriptError: msg,
        );
      });
    }
  }

  Future<void> _cancelRecording() async {
    if (!_recording) return;
    try {
      final path = await _recorder.stop();
      if (path != null && path.isNotEmpty) {
        await deleteRecordingFile(path);
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _recording = false;
      _recordingElapsed = Duration.zero;
    });
    _stopRecordingUi(clearLevels: true);
    _syncComposerHasContent();
  }

  /// Linux desktop only, and only while the English coach is on.
  Widget? _pronunciationButton() {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.linux) return null;
    if (!widget.state.englishTrainerEnabled || _recording) return null;
    return ValueListenableBuilder<bool>(
      valueListenable: _composerHasContent,
      builder: (context, hasContent, _) {
        return IconButton(
          tooltip: hasContent
              ? 'Проверить произношение'
              : 'Напишите фразу, потом проверьте произношение',
          onPressed: hasContent ? _openPronunciationCoach : null,
          icon: const Icon(Icons.record_voice_over_rounded),
        );
      },
    );
  }

  Future<void> _openPronunciationCoach() async {
    final text = _controller.text.trim();
    if (text.isEmpty || _recording) return;
    await showPronunciationCoachDialog(context, text: text);
  }

  Future<void> _startRecording() async {
    if (_recording) return;
    await _ensureMediaPermissions();
    try {
      if (!await _recorder.hasPermission()) {
        _voiceToast('Microphone permission required');
        return;
      }
      final devices = await _recorder.listInputDevices();
      if (devices.isEmpty) {
        _voiceToast('No microphone detected');
        unawaited(_refreshMediaPermissions());
        return;
      }
      _voiceTranscriptGen++;
      setState(() {
        _draftVoice = null;
        _recordingElapsed = Duration.zero;
        _recordingLevels.clear();
      });
      if (kIsWeb) {
        await _recorder.start(
          const RecordConfig(
            encoder: AudioEncoder.opus,
            numChannels: 1,
            bitRate: 64000,
          ),
          path: 'privet-voice.webm',
        );
      } else {
        final dir = await getTemporaryDirectory();
        final out = p.join(
          dir.path,
          'privet-voice-${DateTime.now().millisecondsSinceEpoch}.wav',
        );
        await _recorder.start(
          const RecordConfig(encoder: AudioEncoder.wav, numChannels: 1),
          path: out,
        );
      }
      if (!mounted) return;
      _recordingTimer?.cancel();
      _recordingTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() {
          _recordingElapsed += const Duration(seconds: 1);
        });
      });
      await _amplitudeSub?.cancel();
      _amplitudeSub = _recorder
          .onAmplitudeChanged(const Duration(milliseconds: 100))
          .listen((amp) {
            if (!mounted) return;
            final level = ((amp.current + 45) / 45).clamp(0.08, 1.0);
            setState(() {
              _recordingLevels.add(level);
              if (_recordingLevels.length > 40) {
                _recordingLevels.removeAt(0);
              }
            });
          });
      setState(() => _recording = true);
      _syncComposerHasContent();
    } catch (e) {
      _stopRecordingUi(clearLevels: true);
      _voiceToast('Could not start recording: $e');
    }
  }

  Future<void> _stopRecording() async {
    if (!_recording) return;
    final path = await _recorder.stop();
    if (!mounted) return;
    setState(() => _recording = false);
    _stopRecordingUi(clearLevels: true);
    if (path == null || path.isEmpty) {
      _voiceToast('Recording produced no file');
      _syncComposerHasContent();
      return;
    }

    try {
      final bytes = await readRecordingBytes(path);
      await deleteRecordingFile(path);
      if (bytes.isEmpty) {
        _voiceToast('Empty recording — try again');
        _syncComposerHasContent();
        return;
      }
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final filename = kIsWeb ? 'voice-$stamp.webm' : 'voice-$stamp.wav';
      final mimeType = kIsWeb ? 'audio/webm' : 'audio/wav';
      final draft = VoiceDraft(
        bytes: bytes,
        filename: filename,
        mimeType: mimeType,
        transcriptStatus: VoiceTranscriptStatus.loading,
      );
      setState(() {
        _draftVoice = draft;
        _recordingElapsed = Duration.zero;
      });
      _syncComposerHasContent();
      unawaited(_beginVoiceTranscription(draft));
    } catch (e) {
      _voiceToast('Could not save recording: $e');
      _syncComposerHasContent();
    }
  }

  void _dismissComposerKeyboard() {
    _composerFocus.unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    SystemChannels.textInput.invokeMethod('TextInput.hide');
    dismissSoftKeyboard();
  }

  bool _shouldShowGreetingChip(PrivetState state, Conversation? chat) {
    final id = chat?.id ?? state.activeConversationId;
    if (id == null) return false;
    if (_editingMessage != null) return false;
    if (_recording || _draftVoice != null) return false;
    return state.shouldShowGreetingButton();
  }

  Future<void> _toggleEnglishTrainer() async {
    final state = widget.state;
    final next = !state.englishTrainerEnabled;
    if (next && !state.trainerAiAvailable) {
      _showTrainerNotice(
        icon: Icons.sports_rounded,
        color: PrivetTheme.danger,
        title: 'The coach needs AI',
        subtitle: 'Add a DeepSeek key in Profile & settings first.',
      );
      return;
    }
    await state.setEnglishTrainerEnabled(next);
    _trainerRetry = false;
    if (!mounted) return;
    setState(() {});
    _trainerToast(
      TrainerToast(
        icon: next ? Icons.sports_rounded : Icons.bedtime_rounded,
        color: next ? PrivetTheme.signal : PrivetTheme.mist,
        title: next ? 'Personal trainer on' : 'Personal trainer off',
        subtitle: next
            ? 'English messages get checked when you press Enter.'
            : 'The coach is taking a nap. Your stats are saved.',
      ),
    );
  }

  Future<void> _onGreetingChipDismiss() async {
    await widget.state.setGreetingButtonEnabled(false);
    if (mounted) {
      setState(() {
        _lastGreetingStyle = null;
        _lastGreetingPhilosopher = null;
        _lastGreetingJokeCategory = null;
        _lastGreetingEnglishCategory = null;
        _greetingBusyStyle = null;
        _greetingBusy = false;
        _greetingGen++;
      });
    }
  }

  Future<void> _editGreetingName(PrivetUser? peer) async {
    if (peer == null) return;
    final state = widget.state;
    final existing = state.contactGreetingName(peer.id) ?? '';
    final fallback =
        PrivetState.greetingFirstName(peer.displayName) ??
        (peer.handle.trim().isNotEmpty ? peer.handle.trim() : 'them');
    final ctrl = TextEditingController(text: existing);
    final result = await showDialog<String?>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setLocal) {
            final typed = ctrl.text.trim();
            final preview =
                PrivetState.greetingFirstName(
                  typed.isNotEmpty ? typed : fallback,
                ) ??
                fallback;
            return AlertDialog(
              backgroundColor: PrivetTheme.panelElevated,
              title: Text(
                'Name for Say hi',
                style: GoogleFonts.syne(fontWeight: FontWeight.w700),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Only you see this. Say hi starts with “Hi, $preview,” then a random line',
                    style: TextStyle(color: PrivetTheme.mist, fontSize: 13),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: ctrl,
                    autofocus: true,
                    maxLength: 48,
                    textCapitalization: TextCapitalization.words,
                    decoration: InputDecoration(
                      labelText: 'Greeting name',
                      hintText: fallback,
                      counterText: '',
                    ),
                    onChanged: (_) => setLocal(() {}),
                    onSubmitted: (v) => Navigator.of(ctx).pop(v),
                  ),
                ],
              ),
              actions: [
                if (existing.isNotEmpty)
                  TextButton(
                    onPressed: () => Navigator.of(ctx).pop(''),
                    child: Text(
                      'Clear',
                      style: GoogleFonts.ibmPlexSans(
                        fontWeight: FontWeight.w600,
                        color: PrivetTheme.mist,
                      ),
                    ),
                  ),
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(null),
                  child: Text(
                    'Cancel',
                    style: GoogleFonts.ibmPlexSans(fontWeight: FontWeight.w600),
                  ),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(ctx).pop(ctrl.text),
                  child: Text(
                    'Save',
                    style: GoogleFonts.ibmPlexSans(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
    ctrl.dispose();
    if (!mounted || result == null) return;
    await state.setContactGreetingName(peer.id, result);
  }

  Future<void> _onGreetingStyleTap(
    GreetingStyle style, {
    String? philosopher,
    String? jokeCategory,
    String? englishCategory,
  }) async {
    if (_greetingBusy) return;
    final state = widget.state;
    final chat = _chat;
    final chatId = state.activeConversationId;
    if (chatId == null) return;
    final gen = ++_greetingGen;
    setState(() {
      _greetingBusy = true;
      _greetingBusyStyle = style;
      _lastGreetingStyle = style;
      _lastGreetingPhilosopher = style == GreetingStyle.philosophy
          ? philosopher
          : null;
      _lastGreetingJokeCategory = style == GreetingStyle.joke
          ? jokeCategory
          : null;
      _lastGreetingEnglishCategory = style == GreetingStyle.english
          ? englishCategory
          : null;
    });
    final draft = await state.generateGreetingDraft(
      isGroup: chat?.isGroup == true,
      peerDisplayName: chat?.peer?.displayName,
      peerUserId: chat?.peer?.id,
      style: style,
      philosopher: philosopher,
      jokeCategory: jokeCategory,
      englishCategory: englishCategory,
    );
    if (!mounted || gen != _greetingGen) return;
    setState(() {
      _greetingBusy = false;
      _greetingBusyStyle = null;
    });
    if (draft == null || draft.isEmpty) {
      final err = state.error;
      if (err != null && err.isNotEmpty && mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text(err),
              backgroundColor: const Color(0xFFB3261E),
              behavior: SnackBarBehavior.floating,
            ),
          );
      }
      return;
    }
    var cleaned = draft.trim();
    if (cleaned.length >= 2) {
      final a = cleaned[0];
      final b = cleaned[cleaned.length - 1];
      if ((a == '"' && b == '"') || (a == "'" && b == "'")) {
        cleaned = cleaned.substring(1, cleaned.length - 1).trim();
      }
    }
    if (cleaned.isEmpty) return;
    _applyGreetingToComposer(cleaned);
    // Keep the bar open for regenerate / another manner.
    // Consume only on dismiss or send.
  }

  /// Insert greeting text through EditableText so overlay teardown / focus
  /// reconnect cannot leave an empty composer (common on first pick).
  void _applyGreetingToComposer(String cleaned) {
    _controller.clearMarks();
    _controller.clearFormatRuns();
    final next = TextEditingValue(
      text: cleaned,
      selection: TextSelection.collapsed(offset: cleaned.length),
    );
    if (!_composerFocus.hasFocus) {
      _composerFocus.requestFocus();
    }
    final editable = _composerEditableState();
    if (editable != null) {
      editable.userUpdateTextEditingValue(next, SelectionChangedCause.toolbar);
    } else {
      _controller.value = next;
    }
    _lastAutocorrectText = cleaned;
    _syncComposerHasContent();
    widget.state.notifyTyping();
    // Overlay click-through / IME reconnect can wipe once after focus.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_controller.text == cleaned) return;
      final again = TextEditingValue(
        text: cleaned,
        selection: TextSelection.collapsed(offset: cleaned.length),
      );
      final editable2 = _composerEditableState();
      if (editable2 != null) {
        editable2.userUpdateTextEditingValue(
          again,
          SelectionChangedCause.toolbar,
        );
      } else {
        _controller.value = again;
      }
      _lastAutocorrectText = cleaned;
      _syncComposerHasContent();
    });
  }

  void _showTrainerNotice({
    required IconData icon,
    required Color color,
    required String title,
    String? subtitle,
  }) {
    if (!mounted) return;
    setState(() {
      _trainerNotice = TrainerNotice(
        icon: icon,
        color: color,
        title: title,
        subtitle: subtitle,
      );
    });
  }

  void _trainerToast(
    Widget content, {
    SnackBarAction? action,
    Duration duration = const Duration(milliseconds: 2600),
  }) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: content,
          action: action,
          duration: duration,
          behavior: SnackBarBehavior.floating,
          backgroundColor: PrivetTheme.panelElevated,
          width: PrivetTheme.isCompact(context) ? null : 460,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: PrivetTheme.line),
          ),
        ),
      );
  }

  void _toastTrainerReward(TrainerReward reward, TrainerCheck check) {
    final stats = widget.state.trainerStats;
    if (reward.rankUp != null) {
      _trainerToast(
        TrainerToast(
          icon: Icons.military_tech_rounded,
          color: PrivetTheme.signal,
          title: 'Rank up: ${reward.rankUp}!',
          subtitle: '${stats.xp} XP total — the coach salutes you.',
          xp: reward.xp,
          streak: reward.streak,
        ),
        duration: const Duration(seconds: 4),
      );
      return;
    }
    if (reward.milestone != null) {
      _trainerToast(
        TrainerToast(
          icon: Icons.local_fire_department_rounded,
          color: const Color(0xFFFFB547),
          title: trainerMilestoneLine(reward.milestone!),
          subtitle: 'Best streak: ${stats.bestStreak}',
          xp: reward.xp,
          streak: reward.streak,
        ),
        duration: const Duration(seconds: 4),
      );
      return;
    }
    if (check.issues.isNotEmpty) {
      final first = check.issues.first;
      _trainerToast(
        TrainerToast(
          icon: Icons.tips_and_updates_rounded,
          color: const Color(0xFFFFB547),
          title: reward.selfFix
              ? trainerSelfFixLine()
              : check.issues.length == 1
              ? 'Sent · one tiny nitpick'
              : 'Sent · ${check.issues.length} tiny nitpicks',
          subtitle: '${first.wrong} → ${first.right}',
          xp: reward.xp,
          streak: reward.streak,
        ),
        duration: const Duration(seconds: 5),
        action: SnackBarAction(
          label: 'Why?',
          textColor: PrivetTheme.signal,
          onPressed: () => showTrainerReviewDialog(
            context,
            check: check,
            stats: widget.state.trainerStats,
            readOnly: true,
          ),
        ),
      );
      return;
    }
    _trainerToast(
      TrainerToast(
        icon: reward.selfFix
            ? Icons.handyman_rounded
            : Icons.check_circle_rounded,
        color: const Color(0xFF5BD68A),
        title: reward.selfFix ? trainerSelfFixLine() : trainerCleanLine(),
        subtitle: check.natural.isEmpty
            ? null
            : 'Native vibe: ${check.natural}',
        xp: reward.xp,
        streak: reward.streak,
      ),
      duration: Duration(milliseconds: check.natural.isEmpty ? 2200 : 4500),
    );
  }

  void _setComposerPlainText(String text) {
    _controller.clearMarks();
    _controller.clearFormatRuns();
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _lastAutocorrectText = text;
    _syncComposerHasContent();
  }

  /// English trainer gate. Returns false when the send must stop (still
  /// checking, coach failed, or the user went back to edit).
  /// Failures never soft-send — turn Coach off in the greeting bar to skip.
  Future<bool> _passEnglishTrainer() async {
    final state = widget.state;
    _trainerSendOverride = null;
    if (!state.englishTrainerEnabled) return true;
    if (_draftVoice != null || _draftMedia.isNotEmpty) return true;
    if (_trainerChecking) {
      _showTrainerNotice(
        icon: Icons.hourglass_top_rounded,
        color: PrivetTheme.mist,
        title: 'Coach is still reading…',
        subtitle: 'One moment — then tap send again if needed',
      );
      return false;
    }
    final text = _controller.text;
    if (!shouldTrainerCheck(text)) return true;
    final trimmed = text.trim();
    if (trimmed.length > kTrainerMaxChars) {
      _showTrainerNotice(
        icon: Icons.sports_rounded,
        color: PrivetTheme.mist,
        title: 'Message too long for Coach',
        subtitle:
            'Max $kTrainerMaxChars characters — shorten it or turn Coach off to send',
      );
      return false;
    }
    final chatId = state.activeConversationId;
    final retry = _trainerRetry;
    final snapshot = text;
    setState(() => _trainerChecking = true);
    TrainerCheck? check;
    String? failure;
    try {
      check = await _runEnglishCheck(text.trim());
    } catch (e) {
      failure = e is StateError ? e.message : e.toString();
    }
    if (!mounted) return false;
    setState(() => _trainerChecking = false);
    // Chat switched while the coach was reading.
    if (state.activeConversationId != chatId) {
      _showTrainerNotice(
        icon: Icons.sports_rounded,
        color: PrivetTheme.mist,
        title: 'Chat changed — not sent',
        subtitle: 'Switch back and tap send to try again',
      );
      return false;
    }
    // Ignore whitespace-only drift; real edits cancel the send.
    if (_controller.text.trim() != snapshot.trim()) {
      _showTrainerNotice(
        icon: Icons.edit_rounded,
        color: PrivetTheme.mist,
        title: 'You edited while Coach was reading',
        subtitle: 'Tap send again to check the new text',
      );
      return false;
    }
    if (check == null) {
      _showTrainerNotice(
        icon: Icons.sports_rounded,
        color: PrivetTheme.danger,
        title: 'Coach couldn\'t check — not sent',
        subtitle: failure == null || failure.isEmpty
            ? 'Tap send to try again, or turn Coach off in the greeting bar'
            : '$failure — tap send to retry, or turn Coach off',
      );
      return false;
    }
    if (_trainerNotice != null) {
      setState(() => _trainerNotice = null);
    }
    final reward = await state.recordTrainerCheck(check, retry: retry);
    if (!mounted) return false;
    if (!check.hasMajor && check.natural.trim().isEmpty) {
      _trainerRetry = false;
      _toastTrainerReward(reward, check);
      return true;
    }
    final outcome = await showTrainerReviewDialog(
      context,
      check: check,
      stats: state.trainerStats,
    );
    if (!mounted) return false;
    switch (outcome) {
      case TrainerOutcome.sentFixed:
        _trainerRetry = false;
        final xp = await state.recordTrainerOutcome(TrainerOutcome.sentFixed);
        final fixed = trainerFixedSendText(check);
        _trainerSendOverride = fixed;
        _setComposerPlainText(fixed);
        _trainerToast(
          TrainerToast(
            icon: Icons.auto_fix_high_rounded,
            color: const Color(0xFF5BD68A),
            title: 'Sending Coach’s version',
            subtitle: 'Next time, try fixing it yourself for +8 XP',
            xp: xp,
          ),
        );
        return true;
      case TrainerOutcome.sentNatural:
        _trainerRetry = false;
        final xp = await state.recordTrainerOutcome(TrainerOutcome.sentNatural);
        final native = check.natural.trim().isNotEmpty
            ? check.natural.trim()
            : check.corrected;
        _trainerSendOverride = native;
        _setComposerPlainText(native);
        _trainerToast(
          TrainerToast(
            icon: Icons.record_voice_over_rounded,
            color: PrivetTheme.signal,
            title: 'Sending the native vibe',
            subtitle: 'Casual rewrite — still your message',
            xp: xp,
          ),
        );
        return true;
      case TrainerOutcome.sentMine:
        _trainerRetry = false;
        return true;
      case TrainerOutcome.edit:
      case null:
        _trainerRetry = true;
        _composerFocus.requestFocus();
        return false;
    }
  }

  /// One AI grammar check. Timeout scales with message length.
  Future<TrainerCheck> _runEnglishCheck(String text) async {
    final seconds = (28 + (text.length / 70).ceil()).clamp(28, 75);
    Future<TrainerCheck> once() => widget.state
        .checkEnglish(text)
        .timeout(
          Duration(seconds: seconds),
          onTimeout: () => throw StateError('Coach took too long'),
        );

    try {
      return await once();
    } catch (e) {
      if (!_isRetryableCoachFailure(e)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      return await once();
    }
  }

  bool _isRetryableCoachFailure(Object e) {
    final msg = (e is StateError ? e.message : e.toString()).toLowerCase();
    return msg.contains('catching its breath') ||
        msg.contains('wait a few seconds') ||
        msg.contains('empty-handed') ||
        msg.contains('empty text') ||
        msg.contains('mumbled') ||
        msg.contains('unreadable') ||
        msg.contains('429') ||
        msg.contains('503');
  }

  Future<void> _send() async {
    if (_sendInFlight) return;
    if (_editingMessage != null) {
      await _commitEditMessage();
      return;
    }
    // Voice draft: the big send arrow always ships audio + text together
    // (falls back to audio-only when the transcript is empty).
    if (_draftVoice != null) {
      final mode = _draftVoice!.hasTranscript
          ? VoiceSendMode.both
          : VoiceSendMode.audioOnly;
      await _sendVoiceDraft(mode);
      return;
    }
    _sendInFlight = true;
    try {
      if (!await _passEnglishTrainer()) return;
      if (!mounted) return;
      await _sendAfterTrainer();
    } finally {
      _sendInFlight = false;
    }
  }

  Future<void> _sendVoiceDraft(VoiceSendMode mode) async {
    if (_sendInFlight) return;
    final voice = _draftVoice;
    if (voice == null) return;
    if (voice.transcriptStatus == VoiceTranscriptStatus.loading &&
        mode != VoiceSendMode.audioOnly) {
      _voiceToast('Still transcribing…');
      return;
    }
    final transcript = voice.transcript.trim();
    if (mode == VoiceSendMode.textOnly && transcript.isEmpty) {
      _voiceToast('No text to send');
      return;
    }
    _sendInFlight = true;
    try {
      await _sendVoiceAfterGate(mode: mode, voice: voice, transcript: transcript);
    } finally {
      _sendInFlight = false;
    }
  }

  Future<void> _sendVoiceAfterGate({
    required VoiceSendMode mode,
    required VoiceDraft voice,
    required String transcript,
  }) async {
    final reply = _replyingTo;
    final replyToId = reply?.id;
    final snippet = _replySnippet?.trim();
    final replyQuote = (snippet != null && snippet.isNotEmpty) ? snippet : null;
    final replyPreview = reply == null
        ? null
        : ReplyPreview.fromMessage(reply, bodyOverride: replyQuote);
    widget.state.stopOutgoingTyping();
    final dismissKeyboard = mounted && PrivetTheme.isCompact(context);
    _clearComposerAutocomplete();
    _controller.clearMarks();
    _controller.clear();
    _voiceTranscriptGen++;
    setState(() {
      _draftVoice = null;
      _replyingTo = null;
      _replySnippet = null;
    });
    _syncComposerHasContent();
    final chatId = widget.state.activeConversationId;
    if (chatId != null) await widget.state.clearDraft(chatId);

    if (mode == VoiceSendMode.textOnly) {
      widget.state.sendText(
        transcript,
        replyToId: replyToId,
        replyTo: replyPreview,
        replyQuote: replyQuote,
      );
      if (dismissKeyboard) _dismissComposerKeyboard();
      _scrollToEnd();
      return;
    }

    final caption =
        mode == VoiceSendMode.both && transcript.isNotEmpty ? transcript : null;
    await widget.state.sendMediaBytes(
      bytes: voice.bytes,
      filename: voice.filename,
      mimeType: voice.mimeType,
      caption: caption,
      asVoice: true,
      replyToId: replyToId,
      replyTo: replyPreview,
    );
    final err = widget.state.error;
    if (err != null && err.isNotEmpty) {
      _voiceToast(err);
      return;
    }
    if (dismissKeyboard) _dismissComposerKeyboard();
    _scrollToEnd();
  }

  Future<void> _sendAfterTrainer() async {
    final drafts = List<PickedBytes>.from(_draftMedia);
    final voice = _draftVoice;
    final override = _trainerSendOverride;
    _trainerSendOverride = null;
    final text = override ?? _controller.markupText;
    final reply = _replyingTo;
    final replyToId = reply?.id;
    final snippet = _replySnippet?.trim();
    final replyQuote = (snippet != null && snippet.isNotEmpty) ? snippet : null;
    final replyPreview = reply == null
        ? null
        : ReplyPreview.fromMessage(reply, bodyOverride: replyQuote);
    // Stop typing first — clear() would otherwise re-emit via onChanged, and a
    // trailing throttle pulse must not outrace the message on the wire.
    widget.state.stopOutgoingTyping();
    // PWA / compact: always dismiss IME after send so the OS keyboard does
    // not stick open or leave a white viewport gap.
    final dismissKeyboard = mounted && PrivetTheme.isCompact(context);
    _clearComposerAutocomplete();
    _controller.clearMarks();
    if (voice != null) {
      // Fallback path — prefer [_sendVoiceDraft] so Audio/Text/Both stay explicit.
      await _sendVoiceAfterGate(
        mode: voice.hasTranscript ? VoiceSendMode.both : VoiceSendMode.audioOnly,
        voice: voice,
        transcript: voice.transcript.trim(),
      );
      return;
    }
    if (drafts.isNotEmpty) {
      final caption = text.trim();
      _controller.clear();
      setState(() {
        _draftMedia.clear();
        _replyingTo = null;
        _replySnippet = null;
      });
      _syncComposerHasContent();
      final chatId = widget.state.activeConversationId;
      if (chatId != null) await widget.state.clearDraft(chatId);
      await widget.state.sendMediaAlbum(
        files: drafts,
        caption: caption,
        replyToId: replyToId,
        replyTo: replyPreview,
        replyQuote: replyQuote,
      );
      final err = widget.state.error;
      if (err != null && err.isNotEmpty && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(err),
            backgroundColor: PrivetTheme.danger,
            behavior: SnackBarBehavior.floating,
          ),
        );
        return;
      }
      if (dismissKeyboard) _dismissComposerKeyboard();
      _scrollToEnd();
      return;
    }
    if (text.trim().isEmpty) return;
    widget.state.sendText(
      text,
      replyToId: replyToId,
      replyTo: replyPreview,
      replyQuote: replyQuote,
    );
    _controller.clear();
    setState(() {
      _replyingTo = null;
      _replySnippet = null;
    });
    if (dismissKeyboard) _dismissComposerKeyboard();
    _scrollToEnd();
  }

  bool _messageIsEditable(ChatMessage message) {
    if (message.isDeleted || message.isCallHistory) return false;
    return message.kind == 'text' ||
        message.body.trim().isNotEmpty ||
        message.kind == 'image' ||
        message.kind == 'video' ||
        message.kind == 'file' ||
        message.kind == 'album' ||
        message.kind == 'audio';
  }

  ChatMessage? _findLastEditableOwnMessage() {
    final uid = widget.state.user?.id;
    if (uid == null) return null;
    final chatId = widget.state.activeConversationId;
    if (chatId == null) return null;
    final list = widget.state.messagesByChat[chatId];
    if (list == null || list.isEmpty) return null;
    for (var i = list.length - 1; i >= 0; i--) {
      final m = list[i];
      if (m.sender.id != uid) continue;
      if (!_messageIsEditable(m)) continue;
      // Prefer messages that have text to put back in the composer.
      if (m.body.isEmpty && m.kind != 'text') continue;
      return m;
    }
    return null;
  }

  /// ↑ with empty composer → edit last own message inline (Telegram-style).
  bool _tryBeginEditLastOwnMessage() {
    if (_editingMessage != null) return false;
    if (_recording || _draftVoice != null || _draftMedia.isNotEmpty) {
      return false;
    }
    if (_controller.text.isNotEmpty) return false;
    final target = _findLastEditableOwnMessage();
    if (target == null) return false;
    _beginEditMessage(target);
    return true;
  }

  void _beginEditMessage(ChatMessage message) {
    widget.state.stopOutgoingTyping();
    _clearComposerAutocomplete();
    _controller.clearMarks();
    final stashed = _editingMessage == null
        ? _controller.text
        : _composerDraftBeforeEdit;
    final body = message.body;
    _controller.removeListener(_onComposerTextChanged);
    _controller.loadMarkup(body);
    _controller.addListener(_onComposerTextChanged);
    _lastAutocorrectText = _controller.text;
    setState(() {
      _editingMessage = message;
      _composerDraftBeforeEdit = stashed;
      _replyingTo = null;
      _replySnippet = null;
      _draftMedia.clear();
      _draftVoice = null;
      _syncEmojiPanel(false);
    });
    _syncComposerHasContent();
    _composerFocus.requestFocus();
  }

  void _cancelEditMessage() {
    final restore = _composerDraftBeforeEdit ?? '';
    _clearComposerAutocomplete();
    _controller.clearMarks();
    _controller.removeListener(_onComposerTextChanged);
    _controller.clearFormatRuns();
    _controller.value = TextEditingValue(
      text: restore,
      selection: TextSelection.collapsed(offset: restore.length),
    );
    _controller.addListener(_onComposerTextChanged);
    _lastAutocorrectText = restore;
    setState(() {
      _editingMessage = null;
      _composerDraftBeforeEdit = null;
    });
    _syncComposerHasContent();
    _composerFocus.requestFocus();
  }

  Future<void> _commitEditMessage() async {
    final message = _editingMessage;
    if (message == null) return;
    final next = _controller.markupText.trim();
    if (next.isEmpty) return;
    // Unchanged — just leave edit mode without a round-trip.
    if (next == message.body.trim()) {
      _cancelEditMessage();
      return;
    }
    widget.state.stopOutgoingTyping();
    _clearComposerAutocomplete();
    _controller.clearMarks();
    final restore = _composerDraftBeforeEdit ?? '';
    _controller.removeListener(_onComposerTextChanged);
    _controller.clearFormatRuns();
    _controller.value = TextEditingValue(
      text: restore,
      selection: TextSelection.collapsed(offset: restore.length),
    );
    _controller.addListener(_onComposerTextChanged);
    _lastAutocorrectText = restore;
    setState(() {
      _editingMessage = null;
      _composerDraftBeforeEdit = null;
    });
    _syncComposerHasContent();
    await widget.state.editMessage(message.id, next);
    if (!mounted) return;
    _composerFocus.requestFocus();
  }

  void _editMessage(ChatMessage message) {
    _beginEditMessage(message);
  }

  Future<void> _deleteMessage(ChatMessage message) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: PrivetTheme.panel,
        title: Text(
          'Delete message?',
          style: GoogleFonts.syne(fontWeight: FontWeight.w700),
        ),
        content: Text(
          'This removes the message for everyone in the chat.',
          style: TextStyle(color: PrivetTheme.mist),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: PrivetTheme.danger,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await widget.state.deleteMessage(message.id);
  }

  bool _sameDay(DateTime a, DateTime b) {
    final la = a.toLocal();
    final lb = b.toLocal();
    return la.year == lb.year && la.month == lb.month && la.day == lb.day;
  }

  String _dayLabel(DateTime dt) {
    final local = dt.toLocal();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final that = DateTime(local.year, local.month, local.day);
    final diff = today.difference(that).inDays;
    if (diff == 0) return 'Today';
    if (diff == 1) return 'Yesterday';
    if (diff < 7) return DateFormat('EEEE').format(local); // weekday
    if (local.year == now.year) return DateFormat('MMMM d').format(local);
    return DateFormat('MMMM d, yyyy').format(local);
  }

  /// Reverse ListView: offset 0 is the newest message.
  ///
  /// Prefer [ScrollPosition.jumpTo] over [animateTo]. Driven scroll
  /// animations need vsync ticks; those can stall on older Windows boxes
  /// (see the v0.1.30 UI/platform thread workaround), so a 220ms
  /// [animateTo] finishes at the old offset and the down-arrow looks dead.
  /// [jumpTo] applies the offset synchronously.
  void _scrollToEnd() {
    void snap() {
      if (!mounted || !_scroll.hasClients) return;
      final pos = _scroll.position;
      if (pos.pixels != 0) {
        pos.jumpTo(0);
      }
    }

    snap();
    if (_showJumpToBottom) {
      setState(() => _showJumpToBottom = false);
    }
    // Variable-height bubbles can shift extent after a long jump; snap
    // again once the newest rows have laid out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      snap();
      WidgetsBinding.instance.addPostFrameCallback((_) => snap());
    });
  }
}

class _ChatSearchHit {
  const _ChatSearchHit({
    required this.messageId,
    required this.occurrence,
    required this.createdAt,
  });

  final String messageId;
  final int occurrence;
  final DateTime createdAt;
}

String _visibleSearchText(ChatMessage m) {
  if (m.isDeleted) return '';
  if (m.isTaskEvent) {
    return TaskEventPayload.tryParse(m.body)?.label ?? '';
  }
  if (m.aiLocal || m.kind == 'ai') {
    final payload = AiTurnPayload.tryParse(m.body);
    if (payload != null) {
      return '${payload.question}\n${payload.answer}';
    }
  }
  return markupToPlain(m.body);
}

bool _fileNameHasQuery(ChatMessage m, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return false;
  if ((m.fileName ?? '').toLowerCase().contains(q)) return true;
  for (final item in m.mediaItems) {
    if ((item.fileName ?? '').toLowerCase().contains(q)) return true;
  }
  return false;
}

List<_ChatSearchHit> _expandChatSearchHits(
  List<ChatMessage> rows,
  String query,
) {
  final hits = <_ChatSearchHit>[];
  for (final m in rows) {
    final n = countQueryOccurrences(_visibleSearchText(m), query);
    if (n > 0) {
      for (var i = 0; i < n; i++) {
        hits.add(
          _ChatSearchHit(
            messageId: m.id,
            occurrence: i,
            createdAt: m.createdAt,
          ),
        );
      }
    } else if (_fileNameHasQuery(m, query)) {
      hits.add(
        _ChatSearchHit(
          messageId: m.id,
          occurrence: 0,
          createdAt: m.createdAt,
        ),
      );
    }
  }
  return hits;
}

class _DaySeparator extends StatelessWidget {
  const _DaySeparator({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(
            color: PrivetTheme.panelElevated,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: PrivetTheme.line),
          ),
          child: Text(
            label,
            style: GoogleFonts.ibmPlexSans(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: PrivetTheme.mist,
              letterSpacing: 0.3,
            ),
          ),
        ),
      ),
    );
  }
}

class _CallActionButton extends StatelessWidget {
  const _CallActionButton({
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.enabled,
    required this.onPressed,
    this.caution = false,
    this.danger = false,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final bool enabled;
  final VoidCallback onPressed;

  /// Missing-device / blocked state — tooltip in caution red.
  final bool caution;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final iconColor = !enabled
        ? PrivetTheme.mist.withValues(alpha: 0.28)
        : danger
        ? PrivetTheme.danger
        : active
        ? PrivetTheme.signal
        : PrivetTheme.mist.withValues(alpha: 0.55);
    final borderColor = !enabled
        ? PrivetTheme.line
        : danger
        ? PrivetTheme.danger.withValues(alpha: 0.55)
        : active
        ? PrivetTheme.signal.withValues(alpha: 0.7)
        : PrivetTheme.line;

    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Tooltip(
        message: tooltip,
        waitDuration: const Duration(milliseconds: 280),
        textStyle: caution
            ? TextStyle(
                color: PrivetTheme.danger,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              )
            : null,
        decoration: caution
            ? BoxDecoration(
                color: const Color(0xFF2A1816),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: PrivetTheme.danger.withValues(alpha: 0.55),
                ),
              )
            : null,
        child: Material(
          color: Colors.transparent,
          child: AccentChromeFrame(
            radius: 12,
            forceLong: false,
            child: Ink(
              decoration: BoxDecoration(
                color: active
                    ? PrivetTheme.panelElevated
                    : PrivetTheme.ink.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color:
                      (PrivetTheme.accentStyle == AccentStyle.tape ||
                          PrivetTheme.accentStyle == AccentStyle.larva)
                      ? Colors.transparent
                      : borderColor,
                ),
              ),
              child: InkWell(
                onTap: enabled ? onPressed : null,
                mouseCursor: enabled
                    ? SystemMouseCursors.click
                    : SystemMouseCursors.basic,
                borderRadius: BorderRadius.circular(12),
                hoverColor: PrivetTheme.paper.withValues(alpha: 0.06),
                splashColor: PrivetTheme.paper.withValues(alpha: 0.08),
                child: SizedBox(
                  height: kChatHeaderChipHeight,
                  width: kChatHeaderChipHeight,
                  child: Icon(icon, size: 18, color: iconColor),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat({required this.state});

  final PrivetState state;

  @override
  Widget build(BuildContext context) {
    // Linux / Windows only: full weather home instead of "Pick a conversation".
    if (DesktopTray.isSupported) {
      return WeatherPanel(state: state, embedded: true);
    }
    return ColoredBox(
      color: PrivetTheme.panel,
      child: Center(
        child: Text(
          'Pick a conversation',
          style: GoogleFonts.syne(
            color: PrivetTheme.mist,
            fontSize: 22,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

/// Menu row that fires on pointer-down so overlay teardown can't cancel it.
class _ComposerMenuItem extends StatefulWidget {
  const _ComposerMenuItem({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  State<_ComposerMenuItem> createState() => _ComposerMenuItemState();
}

class _ComposerMenuItemState extends State<_ComposerMenuItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Listener(
        onPointerDown: (_) => widget.onPressed(),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 80),
          curve: Curves.easeOut,
          width: double.infinity,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          color: _hovered ? const Color(0xFF3F3F46) : Colors.transparent,
          child: Text(
            widget.label,
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w400,
              color: Color(0xFFF2F2F2),
            ),
          ),
        ),
      ),
    );
  }
}

/// Segmented System / Light / Dark selector for the Appearance settings.
class _MessageEntranceStylePicker extends StatelessWidget {
  const _MessageEntranceStylePicker({
    required this.style,
    required this.onChanged,
  });

  final MessageEntranceStyle style;
  final ValueChanged<MessageEntranceStyle> onChanged;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final option in MessageEntranceStyle.values)
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () => onChanged(option),
              child: AnimatedContainer(
                duration: privetAnim(const Duration(milliseconds: 160)),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: style == option
                      ? PrivetTheme.signal
                      : PrivetTheme.panelElevated,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: style == option
                        ? PrivetTheme.signal
                        : PrivetTheme.line,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      option.label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: style == option
                            ? PrivetTheme.onAccent
                            : PrivetTheme.paper,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      option.blurb,
                      style: TextStyle(
                        fontSize: 11,
                        color: style == option
                            ? PrivetTheme.onAccent.withValues(alpha: 0.85)
                            : PrivetTheme.mist,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ThemeModeSelector extends StatelessWidget {
  const _ThemeModeSelector({required this.mode, required this.onChanged});

  final ThemeMode mode;
  final ValueChanged<ThemeMode> onChanged;

  @override
  Widget build(BuildContext context) {
    const items = <(ThemeMode, IconData, String)>[
      (ThemeMode.system, Icons.brightness_auto_rounded, 'System'),
      (ThemeMode.light, Icons.light_mode_rounded, 'Light'),
      (ThemeMode.dark, Icons.dark_mode_rounded, 'Dark'),
    ];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: Row(
        children: [
          for (final item in items)
            Expanded(
              child: _segment(
                selected: mode == item.$1,
                icon: item.$2,
                label: item.$3,
                onTap: () => onChanged(item.$1),
              ),
            ),
        ],
      ),
    );
  }

  Widget _segment({
    required bool selected,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: privetAnim(const Duration(milliseconds: 160)),
          padding: const EdgeInsets.symmetric(vertical: 9),
          decoration: BoxDecoration(
            color: selected ? PrivetTheme.signal : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? PrivetTheme.onAccent : PrivetTheme.mist,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: selected ? PrivetTheme.onAccent : PrivetTheme.mist,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Compact style chips for the greeting bar above the composer.
class _GreetingComposerBar extends StatelessWidget {
  const _GreetingComposerBar({
    required this.busy,
    required this.busyStyle,
    required this.lastStyle,
    required this.aiAvailable,
    required this.trainerEnabled,
    required this.trainerStats,
    required this.trainerChecking,
    required this.onToggleTrainer,
    required this.onOpenTrainer,
    required this.onStyle,
    required this.onRegenerate,
    required this.onDismiss,
    this.greetingNameLabel,
    this.greetingNameIsCustom = false,
    this.onEditGreetingName,
  });

  final bool busy;
  final GreetingStyle? busyStyle;
  final GreetingStyle? lastStyle;
  final bool aiAvailable;

  /// English personal trainer (toggle lives in the English menu).
  final bool trainerEnabled;
  final TrainerStats trainerStats;
  final bool trainerChecking;
  final VoidCallback onToggleTrainer;
  final VoidCallback onOpenTrainer;
  final void Function(
    GreetingStyle style, {
    String? philosopher,
    String? jokeCategory,
    String? englishCategory,
  })
  onStyle;
  final VoidCallback? onRegenerate;
  final VoidCallback onDismiss;

  /// DM only: name Say hi will address (local alias or peer first name).
  final String? greetingNameLabel;
  final bool greetingNameIsCustom;
  final VoidCallback? onEditGreetingName;

  static const _styles = <GreetingStyle>[
    GreetingStyle.sayHi,
    GreetingStyle.joke,
    GreetingStyle.philosophy,
    GreetingStyle.work,
    GreetingStyle.warm,
    GreetingStyle.punchy,
    GreetingStyle.english,
    GreetingStyle.ai,
  ];

  @override
  Widget build(BuildContext context) {
    return Material(
      color: PrivetTheme.panelElevated,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(6, 4, 2, 4),
        child: Row(
          children: [
            Expanded(
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (final style in _styles) ...[
                      if (style == GreetingStyle.ai && !aiAvailable)
                        const SizedBox.shrink()
                      else if (style == GreetingStyle.philosophy)
                        _GreetingDropdownChip(
                          label: 'Philosophy',
                          icon: Icons.menu_book_rounded,
                          selected: lastStyle == style && !busy,
                          busy: busy && busyStyle == style,
                          enabled: !busy,
                          items: [
                            for (final name in kGreetingPhilosophers)
                              (id: name, label: name),
                          ],
                          onPick: (philosopher) => onStyle(
                            GreetingStyle.philosophy,
                            philosopher: philosopher,
                          ),
                        )
                      else if (style == GreetingStyle.joke)
                        _GreetingDropdownChip(
                          label: 'Joke',
                          icon: Icons.mood_rounded,
                          selected: lastStyle == style && !busy,
                          busy: busy && busyStyle == style,
                          enabled: !busy,
                          items: [
                            for (final id in kGreetingJokeCategories)
                              (id: id, label: greetingJokeCategoryLabel(id)),
                          ],
                          onPick: (category) => onStyle(
                            GreetingStyle.joke,
                            jokeCategory: category,
                          ),
                        )
                      else if (style == GreetingStyle.english)
                        _GreetingDropdownChip(
                          label: 'English',
                          icon: Icons.spellcheck_rounded,
                          selected: lastStyle == style && !busy,
                          busy: busy && busyStyle == style,
                          enabled: !busy,
                          items: [
                            for (final id in kGreetingEnglishCategories)
                              (id: id, label: greetingEnglishCategoryLabel(id)),
                          ],
                          onPick: (category) => onStyle(
                            GreetingStyle.english,
                            englishCategory: category,
                          ),
                          extras: [
                            (
                              label: 'Personal trainer',
                              icon: Icons.sports_rounded,
                              toggled: trainerEnabled,
                              onTap: onToggleTrainer,
                            ),
                            (
                              label: 'Coach dashboard',
                              icon: Icons.insights_rounded,
                              toggled: null,
                              onTap: onOpenTrainer,
                            ),
                          ],
                        )
                      else
                        _GreetingStyleChip(
                          label: style.label,
                          tooltip: style.tooltip,
                          icon: style == GreetingStyle.ai
                              ? Icons.auto_awesome_rounded
                              : style == GreetingStyle.sayHi
                              ? Icons.waving_hand_rounded
                              : null,
                          selected: lastStyle == style && !busy,
                          busy: busy && busyStyle == style,
                          enabled: !busy,
                          onTap: () => onStyle(style),
                        ),
                      if (!(style == GreetingStyle.ai && !aiAvailable))
                        const SizedBox(width: 4),
                      if (style == GreetingStyle.english && trainerEnabled) ...[
                        _TrainerCoachChip(
                          stats: trainerStats,
                          checking: trainerChecking,
                          onTap: onOpenTrainer,
                        ),
                        const SizedBox(width: 4),
                      ],
                    ],
                    if (onRegenerate != null)
                      _GreetingStyleChip(
                        label: 'Again',
                        tooltip: 'Another line in the same style',
                        icon: Icons.refresh_rounded,
                        selected: false,
                        busy: false,
                        enabled: !busy,
                        onTap: onRegenerate!,
                      ),
                  ],
                ),
              ),
            ),
            if (greetingNameLabel != null && onEditGreetingName != null)
              Padding(
                padding: const EdgeInsets.only(right: 2),
                child: _GreetingStyleChip(
                  label: greetingNameLabel!,
                  tooltip: greetingNameIsCustom
                      ? 'Greeting name (only you) — tap to edit'
                      : 'Set name for Say hi',
                  icon: Icons.badge_outlined,
                  selected: greetingNameIsCustom && !busy,
                  busy: false,
                  enabled: !busy,
                  onTap: onEditGreetingName!,
                ),
              ),
            IconButton(
              tooltip: 'Turn off greeting bar',
              onPressed: busy ? null : onDismiss,
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              padding: const EdgeInsets.all(6),
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              icon: Icon(Icons.close_rounded, color: PrivetTheme.mist),
            ),
          ],
        ),
      ),
    );
  }
}

/// Greeting chip with a Random + items dropdown (Philosophy, Joke types, …).
class _GreetingDropdownChip extends StatefulWidget {
  const _GreetingDropdownChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.busy,
    required this.enabled,
    required this.items,
    required this.onPick,
    this.extras = const [],
  });

  final String label;
  final IconData icon;
  final bool selected;
  final bool busy;
  final bool enabled;

  /// Specific picks; `id` is what [onPick] receives (null = Random).
  final List<({String id, String label})> items;

  /// Action rows under the picks; non-null `toggled` renders a switch.
  final List<({String label, IconData icon, bool? toggled, VoidCallback onTap})>
  extras;

  /// `null` means Random from the pool.
  final ValueChanged<String?> onPick;

  @override
  State<_GreetingDropdownChip> createState() => _GreetingDropdownChipState();
}

class _GreetingDropdownChipState extends State<_GreetingDropdownChip> {
  final _link = LayerLink();
  OverlayEntry? _overlay;

  static const double _menuWidth = 236;
  static const double _itemHeight = 42;

  @override
  void dispose() {
    _hideMenu();
    super.dispose();
  }

  void _toggleMenu() {
    if (!widget.enabled || widget.busy) return;
    if (_overlay != null) {
      _hideMenu();
      return;
    }
    _showMenu();
  }

  void _showMenu() {
    if (_overlay != null) return;
    final overlay = Overlay.of(context);
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final anchor = box.localToGlobal(Offset.zero) & box.size;
    final screen = MediaQuery.sizeOf(context);
    // Random + divider + all items (same math as the font picker).
    final entries = 1 + widget.items.length + widget.extras.length;
    final menuHeight =
        _itemHeight * entries + 8 + (widget.extras.isEmpty ? 0 : 1);
    final height = menuHeight < screen.height - 16
        ? menuHeight
        : screen.height - 16;
    final placeBelow =
        anchor.bottom + 6 + height <= screen.height ||
        anchor.bottom >= anchor.top + height;
    final top = placeBelow
        ? anchor.bottom + 6
        : (anchor.top - 6 - height).clamp(8.0, screen.height - height - 8.0);
    final left = (anchor.left + anchor.width / 2 - _menuWidth / 2).clamp(
      8.0,
      (screen.width - _menuWidth - 8.0).clamp(8.0, screen.width),
    );

    void pick(String? id) {
      // Fire pick first; dismiss on the next frame so the pointer-up cannot
      // fall through into the composer (same pattern as the spelling menu).
      widget.onPick(id);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _hideMenu();
      });
    }

    _overlay = OverlayEntry(
      builder: (ctx) {
        return Stack(
          children: [
            Positioned.fill(
              child: Listener(
                // Opaque: translucent lets the click reach the composer under
                // the overlay and wipe / desync the text input connection.
                behavior: HitTestBehavior.opaque,
                onPointerDown: (_) => _hideMenu(),
              ),
            ),
            Positioned(
              left: left,
              top: top,
              child: TextFieldTapRegion(
                child: Material(
                  color: PrivetTheme.panelElevated,
                  elevation: 24,
                  shadowColor: Colors.black87,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(color: PrivetTheme.line),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: SizedBox(
                    width: _menuWidth,
                    height: height,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _GreetingMenuItem(
                          label: 'Random',
                          icon: Icons.shuffle_rounded,
                          onTap: () => pick(null),
                        ),
                        Divider(
                          height: 1,
                          thickness: 1,
                          color: PrivetTheme.line,
                        ),
                        Flexible(
                          child: SingleChildScrollView(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (final item in widget.items)
                                  _GreetingMenuItem(
                                    label: item.label,
                                    onTap: () => pick(item.id),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        if (widget.extras.isNotEmpty)
                          Divider(
                            height: 1,
                            thickness: 1,
                            color: PrivetTheme.line,
                          ),
                        for (final extra in widget.extras)
                          _GreetingMenuItem(
                            label: extra.label,
                            icon: extra.icon,
                            toggled: extra.toggled,
                            onTap: () {
                              extra.onTap();
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                if (mounted) _hideMenu();
                              });
                            },
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
    overlay.insert(_overlay!);
  }

  void _hideMenu() {
    _overlay?.remove();
    _overlay = null;
  }

  @override
  Widget build(BuildContext context) {
    final fg = widget.selected ? PrivetTheme.onAccent : PrivetTheme.paper;
    return CompositedTransformTarget(
      link: _link,
      child: MouseRegion(
        cursor: widget.enabled && !widget.busy
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        child: Material(
          color: widget.selected
              ? PrivetTheme.signal
              : PrivetTheme.paper.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            onTap: widget.enabled && !widget.busy ? _toggleMenu : null,
            borderRadius: BorderRadius.circular(10),
            mouseCursor: widget.enabled && !widget.busy
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            hoverColor: PrivetTheme.signal.withValues(alpha: 0.08),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.busy)
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: widget.selected
                            ? PrivetTheme.onAccent
                            : PrivetTheme.signal,
                      ),
                    )
                  else
                    Icon(widget.icon, size: 14, color: fg),
                  const SizedBox(width: 5),
                  Text(
                    widget.label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: fg.withValues(
                        alpha: widget.enabled || widget.busy ? 1 : 0.45,
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  Icon(
                    Icons.expand_less_rounded,
                    size: 14,
                    color: fg.withValues(alpha: 0.7),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GreetingMenuItem extends StatelessWidget {
  const _GreetingMenuItem({
    required this.label,
    required this.onTap,
    this.icon,
    this.toggled,
  });

  final String label;
  final VoidCallback onTap;
  final IconData? icon;

  /// Non-null renders a compact on/off pill on the right.
  final bool? toggled;

  static const double _itemHeight = 42;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          hoverColor: PrivetTheme.signal.withValues(alpha: 0.1),
          child: SizedBox(
            height: _itemHeight,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 16, color: PrivetTheme.mist),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.ibmPlexSans(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: PrivetTheme.paper,
                      ),
                    ),
                  ),
                  if (toggled != null)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      width: 30,
                      height: 17,
                      padding: const EdgeInsets.all(2),
                      alignment: toggled!
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: toggled!
                            ? PrivetTheme.signal
                            : PrivetTheme.paper.withValues(alpha: 0.15),
                      ),
                      child: Container(
                        width: 13,
                        height: 13,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: toggled!
                              ? PrivetTheme.onAccent
                              : PrivetTheme.mist,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Greeting bar chip while the English trainer is on — level, streak, opens
/// the coach dashboard.
class _TrainerCoachChip extends StatelessWidget {
  const _TrainerCoachChip({
    required this.stats,
    required this.checking,
    required this.onTap,
  });

  final TrainerStats stats;
  final bool checking;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final level = stats.lastReport?.level.code;
    return Tooltip(
      message: 'English coach — ${stats.rank.title}, ${stats.xp} XP',
      waitDuration: const Duration(milliseconds: 280),
      preferBelow: false,
      child: Material(
        color: PrivetTheme.signal.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          mouseCursor: SystemMouseCursors.click,
          hoverColor: PrivetTheme.signal.withValues(alpha: 0.12),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (checking)
                  SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: PrivetTheme.signal,
                    ),
                  )
                else
                  Icon(
                    Icons.sports_rounded,
                    size: 15,
                    color: PrivetTheme.signal,
                  ),
                const SizedBox(width: 5),
                Text(
                  level ?? 'Coach',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: PrivetTheme.signal,
                  ),
                ),
                if (stats.streak > 0) ...[
                  const SizedBox(width: 6),
                  const Icon(
                    Icons.local_fire_department_rounded,
                    size: 14,
                    color: Color(0xFFFFB547),
                  ),
                  Text(
                    '${stats.streak}',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFFFFB547),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Thin row above the composer while the coach reads the message.
class _TrainerCheckingBanner extends StatelessWidget {
  const _TrainerCheckingBanner();

  static const _lines = [
    'Coach is reading your message…',
    'Checking tenses, articles, the usual suspects…',
    'Coach is squinting at your prepositions…',
  ];

  @override
  Widget build(BuildContext context) {
    final line = _lines[DateTime.now().second % _lines.length];
    return Row(
      children: [
        SizedBox(
          width: 12,
          height: 12,
          child: CircularProgressIndicator(
            strokeWidth: 1.8,
            color: PrivetTheme.signal,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            line,
            style: TextStyle(fontSize: 12, color: PrivetTheme.mist),
          ),
        ),
      ],
    );
  }
}

class _GreetingStyleChip extends StatefulWidget {
  const _GreetingStyleChip({
    required this.label,
    required this.tooltip,
    required this.selected,
    required this.busy,
    required this.enabled,
    required this.onTap,
    this.icon,
  });

  final String label;
  final String tooltip;
  final bool selected;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;
  final IconData? icon;

  @override
  State<_GreetingStyleChip> createState() => _GreetingStyleChipState();
}

class _GreetingStyleChipState extends State<_GreetingStyleChip> {
  @override
  Widget build(BuildContext context) {
    final fg = widget.selected ? PrivetTheme.onAccent : PrivetTheme.paper;
    final chip = MouseRegion(
      cursor: widget.enabled
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      child: Material(
        color: widget.selected
            ? PrivetTheme.signal
            : PrivetTheme.paper.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          onTap: widget.enabled ? widget.onTap : null,
          borderRadius: BorderRadius.circular(10),
          mouseCursor: widget.enabled
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          hoverColor: PrivetTheme.signal.withValues(alpha: 0.08),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.busy)
                  SizedBox(
                    width: 12,
                    height: 12,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: widget.selected
                          ? PrivetTheme.onAccent
                          : PrivetTheme.signal,
                    ),
                  )
                else if (widget.icon != null)
                  Icon(widget.icon, size: 14, color: fg)
                else if (widget.label == 'Say hi')
                  Icon(Icons.waving_hand_rounded, size: 14, color: fg),
                if (widget.busy ||
                    widget.icon != null ||
                    widget.label == 'Say hi')
                  const SizedBox(width: 5),
                Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: fg.withValues(
                      alpha: widget.enabled || widget.busy ? 1 : 0.45,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 280),
      preferBelow: false,
      child: chip,
    );
  }
}

/// [✓ Tasks] chip — opens the task pane directly. Payments / reminders live in
/// the adjacent [⋮] overflow so tasks dominate the header.
class _AddChipButton extends StatelessWidget {
  const _AddChipButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final special =
        PrivetTheme.accentStyle == AccentStyle.tape ||
        PrivetTheme.accentStyle == AccentStyle.larva;
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: Tooltip(
        message: 'Tasks',
        waitDuration: const Duration(milliseconds: 280),
        child: Material(
          color: Colors.transparent,
          child: AccentChromeFrame(
            radius: 12,
            forceLong: false,
            child: Ink(
              decoration: BoxDecoration(
                color: PrivetTheme.panelElevated,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: special
                      ? Colors.transparent
                      : PrivetTheme.signal.withValues(alpha: 0.7),
                ),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(12),
                mouseCursor: SystemMouseCursors.click,
                hoverColor: PrivetTheme.paper.withValues(alpha: 0.06),
                splashColor: PrivetTheme.paper.withValues(alpha: 0.08),
                onTap: onTap,
                child: SizedBox(
                  height: kChatHeaderChipHeight,
                  width: kChatHeaderChipHeight,
                  child: Icon(
                    Icons.checklist_rounded,
                    size: 18,
                    color: PrivetTheme.signal,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Row of accent swatches acting as a color picker for the app accent.
class _AccentPicker extends StatelessWidget {
  const _AccentPicker({required this.selectedId, required this.onPick});

  final String selectedId;
  final ValueChanged<AccentOption> onPick;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 12,
      runSpacing: 12,
      children: [
        for (final option in PrivetTheme.accentOptions) _swatch(option),
      ],
    );
  }

  Widget _swatch(AccentOption option) {
    final isSelected = option.id == selectedId;
    return Tooltip(
      message: option.label,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: () => onPick(option),
          child: Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: isSelected ? PrivetTheme.paper : PrivetTheme.line,
                width: isSelected ? 2.5 : 1,
              ),
            ),
            child: ClipOval(
              child: CustomPaint(
                painter: _AccentSwatchPainter(option),
                child: isSelected
                    ? Icon(
                        Icons.check_rounded,
                        size: 18,
                        color:
                            option.style == AccentStyle.hacker ||
                                option.style == AccentStyle.yellow ||
                                option.style == AccentStyle.tape
                            ? const Color(0xFF0E1114)
                            : PrivetTheme.onAccent,
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AccentSwatchPainter extends CustomPainter {
  _AccentSwatchPainter(this.option);
  final AccentOption option;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    switch (option.style) {
      case AccentStyle.tape:
        final paint = Paint()..style = PaintingStyle.fill;
        const black = Color(0xFF111111);
        const yellow = Color(0xFFF0D000);
        const stripe = 5.0;
        for (
          var i = -size.height;
          i < size.width + size.height;
          i += stripe * 2
        ) {
          paint.color = black;
          canvas.drawPath(
            Path()
              ..moveTo(i, 0)
              ..lineTo(i + stripe, 0)
              ..lineTo(i + stripe - size.height, size.height)
              ..lineTo(i - size.height, size.height)
              ..close(),
            paint,
          );
          paint.color = yellow;
          canvas.drawPath(
            Path()
              ..moveTo(i + stripe, 0)
              ..lineTo(i + stripe * 2, 0)
              ..lineTo(i + stripe * 2 - size.height, size.height)
              ..lineTo(i + stripe - size.height, size.height)
              ..close(),
            paint,
          );
        }
      case AccentStyle.hacker:
        canvas.drawRect(rect, Paint()..color = const Color(0xFF020804));
        final ink = Paint()
          ..color = const Color(0xFF39FF14)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.square;
        // Tiny ">_" glyph without TextPainter (avoids TextDirection clashes).
        final cx = size.width * 0.32;
        final cy = size.height * 0.5;
        canvas.drawLine(Offset(cx - 4, cy - 5), Offset(cx + 2, cy), ink);
        canvas.drawLine(Offset(cx + 2, cy), Offset(cx - 4, cy + 5), ink);
        canvas.drawLine(
          Offset(size.width * 0.55, cy + 4),
          Offset(size.width * 0.78, cy + 4),
          ink,
        );
      case AccentStyle.larva:
        canvas.drawRect(rect, Paint()..color = option.seed);
        final hair = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..strokeCap = StrokeCap.round
          ..color = const Color(0xFFF4EBC4);
        final c = Offset(size.width / 2, size.height / 2);
        for (var i = 0; i < 16; i++) {
          final a = i / 16 * 6.28318;
          canvas.drawLine(
            c + Offset(math.cos(a) * 8, math.sin(a) * 8),
            c + Offset(math.cos(a) * 15, math.sin(a) * 15),
            hair,
          );
        }
      case AccentStyle.yellow:
      case AccentStyle.solid:
        canvas.drawRect(rect, Paint()..color = option.seed);
    }
  }

  @override
  bool shouldRepaint(covariant _AccentSwatchPainter oldDelegate) =>
      oldDelegate.option.id != option.id;
}

/// Floating formatting bar shown above the composer when text is selected.
/// Applies bold / italic / highlight / font-family to the composer selection.
class _ComposerFormatBar extends StatefulWidget {
  const _ComposerFormatBar({
    required this.state,
    required this.controller,
    required this.onBold,
    required this.onItalic,
    required this.onHighlight,
    required this.onFont,
    required this.onClear,
  });

  final PrivetState state;
  final ComposerAutocorrectController controller;
  final VoidCallback onBold;
  final VoidCallback onItalic;
  final ValueChanged<Color> onHighlight;
  final ValueChanged<String> onFont;
  final VoidCallback onClear;

  @override
  State<_ComposerFormatBar> createState() => _ComposerFormatBarState();
}

class _ComposerFormatBarState extends State<_ComposerFormatBar> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  TextFormat _selectionFormat() {
    final sel = widget.controller.selection;
    if (!sel.isValid || sel.isCollapsed) return TextFormat.empty;
    final text = widget.controller.text;
    final start = sel.start.clamp(0, text.length);
    final end = sel.end.clamp(0, text.length);
    return selectionFormat(widget.controller.formatRuns, start, end);
  }

  /// Font actually in effect here: the selection's own font if any, else the
  /// app-wide default the user last picked in the "Aa" menu.
  String get _effectiveFont {
    final selFont = _selectionFormat().fontFamily;
    if (selFont != null && selFont.isNotEmpty) return selFont;
    return widget.state.chatFontFamily;
  }

  Widget _barButton({
    required Widget child,
    required String tooltip,
    required VoidCallback onTap,
    bool active = false,
  }) {
    final bg = active
        ? PrivetTheme.signal.withValues(alpha: 0.22)
        : Colors.transparent;
    return Tooltip(
      message: tooltip,
      waitDuration: const Duration(milliseconds: 400),
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(8),
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          mouseCursor: SystemMouseCursors.click,
          onTap: onTap,
          child: SizedBox(
            width: 34,
            height: 34,
            child: Center(child: DefaultTextStyle.merge(child: child)),
          ),
        ),
      ),
    );
  }

  void _pickHighlight() {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    showMessageHighlightPicker(
      context,
      anchor: box.localToGlobal(Offset.zero) & box.size,
    ).then((color) {
      if (color == null) return;
      widget.onHighlight(color);
    });
  }

  void _pickFont() {
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final cur = _selectionFormat();
    final selFont = cur.fontFamily;
    showMessageFontPicker(
      context,
      anchor: box.localToGlobal(Offset.zero) & box.size,
      current: (selFont != null && selFont.isNotEmpty)
          ? selFont
          : widget.state.chatFontFamily,
    ).then((value) {
      if (value == null) return;
      // Format the current selection and keep the choice as the app-wide
      // default font for every chat (persists across restarts).
      widget.onFont(value);
      unawaited(widget.state.setChatFontFamily(value));
    });
  }

  @override
  Widget build(BuildContext context) {
    final cur = _selectionFormat();
    final eff = _effectiveFont;
    return Material(
      color: PrivetTheme.panelElevated,
      elevation: 12,
      shadowColor: Colors.black54,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: PrivetTheme.line),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _barButton(
              tooltip: 'Bold (Ctrl+B)',
              active: cur.bold,
              onTap: widget.onBold,
              child: Text(
                'B',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: cur.bold ? PrivetTheme.signal : PrivetTheme.paper,
                ),
              ),
            ),
            _barButton(
              tooltip: 'Italic (Ctrl+I)',
              active: cur.italic,
              onTap: widget.onItalic,
              child: Text(
                'I',
                style: TextStyle(
                  fontSize: 15,
                  fontStyle: FontStyle.italic,
                  fontWeight: FontWeight.w600,
                  color: cur.italic ? PrivetTheme.signal : PrivetTheme.paper,
                ),
              ),
            ),
            _barButton(
              tooltip: 'Color',
              active: cur.background != null,
              onTap: _pickHighlight,
              child: Icon(
                Icons.border_color_rounded,
                size: 18,
                color: cur.background != null
                    ? PrivetTheme.signal
                    : PrivetTheme.paper,
              ),
            ),
            _barButton(
              tooltip: 'Font family',
              active: eff.isNotEmpty,
              onTap: _pickFont,
              child: Text(
                'Aa',
                style: eff.isEmpty
                    ? TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: PrivetTheme.paper,
                      )
                    : messageFontStyle(
                        eff,
                        const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                        ),
                      ).copyWith(color: PrivetTheme.signal),
              ),
            ),
            Container(
              width: 1,
              height: 22,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              color: PrivetTheme.line,
            ),
            _barButton(
              tooltip: 'Clear formatting',
              onTap: widget.onClear,
              child: Icon(
                Icons.format_clear_rounded,
                size: 18,
                color: PrivetTheme.mist,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
