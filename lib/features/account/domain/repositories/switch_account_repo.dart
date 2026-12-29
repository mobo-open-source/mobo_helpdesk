/// Repository contract for switching between user accounts.
///
/// Defines the operation required to change the active session
/// to another user account and persist the new session state.
abstract class SwitchAccountRepo {
  Future<void> switchAccount(Map<String, dynamic> user);
}

/// Thrown when the saved session of the account being switched to has been
/// ended on the server. The switch fails rather than signing in again with a
/// password: the user may have logged it out in Odoo on purpose.
class SavedSessionExpiredException implements Exception {
  const SavedSessionExpiredException();

  /// What the user is told.
  static const String message =
      'Could not sign in as this account — its saved session has expired. '
      'Please add the account again.';

  @override
  String toString() => message;
}
