---
# Universal rule — always applied (no `paths:` scope).
source: gatewaze-skills/production-readiness/references/lint-and-ci.md
---

# Lint and CI

## Per-package lint configuration

| Package | Linter | Config | Plugins |
|---------|--------|--------|---------|
| admin | eslint v9 flat config | `packages/admin/eslint.config.js` | `js.configs.recommended`, `tseslint.configs.recommended`, `react-hooks`, `react-refresh` |
| api | eslint v9 flat config | `packages/api/eslint.config.js` | `js.configs.recommended`, `tseslint.configs.recommended` (no React plugins — server-side only) |
| portal | eslint v9 flat config (`eslint .`; Next 16 removed `next lint`) | `packages/portal/eslint.config.mjs` | `eslint-config-next/core-web-vitals`, `eslint-config-next/typescript` (native flat configs, no `FlatCompat`). The React Compiler rules from `eslint-plugin-react-hooks` 7 (`set-state-in-effect`, `purity`, `preserve-manual-memoization`, `static-components`, `refs`, `immutability`) are errors at their defaults. |
| shared | no-op echo | `"lint": "echo 'no lint configured'"` | — |

`pnpm -r lint` must exit 0. If you change a lint script, run it
locally and check the exit code.

## Root `.eslintrc.cjs`

This was written for the portal's old `next lint`, which auto-discovered
parent configs. Next 16 removed `next lint` and the portal now uses its own
flat config, so check whether anything still reads this file before
relying on it:

```js
module.exports = {
  root: true,
  env: { browser: true, es2022: true, node: true },
  extends: [
    'eslint:recommended',
    'plugin:@typescript-eslint/recommended',
    // 'prettier' was here but eslint-config-prettier isn't installed —
    // dropping it lets `next lint` actually run.
  ],
  parser: '@typescript-eslint/parser',
  parserOptions: { ecmaVersion: 'latest', sourceType: 'module' },
  plugins: ['@typescript-eslint', 'react-hooks'],
  rules: {
    '@typescript-eslint/no-unused-vars': ['warn', {
      argsIgnorePattern: '^_',
      varsIgnorePattern: '^_',
    }],
    '@typescript-eslint/no-explicit-any': 'warn',
    'react-hooks/rules-of-hooks': 'error',
    'react-hooks/exhaustive-deps': 'warn',
  },
  ignorePatterns: ['dist', 'node_modules', '.next'],
};
```

**Don't:**
- Add `'prettier'` to extends — eslint-config-prettier isn't installed
  and it'll break `next lint` at config-load time.
- Add `varsIgnorePattern` without keeping `argsIgnorePattern` — both
  are needed for the canonical destructure-and-strip pattern (`const {
  trackingHead: _, ...rest } = brandConfig`).

## Admin flat config

`packages/admin/eslint.config.js`. Browser globals + react plugins.
`@typescript-eslint/no-explicit-any` is `'off'` here intentionally —
admin has 34 polymorphic-erasure UI components where narrowing breaks
JSX inference. See `references/typescript-patterns.md`.

## API flat config

`packages/api/eslint.config.js`. Node globals only, no react plugins.
Pinned versions match admin's: eslint `^9.33.0`, typescript-eslint
`^8.39.1`. The lint script is `eslint src/`.

## CI pipeline (`.github/workflows/pr.yml`)

Required-to-merge gates:

- **typecheck** — runs `pnpm --filter @gatewaze/<pkg> typecheck` for
  all four packages. Admin and portal run with `continue-on-error: true`
  (checked 2026-11-02): both import module sources from sibling repos
  that CI does not clone, so a standalone typecheck reports errors that
  are not real. A portal type error therefore does not fail CI.
- **lint** — runs `pnpm -r lint` across the workspace. Every package's
  lint script must exit 0.
- **test** — `pnpm --filter @gatewaze/<pkg> test` for api, shared,
  portal. Admin tests run separately because they need jsdom setup.
- **shell-safety** — `pnpm exec tsx scripts/audit-shell-calls.ts`.
  Forbids any `child_process.exec`, `execSync` with single string,
  or `spawn { shell: true }` outside of `packages/api/src/lib/safe-exec.ts`.
- **audit** — `pnpm audit --prod --audit-level=high`. Currently 2
  high (lodash `_.template` advisories with no upstream patch — see
  below).
- **pgtap** — `supabase test db` against a temporary Supabase
  instance. Tests RLS policies.
- **e2e** — Playwright. Promoted from non-blocking to blocking once
  the multi-tenant fixtures stabilised; reverting to
  `continue-on-error: true` is the canonical operator action if E2E
  flakes appear in the first week.

## Why the root `package.json` depends on `entities`

The portal's webpack config sets `resolve.symlinks = false` so module-source
symlinks transpile and module files resolve React from the portal's
`node_modules`. A side effect is that a package reached through a pnpm
symlink resolves its own dependencies from pnpm's hidden hoist
(`node_modules/.pnpm/node_modules`), not from what it declares. So the
portal build depends on which version of a shared transitive package pnpm
happens to hoist.

That broke on the Next 16 lockfile (2 Nov 2026). On a fresh install, which
is what CI and the portal Docker image do, the hoist held `htmlparser2` 10
beside `entities` 4.5.0, and the build failed on `entities/decode`. Main
had hoisted `entities` 7 by luck. The root `devDependencies` entry
`"entities": "^7.0.1"` takes `entities` out of the hidden hoist and puts 7
in the root `node_modules`, which every hoisted lookup reaches next.

