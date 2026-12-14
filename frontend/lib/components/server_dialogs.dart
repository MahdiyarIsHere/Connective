import 'package:flutter/material.dart';
import '../services/clipboard.dart';
import '../l10n/labels.dart';
import '../widgets/server_order.dart' show tr;

import '../models/server.dart';
import '../state/app_store.dart';
import '../theme/connective_theme.dart';
import '../widgets/common.dart';
import '../widgets/honey.dart';

/// Server add/edit dialog (§8): progressive disclosure — basic fields
/// first, protocol details collapsed in an expansion tile.
Future<void> showServerEditor(
    BuildContext context, AppStore store, Server? existing) async {
  final isNew = existing == null;
  final name = TextEditingController(text: existing?.name ?? '');
  final address = TextEditingController(text: existing?.address ?? '');
  final port = TextEditingController(
      text: existing != null ? '${existing.port}' : '443');
  var protocol = existing?.protocol ?? 'vless';
  var transport = existing?.transport ?? 'tcp';
  var security = existing?.security ?? 'none';
  final uuid = TextEditingController(text: existing?.uuid ?? '');
  final password = TextEditingController(text: existing?.password ?? '');
  final sni = TextEditingController(text: existing?.sni ?? '');
  final fp = TextEditingController(text: existing?.fingerprint ?? '');

  await showConnectiveDialog<void>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, setState) => HoneyDialog(
        title: localized(c, isNew ? 'Add server' : 'Edit server'),
        subtitle: isNew
            ? localized(c, 'Point Connective at a single endpoint')
            : tr(c, 'Update this endpoint\'s details',
                'مشخصات سرور را به‌روز کنید'),
        icon: Icons.dns_outlined,
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c),
              child: Text(localized(c, 'Cancel'))),
          FilledButton(
            onPressed: () {
              // Edit via copyWith: rebuilding a bare Server dropped
              // every field this dialog doesn't expose (method,
              // flow, Reality pbk/sid, path/host/serviceName,
              // customName/remark/favorite/health) and silently
              // broke REALITY/WS servers on save.
              final editedName = name.text.trim().isEmpty
                  ? address.text.trim()
                  : name.text.trim();
              final s = existing != null
                  ? existing.copyWith(
                      name: editedName,
                      address: address.text.trim(),
                      port: int.tryParse(port.text.trim()) ?? 0,
                      protocol: protocol,
                      transport: transport,
                      security: security,
                      uuid: uuid.text.trim(),
                      password: password.text,
                      sni: sni.text.trim(),
                      fingerprint: fp.text.trim(),
                    )
                  : Server(
                      id: '',
                      name: editedName,
                      address: address.text.trim(),
                      port: int.tryParse(port.text.trim()) ?? 0,
                      protocol: protocol,
                      transport: transport,
                      security: security,
                      uuid: uuid.text.trim(),
                      password: password.text,
                      sni: sni.text.trim(),
                      fingerprint: fp.text.trim(),
                    );
              Navigator.pop(c);
              store.saveServer(s);
            },
            child: Text(localized(c, 'Save')),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: name,
              autofocus: isNew,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                  labelText: localized(c, 'Name'),
                  hintText: 'e.g. Frankfurt · edge'),
            ),
            const SizedBox(height: ConnectiveTheme.s10),
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: address,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                        labelText: localized(c, 'Address'),
                        hintText: 'host or IP'),
                  ),
                ),
                const SizedBox(width: ConnectiveTheme.s10),
                Expanded(
                  child: TextField(
                    controller: port,
                    keyboardType: TextInputType.number,
                    decoration:
                        InputDecoration(labelText: localized(c, 'Port')),
                  ),
                ),
              ],
            ),
            const SizedBox(height: ConnectiveTheme.s10),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: protocol,
                    decoration:
                        InputDecoration(labelText: localized(c, 'Protocol')),
                    items: {
                      protocol,
                      'vless',
                      'vmess',
                      'trojan',
                      'shadowsocks',
                      'socks'
                    }
                        .map((e) => DropdownMenuItem(
                            value: e, child: Text(e.toUpperCase())))
                        .toList(),
                    onChanged: (v) => setState(() => protocol = v ?? protocol),
                  ),
                ),
                const SizedBox(width: ConnectiveTheme.s10),
                Expanded(
                  child: DropdownButtonFormField<String>(
                    isExpanded: true,
                    initialValue: transport,
                    decoration:
                        InputDecoration(labelText: localized(c, 'Transport')),
                    items: {transport, 'tcp', 'ws', 'grpc', 'h2'}
                        .map((e) => DropdownMenuItem(
                            value: e, child: Text(e.toUpperCase())))
                        .toList(),
                    onChanged: (v) =>
                        setState(() => transport = v ?? transport),
                  ),
                ),
              ],
            ),
            const SizedBox(height: ConnectiveTheme.s10),
            DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: security,
              decoration: InputDecoration(labelText: localized(c, 'Security')),
              items: {security, 'none', 'tls', 'reality'}
                  .map((e) =>
                      DropdownMenuItem(value: e, child: Text(e.toUpperCase())))
                  .toList(),
              onChanged: (v) => setState(() => security = v ?? security),
            ),
            const SizedBox(height: ConnectiveTheme.s8),
            Container(
              margin: const EdgeInsets.only(top: ConnectiveTheme.s4),
              decoration: BoxDecoration(
                color: ConnectiveTheme.of(c).surfaceHover,
                borderRadius: BorderRadius.circular(ConnectiveTheme.rMd),
                border: Border.all(color: ConnectiveTheme.of(c).border),
              ),
              child: ExpansionTile(
                initiallyExpanded: !isNew,
                shape: const RoundedRectangleBorder(
                    borderRadius:
                        BorderRadius.all(Radius.circular(ConnectiveTheme.rMd))),
                collapsedShape: const RoundedRectangleBorder(
                    borderRadius:
                        BorderRadius.all(Radius.circular(ConnectiveTheme.rMd))),
                iconColor: ConnectiveTheme.of(c).accent,
                collapsedIconColor: ConnectiveTheme.of(c).textTertiary,
                tilePadding:
                    const EdgeInsets.symmetric(horizontal: ConnectiveTheme.s13),
                childrenPadding: const EdgeInsets.fromLTRB(ConnectiveTheme.s13,
                    0, ConnectiveTheme.s13, ConnectiveTheme.s13),
                title: Text(localized(c, 'Authentication & TLS details'),
                    style: const TextStyle(
                        fontSize: ConnectiveTheme.fs12_5,
                        fontWeight: FontWeight.w600)),
                children: [
                  TextField(
                      controller: uuid,
                      decoration:
                          const InputDecoration(labelText: 'UUID / ID')),
                  const SizedBox(height: ConnectiveTheme.s8),
                  TextField(
                      controller: password,
                      obscureText: true,
                      decoration:
                          InputDecoration(labelText: localized(c, 'Password'))),
                  const SizedBox(height: ConnectiveTheme.s8),
                  TextField(
                      controller: sni,
                      decoration: const InputDecoration(labelText: 'SNI')),
                  const SizedBox(height: ConnectiveTheme.s8),
                  TextField(
                      controller: fp,
                      decoration:
                          const InputDecoration(labelText: 'Fingerprint')),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Import dialog: paste a share link (§8, §13).
Future<void> showImportDialog(BuildContext context, AppStore store) async {
  final link = TextEditingController();
  await showConnectiveDialog<void>(
    context: context,
    builder: (c) => HoneyDialog(
      title: localized(c, 'Import server'),
      subtitle: localized(c, 'Paste a share link — Connective parses the rest'),
      icon: Icons.link_rounded,
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(c),
            child: Text(localized(c, 'Cancel'))),
        FilledButton(
          onPressed: () {
            Navigator.pop(c);
            final l = link.text.trim();
            if (l.isNotEmpty) store.importServer(l);
          },
          child: Text(localized(c, 'Import')),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: link,
            autofocus: true,
            maxLines: 4,
            minLines: 3,
            style:
                const TextStyle(fontSize: ConnectiveTheme.fs12_5, height: 1.5),
            decoration: const InputDecoration(
              labelText: 'Paste share link (vless://, vmess://, …)',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: ConnectiveTheme.s12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.lock_outline_rounded,
                  size: 14, color: ConnectiveTheme.of(c).textTertiary),
              const SizedBox(width: ConnectiveTheme.s7),
              Expanded(
                child: Text(
                  'Credentials are stored locally and never leave this device.',
                  style: ConnectiveTheme.of(c).caption.copyWith(
                      height: 1.4, color: ConnectiveTheme.of(c).textTertiary),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

/// Copy helper with snackbar feedback.
Future<void> copyText(BuildContext context, String label, String text) async {
  await copySensitive(text);
  if (context.mounted) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('$label copied')));
  }
}
