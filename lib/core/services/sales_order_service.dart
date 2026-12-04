import 'package:drift/drift.dart';

import '../auth/auth_service.dart';
import '../db/database.dart';
import '../pricing_math.dart';
import '../quantity.dart';
import 'approval_service.dart';
import 'audit_service.dart';
import 'errors.dart';
import 'numbering_service.dart';
import 'payment_service.dart';
import 'price_list_service.dart';
import 'purchase_order_service.dart';
import 'reservation_service.dart';
import 'sales_service.dart';
import 'selling_policy_service.dart';

abstract final class SoStatus {
  static const quotation = 'quotation';
  static const draft = 'draft';
  static const confirmed = 'confirmed';
  static const partlyDelivered = 'partly_delivered';
  static const delivered = 'delivered';
  static const cancelled = 'cancelled';

  /// A quotation replaced by a newer revision.
  static const revised = 'revised';
}

/// Days a quotation stays valid when no date is given.
const defaultQuoteValidityDays = 14;

abstract final class SaleChannel {
  static const showroom = 'showroom';
  static const shopify = 'shopify';
  static const whatsapp = 'whatsapp';
  static const phone = 'phone';
  static const project = 'project';
  static const all = [showroom, shopify, whatsapp, phone, project];

  static String label(String c) => switch (c) {
        showroom => 'المعرض',
        shopify => 'شوبيفاي',
        whatsapp => 'واتساب',
        phone => 'هاتف',
        project => 'مشروع',
        _ => c,
      };
}

class SoLineInput {
  const SoLineInput({
    required this.productId,
    required this.qty,
    this.extraDiscountBp = 0,
    this.priceListId,
    this.specialPrice,
    this.directSupplierId,
    this.directUnitCost = 0,
  });

  /// A special order (صنف تحت الطلب): the selling price per unit set from
  /// the supplier's cost and the shop's profit; no price list is used.
  final int? specialPrice;

  /// Goes from this supplier straight to the customer, at [directUnitCost]
  /// (piastres per unit, the estimate; it can be corrected before delivery).
  final int? directSupplierId;
  final int directUnitCost;

  final int productId;

  /// Thousandths of a unit.
  final int qty;

  /// Extra discount points typed on top of the policy and the customer's discount.
  final int extraDiscountBp;

  /// The version chosen when more than one can price the product.
  final int? priceListId;
}

/// The pricing type of a special-order line: its price was set from the
/// supplier's cost and the shop's profit, not from a price list.
const specialPricing = 'تحت الطلب';

/// A special-order line sold and not yet delivered: to be bought from the
/// supplier and sent to the customer.
class SpecialToBuy {
  const SpecialToBuy({
    required this.orderId,
    required this.orderNumber,
    required this.status,
    required this.customerName,
    required this.line,
    required this.productName,
    this.supplierName,
    this.supplierPhone,
  });

  final int orderId;
  final String orderNumber;
  final String status;
  final String customerName;
  final SalesOrderLine line;
  final String productName;
  final String? supplierName;
  final String? supplierPhone;

  int get remaining => line.qty - line.qtyDelivered;
}

class SoLineRow {

  const SoLineRow(this.line, this.productCode, this.productName);

  final SalesOrderLine line;
  final String productCode;
  final String productName;

  int get remaining => line.qty - line.qtyDelivered;
  int get orderedValue => lineAmount(line.qty, line.unitPrice);
  int get deliveredValue => lineAmount(line.qtyDelivered, line.unitPrice);
}

class SoDetail {
  const SoDetail(this.order, this.customerName, this.lines);

  final SalesOrder order;
  final String customerName;
  final List<SoLineRow> lines;

  int get orderedValue => lines.fold(0, (s, l) => s + l.orderedValue);
  int get deliveredValue => lines.fold(0, (s, l) => s + l.deliveredValue);
  int get remainingValue => orderedValue - deliveredValue;
}

/// One open line of a confirmed order and where its goods stand.
class SoShortage {
  const SoShortage(this.row, this.held, this.onOrder, this.short);

  final SoLineRow row;

  /// Held in stock for this customer.
  final int held;

  /// On a supplier purchase order for this line, not yet received.
  final int onOrder;

  /// Neither held nor on order.
  final int short;
}

/// Sales orders: draft, confirm (which freezes price and discount and holds
/// the stock for the customer), then deliver in one or more parts. Each
/// delivery is an ordinary sales invoice.
class SalesOrderService {
  SalesOrderService(this.db);

