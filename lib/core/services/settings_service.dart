import 'package:drift/drift.dart';

import '../db/database.dart';

abstract final class SettingKey {
  static const companyName = 'company_name';
  static const companyAddress = 'company_address';
  static const companyPhone = 'company_phone';
  // Path of the logo copied into the data folder.
  static const companyLogo = 'company_logo';
  // Optional second folder (USB drive, cloud-synced folder) for backups.
  static const backupExternalFolder = 'backup_external_folder';
  // '1' lets a sale go through even when stock would drop below zero.
  static const allowNegativeStock = 'allow_negative_stock';
  // '1' counts a received cheque in the balance at once; otherwise only
  // when it clears.
  static const countPendingCheques = 'count_pending_cheques';
  // Piastres: the step a sale total is rounded down to (default 5 EGP).
  static const roundingStep = 'rounding_step';
  // Piastres: the largest settlement discount a cashier may give alone
  // (default 50 EGP); above it the owner.
  static const settlementLimit = 'settlement_limit';
}

class CompanyInfo {
  const CompanyInfo({required this.name, this.address = '', this.phone = ''});

  final String name;
  final String address;
  final String phone;
}

/// Key/value settings stored in `app_settings`.
class SettingsService {
  SettingsService(this.db);

  final AppDatabase db;

  Future<String?> get(String key) async {
    final row = await (db.select(db.appSettings)
          ..where((t) => t.keyName.equals(key)))
        .getSingleOrNull();
    return row?.val;
  }

  Future<void> set(String key, String value) {
    return db.into(db.appSettings).insertOnConflictUpdate(
          AppSettingsCompanion(keyName: Value(key), val: Value(value)),
        );
  }

  Future<bool> getBool(String key) async => await get(key) == '1';

  Future<void> setBool(String key, bool value) => set(key, value ? '1' : '0');

  Future<CompanyInfo> company() async {
    return CompanyInfo(
      name: await get(SettingKey.companyName) ?? '',
      address: await get(SettingKey.companyAddress) ?? '',
      phone: await get(SettingKey.companyPhone) ?? '',
    );
  }

  Future<void> saveCompany(CompanyInfo info) {
    return db.transaction(() async {
      await set(SettingKey.companyName, info.name.trim());
      await set(SettingKey.companyAddress, info.address.trim());
      await set(SettingKey.companyPhone, info.phone.trim());
    });
  }
}

/// The rounding step and the cashier's settlement limit, in piastres.
extension SettlementSettings on SettingsService {
  Future<int> roundingStep() async => int.tryParse(await get(SettingKey.roundingStep) ?? '') ?? 500;
  Future<int> settlementLimit() async => int.tryParse(await get(SettingKey.settlementLimit) ?? '') ?? 5000;
}

/// [total] rounded down to a multiple of [step]; what comes off it.
int roundingOff(int total, int step) => step <= 0 || total <= 0 ? 0 : total % step;
