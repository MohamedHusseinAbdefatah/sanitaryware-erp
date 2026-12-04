import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_service.dart';
import '../../core/auth/session.dart';
import '../../core/dates.dart';
import '../../core/db/database.dart';
import '../../core/l10n/strings.dart';
import '../../core/money.dart';
import '../../core/printing/documents.dart';
import '../../core/printing/pdf_fonts.dart';
import '../../core/printing/print_actions.dart';
import '../../core/printing/whatsapp_share.dart';
import '../../core/providers.dart';
import '../../core/quantity.dart';
import '../../core/services/approval_service.dart';
import '../../core/services/product_service.dart';
import '../../core/services/sales_service.dart';
import '../../core/services/selling_policy_service.dart';
import '../../core/services/sales_order_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/feedback.dart';
import 'order_lines_editor.dart';
import 'special_order_dialog.dart';
import 'sale_preview_dialog.dart';

String soStatusLabel(String s) => switch (s) {
      SoStatus.quotation => 'عرض سعر',
      SoStatus.draft => 'مسودة',
      SoStatus.confirmed => 'مؤكد',
      SoStatus.partlyDelivered => 'تسليم جزئي',
      SoStatus.delivered => 'تم التسليم',
      SoStatus.cancelled => 'ملغي',
      SoStatus.revised => 'استُبدل بمراجعة',
      _ => s,
    };

/// Percent text -> basis points; null if not a number from 0 to 100.
int? _bp(String text) {
  final t = text.trim().replaceAll(',', '.');
  if (t.isEmpty) return 0;
  final v = double.tryParse(t);
  if (v == null || v < 0 || v > 100) return null;
  return (v * 100).round();
}

final _soListProvider = StreamProvider.autoDispose<List<SoDetail>>(
    (ref) => ref.watch(salesOrderServiceProvider).watchAll());

/// All sales orders, with ordered / delivered / remaining at a glance.
class SalesOrdersDialog extends ConsumerWidget {
  const SalesOrdersDialog({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final orders = ref.watch(_soListProvider).valueOrNull ?? const <SoDetail>[];
    return AlertDialog(
      title: Row(
        children: [
          const Expanded(child: Text('أوامر البيع')),
          TextButton.icon(
            onPressed: () => showDialog<void>(context: context, builder: (_) => const _ApprovalsDialog()),
            icon: const Icon(Icons.verified_outlined),
            label: const Text('سجل الموافقات'),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            onPressed: () => showDialog<void>(context: context, builder: (_) => const _NewSoDialog()),
            icon: const Icon(Icons.add),
            label: const Text('أمر جديد'),
          ),
        ],
      ),
      content: SizedBox(
        width: 820,
        height: 460,
        child: orders.isEmpty
            ? const Center(child: Text('لا توجد أوامر بيع'))
            : ListView(
                children: [
                  for (final d in orders)
                    ListTile(
                      dense: true,
                      title: Text('${d.order.number} — ${d.customerName} (${SaleChannel.label(d.order.channel)})'),
                      subtitle: Text(
                          'المطلوب ${formatMoney(d.orderedValue)}  •  المسلَّم ${formatMoney(d.deliveredValue)}  •  المتبقي ${formatMoney(d.remainingValue)}'),
                      trailing: Text(soStatusLabel(d.order.status)),
                      onTap: () => showDialog<void>(
                          context: context, builder: (_) => _SoDetailDialog(orderId: d.order.id)),
                    ),
                ],
              ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.close))],
    );
  }
}

class _NewSoDialog extends ConsumerStatefulWidget {
  const _NewSoDialog({this.quotation = false});

  /// Opens as a quotation instead of an order.
  final bool quotation;

  @override
  ConsumerState<_NewSoDialog> createState() => _NewSoDialogState();
}

