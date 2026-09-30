# ARCHITECTURE — SyncSalud

---

## 1. Arquitectura General

```
┌─────────────────────────────────────────────────────────────┐
│                        iPhone                                │
│  ┌──────────┐    ┌──────────────┐    ┌───────────────────┐  │
│  │ HealthKit │───▶│ SwiftData    │───▶│ CloudKit          │  │
│  │ (workouts)│    │ (SQLite)     │    │ (sync privado)    │  │
│  └──────────┘    └──────────────┘    └─────────┬─────────┘  │
│                                                │             │
└────────────────────────────────────────────────┼─────────────┘
                                                 │ iCloud
┌────────────────────────────────────────────────┼─────────────┐
│                        Mac                     ▼             │
│  ┌──────────┐    ┌──────────────┐    ┌───────────────────┐  │
│  │ HealthKit │───▶│ SwiftData    │◀───│ CloudKit          │  │
│  │ (opcional)│   │ (SQLite)     │    │ (sync privado)    │  │
│  └──────────┘    └──────┬───────┘    └───────────────────┘  │
│                         │                                    │
│                    ┌────▼───────┐     ┌─────────────────┐   │
│                    │ Local API  │────▶│ Agente del      │   │
│                    │ :8080      │     │ usuario         │   │
│                    └────────────┘     └─────────────────┘   │
│                         │                                    │
│                    ┌────▼───────┐                            │
│                    │ Export     │ ◀── Botón en UI            │
│                    │ JSON       │                            │
│                    └────────────┘                            │
└──────────────────────────────────────────────────────────────┘
```

---

## 2. Componentes

### 2.1 HealthKit Service (iOS + macOS)

**Propósito:** Leer workouts desde HealthKit, manejar permisos, observar cambios en tiempo real.

**Responsabilidades:**
- Solicitar autorización de HealthKit al primer inicio
- Leer histórico completo de workouts
- Observar nuevos workouts mediante `HKObserverQuery`
- Manejar errores de permisos y disponibilidad
- Mapear tipos de HKWorkout a modelos propios

**Patrón:** Service + protocol (facilita testing con mocks)

### 2.2 SwiftData / SQLite

**Propósito:** Fuente de verdad local. Almacenamiento persistente sincronizable.

**Responsabilidades:**
- Modelar workouts y métricas asociadas
- Proveer queries para la API local
- Manejar migraciones de esquema
- Marcar registros con `syncStatus` para control de sincronización

**Framework elegido:** SwiftData sobre SQLite, con `NSPersistentCloudKitContainer` para sync.

### 2.3 CloudKit Sync

**Propósito:** Sincronizar datos entre iPhone y Mac sin servidor.

**Mecanismo:**
- `NSPersistentCloudKitContainer` sincroniza automáticamente el SQLite via CloudKit privado
- Usa el contenedor privado de iCloud del usuario (no requiere suscripción)
- Datos visibles solo en dispositivos del mismo Apple ID
- Latencia típica: segundos a minutos entre dispositivos

**Requisito:** El usuario debe tener iCloud iniciado sesión en ambos dispositivos.

### 2.4 Local API Server (solo macOS)

**Propósito:** Exponer datos de entrenamiento via HTTP local para agentes externos.

**Tecnología:** `NWListener` (Network framework de Apple) o Vapor embebido.

**Endpoints:**

| Método | Ruta | Descripción |
|---|---|---|
| `GET` | `/v1/health` | Health check del servidor |
| `GET` | `/v1/workouts` | Lista de workouts (paginada, filtrable) |
| `GET` | `/v1/workouts/:id` | Workout individual con métricas |
| `GET` | `/v1/workouts/range?from=&to=` | Workouts en rango de fechas |
| `GET` | `/v1/summary` | Resumen de actividad (hoy, semana, mes) |
| `GET` | `/v1/workouts/latest` | Último workout registrado |
| `GET` | `/v1/export` | Exportar todo a JSON (descarga) |

**Query params en `/v1/workouts`:**
- `type` — filtrar por tipo (running, cycling, swimming, etc.)
- `from` / `to` — rango de fechas (ISO 8601)
- `limit` / `offset` — paginación

**Seguridad:** el diseño es local (`127.0.0.1:8080`, sin autenticación), **pero la implementación actual del `NWListener` escucha en todas las interfaces** y no valida `Host`. Se mantiene así porque el agente Hermes consume la API por LAN; ver riesgo y propuesta en `Docs/KNOWN_ISSUES.md`. Cada request usa su propio `ModelContext`. El servidor se inicia automáticamente al abrir la app en macOS y se detiene al cerrarla.

### 2.5 JSON Exporter

**Propósito:** Exportar datos a JSON para respaldo o procesamiento offline.

**Formato de salida:**
```json
{
  "exportedAt": "2026-06-03T10:00:00Z",
  "source": "SyncSalud",
  "version": "1.0",
  "workouts": [...],
  "summary": {
    "totalWorkouts": 123,
    "dateRange": { "from": "...", "to": "..." }
  }
}
```

### 2.6 Background Sync Manager

**Propósito:** Ejecutar sincronización programada incluso cuando la app no está en primer plano.

**Tecnología:** `BGTaskScheduler` en iOS.

**Configuración por defecto:** Sincronizar cada 6 horas (configurable en Settings).

### 2.6.1 Sincronización HealthKit → SwiftData (`HealthSyncManager`)

