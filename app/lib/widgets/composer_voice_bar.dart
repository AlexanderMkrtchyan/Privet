import 'dart:async';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';

import '../theme.dart';
import '../util/duration_format.dart';
import '../util/voice_playback_source.dart';

enum VoiceTranscriptStatus { idle, loading, ready, failed }

enum VoiceSendMode { audioOnly, textOnly, both }

/// Staged voice message waiting to be sent from the composer.
///
/// Immutable on purpose: the composer bar syncs its text field from
/// [didUpdateWidget], which only sees a change when this instance is replaced.
class VoiceDraft {
  const VoiceDraft({
    required this.bytes,
    required this.filename,
    required this.mimeType,
    this.transcript = '',
    this.transcriptStatus = VoiceTranscriptStatus.idle,
    this.transcriptError,
  });

  final Uint8List bytes;
  final String filename;
  final String mimeType;
  final String transcript;
  final VoiceTranscriptStatus transcriptStatus;
  final String? transcriptError;

  bool get hasTranscript => transcript.trim().isNotEmpty;

  VoiceDraft copyWith({
    String? transcript,
    VoiceTranscriptStatus? transcriptStatus,
    String? transcriptError,
    bool clearTranscriptError = false,
  }) {
    return VoiceDraft(
      bytes: bytes,
      filename: filename,
      mimeType: mimeType,
      transcript: transcript ?? this.transcript,
      transcriptStatus: transcriptStatus ?? this.transcriptStatus,
      transcriptError: clearTranscriptError
          ? null
          : (transcriptError ?? this.transcriptError),
    );
  }
}

/// Live recording strip — pulsing mic, level bars, elapsed time, cancel.
class ComposerVoiceRecordingBar extends StatelessWidget {
  const ComposerVoiceRecordingBar({
    super.key,
    required this.elapsed,
    required this.levels,
    required this.onCancel,
    this.embedded = false,
  });

