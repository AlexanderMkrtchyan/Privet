/// Call-sound asset paths (relative to the Flutter `assets/` root).
/// Used by both native ([AssetSource]) and web (URL under `/assets/…`).

const incomingCallAssetMp3 = 'sounds/incoming_call.mp3';
const incomingCallAssetWav = 'sounds/incoming_call.wav';

/// One selectable incoming-message ding.
class MessageSoundOption {
  const MessageSoundOption({
    required this.id,
    required this.title,
    required this.subtitle,
    required this.assetWav,
    required this.assetMp3,
  });

  final String id;
  final String title;
  final String subtitle;
  final String assetWav;
  final String assetMp3;
}

const defaultMessageSoundId = 'classic';

/// Incoming message tones shown in Settings.
const messageSoundOptions = <MessageSoundOption>[
  MessageSoundOption(
    id: 'classic',
    title: 'Classic',
    subtitle: 'Current Privet ding',
    assetWav: 'sounds/message/classic.wav',
    assetMp3: 'sounds/message/classic.mp3',
  ),
  MessageSoundOption(
    id: 'soft_rise',
    title: 'Soft rise',
    subtitle: 'Two soft tones rising',
    assetWav: 'sounds/message/soft_rise.wav',
    assetMp3: 'sounds/message/soft_rise.mp3',
  ),
  MessageSoundOption(
    id: 'glass_ping',
    title: 'Glass ping',
    subtitle: 'Single glass ping',
    assetWav: 'sounds/message/glass_ping.wav',
    assetMp3: 'sounds/message/glass_ping.mp3',
  ),
  MessageSoundOption(
    id: 'marimba',
    title: 'Marimba',
    subtitle: 'Double marimba hit',
    assetWav: 'sounds/message/marimba.wav',
    assetMp3: 'sounds/message/marimba.mp3',
  ),
  MessageSoundOption(
    id: 'crystal',
    title: 'Crystal',
    subtitle: 'Bright crystal with echo',
    assetWav: 'sounds/message/crystal.wav',
    assetMp3: 'sounds/message/crystal.mp3',
  ),
  MessageSoundOption(
    id: 'soft_drop',
    title: 'Soft drop',
    subtitle: 'High then low, friendly',
    assetWav: 'sounds/message/soft_drop.wav',
    assetMp3: 'sounds/message/soft_drop.mp3',
  ),
  MessageSoundOption(
    id: 'warm_knock',
    title: 'Warm knock',
    subtitle: 'Warm muted knock',
    assetWav: 'sounds/message/warm_knock.wav',
    assetMp3: 'sounds/message/warm_knock.mp3',
  ),
  MessageSoundOption(
    id: 'beep',
    title: 'Beep',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/beep.wav',
    assetMp3: 'sounds/message/beep.mp3',
  ),
  MessageSoundOption(
    id: 'chirp',
    title: 'Chirp',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/chirp.wav',
    assetMp3: 'sounds/message/chirp.mp3',
  ),
  MessageSoundOption(
    id: 'crystal_phone',
    title: 'Crystal (phone)',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/crystal_phone.wav',
    assetMp3: 'sounds/message/crystal_phone.mp3',
  ),
  MessageSoundOption(
    id: 'fade_in',
    title: 'Fade in',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/fade_in.wav',
    assetMp3: 'sounds/message/fade_in.mp3',
  ),
  MessageSoundOption(
    id: 'frog',
    title: 'Frog',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/frog.wav',
    assetMp3: 'sounds/message/frog.mp3',
  ),
  MessageSoundOption(
    id: 'harp',
    title: 'Harp',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/harp.wav',
    assetMp3: 'sounds/message/harp.mp3',
  ),
  MessageSoundOption(
    id: 'moment',
    title: 'Moment',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/moment.wav',
    assetMp3: 'sounds/message/moment.mp3',
  ),
  MessageSoundOption(
    id: 'wind_chime',
    title: 'Wind chimes',
    subtitle: 'From phone notifications',
    assetWav: 'sounds/message/wind_chime.wav',
    assetMp3: 'sounds/message/wind_chime.mp3',
  ),
];

final Map<String, MessageSoundOption> _messageSoundById = {
  for (final o in messageSoundOptions) o.id: o,
};

String resolveMessageSoundId(String? id) {
  if (id != null && _messageSoundById.containsKey(id)) return id;
  return defaultMessageSoundId;
}

MessageSoundOption messageSoundOption(String? id) {
  return _messageSoundById[resolveMessageSoundId(id)]!;
}

String messageSoundAssetWav(String? id) => messageSoundOption(id).assetWav;

String messageSoundAssetMp3(String? id) => messageSoundOption(id).assetMp3;

/// Android `res/raw` name (no extension) for the OS notification channel.
String messageSoundAndroidRaw(String? id) =>
    'msg_${resolveMessageSoundId(id)}';

/// Classical pieces for outgoing ringback — one is picked at random each time.
const outgoingCallAssets = <String>[
  'sounds/outgoing/01.mp3',
  'sounds/outgoing/02.mp3',
  'sounds/outgoing/03.mp3',
  'sounds/outgoing/04.mp3',
  'sounds/outgoing/05.mp3',
  'sounds/outgoing/06.mp3',
  'sounds/outgoing/07.mp3',
  'sounds/outgoing/08.mp3',
  'sounds/outgoing/09.mp3',
  'sounds/outgoing/10.mp3',
  'sounds/outgoing/11.mp3',
  'sounds/outgoing/12.mp3',
  'sounds/outgoing/13.mp3',
  'sounds/outgoing/14.mp3',
  'sounds/outgoing/15.mp3',
  'sounds/outgoing/16.mp3',
  'sounds/outgoing/17.mp3',
  'sounds/outgoing/18.mp3',
  'sounds/outgoing/19.mp3',
  'sounds/outgoing/20.mp3',
  'sounds/outgoing/21.mp3',
  'sounds/outgoing/22.mp3',
  'sounds/outgoing/23.mp3',
  'sounds/outgoing/24.mp3',
  'sounds/outgoing/25.mp3',
  'sounds/outgoing/26.mp3',
  'sounds/outgoing/27.mp3',
  'sounds/outgoing/28.mp3',
  'sounds/outgoing/29.mp3',
  'sounds/outgoing/30.mp3',
  'sounds/outgoing/31.mp3',
  'sounds/outgoing/32.mp3',
  'sounds/outgoing/33.mp3',
  'sounds/outgoing/34.mp3',
  'sounds/outgoing/35.mp3',
  'sounds/outgoing/36.mp3',
  'sounds/outgoing/37.mp3',
  'sounds/outgoing/38.mp3',
  'sounds/outgoing/39.mp3',
  'sounds/outgoing/40.mp3',
  'sounds/outgoing/41.mp3',
  'sounds/outgoing/42.mp3',
  'sounds/outgoing/43.mp3',
  'sounds/outgoing/44.mp3',
  'sounds/outgoing/45.mp3',
  'sounds/outgoing/46.mp3',
  'sounds/outgoing/47.mp3',
  'sounds/outgoing/48.mp3',
  'sounds/outgoing/49.mp3',
  'sounds/outgoing/50.mp3',
  'sounds/outgoing/51.mp3',
  'sounds/outgoing/52.mp3',
  'sounds/outgoing/53.mp3',
  'sounds/outgoing/54.mp3',
  'sounds/outgoing/55.mp3',
  'sounds/outgoing/56.mp3',
  'sounds/outgoing/57.mp3',
  'sounds/outgoing/58.mp3',
];
