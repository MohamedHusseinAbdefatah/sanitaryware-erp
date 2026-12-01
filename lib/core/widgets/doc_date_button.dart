import 'package:flutter/material.dart';

import '../dates.dart';
import '../l10n/strings.dart';

/// The date of a new document: today unless another day is picked. A past
/// day keeps the current time of day, so documents of one day stay in the
/// order they were entered. A future day is not offered. Closed periods are
/// refused when saving.
class DocDateButton extends StatelessWidget {
  const DocDateButton({super.key, required this.value, required this.onChanged, this.enabled = true});

  /// Null means today (now).
  final DateTime? value;
  final ValueChanged<DateTime?> onChanged;
  final bool enabled;

  static bool _sameDay(DateTime a, DateTime b) => a.year == b.year && a.month == b.month && a.day == b.day;

  @override
  Widget build(BuildContext context) {
    final shown = value ?? DateTime.now();
    final past = value != null && !_sameDay(value!, DateTime.now());
    final text = Text('${Strings.date}: ${past ? formatDate(shown) : 'اليوم ${formatDate(shown)}'}');
    if (!enabled) return text;
    return Row(mainAxisSize: MainAxisSize.min, children: [
      OutlinedButton.icon(
        style: past ? OutlinedButton.styleFrom(foregroundColor: Colors.deepOrange) : null,
        onPressed: () async {
          final now = DateTime.now();
          final d = await showDatePicker(
            context: context,
            initialDate: shown,
            firstDate: DateTime(2000),
            lastDate: now,
            helpText: 'تاريخ الفاتورة',
          );
          if (d == null) return;
          onChanged(_sameDay(d, now) ? null : DateTime(d.year, d.month, d.day, now.hour, now.minute, now.second));
        },
        icon: const Icon(Icons.event, size: 18),
        label: text,
      ),
      if (past)
        IconButton(
          tooltip: 'رجوع لتاريخ اليوم',
          onPressed: () => onChanged(null),
          icon: const Icon(Icons.close, size: 18),
        ),
    ]);
  }
}
