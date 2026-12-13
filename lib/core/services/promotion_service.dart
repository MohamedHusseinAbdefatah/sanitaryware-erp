import 'package:drift/drift.dart';

import '../auth/auth_service.dart';
import '../db/database.dart';
import '../quantity.dart';
import 'audit_service.dart';
import 'errors.dart';

abstract final class PromotionKind {
  static const discount = 'discount';
  static const bundle = 'bundle';
}

/// One product a promotion covers; [qty] matters for a bundle only.
class PromotionItemInput {
  const PromotionItemInput(this.productId, {this.qty = qtyScale});
  final int productId;
  final int qty;
}

class PromotionInput {
  const PromotionInput({
    required this.name,
    required this.kind,
    required this.discountBp,
    required this.startsOn,
    required this.endsOn,
    this.brandId,
    this.items = const [],
    this.notes,
  });

  final String name;
  final String kind;
  final int discountBp;
  final DateTime startsOn;
  final DateTime endsOn;
  final int? brandId;
  final List<PromotionItemInput> items;
  final String? notes;
}

class PromotionItemRow {
  const PromotionItemRow(this.item, this.productName, this.productCode);
  final PromotionItem item;
  final String productName;
  final String productCode;
}

class PromotionRow {
  const PromotionRow(this.promotion, this.items, this.brandName);
  final Promotion promotion;
  final List<PromotionItemRow> items;
  final String? brandName;

  /// What it covers, in words.
  String get scope {
    final p = promotion;
    if (p.kind == PromotionKind.bundle) {
      return 'باكدج: ${items.map((i) => '${i.productName} × ${formatQty(i.item.qty)}').join(' + ')}';
    }
    if (items.isNotEmpty) return items.map((i) => i.productName).join('، ');
    if (brandName != null) return 'كل أصناف $brandName';
    return 'كل الأصناف';
  }
}

/// The promotion that applies to one product on an invoice.
class AppliedPromotion {
  const AppliedPromotion(this.promotionId, this.name, this.discountBp);
  final int promotionId;
  final String name;
  final int discountBp;
}

/// Discounts for a period and bundles («العروض»). A sale picks them up by
/// itself: each line gets the best promotion in force on the invoice's day.
class PromotionService {
  PromotionService(this.db);

  final AppDatabase db;

  void _guard(User user) {
    if (!user.isAdmin && !user.can(Perm.catalog)) {
      throw ValidationException('العروض للمدير أو مسؤول الأصناف والأسعار');
    }
  }

  Future<List<PromotionRow>> list() async {
    final promos = await (db.select(db.promotions)
          ..orderBy([(t) => OrderingTerm.desc(t.isActive), (t) => OrderingTerm.desc(t.startsOn)]))
        .get();
    final brands = {for (final b in await db.select(db.brands).get()) b.id: b.name};
    final rows = <PromotionRow>[];
    for (final p in promos) {
      rows.add(PromotionRow(p, await _items(p.id), p.brandId == null ? null : brands[p.brandId]));
    }
    return rows;
  }

  Future<List<PromotionItemRow>> _items(int promotionId) async {
    final q = db.select(db.promotionItems).join([
      innerJoin(db.products, db.products.id.equalsExp(db.promotionItems.productId)),
    ])
      ..where(db.promotionItems.promotionId.equals(promotionId))
      ..orderBy([OrderingTerm.asc(db.promotionItems.id)]);
    return [
      for (final r in await q.get())
        PromotionItemRow(r.readTable(db.promotionItems), r.readTable(db.products).nameAr, r.readTable(db.products).code),
    ];
  }

