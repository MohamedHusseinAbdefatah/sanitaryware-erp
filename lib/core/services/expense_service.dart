import 'package:drift/drift.dart';

import '../auth/auth_service.dart';
import '../db/database.dart';
import '../money.dart';
import '../search_text.dart';
import 'audit_service.dart';
import 'doc_types.dart';
import 'errors.dart';
import 'ledger_service.dart';
import 'query_helpers.dart';

class ExpenseInput {
  const ExpenseInput({
    required this.categoryId,
    required this.amount,
    this.method = PaymentMethod.cash,
    this.date,
    this.description,
    this.projectId,
    this.payee,
    this.vatAmount = 0,
    this.docNumber,
    this.attachmentName,
    this.attachmentBytes,
  });

  final int categoryId;
  final int amount;
  final String method;
  final DateTime? date;
  final String? description;

  /// Spent for this project, if any.
  final int? projectId;

  /// Who was paid (a landlord, a carrier, the electricity company).
  final String? payee;

  /// The recoverable input VAT inside [amount]; 0 when there is none.
  final int vatAmount;

  /// The receipt or invoice number.
  final String? docNumber;

  /// A scan or photo of the receipt.
  final String? attachmentName;
  final List<int>? attachmentBytes;
}

class ExpenseRow {
  const ExpenseRow(this.expense, this.categoryName, {this.hasFile = false});
  final Expense expense;
  final String categoryName;

  /// A receipt is kept with it.
  final bool hasFile;
}

/// Shop expenses: rent, transport, salaries, electricity... Admin only.
class ExpenseService {
  ExpenseService(this.db);

  final AppDatabase db;

  Stream<List<ExpenseCategory>> watchCategories() => (db.select(db.expenseCategories)
        ..orderBy([(t) => OrderingTerm(expression: t.nameAr)]))
      .watch();

  /// The plan's starting list; only added when there are none yet.
  Future<void> seedDefaultCategories() async {
    if ((await db.select(db.expenseCategories).get()).isNotEmpty) return;
    for (final name in ['إيجار', 'نقل ومشال', 'مرتبات', 'كهرباء ومياه', 'نثريات']) {
      await db.into(db.expenseCategories).insert(ExpenseCategoriesCompanion.insert(nameAr: name));
    }
  }

  Future<int> saveCategory({int? id, required String name}) async {
    final n = name.trim();
    if (n.isEmpty) throw ValidationException('الاسم مطلوب');
    final others = (await db.select(db.expenseCategories).get()).where((c) => c.id != id);
    if (others.any((c) => foldForSearch(c.nameAr) == foldForSearch(n))) {
      throw ValidationException('البند "$n" موجود من قبل');
    }
    if (id == null) {
      return db.into(db.expenseCategories).insert(ExpenseCategoriesCompanion.insert(nameAr: n));
    }
    await (db.update(db.expenseCategories)..where((t) => t.id.equals(id))).write(
      ExpenseCategoriesCompanion(nameAr: Value(n), updatedAt: Value(DateTime.now())),
    );
    return id;
  }

  /// The largest receipt scan kept with an expense.
  static const maxAttachmentBytes = 10 * 1024 * 1024;

  static String? _clean(String? s) => (s ?? '').trim().isEmpty ? null : s!.trim();

  /// The receipt kept with an expense, if any.
  Future<ExpenseAttachment?> attachment(int expenseId) =>
      (db.select(db.expenseAttachments)..where((t) => t.expenseId.equals(expenseId))).getSingleOrNull();

