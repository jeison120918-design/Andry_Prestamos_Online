# Fix v8 — préstamos "congelados" sin cuotas (causa raíz real)

## Lo que mostraban tus capturas
Todos los préstamos aparecían como `ACTIVO`, pero con:
- `Cuotas: 0/0`
- `Saldo: 0,00 RD$`

Es decir: el estado ya no se dañaba (eso lo arregló el fix v7), pero el
préstamo no tenía **ningún cronograma de cuotas** cargado. Sin cuotas no hay
nada que cobrar, nada que marque mora, y nada que puedas tocar en el
detalle — por eso se sentían "fuera de servicio" aunque la etiqueta dijera
Activo, y por eso en la práctica solo el préstamo que sí tenía cuotas
generadas se comportaba con normalidad.

## Causa raíz
El préstamo se guarda en un paso (`insertPrestamo`) y el cronograma de
cuotas se genera y guarda en un segundo paso separado
(`generarCuotas` + `insertCuotasBatch`). Si entre esos dos pasos había:
- una interrupción de red/app a mitad de la sincronización con Supabase,
- un fallo silencioso subiendo/bajando la tabla `cuotas`, o
- datos importados/copiados de otro dispositivo de forma incompleta,

el préstamo quedaba guardado **sin sus cuotas**, y nada en la app detectaba
ni corregía esa situación. Quedaba así para siempre.

## Corrección aplicada

### 1) Reparación automática (`DBHelper.repararPrestamosSinCuotas`)
Nueva rutina que recorre los préstamos del usuario y, para cualquiera que
no tenga ninguna cuota cargada, **regenera el cronograma completo** usando
los datos que el propio préstamo ya tiene guardados (capital, tasa,
modalidad, número de cuotas, fecha de inicio) — sin alterar el capital ni
la fecha originalmente pactada. Es idempotente: un préstamo que ya tiene
cuotas nunca se toca.

Esta reparación ahora se ejecuta automáticamente dentro de
`normalizarEstadosPrestamos()`, así que se dispara sola en los mismos
lugares donde ya corría la normalización de estados:
- `HomeScreen._cargar()`
- `DashboardScreen._cargar()`
- `PrestamosScreen._cargar()`
- al terminar de sincronizar datos desde la nube

### 2) La creación de un préstamo ya no puede quedar "a medias"
En `PrestamoForm`, si falla la generación/guardado de las cuotas justo
después de crear el préstamo, ahora se **revierte automáticamente** el
préstamo recién creado (con reversión de capital incluida) y se muestra un
aviso para reintentar, en lugar de dejar un préstamo fantasma sin
cronograma dando vueltas en la base de datos.

## Resultado esperado
- Los préstamos que aparecían "congelados" en 0/0 recuperan su cronograma
  de cuotas automáticamente al abrir cualquier pantalla principal.
- Todos los clientes vuelven a poder recibir pagos con normalidad, no solo
  el primero.
- No se puede volver a crear un préstamo sin cuotas desde la app.
