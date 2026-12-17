import 'package:flutter/material.dart';

import '../../desktop/desktop.dart';
import '../../layout/adaptive.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../../theme.dart';

/// How a piece of a status line is coloured.
enum Tone { normal, ok, warn, danger, quiet }

/// One piece of a status line: "Ready" in the good colour inside "Gemma 4 E2B · Ready · Web search off".
class Part {
  const Part(this.text, [this.tone = Tone.normal, this.icon]);

  final String text;
  final Tone tone;

  /// A small icon before the text, in the same colour (the info mark of "Places not available yet").
  final IconData? icon;
}

/// The pieces joined with " · ".
List<Part> joinParts(List<List<Part>> pieces) {
  final out = <Part>[];
  for (final p in pieces) {
    if (p.isEmpty) continue;
    if (out.isNotEmpty) out.add(const Part(' · '));
    out.addAll(p);
  }
  return out;
}

Color toneColor(CacheTokens k, Tone t) => switch (t) {
  Tone.normal => k.secondary,
  Tone.ok => k.ok,
  Tone.warn => k.warning,
  Tone.danger => k.emergency,
  Tone.quiet => k.secondary,
};

/// The small text under a row's name: one short line by default (it ends in an ellipsis), [maxLines] null for a fact that wraps.
Widget statusText(BuildContext context, List<Part> parts, {double size = 13, int? maxLines = 1}) {
  final k = context.t;
  return Text.rich(
    TextSpan(
      children: [
        for (final p in parts) ...[
          if (p.icon != null)
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Padding(padding: const EdgeInsets.only(right: 3), child: Icon(p.icon, size: size + 1, color: toneColor(k, p.tone))),
            ),
          TextSpan(text: p.text, style: TextStyle(color: toneColor(k, p.tone))),
        ],
      ],
      style: TextStyle(fontSize: size, height: 1.35, color: k.secondary),
    ),
    maxLines: maxLines,
    overflow: maxLines == null ? null : TextOverflow.ellipsis,
  );
}

/// A Settings page: a back arrow, the title and the content, with the margins of the design.
class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.title, required this.children, this.bottom, this.eager = false});

  final String title;
  final List<Widget> children;

  /// Mounts the whole page so a deep link can locate an offscreen row.
  final bool eager;

  /// Something fixed under the list.
  final Widget? bottom;

  @override
  Widget build(BuildContext context) {
    final contents = [
      for (var i = 0; i < children.length; i++) ...[
        if (i > 0) const SizedBox(height: 14),
        children[i],
      ],
    ];
    return Scaffold(
      appBar: AppBar(leading: paneShowButton(context), title: Text(title)),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Expanded(
              // A wide pane keeps the rows to the content width, centred (see ContentWidth).
              child: LayoutBuilder(
                builder: (context, c) => ListView(
                  padding: settingsDetailPad(context, c.maxWidth, min: 12).copyWith(top: 4, bottom: 24),
                  children: eager ? [Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: contents)] : contents,
                ),
              ),
            ),
            if (bottom != null) ContentWidth(child: bottom!),
          ],
        ),
      ),
    );
  }
}

class _RowPlace extends InheritedWidget {
  const _RowPlace({required this.first, required this.last, required super.child});

  final bool first;
  final bool last;

  static _RowPlace? of(BuildContext c) => c.dependOnInheritedWidgetOfExactType<_RowPlace>();

  @override
  bool updateShouldNotify(_RowPlace old) => first != old.first || last != old.last;
}

/// A heading over a group, in small capitals.
class GroupLabel extends StatelessWidget {
  const GroupLabel(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    // On the desktop the label's edge is the card's edge.
    padding: isLinuxDesktop(context) ? const EdgeInsets.fromLTRB(0, 12, 0, 8) : const EdgeInsets.fromLTRB(6, 6, 6, 6),
    child: Text(
      text.toUpperCase(),
      style: TextStyle(fontSize: 12, letterSpacing: 0.7, color: context.t.secondary, fontWeight: FontWeight.w500),
    ),
  );
}

/// Rows stacked tight: round on the outer corners, square on the ones between rows. An optional [label] sits above.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, this.label, required this.rows});

  final String? label;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (label != null) GroupLabel(label!),
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) SizedBox(height: flatListRows(context) ? 0 : 2),
          _RowPlace(first: i == 0, last: i == rows.length - 1, child: rows[i]),
        ],
      ],
    );
  }
}