  final AppDatabase db;

  Future<SalesOrder> _order(int id) async {
    final o = await (db.select(db.salesOrders)..where((t) => t.id.equals(id))).getSingleOrNull();
    if (o == null) throw ValidationException('أمر البيع غير موجود');
    return o;
  }

  void _checkExtra(int bp, User user) {
    if (bp < 0 || bp > 10000) throw ValidationException('نسبة الخصم يجب أن تكون بين 0 و 100');
    if (!user.isAdmin && bp > cashierMaxExtraBp) {
      throw ValidationException('الخصم الإضافي أكبر من المسموح للكاشير — يلزم موافقة المدير');
    }
  }

  Future<int> createDraft({
    required int customerId,
    required List<SoLineInput> lines,
    String channel = SaleChannel.showroom,
    DateTime? orderDate,
    String? notes,
    String? externalId,
    bool asQuotation = false,
    String? approvalReason,
    DateTime? validUntil,
    int? projectId,
    required User user,
  }) {
    return db.transaction(() async {
      if (user.readOnly) throw ValidationException('هذا المستخدم للاطلاع فقط ولا يسجل عمليات');
      if (lines.isEmpty) throw ValidationException('أضف صنفاً واحداً على الأقل');
      if (!SaleChannel.all.contains(channel)) throw ArgumentError.value(channel, 'channel');
      final customer = await (db.select(db.customers)..where((t) => t.id.equals(customerId))).getSingleOrNull();
      if (customer == null) throw ValidationException('اختر العميل');
      if (!customer.isActive) throw ValidationException('العميل "${customer.name}" موقوف');
      final ext = (externalId ?? '').trim();
      if (ext.isNotEmpty) {
        final dup = await (db.select(db.salesOrders)
              ..where((t) => t.channel.equals(channel) & t.externalId.equals(ext)))
            .get();
        if (dup.isNotEmpty) throw ValidationException('هذا الطلب مسجل من قبل (${dup.first.number})');
      }
      final units = {for (final u in await db.select(db.units).get()) u.id: u};
      for (final l in lines) {
        final p = await (db.select(db.products)..where((t) => t.id.equals(l.productId))).getSingleOrNull();
        if (p == null) throw ValidationException('الصنف غير موجود');
        if (l.qty <= 0) throw ValidationException('الكمية يجب أن تكون أكبر من صفر (${p.nameAr})');
        if (!(units[p.unitId]?.allowDecimal ?? false) && !isWholeQty(l.qty)) {
          throw ValidationException('الكمية يجب أن تكون رقماً صحيحاً (${p.nameAr})');
        }
        _checkExtra(l.extraDiscountBp, user);
      }
      final id = await db.into(db.salesOrders).insert(SalesOrdersCompanion.insert(
            number: await NumberingService(db).next('sales_order'),
            customerId: customerId,
            channel: Value(channel),
            status: Value(asQuotation ? SoStatus.quotation : SoStatus.draft),
            orderDate: orderDate ?? DateTime.now(),
            notes: Value((notes ?? '').trim().isEmpty ? null : notes!.trim()),
            externalId: Value(ext.isEmpty ? null : ext),
            createdBy: Value(user.id),
            projectId: Value(projectId),
            validUntil: Value(asQuotation
                ? (validUntil ?? (orderDate ?? DateTime.now()).add(const Duration(days: defaultQuoteValidityDays)))
                : null),
          ));
      for (final l in lines) {
        final special = l.specialPrice;
        if (special != null) {
          final p = await (db.select(db.products)..where((t) => t.id.equals(l.productId))).getSingle();
          if (!p.specialOrder && !user.isAdmin) {
            throw ValidationException('السعر اليدوي يلزمه موافقة المدير (${p.nameAr})');
          }
          if (special < 0 || l.directUnitCost < 0) throw ValidationException('السعر لا يمكن أن يكون سالباً');
        }
        final lineId = await db.into(db.salesOrderLines).insert(SalesOrderLinesCompanion.insert(
            orderId: id,
            productId: l.productId,
            qty: l.qty,
            extraDiscountBp: Value(l.extraDiscountBp),
            priceListId: Value(special == null ? l.priceListId : null),
            listPrice: Value(special ?? 0),
            unitPrice: Value(special == null ? 0 : applyDiscount(special, l.extraDiscountBp.clamp(0, 10000))),
            pricingType: Value(special == null ? null : specialPricing),
            directSupplierId: Value(l.directSupplierId),
            directUnitCost: Value(l.directUnitCost)));
        if (special == null) await _price(lineId, customer);
      }
      await AuditService(db).log(action: AuditAction.create, entity: 'sales_order', entityId: id, userId: user.id);
      if (lines.any((l) => l.extraDiscountBp > cashierMaxExtraBp)) {
        // Only an admin gets this far (the check above); keep the reason.
        await ApprovalService(db).record(
          kind: ApprovalKind.extraDiscount,
          docType: 'sales_order',
          docId: id,
          reason: (approvalReason ?? '').trim().isEmpty ? 'خصم إضافي من المدير' : approvalReason!,
          requestedBy: user.id,
          approvedBy: user.id,
        );
      }
      return id;
    });
  }

