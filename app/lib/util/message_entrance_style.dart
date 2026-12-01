/// How new chat bubbles enter the list. Device-local preference.
enum MessageEntranceStyle {
  /// Current default: side slide + light scale, no fade (vsync-smooth).
  slide,

  /// Faster punch: fade + scale overshoot + short slide (~260 ms).
  pop,

  /// Rise from the composer / bottom with a soft fade.
  rise,

  /// Gentle fade only — minimal motion.
  soft,

  /// Instant appear.
  off;

  String get id => name;

  String get label => switch (this) {
        MessageEntranceStyle.slide => 'Slide',
        MessageEntranceStyle.pop => 'Pop',
        MessageEntranceStyle.rise => 'Rise',
        MessageEntranceStyle.soft => 'Soft',
        MessageEntranceStyle.off => 'Off',
      };

  String get blurb => switch (this) {
        MessageEntranceStyle.slide => 'Glides in from the side',
        MessageEntranceStyle.pop => 'Quick scale punch',
        MessageEntranceStyle.rise => 'Up from the composer',
        MessageEntranceStyle.soft => 'Gentle fade only',
        MessageEntranceStyle.off => 'No motion',
      };

  static const defaultStyle = MessageEntranceStyle.slide;

  static MessageEntranceStyle fromStorage(String? raw) {
    for (final s in MessageEntranceStyle.values) {
      if (s.id == raw) return s;
    }
    return defaultStyle;
  }
}
