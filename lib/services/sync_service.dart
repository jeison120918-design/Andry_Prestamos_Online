import 'dart:async';
import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../main.dart' show supabaseListo;
import 'auth_service.dart';

/// Tipos de operacion pendiente
enum OpTipo { insertar, actualizar, eliminar }

/// Una operación pendiente de sincronizar.
///
/// IMPORTANTE: `userId` puede ser null si la operación se
/// registró sin sesión iniciada. Al hacer login se re-estampa
/// con el UID del usuario nuevo y se sube.
class OpPendiente {
  final String tabla;
  final OpTipo tipo;
  final Map<String, dynamic> datos;
  final String? localId;
  final DateTime timestamp;
  final String? userId;

  OpPendiente({
    required this.tabla,
    required this.tipo,
    required this.datos,
    this.localId,
    required this.timestamp,
    this.userId,
  });

  Map<String, dynamic> toJson() => {
        'tabla': tabla,
        'tipo': tipo.name,
        'datos': datos,
        'localId': localId,
        'timestamp': timestamp.toIso8601String(),
        'userId': userId ?? datos['user_id'],
      };

  factory OpPendiente.fromJson(Map<String, dynamic> j) => OpPendiente(
        tabla: j['tabla'],
        tipo: OpTipo.values.firstWhere((e) => e.name == j['tipo']),
        datos: Map<String, dynamic>.from(j['datos']),
        localId: j['localId'],
        timestamp: DateTime.parse(j['timestamp']),
        userId: j['userId'] ?? j['datos']?['user_id'],
      );

  OpPendiente copyConUserId(String uid) => OpPendiente(
        tabla: tabla,
        tipo: tipo,
        datos: {...datos, 'user_id': uid},
        localId: localId,
        timestamp: timestamp,
        userId: uid,
      );
}

class SyncService {
  static final SyncService _instance = SyncService._internal();
  factory SyncService() => _instance;
  SyncService._internal();

  static const String _pendingKey = 'sync_pending_ops';
  static const String _lastSyncKey = 'last_sync_ts';

  /// Cache de los datos descargados durante `sincronizar()`.
  Map<String, List<Map<String, dynamic>>>? _cacheDatosRemotos;

  /// Flag: la última descarga fue exitosa. Se usa como
  /// protección para que `descargarDatosNube()` NUNCA devuelva
  /// un mapa "vacío" que provenga de un error de red.
  bool _ultimaDescargaOk = false;

  bool _sincronizando = false;

  SupabaseClient? get _sb {
    if (!supabaseListo) return null;
    try {
      return Supabase.instance.client;
    } catch (_) {
      return null;
    }
  }

  String? get _userId => AuthService().currentUserId;

  // ─────────────────────────────────────────────
  // COLA OFFLINE
  // ─────────────────────────────────────────────

