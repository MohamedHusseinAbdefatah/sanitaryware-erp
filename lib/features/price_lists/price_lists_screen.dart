import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show BooleanExpressionOperators;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_service.dart';
import '../../core/auth/session.dart';
import '../../core/db/database.dart';
import '../../core/error_log.dart';
import '../../core/money.dart';
import '../../core/pdf_import/pdf_reader.dart';
import '../../core/pdf_import/price_table.dart';
import '../../core/pricing_math.dart';
import '../../core/providers.dart';
import '../../core/search_text.dart';
import '../../core/services/buying_policy_service.dart';
import '../../core/services/errors.dart';
import '../../core/services/price_list_import_service.dart';
import '../../core/services/price_list_service.dart';
import '../../core/services/product_service.dart';
import '../../core/services/promotion_service.dart';
import '../../core/dates.dart';
import '../../core/quantity.dart';
import '../../core/services/selling_policy_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/data_list.dart';
import '../../core/widgets/feedback.dart';
import '../../core/widgets/list_kit.dart';
import '../../core/widgets/pickers.dart';
import '../../core/widgets/report_view.dart';
import 'list_buying_dialog.dart';
import 'list_type_field.dart';
import '../products/bulk_category_dialog.dart';

part 'pdf_import_dialog.dart';
part 'selling_discounts_tab.dart';
part 'promotions_tab.dart';

String _date(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

String _percent(int bp) => '${(bp / 100).toStringAsFixed(bp % 100 == 0 ? 0 : 2)}%';

/// Percent text -> basis points; null if not a number from 0 to 100.
int? _bp(String text) {
  final v = double.tryParse(text.trim().replaceAll(',', '.'));
  if (v == null || v < 0 || v > 100) return null;
  return (v * 100).round();
}

final _summariesProvider = StreamProvider.autoDispose<List<PriceListSummary>>(
    (ref) => ref.watch(priceListServiceProvider).watchSummaries());

final _brandsProvider =
    StreamProvider.autoDispose<List<Brand>>((ref) => ref.watch(catalogServiceProvider).watchBrands());

final _listCategoriesProvider = StreamProvider.autoDispose<List<PriceListCategory>>(
    (ref) => ref.watch(priceListServiceProvider).watchCategories());

/// Picks a version's category (فاخر، متوسط، اقتصادي...), with its buying
/// discount shown; the owner can manage the categories from here.
class _ListCategoryField extends ConsumerWidget {
  const _ListCategoryField({required this.value, required this.onChanged});

  final int? value;
  final ValueChanged<int?> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final all = ref.watch(_listCategoriesProvider).valueOrNull ?? const <PriceListCategory>[];
    final shown = all.where((c) => c.isActive || c.id == value).toList();
    final owner = ref.watch(currentUserProvider)?.isAdmin ?? false;
    return Row(children: [
      Expanded(
        child: DropdownButtonFormField<int?>(
          isExpanded: true,
          initialValue: shown.any((c) => c.id == value) ? value : null,
          decoration: const InputDecoration(
            labelText: 'تصنيف القائمة (فاخر، متوسط، اقتصادي...)',
            helperText: 'خصم الشراء المعتاد على القائمة إذا لم يُسجل خصم خاص للمورد',
          ),
          items: [
            const DropdownMenuItem(value: null, child: Text('بدون تصنيف')),
            for (final c in shown)
              DropdownMenuItem(value: c.id, child: Text('${c.name} — خصم ${_percent(c.buyingDiscountBp)}')),
          ],
          onChanged: onChanged,
        ),
      ),
      if (owner)
        IconButton(
          tooltip: 'إدارة التصنيفات',
          onPressed: () => showDialog<void>(context: context, builder: (_) => const _ListCategoriesDialog()),
          icon: const Icon(Icons.tune),
        ),
    ]);
  }
}

/// Owner: the price list categories and their buying discounts.
class _ListCategoriesDialog extends ConsumerWidget {
  const _ListCategoriesDialog();

  Future<void> _edit(BuildContext context, WidgetRef ref, [PriceListCategory? c]) async {
    final name = TextEditingController(text: c?.name ?? '');
    final pct = TextEditingController(text: c == null ? '' : '${c.buyingDiscountBp / 100}');
    final reason = TextEditingController();
    var active = c?.isActive ?? true;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text(c == null ? 'تصنيف جديد' : 'تعديل ${c.name}'),
          content: SizedBox(
            width: 380,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              TextField(controller: name, autofocus: true, decoration: const InputDecoration(labelText: 'الاسم (مثال: فاخر)')),
              const SizedBox(height: 8),
              TextField(controller: pct, decoration: const InputDecoration(labelText: 'خصم الشراء %', suffixText: '%')),
              if (c != null) ...[
                const SizedBox(height: 8),
                TextField(controller: reason, decoration: const InputDecoration(labelText: 'سبب التغيير (اختياري)')),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('مفعل'),
                  value: active,
                  onChanged: (v) => setState(() => active = v),
                ),
              ],
              const SizedBox(height: 8),
              const InfoNote('تغيير الخصم يسري على الفواتير الجديدة فقط؛ الفواتير المحفوظة تبقى بخصمها.'),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
            FilledButton(
              onPressed: () async {
                final bp = _bp(pct.text.trim().isEmpty ? '0' : pct.text);
                if (bp == null) {
                  await showMessage(context, 'الخصم يجب أن يكون رقماً بين 0 و 100');
                  return;
                }
                if (!context.mounted) return;
                final ok = await runGuarded(context, () async {
                  await ref.read(priceListServiceProvider).saveCategory(
                        id: c?.id,
                        name: name.text,
                        buyingDiscountBp: bp,
                        isActive: active,
                        reason: reason.text,
                        user: ref.read(currentUserProvider)!,
                      );
                  return true;
                });
                if (ok == true && context.mounted) Navigator.pop(context, true);
              },
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    name.dispose();
    pct.dispose();
    reason.dispose();
    if (saved == true && context.mounted) showToast(context, 'تم الحفظ');
  }

  Future<void> _delete(BuildContext context, WidgetRef ref, PriceListCategory c) async {
    final sure = await confirmAction(context,
        title: 'حذف التصنيف؟',
        message: 'سيُحذف التصنيف "${c.name}". القوائم والفواتير المحفوظة تحتفظ بما سُجل فيها.',
        confirmLabel: 'حذف',
        destructive: true);
    if (!sure || !context.mounted) return;
    await runGuarded(context, () async {
      await ref.read(priceListServiceProvider).deleteCategory(c.id, user: ref.read(currentUserProvider)!);
      return true;
    });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final all = ref.watch(_listCategoriesProvider).valueOrNull ?? const <PriceListCategory>[];
    return AlertDialog(
      title: const Text('تصنيفات قوائم الأسعار'),
      content: SizedBox(
        width: 520,
        height: 380,
        child: all.isEmpty
            ? const Center(child: Text('لا توجد تصنيفات. أضف مثلاً: فاخر، متوسط، اقتصادي.'))
            : ListView(children: [
                for (final c in all)
                  ListTile(
                    leading: Icon(Icons.label_outline, color: c.isActive ? AppColors.brand : AppColors.muted),
                    title: Text(c.name, style: TextStyle(color: c.isActive ? null : AppColors.muted)),
                    subtitle: Text('خصم الشراء ${_percent(c.buyingDiscountBp)}${c.isActive ? '' : ' · موقوف'}'),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      IconButton(tooltip: 'تعديل', onPressed: () => _edit(context, ref, c), icon: const Icon(Icons.edit_outlined)),
                      IconButton(tooltip: 'حذف', onPressed: () => _delete(context, ref, c), icon: const Icon(Icons.delete_outline)),
                    ]),
                  ),
              ]),
      ),
      actions: [
        FilledButton.icon(onPressed: () => _edit(context, ref), icon: const Icon(Icons.add), label: const Text('تصنيف جديد')),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إغلاق')),
      ],
    );
  }
}

