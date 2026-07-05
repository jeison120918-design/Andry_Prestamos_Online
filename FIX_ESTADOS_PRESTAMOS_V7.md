# Fix v7 — normalización real de estados de préstamos

## Problema atacado
Algunos préstamos quedaban marcados como `pagado`, `completado` o `congelado` aunque todavía tenían cuotas pendientes. Eso hacía que:

- solo pareciera quedar un préstamo vigente,
- métricas de capital activo fueran incorrectas,
- clientes y préstamos se vieran “fuera de servicio” hasta entrar manualmente al detalle.

## Correcciones aplicadas

### 1) Estado del préstamo derivado desde cuotas
Se agregó una normalización central en `DBHelper`:
- `activo` → tiene cuotas pendientes y no vencidas
- `mora` → tiene cuotas pendientes vencidas
- `pagado` → todas las cuotas están pagadas
- si un préstamo no tiene cuotas cargadas todavía, se conserva como `activo` para evitar falsos `pagado`

### 2) Autocorrección masiva
Se añadió `normalizarEstadosPrestamos()` y ahora se ejecuta en:
- `HomeScreen._cargar()`
- `DashboardScreen._cargar()`
- `PrestamosScreen._cargar()`

Con esto, al abrir o refrescar la app, los estados antiguos quedan corregidos sin depender de abrir cada detalle manualmente.

### 3) Recalculo automático al tocar cuotas
Ahora el estado del préstamo se recalcula al:
- insertar cuotas en lote (`insertCuotasBatch`)
- actualizar una cuota (`updateCuota`)
- recalcular una cuota tras eliminar pagos (`_recalcularEstadoCuotaEnTx`)

### 4) Capital activo ya no depende del campo `estado`
`getCapitalEnPrestamos()` fue reescrito para sumar únicamente préstamos que:
- no tienen cuotas todavía, o
- tienen al menos una cuota pendiente

Así el capital activo no se rompe aunque exista un estado persistido incorrecto.

### 5) Sincronización desde nube con saneamiento
Después de descargar desde Supabase y reconstruir la BD local, ahora también se normalizan todos los estados antes de terminar el proceso.

## Resultado esperado
- vuelven a aparecer correctamente todos los préstamos vigentes,
- clientes con cuotas pendientes vuelven a operar normal,
- las pantallas y métricas dejan de depender de estados corruptos heredados.
