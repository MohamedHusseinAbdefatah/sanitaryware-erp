import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/auth/auth_service.dart';
import '../../core/auth/session.dart';
import '../../core/db/database.dart';
import '../../core/l10n/strings.dart';
import '../../core/money.dart';
import '../../core/printing/print_actions.dart';
import '../../core/providers.dart';
import '../../core/quantity.dart';
import '../../core/services/errors.dart';
import '../../core/services/fifo_service.dart';
import '../../core/services/product_service.dart';
import '../../core/services/promotion_service.dart';
import '../../core/services/sales_service.dart';
import '../../core/services/selling_policy_service.dart';
import '../../core/services/stock_price_service.dart';
import '../../core/services/stock_service.dart';
import '../../core/services/settings_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/amounts.dart';
import '../../core/widgets/feedback.dart';
import '../../core/widgets/number_fields.dart';
import '../../core/widgets/pickers.dart';
import '../../core/widgets/doc_date_button.dart';
import '../parties/party_form_dialog.dart';
import '../parties/parties_screen.dart';
import 'product_browser.dart';
import 'sale_preview_dialog.dart';
import '../products/new_product_button.dart';

/// One editable line. Text fields are parsed on every change; an invalid
/// field shows its error and blocks saving.
class _Line {
  _Line(this.row, this.quote, this.costHint, this.priceSplit)
      : qty = TextEditingController(text: '1'),
        price = TextEditingController(text: quote == null ? '' : _plain(quote.listPrice)),
        discount = TextEditingController();

  final ProductRow row;

  /// The approved price this line starts from. Null = none exists, so the
  /// person types a price, which needs a manager.
  SellQuote? quote;

  /// The next FIFO cost per unit, for the admin's warning. Null = none on record.
  final int? costHint;

  /// How much of it is at the old and the new price.
  final StockPriceSummary priceSplit;

  /// The place chosen on this line. Null = the sellable places in order.
  int? locationId;

  /// Delivered straight from this supplier (no stock), at this unit cost.
  int? directSupplierId;
  String? directSupplierName;
  int directUnitCost = 0;
  final TextEditingController qty;
  final TextEditingController price;
  final TextEditingController discount;
  final qtyFocus = FocusNode();

  /// Once the person types a price, a customer change no longer reprices it.
  bool priceEdited = false;

  /// Once the person types a discount, the policy and customer ones stop filling it.
  bool discountEdited = false;

  Product get product => row.product;
  int? get qtyValue => parseQty(qty.text, allowDecimal: row.unitAllowsDecimal);
  int? get priceValue => parseMoney(price.text);
  /// The line before its discount: quantity x price. Null while invalid.
  int? get gross {
    final q = qtyValue, p = priceValue;
    return q == null || p == null ? null : lineAmount(q, p);
  }

  /// The discount is typed as a percent of the line (20 = 20% off the list
  /// price); empty is no discount. The invoice keeps it as an amount.
  int get discountValue => discountAmount(discount.text, percent: true, subtotal: gross ?? 0) ?? 0;

  /// Null while any field is invalid.
  int? get total {
    final g = gross;
    if (g == null) return null;
    return g - discountValue;
  }

  void dispose() {
    qty.dispose();
    price.dispose();
    discount.dispose();
    qtyFocus.dispose();
  }
}

String _plain(int piastres) => formatMoney(piastres).replaceAll(',', '');

/// Basis points as the percent a person would type: 2200 -> "22", 2150 -> "21.5".
String _percentText(int bp) {
  final whole = bp ~/ 100, rest = bp % 100;
  if (rest == 0) return '$whole';
  return '$whole.${rest.toString().padLeft(2, '0')}'.replaceFirst(RegExp(r'0$'), '');
}

class SaleEntryScreen extends ConsumerStatefulWidget {
  const SaleEntryScreen({super.key, this.customerId, this.projectId});

  /// Starts the invoice for this project (from the project page).
  final int? projectId;

  /// Starts the invoice for this customer (from the customer's page).
  final int? customerId;

  @override
  ConsumerState<SaleEntryScreen> createState() => _SaleEntryScreenState();
}

class _SaleEntryScreenState extends ConsumerState<SaleEntryScreen> {
  final _form = GlobalKey<FormState>();
  final _lines = <_Line>[];
  final _invoiceDiscount = TextEditingController();
  final _paid = TextEditingController();
  final _notes = TextEditingController();
  final _productSearchFocus = FocusNode();
  Customer? _customer;

  /// The invoice's date; null = now. The owner may pick an earlier day.
  DateTime? _date;
  int? _customerBalance;
  String _method = PaymentMethod.cash;
  bool _paidEdited = false;
  bool _saving = false;
  int _searchKey = 0; // bumped to clear the product search field
  int? _projectId;
  List<Project> _projects = const [];

  Future<void> _loadProjects() async {
    final list = await ref.read(projectServiceProvider).open(customerId: _customer?.id);
    if (!mounted) return;
    setState(() {
      _projects = list;
      if (!list.any((p) => p.id == _projectId)) _projectId = null;
    });
  }

