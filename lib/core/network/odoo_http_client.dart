import 'package:http/http.dart' as http;

import 'device_user_agent.dart';

/// Sent with every request that carries the session outside the client the
/// app's calls go through.
///
/// Odoo 19 gives the session a new id every three hours, in the answer to
/// whichever request comes first, and deletes the old one two minutes later.
/// Only that client keeps the new id, so no other request may trigger it.
const Map<String, String> skipSessionRotationHeader = {
  'X-Odoo-Skip-Session-Rotation-Interval': '1',
};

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

/// Drops the cookies of answers that are not Odoo's JSON, for the client
/// `odoo_rpc` sends its calls through.
///
/// `odoo_rpc` takes any `session_id` cookie for the user's new session. A
/// proxy's error page or a Wi-Fi login page can set one of its own, and the
/// app would then lose the real one.
class JsonCookiesClient extends http.BaseClient {
  JsonCookiesClient([http.Client? inner]) : _inner = inner ?? http.Client();

  final http.Client _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    final headers = response.headers;
    if (headers.containsKey('set-cookie') &&
        !(headers['content-type'] ?? '').contains('json')) {
      headers.remove('set-cookie');
    }
    return response;
  }

  @override
  void close() => _inner.close();
}
