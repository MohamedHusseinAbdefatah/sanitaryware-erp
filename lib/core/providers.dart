import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'auth/auth_service.dart';
import 'auth/remember_service.dart';
import 'backup/backup_actions.dart';
import 'backup/backup_service.dart';
import 'db/database.dart';
import 'reports/report_service.dart';
import 'services/approval_service.dart';
import 'services/balance_service.dart';
import 'services/catalog_service.dart';
import 'services/buying_policy_service.dart';
import 'services/sale_preview_service.dart';
import 'services/selling_policy_service.dart';
import 'services/supplier_advance_service.dart';
import 'services/product_image_service.dart';
import 'services/stock_price_service.dart';
import 'services/expense_service.dart';
import 'services/ledger_service.dart';
import 'services/inventory_service.dart';
import 'services/location_service.dart';
import 'services/party_service.dart';
import 'services/payment_service.dart';
import 'services/price_list_import_service.dart';
import 'services/price_list_service.dart';
import 'services/product_service.dart';
import 'services/project_service.dart';
import 'services/project_task_service.dart';
import 'services/purchase_service.dart';
import 'services/purchase_order_service.dart';
import 'services/reservation_service.dart';
import 'services/return_service.dart';
import 'services/sales_order_service.dart';
import 'services/sales_service.dart';
import 'services/settings_service.dart';
import 'services/promotion_service.dart';
import 'services/statement_service.dart';
import 'services/stock_entry_service.dart';
import 'services/stock_service.dart';

/// Overridden in main.dart with the opened database.
final databaseProvider = Provider<AppDatabase>(
  (ref) => throw UnimplementedError('databaseProvider must be overridden'),
);

/// Overridden in main.dart with the real database file.
final databaseFileProvider = Provider<File>(
  (ref) => throw UnimplementedError('databaseFileProvider must be overridden'),
);

/// Overridden in main.dart with the backup folder.
final backupServiceProvider = Provider<BackupService>(
  (ref) => throw UnimplementedError('backupServiceProvider must be overridden'),
);

final authServiceProvider =
    Provider<AuthService>((ref) => AuthService(ref.watch(databaseProvider)));

final rememberServiceProvider =
    Provider<RememberService>((ref) => RememberService(ref.watch(databaseProvider)));

/// Overridden in main.dart with the file in the data folder.
final rememberStoreProvider = Provider<RememberStore>((ref) => RememberStore(null));

/// Whether "remember me" is allowed (the owner's setting).
final rememberEnabledProvider =
    FutureProvider.autoDispose<bool>((ref) => ref.watch(rememberServiceProvider).enabled());

final settingsServiceProvider =
    Provider<SettingsService>((ref) => SettingsService(ref.watch(databaseProvider)));

final backupActionsProvider = Provider<BackupActions>(
  (ref) => BackupActions(
    db: ref.watch(databaseProvider),
    backups: ref.watch(backupServiceProvider),
    databaseFile: ref.watch(databaseFileProvider),
  ),
);

final catalogServiceProvider =
    Provider<CatalogService>((ref) => CatalogService(ref.watch(databaseProvider)));

final productServiceProvider =
    Provider<ProductService>((ref) => ProductService(ref.watch(databaseProvider)));

final inventoryServiceProvider =
    Provider<InventoryService>((ref) => InventoryService(ref.watch(databaseProvider)));

final stockServiceProvider =
    Provider<StockService>((ref) => StockService(ref.watch(databaseProvider)));

final partyServiceProvider =
    Provider<PartyService>((ref) => PartyService(ref.watch(databaseProvider)));

final salesServiceProvider =
    Provider<SalesService>((ref) => SalesService(ref.watch(databaseProvider)));

final balanceServiceProvider =
    Provider<BalanceService>((ref) => BalanceService(ref.watch(databaseProvider)));

final paymentServiceProvider =
    Provider<PaymentService>((ref) => PaymentService(ref.watch(databaseProvider)));

final purchaseServiceProvider =
    Provider<PurchaseService>((ref) => PurchaseService(ref.watch(databaseProvider)));

final returnServiceProvider =
    Provider<ReturnService>((ref) => ReturnService(ref.watch(databaseProvider)));

final expenseServiceProvider =
    Provider<ExpenseService>((ref) => ExpenseService(ref.watch(databaseProvider)));

final statementServiceProvider =
    Provider<StatementService>((ref) => StatementService(ref.watch(databaseProvider)));

final reportServiceProvider =
    Provider<ReportService>((ref) => ReportService(ref.watch(databaseProvider)));

final approvalServiceProvider =
    Provider<ApprovalService>((ref) => ApprovalService(ref.watch(databaseProvider)));

final salesOrderServiceProvider =
    Provider<SalesOrderService>((ref) => SalesOrderService(ref.watch(databaseProvider)));

final purchaseOrderServiceProvider =
    Provider<PurchaseOrderService>((ref) => PurchaseOrderService(ref.watch(databaseProvider)));

final reservationServiceProvider =
    Provider<ReservationService>((ref) => ReservationService(ref.watch(databaseProvider)));

final locationServiceProvider =
    Provider<LocationService>((ref) => LocationService(ref.watch(databaseProvider)));

final priceListServiceProvider =
    Provider<PriceListService>((ref) => PriceListService(ref.watch(databaseProvider)));

final priceListImportServiceProvider =
    Provider<PriceListImportService>((ref) => PriceListImportService(ref.watch(databaseProvider)));

final stockPriceServiceProvider =
    Provider<StockPriceService>((ref) => StockPriceService(ref.watch(databaseProvider)));

final buyingPolicyServiceProvider =
    Provider<BuyingPolicyService>((ref) => BuyingPolicyService(ref.watch(databaseProvider)));

final sellingPolicyServiceProvider =
    Provider<SellingPolicyService>((ref) => SellingPolicyService(ref.watch(databaseProvider)));

final productImageServiceProvider =
    Provider<ProductImageService>((ref) => ProductImageService(ref.watch(databaseProvider)));

/// Thumbnails of the products that have a photo, by product id.
final productThumbsProvider = StreamProvider.autoDispose<Map<int, Uint8List>>(
    (ref) => ref.watch(productImageServiceProvider).watchThumbs());

final supplierAdvanceServiceProvider =
    Provider<SupplierAdvanceService>((ref) => SupplierAdvanceService(ref.watch(databaseProvider)));

/// Customer categories (retail, wholesale, projects, engineers...), by id.
final customerCategoriesProvider = StreamProvider.autoDispose<List<CustomerCategory>>(
    (ref) => ref.watch(sellingPolicyServiceProvider).watchCategories());

final salePreviewServiceProvider =
    Provider<SalePreviewService>((ref) => SalePreviewService(ref.watch(databaseProvider)));

final ledgerServiceProvider =
    Provider<LedgerService>((ref) => LedgerService(ref.watch(databaseProvider)));

final projectTaskServiceProvider =
    Provider<ProjectTaskService>((ref) => ProjectTaskService(ref.watch(databaseProvider)));

final stockEntryServiceProvider =
    Provider<StockEntryService>((ref) => StockEntryService(ref.watch(databaseProvider)));

final projectServiceProvider =
    Provider<ProjectService>((ref) => ProjectService(ref.watch(databaseProvider)));

final promotionServiceProvider =
    Provider<PromotionService>((ref) => PromotionService(ref.watch(databaseProvider)));
