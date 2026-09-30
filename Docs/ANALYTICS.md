# Analytics (PostHog)

Opt-in, PostHog Cloud **EU**. Solo contadores/booleanos/categorías — nunca datos de HealthKit, rutas, queries ni textos de error.

## Consentimiento
- **Onboarding:** página "Ayuda a mejorar Synctrackers" con dos botones (*Compartir uso anónimo* / *Ahora no*); nada preseleccionado. Deja claro que no se envían datos de salud, entrenamientos ni ubicación.
- **Ajustes:** toggle "Compartir uso anónimo", misma preferencia (`@AppStorage("analyticsEnabled")`, por defecto `false`).
- Sin consentimiento el SDK arranca en `optOut` y no se envía nada.

## IP y geolocalización (no se capturan)
Objetivo: no guardar la IP ni geolocalizar al usuario. Se hace en dos capas:
1. **Cliente:** `Analytics.setup()` añade `$geoip_disable = true` a cada evento (`setBeforeSend`), así PostHog no consulta GeoIP ni añade `$geoip_*` (país/ciudad).
2. **Proyecto (ajuste manual, obligatorio):** PostHog → *Project settings* → *IP data capture configuration* → **Discard client IP data** = ON. El SDK de iOS no puede impedir que el servidor vea la IP de la petición; este ajuste hace que no se almacene (`$ip`). Solo aplica a eventos posteriores al cambio.

Comprobación: abre un evento reciente en *Live events*; no debe traer `$ip` ni propiedades `$geoip_*`.

## Setup local
1. `cp Secrets.example.xcconfig Secrets.xcconfig` (gitignored) y pon el **Project token** `phc_…`. Host sin `https://` (`//` rompe un `.xcconfig`).
2. `xcodegen generate` y build.
3. Activa *Discard client IP data* en el proyecto de PostHog (ver arriba).
4. Activa el consentimiento y lanza un sync → eventos en PostHog → **Live events** (el SDK envía en lotes; espera ~30 s o pasa la app a segundo plano).

## ¿Qué key uso?
| Prefijo | Qué es | ¿En la app? |
|---|---|---|
| `phc_` | **Project token** (ingesta pública). Se genera con el proyecto, no se le asignan permisos. Está en *Project settings → General → Project token* (o en el snippet de instalación) | **Sí, la única** |
| `phx_` | Personal API key (lectura/escritura de tu cuenta según scopes) | **Nunca** |
| `phs_` | Project secret API key (servidor) | **Nunca** |

Si una `phx_`/`phs_` llegó a una build (queda en el `Info.plist` del binario), **revócala** en PostHog. `Analytics.setup()` descarta cualquier key que no empiece por `phc_` (en Debug avisa por consola).

## Comprobar que el token es válido
```
curl -s -o /dev/null -w "%{http_code}\n" -X POST "https://eu.i.posthog.com/flags/?v=2" \
  -H 'Content-Type: application/json' -d '{"api_key":"TU_TOKEN","distinct_id":"test"}'
```
`200` = válido. `401` = token incorrecto o región equivocada (prueba `us.i.posthog.com`; si funciona en US cambia `POSTHOG_HOST`).

## No aparecen eventos
1. Prefijo de la key ≠ `phc_` (lo más habitual). 2. Región/host no coincide con tu cuenta. 3. Consentimiento desactivado (Ajustes). 4. Build antigua: cambiar el `.xcconfig` no afecta a builds ya subidas; hay que generar una nueva. 5. Proyecto equivocado seleccionado en PostHog. 6. Lote sin enviar todavía (~30 s).

## Eventos
| Evento | Propiedades |
|---|---|
| `sync_completed` | `type`, `count`, `success` |
| `healthkit_auth` | `success` |
| `export_done` | `success`, `summary_only` |
| `setting_changed` | `name`, `value` (sync en background, iOS) |
| `onboarding_completed` | — |
| `api_request` (macOS) | `route` (sin query ni UUID) |
| `$screen` | `$screen_name` |
| lifecycle | eventos estándar de la app |

## Reusar en otra app
1. `project.yml`: `packages: PostHog` (exactVersion) + `dependencies` + `configFiles: Secrets.xcconfig`.
2. Copiar `SyncSalud/Analytics/Analytics.swift` y `Secrets.example.xcconfig`; añadir `Secrets.xcconfig` a `.gitignore`.
3. Info.plist: `PostHogAPIKey=$(POSTHOG_API_KEY)`, `PostHogHost=$(POSTHOG_HOST)`.
4. `Analytics.setup()` en `App.init()`; consentimiento con `Analytics.setEnabled` (onboarding + toggle con `@AppStorage(Analytics.consentKey)`).
5. Actualizar `PrivacyInfo.xcprivacy` (Product Interaction + Device ID, Analytics) y las etiquetas de App Store Connect.
