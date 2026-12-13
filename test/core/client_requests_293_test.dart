import 'package:flutter_test/flutter_test.dart';
import 'package:sanitaryware_erp/core/quantity.dart';
import 'package:sanitaryware_erp/core/services/balance_service.dart';
import 'package:sanitaryware_erp/core/services/errors.dart';
import 'package:sanitaryware_erp/core/services/ledger_service.dart';
import 'package:sanitaryware_erp/core/services/payment_service.dart';
import 'package:sanitaryware_erp/core/services/price_list_service.dart';
import 'package:sanitaryware_erp/core/services/product_service.dart';
import 'package:sanitaryware_erp/core/services/promotion_service.dart';
import 'package:sanitaryware_erp/core/services/purchase_service.dart';
import 'package:sanitaryware_erp/core/services/sales_service.dart';

import '../support/fixture.dart';

/// The client's notes after 2.9.2: a wrong payment fixed with the invoice,
/// rounding up as well as down, products without a price list, invoices
/// with an old date, and discounts for a period and bundles.
void main() {
  late Shop shop;

  setUp(() async => shop = await Shop.open());
  tearDown(() => shop.close());

  Future<void> stock() => PurchaseService(shop.db).post(
        PurchaseInput(
          supplierId: shop.supplierId,
          lines: [
            PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(20), unitCost: 30000),
            PurchaseLineInput(productId: shop.pipe.id, qty: qtyOf(50), unitCost: 2000),
          ],
          paidAmount: 0,
        ),
        user: shop.admin,
      );

  Future<int> ledgerSum() async {
    final rows = await LedgerService(shop.db).balances();
    return rows.fold<int>(0, (s, r) => s + r.closing);
  }

  test('a wrong paid amount is fixed while correcting a purchase invoice (down and up)', () async {
    final purchases = PurchaseService(shop.db);
    final p = await purchases.post(
      PurchaseInput(
        supplierId: shop.supplierId,
        lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(5), unitCost: 30000)],
        paidAmount: 100000,
      ),
      user: shop.admin,
    );
    final lines = [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(5), unitCost: 30000)];
    var fixed = await purchases.correct(p.id, PurchaseInput(supplierId: shop.supplierId, lines: lines),
        reason: 'المدفوع غلط', user: shop.admin, paidAmount: 60000);
    expect(await BalanceService(shop.db).paidOnInvoice(RefType.purchaseInvoice, fixed.id), 60000);
    expect(await shop.supplierBalance(), 150000 - 60000);

    fixed = await purchases.correct(fixed.id, PurchaseInput(supplierId: shop.supplierId, lines: lines),
        reason: 'دفعة ناقصة', user: shop.admin, paidAmount: 80000);
    expect(await BalanceService(shop.db).paidOnInvoice(RefType.purchaseInvoice, fixed.id), 80000);
    expect(await shop.supplierBalance(), 150000 - 80000);
    expect(await ledgerSum(), 0);

    expect(
      () => purchases.correct(fixed.id, PurchaseInput(supplierId: shop.supplierId, lines: lines),
          reason: 'x', user: shop.admin, paidAmount: 200000),
      throwsA(isA<ValidationException>()),
    );
  });

  test('a payment on a sale invoice is corrected in place', () async {
    await stock();
    final sale = await SalesService(shop.db).post(
      SaleInput(
        customerId: shop.customerId,
        lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 50000, priceListId: shop.priceListId)],
        paidAmount: 40000,
      ),
      userId: shop.admin.id,
    );
    final money = PaymentService(shop.db);
    final p = (await money.onInvoice(RefType.salesInvoice, sale.id)).single;
    await money.correct(p.id, amount: 30000, reason: 'غلط', user: shop.admin);
    expect(await shop.customerBalance(), 20000);
  });

  test('what is left is rounded up (0.67 becomes 1.00) or taken off', () async {
    await stock();
    final sales = SalesService(shop.db);
    final sale = await sales.post(
      SaleInput(
        customerId: shop.customerId,
        lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 50000, priceListId: shop.priceListId)],
        paidAmount: 49900,
        discount: 33,
      ),
      userId: shop.admin.id,
    );
    // 499.67 paid 499.00: 0.67 left, rounded up to 1.00.
    await sales.roundUp(sale.id, 33, user: shop.admin);
    final inv = await (shop.db.select(shop.db.salesInvoices)..where((t) => t.id.equals(sale.id))).getSingle();
    expect(inv.total, 50000);
    expect(await shop.customerBalance(), 100);
    final items = await (shop.db.select(shop.db.salesInvoiceItems)..where((t) => t.invoiceId.equals(sale.id))).get();
    expect(items.single.netTotal, 50000);
    expect(await ledgerSum(), 0);

    // Rounded up when saving: a negative discount, never past one step.
    final up = await sales.post(
      SaleInput(
        customerId: shop.customerId,
        lines: [SaleLineInput(productId: shop.pipe.id, qty: qtyOf(1), unitPrice: 3500, priceListId: shop.priceListId)],
        discount: -50,
      ),
      userId: shop.admin.id,
    );
    expect(up.total, 3550);
    expect(
      () => sales.post(
        SaleInput(
          customerId: shop.customerId,
          lines: [SaleLineInput(productId: shop.pipe.id, qty: qtyOf(1), unitPrice: 3500, priceListId: shop.priceListId)],
          discount: -100000,
        ),
        userId: shop.admin.id,
      ),
      throwsA(isA<ValidationException>()),
    );
    expect(await ledgerSum(), 0);
  });

  test('a product no price list prices is sold at the price typed, without an approval', () async {
    final loose = await ProductService(shop.db).create(ProductInput(
      code: 'L1',
      manufacturerCode: 'L1',
      nameAr: 'صنف يدوي',
      brandId: shop.brandId,
      unitId: shop.mixer.unitId,
    ));
    await PurchaseService(shop.db).post(
      PurchaseInput(
        supplierId: shop.supplierId,
        lines: [PurchaseLineInput(productId: loose.id, qty: qtyOf(5), unitCost: 1000)],
      ),
      user: shop.admin,
    );
    final sales = SalesService(shop.db);
    await sales.post(
      SaleInput(
        customerId: shop.customerId,
        lines: [SaleLineInput(productId: loose.id, qty: qtyOf(1), unitPrice: 2500)],
      ),
      userId: shop.cashier.id,
    );
    expect(await sales.lastPrice(loose.id), 2500);

    // A listed product at another price still needs the manager.
    await stock();
    expect(
      () => sales.post(
        SaleInput(
          customerId: shop.customerId,
          lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 40000)],
        ),
        userId: shop.cashier.id,
      ),
      throwsA(isA<ApprovalRequiredException>()),
    );
  });

  test('an old invoice is entered with the list in force today', () async {
    await stock();
    final today = DateTime.now();
    final newList = (await PriceListService(shop.db).createVersion(
      PriceListHeader(
        name: 'قائمة جديدة',
        brandId: shop.brandId,
        listType: 'عام',
        effectiveFrom: DateTime(today.year, today.month, today.day),
      ),
      rows: [PriceRowInput(name: 'خلاط', price: 55000, manufacturerCode: 'M1', productId: shop.mixer.id)],
      user: shop.admin,
    ))
        .id;
    final sale = await SalesService(shop.db).post(
      SaleInput(
        customerId: shop.customerId,
        date: today.subtract(const Duration(days: 40)),
        lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 55000, priceListId: newList)],
      ),
      userId: shop.admin.id,
    );
    expect(sale.total, 55000);
  });

  test('a discount for a period and a bundle apply by themselves, without an approval', () async {
    await stock();
    final promos = PromotionService(shop.db);
    final now = DateTime.now();
    await promos.save(
      PromotionInput(
        name: 'عرض الشهر',
        kind: PromotionKind.discount,
        discountBp: 1000,
        startsOn: now.subtract(const Duration(days: 1)),
        endsOn: now.add(const Duration(days: 10)),
        brandId: shop.brandId,
      ),
      user: shop.admin,
    );
    await promos.save(
      PromotionInput(
        name: 'باكدج',
        kind: PromotionKind.bundle,
        discountBp: 1500,
        startsOn: now.subtract(const Duration(days: 1)),
        endsOn: now.add(const Duration(days: 10)),
        items: [PromotionItemInput(shop.mixer.id), PromotionItemInput(shop.pipe.id, qty: qtyOf(2))],
      ),
      user: shop.admin,
    );
    // The mixer alone: the month's 10%.
    var found = await promos.forInvoice([(shop.mixer.id, qtyOf(1))], now);
    expect(found[shop.mixer.id]!.discountBp, 1000);
    // With two pipes the bundle (15%) is better for both.
    found = await promos.forInvoice([(shop.mixer.id, qtyOf(1)), (shop.pipe.id, qtyOf(2))], now);
    expect(found[shop.mixer.id]!.discountBp, 1500);
    expect(found[shop.pipe.id]!.discountBp, 1500);
    // Out of the period: nothing.
    expect(await promos.forInvoice([(shop.mixer.id, qtyOf(1))], now.add(const Duration(days: 30))), isEmpty);

    // A cashier gives the 10% (past the 5% a cashier may give alone).
    final sale = await SalesService(shop.db).post(
      SaleInput(
        customerId: shop.customerId,
        lines: [
          SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 50000, discount: 5000, priceListId: shop.priceListId),
        ],
      ),
      userId: shop.cashier.id,
    );
    expect(sale.total, 45000);

    // Stopped, the same discount needs the manager again.
    final row = (await promos.list()).firstWhere((r) => r.promotion.kind == PromotionKind.discount);
    await promos.setActive(row.promotion.id, false, user: shop.admin);
    expect(
      () => SalesService(shop.db).post(
        SaleInput(
          customerId: shop.customerId,
          lines: [
            SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 50000, discount: 5000, priceListId: shop.priceListId),
          ],
        ),
        userId: shop.cashier.id,
      ),
      throwsA(isA<ApprovalRequiredException>()),
    );
  });
}
