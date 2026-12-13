import 'package:drift/drift.dart';

// All money columns are INTEGER PIASTRES (100 piastres = 1 EGP).
// All quantity columns are INTEGER THOUSANDTHS of a unit (1000 = 1 piece,
// 1500 = 1.5 meters); see lib/core/quantity.dart. Unit prices and costs are
// per whole unit.
// Financial records are never hard-deleted: they carry a `status`.

mixin Timestamps on Table {
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();
}

class Users extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get username => text().unique()();
  TextColumn get passwordHash => text()();
  TextColumn get salt => text()();
  TextColumn get fullName => text()();
  // 'admin' or 'cashier'
  TextColumn get role => text().withDefault(const Constant('cashier'))();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
}

@DataClassName('AppSetting')
class AppSettings extends Table {
  TextColumn get keyName => text()();
  TextColumn get val => text()();

  @override
  Set<Column> get primaryKey => {keyName};
}

class Categories extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get nameAr => text()();
  IntColumn get parentId => integer().nullable().references(Categories, #id)();
}

class Brands extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
}

class Units extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get nameAr => text()();
  // True for units sold in fractions (meter); false for piece, box, set.
  BoolColumn get allowDecimal => boolean().withDefault(const Constant(false))();
}

@TableIndex(name: 'idx_products_name_ar', columns: {#nameAr})
@TableIndex(name: 'idx_products_match_key', columns: {#matchKey})
class Products extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  // Blueprint 3.1: the internal Product ID. It never changes once given.
  TextColumn get code => text().unique()();
  // The maker's own code, kept as text so leading zeros, letters and hyphens
  // survive. Empty when the item has no maker's code.
  TextColumn get manufacturerCode => text().withDefault(const Constant(''))();
  // manufacturerCode normalized for search and for stopping duplicates.
  TextColumn get matchKey => text().withDefault(const Constant(''))();
  TextColumn get nameAr => text()();
  TextColumn get description => text().nullable()();
  IntColumn get categoryId => integer().nullable().references(Categories, #id)();
  IntColumn get subcategoryId => integer().nullable().references(Categories, #id)();
  IntColumn get brandId => integer().nullable().references(Brands, #id)();
  TextColumn get series => text().nullable()();
  TextColumn get dimensions => text().nullable()();
  // Color or variant.
  TextColumn get variant => text().nullable()();
  TextColumn get finish => text().nullable()();
  IntColumn get unitId => integer().nullable().references(Units, #id)();
  TextColumn get barcode => text().nullable()();
  TextColumn get technicalSpecs => text().nullable()();
  // Filled only when verified: 'inclusive' or 'exclusive', and the rate.
  TextColumn get vatBasis => text().nullable()();
  IntColumn get vatRateBp => integer().nullable()();
  // No price, cost or balance here (blueprint 3.1): prices live in price list
  // versions, cost in FIFO layers, quantities in stock movements.
  // Thousandths, like every quantity.
  IntColumn get minStock => integer().withDefault(const Constant(0))();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  TextColumn get notes => text().nullable()();
  // Schema 20: the maker's model number, when the list gives one apart from
  // the code (e.g. "Model No."). Searchable; never part of the name.
  TextColumn get modelNo => text().nullable()();
  // Schema 21: a product the shop does not stock, made for one customer's
  // order (صنف تحت الطلب). Kept out of the stock lists; bought from the
  // supplier when ordered and sent to the customer direct.
  BoolColumn get specialOrder => boolean().withDefault(const Constant(false))();
}

// Where stock is kept (schema 4). Id 1 is the main warehouse and always exists.
class Locations extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  // 'warehouse', 'showroom_display', 'showroom_storage' or 'other'
  TextColumn get kind => text().withDefault(const Constant('warehouse'))();
  // Only sellable locations count as available to sell.
  BoolColumn get isSellable => boolean().withDefault(const Constant(true))();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
}

// FIFO cost layers (schema 4): one layer per receipt of a product in a
// location. A sale takes from the oldest layer first.
@TableIndex(name: 'idx_cost_layers_fifo', columns: {#productId, #locationId, #receivedAt})
class CostLayers extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get productId => integer().references(Products, #id)();
  IntColumn get locationId => integer().references(Locations, #id)();
  // Thousandths. qtyRemaining counts down as the layer is used.
  IntColumn get qtyReceived => integer()();
  IntColumn get qtyRemaining => integer()();
  // Piastres per whole unit.
  IntColumn get unitCost => integer()();
  DateTimeColumn get receivedAt => dateTime()();
  IntColumn get supplierId => integer().nullable().references(Suppliers, #id)();
  // 'opening', 'purchase', 'transfer', 'adjustment', 'return'
  TextColumn get sourceType => text().nullable()();
  IntColumn get sourceId => integer().nullable()();
  // The list version this stock came in under, and its list price then: how
  // old-price and new-price stock are told apart. Null = not known; never guessed.
  IntColumn get priceListId => integer().nullable()();
  IntColumn get listPrice => integer().nullable()();
}

// Which layers each use of stock took, so cost of goods sold is exact.
@TableIndex(name: 'idx_layer_consumptions_ref', columns: {#refType, #refId})
class LayerConsumptions extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get layerId => integer().references(CostLayers, #id)();
  // Thousandths. Negative when a use is reversed.
  IntColumn get qty => integer()();
  IntColumn get unitCost => integer()();
  // 'sale', 'transfer', 'adjustment', ...
  TextColumn get refType => text()();
  IntColumn get refId => integer().nullable()();
  DateTimeColumn get date => dateTime().withDefault(currentDateAndTime)();
}

// One dated version of an official price list (blueprint 3.3). The id is the
// Price List ID. A later price is a new version; old rows are never overwritten.
class PriceLists extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  // Required by the service; null only on lists brought over from before
  // schema 11, which stay pending until someone reviews them.
  IntColumn get brandId => integer().nullable().references(Brands, #id)();
  // One brand may have several lists: ceramic, bathtubs, premium, economic...
  TextColumn get listType => text()();
  // 1, 2, 3... within one brand and list type.
  IntColumn get versionNo => integer().withDefault(const Constant(1))();
  TextColumn get currency => text().withDefault(const Constant('EGP'))();
  DateTimeColumn get effectiveFrom => dateTime()();
  // Null while open. The next full version closes it.
  DateTimeColumn get effectiveTo => dateTime().nullable()();
  DateTimeColumn get importDate => dateTime()();
  TextColumn get sourceFile => text().nullable()();
  TextColumn get sourcePages => text().nullable()();
  // Rows on the source, including those stopped for review.
  IntColumn get rowCount => integer().withDefault(const Constant(0))();
  // 'inclusive', 'exclusive' or 'unverified'. Set only after checking the source.
  TextColumn get vatStatus => text().withDefault(const Constant('unverified'))();
  IntColumn get vatRateBp => integer().nullable()();
  // 'active', 'pending_review' (not usable yet), 'inactive' (switched off by
  // the owner, can be switched on again) or 'withdrawn' (a mistake, for good).
  // Only 'active' prices new documents; every status stays on record.
  TextColumn get status => text().withDefault(const Constant('active'))();
  // Set only on lists made from the old per-level product prices: such a list
  // prices one pricing type only.
  TextColumn get pricingTypeOnly => text().nullable()();
  TextColumn get note => text().nullable()();
  // Schema 20: the owner's grouping (فاخر، متوسط، اقتصادي...) and through it
  // the usual buying discount on the list.
  IntColumn get categoryId => integer().nullable()();
}

// Schema 20: a kind of price list the owner names (فاخر، متوسط، اقتصادي...),
// with the discount usually got when buying from a list of that kind. A
// supplier's own recorded discount on the list comes first. Changing it never
// changes an invoice already saved: each line keeps the discount it used.
class PriceListCategories extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().unique()();
  // Basis points: 1000 = 10%.
  IntColumn get buyingDiscountBp => integer().withDefault(const Constant(0))();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  TextColumn get note => text().nullable()();
}

// One row of a version. A row that could not be matched safely stays 'review'
// and is never used for pricing until a person resolves it.
@TableIndex(name: 'idx_price_list_items_list', columns: {#priceListId})
@TableIndex(name: 'idx_price_list_items_product', columns: {#productId})
class PriceListItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get priceListId => integer().references(PriceLists, #id)();
  IntColumn get productId => integer().nullable().references(Products, #id)();
  TextColumn get manufacturerCode => text().withDefault(const Constant(''))();
  TextColumn get name => text()();
  TextColumn get variant => text().nullable()();
  // Piastres per unit. Null only on a review row whose price is missing or
  // unreadable: a price is never made up.
  IntColumn get price => integer().nullable()();
  // Pieces in a carton or pack, if sold that way.
  IntColumn get packSize => integer().nullable()();
  // 'ok', 'review' or 'skipped'.
  TextColumn get status => text().withDefault(const Constant('ok'))();
  TextColumn get reviewReason => text().nullable()();
  // The row number on the source file.
  IntColumn get sourceRow => integer().nullable()();
  // Schema 20: the model number as the list printed it.
  TextColumn get modelNo => text().nullable()();
}

// What a supplier gives us (blueprint 3.4): Supplier + Brand + Price List, then
// scope. A product rule beats a category rule, which beats an "all" rule.
// Independent of selling policies: changing one never touches the other.
@TableIndex(name: 'idx_buying_policies_supplier', columns: {#supplierId})
class BuyingPolicies extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get supplierId => integer().references(Suppliers, #id)();
  // Required by the service; null only on rules brought over from before
  // schema 11, which stay inactive until reviewed.
  IntColumn get brandId => integer().nullable().references(Brands, #id)();
  IntColumn get priceListId => integer().nullable().references(PriceLists, #id)();
  // 'all', 'category' or 'product'
  TextColumn get scope => text()();
  IntColumn get categoryId => integer().nullable().references(Categories, #id)();
  IntColumn get productId => integer().nullable().references(Products, #id)();
  // Basis points: 2100 = 21%. The two add up.
  IntColumn get baseDiscountBp => integer().withDefault(const Constant(0))();
  IntColumn get extraDiscountBp => integer().withDefault(const Constant(0))();
  DateTimeColumn get validFrom => dateTime().nullable()();
  DateTimeColumn get validTo => dateTime().nullable()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  TextColumn get note => text().nullable()();
}

// A group of customers the shop prices alike (schema 13): retail, wholesale,
// projects, engineers... The owner names them. Each has a usual discount.
class CustomerCategories extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text().unique()();
  IntColumn get discountBp => integer().withDefault(const Constant(0))();
  // The old fixed pricing type ('b2c', 'b2b', 'project') for the three
  // categories made from the old price levels; lists limited to one use it.
  TextColumn get legacyType => text().nullable()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
}

// A special selling discount (schema 13): customer category + brand (null =
// every brand), then scope. A product rule beats a category rule, which beats
// an "all" rule. It is not tied to a price list version, so it holds for
// every new list. Before schema 13 a rule was tied to one version and one of
// three pricing types; those two columns are kept for the record only.
@TableIndex(name: 'idx_selling_policies_customer_category', columns: {#customerCategoryId})
class SellingPolicies extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get customerCategoryId => integer().references(CustomerCategories, #id)();
  IntColumn get brandId => integer().nullable().references(Brands, #id)();
  IntColumn get priceListId => integer().nullable().references(PriceLists, #id)();
  TextColumn get pricingType => text().nullable()();
  // 'all', 'category' or 'product'
  TextColumn get scope => text()();
  IntColumn get categoryId => integer().nullable().references(Categories, #id)();
  IntColumn get productId => integer().nullable().references(Products, #id)();
  IntColumn get discountBp => integer().withDefault(const Constant(0))();
  // Limits: going past either needs a manager's approval. Null = not set.
  IntColumn get maxDiscountBp => integer().nullable()();
  IntColumn get minMarginBp => integer().nullable()();
  DateTimeColumn get validFrom => dateTime().nullable()();
  DateTimeColumn get validTo => dateTime().nullable()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  TextColumn get note => text().nullable()();
}

// Stock held back for a customer (schema 7). Reserved stock is still in the
// warehouse; it just is not available to promise to anyone else.
@TableIndex(name: 'idx_reservations_product', columns: {#productId})
class Reservations extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get productId => integer().references(Products, #id)();
  IntColumn get customerId => integer().nullable().references(Customers, #id)();
  IntColumn get locationId => integer().withDefault(const Constant(1))();
  // Thousandths of a unit.
  IntColumn get qty => integer()();
  // 'active', 'released' (given back) or 'fulfilled' (sold)
  TextColumn get status => text().withDefault(const Constant('active'))();
  DateTimeColumn get expiresAt => dateTime().nullable()();
  TextColumn get note => text().nullable()();
  // Schema 15: the customer order line it holds stock for. Reservations are
  // made by confirming a sales order and by receiving goods ordered for it.
  IntColumn get salesOrderLineId => integer().nullable()();
}

// Money paid to a supplier ahead (schema 15), locked to the price lists of
// the chosen brands in force that day and their discounts. Goods are taken
// against it later at those prices, whatever lists come after.
class SupplierAdvances extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  IntColumn get supplierId => integer().references(Suppliers, #id)();
  DateTimeColumn get date => dateTime()();
  IntColumn get amount => integer()();
  IntColumn get paymentId => integer().references(Payments, #id)();
  // 'active' or 'cancelled'
  TextColumn get status => text().withDefault(const Constant('active'))();
  TextColumn get note => text().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
}

// ---------------------------------------------------------------- accounting
// Schema 17: a real double-entry ledger. Every posted document makes one
// balanced entry, built from the document itself; manual entries are for
// capital, loans, drawings, depreciation and corrections only.

/// One account of the chart: assets, liabilities, equity, income, expenses.
class Accounts extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get code => text().unique()();
  TextColumn get nameAr => text()();
  // 'asset', 'liability', 'equity', 'income' or 'expense'
  TextColumn get kind => text()();
  IntColumn get parentId => integer().nullable()();
  // A heading that groups accounts; nothing is posted to it.
  BoolColumn get isGroup => boolean().withDefault(const Constant(false))();
  // Set on the accounts the program posts to by itself ('cash', 'ar', ...).
  TextColumn get systemKey => text().nullable().unique()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  TextColumn get note => text().nullable()();
}

@TableIndex(name: 'idx_journal_entries_ref', columns: {#refType, #refId}, unique: true)
@TableIndex(name: 'idx_journal_entries_date', columns: {#date})
class JournalEntries extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  DateTimeColumn get date => dateTime()();
  // 'auto' (from a document) or 'manual'
  TextColumn get source => text()();
  // The document it comes from; null for a manual entry.
  TextColumn get refType => text().nullable()();
  IntColumn get refId => integer().nullable()();
  TextColumn get memo => text().nullable()();
  // 'posted' or 'void' (its document was cancelled)
  TextColumn get status => text().withDefault(const Constant('posted'))();
  IntColumn get createdBy => integer().nullable()();
}

@TableIndex(name: 'idx_journal_lines_entry', columns: {#entryId})
@TableIndex(name: 'idx_journal_lines_account', columns: {#accountId})
class JournalLines extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get entryId => integer().references(JournalEntries, #id)();
  IntColumn get accountId => integer().references(Accounts, #id)();
  // Piastres; one of the two is zero.
  IntColumn get debit => integer().withDefault(const Constant(0))();
  IntColumn get credit => integer().withDefault(const Constant(0))();
  // The customer or supplier the line is about (receivables, payables).
  TextColumn get partyType => text().nullable()();
  IntColumn get partyId => integer().nullable()();
  IntColumn get projectId => integer().nullable()();
  TextColumn get memo => text().nullable()();
}

/// Documents whose entry must be built again; filled by database triggers,
/// so no way of changing a document can skip the ledger.
class LedgerQueue extends Table {
  TextColumn get refType => text()();
  IntColumn get refId => integer()();

  @override
  Set<Column> get primaryKey => {refType, refId};
}

// ------------------------------------------------------------------ projects
// Schema 17: a project gathers a customer's need (the BOQ), its quotations,
// orders, purchases, deliveries, collections, costs and profit.

class Projects extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get code => text().unique()();
  TextColumn get name => text()();
  IntColumn get customerId => integer().nullable().references(Customers, #id)();
  TextColumn get location => text().nullable()();
  TextColumn get contactName => text().nullable()();
  TextColumn get contactPhone => text().nullable()();
  DateTimeColumn get startDate => dateTime().nullable()();
  DateTimeColumn get endDate => dateTime().nullable()();
  // 'lead', 'active', 'on_hold', 'done' or 'cancelled'
  TextColumn get status => text().withDefault(const Constant('active'))();
  IntColumn get contractValue => integer().withDefault(const Constant(0))();
  TextColumn get paymentTerms => text().nullable()();
  TextColumn get notes => text().nullable()();
}

/// One line of a project's bill of quantities: what the site needs.
class ProjectBoqLines extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get projectId => integer().references(Projects, #id)();
  IntColumn get productId => integer().nullable().references(Products, #id)();
  TextColumn get description => text()();
  // Thousandths.
  IntColumn get qtyRequired => integer()();
  IntColumn get preferredSupplierId => integer().nullable().references(Suppliers, #id)();
  DateTimeColumn get neededBy => dateTime().nullable()();
  TextColumn get notes => text().nullable()();
}

/// A product's photo (schema 16), kept inside the database so backups and
/// restores carry it. Stored shrunk to a small JPEG; one per product.
class ProductImages extends Table {
  IntColumn get productId => integer().references(Products, #id)();
  BlobColumn get bytes => blob()();
  // A small copy for lists.
  BlobColumn get thumb => blob()();
  IntColumn get width => integer()();
  IntColumn get height => integer()();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {productId};
}

/// One locked list of an advance: a brand and the version in force that day.
class SupplierAdvanceLists extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get advanceId => integer().references(SupplierAdvances, #id)();
  IntColumn get brandId => integer().references(Brands, #id)();
  IntColumn get priceListId => integer().references(PriceLists, #id)();
}

// Purchase orders (schema 8). The price is frozen when the order is approved;
// each receipt becomes an ordinary purchase invoice.
// Status: draft, approved, partly_received, received, cancelled.
class PurchaseOrders extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  IntColumn get supplierId => integer().references(Suppliers, #id)();
  TextColumn get status => text().withDefault(const Constant('draft'))();
  DateTimeColumn get orderDate => dateTime()();
  DateTimeColumn get expectedDate => dateTime().nullable()();
  TextColumn get notes => text().nullable()();
  IntColumn get approvedBy => integer().nullable().references(Users, #id)();
  DateTimeColumn get approvedAt => dateTime().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
  // Schema 17: bought for this project.
  IntColumn get projectId => integer().nullable()();
}

@TableIndex(name: 'idx_po_lines_order', columns: {#orderId})
class PurchaseOrderLines extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get orderId => integer().references(PurchaseOrders, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  // Thousandths of a unit.
  IntColumn get qty => integer()();
  IntColumn get qtyReceived => integer().withDefault(const Constant(0))();
  // Copied at approval (the price lock); 0 / null until then.
  IntColumn get priceListId => integer().nullable()();
  IntColumn get listPrice => integer().nullable()();
  IntColumn get buyingPolicyId => integer().nullable()();
  // The policy's base discount, and its extra purchase discount.
  IntColumn get discountBp => integer().withDefault(const Constant(0))();
  IntColumn get extraDiscountBp => integer().withDefault(const Constant(0))();
  IntColumn get unitCost => integer().withDefault(const Constant(0))();
  // Schema 15: ordered for this customer order line; received goods are
  // reserved for that customer.
  IntColumn get salesOrderLineId => integer().nullable()();
  // Schema 18: refused at receiving (never in stock).
  IntColumn get qtyRejected => integer().withDefault(const Constant(0))();
}

class PurchaseOrderReceipts extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get orderId => integer().references(PurchaseOrders, #id)();
  IntColumn get invoiceId => integer().references(PurchaseInvoices, #id)();
  DateTimeColumn get receivedAt => dateTime()();
}

// Sales orders (schema 9). Confirming locks the price; each delivery becomes
// an ordinary sales invoice.
// Status: draft, confirmed, partly_delivered, delivered, cancelled.
class SalesOrders extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  IntColumn get customerId => integer().references(Customers, #id)();
  // 'showroom', 'shopify', 'whatsapp', 'phone' or 'project'
  TextColumn get channel => text().withDefault(const Constant('showroom'))();
  TextColumn get status => text().withDefault(const Constant('draft'))();
  DateTimeColumn get orderDate => dateTime()();
  TextColumn get notes => text().nullable()();
  // Order id in the outside system (Shopify ...); stops duplicate imports.
  TextColumn get externalId => text().nullable()();
  IntColumn get confirmedBy => integer().nullable().references(Users, #id)();
  DateTimeColumn get confirmedAt => dateTime().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
  // Schema 17: for this project.
  IntColumn get projectId => integer().nullable()();
  // Schema 18: a quotation's last valid day and its revision chain.
  DateTimeColumn get validUntil => dateTime().nullable()();
  IntColumn get revision => integer().withDefault(const Constant(0))();
  IntColumn get revisedFromId => integer().nullable()();
}

@TableIndex(name: 'idx_so_lines_order', columns: {#orderId})
class SalesOrderLines extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get orderId => integer().references(SalesOrders, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  // Thousandths of a unit.
  IntColumn get qty => integer()();
  IntColumn get qtyDelivered => integer().withDefault(const Constant(0))();
  // Basis points, typed on the order (the negotiation).
  IntColumn get extraDiscountBp => integer().withDefault(const Constant(0))();
  // Copied at confirmation (the price lock); 0 / null until then. The order
  // keeps the version it was approved on, whatever comes later.
  IntColumn get priceListId => integer().nullable()();
  IntColumn get listPrice => integer().withDefault(const Constant(0))();
  TextColumn get pricingType => text().nullable()();
  IntColumn get sellingPolicyId => integer().nullable()();
  IntColumn get policyDiscountBp => integer().withDefault(const Constant(0))();
  IntColumn get customerDiscountBp => integer().withDefault(const Constant(0))();
  TextColumn get vatStatus => text().nullable()();
  IntColumn get vatRateBp => integer().nullable()();
  IntColumn get unitPrice => integer().withDefault(const Constant(0))();
  // Schema 21: a special order line goes from this supplier straight to the
  // customer at this estimated cost (piastres per unit) when delivered.
  IntColumn get directSupplierId => integer().nullable()();
  IntColumn get directUnitCost => integer().withDefault(const Constant(0))();
}

class SalesOrderDeliveries extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get orderId => integer().references(SalesOrders, #id)();
  IntColumn get invoiceId => integer().references(SalesInvoices, #id)();
  DateTimeColumn get deliveredAt => dateTime()();
}

// Every exception a manager allowed (schema 10).
// kind: extra_discount, below_cost or price_override.
@TableIndex(name: 'idx_approvals_doc', columns: {#docType, #docId})
class Approvals extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get kind => text()();
  TextColumn get docType => text()();
  IntColumn get docId => integer()();
  IntColumn get requestedBy => integer().nullable().references(Users, #id)();
  IntColumn get approvedBy => integer().nullable().references(Users, #id)();
  TextColumn get reason => text()();
}

// Source of truth for stock: current stock = SUM(qty) per product.
// Types: opening, purchase, sale, sale_return, purchase_return, adjustment
@TableIndex(name: 'idx_stock_movements_product', columns: {#productId})
class StockMovements extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get productId => integer().references(Products, #id)();
  TextColumn get type => text()();
  // Thousandths. Positive adds stock, negative removes it.
  IntColumn get qty => integer()();
  IntColumn get unitCost => integer().withDefault(const Constant(0))();
  TextColumn get refType => text().nullable()();
  IntColumn get refId => integer().nullable()();
  DateTimeColumn get date => dateTime().withDefault(currentDateAndTime)();
  TextColumn get note => text().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
  // Where the stock is (schema 4). 1 is the main warehouse.
  IntColumn get locationId => integer().withDefault(const Constant(1))();
}

class Customers extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get phone => text().nullable()();
  TextColumn get address => text().nullable()();
  IntColumn get openingBalance => integer().withDefault(const Constant(0))();
  IntColumn get creditLimit => integer().withDefault(const Constant(0))();
  // Before schema 13: 'retail', 'wholesale' or 'contractor'. Now the
  // customer's category says how they are priced; this stays for the record.
  TextColumn get priceLevel => text().withDefault(const Constant('retail'))();
  IntColumn get categoryId => integer().nullable().references(CustomerCategories, #id)();
  /// Customer's usual discount in basis points (1000 = 10%); 0 = none.
  IntColumn get discountBp => integer().withDefault(const Constant(0))();
  TextColumn get notes => text().nullable()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  // Schema 19 (blueprint 6.1): email, tax number and payment terms (days
  // from the invoice to its due date; 0 = due at once).
  TextColumn get email => text().nullable()();
  TextColumn get taxNumber => text().nullable()();
  IntColumn get paymentTermsDays => integer().withDefault(const Constant(0))();
}

/// Schema 19: the people to deal with at a customer (a company or contractor).
class CustomerContacts extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get customerId => integer().references(Customers, #id)();
  TextColumn get name => text()();
  TextColumn get role => text().nullable()();
  TextColumn get phone => text().nullable()();
  TextColumn get email => text().nullable()();
}

class Suppliers extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get phone => text().nullable()();
  TextColumn get address => text().nullable()();
  IntColumn get openingBalance => integer().withDefault(const Constant(0))();
  TextColumn get notes => text().nullable()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  // Schema 19: email, tax number, and the usual days from order to delivery
  // (used by purchase planning; 0 = not known).
  TextColumn get email => text().nullable()();
  TextColumn get taxNumber => text().nullable()();
  IntColumn get leadTimeDays => integer().withDefault(const Constant(0))();
}

@TableIndex(name: 'idx_sales_invoices_customer_date', columns: {#customerId, #date})
class SalesInvoices extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  DateTimeColumn get date => dateTime()();
  // Null means a cash sale to an unnamed customer.
  IntColumn get customerId => integer().nullable().references(Customers, #id)();
  IntColumn get subtotal => integer()();
  IntColumn get discount => integer().withDefault(const Constant(0))();
  IntColumn get total => integer()();
  IntColumn get paidAmount => integer().withDefault(const Constant(0))();
  // 'active' or 'cancelled'
  TextColumn get status => text().withDefault(const Constant('active'))();
  TextColumn get notes => text().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
  // Schema 17: sold for this project.
  IntColumn get projectId => integer().nullable()();
  // Schema 18: how it reaches the customer. 'pickup', 'delivery' or
  // 'direct' (from the supplier); the fee charged is inside total.
  TextColumn get deliveryMethod => text().nullable()();
  TextColumn get deliveryAddress => text().nullable()();
  TextColumn get carrier => text().nullable()();
  IntColumn get deliveryFee => integer().withDefault(const Constant(0))();
  // 'preparing', 'shipped', 'delivered'
  TextColumn get deliveryStatus => text().nullable()();
  DateTimeColumn get deliveredAt => dateTime().nullable()();
  TextColumn get deliveryProof => text().nullable()();
  // Schema 19: the day a credit invoice is due, from the customer's terms.
  DateTimeColumn get dueDate => dateTime().nullable()();
}

class SalesInvoiceItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get invoiceId => integer().references(SalesInvoices, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  IntColumn get qty => integer()();
  // Fixed at sale time so later changes never alter history.
  IntColumn get unitPrice => integer()();
  IntColumn get unitCost => integer().withDefault(const Constant(0))();
  IntColumn get discount => integer().withDefault(const Constant(0))();
  IntColumn get lineTotal => integer()();
  // The version this line used and where each discount came from (blueprint
  // 3.3, 3.4). Null priceListId = a manual price, logged in approvals.
  IntColumn get priceListId => integer().nullable()();
  IntColumn get listPrice => integer().nullable()();
  TextColumn get pricingType => text().nullable()();
  IntColumn get sellingPolicyId => integer().nullable()();
  IntColumn get policyDiscountBp => integer().withDefault(const Constant(0))();
  IntColumn get customerDiscountBp => integer().withDefault(const Constant(0))();
  IntColumn get extraDiscountBp => integer().withDefault(const Constant(0))();
  // This line's part of the invoice discount, and what is left after it.
  // The shares of an invoice add up exactly to its discount.
  IntColumn get invoiceDiscountShare => integer().withDefault(const Constant(0))();
  IntColumn get netTotal => integer().withDefault(const Constant(0))();
  // Null vatAmount = the VAT basis or rate is not verified; none is invented.
  TextColumn get vatStatus => text().nullable()();
  IntColumn get vatRateBp => integer().nullable()();
  IntColumn get vatAmount => integer().nullable()();
  // The exact FIFO cost of this line. unitCost is a rounded average of it.
  IntColumn get costTotal => integer().withDefault(const Constant(0))();
  // Schema 18: supplied straight from this supplier, not from stock.
  IntColumn get directSupplierId => integer().nullable()();
}

@TableIndex(name: 'idx_purchase_invoices_supplier_date', columns: {#supplierId, #date})
class PurchaseInvoices extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  TextColumn get supplierInvoiceNo => text().nullable()();
  DateTimeColumn get date => dateTime()();
  IntColumn get supplierId => integer().references(Suppliers, #id)();
  IntColumn get subtotal => integer()();
  IntColumn get discount => integer().withDefault(const Constant(0))();
  IntColumn get total => integer()();
  IntColumn get paidAmount => integer().withDefault(const Constant(0))();
  TextColumn get status => text().withDefault(const Constant('active'))();
  TextColumn get notes => text().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
  // Schema 14. Transport, unloading and the like: part of the goods' cost,
  // split over the lines by value. On the supplier's invoice they are owed to
  // the supplier (in [total]); paid to someone else they are a purchase
  // expense linked to this invoice.
  IntColumn get extraCosts => integer().withDefault(const Constant(0))();
  BoolColumn get extraCostsOnSupplier => boolean().withDefault(const Constant(true))();
  // When what is left to pay is due (a credit purchase).
  DateTimeColumn get dueDate => dateTime().nullable()();
  // Schema 15: taken against a supplier advance at its locked prices; the
  // amount of the advance it used counts as paid on this invoice.
  IntColumn get advanceId => integer().nullable()();
  IntColumn get advanceUsed => integer().withDefault(const Constant(0))();
  // Schema 17: bought for this project.
  IntColumn get projectId => integer().nullable()();
  // Schema 18: recoverable input VAT on the supplier's invoice (in total);
  // a direct delivery to a customer (no stock) and the sale it serves.
  IntColumn get vatAmount => integer().withDefault(const Constant(0))();
  BoolColumn get isDirect => boolean().withDefault(const Constant(false))();
  IntColumn get salesInvoiceId => integer().nullable()();
  // Schema 20: the invoice discount as typed. Null = a fixed amount (or none);
  // a value = that percent of the subtotal (basis points). [discount] always
  // holds the amount.
  IntColumn get discountBp => integer().nullable()();
}

class PurchaseInvoiceItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get invoiceId => integer().references(PurchaseInvoices, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  IntColumn get qty => integer()();
  IntColumn get unitCost => integer()();
  IntColumn get lineTotal => integer()();
  // The version and buying policy this cost came from; null = typed by hand.
  IntColumn get priceListId => integer().nullable()();
  IntColumn get listPrice => integer().nullable()();
  IntColumn get buyingPolicyId => integer().nullable()();
  IntColumn get baseDiscountBp => integer().withDefault(const Constant(0))();
  IntColumn get extraDiscountBp => integer().withDefault(const Constant(0))();
  // This line's part of the invoice discount and what is left after it. The
  // cost of the goods is the net, so the shares add up to the discount exactly.
  IntColumn get invoiceDiscountShare => integer().withDefault(const Constant(0))();
  IntColumn get netTotal => integer().withDefault(const Constant(0))();
  // Schema 14: this line's part of the invoice's extra costs. The FIFO cost
  // of the goods is netTotal + extraCostShare; the supplier is owed netTotal.
  IntColumn get extraCostShare => integer().withDefault(const Constant(0))();
  // Schema 20: the price list category the discount came from, when it did,
  // as it was that day (its name may change later).
  IntColumn get listCategoryId => integer().nullable()();
  TextColumn get listCategoryName => text().nullable()();
}

@DataClassName('ReturnDoc')
class Returns extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  // 'sale' or 'purchase'
  TextColumn get kind => text()();
  DateTimeColumn get date => dateTime()();
  // customer id for a sale return, supplier id for a purchase return
  IntColumn get partyId => integer().nullable()();
  IntColumn get originalInvoiceId => integer().nullable()();
  IntColumn get total => integer()();
  // Cash actually paid back; the rest reduces the party's balance.
  IntColumn get refundAmount => integer().withDefault(const Constant(0))();
  TextColumn get status => text().withDefault(const Constant('active'))();
  TextColumn get notes => text().nullable()();
}

class ReturnItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get returnId => integer().references(Returns, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  IntColumn get qty => integer()();
  IntColumn get unitPrice => integer()();
  IntColumn get lineTotal => integer()();
}

@TableIndex(name: 'idx_payments_party', columns: {#partyType, #partyId})
// "What has been paid on this invoice" is asked for every row of the sales
// and purchase lists (added in schema 3).
@TableIndex(name: 'idx_payments_invoice_ref', columns: {#invoiceRefType, #invoiceRefId})
class Payments extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  DateTimeColumn get date => dateTime()();
  // 'in' = received from a customer, 'out' = paid to a supplier
  TextColumn get direction => text()();
  // 'customer' or 'supplier'
  TextColumn get partyType => text()();
  IntColumn get partyId => integer()();
  IntColumn get amount => integer()();
  // 'cash', 'bank' or 'cheque'
  TextColumn get method => text()();
  TextColumn get invoiceRefType => text().nullable()();
  IntColumn get invoiceRefId => integer().nullable()();
  TextColumn get status => text().withDefault(const Constant('active'))();
  TextColumn get notes => text().nullable()();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
}

class Cheques extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get paymentId => integer().references(Payments, #id)();
  TextColumn get chequeNo => text()();
  TextColumn get bank => text().nullable()();
  DateTimeColumn get dueDate => dateTime()();
  // 'pending', 'cleared' or 'bounced'
  TextColumn get status => text().withDefault(const Constant('pending'))();
}

class ExpenseCategories extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get nameAr => text()();
}

class Expenses extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  DateTimeColumn get date => dateTime()();
  IntColumn get categoryId => integer().references(ExpenseCategories, #id)();
  IntColumn get amount => integer()();
  TextColumn get method => text().withDefault(const Constant('cash'))();
  TextColumn get description => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('active'))();
  IntColumn get createdBy => integer().nullable().references(Users, #id)();
  // Schema 14: set when this is a purchase invoice's extra cost paid to
  // someone other than the supplier. It is already in the goods' cost, so
  // net profit does not take it off a second time.
  IntColumn get purchaseInvoiceId => integer().nullable()();
  // Schema 17: a direct cost of this project.
  IntColumn get projectId => integer().nullable()();
  // Schema 19 (blueprint 9.1): who was paid, the recoverable input VAT inside
  // [amount] (posted apart from the expense), and the receipt number.
  TextColumn get payee => text().nullable()();
  IntColumn get vatAmount => integer().withDefault(const Constant(0))();
  TextColumn get docNumber => text().nullable()();
}

/// Schema 19: the receipt or invoice scanned for an expense, kept inside the
/// database so backups carry it.
class ExpenseAttachments extends Table {
  IntColumn get expenseId => integer().references(Expenses, #id)();
  TextColumn get fileName => text()();
  BlobColumn get bytes => blob()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {expenseId};
}

class AuditLogs extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get userId => integer().nullable().references(Users, #id)();
  TextColumn get action => text()();
  TextColumn get entity => text()();
  IntColumn get entityId => integer().nullable()();
  TextColumn get details => text().nullable()();
  DateTimeColumn get at => dateTime().withDefault(currentDateAndTime)();
  // Schema 20: for corrections, the value before, the value after and why.
  TextColumn get oldValue => text().nullable()();
  TextColumn get newValue => text().nullable()();
  TextColumn get reason => text().nullable()();
}

/// Goods refused when a purchase order was received (schema 18): they never
/// enter stock; the order line stays open for them.
class PurchaseRejections extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get orderId => integer().references(PurchaseOrders, #id)();
  IntColumn get lineId => integer().references(PurchaseOrderLines, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  // Thousandths.
  IntColumn get qty => integer()();
  TextColumn get reason => text()();
  IntColumn get invoiceId => integer().nullable()();
  IntColumn get userId => integer().nullable()();
  DateTimeColumn get date => dateTime()();
}

/// A possible customer before there is a customer (schema 18).
class Leads extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  TextColumn get phone => text().nullable()();
  // 'showroom', 'whatsapp', 'social', 'website', 'referral', 'other'
  TextColumn get source => text().withDefault(const Constant('showroom'))();
  TextColumn get interest => text().nullable()();
  IntColumn get expectedValue => integer().withDefault(const Constant(0))();
  // 'new', 'contacted', 'quoted', 'won', 'lost'
  TextColumn get stage => text().withDefault(const Constant('new'))();
  DateTimeColumn get nextFollowUp => dateTime().nullable()();
  IntColumn get assignedTo => integer().nullable()();
  TextColumn get notes => text().nullable()();
  TextColumn get lostReason => text().nullable()();
  IntColumn get customerId => integer().nullable()();
}

/// A recurring expense expected (rent, salaries...): a reminder, never an
/// expense by itself (schema 18).
class ExpensePlans extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get categoryId => integer().references(ExpenseCategories, #id)();
  IntColumn get amount => integer()();
  TextColumn get method => text().withDefault(const Constant('cash'))();
  TextColumn get description => text().nullable()();
  // 'monthly', 'quarterly', 'yearly'
  TextColumn get frequency => text().withDefault(const Constant('monthly'))();
  DateTimeColumn get nextDue => dateTime()();
  DateTimeColumn get endDate => dateTime().nullable()();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
}

// ------------------------------------------------------------------ schema 20

/// One use of a supplier advance on one purchase invoice. An advance belongs
/// to the supplier, not to a price list: any of the supplier's invoices may
/// take part of it, and one invoice may take from several advances. The sum of
/// an invoice's active rows is its `advance_used`.
@TableIndex(name: 'idx_advance_alloc_advance', columns: {#advanceId})
@TableIndex(name: 'idx_advance_alloc_invoice', columns: {#invoiceId})
class SupplierAdvanceAllocations extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get advanceId => integer().references(SupplierAdvances, #id)();
  IntColumn get invoiceId => integer().references(PurchaseInvoices, #id)();
  IntColumn get amount => integer()();
  DateTimeColumn get date => dateTime()();
  // 'active' or 'cancelled' (corrected, or its invoice was cancelled).
  TextColumn get status => text().withDefault(const Constant('active'))();
  TextColumn get note => text().nullable()();
  IntColumn get createdBy => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
}

/// Stock the owner enters by hand, without a purchase invoice: stock that was
/// already in the shop (bought in 2024, entered in 2026), with its real cost.
/// No supplier invoice and no payment is made; the value goes to the opening
/// balance in the books. [effectiveDate] is when it was bought; the row's
/// [createdAt] is when it was entered.
class StockEntries extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get number => text().unique()();
  DateTimeColumn get effectiveDate => dateTime()();
  // The historical price list the cost was worked out from, if any.
  IntColumn get priceListId => integer().nullable()();
  IntColumn get locationId => integer().withDefault(const Constant(1))();
  // Who it was bought from, for the record only (no balance, no invoice).
  IntColumn get supplierId => integer().nullable()();
  TextColumn get reason => text()();
  TextColumn get notes => text().nullable()();
  IntColumn get total => integer().withDefault(const Constant(0))();
  // 'active' or 'cancelled'.
  TextColumn get status => text().withDefault(const Constant('active'))();
  IntColumn get createdBy => integer().nullable()();
}

class StockEntryLines extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get entryId => integer().references(StockEntries, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  // Thousandths.
  IntColumn get qty => integer()();
  // The list price on the historical list, when one was used.
  IntColumn get listPrice => integer().nullable()();
  IntColumn get priceListId => integer().nullable()();
  // The discount as entered: a percent (basis points) or an amount per unit.
  IntColumn get discountBp => integer().withDefault(const Constant(0))();
  IntColumn get discountAmount => integer().withDefault(const Constant(0))();
  // The resulting cost per whole unit, and qty x cost.
  IntColumn get unitCost => integer()();
  IntColumn get lineTotal => integer()();
}

/// A "remember me" sign-in on this computer: only a hash of a random token is
/// kept (the token itself sits in the user's local settings file), with an
/// expiry. Revoked sign-ins never work again.
class RememberedLogins extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get userId => integer().references(Users, #id)();
  TextColumn get tokenHash => text().unique()();
  TextColumn get deviceName => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get lastUsedAt => dateTime().nullable()();
  DateTimeColumn get expiresAt => dateTime()();
  DateTimeColumn get revokedAt => dateTime().nullable()();
}

/// A task, milestone or delivery of a project, with its planned day, its
/// current due day (which may be moved) and the day it was really done.
@TableIndex(name: 'idx_project_tasks_project', columns: {#projectId})
@TableIndex(name: 'idx_project_tasks_due', columns: {#dueDate})
class ProjectTasks extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get projectId => integer().references(Projects, #id)();
  TextColumn get title => text()();
  // 'task', 'milestone' or 'delivery'
  TextColumn get kind => text().withDefault(const Constant('task'))();
  // Who is responsible: a user of the program, or a name typed in.
  IntColumn get assigneeUserId => integer().nullable()();
  TextColumn get assigneeName => text().nullable()();
  DateTimeColumn get startDate => dateTime().nullable()();
  // The day first planned (kept when the task is moved) and the current one.
  DateTimeColumn get plannedDate => dateTime()();
  DateTimeColumn get dueDate => dateTime()();
  DateTimeColumn get completedAt => dateTime().nullable()();
  // 'not_started', 'in_progress' or 'done'. Late is worked out from the dates.
  TextColumn get status => text().withDefault(const Constant('not_started'))();
  IntColumn get progress => integer().withDefault(const Constant(0))();
  // Remind this many days before the due day (0 = on the day).
  IntColumn get remindDaysBefore => integer().withDefault(const Constant(2))();
  TextColumn get notes => text().nullable()();
}

/// Schema 22: a discount for a period. 'discount' takes [discountBp] off
/// every product it covers (all products, a brand, or the products listed)
/// between [startsOn] and [endsOn]. 'bundle' takes it off the listed
/// products only when the invoice has all of them, each in at least its qty.
class Promotions extends Table with Timestamps {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get name => text()();
  // 'discount' or 'bundle'
  TextColumn get kind => text().withDefault(const Constant('discount'))();
  IntColumn get discountBp => integer()();
  DateTimeColumn get startsOn => dateTime()();
  DateTimeColumn get endsOn => dateTime()();
  // A discount on one brand; null with no products listed = all products.
  IntColumn get brandId => integer().nullable().references(Brands, #id)();
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();
  TextColumn get notes => text().nullable()();
}

/// A product a promotion covers; [qty] is what a bundle needs of it.
@TableIndex(name: 'idx_promotion_items_promo', columns: {#promotionId})
class PromotionItems extends Table {
  IntColumn get id => integer().autoIncrement()();
  IntColumn get promotionId => integer().references(Promotions, #id)();
  IntColumn get productId => integer().references(Products, #id)();
  IntColumn get qty => integer().withDefault(const Constant(1000))();
}
