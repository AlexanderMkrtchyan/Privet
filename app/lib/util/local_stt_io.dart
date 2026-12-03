import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// On-device Whisper (whisper.cpp) for Linux desktop. Looks next to the
/// installed binary: `~/Apps/privet/whisper/whisper-cli` + `ggml-tiny.bin`.
Future<bool> localSttAvailable() async {
  final dir = await _whisperDir();
  if (dir == null) return false;
  return File(p.join(dir.path, 'whisper-cli')).existsSync() &&
      File(p.join(dir.path, 'ggml-tiny.bin')).existsSync();
}

/// Returns transcript text, or null when Whisper is not installed / fails.
Future<String?> transcribeLocally({
  required List<int> bytes,
  required String filename,
  required String mimeType,
}) async {
  final dir = await _whisperDir();
  if (dir == null) return null;
  final cli = File(p.join(dir.path, 'whisper-cli'));
  final model = File(p.join(dir.path, 'ggml-tiny.bin'));
  if (!cli.existsSync() || !model.existsSync()) return null;
  if (bytes.isEmpty) return null;

  final tmp = await getTemporaryDirectory();
  final stamp = DateTime.now().microsecondsSinceEpoch;
  final safeName = filename.trim().isEmpty ? 'voice.wav' : p.basename(filename);
  final rawPath = p.join(tmp.path, 'privet-stt-raw-$stamp-$safeName');
  final wavPath = p.join(tmp.path, 'privet-stt-$stamp.wav');
  final rawFile = File(rawPath);
  await rawFile.writeAsBytes(
    bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    flush: true,
  );

  try {
    final prepared = await _ensureWav16kMono(
      inputPath: rawPath,
      outputPath: wavPath,
      mimeType: mimeType,
    );
    if (prepared == null) return null;

    final result = await Process.run(
      cli.path,
      [
        '-m', model.path,
        '-f', prepared,
        // English-only — Russian is out of scope for the coach / STT path.
        '-l', 'en',
        '-nt',
        '-np',
        '-ng', // CPU — reliable on hybrid GPU boxes
        '-t', '4',
      ],
      workingDirectory: dir.path,
      environment: {
        ...Platform.environment,
        'LD_LIBRARY_PATH': [
          dir.path,
          if ((Platform.environment['LD_LIBRARY_PATH'] ?? '').isNotEmpty)
            Platform.environment['LD_LIBRARY_PATH']!,
        ].join(':'),
      },
    );
    if (result.exitCode != 0) return null;
    final text = _cleanTranscript(result.stdout?.toString() ?? '');
    return text;
  } catch (_) {
    return null;
  } finally {
    try {
      await rawFile.delete();
    } catch (_) {}
    try {
      await File(wavPath).delete();
    } catch (_) {}
  }
}

Future<Directory?> _whisperDir() async {
  // Prefer sibling of the running binary (local install layout).
  try {
    final exe = File(Platform.resolvedExecutable);
    final sibling = Directory(p.join(exe.parent.path, 'whisper'));
    if (await sibling.exists()) return sibling;
  } catch (_) {}

  final home = Platform.environment['HOME'];
  if (home != null && home.isNotEmpty) {
    final apps = Directory(p.join(home, 'Apps', 'privet', 'whisper'));
    if (await apps.exists()) return apps;
    final share = Directory(p.join(home, '.local', 'share', 'privet', 'whisper'));
    if (await share.exists()) return share;
  }
  final override = Platform.environment['PRIVET_WHISPER_DIR'];
  if (override != null && override.isNotEmpty) {
    final d = Directory(override);
    if (await d.exists()) return d;
  }
  return null;
}

/// Whisper likes 16 kHz mono WAV. Remux via ffmpeg when needed.
Future<String?> _ensureWav16kMono({
  required String inputPath,
  required String outputPath,
  required String mimeType,
}) async {
  final lower = mimeType.toLowerCase();
  final alreadyWav = lower.contains('wav') || inputPath.toLowerCase().endsWith('.wav');
  // Even WAV from the recorder may be 44.1 kHz — normalize cheaply.
  final ffmpeg = await _which('ffmpeg');
  if (ffmpeg == null) {
    return alreadyWav ? inputPath : null;
  }
  final result = await Process.run(ffmpeg, [
    '-y',
    '-i',
    inputPath,
    '-ac',
    '1',
    '-ar',
    '16000',
    '-c:a',
    'pcm_s16le',
    '-f',
    'wav',
    outputPath,
  ]);
  if (result.exitCode != 0) {
    return alreadyWav ? inputPath : null;
  }
  return outputPath;
}

Future<String?> _which(String name) async {
  final result = await Process.run('which', [name]);
  if (result.exitCode != 0) return null;
  final path = result.stdout.toString().trim();
  return path.isEmpty ? null : path;
}

String _cleanTranscript(String raw) {
  var t = raw.trim();
  // whisper-cli -np still sometimes leaves a leading blank line.
  final lines = t
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.isNotEmpty)
      .where((l) => !l.startsWith('whisper_'))
      .where((l) => !l.startsWith('ggml_'))
      .toList();
  t = lines.join(' ').trim();
  if ((t.startsWith('"') && t.endsWith('"')) ||
      (t.startsWith('«') && t.endsWith('»'))) {
    t = t.substring(1, t.length - 1).trim();
  }
  final lower = t.toLowerCase();
  if (lower == '[blank_audio]' ||
      lower == '(blank_audio)' ||
      lower == 'blank_audio' ||
      lower == '(no speech)' ||
      lower == '[no speech]') {
    return '';
  }
  return t;
}
