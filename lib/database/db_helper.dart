import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'dart:io';
import 'dart:math';

import '../models/prestamista.dart';
import '../models/cliente.dart';
import '../models/prestamo.dart';
import '../models/cuota.dart';
import '../models/pago.dart';
import '../models/movimiento_capital.dart';
import '../services/auth_service.dart';
import '../services/sync_service.dart';
import '../utils/generador_cuotas.dart';

/// =========================================================
/// DBHelper v6 — Integridad referencial + reversión de capital
/// =========================================================
/// CAMBIOS CRÍTICOS RESPECTO A v5:
///  1) Eliminación en CASCADA REAL dentro de una transacción
///     atómica:
///       Cliente  → préstamos → cuotas → pagos → movimientos
///       Préstamo → cuotas    → pagos  → movimientos
///       Pago     → revierte movimiento pago_recibido +
///                  recalcula estado de la cuota
///  2) Reversión de capital: cada operación financiera se
///     compensa con un movimiento inverso (o se borran los
///     movimientos referenciados dentro de la misma tx).
///  3) _encolarSync SIEMPRE persiste la operación, incluso
///     sin sesión: la cola local es la fuente de verdad de
///     lo pendiente. Al hacer login se re-estampa el user_id
///     y se sube.
///  4) sincronizarDesdeNube ya NO borra datos locales salvo
///     que la descarga haya sido exitosa y consistente. Si
///     falla o llega vacía por error, se aborta y se conservan
///     los datos locales.
///  5) _userId se lee UNA sola vez por operación (variable
///     local `uid`), garantizando consistencia si la sesión
///     cambia a mitad de la ejecución.
/// =========================================================
class DBHelper {
  static final DBHelper _instance = DBHelper._internal();
  factory DBHelper() => _instance;
  DBHelper._internal() {
    SyncService().registrarFusionCallback(sincronizarDesdeNube);
  }

  static Database? _db;
  static final Random _rng = Random.secure();

  /// Genera un ID globalmente único (compatible con BIGINT).
  int _nuevoId() {
    final ts = DateTime.now().millisecondsSinceEpoch; // ~41 bits
    final rand = _rng.nextInt(0xFFFF); // 16 bits
    return (ts * 0x10000) + rand;
  }

  /// Lectura única del user_id del usuario actual. Usar SIEMPRE
  /// esta variable local dentro de cada operación en vez de
  /// consultar _userId múltiples veces.
  String? _uidActual() => AuthService().currentUserId;

  /// Deriva el estado REAL del préstamo exclusivamente a partir de sus cuotas.
  /// Esto evita que un estado persistido incorrecto (p.ej. 'pagado',
  /// 'completado' o 'congelado' heredado de sincronizaciones viejas) deje al
  /// cliente fuera de la operativa normal.
  String _estadoPrestamoDesdeCuotas(List<Cuota> cuotas) {
    if (cuotas.isEmpty) return 'activo';

    final pendientes = cuotas.where((c) => !c.estaPagada).toList();
    if (pendientes.isEmpty) return 'pagado';

    final hoy = _ymd(DateTime.now());
    final hayMora = pendientes.any((c) => c.fechaVencimiento.compareTo(hoy) < 0);
    return hayMora ? 'mora' : 'activo';
  }

  Future<void> recalcularEstadoPrestamo(int prestamoId) async {
    final db = await database;
    final uid = _uidActual();
    final outbox = <Map<String, dynamic>>[];

    await db.transaction((txn) async {
      await _recalcularEstadoPrestamoEnTx(txn, prestamoId, uid, outbox);
    });

    await _flushOutbox(outbox, uid);
  }

  Future<void> normalizarEstadosPrestamos({int? clienteId}) async {
    // 0) Primero reparar préstamos que quedaron sin cuotas (por una
    //    interrupción entre insertPrestamo y el batch de cuotas, un
    //    fallo de sincronización a mitad de camino, o datos importados
    //    incompletos). Sin esto, esos préstamos quedan atascados en
    //    "0/0" para siempre, aunque el estado diga 'activo': no se
    //    puede cobrar nada porque no existe cronograma que cobrar.
    await repararPrestamosSinCuotas(clienteId: clienteId);

    final db = await database;
    final uid = _uidActual();
    final outbox = <Map<String, dynamic>>[];

    await db.transaction((txn) async {
      final List<Map<String, Object?>> rows;
      if (uid != null) {
        rows = clienteId == null
            ? await txn.query('prestamos',
                columns: ['id'],
                where: 'user_id = ?',
                whereArgs: [uid])
            : await txn.query('prestamos',
                columns: ['id'],
                where: 'cliente_id = ? AND user_id = ?',
                whereArgs: [clienteId, uid]);
      } else {
        rows = clienteId == null
            ? await txn.query('prestamos',
                columns: ['id'],
                where: 'user_id IS NULL')
            : await txn.query('prestamos',
                columns: ['id'],
                where: 'cliente_id = ? AND user_id IS NULL',
                whereArgs: [clienteId]);
      }

      for (final row in rows) {
        final prestamoId = row['id'] as int;
        await _recalcularEstadoPrestamoEnTx(txn, prestamoId, uid, outbox);
      }
    });

    await _flushOutbox(outbox, uid);
  }

  /// Detecta préstamos que NO tienen ninguna cuota cargada (el
  /// síntoma visible es "Cuotas 0/0" y "Saldo 0,00" de forma
  /// permanente, como si el préstamo estuviera congelado) y les
  /// regenera el cronograma completo a partir de los datos que el
  /// propio préstamo ya tiene guardados (capital, tasa, modalidad,
  /// número de cuotas y fecha de inicio). Así el préstamo vuelve a
  /// operar con normalidad sin perder ni alterar el capital, la tasa
  /// o la fecha originalmente pactada.
  ///
  /// Es seguro llamarla repetidamente: un préstamo que ya tiene
  /// cuotas nunca se toca.
  Future<int> repararPrestamosSinCuotas({int? clienteId}) async {
    final db = await database;
    final uid = _uidActual();

    final List<Map<String, Object?>> rows;
    if (uid != null) {
      rows = clienteId == null
          ? await db.query('prestamos', where: 'user_id = ?', whereArgs: [uid])
          : await db.query('prestamos',
              where: 'cliente_id = ? AND user_id = ?',
              whereArgs: [clienteId, uid]);
    } else {
      rows = clienteId == null
          ? await db.query('prestamos', where: 'user_id IS NULL')
          : await db.query('prestamos',
              where: 'cliente_id = ? AND user_id IS NULL',
              whereArgs: [clienteId]);
    }

    int reparados = 0;
    for (final row in rows) {
      final prestamoId = row['id'] as int;

      final countRes = uid != null
          ? await db.rawQuery(
              'SELECT COUNT(*) AS c FROM cuotas WHERE prestamo_id = ? AND user_id = ?',
              [prestamoId, uid])
          : await db.rawQuery(
              'SELECT COUNT(*) AS c FROM cuotas WHERE prestamo_id = ? AND user_id IS NULL',
              [prestamoId]);
      final tieneCuotas = (countRes.first['c'] as int) > 0;
      if (tieneCuotas) continue;

      final p = Prestamo.fromMap(Map<String, dynamic>.from(row));
      final numCuotas = p.numCuotas > 0 ? p.numCuotas : 1;
      DateTime fechaInicio;
      try {
        fechaInicio = DateTime.parse(p.fechaInicio);
      } catch (_) {
        fechaInicio = DateTime.now();
      }
      final montoTotal = p.montoTotal > 0
          ? p.montoTotal
          : p.capital + (p.capital * p.tasaInteres / 100);

      final cuotasNuevas = generarCuotas(
        prestamoId: prestamoId,
        montoTotal: montoTotal,
        numCuotas: numCuotas,
        modalidad: p.modalidad,
        fechaInicio: fechaInicio,
      );
      await insertCuotasBatch(cuotasNuevas);
      reparados++;
    }
    return reparados;
  }