Don't remove it without a clean-install `pnpm --filter @gatewaze/portal
build` (delete every `node_modules` first, since an incremental install can
keep an old hoist and hide the failure). The `Portal build` CI job does a
clean install for this reason.

## Why node-ical is pinned to 0.20.0

The root `package.json` has the override `"node-ical@^0.20.1": "0.20.0"`.
It is not a security fix, so `pnpm audit` still passes without it.

The `scrapers` module in gatewaze-modules declares `node-ical` `^0.20.1`.
For a 0.x version, that range allows only 0.20.1 and later 0.20 releases.
Version 0.20.1 was removed from npm in December 2026
(jens-maus/node-ical#616), and there is no later 0.20 release. Without the
override, every fresh install fails with a 404 on the 0.20.1 tarball. The
`Portal build` CI job is the first place this shows up.

Remove the override once `scrapers` depends on a published version.

## pnpm overrides (root `package.json`)

```json
"pnpm": {
  "overrides": {
    "undici@>=7.0.0 <7.24.0": "^7.24.0",
    "fast-xml-parser@>=5.0.0 <5.5.6": "^5.5.6",
    "flatted@<=3.4.1": "^3.4.2",
    "picomatch@>=4.0.0 <4.0.4": "^4.0.4",
    "path-to-regexp@<0.1.13": "^0.1.13",
    "highlight.js@<10.4.1": "^11.10.0"
  }
}
```

Each entry forces a patched range for a transitive vuln where the
intermediate package hasn't bumped its pin yet. Don't remove these
without re-running `pnpm audit`.

## The two unfixable lodash advisories

```
lodash      <=4.17.23  →  patched: >=4.18.0  (doesn't exist on npm)
lodash-es   <=4.17.23  →  patched: >=4.18.0  (doesn't exist on npm)
```

Both advisories are about `_.template` with attacker-controlled key
names. We grep'd the repo and there are zero `_.template` call sites,
so the practical risk is nil. Don't try to "fix" them — there's
nothing to upgrade to. Migrating off lodash is a deeper refactor and
isn't in scope.

## The zod 3 advisory (GHSA-mrhx-c7xc-m3w5)

```
zod  <4.6.6  →  patched: >=4.6.6
```

Zod can exhaust memory validating an oversized constrained collection. The
patch exists only on the 4.x line, and two dependencies pin zod 3:
`openai@4.104.0` (`zod ^3.23.8`) and `chromium-bidi@0.11.0` (`zod 3.23.8`,
reached through `puppeteer-core` in the event-speakers module). Forcing
those onto zod 4 with an override is a cross-major change that breaks their
imports at runtime (the same shape as the undici hazard), so the advisory is
in `pnpm.auditConfig.ignoreGhsas` and every zod 4 consumer is overridden to
`>=4.6.6`. The two zod 3 paths validate our own browser's CDP messages and
the OpenAI client's own responses, not request bodies.

Revisit when openai and chromium-bidi move to zod 4: drop the ignore and let
the gate speak.

## The node-forge advisories

node-forge 1.4.0 and earlier have several high severity advisories. They include GHSA-86w9-cpqp-85rv, GHSA-5x38-2vff-x55p, GHSA-7wch-p9px-956x, GHSA-8hrf-8g6f-7xwp, GHSA-hqq3-7jhf-c5jx and GHSA-jc66-7q78-782g. Patched releases now exist, so the root `package.json` has the override `"node-forge@<=1.4.0": ">=1.4.1"` and the lockfile resolves node-forge to 1.4.2. None of these advisories are in `pnpm.auditConfig.ignoreGhsas`.

node-forge reaches the production graph through `@react-three/fiber > expo > @expo/cli`, because admin declares `@react-three/fiber` and `three` as production dependencies and imports neither. Removing them is worth doing on its own rather than inside an audit fix. Portal imports `@react-three/fiber` in `FluidBackground.tsx`, so it stays there.

Keep the override until the dependency chain no longer pins a vulnerable node-forge.

## husky / lint-staged

`.husky/pre-commit` runs `pnpm exec lint-staged`. The lint-staged
config is in root `package.json`:

```json
"lint-staged": {
  "packages/admin/src/**/*.{ts,tsx}": [
    "pnpm --filter @gatewaze/admin exec eslint --fix"
  ],
  "packages/api/src/**/*.{ts,tsx}": [
    "pnpm --filter @gatewaze/api exec eslint --fix"
  ]
}
```

**Don't:**
- Add a hook for a package without eslint installed — it'll fail with
  ENOENT and block every commit. The portal's `next lint` is broken
  in lint-staged mode (deprecation warnings and dependency issues), so
  portal isn't in the hook config.
- Bypass with `--no-verify`. If a hook fails, fix the issue. If you
  must bypass for a specific reason, get explicit user authorisation.

## Build verification

All four packages must build cleanly:

```bash
pnpm --filter @gatewaze/shared build  # tsc -b
pnpm --filter @gatewaze/api build     # tsc -p tsconfig.build.json
pnpm --filter @gatewaze/admin build   # vite build
pnpm --filter @gatewaze/portal build  # next build
```

The portal `next build` passes the typecheck-during-build gate
because `next.config.mts` has `typescript.ignoreBuildErrors: true` —
that's a deliberate dev-experience choice (TS errors surface during
`pnpm typecheck` instead of blocking the build). Don't flip it without
weighing the cost: a broken TS state would silently ship.

## Common breakage shapes

| Symptom | Likely cause |
|---|---|
| `Command "eslint" not found` in lint-staged | Hook references a package without eslint installed |
| `Failed to load config "prettier"` | eslint-config-prettier isn't installed; remove from `extends` |
| `Definition for rule '<plugin>' was not found` | Plugin isn't in `plugins` array of eslint config |
| `File ... is not under 'rootDir'` | tsconfig `rootDir` too narrow; should be `../..` for cross-package imports |
| 248 TS errors on portal locally vs 75 in CI | Generated module registry has local-FS paths instead of Docker symlinks; see `references/module-registry.md` |