  int get _subtotal => _lines.fold(0, (s, l) => s + (l.total ?? 0));
  bool _discountPercent = false;
  int get _discount =>
      discountAmount(_invoiceDiscount.text, percent: _discountPercent, subtotal: _subtotal) ?? 0;
  int get _total => _subtotal - _discount + _roundUp + _deliveryFee;

  /// What «تقريب لأعلى» added (0.67 left made 1.00); saved as a negative
  /// invoice discount.
  int _roundUp = 0;

  // How the goods reach the customer, and the fee charged for it.
  String? _deliveryMethod;
  String? _deliveryAddress;
  String? _carrier;
  int _deliveryFee = 0;
  int get _paidValue => moneyOrZero(_paid);

  @override
  void initState() {
    super.initState();
    _projectId = widget.projectId;
    WidgetsBinding.instance.addPostFrameCallback((_) => _loadProjects());
    final id = widget.customerId;
    if (id != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final c = await ref.read(partyServiceProvider).customer(id);
        if (mounted) await _setCustomer(c);
      });
    }
  }

  @override
  void dispose() {
    for (final l in _lines) {
      l.dispose();
    }
    _invoiceDiscount.dispose();
    _paid.dispose();
    _notes.dispose();
    _productSearchFocus.dispose();
    super.dispose();
  }

  /// Close what is left unpaid as a settlement discount when saving.
  bool _settleRest = false;

  /// Rounds the total down: a fraction of a pound goes (12.67 → 12), a
  /// whole total goes down to the step in Settings (5 EGP by default). The
  /// difference goes onto the invoice discount, as an amount.
  Future<void> _roundTotal() async {
    final step = await ref.read(settingsServiceProvider).roundingStep();
    _roundUp = 0;
    final off = _total % 100 != 0 ? _total % 100 : roundingOff(_total, step);
    if (!mounted) return;
    if (off == 0) {
      setState(() {});
      showToast(context, 'الإجمالي مقرَّب بالفعل');
      return;
    }
    final discount = _discount + off;
    _discountPercent = false;
    _invoiceDiscount.text = _plain(discount);
    _changed();
    showToast(context, 'خُصم ${formatMoney(off)} للتقريب');
  }

  /// Rounds the total up: a fraction becomes a whole pound (12.67 → 13), a
  /// whole total goes up to the step. The customer pays the rounded total.
  Future<void> _roundTotalUp() async {
    final step = await ref.read(settingsServiceProvider).roundingStep();
    if (!mounted) return;
    final base = _total - _roundUp;
    final fraction = base % 100;
    final add = fraction != 0 ? 100 - fraction : (roundingOff(base, step) == 0 ? 0 : step - roundingOff(base, step));
    if (add == 0) {
      showToast(context, 'الإجمالي مقرَّب بالفعل');
      return;
    }
    _roundUp = add;
    _changed();
    showToast(context, 'أُضيف ${formatMoney(add)} للتقريب');
  }

  /// Recomputes after any edit. A cash sale is paid in full by default.
  void _changed() {
    _fillCustomerDiscounts();
    if (_customer == null && !_paidEdited) _paid.text = _plain(_total);
    setState(() {});
    _refreshPromotions();
  }

  /// Discounts for a period and bundles («العروض») in force on the
  /// invoice's day, by product.
  Map<int, AppliedPromotion> _promos = const {};
  int _promoRun = 0;

  Future<void> _refreshPromotions() async {
    final run = ++_promoRun;
    final found = await ref.read(promotionServiceProvider).forInvoice([
      for (final l in _lines)
        if (l.qtyValue != null) (l.product.id, l.qtyValue!),
    ], _date ?? DateTime.now());
    if (!mounted || run != _promoRun) return;
    final same = found.length == _promos.length &&
        found.entries.every((e) => _promos[e.key]?.promotionId == e.value.promotionId);
    if (same) return;
    _promos = found;
    _fillCustomerDiscounts();
    if (_customer == null && !_paidEdited) _paid.text = _plain(_total);
    setState(() {});
  }

  /// Each line gets its policy, customer and promotion discount unless the
  /// person has typed one. 21% from the policy and 1% more is 22%.
  void _fillCustomerDiscounts() {
    for (final l in _lines.where((l) => !l.discountEdited)) {
      final sum = (l.quote?.totalBp ?? 0) + (_promos[l.product.id]?.discountBp ?? 0);
      final bp = sum > 10000 ? 10000 : sum;
      final text = bp > 0 ? _percentText(bp) : '';
      if (l.discount.text != text) l.discount.text = text;
    }
  }

  /// From the product browser: one more of a product already on the
  /// invoice, or a new line without moving the focus out of the browser.
  Future<void> _pickFromBrowser(ProductRow row) async {
    final existing = _lines.where((l) => l.product.id == row.product.id).firstOrNull;
    if (existing != null) {
      existing.qty.text = formatQty((existing.qtyValue ?? 0) + qtyScale);
      setState(() {});
      _changed();
      return;
    }
    await _addProduct(row, focusQty: false);
  }

  Future<void> _browse() => showProductBrowser(
        context,
        onPick: _pickFromBrowser,
        countOf: (id) => _qtyOnInvoice(id) ~/ qtyScale,
      );

  Future<void> _addProduct(ProductRow row, {bool focusQty = true}) async {
    final quotes = await ref.read(sellingPolicyServiceProvider).quotes(row.product.id, customer: _customer);
    final stock = StockService(ref.read(databaseProvider));
    final cost = await FifoService(ref.read(databaseProvider))
        .peek(row.product.id, qtyScale, locationIds: await stock.sellableLocationIds());
    final split = await ref.read(stockPriceServiceProvider).summaryOf(row.product.id);
    if (!mounted) return;
    var quote = quotes.length == 1 ? quotes.single : null;
    if (quotes.length > 1) {
      quote = await pickSellQuote(context, quotes, row.product.nameAr);
      if (quote == null || !mounted) return;
    }
    final line = _Line(row, quote, cost?.averageUnitCost, split);
    // No price list prices it (a product added by hand): start from the
    // price it was last sold at; the person types it otherwise.
    if (quotes.isEmpty) {
      final last = await ref.read(salesServiceProvider).lastPrice(row.product.id);
      if (!mounted) return;
      if (last != null) line.price.text = _plain(last);
    }
    setState(() {
      _lines.add(line);
      _searchKey++;
    });
    _changed();
    if (!focusQty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      line.qtyFocus.requestFocus();
      line.qty.selection = TextSelection(baseOffset: 0, extentOffset: line.qty.text.length);
    });
  }

  void _removeLine(_Line line) {
    setState(() => _lines.remove(line));
    line.dispose();
    _changed();
  }

  Future<void> _setCustomer(Customer? c) async {
    _customer = c;
    _customerBalance = null;
    _loadProjects();
    // The pricing type and the customer's discount come with the customer.
    final policies = ref.read(sellingPolicyServiceProvider);
    for (final l in List.of(_lines)) {
      if (l.priceEdited) continue;
      final current = l.quote?.quote.priceListId;
      final fresh = await policies.quotes(l.product.id, customer: c);
      final same = fresh.where((q) => q.quote.priceListId == current).firstOrNull;
      l.quote = same ?? (fresh.length == 1 ? fresh.single : null);
      l.price.text = l.quote == null ? '' : _plain(l.quote!.listPrice);
    }
    if (!mounted) return;
    if (c != null && !_paidEdited) _paid.text = '';
    _changed();
    if (c != null) {
      ref.read(balanceServiceProvider).customerBalance(c.id).then((b) {
        if (mounted && _customer?.id == c.id) setState(() => _customerBalance = b);
      });
    }
  }

  /// The customer's balance after this invoice, once it is known.
  int? get _balanceAfter =>
      _customerBalance == null ? null : _customerBalance! + _total - _paidValue;

  bool get _overCreditLimit {
    final limit = _customer?.creditLimit ?? 0;
    final after = _balanceAfter;
    return limit > 0 && after != null && after > limit;
  }

  Future<void> _newCustomer() async {
    final id = await showCustomerForm(context);
    if (id == null || !mounted) return;
    _setCustomer(await ref.read(partyServiceProvider).customer(id));
  }

  Future<void> _editDelivery() async {
    var method = _deliveryMethod ?? DeliveryMethod.pickup;
    final address = TextEditingController(text: _deliveryAddress ?? _customer?.address ?? '');
    final carrier = TextEditingController(text: _carrier ?? '');
    final fee = TextEditingController(text: _deliveryFee == 0 ? '' : _plain(_deliveryFee));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('طريقة التسليم'),
          content: SizedBox(
            width: 460,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              DropdownButtonFormField<String>(
                initialValue: method,
                decoration: const InputDecoration(labelText: 'الطريقة'),
                items: [for (final m in DeliveryMethod.all) DropdownMenuItem(value: m, child: Text(DeliveryMethod.label(m)))],
                onChanged: (v) => setLocal(() => method = v ?? method),
              ),
              if (method == DeliveryMethod.elsewhere) ...[
                const SizedBox(height: 8),
                TextField(
                    controller: address,
                    decoration: const InputDecoration(
                        labelText: 'مكان الاستلام', hintText: 'اسم المورد أو المخزن والعنوان')),
                const SizedBox(height: 8),
                TextField(
                    controller: carrier,
                    decoration: const InputDecoration(labelText: 'المسؤول هناك / رقم تليفونه (اختياري)')),
                const SizedBox(height: 6),
                const Text(
                    'العميل يدفع هنا، ومن صفحة الفاتورة اطبع أو أرسل «إذن استلام» بالأصناف والكميات بدون أسعار. '
                    'وبعد الاستلام اضغط «تم الاستلام».',
                    style: TextStyle(fontSize: 12, color: AppColors.muted)),
              ] else if (method != DeliveryMethod.pickup) ...[
                const SizedBox(height: 8),
                TextField(controller: address, decoration: const InputDecoration(labelText: 'عنوان التسليم')),
                const SizedBox(height: 8),
                TextField(controller: carrier, decoration: const InputDecoration(labelText: 'الناقل / السائق')),
                const SizedBox(height: 8),
                MoneyField(controller: fee, label: 'رسوم توصيل على العميل (تضاف للفاتورة)'),
                const SizedBox(height: 6),
                const Text('تكلفة النقل الفعلية التي تدفعها أنت تُسجل مصروفاً منفصلاً.',
                    style: TextStyle(fontSize: 12, color: AppColors.muted)),
              ],
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('تم')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _deliveryMethod = method == DeliveryMethod.pickup ? null : method;
      _deliveryAddress = method == DeliveryMethod.pickup ? null : address.text;
      _carrier = method == DeliveryMethod.pickup ? null : carrier.text;
      _deliveryFee = method == DeliveryMethod.pickup || method == DeliveryMethod.elsewhere ? 0 : (parseMoney(fee.text) ?? 0);
    });
    _changed();
  }

  /// Total quantity of [product] across all lines (it may be on several).
  int _qtyOnInvoice(int productId) => _lines
      .where((l) => l.product.id == productId)
      .fold(0, (s, l) => s + (l.qtyValue ?? 0));

  /// Saves; with [andPrint] the print dialog opens before going to the
  /// saved invoice.
  Future<void> _save({bool andPrint = false}) async {
    if (_saving) return;
    if (_lines.isEmpty) {
      await showMessage(context, Strings.addAtLeastOneItem);
      return;
    }
    if (!_form.currentState!.validate()) return;
    setState(() => _saving = true);
    final input = SaleInput(
      customerId: _customer?.id,
      lines: [
        for (final l in _lines)
          SaleLineInput(
            productId: l.product.id,
            qty: l.qtyValue!,
            unitPrice: l.priceValue!,
            discount: l.discountValue,
            priceListId: l.quote?.quote.priceListId,
            locationId: l.directSupplierId == null ? l.locationId : null,
            directSupplierId: l.directSupplierId,
            directUnitCost: l.directUnitCost,
          ),
      ],
      discount: _discount - _roundUp,
      paidAmount: _paidValue,
      paymentMethod: _method,
      notes: _notes.text,
      projectId: _projectId,
      deliveryMethod: _deliveryMethod,
      deliveryAddress: _deliveryAddress,
      carrier: _carrier,
      deliveryFee: _deliveryFee,
      date: _date,
    );
    final user = ref.read(currentUserProvider);
    // Blueprint 3.4: everything is shown before approval.
    final preview = await runGuarded(context, () => ref.read(salePreviewServiceProvider).preview(input));
    final approvalReason = preview == null || !mounted
        ? null
        : await showSalePreview(context, preview, isAdmin: user?.isAdmin ?? false);
    if (!mounted) return;
    if (approvalReason == null) {
      setState(() => _saving = false);
      return;
    }
    Future<SalesInvoice> post({bool override = false, String? reason}) =>
        ref.read(salesServiceProvider).post(input,
            userId: user?.id,
            allowOverCreditLimit: override,
            belowCostReason: reason,
            approvalReason: approvalReason);
    SalesInvoice? invoice;
    try {
      invoice = await post();
    } on CreditLimitException catch (e) {
      // Only an admin may go over the limit, after confirming.
      if (mounted && (user?.isAdmin ?? false) && await _confirmOverLimit(e.message)) {
        if (mounted) invoice = await runGuarded(context, () => post(override: true));
      } else if (mounted) {
        await showMessage(context, e.message);
      }
    } on BelowCostException catch (e) {
      // A cashier is refused; an admin gives a reason, which is logged.
      final reason = (mounted && e.needsReason) ? await _askBelowCostReason(e.message) : null;
      if (mounted && reason != null) {
        invoice = await runGuarded(context, () => post(reason: reason));
      } else if (mounted && !e.needsReason) {
        await showMessage(context, e.message);
      }
    } on ValidationException catch (e) {
      if (mounted) await showMessage(context, e.message);
    } catch (e) {
      if (mounted) await showMessage(context, '${Strings.unexpectedError}\n$e');
    }
    if (!mounted) return;
    setState(() => _saving = false);
    if (invoice != null) {
      // A small remainder the customer won't pay closes as a settlement
      // discount, not "متبقي".
      if (_settleRest && invoice.customerId != null && invoice.total > input.paidAmount && user != null) {
        final inv = invoice;
        await runGuarded(context, () => ref.read(paymentServiceProvider).settle(RefType.salesInvoice, inv.id, user: user));
        if (!mounted) return;
      }
      showToast(context, '${Strings.invoiceSaved} ${invoice.number}');
      if (andPrint) await printSalesInvoice(context, ref, invoice.id);
      if (mounted) context.go('/sales/${invoice.id}');
    }
  }

  Future<String?> _askBelowCostReason(String message) async {
    final controller = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('بيع أقل من التكلفة'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(message),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'سبب البيع بأقل من التكلفة'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.cancel)),
          FilledButton(
            onPressed: () {
              if (controller.text.trim().isNotEmpty) Navigator.pop(context, controller.text.trim());
            },
            child: const Text(Strings.saveAnyway),
          ),
        ],
      ),
    );
    controller.dispose();
    return reason;
  }

  Future<bool> _confirmOverLimit(String message) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text(Strings.creditLimitExceeded),
        content: Text(message),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text(Strings.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text(Strings.saveAnyway)),
        ],
      ),
    );
    return ok ?? false;
  }

  Future<void> _discard() async {
    if (_lines.isNotEmpty) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          content: const Text(Strings.discardInvoice),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text(Strings.no)),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text(Strings.yes)),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    context.go('/sales');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isAdmin = ref.watch(currentUserProvider)?.seesCost ?? false;
    final customers = ref.watch(activeCustomersProvider).valueOrNull ?? const <Customer>[];

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
        const SingleActivator(LogicalKeyboardKey.keyP, control: true): () => _save(andPrint: true),
        const SingleActivator(LogicalKeyboardKey.f2): () => _productSearchFocus.requestFocus(),
        const SingleActivator(LogicalKeyboardKey.f3): _browse,
      },
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Top: number, date, customer.
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
              // Wraps the customer picker onto a second line in a narrow window.
              child: Wrap(
                spacing: 24,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(Strings.newInvoice, style: theme.textTheme.headlineSmall),
                  Text('${Strings.invoiceNo}: ${Strings.automatic}'),
                  DocDateButton(
                    value: _date,
                    enabled: ref.watch(currentUserProvider)?.isAdmin ?? false,
                    onChanged: (d) {
                      _date = d;
                      _changed();
                    },
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: 320,
                        child: PartyPicker<Customer>(
                          key: ValueKey(_customer?.id),
                          items: customers,
                          selected: _customer,
                          label: Strings.customer,
                          hint: Strings.cashCustomer,
                          clearTooltip: Strings.cashSale,
                          nameOf: (c) => c.name,
                          searchFields: (c) => [c.name, c.phone],
                          onSelected: _setCustomer,
                        ),
                      ),
                      IconButton(
                        tooltip: Strings.newCustomer,
                        onPressed: _newCustomer,
                        icon: const Icon(Icons.person_add_alt),
                      ),
                      if (_customer != null)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(start: 8),
                          child: Chip(
                              label: Text(categoryNameOf(
                                  _customer!, ref.watch(customerCategoriesProvider).valueOrNull ?? const []))),
                        ),
                      if (_customer != null && _customerBalance != null)
                        Padding(
                          padding: const EdgeInsetsDirectional.only(start: 8),
                          child: Tooltip(
                            message: _customer!.creditLimit > 0 ? 'حد الائتمان ${formatMoney(_customer!.creditLimit)}' : 'بدون حد ائتمان',
                            child: _customerBalance! > 0
                                ? (_overCreditLimit
                                    ? StatusPill.bad('عليه ${formatMoney(_customerBalance!)} — سيتجاوز الحد')
                                    : StatusPill.warn('عليه ${formatMoney(_customerBalance!)}'))
                                : StatusPill.good(_customerBalance! < 0 ? 'له ${formatMoney(-_customerBalance!)}' : 'لا رصيد عليه'),
                          ),
                        ),
                    ],
                  ),
                  OutlinedButton.icon(
                    onPressed: _editDelivery,
                    icon: Icon(_deliveryMethod == null || _deliveryMethod == DeliveryMethod.pickup
                        ? Icons.storefront_outlined
                        : Icons.local_shipping_outlined),
                    label: Text(_deliveryMethod == null
                        ? 'التسليم: من المعرض'
                        : '${DeliveryMethod.label(_deliveryMethod)}${_deliveryFee > 0 ? ' + ${formatMoney(_deliveryFee)}' : ''}'),
                  ),
                  if (_projects.isNotEmpty)
                    SizedBox(
                      width: 280,
                      child: DropdownButtonFormField<int?>(
                        key: ValueKey(('prj', _projectId, _projects.length)),
                        initialValue: _projectId,
                        isExpanded: true,
                        decoration: const InputDecoration(labelText: 'المشروع', isDense: true, prefixIcon: Icon(Icons.apartment_outlined)),
                        items: [
                          const DropdownMenuItem<int?>(value: null, child: Text('بدون مشروع')),
                          for (final p in _projects) DropdownMenuItem<int?>(value: p.id, child: Text(p.name, overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: (v) => setState(() => _projectId = v),
                      ),
                    ),
                ],
              ),
            ),
            // Product search.
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Row(children: [
                Expanded(
                  child: ProductSearchField(
                    key: ValueKey(_searchKey),
                    focusNode: _productSearchFocus,
                    onSelected: _addProduct,
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton.tonalIcon(
                  onPressed: _browse,
                  icon: const Icon(Icons.grid_view_rounded),
                  label: const Text('تصفح الأصناف (F3)'),
                ),
                NewProductButton(onAdded: _addProduct),
              ]),
            ),
            const SizedBox(height: 8),
            // Lines.
            Expanded(
              child: _lines.isEmpty
                  ? QuickAdd(onPick: (r) => _addProduct(r), onBrowse: _browse)
                  : ListView.separated(
                      padding: const EdgeInsets.symmetric(horizontal: 24),
                      itemCount: _lines.length + 1,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (context, i) => i == 0
                          ? const _LineHeader()
                          : _LineRow(
                              index: i,
                              line: _lines[i - 1],
                              showCost: isAdmin,
                              promo: _promos[_lines[i - 1].product.id],
                              qtyOnInvoice: _qtyOnInvoice(_lines[i - 1].product.id),
                              onChanged: _changed,
                              onPriceEdited: () => _lines[i - 1].priceEdited = true,
                              onRemove: () => _removeLine(_lines[i - 1]),
                              onSubmitted: () => _productSearchFocus.requestFocus(),
                            ),
                    ),
            ),
            // Bottom: totals and payment.
            Container(
              color: theme.colorScheme.surfaceContainerHigh,
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
              // Wraps onto two lines in a narrow window instead of overflowing.
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.end,
                spacing: 16,
                runSpacing: 12,
                children: [
                  SizedBox(
                    width: 260,
                    child: TextField(
                      controller: _notes,
                      decoration: const InputDecoration(labelText: Strings.notes, isDense: true),
                    ),
                  ),
                  AmountLabel(Strings.subtotal, _subtotal),
                  SizedBox(
                    width: 280,
                    child: DiscountField(
                      controller: _invoiceDiscount,
                      label: Strings.invoiceDiscount,
                      percent: _discountPercent,
                      subtotal: _subtotal,
                      onModeChanged: (v) {
                        setState(() => _discountPercent = v);
                        _changed();
                      },
                      onChanged: (_) => _changed(),
                    ),
                  ),
                  AmountLabel(Strings.total, _total, big: true),
                  Tooltip(
                    message: 'يشيل الكسر (12.67 تبقى 12) أو ينزل لخطوة التقريب، والفرق يضاف لخصم الفاتورة',
                    child: OutlinedButton.icon(
                      onPressed: _total <= 0 ? null : _roundTotal,
                      icon: const Icon(Icons.arrow_downward, size: 18),
                      label: const Text('تقريب لأسفل'),
                    ),
                  ),
                  Tooltip(
                    message: 'يكمّل الكسر لجنيه (12.67 تبقى 13) أو يطلع لخطوة التقريب',
                    child: OutlinedButton.icon(
                      onPressed: _total <= 0 ? null : _roundTotalUp,
                      icon: const Icon(Icons.arrow_upward, size: 18),
                      label: const Text('تقريب لأعلى'),
                    ),
                  ),
                  if (_roundUp > 0)
                    InputChip(
                      label: Text('تقريب +${formatMoney(_roundUp)}'),
                      onDeleted: () {
                        _roundUp = 0;
                        _changed();
                      },
                    ),
                  SizedBox(
                    width: 130,
                    child: MoneyField(
                      controller: _paid,
                      label: Strings.paidNow,
                      onChanged: (_) {
                        _paidEdited = true;
                        _changed();
                      },
                    ),
                  ),
                  DropdownButton<String>(
                    value: _method,
                    items: const [
                      DropdownMenuItem(value: PaymentMethod.cash, child: Text(Strings.methodCash)),
                      DropdownMenuItem(value: PaymentMethod.bank, child: Text(Strings.methodBank)),
                    ],
                    onChanged: (v) => setState(() => _method = v!),
                  ),
                  AmountLabel(Strings.remaining, _total - _paidValue,
                      color: _total - _paidValue > 0 ? AppColors.warn : AppColors.good),
                  if (_customer != null && _total - _paidValue > 0)
                    Tooltip(
                      message: 'المتبقي الصغير (كسور أو 5 أو 10 جنيه) يُسجَّل خصم تسوية ولا يبقى على العميل',
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Checkbox(value: _settleRest, onChanged: (v) => setState(() => _settleRest = v ?? false)),
                        const Text('الباقي خصم تسوية'),
                      ]),
                    ),
                  if (_customerBalance != null) ...[
                    AmountLabel(Strings.previousBalance, _customerBalance!),
                    Tooltip(
                      message: _overCreditLimit
                          ? '${Strings.creditLimitExceeded} (${formatMoney(_customer!.creditLimit)})'
                          : '',
                      child: AmountLabel(
                        Strings.newBalance,
                        _balanceAfter!,
                        color: _overCreditLimit ? theme.colorScheme.error : null,
                      ),
                    ),
                  ],
                  OutlinedButton(onPressed: _discard, child: const Text(Strings.cancel)),
                  FilledButton.icon(
                    onPressed: _saving ? null : _save,
                    icon: const Icon(Icons.save),
                    label: const Text('${Strings.save} (Ctrl+S)'),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: _saving ? null : () => _save(andPrint: true),
                    icon: const Icon(Icons.print_outlined),
                    label: const Text('${Strings.saveAndPrint} (Ctrl+P)'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

const _lineFlex = [1, 6, 2, 2, 2, 2, 2, 2];

class _LineHeader extends StatelessWidget {
  const _LineHeader();

  @override
  Widget build(BuildContext context) {
    const titles = [
      '#',
      Strings.productName,
      Strings.available,
      Strings.qty,
      Strings.unit,
      Strings.price,
      Strings.discount,
      Strings.lineTotal,
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          for (var i = 0; i < titles.length; i++)
            Expanded(
              flex: _lineFlex[i],
              child: Text(
                titles[i],
                textAlign: i == 1 ? TextAlign.start : TextAlign.center,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          const SizedBox(width: 136),
        ],
      ),
    );
  }
}

class _LineRow extends StatelessWidget {
  const _LineRow({
    required this.index,
    required this.line,
    required this.showCost,
    this.promo,
    required this.qtyOnInvoice,
    required this.onChanged,
    required this.onPriceEdited,
    required this.onRemove,
    required this.onSubmitted,
  });

  final int index;
  final _Line line;
  final bool showCost;
  final AppliedPromotion? promo;
  final int qtyOnInvoice;
  final VoidCallback onChanged;
  final VoidCallback onPriceEdited;
  final VoidCallback onRemove;
  final VoidCallback onSubmitted;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final short = qtyOnInvoice > line.row.sellableStock;
    final price = line.priceValue;
    final belowCost = showCost && price != null && line.costHint != null && price < line.costHint!;
    final total = line.total;

    Widget cell(int i, Widget child) => Expanded(
          flex: _lineFlex[i],
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 4), child: child),
        );

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          cell(0, Text('$index', textAlign: TextAlign.center)),
          cell(
            1,
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text(line.product.nameAr),
                  ModelTag(line.product.modelNo),
                ]),
                Text(
                  line.quote == null
                      ? '${line.product.code} · بدون قائمة أسعار: اكتب السعر'
                      : '${line.product.code} · ${line.quote!.quote.label}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (promo != null)
                  Text(
                    'عرض «${promo!.name}»: خصم ${_percentText(promo!.discountBp)}%',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.good),
                  ),
                if (line.priceSplit.old != 0 || line.priceSplit.unknown != 0)
                  Text(
                    [
                      if (line.priceSplit.current != 0) 'بالسعر الجديد ${formatQty(line.priceSplit.current)}',
                      if (line.priceSplit.old != 0) 'بالسعر القديم ${formatQty(line.priceSplit.old)}',
                      if (line.priceSplit.unknown != 0) 'غير محدد ${formatQty(line.priceSplit.unknown)}',
                    ].join(' · '),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: scheme.tertiary),
                  ),
              ],
            ),
          ),
          cell(
            2,
            Tooltip(
              message: short ? Strings.notEnoughStock : '',
              child: Text(
                formatQty(line.row.sellableStock),
                textAlign: TextAlign.center,
                style: short ? TextStyle(color: scheme.error, fontWeight: FontWeight.bold) : null,
              ),
            ),
          ),
          cell(
            3,
            QtyField(
              controller: line.qty,
              focusNode: line.qtyFocus,
              label: Strings.qty,
              allowDecimal: line.row.unitAllowsDecimal,
              required: true,
              dense: true,
              onChanged: (_) => onChanged(),
              onSubmitted: (_) => onSubmitted(),
            ),
          ),
          cell(4, Text(line.row.unitName ?? '', textAlign: TextAlign.center)),
          cell(
            5,
            Tooltip(
              message: belowCost ? '${Strings.belowCost} (${formatMoney(line.costHint!)})' : '',
              child: MoneyField(
                controller: line.price,
                label: Strings.price,
                required: true,
                dense: true,
                onChanged: (_) {
                  onPriceEdited();
                  onChanged();
                },
              ),
            ),
          ),
          cell(
            6,
            TextFormField(
              controller: line.discount,
              textAlign: TextAlign.center,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: '${Strings.discount} %',
                isDense: true,
                // The amount it takes off, so the person sees the effect.
                helperText: line.discountValue > 0 ? '= ${formatMoney(line.discountValue)}' : null,
              ),
              // Empty is allowed: a line does not need a discount.
              validator: (text) {
                if ((text ?? '').trim().isEmpty) return null;
                return discountAmount(text!, percent: true, subtotal: line.gross ?? 0) == null ? 'من 0 إلى 100' : null;
              },
              onChanged: (_) {
                line.discountEdited = true;
                onChanged();
              },
            ),
          ),
          cell(
            7,
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (belowCost) Icon(Icons.warning_amber, size: 16, color: scheme.tertiary),
                // Shrinks instead of overflowing when the amount is long.
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      total == null ? '—' : formatMoney(total),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(
            width: 48,
            child: line.directSupplierId == null ? _PlaceButton(line: line) : const SizedBox(),
          ),
          SizedBox(
            width: 40,
            child: _SourceButton(line: line, onChanged: onChanged),
          ),
          SizedBox(
            width: 48,
            child: IconButton(
              tooltip: Strings.removeLine,
              icon: const Icon(Icons.delete_outline),
              onPressed: onRemove,
            ),
          ),
        ],
      ),
    );
  }
}

