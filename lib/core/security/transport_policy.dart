/// Whether plain `http://` servers may be used.
///
/// Enabled in every build, like mobo CRM: Odoo servers are entered by the user
/// and some (self-hosted or Easy Instance addresses) are not HTTPS. Android
/// allows cleartext through `network_security_config.xml`; iOS through
/// `NSAppTransportSecurity` in `Info.plist`.
const bool allowInsecureHttp = true;
