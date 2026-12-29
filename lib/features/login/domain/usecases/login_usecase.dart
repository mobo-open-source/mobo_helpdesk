import '../../../../core/odoo/repositories/module_check_repository.dart';
import '../../../../core/session/models/session_model.dart';
import '../repositories/login_repo.dart';

/// Use case responsible for handling user login and module validation.
///
/// This class coordinates authentication through [LoginRepo]
/// and checks module availability using [ModuleRepository].
class LoginUseCase {
  final LoginRepo loginRepo;
  final moduleRepo = ModuleRepository();

  LoginUseCase(this.loginRepo);

  /// Performs user login with the provided credentials.
  ///
  /// On success, returns a [SessionModel] containing session details.
  /// Returns `null` if authentication fails.
  ///
  /// If [isAddAccount] is false, existing accounts may be cleared
  /// before saving the new session. A signed-in [sessionId] (one Odoo's login
  /// form opened) is kept as the sign-in instead of signing in again.
  Future<SessionModel?> login({
    required String url,
    required String database,
    required String username,
    required String password,
    bool isAddAccount = false,
    String? sessionId,
  }) async {
    return await loginRepo.login(
      url: url,
      database: database,
      username: username,
      password: password,
      isAddAccount: isAddAccount,
      sessionId: sessionId,
    );
  }

  /// Checks whether a specific module is installed.
  ///
  /// Requires the [moduleName] of the module to verify.
  /// Returns `false` only when the server says it is not installed. The
  /// sign-in just before this has found the module's user groups, so a check
  /// that fails (the server restarting, say) is no reason to undo it.
  Future<bool> installCheck(String moduleName) async {
    try {
      return await moduleRepo.isModuleInstalled(moduleName);
    } catch (_) {
      return true;
    }
  }
}