  /// Adds a promotion, or replaces promotion [id] with [input].
  Future<int> save(PromotionInput input, {int? id, required User user}) {
    return db.transaction(() async {
      _guard(user);
      final name = input.name.trim();
      if (name.isEmpty) throw ValidationException('اكتب اسم العرض');
      if (input.discountBp <= 0 || input.discountBp > 10000) {
        throw ValidationException('نسبة الخصم بين 0 و 100');
      }
      final starts = startOfDay(input.startsOn);
      final ends = startOfDay(input.endsOn);
      if (ends.isBefore(starts)) throw ValidationException('تاريخ النهاية قبل البداية');
      if (input.kind != PromotionKind.discount && input.kind != PromotionKind.bundle) {
        throw ValidationException('نوع العرض غير معروف');
      }
      final ids = input.items.map((i) => i.productId).toSet();
      if (ids.length != input.items.length) throw ValidationException('الصنف مكرر في العرض');
      if (input.kind == PromotionKind.bundle) {
        if (input.items.length < 2) throw ValidationException('الباكدج يحتاج صنفين على الأقل');
        if (input.items.any((i) => i.qty <= 0)) throw ValidationException('كمية كل صنف في الباكدج أكبر من صفر');
      }
      final companion = PromotionsCompanion(
        name: Value(name),
        kind: Value(input.kind),
        discountBp: Value(input.discountBp),
        startsOn: Value(starts),
        endsOn: Value(ends),
        brandId: Value(input.kind == PromotionKind.bundle || input.items.isNotEmpty ? null : input.brandId),
        notes: Value(input.notes?.trim().isEmpty ?? true ? null : input.notes!.trim()),
        updatedAt: Value(DateTime.now()),
      );
      final int promoId;
      if (id == null) {
        promoId = await db.into(db.promotions).insert(companion);
      } else {
        promoId = id;
        await (db.update(db.promotions)..where((t) => t.id.equals(id))).write(companion);
        await (db.delete(db.promotionItems)..where((t) => t.promotionId.equals(id))).go();
      }
      for (final i in input.items) {
        await db.into(db.promotionItems).insert(PromotionItemsCompanion.insert(
              promotionId: promoId,
              productId: i.productId,
              qty: Value(i.qty),
            ));
      }
      await AuditService(db).log(
        action: id == null ? AuditAction.create : AuditAction.update,
        entity: 'promotion',
        entityId: promoId,
        userId: user.id,
        details: '$name ${input.discountBp / 100}%',
      );
      return promoId;
    });
  }

  Future<void> setActive(int id, bool active, {required User user}) async {
    _guard(user);
    await (db.update(db.promotions)..where((t) => t.id.equals(id)))
        .write(PromotionsCompanion(isActive: Value(active), updatedAt: Value(DateTime.now())));
  }

  /// Removes a promotion. Invoices already saved keep their discounts.
  Future<void> delete(int id, {required User user}) {
    return db.transaction(() async {
      _guard(user);
      await (db.delete(db.promotionItems)..where((t) => t.promotionId.equals(id))).go();
      await (db.delete(db.promotions)..where((t) => t.id.equals(id))).go();
      await AuditService(db).log(action: AuditAction.delete, entity: 'promotion', entityId: id, userId: user.id);
    });
  }

  /// The best promotion for each product of an invoice on [date]. [lines]
  /// are (product, qty) pairs; a product may appear on more than one line.
  Future<Map<int, AppliedPromotion>> forInvoice(List<(int, int)> lines, DateTime date) async {
    if (lines.isEmpty) return const {};
    final day = startOfDay(date);
    final promos = await (db.select(db.promotions)
          ..where((t) =>
              t.isActive.equals(true) & t.startsOn.isSmallerOrEqualValue(day) & t.endsOn.isBiggerOrEqualValue(day)))
        .get();
    if (promos.isEmpty) return const {};
    final qtyOf = <int, int>{};
    for (final (product, qty) in lines) {
      qtyOf[product] = (qtyOf[product] ?? 0) + qty;
    }
    final brandOf = {
      for (final p in await (db.select(db.products)..where((t) => t.id.isIn(qtyOf.keys))).get()) p.id: p.brandId,
    };
    final best = <int, AppliedPromotion>{};
    void offer(int product, Promotion p) {
      final current = best[product];
      if (current == null || p.discountBp > current.discountBp) {
        best[product] = AppliedPromotion(p.id, p.name, p.discountBp);
      }
    }

    for (final p in promos) {
      final items = await (db.select(db.promotionItems)..where((t) => t.promotionId.equals(p.id))).get();
      if (p.kind == PromotionKind.bundle) {
        final complete = items.isNotEmpty && items.every((i) => (qtyOf[i.productId] ?? 0) >= i.qty);
        if (complete) {
          for (final i in items) {
            offer(i.productId, p);
          }
        }
        continue;
      }
      for (final product in qtyOf.keys) {
        final covered = items.isNotEmpty
            ? items.any((i) => i.productId == product)
            : p.brandId == null || brandOf[product] == p.brandId;
        if (covered) offer(product, p);
      }
    }
    return best;
  }
}

DateTime startOfDay(DateTime d) => DateTime(d.year, d.month, d.day);
