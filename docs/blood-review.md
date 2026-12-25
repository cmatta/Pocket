# Pocket safety review · Blood 0.0.22

The reviewer compared all 15 installed guide topics and the language,
diagnostics and traps references against 0.0.19. The review also covered
the intervening upgrade notes and the [tagged 0.0.22 documentation](https://github.com/anomalyco/blood/tree/v0.0.22/docs).
It focused on changes and relevant sections. It did not cover every generated
signature, every dependency README or the compiler implementation.

## What to check

| Risk | Safeguard and evidence |
| --- | --- |
| A helper gains a host service or stops reporting a failure | `python3 tests/effects.py` compares [selected signatures and capability lists](effects.md) and checks compiler refusals in disposable packages. |
| Native code interprets a trap as a valid zero | `tests/traps.sh` builds a generated-header probe. It checks application exit, a failed digest and two grid calls that both return zero. The caller must check `blood_last_trap_code()` immediately on the calling thread. |
| A changed playlist still looks fully selected | `blood test` checks conflicting counts, partial pages and duplicate entries. Explicit refresh invalidates memberships even when the count stays the same. Selection remains a snapshot. |
| A failed save authorizes a sync | The packaged app retries persistence before review. `python3 tests/qa_appkit.py` forces a write failure. The Blood preview tests retry and discard against `std.sys.MemFs`. |
| A worker receives an arbitrary destination | `WorkerRequest` carries media IDs and serials. The pipe adapter constructs the paths. UI tests include IDs resembling paths and a zero-ID reply. |
| A corrupt file replaces the collection or causes excessive allocation | `python3 ui/test.py` substitutes a symlink and an oversized file. `audio/test.sh` exercises equivalent input checks for track metadata. |
| Login changes an existing session before the library is chosen | The mocked window flow cancels at the library picker and compares the stored session bytes. Keychain approval is simulated. |
| Interrupted playback skips a song | `DeckTick` distinguishes a confirmed end from an interruption. The UI tests exercise a silent fixture and preserve queue position on interruption. |
| A device changes after review | The device helper checks a token under an exclusive lock. Device fixture tests and `tests/pipeline.py` exercise stale plans and recovery. |

## Limits

The typed checks cover Blood service access and propagated failures. They
cannot prove that an FFI implementation, a process given an open pipe, or
a remote server follows the intended protocol. A bounded file read limits
input bytes; decoding and serialization still use additional memory.
Selection saves and cover decoding still run on the UI thread. A stopped
AVAudioPlayer can reset its clock before the final sample is observed;
the preview conservatively pauses in that case. Filtered Plex pages can
contain empty source slots.

The automated suite uses mocks, silent media and disposable iPod databases.
Live Keychain behavior, physical iPod playback and recovery after real
power loss require separate validation.