  /// What each line would be if the order were approved today, for the
  /// display before approval. One row per line; a line with no approved price
  /// has no quote.
  Future<List<(SalesOrderLine, SellQuote?)>> quotesForApproval(int id) async {
    final order = await _order(id);
    final customer = await (db.select(db.customers)..where((t) => t.id.equals(order.customerId))).getSingle();
    final lines = await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get();
    final now = DateTime.now();
    return [for (final l in lines) (l, await _quote(l, customer, now))];
  }

  /// A quotation or draft line priced today: list price, the customer's
  /// category and own discount, the extra discount and the net price, so a
  /// quotation shows its prices and total. Confirming prices it again. A
  /// product with no price in force (or on two lists) stays unpriced.
  Future<void> _price(int lineId, Customer customer) async {
    final l = await (db.select(db.salesOrderLines)..where((t) => t.id.equals(lineId))).getSingle();
    SellQuote? q;
    try {
      q = await _quote(l, customer, DateTime.now());
    } on ValidationException {
      q = null;
    }
    if (q == null) return;
    await (db.update(db.salesOrderLines)..where((t) => t.id.equals(lineId))).write(SalesOrderLinesCompanion(
        priceListId: Value(q.quote.priceListId),
        listPrice: Value(q.listPrice),
        pricingType: Value(q.pricingType),
        sellingPolicyId: Value(q.policy?.id),
        policyDiscountBp: Value(q.policyBp),
        customerDiscountBp: Value(q.customerBp),
        vatStatus: Value(q.quote.priceList.vatStatus),
        vatRateBp: Value(q.quote.priceList.vatRateBp),
        unitPrice: Value(q.unitPrice)));
  }

  Future<SellQuote?> _quote(SalesOrderLine l, Customer customer, DateTime now) async {
    final policies = SellingPolicyService(db);
    if (l.priceListId != null) {
      return policies.quoteIn(l.priceListId!, l.productId, customer: customer, asOf: now, extraBp: l.extraDiscountBp);
    }
    final quotes = await policies.quotes(l.productId, customer: customer, asOf: now, extraBp: l.extraDiscountBp);
    if (quotes.length > 1) {
      final p = await (db.select(db.products)..where((t) => t.id.equals(l.productId))).getSingle();
      throw ValidationException('الصنف "${p.nameAr}" له أكثر من قائمة سارية؛ حدد القائمة في السطر');
    }
    return quotes.firstOrNull;
  }

