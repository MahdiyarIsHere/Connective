import 'dart:io';
import '../models/settings.dart';
import '../state/app_store.dart';

String previewRoute(AppSettings settings, String destination, String app) {
  final host =
      destination.trim().toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  final listed = settings.splitApps.contains(app);
  if (app.isNotEmpty) {
    if (settings.splitMode == 'only' && !listed) {
      return 'Direct · Outside the app list';
    }
    if (settings.splitMode == 'bypass' && listed) return 'Direct · App bypass';
    if (settings.splitMode == 'only' && listed && !Platform.isAndroid) {
      return 'VPN · App list';
    }
  } else if (settings.splitMode == 'only') {
    return 'Choose an app to check app-only routing.';
  }
  if (host.isEmpty) return 'Enter a domain or IP for the destination rule.';
  for (final rule in settings.domainRules) {
    final parts = rule.split(' ');
    if (host == parts.last || host.endsWith('.${parts.last}')) {
      return '${parts.first == 'direct' ? 'Direct' : 'VPN'} · ${parts.last}';
    }
  }
  final ip = InternetAddress.tryParse(host);
  if (ip != null) {
    final b = ip.rawAddress;
    if (ip.isLoopback ||
        ip.type == InternetAddressType.IPv6 && ip.isLinkLocal) {
      return 'Direct · Local address';
    }
    if (settings.routingMode != 'global' &&
        (ip.type == InternetAddressType.IPv4
            ? b[0] == 10 ||
                b[0] == 172 && b[1] >= 16 && b[1] <= 31 ||
                b[0] == 192 && b[1] == 168
            : b[0] & 254 == 252)) {
      return 'Direct · Private address';
    }
  }
  if (settings.routingMode == 'iran-direct') {
    if (host.endsWith('.ir')) return 'Direct expected · Iranian domain';
    return 'Iran Direct · The live domain and IP lists decide this route.';
  }
  return 'VPN · Default route';
}

/// Only fixed descriptions and aggregate values are eligible for export.
Future<Map<String, String>> diagnose(AppStore store) async {
  final result = <String, String>{};
  final server = store.activeServer ?? store.selectedServer;
  final sub = store.subscriptions
      .where((s) => s.id == server?.subscriptionId)
      .firstOrNull;
  try {
    final state = await store.client
        .call('state.get')
        .timeout(const Duration(seconds: 5));
    result['VPN service'] = state['state'] == 'connected'
        ? 'Connected'
        : 'Available · No verified connection';
    if (state['state'] == 'connected') {
      try {
        result['VPN data path'] =
            await store.client.call('connection.probe') == true
                ? 'Test traffic passed'
                : 'Test failed · Check the server or reconnect';
      } catch (_) {
        result['VPN data path'] = 'Check unavailable';
      }
    }
  } catch (_) {
    result['VPN service'] = 'Unavailable · Restart Connective';
  }
  result['Server'] = server == null
      ? 'Select a server'
      : server.health == 'unhealthy'
          ? 'Unreachable at last test · Test again'
          : server.latencyMs < 0
              ? 'No delay measurement'
              : 'Last delay ${server.latencyMs} ms';
  result['Subscription'] = sub == null
      ? 'No subscription selected'
      : sub.lastError.isNotEmpty
          ? 'Refresh failed · Update subscription'
          : sub.traffic.expire?.isBefore(DateTime.now()) == true
              ? 'Expired · Renew plan'
              : sub.traffic.usedFraction >= 1
                  ? 'Quota used · Renew plan'
                  : 'No reported issue';
  result['Routing'] = store.routingPendingReconnect
      ? 'Reconnect to apply changes'
      : store.activeSettings.routingMode;
  result['TUN'] = store.foreignTun.isNotEmpty
      ? 'Another tunnel detected'
      : store.activeSettings.tunEnabled
          ? 'Enabled in settings'
          : 'Proxy only';
  final url = Uri.tryParse(store.settings.connectionTestUrl);
  if (url != null &&
      ['http', 'https'].contains(url.scheme) &&
      url.host.isNotEmpty) {
    try {
      final addresses = await InternetAddress.lookup(url.host)
          .timeout(const Duration(seconds: 5));
      result['System DNS'] = addresses.isEmpty
          ? 'No address · Review DNS settings'
          : 'Resolved test host';
    } catch (_) {
      result['System DNS'] = 'Lookup failed · Review DNS settings';
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final request =
          await client.headUrl(url).timeout(const Duration(seconds: 6));
      request.followRedirects = false;
      final response =
          await request.close().timeout(const Duration(seconds: 6));
      result['Device HTTP'] =
          'Test endpoint replied · HTTP ${response.statusCode}';
    } catch (_) {
      result['Device HTTP'] = 'No response · Check the network and test URL';
    } finally {
      client.close(force: true);
    }
  }
  return result;
}
