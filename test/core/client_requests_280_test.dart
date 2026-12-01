import 'package:flutter_test/flutter_test.dart';
import 'package:sanitaryware_erp/core/db/database.dart';
import 'package:sanitaryware_erp/core/quantity.dart';
import 'package:sanitaryware_erp/core/services/errors.dart';
import 'package:sanitaryware_erp/core/services/location_service.dart';
import 'package:sanitaryware_erp/core/services/purchase_service.dart';
import 'package:sanitaryware_erp/core/services/sales_service.dart';
import 'package:sanitaryware_erp/core/services/stock_service.dart';

import '../support/fixture.dart';

/// The client's notes after 2.7.0: invoices on a chosen date, and moving
/// many products between places at once.
void main() {
  late Shop shop;

  setUp(() async => shop = await Shop.open());
  tearDown(() => shop.close());

  Future<PurchaseInvoice> buy(int productId, int count, {DateTime? date}) => PurchaseService(shop.db).post(
        PurchaseInput(
          supplierId: shop.supplierId,
          date: date,
          lines: [PurchaseLineInput(productId: productId, qty: qtyOf(count), unitCost: 30000)],
        ),
        user: shop.admin,
      );

  test('a purchase and a sale on an earlier day carry that day, their stock movements too', () async {
    final day = DateTime(2026, 11, 3, 10, 30);
    final p = await buy(shop.mixer.id, 4, date: day);
    expect(p.date, day);
    final sale = await SalesService(shop.db).post(
      SaleInput(
        customerId: shop.customerId,
        date: DateTime(2026, 11, 5, 12),
        lines: [SaleLineInput(productId: shop.mixer.id, qty: qtyOf(1), unitPrice: 50000, priceListId: shop.priceListId)],
      ),
      userId: shop.admin.id,
    );
    expect(sale.date, DateTime(2026, 11, 5, 12));
    final moves = await (shop.db.select(shop.db.stockMovements)..where((m) => m.productId.equals(shop.mixer.id))).get();
    final dates = moves.map((m) => DateTime(m.date.year, m.date.month, m.date.day)).toSet();
    expect(dates, containsAll([DateTime(2026, 11, 3), DateTime(2026, 11, 5)]));
  });

  group('moving many products', () {
    test('several products move in one step; the place lists what it holds', () async {
      final places = LocationService(shop.db);
      final showroom = await places.create(name: 'معرض 2', kind: LocationKind.showroomDisplay, userId: shop.admin.id);
      await buy(shop.mixer.id, 5);
      await buy(shop.pipe.id, 8);

      final held = await places.stockIn(mainLocationId);
      expect({for (final (p, q) in held) p.id: q}, {shop.mixer.id: qtyOf(5), shop.pipe.id: qtyOf(8)});

      final moved = await places.transferMany(
        fromLocationId: mainLocationId,
        toLocationId: showroom,
        qtyByProduct: {shop.mixer.id: qtyOf(5), shop.pipe.id: qtyOf(3)},
        userId: shop.admin.id,
      );
      expect(moved, 2);
      final stock = StockService(shop.db);
      expect(await stock.currentStock(shop.mixer.id, locationId: showroom), qtyOf(5));
      expect(await stock.currentStock(shop.pipe.id, locationId: showroom), qtyOf(3));
      expect(await stock.currentStock(shop.pipe.id, locationId: mainLocationId), qtyOf(5));
      expect({for (final (p, q) in await places.stockIn(mainLocationId)) p.id: q}, {shop.pipe.id: qtyOf(5)},
          reason: 'a product with nothing left there is no longer listed');
    });

    test('all or nothing: one product short and nothing moves', () async {
      final places = LocationService(shop.db);
      final showroom = await places.create(name: 'معرض 2', userId: shop.admin.id);
      await buy(shop.mixer.id, 5);
      await buy(shop.pipe.id, 2);
      await expectLater(
        places.transferMany(
          fromLocationId: mainLocationId,
          toLocationId: showroom,
          qtyByProduct: {shop.mixer.id: qtyOf(5), shop.pipe.id: qtyOf(3)},
          userId: shop.admin.id,
        ),
        throwsA(isA<ValidationException>().having((e) => e.message, 'message', contains(shop.pipe.nameAr))),
      );
      expect(await StockService(shop.db).currentStock(shop.mixer.id, locationId: showroom), 0);
      await expectLater(
        places.transferMany(fromLocationId: mainLocationId, toLocationId: showroom, qtyByProduct: {}),
        throwsA(isA<ValidationException>()),
      );
    });
  });
}
