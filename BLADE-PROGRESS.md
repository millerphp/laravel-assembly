# Blade replica — progress & handoff

**All phases (0–6) complete on both arches** (2026-12-09). The user does all commits.

Final verification: Blade fixtures 33/33 on arm64 (qemu) and x86-64; smoke 72/72 on both;
`tests/diff.sh` arm64 vs x86_64 86/86 identical; darwin-arm64: all 40 sources assemble, ld64.lld link OK.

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
| 5 | random bytes, cookies, sessions, CSRF/419, method spoofing, validator, `$errors`/`old()`, auth demo, guestbook PRG | done | done (diff.sh 85/85 identical at end of P5) |
| 6 | `lang/*.json`, `__()`/`trans()`/`trans_choice()`/`@lang`/`@choice`/`app()`, `json_decode`, `/blade` showcase, docs rewrite | done (33/33, smoke 72/72) | done (33/33, smoke 72/72, diff.sh 86/86 identical) |

## Re-verify

```sh
TC=~/.cache/laravel-assembly-tc
PATH=$TC/usr/bin:$PATH make OS=linux ARCH=arm64 && make OS=linux ARCH=x86_64
OS=linux ARCH=arm64 RUNNER=$TC/usr/bin/qemu-aarch64-static tests/blade/run.sh
OS=linux ARCH=x86_64 tests/blade/run.sh
RUNNER=$TC/usr/bin/qemu-aarch64-static tests/smoke.sh bin/laravel-linux-arm64
tests/smoke.sh bin/laravel-linux-x86_64
ARM_RUNNER=$TC/usr/bin/qemu-aarch64-static tests/diff.sh     # ARM_RUNNER, not RUNNER
```

`.wip/` (git-ignored) holds per-phase arm snapshots used for the ports and the superseded Phase 5
draft; it can be deleted.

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
- Floats (phase D1) follow PHP 8.5 exactly (see ENGINE.md "Floats"; `**`, `pow()` and the math
  functions are musl's libm, bit for bit — ENGINE.md "Libm"), except: PHP's
  diagnostics (lossy float→int deprecations, "NAN coerced to string") are not emitted; `round()`
  takes modes 1–4 only (no `RoundingMode` enum).
- Phase 5 (sessions/auth), vs Laravel: cookies are not encrypted and there is no `XSRF-TOKEN`
  cookie; the session cookie has no `expires` (a browser-session cookie) and is only sent when the
  browser lacks the id; sessions start lazily (first `csrf_token()`/flash/login) and live in memory
  (256, LRU); session values are strings only; validation redirects are `303` (Laravel: `302`);
  `:attribute` is the field name with `_` → space (no snake-casing of camelCase); `email` is a
  practical RFC subset, not egulias; an empty non-required field skips its other rules; `_method`
  is read from the body only; a guard name (`@auth('admin')`, `auth('x')`) is ignored, there is one
  guard; `auth()->user()->id` is the string `"1"` (Laravel: int); flashed old input that doesn't fit
  the 4 KiB session area is dropped; the demo password is plain text (constant-time compare).
- Phase 6 (translations), vs Laravel: JSON files only — no `lang/<locale>/*.php` group files (so a
  dotted key is just a JSON key, and namespaced `pkg::` keys never resolve); `APP_FALLBACK_LOCALE` is
  unset by default, matching the oracle (Laravel's skeleton config defaults it to `en`), and only
  affects `trans_choice()`; plural rules exist for Laravel's one-form (index 0) and two-form families
  (`en`-like `n == 1`, `fr`-like `n <= 1`) — the 3–6-form locales (`ru`, `pl`, `cs`, `ar`, …) get index 0;
  `:Name`/`:NAME` and their values are upper-cased ASCII-only (Laravel: `mb_strtoupper`); conditions
  are compared as PHP 8 does (`{1.5}`, `[0.5,*]` compare numerically); a lang file
  with invalid JSON is reported on stderr and treated as empty (Laravel throws); a non-string line
  (a number) is returned as its string; closures and `stringable` handlers in replacements don't
  exist; `@lang` with a `[`-first argument is always the block form, as in Blade. `json_decode`:
  `depth`/`flags` ignored, UTF-8 not validated.

## Pre-existing bugs (noted, not fixed)

(Fixed in Phase 5: `_res_hdr` (8 KiB) could overflow with a long `Location` — the trailing-slash
redirect echoes a path of up to 64 KiB. `_redirect` now answers 400 for a Location over 4 KiB.)


- `//evil.com/` open redirect.
- `_url_decode_path` turns `+` into a space (path-mode flag never checked).
- `_redirect` misbehaves on arena exhaustion.