  /// Approves a draft or quotation and freezes each line: the version in force
  /// today, its list price, each discount and the VAT status. The order keeps
  /// them whatever versions come later (the price lock). A line with no
  /// approved price needs [manualPrices] (line id -> piastres), admin only.
  Future<void> confirm(
    int id, {
    Map<int, int> manualPrices = const {},
    String? approvalReason,
    required User user,
  }) {
    return db.transaction(() async {
      final order = await _order(id);
      if (order.status != SoStatus.draft && order.status != SoStatus.quotation) {
        throw ValidationException('يمكن تأكيد المسودة أو عرض السعر فقط');
      }
      if (order.status == SoStatus.quotation && isExpired(order) && !user.isAdmin) {
        throw ValidationException('انتهت صلاحية عرض السعر ${order.number}؛ اعمل له مراجعة جديدة أو يؤكده المدير');
      }
      final customer = await (db.select(db.customers)..where((t) => t.id.equals(order.customerId))).getSingle();
      final lines = await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get();
      final now = DateTime.now();
      final exceptions = <String>[];
      final alreadyLogged = (await ApprovalService(db).forDocument('sales_order', id))
          .any((a) => a.kind == ApprovalKind.extraDiscount);
      for (final l in lines) {
        final p = await (db.select(db.products)..where((t) => t.id.equals(l.productId))).getSingle();
        // A special order keeps the price set from its cost and profit.
        if (l.pricingType == specialPricing && !manualPrices.containsKey(l.id)) continue;
        final manual = manualPrices[l.id];
        if (manual != null) {
          if (!user.isAdmin) throw ValidationException('السعر اليدوي يلزمه موافقة المدير (${p.nameAr})');
          if (manual < 0) throw ValidationException('السعر لا يمكن أن يكون سالباً (${p.nameAr})');
          exceptions.add('سعر يدوي: ${p.nameAr}');
          await (db.update(db.salesOrderLines)..where((t) => t.id.equals(l.id))).write(SalesOrderLinesCompanion(
              listPrice: Value(manual),
              unitPrice: Value(applyDiscount(manual, l.extraDiscountBp > 10000 ? 10000 : l.extraDiscountBp)),
              pricingType: Value((await SellingPolicyService(db).categoryOf(customer))?.name),
              vatStatus: Value(p.vatBasis),
              vatRateBp: Value(p.vatRateBp)));
          continue;
        }
        final q = await _quote(l, customer, now);
        if (q == null) {
          throw ValidationException('لا يوجد سعر معتمد للصنف "${p.nameAr}"؛ أضفه لقائمة أسعار أو أدخل سعراً يدوياً بموافقة المدير');
        }
        if (!PriceListService.inForce(q.quote.priceList, now)) {
          throw ValidationException('القائمة المختارة للصنف "${p.nameAr}" غير سارية اليوم');
        }
        final max = q.policy?.maxDiscountBp;
        final over = max != null ? q.totalBp > max : l.extraDiscountBp > cashierMaxExtraBp;
        if (l.extraDiscountBp < 0 || l.extraDiscountBp > 10000) {
          throw ValidationException('نسبة الخصم يجب أن تكون بين 0 و 100');
        }
        if (over) {
          if (!user.isAdmin) {
            throw ValidationException('الخصم أكبر من المسموح للصنف "${p.nameAr}" — يلزم موافقة المدير');
          }
          if (!alreadyLogged) exceptions.add('خصم أكبر من الحد: ${p.nameAr}');
        }
        await (db.update(db.salesOrderLines)..where((t) => t.id.equals(l.id))).write(SalesOrderLinesCompanion(
            priceListId: Value(q.quote.priceListId),
            listPrice: Value(q.listPrice),
            pricingType: Value(q.pricingType),
            sellingPolicyId: Value(q.policy?.id),
            policyDiscountBp: Value(q.policyBp),
            customerDiscountBp: Value(q.customerBp),
            vatStatus: Value(q.quote.priceList.vatStatus),
            vatRateBp: Value(q.quote.priceList.vatRateBp ?? p.vatRateBp),
            unitPrice: Value(q.unitPrice)));
      }
      if (exceptions.isNotEmpty) {
        final why = (approvalReason ?? '').trim().isEmpty ? 'موافقة المدير عند التأكيد' : approvalReason!.trim();
        await ApprovalService(db).record(
          kind: manualPrices.isNotEmpty ? ApprovalKind.priceOverride : ApprovalKind.extraDiscount,
          docType: 'sales_order',
          docId: id,
          reason: '$why: ${exceptions.join('، ')}',
          requestedBy: user.id,
          approvedBy: user.id,
        );
      }
      await (db.update(db.salesOrders)..where((t) => t.id.equals(id))).write(SalesOrdersCompanion(
          status: const Value(SoStatus.confirmed),
          confirmedBy: Value(user.id),
          confirmedAt: Value(now),
          updatedAt: Value(now)));
      // What is in stock is held for this customer now; the rest is a
      // shortage that can be ordered from a supplier.
      final reservations = ReservationService(db);
      for (final l in await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get()) {
        // Sent straight from the supplier: nothing to hold in stock.
        if (l.directSupplierId != null) continue;
        await reservations.holdForLine(l, order.customerId, l.qty - l.qtyDelivered,
            note: 'أمر بيع ${order.number}', userId: user.id);
      }
      await AuditService(db).log(action: AuditAction.update, entity: 'sales_order', entityId: id, userId: user.id);
    });
  }

