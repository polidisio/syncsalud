# Code Review Report: syncsalud
Generated: 2026-12-03T00:18:36.120749

I reviewed the Swift sources, `Scripts/setup.sh`, `Tests/`, and `project.yml` (23 files). Note: this repo has no `scripts/`/`tests/` lowercase dirs — the equivalents are `Scripts/`, `Tests/`, and the `SyncSalud/` Swift sources.

_CRITICAL findings withheld from this public PR pending verification against the source code._

## 2. HIGH

**H1 — `SyncSalud/API/LocalAPIServer.swift:134-155`: the documented `/v1/workouts/range?from=&to=` endpoint does not exist**
It is listed in `CLAUDE.md` and `Docs/ARCHITECTURE.md:90`, but the switch has no case for it, so it falls into the default branch → `path.hasPrefix("/v1/workouts/")` → `handleWorkoutByID("range")` → `400 {"error":"Invalid UUID"}`. Any agent relying on the documented API gets a confusing error.
**Fix:** add `case "/v1/workouts/range": return handleWorkouts(queryItems)` (the `from`/`to` predicates are already implemented in `handleWorkouts`), or remove the endpoint from the docs.

**H2 — `SyncSalud/Export/VaultManager.swift:177-188`: the refresh serialization does not actually serialize**
`refreshTail` is read under the lock (`withLock { refreshTail }`) and written under a *separate* lock acquisition (`withLock { refreshTail = Task { … } }`). Two concurrent `refreshAll` calls can both read the same `previous` tail, so both proceed to `performRefreshAll` in parallel → the read-modify-write on `index.json` loses one of the two updates. The comment at line 175 explicitly promises serialization that the code doesn't deliver.
**Fix:** make the read-and-swap a single critical section:
```swift
let (previous, task) = tailLock.withLock { () -> (Task<Void,Never>?, Task<VaultRefreshResult, Error>) in
    let prev = refreshTail
    let t = Task { _ = await prev?.value; return try await self.performRefreshAll(modelContext: modelContext) }
    refreshTail = Task { _ = try? await t.value }
    return (prev, t)
}
return try await task.value
```
Also route `refreshMonth` (line 269) through the same tail — it currently rewrites `index.json` concurrently with `refreshAll`.

**H3 — `SyncSalud/Sync/HealthSyncManager.swift:156`: `requestAuthorization()` is called on every sync, including background tasks**
`syncFromHealthKit` unconditionally does `await healthService.requestAuthorization()`. `requestAuthorization` is `@MainActor` and, when the user has not yet decided, presents the HealthKit sheet — which cannot be presented from a `BGProcessingTask`. `BackgroundSyncHelper.performQuickSync` (`BackgroundSyncManager.swift:126`) calls this path, so background syncs can hang or throw on the auth prompt.
**Fix:** only request authorization when `authorizationState == .notRequested` *and* the app is in the foreground; treat "already requested" as a no-op and rely on `isAuthorized`.

**H4 — `SyncSalud/Sync/BackgroundSyncManager.swift:135`: each background sync creates a brand-new `HealthSyncManager`**
`HealthSyncManager`'s `syncGate`/`syncInFlight` (HealthSyncManager.swift:16-29) is *instance* state, so the background instance and the UI instance can sync concurrently against the same `AppModelContainer`, with two separate `ModelContext`s writing simultaneously. Consequences: duplicate inserts (masked only by the `healthKitID` dedup) and potential SwiftData merge conflicts. Additionally the background instance has its own `HealthKitService` whose `authorizationState` starts at `.notRequested`.
**Fix:** make the sync gate static/shared (`static let syncGate` + `static var syncInFlight`) or use a single `HealthSyncManager.shared` injected into both the app and the BG task.

**H5 — `SyncSalud/Sync/HealthSyncManager.swift:394-403` and `:365-392`: two full-table fetches on every single sync**
`fetchExistingRecords` loads *every* `WorkoutRecord` with a non-nil `healthKitID` into a dictionary, and `cleanDuplicates` fetches and sorts them all again. With years of data this is O(n) memory + disk on each sync, on both the foreground and background paths.
**Fix:** fetch only the `healthKitID`s present in the current HealthKit batch (pass the HK UUID set into a `#Predicate` `IN` clause, or fetch by date range) and drop `cleanDuplicates` in favour of a unique index on `healthKitID`.

