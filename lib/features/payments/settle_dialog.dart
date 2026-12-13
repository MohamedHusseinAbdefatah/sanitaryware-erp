import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/session.dart';
import '../../core/money.dart';
import '../../core/providers.dart';
import '../../core/services/doc_types.dart';
import '../../core/widgets/feedback.dart';

/// "تسوية": what is left on an invoice is either taken off as a discount
/// (fractions, 5 or 10 EGP the customer won't pay, or what a supplier
/// forgave) or, on a sale, rounded up (0.67 left becomes 1.00 to pay).
/// Returns true when saved.
Future<bool> showSettleDialog(
  BuildContext context,
  WidgetRef ref, {
  required String refType,
  required int invoiceId,
  required int remaining,
}) async {
  final customer = refType == RefType.salesInvoice;
  final down = TextEditingController(text: formatMoney(remaining).replaceAll(',', ''));
  // Up to the next whole pound by default.
  final upTarget = remaining % 100 == 0 ? remaining : (remaining ~/ 100 + 1) * 100;
  final up = TextEditingController(text: formatMoney(upTarget).replaceAll(',', ''));
  var roundUp = false;
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: const Text('تسوية المتبقي'),
        content: SizedBox(
          width: 440,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('المتبقي على الفاتورة: ${formatMoney(remaining)}',
                style: const TextStyle(fontWeight: FontWeight.w700)),
            const SizedBox(height: 10),
            if (customer)
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, icon: Icon(Icons.remove), label: Text('شيل الكسر (خصم)')),
                  ButtonSegment(value: true, icon: Icon(Icons.add), label: Text('قرّبه لأعلى')),
                ],
                selected: {roundUp},
                onSelectionChanged: (s) => setState(() => roundUp = s.first),
              ),
            const SizedBox(height: 10),
            if (!roundUp) ...[
              Text(
                customer
                    ? 'يُسجَّل المبلغ خصماً مسموحاً به للعميل وتُقفل الفاتورة؛ لا يدخل الخزنة ولا يبقى على العميل.'
                    : 'يُسجَّل المبلغ خصماً مكتسباً من المورد وتُقفل الفاتورة؛ لا يخرج من الخزنة.',
                style: const TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: down,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'مبلغ الخصم'),
              ),
            ] else ...[
              const Text(
                'يصبح المتبقي على العميل هو المبلغ المقرَّب، والفرق يُضاف للفاتورة كتقريب. '
                'بعدها سجّل التحصيل بالمبلغ المقرَّب.',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: up,
                autofocus: true,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'المتبقي بعد التقريب'),
              ),
            ],
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(roundUp ? 'تقريب لأعلى' : 'تسجيل الخصم'),
          ),
        ],
      ),
    ),
  );
  final amount = parseMoney(down.text);
  final target = parseMoney(up.text);
  down.dispose();
  up.dispose();
  if (ok != true || !context.mounted) return false;
  final user = ref.read(currentUserProvider)!;
  if (roundUp) {
    if (target == null || target <= remaining) {
      await showMessage(context, 'المبلغ المقرَّب يكون أكبر من المتبقي (${formatMoney(remaining)})');
      return false;
    }
    final saved = await runGuarded(context, () async {
      await ref.read(salesServiceProvider).roundUp(invoiceId, target - remaining, user: user);
      return true;
    });
    if (saved == true && context.mounted) {
      showToast(context, 'قُرِّب المتبقي إلى ${formatMoney(target)}؛ سجّل التحصيل');
    }
    return saved == true;
  }
  if (amount == null || amount <= 0) {
    await showMessage(context, 'أدخل مبلغاً صحيحاً');
    return false;
  }
  final saved = await runGuarded(context, () async {
    await ref.read(paymentServiceProvider).settle(refType, invoiceId, amount: amount, user: user);
    return true;
  });
  if (saved == true && context.mounted) showToast(context, 'سُجِّل خصم تسوية ${formatMoney(amount)}');
  return saved == true;
}