  Future<Expense> add(ExpenseInput input, {required User user}) {
    return db.transaction(() async {
      if (!user.can(Perm.expenses)) throw ValidationException('المصروفات لصلاحية المحاسبة');
      await refuseSoftClosed(db, input.date ?? DateTime.now(), user.id);
      if (input.amount <= 0) throw ValidationException('المبلغ يجب أن يكون أكبر من صفر');
      if (input.vatAmount < 0 || input.vatAmount >= input.amount) {
        throw ValidationException('الضريبة يجب أن تكون أقل من إجمالي المصروف');
      }
      final bytes = input.attachmentBytes;
      if (bytes != null && bytes.length > maxAttachmentBytes) {
        throw ValidationException('المرفق أكبر من 10 ميجا؛ اختر صورة أو ملفاً أصغر');
      }
      if (input.method != PaymentMethod.cash && input.method != PaymentMethod.bank) {
        throw ArgumentError.value(input.method, 'method');
      }
      final category = await (db.select(db.expenseCategories)..where((t) => t.id.equals(input.categoryId)))
          .getSingleOrNull();
      if (category == null) throw ValidationException('اختر بند المصروف');
      final id = await db.into(db.expenses).insert(ExpensesCompanion.insert(
            date: input.date ?? DateTime.now(),
            categoryId: input.categoryId,
            amount: input.amount,
            method: Value(input.method),
            description: Value((input.description ?? '').trim().isEmpty ? null : input.description!.trim()),
            createdBy: Value(user.id),
            projectId: Value(input.projectId),
            payee: Value(_clean(input.payee)),
            vatAmount: Value(input.vatAmount),
            docNumber: Value(_clean(input.docNumber)),
          ));
      if (bytes != null && bytes.isNotEmpty) {
        await db.into(db.expenseAttachments).insert(ExpenseAttachmentsCompanion.insert(
              expenseId: Value(id),
              fileName: (input.attachmentName ?? 'مرفق').trim(),
              bytes: Uint8List.fromList(bytes),
            ));
      }
      await AuditService(db).log(
        action: AuditAction.create,
        entity: 'expense',
        entityId: id,
        userId: user.id,
        details: '${category.nameAr} ${formatMoney(input.amount)}',
      );
      return (db.select(db.expenses)..where((t) => t.id.equals(id))).getSingle();
    });
  }

  /// Admin only; the expense stays on record as cancelled.
  Future<void> cancel(int expenseId, {required String reason, required User user}) {
    return db.transaction(() async {
      if (!user.can(Perm.expenses)) throw ValidationException('إلغاء المصروفات لصلاحية المحاسبة');
      final e = await (db.select(db.expenses)..where((t) => t.id.equals(expenseId))).getSingle();
      if (e.status == DocStatus.cancelled) throw ValidationException('المصروف ملغى من قبل');
      if (e.purchaseInvoiceId != null) {
        throw ValidationException('هذا المصروف من فاتورة شراء وهو جزء من تكلفة البضاعة؛ يُلغى بإلغاء الفاتورة');
      }
      final note = 'سبب الإلغاء: ${reason.trim()}';
      await (db.update(db.expenses)..where((t) => t.id.equals(expenseId))).write(ExpensesCompanion(
            status: const Value(DocStatus.cancelled),
            description: Value(e.description == null ? note : '${e.description}\n$note'),
            updatedAt: Value(DateTime.now()),
          ));
      await AuditService(db).log(
        action: AuditAction.cancel,
        entity: 'expense',
        entityId: expenseId,
        userId: user.id,
        details: reason.trim(),
      );
    });
  }

