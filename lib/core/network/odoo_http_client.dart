import 'package:http/http.dart' as http;

import 'device_user_agent.dart';

/// The [http.BaseClient] for requests to the user's Odoo server: it sends
/// [DeviceUserAgent.value] as `User-Agent`, so Odoo's Devices list shows this
/// phone as one "Android Mozilla" / "Iphone Mozilla" device instead of
/// "Unknown Unknown".
///
/// Pass it as `httpClient:` to every `OdooClient`. Only for the Odoo server:
/// other hosts (app stores, maps) keep their own client.
class OdooHttpClient extends http.BaseClient {
  /// Sends through [inner], or a plain `http.Client()` (odoo_rpc's default)
  /// when none is given.
  OdooHttpClient([http.Client? inner]) : _inner = inner ?? http.Client();

  final http.Client _inner;

  /// Runs [body] with a new client and closes it afterwards, for helpers that
  /// take an optional `http.Client` and leave closing it to the caller.
  static Future<T> run<T>(Future<T> Function(http.Client client) body) async {
    final client = OdooHttpClient();
    try {
      return await body(client);
    } finally {
      client.close();
    }
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.headers['User-Agent'] = DeviceUserAgent.value;
    return _inner.send(request);
  }

  @override
  void close() => _inner.close();
}