/// Blueprint section 3: price list versions, the review queue, and the buying
/// and selling policies, which are kept apart from one another.
class PriceListsScreen extends StatelessWidget {
  const PriceListsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    Tab tab(IconData icon, String label) => Tab(
          child: Row(mainAxisSize: MainAxisSize.min, children: [Icon(icon, size: 18), const SizedBox(width: 6), Text(label)]),
        );
    return DefaultTabController(
      length: 5,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const PageHeader(title: 'قوائم الأسعار والخصومات', icon: Icons.price_change_outlined, subtitle: 'إصدارات قوائم الموردين، وخصومات الشراء والبيع'),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TabBar(
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              tabs: [
                tab(Icons.price_change_outlined, 'قوائم الأسعار'),
                tab(Icons.fact_check_outlined, 'قيد المراجعة'),
                tab(Icons.shopping_cart_outlined, 'سياسات الشراء'),
                tab(Icons.discount_outlined, 'خصومات البيع'),
                tab(Icons.local_offer_outlined, 'العروض والباكدجات'),
              ],
            ),
          ),
          const Divider(height: 1),
          const Expanded(
            child: TabBarView(children: [
              _VersionsTab(),
              _ReviewTab(),
              _BuyingTab(),
              _SellingDiscountsTab(),
              _PromotionsTab(),
            ]),
          ),
        ],
      ),
    );
  }
}

enum _ListShow { all, inForce, review, historical, inactive, withdrawn }

/// Where a version stands today, with a colour and an icon so it is told at
/// a glance and never by colour alone.
(String, Color, Color, IconData) _stateOf(PriceList l) {
  if (l.status == PriceListStatus.withdrawn) return ('مسحوبة', AppColors.bad, AppColors.badBg, Icons.block);
  if (l.status == PriceListStatus.inactive) {
    return ('موقوفة', AppColors.neutral, AppColors.neutralBg, Icons.pause_circle_outline);
  }
  if (l.status == PriceListStatus.pendingReview) {
    return ('قيد المراجعة', AppColors.warn, AppColors.warnBg, Icons.rate_review_outlined);
  }
  if (PriceListService.inForce(l, DateTime.now())) return ('سارية', AppColors.good, AppColors.goodBg, Icons.check_circle);
  if (l.effectiveFrom.isAfter(DateTime.now())) return ('تبدأ لاحقاً', AppColors.info, AppColors.infoBg, Icons.schedule);
  return ('تاريخية', AppColors.muted, AppColors.canvas, Icons.history);
}

class _VersionsTab extends ConsumerStatefulWidget {
  const _VersionsTab();

  @override
  ConsumerState<_VersionsTab> createState() => _VersionsTabState();
}

class _VersionsTabState extends ConsumerState<_VersionsTab> {
  _ListShow _show = _ListShow.all;
  String _search = '';
  int? _brand;
  int? _year;
  String? _type;
  int? _category;

  /// Deletes every withdrawn list: for good when no document used it, else
  /// out of every screen and kept only for those documents.
  Future<void> _removeWithdrawn(int count) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('حذف القوائم المسحوبة ($count)'),
        content: const SizedBox(
          width: 460,
          child: Text('تُحذف كل القوائم المسحوبة من الشاشة. القائمة غير المستخدمة تُحذف نهائياً، '
              'والمستخدمة في فواتير أو أوامر تبقى محفوظة داخلياً لها فقط دون أن يتغير شيء فيها.\n'
              'الأصناف التي جاءت منها فقط ولم تُستخدم تُحذف معها.'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: AppColors.bad),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_sweep_outlined),
            label: const Text('حذف الكل'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final n = await runGuarded(
        context, () => ref.read(priceListServiceProvider).removeWithdrawn(user: ref.read(currentUserProvider)!));
    if (n != null && mounted) showToast(context, 'حُذفت $n قائمة مسحوبة');
  }

  bool _pass(PriceListSummary s, _ListShow f) {
    final state = _stateOf(s.list).$1;
    return switch (f) {
      _ListShow.all => true,
      _ListShow.inForce => state == 'سارية',
      _ListShow.review => s.review > 0 || state == 'قيد المراجعة',
      _ListShow.historical => state == 'تاريخية',
      _ListShow.inactive => state == 'موقوفة',
      _ListShow.withdrawn => state == 'مسحوبة',
    };
  }

  /// The years a version was in force (from its start to its end or today).
  static Set<int> _years(PriceList l) {
    final end = (l.effectiveTo ?? DateTime.now()).year;
    return {for (var y = l.effectiveFrom.year; y <= end && y <= l.effectiveFrom.year + 30; y++) y};
  }

  @override
  Widget build(BuildContext context) {
    final lists = ref.watch(_summariesProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SearchBox(hint: 'بحث باسم القائمة أو الماركة', width: 240, onChanged: (v) => setState(() => _search = v)),
              FilledButton.icon(
                onPressed: () => showDialog<void>(context: context, builder: (_) => const _ImportDialog()),
                icon: const Icon(Icons.upload_file_outlined),
                label: const Text('استيراد قائمة كاملة'),
              ),
              FilledButton.tonalIcon(
                onPressed: () => showDialog<void>(context: context, builder: (_) => const _PdfImportDialog()),
                icon: const Icon(Icons.picture_as_pdf_outlined),
                label: const Text('استيراد من PDF'),
              ),
              OutlinedButton.icon(
                onPressed: () => showDialog<void>(context: context, builder: (_) => const _EntryDialog()),
                icon: const Icon(Icons.edit_note),
                label: const Text('إدخال صنف أو مجموعة أصناف'),
              ),
              if (ref.watch(currentUserProvider)?.isAdmin ?? false)
                OutlinedButton.icon(
                  onPressed: () => showDialog<void>(context: context, builder: (_) => const _ListCategoriesDialog()),
                  icon: const Icon(Icons.label_outline),
                  label: const Text('تصنيفات القوائم'),
                ),
              OutlinedButton.icon(
                onPressed: () => saveExcelFile(
                  context,
                  ref.read(priceListImportServiceProvider).template(),
                  'نموذج قائمة أسعار',
                ),
                icon: const Icon(Icons.download_outlined),
                label: const Text('تحميل النموذج'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Expanded(
          child: lists.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('$e')),
            data: (all) {
              final q = _search.trim();
              final brands = {for (final s in all) if (s.list.brandId != null) s.list.brandId!: s.brandName ?? ''};
              final years = {for (final s in all) ..._years(s.list)}.toList()..sort((a, b) => b - a);
              final types = {for (final s in all) s.list.listType}.toList()..sort();
              final base = all.where((s) =>
                  matchesSearch(q, [s.list.name, s.brandName, s.list.listType, s.list.sourceFile, 'PL-${s.list.id}']) &&
                  (_brand == null || s.list.brandId == _brand) &&
                  (_type == null || s.list.listType == _type) &&
                  (_category == null || s.list.categoryId == _category) &&
                  (_year == null || _years(s.list).contains(_year)));
              final rows = base.where((s) => _pass(s, _show)).toList();
              final live = all.where((s) => _stateOf(s.list).$1 == 'سارية');
              return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SummaryStrip(items: [
                  SummaryItem('قوائم سارية', '${live.length}', icon: Icons.verified_outlined, tone: AppColors.good),
                  SummaryItem('ماركات مغطاة', '${live.map((s) => s.list.brandId).toSet().length}', icon: Icons.sell_outlined),
                  SummaryItem('أصناف بأسعار سارية', '${live.fold(0, (t, s) => t + s.matched)}',
                      icon: Icons.inventory_2_outlined),
                  SummaryItem('صفوف تنتظر المراجعة', '${all.fold(0, (t, s) => t + s.review)}',
                      icon: Icons.fact_check_outlined, tone: all.any((s) => s.review > 0) ? AppColors.warn : null),
                ]),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                  child: Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                    _FilterDrop<int>(
                      label: 'الماركة',
                      value: _brand,
                      items: [for (final e in brands.entries) (e.key, e.value)],
                      onChanged: (v) => setState(() => _brand = v),
                    ),
                    _FilterDrop<String>(
                      label: 'نوع القائمة',
                      value: _type,
                      items: [for (final t in types) (t, t)],
                      onChanged: (v) => setState(() => _type = v),
                    ),
                    _FilterDrop<int>(
                      label: 'التصنيف',
                      value: _category,
                      items: [
                        for (final c in ref.watch(_listCategoriesProvider).valueOrNull ?? const <PriceListCategory>[])
                          (c.id, c.name),
                      ],
                      onChanged: (v) => setState(() => _category = v),
                    ),
                    _FilterDrop<int>(
                      label: 'سنة السريان',
                      value: _year,
                      items: [for (final y in years) (y, '$y')],
                      onChanged: (v) => setState(() => _year = v),
                    ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 10),
                  child: Wrap(spacing: 8, runSpacing: 6, children: [
                    for (final (f, label) in const [
                      (_ListShow.all, 'الكل'),
                      (_ListShow.inForce, 'سارية'),
                      (_ListShow.historical, 'تاريخية'),
                      (_ListShow.review, 'تحتاج مراجعة'),
                      (_ListShow.inactive, 'موقوفة'),
                      (_ListShow.withdrawn, 'مسحوبة'),
                    ])
                      ChoiceChip(
                        showCheckmark: false,
                        label: Text('$label  ${base.where((s) => _pass(s, f)).length}'),
                        selected: _show == f,
                        onSelected: (_) => setState(() => _show = f),
                      ),
                    // Clears every withdrawn list at once.
                    if (base.any((s) => s.list.status == PriceListStatus.withdrawn))
                      OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.bad,
                          side: BorderSide(color: AppColors.bad.withValues(alpha: 0.5)),
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => _removeWithdrawn(
                            base.where((s) => s.list.status == PriceListStatus.withdrawn).length),
                        icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                        label: Text(
                            'حذف القوائم المسحوبة (${base.where((s) => s.list.status == PriceListStatus.withdrawn).length})'),
                      ),
                  ]),
                ),
                Expanded(
                  child: rows.isEmpty
                      ? const Center(
                          child: Text('لا توجد قوائم أسعار هنا. استورد قائمة كاملة أو أدخل صنفاً.',
                              style: TextStyle(color: AppColors.muted)))
                      : ListView.separated(
                          padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                          itemCount: rows.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 10),
                          itemBuilder: (context, i) => _VersionCard(summary: rows[i]),
                        ),
                ),
              ]);
            },
          ),
        ),
      ],
    );
  }
}

