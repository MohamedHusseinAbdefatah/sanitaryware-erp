import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/auth/auth_service.dart';
import '../../core/auth/session.dart';
import '../../core/providers.dart';
import '../../core/services/product_service.dart';
import 'product_form_dialog.dart';

/// "صنف جديد" beside a document's product search: adds a product that is not
/// in the list yet without leaving the invoice, then hands it to [onAdded] so
/// it goes straight onto the lines. Shown to those who may add products.
class NewProductButton extends ConsumerWidget {
  const NewProductButton({super.key, required this.onAdded});

  final ValueChanged<ProductRow> onAdded;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider);
    if (!(user?.can(Perm.catalog) ?? false)) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 8),
      child: OutlinedButton.icon(
        onPressed: () async {
          final id = await showProductForm(context);
          if (id == null) return;
          final row = await ref.read(productServiceProvider).row(id);
          onAdded(row);
        },
        icon: const Icon(Icons.add_box_outlined),
        label: const Text('صنف جديد'),
      ),
    );
  }
}