- **Disparadores:** arranque, `scenePhase == .active` (throttle 5 min), pull-to-refresh/botones, `BGProcessingTask` en iOS. No hay `HKObserverQuery` todavía (ver `Docs/KNOWN_ISSUES.md`).
- **Cursor:** `lastCompletedSync` = inicio del último fetch. El sync incremental relee `cursor - 30 días` (`incrementalLookback`) porque apps como Strava escriben en Salud con retraso; el dedup por `healthKitID` evita repetidos.
- **Existentes:** si el workout ya existe y difiere (duración, fechas, calorías, distancia, tipo, origen) se actualiza; `source` es el nombre de la app origen.
- **Concurrencia:** un gate atómico impide dos syncs a la vez; cada sync usa su propio `ModelContext(AppModelContainer.shared)`, nunca el de la UI. Respeta `Task.isCancelled` sin avanzar el cursor. En iOS, un resultado vacío con datos protegidos no disponibles (móvil bloqueado) no avanza el cursor.
- **Tras guardar:** limpia duplicados y actualiza el vault (2.6.2).

### 2.6.2 Vault local (`VaultManager`)

Un snapshot JSON por mes (`vault-YYYY-MM.json`, meses en hora local) más `index.json`, en `Application Support/SyncSalud/Vault/`; en iOS se espeja al contenedor iCloud Documents. `refreshAll` es idempotente (solo reescribe meses cuyo `updatedAt`/conteo cambió), se serializa entre llamadas y se ejecuta **automáticamente al terminar cada sync con cambios** y al terminar el backfill de HR; el botón de Ajustes sigue disponible.

### 2.7 Analytics (PostHog, opt-in)

- `SyncSalud/Analytics/Analytics.swift`: wrapper único (`setup`, `setEnabled`, `track`, `screen`). Sin consentimiento no se inicializa el envío (`optOut`).
- Consentimiento: página del onboarding (dos botones, sin nada preseleccionado) y toggle en Ajustes, mismo `@AppStorage("analyticsEnabled")`, por defecto `false`.
- Configuración: PostHog Cloud EU, sin autocapture ni session replay. La key **pública** (`phc_…`) llega por `Secrets.xcconfig` (gitignored) → `Info.plist` (`PostHogAPIKey`/`PostHogHost`).
- IP/geolocalización: cada evento lleva `$geoip_disable` (`setBeforeSend`); el almacenamiento de la IP se desactiva con *Discard client IP data* en el proyecto de PostHog.
- Política de datos: solo contadores, booleanos y categorías. Nunca valores de HealthKit, rutas, textos de error ni queries.
- Detalle operativo y troubleshooting: `Docs/ANALYTICS.md`.

---

## 3. Decisiones Arquitectónicas (ADRs)

### ADR-1: SwiftData vs Core Data

| Aspecto | SwiftData | Core Data |
|---|---|---|
| Sintaxis | Moderna, Swift native | Verbosa, Obj-C legacy |
| CloudKit sync | Nativo via `NSPersistentCloudKitContainer` | Nativo | 
| Thread safety | Automático (MainActor) | Manual |
| Migraciones | Automáticas (cambios compatibles) | Manual |

**Decisión:** SwiftData. Es el futuro de Apple, más simple, y soporta CloudKit sync nativamente.

### ADR-2: Local API con framework liviano

**Opción A: Vapor embebido** — Framework completo, routing declarativo, pero agrega ~10MB a la app.
**Opción B: `NWListener` + `Codable`** — Sin dependencias, liviano, pero más código manual.
**Opción C: `Swifter`** — Mini HTTP server en Swift. ~500 líneas.

**Decisión:** Vapor embebido en modo liviano (solo los módulos necesarios: Routing + HTTP). Es mantenible, extensible y bien documentado.

### ADR-3: No usar CloudKit como fuente de verdad

CloudKit es el canal de transporte, no la base primaria. SwiftData (SQLite local) es la fuente de verdad. Esto asegura:
- Funcionamiento offline
- Control de migraciones
- Que la app funcione sin iCloud (simplemente no sincroniza)

### ADR-4: Analíticas opt-in en un producto local-first

**Contexto:** se quieren métricas de uso, pero la app maneja datos de salud y prometía "sin telemetría".
**Decisión:** PostHog Cloud EU, **opt-in** (nunca preactivado), sin autocapture/replay, y solo eventos agregados sin datos de salud. Key pública fuera de git.
**Consecuencias:** sin IP ni GeoIP (`$geoip_disable` + ajuste de proyecto); hay que mantener `PrivacyInfo.xcprivacy` y las etiquetas de App Store Connect (Product Interaction + Device ID, Analytics) alineadas; la key nunca puede ser `phx_` (personal) ni `phs_` (secret).

---

## 4. Alternativas Descartadas

### Opción A: Backend Supabase
Descartada por requerimiento de $0 y local-first. Agrega latencia, dependencia de internet, y costo mensual.

### Opción B: Firebase / Firestore
Descartada por vendor lock-in, costo variable, y requerimiento de cuenta Google. No tiene sincronización nativa con HealthKit.

### Opción C: Realm
Descartada porque MongoDB abandonó Realm para Swift. SwiftData es el reemplazo natural de Apple.

### Opción D: gRPC para la API local
Sobredimensionado para comunicación localhost. HTTP REST es más simple, debuggable, y compatible con cualquier lenguaje.