## 3. MEDIUM

**M1 — `SyncSalud/Sync/HealthSyncManager.swift:239-290`: a sequential HealthKit query per recent workout on every sync**
The `90159fe` change fetches average HR for every workout in the last 60 days on *every* sync, awaited one at a time (`await healthService.fetchAverageHeartRate(for:)`), each with a 5 s timeout. 100 recent workouts ⇒ 100 sequential `HKStatisticsQuery` round-trips; the BG task can expire mid-way.
**Fix:** issue the queries concurrently with a `TaskGroup` capped at ~8, or batch them into one `HKStatisticsCollectionQuery` over the 60-day window keyed by workout interval.

**M2 — `SyncSalud/Health/HealthKitService.swift:292-314` and `:265-288`: HealthKit query errors are silently swallowed**
Both `fetchSleepHours` and `fetchDailyAverages` discard the `error` argument of the completion handler (`{ _, results, _ in }`). A failed query is indistinguishable from "no sleep/no HR", and `DailyHealthExporter` then writes a `health-daily.json` where those days simply lack the `sleepHours`/`restingHeartRate` keys — downstream consumers read that as "no sleep" rather than "unknown".
**Fix:** surface the error (throw, or return `nil` and have the exporter omit the whole file/days for that run) instead of returning an empty dictionary.

**M3 — `SyncSalud/Sync/HealthSyncManager.swift:333-340`: the daily-health export is marked as done even when it produced nothing**
`exportDailyHealthIfNeeded` sets `lastDailyHealthExport` unconditionally, even if `DailyHealthExporter.export` bailed out (`buildJSON` returned nil because every query failed) or `writeAuxiliary` failed (it only `print`s). The vault then has no `health-daily.json` for up to an hour with no visible error.
**Fix:** make `DailyHealthExporter.export` return a `Bool`/throwing result and only stamp the timestamp on success; log the failure to `lastError`.

**M4 — `SyncSalud/API/LocalAPIServer.swift:304-307` and `:350`: `/v1/summary` and `/v1/export` load the entire database per request**
`handleSummary` fetches all records three times (today/week/month predicates) plus the whole history for the streak, and `handleExport` fetches everything, then stringifies it. `propertiesToFetch = [\.startDate]` does not reduce the fetch in SwiftData (I verified the rows and their other properties still come back), so it is dead optimisation. Any agent polling `/v1/summary` pays full-table cost each time.
**Fix:** compute the streak from a single `fetchCount`/date-only projection loaded once and cached; for `/v1/export`, stream to the socket instead of building one giant `String`.

**M5 — `SyncSalud/API/LocalAPIServer.swift:131`: raw, attacker-controlled path is sent to PostHog**
Any path that is not `/v1/workouts/<id>` is forwarded verbatim as the `route` property, so a LAN client can inject arbitrary strings into analytics events (and blow up event cardinality). Also the path is not percent-decoded, so `/v1/workouts/%41BC` is tracked as a distinct route.
**Fix:** whitelist the known routes for analytics and map everything else to `"/v1/other"`.

**M6 — `SyncSalud/API/LocalAPIServer.swift:82`: HTTP requests are parsed from a single `receive`**
`connection.receive(minimumIncompleteLength: 1, maximumLength: 65536)` returns whatever arrived first; a request split across TCP segments is truncated and yields `400 Bad Request` instead of being served.
**Fix:** accumulate until `isComplete` or the header terminator `\r\n\r\n` is found (and honour `Content-Length`).

**M7 — `SyncSalud/API/LocalAPIServer.swift:378-388`: query keys are not percent-decoded and invalid encodings are dropped silently**
`params[String(kv[0])] = String(kv[1]).removingPercentEncoding` decodes only the value; `removingPercentEncoding` returns `String?`, and assigning `nil` to a `Dictionary` subscript *removes* the key, so a malformed value disappears rather than producing a 400. `+` is also not decoded as a space.
**Fix:** decode both key and value, and return `400` for malformed percent-encoding instead of silently dropping the parameter.

