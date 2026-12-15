import 'package:flutter/material.dart';

import '../state/app_store.dart';
import '../stitch/widgets/common.dart';
import 'server_order.dart';
import 'guide_label.dart';

class SudoSetting extends StatelessWidget {
  const SudoSetting(this.store, {super.key});
  final AppStore store;

  Future<void> _delete(BuildContext context) async {
    final ok = await store.changeSudoPassword(null);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(ok
            ? tr(context, 'Saved sudo password deleted.',
                'گذرواژه ذخیره‌شده sudo حذف شد.')
            : tr(
                context,
                'Could not delete the sudo password. Unlock your desktop keyring and try again.',
                'حذف گذرواژه sudo ممکن نشد. قفل دسته‌کلید را باز کنید و دوباره تلاش کنید.'))));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final title =
              tr(context, 'Remember sudo password', 'ذخیره گذرواژه sudo');
          return SettingRow(
            title: title,
            guide: SettingGuide.sudo,
            subtitle: store.sudoStored && !store.sudoEnabled
                ? tr(
                    context,
                    'Saved password disabled. Save a new one or delete it.',
                    'گذرواژه ذخیره‌شده غیرفعال است. آن را حذف یا جایگزین کنید.')
                : tr(
                    context,
                    'Use the desktop keyring for VPN permissions across sessions.',
                    'برای مجوزهای VPN در نشست‌های بعدی از دسته‌کلید سیستم استفاده شود.'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              Checkbox(
                key: const Key('remember-sudo'),
                semanticLabel: title,
                value: store.sudoEnabled,
                onChanged: store.sudoBusy
                    ? null
                    : (enabled) {
                        if (enabled == true) {
                          showDialog<void>(
                              context: context,
                              barrierDismissible: false,
                              builder: (_) => _PasswordDialog(store));
                        } else {
                          _delete(context);
                        }
                      },
              ),
              TextButton.icon(
                key: const Key('delete-sudo'),
                onPressed: store.sudoStored && !store.sudoBusy
                    ? () => _delete(context)
                    : null,
                icon: const Icon(Icons.delete_outline, size: 18),
                label: Text(tr(context, 'Delete', 'حذف')),
              ),
            ]),
          );
        },
      );
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog(this.store);
  final AppStore store;
  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final password = TextEditingController();
  bool busy = false, failed = false;
  @override
  void dispose() {
    password.dispose();
    super.dispose();
  }

  Future<void> save() async {
    if (busy || password.text.isEmpty) return;
    setState(() {
      busy = true;
      failed = false;
    });
    final result = widget.store.changeSudoPassword(password.text);
    password.clear();
    final ok = await result;
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        busy = false;
        failed = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !busy,
        child: AlertDialog(
          title:
              Text(tr(context, 'Remember sudo password', 'ذخیره گذرواژه sudo')),
          content: SizedBox(
              width: 380,
              child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tr(
                        context,
                        'Connective will verify your password with sudo and save it in your Linux keyring. Uncheck the box or choose Delete to remove it.',
                        'کانکتیو گذرواژه را با sudo بررسی و در دسته‌کلید لینوکس ذخیره می‌کند. برای حذف آن تیک را بردارید یا حذف را بزنید.')),
                    const SizedBox(height: 16),
                    TextField(
                      controller: password,
                      autofocus: true,
                      obscureText: true,
                      enableSuggestions: false,
                      autocorrect: false,
                      enableIMEPersonalizedLearning: false,
                      enabled: !busy,
                      onSubmitted: (_) => save(),
                      decoration: InputDecoration(
                          labelText:
                              tr(context, 'Sudo password', 'گذرواژه sudo')),
                    ),
                    if (failed)
                      Text(
                          tr(
                              context,
                              'Could not save. Check your password, sudo access, and unlocked keyring with secret-tool installed.',
                              'ذخیره نشد. گذرواژه، مجوز sudo، باز بودن دسته‌کلید و نصب secret-tool را بررسی کنید.'),
                          style: TextStyle(
                              color: Theme.of(context).colorScheme.error)),
                    if (busy) const LinearProgressIndicator(),
                  ])),
          actions: [
            TextButton(
                onPressed: busy ? null : () => Navigator.pop(context),
                child: Text(tr(context, 'Cancel', 'لغو'))),
            ValueListenableBuilder(
                valueListenable: password,
                builder: (context, value, _) => FilledButton(
                    onPressed: busy || value.text.isEmpty ? null : save,
                    child: Text(tr(context, 'Save', 'ذخیره')))),
          ],
        ),
      );
}
