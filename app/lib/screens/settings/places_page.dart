import 'package:flutter/material.dart';

import '../../theme.dart';

/// The square tick box at the end of a row. The row is what is tapped.
class CheckSquare extends StatelessWidget {
  const CheckSquare({super.key, required this.label, required this.checked});

  final String label;
  final bool checked;

  @override
  Widget build(BuildContext context) {
    final k = context.t;
    return Semantics(
      label: label,
      checked: checked,
      child: ExcludeSemantics(
        child: Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: checked ? k.accent : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: checked ? k.accent : k.secondary, width: 2),
          ),
          child: checked ? Icon(Icons.check, size: 18, color: k.background) : null,
        ),
      ),
    );
  }
}