**M8 — `SyncSalud/Sync/BackgroundSyncManager.swift:65-75` and `:174-178`: BG scheduling errors are swallowed and the handler force-casts**
`try? BGTaskScheduler.shared.submit(request)` hides the "too many pending requests" error, so the app can silently stop getting background syncs. `task as! BGProcessingTask` in both register handlers will crash the app if the identifier is ever reused for a different task type.
**Fix:** log the `submit` error and surface it in Settings; use `as? BGProcessingTask` with a guard.

**M9 — `SyncSalud/Sync/BackgroundSyncManager.swift:95-97` and `:199-201`: the expiration handler never completes the task**
`task.expirationHandler = { operation.cancel() }` cancels the `Task` but does not call `task.setTaskCompleted(success: false)`. If the operation is suspended awaiting HealthKit, the system sees an expired task with no completion call and penalises/kills the app.
**Fix:** in the expiration handler call `task.setTaskCompleted(success: false)` exactly once (guard with an atomic flag).

**M10 — `SyncSalud/Sync/HealthSyncManager.swift:61-109`: backfill state is mutated off the main actor**
`isBackfilling` and `backfillProgress` are `@Observable` properties mutated from a background `Task`, so SwiftUI reads them from another thread; `guard !isBackfilling` is also a non-atomic check-then-set.
**Fix:** mark the class `@MainActor` (or hop the mutations through `MainActor.run`) and protect the guard with the existing `NSLock` pattern.

**M11 — `SyncSalud/Health/HealthKitService.swift:190`, `:221`, `:247`, `:271`, `:302`: timeout tasks are never cancelled**
Each query spawns `Task { try? await Task.sleep(for: .seconds(N)); resumer.finish(…) }`; when the query wins the race the timer task stays alive for up to 30 s holding the resumer. Harmless but wasteful, and it keeps `Task` references alive during a large sync.
**Fix:** keep the timeout `Task` handle and `cancel()` it when the query completes.

**M12 — `SyncSalud/Sync/CloudSyncStatusMonitor.swift:17-25`: the CloudKit status monitor almost certainly never fires**
It listens for `NSPersistentCloudKitContainer.eventChangedNotification`, a CoreData API. The app uses SwiftData's `ModelContainer(cloudKitDatabase:)`, which does not post CoreData CloudKit events, so `isSyncing`/`lastSuccessfulSync`/`lastError` in Settings stay empty forever.
**Fix:** drive the indicator from `NSPersistentCloudKitContainer` only if you actually use CoreData; otherwise surface sync state via a SwiftData `ModelActor`/notification of your own, or remove the card until it has a real source.

**M13 — `SyncSalud/Export/JSONExporter.swift:27-51` and `:59-99`: exports accumulate in the app's Documents folder**
Each export writes `synctrackers_<epoch>.json` into `Documents` and never deletes older files; on iOS this directory is user-visible and backed up to iCloud.
**Fix:** write to a temporary directory and move/delete the previous export, or prune files older than N days.

**M14 — `SyncSalud/Sync/HealthSyncManager.swift:419-430`: `SyncLog` rows grow without bound and are synced via CloudKit**
Every sync inserts a `SyncLog`; there is no pruning, and the entity is part of the CloudKit schema.
**Fix:** keep a bounded window (e.g. delete rows older than 30 days during sync), or exclude `SyncLog` from the CloudKit configuration.

**M15 — `project.yml:82-105`: the `SynctrackersTests` target is defined twice**
The two blocks are byte-identical duplicates (a copy-paste). XcodeGen tolerates it (the second wins), but it is invalid YAML per spec and will confuse the next reader or break under a stricter parser.
**Fix:** delete the second block.

**M16 — `SyncSalud/Export/VaultManager.swift:209-258`: one `FetchDescriptor` per month, on every refresh**
The "skip unchanged months" fast path still has to fetch that month's records to compute `latest`/`count`, so a refresh over 5 years of history issues ~60 queries every time, and the sync path calls `refreshAll` after each sync.
**Fix:** fetch the month boundaries in a single pass (min/max `updatedAt` + count per month) and only re-read the months whose aggregate changed.

## 4. MINOR

