# Changelog

Formato basado en [Keep a Changelog](https://keepachangelog.com/es-ES/1.0.0/).

## [Unreleased]

### 1.3 (build 5)
- **Recuperación diaria** (FC en reposo, VFC, sueño, últimos 90 días) exportada a `health-daily.json` en el vault; se exporta antes del throttle del sync y como mucho una vez por hora.
- `WorkoutRecord.sourceBundleID` (campo nuevo de CloudKit, ya desplegado en Production) y `healthKitID` exportados en vault y API para deduplicar Watch/Strava.
- Backfill único por instalación (`backfill.full.v2-hr`): sync completo forzado para rellenar `sourceBundleID` y pulso.
- Los entrenos de los últimos 60 días siempre buscan pulso, también en syncs grandes.
- Permisos de Salud (lectura de FC en reposo, VFC y sueño) con textos localizados en inglés y español (`InfoPlist.strings`); el onboarding los menciona.
- `ITSAppUsesNonExemptEncryption = false`.

### Added
- **Analíticas de uso (PostHog EU), opt-in.** Wrapper `SyncSalud/Analytics/Analytics.swift`; consentimiento explícito en el onboarding ("Compartir uso anónimo" / "Ahora no") y toggle en Ajustes, desactivado por defecto. Eventos: `sync_completed`, `healthkit_auth`, `export_done`, `setting_changed`, `onboarding_completed`, `api_request` (solo ruta), `$screen` y ciclo de vida. Nunca se envían datos de salud. API key vía `Secrets.xcconfig` (gitignored) → Info.plist; `PrivacyInfo.xcprivacy` actualizado. Ver `Docs/ANALYTICS.md`.
- **Vault automático:** tras cada sync con workouts nuevos o modificados (foreground, background y macOS) `HealthSyncManager` actualiza el vault sin pulsar el botón de Ajustes.
- Analíticas sin geolocalización: `$geoip_disable` en cada evento; documentado el ajuste de proyecto *Discard client IP data* (`Docs/ANALYTICS.md`).
- `WorkoutStreak` (`Extensions/`): única implementación de la racha, usada por el Dashboard y `/v1/summary`.
- Target de tests `SynctrackersTests` (racha).
- `Docs/ANALYTICS.md` y `Docs/KNOWN_ISSUES.md`.

### Changed
- Sync incremental relee una ventana de 30 días (`incrementalLookback`) y el cursor `lastCompletedSync` es el **inicio** del fetch, no el momento de guardado.
- `WorkoutRecord.source` guarda el nombre de la app origen (Apple Watch, Strava…) en vez de `"healthkit"` fijo; visible en la API y en el JSON.
- Los meses del vault se agrupan en hora local (antes GMT).
- La racha se calcula sobre todo el historial (la API la limitaba a 1 año).
- `DashboardView` usa un `@Query` ya ordenado en lugar de reordenar en cada render.

### Fixed (sync)
- **Workouts de apps de terceros (Strava, Garmin…) que no aparecían:** el sync solo pedía workouts con `startDate` posterior al último sync, pero esas apps escriben en Salud con retraso. Además no avanzaba el cursor de forma segura con el móvil bloqueado (resultado vacío) y no había sync al volver a la app; ahora se sincroniza en `scenePhase == .active`.
- Workouts editados en Salud después de importarlos ahora se actualizan (antes `updateRecord` era código muerto).
- El rango del sync manual se normaliza a días completos (inicio/fin de día).
- Dos syncs simultáneos podían duplicar registros: el guard `isSyncing` ahora es atómico y previo a cualquier `await`.
- `logSync` y `LocalAPIServer` usaban el `ModelContext` de la UI fuera del main actor; ahora crean el suyo sobre el container compartido. La API ya no responde 503 durante el onboarding y libera el listener antes de reintentar.
- El sync respeta la cancelación del background task y no avanza el cursor si se cancela.
- El backfill de frecuencia cardíaca reelegía siempre los mismos 200 workouts; ahora usa cursor, actualiza `updatedAt` (el vault reescribe el mes) y guarda solo con progreso real.
- `VaultManager`: refreshes serializados (`index.json` es read-modify-write), espera la resolución del container iCloud antes de escribir, respeta la cancelación y publica el estado iCloud en el main actor.
- `parseQuery` ignoraba parámetros con `=` en el valor.

### Removed
- `needsVaultRefresh`/`clearVaultRefreshFlag`, `workoutTypesToRead` y `setupScheduledExportIfNeeded` (código muerto).

### Fixed
- `HealthKitService.fetchWorkouts` ahora lanza `HealthKitFetchError` en vez de devolver `[]` silenciosamente ante error/timeout de la query. `HealthSyncManager` ya no avanza `lastCompletedSync` ni marca el sync como exitoso cuando la lectura de HealthKit falló — antes un fallo real quedaba indistinguible de "sin workouts nuevos" y se perdía sin que el usuario se enterara.
- `WorkoutType.displayName` estaba hardcodeado en inglés pese a existir infraestructura de localización (`.localized()`). Ahora usa claves `workout.type.*` en `Localizable.strings` (en/es).
- Cálculo de streak (`DashboardView`, `LocalAPIServer`) ya no fuerza-unwrappea `Calendar.date(byAdding:)` — un edge case de calendario ya no puede crashear la API local ni el Dashboard. `DashboardView.streakSection` además evita recalcular el streak 3 veces por render.
- Entitlements renombrados de `Synctrackers-{iOS,macOS}.entitlements` a `SyncSalud-{iOS,macOS}.entitlements` — quedaban con el nombre pre-rename del proyecto.
- `BackgroundSyncManager`: el toggle "Sincronización en background" no persistía entre relanzamientos de la app. `BGTaskScheduler.register()` se llamaba de nuevo en cada cambio del toggle además de en el arranque, lo cual es inválido en iOS y reseteaba la preferencia. Ahora el registro ocurre una sola vez al arranque (`SyncAppDelegate`) y el setter solo agenda/cancela la tarea.
- Background sync de HealthKit ahora viene activado por defecto en instalaciones nuevas.
- `VaultSectionView`: `loadState()` era código muerto — la sección Vault aparecía vacía hasta hacer refresh manual.
- `project.yml`: los targets iOS y macOS no tenían `SDKROOT` explícito. Con dos targets de plataforma distinta en el mismo proyecto, XcodeGen 2.45.4 no infiere el SDK por target, y Xcode resolvía el target iOS como macOS (el scheme "Synctrackers iOS" solo ofrecía destino "My Mac"). Bloqueaba cualquier build/archive de iOS. Agregado `SDKROOT: iphoneos` / `SDKROOT: macosx` por target.

### Added
- `CloudSyncStatusMonitor`: observa las notificaciones de evento de `NSPersistentCloudKitContainer` y lo muestra en Settings ("sincronizado hace Xm" / error) en vez de asumir que el sync funcionó.
- Vault: resumen colapsado (total de workouts, tamaño, último mes) con toggle "ver todos los meses" en lugar de renderizar todos los meses siempre.

### Removed
- Dos `.entitlements` huérfanos (`SyncSalud-macOS.entitlements`, `Synctrackers.entitlements`) que `project.yml` no referenciaba.
