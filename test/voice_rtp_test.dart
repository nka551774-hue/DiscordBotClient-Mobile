import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:discord_bot_client/services/discord_voice_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('aead_aes256_gcm_rtpsize packet layout and round trip', () {
    final key = SecretKeyData(List<int>.generate(32, (i) => i));
    final opus = Uint8List.fromList([1, 2, 3, 4, 5]);
    final pkt = DiscordVoiceService.buildRtpPacket(
      opus: opus,
      seq: 0x1234,
      timestamp: 0xAABBCCDD,
      ssrc: 42,
      nonce: 7,
      key: key,
    );
    expect(pkt.length, 12 + opus.length + 16 + 4);
    final h = ByteData.sublistView(pkt);
    expect(pkt[0], 0x80);
    expect(pkt[1], 0x78);
    expect(h.getUint16(2), 0x1234);
    expect(h.getUint32(4), 0xAABBCCDD);
    expect(h.getUint32(8), 42);
    expect(h.getUint32(pkt.length - 4), 7);

    final nonce = Uint8List(12)..setRange(0, 4, pkt.sublist(pkt.length - 4));
    final ctEnd = 12 + opus.length;
    final clear = DartAesGcm.with256bits().decryptSync(
      SecretBox(pkt.sublist(12, ctEnd),
          nonce: nonce, mac: Mac(pkt.sublist(ctEnd, ctEnd + 16))),
      secretKeyData: key,
      aad: pkt.sublist(0, 12),
    );
    expect(clear, opus);
  });
}
