import 'dart:async';

import 'package:flutter/material.dart';
import 'package:mobo_helpdesk/app/themes/app_theme.dart';
import 'package:provider/provider.dart';

import '../core/navigation/app_route_observer.dart';
import '../core/navigation/navigation_keys.dart';
import '../core/services/theme_service.dart';
import '../core/session/company_session_manager.dart';
import '../core/usecases/reset_session_usecase.dart';
import '../core/widgets/restart_widget.dart';
import '../core/widgets/snackbar.dart';
import '../di/injection_container.dart' as di;
import '../features/auth/presentation/pages/splash_screen.dart';
import '../features/login/presentation/pages/url_database_screen.dart';

/// The root widget of the Mobo Helpdesk application.
///
/// This widget serves as the top-level entry point for the entire Flutter app.
/// It configures the [MaterialApp] with theming, navigation, and global keys,
/// and starts the app with the [SplashScreen].
///
/// Key features:
/// - Uses [Provider] to listen to [ThemeServiceProvider] for dynamic theme switching.
/// - Supports both light and dark themes via [themeMode], [theme], and [darkTheme].
/// - Sets up global navigation and scaffold messenger keys for app-wide access
///   (e.g., showing snackbars or navigating without context).
/// - Disables the debug banner for a cleaner production look.
///
/// The app's theme is managed centrally through [ThemeServiceProvider].
/// Any changes to theme mode will automatically rebuild this widget due to
/// `Provider.of<ThemeServiceProvider>(context)`.
class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

/// State of [MyApp]: signs out once the server ends the session, and checks
/// the session again when the app returns to the foreground.
class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  /// Whether the app went to the background since the last session check.
  bool _wasBackgrounded = false;

  @override
  void initState() {
    super.initState();
    CompanySessionManager.onSessionEnded = _onSessionEnded;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (CompanySessionManager.onSessionEnded == _onSessionEnded) {
      CompanySessionManager.onSessionEnded = null;
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) _wasBackgrounded = true;
    if (state == AppLifecycleState.resumed && _wasBackgrounded) {
      _wasBackgrounded = false;
      // The session may have been ended in Odoo while the app was away
      // (Preferences → Devices → Log out); land on the server screen now
      // rather than at the next refresh.
      unawaited(CompanySessionManager.verifySession());
    }
  }

  /// The server ended the session (Odoo's Preferences → Devices → Log out, a
  /// password change, `db_name` moving to another database): sign out of
  /// that account and open the server screen with the reason.
  ///
  /// The same steps as the logout dialog, except the server-side end (the
  /// server already did it) and the other saved accounts, which stay.
  Future<void> _onSessionEnded() async {
    await ResetSessionUseCase().execute(keepOtherAccounts: true);

    await di.sl.reset();
    await di.init();

    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      RestartWidget.restartApp(context);
    }
    navigatorKey.currentState?.pushAndRemoveUntil(
      MaterialPageRoute(
        settings: const RouteSettings(name: UrlDatabaseScreen.routeName),
        builder: (_) => const UrlDatabaseScreen(),
      ),
      (_) => false,
    );
    final messengerContext = navigatorKey.currentContext;
    if (messengerContext != null && messengerContext.mounted) {
      CustomSnackBar.showError(
        messengerContext,
        SessionEndedException.userMessage,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final themeProvider = Provider.of<ThemeServiceProvider>(context);

    return MaterialApp(
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      navigatorObservers: [appRouteObserver],
      scaffoldMessengerKey: scaffoldMessengerKey,
      title: 'Mobo Helpdesk',
      themeMode: themeProvider.themeMode,
      theme: AppTheme.lightTheme,
      darkTheme: AppTheme.darkTheme,
      home: const SplashScreen(),
    );
  }
}
