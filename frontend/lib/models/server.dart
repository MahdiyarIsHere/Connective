/// Dart mirrors of backend/internal/servers JSON. Field-for-field copies;
/// the daemon is the source of truth (see docs/IPC_CONTRACT.md).
class Server {
  final String id;
  final String name;
  final String customName;

  /// Subscription link remark exactly as the provider sent it (flag/⭐/♾️
  /// markers included). Empty when the link carried no remark.
  final String remark;
  final String subscriptionId;
  final String address;
  final int port;
  final String protocol;
  final String transport;
  final String security;
  final String country;
  final bool favorite;
  final int latencyMs; // -1 = never tested; UI must show "n/a", never invent
  final int downloadBps; // bytes per second, 0 untested, -1 failed
  final String health;
  final String uuid;
  final String password;
  final String method;
  final String flow;
  final String sni;
  final String fingerprint;
  final String alpn;
  final List<String> tags;
  final String publicKey;
  final String shortId;
  final String path;
  final String host;
  final String serviceName;

  const Server({
    required this.id,
    required this.name,
    this.customName = '',
    this.remark = '',
    this.subscriptionId = '',
    required this.address,
    required this.port,
    required this.protocol,
    this.transport = 'tcp',
    this.security = 'none',
    this.country = '',
    this.favorite = false,
    this.latencyMs = -1,
    this.downloadBps = 0,
    this.health = 'unknown',
    this.uuid = '',
    this.password = '',
    this.method = '',
    this.flow = '',
    this.sni = '',
    this.fingerprint = '',
    this.alpn = '',
    this.tags = const [],
    this.publicKey = '',
    this.shortId = '',
    this.path = '',
    this.host = '',
    this.serviceName = '',
  });

  /// Immutable name exactly as the daemon supplied it.
  ///
  /// This is the single source of truth for presentation, search, sorting
  /// and notifications. It is deliberately NOT sanitized: subscription
  /// names carry meaningful markers (⭐ for special servers, ♾️ for
  /// unlimited plans, flag emoji) that the user relies on. Render it with
  /// `ServerNameText`, which wraps and applies bidi/emoji font handling.
  String get rawName => customName.isNotEmpty ? customName : displayName;

  /// The subscription remark in full, falling back to the stored name and
  /// then the endpoint host only when the remark is empty.
  String get displayName {
    if (customName.isNotEmpty) return customName;
    if (remark.isNotEmpty) return remark;
    if (name.isNotEmpty) return name;
    return address;
  }

  /// Compact protocol line for collapsed rows, e.g. "VLESS / WS / TLS".
  String get compactInfo {
    final parts = <String>[protocol.toUpperCase()];
    if (transport != 'tcp') parts.add(transport.toUpperCase());
    if (security != 'none') parts.add(security.toUpperCase());
    return parts.join(' / ');
  }

  String get latencyLabel => latencyMs < 0 ? 'n/a' : '$latencyMs ms';

  String get downloadLabel {
    if (downloadBps == 0) return '';
    if (downloadBps < 0) return '↓ Failed';
    if (downloadBps < 1000) return '↓ $downloadBps B/s';
    if (downloadBps < 1000000) {
      return '↓ ${(downloadBps / 1000).toStringAsFixed(1)} KB/s';
    }
    return '↓ ${(downloadBps / 1000000).toStringAsFixed(2)} MB/s';
  }

  /// True for subscription "info" entries that providers splice into the
  /// server list — e.g. "25 Days - 17.77GB" or "♾️ 28 Days - 18.29GB".
  /// These are real parsed links whose remark is quota/expiry text, not
  /// a place. The UI renders them as muted, non-selectable info rows;
  /// parsing and storage are unchanged. Narrow pattern on purpose: a
  /// duration followed (after any separator) by a data size.
  bool get isInfoEntry {
    final match = RegExp(
      r'^\W*\d{1,4}\s*(?:day|days|hour|hours|month|months|year|years)\b'
      r'[^0-9]*\d+(?:\.\d+)?\s*(?:GB|MB|TB|KB)\b',
      caseSensitive: false,
    ).firstMatch(rawName.trim());
    return match != null;
  }

