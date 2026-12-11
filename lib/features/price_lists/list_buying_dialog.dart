import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/session.dart';
import '../../core/db/database.dart';
import '../../core/providers.dart';
import '../../core/services/buying_policy_service.dart';
import '../../core/theme.dart';
import '../../core/widgets/feedback.dart';
import '../../core/widgets/pickers.dart';

/// The buying policy of one price list: which suppliers sell from it and the
/// discount each gives. The list is where it is set; a purchase from that
/// supplier priced on this list takes the discount. A new version of the
/// same list keeps its suppliers and discounts.
Future<void> showListBuying(BuildContext context, PriceList list, {String? label}) =>
    showDialog<void>(context: context, builder: (_) => _ListBuyingDialog(list, label ?? list.name));

class _ListBuyingDialog extends ConsumerStatefulWidget {
  const _ListBuyingDialog(this.list, this.label);

  final PriceList list;
  final String label;

  @override
  ConsumerState<_ListBuyingDialog> createState() => _ListBuyingDialogState();
}

class _ListBuyingDialogState extends ConsumerState<_ListBuyingDialog> {
  List<BuyingPolicyRow>? _rows;
  Supplier? _supplier;
  final _base = TextEditingController();
  final _extra = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _base.dispose();
    _extra.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final all = await ref.read(buyingPolicyServiceProvider).rows();
    if (!mounted) return;
    setState(() => _rows = all.where((r) => r.policy.priceListId == widget.list.id).toList());
  }

  int? _bp(String t) {
    if (t.trim().isEmpty) return 0;
    final v = double.tryParse(t.trim().replaceAll(',', '.'));
    return v == null ? null : (v * 100).round();
  }

  String _pct(int bp) => '${(bp / 100).toStringAsFixed(bp % 100 == 0 ? 0 : 2)}%';

  Future<void> _add() async {
    final base = _bp(_base.text), extra = _bp(_extra.text);
    if (widget.list.brandId == null) {
      await showMessage(context, 'هذه القائمة بلا ماركة؛ لا تُربط بها سياسة شراء');
      return;
    }
    if (_supplier == null || base == null || extra == null) {
      await showMessage(context, 'اختر المورد واكتب نسبة الخصم');
      return;
    }
    final ok = await runGuarded(context, () async {
      await ref.read(buyingPolicyServiceProvider).add(
            BuyingPolicyInput(
              supplierId: _supplier!.id,
              brandId: widget.list.brandId!,
              priceListId: widget.list.id,
              baseDiscountBp: base,
              extraDiscountBp: extra,
            ),
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) {
      setState(() {
        _supplier = null;
        _base.clear();
        _extra.clear();
      });
      await _load();
    }
  }

  Future<void> _edit(BuyingPolicyRow r) async {
    final base = TextEditingController(text: (r.policy.baseDiscountBp / 100).toString());
    final extra = TextEditingController(text: (r.policy.extraDiscountBp / 100).toString());
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('خصم ${r.supplierName}'),
        content: SizedBox(
          width: 360,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: base, decoration: const InputDecoration(labelText: 'خصم المورد %')),
            TextField(controller: extra, decoration: const InputDecoration(labelText: 'خصم إضافي % (اختياري)')),
            const SizedBox(height: 6),
            const Text('الفواتير المحفوظة تحتفظ بخصمها؛ الجديد يأخذ الخصم المعدّل.', style: TextStyle(fontSize: 12)),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ')),
        ],
      ),
    );
    final b = _bp(base.text), e = _bp(extra.text);
    base.dispose();
    extra.dispose();
    if (ok != true || !mounted) return;
    if (b == null || e == null) {
      await showMessage(context, 'نسبة غير صحيحة');
      return;
    }
    final saved = await runGuarded(context, () async {
      await ref.read(buyingPolicyServiceProvider).correct(r.policy.id,
          baseDiscountBp: b,
          extraDiscountBp: e,
          validFrom: r.policy.validFrom,
          validTo: r.policy.validTo,
          note: r.policy.note,
          reason: 'تعديل من قائمة الأسعار',
          user: ref.read(currentUserProvider)!);
      return true;
    });
    if (saved == true) await _load();
  }

  Future<void> _toggle(BuyingPolicyRow r) async {
    final ok = await runGuarded(context, () async {
      await ref
          .read(buyingPolicyServiceProvider)
          .setActive(r.policy.id, !r.policy.isActive, user: ref.read(currentUserProvider)!);
      return true;
    });
    if (ok == true) await _load();
  }

  @override
  Widget build(BuildContext context) {
    final suppliers = ref.watch(activeSuppliersProvider).valueOrNull ?? const <Supplier>[];
    final rows = _rows;
    return AlertDialog(
      title: Text('سياسة الشراء: ${widget.label}'),
      content: SizedBox(
        width: 680,
        child: SingleChildScrollView(
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            const Text(
              'الموردون الذين تشتري منهم بأسعار هذه القائمة، وخصم كل مورد. عند فاتورة شراء من مورد منهم '
              'يُحسب سعر القائمة ناقص خصمه تلقائياً. الإصدار الجديد من نفس القائمة يأخذ نفس الموردين والخصومات.',
              style: TextStyle(fontSize: 12, color: AppColors.muted),
            ),
            const SizedBox(height: 10),
            if (rows == null)
              const Center(child: CircularProgressIndicator())
            else if (rows.isEmpty)
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text('لا يوجد مورد لهذه القائمة بعد. أضف المورد وخصمه بالأسفل.',
                    style: TextStyle(color: AppColors.warn)),
              )
            else
              for (final r in rows)
                ListTile(
                  dense: true,
                  leading: Icon(r.policy.isActive ? Icons.check_circle : Icons.pause_circle_outline,
                      color: r.policy.isActive ? AppColors.good : AppColors.muted),
                  title: Text(r.supplierName, style: const TextStyle(fontWeight: FontWeight.w700)),
                  subtitle: Text([
                    'خصم ${_pct(r.policy.baseDiscountBp)}',
                    if (r.policy.extraDiscountBp > 0) '+ إضافي ${_pct(r.policy.extraDiscountBp)}',
                    if (r.policy.scope != 'all') 'على: ${r.targetName}',
                    if (!r.policy.isActive) 'موقوف',
                  ].join(' · ')),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(tooltip: 'تعديل الخصم', icon: const Icon(Icons.edit_outlined), onPressed: () => _edit(r)),
                    IconButton(
                      tooltip: r.policy.isActive ? 'إيقاف' : 'تشغيل',
                      icon: Icon(r.policy.isActive ? Icons.pause : Icons.play_arrow),
                      onPressed: () => _toggle(r),
                    ),
                  ]),
                ),
            const Divider(height: 24),
            const Text('إضافة مورد لهذه القائمة', style: TextStyle(fontWeight: FontWeight.w800)),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                flex: 3,
                child: PartyPicker<Supplier>(
                  key: ValueKey(_supplier?.id),
                  items: suppliers,
                  selected: _supplier,
                  label: 'المورد',
                  nameOf: (s) => s.name,
                  searchFields: (s) => [s.name, s.phone],
                  onSelected: (s) => setState(() => _supplier = s),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 110,
                child: TextField(
                  controller: _base,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'خصمه %', isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 110,
                child: TextField(
                  controller: _extra,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: const InputDecoration(labelText: 'إضافي %', isDense: true),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(onPressed: _add, icon: const Icon(Icons.add), label: const Text('إضافة')),
            ]),
          ]),
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('إغلاق'))],
    );
  }
}
