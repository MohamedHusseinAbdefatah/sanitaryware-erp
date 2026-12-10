import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/session.dart';
import '../../core/providers.dart';
import '../../core/services/cancelled_invoice_service.dart';
import '../../core/services/doc_types.dart';
import '../../core/theme.dart';
import '../../core/widgets/feedback.dart';

Future<bool> _confirm(BuildContext context, String title, String text) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(width: 420, child: Text(text)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.bad),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('حذف نهائي'),
          ),
        ],
      ),
    ) ??
    false;

/// "حذف نهائي" of one cancelled invoice (owner). True when deleted.
Future<bool> deleteCancelledInvoice(
  BuildContext context,
  WidgetRef ref, {
  required String refType,
  required int invoiceId,
  required String number,
}) async {
  if (!await _confirm(context, 'حذف الفاتورة الملغاة $number',
      'تختفي الفاتورة الملغاة من القوائم نهائياً ولا يمكن استرجاعها. المخزون والأرصدة لا تتغير لأنها ملغاة أصلاً، ويبقى أثرها في سجل العمليات.')) {
    return false;
  }
  if (!context.mounted) return false;
  final svc = CancelledInvoiceService(ref.read(databaseProvider));
  final user = ref.read(currentUserProvider)!;
  final ok = await runGuarded(context, () async {
    refType == RefType.salesInvoice
        ? await svc.deleteSale(invoiceId, user: user)
        : await svc.deletePurchase(invoiceId, user: user);
    return true;
  });
  if (ok == true && context.mounted) showToast(context, 'حُذفت الفاتورة $number');
  return ok == true;
}

/// "حذف الفواتير الملغاة": every cancelled invoice of the kind that can go.
/// The ones that must stay (with a return, from an order...) are counted.
Future<void> deleteAllCancelled(BuildContext context, WidgetRef ref, {required String refType}) async {
  final svc = CancelledInvoiceService(ref.read(databaseProvider));
  final ids = await svc.deletable(refType);
  if (!context.mounted) return;
  if (ids.isEmpty) {
    await showMessage(context, 'لا توجد فواتير ملغاة');
    return;
  }
  if (!await _confirm(context, 'حذف الفواتير الملغاة (${ids.length})',
      'تُحذف كل الفواتير الملغاة نهائياً من القوائم. الفاتورة الملغاة التي عليها مرتجع أو جاءت من أمر تبقى. المخزون والأرصدة لا تتغير.')) {
    return;
  }
  if (!context.mounted) return;
  final user = ref.read(currentUserProvider)!;
  var done = 0, kept = 0;
  for (final id in ids) {
    try {
      refType == RefType.salesInvoice
          ? await svc.deleteSale(id, user: user)
          : await svc.deletePurchase(id, user: user);
      done++;
    } catch (_) {
      kept++;
    }
  }
  if (context.mounted) {
    showToast(context, 'حُذفت $done فاتورة ملغاة${kept > 0 ? '، وبقيت $kept لارتباطها بمستندات أخرى' : ''}');
  }
}