  Future<void> _recalcularEstadoPrestamoEnTx(
    Transaction txn,
    int prestamoId,
    String? uid,
    List<Map<String, dynamic>> outbox,
  ) async {
    final prestamoRows = uid == null
        ? await txn.query('prestamos',
            where: 'id = ?', whereArgs: [prestamoId], limit: 1)
        : await txn.query('prestamos',
            where: 'id = ? AND user_id = ?',
            whereArgs: [prestamoId, uid],
            limit: 1);
    if (prestamoRows.isEmpty) return;

    final prestamo = Map<String, dynamic>.from(prestamoRows.first);
    final cuotasRows = uid == null
        ? await txn.query('cuotas',
            where: 'prestamo_id = ?',
            whereArgs: [prestamoId],
            orderBy: 'numero ASC')
        : await txn.query('cuotas',
            where: 'prestamo_id = ? AND user_id = ?',
            whereArgs: [prestamoId, uid],
            orderBy: 'numero ASC');

    final cuotas = cuotasRows.map((m) => Cuota.fromMap(m)).toList();
    final nuevoEstado = _estadoPrestamoDesdeCuotas(cuotas);
    final estadoActual = (prestamo['estado'] ?? 'activo').toString().toLowerCase();

    if (estadoActual == nuevoEstado) return;

    prestamo['estado'] = nuevoEstado;
    if (uid != null) prestamo['user_id'] = uid;

    final where = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
    final whereArgs = uid == null ? [prestamoId] : [prestamoId, uid];
    await txn.update('prestamos', prestamo, where: where, whereArgs: whereArgs);

    outbox.add({
      'tabla': 'prestamos',
      'tipo': OpTipo.actualizar,
      'datos': prestamo,
    });
  }

  Future<Database> get database async {
    if (_db != null) return _db!;
    _db = await _initDB();
    return _db!;
  }

