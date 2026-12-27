# Pocket development

Before implementing changes, read [BLOOD_GUIDE.md](BLOOD_GUIDE.md) and the relevant package README. Use the installed compiler's guides and verify against the pinned toolchain.

- Keep product behavior and state in Blood. Use native adapters for macOS services and hardware integration. Generate C declarations from Blood exports through `native/build.sh`.
- Use one Git integration subagent when agents work in parallel. Give each implementation agent separate files or explicitly agreed sections. The integration agent reviews staged diffs and makes the commits.
- Commit verified changes in focused increments. Check `git status` before and after work. Leave unrelated user edits alone. Never commit credentials, real library data, generated binaries, or test workspaces.
- Use isolated copies for concurrent Blood builds of the same package. Clean up scratch directories and test binaries. Preserve dependency caches and running app bundles.
- Run `./verify.sh` for release builds. Use mocked Plex sessions, silent audio and disposable iPod fixtures for automated tests. Never run a physical sync without explicit review and confirmation.
- Keep local builds and tests offscreen. Leave `POCKET_VISIBLE_TESTS=1`, `tests/qa_appkit.py` and `tests/pipeline.py --app` to GitHub Actions unless the user explicitly requests visible windows.