class _NewSoDialogState extends ConsumerState<_NewSoDialog> {
  int? _customerId;
  String _channel = SaleChannel.showroom;
  final _lines = <OrderLine>[];
  final _notes = TextEditingController();
  final _external = TextEditingController();
  final _reason = TextEditingController();
  late bool _quotation = widget.quotation;
  DateTime _validUntil = DateTime.now().add(const Duration(days: defaultQuoteValidityDays));

  @override
  void dispose() {
    for (final l in _lines) {
      l.dispose();
    }
    _notes.dispose();
    _external.dispose();
    _reason.dispose();
    super.dispose();
  }

  /// When several versions can price the product, the person chooses now.
  Future<OrderLine?> _makeLine(ProductRow r) async {
    final quotes = await ref.read(sellingPolicyServiceProvider).quotes(r.product.id);
    if (!mounted) return null;
    OrderLine line;
    if (quotes.length > 1) {
      final q = await pickSellQuote(context, quotes, r.product.nameAr);
      if (q == null || !mounted) return null;
      line = OrderLine(r, priceListId: q.quote.priceListId);
    } else {
      line = OrderLine(r);
    }
    await _priceLine(line);
    return line;
  }

  /// The chosen customer's discount (category + own) on [l], so the form
  /// shows the price the quotation will have.
  Future<void> _priceLine(OrderLine l) async {
    if (l.isSpecial) return;
    final id = _customerId;
    if (id == null) {
      l.quotedPrice = null;
      l.baseBp = null;
      return;
    }
    final db = ref.read(databaseProvider);
    final customer = await (db.select(db.customers)..where((c) => c.id.equals(id))).getSingle();
    final policies = ref.read(sellingPolicyServiceProvider);
    SellQuote? q;
    try {
      q = l.priceListId != null
          ? await policies.quoteIn(l.priceListId!, l.row.product.id, customer: customer)
          : (await policies.quotes(l.row.product.id, customer: customer)).firstOrNull;
    } catch (_) {
      q = null;
    }
    l.quotedPrice = q?.listPrice;
    l.baseBp = q == null ? null : q.policyBp + q.customerBp;
  }

  Future<void> _repriceAll() async {
    for (final l in _lines) {
      await _priceLine(l);
    }
    if (mounted) setState(() {});
  }