  /// For each open line of a confirmed order: what is left to deliver, what
  /// is held in stock for it, what is on order from a supplier for it, and
  /// what is still short.
  Future<List<SoShortage>> shortages(int id) async {
    final order = await _order(id);
    if (order.status != SoStatus.confirmed && order.status != SoStatus.partlyDelivered) return const [];
    final reservations = ReservationService(db);
    final result = <SoShortage>[];
    for (final row in (await detail(id)).lines) {
      final l = row.line;
      final left = l.qty - l.qtyDelivered;
      if (left <= 0 || l.directSupplierId != null) continue;
      final held = await reservations.heldForLine(l.id);
      final onOrder = await _onOrderFor(l.id);
      result.add(SoShortage(row, held, onOrder, (left - held - onOrder).clamp(0, left)));
    }
    return result;
  }

  Future<int> _onOrderFor(int salesOrderLineId) async {
    final rows = await db.customSelect(
      'SELECT COALESCE(SUM(pl.qty - pl.qty_received), 0) AS n FROM purchase_order_lines pl '
      'JOIN purchase_orders po ON po.id = pl.order_id '
      "WHERE pl.sales_order_line_id = ? AND po.status IN ('draft', 'approved', 'partly_received')",
      variables: [Variable.withInt(salesOrderLineId)],
    ).getSingle();
    return rows.read<int>('n');
  }

  /// Puts what is short on a new draft purchase order to [supplierId], each
  /// line tied to this customer order. When the goods arrive they are held
  /// for the customer. Admin only. Returns the purchase order id.
  Future<int> orderShortages(int id, {required int supplierId, required User user}) async {
    final short = (await shortages(id)).where((s) => s.short > 0).toList();
    if (short.isEmpty) throw ValidationException('لا يوجد نقص في هذا الأمر؛ كل الكمية محجوزة أو مطلوبة من مورد');
    final order = await _order(id);
    return PurchaseOrderService(db).createDraft(
      supplierId: supplierId,
      lines: [
        for (final s in short)
          PoLineInput(productId: s.row.line.productId, qty: s.short, salesOrderLineId: s.row.line.id),
      ],
      notes: 'نقص أمر البيع ${order.number}',
      user: user,
    );
  }

  /// Holds whatever has come into stock since for the order's open lines.
  Future<int> holdAvailable(int id, {int? userId}) async {
    final order = await _order(id);
    if (order.status != SoStatus.confirmed && order.status != SoStatus.partlyDelivered) return 0;
    final reservations = ReservationService(db);
    var held = 0;
    for (final l in await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get()) {
      final need = l.qty - l.qtyDelivered - await reservations.heldForLine(l.id);
      held += await reservations.holdForLine(l, order.customerId, need, note: 'أمر بيع ${order.number}', userId: userId);
    }
    return held;
  }

