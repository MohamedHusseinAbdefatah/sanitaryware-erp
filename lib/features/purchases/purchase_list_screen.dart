import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/auth/auth_service.dart';
import '../../core/auth/session.dart';
import '../../core/dates.dart';
import '../../core/l10n/strings.dart';
import '../../core/money.dart';
import '../../core/providers.dart';
import '../../core/search_text.dart';
import '../../core/services/doc_types.dart';
import '../../core/services/purchase_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/data_list.dart';
import '../../core/widgets/list_kit.dart';
import '../shared/delete_cancelled.dart';

enum _Range { month, quarter, all }

/// Purchase invoices: the period's figures, a filter by where each invoice
/// stands with its money (overdue first in mind), and the list.
class PurchaseListScreen extends ConsumerStatefulWidget {
  const PurchaseListScreen({super.key});

  @override
  ConsumerState<PurchaseListScreen> createState() => _PurchaseListScreenState();
}

class _PurchaseListScreenState extends ConsumerState<PurchaseListScreen> {
  String _search = '';
  _Range _range = _Range.all;
  PayState? _state;

  @override
  Widget build(BuildContext context) {
    final rows = ref.watch(_purchasesProvider(_range));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PageHeader(
          title: Strings.purchases,
          icon: Icons.shopping_cart_outlined,
          subtitle: 'فواتير الشراء من الموردين، وما دُفع منها وما بقي',
          actions: [
            SearchBox(hint: Strings.searchPurchases, onChanged: (v) => setState(() => _search = v)),
            if (ref.watch(currentUserProvider)?.isAdmin ?? false)
              Tooltip(
                message: 'يحذف الفواتير الملغاة من القائمة نهائياً (المرتبطة بمرتجع أو أمر تبقى)',
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: AppColors.bad),
                  onPressed: () => deleteAllCancelled(context, ref, refType: RefType.purchaseInvoice),
                  icon: const Icon(Icons.delete_sweep_outlined),
                  label: const Text('حذف الملغاة'),
                ),
              ),
            SegmentedButton<_Range>(
              segments: const [
                ButtonSegment(value: _Range.month, label: Text(Strings.thisMonth)),
                ButtonSegment(value: _Range.quarter, label: Text('3 شهور')),
                ButtonSegment(value: _Range.all, label: Text(Strings.all)),
              ],
              selected: {_range},
              onSelectionChanged: (s) => setState(() => _range = s.single),
            ),
            OutlinedButton.icon(
              onPressed: () => context.go('/purchases/orders'),
              icon: const Icon(Icons.assignment_outlined),
              label: const Text('أوامر الشراء'),
            ),
            FilledButton.icon(
              onPressed: () => context.go('/purchases/new'),
              icon: const Icon(Icons.add),
              label: const Text(Strings.newPurchase),
            ),
          ],
        ),
        Expanded(
          child: rows.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('$e')),
            data: (all) {
              PayState stateOf(PurchaseInvoiceRow r) => payStateOf(
                  total: r.invoice.total,
                  paid: r.settled,
                  status: r.invoice.status,
                  dueDate: r.invoice.dueDate);
              final searched = all
                  .where((r) =>
                      matchesSearch(_search, [r.invoice.number, r.invoice.supplierInvoiceNo, r.supplierName]))
                  .toList();
              final active = searched.where((r) => r.invoice.status == DocStatus.active).toList();
              int count(PayState s) => searched.where((r) => stateOf(r) == s).length;
              final shown = _state == null ? searched : searched.where((r) => stateOf(r) == _state).toList();
              final total = active.fold(0, (s, r) => s + r.invoice.total);
              final paid = active.fold(0, (s, r) => s + r.paid);
              final overdue = active
                  .where((r) => stateOf(r) == PayState.overdue)
                  .fold(0, (s, r) => s + r.remaining);
              final left = active.fold(0, (s, r) => s + r.remaining);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SummaryStrip(items: [
                    SummaryItem('إجمالي المشتريات', formatMoney(total), icon: Icons.shopping_cart_outlined),
                    SummaryItem('عدد الفواتير', '${active.length}', icon: Icons.receipt_long_outlined),
                    SummaryItem('المدفوع', formatMoney(paid), icon: Icons.payments_outlined, tone: AppColors.good),
                    SummaryItem('المتبقي للموردين', formatMoney(left),
                        icon: Icons.pending_actions_outlined, tone: left > 0 ? AppColors.warn : null),
                    SummaryItem('متأخر السداد', formatMoney(overdue),
                        icon: Icons.alarm_outlined, tone: overdue > 0 ? AppColors.bad : null),
                  ]),
                  CountChips<PayState?>(
                    selected: _state,
                    onSelected: (v) => setState(() => _state = v),
                    options: [
                      (null, Strings.all, searched.length),
                      (PayState.overdue, payStateLabel(PayState.overdue), count(PayState.overdue)),
                      (PayState.unpaid, payStateLabel(PayState.unpaid), count(PayState.unpaid)),
                      (PayState.partial, payStateLabel(PayState.partial), count(PayState.partial)),
                      (PayState.paid, payStateLabel(PayState.paid), count(PayState.paid)),
                      (PayState.cancelled, payStateLabel(PayState.cancelled), count(PayState.cancelled)),
                    ],
                  ),
                  Expanded(
                    child: DataList<PurchaseInvoiceRow>(
                      rows: shown,
                      emptyText: Strings.noInvoices,
                      onTap: (r) => context.go('/purchases/${r.invoice.id}'),
                      rowColor: (r) => r.invoice.status == DocStatus.cancelled ? AppColors.canvas : null,
                      trailing: (r) => r.invoice.status == DocStatus.cancelled &&
                              (ref.watch(currentUserProvider)?.isAdmin ?? false)
                          ? IconButton(
                              tooltip: 'حذف نهائي',
                              icon: const Icon(Icons.delete_forever_outlined, color: AppColors.bad),
                              onPressed: () => deleteCancelledInvoice(context, ref,
                                  refType: RefType.purchaseInvoice, invoiceId: r.invoice.id, number: r.invoice.number),
                            )
                          : const SizedBox.shrink(),
                      columns: [
                        DataListColumn(Strings.invoiceNo, sortValue: (r) => r.invoice.number, flex: 2, (r) => Text(r.invoice.number,
                            style: const TextStyle(fontWeight: FontWeight.w700))),
                        DataListColumn(Strings.supplierInvoiceNo, flex: 2, (r) => Text(r.invoice.supplierInvoiceNo ?? '')),
                        DataListColumn(Strings.date, sortValue: (r) => r.invoice.date, flex: 2, (r) => Text(formatDate(r.invoice.date))),
                        DataListColumn(Strings.supplier, flex: 3, (r) => InkWell(
                              onTap: () => context.go('/suppliers/${r.invoice.supplierId}'),
                              child: Text(r.supplierName,
                                  style: const TextStyle(color: AppColors.brand, fontWeight: FontWeight.w600)),
                            )),
                        DataListColumn(Strings.total, sortValue: (r) => r.invoice.total, flex: 2, numeric: true, (r) => Text(formatMoney(r.invoice.total))),
                        DataListColumn(Strings.remaining, sortValue: (r) => r.remaining, flex: 2, numeric: true, (r) {
                          final left = r.remaining;

                          return Text(formatMoney(left),
                              style: left > 0 ? const TextStyle(fontWeight: FontWeight.w700) : null);
                        }),
                        DataListColumn('الاستحقاق', sortValue: (r) => r.invoice.dueDate, flex: 2, (r) => Text(r.invoice.dueDate == null ? '' : formatDate(r.invoice.dueDate!))),
                        DataListColumn('الاستلام', sortValue: (r) => r.pendingQty, flex: 2, (r) {
                          if (r.invoice.status == DocStatus.cancelled) return const Text('');
                          final (label, color) = switch (r.receipt) {
                            'pending' => ('لم تُستلم', AppColors.bad),
                            'partial' => ('استلام جزئي', AppColors.warn),
                            _ => ('مستلمة', AppColors.good),
                          };
                          return Text(label, style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 12.5));
                        }),
                        DataListColumn(Strings.status, flex: 2, numeric: true, (r) => payStatePill(stateOf(r))),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

final _purchasesProvider = StreamProvider.autoDispose.family<List<PurchaseInvoiceRow>, _Range>((ref, range) {
  final now = DateTime.now();
  final from = switch (range) {
    _Range.month => DateTime(now.year, now.month),
    _Range.quarter => DateTime(now.year, now.month - 2),
    _Range.all => null,
  };
  return ref.watch(purchaseServiceProvider).watchList(from: from, to: from == null ? null : now);
});