/// A small "all / one of these" dropdown for the filters row.
class _FilterDrop<T> extends StatelessWidget {
  const _FilterDrop({required this.label, required this.value, required this.items, required this.onChanged});

  final String label;
  final T? value;
  final List<(T, String)> items;
  final ValueChanged<T?> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 190,
      child: DropdownButtonFormField<T?>(
        isExpanded: true,
        initialValue: items.any((i) => i.$1 == value) ? value : null,
        decoration: InputDecoration(labelText: label, isDense: true),
        items: [
          const DropdownMenuItem(value: null, child: Text('الكل')),
          for (final (v, text) in items) DropdownMenuItem(value: v, child: Text(text, overflow: TextOverflow.ellipsis)),
        ],
        onChanged: onChanged,
      ),
    );
  }
}

class _VersionCard extends ConsumerWidget {
  const _VersionCard({required this.summary});

  final PriceListSummary summary;

  Future<void> _setVat(BuildContext context) =>
      showDialog<void>(context: context, builder: (_) => _VatDialog(list: summary.list));

  /// At go-live: stock entered before this list was loaded came in at this list.
  Future<void> _assignStock(BuildContext context, WidgetRef ref) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('المخزون غير المحدد'),
        content: const Text('هل دخل كل المخزون غير المحدد لأصناف هذه القائمة بأسعارها؟ سيُسجل ذلك في سجل العمليات.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('نعم')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    final n = await runGuarded(
      context,
      () => ref
          .read(stockPriceServiceProvider)
          .assignAllUnknownFrom(summary.list.id, user: ref.read(currentUserProvider)!),
    );
    if (n != null && context.mounted) showToast(context, 'تم تحديد القائمة لعدد $n صنف');
  }

  /// Deletes a list entered by mistake: for good when no document used it,
  /// else withdrawn and kept for those documents. Products only it brought
  /// in, never used, go with it; the version before it is in force again.
  Future<void> _remove(BuildContext context, WidgetRef ref) async {
    final service = ref.read(priceListServiceProvider);
    final used = await service.usage(summary.list.id);
    if (!context.mounted) return;
    final l = summary.list;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('حذف القائمة ${l.name}'),
        content: SizedBox(
          width: 460,
          child: Text(used.isEmpty
              ? 'لم تُستخدم هذه القائمة في أي مستند، فتُحذف نهائياً مع صفوفها وخصوماتها.\n'
                  'الأصناف التي جاءت منها فقط ولم تُستخدم تُحذف معها، والإصدار السابق من نفس النوع يعود سارياً.'
              : 'هذه القائمة مستخدمة في: $used.\n'
                  'تُحذف من شاشة القوائم وكل الاختيارات، وتبقى محفوظة داخلياً لهذه المستندات فقط '
                  '(كل سطر فيها محفوظ بسعره وخصمه، فلا يتغير شيء في الفواتير أو الأرصدة).\n'
                  'الأصناف التي جاءت منها فقط ولم تُستخدم تُحذف، والإصدار السابق من نفس النوع يعود سارياً.'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton.icon(
            style: FilledButton.styleFrom(backgroundColor: AppColors.bad),
            onPressed: () => Navigator.pop(context, true),
            icon: const Icon(Icons.delete_outline),
            label: Text(used.isEmpty ? 'حذف نهائي' : 'حذف القائمة'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    final r = await runGuarded(context, () => service.remove(l.id, user: ref.read(currentUserProvider)!));
    if (r == null || !context.mounted) return;
    showToast(
      context,
      [
        r.keptForDocuments ? 'حُذفت القائمة (محفوظة داخلياً للمستندات التي استخدمتها)' : 'حُذفت القائمة',
        if (r.productsDeleted > 0) 'وحُذف ${r.productsDeleted} صنف جاء منها',
        if (r.productsKept > 0) 'وبقي ${r.productsKept} صنف مستخدم أو في قائمة أخرى',
        if (r.restoredVersion != null) 'وعاد الإصدار V${r.restoredVersion} سارياً',
      ].join('، '),
    );
  }

  /// Owner only: no new document is priced from a switched-off list; every
  /// document that used it keeps it.
  Future<void> _setActive(BuildContext context, WidgetRef ref, bool active) async {
    final reason = await askReason(context,
        title: active ? 'تفعيل القائمة' : 'إيقاف القائمة (لا تُستخدم في فواتير أو أوامر جديدة، وتبقى في السجل)');
    if (reason == null || !context.mounted) return;
    final ok = await runGuarded(context, () async {
      await ref
          .read(priceListServiceProvider)
          .setActive(summary.list.id, active, reason: reason, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true && context.mounted) showToast(context, active ? 'تم تفعيل القائمة' : 'تم إيقاف القائمة');
  }

  Future<void> _setCategory(BuildContext context, WidgetRef ref) async {
    int? picked = summary.list.categoryId;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('تصنيف القائمة'),
        content: SizedBox(
          width: 420,
          child: _ListCategoryField(value: picked, onChanged: (v) => picked = v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    await runGuarded(context, () async {
      await ref
          .read(priceListServiceProvider)
          .setListCategory(summary.list.id, picked, user: ref.read(currentUserProvider)!);
      return true;
    });
  }

  /// The list's category (فاخر...) is the list's own; this gives the list's
  /// products a product category, the one the Products screen shows.
  Future<void> _categorizeItems(BuildContext context, WidgetRef ref) async {
    final db = ref.read(databaseProvider);
    final ids = (await (db.select(db.priceListItems)
              ..where((t) => t.priceListId.equals(summary.list.id) & t.productId.isNotNull()))
            .get())
        .map((i) => i.productId!)
        .toSet()
        .toList();
    if (!context.mounted) return;
    if (ids.isEmpty) {
      await showMessage(context, 'لا توجد أصناف مربوطة بهذه القائمة بعد');
      return;
    }
    final changed = await showBulkCategory(context, ids);
    if (changed != null && context.mounted) showToast(context, 'صُنّف $changed صنف من ${ids.length}');
  }

  /// Opens the PDF this version was read from, kept beside the database.
  Future<void> _openSource(BuildContext context, File pdf) async {
    if (!await pdf.exists()) {
      if (context.mounted) await showMessage(context, 'لم يعد ملف المصدر موجوداً في مجلد البيانات');
      return;
    }
    await Process.run('explorer', [pdf.path]);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = summary.list;
    final pdf = (l.sourceFile ?? '').toLowerCase().endsWith('.pdf')
        ? _sourcePdf(ref.read(databaseFileProvider), l.id)
        : null;
    final period = 'من ${_date(l.effectiveFrom)}${l.effectiveTo == null ? ' (مفتوحة)' : ' إلى ${_date(l.effectiveTo!)}'}';
    final (stateText, stateColor, stateBg, stateIcon) = _stateOf(l);
    final total = summary.matched + summary.review;
    final owner = ref.watch(currentUserProvider)?.isAdmin ?? false;
    final category = (ref.watch(_listCategoriesProvider).valueOrNull ?? const <PriceListCategory>[])
        .where((c) => c.id == l.categoryId)
        .firstOrNull;
    return TapCard(
      onTap: () => showDialog<void>(context: context, builder: (_) => _ItemsDialog(summary: summary)),
      child: Row(children: [
        // The list's state, as a coloured edge down the card.
        Container(
          width: 4,
          height: 64,
          decoration: BoxDecoration(color: stateColor.withValues(alpha: .7), borderRadius: BorderRadius.circular(2)),
        ),
        const SizedBox(width: 12),
        NameAvatar(summary.brandName ?? l.name, size: 46),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Wrap(spacing: 8, runSpacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
              Text(l.name, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
              StatusPill(stateText, color: stateColor, background: stateBg, icon: stateIcon),
              StatusPill.neutral('${summary.brandName ?? 'بدون ماركة'} · ${l.listType} · V${l.versionNo}',
                  icon: Icons.sell_outlined),
              if (category != null)
                StatusPill('${category.name} · خصم ${_percent(category.buyingDiscountBp)}',
                    color: AppColors.brand, background: AppColors.brandSoft, icon: Icons.category_outlined),
              l.vatStatus == VatStatus.unverified || l.vatRateBp == null
                  ? StatusPill.warn('الضريبة غير متحقق منها')
                  : StatusPill.good('${VatStatus.label(l.vatStatus)} ${_percent(l.vatRateBp!)}'),
              // The list's suppliers and their discounts: set here, on the list.
              if (ref.watch(currentUserProvider)?.can(Perm.purchase) ?? false)
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 10)),
                  onPressed: () => showListBuying(context, l, label: '${l.listType} V${l.versionNo}'),
                  icon: const Icon(Icons.local_offer_outlined, size: 16),
                  label: const Text('سياسة الشراء (الموردون وخصوماتهم)', style: TextStyle(fontSize: 12.5)),
                ),
            ]),
            const SizedBox(height: 4),
            Text(
              'PL-${l.id} · سارية $period · ${l.currency} · سُجلت في البرنامج ${_date(l.importDate)}'
              '${l.sourceFile == null ? '' : ' · المصدر: ${l.sourceFile}'}'
              '${l.sourcePages == null ? '' : ' صفحات ${l.sourcePages}'}',
              style: const TextStyle(fontSize: 12, color: AppColors.muted),
            ),
            const SizedBox(height: 8),
            Row(children: [
              SizedBox(
                width: 220,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: total == 0 ? 0 : summary.matched / total,
                    minHeight: 7,
                    backgroundColor: AppColors.warnBg,
                    color: AppColors.good,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Text('${l.rowCount} صف · مربوط بأصناف ${summary.matched}'
                  '${summary.review == 0 ? '' : ' · ينتظر المراجعة ${summary.review}'}',
                  style: const TextStyle(fontSize: 12.5)),
            ]),
          ]),
        ),
        PopupMenuButton<void Function()>(
          onSelected: (a) => a(),
          itemBuilder: (_) => [
            if (l.status == PriceListStatus.pendingReview)
              PopupMenuItem(
                value: () => showDialog<void>(context: context, builder: (_) => _ApprovePendingDialog(list: l)),
                child: const Text('مراجعة واعتماد'),
              ),
            if (pdf != null)
              PopupMenuItem(value: () => _openSource(context, pdf), child: const Text('فتح ملف المصدر')),
            PopupMenuItem(value: () => _setVat(context), child: const Text('تسجيل الضريبة بعد التحقق')),
            PopupMenuItem(
                value: () => _setCategory(context, ref), child: const Text('تغيير تصنيف القائمة (فاخر، متوسط...)')),
            if (ref.watch(currentUserProvider)?.can(Perm.catalog) ?? false)
              PopupMenuItem(
                  value: () => _categorizeItems(context, ref), child: const Text('تصنيف أصناف هذه القائمة في الأصناف')),
            PopupMenuItem(value: () => _assignStock(context, ref), child: const Text('المخزون غير المحدد من هذه القائمة')),
            if (owner && l.status == PriceListStatus.active)
              PopupMenuItem(
                value: () => _setActive(context, ref, false),
                child: const ListTile(
                    dense: true, leading: Icon(Icons.pause_circle_outline), title: Text('إيقاف القائمة')),
              ),
            if (owner && l.status == PriceListStatus.inactive)
              PopupMenuItem(
                value: () => _setActive(context, ref, true),
                child: const ListTile(
                    dense: true, leading: Icon(Icons.play_circle_outline), title: Text('تفعيل القائمة')),
              ),
            PopupMenuItem(
              value: () => _remove(context, ref),
              child: const ListTile(
                  dense: true,
                  leading: Icon(Icons.delete_outline, color: AppColors.bad),
                  title: Text('حذف القائمة', style: TextStyle(color: AppColors.bad))),
            ),
          ],
        ),
        // In plain sight on every list, a withdrawn one too: delete it.
        Tooltip(
          message: 'حذف القائمة',
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: AppColors.bad,
              side: BorderSide(color: AppColors.bad.withValues(alpha: 0.5)),
              visualDensity: VisualDensity.compact,
            ),
            onPressed: () => _remove(context, ref),
            icon: const Icon(Icons.delete_outline, size: 18),
            label: const Text('حذف'),
          ),
        ),
      ]),
    );
  }
}

