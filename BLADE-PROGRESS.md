# Blade replica — progress & handoff

Paused 2026-12-08 at the end of Phase 4 (complete on both arches). Nothing is committed — the user does all commits.

Plan: `/home/ccmiller/.claude/plans/reactive-dancing-rose.md` (phases 0–6).
Engine internals / contract between files: `framework/View/ENGINE.md`.

## Status

| Phase | Scope | arm64 | x86-64 |
|---|---|---|---|
| 0 | oracle goldens, `view:render`, `tests/blade/run.sh`, newline semantics | done | done |
| 1 | value model, expression engine, helpers, `@php` | done | done |
| 2 | control flow, `$loop`, `@class`/`@style`/`@checked`…, `@once`, `@json`, `@env` | done | done |
| 3 | sections, stacks, include variants, `@each`, `@fragment` | done | done |
| 4 | components: tags, slots, `@props`/`@aware`, `$attributes`, asm class components | done (25/25) | done (25/25, diff.sh 78/78 identical) |
| 5 | random bytes, cookies, sessions, CSRF/419, method spoofing, validator, `$errors`/`old()`, auth demo, guestbook PRG | **partial, parked in `.wip/phase5/`** | — |
| 6 | `lang/*.json`, `@lang`/`@choice`/`__()`, `/blade` showcase, docs rewrite | — | — |

## Resume checklist

1. **Phase 4 is complete on both arches** (verified 2026-12-08: x86 25/25 fixtures, smoke 27/27,
   `ARM_RUNNER=<qemu-aarch64-static> tests/diff.sh` → 78/78 identical). Quick re-check on resume:
   ```sh
   make OS=linux ARCH=x86_64 && OS=linux ARCH=x86_64 tests/blade/run.sh && tests/smoke.sh bin/laravel-linux-x86_64
   ARM_RUNNER=$TC/usr/bin/qemu-aarch64-static tests/diff.sh   # note: ARM_RUNNER, not RUNNER
   ```
2. **Phase 5.** The stopped agent's partial, *unreviewed* work is in `.wip/phase5/` (git-ignored):
   - `modified/` — its versions of `view.inc`, `Request/Response/Linux/Darwin.arm64.s`, `database/schema.inc`
   - `p4-originals/` — the Phase 4 versions that were restored into the tree
   - `new/` — `database/tables/users.s`, `framework/Auth/Guard.arm64.s`, `framework/include/session.inc`,
     `framework/Session/Store.arm64.s`, `framework/View/Session.arm64.s`

   Review before reusing, or restart Phase 5 from the plan. Then port to x86-64.
3. **Phase 6**, then a final pass: `make test`, `tests/diff.sh`, darwin assemble/link check.

## How to build & test (x86 Fedora box)

- x86-64: native — `make OS=linux ARCH=x86_64`, `tests/blade/run.sh`, `tests/smoke.sh`.
- arm64: cross toolchain + qemu in the session scratchpad (`$TC=…/scratchpad/tc`, may vanish on reboot —
  see the toolchain memory note): `PATH=$TC/usr/bin:$PATH make OS=linux ARCH=arm64`,
  `RUNNER=$TC/usr/bin/qemu-aarch64-static tests/blade/run.sh`.
- Goldens: `make golden` or `php tests/blade/oracle/render.php [case]` (needs PHP + composer deps in
  `tests/blade/oracle/vendor`). Regenerating must never change an earlier phase's golden.

## Working method

Each phase: arm64 first against fixtures → freeze the changed arm files as snapshots → x86 port works from
snapshot-to-snapshot diffs (never the live file, which the next phase may be editing) → run.sh + smoke +
diff.sh on both arches.

## Known gaps / deviations from Blade

- `$attributes->filter()` and `$attributes(...)` unsupported (no closures).
- Unknown component / missing include renders nothing + a stderr message (Blade throws).
- Bound component attribute expressions evaluate once (Blade: twice).
- `@env` has no wildcards; `json_encode` ignores its flags arg (`@json` applies hex flags itself).
- No floats: inexact `/` is an error.

## Pre-existing bugs (noted, not fixed)

- `//evil.com/` open redirect.
- `_url_decode_path` turns `+` into a space (path-mode flag never checked).
- `_redirect` misbehaves on arena exhaustion.
