import 'package:drift/drift.dart' show BooleanExpressionOperators;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/auth/auth_service.dart';
import '../../core/auth/session.dart';
import '../../core/dates.dart';
import '../../core/l10n/strings.dart';
import '../../core/money.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/whatsapp_share.dart';
import '../../core/providers.dart';
import '../../core/quantity.dart';
import '../../core/db/database.dart';
import '../../core/services/sales_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/document_view.dart';
import '../payments/payment_dialog.dart';
import '../payments/payments_screen.dart';
import '../../core/widgets/feedback.dart';
import '../payments/settle_dialog.dart';
import '../shared/delete_cancelled.dart';

/// A posted invoice, read-only. Posted invoices are never edited: the admin
/// cancels and the invoice is entered again.
class SaleViewScreen extends ConsumerStatefulWidget {
  const SaleViewScreen({super.key, required this.invoiceId});

  final int invoiceId;

  @override
  ConsumerState<SaleViewScreen> createState() => _SaleViewScreenState();
}

class _SaleViewScreenState extends ConsumerState<SaleViewScreen> {
  late Future<(SalesInvoiceDetail, List<Payment>)> _detail = _load();

  /// The active returns made on this invoice.
  List<ReturnDoc> _returns = const [];

  Future<(SalesInvoiceDetail, List<Payment>)> _load() async {
    final db = ref.read(databaseProvider);
    _returns = await (db.select(db.returns)
          ..where((r) =>
              r.kind.equals('sale') & r.originalInvoiceId.equals(widget.invoiceId) & r.status.equals('active')))
        .get();
    return (
      await ref.read(salesServiceProvider).detail(widget.invoiceId),
      await ref.read(paymentServiceProvider).onInvoice(RefType.salesInvoice, widget.invoiceId),
    );
  }

