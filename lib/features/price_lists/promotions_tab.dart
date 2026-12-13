part of 'price_lists_screen.dart';

final _promotionsProvider = FutureProvider.autoDispose<List<PromotionRow>>(
    (ref) => ref.watch(promotionServiceProvider).list());

String _bpText(int bp) => bp % 100 == 0 ? '${bp ~/ 100}' : (bp / 100).toStringAsFixed(2).replaceAll(RegExp(r'0$'), '');

/// «العروض»: a discount for a period (all products, a brand, or chosen
/// products) and bundles (chosen products bought together). The sale screen
/// applies them by itself on the invoice's day.
class _PromotionsTab extends ConsumerWidget {
  const _PromotionsTab();

  Future<void> _edit(BuildContext context, WidgetRef ref, [PromotionRow? row]) async {
    final saved = await showDialog<bool>(context: context, builder: (_) => _PromotionDialog(row: row));
    if (saved == true) ref.invalidate(_promotionsProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider);
    final canEdit = (user?.isAdmin ?? false) || (user?.can(Perm.catalog) ?? false);
    final rows = ref.watch(_promotionsProvider);
    final today = DateTime.now();
    final day = DateTime(today.year, today.month, today.day);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(children: [
          const Expanded(
            child: Text(
              'خصم لفترة (على كل الأصناف أو ماركة أو أصناف تختارها) أو باكدج (أصناف تُشترى مع بعض). '
              'فاتورة البيع تطبّق العرض الساري في يومها تلقائياً، ويظهر تحت الصنف.',
              style: TextStyle(color: AppColors.muted),
            ),
          ),
          if (canEdit)
            FilledButton.icon(
              onPressed: () => _edit(context, ref),
              icon: const Icon(Icons.add),
              label: const Text('عرض جديد'),
            ),
        ]),
        const SizedBox(height: 12),
        rows.when(
          loading: () => const LinearProgressIndicator(),
          error: (e, _) => Text('$e'),
          data: (list) {
            if (list.isEmpty) {
              return const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: Text('لا توجد عروض بعد')),
              );
            }
            return Column(children: [
              for (final r in list)
                Card(
                  child: ListTile(
                    leading: Icon(
                      r.promotion.kind == PromotionKind.bundle ? Icons.inventory_2_outlined : Icons.local_offer_outlined,
                      color: AppColors.good,
                    ),
                    title: Text('${r.promotion.name} — خصم ${_bpText(r.promotion.discountBp)}%'),
                    subtitle: Text(
                      '${formatDate(r.promotion.startsOn)} إلى ${formatDate(r.promotion.endsOn)} · ${r.scope}',
                    ),
                    trailing: Wrap(spacing: 4, crossAxisAlignment: WrapCrossAlignment.center, children: [
                      _statusPill(r.promotion, day),
                      if (canEdit) ...[
                        IconButton(
                          tooltip: 'تعديل',
                          onPressed: () => _edit(context, ref, r),
                          icon: const Icon(Icons.edit_outlined),
                        ),
                        IconButton(
                          tooltip: r.promotion.isActive ? 'إيقاف' : 'تشغيل',
                          onPressed: () async {
                            await runGuarded(context, () async {
                              await ref.read(promotionServiceProvider).setActive(r.promotion.id, !r.promotion.isActive,
                                  user: ref.read(currentUserProvider)!);
                              return true;
                            });
                            ref.invalidate(_promotionsProvider);
                          },
                          icon: Icon(r.promotion.isActive ? Icons.pause_circle_outline : Icons.play_circle_outline),
                        ),
                        IconButton(
                          tooltip: 'حذف',
                          onPressed: () async {
                            final yes = await confirmAction(context,
                                title: 'حذف العرض «${r.promotion.name}»؟',
                                message: 'الفواتير المسجلة لا تتغير.',
                                destructive: true);
                            if (!yes || !context.mounted) return;
                            await runGuarded(context, () async {
                              await ref
                                  .read(promotionServiceProvider)
                                  .delete(r.promotion.id, user: ref.read(currentUserProvider)!);
                              return true;
                            });
                            ref.invalidate(_promotionsProvider);
                          },
                          icon: const Icon(Icons.delete_outline, color: AppColors.bad),
                        ),
                      ],
                    ]),
                  ),
                ),
            ]);
          },
        ),
      ],
    );
  }

  Widget _statusPill(Promotion p, DateTime day) {
    final (text, color) = !p.isActive
        ? ('موقوف', AppColors.muted)
        : day.isBefore(p.startsOn)
            ? ('لم يبدأ', AppColors.info)
            : day.isAfter(p.endsOn)
                ? ('انتهى', AppColors.muted)
                : ('ساري', AppColors.good);
    return Chip(label: Text(text, style: TextStyle(color: color)), visualDensity: VisualDensity.compact);
  }
}

class _PromotionDialog extends ConsumerStatefulWidget {
  const _PromotionDialog({this.row});

  final PromotionRow? row;

  @override
  ConsumerState<_PromotionDialog> createState() => _PromotionDialogState();
}

class _PromoProduct {
  _PromoProduct(this.id, this.name, int qty) : qty = TextEditingController(text: formatQty(qty));
  final int id;
  final String name;
  final TextEditingController qty;
}

