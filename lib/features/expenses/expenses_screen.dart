import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/auth/session.dart';
import '../../core/dates.dart';
import '../../core/db/database.dart';
import '../../core/l10n/strings.dart';
import '../../core/money.dart';
import '../../core/providers.dart';
import '../../core/services/doc_types.dart';
import '../../core/services/expense_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/data_list.dart';
import '../../core/widgets/date_range_bar.dart';
import '../../core/widgets/list_kit.dart';
import '../../core/widgets/feedback.dart';
import '../../core/widgets/number_fields.dart';
import '../payments/payments_screen.dart';
import 'expense_plans_dialog.dart';

/// Admin only (the section is).
class ExpensesScreen extends ConsumerStatefulWidget {
  const ExpensesScreen({super.key});

  @override
  ConsumerState<ExpensesScreen> createState() => _ExpensesScreenState();
}

class _ExpensesScreenState extends ConsumerState<ExpensesScreen> {
  DayRange _range = DayRange.thisMonth();

  @override
  void initState() {
    super.initState();
    // Databases set up before expenses existed get the starting list here.
    ref.read(expenseServiceProvider).seedDefaultCategories();
  }

  /// Deletes one expense for good (entered by mistake).
  Future<void> _delete(ExpenseRow row) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('حذف المصروف'),
        content: Text('حذف «${row.categoryName}» بقيمة ${formatMoney(row.expense.amount)} '
            'بتاريخ ${formatDate(row.expense.date)} نهائياً؟ يختفي من المصروفات والتقارير والحسابات.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.bad),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('حذف نهائي'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await runGuarded(
        context, () => ref.read(expenseServiceProvider).deleteMany([row.expense.id], user: ref.read(currentUserProvider)!));
  }

  Future<void> _cancel(ExpenseRow row) async {
    final reason = await askReason(context, title: Strings.cancelExpense);
    if (reason == null || !mounted) return;
    await runGuarded(
      context,
      () =>
          ref.read(expenseServiceProvider).cancel(row.expense.id, reason: reason, user: ref.read(currentUserProvider)!),
    );
  }

  /// Writes the kept receipt to a temporary file and opens it with Windows.
  Future<void> _openFile(ExpenseRow row) async {
    await runGuarded(context, () async {
      final a = await ref.read(expenseServiceProvider).attachment(row.expense.id);
      if (a == null) return;
      final dir = await Directory.systemTemp.createTemp('erp-expense-');
      final safe = a.fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final file = File('${dir.path}${Platform.pathSeparator}EX-${row.expense.id}-$safe');
      await file.writeAsBytes(a.bytes);
      await Process.run('explorer', [file.path]);
    });
  }

  @override
  Widget build(BuildContext context) {
    final rows = ref.watch(_expensesProvider(_range));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PageHeader(
          title: Strings.expenses,
          icon: Icons.money_off_outlined,
          subtitle: 'مصروفات المحل وبنودها والمصروفات الدورية',
          actions: [
            Badge(
              isLabelVisible: ref.watch(duePlansProvider) > 0,
              label: Text('${ref.watch(duePlansProvider)}'),
              child: OutlinedButton.icon(
                onPressed: () => showExpensePlans(context),
                icon: const Icon(Icons.event_repeat),
                label: const Text('المصروفات المتكررة'),
              ),
            ),
            OutlinedButton.icon(
              onPressed: () => showExpenseImport(context),
              icon: const Icon(Icons.upload_file_outlined),
              label: const Text('استيراد من Excel'),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: AppColors.bad),
              onPressed: () => showDialog<void>(context: context, builder: (_) => const _UndoImportDialog()),
              icon: const Icon(Icons.undo),
              label: const Text('تراجع عن استيراد'),
            ),
            OutlinedButton.icon(
              onPressed: () => showDialog<void>(context: context, builder: (_) => const _CategoriesDialog()),
              icon: const Icon(Icons.list_alt),
              label: const Text(Strings.expenseCategories),
            ),
            FilledButton.icon(
              onPressed: () => showDialog<void>(context: context, builder: (_) => const _ExpenseDialog()),
              icon: const Icon(Icons.add),
              label: const Text(Strings.newExpense),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
          child: DateRangeBar(value: _range, onChanged: (r) => setState(() => _range = r)),
        ),
        Expanded(
          child: rows.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('$e')),
            data: (list) {
              final active = list.where((r) => r.expense.status == DocStatus.active).toList();
              final total = active.fold(0, (s, r) => s + r.expense.amount);
              // The biggest categories of the period.
              final byCategory = <String, int>{};
              for (final r in active) {
                byCategory[r.categoryName] = (byCategory[r.categoryName] ?? 0) + r.expense.amount;
              }
              final top = byCategory.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
              final purchaseCosts = active
                  .where((r) => r.expense.purchaseInvoiceId != null)
                  .fold(0, (s, r) => s + r.expense.amount);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SummaryStrip(
                    items: [
                      SummaryItem(
                        Strings.totalExpenses,
                        formatMoney(total),
                        icon: Icons.money_off_outlined,
                        tone: AppColors.bad,
                      ),
                      SummaryItem('عدد المصروفات', '${active.length}', icon: Icons.numbers),
                      for (final e in top.take(2)) SummaryItem(e.key, formatMoney(e.value), icon: Icons.label_outline),
                      if (purchaseCosts > 0)
                        SummaryItem(
                          'نقل مشتريات (ضمن التكلفة)',
                          formatMoney(purchaseCosts),
                          icon: Icons.local_shipping_outlined,
                        ),
                    ],
                  ),
                  Expanded(
                    child: DataList<ExpenseRow>(
                      rows: list,
                      emptyText: Strings.noExpenses,
                      rowColor: (r) => r.expense.status == DocStatus.cancelled ? AppColors.canvas : null,
                      trailing: (r) => Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (r.hasFile)
                            IconButton(
                              tooltip: 'فتح الإيصال المرفق',
                              icon: const Icon(Icons.attach_file),
                              onPressed: () => _openFile(r),
                            ),
                          if (r.expense.status == DocStatus.active && r.expense.purchaseInvoiceId == null)
                            IconButton(
                              tooltip: Strings.cancelExpense,
                              icon: const Icon(Icons.block),
                              onPressed: () => _cancel(r),
                            ),
                          if (r.expense.purchaseInvoiceId == null)
                            IconButton(
                              tooltip: 'حذف نهائي',
                              icon: const Icon(Icons.delete_outline, color: AppColors.bad),
                              onPressed: () => _delete(r),
                            ),
                        ],
                      ),
                      columns: [
                        DataListColumn(Strings.date, (r) => Text(formatDate(r.expense.date))),
                        DataListColumn(Strings.expenseCategory, flex: 2, (r) => Text(r.categoryName)),
                        DataListColumn(
                          Strings.amount,
                          numeric: true,
                          (r) =>
                              Text(formatMoney(r.expense.amount), style: const TextStyle(fontWeight: FontWeight.w700)),
                        ),
                        DataListColumn(
                          Strings.method,
                          numeric: true,
                          (r) => Text(paymentMethodLabel(r.expense.method)),
                        ),
                        DataListColumn(
                          'المستفيد / الإيصال',
                          flex: 2,
                          (r) => Text(
                            [
                              r.expense.payee,
                              if (r.expense.docNumber != null) 'إيصال ${r.expense.docNumber}',
                            ].whereType<String>().join(' · '),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        DataListColumn(
                          'منها ضريبة',
                          numeric: true,
                          (r) => Text(r.expense.vatAmount == 0 ? '—' : formatMoney(r.expense.vatAmount)),
                        ),
                        DataListColumn(
                          Strings.description,
                          flex: 3,
                          (r) => r.expense.purchaseInvoiceId == null
                              ? Text(r.expense.description ?? '')
                              : InkWell(
                                  onTap: () => context.go('/purchases/${r.expense.purchaseInvoiceId}'),
                                  child: Text(
                                    r.expense.description ?? '',
                                    style: const TextStyle(color: AppColors.brand, fontWeight: FontWeight.w600),
                                  ),
                                ),
                        ),
                        DataListColumn(
                          Strings.status,
                          numeric: true,
                          (r) => r.expense.status == DocStatus.cancelled
                              ? const StatusPill.bad(Strings.cancelled)
                              : const StatusPill.good('ساري'),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ExpenseDialog extends ConsumerStatefulWidget {
  const _ExpenseDialog();

  @override
  ConsumerState<_ExpenseDialog> createState() => _ExpenseDialogState();
}

class _ExpenseDialogState extends ConsumerState<_ExpenseDialog> {
  final _form = GlobalKey<FormState>();
  final _amount = TextEditingController();
  final _description = TextEditingController();
  final _payee = TextEditingController();
  final _vat = TextEditingController();
  final _docNumber = TextEditingController();
  String? _fileName;
  List<int>? _fileBytes;
  int? _categoryId;
  String _method = PaymentMethod.cash;
  DateTime _date = DateTime.now();
  int? _projectId;

  @override
  void dispose() {
    _amount.dispose();
    _description.dispose();
    _payee.dispose();
    _vat.dispose();
    _docNumber.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _date,
      firstDate: DateTime(2000),
      lastDate: DateTime.now(),
    );
    if (picked != null) {
      final now = DateTime.now();
      setState(() => _date = DateTime(picked.year, picked.month, picked.day, now.hour, now.minute));
    }
  }

  Future<void> _attach() async {
    final picked = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['pdf', 'jpg', 'jpeg', 'png', 'webp'],
      withData: true,
    );
    final f = picked?.files.single;
    if (f == null || !mounted) return;
    final bytes = f.bytes ?? (f.path == null ? null : await File(f.path!).readAsBytes());
    if (bytes == null || !mounted) return;
    setState(() {
      _fileName = f.name;
      _fileBytes = bytes;
    });
  }

  Future<void> _save() async {
    if (!_form.currentState!.validate()) return;
    final ok = await runGuarded(context, () async {
      await ref
          .read(expenseServiceProvider)
          .add(
            ExpenseInput(
              categoryId: _categoryId ?? -1,
              amount: moneyOrZero(_amount),
              method: _method,
              date: _date,
              description: _description.text,
              projectId: _projectId,
              payee: _payee.text,
              vatAmount: moneyOrZero(_vat),
              docNumber: _docNumber.text,
              attachmentName: _fileName,
              attachmentBytes: _fileBytes,
            ),
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final categories = ref.watch(_categoriesProvider).valueOrNull ?? const <ExpenseCategory>[];
    return AlertDialog(
      title: const Text(Strings.newExpense),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DropdownButtonFormField<int>(
                  key: ValueKey(categories.length),
                  initialValue: _categoryId,
                  decoration: const InputDecoration(labelText: Strings.expenseCategory),
                  items: [for (final c in categories) DropdownMenuItem(value: c.id, child: Text(c.nameAr))],
                  validator: (v) => v == null ? Strings.required : null,
                  onChanged: (v) => setState(() => _categoryId = v),
                ),
                MoneyField(controller: _amount, label: 'المبلغ الإجمالي (شامل الضريبة إن وجدت)', required: true),
                MoneyField(controller: _vat, label: 'منه ضريبة قيمة مضافة قابلة للاسترداد (اختياري)'),
                TextFormField(
                  controller: _payee,
                  decoration: const InputDecoration(labelText: 'المستفيد (المدفوع له)'),
                ),
                TextFormField(
                  controller: _docNumber,
                  decoration: const InputDecoration(labelText: 'رقم الإيصال / الفاتورة'),
                ),
                const SizedBox(height: 12),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: PaymentMethod.cash, label: Text(Strings.methodCash)),
                    ButtonSegment(value: PaymentMethod.bank, label: Text(Strings.methodBank)),
                  ],
                  selected: {_method},
                  onSelectionChanged: (s) => setState(() => _method = s.single),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(Strings.date),
                  subtitle: Text(formatDate(_date)),
                  trailing: const Icon(Icons.calendar_month),
                  onTap: _pickDate,
                ),
                TextFormField(
                  controller: _description,
                  decoration: const InputDecoration(labelText: Strings.description),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Flexible(
                      child: OutlinedButton.icon(
                        onPressed: _attach,
                        icon: const Icon(Icons.attach_file),
                        label: Text(_fileName == null ? 'إرفاق صورة الإيصال (PDF أو صورة)' : 'تغيير المرفق',
                            overflow: TextOverflow.ellipsis),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_fileName != null) Expanded(child: Text(_fileName!, overflow: TextOverflow.ellipsis)),
                  ],
                ),
                FutureBuilder<List<Project>>(
                  future: ref.read(projectServiceProvider).open(),
                  builder: (context, snap) => (snap.data ?? const []).isEmpty
                      ? const SizedBox()
                      : DropdownButtonFormField<int?>(
                          initialValue: _projectId,
                          decoration: const InputDecoration(labelText: 'على مشروع (اختياري)'),
                          items: [
                            const DropdownMenuItem<int?>(value: null, child: Text('بدون مشروع')),
                            for (final p in snap.data!) DropdownMenuItem<int?>(value: p.id, child: Text(p.name)),
                          ],
                          onChanged: (v) => _projectId = v,
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.cancel)),
        FilledButton(onPressed: _save, child: const Text(Strings.save)),
      ],
    );
  }
}

class _CategoriesDialog extends ConsumerWidget {
  const _CategoriesDialog();

  Future<void> _edit(BuildContext context, WidgetRef ref, [ExpenseCategory? c]) async {
    final controller = TextEditingController(text: c?.nameAr);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: Strings.name),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, controller.text), child: const Text(Strings.save)),
        ],
      ),
    );
    controller.dispose();
    if (name == null || !context.mounted) return;
    await runGuarded(context, () => ref.read(expenseServiceProvider).saveCategory(id: c?.id, name: name));
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final categories = ref.watch(_categoriesProvider).valueOrNull ?? const <ExpenseCategory>[];
    return AlertDialog(
      title: const Text(Strings.expenseCategories),
      content: SizedBox(
        width: 400,
        height: 360,
        child: Column(
          children: [
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton.icon(
                onPressed: () => _edit(context, ref),
                icon: const Icon(Icons.add),
                label: const Text(Strings.add),
              ),
            ),
            Expanded(
              child: ListView(
                children: [
                  for (final c in categories)
                    ListTile(
                      dense: true,
                      title: Text(c.nameAr),
                      trailing: IconButton(
                        tooltip: Strings.edit,
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => _edit(context, ref, c),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.close))],
    );
  }
}

final _expensesProvider = StreamProvider.autoDispose.family<List<ExpenseRow>, DayRange>(
  (ref, range) => ref.watch(expenseServiceProvider).watchList(from: range.from, to: range.to),
);

final _categoriesProvider = StreamProvider.autoDispose<List<ExpenseCategory>>(
  (ref) => ref.watch(expenseServiceProvider).watchCategories(),
);

/// Takes back a wrong Excel import (or any expenses entered together): each
/// group with when it was entered, how many, the total and the days it
/// covers. "حذف المجموعة" deletes them all for good.
class _UndoImportDialog extends ConsumerStatefulWidget {
  const _UndoImportDialog();

  @override
  ConsumerState<_UndoImportDialog> createState() => _UndoImportDialogState();
}

class _UndoImportDialogState extends ConsumerState<_UndoImportDialog> {
  List<ExpenseBatch>? _batches;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final b = await ref.read(expenseServiceProvider).importBatches();
    if (mounted) setState(() => _batches = b);
  }

  Future<void> _undo(ExpenseBatch b) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('حذف مجموعة مصروفات'),
        content: Text('حذف ${b.count} مصروف بإجمالي ${formatMoney(b.total)} '
            '(من ${formatDate(b.firstDay)} إلى ${formatDate(b.lastDay)}) نهائياً؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.bad),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('حذف المجموعة'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final n = await runGuarded(
        context, () => ref.read(expenseServiceProvider).deleteMany(b.ids, user: ref.read(currentUserProvider)!));
    if (n != null && mounted) {
      showToast(context, 'حُذف $n مصروف');
      await _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = _batches;
    return AlertDialog(
      title: const Text('تراجع عن استيراد المصروفات'),
      content: SizedBox(
        width: 620,
        height: 420,
        child: b == null
            ? const Center(child: CircularProgressIndicator())
            : b.isEmpty
                ? const Center(child: Text('لا توجد مجموعات مصروفات أُدخلت معاً'))
                : ListView(children: [
                    const Text('كل استيراد من Excel مجموعة واحدة. اختر المجموعة الخطأ واحذفها كلها مرة واحدة.',
                        style: TextStyle(fontSize: 12, color: AppColors.muted)),
                    const SizedBox(height: 8),
                    for (final x in b)
                      ListTile(
                        leading: const Icon(Icons.table_view_outlined),
                        title: Text('${x.count} مصروف · ${formatMoney(x.total)}'),
                        subtitle: Text('أُدخلت ${formatDateTime(x.enteredAt)} · '
                            'تواريخها من ${formatDate(x.firstDay)} إلى ${formatDate(x.lastDay)}'),
                        trailing: OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(foregroundColor: AppColors.bad),
                          onPressed: () => _undo(x),
                          icon: const Icon(Icons.delete_outline),
                          label: const Text('حذف المجموعة'),
                        ),
                      ),
                  ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.close))],
    );
  }
}