Future<String?> _askText(BuildContext context, String title, String label) async {
  final c = TextEditingController();
  final v = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(controller: c, autofocus: true, decoration: InputDecoration(labelText: label)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(
          onPressed: () {
            if (c.text.trim().isNotEmpty) Navigator.pop(context, c.text.trim());
          },
          child: const Text('حفظ'),
        ),
      ],
    ),
  );
  c.dispose();
  return v;
}

class _ItemsDialog extends ConsumerStatefulWidget {
  const _ItemsDialog({required this.summary});

  final PriceListSummary summary;

  @override
  ConsumerState<_ItemsDialog> createState() => _ItemsDialogState();
}

class _ItemsDialogState extends ConsumerState<_ItemsDialog> {
  late final Future<List<PriceListItem>> _items = ref.read(priceListServiceProvider).items(widget.summary.list.id);
  String _search = '';
  bool _withModelOnly = false;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final l = widget.summary.list;
    return AlertDialog(
      title: Text('PL-${l.id} — ${l.listType} V${l.versionNo}'),
      content: SizedBox(
        width: size.width * 0.8,
        height: size.height * 0.7,
        child: FutureBuilder<List<PriceListItem>>(
          future: _items,
          builder: (context, snap) {
            if (!snap.hasData) return const Center(child: CircularProgressIndicator());
            final all = snap.data!;
            final hasModels = all.any((i) => (i.modelNo ?? '').isNotEmpty);
            final items = all
                .where((i) => !_withModelOnly || (i.modelNo ?? '').isNotEmpty)
                .where((i) => matchesSearch(_search, [i.manufacturerCode, i.modelNo, i.name, i.variant]))
                .toList();
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Wrap(spacing: 12, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                SearchBox(
                  hint: 'بحث بالكود أو رقم الموديل أو الاسم',
                  width: 300,
                  onChanged: (v) => setState(() => _search = v),
                ),
                if (hasModels)
                  FilterChip(
                    label: const Text('بها رقم موديل فقط'),
                    selected: _withModelOnly,
                    onSelected: (v) => setState(() => _withModelOnly = v),
                  ),
                Text('${items.length} من ${all.length} صف', style: const TextStyle(color: AppColors.muted)),
              ]),
              const SizedBox(height: 8),
              Expanded(
                child: SingleChildScrollView(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: DataTable(
                        columnSpacing: 16,
                        headingRowHeight: 36,
                        dataRowMinHeight: 32,
                        columns: const [
                          DataColumn(label: Text('كود الشركة')),
                          DataColumn(label: Text('رقم الموديل')),
                          DataColumn(label: Text('الاسم')),
                          DataColumn(label: Text('اللون')),
                          DataColumn(label: Text('السعر'), numeric: true),
                          DataColumn(label: Text('الكرتونة'), numeric: true),
                          DataColumn(label: Text('الحالة')),
                        ],
                        rows: [
                          for (final i in items.take(1500))
                            DataRow(cells: [
                              DataCell(Text(i.manufacturerCode)),
                              DataCell(Text(i.modelNo ?? '')),
                              DataCell(Text(i.name)),
                              DataCell(Text(i.variant ?? '')),
                              DataCell(Text(i.price == null ? '—' : formatMoney(i.price!))),
                              DataCell(Text(i.packSize == null ? '' : '${i.packSize}')),
                              DataCell(Text(switch (i.status) {
                                PriceRowStatus.review => 'مراجعة: ${i.reviewReason ?? ''}',
                                PriceRowStatus.skipped => 'مستبعد: ${i.reviewReason ?? ''}',
                                _ => 'معتمد',
                              })),
                            ]),
                        ],
                      ),
                    ),
                  ),
              ),
            ]);
          },
        ),
      ),
      actions: [FilledButton(onPressed: () => Navigator.pop(context), child: const Text('إغلاق'))],
    );
  }
}

