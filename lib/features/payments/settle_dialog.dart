import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/session.dart';
import '../../core/money.dart';
import '../../core/providers.dart';
import '../../core/services/doc_types.dart';
import '../../core/widgets/feedback.dart';

/// "خصم تسوية": closes what is left on an invoice (fractions, 5 or 10 EGP
/// the customer won't pay, or what a supplier forgave) as a discount, so it
/// does not stay as "متبقي". Returns true when saved.
Future<bool> showSettleDialog(
  BuildContext context,
  WidgetRef ref, {
  required String refType,
  required int invoiceId,
  required int remaining,
}) async {
  final c = TextEditingController(text: formatMoney(remaining).replaceAll(',', ''));
  final customer = refType == RefType.salesInvoice;
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('خصم تسوية'),
      content: SizedBox(
        width: 420,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('المتبقي على الفاتورة: ${formatMoney(remaining)}'),
          const SizedBox(height: 6),
          Text(
            customer
                ? 'يُسجَّل المبلغ خصماً مسموحاً به للعميل وتُقفل الفاتورة؛ لا يدخل الخزنة ولا يبقى على العميل.'
                : 'يُسجَّل المبلغ خصماً مكتسباً من المورد وتُقفل الفاتورة؛ لا يخرج من الخزنة.',
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: c,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(labelText: 'مبلغ الخصم'),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('تسجيل الخصم')),
      ],
    ),
  );
  final amount = parseMoney(c.text);
  c.dispose();
  if (ok != true || !context.mounted) return false;
  if (amount == null || amount <= 0) {
    await showMessage(context, 'أدخل مبلغاً صحيحاً');
    return false;
  }
  final saved = await runGuarded(context, () async {
    await ref
        .read(paymentServiceProvider)
        .settle(refType, invoiceId, amount: amount, user: ref.read(currentUserProvider)!);
    return true;
  });
  if (saved == true && context.mounted) showToast(context, 'سُجِّل خصم تسوية ${formatMoney(amount)}');
  return saved == true;
}
