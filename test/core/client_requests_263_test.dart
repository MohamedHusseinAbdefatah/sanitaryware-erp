import 'package:flutter_test/flutter_test.dart';
import 'package:sanitaryware_erp/core/db/database.dart';
import 'package:sanitaryware_erp/core/pricing_math.dart';
import 'package:sanitaryware_erp/core/printing/whatsapp_share.dart';
import 'package:sanitaryware_erp/core/quantity.dart';
import 'package:sanitaryware_erp/core/services/doc_types.dart';
import 'package:sanitaryware_erp/core/services/errors.dart';
import 'package:sanitaryware_erp/core/services/profile_service.dart';
import 'package:sanitaryware_erp/core/services/purchase_service.dart';
import 'package:sanitaryware_erp/core/services/sales_order_service.dart';

import '../support/fixture.dart';

/// The client's notes after 2.6.2: a corrected purchase invoice stays one
/// invoice with its number; a quotation is priced with its discount when
/// saved and can be deleted; documents go out on WhatsApp.
void main() {
  late Shop shop;

  setUp(() async => shop = await Shop.open());
  tearDown(() => shop.close());

  group('purchase correction', () {
    test('the corrected invoice keeps the number; the replaced copy leaves the lists', () async {
      final purchases = PurchaseService(shop.db);
      final before = await shop.stockOf(shop.mixer);
      final old = await purchases.post(
        PurchaseInput(
          supplierId: shop.supplierId,
          paidAmount: 50000,
          lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(5), unitCost: 40000)],
        ),
        user: shop.admin,
      );
      final fixed = await purchases.correct(
        old.id,
        PurchaseInput(
          supplierId: shop.supplierId,
          lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(3), unitCost: 40000)],
        ),
        reason: 'الكمية 3 لا 5',
        user: shop.admin,
      );
      expect(fixed.number, old.number, reason: 'one invoice, the same number');
      expect(fixed.id, isNot(old.id));
      final copy = await (shop.db.select(shop.db.purchaseInvoices)..where((t) => t.id.equals(old.id))).getSingle();
      expect(copy.status, DocStatus.cancelled);
      expect(copy.number, contains(PurchaseService.replacedMark));

      final list = await purchases.watchList().first;
      expect(list.map((r) => r.invoice.id), [fixed.id], reason: 'only the corrected one is listed');
      final profile = await ProfileService(shop.db).supplier(shop.supplierId);
      expect(profile.invoices.map((r) => r.id), isNot(contains(old.id)));

      // Corrected again: still one invoice under the same number.
      final again = await purchases.correct(
        fixed.id,
        PurchaseInput(
          supplierId: shop.supplierId,
          lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(4), unitCost: 40000)],
        ),
        reason: 'الكمية 4',
        user: shop.admin,
      );
      expect(again.number, old.number);
      expect((await purchases.watchList().first).map((r) => r.invoice.number), [old.number]);
      expect(await shop.stockOf(shop.mixer), before + qtyOf(4));
      expect((await purchases.detail(again.id)).paid, 50000, reason: 'the payment followed both times');
    });
  });

  group('quotations', () {
    test('saved quotation lines carry the list price, the discount and the net price', () async {
      final orders = SalesOrderService(shop.db);
      final id = await orders.createDraft(
        customerId: shop.customerId,
        lines: [SoLineInput(productId: shop.mixer.id, qty: qtyOf(2), extraDiscountBp: 500)],
        asQuotation: true,
        user: shop.admin,
      );
      final l = (await orders.detail(id)).lines.single.line;
      expect(l.listPrice, greaterThan(0));
      expect(l.unitPrice, applyDiscount(l.listPrice, l.policyDiscountBp + l.customerDiscountBp + 500));
      final rev = await orders.revise(id, user: shop.admin);
      final r = (await orders.detail(rev)).lines.single.line;
      expect((r.listPrice, r.unitPrice), (l.listPrice, l.unitPrice), reason: 'a revision is priced too');
    });

    test('a quotation or an undelivered order is deleted; a delivered one is not', () async {
      final orders = SalesOrderService(shop.db);
      final q = await orders.createDraft(
        customerId: shop.customerId,
        lines: [SoLineInput(productId: shop.mixer.id, qty: qtyOf(1))],
        asQuotation: true,
        user: shop.admin,
      );
      await orders.delete(q, user: shop.admin);
      expect(await (shop.db.select(shop.db.salesOrders)..where((t) => t.id.equals(q))).getSingleOrNull(), isNull);
      expect(await (shop.db.select(shop.db.salesOrderLines)..where((t) => t.orderId.equals(q))).get(), isEmpty);

      await PurchaseService(shop.db).post(
        PurchaseInput(
            supplierId: shop.supplierId,
            lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(5), unitCost: 30000)]),
        user: shop.admin,
      );
      final o = await orders.createDraft(
        customerId: shop.customerId,
        lines: [SoLineInput(productId: shop.mixer.id, qty: qtyOf(2))],
        user: shop.admin,
      );
      await orders.confirm(o, user: shop.admin);
      final lineId = (await orders.detail(o)).lines.single.line.id;
      await orders.deliver(o, qtyByLine: {lineId: qtyOf(1)}, user: shop.admin);
      await expectLater(orders.delete(o, user: shop.admin), throwsA(isA<ValidationException>()));
    });
  });

  test('WhatsApp numbers: Egyptian mobiles get 20 in front', () {
    expect(whatsappNumber('01012345678'), '201012345678');
    expect(whatsappNumber('+20 101 234 5678'), '201012345678');
    expect(whatsappNumber('00201012345678'), '201012345678');
    expect(whatsappNumber('1012345678'), '201012345678');
    expect(whatsappNumber(''), isNull);
    expect(whatsappNumber(null), isNull);
    expect(safeFileName('عرض سعر Q/12:3'), 'عرض سعر Q-12-3');
  });
}
