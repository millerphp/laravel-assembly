# Blade replica — progress & handoff

Phase 6 (the last) done on arm64 (2026-12-09); the x86-64 ports of Phases 5 and 6 are next. The user
does all commits.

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
| 5 | random bytes, cookies, sessions, CSRF/419, method spoofing, validator, `$errors`/`old()`, auth demo, guestbook PRG | done (31/31 fixtures + p6-lang pending, smoke 61/61, darwin assemble+link) | **to port** (build is broken until then) |
| 6 | `lang/*.json`, `__()`/`trans()`/`trans_choice()`/`@lang`/`@choice`/`app()`, `json_decode`, `/blade` showcase, docs rewrite | done (33/33 fixtures, smoke 72/72, darwin assemble+link) | **to port** (snapshot-to-live diff below) |

## Resume checklist

1. **Phase 4 is complete on both arches** (verified 2026-12-08: x86 25/25 fixtures, smoke 27/27,
   `ARM_RUNNER=<qemu-aarch64-static> tests/diff.sh` → 78/78 identical). Quick re-check on resume:
   ```sh
   make OS=linux ARCH=x86_64 && OS=linux ARCH=x86_64 tests/blade/run.sh && tests/smoke.sh bin/laravel-linux-x86_64
   ARM_RUNNER=$TC/usr/bin/qemu-aarch64-static tests/diff.sh   # note: ARM_RUNNER, not RUNNER
   ```
2. **Phase 5 x86-64 port.** arm64 is complete; the x86 build currently fails to link because the shared
   tables (`directives.s`, `functions.s`, `routes/web.s`) and `Helpers`' method table name the new
   handlers. Port, from `.wip/snap-p4/` → the Phase 5 arm files:
   - new files: `framework/Session/Store`, `framework/View/Session`, `framework/Auth/Guard`,
     `framework/Validation/Validator`, `app/Http/Controllers/AuthController`;
   - modified: `Platform/Linux` (`_random_bytes`, getrandom = syscall 318), `Http/Request`
     (`_request_header`, `_request_cookie`, `_request_spoof_method`), `Http/Response`
     (`_response_header`, `_response_cookie`, `LOCATION_MAX`), `Foundation/Kernel`, `Routing/Router`,
     `View/Blade` (`_if_tail` → `_bd_else_auth`), `View/Helpers` (method rows), `Models/GuestbookEntry`
     (`GB_OFF_*` offsets — the slot layout changed in `schema.inc`), `Controllers/Guestbook`, `Controllers/Page`.
   Then `run.sh` + `smoke.sh` + `ARM_RUNNER=… tests/diff.sh` on both arches.
3. **Phase 6 x86-64 port** (after Phase 5's). Diff `.wip/snap-p5/` → the live arm files:
   - new files: `framework/Translation/Translator`, `framework/Support/Json` (port whole);
   - modified: `View/Blade` (`_view_reset` ends in a tail call `b _lang_reset` instead of `ret`),
     `View/Helpers` (7 `h_methods` rows for `OBJ_APP`/`OBJ_TRANSLATOR` + 4 name strings),
     `Controllers/PageController` (`_PageController_blade`, `_PageController_bladeForm` + rules data);
   - shared, already done: `view.inc` (`OBJ_APP` 8, `OBJ_TRANSLATOR` 9), `functions.s`, `directives.s`,
     `routes/web.s`, `Translation/plurals.s`.
4. Final pass: `make test`, `ARM_RUNNER=… tests/diff.sh`, darwin assemble/link check.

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
  are compared as PHP 8 does but without floats (`{1.5}`, `[0.5,*]` compare as strings); a lang file
  with invalid JSON is reported on stderr and treated as empty (Laravel throws); a non-string line
  (a number) is returned as its string; closures and `stringable` handlers in replacements don't
  exist; `@lang` with a `[`-first argument is always the block form, as in Blade. `json_decode`:
  no floats (an engine error), `depth`/`flags` ignored, UTF-8 not validated.

## Pre-existing bugs (noted, not fixed)

(Fixed in Phase 5: `_res_hdr` (8 KiB) could overflow with a long `Location` — the trailing-slash
redirect echoes a path of up to 64 KiB. `_redirect` now answers 400 for a Location over 4 KiB.)


- `//evil.com/` open redirect.
- `_url_decode_path` turns `+` into a space (path-mode flag never checked).
- `_redirect` misbehaves on arena exhaustion.
