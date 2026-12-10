import 'package:drift/drift.dart';

import '../auth/auth_service.dart';
import '../db/database.dart';
import '../money.dart';
import 'audit_service.dart';
import 'doc_types.dart';
import 'errors.dart';
import 'ledger_service.dart';


/// Removes a cancelled sale or purchase invoice for good, so it no longer
/// clutters the lists. Only a cancelled invoice, and only when cancelling
/// left nothing behind: its stock moves and its cost-layer uses must add up
/// to zero (so stock and costs stay exactly as they are), no return was
/// made on it, and it did not come from an order. The audit log keeps its
/// number, total and who deleted it.
class CancelledInvoiceService {
  CancelledInvoiceService(this.db);

  final AppDatabase db;

  /// Owner only. Deletes the cancelled sales invoice (and the cancelled
  /// direct-supply purchase invoices made with it).
  Future<void> deleteSale(int invoiceId, {required User user}) {
    return db.transaction(() async {
      if (!user.isAdmin) throw ValidationException('حذف الفواتير الملغاة للمالك فقط');
      final inv = await (db.select(db.salesInvoices)..where((t) => t.id.equals(invoiceId))).getSingleOrNull();
      if (inv == null) throw ValidationException('الفاتورة غير موجودة');
      if (inv.status != DocStatus.cancelled) throw ValidationException('تُحذف الفاتورة الملغاة فقط؛ ألغِها أولاً');
      final fromOrder = await (db.select(db.salesOrderDeliveries)..where((t) => t.invoiceId.equals(invoiceId))).get();
      if (fromOrder.isNotEmpty) {
        throw ValidationException('هذه الفاتورة تسليم من أمر بيع؛ تبقى في سجل الأمر ولا تُحذف');
      }
      await _refuseReturns(ReturnKind.sale, invoiceId, inv.number);
      await _refuseLeftovers(RefType.salesInvoice, invoiceId, inv.number);

      final direct = await (db.select(db.purchaseInvoices)..where((t) => t.salesInvoiceId.equals(invoiceId))).get();
      for (final p in direct) {
        if (p.status != DocStatus.cancelled) {
          throw ValidationException('فاتورة التوريد المباشر ${p.number} المرتبطة بها غير ملغاة');
        }
        await _deletePurchaseRows(p.id);
      }
      await _deletePayments(RefType.salesInvoice, invoiceId);
      await (db.delete(db.stockMovements)
            ..where((m) => m.refType.equals(RefType.salesInvoice) & m.refId.equals(invoiceId)))
          .go();
      await (db.delete(db.layerConsumptions)
            ..where((c) => c.refType.equals(RefType.salesInvoice) & c.refId.equals(invoiceId)))
          .go();
      await (db.delete(db.approvals)..where((a) => a.docType.equals('sales_invoice') & a.docId.equals(invoiceId))).go();
      await (db.delete(db.salesInvoiceItems)..where((t) => t.invoiceId.equals(invoiceId))).go();
      await _deleteLedger('sales_invoice', invoiceId);
      await (db.delete(db.salesInvoices)..where((t) => t.id.equals(invoiceId))).go();
      await AuditService(db).log(
        action: AuditAction.delete,
        entity: 'sales_invoice',
        entityId: invoiceId,
        userId: user.id,
        details: 'حذف فاتورة بيع ملغاة ${inv.number} بقيمة ${formatMoney(inv.total)}',
      );
    });
  }

  /// Owner only. Deletes the cancelled purchase invoice.
  Future<void> deletePurchase(int invoiceId, {required User user}) {
    return db.transaction(() async {
      if (!user.isAdmin) throw ValidationException('حذف الفواتير الملغاة للمالك فقط');
      final inv = await (db.select(db.purchaseInvoices)..where((t) => t.id.equals(invoiceId))).getSingleOrNull();
      if (inv == null) throw ValidationException('الفاتورة غير موجودة');
      if (inv.status != DocStatus.cancelled) throw ValidationException('تُحذف الفاتورة الملغاة فقط؛ ألغِها أولاً');
      if (inv.isDirect) throw ValidationException('فاتورة التوريد المباشر تُحذف مع فاتورة البيع الملغاة المرتبطة بها');
      final fromOrder = await (db.select(db.purchaseOrderReceipts)..where((t) => t.invoiceId.equals(invoiceId))).get();
      if (fromOrder.isNotEmpty) {
        throw ValidationException('هذه الفاتورة استلام من أمر شراء؛ تبقى في سجل الأمر ولا تُحذف');
      }
      await _refuseReturns(ReturnKind.purchase, invoiceId, inv.number);
      await _refuseLeftovers(RefType.purchaseInvoice, invoiceId, inv.number);
      // Cancelling took stock from other purchases: their layers depend on it.
      final tookElsewhere = await (db.select(db.layerConsumptions)
            ..where((c) => c.refType.equals('purchase_cancel') & c.refId.equals(invoiceId)))
          .get();
      final layers = await (db.select(db.costLayers)
            ..where((l) => l.sourceType.equals('purchase') & l.sourceId.equals(invoiceId)))
          .get();
      final used = layers.isEmpty
          ? const <LayerConsumption>[]
          : await (db.select(db.layerConsumptions)..where((c) => c.layerId.isIn(layers.map((l) => l.id)))).get();
      if (tookElsewhere.isNotEmpty || used.isNotEmpty || layers.any((l) => l.qtyRemaining != 0)) {
        throw ValidationException(
            'لا يمكن حذف ${inv.number}: بيع جزء من بضاعتها قبل الإلغاء، فتبقى في السجل لتصح تكلفة المبيعات');
      }
      await _deletePurchaseRows(invoiceId);
      await AuditService(db).log(
        action: AuditAction.delete,
        entity: 'purchase_invoice',
        entityId: invoiceId,
        userId: user.id,
        details: 'حذف فاتورة شراء ملغاة ${inv.number} بقيمة ${formatMoney(inv.total)}',
      );
    });
  }