  /// Copy with selective overrides (used for favorite toggling etc.).
  Server copyWith({
    String? id,
    String? name,
    String? customName,
    String? remark,
    String? subscriptionId,
    String? address,
    int? port,
    String? protocol,
    String? transport,
    String? security,
    String? country,
    bool? favorite,
    int? latencyMs,
    int? downloadBps,
    String? health,
    String? uuid,
    String? password,
    String? method,
    String? flow,
    String? sni,
    String? fingerprint,
    String? publicKey,
    String? shortId,
    String? path,
    String? host,
    String? serviceName,
  }) =>
      Server(
        id: id ?? this.id,
        name: name ?? this.name,
        customName: customName ?? this.customName,
        remark: remark ?? this.remark,
        subscriptionId: subscriptionId ?? this.subscriptionId,
        address: address ?? this.address,
        port: port ?? this.port,
        protocol: protocol ?? this.protocol,
        transport: transport ?? this.transport,
        security: security ?? this.security,
        country: country ?? this.country,
        favorite: favorite ?? this.favorite,
        latencyMs: latencyMs ?? this.latencyMs,
        downloadBps: downloadBps ?? this.downloadBps,
        health: health ?? this.health,
        uuid: uuid ?? this.uuid,
        password: password ?? this.password,
        method: method ?? this.method,
        flow: flow ?? this.flow,
        sni: sni ?? this.sni,
        fingerprint: fingerprint ?? this.fingerprint,
        alpn: alpn,
        tags: tags,
        publicKey: publicKey ?? this.publicKey,
        shortId: shortId ?? this.shortId,
        path: path ?? this.path,
        host: host ?? this.host,
        serviceName: serviceName ?? this.serviceName,
      );

  /// True for usable paths (healthy or not-yet-tested).
  bool get isUsable => health == 'healthy' || health == 'unknown';

  /// Sort weight for health: healthy first, then unknown/degraded,
  /// unhealthy last.
  int get healthWeight {
    switch (health) {
      case 'healthy':
        return 0;
      case 'unknown':
        return 1;
      case 'degraded':
        return 2;
      default:
        return 3;
    }
  }

  factory Server.fromJson(Map<String, dynamic> j) => Server(
        id: j['id'] as String? ?? '',
        name: j['name'] as String? ?? '',
        customName: j['customName'] as String? ?? '',
        remark: j['remark'] as String? ?? '',
        subscriptionId: j['subscriptionId'] as String? ?? '',
        address: j['address'] as String? ?? '',
        port: (j['port'] as num?)?.toInt() ?? 0,
        protocol: j['protocol'] as String? ?? '',
        transport: j['transport'] as String? ?? 'tcp',
        security: j['security'] as String? ?? 'none',
        country: j['country'] as String? ?? '',
        favorite: j['favorite'] as bool? ?? false,
        latencyMs: (j['latencyMs'] as num?)?.toInt() ?? -1,
        downloadBps: (j['downloadBps'] as num?)?.toInt() ?? 0,
        health: j['health'] as String? ?? 'unknown',
        uuid: j['uuid'] as String? ?? '',
        password: j['password'] as String? ?? '',
        method: j['method'] as String? ?? '',
        flow: j['flow'] as String? ?? '',
        sni: j['sni'] as String? ?? '',
        fingerprint: j['fingerprint'] as String? ?? '',
        alpn: j['alpn'] as String? ?? '',
        tags: List<String>.from(j['tags'] as List? ?? []),
        publicKey: j['publicKey'] as String? ?? '',
        shortId: j['shortId'] as String? ?? '',
        path: j['path'] as String? ?? '',
        host: j['host'] as String? ?? '',
        serviceName: j['serviceName'] as String? ?? '',
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'customName': customName,
        'remark': remark,
        'subscriptionId': subscriptionId,
        'address': address,
        'port': port,
        'protocol': protocol,
        'transport': transport,
        'security': security,
        'country': country,
        'favorite': favorite,
        'latencyMs': latencyMs,
        'downloadBps': downloadBps,
        'health': health,
        'uuid': uuid,
        'password': password,
        'method': method,
        'flow': flow,
        'sni': sni,
        'fingerprint': fingerprint,
        if (alpn.isNotEmpty) 'alpn': alpn,
        if (tags.isNotEmpty) 'tags': tags,
        'publicKey': publicKey,
        'shortId': shortId,
        'path': path,
        'host': host,
        'serviceName': serviceName,
      };

  /// Protocol-dependent detail rows for the expanded view (§17).
  List<MapEntry<String, String>> detailRows() {
    final rows = <MapEntry<String, String>>[
      MapEntry('Protocol', protocol.toUpperCase()),
      MapEntry('Transport', transport),
      MapEntry('Security', security),
      MapEntry('Address', address),
      MapEntry('Port', '$port'),
    ];
    void add(String k, String v) {
      if (v.isNotEmpty) rows.add(MapEntry(k, v));
    }

    add('SNI', sni);
    add('Fingerprint', fingerprint);
    add('Flow', flow);
    add(
        'Reality key',
        publicKey.isNotEmpty
            ? '${publicKey.substring(0, publicKey.length.clamp(0, 12))}…'
            : '');
    add('Short ID', shortId);
    add('Path', path);
    add('Host', host);
    add('Service', serviceName);
    add('Method', method);
    if (subscriptionId.isNotEmpty) {
      rows.add(const MapEntry('Subscription', 'yes'));
    }
    rows.add(MapEntry('Real delay', latencyLabel));
    if (downloadBps != 0) rows.add(MapEntry('Download speed', downloadLabel));
    rows.add(MapEntry('Health', health));
    return rows;
  }
}
