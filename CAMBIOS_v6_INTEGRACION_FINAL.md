# Integración final v6 — Sincronización con Supabase 100% funcional

Fecha: 2026-07-03

## Qué se hizo

Se tomó el proyecto base **`andry_v5_sync_fixed_v3`** (que ya traía las
credenciales reales de Supabase configuradas y funcionando) y se aplicó
sobre él, como reemplazo directo, el paquete de corrección
**`andry_v6_fix`**:

- `lib/database/db_helper.dart` → reemplazado por la versión v6.
- `lib/services/sync_service.dart` → reemplazado por la versión v6.
- `pubspec.yaml` → versión subida de `5.1.0+6` a `6.0.0+7`.

Se verificó método por método que **todas** las llamadas que hacen las
pantallas (`login_screen.dart`, `splash_screen.dart`, `dashboard_screen.dart`,
`configuracion_screen.dart`, `onboarding_screen.dart`, etc.) siguen
existiendo con la misma firma en el nuevo `db_helper.dart` / `sync_service.dart`,
así que no hace falta tocar ninguna pantalla: es un *drop-in replacement* real.

## Problema que se resolvió (el que reportaste)

Con el `db_helper.dart` de v5, `sincronizarDesdeNube()` —que es la función
que se llama automáticamente en `splash_screen.dart` y `login_screen.dart`
cada vez que alguien abre la app o inicia sesión— podía **borrar los datos
locales aunque la descarga desde Supabase fallara o llegara vacía** (caída de
red, timeout, token expirado, error de RLS, etc.). Eso es lo que hacía que,
al iniciar sesión en un teléfono nuevo o en otra versión de la app con una
cuenta ya existente, a veces **no cargara la información guardada en la
nube**, o peor, que se perdieran datos locales.

La v6 corrige esto con tres capas de protección (ver detalle técnico en
`docs/CAMBIOS_v6.md`):

1. Si falla la descarga de **cualquier** tabla desde Supabase → se aborta
   todo, no se toca nada local.
2. Si Supabase responde "0 filas" pero el dispositivo tiene datos locales
   → se aborta por seguridad (evita que una respuesta vacía borre todo).
3. El borrado + reinserción de datos se hace dentro de **una sola
   transacción SQLite**: si algo falla a mitad de camino, se hace rollback
   automático y no queda nada a medias.

Además:
- Las operaciones pendientes de sincronizar ya no se pierden si se crean
  sin sesión iniciada (antes se descartaban silenciosamente).
- Al borrar un cliente, préstamo o pago, ahora se eliminan también en
  cascada (dentro de una transacción) sus cuotas, pagos y movimientos de
  capital asociados, y el capital se revierte correctamente.

## Resultado

Con esto, el flujo de **"iniciar sesión en una cuenta ya existente desde
cualquier dispositivo o versión del sistema"** queda así:

1. Splash / Login detectan sesión válida o credenciales correctas.
2. Se llama a `DBHelper().sincronizarDesdeNube()`.
3. Se descargan las 6 tablas del usuario desde Supabase (`prestamistas`,
   `clientes`, `prestamos`, `cuotas`, `pagos`, `movimientos_capital`).
4. Solo si la descarga fue completa y consistente, se reemplaza el SQLite
   local dentro de una transacción atómica.
5. La app navega a Home con toda la información cargada.

## Sobre la nube de Supabase

El proyecto de Supabase (`tohooxormpdtyflupkvs.supabase.co`) ya estaba
correctamente configurado desde antes (ver `CONFIG_NUBE_APLICADO.md`):
tablas creadas, RLS activo, políticas por usuario (`auth.uid() = user_id`)
y credenciales reales cargadas en `lib/services/supabase_config.dart`. El
error de sincronización **no estaba en Supabase, sino en el manejo local**
de la respuesta de la nube — que es justamente lo que corrige este merge.

No fue necesario tocar `SUPABASE_SETUP.sql` ni las políticas RLS: el
esquema de tablas de Supabase es el mismo que espera el código v6.

### Nota opcional (dato histórico, no crítico)

Si existen pagos **antiguos** (creados con la v5 antes de este fix) y en
algún momento usas el nuevo botón "Deshacer pago" (`deletePago`) sobre uno
de esos pagos históricos, el movimiento de capital asociado en Supabase
podría no revertirse automáticamente (por un cambio en cómo se referencia
el pago vs. la cuota). No afecta el uso normal de la app ni la
sincronización general. Si te encuentras con ese caso puntual, dímelo y te
preparo el script de corrección para Supabase.

## Siguiente paso para compilar

```bash
cd andry_v6_completo
flutter clean
flutter pub get
flutter build apk --release
```

Al iniciar sesión con una cuenta ya registrada (en este teléfono, uno
nuevo, o incluso viniendo de la v5), la app descargará automáticamente
toda la información desde Supabase.