  final Duration elapsed;
  final List<double> levels;
  final VoidCallback onCancel;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    return _VoiceComposerShell(
      embedded: embedded,
      child: Row(
        children: [
          _PulsingMic(),
          const SizedBox(width: 10),
          Expanded(
            child: _LevelBars(levels: levels, active: true),
          ),
          const SizedBox(width: 10),
          Text(
            formatVoiceDuration(elapsed),
            style: GoogleFonts.ibmPlexSans(
              fontFeatures: const [FontFeature.tabularFigures()],
              fontWeight: FontWeight.w600,
              color: PrivetTheme.danger,
            ),
          ),
          IconButton(
            tooltip: 'Cancel recording',
            onPressed: onCancel,
            icon: const Icon(Icons.close_rounded),
            color: PrivetTheme.mist,
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}

/// Staged voice clip — transcript on top, audio under it.
/// Row-trailing send buttons: text-only / audio-only. Composer big send = both.
/// Ctrl/Cmd+Enter in the transcript field also sends text only.
class ComposerVoiceDraftBar extends StatefulWidget {
  const ComposerVoiceDraftBar({
    super.key,
    required this.draft,
    required this.onTranscriptChanged,
    required this.onSendText,
    required this.onSendAudio,
    this.embedded = false,
  });

  final VoiceDraft draft;
  final ValueChanged<String> onTranscriptChanged;
  final VoidCallback onSendText;
  final VoidCallback onSendAudio;
  final bool embedded;

  @override
  State<ComposerVoiceDraftBar> createState() => _ComposerVoiceDraftBarState();
}

class _ComposerVoiceDraftBarState extends State<ComposerVoiceDraftBar> {
  final _player = AudioPlayer();
  late final TextEditingController _transcriptCtrl;
  late final FocusNode _transcriptFocus;
  Source? _source;
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;
  bool _playing = false;
  bool _completed = false;
  bool _ready = false;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<void>? _completeSub;
  StreamSubscription<Duration>? _durationSub;

  @override
  void initState() {
    super.initState();
    _transcriptCtrl = TextEditingController(text: widget.draft.transcript);
    // Ctrl+Enter must live on this FocusNode — EditableText keeps primary
    // focus, so parent Focus/Shortcuts often never see the key.
    _transcriptFocus = FocusNode(onKeyEvent: _onTranscriptKeyEvent);
    unawaited(_prepare());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _transcriptFocus.requestFocus();
    });
  }

  void _flushAndSendText() {
    // Parent reads [_draftVoice.transcript] — push the field first so a
    // Ctrl+Enter right after typing / STT does not send a stale string.
    widget.onTranscriptChanged(_transcriptCtrl.text);
    widget.onSendText();
  }

  KeyEventResult _onTranscriptKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final isEnter = event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (!isEnter) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (!(keys.isControlPressed || keys.isMetaPressed)) {
      return KeyEventResult.ignored;
    }
    _flushAndSendText();
    return KeyEventResult.handled;
  }

  @override
  void didUpdateWidget(covariant ComposerVoiceDraftBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.draft.bytes, widget.draft.bytes)) {
      unawaited(_prepare());
    }
    // Keep the editable field in sync when STT finishes (or is edited
    // elsewhere). Compare identity+content so a replaced [VoiceDraft] always
    // refreshes the controller even if the previous instance was mutated.
    if (oldWidget.draft.transcript != widget.draft.transcript ||
        oldWidget.draft.transcriptStatus != widget.draft.transcriptStatus) {
      if (_transcriptCtrl.text != widget.draft.transcript) {
        _transcriptCtrl.value = TextEditingValue(
          text: widget.draft.transcript,
          selection: TextSelection.collapsed(
            offset: widget.draft.transcript.length,
          ),
        );
      }
    }
  }

  Future<void> _prepare() async {
    await _stopPlayback();
    final source = await voicePlaybackSource(
      widget.draft.bytes,
      widget.draft.mimeType,
    );
    if (!mounted) {
      disposeVoicePlaybackSource(source);
      return;
    }
    _source = source;
    // On web the duration is only reported once the media actually starts
    // playing, so listen for it instead of relying only on getDuration().
    _durationSub = _player.onDurationChanged.listen((duration) {
      if (!mounted || duration <= Duration.zero) return;
      setState(() => _duration = duration);
    });
    await _player.setSource(source);
    final duration = await _player.getDuration();
    if (!mounted) return;
    setState(() {
      if (duration != null && duration > Duration.zero) {
        _duration = duration;
      }
      _position = Duration.zero;
      _completed = false;
      _ready = true;
    });
  }

  Future<void> _stopPlayback() async {
    await _positionSub?.cancel();
    await _completeSub?.cancel();
    await _durationSub?.cancel();
    _positionSub = null;
    _completeSub = null;
    _durationSub = null;
    await _player.stop();
    disposeVoicePlaybackSource(_source);
    _source = null;
    if (mounted) {
      setState(() {
        _playing = false;
        _position = Duration.zero;
        _completed = false;
      });
    }
  }

  Future<void> _togglePlayback() async {
    if (!_ready || _source == null) return;
    if (_playing) {
      await _player.pause();
      if (mounted) setState(() => _playing = false);
      return;
    }
    // Once the clip has played to the end, audioplayers releases the source
    // (ReleaseMode.release), so resume() is a silent no-op. Always restart a
    // finished clip with a fresh play() call — same as the in-chat voice
    // bubble, which replays reliably.
    final atEnd =
        _completed || (_duration > Duration.zero && _position >= _duration);
    if (atEnd) {
      _completed = false;
      if (mounted) setState(() => _position = Duration.zero);
      await _player.play(_source!);
    } else if (_position > Duration.zero) {
      await _player.resume();
    } else {
      await _player.play(_source!);
    }
    if (!mounted) return;
    setState(() => _playing = true);
    await _positionSub?.cancel();
    await _completeSub?.cancel();
    _positionSub = _player.onPositionChanged.listen((next) {
      if (!mounted) return;
      setState(() => _position = next);
    });
    _completeSub = _player.onPlayerComplete.listen((_) async {
      if (!mounted) return;
      setState(() {
        _playing = false;
        _completed = true;
        // If the duration is still unknown, keep the last reported position
        // instead of collapsing the progress bar to zero.
        if (_duration > Duration.zero) {
          _position = _duration;
        }
      });
    });
  }

  Future<void> _seekFraction(double fraction) async {
    if (!_ready || _duration <= Duration.zero) return;
    final target = Duration(
      milliseconds: (_duration.inMilliseconds * fraction).round(),
    );
    await _player.seek(target);
    if (mounted) setState(() => _position = target);
  }

  @override
  void dispose() {
    unawaited(_stopPlayback());
    _transcriptFocus.dispose();
    _transcriptCtrl.dispose();
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final total = _duration > Duration.zero ? _duration : _position;
    final progress = total.inMilliseconds == 0
        ? 0.0
        : (_position.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
    final status = widget.draft.transcriptStatus;
    final loading = status == VoiceTranscriptStatus.loading;
    final hasText = _transcriptCtrl.text.trim().isNotEmpty ||
        widget.draft.hasTranscript;

    return _VoiceComposerShell(
      embedded: widget.embedded,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: _TranscriptField(
                  controller: _transcriptCtrl,
                  focusNode: _transcriptFocus,
                  status: status,
                  error: widget.draft.transcriptError,
                  onChanged: (value) {
                    widget.onTranscriptChanged(value);
                    setState(() {});
                  },
                  onCtrlEnter: _flushAndSendText,
                ),
              ),
              const SizedBox(width: 6),
              _RowSendButton(
                tooltip: 'Send text only (Ctrl+Enter)',
                icon: Icons.short_text_rounded,
                onPressed: hasText && !loading ? _flushAndSendText : null,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Material(
                color: PrivetTheme.signal.withValues(alpha: 0.14),
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: _togglePlayback,
                  child: SizedBox(
                    width: 40,
                    height: 40,
                    child: Icon(
                      _playing
                          ? Icons.pause_rounded
                          : Icons.play_arrow_rounded,
                      color: PrivetTheme.signal,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: _PlaybackTrack(
                  progress: progress,
                  active: _playing,
                  onSeek: _seekFraction,
                ),
              ),
              const SizedBox(width: 10),
              Text(
                formatVoiceDuration(_playing || _position > Duration.zero
                    ? _position
                    : total),
                style: GoogleFonts.ibmPlexSans(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  fontWeight: FontWeight.w600,
                  color: PrivetTheme.paper,
                ),
              ),
              const SizedBox(width: 6),
              _RowSendButton(
                tooltip: 'Send audio only',
                icon: Icons.mic_rounded,
                onPressed: loading ? null : widget.onSendAudio,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TranscriptField extends StatelessWidget {
  const _TranscriptField({
    required this.controller,
    required this.focusNode,
    required this.status,
    required this.onChanged,
    this.onCtrlEnter,
    this.error,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoiceTranscriptStatus status;
  final ValueChanged<String> onChanged;
  final VoidCallback? onCtrlEnter;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final loading = status == VoiceTranscriptStatus.loading;
    final failed = status == VoiceTranscriptStatus.failed;
    String? hint;
    if (loading) {
      hint = 'Transcribing…';
    } else if (failed) {
      hint = error?.isNotEmpty == true
          ? error
          : 'Could not transcribe — type English or send audio';
    } else {
      hint = 'English transcript · Ctrl+Enter = text only';
    }

    void fire() => onCtrlEnter?.call();

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): fire,
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): fire,
        const SingleActivator(LogicalKeyboardKey.numpadEnter, control: true):
            fire,
        const SingleActivator(LogicalKeyboardKey.numpadEnter, meta: true): fire,
      },
      child: TextField(
        controller: controller,
        focusNode: focusNode,
        onChanged: onChanged,
        minLines: 1,
        maxLines: 4,
        enabled: !loading,
        style: GoogleFonts.ibmPlexSans(
          fontSize: 14,
          height: 1.35,
          color: PrivetTheme.paper,
        ),
        cursorColor: PrivetTheme.signal,
        decoration: InputDecoration(
          isDense: true,
          hintText: hint,
          hintStyle: GoogleFonts.ibmPlexSans(
            fontSize: 13,
            color: failed
                ? PrivetTheme.danger.withValues(alpha: 0.85)
                : PrivetTheme.mist,
          ),
          prefixIcon: loading
              ? const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : null,
          prefixIconConstraints: loading
              ? const BoxConstraints(minWidth: 40, minHeight: 36)
              : null,
          contentPadding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
          filled: true,
          fillColor: PrivetTheme.ink.withValues(alpha: 0.28),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: PrivetTheme.line),
          ),
          disabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide:
                BorderSide(color: PrivetTheme.line.withValues(alpha: 0.6)),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: PrivetTheme.signal),
          ),
        ),
      ),
    );
  }
}

