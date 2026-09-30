# Known issues / pendientes

## Seguridad — API local sin autenticación (decisión: no tocar por ahora)
`LocalAPIServer` (`NWListener`, puerto 8080) escucha en **todas las interfaces**, no solo `127.0.0.1`,
sin auth ni validación de `Host`; `/v1/export` devuelve todo el historial. Se mantiene así porque el
agente Hermes lo consume por LAN. Propuesta: token Bearer (Keychain, visible en Ajustes) + validar
`Host`, o `requiredLocalEndpoint = 127.0.0.1` si Hermes pasa a correr en el mismo Mac.

## Builds enviadas con una key inválida/privada
Las primeras builds de App Store llevaron una `phx_`/`phs_` en el `Info.plist` (extraíble del binario). Revocar esas keys en PostHog y publicar una build con el Project token `phc_`. Ver `Docs/ANALYTICS.md`.

## Ajuste manual en PostHog: descartar IP
`$geoip_disable` evita la geolocalización, pero que PostHog no almacene la IP (`$ip`) solo se consigue con *Project settings → IP data capture configuration → Discard client IP data*. No es verificable desde el código: comprobar en Live events.

## Pendientes
- Sin `HKObserverQuery`/background delivery: los workouts nuevos se recogen al abrir la app (scenePhase),
  con el BG task y en el siguiente sync manual. Requiere entitlement `healthkit.background-delivery`.
- Aviso en UI cuando el primer sync devuelve 0 workouts (iOS no informa si se denegó la lectura).
- `/v1/export` y `JSONExporter` cargan todo el historial en memoria.
- Actividades sin mapeo propio (`crossTraining`, `HIIT`, `mixedCardio`, `cardioDance`, `barre`…) se guardan como `other`.
- `id` de WorkoutRecord es aleatorio por dispositivo; el dedup entre iPhone y Mac se hace por `healthKitID`.
- Strings de error de `HealthKitService`/`HealthSyncManager` siguen en español sin localizar.
