# Production rollback point

Captured on 2026-12-30 16:49:22 UTC on US2 before any Noway deployment from this checkout.

- Processing service unit `noway-backend` was active.
- Apple service unit `noway-auth` was active.
- Existing Apple release directory was `/opt/noway-auth/releases/b6b71083fee2591969ea043004b192ad2f7e2c3341b7314fa39611283f1733e4`.
- `/opt/noway-auth/installed.pin` SHA-256 was `6735502fa781e9978afa75d80e392e0eb5eef8a25d049e1543548e991d6ac351`.
- `/var/lib/noway/noway.sqlite3` SHA-256 was `e3e582ac7ec48448586174f08d47505bb0bcbf8a872970dd7651021d09404474`.
- `/var/lib/noway/apple-accounts-noway.sqlite3` SHA-256 was `ca261665e96aefc31744865aa9b28ffafe55b3023a151ef545bbb30357c9d7b6`.
- GitHub `main` checkout before this work was `09c80e5a0e525ca6eb2c66f9f803a7c0a7789fbd`.

Rollback means restoring the two active systemd units and the Apple release symlink to the recorded release directory, then restoring the database files from the existing production backup policy. No production file was modified while this point was captured.
