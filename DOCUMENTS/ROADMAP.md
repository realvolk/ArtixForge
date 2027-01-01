# Roadmap

This roadmap is updated regularly based on:

- User and tester suggestions
- Upcoming features
- Critical bug fixes (security issues are patched immediately and not listed here)
- Ideas that emerge during development

*Version numbers are not strict release targets. Features may ship earlier or later depending on development pace, tester feedback, and available time. This roadmap reflects general direction, not fixed deadlines.*

## v9.?

- Initramfs selection
- Encrypted swap for LUKS + swap partition (maybe)
- Bootloader timeout / default entry configuration
- Kernel cmdline editor in the TUI (currently manual for some setups)
- Preset load/import from the main menu (export exists at finalize)
- Per-user DE migration in the migration flow
- `artixforge --version` / `--help` (tiny CLI)
- Multi-mirror fallback during preflight (retry next mirror on sync failure)