class _RowSendButton extends StatelessWidget {
  const _RowSendButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: enabled
            ? PrivetTheme.signal
            : PrivetTheme.signal.withValues(alpha: 0.28),
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          onTap: onPressed,
          borderRadius: BorderRadius.circular(12),
          mouseCursor:
              enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          child: SizedBox(
            width: 40,
            height: 40,
            child: Icon(
              icon,
              size: 20,
              color: PrivetTheme.onAccent.withValues(alpha: enabled ? 1 : 0.45),
            ),
          ),
        ),
      ),
    );
  }
}

class _VoiceComposerShell extends StatelessWidget {
  const _VoiceComposerShell({required this.child, this.embedded = false});

  final Widget child;
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    if (embedded) {
      return InputDecorator(
        isFocused: false,
        isEmpty: false,
        decoration: InputDecoration(
          isDense: true,
          contentPadding: const EdgeInsets.fromLTRB(8, 10, 4, 10),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: PrivetTheme.line),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: PrivetTheme.signal),
          ),
          filled: true,
          fillColor: PrivetTheme.ink.withValues(alpha: 0.35),
        ),
        child: child,
      );
    }
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      padding: const EdgeInsets.fromLTRB(10, 8, 2, 8),
      decoration: BoxDecoration(
        color: PrivetTheme.panelElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: PrivetTheme.line),
      ),
      child: child,
    );
  }
}

