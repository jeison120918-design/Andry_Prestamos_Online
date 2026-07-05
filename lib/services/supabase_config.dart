import 'dart:convert';

/// ============================================================
/// SUPABASE CONFIG
/// ============================================================
/// Credenciales del proyecto Supabase de Andry Prestamos.
///
/// IMPORTANTE:
///   - `supabaseUrl` debe ser SOLO la URL base del proyecto, sin
///     `/rest/v1/` al final. Supabase Flutter agrega esa ruta
///     internamente. Si dejas `/rest/v1/`, todas las llamadas se
///     duplican y NADA conecta.
///   - `supabaseAnonKey` es la clave pública anon (segura para el
///     cliente). NO uses aquí la service_role key.
///
/// Si por alguna razón las credenciales están vacías o son los
/// placeholders, la app arranca igualmente en "modo local" (solo
/// SQLite, sin sincronización en la nube) en vez de quedarse en
/// pantalla blanca.
///
/// FIX ADICIONAL:
///   - Si `supabaseAnonKey` es del formato ANTIGUO (JWT, empieza con
///     "eyJ..."), la app intenta reconstruir automáticamente la URL
///     correcta usando el campo `ref` embebido en el JWT, por si
///     `supabaseUrl` tuviera un typo en el host.
///   - Si `supabaseAnonKey` es del formato NUEVO (`sb_publishable_...`
///     o `sb_secret_...`), no es un JWT y no lleva el `ref` embebido,
///     así que esta auto-corrección no aplica y se usa `supabaseUrl`
///     tal cual (normalizada).
/// ============================================================

class SupabaseConfig {
  /// URL base del proyecto Supabase (SIN `/rest/v1/`).
  static const String supabaseUrl =
      'https://rajkkchwyirwqihpctba.supabase.co';

  /// Clave pública del proyecto (formato nuevo `sb_publishable_...`,
  /// equivalente a la antigua "anon key" pero no es un JWT).
  static const String supabaseAnonKey =
      'sb_publishable_qrubXUWNkMJChUNzJfAgwQ_c0_IAVXt';

  /// Retorna el project ref embebido en la anon key (claim `ref`).
  static String? get projectRefDesdeAnonKey {
    try {
      final partes = supabaseAnonKey.split('.');
      if (partes.length < 2) return null;

      String payload = partes[1];
      final resto = payload.length % 4;
      if (resto != 0) {
        payload = payload.padRight(payload.length + (4 - resto), '=');
      }

      final json = jsonDecode(utf8.decode(base64Url.decode(payload)));
      final ref = json is Map ? json['ref']?.toString().trim() : null;
      if (ref == null || ref.isEmpty) return null;
      return ref;
    } catch (_) {
      return null;
    }
  }

  /// Host correcto esperado según la anon key pública.
  static String? get hostEsperadoDesdeAnonKey {
    final ref = projectRefDesdeAnonKey;
    if (ref == null || ref.isEmpty) return null;
    return '$ref.supabase.co';
  }

  /// URL saneada y autocorregida.
  ///
  /// Si la URL fija ya es válida, se usa tal cual.
  /// Si el host no coincide con el `ref` del JWT, se reconstruye
  /// automáticamente usando el host correcto.
  static String get resolvedSupabaseUrl {
    final base = supabaseUrl.trim();
    final esperado = hostEsperadoDesdeAnonKey;

    if (esperado == null || esperado.isEmpty) {
      return _normalizarUrl(base);
    }

    try {
      final uri = Uri.parse(_normalizarUrl(base));
      final reconstruida = uri.replace(host: esperado).toString();
      return _normalizarUrl(reconstruida);
    } catch (_) {
      return 'https://$esperado';
    }
  }

  static String _normalizarUrl(String value) {
    var salida = value.trim();
    if (salida.endsWith('/')) {
      salida = salida.substring(0, salida.length - 1);
    }
    if (salida.endsWith('/rest/v1')) {
      salida = salida.substring(0, salida.length - '/rest/v1'.length);
    }
    return salida;
  }

  /// Retorna true SOLO si las credenciales siguen siendo los
  /// valores placeholder por defecto o están vacías. Cuando es true,
  /// la app NO inicializa Supabase y funciona solo local.
  static bool get sonPlaceholders =>
      supabaseUrl.contains('TU_PROJECT_ID') ||
      supabaseAnonKey == 'TU_ANON_KEY_AQUI' ||
      supabaseUrl.trim().isEmpty ||
      supabaseAnonKey.trim().isEmpty;
}
