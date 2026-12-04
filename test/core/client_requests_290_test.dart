import 'package:flutter_test/flutter_test.dart';
import 'package:sanitaryware_erp/core/db/database.dart';
import 'package:sanitaryware_erp/core/printing/print_actions.dart';
import 'package:sanitaryware_erp/core/quantity.dart';
import 'package:sanitaryware_erp/core/services/balance_service.dart';
import 'package:sanitaryware_erp/core/services/errors.dart';
import 'package:sanitaryware_erp/core/services/ledger_service.dart';
import 'package:sanitaryware_erp/core/services/location_service.dart';
import 'package:sanitaryware_erp/core/services/payment_service.dart';
import 'package:sanitaryware_erp/core/services/product_service.dart';
import 'package:sanitaryware_erp/core/services/purchase_service.dart';
import 'package:sanitaryware_erp/core/services/sales_order_service.dart';
import 'package:sanitaryware_erp/core/services/sales_service.dart';
import 'package:sanitaryware_erp/core/services/settings_service.dart';
import 'package:sanitaryware_erp/core/services/stock_service.dart';

import '../support/fixture.dart';

/// The client's notes after 2.8.0: special orders sold and sent from the
/// supplier, purchases received later, collection somewhere else, rounding
/// and small remainders closed as a discount.
void main() {
  late Shop shop;

  setUp(() async => shop = await Shop.open());
  tearDown(() => shop.close());

  Future<void> stockUp(int count) => PurchaseService(shop.db).post(
        PurchaseInput(
          supplierId: shop.supplierId,
          lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(count), unitCost: 30000)],
        ),
        user: shop.admin,
      );

  Future<SalesInvoice> sell({int paid = 0, int qty = 1}) => SalesService(shop.db).post(
        SaleInput(
          customerId: shop.customerId,
          paidAmount: paid,
          lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(qty), unitPrice: 50000, priceListId: shop.priceListId)],
        ),
        userId: shop.admin.id,
      );

  group('rounding and settlement discount', () {
    test('rounding takes the total down to the step', () {
      expect(roundingOff(123456, 500), 456);
      expect(roundingOff(123456, 10000), 3456);
      expect(roundingOff(120000, 500), 0);
      expect(roundingOff(0, 500), 0);
    });

    test('a small remainder closes as a discount: no "متبقي", no cash, discount allowed in the books', () async {
      await stockUp(3);
      final inv = await sell(paid: 49500);
      final balanceBefore = await shop.customerBalance();
      final payments = PaymentService(shop.db);
      await expectLater(
        payments.settle(RefType.salesInvoice, inv.id, amount: 600, user: shop.admin),
        throwsA(isA<ValidationException>()),
        reason: 'more than what is left',
      );
      await payments.settle(RefType.salesInvoice, inv.id, user: shop.cashier);
      expect(await BalanceService(shop.db).paidOnInvoice(RefType.salesInvoice, inv.id), inv.total);
      expect(await shop.customerBalance(), balanceBefore - 500);

      final rows = await LedgerService(shop.db).balances();
      int closing(String key) => rows.firstWhere((r) => r.account.systemKey == key).closing;
      expect(closing('sales_settlement'), 500, reason: 'discount allowed, a debit');
      expect(closing('cash'), 49500, reason: 'the settlement is not cash');
    });

    test('a cashier settles only up to the limit; supplier settlements need the right to pay', () async {
      await stockUp(3);
      await SettingsService(shop.db).set(SettingKey.settlementLimit, '1000');
      final inv = await sell(paid: 30000);
      final payments = PaymentService(shop.db);
      await expectLater(payments.settle(RefType.salesInvoice, inv.id, user: shop.cashier),
          throwsA(isA<ValidationException>()));
      await payments.settle(RefType.salesInvoice, inv.id, user: shop.admin);

      final p = await PurchaseService(shop.db).post(
        PurchaseInput(
          supplierId: shop.supplierId,
          paidAmount: 29300,
          lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitCost: 30000)],
        ),
        user: shop.admin,
      );
      await expectLater(payments.settle(RefType.purchaseInvoice, p.id, user: shop.cashier),
          throwsA(isA<ValidationException>()));
      final before = await shop.supplierBalance();
      await payments.settle(RefType.purchaseInvoice, p.id, user: shop.admin);
      expect(await shop.supplierBalance(), before - 700);
      final rows = await LedgerService(shop.db).balances();
      expect(rows.firstWhere((r) => r.account.systemKey == 'purchase_settlement').closing, -700,
          reason: 'discount received, a credit');
    });
  });

  group('special orders', () {
    test('quoted at cost + profit, a reminder to buy once confirmed, delivered from the supplier', () async {
      final products = ProductService(shop.db);
      final special = await products.createSpecial(name: 'حوض رخام مقاس خاص', userId: shop.cashier.id);
      expect(special.specialOrder, isTrue);
      final orders = SalesOrderService(shop.db);
      final id = await orders.createDraft(
        customerId: shop.customerId,
        lines: [
          SoLineInput(
            productId: special.id,
            qty: qtyOf(2),
            specialPrice: 120000,
            directSupplierId: shop.supplierId,
            directUnitCost: 100000,
          ),
        ],
        asQuotation: true,
        user: shop.cashier,
      );
      var line = (await orders.detail(id)).lines.single.line;
      expect((line.listPrice, line.unitPrice, line.pricingType), (120000, 120000, specialPricing));
      expect(await orders.watchSpecialToBuy().first, isEmpty, reason: 'a quotation is not bought yet');

      await orders.confirm(id, user: shop.admin);
      line = (await orders.detail(id)).lines.single.line;
      expect(line.unitPrice, 120000, reason: 'confirming keeps the special price');
      final toBuy = await orders.watchSpecialToBuy().first;
      expect(toBuy.single.productName, 'حوض رخام مقاس خاص');
      expect(toBuy.single.supplierName, isNotNull);

      final supplierBefore = await shop.supplierBalance();
      final inv = await orders.deliver(id, qtyByLine: {line.id: qtyOf(2)}, user: shop.admin);
      expect(inv.total, 240000);
      expect(await shop.supplierBalance(), supplierBefore + 200000, reason: 'owed to the supplier at cost');
      expect(await StockService(shop.db).currentStock(special.id), 0, reason: 'never in stock');
      expect(await orders.watchSpecialToBuy().first, isEmpty);
    });

    test('a special line with no supplier cannot be delivered until one is set', () async {
      final special = await ProductService(shop.db).createSpecial(name: 'خلاط مستورد', userId: shop.admin.id);
      final orders = SalesOrderService(shop.db);
      final id = await orders.createDraft(
        customerId: shop.customerId,
        lines: [SoLineInput(productId: special.id, qty: qtyOf(1), specialPrice: 80000)],
        user: shop.admin,
      );
      await orders.confirm(id, user: shop.admin);
      final line = (await orders.detail(id)).lines.single.line;
      expect((await orders.watchSpecialToBuy().first).single.supplierName, isNull);
      await expectLater(orders.deliver(id, qtyByLine: {line.id: qtyOf(1)}, user: shop.admin),
          throwsA(isA<ValidationException>()));
      await orders.setDirectSupply(line.id, supplierId: shop.supplierId, unitCost: 60000, user: shop.admin);
      final inv = await orders.deliver(id, qtyByLine: {line.id: qtyOf(1)}, user: shop.admin);
      expect(inv.total, 80000);
    });
  });

  group('purchases received later', () {
    test('invoiced now, received in parts; cancelling still takes everything back', () async {
      final places = LocationService(shop.db);
      final transit = await places.transitId();
      expect(await places.transitId(), transit, reason: 'one such place');
      final purchases = PurchaseService(shop.db);
      final stock = StockService(shop.db);
      final before = await stock.currentStock(shop.mixer.id, locationId: mainLocationId);
      final inv = await purchases.post(
        PurchaseInput(
          supplierId: shop.supplierId,
          lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(10), unitCost: 30000, locationId: transit)],
        ),
        user: shop.admin,
      );
      expect(await shop.supplierBalance(), 300000, reason: 'owed at once');
      expect(await stock.currentStock(shop.mixer.id, locationId: mainLocationId), before);
      var r = (await purchases.receipts(inv.id)).single;
      expect((r.invoiced, r.pending), (qtyOf(10), qtyOf(10)));
      expect((await purchases.watchList().first).firstWhere((x) => x.invoice.id == inv.id).receipt, 'pending');

      await purchases.receiveGoods(inv.id, qtyByProduct: {shop.mixer.id: qtyOf(4)}, toLocationId: mainLocationId, user: shop.admin);
      r = (await purchases.receipts(inv.id)).single;
      expect((r.received, r.pending), (qtyOf(4), qtyOf(6)));
      expect(await stock.currentStock(shop.mixer.id, locationId: mainLocationId), before + qtyOf(4));
      expect((await purchases.watchList().first).firstWhere((x) => x.invoice.id == inv.id).receipt, 'partial');
      expect((await purchases.watchNotReceived().first).single.invoice.id, inv.id);
      await expectLater(
        purchases.receiveGoods(inv.id, qtyByProduct: {shop.mixer.id: qtyOf(7)}, toLocationId: mainLocationId, user: shop.admin),
        throwsA(isA<ValidationException>()),
      );

      await purchases.cancel(inv.id, reason: 'x', user: shop.admin);
      expect(await stock.currentStock(shop.mixer.id), before, reason: 'both places emptied');
      expect(await stock.currentStock(shop.mixer.id, locationId: transit), 0);
    });
  });

  test('pickup note: each line says where it is collected', () async {
    await stockUp(3);
    final inv = await SalesService(shop.db).post(
      SaleInput(
        customerId: shop.customerId,
        deliveryMethod: DeliveryMethod.elsewhere,
        deliveryAddress: 'مخزن المورد بالعبور',
        lines: [
          SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 50000, priceListId: shop.priceListId),
          SaleLineInput(
              productId: shop.pipe.id,
              qty: qtyOf(2),
              unitPrice: 50000,
              directSupplierId: shop.supplierId,
              directUnitCost: 20000),
        ],
      ),
      userId: shop.admin.id,
    );
    final d = await SalesService(shop.db).detail(inv.id);
    final lines = await pickupLinesFor(shop.db, d);
    expect(lines.first.place, isNot(contains('المورد')));
    expect(lines.last.place, startsWith('المورد: '));
    expect(inv.deliveryStatus, DeliveryStatus.preparing, reason: 'shows in deliveries until collected');
  });
}