  Future<void> _cancel(SalesInvoiceDetail d) async {
    final reason = await askReason(context, title: '${Strings.cancelInvoice} ${d.invoice.number}');
    if (reason == null || !mounted) return;
    final ok = await runGuarded(context, () async {
      await ref
          .read(salesServiceProvider)
          .cancel(d.invoice.id, reason: reason, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true && mounted) {
      showToast(context, Strings.invoiceCancelled);
      setState(() {
        _detail = _load();
      });
    }
  }

  Future<void> _receive(SalesInvoiceDetail d) async {
    final saved = await showPaymentDialog(
      context,
      partyType: PartyType.customer,
      partyId: d.customer!.id,
      invoiceId: d.invoice.id,
    );
    if (saved && mounted) {
      setState(() {
        _detail = _load();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isAdmin = ref.watch(currentUserProvider)?.can(Perm.cancel) ?? false;
    final theme = Theme.of(context);
    return FutureBuilder<(SalesInvoiceDetail, List<Payment>)>(
      future: _detail,
      builder: (context, snap) {
        if (snap.hasError) return Center(child: Text('${snap.error}'));
        final data = snap.data;
        if (data == null) return const Center(child: CircularProgressIndicator());
        final (d, payments) = data;
        final inv = d.invoice;
        final cancelled = inv.status == DocStatus.cancelled;
        final returned = _returns.fold<int>(0, (s, r) => s + r.total);
        final refunded = _returns.fold<int>(0, (s, r) => s + r.refundAmount);
        final remaining = inv.total - (d.paid + returned - refunded);
        return DocumentView(
          backLabel: Strings.sales,
          backPath: '/sales',
          kind: Strings.salesInvoice,
          number: inv.number,
          cancelled: cancelled,
          steps: const ['صادرة', 'مدفوعة جزئياً', 'مدفوعة'],
          step: remaining <= 0 ? 2 : (d.paid > 0 ? 1 : 0),
          partyLabel: Strings.customer,
          partyName: d.customer?.name ?? Strings.cashCustomer,
          partyPath: d.customer == null ? null : '/customers/${d.customer!.id}',
          partyDetail: d.customer?.phone,
          facts: [
            (Strings.date, formatDateTime(inv.date)),
            if (inv.dueDate != null) ('يستحق الباقي', formatDate(inv.dueDate!)),
            if (d.createdByName != null) (Strings.createdBy, d.createdByName!),
            if (inv.deliveryMethod != null)
              ('التسليم', '${DeliveryMethod.label(inv.deliveryMethod)} — ${DeliveryStatus.label(inv.deliveryStatus)}'),
            if (inv.deliveryAddress != null) ('العنوان', inv.deliveryAddress!),
            if (inv.carrier != null) ('الناقل', inv.carrier!),
            if (inv.deliveryProof != null) ('إثبات التسليم', inv.deliveryProof!),
          ],
          columns: const [
            DocColumn('#'),
            DocColumn(Strings.productName, flex: 6),
            DocColumn(Strings.qty, flex: 2, numeric: true),
            DocColumn('قبل الخصم', flex: 2, numeric: true),
            DocColumn(Strings.discount, flex: 2, numeric: true),
            DocColumn('بعد الخصم', flex: 2, numeric: true),
            DocColumn(Strings.lineTotal, flex: 2, numeric: true),
          ],
          rows: [
            for (var i = 0; i < d.lines.length; i++)
              [
                Text('${i + 1}', style: const TextStyle(color: AppColors.muted)),
                InkWell(
                  onTap: () => context.go('/products/${d.lines[i].item.productId}'),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(d.lines[i].productName, style: const TextStyle(fontWeight: FontWeight.w600)),
                      Text(d.lines[i].productCode, style: const TextStyle(color: AppColors.muted, fontSize: 12)),
                      if (d.lines[i].item.directSupplierId != null)
                        const Text('توريد مباشر من المورد', style: TextStyle(color: AppColors.warn, fontSize: 12)),
                    ],
                  ),
                ),
                Text('${formatQty(d.lines[i].item.qty)} ${d.lines[i].unitName ?? ''}'),
                Text(formatMoney(d.lines[i].item.unitPrice)),
                Text(d.lines[i].item.discount == 0 ? '' : formatMoney(d.lines[i].item.discount)),
                Text(formatMoney(d.lines[i].item.qty == 0 ? d.lines[i].item.unitPrice : (d.lines[i].item.lineTotal * qtyScale / d.lines[i].item.qty).round())),
                Text(formatMoney(d.lines[i].item.lineTotal), style: const TextStyle(fontWeight: FontWeight.w700)),
              ],
          ],
          totals: [
            (Strings.subtotal, inv.subtotal, false),
            if (inv.discount > 0) (Strings.invoiceDiscount, inv.discount, false),
            if (inv.discount < 0) ('تقريب', -inv.discount, false),
            if (inv.deliveryFee != 0) ('رسوم التوصيل', inv.deliveryFee, false),
            (Strings.total, inv.total, true),
            if (returned > 0) ('مرتجع', returned, false),
            (Strings.paid, d.paid, false),
            if (refunded > 0) ('رُدّ للعميل عن المرتجع', refunded, false),
            (Strings.remaining, cancelled ? 0 : remaining, true),
            if (d.customerBalance != null) (Strings.customerBalanceNow, d.customerBalance!, false),
          ],
          notes: inv.notes,
          payments: [
            for (final p in payments)
              PaymentLine.of(p, paymentMethodLabel(p.method),
                  trailing: p.status == DocStatus.active
                      ? PaymentActions(
                          payment: p,
                          partyName: d.customer?.name ?? 'نقدي',
                          onChanged: () { if (mounted) setState(() => _detail = _load()); })
                      : null),
          ],
          actions: [
                if (!cancelled && d.customer != null && remaining > 0)
                  OutlinedButton.icon(
                    onPressed: () => _receive(d),
                    icon: const Icon(Icons.payments_outlined),
                    label: const Text(Strings.receivePayment),
                  ),
                if (!cancelled && d.customer != null && remaining > 0)
                  OutlinedButton.icon(
                    onPressed: () async {
                      final ok = await showSettleDialog(context, ref,
                          refType: RefType.salesInvoice, invoiceId: inv.id, remaining: remaining);

                      if (ok && mounted) setState(() => _detail = _load());
                    },
                    icon: const Icon(Icons.price_check),
                    label: const Text('تسوية المتبقي (خصم أو تقريب)'),
                  ),
                if (!cancelled)
                  OutlinedButton.icon(
                    onPressed: () => printPickupNote(context, ref, inv.id),
                    icon: const Icon(Icons.assignment_turned_in_outlined),
                    label: const Text('إذن استلام'),
                  ),
                if (!cancelled)
                  OutlinedButton.icon(
                    onPressed: () => sharePickupNote(context, ref, inv.id),
                    icon: const Icon(Icons.send_outlined, color: Color(0xFF25D366)),
                    label: const Text('إذن استلام واتساب'),
                  ),
                if (!cancelled && inv.deliveryMethod != null && inv.deliveryMethod != DeliveryMethod.pickup &&
                    inv.deliveryStatus != DeliveryStatus.delivered)
                  FilledButton.tonalIcon(
                    onPressed: () async {
                      final proof = await askReason(context,
                          title: "من استلم البضاعة؟ (الاسم أو رقم الإيصال)", required: true);
                      if (proof == null || !context.mounted) return;
                      final ok = await runGuarded(context, () async {
                        await ref.read(salesServiceProvider).setDeliveryStatus(inv.id, DeliveryStatus.delivered,
                            proof: proof, user: ref.read(currentUserProvider)!);
                        return true;
                      });
                      if (ok == true && mounted) setState(() => _detail = _load());
                    },
                    icon: const Icon(Icons.task_alt),
                    label: const Text('تم الاستلام / التسليم'),
                  ),
                if (!cancelled)
                  OutlinedButton.icon(
                    onPressed: () => context.go('/returns/new?kind=sale&invoice=${inv.id}'),
                    icon: const Icon(Icons.assignment_return_outlined),
                    label: const Text(Strings.saleReturn),
                  ),
                if (cancelled && (ref.watch(currentUserProvider)?.isAdmin ?? false))
                  FilledButton.icon(
                    style: FilledButton.styleFrom(backgroundColor: AppColors.bad),
                    onPressed: () async {
                      final ok = await deleteCancelledInvoice(context, ref,
                          refType: RefType.salesInvoice, invoiceId: inv.id, number: inv.number);
                      if (ok && context.mounted) context.go('/sales');
                    },
                    icon: const Icon(Icons.delete_forever_outlined),
                    label: const Text('حذف نهائي'),
                  ),
                if (isAdmin && !cancelled)
                  OutlinedButton.icon(
                    onPressed: () => _cancel(d),

                    icon: const Icon(Icons.block),
                    label: const Text(Strings.cancelInvoice),
                    style: OutlinedButton.styleFrom(foregroundColor: theme.colorScheme.error),
                  ),
                FilledButton.tonalIcon(
                  onPressed: () => printSalesInvoice(context, ref, d.invoice.id),
                  icon: const Icon(Icons.print_outlined),
                  label: const Text(Strings.print),
                ),
                OutlinedButton.icon(
                  onPressed: () => shareSalesInvoice(context, ref, d.invoice.id),
                  icon: const Icon(Icons.send_outlined, color: Color(0xFF25D366)),
                  label: const Text('واتساب'),
                ),
                FilledButton.icon(
                  onPressed: () => context.go('/sales/new'),
                  icon: const Icon(Icons.add),
                  label: const Text(Strings.newInvoice),
                ),
          ],
        );
      },
    );
  }
}