  /// The cancelled invoices of one kind that can be deleted now, by id.
  Future<List<int>> deletable(String refType) async {
    final ids = refType == RefType.salesInvoice
        ? (await (db.select(db.salesInvoices)..where((t) => t.status.equals(DocStatus.cancelled))).get())
            .map((i) => i.id)
        : (await (db.select(db.purchaseInvoices)
                  ..where((t) => t.status.equals(DocStatus.cancelled) & t.isDirect.equals(false)))
                .get())
            .map((i) => i.id);
    return ids.toList();
  }

  Future<void> _refuseReturns(String kind, int invoiceId, String number) async {
    final returns = await (db.select(db.returns)
          ..where((r) => r.kind.equals(kind) & r.originalInvoiceId.equals(invoiceId)))
        .get();
    if (returns.isNotEmpty) {
      throw ValidationException('على $number مرتجع (${returns.first.number})؛ تبقى الفاتورة في السجل');
    }
  }

  /// Every stock move of the document must cancel out per product and place,
  /// and every cost-layer use per layer.
  Future<void> _refuseLeftovers(String refType, int id, String number) async {
    final moves = await (db.select(db.stockMovements)
          ..where((m) => m.refType.equals(refType) & m.refId.equals(id)))
        .get();
    final net = <(int, int), int>{};
    for (final m in moves) {
      net[(m.productId, m.locationId)] = (net[(m.productId, m.locationId)] ?? 0) + m.qty;
    }
    final uses = await (db.select(db.layerConsumptions)
          ..where((c) => c.refType.equals(refType) & c.refId.equals(id)))
        .get();
    final byLayer = <int, int>{};
    for (final u in uses) {
      byLayer[u.layerId] = (byLayer[u.layerId] ?? 0) + u.qty;
    }
    if (net.values.any((q) => q != 0) || byLayer.values.any((q) => q != 0)) {
      throw ValidationException('لا يمكن حذف $number: حركة مخزونها لم تُعكس بالكامل عند الإلغاء');
    }
  }

  Future<void> _deletePurchaseRows(int invoiceId) async {
    await _deletePayments(RefType.purchaseInvoice, invoiceId);
    await (db.delete(db.stockMovements)
          ..where((m) => m.refType.equals(RefType.purchaseInvoice) & m.refId.equals(invoiceId)))
        .go();
    await (db.delete(db.costLayers)..where((l) => l.sourceType.equals('purchase') & l.sourceId.equals(invoiceId))).go();
    await (db.delete(db.supplierAdvanceAllocations)..where((a) => a.invoiceId.equals(invoiceId))).go();
    await (db.update(db.purchaseRejections)..where((r) => r.invoiceId.equals(invoiceId)))
        .write(const PurchaseRejectionsCompanion(invoiceId: Value(null)));
    // Its extra costs paid to others stay as cancelled expenses, unlinked.
    await (db.update(db.expenses)..where((e) => e.purchaseInvoiceId.equals(invoiceId)))
        .write(const ExpensesCompanion(purchaseInvoiceId: Value(null)));
    await (db.delete(db.approvals)..where((a) => a.docType.equals('purchase_invoice') & a.docId.equals(invoiceId))).go();
    await (db.delete(db.purchaseInvoiceItems)..where((t) => t.invoiceId.equals(invoiceId))).go();
    await _deleteLedger('purchase_invoice', invoiceId);
    await (db.delete(db.purchaseInvoices)..where((t) => t.id.equals(invoiceId))).go();
  }

  /// The payments made on it were cancelled with it; they go too.
  Future<void> _deletePayments(String refType, int invoiceId) async {
    final payments = await (db.select(db.payments)
          ..where((p) => p.invoiceRefType.equals(refType) & p.invoiceRefId.equals(invoiceId)))
        .get();
    if (payments.any((p) => p.status == DocStatus.active)) {
      throw ValidationException('عليها دفعة سارية؛ ألغِ الدفعة أولاً');
    }
    for (final p in payments) {
      await (db.delete(db.cheques)..where((c) => c.paymentId.equals(p.id))).go();
      await _deleteLedger('payment', p.id);
      await (db.delete(db.payments)..where((t) => t.id.equals(p.id))).go();
    }
  }

  Future<void> _deleteLedger(String refType, int refId) async {
    // Bring its entry up to date first: a cancelled document's is void.
    await LedgerService(db).sync(refType, refId);
    final entries = await (db.select(db.journalEntries)
          ..where((e) => e.refType.equals(refType) & e.refId.equals(refId)))
        .get();
    for (final e in entries) {
      if (e.status != 'void') throw ValidationException('قيد الفاتورة ما زال قائماً؛ أعد المحاولة بعد لحظات');
      await (db.delete(db.journalLines)..where((l) => l.entryId.equals(e.id))).go();
      await (db.delete(db.journalEntries)..where((t) => t.id.equals(e.id))).go();
    }
    await (db.delete(db.ledgerQueue)..where((q) => q.refType.equals(refType) & q.refId.equals(refId))).go();
  }
}
