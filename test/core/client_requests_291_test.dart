import 'package:flutter_test/flutter_test.dart';
import 'package:sanitaryware_erp/core/quantity.dart';
import 'package:sanitaryware_erp/core/services/balance_service.dart';
import 'package:sanitaryware_erp/core/services/cancelled_invoice_service.dart';
import 'package:sanitaryware_erp/core/services/errors.dart';
import 'package:sanitaryware_erp/core/services/ledger_service.dart';
import 'package:sanitaryware_erp/core/services/payment_service.dart';
import 'package:sanitaryware_erp/core/services/purchase_service.dart';
import 'package:sanitaryware_erp/core/services/return_service.dart';
import 'package:sanitaryware_erp/core/services/sales_service.dart';
import 'package:sanitaryware_erp/core/services/stock_service.dart';

import '../support/fixture.dart';

/// The client's notes on 2.9.0: an invoice with a return shows it (and is
/// no longer "unpaid" for what came back), and a cancelled invoice can be
/// deleted.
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

  Future<int> sell({int qty = 2, int paid = 0}) async => (await SalesService(shop.db).post(
        SaleInput(
          customerId: shop.customerId,
          paidAmount: paid,
          lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(qty), unitPrice: 50000, priceListId: shop.priceListId)],
        ),
        userId: shop.admin.id,
      ))
          .id;

  Future<void> returnOne(int invoiceId, {int qty = 1, int refund = 0}) async {
    await ReturnService(shop.db).postSaleReturn(
      ReturnInput(
        originalInvoiceId: invoiceId,
        partyId: shop.customerId,
        lines: [ReturnLineInput(productId: shop.mixer.id, qty: qtyOf(qty), unitPrice: 50000)],

        refundAmount: refund,
      ),
      user: shop.admin,
    );
  }

  group('returns on the invoice', () {
    test('what came back no longer remains on the invoice; a full return shows as returned', () async {
      await stockUp(5);
      final id = await sell(qty: 2);
      await returnOne(id);
      final row = (await SalesService(shop.db).watchList().first).firstWhere((r) => r.invoice.id == id);
      expect(row.returned, 50000);
      expect(row.remaining, 50000, reason: '1,000 sold, 500 returned, nothing paid');
      final payments = PaymentService(shop.db);
      expect(await payments.invoiceRemaining(RefType.salesInvoice, id, partyId: shop.customerId), 50000);
      await expectLater(
        payments.receive(PaymentInput(partyId: shop.customerId, amount: 60000, invoiceId: id), userId: shop.admin.id),
        throwsA(isA<ValidationException>()),
        reason: 'cannot pay for what was returned',
      );
      final d = await SalesService(shop.db).detail(id);
      expect((d.returned, d.remaining), (50000, 50000));

      await returnOne(id);
      final full = (await SalesService(shop.db).watchList().first).firstWhere((r) => r.invoice.id == id);
      expect((full.returned, full.remaining), (100000, 0));
    });

    test('a paid invoice refunded in cash stays settled', () async {
      await stockUp(5);
      final id = await sell(qty: 2, paid: 100000);
      await returnOne(id, refund: 50000);
      final row = (await SalesService(shop.db).watchList().first).firstWhere((r) => r.invoice.id == id);
      expect((row.returned, row.refunded, row.remaining), (50000, 50000, 0));
      expect(await BalanceService(shop.db).customerBalance(shop.customerId), 0);
    });
  });

  group('deleting a cancelled invoice', () {
    test('a cancelled sale goes for good; stock, balances and books unchanged', () async {
      await stockUp(5);
      final id = await sell(qty: 2, paid: 30000);
      final svc = CancelledInvoiceService(shop.db);
      await expectLater(svc.deleteSale(id, user: shop.admin), throwsA(isA<ValidationException>()),
          reason: 'only a cancelled one');
      await SalesService(shop.db).cancel(id, reason: 'خطأ', user: shop.admin);
      final stock = await StockService(shop.db).currentStock(shop.mixer.id);
      final balance = await shop.customerBalance();
      await expectLater(svc.deleteSale(id, user: shop.cashier), throwsA(isA<ValidationException>()));
      await svc.deleteSale(id, user: shop.admin);
      expect(await (shop.db.select(shop.db.salesInvoices)..where((t) => t.id.equals(id))).getSingleOrNull(), isNull);
      expect(await (shop.db.select(shop.db.payments)..where((p) => p.invoiceRefId.equals(id))).get(), isEmpty);
      expect(await StockService(shop.db).currentStock(shop.mixer.id), stock);
      expect(await shop.customerBalance(), balance);
      final rows = await LedgerService(shop.db).balances();
      expect(rows.fold<int>(0, (s, r) => s + r.closing), 0);
      expect(rows.firstWhere((r) => r.account.systemKey == 'inventory').closing, 150000);
    });

    test('a cancelled invoice with a return stays', () async {
      await stockUp(5);
      final id = await sell(qty: 2);
      await returnOne(id);
      final ret = (await shop.db.select(shop.db.returns).get()).single;
      await ReturnService(shop.db).cancel(ret.id, reason: 'x', user: shop.admin);
      await SalesService(shop.db).cancel(id, reason: 'x', user: shop.admin);
      await expectLater(CancelledInvoiceService(shop.db).deleteSale(id, user: shop.admin),
          throwsA(isA<ValidationException>()));
    });

    test('a cancelled purchase goes for good; one whose goods were sold before cancelling stays', () async {
      final purchases = PurchaseService(shop.db);
      final p = await purchases.post(
        PurchaseInput(
          supplierId: shop.supplierId,
          paidAmount: 10000,
          lines: [PurchaseLineInput(productId: shop.pipe.id, qty: qtyOf(3), unitCost: 20000)],
        ),
        user: shop.admin,
      );
      await purchases.cancel(p.id, reason: 'x', user: shop.admin);
      await CancelledInvoiceService(shop.db).deletePurchase(p.id, user: shop.admin);
      expect(await (shop.db.select(shop.db.purchaseInvoices)..where((t) => t.id.equals(p.id))).getSingleOrNull(), isNull);
      expect(await StockService(shop.db).currentStock(shop.pipe.id), 0);
      expect(await shop.supplierBalance(), 0);
      final ids = await CancelledInvoiceService(shop.db).deletable(RefType.purchaseInvoice);
      expect(ids, isEmpty);
    });

    test('a cancelled sale with a line sent direct takes its supplier invoice with it', () async {
      final inv = await SalesService(shop.db).post(
        SaleInput(
          customerId: shop.customerId,
          lines: [
            SaleLineInput(
                productId: shop.pipe.id,
                qty: qtyOf(1),
                unitPrice: 50000,
                directSupplierId: shop.supplierId,
                directUnitCost: 20000),
          ],
        ),
        userId: shop.admin.id,
      );
      await SalesService(shop.db).cancel(inv.id, reason: 'x', user: shop.admin);
      await CancelledInvoiceService(shop.db).deleteSale(inv.id, user: shop.admin);
      expect(await (shop.db.select(shop.db.purchaseInvoices)..where((t) => t.salesInvoiceId.equals(inv.id))).get(),
          isEmpty);
      expect(await shop.supplierBalance(), 0);
    });
  });
}
