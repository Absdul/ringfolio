# Acceptance record

Outcomes only. Never record health values, serial numbers, keys or account details here.
"Automated" means a test runs on every push. "On the phone" needs a person with an iPhone.

## Phase 1: signing and Apple Health (ring untouched)

Phone results are from the owner's iPhone on iOS 27.0.1, build 1, free Apple ID, on 2026-12-27.

| Check | How | Result |
|---|---|---|
| App builds for iPhone without an Apple account | Build IPA workflow | Passed, builds 1 and 2 |
| Package asks for HealthKit | Build IPA workflow, and inspected by hand | Passed, builds 1 and 2 |
| Pairing and factory reset are compiled out | Automated (`CapabilityTests`) | Passed, builds 1 and 2 |
| Signing keeps the HealthKit permission: Sideloadly | On the phone | **Failed**: permission dropped |
| Signing keeps the HealthKit permission: iloader 2.4.8 | On the phone | **Passed** |
| All 12 Health types save, correct, ignore an old version, delete | On the phone | Passed |
| Key, database and Health work while locked | On the phone | Passed |
| Data survives a re-sign of the same build | On the phone | Passed |
| Data, HealthKit and all 12 Health types survive an update | On the phone, build 2 over build 1 | Passed |
| Unattended re-sign over USB: HealthKit and app ID kept, installed, no failures | `tools/resign`, started by macOS | Passed |
| App data and all 12 Health types still work after the USB re-sign | On the phone | Passed |
| App data and HealthKit permission still there after the Wi-Fi re-sign | On the phone | Passed; the 12-type test was not repeated |
| Unattended re-sign over Wi-Fi, no cable | `tools/resign`, started by macOS | Passed on the second try; the first stopped safely when the phone dropped off Wi-Fi |
| Ring is visible, nothing sent to it | On the phone | Passed |
| iOS wakes the app in the background for the ring | On the phone | Passed |
| iPhone motion history (optional) | On the phone | Passed |

Added with build 3, because Apple's accessory picker replaces ordinary scanning:

| Check | How | Result |
|---|---|---|
| Ring can be chosen in Apple's picker | On the phone: Find my ring | **Failed on build 4** (company ID not declared). Passed on build 5: iOS lists the ring as chosen, though that build also showed a false "Bluetooth is off" |
| The chosen ring accepts a connection | On the phone: runs after Find my ring | Passed on build 5, connected 4 times |
| Background wake-up still works after that | On the phone: Test background wake-up | Passed on build 5 |
| iOS restarts the app after it is swiped away | On the phone: Test after swiping away | Passed once on build 5 |

Build 7 on the phone: signing, all 12 Health types, saved data, the chosen ring and its connection all passed, and the
false "Bluetooth is off" is gone. The locked-screen test passed on builds 1 and 2; it was not completed on build 7.

## Phase 2: foundation (ring untouched)

Every check below passed in GitHub's validation run for build 7.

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
| A failed or interrupted restore puts everything back | `BackgroundAndBackupTests` |
| A backup rebuilds data, decisions, profile and ring key on an empty app | `BackgroundAndBackupTests` |
| A restore never replaces a newer ring key | `BackgroundAndBackupTests` |
| Automatic copies can be restored, and old ones are pruned | `BackgroundAndBackupTests` |
| Nothing automatic opens the ring picker | `BackgroundAndBackupTests` |
| A picker that never starts, never opens or is blocked ends with an explanation | `PickerFlowTests` |
| Re-signing refuses a lost HealthKit permission, a changed app ID or an older build | `tools/resign` tests |

## Pairing build (owner approved the reset on 2026-12-27)

| Check | How |
|---|---|
| The key is stored and read back before the ring hears of it | `PairingTests` |
| Nothing is asked of the ring before the key except its serial | `sim_ring_tests`: `pairing_a_reset_ring_installs_exactly_the_saved_key` |
| A lost reply does not lose the ring | `sim_ring_tests`: `a_lost_reply_while_pairing_does_not_lose_the_ring` |
| A ring that belongs to another app is left alone | `sim_ring_tests`: `a_ring_that_belongs_to_another_app_is_left_alone` |
| A saved backup is reopened, and must contain the current key | `PairingTests` |
| The app cannot erase a ring | `CapabilityTests`, Build IPA workflow |
| Pairing with the real ring | Build 8 never connected. Build 9, Dec 28: paired at the first try and synced 3,390 records without a retry |
| The saved backup holds the ring's key | Build 9, Dec 28: reopened and confirmed on the phone |
| Optional sensors are switched on after a reset, and a refused one doesn't block the rest | `sim_ring_tests`. Build 10, Dec 28: failed three times, because the ring hangs up on a second sign-in; no data lost. Build 11, Dec 28: all six sensors on |
| Heart rate on demand gives no number without a steady pulse, and leaves the ring measuring by itself | `sim_ring_tests`. With the real ring: not run |

Not provable before pairing: background sync with the real ring, and anything about which
sensors the ring records, how often, or what they cost in battery.

## Assumptions to check in Phase 3

- `activity_information` effort values run forward from the event's timestamp.
- Gait records appear only while walking or running. Workout labels and steps depend on it.
- Workout thresholds are general effort bands, not fitted to ring data.