  /// Delivers goods ([qtyByLine]: line id -> thousandths) at the frozen
  /// prices. Creates an ordinary sales invoice, so stock, FIFO cost and the
  /// customer's balance follow the existing rules.
  Future<SalesInvoice> deliver(
    int id, {
    required Map<int, int> qtyByLine,
    int paidAmount = 0,
    String paymentMethod = PaymentMethod.cash,
    bool allowOverCreditLimit = false,
    String? belowCostReason,
    required User user,
  }) {
    return db.transaction(() async {
      final order = await _order(id);
      if (order.status != SoStatus.confirmed && order.status != SoStatus.partlyDelivered) {
        throw ValidationException('أمر البيع غير جاهز للتسليم');
      }
      final lines = await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get();
      final byId = {for (final l in lines) l.id: l};
      final inputs = <SaleLineInput>[];
      for (final e in qtyByLine.entries) {
        if (e.value == 0) continue;
        final l = byId[e.key];
        if (l == null) throw ValidationException('سطر غير موجود في أمر البيع');
        if (e.value < 0) throw ValidationException('الكمية لا يمكن أن تكون سالبة');
        if (e.value > l.qty - l.qtyDelivered) {
          throw ValidationException('الكمية المسلّمة أكبر من المتبقي في الأمر');
        }
        if (l.pricingType == specialPricing && l.directSupplierId == null) {
          final p = await (db.select(db.products)..where((t) => t.id.equals(l.productId))).getSingle();
          if (p.specialOrder) {
            throw ValidationException('حدد مورد الصنف تحت الطلب "${p.nameAr}" وتكلفته قبل التسليم (اضغط على اسمه في الأمر)');
          }
        }

        inputs.add(SaleLineInput(
          productId: l.productId,
          qty: e.value,
          unitPrice: l.unitPrice,
          directSupplierId: l.directSupplierId,
          directUnitCost: l.directUnitCost,
          locked: PricingSnapshot(
            priceListId: l.priceListId,
            listPrice: l.priceListId == null ? null : l.listPrice,
            pricingType: l.pricingType,
            sellingPolicyId: l.sellingPolicyId,
            policyBp: l.policyDiscountBp,
            customerBp: l.customerDiscountBp,
            extraBp: l.extraDiscountBp,
            vatStatus: l.vatStatus,
            vatRateBp: l.vatRateBp,
          ),
        ));
      }
      if (inputs.isEmpty) throw ValidationException('أدخل كمية مسلّمة لصنف واحد على الأقل');

      final invoice = await SalesService(db).post(
        SaleInput(
          customerId: order.customerId,
          lines: inputs,
          paidAmount: paidAmount,
          paymentMethod: paymentMethod,
          notes: 'أمر بيع ${order.number}',
        ),
        userId: user.id,
        allowOverCreditLimit: allowOverCreditLimit,
        belowCostReason: belowCostReason,
      );
      for (final e in qtyByLine.entries.where((e) => e.value > 0)) {
        final l = byId[e.key]!;
        await (db.update(db.salesOrderLines)..where((t) => t.id.equals(l.id)))
            .write(SalesOrderLinesCompanion(qtyDelivered: Value(l.qtyDelivered + e.value)));
      }
      final after = await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get();
      final allDone = after.every((l) => l.qtyDelivered >= l.qty);
      // A line delivered in full holds nothing more.
      await ReservationService(db)
          .releaseLines(after.where((l) => l.qtyDelivered >= l.qty).map((l) => l.id), userId: user.id);
      await (db.update(db.salesOrders)..where((t) => t.id.equals(id))).write(SalesOrdersCompanion(
          status: Value(allDone ? SoStatus.delivered : SoStatus.partlyDelivered),
          updatedAt: Value(DateTime.now())));
      // Advances taken on this order now count on the invoice.
      await PaymentService(db).applyAdvances(
        orderRefType: RefType.salesOrder,
        orderId: id,
        invoiceRefType: RefType.salesInvoice,
        invoiceId: invoice.id,
        invoiceTotal: invoice.total,
      );
      await db.into(db.salesOrderDeliveries).insert(SalesOrderDeliveriesCompanion.insert(
          orderId: id, invoiceId: invoice.id, deliveredAt: DateTime.now()));
      return invoice;
    });
  }

  /// Special-order lines (and any line sent direct from a supplier) on
  /// confirmed orders that are not delivered yet: what still has to be
  /// bought and sent. The reminder on the dashboard and in Orders.
  Stream<List<SpecialToBuy>> watchSpecialToBuy() {
    return db.customSelect(
      '''
      SELECT l.*, o.number AS order_number, o.status AS order_status, o.id AS oid,
             c.name AS customer_name, p.name_ar AS product_name,
             s.name AS supplier_name, s.phone AS supplier_phone
      FROM sales_order_lines l
      JOIN sales_orders o ON o.id = l.order_id
      JOIN customers c ON c.id = o.customer_id
      JOIN products p ON p.id = l.product_id
      LEFT JOIN suppliers s ON s.id = l.direct_supplier_id
      WHERE o.status IN ('${SoStatus.confirmed}', '${SoStatus.partlyDelivered}')
        AND l.qty_delivered < l.qty
        AND (l.direct_supplier_id IS NOT NULL OR p.special_order = 1)
      ORDER BY o.id
      ''',
      readsFrom: {db.salesOrderLines, db.salesOrders, db.customers, db.products, db.suppliers},
    ).watch().map((rows) => [
          for (final r in rows)
            SpecialToBuy(
              orderId: r.read<int>('oid'),
              orderNumber: r.read<String>('order_number'),
              status: r.read<String>('order_status'),
              customerName: r.read<String>('customer_name'),
              line: db.salesOrderLines.map(r.data),
              productName: r.read<String>('product_name'),
              supplierName: r.readNullable<String>('supplier_name'),
              supplierPhone: r.readNullable<String>('supplier_phone'),
            ),
        ]);
  }

