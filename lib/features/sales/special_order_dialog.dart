import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/session.dart';
import '../../core/db/database.dart';
import '../../core/money.dart';
import '../../core/providers.dart';
import '../../core/theme.dart';
import '../../core/widgets/feedback.dart';
import '../../core/widgets/number_fields.dart';
import '../../core/widgets/pickers.dart';
import 'order_lines_editor.dart';

/// «صنف تحت الطلب»: a product the shop does not stock or price-list, for
/// one customer. Type what it is, the supplier and their price, and the
/// profit (% on cost or an amount): the selling price is worked out and can
/// be changed. The product is made (marked as a special order) and the line
/// goes on the quotation; once confirmed it is a reminder to buy, and on
/// delivery it goes from the supplier straight to the customer.
Future<OrderLine?> showSpecialOrderDialog(BuildContext context) =>
    showDialog<OrderLine>(context: context, builder: (_) => const _SpecialOrderDialog());

class _SpecialOrderDialog extends ConsumerStatefulWidget {
  const _SpecialOrderDialog();

  @override
  ConsumerState<_SpecialOrderDialog> createState() => _SpecialOrderDialogState();
}

class _SpecialOrderDialogState extends ConsumerState<_SpecialOrderDialog> {
  final _name = TextEditingController();
  final _code = TextEditingController();
  final _cost = TextEditingController();
  final _profit = TextEditingController();
  final _price = TextEditingController();
  final _notes = TextEditingController();
  bool _profitPercent = true;
  bool _priceTyped = false;
  Supplier? _supplier;
  bool _saving = false;

  @override
  void dispose() {
    for (final c in [_name, _code, _cost, _profit, _price, _notes]) {
      c.dispose();
    }
    super.dispose();
  }

  int? get _costValue => parseMoney(_cost.text);

  /// Cost plus profit, when both are typed.
  int? get _worked {
    final cost = _costValue;
    final profit = double.tryParse(_profit.text.trim().replaceAll(',', '.'));
    if (cost == null || profit == null) return null;
    return _profitPercent ? (cost * (100 + profit) / 100).round() : cost + (profit * 100).round();
  }

  void _recalc() {
    if (_priceTyped) return setState(() {});
    final w = _worked;
    _price.text = w == null ? '' : formatMoney(w).replaceAll(',', '');
    setState(() {});
  }

  Future<void> _save() async {
    final price = parseMoney(_price.text);
    final cost = _costValue ?? 0;
    if (_name.text.trim().isEmpty) return showMessage(context, 'اكتب اسم الصنف');
    if (price == null || price <= 0) return showMessage(context, 'اكتب التكلفة والربح أو سعر البيع');
    setState(() => _saving = true);
    final product = await runGuarded(
      context,
      () => ref.read(productServiceProvider).createSpecial(
            name: _name.text,
            manufacturerCode: _code.text,
            notes: [
              if (_supplier != null) 'المورد: ${_supplier!.name}',
              if (cost > 0) 'التكلفة التقديرية ${formatMoney(cost)}',
              if (_notes.text.trim().isNotEmpty) _notes.text.trim(),
            ].join(' — '),
            userId: ref.read(currentUserProvider)?.id,
          ),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (product == null) return;
    final row = await ref.read(productServiceProvider).row(product.id);
    if (!mounted) return;
    final line = OrderLine(row)
      ..specialPrice = price
      ..quotedPrice = price
      ..baseBp = 0
      ..directSupplierId = _supplier?.id
      ..directUnitCost = cost;
    Navigator.pop(context, line);
  }

  @override
  Widget build(BuildContext context) {
    final suppliers = ref.watch(activeSuppliersProvider).valueOrNull ?? const <Supplier>[];
    final price = parseMoney(_price.text);
    final cost = _costValue;
    final profit = price == null || cost == null ? null : price - cost;
    return AlertDialog(
      title: const Text('صنف تحت الطلب'),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Text(
              'صنف لا تتعامل فيه ولا في قوائمك: يُضاف لعرض السعر بسعرك، وبعد التأكيد يظهر في «طلبات تحت الطلب تحتاج شراء»، '
              'ويُسلَّم للعميل من المورد مباشرة دون دخول المخزن.',
              style: TextStyle(fontSize: 12, color: AppColors.muted),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _name,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'اسم الصنف (ما يطلبه العميل)'),
            ),
            TextField(controller: _code, decoration: const InputDecoration(labelText: 'كود الشركة / الموديل (اختياري)')),
            const SizedBox(height: 8),
            PartyPicker<Supplier>(
              key: ValueKey(_supplier?.id),
              items: suppliers,
              selected: _supplier,
              label: 'المورد (اختياري، يمكن تحديده لاحقاً)',
              nameOf: (s) => s.name,
              searchFields: (s) => [s.name, s.phone],
              onSelected: (s) => setState(() => _supplier = s),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(child: MoneyField(controller: _cost, label: 'سعر المورد للوحدة', onChanged: (_) => _recalc())),
              const SizedBox(width: 10),
              Expanded(
                child: TextField(
                  controller: _profit,
                  keyboardType: const TextInputType.numberWithOptions(decimal: true),
                  decoration: InputDecoration(labelText: _profitPercent ? 'ربحك %' : 'ربحك (ج.م للوحدة)'),
                  onChanged: (_) => _recalc(),
                ),
              ),
              const SizedBox(width: 6),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, label: Text('%')),
                  ButtonSegment(value: false, label: Text('ج.م')),
                ],
                selected: {_profitPercent},
                onSelectionChanged: (v) {
                  _profitPercent = v.first;
                  _recalc();
                },
              ),
            ]),
            const SizedBox(height: 8),
            MoneyField(
              controller: _price,
              label: 'سعر البيع للعميل (للوحدة)',
              onChanged: (_) => setState(() => _priceTyped = _price.text.trim().isNotEmpty),
            ),
            if (profit != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'ربحك في الوحدة ${formatMoney(profit)}${cost! > 0 ? ' (${(profit * 100 / cost).toStringAsFixed(1)}% على التكلفة)' : ''}',
                  style: TextStyle(fontWeight: FontWeight.w700, color: profit < 0 ? AppColors.bad : AppColors.good),
                ),
              ),
            TextField(controller: _notes, decoration: const InputDecoration(labelText: 'ملاحظات (مقاس، لون...)')),
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton.icon(
          onPressed: _saving ? null : _save,
          icon: const Icon(Icons.add),
          label: const Text('إضافة للعرض'),
        ),
      ],
    );
  }
}
