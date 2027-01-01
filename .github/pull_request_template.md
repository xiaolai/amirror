## Summary

Describe what changed and why.

## Checklist

- [ ] Diff is minimal and focused (no unrelated edits or stray generated changes).
- [ ] `node scripts/sync-version.mjs --check`, `node scripts/gen-protocol.mjs --check`, and `node scripts/check-shell-budgets.mjs` pass.
- [ ] Relevant platform verification scripts/tests pass (list exact commands below).
- [ ] `core/include/spina_kernel.h` is untouched unless this PR intentionally bumps the ABI.
- [ ] No secrets, private IPs, hostnames, or local paths are included in code, docs, or screenshots.

## Verification

- Commands run:
- Hardware / visual checks (if UI or media changed):