class _PulsingMic extends StatefulWidget {
  @override
  State<_PulsingMic> createState() => _PulsingMicState();
}

class _PulsingMicState extends State<_PulsingMic>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _pulse,
      builder: (context, child) {
        return Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: PrivetTheme.danger.withValues(
              alpha: 0.12 + (_pulse.value * 0.18),
            ),
          ),
          child: child,
        );
      },
      child: Icon(Icons.mic_rounded, color: PrivetTheme.danger),
    );
  }
}

class _LevelBars extends StatelessWidget {
  const _LevelBars({required this.levels, required this.active});

  final List<double> levels;
  final bool active;

  @override
  Widget build(BuildContext context) {
    const barCount = 28;
    final samples = List<double>.generate(barCount, (index) {
      if (levels.isEmpty) return active ? 0.12 : 0.08;
      final sourceIndex =
          ((index / barCount) * levels.length).floor().clamp(0, levels.length - 1);
      return levels[sourceIndex].clamp(0.08, 1.0);
    });

    return RepaintBoundary(
      child: SizedBox(
        height: 28,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            for (final level in samples) ...[
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 1),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 80),
                    height: 6 + (level * 18),
                    decoration: BoxDecoration(
                      color: active
                          ? PrivetTheme.danger
                              .withValues(alpha: 0.35 + level * 0.55)
                          : PrivetTheme.signal
                              .withValues(alpha: 0.25 + level * 0.55),
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _PlaybackTrack extends StatelessWidget {
  const _PlaybackTrack({
    required this.progress,
    required this.active,
    required this.onSeek,
  });

  final double progress;
  final bool active;
  final ValueChanged<double> onSeek;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (details) {
            final fraction = (details.localPosition.dx / constraints.maxWidth)
                .clamp(0.0, 1.0);
            onSeek(fraction);
          },
          onHorizontalDragUpdate: (details) {
            final fraction = (details.localPosition.dx / constraints.maxWidth)
                .clamp(0.0, 1.0);
            onSeek(fraction);
          },
          child: SizedBox(
            height: 24,
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  height: 4,
                  decoration: BoxDecoration(
                    color: PrivetTheme.line,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
                FractionallySizedBox(
                  widthFactor: progress.clamp(0.0, 1.0),
                  child: Container(
                    height: 4,
                    decoration: BoxDecoration(
                      color: active ? PrivetTheme.signal : PrivetTheme.mist,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment(progress * 2 - 1, 0),
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: PrivetTheme.signal,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: PrivetTheme.signal.withValues(alpha: 0.35),
                          blurRadius: 6,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