  Future<List<OpPendiente>> _cargarCola() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_pendingKey);
    if (raw == null) return [];
    try {
      final list = jsonDecode(raw) as List;
      return list
          .map((e) => OpPendiente.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> _guardarCola(List<OpPendiente> ops) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _pendingKey, jsonEncode(ops.map((e) => e.toJson()).toList()));
  }

  /// Encola una operación pendiente. SIEMPRE persiste, incluso
  /// sin sesión (userId puede quedar null).
  Future<void> encolar(OpPendiente op) async {
    final cola = await _cargarCola();
    final uid = _userId;
    final opFinal = OpPendiente(
      tabla: op.tabla,
      tipo: op.tipo,
      datos: op.datos,
      localId: op.localId,
      timestamp: op.timestamp,
      // Prioridad: 1) el que traía la op, 2) datos['user_id'], 3) sesión.
      userId: op.userId ?? op.datos['user_id'] as String? ?? uid,
    );
    cola.add(opFinal);
    await _guardarCola(cola);

    // Intentar subir en background solo si hay sesión y conexión.
    try {
      if (uid != null) {
        final results = await Connectivity().checkConnectivity();
        if (_hayConexion(results)) {
          // ignore: discarded_futures
          sincronizar(
            fusionarDespues: false,
            incluirHuerfanas: false,
          );
        }
      }
    } catch (_) {}
  }

  /// Re-estampa el user_id actual en TODAS las operaciones
  /// pendientes que estén huérfanas (sin userId). Se llama
  /// justo después de un login exitoso.
  Future<int> adoptarOpsHuerfanasParaUsuarioActual() async {
    final uid = _userId;
    if (uid == null) return 0;
    final cola = await _cargarCola();
    int adoptadas = 0;
    final nueva = cola.map((op) {
      final opUid = op.userId ?? op.datos['user_id'] as String?;
      if (opUid == null) {
        adoptadas++;
        return op.copyConUserId(uid);
      }
      return op;
    }).toList();
    if (adoptadas > 0) {
      await _guardarCola(nueva);
    }
    return adoptadas;
  }

  /// Descarta operaciones pendientes que pertenecen a un
  /// usuario distinto del actual (evita subir datos de otra
  /// cuenta al hacer login con una diferente).
  Future<void> descartarOpsDeOtrosUsuarios({
    bool conservarHuerfanas = true,
  }) async {
    final uid = _userId;
    if (uid == null) return;
    final cola = await _cargarCola();
    final filtradas = cola.where((op) {
      final opUid = op.userId ?? op.datos['user_id'] as String?;
      if (opUid == uid) return true;
      if (opUid == null) return conservarHuerfanas;
      return false;
    }).toList();
    if (filtradas.length != cola.length) {
      await _guardarCola(filtradas);
    }
  }

  Future<void> limpiarColaCompleta() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_pendingKey);
  }

  // ─────────────────────────────────────────────
  // SINCRONIZACIÓN PRINCIPAL
  // ─────────────────────────────────────────────

  Future<SyncResult> sincronizar({
    bool fusionarDespues = true,
    bool incluirHuerfanas = true,
  }) async {
    if (_sincronizando) {
      return SyncResult(ok: true, msg: 'Sincronización ya en curso');
    }
    if (_sb == null) return SyncResult(ok: false, msg: 'Nube no configurada');
    final uid = _userId;
    if (uid == null) return SyncResult(ok: false, msg: 'No autenticado');

    _sincronizando = true;
    try {
      final results = await Connectivity().checkConnectivity().timeout(
          const Duration(seconds: 5),
          onTimeout: () => [ConnectivityResult.none]);
      if (!_hayConexion(results)) {
        return SyncResult(ok: false, msg: 'Sin conexión');
      }

      // 1. Adoptar operaciones huérfanas (sin uid) solo cuando la
      //    ruta de sincronización explícitamente lo permite.
      if (incluirHuerfanas) {
        await adoptarOpsHuerfanasParaUsuarioActual();
      }

      // 2. Descartar ops de otros usuarios. En flujos autenticados
      //    normales también descartamos las huérfanas para evitar que
      //    datos anónimos/locales terminen subiéndose por accidente a
      //    una cuenta de Supabase ya existente.
      await descartarOpsDeOtrosUsuarios(
        conservarHuerfanas: incluirHuerfanas,
      );

      // 3. Subir únicamente lo que realmente pertenece al usuario actual.
      //    Si la cola contiene huérfanas y esta ruta no debe adoptarlas,
      //    se conservan intactas en SharedPreferences para una eventual
      //    migración manual posterior, pero NO se suben ahora.
      final colaCompleta = await _cargarCola();
      final fallos = <OpPendiente>[];
      final noProcesadas = <OpPendiente>[];
      for (final op in colaCompleta) {
        final opUid = op.userId ?? op.datos['user_id'] as String?;
        final esDelUsuarioActual = opUid == uid;
        final esHuerfana = opUid == null;
        final debeProcesarse =
            esDelUsuarioActual || (incluirHuerfanas && esHuerfana);

        if (!debeProcesarse) {
          noProcesadas.add(op);
          continue;
        }

        final exito = await _ejecutarOp(op, uid);
        if (!exito) fallos.add(op);
      }
      await _guardarCola([...noProcesadas, ...fallos]);

      // 4. Descargar (con protección).
      final descarga = await _descargarDeSupabaseSeguro(uid);
      if (descarga != null) {
        _cacheDatosRemotos = descarga;
        _ultimaDescargaOk = true;
      } else {
        _cacheDatosRemotos = null;
        _ultimaDescargaOk = false;
      }

      // 5. Fusionar en SQLite solo si se pidió Y la descarga fue OK.
      if (fusionarDespues && _ultimaDescargaOk) {
        await _fusionarConDBHelper();
      }

      // 6. Timestamp.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_lastSyncKey, DateTime.now().toIso8601String());

      final pendientes = fallos.length;
      return SyncResult(
        ok: pendientes == 0,
        msg: pendientes == 0
            ? 'Sincronizado correctamente'
            : '$pendientes cambios pendientes',
      );
    } catch (e) {
      // ignore: avoid_print
      print('[SyncService] sincronizar error: $e');
      return SyncResult(ok: false, msg: 'Error: $e');
    } finally {
      _sincronizando = false;
    }
  }

  Future<void> _fusionarConDBHelper() async {
    if (_fusionarCallback != null) {
      await _fusionarCallback!();
    }
  }

  Future<void> Function()? _fusionarCallback;

  void registrarFusionCallback(Future<void> Function() callback) {
    _fusionarCallback = callback;
  }

  // ─────────────────────────────────────────────
  // SUBIR OPERACIÓN
  // ─────────────────────────────────────────────

  Future<bool> _ejecutarOp(OpPendiente op, String uid) async {
    final sb = _sb;
    if (sb == null) return false;

    // Blindaje: solo subir ops del usuario actual.
    final opUid = op.userId ?? op.datos['user_id'] as String?;
    if (opUid != null && opUid != uid) {
      // Consumida (para no acumular basura de otras cuentas).
      // ignore: avoid_print
      print('[SyncService] Descartando op de otro usuario ($opUid)');
      return true;
    }

    try {
      final datos = Map<String, dynamic>.from(op.datos);
      datos['user_id'] = uid;

      switch (op.tipo) {
        case OpTipo.insertar:
        case OpTipo.actualizar:
          await sb
              .from(op.tabla)
              .upsert(datos, onConflict: 'id')
              .timeout(const Duration(seconds: 15));
          break;
        case OpTipo.eliminar:
          final id = datos['id'];
          if (id != null) {
            await sb
                .from(op.tabla)
                .delete()
                .eq('user_id', uid)
                .eq('id', id)
                .timeout(const Duration(seconds: 15));
          }
          break;
      }
      return true;
    } catch (e) {
      // ignore: avoid_print
      print('[SyncService] Error op ${op.tipo.name} en ${op.tabla}: $e');
      return false;
    }
  }

  // ─────────────────────────────────────────────
  // DESCARGAR DATOS (SEGURO)
  // ─────────────────────────────────────────────

  /// Descarga tabla por tabla. Si CUALQUIER tabla falla,
  /// devuelve null → indica descarga fallida y el llamador
  /// NO debe reemplazar datos locales.
  Future<Map<String, List<Map<String, dynamic>>>?>
      _descargarDeSupabaseSeguro(String uid) async {
    final sb = _sb;
    if (sb == null) return null;

    const tablas = [
      'prestamistas',
      'clientes',
      'prestamos',
      'cuotas',
      'pagos',
      'movimientos_capital',
    ];

    final resultado = <String, List<Map<String, dynamic>>>{};
    for (final tabla in tablas) {
      try {
        final rows = await sb
            .from(tabla)
            .select()
            .eq('user_id', uid)
            .timeout(const Duration(seconds: 20));
        resultado[tabla] = List<Map<String, dynamic>>.from(rows);
        // ignore: avoid_print
        print('[SyncService] ↓ $tabla: ${resultado[tabla]!.length} filas');
      } catch (e) {
        // ignore: avoid_print
        print('[SyncService] Error bajando $tabla: $e — descarga abortada');
        return null; // ABORTAR: descarga incompleta.
      }
    }
    return resultado;
  }

  /// Retorna los datos remotos SOLO si la descarga fue exitosa.
  /// Si no, lanza excepción → DBHelper aborta la fusión y NO
  /// borra los datos locales.
  Future<Map<String, List<Map<String, dynamic>>>> descargarDatosNube() async {
    if (_cacheDatosRemotos != null && _ultimaDescargaOk) {
      final datos = _cacheDatosRemotos!;
      _cacheDatosRemotos = null;
      _ultimaDescargaOk = false;
      return datos;
    }
    final uid = _userId;
    if (uid == null) {
      throw StateError('descargarDatosNube: sin sesión');
    }
    final datos = await _descargarDeSupabaseSeguro(uid);
    if (datos == null) {
      throw StateError('descargarDatosNube: fallo de red o timeout');
    }
    return datos;
  }

  // ─────────────────────────────────────────────
  // HELPERS
  // ─────────────────────────────────────────────

  Future<DateTime?> ultimaSincronizacion() async {
    final prefs = await SharedPreferences.getInstance();
    final ts = prefs.getString(_lastSyncKey);
    if (ts == null) return null;
    return DateTime.tryParse(ts);
  }

  Future<int> cantidadPendientes() async => (await _cargarCola()).length;

  Future<int> cantidadPendientesUsuarioActual() async {
    final uid = _userId;
    if (uid == null) return 0;
    final cola = await _cargarCola();
    return cola.where((op) {
      final opUid = op.userId ?? op.datos['user_id'] as String?;
      return opUid == uid;
    }).length;
  }

  StreamSubscription<List<ConnectivityResult>>? _connSub;

  void iniciarEscuchaConectividad(Function() onSync) {
    _connSub?.cancel();
    try {
      _connSub = Connectivity().onConnectivityChanged.listen(
          (List<ConnectivityResult> results) async {
        try {
          if (_hayConexion(results) && _userId != null && _sb != null) {
            await sincronizar(
              fusionarDespues: false,
              incluirHuerfanas: false,
            );
            onSync();
          }
        } catch (_) {}
      }, onError: (_) {});
    } catch (_) {}
  }

  bool _hayConexion(List<ConnectivityResult> results) =>
      results.isNotEmpty && results.any((r) => r != ConnectivityResult.none);
}

class SyncResult {
  final bool ok;
  final String msg;
  SyncResult({required this.ok, required this.msg});
}
