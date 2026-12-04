import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/printing/whatsapp_share.dart';
import '../../core/providers.dart';
import '../../core/quantity.dart';
import '../../core/services/sales_order_service.dart';
import '../../core/theme.dart';
import 'sales_orders_dialog.dart';

final specialToBuyProvider = StreamProvider.autoDispose<List<SpecialToBuy>>(
    (ref) => ref.watch(salesOrderServiceProvider).watchSpecialToBuy());

/// What was sold "تحت الطلب" and still has to be bought: each line with
/// its customer, order and supplier. "طلب من المورد" opens the supplier's
/// WhatsApp with the items written out; the order opens to set the
/// supplier and cost or to deliver.
Future<void> showSpecialToBuy(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const _SpecialToBuyDialog());

class _SpecialToBuyDialog extends ConsumerWidget {
  const _SpecialToBuyDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rows = ref.watch(specialToBuyProvider).valueOrNull ?? const <SpecialToBuy>[];
    final bySupplier = <String, List<SpecialToBuy>>{};
    for (final r in rows) {
      (bySupplier[r.supplierName ?? 'بدون مورد بعد'] ??= []).add(r);
    }
    return AlertDialog(
      title: const Text('أصناف تحت الطلب تحتاج شراء'),
      content: SizedBox(
        width: 760,
        height: 480,
        child: rows.isEmpty
            ? const Center(child: Text('لا توجد أصناف تحت الطلب تنتظر الشراء', style: TextStyle(color: AppColors.muted)))
            : ListView(children: [
                for (final e in bySupplier.entries) ...[
                  Padding(
                    padding: const EdgeInsets.only(top: 10, bottom: 4),
                    child: Row(children: [
                      Expanded(
                        child: Text(e.key, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
                      ),
                      if (e.value.first.supplierName != null)
                        TextButton.icon(
                          onPressed: () => openWhatsAppText(
                            e.value.first.supplierPhone,
                            [
                              'مطلوب من فضلكم:',
                              for (final r in e.value) '- ${r.productName}: ${formatQty(r.remaining)}',
                            ].join('\n'),
                          ),
                          icon: const Icon(Icons.send_outlined, color: Color(0xFF25D366)),
                          label: const Text('طلب من المورد واتساب'),
                        ),
                    ]),
                  ),
                  for (final r in e.value)
                    ListTile(
                      dense: true,
                      title: Text('${r.productName} — ${formatQty(r.remaining)}'),
                      subtitle: Text('${r.customerName} · أمر ${r.orderNumber}'),
                      trailing: const Icon(Icons.open_in_new, size: 18),
                      onTap: () => showSalesOrder(context, r.orderId),
                    ),
                  const Divider(),
                ],
              ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('إغلاق'))],
    );
  }
}
