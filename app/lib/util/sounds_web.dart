// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use

import 'dart:async';
import 'dart:convert';
import 'dart:html' as html;
import 'dart:math' as math;
import 'dart:typed_data';

import 'sounds_catalog.dart';

html.AudioElement? _ringEl;
html.AudioElement? _outEl;
html.AudioElement? _msgEl;
html.AudioElement? _unlockEl;
StreamSubscription<html.Event>? _outEndedSub;
bool _ringing = false;
bool _outgoing = false;
bool _unlocked = false;
/// Once peers are connected, never restart ring/ringback until the call ends.
bool _tonesSuppressed = false;
bool _msgPrimed = false;
bool _callAudioPrimed = false;
int _outgoingGen = 0;
DateTime? _lastMsgPlayAt;
final Set<String> _recentMsgSoundKeys = <String>{};
final math.Random _rng = math.Random();
String _messageSoundId = defaultMessageSoundId;

/// Absolute URL — Chrome resolves relative asset paths inconsistently after
/// async media prompts; origin-absolute paths stay stable.
String _assetUrl(String assetPath) {
  final origin = html.window.location.origin;
  return '$origin/assets/assets/$assetPath';
}

String _messageSrc([String? id]) =>
    _assetUrl(messageSoundAssetMp3(id ?? _messageSoundId));

/// Keep the web player in sync with Settings.
void setActiveMessageSoundId(String id) {
  final next = resolveMessageSoundId(id);
  if (_messageSoundId == next) return;
  _messageSoundId = next;
  final el = _msgEl;
  if (el == null) return;
  try {
    el.pause();
  } catch (_) {}
  el
    ..src = _messageSrc(next)
    ..load();
  _msgPrimed = false;
}

html.AudioElement _messageAudio() {
  final existing = _msgEl;
  if (existing != null) return existing;
  final a = html.AudioElement()
    ..preload = 'auto'
    ..src = _messageSrc();
  _msgEl = a;
  return a;
}

html.AudioElement _unlockAudio() {
  final existing = _unlockEl;
  if (existing != null) return existing;
  final a = html.AudioElement()
    ..preload = 'auto'
    ..src = _silentDataUri;
  _unlockEl = a;
  return a;
}

html.AudioElement _ensureToneEl({
  required html.AudioElement? existing,
  required String role,
  required void Function(html.AudioElement) store,
}) {
  if (existing != null) return existing;
  final a = html.AudioElement()
    ..preload = 'auto'
    ..src = _silentDataUri;
  a.setAttribute('data-privet-tone', role);
  store(a);
  return a;
}

/// Under a user gesture: create + silent-play the message element once so the
/// first real ding is not a cold `play()` on a never-touched MP3 element.
/// Never touches the element while it is already playing (that aborted dings
/// and led to the old double-sound retry path).
void _primeMessageAudioIfIdle() {
  if (_msgPrimed) return;
  final a = _messageAudio();
  if (!a.paused) {
    // A real ding is in flight — treat as already primed.
    _msgPrimed = true;
    return;
  }
  _msgPrimed = true;
  a.volume = 0.001;
  unawaited(a.play().then((_) {
    // Only rewind if we are still in the silent prime (a real ding sets
    // volume to 1.0 before play).
    if (a.volume <= 0.01) {
      a.pause();
      a.currentTime = 0;
      a.volume = 1.0;
    }
  }).catchError((_) {
    _msgPrimed = false;
  }));
}

/// Chrome drops transient user activation across `getUserMedia` awaits.
/// Silent-play dedicated incoming/outgoing elements under a gesture so later
/// `play()` on those same elements is allowed.
void _primeCallAudioIfNeeded() {
  if (_callAudioPrimed) return;
  _callAudioPrimed = true;
  try {
    final ring = _ensureToneEl(
      existing: _ringEl,
      role: 'incoming',
      store: (a) => _ringEl = a,
    );
    final out = _ensureToneEl(
      existing: _outEl,
      role: 'outgoing',
      store: (a) => _outEl = a,
    );
    for (final a in [ring, out]) {
      a.volume = 0.001;
      unawaited(a.play().then((_) {
        if (a.volume <= 0.01) {
          a.pause();
          a.currentTime = 0;
        }
      }).catchError((_) {
        _callAudioPrimed = false;
      }));
    }
  } catch (_) {
    _callAudioPrimed = false;
  }
}

/// True when another tab already claimed this message ding (same origin).
bool _claimCrossTabSound(String key) {
  try {
    final storage = html.window.localStorage;
    final storageKey = 'privet.msgSound.$key';
    final now = DateTime.now().millisecondsSinceEpoch;
    final prevRaw = storage[storageKey];
    if (prevRaw != null) {
      final prev = int.tryParse(prevRaw);
      if (prev != null && now - prev < 2500) return false;
    }
    storage[storageKey] = '$now';
    // Best-effort cleanup of older keys so localStorage does not grow forever.
    if (_recentMsgSoundKeys.length > 40) {
      _recentMsgSoundKeys.clear();
    }
    return true;
  } catch (_) {
    return true;
  }
}

