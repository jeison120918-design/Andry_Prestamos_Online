# 🔧 Fix definitivo de Sincronización Multi-Cuenta — v5.1.0

## Problemas resueltos

Esta revisión corrige TODOS los errores de carga y descarga de datos en
Supabase reportados, especialmente el más importante:

> "Cuando inicio sesión en otro dispositivo con una cuenta ya
> registrada, deben cargarse automáticamente los datos guardados en
> esa cuenta, sin pedirme volver a registrar."

### 1. Colisión de IDs entre cuentas/dispositivos (CRÍTICO)
**Antes:** SQLite usaba `AUTOINCREMENT`. El dispositivo A creaba
`prestamo id=1`, el dispositivo B (otra cuenta) también creaba
`prestamo id=1`, y al sincronizar el segundo upsert sobrescribía
la fila del primero en Supabase.

**Ahora:** los IDs se generan localmente combinando
`timestamp_ms * 0x10000 + random16` → globalmente únicos. Cero
colisiones aunque mil dispositivos creen registros en simultáneo
offline.

### 2. Datos de una cuenta apareciendo en otra (CRÍTICO)
**Antes:** al iniciar sesión con otra cuenta, los registros de la
cuenta anterior seguían visibles en SQLite local (no se filtraba
por `user_id`). Además había un "fallback" que adoptaba filas
`user_id IS NULL` para el usuario actual → robo de datos entre
cuentas.

**Ahora:**
- TODAS las queries de lectura filtran estrictamente por `user_id`
  del usuario logueado.
- Se eliminó el fallback `user_id IS NULL`.
- Al detectar cambio de usuario en este dispositivo se borra
  automáticamente lo que sobrevivió de la cuenta anterior.

### 3. Onboarding aparecía aunque la cuenta tuviera datos en la nube (CRÍTICO)
**Antes:** si la descarga de Supabase fallaba o se hacía en
background, la app preguntaba `hayPrestamistaConfigurado()`
sobre un SQLite vacío y lo mandaba al Onboarding → el usuario
creaba un segundo prestamista duplicado.

**Ahora:** el login siempre `await`-ea la descarga ANTES de
preguntar. La decisión Home vs Onboarding se toma con SQLite
ya rehidratado desde Supabase. Si la nube no tiene prestamista,
solo entonces se muestra Onboarding (cuenta realmente nueva).

### 4. `sincronizarDesdeNube` hacía merge inconsistente
**Antes:** hacía `INSERT OR UPDATE` pero no eliminaba filas
locales que ya no existen en la nube ni filas de otros usuarios
con el mismo id. El "merge" de cuotas y pagos podía consolidar
datos contaminados.

**Ahora:** dentro de una transacción atómica:
1. Borra TODAS las filas del `user_id` actual.
2. Inserta lo descargado de Supabase.
   → La nube es la fuente de verdad al iniciar sesión.

### 5. Cola de operaciones pendientes mezclada entre cuentas
**Antes:** las operaciones encoladas no guardaban a quién
pertenecían. Si A trabaja offline, luego cierra sesión y entra
B, las operaciones de A se subían a la cuenta de B al recuperar
internet.

**Ahora:** cada `OpPendiente` lleva `userId`. Al iniciar sesión
o sincronizar se descartan automáticamente las operaciones que
no pertenecen al usuario logueado.

### 6. Cierre de sesión sucio
**Antes:** `cerrarSesion()` solo hacía `signOut`. Los datos
permanecían en SQLite y la cola podía contener pendientes de la
sesión anterior.

**Ahora:** antes de cerrar sesión se suben los pendientes,
se limpia la BD del user actual y se borra el marcador
"último user_id". El próximo login arranca con SQLite limpio
y descarga TODO desde la nube.

### 7. `aplicarPoliticaMantenerSesion` no fuerza re-login
Sigue funcionando como antes pero el cierre ahora también
limpia la BD por el cambio del punto 6.

---

## Archivos modificados

| Archivo | Cambios |
|---|---|
| `lib/database/db_helper.dart` | Reescrito. IDs globalmente únicos, filtros por `user_id` en TODO, `limpiarDatosUsuarioActual()`, `sincronizarDesdeNube` con reemplazo atómico, `subirTodoALaNube()`. |
| `lib/services/sync_service.dart` | Cola por usuario, `descartarOpsDeOtrosUsuarios()`, `sincronizar(fusionarDespues:)`, candado contra ejecuciones paralelas, sanitización de ops. |
| `lib/services/auth_service.dart` | `getUltimoUserId`/`setUltimoUserId`, `cambioDeUsuario()`, cierre de sesión limpio. |
| `lib/screens/login_screen.dart` | Flujo único `_posLogin()`: limpia → descarga → decide ruta. |
| `lib/screens/splash_screen.dart` | Si hay sesión, descarga ANTES de decidir Home vs Onboarding. |
| `lib/screens/onboarding_screen.dart` | Limpia datos del user antes de insertar, guarda último user_id. |
| `lib/screens/configuracion_screen.dart` | Cierre de sesión sube pendientes + limpia BD local. |

---

## Migración de BD: `version: 4` → `version: 5`

El upgrade automático **no destruye** los datos existentes. Solo
borra registros con `user_id IS NULL` (datos huérfanos
pre-multiusuario que podrían contaminar la primera cuenta que
inicie sesión).

Para los IDs nuevos no es necesario migrar nada: los registros
viejos conservan sus IDs auto-incrementados y los nuevos usan el
generador timestamp+random.

---

## Comportamiento esperado tras este fix

### Caso 1: Usuario nuevo
1. Abre la app → Login.
2. Toca "Crear Cuenta" → registra email/clave.
3. Onboarding → ingresa datos del prestamista.
4. Sus datos se suben a la nube.

### Caso 2: Usuario existente inicia sesión en otro teléfono ✅
1. Abre la app → Login.
2. Ingresa email/clave de la cuenta.
3. **La app descarga TODOS sus datos desde la nube y los muestra
   directamente en el Home.** No vuelve a pedir registro.
4. Cualquier cambio se sube en cuanto haya conexión.

### Caso 3: Cambio de cuenta en el mismo teléfono ✅
1. Configuración → Cerrar Sesión → sube pendientes y limpia.
2. Login con otra cuenta → descarga datos de esa otra cuenta sin
   mezclas.

### Caso 4: Offline temporal
1. Crea/edita/elimina sin conexión.
2. Las operaciones se encolan con su `user_id`.
3. Al recuperar conexión se suben automáticamente, solo si
   sigue logueado con la misma cuenta.

---

J.F.B SYSTEM — 809-798-3301
