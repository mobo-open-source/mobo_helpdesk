import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../../features/login/data/services/odoo_server_database.dart';
import '../session/company_session_manager.dart';
import '../storage/storage_service.dart';
import '../utils/odoo_field_resolver.dart';
import '../storage/session_token_store.dart';

/// UseCase responsible for resetting the user's session while preserving essential app settings.
///
/// This is typically used during **logout** to clear sensitive session data
/// without losing user preferences such as:
/// - URL history
/// - Onboarding status (`hasSeenGetStarted`)
/// - Biometric authentication preference
///
/// The use case ensures a clean logout by:
/// 1. Preserving non-sensitive user preferences
/// 2. Clearing all other SharedPreferences data
/// 3. Removing saved multi-accounts
/// 4. Clearing the active Odoo session cache and client
class ResetSessionUseCase {
  /// Executes the session reset process.
  ///
  /// This method:
  /// - Saves important user preferences (URL history, onboarding flag, biometric setting)
  /// - Clears all SharedPreferences data
  /// - Restores the preserved preferences
  /// - Clears saved accounts via [StorageService]
  /// - Clears the Odoo session cache and client via [CompanySessionManager]
  ///
  /// With [keepOtherAccounts] only the active account is forgotten: the
  /// other saved accounts stay, with their sessions. With
  /// [endServerSessions] every session the device forgets is also ended on
  /// the server, the active one under the id Odoo last rotated it to:
  /// otherwise it stays live in Odoo's Devices list with nothing left on the
  /// device to use or end it. Those server calls are fired and not awaited,
  /// so a slow or unreachable server never holds up the reset.
  ///
  /// After calling this, the user will be fully logged out and redirected to the login screen.
  Future<void> execute({
    bool keepOtherAccounts = false,
    bool endServerSessions = false,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    List<String> urlHistory = prefs.getStringList('urlHistory') ?? [];
    bool hasSeenGetStarted = prefs.getBool('hasSeenGetStarted') ?? false;
    bool biometricEnabled = prefs.getBool('biometricEnabled') ?? false;

    final url = prefs.getString('url') ?? '';
    final database = prefs.getString('database') ?? '';
    final userLogin = prefs.getString('userLogin') ?? '';
    final ending = <Map<String, String>>[
      if (endServerSessions)
        {
          'url': url,
          'database': database,
          'sessionId': await CompanySessionManager.liveSessionId(),
        },
    ];
    final kept = <Map<String, dynamic>>[];
    if (keepOtherAccounts || endServerSessions) {
      for (final account in await StorageService().getAccounts()) {
        final isActive =
            (account['url'] ?? '').toString() == url &&
            (account['database'] ?? '').toString() == database &&
            (account['userLogin'] ?? '').toString() == userLogin;
        if (isActive) continue;
        if (keepOtherAccounts) {
          kept.add(account);
        } else {
          ending.add({
            'url': (account['url'] ?? '').toString(),
            'database': (account['database'] ?? '').toString(),
            'sessionId': (account['sessionId'] ?? '').toString(),
          });
        }
      }
    }

    await OdooServerDatabase.clearPreferencesKeepingDatabases(prefs);

    await prefs.setStringList('urlHistory', urlHistory);
    await prefs.setBool('hasSeenGetStarted', hasSeenGetStarted);
    await prefs.setBool('biometricEnabled', biometricEnabled);

    if (keepOtherAccounts) {
      await SessionTokenStore.clearActive();
      await SessionTokenStore.removeAccount(url, database, userLogin);
      // saveAccount moves each session id back into secure storage, where
      // the other accounts' ids still are.
      for (final account in kept) {
        await StorageService().saveAccount(account);
      }
    } else {
      await StorageService().clearAccounts();
      await SessionTokenStore.clearAll();
    }

    await CompanySessionManager.clearSessionCache();
    OdooFieldResolver.clearCache();

    for (final session in ending) {
      unawaited(
        CompanySessionManager.endServerSession(
          url: session['url']!,
          database: session['database']!,
          sessionId: session['sessionId']!,
        ),
      );
    }
  }
}