/// VAT status and rate fields, used wherever a list's VAT is recorded.
class _VatFields extends StatelessWidget {
  const _VatFields({required this.status, required this.rate, required this.onStatus});

  final String status;
  final TextEditingController rate;
  final ValueChanged<String> onStatus;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: DropdownButtonFormField<String>(
            isExpanded: true,
            initialValue: status,
            decoration: const InputDecoration(labelText: 'حالة الضريبة حسب المصدر'),
            items: [
              for (final s in VatStatus.all) DropdownMenuItem(value: s, child: Text(VatStatus.label(s))),
            ],
            onChanged: (v) => onStatus(v ?? VatStatus.unverified),
          ),
        ),
        const SizedBox(width: 12),
        SizedBox(
          width: 130,
          child: TextField(
            controller: rate,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            decoration: const InputDecoration(labelText: 'نسبة الضريبة %'),
          ),
        ),
      ],
    );
  }
}

class _VatDialog extends ConsumerStatefulWidget {
  const _VatDialog({required this.list});

  final PriceList list;

  @override
  ConsumerState<_VatDialog> createState() => _VatDialogState();
}

class _VatDialogState extends ConsumerState<_VatDialog> {
  late String _status = widget.list.vatStatus;
  late final _rate = TextEditingController(
      text: widget.list.vatRateBp == null ? '' : (widget.list.vatRateBp! / 100).toString());

  @override
  void dispose() {
    _rate.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final ok = await runGuarded(context, () async {
      await ref.read(priceListServiceProvider).setVat(
            widget.list.id,
            vatStatus: _status,
            vatRateBp: _rate.text.trim().isEmpty ? null : _bp(_rate.text),
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('الضريبة بعد التحقق من المصدر'),
      content: SizedBox(
        width: 460,
        child: _VatFields(status: _status, rate: _rate, onStatus: (v) => setState(() => _status = v)),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('حفظ')),
      ],
    );
  }
}

class _ApprovePendingDialog extends ConsumerStatefulWidget {
  const _ApprovePendingDialog({required this.list});

  final PriceList list;

  @override
  ConsumerState<_ApprovePendingDialog> createState() => _ApprovePendingDialogState();
}

class _ApprovePendingDialogState extends ConsumerState<_ApprovePendingDialog> {
  late int? _brandId = widget.list.brandId;
  late String _status = widget.list.vatStatus;
  final _rate = TextEditingController();

  @override
  void dispose() {
    _rate.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_brandId == null) {
      await showMessage(context, 'اختر الماركة');
      return;
    }
    final ok = await runGuarded(context, () async {
      await ref.read(priceListServiceProvider).approvePending(
            widget.list.id,
            brandId: _brandId!,
            vatStatus: _status,
            vatRateBp: _rate.text.trim().isEmpty ? null : _bp(_rate.text),
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final brands = ref.watch(_brandsProvider).valueOrNull ?? const <Brand>[];
    return AlertDialog(
      title: const Text('مراجعة قائمة مرحّلة'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(widget.list.note ?? ''),
            const SizedBox(height: 12),
            DropdownButtonFormField<int>(
              isExpanded: true,
              key: ValueKey(brands.length),
              initialValue: _brandId,
              decoration: const InputDecoration(labelText: 'الماركة'),
              items: [for (final b in brands) DropdownMenuItem(value: b.id, child: Text(b.name))],
              onChanged: (v) => setState(() => _brandId = v),
            ),
            const SizedBox(height: 12),
            _VatFields(status: _status, rate: _rate, onStatus: (v) => setState(() => _status = v)),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('اعتماد')),
      ],
    );
  }
}

/// Blueprint 3.2a: a whole file becomes a new version.
class _ImportDialog extends ConsumerStatefulWidget {
  const _ImportDialog();