/// Call from any user gesture so later notify/ring tones are allowed.
void unlockNotificationAudio() {
  try {
    // Warm the message element on gesture. Unlocking only the silent WAV left
    // the first ding as a cold MP3 play (errors swallowed → no sound).
    _primeMessageAudioIfIdle();
    _primeCallAudioIfNeeded();

    if (_unlocked) return;
    final a = _unlockAudio();
    _unlocked = true;
    a
      ..volume = 0.001
      ..currentTime = 0;
    unawaited(a.play().then((_) {
      a.pause();
      a.currentTime = 0;
    }).catchError((_) {
      _unlocked = false;
    }));
  } catch (_) {}
}

void playMessageSound({String? messageId}) {
  try {
    final now = DateTime.now();
    final last = _lastMsgPlayAt;
    if (last != null && now.difference(last) < const Duration(milliseconds: 700)) {
      return;
    }
    final key = (messageId != null && messageId.isNotEmpty)
        ? messageId
        : 't-${now.millisecondsSinceEpoch}';
    if (_recentMsgSoundKeys.contains(key)) return;
    if (!_claimCrossTabSound(key)) return;
    _recentMsgSoundKeys.add(key);
    _lastMsgPlayAt = now;

    final a = _messageAudio();
    try {
      a.pause();
    } catch (_) {}
    final src = _messageSrc();
    if (a.currentSrc.isEmpty || !a.currentSrc.endsWith(messageSoundAssetMp3(_messageSoundId))) {
      a.src = src;
      a.load();
    }
    a
      ..volume = 1.0
      ..currentTime = 0;
    // Never retry-play on failure — a second play was the double-ding bug.
    // Autoplay unlock happens via unlockNotificationAudio on user gestures.
    unawaited(a.play().catchError((_) {}));
  } catch (_) {}
}

/// Settings preview — plays [id] once without message-id dedupe.
void previewMessageSound(String id) {
  try {
    final a = _messageAudio();
    try {
      a.pause();
    } catch (_) {}
    a
      ..src = _messageSrc(id)
      ..load()
      ..volume = 1.0
      ..currentTime = 0;
    unawaited(a.play().catchError((_) {}));
  } catch (_) {}
}

void startIncomingCallSound() {
  if (_tonesSuppressed) return;
  if (_ringing) return;
  _ringing = true;
  stopOutgoingCallSound();
  _killOrphanTones(keep: 'incoming');
  try {
    final el = _ensureToneEl(
      existing: _ringEl,
      role: 'incoming',
      store: (a) => _ringEl = a,
    );
    el
      ..loop = true
      ..volume = 0.55
      ..src = _assetUrl(incomingCallAssetMp3);
    el.load();
    unawaited(el.play().catchError((_) {}));
  } catch (_) {
    _ringing = false;
  }
}

void stopIncomingCallSound() {
  _ringing = false;
  _stopToneEl(_ringEl);
}

void playOutgoingCallSound() {
  if (_tonesSuppressed) return;
  if (_outgoing) return;
  _outgoing = true;
  stopIncomingCallSound();
  _killOrphanTones(keep: 'outgoing');
  _playRandomOutgoingTrack();
}

void _playRandomOutgoingTrack() {
  if (!_outgoing || _tonesSuppressed) return;
  final gen = ++_outgoingGen;
  try {
    unawaited(_outEndedSub?.cancel());
    _outEndedSub = null;

    final asset =
        outgoingCallAssets[_rng.nextInt(outgoingCallAssets.length)];
    final el = _ensureToneEl(
      existing: _outEl,
      role: 'outgoing',
      store: (a) => _outEl = a,
    );
    el
      ..loop = false
      ..preload = 'auto'
      ..volume = 0.45
      ..src = _assetUrl(asset);
    el.load();
    _outEndedSub = el.onEnded.listen((_) {
      _onOutgoingTrackFinished(gen);
    });
    unawaited(el.play().catchError((_) {
      // Autoplay blocked — retry after a beat (gesture may land later).
      _onOutgoingTrackFinished(gen);
    }));
  } catch (_) {
    _onOutgoingTrackFinished(gen);
  }
}

void _onOutgoingTrackFinished(int gen) {
  if (!_outgoing || gen != _outgoingGen || _tonesSuppressed) return;
  unawaited(Future<void>.delayed(const Duration(seconds: 1)).then((_) {
    if (!_outgoing || gen != _outgoingGen || _tonesSuppressed) return;
    _playRandomOutgoingTrack();
  }));
}

void stopOutgoingCallSound() {
  _outgoing = false;
  _outgoingGen++;
  unawaited(_outEndedSub?.cancel());
  _outEndedSub = null;
  _stopToneEl(_outEl);
}

/// Hard-stop every call tone (incoming + outgoing).
void stopAllCallSounds() {
  stopIncomingCallSound();
  stopOutgoingCallSound();
  _killOrphanTones();
}

