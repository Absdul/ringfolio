# Acceptance record

Outcomes only. Never record health values, serial numbers, keys or account details here.
"Automated" means a test runs on every push. "On the phone" needs a person with an iPhone.

## Phase 1: signing and Apple Health (ring untouched)

| Check | How | Result |
|---|---|---|
| App builds for iPhone without an Apple account | Build IPA workflow | Passed |
| Package asks for HealthKit | Build IPA workflow, and inspected by hand | Passed |
| Pairing and factory reset are compiled out | Automated (`CapabilityTests`) | Pending first run |
| Signing keeps the HealthKit permission | On the phone: Signing | |
| Each Health type saves, corrects, ignores an old version, deletes | On the phone: Test Apple Health | |
| Key, database and Health work while locked | On the phone: Test while locked | |
| Data survives an update installed over the app | On the phone: Data survives updates | |
| Data survives an automatic re-sign | On the phone, after Sideloadly refreshes | |
| Ring is visible | On the phone: Find my ring | |
| iOS wakes the app for the ring | On the phone: Test background wake-up | |

## Phase 2: foundation (ring untouched)

| Check | How |
|---|---|
| A dropped link resumes with nothing lost or repeated | `sim_ring_tests`: `a_dropped_link_resumes_without_loss_or_repeats` |
| Repeated ring data is stored once | `sim_ring_tests`: `repeated_data_and_repeated_syncs_store_nothing_twice` |
| A restarted ring clock loses nothing | `sim_ring_tests`: `a_restarted_ring_clock_loses_nothing` |
| Syncing never sends a reset or a new key | `sim_ring_tests`: `syncing_never_sends_a_reset_or_replaces_the_key` |
| A database backup restores every record and the sync position | `sim_ring_tests`: `a_backup_restores_every_record_and_position` |
| Exporting twice writes once; corrections leave one entry | `HealthExportTests` |
| An interrupted export finishes without duplicates | `HealthExportTests` |
| Missing local data never deletes Health history | `HealthExportTests` |
| Encrypted backup opens only with its passphrase | `BackgroundAndBackupTests` |
| A failed restore changes nothing | `BackgroundAndBackupTests` |

Not provable before pairing: background sync with the real ring, and anything about which
sensors the ring records, how often, or what they cost in battery.

## Assumptions to check in Phase 3

- `activity_information` effort values run forward from the event's timestamp.
- Gait records appear only while walking or running. Workout labels and steps depend on it.
- Workout thresholds are general effort bands, not fitted to ring data.
