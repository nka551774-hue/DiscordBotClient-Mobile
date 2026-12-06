import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show SecretKeyData;
import 'package:cryptography/dart.dart' show DartAesGcm;

import 'dave_native.dart';
import 'voice_mic_sender.dart';

/// Connects to Discord's Voice Gateway v8 (`wss://<endpoint>/?v=8`) + UDP IP Discovery
/// to maintain an active Voice session, measure live Voice RTT ping (ms),
/// and stream real-time Opcode 5 SPEAKING events (green speaking ring around avatars!).
class DiscordVoiceService {
  final void Function(String userId, bool speaking) onSpeakingChanged;
  final void Function(int? pingMs) onVoicePingUpdated;
  final void Function(bool connected) onConnectionChanged;

  /// Mic couldn't start (permission denied, no recorder): caller re-mutes.
  final void Function()? onMicFailed;

  /// Voice socket closed by Discord with [code] (4017 = DAVE E2EE required).
  final void Function(int? code)? onClosed;

  WebSocket? _ws;
  StreamSubscription<dynamic>? _wsSub;
  RawDatagramSocket? _udp;
  StreamSubscription<RawSocketEvent>? _udpSub;
  Timer? _heartbeatTimer;

  String? _guildId;
  String? _userId;
  String? _sessionId;
  String? _voiceToken;
  String? _endpoint;

  int _lastSeq = -1;
  int? _ssrc;
  String? _serverIp;
  int? _serverPort;
  bool _protocolSelected = false;
  DateTime? _lastHbSent;
  bool _disposed = false;

  final Map<int, String> _ssrcToUserId = <int, String>{};

  // Outgoing audio (only aead_aes256_gcm_rtpsize is implemented for sending).
  static const String sendMode = 'aead_aes256_gcm_rtpsize';
  static final DartAesGcm _aes = DartAesGcm.with256bits();
  InternetAddress? _udpAddr;
  int? _udpPort;
  SecretKeyData? _secretKey;
  String? _mode;
  int _rtpSeq = 0;
  int _rtpTs = 0;
  int _nonce = 0;
  bool _micWanted = false;
  VoiceMicSender? _mic;

  // DAVE (MLS end-to-end encryption), see https://daveprotocol.com
  String? _channelId;
  DaveSession? _dave;
  int _daveVersion = 0;
  Uint8List? _externalSender;
  final Map<int, int> _davePending = <int, int>{};

  DiscordVoiceService({
    required this.onSpeakingChanged,
    required this.onVoicePingUpdated,
    required this.onConnectionChanged,
    this.onMicFailed,
    this.onClosed,
  });

  Future<void> connect({
    required String guildId,
    required String userId,
    required String sessionId,
    required String voiceToken,
    required String endpoint,
    required String channelId,
  }) async {
    if (_disposed) return;
    await disconnect(notify: false);

    _guildId = guildId;
    _channelId = channelId;
    _userId = userId;
    _sessionId = sessionId;
    _voiceToken = voiceToken;
    // Strip :80 or :443 port suffix if present so wss:// uses standard TLS 443 cleanly
    _endpoint = endpoint.replaceFirst(RegExp(r':(80|443)$'), '');
    _lastSeq = -1;
    _protocolSelected = false;
    _ssrcToUserId.clear();

    try {
      final ws = await WebSocket.connect('wss://$_endpoint/?v=8')
          .timeout(const Duration(seconds: 12));
      _ws = ws;
      _wsSub = ws.listen(
        _onFrame,
        onError: (_) => onConnectionChanged(false),
        onDone: () {
          _syncMic(forceOff: true);
          onConnectionChanged(false);
          onClosed?.call(ws.closeCode);
        },
        cancelOnError: true,
      );
    } catch (_) {
      onConnectionChanged(false);
    }
  }

