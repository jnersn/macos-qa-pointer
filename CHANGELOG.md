# Changelog

The project uses semantic versioning.

## 1.1.0

- The allowed target apps are now compiled into the binary: `install.sh --allow <bundle-id>` (repeatable) is required. The `QA_POINTER_ALLOWED_BUNDLE_IDS` and `QA_POINTER_BUNDLE_ID` environment variables no longer work. A binary built without `--allow` refuses every command, with exit code 2.
- `--bundle-id` is optional when one bundle ID is compiled in. When there are several, it can only pick one of them.
- `install.sh` rejects invalid bundle IDs. `INSTALL_DIR` can point at a root-owned folder so an agent cannot replace the binary.
- `qa-pointer version` prints the compiled-in `allowed_targets`.
- The README has a threat model and Accessibility setup notes.