  @override
  ConsumerState<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends ConsumerState<_ImportDialog> {
  final _name = TextEditingController();
  final _type = TextEditingController();
  final _pages = TextEditingController();
  final _rate = TextEditingController();
  int? _brandId;
  int? _categoryId;
  DateTime _from = DateTime.now();
  DateTime? _to;
  String _vat = VatStatus.unverified;
  String? _fileName;
  PriceImportPreview? _preview;
  bool _busy = false;

  @override
  void dispose() {
    for (final c in [_name, _type, _pages, _rate]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _pick() async {
    if (_brandId == null) {
      await showMessage(context, 'اختر الماركة أولاً: الأكواد تُطابق داخل الماركة');
      return;
    }
    final picked = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['xlsx', 'csv']);
    final path = picked?.files.single.path;
    if (path == null || !mounted) return;
    final service = ref.read(priceListImportServiceProvider);
    final preview = await runGuarded(context, () async {
      final bytes = await File(path).readAsBytes();
      return path.toLowerCase().endsWith('.csv')
          ? service.previewCsv(bytes, brandId: _brandId!)
          : service.preview(bytes, brandId: _brandId!);
    });
    if (preview == null || !mounted) return;
    setState(() {
      _preview = preview;
      _fileName = picked!.files.single.name;
    });
  }

  Future<void> _pickDate(bool from) async {
    final d = await showDatePicker(
      context: context,
      initialDate: (from ? _from : _to) ?? _from,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      helpText: from ? 'تاريخ سريان القائمة (يمكن أن يكون قديماً)' : 'آخر يوم لسريان القائمة',
    );
    if (d != null) setState(() => from ? _from = d : _to = d);
  }

  bool get _ready =>
      _brandId != null &&
      _name.text.trim().isNotEmpty &&
      _type.text.trim().isNotEmpty &&
      (_preview?.canImport ?? false) &&
      !_busy;

  Future<void> _save() async {
    setState(() => _busy = true);
    final result = await runGuarded(
      context,
      () => ref.read(priceListImportServiceProvider).import(
            _preview!,
            header: PriceListHeader(
              name: _name.text,
              brandId: _brandId!,
              listType: _type.text,
              effectiveFrom: _from,
              effectiveTo: _to,
              vatStatus: _vat,
              vatRateBp: _rate.text.trim().isEmpty ? null : _bp(_rate.text),
              sourceFile: _fileName,
              sourcePages: _pages.text,
              categoryId: _categoryId,
            ),
            user: ref.read(currentUserProvider)!,
          ),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    if (result != null) {
      showToast(context,
          'PL-${result.id}: أسعار لأصناف معروفة ${result.matched}، أصناف جديدة ${result.created}، قيد المراجعة ${result.review}');
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final brands = ref.watch(_brandsProvider).valueOrNull ?? const <Brand>[];
    final p = _preview;
    final stopped = p?.rows.where((r) => !r.ok).take(8).toList() ?? const [];
    return AlertDialog(
      title: const Text('استيراد قائمة كاملة (إصدار جديد)'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<int>(
                isExpanded: true,
                initialValue: _brandId,
                decoration: const InputDecoration(labelText: 'الماركة'),
                items: [for (final b in brands) DropdownMenuItem(value: b.id, child: Text(b.name))],
                onChanged: (v) => setState(() {
                  _brandId = v;
                  _preview = null;
                  _fileName = null;
                }),
              ),
              const SizedBox(height: 12),
              ListTypeField(brandId: _brandId, controller: _type, onChanged: () => setState(() {})),
              const SizedBox(height: 12),
              _ListCategoryField(value: _categoryId, onChanged: (v) => setState(() => _categoryId = v)),
              const SizedBox(height: 12),
              TextField(
                controller: _name,
                decoration: const InputDecoration(labelText: 'اسم القائمة (مثال: ديورافيت يوليو 2026)'),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => _pickDate(true),
                    icon: const Icon(Icons.event),
                    label: Text('تاريخ القائمة: من ${_date(_from)} — اضغط للتغيير (يقبل تاريخاً قديماً)'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _pickDate(false),
                    icon: const Icon(Icons.event_busy),
                    label: Text(_to == null ? 'حتى: مفتوحة' : 'حتى ${_date(_to!)}'),
                  ),
                  const Chip(label: Text('العملة: EGP')),
                ],
              ),
              if (dayOf(_from).isBefore(dayOf(DateTime.now()).subtract(const Duration(days: 30)))) ...[
                const SizedBox(height: 8),
                const InfoNote(
                  'قائمة تاريخية: تُحفظ في مكانها بتاريخها. القوائم الأحدث لا تتغير، '
                  'وتنتهي هذه القائمة تلقائياً قبل بداية القائمة التالية من نفس النوع.',
                ),
              ],
              const SizedBox(height: 12),
              _VatFields(status: _vat, rate: _rate, onStatus: (v) => setState(() => _vat = v)),
              const SizedBox(height: 12),
              TextField(controller: _pages, decoration: const InputDecoration(labelText: 'صفحات المصدر (اختياري)')),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _pick,
                icon: const Icon(Icons.upload_file_outlined),
                label: Text(_fileName ?? 'اختر ملف Excel أو CSV'),
              ),
              if (p != null) ...[
                const SizedBox(height: 12),
                if (p.missingColumns.isNotEmpty)
                  Text('أعمدة ناقصة: ${p.missingColumns.join('، ')}',
                      style: TextStyle(color: scheme.error, fontWeight: FontWeight.bold))
                else ...[
                  Text('أصناف معروفة يضاف سعرها: ${p.knownCount}', style: const TextStyle(fontWeight: FontWeight.bold)),
                  Text('أصناف جديدة تأخذ رقم صنف جديد: ${p.createCount}', style: const TextStyle(fontWeight: FontWeight.bold)),
                  if (p.arabicNameCount > 0)
                    Text('أصناف موجودة بلا اسم عربي يُضاف لها الاسم العربي من الملف: ${p.arabicNameCount}',
                        style: TextStyle(color: scheme.primary, fontWeight: FontWeight.bold)),
                  if (p.categoryCount > 0)
                    Text('أصناف موجودة بلا تصنيف تأخذ التصنيف من الملف: ${p.categoryCount}',
                        style: TextStyle(color: scheme.primary, fontWeight: FontWeight.bold)),
                  Text(
                    p.withModel == 0
                        ? 'لا يوجد عمود رقم الموديل في الملف'
                        : 'صفوف بها رقم موديل: ${p.withModel}'
                            '${p.modelCount == 0 ? '' : ' — أصناف موجودة يُضاف لها رقم الموديل: ${p.modelCount}'}',
                    style: TextStyle(color: p.withModel == 0 ? AppColors.muted : scheme.primary),
                  ),
                  if (p.reviewCount > 0)
                    Text('صفوف متوقفة للمراجعة: ${p.reviewCount}', style: TextStyle(color: scheme.error)),
                  for (final r in stopped)
                    Text('صف ${r.rowNumber}: ${r.reviewReason}', style: TextStyle(color: scheme.error)),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _ready ? _save : null, child: const Text('حفظ الإصدار')),
      ],
    );
  }
}

class _EntryRow {
  final code = TextEditingController();
  final name = TextEditingController();
  final variant = TextEditingController();
  final price = TextEditingController();
  final dimensions = TextEditingController();

  void dispose() {
    for (final c in [code, name, variant, price, dimensions]) {
      c.dispose();
    }
  }
}

/// Blueprint 3.2b: one product or a small group, with no file. The row goes
/// into an existing version, or a new one under its own date; a new one leaves
/// the rest of the earlier list in force.
class _EntryDialog extends ConsumerStatefulWidget {
  const _EntryDialog();

  @override
  ConsumerState<_EntryDialog> createState() => _EntryDialogState();
}

class _EntryDialogState extends ConsumerState<_EntryDialog> {
  int? _brandId;
  int? _listId; // null = a new version
  final _type = TextEditingController();
  final _name = TextEditingController();
  DateTime _from = DateTime.now();
  final _rows = <_EntryRow>[_EntryRow()];

  /// The VAT basis of a new version, as checked on the supplier's list.
  String _vat = VatStatus.unverified;
  final _vatRate = TextEditingController();

  @override
  void dispose() {
    _vatRate.dispose();
    _type.dispose();
    _name.dispose();
    for (final r in _rows) {
      r.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (_brandId == null) {
      await showMessage(context, 'اختر الماركة');
      return;
    }
    final entries = <PriceEntry>[];
    for (final r in _rows) {
      final price = parseMoney(r.price.text);
      if (r.code.text.trim().isEmpty || price == null) {
        await showMessage(context, 'أدخل كود الشركة وسعر القائمة لكل صف');
        return;
      }
      entries.add(PriceEntry(
        code: r.code.text,
        name: r.name.text,
        variant: r.variant.text,
        price: price,
        dimensions: r.dimensions.text,
      ));
    }
    final ok = await runGuarded(context, () async {
      await ref.read(priceListImportServiceProvider).enterRows(
            entries,
            brandId: _brandId!,
            listId: _listId,
            newVersion: _listId != null
                ? null
                : PriceListHeader(
                    name: _name.text.trim().isEmpty ? _type.text : _name.text,
                    brandId: _brandId!,
                    listType: _type.text,
                    effectiveFrom: _from,
                    sourceFile: 'إدخال يدوي',
                    vatStatus: _vat,
                    vatRateBp: _vatRate.text.trim().isEmpty ? null : _bp(_vatRate.text),
                  ),
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) {
      showToast(context, 'تم الحفظ');
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final brands = ref.watch(_brandsProvider).valueOrNull ?? const <Brand>[];
    final lists = (ref.watch(_summariesProvider).valueOrNull ?? const <PriceListSummary>[])
        .where((s) => s.list.brandId == _brandId && s.list.status == PriceListStatus.active)
        .toList();
    return AlertDialog(
      title: const Text('إدخال صنف أو مجموعة أصناف'),
      content: SizedBox(
        width: 760,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              DropdownButtonFormField<int>(
                isExpanded: true,
                initialValue: _brandId,
                decoration: const InputDecoration(labelText: 'الماركة'),
                items: [for (final b in brands) DropdownMenuItem(value: b.id, child: Text(b.name))],
                onChanged: (v) => setState(() {
                  _brandId = v;
                  _listId = null;
                }),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<int?>(
                isExpanded: true,
                key: ValueKey('list-$_brandId-${lists.length}'),
                initialValue: _listId,
                decoration: const InputDecoration(labelText: 'القائمة / الإصدار'),
                items: [
                  const DropdownMenuItem(value: null, child: Text('إصدار جديد بتاريخ جديد')),
                  for (final s in lists)
                    DropdownMenuItem(
                      value: s.list.id,
                      child: Text('PL-${s.list.id} ${s.list.listType} V${s.list.versionNo} (من ${_date(s.list.effectiveFrom)})'),
                    ),
                ],
                onChanged: (v) => setState(() => _listId = v),
              ),
              if (_listId == null) ...[
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _type,
                        decoration: const InputDecoration(labelText: 'نوع القائمة (مثال: سيراميك)'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    OutlinedButton.icon(
                      onPressed: () async {
                        final d = await showDatePicker(
                          context: context,
                          initialDate: _from,
                          firstDate: DateTime(2000),
                          helpText: 'تاريخ سريان القائمة (يمكن أن يكون قديماً)',
                          lastDate: DateTime(2100),
                        );
                        if (d != null) setState(() => _from = d);
                      },
                      icon: const Icon(Icons.event),
                      label: Text('تاريخ القائمة: من ${_date(_from)} — اضغط للتغيير'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                _VatFields(status: _vat, rate: _vatRate, onStatus: (v) => setState(() => _vat = v)),
              ],
              const SizedBox(height: 12),
              for (final r in _rows)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 2,
                        child: TextField(controller: r.code, decoration: const InputDecoration(labelText: 'كود الشركة')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        flex: 3,
                        child: TextField(controller: r.name, decoration: const InputDecoration(labelText: 'الاسم (للصنف الجديد)')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(controller: r.variant, decoration: const InputDecoration(labelText: 'اللون')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(controller: r.dimensions, decoration: const InputDecoration(labelText: 'المقاسات')),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(controller: r.price, decoration: const InputDecoration(labelText: 'سعر القائمة')),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: _rows.length == 1
                            ? null
                            : () => setState(() {
                                  _rows.remove(r);
                                  r.dispose();
                                }),
                      ),
                    ],
                  ),
                ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: () => setState(() => _rows.add(_EntryRow())),
                  icon: const Icon(Icons.add),
                  label: const Text('صف آخر'),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('حفظ')),
      ],
    );
  }
}

class _ReviewTab extends ConsumerStatefulWidget {
  const _ReviewTab();

  @override
  ConsumerState<_ReviewTab> createState() => _ReviewTabState();
}

class _ReviewTabState extends ConsumerState<_ReviewTab> {
  late Future<List<PriceListItem>> _future = ref.read(priceListServiceProvider).reviewQueue();

  void _reload() => setState(() => _future = ref.read(priceListServiceProvider).reviewQueue());

  Future<int?> _priceIfMissing(PriceListItem item) async {
    if (item.price != null) return item.price;
    final text = await _askText(context, 'سعر الصف', 'سعر القائمة من المصدر');
    if (text == null) return null;
    final p = parseMoney(text);
    if (p == null && mounted) await showMessage(context, 'السعر غير صحيح');
    return p;
  }

  Future<void> _match(PriceListItem item) async {
    final row = await showDialog<ProductRow>(context: context, builder: (_) => const _PickProductDialog());
    if (row == null || !mounted) return;
    final price = await _priceIfMissing(item);
    if (price == null || !mounted) return;
    final ok = await runGuarded(context, () async {
      await ref
          .read(priceListServiceProvider)
          .resolveMatch(item.id, row.product.id, price: price, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true) _reload();
  }

  Future<void> _create(PriceListItem item) async {
    final price = await _priceIfMissing(item);
    if (price == null || !mounted) return;
    final units = await ref.read(catalogServiceProvider).watchUnits().first;
    if (!mounted) return;
    final ok = await runGuarded(context, () async {
      await ref.read(priceListServiceProvider).resolveCreate(item.id,
          price: price, unitId: units.firstOrNull?.id, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true) _reload();
  }

  Future<void> _skip(PriceListItem item) async {
    final reason = await askReason(context, title: 'استبعاد الصف');
    if (reason == null || !mounted) return;
    final ok = await runGuarded(context, () async {
      await ref
          .read(priceListServiceProvider)
          .resolveSkip(item.id, reason: reason, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true) _reload();
  }

  @override
  Widget build(BuildContext context) {
    // Rows of a PDF list point to a page; rows of an Excel file to a row.
    final pdfLists = {
      for (final s in ref.watch(_summariesProvider).valueOrNull ?? const <PriceListSummary>[])
        if ((s.list.sourceFile ?? '').toLowerCase().endsWith('.pdf')) s.list.id,
    };
    return Padding(
      padding: const EdgeInsets.all(24),
      child: FutureBuilder<List<PriceListItem>>(
        future: _future,
        builder: (context, snap) {
          if (!snap.hasData) return const Center(child: CircularProgressIndicator());
          final items = snap.data!;
          if (items.isEmpty) return const Center(child: Text('لا توجد صفوف متوقفة للمراجعة'));
          return ListView.separated(
            itemCount: items.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, i) {
              final item = items[i];
              return ListTile(
                title: Text('PL-${item.priceListId} · ${item.manufacturerCode} — ${item.name}'
                    '${item.variant == null ? '' : ' (${item.variant})'}'),
                subtitle: Text(
                    '${item.reviewReason ?? ''} · السعر: ${item.price == null ? 'غير موجود' : formatMoney(item.price!)}'
                    '${item.sourceRow == null ? '' : ' · ${pdfLists.contains(item.priceListId) ? 'صفحة' : 'صف'} ${item.sourceRow}'}'),
                trailing: Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(onPressed: () => _match(item), child: const Text('ربط بصنف')),
                    OutlinedButton(onPressed: () => _create(item), child: const Text('صنف جديد')),
                    TextButton(onPressed: () => _skip(item), child: const Text('استبعاد')),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _PickProductDialog extends StatelessWidget {
  const _PickProductDialog();

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('اختر الصنف'),
      content: SizedBox(
        width: 620,
        height: 380,
        child: Align(
          alignment: Alignment.topCenter,
          child: ProductSearchField(onSelected: (r) => Navigator.pop(context, r)),
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء'))],
    );
  }
}

class _BuyingTab extends ConsumerStatefulWidget {
  const _BuyingTab();

  @override
  ConsumerState<_BuyingTab> createState() => _BuyingTabState();
}

class _BuyingTabState extends ConsumerState<_BuyingTab> {
  late Future<List<BuyingPolicyRow>> _future = ref.read(buyingPolicyServiceProvider).rows();

  void _reload() => setState(() => _future = ref.read(buyingPolicyServiceProvider).rows());

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text('مورد + ماركة + قائمة، ثم النطاق: الصنف قبل التصنيف قبل الكل. لا تأثير لها على سعر البيع.'),
              ),
              FilledButton.icon(
                onPressed: () async {
                  final added = await showDialog<bool>(
                      context: context, builder: (_) => const _PolicyDialog());
                  if (added == true) _reload();
                },
                icon: const Icon(Icons.add),
                label: const Text('سياسة شراء'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: FutureBuilder<List<BuyingPolicyRow>>(
              future: _future,
              builder: (context, snap) {
                if (!snap.hasData) return const Center(child: CircularProgressIndicator());
                final rows = snap.data!;
                if (rows.isEmpty) {
                  return const Center(child: Text('لا توجد سياسات شراء. بدون سياسة تبقى التكلفة غير محددة ولا يُفترض خصم.'));
                }
                return ListView(
                  children: [
                    for (final r in rows)
                      ListTile(
                        title: Text('${r.supplierName} · ${r.brandName ?? 'بدون ماركة'} · ${r.listLabel ?? 'بدون قائمة'}'),
                        subtitle: Text('${PolicyScope.label(r.policy.scope)}'
                            '${r.targetName.isEmpty ? '' : ' — ${r.targetName}'} · '
                            'أساسي ${_percent(r.policy.baseDiscountBp)} + إضافي ${_percent(r.policy.extraDiscountBp)}'
                            '${r.policy.note == null ? '' : ' · ${r.policy.note}'}'),
                        leading: r.incomplete
                            ? IconButton(
                                tooltip: 'حدد الماركة والقائمة',
                                icon: const Icon(Icons.warning_amber),
                                onPressed: () async {
                                  await showDialog<void>(
                                      context: context, builder: (_) => _CompletePolicyDialog(policy: r.policy));
                                  _reload();
                                },
                              )
                            : null,
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (ref.watch(currentUserProvider)?.isAdmin ?? false)
                            IconButton(
                              tooltip: 'تعديل النسب (المالك)',
                              icon: const Icon(Icons.edit_outlined),
                              onPressed: () async {
                                final saved = await showDialog<bool>(
                                    context: context, builder: (_) => _CorrectBuyingDialog(policy: r.policy));
                                if (saved == true) _reload();
                              },
                            ),
                          Switch(
                            value: r.policy.isActive,
                            onChanged: (v) async {
                              final ok = await runGuarded(context, () async {
                                await ref
                                    .read(buyingPolicyServiceProvider)
                                    .setActive(r.policy.id, v, user: ref.read(currentUserProvider)!);
                                return true;
                              });
                              if (ok == true) _reload();
                            },
                          ),
                        ]),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Owner: corrects the percentages of a saved buying policy. Invoices
/// already saved keep the discount they used.
class _CorrectBuyingDialog extends ConsumerStatefulWidget {
  const _CorrectBuyingDialog({required this.policy});

  final BuyingPolicy policy;

  @override
  ConsumerState<_CorrectBuyingDialog> createState() => _CorrectBuyingDialogState();
}

class _CorrectBuyingDialogState extends ConsumerState<_CorrectBuyingDialog> {
  late final _base = TextEditingController(text: '${widget.policy.baseDiscountBp / 100}');
  late final _extra = TextEditingController(text: '${widget.policy.extraDiscountBp / 100}');
  late final _note = TextEditingController(text: widget.policy.note ?? '');
  final _reason = TextEditingController();

  @override
  void dispose() {
    for (final c in [_base, _extra, _note, _reason]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final base = _bp(_base.text), extra = _bp(_extra.text);
    if (base == null || extra == null) {
      await showMessage(context, 'النسبة يجب أن تكون رقماً بين 0 و 100');
      return;
    }
    final ok = await runGuarded(context, () async {
      await ref.read(buyingPolicyServiceProvider).correct(
            widget.policy.id,
            baseDiscountBp: base,
            extraDiscountBp: extra,
            validFrom: widget.policy.validFrom,
            validTo: widget.policy.validTo,
            note: _note.text,
            reason: _reason.text,
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('تعديل سياسة شراء'),
      content: SizedBox(
        width: 420,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text('الحالي: أساسي ${_percent(widget.policy.baseDiscountBp)} + إضافي ${_percent(widget.policy.extraDiscountBp)}',
              style: const TextStyle(color: AppColors.muted)),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(child: TextField(controller: _base, decoration: const InputDecoration(labelText: 'الخصم الأساسي %'))),
            const SizedBox(width: 12),
            Expanded(child: TextField(controller: _extra, decoration: const InputDecoration(labelText: 'خصم إضافي %'))),
          ]),
          const SizedBox(height: 12),
          TextField(controller: _note, decoration: const InputDecoration(labelText: 'ملاحظة')),
          const SizedBox(height: 12),
          TextField(controller: _reason, decoration: const InputDecoration(labelText: 'سبب التعديل (اختياري)')),
          const SizedBox(height: 12),
          const InfoNote('فواتير الشراء المحفوظة تبقى بالخصم الذي سُجلت به. التعديل يسري على الفواتير الجديدة فقط.'),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('حفظ التعديل')),
      ],
    );
  }
}

/// Adds a buying policy. (Selling discounts have their own form, by customer
/// category.)
class _PolicyDialog extends ConsumerStatefulWidget {
  const _PolicyDialog();

  bool get buying => true;

  @override
  ConsumerState<_PolicyDialog> createState() => _PolicyDialogState();
}

class _PolicyDialogState extends ConsumerState<_PolicyDialog> {
  int? _supplierId, _brandId, _listId, _categoryId;
  ProductRow? _product;
  String _scope = PolicyScope.all;
  final _a = TextEditingController();
  final _b = TextEditingController();
  final _c = TextEditingController();
  final _note = TextEditingController();

  @override
  void dispose() {
    for (final c in [_a, _b, _c, _note]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    final user = ref.read(currentUserProvider)!;
    if (_brandId == null || _listId == null || (widget.buying && _supplierId == null)) {
      await showMessage(context, widget.buying ? 'اختر المورد والماركة والقائمة' : 'اختر الماركة والقائمة');
      return;
    }
    final a = _a.text.trim().isEmpty ? 0 : _bp(_a.text);
    final b = _b.text.trim().isEmpty ? null : _bp(_b.text);
    final c = _c.text.trim().isEmpty ? null : _bp(_c.text);
    if (a == null || (_b.text.trim().isNotEmpty && b == null) || (_c.text.trim().isNotEmpty && c == null)) {
      await showMessage(context, 'النسب يجب أن تكون بين 0 و 100');
      return;
    }
    final ok = await runGuarded(context, () async {
      await ref.read(buyingPolicyServiceProvider).add(
            BuyingPolicyInput(
              supplierId: _supplierId!,
              brandId: _brandId!,
              priceListId: _listId!,
              scope: _scope,
              categoryId: _categoryId,
              productId: _product?.product.id,
              baseDiscountBp: a,
              extraDiscountBp: b ?? 0,
              note: _note.text,
            ),
            user: user,
          );
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final brands = ref.watch(_brandsProvider).valueOrNull ?? const <Brand>[];
    final lists = (ref.watch(_summariesProvider).valueOrNull ?? const <PriceListSummary>[])
        .where((s) => s.list.brandId == _brandId && s.list.status != PriceListStatus.withdrawn)
        .toList();
    final suppliers = ref.watch(activeSuppliersProvider).valueOrNull ?? const <Supplier>[];
    final catalog = ref.watch(catalogServiceProvider);
    return AlertDialog(
      title: Text(widget.buying ? 'سياسة شراء' : 'سياسة بيع'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.buying) ...[
                DropdownButtonFormField<int>(
                  isExpanded: true,
                  initialValue: _supplierId,
                  decoration: const InputDecoration(labelText: 'المورد'),
                  items: [for (final s in suppliers) DropdownMenuItem(value: s.id, child: Text(s.name))],
                  onChanged: (v) => setState(() => _supplierId = v),
                ),
                const SizedBox(height: 12),
              ],
              DropdownButtonFormField<int>(
                isExpanded: true,
                initialValue: _brandId,
                decoration: const InputDecoration(labelText: 'الماركة'),
                items: [for (final b in brands) DropdownMenuItem(value: b.id, child: Text(b.name))],
                onChanged: (v) => setState(() {
                  _brandId = v;
                  _listId = null;
                }),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<int>(
                isExpanded: true,
                key: ValueKey('list-$_brandId-${lists.length}'),
                initialValue: _listId,
                decoration: const InputDecoration(labelText: 'قائمة الأسعار'),
                items: [
                  for (final s in lists)
                    DropdownMenuItem(value: s.list.id, child: Text('PL-${s.list.id} ${s.list.listType} V${s.list.versionNo}')),
                ],
                onChanged: (v) => setState(() => _listId = v),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                isExpanded: true,
                initialValue: _scope,
                decoration: const InputDecoration(labelText: 'النطاق'),
                items: [
                  for (final s in PolicyScope.values) DropdownMenuItem(value: s, child: Text(PolicyScope.label(s))),
                ],
                onChanged: (v) => setState(() {
                  _scope = v ?? PolicyScope.all;
                  _categoryId = null;
                  _product = null;
                }),
              ),
              if (_scope == PolicyScope.category) ...[
                const SizedBox(height: 12),
                StreamBuilder<List<Category>>(
                  stream: catalog.watchAllCategories(),
                  builder: (context, snap) => DropdownButtonFormField<int>(
                    isExpanded: true,
                    initialValue: _categoryId,
                    decoration: const InputDecoration(labelText: 'التصنيف'),
                    items: [
                      for (final c in snap.data ?? const <Category>[]) DropdownMenuItem(value: c.id, child: Text(c.nameAr)),
                    ],
                    onChanged: (v) => setState(() => _categoryId = v),
                  ),
                ),
              ],
              if (_scope == PolicyScope.product) ...[
                const SizedBox(height: 12),
                if (_product != null) Text('الصنف: ${_product!.product.code} — ${_product!.product.nameAr}'),
                ProductSearchField(autofocus: false, onSelected: (r) => setState(() => _product = r)),
              ],
              const SizedBox(height: 12),
              TextField(
                controller: _a,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(labelText: widget.buying ? 'الخصم الأساسي %' : 'خصم السياسة %'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _b,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                    labelText: widget.buying ? 'خصم شراء إضافي % (إن وجد)' : 'أقصى خصم بدون موافقة % (اختياري)'),
              ),
              if (!widget.buying) ...[
                const SizedBox(height: 12),
                TextField(
                  controller: _c,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'أدنى هامش بدون موافقة % (اختياري)'),
                ),
              ],
              const SizedBox(height: 12),
              TextField(controller: _note, decoration: const InputDecoration(labelText: 'ملاحظة')),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('حفظ')),
      ],
    );
  }
}

class _CompletePolicyDialog extends ConsumerStatefulWidget {
  const _CompletePolicyDialog({required this.policy});

  final BuyingPolicy policy;

  @override
  ConsumerState<_CompletePolicyDialog> createState() => _CompletePolicyDialogState();
}

class _CompletePolicyDialogState extends ConsumerState<_CompletePolicyDialog> {
  late int? _brandId = widget.policy.brandId;
  int? _listId;

  Future<void> _save() async {
    if (_brandId == null || _listId == null) {
      await showMessage(context, 'اختر الماركة والقائمة');
      return;
    }
    final ok = await runGuarded(context, () async {
      await ref
          .read(buyingPolicyServiceProvider)
          .complete(widget.policy.id, brandId: _brandId!, priceListId: _listId!, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final brands = ref.watch(_brandsProvider).valueOrNull ?? const <Brand>[];
    final lists = (ref.watch(_summariesProvider).valueOrNull ?? const <PriceListSummary>[])
        .where((s) => s.list.brandId == _brandId)
        .toList();
    return AlertDialog(
      title: const Text('إكمال سياسة مرحّلة'),
      content: SizedBox(
        width: 460,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<int>(
              isExpanded: true,
              key: ValueKey(brands.length),
              initialValue: _brandId,
              decoration: const InputDecoration(labelText: 'الماركة'),
              items: [for (final b in brands) DropdownMenuItem(value: b.id, child: Text(b.name))],
              onChanged: (v) => setState(() {
                _brandId = v;
                _listId = null;
              }),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<int>(
              isExpanded: true,
              key: ValueKey('list-$_brandId-${lists.length}'),
              initialValue: _listId,
              decoration: const InputDecoration(labelText: 'قائمة الأسعار'),
              items: [
                for (final s in lists)
                  DropdownMenuItem(value: s.list.id, child: Text('PL-${s.list.id} ${s.list.listType} V${s.list.versionNo}')),
              ],
              onChanged: (v) => setState(() => _listId = v),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('حفظ')),
      ],
    );
  }
}