  void _onFrame(dynamic raw) {
    if (_disposed) return;
    if (raw is List<int>) {
      _onBinary(raw is Uint8List ? raw : Uint8List.fromList(raw));
      return;
    }
    if (raw is! String) return;
    Map<String, dynamic> pkt;
    try {
      pkt = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }

    if (pkt['seq'] is int) {
      _lastSeq = pkt['seq'] as int;
    }

    final op = pkt['op'] as int? ?? -1;
    final d = pkt['d'];

    switch (op) {
      case 8: // HELLO (Voice Gateway v8)
        if (d is Map<String, dynamic>) {
          final intervalMs =
              (d['heartbeat_interval'] as num?)?.round() ?? 13750;
          _sendIdentify();
          _startHeartbeat(intervalMs);
        }
        break;

      case 2: // READY
        if (d is Map<String, dynamic>) {
          _ssrc = d['ssrc'] as int?;
          _serverIp = d['ip'] as String?;
          _serverPort = d['port'] as int?;
          final modes = (d['modes'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList();
          onConnectionChanged(true);
          // Send an immediate heartbeat once identified so RTT ping populates right away
          _sendHeartbeatFrame();
          if (_ssrc != null && _serverIp != null && _serverPort != null) {
            unawaited(
              _setupUdpDiscovery(_ssrc!, _serverIp!, _serverPort!, modes),
            );
          }
        }
        break;

      case 4: // SESSION_DESCRIPTION
        if (d is Map<String, dynamic> && d['secret_key'] is List) {
          _secretKey = SecretKeyData((d['secret_key'] as List)
              .map((e) => (e as num).toInt())
              .toList());
          _mode = d['mode']?.toString();
        }
        if (d is Map<String, dynamic>) {
          _daveInit((d['dave_protocol_version'] as num?)?.toInt() ?? 0);
        }
        onConnectionChanged(true);
        _syncMic();
        break;

      case 9: // RESUMED
        onConnectionChanged(true);
        break;

      case 5: // SPEAKING
        if (d is Map<String, dynamic>) {
          final ssrc = d['ssrc'] as int?;
          String? uid = d['user_id']?.toString();
          if (uid != null && ssrc != null) {
            _ssrcToUserId[ssrc] = uid;
          } else if (uid == null && ssrc != null) {
            uid = _ssrcToUserId[ssrc];
          }
          if (uid != null) {
            final speakingRaw = d['speaking'];
            final isSpeaking = speakingRaw is int
                ? speakingRaw != 0
                : (speakingRaw == true);
            onSpeakingChanged(uid, isSpeaking);
          }
        }
        break;

      case 6: // HEARTBEAT_ACK
        if (_lastHbSent != null) {
          final rtt = DateTime.now().difference(_lastHbSent!).inMilliseconds;
          onVoicePingUpdated(rtt);
        }
        onConnectionChanged(true);
        break;

      case 13: // CLIENT_DISCONNECT
        if (d is Map<String, dynamic>) {
          final uid = d['user_id']?.toString();
          if (uid != null) {
            onSpeakingChanged(uid, false);
          }
        }
        break;

      case 21: // DAVE_PROTOCOL_PREPARE_TRANSITION
        if (d is Map<String, dynamic>) {
          _davePrepare((d['transition_id'] as num?)?.toInt() ?? 0,
              (d['protocol_version'] as num?)?.toInt() ?? 0);
        }
        break;

      case 22: // DAVE_PROTOCOL_EXECUTE_TRANSITION
        if (d is Map<String, dynamic>) {
          _daveExecute((d['transition_id'] as num?)?.toInt() ?? 0);
        }
        break;

      case 24: // DAVE_PROTOCOL_PREPARE_EPOCH
        // Epoch 1 = a new MLS group: start over and send a key package.
        if (d is Map<String, dynamic> && (d['epoch'] as num?)?.toInt() == 1) {
          _daveReinit((d['protocol_version'] as num?)?.toInt() ?? 0);
        }
        break;
    }
  }

  // DAVE flow mirrors libdave's samples/typescript/DaveSessionManager.ts.

  void _daveInit(int version) {
    if (version > 0) {
      _daveReinit(version);
    } else {
      _davePrepare(0, 0);
    }
  }

  void _daveReinit(int version) {
    final uid = _userId, ch = _channelId;
    if (version <= 0 || uid == null || ch == null) return;
    _daveVersion = version;
    final s = _dave;
    if (s != null) {
      s.reinit(version, uid, ch);
    } else {
      final created = DaveSession.create(version, uid, ch);
      _dave = created;
      final sender = _externalSender;
      if (created != null && sender != null) created.setExternalSender(sender);
    }
    _sendKeyPackage();
  }

  void _sendKeyPackage() {
    final kp = _dave?.createKeyPackage();
    if (kp != null) _sendBinary(26, kp); // MLS_KEY_PACKAGE
  }

  void _davePrepare(int transitionId, int version) {
    _dave?.prepareTransition(transitionId, version);
    if (transitionId == 0) {
      _daveVersion = version;
    } else {
      _davePending[transitionId] = version;
      _sendJson({
        'op': 23, // DAVE_PROTOCOL_READY_FOR_TRANSITION
        'd': {'transition_id': transitionId},
      });
    }
  }

  void _daveExecute(int transitionId) {
    _dave?.executeTransition(transitionId);
    final v = _davePending.remove(transitionId);
    if (v != null) _daveVersion = v;
  }

  /// Binary frames: [seq u16][opcode u8][payload].
  void _onBinary(Uint8List msg) {
    if (msg.length < 3) return;
    _lastSeq = ByteData.sublistView(msg).getUint16(0);
    final op = msg[2];
    final payload = Uint8List.sublistView(msg, 3);
    final s = _dave;
    switch (op) {
      case 25: // MLS_EXTERNAL_SENDER_PACKAGE
        _externalSender = Uint8List.fromList(payload);
        s?.setExternalSender(payload);
        break;
      case 27: // MLS_PROPOSALS: [op type u8][proposals]
        if (s == null || payload.isEmpty) return;
        final commitWelcome =
            s.processProposals(payload[0], Uint8List.sublistView(payload, 1));
        if (commitWelcome != null) _sendBinary(28, commitWelcome);
        break;
      case 29: // MLS_ANNOUNCE_COMMIT_TRANSITION: [transition u16][commit]
      case 30: // MLS_WELCOME: [transition u16][welcome]
        if (s == null || payload.length < 2) return;
        final tid = ByteData.sublistView(payload).getUint16(0);
        final body = Uint8List.sublistView(payload, 2);
        if (op == 29) {
          final rc = s.processCommit(body);
          if (rc == 1) {
            _davePrepare(tid, s.protocolVersion);
          } else if (rc < 0) {
            _invalidCommitWelcome(tid);
            _daveInit(s.protocolVersion);
          }
        } else if (s.processWelcome(body)) {
          _davePrepare(tid, s.protocolVersion);
        } else {
          _invalidCommitWelcome(tid);
          _sendKeyPackage();
        }
        break;
    }
  }

  void _invalidCommitWelcome(int transitionId) => _sendJson({
        'op': 31, // MLS_INVALID_COMMIT_WELCOME
        'd': {'transition_id': transitionId},
      });

  void _sendBinary(int op, Uint8List payload) {
    final frame = Uint8List(payload.length + 1);
    frame[0] = op;
    frame.setRange(1, frame.length, payload);
    try {
      _ws?.add(frame);
    } catch (_) {}
  }

  void _sendIdentify() {
    _sendJson({
      'op': 0,
      'd': {
        'server_id': _guildId,
        'user_id': _userId,
        'session_id': _sessionId,
        'token': _voiceToken,
        'max_dave_protocol_version': DaveNative.maxProtocolVersion,
      },
    });
  }

  void _sendHeartbeatFrame() {
    if (_ws == null || _disposed) return;
    _lastHbSent = DateTime.now();
    // Voice Gateway v8 Heartbeat format requires `t` and `seq_ack`!
    _sendJson({
      'op': 3,
      'd': {
        't': _lastHbSent!.millisecondsSinceEpoch,
        'seq_ack': _lastSeq >= 0 ? _lastSeq : null,
      },
    });
  }

  void _startHeartbeat(int intervalMs) {
    _heartbeatTimer?.cancel();
    final safeMs = intervalMs.clamp(5000, 45000);
    _heartbeatTimer = Timer.periodic(Duration(milliseconds: safeMs), (_) {
      _sendHeartbeatFrame();
    });
  }

  Future<void> _setupUdpDiscovery(
    int ssrc,
    String serverIp,
    int serverPort,
    List<String> availableModes,
  ) async {
    try {
      final targetAddr = InternetAddress.tryParse(serverIp);
      if (targetAddr == null) return;

      _udpAddr = targetAddr;
      _udpPort = serverPort;
      _udp = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _udpSub = _udp!.listen((event) {
        if (event != RawSocketEvent.read) return;
        // Always drain; incoming voice from others is ignored for now.
        final dg = _udp?.receive();
        if (!_protocolSelected) {
          if (dg != null && dg.data.length >= 74) {
            _handleIpDiscoveryResponse(dg.data, availableModes);
          }
        }
      });

      // 74-byte Discord Voice UDP IP Discovery Request:
      // Bytes 0..1 = 0x0001 (Request), Bytes 2..3 = 70 (Length), Bytes 4..7 = SSRC (Big Endian)
      final req = ByteData(74);
      req.setUint16(0, 1, Endian.big);
      req.setUint16(2, 70, Endian.big);
      req.setUint32(4, ssrc, Endian.big);
      _udp!.send(req.buffer.asUint8List(), targetAddr, serverPort);
    } catch (_) {}
  }

  void _handleIpDiscoveryResponse(
    Uint8List data,
    List<String> availableModes,
  ) {
    if (_protocolSelected) return;
    final type = ByteData.sublistView(data).getUint16(0, Endian.big);
    if (type != 2) return;

    int end = 8;
    while (end < 72 && data[end] != 0) {
      end++;
    }
    final discoveredIp = ascii.decode(data.sublist(8, end), allowInvalid: true);
    final discoveredPort =
        ByteData.sublistView(data).getUint16(72, Endian.big);

    // AES-256-GCM first: it's the mode the mic sender implements.
    String chosenMode = sendMode;
    if (!availableModes.contains(chosenMode)) {
      if (availableModes.contains('aead_xchacha20_poly1305_rtpsize')) {
        chosenMode = 'aead_xchacha20_poly1305_rtpsize';
      } else if (availableModes.isNotEmpty) {
        chosenMode = availableModes.first;
      }
    }

    _protocolSelected = true;
    _sendJson({
      'op': 1,
      'd': {
        'protocol': 'udp',
        'data': {
          'address': discoveredIp,
          'port': discoveredPort,
          'mode': chosenMode,
        },
      },
    });
  }

  /// Transmit the phone mic while [on] (joined and not self-muted/deafened).
  void setMicEnabled(bool on) {
    _micWanted = on;
    _syncMic();
  }

  void _syncMic({bool forceOff = false}) {
    final ready = !forceOff &&
        _micWanted &&
        !_disposed &&
        _secretKey != null &&
        _mode == sendMode &&
        _udp != null &&
        _ssrc != null;
    if (ready && _mic == null) {
      final mic = VoiceMicSender(_sendOpus);
      _mic = mic;
      _sendJson({
        'op': 5,
        'd': {'speaking': 1, 'delay': 0, 'ssrc': _ssrc},
      });
      mic.start().catchError((Object _) {
        if (_mic == mic) {
          _micWanted = false;
          _stopMic(sendSilence: false);
          onMicFailed?.call();
        }
      });
    } else if (!ready && _mic != null) {
      _stopMic(sendSilence: !forceOff);
    }
  }

  void _stopMic({required bool sendSilence}) {
    final mic = _mic;
    _mic = null;
    if (mic == null) return;
    unawaited(mic.stop());
    if (sendSilence) {
      // Five Opus silence frames stop receivers interpolating the last sound.
      for (var i = 0; i < 5; i++) {
        _sendOpus(Uint8List.fromList(const [0xF8, 0xFF, 0xFE]));
      }
      _sendJson({
        'op': 5,
        'd': {'speaking': 0, 'delay': 0, 'ssrc': _ssrc},
      });
    }
  }

  void _sendOpus(Uint8List opus) {
    final udp = _udp, addr = _udpAddr, port = _udpPort;
    final key = _secretKey, ssrc = _ssrc;
    if (udp == null || addr == null || port == null) return;
    if (key == null || ssrc == null) return;
    var frame = opus;
    if (_daveVersion > 0) {
      // E2EE call: a frame we can't encrypt yet is dropped, never sent plain.
      final dave = _dave;
      final enc = dave != null && dave.canEncrypt ? dave.encryptOpus(opus) : null;
      if (enc == null) return;
      frame = enc;
    }
    final pkt = buildRtpPacket(
      opus: frame,
      seq: _rtpSeq,
      timestamp: _rtpTs,
      ssrc: ssrc,
      nonce: _nonce,
      key: key,
    );
    _rtpSeq = (_rtpSeq + 1) & 0xFFFF;
    _rtpTs = (_rtpTs + 960) & 0xFFFFFFFF;
    _nonce = (_nonce + 1) & 0xFFFFFFFF;
    try {
      udp.send(pkt, addr, port);
    } catch (_) {}
  }

  /// RTP packet for aead_aes256_gcm_rtpsize: 12-byte header (also the AAD),
  /// ciphertext + 16-byte tag, then the 4-byte big-endian nonce counter.
  static Uint8List buildRtpPacket({
    required Uint8List opus,
    required int seq,
    required int timestamp,
    required int ssrc,
    required int nonce,
    required SecretKeyData key,
  }) {
    final header = Uint8List(12);
    final h = ByteData.sublistView(header);
    header[0] = 0x80;
    header[1] = 0x78;
    h.setUint16(2, seq & 0xFFFF);
    h.setUint32(4, timestamp & 0xFFFFFFFF);
    h.setUint32(8, ssrc);
    final fullNonce = Uint8List(12);
    ByteData.sublistView(fullNonce).setUint32(0, nonce & 0xFFFFFFFF);
    final box = _aes.encryptSync(opus,
        secretKeyData: key, nonce: fullNonce, aad: header);
    return (BytesBuilder(copy: false)
          ..add(header)
          ..add(box.cipherText)
          ..add(box.mac.bytes)
          ..add(Uint8List.sublistView(fullNonce, 0, 4)))
        .takeBytes();
  }

  void _sendJson(Map<String, dynamic> payload) {
    try {
      _ws?.add(jsonEncode(payload));
    } catch (_) {}
  }

  Future<void> disconnect({bool notify = true}) async {
    _stopMic(sendSilence: false);
    _dave?.dispose();
    _dave = null;
    _daveVersion = 0;
    _externalSender = null;
    _davePending.clear();
    _secretKey = null;
    _mode = null;
    _udpAddr = null;
    _udpPort = null;
    _rtpSeq = 0;
    _rtpTs = 0;
    _nonce = 0;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    await _udpSub?.cancel();
    _udpSub = null;
    try {
      _udp?.close();
    } catch (_) {}
    _udp = null;
    await _wsSub?.cancel();
    _wsSub = null;
    try {
      await _ws?.close(1000);
    } catch (_) {}
    _ws = null;
    _lastSeq = -1;
    _protocolSelected = false;
    _ssrcToUserId.clear();
    onVoicePingUpdated(null);
    if (notify) {
      onConnectionChanged(false);
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await disconnect(notify: false);
  }
}