- **`SyncSalud/Models/WorkoutRecord.swift:57,107,227`** — `SyncStatus` (`.synced/.pending/.failed`) is written as `pending` at creation and never updated anywhere; any consumer filtering on `syncStatus == "synced"` gets nothing. Either set it when the record is persisted by CloudKit or drop the field.
- **`SyncSalud/Models/WorkoutRecord.swift:223` vs `SyncSalud/Export/JSONExporter.swift:254`** — `distanceUnit` is `"meters"` in the model but the exporter defaults to `"m"`; consumers see two conventions for the same field. Pick one.
- **`SyncSalud/API/LocalAPIServer.swift:161`** — `/v1/health` reports `"version":"1.0"` while the app is at 1.3 (`project.yml:24`). Use `CFBundleShortVersionString`.
- **`SyncSalud/API/LocalAPIServer.swift:406-423`** — `record.calories as Any` on a `Double?` produces `Optional.none` boxed in `Any`; `compactMapValues { $0 }` does not remove it (the value is non-nil `Any`), so the JSON contains `"distance":null` instead of omitting the key. Use `if let` per field, or store the optionals as real optionals and let `compactMapValues` drop them.
- **`SyncSalud/API/LocalAPIServer.swift:44-53`** — a listener failure (e.g. port already in use) triggers an unconditional retry every 5 s forever. Add exponential backoff and a cap, or surface the error in Settings.
- **`SyncSalud/API/LocalAPIServer.swift:20`** — `modelContext` is a computed property that constructs a new `ModelContext` on *every* access; it reads as a cached property but is not one. Rename to `makeContext()` or cache it per queue.
- **`SyncSalud/API/LocalAPIServer.swift:22-23,43-47`** — `isRunning`/`lastError` are written from the Network queue and read from SwiftUI on the main thread without synchronisation. Wrap in the main actor or an atomic.
- **`SyncSalud/SynctrackersApp.swift:100-104`** — `setupAPIOnly()` starts the (network-exposed, unauthenticated) API server during onboarding, i.e. before the user has granted anything. Consider starting the API only after onboarding completes.
- **`SyncSalud/Export/JSONExporter.swift:160-215`, `SyncSalud/Sync/BackgroundSyncManager.swift:205-226`, `SyncSalud/UI/VaultSectionView.swift:308-322`** — three separate copies of the "schedule a BGProcessingTaskRequest" logic with three different identifier/interval sources. Extract one helper.
- **`SyncSalud/Export/ICloudDocumentsManager.swift:44-46`** — `prepareFileForSharing` appends a caller-supplied `fileName` to the Documents path and force-unwraps `.first!`. Validate the name (no `/`, no `..`) and drop the force-unwrap.
- **`SyncSalud/Export/VaultManager.swift:123-127`** — `readMonth(_:)` interpolates the month string into a path; guard against `..` before it reaches `appendingPathComponent`, even though current callers pass index keys.
- **`SyncSalud/UI/ContentView.swift:67-69` and `:99-103`** — empty `.onAppear` closures left over from earlier iterations; remove them.
- **`.gitignore`** — the export ignore rule is `syncsalud_*.json` but the app writes `synctrackers_*.json`; align the pattern.
- **Docs drift** — `CLAUDE.md` refers to `SyncSaludApp.swift`, targets `SyncSalud iOS`/`SyncSaludMac` and bundle IDs `com.saraiba.syncsalud.*`, while the code uses `SynctrackersApp.swift`, `Synctrackers iOS`/`SynctrackersMac` and `com.saraiba.synctrackers*`. It also claims the API is loopback-only (see C3). Update `CLAUDE.md`, `Docs/ARCHITECTURE.md:90` (add/remove `/v1/workouts/range`) and `README.md` to match reality.
- **`Tests/WorkoutStreakTests.swift`** — the only test file; it covers `WorkoutStreak` exclusively. Nothing covers `HealthKitService.sleepHoursByWakeDay`, `VaultManager` month bucketing, `JSONExporter.buildJSONData`, the query parser in `LocalAPIServer`, or `WorkoutRecord.differs(from:)` — all pure functions that are cheap to test and where regressions are silent.

Nothing I found suggests the core sync/dedup logic is broken; the highest-value fixes are C1/C2 (setup is currently broken for new users), H1 (a documented API returns 400), H2 (the vault index can lose updates), and C3/H3/H4 (the API and background-sync paths have real exposure and concurrency risk).