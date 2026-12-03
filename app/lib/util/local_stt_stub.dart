/// Web / non-IO: no on-device Whisper.
Future<bool> localSttAvailable() async => false;

Future<String?> transcribeLocally({
  required List<int> bytes,
  required String filename,
  required String mimeType,
}) async =>
    null;
