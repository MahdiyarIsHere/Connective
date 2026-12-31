/// Backend connection states (mirrors backend/internal/connection).
/// The UI renders these verbatim and never invents its own.
class ConnectionStates {
  /// Pre-first-refresh sentinel: the UI has not yet heard from the
  /// backend, so it must not claim "Disconnected" (the previous
  /// default invented a disconnected state before any sync).
  static const unknown = 'unknown';
  static const disconnected = 'disconnected';
  static const testing = 'testing';
  static const selecting = 'selecting';
  static const connecting = 'connecting';
  static const startingCore = 'starting-core';
  static const initializingTun = 'initializing-tun';
  static const applyingRouting = 'applying-routing';
  static const connected = 'connected';
  static const reconnecting = 'reconnecting';
  static const disconnecting = 'disconnecting';
  static const error = 'error';

  static const _busy = {
    testing,
    selecting,
    connecting,
    startingCore,
    initializingTun,
    applyingRouting,
    reconnecting,
    disconnecting,
  };

  /// Human label for the connect button / status header.
  static String label(String state) {
    switch (state) {
      case unknown:
        return 'Loading…';
      case disconnected:
        return 'Disconnected';
      case testing:
        return 'Testing…';
      case selecting:
        return 'Preparing connection…';
      case connecting:
        return 'Connecting…';
      case startingCore:
        return 'Starting core…';
      case initializingTun:
        return 'Initializing TUN…';
      case applyingRouting:
        return 'Applying routing…';
      case connected:
        return 'Connected';
      case reconnecting:
        return 'Reconnecting…';
      case disconnecting:
        return 'Disconnecting…';
      case error:
        return 'Error';
      default:
        return state;
    }
  }

  /// Only the backend's verified connected state counts.
  static bool isConnected(String s) => s == connected;

  /// A session retrying the same path still owns its tunnel and can be stopped.
  static bool hasSession(String s) => s == connected || s == reconnecting;

  static bool isBusy(String s) => _busy.contains(s);
}