class _PromotionDialogState extends ConsumerState<_PromotionDialog> {
  late final Promotion? _p = widget.row?.promotion;
  late final _name = TextEditingController(text: _p?.name ?? '');
  late final _percent = TextEditingController(text: _p == null ? '' : _bpText(_p.discountBp));
  late String _kind = _p?.kind ?? PromotionKind.discount;
  late DateTime _from = _p?.startsOn ?? DateTime.now();
  late DateTime _to = _p?.endsOn ?? DateTime.now().add(const Duration(days: 30));
  // 'all', 'brand' or 'products' (a discount only).
  late String _scope = widget.row == null
      ? 'all'
      : widget.row!.items.isNotEmpty
          ? 'products'
          : _p!.brandId != null
              ? 'brand'
              : 'all';
  late int? _brandId = _p?.brandId;
  late final List<_PromoProduct> _products = [
    for (final i in widget.row?.items ?? const <PromotionItemRow>[]) _PromoProduct(i.item.productId, i.productName, i.item.qty),
  ];

  @override
  void dispose() {
    _name.dispose();
    _percent.dispose();
    for (final p in _products) {
      p.qty.dispose();
    }
    super.dispose();
  }

  Future<void> _pickDate(bool from) async {
    final d = await showDatePicker(
      context: context,
      initialDate: from ? _from : _to,
      firstDate: DateTime(2020),
      lastDate: DateTime(2100),
    );
    if (d != null) setState(() => from ? _from = d : _to = d);
  }

  Future<void> _save() async {
    final bpRaw = double.tryParse(_percent.text.trim().replaceAll('٫', '.'));
    final bundle = _kind == PromotionKind.bundle;
    final items = <PromotionItemInput>[];
    if (bundle || _scope == 'products') {
      for (final p in _products) {
        final q = bundle ? parseQty(p.qty.text, allowDecimal: true) : qtyScale;
        if (q == null) {
          await showMessage(context, 'كمية غير صحيحة: ${p.name}');
          return;
        }
        items.add(PromotionItemInput(p.id, qty: q));
      }
    }
    final ok = await runGuarded(context, () async {
      await ref.read(promotionServiceProvider).save(
            PromotionInput(
              name: _name.text,
              kind: _kind,
              discountBp: bpRaw == null ? 0 : (bpRaw * 100).round(),
              startsOn: _from,
              endsOn: _to,
              brandId: !bundle && _scope == 'brand' ? _brandId : null,
              items: items,
            ),
            id: _p?.id,
            user: ref.read(currentUserProvider)!,
          );
      return true;
    });
    if (ok == true && mounted) Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final bundle = _kind == PromotionKind.bundle;
    final brands = ref.watch(_brandsProvider).valueOrNull ?? const <Brand>[];
    final showProducts = bundle || _scope == 'products';
    return AlertDialog(
      title: Text(_p == null ? 'عرض جديد' : 'تعديل العرض'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: PromotionKind.discount, icon: Icon(Icons.local_offer_outlined), label: Text('خصم لفترة')),
                ButtonSegment(value: PromotionKind.bundle, icon: Icon(Icons.inventory_2_outlined), label: Text('باكدج')),
              ],
              selected: {_kind},
              onSelectionChanged: (s) => setState(() => _kind = s.first),
            ),
            const SizedBox(height: 12),
            TextField(controller: _name, decoration: const InputDecoration(labelText: 'اسم العرض')),
            const SizedBox(height: 8),
            TextField(
              controller: _percent,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(
                labelText: bundle ? 'خصم الباكدج %' : 'نسبة الخصم %',
                helperText: 'تُضاف فوق خصم العميل المعتاد',
              ),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _pickDate(true),
                  icon: const Icon(Icons.event),
                  label: Text('من ${formatDate(_from)}'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _pickDate(false),
                  icon: const Icon(Icons.event),
                  label: Text('إلى ${formatDate(_to)}'),
                ),
              ),
            ]),
            const SizedBox(height: 12),
            if (!bundle) ...[
              const Text('على:'),
              Wrap(spacing: 8, children: [
                for (final (v, l) in const [('all', 'كل الأصناف'), ('brand', 'ماركة'), ('products', 'أصناف محددة')])
                  ChoiceChip(label: Text(l), selected: _scope == v, onSelected: (_) => setState(() => _scope = v)),
              ]),
              if (_scope == 'brand')
                DropdownButtonFormField<int>(
                  initialValue: brands.any((b) => b.id == _brandId) ? _brandId : null,
                  decoration: const InputDecoration(labelText: 'الماركة'),
                  items: [for (final b in brands) DropdownMenuItem(value: b.id, child: Text(b.name))],
                  onChanged: (v) => setState(() => _brandId = v),
                ),
            ] else
              const Text('الخصم يُطبَّق على أصناف الباكدج لما تكون كلها في الفاتورة بالكميات دي أو أكثر.',
                  style: TextStyle(color: AppColors.muted)),
            if (showProducts) ...[
              const SizedBox(height: 8),
              ProductSearchField(
                autofocus: false,
                onSelected: (r) {
                  if (_products.any((p) => p.id == r.product.id)) return;
                  setState(() => _products.add(_PromoProduct(r.product.id, r.product.nameAr, qtyScale)));
                },
              ),
              for (final p in _products)
                Row(children: [
                  Expanded(child: Text(p.name)),
                  if (bundle)
                    SizedBox(
                      width: 90,
                      child: TextField(
                        controller: p.qty,
                        decoration: const InputDecoration(labelText: 'الكمية', isDense: true),
                      ),
                    ),
                  IconButton(
                    onPressed: () => setState(() {
                      _products.remove(p);
                      p.qty.dispose();
                    }),
                    icon: const Icon(Icons.close),
                  ),
                ]),
            ],
          ]),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
        FilledButton(onPressed: _save, child: const Text('حفظ')),
      ],
    );
  }
}
