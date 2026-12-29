import '../../network/connectivity_service.dart';
import '../../session/company_session_manager.dart';

/// Abstract data source for checking whether a specific Odoo module is installed.
///
/// This is used to enable/disable features in the app based on the modules
/// installed on the backend (e.g., `hr`, `project`, `helpdesk`, `account`, etc.).
abstract class ModuleCheckRemoteDataSource {
  /// Checks if a specific Odoo module is installed and active.
  ///
  /// Returns `true` if the module with the given [moduleName] exists and its
  /// state is `'installed'` (or `'to upgrade'`, which it still is). Throws when
  /// Odoo does not say: a server in trouble has not lost its modules.
  ///
  /// Example:
  /// ```dart
  /// final hasHelpdesk = await moduleCheckRemoteDataSource.moduleCheck('helpdesk');
  /// ```
  Future<bool> moduleCheck(String moduleName);
}

/// Implementation of [ModuleCheckRemoteDataSource] using Odoo RPC calls.
///
/// Uses `CompanySessionManager.callKwWithCompany()` to perform module checks
/// in the context of the currently selected company.
///
/// A failed query is thrown as it is: only the caller knows what a module that
/// could not be checked means there.
class ModuleCheckRemoteDataSourceImpl implements ModuleCheckRemoteDataSource {
  @override
  Future<bool> moduleCheck(String moduleName) async {
    final count = await CompanySessionManager.callKwWithCompany({
      'model': 'ir.module.module',
      'method': 'search_count',
      'args': [
        [
          ['name', '=', moduleName],
          [
            'state',
            'in',
            ['installed', 'to upgrade'],
          ],
        ],
      ],
      'kwargs': {},
    });

    if (count is! int) {
      throw ServerUnreachableException('Unexpected answer from the server.');
    }
    return count > 0;
  }
}
