import 'package:flutter_test/flutter_test.dart';
import 'package:sanitaryware_erp/core/quantity.dart';
import 'package:sanitaryware_erp/core/services/buying_policy_service.dart';
import 'package:sanitaryware_erp/core/services/errors.dart';
import 'package:sanitaryware_erp/core/services/expense_plan_service.dart';
import 'package:sanitaryware_erp/core/services/expense_service.dart';
import 'package:sanitaryware_erp/core/services/ledger_service.dart';
import 'package:sanitaryware_erp/core/services/party_service.dart';
import 'package:sanitaryware_erp/core/services/purchase_service.dart';
import 'package:sanitaryware_erp/core/services/sales_order_service.dart';

import '../support/fixture.dart';

/// The client's notes after 2.9.1: one purchase invoice after a correction,
/// a wrong expenses import taken back, a customer deleted when only
/// cancelled things are left, and the buying policy set on the list.
void main() {
  late Shop shop;

  setUp(() async => shop = await Shop.open());
  tearDown(() => shop.close());

  test('a corrected purchase leaves one invoice: the replaced copy is deleted', () async {
    final purchases = PurchaseService(shop.db);
    final p = await purchases.post(
      PurchaseInput(
        supplierId: shop.supplierId,
        lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(5), unitCost: 30000)],
      ),
      user: shop.admin,
    );
    final fixed = await purchases.correct(
      p.id,
      PurchaseInput(
        supplierId: shop.supplierId,
        lines: [PurchaseLineInput(productId: shop.mixer.id, qty: qtyOf(4), unitCost: 30000)],
      ),
      reason: 'x',
      user: shop.admin,
    );
    final all = await shop.db.select(shop.db.purchaseInvoices).get();
    expect(all.map((i) => i.id), [fixed.id]);
    expect(fixed.number, p.number);
    expect(await shop.stockOf(shop.mixer), qtyOf(4));
    expect(await shop.supplierBalance(), 120000);
    final rows = await LedgerService(shop.db).balances();
    expect(rows.fold<int>(0, (s, r) => s + r.closing), 0);
  });

  test('a wrong Excel import of expenses is taken back as one group, and the books follow', () async {
    final plans = ExpensePlanService(shop.db);
    final rows = [
      ExpenseImportRow(2, DateTime(2026, 11, 1), 'كهرباء', 120000, 'cash', null),
      ExpenseImportRow(3, DateTime(2026, 11, 2), 'إيجار', 500000, 'cash', null),
      ExpenseImportRow(4, DateTime(2026, 11, 3), 'نظافة', 20000, 'cash', null),
    ];
    expect(await plans.import(rows, user: shop.admin), 3);
    final expenses = ExpenseService(shop.db);
    final batches = await expenses.importBatches();
    expect(batches.first.count, 3);
    expect(batches.first.total, 640000);
    var books = await LedgerService(shop.db).balances();
    expect(books.firstWhere((r) => r.account.systemKey == 'cash').closing, -640000);

    await expenses.deleteMany(batches.first.ids, user: shop.admin);
    expect(await shop.db.select(shop.db.expenses).get(), isEmpty);
    books = await LedgerService(shop.db).balances();
    expect(books.firstWhere((r) => r.account.systemKey == 'cash').closing, 0);
  });

  test('a customer with only a cancelled order (and a quotation) can be deleted', () async {
    final parties = PartyService(shop.db);
    final id = await parties.saveCustomer(const CustomerInput(name: 'عميل للحذف'));
    final orders = SalesOrderService(shop.db);
    final o = await orders.createDraft(
      customerId: id,
      lines: [SoLineInput(productId: shop.mixer.id, qty: qtyOf(1))],
      user: shop.admin,
    );
    await orders.cancel(o, user: shop.admin);
    await orders.createDraft(
      customerId: id,
      lines: [SoLineInput(productId: shop.mixer.id, qty: qtyOf(1))],
      asQuotation: true,
      user: shop.admin,
    );
    expect(await parties.usage(customer: true, id: id), isEmpty, reason: 'nothing live');
    await expectLater(parties.deleteParty(customer: true, id: id, userId: shop.cashier.id),
        throwsA(isA<ValidationException>()), reason: 'the owner clears cancelled documents');
    await parties.deleteParty(customer: true, id: id, userId: shop.admin.id);
    expect(await (shop.db.select(shop.db.customers)..where((t) => t.id.equals(id))).getSingleOrNull(), isNull);
    expect(await (shop.db.select(shop.db.salesOrders)..where((t) => t.customerId.equals(id))).get(), isEmpty);
  });

  test('a customer with a live invoice still cannot be deleted', () async {
    expect(await PartyService(shop.db).usage(customer: true, id: shop.customerId), isEmpty);
    final orders = SalesOrderService(shop.db);
    final o = await orders.createDraft(
      customerId: shop.customerId,
      lines: [SoLineInput(productId: shop.mixer.id, qty: qtyOf(1))],
      user: shop.admin,
    );
    await orders.confirm(o, user: shop.admin);
    expect(await PartyService(shop.db).usage(customer: true, id: shop.customerId), isNotEmpty);
  });

  test('suppliers and discounts are set on the list', () async {
    final buying = BuyingPolicyService(shop.db);
    await buying.add(
      BuyingPolicyInput(supplierId: shop.supplierId, brandId: shop.brandId, priceListId: shop.priceListId, baseDiscountBp: 2500),
      user: shop.admin,
    );
    final forList = (await buying.rows()).where((r) => r.policy.priceListId == shop.priceListId).toList();
    expect(forList.single.policy.baseDiscountBp, 2500);
    final q = (await buying.quotes(shop.mixer.id, supplierId: shop.supplierId)).first;
    expect(q.baseBp, 2500);
  });
}