/// Which place a line is sold from. Display-only places are not offered.
class _PlaceButton extends ConsumerWidget {
  const _PlaceButton({required this.line});

  final _Line line;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return FutureBuilder<List<Location>>(
      future: ref.read(locationServiceProvider).all(activeOnly: true),
      builder: (context, snap) {
        final places = (snap.data ?? const <Location>[]).where((l) => l.isSellable).toList();
        if (places.length < 2) return const SizedBox.shrink();
        return PopupMenuButton<int>(
          tooltip: 'مكان البيع: ${line.locationId == null ? 'تلقائي' : places.where((p) => p.id == line.locationId).firstOrNull?.name ?? ''}',
          icon: Icon(line.locationId == null ? Icons.warehouse_outlined : Icons.warehouse),
          initialValue: line.locationId ?? 0,
          onSelected: (v) => line.locationId = v == 0 ? null : v,
          itemBuilder: (_) => [
            const PopupMenuItem(value: 0, child: Text('تلقائي: المخزن الرئيسي أولاً')),
            for (final p in places) PopupMenuItem(value: p.id, child: Text(p.name)),
          ],
        );
      },
    );
  }
}

/// Where a line comes from: stock (the default) or straight from a supplier
/// to the customer, at the supplier's price.
class _SourceButton extends ConsumerWidget {
  const _SourceButton({required this.line, required this.onChanged});