/// One row of a group: an optional icon (or other leading widget), a name, a status line and what sits at the end (a chevron by
/// default when it can be tapped).
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    super.key,
    this.icon,
    this.leading,
    required this.title,
    this.status,
    this.statusWidget,
    this.trailing,
    this.onTap,
    this.chevron,
    this.dim = false,
    this.danger = false,
    this.statusLines = 1,
    this.onHold,
    this.holdLabel = 'Options',
    this.selected = false,
    this.titleLines = 1,
    this.compact = false,
  });

  /// The Linux desktop's flat 44-pixel row, for a group drawn as one table-like card (Storage); the index lists get the flat 52-pixel
  /// row by themselves.
  final bool compact;

  /// Lines the name may take (a book's title in a narrow list: 2).
  final int titleLines;

  /// The row whose page is open beside the list (a tablet's two panes): tinted.
  final bool selected;

  final IconData? icon;
  final Widget? leading;
  final String title;
  final List<Part>? status;
  final Widget? statusWidget;
  final Widget? trailing;
  final VoidCallback? onTap;

  /// Shows a chevron; by default when [onTap] is set and there is no [trailing].
  final bool? chevron;

  /// Greyed (for example a switch that cannot be used yet).
  final bool dim;
  final bool danger;

  /// Lines the status may take; null lets a long fact wrap.
  final int? statusLines;

  /// Press and hold: the row's menu (also in the accessibility actions as [holdLabel]).
  final VoidCallback? onHold;
  final String holdLabel;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    final place = _RowPlace.of(context);
    final first = place?.first ?? true;
    final last = place?.last ?? true;
    final radius = BorderRadius.vertical(
      top: Radius.circular(first ? 16 : 4),
      bottom: Radius.circular(last ? 16 : 4),
    );
    // The index list of a two-pane page on the Linux desktop: flat 52-pixel rows with a hairline, no chevron, and the chosen one
    // marked by a tint and a bar on its left edge.
    final flat = compact || flatListRows(context);
    final showChevron = !flat && (chevron ?? (onTap != null && trailing == null));
    final titleColor = danger ? k.emergency : (dim ? k.secondary : k.text);
    final lead = leading ?? (icon == null ? null : Icon(icon, size: 22, color: k.secondary));
    final hold = onHold;
    return Semantics(
      container: true,
      customSemanticsActions: hold == null ? null : {CustomSemanticsAction(label: holdLabel): hold},
      selected: selected,
      child: _flatFrame(
        flat,
        k,
        Material(
        color: flat
            ? (selected ? k.primary.withValues(alpha: 0.28) : Colors.transparent)
            : (selected ? Color.alphaBlend(k.accent.withValues(alpha: 0.16), k.surface) : k.surface),
        borderRadius: flat ? BorderRadius.zero : radius,
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: hold == null
              ? null
              : () {
                  HapticFeedback.mediumImpact();
                  hold();
                },
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 44 : 52),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: flat ? 16 : 14, vertical: 9),
              child: Row(
                children: [
                  if (lead != null) ...[lead, const SizedBox(width: 14)],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(title, maxLines: titleLines, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: titleColor)),
                        if (status != null || statusWidget != null) ...[
                          const SizedBox(height: 2),
                          statusWidget ?? statusText(context, status!, maxLines: statusLines),
                        ],
                      ],
                    ),
                  ),
                  if (trailing != null) ...[const SizedBox(width: 10), trailing!],
                  if (showChevron) ...[
                    const SizedBox(width: 6),
                    Icon(Icons.chevron_right, color: k.secondary.withValues(alpha: 0.8)),
                  ],
                ],
              ),
            ),
          ),
        ),
        ),
      ),
    );
  }

  /// The flat row's hairline under it and, for the chosen row, the bar on its left edge; [row] alone otherwise.
  Widget _flatFrame(bool flat, CacheTokens k, Widget row) {
    if (!flat) return row;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(color: selected ? k.accent : Colors.transparent, width: 3),
          bottom: BorderSide(color: k.secondary.withValues(alpha: 0.2)),
        ),
      ),
      child: row,
    );
  }
}

/// A row with a switch. [onChanged] null makes it unusable and dims it.
class SwitchRow extends StatelessWidget {
  const SwitchRow({super.key, this.icon, required this.title, this.status, this.statusWidget, required this.value, required this.onChanged});

  final IconData? icon;

  /// Shown in place of [status] (a progress bar under a line).
  final Widget? statusWidget;

  final String title;
  final List<Part>? status;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final on = onChanged;
    return SettingsRow(
      icon: icon,
      title: title,
      statusWidget: statusWidget,
      status: status,
      dim: on == null,
      onTap: on == null ? null : () => on(!value),
      trailing: Switch(value: value, onChanged: on),
    );
  }
}

/// A small outlined button at the end of a row ("Set up", "Replace").
class RowButton extends StatelessWidget {
  const RowButton({super.key, required this.label, required this.onPressed, this.semanticLabel});

  final String label;
  final String? semanticLabel;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: k.accent,
        side: BorderSide(color: k.accent, width: 1.5),
        minimumSize: const Size(0, 36),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        shape: kControlShape,
      ),
      child: Text(label, semanticsLabel: semanticLabel, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
    );
  }
}

/// The one Advanced row at the bottom of a page.
class AdvancedRow extends StatelessWidget {
  const AdvancedRow({super.key, required this.status, required this.onTap});

  final String status;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    if (isLinuxDesktop(context)) {
      // A 44-pixel row between hairlines, in the table's language, not an outlined bar.
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: k.secondary.withValues(alpha: 0.2)), bottom: BorderSide(color: k.secondary.withValues(alpha: 0.2))),
        ),
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: 44,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Text('Advanced', style: TextStyle(fontSize: 15, color: k.text)),
                  const SizedBox(width: 10),
                  Expanded(child: Text(status, textAlign: TextAlign.end, style: TextStyle(fontSize: 14, color: k.secondary))),
                  const SizedBox(width: 6),
                  Icon(Icons.chevron_right, color: k.secondary.withValues(alpha: 0.8)),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return Material(
      color: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: k.secondary.withValues(alpha: 0.5), width: 1.5)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
          child: Row(
            children: [
              Text('Advanced', style: TextStyle(fontSize: 15, color: k.text)),
              const SizedBox(width: 10),
              Expanded(child: Text(status, textAlign: TextAlign.end, style: TextStyle(fontSize: 14, color: k.secondary))),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right, color: k.secondary.withValues(alpha: 0.8)),
            ],
          ),
        ),
      ),
    );
  }
}

/// A line of small explanation under a group.
class NoteText extends StatelessWidget {
  const NoteText(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6),
    child: Text(text, style: TextStyle(fontSize: 13, height: 1.45, color: context.t.secondary)),
  );
}

void say(BuildContext context, String text, {SnackBarAction? action}) {
  final m = ScaffoldMessenger.of(context);
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(content: Text(text), action: action));
}
