import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Keeps Odoo session ids (bearer credentials) in the platform keystore
/// (Android Keystore / iOS Keychain) instead of plain `SharedPreferences`.
///
/// Two kinds of entries are stored:
/// - the active session id, and
/// - one session id per saved account (url + database + login), used by the
///   account switcher.
class SessionTokenStore {
  SessionTokenStore._();

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  static const _activeKey = 'odoo_active_session_id';
  static const _accountPrefix = 'odoo_account_session_';
  static const _legacyPrefsKey = 'sessionId';
  static const _accountsPrefsKey = 'loggedInAccounts';

  static String accountKey(Object? url, Object? database, Object? login) =>
      '$_accountPrefix${'$url'.trim()}|${'$database'.trim()}|${'$login'.trim()}';

  // ---- Active session ----------------------------------------------------

  static Future<String?> getActive() async {
    try {
      final value = await _storage.read(key: _activeKey);
      return (value == null || value.isEmpty) ? null : value;
    } catch (_) {
      return null;
    }
  }

  static Future<void> setActive(String sessionId) async {
    if (sessionId.isEmpty) {
      await clearActive();
      return;
    }
    await _storage.write(key: _activeKey, value: sessionId);
  }

  static Future<void> clearActive() => _storage.delete(key: _activeKey);

  // ---- Per-account sessions ---------------------------------------------

  static Future<String?> getAccount(
    Object? url,
    Object? database,
    Object? login,
  ) async {
    try {
      return await _storage.read(key: accountKey(url, database, login));
    } catch (_) {
      return null;
    }
  }

  static Future<void> setAccount(
    Object? url,
    Object? database,
    Object? login,
    String sessionId,
  ) async {
    final key = accountKey(url, database, login);
    if (sessionId.isEmpty) {
      await _storage.delete(key: key);
    } else {
      await _storage.write(key: key, value: sessionId);
    }
  }

  static Future<void> removeAccount(
    Object? url,
    Object? database,
    Object? login,
  ) => _storage.delete(key: accountKey(url, database, login));

  /// Removes the session ids of all saved accounts (not the active one).
  static Future<void> clearAccountTokens() async {
    final all = await _storage.readAll();
    for (final key in all.keys) {
      if (key.startsWith(_accountPrefix)) await _storage.delete(key: key);
    }
  }

  /// Removes every stored session id (active and per-account). Used on logout.
  static Future<void> clearAll() async {
    await clearActive();
    await clearAccountTokens();
  }

  // ---- Renewed ids -------------------------------------------------------

  /// The ids Odoo has replaced since the app started, and what with. A session
  /// held in memory since before still carries the old one.
  static final Map<String, String> _renewed = {};

  /// The id Odoo last renewed [sessionId] to.
  static String latest(String sessionId) {
    var id = sessionId;
    for (var next = _renewed[id]; next != null; next = _renewed[id]) {
      id = next;
    }
    return id;
  }

  /// Records that Odoo renewed [previousId] to [id]; [replace] stores it.
  static void noteRenewal(String previousId, String id) {
    if (previousId != id && latest(id) != previousId) _renewed[previousId] = id;
  }

  /// Puts [id] wherever [previousId] is stored: the active session and the
  /// saved accounts.
  static Future<void> replace(String previousId, String id) async {
    if (previousId.isEmpty || id.isEmpty || previousId == id) return;
    if (await getActive() == previousId) await setActive(id);
    final all = await _storage.readAll();
    for (final entry in all.entries) {
      if (entry.key.startsWith(_accountPrefix) && entry.value == previousId) {
        await _storage.write(key: entry.key, value: id);
      }
    }
  }

  // ---- Migration ---------------------------------------------------------

  /// One-time move of session ids that older builds left in plaintext
  /// `SharedPreferences`. Safe to call on every launch; it does nothing once
  /// the plaintext copies are gone. Existing users stay signed in.
  static Future<void> migrateFromPlaintext() async {
    final prefs = await SharedPreferences.getInstance();

    final legacy = prefs.getString(_legacyPrefsKey);
    if (legacy != null) {
      if (legacy.isNotEmpty && await getActive() == null) {
        await setActive(legacy);
      }
      await prefs.remove(_legacyPrefsKey);
    }

    final accountsJson = prefs.getString(_accountsPrefsKey);
    if (accountsJson != null) {
      try {
        final accounts = (jsonDecode(accountsJson) as List<dynamic>)
            .cast<Map<String, dynamic>>();
        var changed = false;
        for (final a in accounts) {
          final sid = a.remove('sessionId');
          if (sid != null) {
            changed = true;
            if (sid.toString().isNotEmpty) {
              await setAccount(
                a['url'],
                a['database'],
                a['userLogin'],
                sid.toString(),
              );
            }
          }
        }
        if (changed) {
          await prefs.setString(_accountsPrefsKey, jsonEncode(accounts));
        }
      } catch (_) {
        // Unreadable list: leave it for the normal flow to overwrite.
      }
    }
  }
}
