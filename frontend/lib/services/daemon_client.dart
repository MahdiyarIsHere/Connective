import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'backend_client.dart';

/// Socket IPC client speaking protocol v1 (docs/IPC_CONTRACT.md).
///
/// Phase-1: full framing, request/response, event stream plumbing.
/// Wiring into [AppStore] happens in phase 2 alongside the daemon's
/// remaining method handlers.
class DaemonClient extends BackendClient {
  static const protocolVersion = '1';

  /// Calls that legitimately outlive the snappy default: connect runs
  /// latency probes, core startup and TUN/routing verification
  /// (tens of seconds); disconnect stops the core plus privileged
  /// cleanup; a subscription refresh fetches over the network with a
  /// 5-minute daemon-side budget. Timing these out at 10s turned every
  /// real-world connect into a false "Backend unavailable".
  static const _timeouts = {
    'connection.connect': Duration(seconds: 190),
    'keyring.enable': Duration(seconds: 55),
    'auth.remember': Duration(seconds: 60),
    'auth.forget': Duration(seconds: 60),
    'backup.restore': Duration(seconds: 60),
    'connection.disconnect': Duration(seconds: 190),
    'subscriptions.update': Duration(seconds: 330),
    'subscriptions.add': Duration(seconds: 330),
    'subscriptions.edit': Duration(seconds: 330),
  };
  static const _defaultTimeout = Duration(seconds: 10);

  Socket? _socket;
  int _generation = 0;
  StreamSubscription<String>? _sub;
  final _pending = <String, Completer<Map<String, dynamic>?>>{};
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  int _nextId = 0;
  String _buffer = '';

  /// A peer streaming without newlines must not grow the buffer (and
  /// memory) without bound.
  // Allow a 32 MiB backup snapshot plus the IPC envelope.
  static const _maxBuffer = 33 * 1024 * 1024;

  /// Broadcast stream of daemon events (event.state, event.stats, …).
  @override
  Stream<Map<String, dynamic>> get events => _events.stream;

  @override
  bool get isConnected => _socket != null;

  @override
  Future<void> connect(String socketPath) async {
    if (_events.isClosed) throw StateError('daemon client disposed');
    // Retire pending requests with their socket. A close or another dial
    // during Socket.connect must also invalidate the outstanding attempt.
    _drop(reportLoss: false);
    final generation = _generation;
    final address = InternetAddress(socketPath, type: InternetAddressType.unix);
    final socket =
        await Socket.connect(address, 0, timeout: const Duration(seconds: 10));
    if (generation != _generation) {
      socket.destroy();
      throw StateError('daemon gone');
    }
    _socket = socket;
    // utf8.decoder is incremental: a multi-byte sequence split across
    // TCP chunks is held until complete. Decoding each chunk on its
    // own (allowMalformed) permanently mojibaked split characters —
    // Persian/emoji server names and log lines are first-class here.
    _sub = socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .listen(_onText, onError: (_) => _drop(), onDone: () => _drop());
  }

  void _onText(String text) {
    _buffer += text;
    var idx = _buffer.indexOf('\n');
    while (idx >= 0) {
      final line = _buffer.substring(0, idx);
      _buffer = _buffer.substring(idx + 1);
      _onFrame(line);
      idx = _buffer.indexOf('\n');
    }
    if (_buffer.length > _maxBuffer) _drop();
  }

  void _onFrame(String line) {
    if (line.trim().isEmpty) return;
    Map<String, dynamic> frame;
    try {
      frame = Map<String, dynamic>.from(json.decode(line) as Map);
    } catch (_) {
      return;
    }
    final id = frame['id'] as String?;
    if (id != null && _pending.containsKey(id)) {
      _pending.remove(id)!.complete(frame);
    } else {
      _events.add(frame);
    }
  }

  /// One request/response round trip. Returns the decoded payload
  /// (Map or List) or null. Throws on daemon-side errors.
  @override
  Future<dynamic> call(String method, [Map<String, dynamic>? payload]) {
    final socket = _socket;
    if (socket == null) throw StateError('not connected to daemon');
    final id = '${++_nextId}';
    final frame = {
      'v': protocolVersion,
      'id': id,
      'type': method,
      if (payload != null) 'payload': payload,
    };
    socket.write('${json.encode(frame)}\n');
    final done = Completer<Map<String, dynamic>?>();
    _pending[id] = done;
    final timeout = _timeouts[method] ?? _defaultTimeout;
    return done.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      throw TimeoutException('ipc $method timed out');
    }).then((resp) {
      if (resp != null &&
          resp['error'] is String &&
          (resp['error'] as String).isNotEmpty) {
        throw Exception(resp['error'] as String);
      }
      return resp?['payload'];
    });
  }

  void _drop({bool reportLoss = true}) {
    _generation++;
    final connected = _socket != null;
    _sub?.cancel();
    _sub = null;
    _socket?.destroy();
    _socket = null;
    _buffer = '';
    for (final c in _pending.values) {
      if (!c.isCompleted) c.completeError(StateError('daemon gone'));
    }
    _pending.clear();
    // Signal the death on the event stream: listeners (AppStore) mark
    // the backend dead instead of showing a frozen "connected" state
    // over a corpse. Broadcast errors are dropped when nobody listens,
    // and the subscription survives (cancelOnError stays false), so a
    // later reconnect on this same client resumes event delivery.
    if (reportLoss && connected && !_events.isClosed) {
      _events.addError(StateError('daemon gone'));
    }
  }

  /// Drop the socket but keep the client reusable (see reconnect).
  /// Call [dispose] once the client is permanently retired.
  @override
  Future<void> close() async {
    _drop();
  }

  @override
  Future<void> dispose() async {
    _drop();
    await _events.close();
  }
}
