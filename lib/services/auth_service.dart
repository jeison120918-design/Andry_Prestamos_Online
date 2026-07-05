import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../main.dart' show supabaseListo;

class AuthService {
  static final AuthService _instance = AuthService._internal();
  factory AuthService() => _instance;
  AuthService._internal();

  /// Clave en SharedPreferences que indica si el usuario
  /// pidió mantener la sesión iniciada entre aperturas de la app.
  static const String _kMantenerSesion = 'mantener_sesion_iniciada';

  /// Último user_id que usó la app. Sirve para detectar
  /// "cambio de usuario" y limpiar datos locales en ese caso.
  static const String _kUltimoUserId = 'ultimo_user_id';

  /// Acceso seguro al cliente: si Supabase no está inicializado,
  /// devuelve null en lugar de lanzar excepción.
  SupabaseClient? get _client {
    if (!supabaseListo) return null;
    try {
      return Supabase.instance.client;
    } catch (_) {
      return null;
    }
  }

  /// Usuario actual autenticado
  User? get currentUser => _client?.auth.currentUser;
  String? get currentUserId => _client?.auth.currentUser?.id;
  bool get isLoggedIn => currentUser != null;

  /// Stream de cambios de auth (vacío si Supabase no está listo)
  Stream<AuthState> get authStateChanges =>
      _client?.auth.onAuthStateChange ?? const Stream<AuthState>.empty();

  // ──────────────────────────────────────────────────────────────
  // PREFERENCIA: "Mantener sesión iniciada"
  // ──────────────────────────────────────────────────────────────

  Future<bool> getMantenerSesion() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(_kMantenerSesion) ?? true;
    } catch (_) {
      return true;
    }
  }

  Future<void> setMantenerSesion(bool valor) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kMantenerSesion, valor);
    } catch (_) {}
  }

  Future<void> aplicarPoliticaMantenerSesion() async {
    final mantener = await getMantenerSesion();
    if (!mantener && isLoggedIn) {
      await cerrarSesion();
    }
  }

  // ──────────────────────────────────────────────────────────────
  // Detección de cambio de usuario
  // ──────────────────────────────────────────────────────────────

  Future<String?> getUltimoUserId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString(_kUltimoUserId);
    } catch (_) {
      return null;
    }
  }

  Future<void> setUltimoUserId(String? uid) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (uid == null) {
        await prefs.remove(_kUltimoUserId);
      } else {
        await prefs.setString(_kUltimoUserId, uid);
      }
    } catch (_) {}
  }

  /// Devuelve true si el usuario actual es DISTINTO al último que
  /// se logueó en este dispositivo. Quien lo llame debe limpiar
  /// la BD local para no mezclar datos entre cuentas.
  Future<bool> cambioDeUsuario() async {
    final actual = currentUserId;
    if (actual == null) return false;
    final ultimo = await getUltimoUserId();
    return ultimo != null && ultimo != actual;
  }

  // ──────────────────────────────────────────────────────────────
  // AUTH
  // ──────────────────────────────────────────────────────────────

  /// Registrar nuevo usuario con email y contraseña
  Future<AuthResult> registrar({
    required String email,
    required String password,
  }) async {
    final client = _client;
    if (client == null) {
      return AuthResult(
          success: false,
          error: 'Servicio en la nube no disponible. Verifica tu conexión.');
    }
    try {
      final res = await client.auth.signUp(
        email: email.trim().toLowerCase(),
        password: password,
      );
      if (res.user != null) {
        return AuthResult(success: true, user: res.user);
      }
      return AuthResult(success: false, error: 'No se pudo crear la cuenta');
    } on AuthException catch (e) {
      return AuthResult(success: false, error: _traducirError(e.message));
    } catch (e) {
      return AuthResult(success: false, error: _traducirErrorRed(e));
    }
  }

  /// Iniciar sesion con email y contraseña.
  Future<AuthResult> iniciarSesion({
    required String email,
    required String password,
    bool mantenerSesion = true,
  }) async {
    final client = _client;
    if (client == null) {
      return AuthResult(
          success: false,
          error: 'Servicio en la nube no disponible. Verifica tu conexión.');
    }
    try {
      final res = await client.auth.signInWithPassword(
        email: email.trim().toLowerCase(),
        password: password,
      );
      if (res.user != null) {
        await setMantenerSesion(mantenerSesion);
        return AuthResult(success: true, user: res.user);
      }
      return AuthResult(success: false, error: 'Credenciales incorrectas');
    } on AuthException catch (e) {
      return AuthResult(success: false, error: _traducirError(e.message));
    } catch (e) {
      return AuthResult(success: false, error: _traducirErrorRed(e));
    }
  }

  /// Cerrar sesion. Limpia el marcador de "último user_id" para
  /// que el siguiente login lo trate como cuenta nueva en este
  /// dispositivo (y por tanto fuerce descarga desde nube).
  Future<void> cerrarSesion() async {
    try {
      await _client?.auth.signOut();
    } catch (_) {}
    await setUltimoUserId(null);
  }

  /// Convierte excepciones de red/conexión (SocketException,
  /// ClientException, fallos de DNS, timeouts, etc.) en un mensaje
  /// claro para el usuario en vez de mostrar el stack trace crudo
  /// de Flutter/Dart (ej. "Failed host lookup: ... errno = 7").
  String _traducirErrorRed(Object e) {
    final msg = e.toString();
    if (msg.contains('Failed host lookup') ||
        msg.contains('SocketException') ||
        msg.contains('No address associated with hostname')) {
      return 'No se pudo conectar con el servidor. Revisa tu conexión a '
          'internet (Wi-Fi o datos móviles) e intenta de nuevo.';
    }
    if (msg.contains('TimeoutException') || msg.contains('timed out')) {
      return 'La conexión tardó demasiado. Verifica tu internet e '
          'intenta de nuevo.';
    }
    if (msg.contains('ClientException')) {
      return 'No se pudo comunicar con el servidor. Revisa tu conexión '
          'e intenta de nuevo.';
    }
    return 'No se pudo conectar. Revisa tu conexión a internet e '
        'intenta de nuevo.';
  }

  String _traducirError(String msg) {
    if (msg.contains('Failed host lookup') ||
        msg.contains('SocketException') ||
        msg.contains('No address associated with hostname') ||
        msg.contains('ClientException') ||
        msg.contains('timed out') ||
        msg.contains('TimeoutException')) {
      return _traducirErrorRed(msg);
    }
    if (msg.contains('Invalid login credentials')) {
      return 'Email o contraseña incorrectos';
    }
    if (msg.contains('Email not confirmed')) {
      return 'Confirma tu email antes de iniciar sesión';
    }
    if (msg.contains('User already registered')) {
      return 'Este email ya está registrado';
    }
    if (msg.contains('Password should be at least')) {
      return 'La contraseña debe tener al menos 6 caracteres';
    }
    if (msg.contains('Unable to validate email')) {
      return 'Email inválido';
    }
    return msg;
  }
}

class AuthResult {
  final bool success;
  final User? user;
  final String? error;

  AuthResult({required this.success, this.user, this.error});
}
