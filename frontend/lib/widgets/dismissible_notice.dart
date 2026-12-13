import 'package:flutter/material.dart';

/// Keep a dismissed notice hidden through refreshes. Removing the notice or
/// changing its message key resets dismissal for the next occurrence.
class DismissibleNotice extends StatefulWidget {
  const DismissibleNotice({required super.key, required this.builder});
  final Widget Function(Widget close) builder;

  @override
  State<DismissibleNotice> createState() => _DismissibleNoticeState();
}

class _DismissibleNoticeState extends State<DismissibleNotice> {
  bool _hidden = false;

  @override
  Widget build(BuildContext context) => _hidden
      ? const SizedBox.shrink()
      : widget.builder(IconButton(
          tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
          icon: const Icon(Icons.close_rounded, size: 17),
          visualDensity: VisualDensity.compact,
          onPressed: () => setState(() => _hidden = true),
        ));
}