  Future<void> _save() async {
    final user = ref.read(currentUserProvider);
    if (user == null) return;
    if (_customerId == null) {
      await showMessage(context, 'اختر العميل');
      return;
    }
    if (_lines.isEmpty) {
      await showMessage(context, 'أضف صنفاً واحداً على الأقل');
      return;
    }
    final inputs = <SoLineInput>[];
    for (final l in _lines) {
      final q = parseQty(l.qty.text, allowDecimal: l.row.unitAllowsDecimal);
      final bp = _bp(l.extra.text);
      if (q == null || q <= 0 || bp == null) {
        await showMessage(context, 'بيانات غير صحيحة: ${l.row.product.nameAr}');
        return;
      }
      inputs.add(SoLineInput(
        productId: l.row.product.id,
        qty: q,
        extraDiscountBp: bp,
        priceListId: l.priceListId,
        specialPrice: l.specialPrice,
        directSupplierId: l.directSupplierId,
        directUnitCost: l.directUnitCost,
      ));
    }
    final id = await runGuarded(
        context,
        () => ref.read(salesOrderServiceProvider).createDraft(
              customerId: _customerId!,
              lines: inputs,
              channel: _channel,
              notes: _notes.text,
              externalId: _external.text,
              asQuotation: _quotation,
              validUntil: _quotation ? _validUntil : null,
              approvalReason: _reason.text,
              user: user,
            ));
    if (id != null && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(_quotation ? 'عرض سعر جديد' : 'أمر بيع جديد'),
      content: SizedBox(
        width: 980,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: StreamBuilder<List<Customer>>(
                      stream: ref.watch(partyServiceProvider).watchCustomers(activeOnly: true),
                      builder: (context, snap) => DropdownButtonFormField<int>(
                        initialValue: _customerId,
                        decoration: const InputDecoration(labelText: 'العميل'),
                        items: [
                          for (final c in snap.data ?? const <Customer>[])
                            DropdownMenuItem(value: c.id, child: Text(c.name)),
                        ],
                        onChanged: (v) {
                          setState(() => _customerId = v);
                          _repriceAll();
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: 160,
                    child: DropdownButtonFormField<String>(
                      initialValue: _channel,
                      decoration: const InputDecoration(labelText: 'القناة'),
                      items: [
                        for (final c in SaleChannel.all)
                          DropdownMenuItem(value: c, child: Text(SaleChannel.label(c))),
                      ],
                      onChanged: (v) => setState(() => _channel = v!),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              OrderLinesEditor(
                lines: _lines,
                create: _makeLine,
                onChanged: () => setState(() {}),
                withDiscount: true,
                netPrices: true,
                onSpecial: () => showSpecialOrderDialog(context),

              ),
              const SizedBox(height: 8),
              TextField(
                controller: _external,
                decoration: const InputDecoration(labelText: 'رقم الطلب الخارجي (اختياري)'),
              ),
              TextField(controller: _notes, decoration: const InputDecoration(labelText: Strings.notes)),
              TextField(
                controller: _reason,
                decoration: const InputDecoration(
                    labelText: 'سبب الخصم الإضافي (عند تجاوز حد الكاشير — للمدير)'),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('عرض سعر (لم يُؤكَّد بعد)'),
                value: _quotation,
                onChanged: (v) => setState(() => _quotation = v ?? false),
              ),
              if (_quotation)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      final d = await showDatePicker(
                          context: context, firstDate: DateTime.now(), lastDate: DateTime(2100), initialDate: _validUntil);
                      if (d != null) setState(() => _validUntil = d);
                    },
                    icon: const Icon(Icons.event_available),
                    label: Text('العرض صالح حتى ${formatDate(_validUntil)}'),
                  ),
                ),
              Text(
                  _customerId == null
                      ? 'اختر العميل ليظهر خصمه على كل صنف.'
                      : 'الخصم المعروض = خصم فئة العميل وخصمه + الإضافي. يُثبَّت السعر عند التأكيد.',
                  style: const TextStyle(fontSize: 12)),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.cancel)),
        FilledButton(onPressed: _save, child: const Text('حفظ كمسودة')),
      ],
    );
  }
}

/// The form for a new sales order or quotation.
Future<void> showNewSalesOrder(BuildContext context, {bool quotation = false}) =>
    showDialog<void>(context: context, builder: (_) => _NewSoDialog(quotation: quotation));

/// Opens one sales order (from a customer's page, say).
Future<void> showSalesOrder(BuildContext context, int orderId) =>
    showDialog<void>(context: context, builder: (_) => _SoDetailDialog(orderId: orderId));

class _SoDetailDialog extends ConsumerStatefulWidget {
  const _SoDetailDialog({required this.orderId});

  final int orderId;

  @override
  ConsumerState<_SoDetailDialog> createState() => _SoDetailDialogState();
}

