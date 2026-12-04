import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/session.dart';
import '../../core/db/database.dart';
import '../../core/l10n/strings.dart';
import '../../core/providers.dart';
import '../../core/services/location_service.dart';
import '../../core/quantity.dart';
import '../../core/search_text.dart';
import '../../core/theme.dart';
import '../../core/widgets/feedback.dart';

/// Moves many products from one place to another in one step (warehouse to
/// showroom, showroom to showroom...). Pick the two places; every product
/// held in the first is listed with its quantity there. Tick what moves
/// (all of it by default) or type a smaller quantity, then "تحويل".
Future<void> showBulkTransfer(BuildContext context, {int? fromLocationId}) =>
    showDialog<void>(context: context, builder: (_) => BulkTransferDialog(fromLocationId: fromLocationId));

class BulkTransferDialog extends ConsumerStatefulWidget {
  const BulkTransferDialog({super.key, this.fromLocationId});

  final int? fromLocationId;

  @override
  ConsumerState<BulkTransferDialog> createState() => _BulkTransferDialogState();
}

class _Item {
  _Item(this.product, this.held) : qty = TextEditingController(text: formatQty(held));

  final Product product;
  final int held;
  final TextEditingController qty;
  bool picked = false;
}

class _BulkTransferDialogState extends ConsumerState<BulkTransferDialog> {
  List<Location> _places = const [];
  late int? _from = widget.fromLocationId;
  int? _to;
  List<_Item> _items = const [];
  String _search = '';
  bool _loading = false;
  bool _saving = false;
  final Map<int, bool> _decimal = {};

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final db = ref.read(databaseProvider);
    final places = (await ref.read(locationServiceProvider).watchAll().first)
        .where((l) => l.isActive && l.kind != LocationKind.inTransit)
        .toList();
    for (final u in await db.select(db.units).get()) {
      _decimal[u.id] = u.allowDecimal;
    }
    if (!mounted) return;
    setState(() => _places = places);
    if (_from != null) await _load();
  }

  @override
  void dispose() {
    for (final i in _items) {
      i.qty.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    final from = _from;
    if (from == null) return;
    setState(() => _loading = true);
    final stock = await ref.read(locationServiceProvider).stockIn(from);
    if (!mounted) return;
    for (final i in _items) {
      i.qty.dispose();
    }
    setState(() {
      _items = [for (final (p, q) in stock) _Item(p, q)];
      _loading = false;
    });
  }

  int? _qtyOf(_Item i) =>
      parseQty(i.qty.text, allowDecimal: _decimal[i.product.unitId] ?? false);

  List<_Item> get _shown => _items
      .where((i) => matchesSearch(_search, [i.product.nameAr, i.product.code, i.product.manufacturerCode, i.product.modelNo]))
      .toList();

  Future<void> _save() async {
    if (_from == null || _to == null) {
      await showMessage(context, 'اختر المكان المحوَّل منه والمحوَّل إليه');
      return;
    }
    final picked = _items.where((i) => i.picked).toList();
    final qtys = <int, int>{};
    for (final i in picked) {
      final q = _qtyOf(i);
      if (q == null || q <= 0 || q > i.held) {
        await showMessage(context, 'كمية غير صحيحة: ${i.product.nameAr} (المتاح ${formatQty(i.held)})');
        return;
      }
      qtys[i.product.id] = q;
    }
    setState(() => _saving = true);
    final moved = await runGuarded(
      context,
      () => ref.read(locationServiceProvider).transferMany(
            fromLocationId: _from!,
            toLocationId: _to!,
            qtyByProduct: qtys,
            userId: ref.read(currentUserProvider)?.id,
          ),
    );
    if (!mounted) return;
    setState(() => _saving = false);
    if (moved != null) {
      final to = _places.where((l) => l.id == _to).map((l) => l.name).firstOrNull ?? '';
      showToast(context, 'حُوِّل $moved صنف إلى $to');
      await _load();
    }
  }

  Widget _placeField(String label, int? value, ValueChanged<int?> onChanged) => DropdownButtonFormField<int>(
        key: ValueKey('$label-$value-${_places.length}'),
        initialValue: value,
        isExpanded: true,
        decoration: InputDecoration(labelText: label, isDense: true, border: const OutlineInputBorder()),
        items: [for (final l in _places) DropdownMenuItem(value: l.id, child: Text(l.name))],
        onChanged: onChanged,
      );

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    final picked = _items.where((i) => i.picked).length;
    final allShownPicked = shown.isNotEmpty && shown.every((i) => i.picked);
    const head = TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.muted);
    return AlertDialog(
      title: const Text('تحويل أصناف بين الأماكن'),
      content: SizedBox(
        width: 820,
        height: 560,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(
              child: _placeField('من', _from, (v) {
                setState(() => _from = v);
                _load();
              }),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 10),
              child: Icon(Icons.arrow_back, color: AppColors.brand),
            ),
            Expanded(child: _placeField('إلى', _to, (v) => setState(() => _to = v))),
          ]),
          const SizedBox(height: 10),
          if (_from != null)
            Row(children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search), hintText: 'بحث بالاسم أو الكود أو الموديل', isDense: true),
                  onChanged: (v) => setState(() => _search = v),
                ),
              ),
              const SizedBox(width: 10),
              TextButton.icon(
                onPressed: shown.isEmpty
                    ? null
                    : () => setState(() {
                          for (final i in shown) {
                            i.picked = !allShownPicked;
                          }
                        }),
                icon: Icon(allShownPicked ? Icons.deselect : Icons.select_all),
                label: Text(allShownPicked ? 'إلغاء تحديد الظاهر' : 'تحديد كل الظاهر (${shown.length})'),
              ),
            ]),
          const SizedBox(height: 6),
          Expanded(
            child: _from == null
                ? const Center(child: Text('اختر المكان المحوَّل منه لتظهر أصنافه', style: TextStyle(color: AppColors.muted)))
                : _loading
                    ? const Center(child: CircularProgressIndicator())
                    : _items.isEmpty
                        ? const Center(child: Text('لا يوجد مخزون في هذا المكان'))
                        : Container(
                            decoration: BoxDecoration(
                              border: Border.all(color: AppColors.border),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Column(children: [
                              const Padding(
                                padding: EdgeInsets.fromLTRB(12, 8, 12, 4),
                                child: Row(children: [
                                  SizedBox(width: 40),
                                  Expanded(child: Text('الصنف', style: head)),
                                  SizedBox(width: 100, child: Text('في المكان', style: head)),
                                  SizedBox(width: 120, child: Text('الكمية المحوَّلة', style: head)),
                                ]),
                              ),
                              const Divider(height: 1),
                              Expanded(
                                child: ListView.builder(
                                  itemCount: shown.length,
                                  itemBuilder: (context, k) {
                                    final i = shown[k];
                                    return InkWell(
                                      onTap: () => setState(() => i.picked = !i.picked),
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                                        child: Row(children: [
                                          SizedBox(
                                            width: 40,
                                            child: Checkbox(
                                              value: i.picked,
                                              onChanged: (v) => setState(() => i.picked = v ?? false),
                                            ),
                                          ),
                                          Expanded(
                                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                              Text(i.product.nameAr, overflow: TextOverflow.ellipsis),
                                              Text(
                                                [
                                                  i.product.code,
                                                  if ((i.product.modelNo ?? '').trim().isNotEmpty)
                                                    'موديل ${i.product.modelNo!.trim()}',
                                                ].join(' · '),
                                                style: const TextStyle(fontSize: 11, color: AppColors.muted),
                                              ),
                                            ]),
                                          ),
                                          SizedBox(width: 100, child: Text(formatQty(i.held))),
                                          SizedBox(
                                            width: 120,
                                            child: TextField(
                                              controller: i.qty,
                                              enabled: i.picked,
                                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                              decoration: const InputDecoration(isDense: true),
                                            ),
                                          ),
                                        ]),
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ]),
                          ),
          ),
        ]),
      ),
      actions: [
        Text('محدد: $picked صنف', style: const TextStyle(fontWeight: FontWeight.w700)),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text(Strings.close)),
        FilledButton.icon(
          onPressed: _saving || picked == 0 || _to == null ? null : _save,
          icon: const Icon(Icons.swap_horiz),
          label: Text('تحويل $picked صنف'),
        ),
      ],
    );
  }
}