/// Peers are connected — kill tones and block any restart until [allowCallTones].
void suppressCallTones() {
  _tonesSuppressed = true;
  _ringing = false;
  _outgoing = false;
  _outgoingGen++;
  unawaited(_outEndedSub?.cancel());
  _outEndedSub = null;
  _stopToneEl(_ringEl);
  _stopToneEl(_outEl);
  _killOrphanTones();
}

void allowCallTones() {
  _tonesSuppressed = false;
}

void playCallConnectedSound() {
  suppressCallTones();
  _playOnce(_connectedDataUri, volume: 0.45);
}

void _stopToneEl(html.AudioElement? el) {
  if (el == null) return;
  try {
    el.loop = false;
    el.pause();
    el.currentTime = 0;
    // Keep the element (Chrome autoplay unlock) but silence + unload media.
    el.removeAttribute('src');
    el.src = _silentDataUri;
    el.load();
  } catch (_) {}
}

/// Destroy any leftover call `<audio>` nodes so an old incoming loop cannot
/// keep playing while outgoing classical should be the only tone.
void _killOrphanTones({String? keep}) {
  try {
    for (final node in html.document.querySelectorAll('audio[data-privet-tone]')) {
      if (node is! html.AudioElement) continue;
      final el = node;
      final role = el.getAttribute('data-privet-tone');
      if (keep != null && role == keep) {
        if (identical(el, _ringEl) || identical(el, _outEl)) continue;
      }
      if (identical(el, _ringEl) || identical(el, _outEl)) {
        if (keep != null && role == keep) continue;
      }
      try {
        el.loop = false;
        el.volume = 0;
        el.pause();
        el.removeAttribute('src');
        el.src = '';
        el.load();
        el.remove();
      } catch (_) {}
    }
  } catch (_) {}
}

void _playOnce(String dataUri, {required double volume}) {
  try {
    final a = html.AudioElement()
      ..src = dataUri
      ..loop = false
      ..volume = volume;
    a.setAttribute('data-privet-tone', 'once');
    unawaited(a.play().then((_) {
      try {
        a.pause();
        a.src = '';
        a.load();
        a.remove();
      } catch (_) {}
    }).catchError((_) {}));
  } catch (_) {}
}

// --- Message tone: embedded MP3. Connected chirp: generated WAV. ---

String get _silentDataUri => _wavDataUri(_silenceWav(ms: 30));

String get _connectedDataUri => _wavDataUri(_buildToneWav(
      freqs: const [660.0, 880.0],
      pulseMs: 90,
      gapMs: 50,
      periodMs: 220,
      seconds: 1));

String _wavDataUri(Uint8List bytes) =>
    'data:audio/wav;base64,${base64Encode(bytes)}';

Uint8List _silenceWav({required int ms}) {
  const sampleRate = 22050;
  final total = (sampleRate * ms / 1000).round().clamp(1, sampleRate);
  return _wrapWav(Int16List(total), sampleRate);
}

Uint8List _buildToneWav({
  required List<double> freqs,
  required int pulseMs,
  required int gapMs,
  required int periodMs,
  required int seconds,
}) {
  const sampleRate = 22050;
  final total = sampleRate * seconds;
  final pcm = Int16List(total);
  final twoPi = 2 * math.pi;
  final seg = math.max(1, pulseMs ~/ freqs.length);
  for (var i = 0; i < total; i++) {
    final tMs = (i * 1000) ~/ sampleRate;
    final inPeriod = tMs % periodMs;
    if (inPeriod >= pulseMs) continue;
    final f = freqs[(inPeriod ~/ seg).clamp(0, freqs.length - 1)];
    final env = 0.35 *
        math.sin(math.pi * (inPeriod / pulseMs).clamp(0.0, 1.0));
    final sample =
        (math.sin(twoPi * f * i / sampleRate) * env * 32767).round();
    pcm[i] = sample.clamp(-32767, 32767);
  }
  assert(gapMs >= 0);
  return _wrapWav(pcm, sampleRate);
}

Uint8List _wrapWav(Int16List pcm, int sampleRate) {
  final dataSize = pcm.length * 2;
  final bytes = ByteData(44 + dataSize);
  void str(int offset, String s) {
    for (var i = 0; i < s.length; i++) {
      bytes.setUint8(offset + i, s.codeUnitAt(i));
    }
  }

  str(0, 'RIFF');
  bytes.setUint32(4, 36 + dataSize, Endian.little);
  str(8, 'WAVE');
  str(12, 'fmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little);
  bytes.setUint16(22, 1, Endian.little);
  bytes.setUint32(24, sampleRate, Endian.little);
  bytes.setUint32(28, sampleRate * 2, Endian.little);
  bytes.setUint16(32, 2, Endian.little);
  bytes.setUint16(34, 16, Endian.little);
  str(36, 'data');
  bytes.setUint32(40, dataSize, Endian.little);
  var o = 44;
  for (final s in pcm) {
    bytes.setInt16(o, s, Endian.little);
    o += 2;
  }
  return bytes.buffer.asUint8List();
}
