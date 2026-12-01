import 'package:flutter/material.dart';

import '../util/message_entrance_style.dart';

export '../util/message_entrance_style.dart';

/// One-shot entrance for a freshly arrived chat bubble.
///
/// Motion follows [style] (Profile → Appearance). Send and receive share the
/// same curves; only the horizontal direction flips for own vs peer.
///
/// [id] must stay stable across optimistic→ack (parent maps server id → client
/// id). Already-played ids skip so a remount cannot restart or snap.
class MessageEntrance extends StatefulWidget {
  const MessageEntrance({
    super.key,
    required this.id,
    required this.mine,
    required this.createdAt,
    required this.style,
    required this.child,
  });

  final String id;
  final bool mine;
  final DateTime createdAt;
  final MessageEntranceStyle style;
  final Widget child;

  static final Set<String> _played = <String>{};

  static void resetPlayed() => _played.clear();

  static void markPlayed(Iterable<String> ids) => _played.addAll(ids);

  @override
  State<MessageEntrance> createState() => _MessageEntranceState();
}

class _MessageEntranceState extends State<MessageEntrance>
    with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  bool _playing = false;

  Duration get _duration => switch (widget.style) {
        MessageEntranceStyle.slide => const Duration(milliseconds: 380),
        MessageEntranceStyle.pop => const Duration(milliseconds: 260),
        MessageEntranceStyle.rise => const Duration(milliseconds: 340),
        MessageEntranceStyle.soft => const Duration(milliseconds: 280),
        MessageEntranceStyle.off => Duration.zero,
      };

  @override
  void initState() {
    super.initState();
    if (widget.style == MessageEntranceStyle.off) return;

    final age = DateTime.now().difference(widget.createdAt).abs();
    final fresh = age <= const Duration(seconds: 4);
    if (!fresh || MessageEntrance._played.contains(widget.id)) {
      return;
    }
    MessageEntrance._played.add(widget.id);
    _playing = true;
    final controller = AnimationController(vsync: this, duration: _duration);
    _controller = controller;
    controller.addStatusListener((status) {
      if (status == AnimationStatus.completed && mounted) {
        setState(() => _playing = false);
      }
    });
    controller.forward();
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  Alignment get _anchor =>
      widget.mine ? Alignment.bottomRight : Alignment.bottomLeft;

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (!_playing || controller == null) {
      return widget.child;
    }

    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: controller,
        child: widget.child,
        builder: (context, child) {
          final v = controller.value.clamp(0.0, 1.0);
          return switch (widget.style) {
            MessageEntranceStyle.slide => _slide(v, child!),
            MessageEntranceStyle.pop => _pop(v, child!),
            MessageEntranceStyle.rise => _rise(v, child!),
            MessageEntranceStyle.soft => _soft(v, child!),
            MessageEntranceStyle.off => child!,
          };
        },
      ),
    );
  }

  /// Side glide — mostly horizontal travel, almost no scale.
  Widget _slide(double v, Widget child) {
    final t = Curves.easeOutCubic.transform(v);
    final dx = (1 - t) * (widget.mine ? 56.0 : -56.0);
    return Transform.translate(
      offset: Offset(dx, 0),
      child: child,
    );
  }

  /// Scale punch in place — no side travel, visible overshoot + quick fade.
  Widget _pop(double v, Widget child) {
    final t = Curves.easeOutBack.transform(v);
    final opacity = Curves.easeOut.transform((v * 2.2).clamp(0.0, 1.0));
    // easeOutBack overshoots past 1 → scale peaks ~1.08 then settles.
    final scale = (0.55 + 0.45 * t).clamp(0.5, 1.1);
    final dy = (1 - v) * 8.0;
    return Opacity(
      opacity: opacity,
      child: Transform.translate(
        offset: Offset(0, dy),
        child: Transform.scale(
          scale: scale,
          alignment: Alignment.center,
          filterQuality: FilterQuality.low,
          child: child,
        ),
      ),
    );
  }

  /// Up from the composer edge.
  Widget _rise(double v, Widget child) {
    final t = Curves.easeOutCubic.transform(v);
    final opacity = Curves.easeOut.transform((v / 0.55).clamp(0.0, 1.0));
    final dy = (1 - t) * 28.0;
    final scale = 0.94 + 0.06 * t;
    return Opacity(
      opacity: opacity,
      child: Transform.translate(
        offset: Offset(0, dy),
        child: Transform.scale(
          scale: scale,
          alignment: _anchor,
          filterQuality: FilterQuality.low,
          child: child,
        ),
      ),
    );
  }

  /// Fade only.
  Widget _soft(double v, Widget child) {
    final t = Curves.easeOut.transform(v);
    return Opacity(opacity: t, child: child);
  }
}
