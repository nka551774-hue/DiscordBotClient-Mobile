import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:dave_ffi/dave_ffi.dart';
import 'package:ffi/ffi.dart';

// Native signatures of native/dave_ffi/src/lib.rs.
typedef _NewN = Pointer<Void> Function(Uint16, Uint64, Uint64);
typedef _NewD = Pointer<Void> Function(int, int, int);
typedef _FreeN = Void Function(Pointer<Void>);
typedef _FreeD = void Function(Pointer<Void>);
typedef _BufFreeN = Void Function(Pointer<Uint8>, Size);
typedef _BufFreeD = void Function(Pointer<Uint8>, int);
typedef _MaxN = Uint16 Function();
typedef _MaxD = int Function();
typedef _ReinitN = Int32 Function(Pointer<Void>, Uint16, Uint64, Uint64);
typedef _ReinitD = int Function(Pointer<Void>, int, int, int);
typedef _SN = Int32 Function(Pointer<Void>);
typedef _SD = int Function(Pointer<Void>);
typedef _VerN = Uint16 Function(Pointer<Void>);
typedef _BytesN = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size);
typedef _BytesD = int Function(Pointer<Void>, Pointer<Uint8>, int);
typedef _OutN = Int32 Function(
    Pointer<Void>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _OutD = int Function(
    Pointer<Void>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _PropN = Int32 Function(Pointer<Void>, Uint8, Pointer<Uint8>, Size,
    Pointer<Uint64>, Size, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _PropD = int Function(Pointer<Void>, int, Pointer<Uint8>, int,
    Pointer<Uint64>, int, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _WelcomeN = Int32 Function(
    Pointer<Void>, Pointer<Uint8>, Size, Pointer<Uint64>, Size);
typedef _WelcomeD = int Function(
    Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint64>, int);
typedef _PrepN = Int32 Function(Pointer<Void>, Uint16, Uint16);
typedef _PrepD = int Function(Pointer<Void>, int, int);
typedef _ExecN = Int32 Function(Pointer<Void>, Uint16);
typedef _ExecD = int Function(Pointer<Void>, int);
typedef _PassN = Void Function(Pointer<Void>, Int32, Uint32);
typedef _PassD = void Function(Pointer<Void>, int, int);
typedef _EncN = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size,
    Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _EncD = int Function(Pointer<Void>, Pointer<Uint8>, int,
    Pointer<Pointer<Uint8>>, Pointer<Size>);

/// The loaded DAVE library, or null when it isn't bundled (tests, desktop).
class DaveNative {
  DaveNative._(DynamicLibrary l)
      : _new = l.lookupFunction<_NewN, _NewD>('dave_session_new'),
        _free = l.lookupFunction<_FreeN, _FreeD>('dave_session_free'),
        _bufFree = l.lookupFunction<_BufFreeN, _BufFreeD>('dave_buf_free'),
        _max = l.lookupFunction<_MaxN, _MaxD>('dave_max_protocol_version'),
        _reinit = l.lookupFunction<_ReinitN, _ReinitD>('dave_session_reinit'),
        _version = l.lookupFunction<_VerN, _SD>('dave_protocol_version'),
        _canEncrypt = l.lookupFunction<_SN, _SD>('dave_can_encrypt'),
        _setSender =
            l.lookupFunction<_BytesN, _BytesD>('dave_set_external_sender'),
        _keyPackage = l.lookupFunction<_OutN, _OutD>('dave_create_key_package'),
        _proposals =
            l.lookupFunction<_PropN, _PropD>('dave_process_proposals'),
        _commit = l.lookupFunction<_BytesN, _BytesD>('dave_process_commit'),
        _welcome =
            l.lookupFunction<_WelcomeN, _WelcomeD>('dave_process_welcome'),
        _prepare = l.lookupFunction<_PrepN, _PrepD>('dave_prepare_transition'),
        _execute = l.lookupFunction<_ExecN, _ExecD>('dave_execute_transition'),
        _passthrough =
            l.lookupFunction<_PassN, _PassD>('dave_set_passthrough_mode'),
        _encrypt = l.lookupFunction<_EncN, _EncD>('dave_encrypt_opus');

  final _NewD _new;
  final _FreeD _free;
  final _BufFreeD _bufFree;
  final _MaxD _max;
  final _ReinitD _reinit;
  final _SD _version;
  final _SD _canEncrypt;
  final _BytesD _setSender;
  final _OutD _keyPackage;
  final _PropD _proposals;
  final _BytesD _commit;
  final _WelcomeD _welcome;
  final _PrepD _prepare;
  final _ExecD _execute;
  final _PassD _passthrough;
  final _EncD _encrypt;

  static final DaveNative? instance = _load();

  static DaveNative? _load() {
    try {
      if (Platform.isAndroid) {
        return DaveNative._(DynamicLibrary.open(daveAndroidLibrary));
      }
      if (Platform.isIOS) {
        return DaveNative._(DynamicLibrary.open(daveIosLibrary));
      }
    } catch (_) {}
    return null;
  }

  /// Highest protocol version to announce in Identify (0 = no DAVE).
  static int get maxProtocolVersion => instance?._max() ?? 0;
}

/// One MLS group member for a voice connection (see daveprotocol.com).
class DaveSession {
  DaveSession._(this._n, this._ptr);

  final DaveNative _n;
  Pointer<Void> _ptr;

  static DaveSession? create(int version, String userId, String channelId) {
    final n = DaveNative.instance;
    final uid = int.tryParse(userId), ch = int.tryParse(channelId);
    if (n == null || uid == null || ch == null) return null;
    final p = n._new(version, uid, ch);
    return p == nullptr ? null : DaveSession._(n, p);
  }

  bool reinit(int version, String userId, String channelId) {
    final uid = int.tryParse(userId), ch = int.tryParse(channelId);
    if (uid == null || ch == null) return false;
    return _n._reinit(_ptr, version, uid, ch) == 0;
  }

  int get protocolVersion => _n._version(_ptr);
  bool get canEncrypt => _n._canEncrypt(_ptr) == 1;

  bool setExternalSender(Uint8List data) =>
      _withBytes(data, (p, l) => _n._setSender(_ptr, p, l)) == 0;

  Uint8List? createKeyPackage() =>
      _out((op, ol) => _n._keyPackage(_ptr, op, ol));

  /// Opcode 28 payload when a commit must be sent, else null.
  // shortcut: no recognized-user roster check (same as discord.py); add the
  // op 11/13 user set here if Discord starts requiring it.
  Uint8List? processProposals(int opType, Uint8List proposals) =>
      _withBytes(
          proposals,
          (p, l) => _out((op, ol) =>
              _n._proposals(_ptr, opType, p, l, nullptr, 0, op, ol) == 1
                  ? 0
                  : -1));

  /// 1 = prepare the transition, 0 = ignored, < 0 = invalid commit.
  int processCommit(Uint8List commit) =>
      _withBytes(commit, (p, l) => _n._commit(_ptr, p, l));

  bool processWelcome(Uint8List welcome) =>
      _withBytes(welcome, (p, l) => _n._welcome(_ptr, p, l, nullptr, 0)) == 0;

  bool prepareTransition(int transitionId, int version) =>
      _n._prepare(_ptr, transitionId, version) == 0;

  bool executeTransition(int transitionId) =>
      _n._execute(_ptr, transitionId) == 1;

  void setPassthrough(bool enabled, int expirySecs) =>
      _n._passthrough(_ptr, enabled ? 1 : 0, expirySecs);

  Uint8List? encryptOpus(Uint8List frame) => _withBytes(
      frame, (p, l) => _out((op, ol) => _n._encrypt(_ptr, p, l, op, ol)));

  void dispose() {
    if (_ptr == nullptr) return;
    _n._free(_ptr);
    _ptr = nullptr;
  }

  static T _withBytes<T>(Uint8List data, T Function(Pointer<Uint8>, int) f) {
    final p = malloc<Uint8>(data.isEmpty ? 1 : data.length);
    try {
      p.asTypedList(data.length).setAll(0, data);
      return f(p, data.length);
    } finally {
      malloc.free(p);
    }
  }

  /// Runs [f] with out-params; copies and frees the Rust buffer on success.
  Uint8List? _out(int Function(Pointer<Pointer<Uint8>>, Pointer<Size>) f) {
    final op = malloc<Pointer<Uint8>>();
    final ol = malloc<Size>();
    try {
      op.value = nullptr;
      if (f(op, ol) < 0 || op.value == nullptr) return null;
      final out = Uint8List.fromList(op.value.asTypedList(ol.value));
      _n._bufFree(op.value, ol.value);
      return out;
    } finally {
      malloc.free(op);
      malloc.free(ol);
    }
  }
}
