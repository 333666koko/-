import 'dart:convert';
import 'dart:typed_data';

/// An isolated, replayable recording in the exact format emitted by
/// LunaRecorder. This is not a generic WAV importer or a storage authority.
/// No path, codec extension, or identity of a speaker can be inferred from it.
final class PocketVoiceClip {
  PocketVoiceClip._(this.wav);

  static const int maxWavBytes = 512 * 1024;
  static const int headerBytes = 44;
  static const int minPcmBytes = 9600; // native recorder minimum (0.3s)
  static const int sampleRate = 16000;
  static const int _blockAlign = 2; // signed 16-bit mono PCM
  static const int _byteRate = sampleRate * _blockAlign;
  static const int _maxEncodedLength = ((maxWavBytes + 2) ~/ 3) * 4;

  /// Owned, immutable snapshot of the whole recording, including WAV header.
  final Uint8List wav;

  Duration get duration => Duration(
    microseconds:
        (wav.length - headerBytes) * Duration.microsecondsPerSecond ~/ _byteRate,
  );

  factory PocketVoiceClip.fromWav(Uint8List wav) {
    // Bound the allocation as well as the eventual archive entry.
    if (wav.length < headerBytes + minPcmBytes ||
        wav.length > maxWavBytes ||
        (wav.length - headerBytes) % _blockAlign != 0) {
      throw const FormatException('invalid pocket voice size');
    }
    final bytes = Uint8List.fromList(wav);
    final data = ByteData.sublistView(bytes);
    int u32(int offset) => data.getUint32(offset, Endian.little);
    int u16(int offset) => data.getUint16(offset, Endian.little);
    bool tag(int offset, String name) {
      for (var i = 0; i < name.length; i++) {
        if (bytes[offset + i] != name.codeUnitAt(i)) return false;
      }
      return true;
    }

    // The native writer emits only one fixed-size fmt chunk, followed by
    // exactly one data chunk. Reject unknown chunks, unbounded streaming
    // lengths, trailing bytes, partial samples and contradictory metadata.
    if (!tag(0, 'RIFF') ||
        u32(4) != bytes.length - 8 ||
        !tag(8, 'WAVE') ||
        !tag(12, 'fmt ') ||
        u32(16) != 16 ||
        u16(20) != 1 ||
        u16(22) != 1 ||
        u32(24) != sampleRate ||
        u32(28) != _byteRate ||
        u16(32) != _blockAlign ||
        u16(34) != 16 ||
        !tag(36, 'data') ||
        u32(40) != bytes.length - headerBytes) {
      throw const FormatException('invalid pocket voice WAV');
    }
    return PocketVoiceClip._(bytes.asUnmodifiableView());
  }

  /// Rehydrate only a canonical, bounded base64 WAV, not a file reference.
  factory PocketVoiceClip.fromJson(Object? raw) {
    if (raw is! Map || raw.length != 1) {
      throw const FormatException('invalid pocket voice entry');
    }
    final encoded = raw['wav'];
    if (encoded is! String ||
        encoded.isEmpty ||
        encoded.length > _maxEncodedLength ||
        encoded.length % 4 != 0) {
      throw const FormatException('invalid pocket voice encoding size');
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      // Native decoder errors can include the original encoded input. Keep
      // errors suitable for reporting without including the recording.
      throw const FormatException('invalid pocket voice encoding');
    }
    final clip = PocketVoiceClip.fromWav(bytes);
    if (base64Encode(clip.wav) != encoded) {
      throw const FormatException('noncanonical pocket voice encoding');
    }
    return clip;
  }

  Map<String, Object?> toJson() => {'wav': base64Encode(wav)};
}