  Future<Database> _initDB() async {
    final dir = await getApplicationDocumentsDirectory();
    final path = join(dir.path, 'andry_prestamos.db');
    return await openDatabase(
      path,
      version: 6,
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
      onConfigure: (db) async {
        // Foreign keys activadas para reforzar la integridad
        // aunque nosotros hacemos la cascada manualmente para
        // poder también revertir capital.
        await db.execute('PRAGMA foreign_keys = ON');
      },
    );
  }

  Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE prestamistas (
        id INTEGER PRIMARY KEY,
        nombre TEXT NOT NULL,
        cedula TEXT,
        telefono TEXT,
        direccion TEXT,
        capital_inicial REAL DEFAULT 0,
        fecha_registro TEXT,
        user_id TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE clientes (
        id INTEGER PRIMARY KEY,
        prestamista_id INTEGER NOT NULL,
        nombre TEXT NOT NULL,
        cedula TEXT,
        telefono TEXT,
        direccion TEXT,
        referencia TEXT,
        fecha_registro TEXT,
        user_id TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE prestamos (
        id INTEGER PRIMARY KEY,
        cliente_id INTEGER NOT NULL,
        capital REAL NOT NULL,
        tasa_interes REAL NOT NULL,
        monto_total REAL NOT NULL,
        modalidad TEXT NOT NULL,
        num_cuotas INTEGER NOT NULL,
        fecha_inicio TEXT NOT NULL,
        monto_penalidad REAL DEFAULT 0,
        estado TEXT DEFAULT 'activo',
        user_id TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE cuotas (
        id INTEGER PRIMARY KEY,
        prestamo_id INTEGER NOT NULL,
        numero INTEGER NOT NULL,
        monto REAL NOT NULL,
        fecha_vencimiento TEXT NOT NULL,
        pagada INTEGER DEFAULT 0,
        monto_pagado REAL DEFAULT 0,
        fecha_pago TEXT,
        penalidad_aplicada REAL DEFAULT 0,
        user_id TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE pagos (
        id INTEGER PRIMARY KEY,
        cuota_id INTEGER NOT NULL,
        monto REAL NOT NULL,
        penalidad REAL DEFAULT 0,
        fecha TEXT NOT NULL,
        observaciones TEXT,
        user_id TEXT
      )
    ''');
    await db.execute('''
      CREATE TABLE movimientos_capital (
        id INTEGER PRIMARY KEY,
        tipo TEXT NOT NULL,
        monto REAL NOT NULL,
        descripcion TEXT,
        fecha TEXT NOT NULL,
        referencia_id INTEGER,
        user_id TEXT
      )
    ''');
    // Índices para acelerar cascadas y consultas por usuario.
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_clientes_user ON clientes(user_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_prestamos_cliente ON prestamos(cliente_id, user_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_cuotas_prestamo ON cuotas(prestamo_id, user_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_pagos_cuota ON pagos(cuota_id, user_id)');
    await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_mov_ref ON movimientos_capital(referencia_id, tipo, user_id)');
  }

  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    if (oldVersion < 3) {
      await db.execute('''
        CREATE TABLE IF NOT EXISTS movimientos_capital (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          tipo TEXT NOT NULL,
          monto REAL NOT NULL,
          descripcion TEXT,
          fecha TEXT NOT NULL,
          referencia_id INTEGER
        )
      ''');
    }
    if (oldVersion < 4) {
      final tablas = [
        'prestamistas', 'clientes', 'prestamos',
        'cuotas', 'pagos', 'movimientos_capital'
      ];
      for (final t in tablas) {
        try {
          await db.execute('ALTER TABLE $t ADD COLUMN user_id TEXT');
        } catch (_) {}
      }
    }
    if (oldVersion < 5) {
      final tablas = [
        'prestamistas', 'clientes', 'prestamos',
        'cuotas', 'pagos', 'movimientos_capital'
      ];
      for (final t in tablas) {
        try {
          await db.delete(t, where: 'user_id IS NULL');
        } catch (_) {}
      }
    }
    if (oldVersion < 6) {
      // v6: crear índices para acelerar cascadas.
      try {
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_clientes_user ON clientes(user_id)');
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_prestamos_cliente ON prestamos(cliente_id, user_id)');
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_cuotas_prestamo ON cuotas(prestamo_id, user_id)');
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_pagos_cuota ON pagos(cuota_id, user_id)');
        await db.execute(
            'CREATE INDEX IF NOT EXISTS idx_mov_ref ON movimientos_capital(referencia_id, tipo, user_id)');
      } catch (_) {}
    }
  }

  // ─────────────────────────────────────────────
  // Helper: encolar sync (ROBUSTO)
  // ─────────────────────────────────────────────
  /// SIEMPRE persiste la operación en la cola local, incluso
  /// si aún no hay un `user_id` de sesión. La cola es la fuente
  /// de verdad de lo pendiente; al hacer login se re-estampa
  /// el UID a las operaciones huérfanas y se suben.
  Future<void> _encolarSync(
    String tabla,
    OpTipo tipo,
    Map<String, dynamic> datos, {
    String? uid,
  }) async {
    final resolvedUid = uid ?? _uidActual();
    final payload = Map<String, dynamic>.from(datos);
    if (resolvedUid != null) {
      payload['user_id'] = resolvedUid;
    }
    await SyncService().encolar(OpPendiente(
      tabla: tabla,
      tipo: tipo,
      datos: payload,
      timestamp: DateTime.now(),
      userId: resolvedUid, // puede ser null → se re-estampa al login
    ));
  }

  // ─────────────────────────────────────────────
  // LIMPIEZA / RESET por usuario
  // ─────────────────────────────────────────────
  Future<void> limpiarDatosUsuarioActual() async {
    final uid = _uidActual();
    if (uid == null) return;
    final db = await database;
    await db.transaction((txn) async {
      const tablas = [
        'pagos', 'cuotas', 'prestamos', 'clientes',
        'movimientos_capital', 'prestamistas',
      ];
      for (final t in tablas) {
        await txn.delete(t, where: 'user_id = ?', whereArgs: [uid]);
      }
    });
  }

  Future<void> limpiarTodaLaBaseLocal() async {
    final db = await database;
    await db.transaction((txn) async {
      const tablas = [
        'pagos', 'cuotas', 'prestamos', 'clientes',
        'movimientos_capital', 'prestamistas',
      ];
      for (final t in tablas) {
        await txn.delete(t);
      }
    });
  }

  /// Elimina de SQLite cualquier dato que NO pertenezca al usuario
  /// autenticado actual. Sirve para evitar arrastrar restos de otras
  /// cuentas (o datos anónimos antiguos) cuando la app cambia de
  /// sesión y vuelve a hidratarse desde Supabase.
  Future<void> limpiarDatosAjenosAlUsuarioActual({
    required String uidActual,
    bool incluirAnonimos = true,
  }) async {
    final db = await database;
    await db.transaction((txn) async {
      const tablas = [
        'pagos', 'cuotas', 'prestamos', 'clientes',
        'movimientos_capital', 'prestamistas',
      ];
      for (final t in tablas) {
        await txn.delete(
          t,
          where: incluirAnonimos
              ? '(user_id IS NULL OR user_id <> ?)' 
              : 'user_id IS NOT NULL AND user_id <> ?',
          whereArgs: [uidActual],
        );
      }
    });
  }

  // ─────────────────────────────────────────────
  // PRESTAMISTA
  // ─────────────────────────────────────────────
  Future<Prestamista?> getPrestamistaUnico() async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('prestamistas',
            where: 'user_id = ?',
            whereArgs: [uid],
            orderBy: 'id ASC',
            limit: 1)
        : await db.query('prestamistas',
            where: 'user_id IS NULL',
            orderBy: 'id ASC',
            limit: 1);
    if (res.isEmpty) return null;
    return Prestamista.fromMap(res.first);
  }

  Future<bool> hayPrestamistaConfigurado() async =>
      (await getPrestamistaUnico()) != null;

  Future<int> insertPrestamista(Prestamista p) async {
    final db = await database;
    final uid = _uidActual();
    final map = p.toMap();
    final id = p.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await db.insert('prestamistas', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    p.id = id;
    if (p.capitalInicial > 0) {
      await insertMovimientoCapital(MovimientoCapital(
        tipo: 'inyeccion',
        monto: p.capitalInicial,
        descripcion: 'Capital inicial de apertura',
        fecha: p.fechaRegistro,
      ));
    }
    await _encolarSync('prestamistas', OpTipo.insertar, map, uid: uid);
    return id;
  }

  Future<int> updatePrestamista(Prestamista p) async {
    final db = await database;
    final uid = _uidActual();
    final map = p.toMap();
    if (uid != null) map['user_id'] = uid;
    final r = uid == null
        ? await db.update('prestamistas', map,
            where: 'id = ?', whereArgs: [p.id])
        : await db.update('prestamistas', map,
            where: 'id = ? AND user_id = ?', whereArgs: [p.id, uid]);
    await _encolarSync('prestamistas', OpTipo.actualizar, map, uid: uid);
    return r;
  }

  // ─────────────────────────────────────────────
  // MOVIMIENTOS DE CAPITAL
  // ─────────────────────────────────────────────
  Future<int> insertMovimientoCapital(MovimientoCapital m) async {
    final db = await database;
    final uid = _uidActual();
    final map = m.toMap();
    final id = m.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await db.insert('movimientos_capital', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    m.id = id;
    await _encolarSync('movimientos_capital', OpTipo.insertar, map, uid: uid);
    return id;
  }

  /// Inserta un movimiento dentro de una transacción existente.
  /// Devuelve el ID generado. La operación se encola FUERA de la
  /// transacción (después de commit) para no bloquear la escritura.
  Future<int> _insertMovimientoEnTx(
    Transaction txn,
    MovimientoCapital m,
    String? uid,
    List<Map<String, dynamic>> outboxSync,
  ) async {
    final map = m.toMap();
    final id = m.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await txn.insert('movimientos_capital', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    m.id = id;
    outboxSync.add({
      'tabla': 'movimientos_capital',
      'tipo': OpTipo.insertar,
      'datos': map,
    });
    return id;
  }

  Future<List<MovimientoCapital>> getMovimientosCapital() async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('movimientos_capital',
            where: 'user_id = ?', whereArgs: [uid], orderBy: 'id DESC')
        : await db.query('movimientos_capital',
            where: 'user_id IS NULL', orderBy: 'id DESC');
    return res.map((m) => MovimientoCapital.fromMap(m)).toList();
  }

  Future<double> getCapitalActual() async {
    final db = await database;
    final uid = _uidActual();
    final r = uid != null
        ? await db.rawQuery('''
            SELECT IFNULL(SUM(
              CASE WHEN tipo='inyeccion' OR tipo='pago_recibido'
                   THEN monto ELSE -monto END), 0) AS capital_actual
            FROM movimientos_capital WHERE user_id = ?
          ''', [uid])
        : await db.rawQuery('''
            SELECT IFNULL(SUM(
              CASE WHEN tipo='inyeccion' OR tipo='pago_recibido'
                   THEN monto ELSE -monto END), 0) AS capital_actual
            FROM movimientos_capital WHERE user_id IS NULL
          ''');
    final val = r.first['capital_actual'];
    return val != null ? (val as num).toDouble() : 0.0;
  }

  Future<double> getCapitalEnPrestamos() async {
    final db = await database;
    final uid = _uidActual();
    final r = uid != null
        ? await db.rawQuery('''
            SELECT IFNULL(SUM(p.capital),0) AS total
            FROM prestamos p
            WHERE p.user_id = ?
              AND (
                NOT EXISTS (
                  SELECT 1 FROM cuotas c0
                  WHERE c0.prestamo_id = p.id AND c0.user_id = ?
                )
                OR EXISTS (
                  SELECT 1 FROM cuotas c1
                  WHERE c1.prestamo_id = p.id
                    AND c1.user_id = ?
                    AND c1.pagada = 0
                )
              )
          ''', [uid, uid, uid])
        : await db.rawQuery('''
            SELECT IFNULL(SUM(p.capital),0) AS total
            FROM prestamos p
            WHERE p.user_id IS NULL
              AND (
                NOT EXISTS (
                  SELECT 1 FROM cuotas c0
                  WHERE c0.prestamo_id = p.id AND c0.user_id IS NULL
                )
                OR EXISTS (
                  SELECT 1 FROM cuotas c1
                  WHERE c1.prestamo_id = p.id
                    AND c1.user_id IS NULL
                    AND c1.pagada = 0
                )
              )
          ''');
    return (r.first['total'] as num).toDouble();
  }

  // ─────────────────────────────────────────────
  // CLIENTES
  // ─────────────────────────────────────────────
  Future<int> insertCliente(Cliente c) async {
    final db = await database;
    final uid = _uidActual();
    final map = c.toMap();
    final id = c.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await db.insert('clientes', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    c.id = id;
    await _encolarSync('clientes', OpTipo.insertar, map, uid: uid);
    return id;
  }

  Future<List<Cliente>> getClientes({int? prestamistaId}) async {
    final db = await database;
    final uid = _uidActual();
    final List<Map<String, Object?>> res;
    if (uid != null) {
      res = prestamistaId == null
          ? await db.query('clientes',
              where: 'user_id = ?', whereArgs: [uid], orderBy: 'nombre')
          : await db.query('clientes',
              where: 'prestamista_id = ? AND user_id = ?',
              whereArgs: [prestamistaId, uid],
              orderBy: 'nombre');
    } else {
      res = prestamistaId == null
          ? await db.query('clientes',
              where: 'user_id IS NULL', orderBy: 'nombre')
          : await db.query('clientes',
              where: 'prestamista_id = ? AND user_id IS NULL',
              whereArgs: [prestamistaId],
              orderBy: 'nombre');
    }
    return res.map((m) => Cliente.fromMap(m)).toList();
  }

  Future<Cliente?> getCliente(int id) async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('clientes',
            where: 'id = ? AND user_id = ?', whereArgs: [id, uid])
        : await db.query('clientes', where: 'id = ?', whereArgs: [id]);
    if (res.isEmpty) return null;
    return Cliente.fromMap(res.first);
  }

  Future<int> updateCliente(Cliente c) async {
    final db = await database;
    final uid = _uidActual();
    final map = c.toMap();
    if (uid != null) map['user_id'] = uid;
    final r = uid == null
        ? await db.update('clientes', map,
            where: 'id = ?', whereArgs: [c.id])
        : await db.update('clientes', map,
            where: 'id = ? AND user_id = ?', whereArgs: [c.id, uid]);
    await _encolarSync('clientes', OpTipo.actualizar, map, uid: uid);
    return r;
  }

  // ─────────────────────────────────────────────
  // ELIMINACIÓN EN CASCADA — CLIENTE
  // ─────────────────────────────────────────────
  /// Elimina un cliente y TODO lo relacionado dentro de una
  /// única transacción atómica:
  ///   Cliente
  ///     └── Préstamos del cliente
  ///           ├── Cuotas de cada préstamo
  ///           ├── Pagos de cada cuota
  ///           └── Movimientos de capital referenciados
  ///               (prestamo_otorgado, pago_recibido)
  ///
  /// Al eliminar cada préstamo se revierte el capital otorgado
  /// (borrando el movimiento 'prestamo_otorgado' correspondiente)
  /// y al eliminar cada pago se revierte 'pago_recibido'.
  /// De esta forma el balance del capital queda exactamente
  /// como estaba ANTES de crear el cliente.
  Future<int> deleteCliente(int id) async {
    final db = await database;
    final uid = _uidActual();
    final outbox = <Map<String, dynamic>>[];
    int filas = 0;

    await db.transaction((txn) async {
      // 1) Recuperar préstamos del cliente
      final prestamos = uid == null
          ? await txn.query('prestamos',
              columns: ['id'], where: 'cliente_id = ?', whereArgs: [id])
          : await txn.query('prestamos',
              columns: ['id'],
              where: 'cliente_id = ? AND user_id = ?',
              whereArgs: [id, uid]);

      for (final row in prestamos) {
        final prestamoId = row['id'] as int;
        await _eliminarPrestamoEnTx(txn, prestamoId, uid, outbox);
      }

      // 2) Eliminar cliente
      filas = uid == null
          ? await txn.delete('clientes', where: 'id = ?', whereArgs: [id])
          : await txn.delete('clientes',
              where: 'id = ? AND user_id = ?', whereArgs: [id, uid]);

      // 3) Registrar op de sync para eliminar cliente
      outbox.add({
        'tabla': 'clientes',
        'tipo': OpTipo.eliminar,
        'datos': {'id': id, if (uid != null) 'user_id': uid},
      });
    });

    // 4) Encolar TODAS las operaciones tras el commit exitoso
    await _flushOutbox(outbox, uid);
    return filas;
  }

  // ─────────────────────────────────────────────
  // PRESTAMOS
  // ─────────────────────────────────────────────
  Future<int> insertPrestamo(Prestamo p) async {
    final db = await database;
    final uid = _uidActual();
    final map = p.toMap();
    final id = p.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await db.insert('prestamos', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    p.id = id;
    await insertMovimientoCapital(MovimientoCapital(
      tipo: 'prestamo_otorgado',
      monto: p.capital,
      descripcion: 'Préstamo otorgado #$id',
      fecha: p.fechaInicio,
      referenciaId: id,
    ));
    await _encolarSync('prestamos', OpTipo.insertar, map, uid: uid);
    return id;
  }

  Future<List<Prestamo>> getPrestamos({int? clienteId}) async {
    final db = await database;
    final uid = _uidActual();
    final List<Map<String, Object?>> res;
    if (uid != null) {
      res = clienteId == null
          ? await db.query('prestamos',
              where: 'user_id = ?', whereArgs: [uid], orderBy: 'id DESC')
          : await db.query('prestamos',
              where: 'cliente_id = ? AND user_id = ?',
              whereArgs: [clienteId, uid],
              orderBy: 'id DESC');
    } else {
      res = clienteId == null
          ? await db.query('prestamos',
              where: 'user_id IS NULL', orderBy: 'id DESC')
          : await db.query('prestamos',
              where: 'cliente_id = ? AND user_id IS NULL',
              whereArgs: [clienteId],
              orderBy: 'id DESC');
    }
    return res.map((m) => Prestamo.fromMap(m)).toList();
  }

  Future<Prestamo?> getPrestamo(int id) async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('prestamos',
            where: 'id = ? AND user_id = ?', whereArgs: [id, uid])
        : await db.query('prestamos', where: 'id = ?', whereArgs: [id]);
    if (res.isEmpty) return null;
    return Prestamo.fromMap(res.first);
  }

  Future<int> updatePrestamo(Prestamo p) async {
    final db = await database;
    final uid = _uidActual();
    final map = p.toMap();
    if (uid != null) map['user_id'] = uid;
    final r = uid == null
        ? await db.update('prestamos', map,
            where: 'id = ?', whereArgs: [p.id])
        : await db.update('prestamos', map,
            where: 'id = ? AND user_id = ?', whereArgs: [p.id, uid]);
    await _encolarSync('prestamos', OpTipo.actualizar, map, uid: uid);
    return r;
  }

  // ─────────────────────────────────────────────
  // ELIMINACIÓN EN CASCADA — PRESTAMO
  // ─────────────────────────────────────────────
  /// Elimina un préstamo y TODO lo relacionado dentro de una
  /// única transacción atómica:
  ///   Préstamo
  ///     ├── Cuotas del préstamo
  ///     ├── Pagos de cada cuota
  ///     └── Movimiento 'prestamo_otorgado' (reversión de capital)
  ///     └── Movimientos 'pago_recibido' de las cuotas (reversión)
  Future<int> deletePrestamo(int id) async {
    final db = await database;
    final uid = _uidActual();
    final outbox = <Map<String, dynamic>>[];
    int filas = 0;

    await db.transaction((txn) async {
      filas = await _eliminarPrestamoEnTx(txn, id, uid, outbox);
    });

    await _flushOutbox(outbox, uid);
    return filas;
  }

  /// Lógica reusable de eliminación en cascada de un préstamo,
  /// llamable desde deletePrestamo o desde deleteCliente. TODAS
  /// las operaciones ocurren dentro de la transacción `txn`.
  Future<int> _eliminarPrestamoEnTx(
    Transaction txn,
    int prestamoId,
    String? uid,
    List<Map<String, dynamic>> outbox,
  ) async {
    // 1) Cuotas del préstamo
    final cuotas = uid == null
        ? await txn.query('cuotas',
            columns: ['id'],
            where: 'prestamo_id = ?',
            whereArgs: [prestamoId])
        : await txn.query('cuotas',
            columns: ['id'],
            where: 'prestamo_id = ? AND user_id = ?',
            whereArgs: [prestamoId, uid]);

    // 2) Por cada cuota: borrar pagos + revertir movimientos
    for (final cRow in cuotas) {
      final cuotaId = cRow['id'] as int;
      await _eliminarPagosDeCuotaEnTx(txn, cuotaId, uid, outbox);

      // Borrar la cuota
      final cuotaWhere = uid == null
          ? 'id = ?'
          : 'id = ? AND user_id = ?';
      final cuotaArgs =
          uid == null ? [cuotaId] : [cuotaId, uid];
      await txn.delete('cuotas', where: cuotaWhere, whereArgs: cuotaArgs);
      outbox.add({
        'tabla': 'cuotas',
        'tipo': OpTipo.eliminar,
        'datos': {'id': cuotaId, if (uid != null) 'user_id': uid},
      });
    }

    // 3) Revertir capital: borrar movimiento 'prestamo_otorgado'
    //    y cualquier movimiento asociado a este préstamo.
    final movsPrestamo = uid == null
        ? await txn.query('movimientos_capital',
            columns: ['id'],
            where: 'tipo = ? AND referencia_id = ?',
            whereArgs: ['prestamo_otorgado', prestamoId])
        : await txn.query('movimientos_capital',
            columns: ['id'],
            where: 'tipo = ? AND referencia_id = ? AND user_id = ?',
            whereArgs: ['prestamo_otorgado', prestamoId, uid]);

    for (final m in movsPrestamo) {
      final movId = m['id'] as int;
      final w = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
      final a = uid == null ? [movId] : [movId, uid];
      await txn.delete('movimientos_capital', where: w, whereArgs: a);
      outbox.add({
        'tabla': 'movimientos_capital',
        'tipo': OpTipo.eliminar,
        'datos': {'id': movId, if (uid != null) 'user_id': uid},
      });
    }

    // 4) Borrar el préstamo
    final where = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
    final args = uid == null ? [prestamoId] : [prestamoId, uid];
    final filas =
        await txn.delete('prestamos', where: where, whereArgs: args);

    outbox.add({
      'tabla': 'prestamos',
      'tipo': OpTipo.eliminar,
      'datos': {'id': prestamoId, if (uid != null) 'user_id': uid},
    });
    return filas;
  }

  // ─────────────────────────────────────────────
  // CUOTAS
  // ─────────────────────────────────────────────
  Future<int> insertCuota(Cuota c) async {
    final db = await database;
    final uid = _uidActual();
    final map = c.toMap();
    final id = c.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await db.insert('cuotas', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    c.id = id;
    await _encolarSync('cuotas', OpTipo.insertar, map, uid: uid);
    return id;
  }

  Future<void> insertCuotasBatch(List<Cuota> cuotas) async {
    final db = await database;
    final uid = _uidActual();
    final ids = <int>[];
    final prestamoIds = <int>{};
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final c in cuotas) {
        final map = c.toMap();
        final id = c.id ?? _nuevoId();
        map['id'] = id;
        ids.add(id);
        prestamoIds.add(c.prestamoId);
        if (uid != null) map['user_id'] = uid;
        batch.insert('cuotas', map,
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
    for (int i = 0; i < cuotas.length; i++) {
      cuotas[i].id = ids[i];
      final map = cuotas[i].toMap();
      map['id'] = ids[i];
      if (uid != null) map['user_id'] = uid;
      await _encolarSync('cuotas', OpTipo.insertar, map, uid: uid);
    }
    for (final prestamoId in prestamoIds) {
      await recalcularEstadoPrestamo(prestamoId);
    }
  }

  Future<List<Cuota>> getCuotas(int prestamoId) async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('cuotas',
            where: 'prestamo_id = ? AND user_id = ?',
            whereArgs: [prestamoId, uid],
            orderBy: 'numero ASC')
        : await db.query('cuotas',
            where: 'prestamo_id = ? AND user_id IS NULL',
            whereArgs: [prestamoId],
            orderBy: 'numero ASC');
    return res.map((m) => Cuota.fromMap(m)).toList();
  }

  Future<Cuota?> getCuota(int id) async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('cuotas',
            where: 'id = ? AND user_id = ?', whereArgs: [id, uid])
        : await db.query('cuotas', where: 'id = ?', whereArgs: [id]);
    if (res.isEmpty) return null;
    return Cuota.fromMap(res.first);
  }

  Future<int> updateCuota(Cuota c) async {
    final db = await database;
    final uid = _uidActual();
    final map = c.toMap();
    if (uid != null) map['user_id'] = uid;
    final r = uid == null
        ? await db.update('cuotas', map, where: 'id = ?', whereArgs: [c.id])
        : await db.update('cuotas', map,
            where: 'id = ? AND user_id = ?', whereArgs: [c.id, uid]);
    await _encolarSync('cuotas', OpTipo.actualizar, map, uid: uid);
    await recalcularEstadoPrestamo(c.prestamoId);
    return r;
  }

  Future<List<Cuota>> getTodasLasCuotas() async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('cuotas',
            where: 'user_id = ?',
            whereArgs: [uid],
            orderBy: 'fecha_vencimiento ASC')
        : await db.query('cuotas',
            where: 'user_id IS NULL', orderBy: 'fecha_vencimiento ASC');
    return res.map((m) => Cuota.fromMap(m)).toList();
  }

  // ─────────────────────────────────────────────
  // PAGOS
  // ─────────────────────────────────────────────
  Future<int> insertPago(Pago p) async {
    final db = await database;
    final uid = _uidActual();
    final map = p.toMap();
    final id = p.id ?? _nuevoId();
    map['id'] = id;
    if (uid != null) map['user_id'] = uid;
    await db.insert('pagos', map,
        conflictAlgorithm: ConflictAlgorithm.replace);
    p.id = id;
    await insertMovimientoCapital(MovimientoCapital(
      tipo: 'pago_recibido',
      monto: p.monto + p.penalidad,
      descripcion: 'Pago recibido cuota #${p.cuotaId}',
      fecha: p.fecha,
      referenciaId: id, // referencia al PAGO (para reversión)
    ));
    await _encolarSync('pagos', OpTipo.insertar, map, uid: uid);
    return id;
  }

  Future<List<Pago>> getPagosPorCuota(int cuotaId) async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('pagos',
            where: 'cuota_id = ? AND user_id = ?',
            whereArgs: [cuotaId, uid],
            orderBy: 'id DESC')
        : await db.query('pagos',
            where: 'cuota_id = ? AND user_id IS NULL',
            whereArgs: [cuotaId],
            orderBy: 'id DESC');
    return res.map((m) => Pago.fromMap(m)).toList();
  }

  Future<List<Pago>> getTodosLosPagos() async {
    final db = await database;
    final uid = _uidActual();
    final res = uid != null
        ? await db.query('pagos',
            where: 'user_id = ?', whereArgs: [uid], orderBy: 'fecha DESC')
        : await db.query('pagos',
            where: 'user_id IS NULL', orderBy: 'fecha DESC');
    return res.map((m) => Pago.fromMap(m)).toList();
  }

  // ─────────────────────────────────────────────
  // ELIMINACIÓN DE PAGO — con reversión de capital
  // ─────────────────────────────────────────────
  /// Elimina un pago individual, revierte su movimiento
  /// 'pago_recibido' y RECALCULA el estado de la cuota
  /// (monto_pagado, pagada, fecha_pago) sumando los pagos
  /// restantes. Todo dentro de una transacción atómica.
  Future<int> deletePago(int pagoId) async {
    final db = await database;
    final uid = _uidActual();
    final outbox = <Map<String, dynamic>>[];
    int filas = 0;

    await db.transaction((txn) async {
      // 1) Leer el pago para saber cuota_id y montos
      final pagoRows = uid == null
          ? await txn.query('pagos',
              where: 'id = ?', whereArgs: [pagoId], limit: 1)
          : await txn.query('pagos',
              where: 'id = ? AND user_id = ?',
              whereArgs: [pagoId, uid],
              limit: 1);
      if (pagoRows.isEmpty) return;
      final pago = pagoRows.first;
      final cuotaId = pago['cuota_id'] as int;

      // 2) Borrar el pago
      final w = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
      final a = uid == null ? [pagoId] : [pagoId, uid];
      filas = await txn.delete('pagos', where: w, whereArgs: a);
      outbox.add({
        'tabla': 'pagos',
        'tipo': OpTipo.eliminar,
        'datos': {'id': pagoId, if (uid != null) 'user_id': uid},
      });

      // 3) Revertir movimientos_capital 'pago_recibido' asociados
      await _eliminarMovimientosDePagoEnTx(txn, pagoId, uid, outbox);

      // 4) Recalcular estado de la cuota
      await _recalcularEstadoCuotaEnTx(txn, cuotaId, uid, outbox);
    });

    await _flushOutbox(outbox, uid);
    return filas;
  }

  /// Elimina TODOS los pagos de una cuota y revierte sus
  /// movimientos de capital (usado en cascada al borrar
  /// un préstamo o cliente).
  Future<void> _eliminarPagosDeCuotaEnTx(
    Transaction txn,
    int cuotaId,
    String? uid,
    List<Map<String, dynamic>> outbox,
  ) async {
    final pagos = uid == null
        ? await txn.query('pagos',
            columns: ['id'], where: 'cuota_id = ?', whereArgs: [cuotaId])
        : await txn.query('pagos',
            columns: ['id'],
            where: 'cuota_id = ? AND user_id = ?',
            whereArgs: [cuotaId, uid]);
    for (final p in pagos) {
      final pagoId = p['id'] as int;
      // Revertir movimientos del pago
      await _eliminarMovimientosDePagoEnTx(txn, pagoId, uid, outbox);
      // Borrar el pago
      final w = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
      final a = uid == null ? [pagoId] : [pagoId, uid];
      await txn.delete('pagos', where: w, whereArgs: a);
      outbox.add({
        'tabla': 'pagos',
        'tipo': OpTipo.eliminar,
        'datos': {'id': pagoId, if (uid != null) 'user_id': uid},
      });
    }
  }

  /// Borra los movimientos 'pago_recibido' que referencian
  /// al pago indicado.
  Future<void> _eliminarMovimientosDePagoEnTx(
    Transaction txn,
    int pagoId,
    String? uid,
    List<Map<String, dynamic>> outbox,
  ) async {
    final movs = uid == null
        ? await txn.query('movimientos_capital',
            columns: ['id'],
            where: 'tipo = ? AND referencia_id = ?',
            whereArgs: ['pago_recibido', pagoId])
        : await txn.query('movimientos_capital',
            columns: ['id'],
            where: 'tipo = ? AND referencia_id = ? AND user_id = ?',
            whereArgs: ['pago_recibido', pagoId, uid]);
    for (final m in movs) {
      final movId = m['id'] as int;
      final w = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
      final a = uid == null ? [movId] : [movId, uid];
      await txn.delete('movimientos_capital', where: w, whereArgs: a);
      outbox.add({
        'tabla': 'movimientos_capital',
        'tipo': OpTipo.eliminar,
        'datos': {'id': movId, if (uid != null) 'user_id': uid},
      });
    }
  }

  /// Recalcula monto_pagado, pagada y fecha_pago de una cuota
  /// a partir de los pagos que le quedan.
  Future<void> _recalcularEstadoCuotaEnTx(
    Transaction txn,
    int cuotaId,
    String? uid,
    List<Map<String, dynamic>> outbox,
  ) async {
    // Leer la cuota
    final cRows = uid == null
        ? await txn.query('cuotas',
            where: 'id = ?', whereArgs: [cuotaId], limit: 1)
        : await txn.query('cuotas',
            where: 'id = ? AND user_id = ?',
            whereArgs: [cuotaId, uid],
            limit: 1);
    if (cRows.isEmpty) return;
    final cuota = Map<String, dynamic>.from(cRows.first);
    final monto = (cuota['monto'] as num).toDouble();

    // Sumar pagos restantes
    final sumRows = uid == null
        ? await txn.rawQuery(
            'SELECT IFNULL(SUM(monto),0) AS total, IFNULL(SUM(penalidad),0) AS pen, MAX(fecha) AS ult FROM pagos WHERE cuota_id = ?',
            [cuotaId])
        : await txn.rawQuery(
            'SELECT IFNULL(SUM(monto),0) AS total, IFNULL(SUM(penalidad),0) AS pen, MAX(fecha) AS ult FROM pagos WHERE cuota_id = ? AND user_id = ?',
            [cuotaId, uid]);
    final totalPagado = (sumRows.first['total'] as num).toDouble();
    final penalidad = (sumRows.first['pen'] as num).toDouble();
    final ultFecha = sumRows.first['ult'] as String?;

    cuota['monto_pagado'] = totalPagado;
    cuota['penalidad_aplicada'] = penalidad;
    cuota['pagada'] = totalPagado >= monto ? 1 : 0;
    cuota['fecha_pago'] = totalPagado >= monto ? ultFecha : null;
    if (uid != null) cuota['user_id'] = uid;

    final w = uid == null ? 'id = ?' : 'id = ? AND user_id = ?';
    final a = uid == null ? [cuotaId] : [cuotaId, uid];
    await txn.update('cuotas', cuota, where: w, whereArgs: a);
    outbox.add({
      'tabla': 'cuotas',
      'tipo': OpTipo.actualizar,
      'datos': cuota,
    });

    final prestamoId = cuota['prestamo_id'] as int?;
    if (prestamoId != null) {
      await _recalcularEstadoPrestamoEnTx(txn, prestamoId, uid, outbox);
    }
  }

  /// Encola en SyncService todas las operaciones acumuladas
  /// durante una transacción, DESPUÉS del commit. Si algo
  /// falla al encolar, no rompe la transacción ya persistida.
  Future<void> _flushOutbox(
    List<Map<String, dynamic>> outbox,
    String? uid,
  ) async {
    for (final op in outbox) {
      try {
        await _encolarSync(
          op['tabla'] as String,
          op['tipo'] as OpTipo,
          Map<String, dynamic>.from(op['datos'] as Map),
          uid: uid,
        );
      } catch (_) {
        // No romper el flujo; la cola de sync es idempotente.
      }
    }
  }

  // ─────────────────────────────────────────────
  // SINCRONIZAR DESDE NUBE (SEGURA)
  // ─────────────────────────────────────────────
  /// Descarga datos de Supabase y los aplica a la BD local.
  /// PROTECCIONES:
  ///   • Solo reemplaza datos locales si la descarga fue
  ///     EXITOSA (sin excepciones ni timeouts).
  ///   • Si la descarga viene vacía (0 filas en TODAS las
  ///     tablas) y la BD local sí tiene datos, se ABORTA
  ///     para evitar pérdida por respuesta corrupta.
  ///   • La operación completa (borrado + inserción) se
  ///     hace en UNA sola transacción → si falla en medio,
  ///     rollback automático y los datos locales quedan
  ///     intactos.
  Future<void> sincronizarDesdeNube() async {
    try {
      await _sincronizarDesdeNubeInterno();
    } catch (e) {
      // ignore: avoid_print
      print('[DBHelper] sincronizarDesdeNube abortado: $e');
      // Datos locales conservados.
    }
  }

  Future<void> _sincronizarDesdeNubeInterno() async {
    final uid = _uidActual();
    if (uid == null) return;

    // 1) Descargar. Si tira excepción, se propaga y NO se toca lo local.
    final Map<String, List<Map<String, dynamic>>> datos =
        await SyncService().descargarDatosNube();

    // 2) Validar consistencia mínima de la descarga
    if (datos.isEmpty) {
      // Descarga fallida silenciosamente → NO borrar local.
      throw StateError('descarga vacía o inválida');
    }

    // 3) Calcular si la nube realmente trae contenido
    final totalRemoto = datos.values.fold<int>(0, (acc, l) => acc + l.length);

    // 4) Si nube dice "cero filas" pero local sí tiene, ABORTAR
    //    (protección contra respuestas corruptas de la red / RLS mal
    //    configurada / sesión invalidada que devuelve [] a todo).
    final db = await database;
    if (totalRemoto == 0) {
      final localTotal = await _contarFilasUsuario(db, uid);
      if (localTotal > 0) {
        throw StateError(
            'nube vacía (0 filas) pero local tiene $localTotal filas — aborto por seguridad');
      }
      // Ambos vacíos: nada que hacer.
      return;
    }

    // 5) Reemplazo transaccional (borrar + insertar en una sola tx).
    //    Si algo falla, SQLite hace rollback y local queda intacto.
    final outbox = <Map<String, dynamic>>[];
    await db.transaction((txn) async {
      const tablas = [
        'pagos', 'cuotas', 'prestamos', 'clientes',
        'movimientos_capital', 'prestamistas',
      ];
      for (final t in tablas) {
        await txn.delete(t, where: 'user_id = ?', whereArgs: [uid]);
      }

      Map<String, dynamic> prep(Map<String, dynamic> remoto) {
        final m = Map<String, dynamic>.from(remoto);
        m.remove('created_at');
        m['user_id'] = uid;
        return m;
      }

      const ordenInsercion = [
        'prestamistas', 'clientes', 'prestamos',
        'cuotas', 'pagos', 'movimientos_capital',
      ];
      for (final tabla in ordenInsercion) {
        for (final r in (datos[tabla] ?? const [])) {
          await txn.insert(tabla, prep(r),
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }

      final prestamos = await txn.query('prestamos',
          columns: ['id'], where: 'user_id = ?', whereArgs: [uid]);
      for (final row in prestamos) {
        final prestamoId = row['id'] as int;
        await _recalcularEstadoPrestamoEnTx(txn, prestamoId, uid, outbox);
      }
    });

    await _flushOutbox(outbox, uid);

    // Después de reemplazar los datos locales con lo que trajo la nube,
    // reparar cualquier préstamo que haya llegado sin sus cuotas (por
    // ejemplo, si en otro dispositivo la subida se interrumpió entre
    // guardar el préstamo y subir el batch de cuotas), y normalizar
    // los estados resultantes.
    await normalizarEstadosPrestamos();
  }

  Future<int> _contarFilasUsuario(Database db, String uid) async {
    const tablas = [
      'prestamistas', 'clientes', 'prestamos',
      'cuotas', 'pagos', 'movimientos_capital',
    ];
    int total = 0;
    for (final t in tablas) {
      final r = await db.rawQuery(
          'SELECT COUNT(*) AS c FROM $t WHERE user_id = ?', [uid]);
      total += (r.first['c'] as int);
    }
    return total;
  }

  /// Sube TODO lo del usuario actual a la nube.
  Future<void> subirTodoALaNube() async {
    final uid = _uidActual();
    if (uid == null) return;
    final db = await database;
    const tablas = [
      'prestamistas', 'clientes', 'prestamos',
      'cuotas', 'pagos', 'movimientos_capital',
    ];
    for (final t in tablas) {
      final rows =
          await db.query(t, where: 'user_id = ?', whereArgs: [uid]);
      for (final row in rows) {
        await _encolarSync(
          t,
          OpTipo.insertar,
          Map<String, dynamic>.from(row),
          uid: uid,
        );
      }
    }
    try {
      await SyncService().sincronizar(incluirHuerfanas: false);
    } catch (_) {}
  }

  // ─────────────────────────────────────────────
  // DASHBOARD
  // ─────────────────────────────────────────────
  Future<double> sumarCapitalActivo() async => getCapitalEnPrestamos();

  Future<double> sumarTotalCobrado() async {
    final db = await database;
    final uid = _uidActual();
    final r = uid != null
        ? await db.rawQuery(
            "SELECT IFNULL(SUM(monto + penalidad),0) AS total FROM pagos WHERE user_id = ?",
            [uid])
        : await db.rawQuery(
            "SELECT IFNULL(SUM(monto + penalidad),0) AS total FROM pagos WHERE user_id IS NULL");
    return (r.first['total'] as num).toDouble();
  }

  Future<double> sumarPendiente() async {
    final db = await database;
    final uid = _uidActual();
    final r = uid != null
        ? await db.rawQuery(
            "SELECT IFNULL(SUM(monto - monto_pagado),0) AS total FROM cuotas WHERE pagada = 0 AND user_id = ?",
            [uid])
        : await db.rawQuery(
            "SELECT IFNULL(SUM(monto - monto_pagado),0) AS total FROM cuotas WHERE pagada = 0 AND user_id IS NULL");
    return (r.first['total'] as num).toDouble();
  }

  Future<int> contarCuotasVencidasHoy() async {
    final db = await database;
    final uid = _uidActual();
    final hoyStr = _ymd(DateTime.now());
    final r = uid != null
        ? await db.rawQuery(
            "SELECT COUNT(*) AS c FROM cuotas WHERE pagada = 0 AND fecha_vencimiento = ? AND user_id = ?",
            [hoyStr, uid])
        : await db.rawQuery(
            "SELECT COUNT(*) AS c FROM cuotas WHERE pagada = 0 AND fecha_vencimiento = ? AND user_id IS NULL",
            [hoyStr]);
    return (r.first['c'] as int);
  }

  Future<int> contarCuotasEnMora() async {
    final db = await database;
    final uid = _uidActual();
    final hoyStr = _ymd(DateTime.now());
    final r = uid != null
        ? await db.rawQuery(
            "SELECT COUNT(*) AS c FROM cuotas WHERE pagada = 0 AND fecha_vencimiento < ? AND user_id = ?",
            [hoyStr, uid])
        : await db.rawQuery(
            "SELECT COUNT(*) AS c FROM cuotas WHERE pagada = 0 AND fecha_vencimiento < ? AND user_id IS NULL",
            [hoyStr]);
    return (r.first['c'] as int);
  }

  String _ymd(DateTime d) =>
      "${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}";

  Future<String> getDbPath() async {
    final dir = await getApplicationDocumentsDirectory();
    return join(dir.path, 'andry_prestamos.db');
  }

  Future<File> exportarDB(String destino) async {
    final origen = await getDbPath();
    return File(origen).copy(destino);
  }
}