  /// The supplier and real cost of a special-order line, before it is
  /// delivered (the supplier's final price may differ from the estimate).
  /// Admin only. The selling price does not change.
  Future<void> setDirectSupply(int lineId, {required int? supplierId, required int unitCost, required User user}) {
    return db.transaction(() async {
      if (!user.isAdmin) throw ValidationException('تعديل مورد وتكلفة الطلب الخاص للمدير');
      if (unitCost < 0) throw ValidationException('التكلفة لا تكون سالبة');
      final l = await (db.select(db.salesOrderLines)..where((t) => t.id.equals(lineId))).getSingle();
      if (l.qtyDelivered > 0) throw ValidationException('سُلِّم جزء من السطر؛ لا يتغير مورده');
      await (db.update(db.salesOrderLines)..where((t) => t.id.equals(lineId)))
          .write(SalesOrderLinesCompanion(directSupplierId: Value(supplierId), directUnitCost: Value(unitCost)));
      await AuditService(db).log(
          action: AuditAction.update,
          entity: 'sales_order',
          entityId: l.orderId,
          userId: user.id,
          details: 'طلب خاص: المورد والتكلفة ${(unitCost / 100).toStringAsFixed(2)}');
    });
  }

  /// A quotation past its last valid day.

  static bool isExpired(SalesOrder o, {DateTime? now}) {
    if (o.status != SoStatus.quotation || o.validUntil == null) return false;
    final d = o.validUntil!;
    return (now ?? DateTime.now()).isAfter(DateTime(d.year, d.month, d.day, 23, 59, 59));
  }

  /// A new revision of a quotation (or draft): a copy with the next revision
  /// number and a fresh validity; the old one is kept, marked "revised".
  Future<int> revise(int id, {DateTime? validUntil, required User user}) {
    return db.transaction(() async {
      if (user.readOnly) throw ValidationException('هذا المستخدم للاطلاع فقط ولا يسجل عمليات');
      final old = await _order(id);
      if (old.status != SoStatus.quotation && old.status != SoStatus.draft) {
        throw ValidationException('المراجعة لعرض سعر أو مسودة فقط');
      }
      final now = DateTime.now();
      final newId = await db.into(db.salesOrders).insert(SalesOrdersCompanion.insert(
            number: await NumberingService(db).next('sales_order'),
            customerId: old.customerId,
            channel: Value(old.channel),
            status: Value(old.status),
            orderDate: now,
            notes: Value(old.notes),
            createdBy: Value(user.id),
            projectId: Value(old.projectId),
            revision: Value(old.revision + 1),
            revisedFromId: Value(old.id),
            validUntil: Value(old.status == SoStatus.quotation
                ? (validUntil ?? now.add(const Duration(days: defaultQuoteValidityDays)))
                : null),
          ));
      final revCustomer = await (db.select(db.customers)..where((t) => t.id.equals(old.customerId))).getSingle();
      for (final l in await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get()) {
        final special = l.pricingType == specialPricing;
        final lineId = await db.into(db.salesOrderLines).insert(SalesOrderLinesCompanion.insert(
              orderId: newId,
              productId: l.productId,
              qty: l.qty,
              extraDiscountBp: Value(l.extraDiscountBp),
              priceListId: Value(l.priceListId),
              listPrice: Value(special ? l.listPrice : 0),
              unitPrice: Value(special ? l.unitPrice : 0),
              pricingType: Value(special ? specialPricing : null),
              directSupplierId: Value(l.directSupplierId),
              directUnitCost: Value(l.directUnitCost),
            ));
        // The revision is priced as of today, like a new quotation; a
        // special order keeps its own price.
        if (!special) await _price(lineId, revCustomer);

      }
      await (db.update(db.salesOrders)..where((t) => t.id.equals(id)))
          .write(SalesOrdersCompanion(status: const Value(SoStatus.revised), updatedAt: Value(now)));
      await AuditService(db).log(
          action: AuditAction.update, entity: 'sales_order', entityId: id, userId: user.id, details: 'مراجعة جديدة $newId');
      return newId;
    });
  }

  /// Changes how long a quotation stays valid.
  Future<void> setValidUntil(int id, DateTime day, {required User user}) async {
    if (user.readOnly) throw ValidationException('هذا المستخدم للاطلاع فقط ولا يسجل عمليات');
    final o = await _order(id);
    if (o.status != SoStatus.quotation) throw ValidationException('الصلاحية لعروض الأسعار فقط');
    await (db.update(db.salesOrders)..where((t) => t.id.equals(id)))
        .write(SalesOrdersCompanion(validUntil: Value(day), updatedAt: Value(DateTime.now())));
    await AuditService(db).log(
        action: AuditAction.update, entity: 'sales_order', entityId: id, userId: user.id,
        details: 'صالح حتى ${day.year}/${day.month}/${day.day}');
  }