class _SoDetailDialogState extends ConsumerState<_SoDetailDialog> {
  SoDetail? _detail;
  List<SoShortage> _stock = const [];
  final _deliver = <int, TextEditingController>{};
  final _paid = TextEditingController();
  final _belowCost = TextEditingController();
  final _adv = TextEditingController();
  int _advance = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in _deliver.values) {
      c.dispose();
    }
    _paid.dispose();
    _belowCost.dispose();
    _adv.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final d = await ref.read(salesOrderServiceProvider).detail(widget.orderId);
    final adv = await ref.read(paymentServiceProvider).advancesOn(RefType.salesOrder, widget.orderId);
    final stock = await ref.read(salesOrderServiceProvider).shortages(widget.orderId);
    if (!mounted) return;
    setState(() {
      _detail = d;
      _advance = adv;
      _stock = stock;
      for (final l in d.lines) {
        _deliver.putIfAbsent(l.line.id, () => TextEditingController());
        _deliver[l.line.id]!.clear();
      }
    });
  }

  Future<void> _act(Future<Object?> Function(User user) action) async {
    final user = ref.read(currentUserProvider);
    if (user == null) return;
    final ok = await runGuarded(context, () async {
      await action(user);
      return true;
    });
    if (ok == true && mounted) await _load();
  }

  Future<void> _doAdvance() async {
    final amount = parseMoney(_adv.text);
    if (amount == null || amount <= 0) {
      await showMessage(context, 'أدخل مبلغاً صحيحاً');
      return;
    }
    await _act((user) => ref
        .read(paymentServiceProvider)
        .receiveAdvance(widget.orderId, amount: amount, userId: user.id));
    _adv.clear();
  }

  /// Prints the quotation (or order), or sends it as a PDF on WhatsApp to
  /// the customer's phone.
  Future<void> _printOrShare(SoDetail d, {required bool share}) async {
    final db = ref.read(databaseProvider);
    final customer = await (db.select(db.customers)..where((c) => c.id.equals(d.order.customerId))).getSingleOrNull();
    if (!mounted) return;
    final quote = d.order.status == SoStatus.quotation || d.order.status == SoStatus.draft;
    final name = '${quote ? 'عرض سعر' : 'أمر بيع'} ${d.order.number}';
    Future<Uint8List> build(PrintCompany company, PdfFonts fonts) =>
        quotationPdf(d, company, fonts, customerPhone: customer?.phone);
    if (share) {
      await shareOnWhatsApp(context, ref, name: name, phone: customer?.phone, build: build);
    } else {
      await printDocument(context, ref, name: name, build: build);
    }
  }

  /// Shows the review before approval, then freezes the prices.
  Future<void> _confirm() async {
    final user = ref.read(currentUserProvider);
    if (user == null) return;
    final svc = ref.read(salesOrderServiceProvider);
    final quotes = await runGuarded(context, () => svc.quotesForApproval(widget.orderId));
    if (quotes == null || !mounted) return;
    // A line with no approved price needs one typed, by the admin.
    final manual = <int, int>{};
    for (final (l, q) in quotes) {
      if (q != null || l.pricingType == specialPricing) continue;
      final name = _detail!.lines.firstWhere((x) => x.line.id == l.id).productName;
      if (!user.isAdmin) {
        await showMessage(context, 'لا يوجد سعر معتمد للصنف "$name" — يلزم موافقة المدير');
        return;
      }
      final c = TextEditingController();
      final text = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('لا يوجد سعر معتمد: $name'),
          content: TextField(controller: c, autofocus: true, decoration: const InputDecoration(labelText: 'السعر بموافقة المدير')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.cancel)),
            FilledButton(onPressed: () => Navigator.pop(context, c.text), child: const Text(Strings.save)),
          ],
        ),
      );
      c.dispose();
      final price = text == null ? null : parseMoney(text);
      if (price == null || !mounted) return;
      manual[l.id] = price;
    }
    final preview = await runGuarded(
      context,
      () => ref.read(salePreviewServiceProvider).preview(SaleInput(
            customerId: _detail!.order.customerId,
            lines: [
              for (final (l, q) in quotes)
                SaleLineInput(
                  productId: l.productId,
                  qty: l.qty,
                  unitPrice: l.pricingType == specialPricing ? l.unitPrice : q?.unitPrice ?? manual[l.id]!,
                  directSupplierId: l.directSupplierId,
                  directUnitCost: l.directUnitCost,
                  locked: PricingSnapshot(
                    priceListId: q?.quote.priceListId,
                    listPrice: l.pricingType == specialPricing ? l.listPrice : q?.listPrice,
                    pricingType: l.pricingType == specialPricing ? specialPricing : q?.pricingType,

                    sellingPolicyId: q?.policy?.id,
                    policyBp: q?.policyBp ?? 0,
                    customerBp: q?.customerBp ?? 0,
                    extraBp: l.extraDiscountBp,
                    vatStatus: q?.quote.priceList.vatStatus,
                    vatRateBp: q?.quote.priceList.vatRateBp,
                  ),
                ),
            ],
          )),
    );
    if (preview == null || !mounted) return;
    final reason = await showSalePreview(context, preview, isAdmin: user.isAdmin, confirmLabel: 'تأكيد الأمر');
    if (reason == null || !mounted) return;
    await _act((u) => svc.confirm(widget.orderId, manualPrices: manual, approvalReason: reason, user: u));
  }

  /// Owner: the supplier and the real cost of a special-order line, before
  /// it is delivered.
  Future<void> _editDirect(SoLineRow l) async {
    final suppliers = await ref.read(partyServiceProvider).watchSuppliers().first;
    if (!mounted) return;
    int? supplierId = l.line.directSupplierId;
    final cost = TextEditingController(
        text: l.line.directUnitCost == 0 ? '' : formatMoney(l.line.directUnitCost).replaceAll(',', ''));
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: Text('مورد وتكلفة: ${l.productName}'),
          content: SizedBox(
            width: 420,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              DropdownButtonFormField<int>(
                initialValue: supplierId,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'المورد'),
                items: [for (final s in suppliers) DropdownMenuItem(value: s.id, child: Text(s.name))],
                onChanged: (v) => setLocal(() => supplierId = v),
              ),
              TextField(
                controller: cost,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'سعر المورد للوحدة'),
              ),
              const SizedBox(height: 6),
              const Text('سعر البيع للعميل لا يتغير. عند التسليم يُسجَّل المبلغ على المورد بفاتورة توريد مباشر.',
                  style: TextStyle(fontSize: 12)),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text(Strings.cancel)),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text(Strings.save)),
          ],
        ),
      ),
    );
    final value = parseMoney(cost.text) ?? 0;
    cost.dispose();
    if (ok != true || !mounted) return;
    await _act((u) => ref
        .read(salesOrderServiceProvider)
        .setDirectSupply(l.line.id, supplierId: supplierId, unitCost: value, user: u));
  }

  /// Puts what is short on a draft purchase order to a supplier.

  Future<void> _orderShort() async {
    final suppliers = await ref.read(partyServiceProvider).watchSuppliers().first;
    if (!mounted) return;
    int? picked;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, set) => AlertDialog(
          title: const Text('طلب الناقص من مورد'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('يُنشأ أمر شراء (مسودة) بالكميات الناقصة. اعتمده من شاشة أوامر الشراء، '
                    'وعند استلامه تُحجز البضاعة لهذا العميل تلقائياً.'),
                const SizedBox(height: 12),
                DropdownButtonFormField<int>(
                  isExpanded: true,
                  initialValue: picked,
                  decoration: const InputDecoration(labelText: 'المورد'),
                  items: [
                    for (final s in suppliers.where((s) => s.isActive)) DropdownMenuItem(value: s.id, child: Text(s.name)),
                  ],
                  onChanged: (v) => set(() => picked = v),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text(Strings.cancel)),
            FilledButton(onPressed: () => Navigator.pop(context, picked != null), child: const Text('إنشاء أمر الشراء')),
          ],
        ),
      ),
    );
    if (ok != true || picked == null || !mounted) return;
    await _act((u) async {
      final poId = await ref.read(salesOrderServiceProvider).orderShortages(widget.orderId, supplierId: picked!, user: u);
      final po = await ref.read(purchaseOrderServiceProvider).detail(poId);
      if (mounted) showToast(context, 'تم إنشاء أمر الشراء ${po.order.number} (مسودة)');
      return poId;
    });
  }

  Future<void> _doDeliver() async {
    final d = _detail!;
    final qtys = <int, int>{};
    for (final l in d.lines) {
      final text = _deliver[l.line.id]!.text.trim();
      if (text.isEmpty) continue;
      final q = parseQty(text);
      if (q == null || q < 0) {
        await showMessage(context, 'كمية غير صحيحة: ${l.productName}');
        return;
      }
      if (q > 0) qtys[l.line.id] = q;
    }
    final paid = _paid.text.trim().isEmpty ? 0 : parseMoney(_paid.text);
    if (paid == null) {
      await showMessage(context, 'المبلغ المدفوع غير صحيح');
      return;
    }
    await _act((user) => ref.read(salesOrderServiceProvider).deliver(
          widget.orderId,
          qtyByLine: qtys,
          paidAmount: paid,
          belowCostReason: _belowCost.text,
          user: user,
        ));
    _paid.clear();
    _belowCost.clear();
  }

  @override
  Widget build(BuildContext context) {
    final d = _detail;
    if (d == null) {
      return const AlertDialog(content: SizedBox(height: 80, child: Center(child: CircularProgressIndicator())));
    }
    final status = d.order.status;
    final canDeliver = status == SoStatus.confirmed || status == SoStatus.partlyDelivered;
    final svc = ref.read(salesOrderServiceProvider);
    const head = TextStyle(fontWeight: FontWeight.bold);
    return AlertDialog(
      title: Text('${d.order.number} — ${d.customerName}  (${soStatusLabel(status)})'),
      content: SizedBox(
        width: 760,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('تاريخ الأمر: ${formatDateTime(d.order.orderDate)}  •  ${SaleChannel.label(d.order.channel)}'),
              if (d.order.revision > 0 || d.order.validUntil != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Wrap(spacing: 8, children: [
                    if (d.order.revision > 0) Chip(label: Text('المراجعة رقم ${d.order.revision}')),
                    if (d.order.validUntil != null)
                      Chip(
                        backgroundColor: SalesOrderService.isExpired(d.order) ? AppColors.badBg : null,
                        label: Text(SalesOrderService.isExpired(d.order)
                            ? 'انتهت صلاحيته ${formatDate(d.order.validUntil!)}'
                            : 'صالح حتى ${formatDate(d.order.validUntil!)}'),
                      ),
                  ]),
                ),
              if (d.order.notes != null) Text(d.order.notes!),
              const SizedBox(height: 8),
              Table(
                columnWidths: const {0: FlexColumnWidth(3)},
                children: [
                  const TableRow(children: [
                    Text('الصنف', style: head),
                    Text('المطلوب', style: head),
                    Text('المسلَّم', style: head),
                    Text('المتبقي', style: head),
                    Text('سعر القائمة', style: head),
                    Text('خصم العميل %', style: head),
                    Text('إضافي %', style: head),
                    Text('السعر', style: head),
                  ]),
                  for (final l in d.lines)
                    TableRow(children: [
                      l.line.pricingType == specialPricing || l.line.directSupplierId != null
                          ? InkWell(
                              onTap: ref.read(currentUserProvider)?.isAdmin ?? false
                                  ? () => _editDirect(l)
                                  : null,
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(l.productName),
                                Text(
                                  'تحت الطلب · ${l.line.directSupplierId == null ? 'حدد المورد' : 'توريد مباشر'}'
                                  '${l.line.directUnitCost > 0 ? ' · تكلفة ${formatMoney(l.line.directUnitCost)}' : ''}',
                                  style: const TextStyle(fontSize: 11, color: AppColors.warn),
                                ),
                              ]),
                            )
                          : Text(l.productName),
                      Text(formatQty(l.line.qty)),
                      Text(formatQty(l.line.qtyDelivered)),
                      Text(formatQty(l.remaining)),
                      Text((status == SoStatus.draft || status == SoStatus.quotation) && l.line.unitPrice == 0 ? '—' : formatMoney(l.line.listPrice)),
                      Text((status == SoStatus.draft || status == SoStatus.quotation) && l.line.unitPrice == 0 ? '—' : ((l.line.policyDiscountBp + l.line.customerDiscountBp) / 100).toString()),
                      Text((l.line.extraDiscountBp / 100).toString()),
                      Text((status == SoStatus.draft || status == SoStatus.quotation) && l.line.unitPrice == 0 ? 'بلا سعر ساري' : formatMoney(l.line.unitPrice)),
                    ]),
                ],
              ),
              const SizedBox(height: 8),
              Text('المطلوب ${formatMoney(d.orderedValue)}  •  المسلَّم ${formatMoney(d.deliveredValue)}  •  المتبقي ${formatMoney(d.remainingValue)}'),
              const SizedBox(height: 4),
              Text('المدفوع مقدماً: ${formatMoney(_advance)}'),
              if (status != SoStatus.cancelled && status != SoStatus.delivered)
                Row(
                  children: [
                    SizedBox(
                      width: 170,
                      child: TextField(
                        controller: _adv,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: 'دفعة مقدمة'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    OutlinedButton(onPressed: _doAdvance, child: const Text('تسجيل الدفعة')),
                  ],
                ),
              if (canDeliver && _stock.isNotEmpty) ...[
                const Divider(height: 24),
                Text('البضاعة لهذا الأمر', style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                Table(
                  columnWidths: const {0: FlexColumnWidth(3)},
                  children: [
                    const TableRow(children: [
                      Text('الصنف', style: head),
                      Text('محجوز في المخزن', style: head),
                      Text('مطلوب من مورد', style: head),
                      Text('ناقص', style: head),
                    ]),
                    for (final s in _stock)
                      TableRow(children: [
                        Text(s.row.productName),
                        Text(formatQty(s.held)),
                        Text(formatQty(s.onOrder)),
                        Text(formatQty(s.short),
                            style: s.short > 0
                                ? TextStyle(color: Theme.of(context).colorScheme.error, fontWeight: FontWeight.bold)
                                : null),
                      ]),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 12,
                  children: [
                    if (_stock.any((s) => s.short > 0))
                      OutlinedButton.icon(
                        onPressed: () => _act((u) => svc.holdAvailable(widget.orderId, userId: u.id)),
                        icon: const Icon(Icons.bookmark_add_outlined),
                        label: const Text('احجز ما وصل للمخزن'),
                      ),
                    if (_stock.any((s) => s.short > 0) && (ref.read(currentUserProvider)?.isAdmin ?? false))
                      FilledButton.tonalIcon(
                        onPressed: _orderShort,
                        icon: const Icon(Icons.add_shopping_cart),
                        label: const Text('اطلب الناقص من مورد'),
                      ),
                  ],
                ),
              ],
              if (canDeliver) ...[
                const Divider(height: 24),
                Text('تسليم بضاعة', style: Theme.of(context).textTheme.titleSmall),
                for (final l in d.lines.where((l) => l.remaining > 0))
                  Row(
                    children: [
                      Expanded(child: Text('${l.productName} (المتبقي ${formatQty(l.remaining)})')),
                      SizedBox(
                        width: 110,
                        child: TextField(
                          controller: _deliver[l.line.id],
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: const InputDecoration(labelText: 'الكمية المسلَّمة'),
                        ),
                      ),
                    ],
                  ),
                Row(
                  children: [
                    SizedBox(
                      width: 170,
                      child: TextField(
                        controller: _paid,
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        decoration: const InputDecoration(labelText: 'المدفوع الآن'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: _belowCost,
                        decoration: const InputDecoration(labelText: 'سبب البيع بأقل من التكلفة (للمدير)'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    FilledButton.icon(
                      onPressed: _doDeliver,
                      icon: const Icon(Icons.local_shipping_outlined),
                      label: const Text('تسليم وإصدار فاتورة'),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (status != SoStatus.partlyDelivered && status != SoStatus.delivered)
          TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: AppColors.bad),
            onPressed: () async {
              final what = status == SoStatus.quotation ? 'عرض السعر' : 'الأمر';
              final reason = await askReason(context, title: 'حذف $what ${d.order.number} نهائياً');
              if (reason == null || !context.mounted) return;
              final ok = await runGuarded(context, () async {
                await svc.delete(widget.orderId, reason: reason, user: ref.read(currentUserProvider)!);
                return true;
              });
              if (ok == true && context.mounted) {
                showToast(context, 'حُذف $what ${d.order.number}');
                Navigator.pop(context);
              }
            },
            icon: const Icon(Icons.delete_outline),
            label: const Text('حذف'),
          ),
        TextButton.icon(
          onPressed: () => _printOrShare(d, share: false),
          icon: const Icon(Icons.print_outlined),
          label: const Text('طباعة / PDF'),
        ),
        TextButton.icon(
          onPressed: () => _printOrShare(d, share: true),
          icon: const Icon(Icons.send_outlined, color: Color(0xFF25D366)),
          label: const Text('إرسال واتساب (PDF)'),
        ),
        if (status == SoStatus.quotation)
          TextButton(
            onPressed: () async {
              final day = await showDatePicker(
                  context: context, firstDate: DateTime(2000), lastDate: DateTime(2100), initialDate: d.order.validUntil ?? DateTime.now());
              if (day != null) await _act((u) => svc.setValidUntil(widget.orderId, day, user: u));
            },
            child: const Text('تغيير الصلاحية'),
          ),
        if (status == SoStatus.quotation || status == SoStatus.draft)
          OutlinedButton.icon(
            onPressed: () async {
              final newId = await runGuarded(context, () => svc.revise(widget.orderId, user: ref.read(currentUserProvider)!));
              if (newId != null && context.mounted) {
                Navigator.pop(context);
                await showSalesOrder(context, newId);
              }
            },
            icon: const Icon(Icons.copy_all_outlined),
            label: const Text('مراجعة جديدة'),
          ),
        if (status == SoStatus.draft || status == SoStatus.quotation)
          FilledButton(
            onPressed: _confirm,
            child: const Text('تأكيد وتثبيت السعر'),
          ),
        if (status == SoStatus.draft || status == SoStatus.quotation || status == SoStatus.confirmed)
          TextButton(
            onPressed: () => _act((u) => svc.cancel(widget.orderId, user: u)),
            child: const Text('إلغاء الأمر'),
          ),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.close)),
      ],
    );
  }
}

String _approvalKindLabel(String k) => switch (k) {
      ApprovalKind.extraDiscount => 'خصم إضافي',
      ApprovalKind.belowCost => 'بيع بأقل من التكلفة',
      ApprovalKind.priceOverride => 'تعديل سعر',
      _ => k,
    };

final _approvalsProvider =
    StreamProvider.autoDispose<List<Approval>>((ref) => ref.watch(approvalServiceProvider).watchAll());

/// Every exception a manager allowed, newest first.
class _ApprovalsDialog extends ConsumerWidget {
  const _ApprovalsDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final rows = ref.watch(_approvalsProvider).valueOrNull ?? const <Approval>[];
    return AlertDialog(
      title: const Text('سجل الموافقات'),
      content: SizedBox(
        width: 640,
        height: 420,
        child: rows.isEmpty
            ? const Center(child: Text('لا توجد موافقات مسجلة'))
            : ListView(
                children: [
                  for (final a in rows)
                    ListTile(
                      dense: true,
                      title: Text('${_approvalKindLabel(a.kind)} — ${a.reason}'),
                      subtitle: Text(
                          '${a.docType == 'sales_order' ? 'أمر بيع' : 'فاتورة بيع'} #${a.docId}  •  ${formatDateTime(a.createdAt)}'),
                    ),
                ],
              ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.close))],
    );
  }
}