  /// Deletes expenses for good (one entered by mistake, or a whole Excel
  /// import): they leave every list, report and the books. Not an expense
  /// that is part of a purchase invoice's cost. Returns how many went.
  Future<int> deleteMany(List<int> ids, {required User user}) {
    return db.transaction(() async {
      if (!user.can(Perm.expenses)) throw ValidationException('حذف المصروفات لصلاحية المحاسبة');
      var n = 0;
      for (final id in ids) {
        final e = await (db.select(db.expenses)..where((t) => t.id.equals(id))).getSingleOrNull();
        if (e == null) continue;
        if (e.purchaseInvoiceId != null) {
          throw ValidationException('مصروف من فاتورة شراء (جزء من تكلفة البضاعة)؛ يُحذف مع الفاتورة');
        }
        await refuseSoftClosed(db, e.date, user.id);
        await (db.delete(db.expenseAttachments)..where((t) => t.expenseId.equals(id))).go();
        await (db.delete(db.expenses)..where((t) => t.id.equals(id))).go();
        // Its entry is voided from nothing, then removed.
        await LedgerService(db).sync('expense', id);
        for (final j in await (db.select(db.journalEntries)
              ..where((x) => x.refType.equals('expense') & x.refId.equals(id)))
            .get()) {
          await (db.delete(db.journalLines)..where((l) => l.entryId.equals(j.id))).go();
          await (db.delete(db.journalEntries)..where((t) => t.id.equals(j.id))).go();
        }
        await (db.delete(db.ledgerQueue)..where((q) => q.refType.equals('expense') & q.refId.equals(id))).go();
        n++;
      }
      await AuditService(db)
          .log(action: AuditAction.delete, entity: 'expense', entityId: 0, userId: user.id, details: 'حذف $n مصروف');
      return n;
    });
  }

  /// Groups of expenses entered together (an Excel import, or several in
  /// the same minute), newest first: when, how many, their total and the
  /// days they cover, and their ids, so a wrong import can be taken back.
  Future<List<ExpenseBatch>> importBatches() async {
    final rows = await db.customSelect(
      '''
      SELECT e.created_at / 60 AS m, COUNT(*) AS n, SUM(e.amount) AS total,
             MIN(e.date) AS first_day, MAX(e.date) AS last_day, MIN(e.created_at) AS at,
             GROUP_CONCAT(e.id) AS ids
      FROM expenses e WHERE e.purchase_invoice_id IS NULL
      GROUP BY e.created_at / 60 HAVING COUNT(*) >= 2
      ORDER BY m DESC
      ''',
      readsFrom: {db.expenses},
    ).get();
    return [
      for (final r in rows)
        ExpenseBatch(
          enteredAt: DateTime.fromMillisecondsSinceEpoch(r.read<int>('at') * 1000),
          count: r.read<int>('n'),
          total: r.read<int>('total'),
          firstDay: DateTime.fromMillisecondsSinceEpoch(r.read<int>('first_day') * 1000),
          lastDay: DateTime.fromMillisecondsSinceEpoch(r.read<int>('last_day') * 1000),
          ids: r.read<String>('ids').split(',').map(int.parse).toList(),
        ),
    ];
  }

  /// Newest first, optionally one category, between two days (inclusive).
  Stream<List<ExpenseRow>> watchList({DateTime? from, DateTime? to, int? categoryId}) {
    return db.customSelect(
      '''
      SELECT e.*, c.name_ar AS category_name,
        EXISTS (SELECT 1 FROM expense_attachments a WHERE a.expense_id = e.id) AS has_file
      FROM expenses e JOIN expense_categories c ON c.id = e.category_id
      WHERE (? IS NULL OR e.date >= ?) AND (? IS NULL OR e.date < ?)
        AND (? IS NULL OR e.category_id = ?)
      ORDER BY e.date DESC, e.id DESC
      ''',
      variables: [
        ...dateRangeVariables(from, to),
        Variable<int>(categoryId),
        Variable<int>(categoryId),
      ],
      readsFrom: {db.expenses, db.expenseCategories, db.expenseAttachments},
    ).watch().map((rows) => [
          for (final r in rows) ExpenseRow(db.expenses.map(r.data), r.read<String>('category_name'), hasFile: r.read<bool>('has_file')),
        ]);
  }
}

/// Expenses entered together (see [ExpenseService.importBatches]).
class ExpenseBatch {
  const ExpenseBatch({
    required this.enteredAt,
    required this.count,
    required this.total,
    required this.firstDay,
    required this.lastDay,
    required this.ids,
  });
  final DateTime enteredAt;
  final int count;
  final int total;
  final DateTime firstDay;
  final DateTime lastDay;
  final List<int> ids;
}