  /// A draft or a confirmed order with nothing delivered can be cancelled.
  Future<void> cancel(int id, {required User user}) {
    return db.transaction(() async {
      final order = await _order(id);
      if (order.status != SoStatus.draft &&
          order.status != SoStatus.quotation &&
          order.status != SoStatus.confirmed) {
        throw ValidationException('لا يمكن إلغاء أمر تم تسليم جزء منه');
      }
      await (db.update(db.salesOrders)..where((t) => t.id.equals(id))).write(
          SalesOrdersCompanion(status: const Value(SoStatus.cancelled), updatedAt: Value(DateTime.now())));
      final lines = await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get();
      await ReservationService(db).releaseLines(lines.map((l) => l.id), userId: user.id, status: ReservationStatus.cancelled);
      await AuditService(db).log(action: AuditAction.cancel, entity: 'sales_order', entityId: id, userId: user.id);
    });
  }

  /// Deletes a quotation or an order entered by mistake, for good: one that
  /// nothing was delivered or paid from. A confirmed order gives back what it
  /// held first. Links to it (a purchase order for its shortage, a revision)
  /// are cleared; the deletion is in the audit log.
  Future<void> delete(int id, {String reason = '', required User user}) {
    return db.transaction(() async {
      final order = await _order(id);
      if (order.status == SoStatus.partlyDelivered || order.status == SoStatus.delivered) {
        throw ValidationException('لا يُحذف أمر تم تسليم شيء منه');
      }
      final delivered = await (db.select(db.salesOrderDeliveries)..where((t) => t.orderId.equals(id))).get();
      if (delivered.isNotEmpty) throw ValidationException('لا يُحذف أمر له فواتير تسليم');
      final paid = await (db.select(db.payments)
            ..where((t) =>
                t.invoiceRefType.equals(RefType.salesOrder) & t.invoiceRefId.equals(id) & t.status.equals(DocStatus.active)))
          .get();
      if (paid.isNotEmpty) {
        throw ValidationException('على هذا الأمر دفعة مقدمة من العميل؛ احذف الدفعة أو انقلها أولاً');
      }
      if (order.status == SoStatus.confirmed) await cancel(id, user: user);
      final lineIds = [
        for (final l in await (db.select(db.salesOrderLines)..where((t) => t.orderId.equals(id))).get()) l.id,
      ];
      if (lineIds.isNotEmpty) {
        await (db.update(db.purchaseOrderLines)..where((t) => t.salesOrderLineId.isIn(lineIds)))
            .write(const PurchaseOrderLinesCompanion(salesOrderLineId: Value(null)));
        await (db.update(db.reservations)..where((t) => t.salesOrderLineId.isIn(lineIds)))
            .write(const ReservationsCompanion(salesOrderLineId: Value(null)));
      }
      await (db.update(db.salesOrders)..where((t) => t.revisedFromId.equals(id)))
          .write(const SalesOrdersCompanion(revisedFromId: Value(null)));
      await (db.delete(db.salesOrderLines)..where((t) => t.orderId.equals(id))).go();
      await (db.delete(db.salesOrders)..where((t) => t.id.equals(id))).go();
      await AuditService(db).log(
        action: AuditAction.delete,
        entity: 'sales_order',
        entityId: id,
        userId: user.id,
        details: '${order.number} (${order.status == SoStatus.quotation ? 'عرض سعر' : 'أمر بيع'})',
        reason: reason.trim().isEmpty ? null : reason.trim(),
      );
    });
  }

  Future<SoDetail> detail(int id) async {
    final order = await _order(id);
    final customer = await (db.select(db.customers)..where((t) => t.id.equals(order.customerId))).getSingle();
    final rows = await (db.select(db.salesOrderLines).join([
      innerJoin(db.products, db.products.id.equalsExp(db.salesOrderLines.productId)),
    ])
          ..where(db.salesOrderLines.orderId.equals(id))
          ..orderBy([OrderingTerm.asc(db.salesOrderLines.id)]))
        .get();
    return SoDetail(order, customer.name, [
      for (final r in rows)
        SoLineRow(r.readTable(db.salesOrderLines), r.readTable(db.products).code,
            r.readTable(db.products).nameAr),
    ]);
  }

  Stream<List<SoDetail>> watchAll() {
    return db.select(db.salesOrders).watch().asyncMap((orders) async {
      orders.sort((a, b) => b.id.compareTo(a.id));
      return [for (final o in orders) await detail(o.id)];
    });
  }
}
