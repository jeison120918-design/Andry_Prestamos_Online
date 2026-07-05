# ✅ Configuración de Supabase aplicada — Andry Préstamos v5

Fecha: 2026-06-28

## Problemas que se corrigieron

1. **URL del proyecto incluía `/rest/v1/`**
   - El SDK `supabase_flutter` agrega esa ruta internamente.
   - Si se incluye en la URL base, todas las llamadas se duplican
     (`/rest/v1/rest/v1/...`) y nada conecta.
   - **Solución**: la URL en `supabaseUrl` ahora es solo la base
     `https://tohooxormpdtyflupkvs.supabase.co`.

2. **Bug lógico en `SupabaseConfig.sonPlaceholders`**
   - En el archivo de credenciales original, la verificación
     comparaba `supabaseAnonKey` contra LA MISMA clave real.
     Resultado: `sonPlaceholders` devolvía siempre `true` y la app
     arrancaba en **modo local sin inicializar Supabase**.
   - **Solución**: ahora se compara contra los placeholders
     genéricos (`TU_PROJECT_ID`, `TU_ANON_KEY_AQUI`).

3. **El proyecto seguía con credenciales placeholder**
   - `lib/services/supabase_config.dart` venía con `TU_PROJECT_ID`
     y `TU_ANON_KEY_AQUI`. Se reemplazaron por las credenciales
     reales del proyecto `tohooxormpdtyflupkvs`.

## Comprobación en vivo (antes de entregar)

- `/auth/v1/settings` → **HTTP 200** ✔ (credenciales válidas)
- Tablas verificadas con `apikey + Bearer anon`:
  - `prestamistas` → HTTP 200 ✔
  - `clientes` → HTTP 200 ✔
  - `prestamos` → HTTP 200 ✔
  - `cuotas` → HTTP 200 ✔
  - `pagos` → HTTP 200 ✔
  - `movimientos_capital` → HTTP 200 ✔

Todas las tablas existen, RLS está activo y la `anon key` es aceptada.

## Próximos pasos en tu PC

```bash
flutter clean
flutter pub get
flutter run    # o flutter build apk --release
```

Al abrir la app:
- El Splash debe pasar al **Login** (si nunca te has registrado).
- Crea una cuenta con tu correo + contraseña: se crea en Supabase Auth.
- Una vez logueado, la sincronización con la nube queda activa.

## Si quieres rotar la clave en el futuro

Edita **únicamente** `lib/services/supabase_config.dart` y cambia
`supabaseUrl` (sin `/rest/v1/`) y `supabaseAnonKey`. No toques nada más.
