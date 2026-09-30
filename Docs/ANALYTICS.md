# Analytics (PostHog)

Opt-in, EU cloud. Solo contadores/booleanos/categorías — nunca datos de HealthKit, rutas ni textos de error.

## Setup local
1. `cp Secrets.example.xcconfig Secrets.xcconfig` y pon tu `phc_...` (gitignored). Host sin `https://`.
2. `xcodegen generate` y build.
3. Ajustes → "Compartir uso anónimo" ON → eventos en PostHog → Live events.

## Eventos
`sync_completed`, `healthkit_auth`, `export_done`, `setting_changed`, `onboarding_completed`, `api_request` (macOS, solo ruta), `$screen`, lifecycle.

## Reusar en otra app
1. `project.yml`: `packages: PostHog` (exactVersion) + `dependencies` + `configFiles: Secrets.xcconfig`.
2. Copiar `SyncSalud/Analytics/Analytics.swift`, `Secrets.example.xcconfig`; añadir `Secrets.xcconfig` a `.gitignore`.
3. Info.plist: `PostHogAPIKey=$(POSTHOG_API_KEY)`, `PostHogHost=$(POSTHOG_HOST)`.
4. `Analytics.setup()` en `App.init()`; toggle con `@AppStorage(Analytics.consentKey)` → `Analytics.setEnabled`.
5. Actualizar `PrivacyInfo.xcprivacy` (Product Interaction + Device ID, Analytics).
