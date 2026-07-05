# Fix: préstamos marcados como "pagado" tras registrar el primero

## Síntoma
Al crear un préstamo desde el formulario, el préstamo aparecía inmediatamente
con estado **PAGADO / COMPLETADO** en la lista y en el detalle, aunque el
usuario apenas lo acababa de registrar y no había cobrado ninguna cuota.

## Causa raíz
Condición de carrera en el flujo de sincronización con Supabase:

1. `PrestamoForm._guardar()` llamaba primero a `DBHelper.insertPrestamo(p)`.
2. Dentro de `insertPrestamo`, `_encolarSync(...)` encolaba la operación y,
   como había conexión, **disparaba `SyncService.sincronizar()` de forma
   asíncrona (fire-and-forget)**.
3. `sincronizar()` termina llamando al callback registrado
   `DBHelper.sincronizarDesdeNube()`, que **borra TODAS las filas del usuario
   actual en `prestamos`, `cuotas`, `pagos`, etc. y las reemplaza con lo que
   hay en la nube**.
4. Mientras tanto, `PrestamoForm._guardar()` seguía ejecutando
   `insertCuotasBatch(cuotas)` en paralelo. Dependiendo del *timing*:
   * O bien las cuotas se insertaban justo antes del `delete` masivo y
     desaparecían.
   * O bien se insertaban después, pero al no haber llegado todavía a
     Supabase, la "fusión desde la nube" las eliminaba.
5. Resultado: el préstamo quedaba en la BD local **sin cuotas asociadas**.
6. Al abrir el detalle, `_cargar()` en `prestamo_detalle.dart` ejecutaba:
   ```dart
   final pendientes = cuotas.where((c) => !c.estaPagada).length;
   if (pendientes == 0) nuevoEstado = 'pagado';
   ```
   Con lista vacía, `pendientes == 0` → el préstamo se marcaba como
   `'pagado'` y ese estado se guardaba con `updatePrestamo`.

## Solución aplicada

### 1) `lib/services/sync_service.dart`
`encolar()` ya no ejecuta la fusión destructiva después de subir. Ahora
llama a `sincronizar(fusionarDespues: false)`, para que solo se suban las
operaciones pendientes. La fusión "la nube manda" solo debe ocurrir en
puntos explícitos (login, splash, botón manual "Sincronizar ahora",
onboarding), no como efecto colateral de cada `insert/update` local.

También se cambió `iniciarEscuchaConectividad` (listener de reconexión
de red) para usar `fusionarDespues: false`, por el mismo motivo: al
recuperar internet no queremos borrar y reinsertar la BD local mientras
el usuario está trabajando.

### 2) `lib/screens/prestamo_detalle.dart`
Defensa en profundidad: `_cargar()` ya no recalcula el estado del
préstamo cuando la lista de cuotas está vacía. Solo se reevalúa el
estado si `cuotas.isNotEmpty`. Así, aunque por cualquier otro motivo
transitorio no haya cuotas cargadas, el préstamo no queda marcado como
"pagado" por error.

## Rutas de sincronización que SÍ siguen usando la fusión destructiva
(intencionadamente, porque ahí la nube debe mandar):

* `LoginScreen` → `DBHelper.sincronizarDesdeNube()` tras autenticar.
* `SplashScreen` → `sincronizarDesdeNube()` al arrancar con sesión.
* `OnboardingScreen` → `sincronizarDesdeNube()`.
* `ConfiguracionScreen` (botón "Sincronizar ahora") →
  `SyncService().sincronizar()` + `DBHelper().sincronizarDesdeNube()`.
* `SyncStatusWidget` (botón manual) → `SyncService().sincronizar()`
  (con `fusionarDespues:true` por defecto).

Estos flujos son iniciados por el usuario o por login, y ahí sí tiene
sentido reemplazar lo local con lo remoto.
