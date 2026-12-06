import 'dart:async';
import 'dart:typed_data';

import 'package:opus_codec/opus_codec.dart' as opus_lib;
import 'package:opus_codec_dart/opus_codec_dart.dart';
import 'package:record/record.dart';

/// Captures the phone microphone and emits 20 ms stereo Opus frames
/// (48 kHz, what Discord voice expects).
class VoiceMicSender {
  final void Function(Uint8List opusFrame) onFrame;

  VoiceMicSender(this.onFrame);

  static Future<void>? _opusReady;
  static const int _frameSamples = 960; // 20 ms at 48 kHz
  static const int _frameBytes = _frameSamples * 2; // mono PCM16

  final AudioRecorder _rec = AudioRecorder();
  final BytesBuilder _buf = BytesBuilder(copy: false);
  StreamSubscription<Uint8List>? _sub;
  SimpleOpusEncoder? _enc;
  bool _stopped = false;

  /// Throws when the mic permission is denied or the recorder can't start.
  Future<void> start() async {
    _opusReady ??= opus_lib.load().then(initOpus);
    await _opusReady;
    if (!await _rec.hasPermission()) {
      throw StateError('microphone permission denied');
    }
    if (_stopped) return;
    _enc = SimpleOpusEncoder(
        sampleRate: 48000, channels: 2, application: Application.voip);
    final stream = await _rec.startStream(const RecordConfig(
      encoder: AudioEncoder.pcm16bits,
      sampleRate: 48000,
      numChannels: 1,
      echoCancel: true,
      noiseSuppress: true,
    ));
    if (_stopped) {
      await _safeStopRecorder();
      return;
    }
    _sub = stream.listen(_onPcm);
  }

  void _onPcm(Uint8List chunk) {
    final enc = _enc;
    if (enc == null || _stopped) return;
    _buf.add(chunk);
    if (_buf.length < _frameBytes) return;
    final all = _buf.takeBytes();
    var off = 0;
    while (all.length - off >= _frameBytes) {
      final mono = ByteData.sublistView(all, off, off + _frameBytes);
      // Discord voice is stereo: duplicate the mono mic into both channels.
      final stereo = Int16List(_frameSamples * 2);
      for (var i = 0; i < _frameSamples; i++) {
        final s = mono.getInt16(i * 2, Endian.little);
        stereo[2 * i] = s;
        stereo[2 * i + 1] = s;
      }
      onFrame(enc.encode(input: stereo));
      off += _frameBytes;
    }
    if (off < all.length) _buf.add(Uint8List.sublistView(all, off));
  }

  Future<void> _safeStopRecorder() async {
    try {
      await _rec.stop();
    } catch (_) {}
  }

  Future<void> stop() async {
    _stopped = true;
    await _sub?.cancel();
    _sub = null;
    await _safeStopRecorder();
    try {
      await _rec.dispose();
    } catch (_) {}
    _enc?.destroy();
    _enc = null;
  }
}