  final _Line line;
  final VoidCallback onChanged;

  Future<void> _pick(BuildContext context, WidgetRef ref) async {
    final db = ref.read(databaseProvider);
    final suppliers = await (db.select(db.suppliers)..where((s) => s.isActive.equals(true))).get();
    if (!context.mounted) return;
    int? supplierId = line.directSupplierId;
    final cost = TextEditingController(text: line.directUnitCost == 0 ? '' : _plain(line.directUnitCost));
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: Text('مصدر "${line.product.nameAr}"'),
          content: SizedBox(
            width: 420,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: const [
                  ButtonSegment(value: false, icon: Icon(Icons.warehouse_outlined), label: Text('من المخزون')),
                  ButtonSegment(value: true, icon: Icon(Icons.local_shipping_outlined), label: Text('توريد مباشر من المورد')),
                ],
                selected: {supplierId != null},
                onSelectionChanged: (s) =>
                    setLocal(() => supplierId = s.first ? (suppliers.isEmpty ? null : suppliers.first.id) : null),
              ),
              const SizedBox(height: 6),
              const Text('التوريد المباشر لا يخرج من المخزون، ويُسجل على المورد بفاتورة توريد مباشر مرتبطة بهذه الفاتورة.',
                  style: TextStyle(fontSize: 12, color: AppColors.muted)),
              const SizedBox(height: 8),
              if (supplierId != null) ...[
                DropdownButtonFormField<int>(
                  initialValue: supplierId,
                  decoration: const InputDecoration(labelText: 'المورد'),
                  items: [for (final s in suppliers) DropdownMenuItem(value: s.id, child: Text(s.name))],
                  onChanged: (v) => setLocal(() => supplierId = v),
                ),
                const SizedBox(height: 8),
                MoneyField(controller: cost, label: 'تكلفة الوحدة من المورد', required: true),
              ],
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('إلغاء')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('تم')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    if (supplierId == null) {
      line.directSupplierId = null;
      line.directSupplierName = null;
      line.directUnitCost = 0;
    } else {
      final c = parseMoney(cost.text);
      if (c == null) {
        if (context.mounted) await showMessage(context, 'اكتب تكلفة الوحدة من المورد');
        return;
      }
      line.directSupplierId = supplierId;
      line.directSupplierName = suppliers.firstWhere((s) => s.id == supplierId).name;
      line.directUnitCost = c;
    }
    onChanged();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final direct = line.directSupplierId != null;
    return IconButton(
      tooltip: direct ? 'توريد مباشر من ${line.directSupplierName}' : 'المصدر: المخزون — اضغط للتوريد المباشر من مورد',
      icon: Icon(direct ? Icons.local_shipping : Icons.local_shipping_outlined,
          color: direct ? AppColors.warn : null),
      onPressed: () => _pick(context, ref),
    );
  }
}
