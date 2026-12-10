#!/bin/sh
set -e

echo "[admin] Starting admin container..."

# Configure git authentication if GITHUB_TOKEN is set
if [ -n "$GITHUB_TOKEN" ]; then
  # Env vars, not `git config --global`, so the token is never written to disk.
  # Append at the next index so GIT_CONFIG_* set through extraEnvFrom is kept.
  n="${GIT_CONFIG_COUNT:-0}"
  export "GIT_CONFIG_KEY_${n}=url.https://x-token:${GITHUB_TOKEN}@github.com/.insteadOf"
  export "GIT_CONFIG_VALUE_${n}=https://github.com/"
  export GIT_CONFIG_COUNT=$((n + 1))
  echo "[admin] Git authentication configured"
fi

# write_runtime_config writes a small JS file that sets
# `window.__GATEWAZE_CONFIG__` to a JSON object containing every
# `VITE_*` env var visible to the pod. The bundle's references to
# `import.meta.env.VITE_X` are rewritten at build time (vite.config.ts
# `define` block) to read from this global, so per-brand values
# arrive at runtime without a per-brand build.
#
# Skipped when PREBUILD=1 — the prebuild image-build step has no
# runtime VITE_* values, and writing an empty/wrong config there
# would just overwrite the runtime-generated one when the pod starts.
write_runtime_config() {
  out_path="$1"
  if [ -n "$PREBUILD" ]; then
    return 0
  fi
  # Use Node for JSON encoding so quotes / newlines / unicode in env
  # values are escaped correctly. node:22-slim is already in the
  # image — sed/printf would be fragile against arbitrary values.
  node -e '
    const cfg = {};
    for (const k of Object.keys(process.env)) {
      if (k.startsWith("VITE_")) cfg[k] = process.env[k];
    }
    process.stdout.write("window.__GATEWAZE_CONFIG__ = " + JSON.stringify(cfg) + ";\n");
  ' > "$out_path"
  vite_count=$(grep -oE 'VITE_[A-Z0-9_]+' "$out_path" | sort -u | wc -l | tr -d ' ')
  echo "[admin] Wrote runtime-config.js with ${vite_count} VITE_* values to ${out_path}"
  # Point index.html at this exact config: ?v=<content hash>. A browser that
  # cached an older runtime-config.js (it used to be served as immutable for
  # a year) then fetches the new one as soon as the config changes, e.g. when
  # VITE_AUTH_MODE flips. Every path that copies a fresh index.html into
  # place calls this function afterwards, so the stamp is never lost.
  html_index="$(dirname "$out_path")/index.html"
  # Best effort: a missing stamp only loses the cache-bust (the file is
  # still served no-cache), so it warns rather than stopping the pod.
  if [ -f "$html_index" ]; then
    config_hash=$(sha256sum "$out_path" | cut -c1-12) || config_hash=""
    if [ -n "$config_hash" ] \
      && sed -i -E "s#/runtime-config\.js(\?v=[0-9a-f]*)?\"#/runtime-config.js?v=${config_hash}\"#" "$html_index" \
      && grep -q "/runtime-config.js?v=${config_hash}\"" "$html_index"; then
      :
    else
      echo "[admin] WARNING: could not stamp runtime-config.js?v= into ${html_index}" >&2
    fi
  fi
}

# Hosted embed: a library build of the admin that a host application loads at
# runtime from this pod's /embed/ (see packages/admin/vite.embed.config.ts and
# packages/admin-embed). Built only when ADMIN_EMBED_MODULES names the modules
# to compile in; a deployment that does not embed the admin pays nothing.
#
# Runs after the main bundle in every path (prebuild, boot refresh, slow
# path), so /embed/ always comes from the same module tips as the admin it
# sits beside. A failed embed build is a warning, never fatal: the admin
# itself must still come up, and the previously served /embed/ (if any) stays.
build_embed() {
  if [ -z "$ADMIN_EMBED_MODULES" ]; then
    return 0
  fi
  # Never in the boot refresh. Each replica refreshes at its own boot time from
  # the module tip of that moment, so two replicas can serve two different
  # admin bundles (that is why the admin Service pins browsers with ClientIP
  # affinity). A host loads the embed in two steps from two clients — the
  # browser reads the manifest, the host's server fetches the stylesheet — and
  # those can land on different replicas. The embed therefore has to be
  # identical across replicas of one image: built once at image build (or on
  # the slow path, from the same sources), and changed only by a new release.
  if [ -n "$ADMIN_REFRESH_CHILD" ]; then
    echo "[admin] Boot refresh: hosted embed is pinned to the image build, not rebuilt"
    return 0
  fi
  echo "[admin] Building hosted embed (modules: ${ADMIN_EMBED_MODULES})..."
  if ! ( cd /app/packages/admin && \
         ADMIN_EMBED_VERSION="${ADMIN_IMAGE_VERSION:-dev}" \
         NODE_OPTIONS="--max-old-space-size=${NODE_HEAP_MB:-${ADMIN_NODE_HEAP_MB:-2560}}" \
         npx vite build -c vite.embed.config.ts ); then
    echo "[admin] WARNING: hosted embed build failed — /embed/ not updated" >&2
    return 0
  fi
  # Stage beside, then swap: nginx never sees a half-copied directory.
  rm -rf /usr/share/nginx/html/embed.next
  cp -r /app/packages/admin/dist-embed /usr/share/nginx/html/embed.next
  rm -rf /usr/share/nginx/html/embed
  mv /usr/share/nginx/html/embed.next /usr/share/nginx/html/embed
  echo "[admin] Hosted embed ready: $(tr -d '\n ' < /usr/share/nginx/html/embed/manifest.json | cut -c1-160)"
}

# Fast path only: the baked /embed/ was built for the image's default module
# list. Serve it only if this deployment asked for exactly that list;
# otherwise drop it (serving the wrong module set is worse than a short gap)
# and let the boot refresh build the right one.
reconcile_baked_embed() {
  baked_manifest=/usr/share/nginx/html/embed/manifest.json
  [ -f "$baked_manifest" ] || return 0
  if [ -z "$ADMIN_EMBED_MODULES" ]; then
    echo "[admin] ADMIN_EMBED_MODULES unset — not serving the baked embed"
    rm -rf /usr/share/nginx/html/embed
    return 0
  fi
  baked_modules=$(node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).modules.join(","))' "$baked_manifest" 2>/dev/null || echo "?")
  if [ "$baked_modules" != "$ADMIN_EMBED_MODULES" ]; then
    echo "[admin] Baked embed modules (${baked_modules}) differ from ADMIN_EMBED_MODULES — dropping until the boot refresh rebuilds it"
    rm -rf /usr/share/nginx/html/embed
  else
    echo "[admin] Serving baked hosted embed (modules: ${baked_modules})"
  fi
}

# Fast path: if a pre-built bundle was baked in at image build time AND
# the runtime MODULE_SOURCES is a subset of the build-time MODULE_SOURCES,
# we can skip pnpm install + clone + vite build entirely and start nginx
# in ~5 seconds rather than 3-5 minutes.
#
# Subset check: every comma-separated entry in MODULE_SOURCES must appear
# verbatim in BUILD_TIME_MODULE_SOURCES. If runtime adds a new repo or
# changes the branch on an existing one, we fall through to the slow path.
#
# Disabled when PREBUILD=1 (we're inside the image-build step and there
# is nothing pre-built yet to compare against).
if [ -z "$PREBUILD" ] && [ -z "$ADMIN_REFRESH_CHILD" ] && [ -d /usr/share/nginx/html-prebuilt ] && [ -n "$BUILD_TIME_MODULE_SOURCES" ]; then
  fast_path=1
  if [ -z "$MODULE_SOURCES" ]; then
    # No runtime override — the image's defaults are exactly right.
    :
  else
    _OLD_IFS=$IFS
    IFS=','
    for entry in $MODULE_SOURCES; do
      # Each entry must appear as a comma-bounded substring in the
      # build-time sources. Cheap string check, no regex.
      case ",$BUILD_TIME_MODULE_SOURCES," in
        *",$entry,"*) ;;
        *) fast_path=0; echo "[admin] Fast-path miss — runtime module source '$entry' not in baked bundle"; break ;;
      esac
    done
    IFS=$_OLD_IFS
  fi
  if [ "$fast_path" = "1" ]; then
    echo "[admin] Fast path: copying pre-built bundle to nginx html"
    cp -r /usr/share/nginx/html-prebuilt/* /usr/share/nginx/html/
    write_runtime_config /usr/share/nginx/html/runtime-config.js
    reconcile_baked_embed
    # The baked bundle is a SNAPSHOT from image-build time. Without a refresh, module
    # updates NEVER reach a fast-path admin (restarts just re-serve the snapshot — the
    # frozen-at-bake bug behind the 2026-08-04 prod SE incident). Serve the snapshot for
    # instant availability, then re-clone + rebuild in the background and hot-swap via
    # nginx reload, so every pod converges to the live branch tip within minutes of boot.
    # Opt out with ADMIN_BOOT_REFRESH=0 (e.g. air-gapped installs pinned to the bake).
    if [ "${ADMIN_BOOT_REFRESH:-1}" != "0" ]; then
      echo "[admin] Fast path: scheduling background refresh to live branch tip"
      ( sleep 5; ADMIN_REFRESH_CHILD=1 sh "$0" ) >/proc/1/fd/1 2>&1 &
    fi
    echo "[admin] Pre-built bundle served. Starting nginx..."
    exec nginx -g "daemon off;"
  fi
  echo "[admin] Falling back to full rebuild (slow path)"
fi

# Clone module sources from MODULE_SOURCES env var. Comma-separated list
# where each entry is one of:
#   - git URL: https://github.com/org/repo.git[#branch=main&path=modules]
#   - local absolute path: /gatewaze-modules/modules
# Local paths are volume-mounted by docker-compose.local-modules.yml and
# don't need to be cloned — the plugin will scan them in place.
if [ -n "$MODULE_SOURCES" ]; then
  echo "[admin] Processing module sources..."
  claimed=""
  IFS=','
  for source in $MODULE_SOURCES; do
    # Strip fragment to get bare URL / path
    url="${source%%#*}"
    fragment=""
    case "$source" in *\#*) fragment="${source#*#}" ;; esac

    # Skip non-git entries — local paths pass through untouched
    case "$url" in
      http://*|https://*|git://*|git@*|*.git) ;;
      *)
        echo "[admin] Skipping local source (volume-mounted): $url"
        continue
        ;;
    esac

    # Parse branch from fragment (format: branch=main&path=modules).
    # The outer loop sets IFS=',' so the inner for-in over
    # `$(echo | tr '&' ' ')` would NOT word-split on spaces and the
    # fragment would be treated as a single word — "branch=main
    # path=modules" — which then matches `branch=*` and sets branch to
    # "main path=modules". Save/restore IFS around this inner split.
    branch="main"
    if [ -n "$fragment" ]; then
      _OLD_IFS=$IFS
      IFS=' '
      for kv in $(echo "$fragment" | tr '&' ' '); do
        case "$kv" in
          branch=*) branch="${kv#branch=}" ;;
        esac
      done
      IFS=$_OLD_IFS
    fi

    reponame=$(echo "$url" | sed 's|.*/||; s|\.git$||')
    # Two repos can share a name: gatewaze/gatewaze-modules and the private
    # acme/gatewaze-modules both end in gatewaze-modules, and on one
    # path the second would be skipped, or wipe the first. The first entry
    # to claim a name keeps it; a later entry with a different URL gets
    # owner-name instead. The symlink carries the same name, and
    # .gatewaze-source in the clone says which URL it came from, so the
    # build-time lookups can tell them apart.
    case " $claimed " in
      *" $reponame=$url "*) ;;
      *" $reponame="*)
        owner=$(echo "$url" | sed -E 's|\.git$||; s|/[^/]*$||; s|.*[/:]||')
        reponame="$owner-$reponame" ;;
    esac
    claimed="$claimed $reponame=$url"
    target="/tmp/module-repos/$reponame"

    # If the target dir exists from a prior container/image-bake we MUST
    # wipe it first. `git clone` refuses to write into a non-empty dir and
    # would silently fall through to whatever stale tree is already there
    # (image-bake from an older main) — exactly the failure that left
    # admin crash-looping after a 2026-06-24 mid-flight merge. Removing
    # the dir guarantees the runtime tree matches the live branch tip.
    if [ -d "$target" ]; then
      echo "[admin] $target exists (likely image-baked) — wiping for fresh clone"
      rm -rf "$target"
    fi

    echo "[admin] Cloning $url (branch: $branch) → $target"
    if ! git clone --depth 1 --branch "$branch" "$url" "$target"; then
      # In PREBUILD mode, a missing module repo means the baked bundle
      # would silently lack those modules — every page that imports
      # them goes blank in production. Abort hard so the Dockerfile's
      # `|| { fallback }` wrapper kicks in and the image ships with NO
      # prebuilt bundle, forcing the runtime to do a full slow-path
      # build with whatever the pod can clone (which is the
      # last-known-good behaviour). This is what was missed in v1.2.28
      # — the auto-token couldn't clone gatewaze-modules and
      # the silent `continue` shipped a broken bundle to production.
      if [ -n "$PREBUILD" ]; then
        echo "[admin] FATAL (prebuild): failed to clone $url — aborting prebuild rather than baking a partial bundle" >&2
        exit 1
      fi
      echo "[admin] Warning: failed to clone $url"
      continue
    fi

    # GitHub's git protocol can serve a stale ref tip to a shallow clone
    # for several minutes after a push (different CDN edge from the one
    # that handles ls-remote / web UI). On 2026-06-04 a pod rolled 15
    # minutes after a push received a clone fixed at the pre-push tip,
    # and the slow-path bundle silently shipped without the latest
    # module code. Re-fetch + reset to origin/$branch so we always
    # build off the actual tip, regardless of which edge the initial
    # clone hit. Cheap on a shallow clone (one extra request), and the
    # reset is a no-op when the clone was already current.
    if ! ( cd "$target" && git fetch --depth 1 origin "$branch" 2>&1 && git reset --hard FETCH_HEAD ); then
      echo "[admin] Warning: fetch/reset failed in $target — using whatever the clone returned" >&2
    fi
    cloned_tip=$(cd "$target" && git rev-parse --short HEAD 2>/dev/null || echo "?")
    echo "[admin] $reponame@$branch → $cloned_tip"

    # Symlink /<reponame> → cloned path so the plugin's pre-cloned lookup finds it.
    printf '%s\n' "$url" > "$target/.gatewaze-source"
    rm -rf "/$reponame" 2>/dev/null || true
    ln -sf "$target" "/$reponame"
    echo "[admin] Symlinked /$reponame → $target"
  done
  unset IFS
  echo "[admin] Module source processing complete"
fi

# Write .env.production with actual env vars for Vite build
cat > /app/packages/admin/.env.production << EOF
VITE_SUPABASE_URL=${VITE_SUPABASE_URL}
VITE_SUPABASE_ANON_KEY=${VITE_SUPABASE_ANON_KEY}
VITE_API_URL=${VITE_API_URL}
VITE_PORTAL_URL=${VITE_PORTAL_URL:-${NEXT_PUBLIC_APP_URL:-}}
VITE_AUTH_PROVIDER=${VITE_AUTH_PROVIDER:-supabase}
VITE_DISABLE_BRANDING=${VITE_DISABLE_BRANDING:-false}
MODULE_SOURCES=${MODULE_SOURCES:-}
EOF

# Strip @gatewaze-modules/* workspace deps and re-install
echo "[admin] Ensuring all dependencies are installed..."
cd /app && node --input-type=module -e "
import { readFileSync, writeFileSync } from 'fs';
const pkg = JSON.parse(readFileSync('./packages/admin/package.json', 'utf8'));
for (const field of ['dependencies', 'devDependencies']) {
  if (pkg[field]) {
    pkg[field] = Object.fromEntries(
      Object.entries(pkg[field]).filter(([k]) => !k.startsWith('@gatewaze-modules/'))
    );
  }
}
writeFileSync('./packages/admin/package.json', JSON.stringify(pkg, null, 2) + '\n');
console.log('[admin] Stripped @gatewaze-modules deps. Remaining deps:', Object.keys(pkg.dependencies || {}).length);
"
echo "[admin] Installing dependencies..."
# Native build scripts governed by pnpm.onlyBuiltDependencies in the
# root package.json (the removed dangerously-allow-all-builds flag
# conflicts with it on pnpm 10).
cd /app && CI=true pnpm install --no-frozen-lockfile 2>&1 | tail -5

# Build admin with Vite (modules are now available on disk). With all
# premium modules in the graph the build reliably exceeds Node's default
# ~1.5GB heap and the process exits 134 (SIGABRT) half-way through
# transforming. Give it explicit headroom — leave ~25% of the container
# memory limit for buffers + the nginx process that starts after build.
# Allow per-instance override via ADMIN_NODE_HEAP_MB env (set in the
# Helm values when an instance's bundle outgrows the default), since
# growing module graphs eventually outpace any single hardcoded value.
echo "[admin] Building admin frontend..."
NODE_HEAP_MB="${ADMIN_NODE_HEAP_MB:-2560}"
echo "[admin] Node heap cap: ${NODE_HEAP_MB}MB"
cd /app/packages/admin && NODE_OPTIONS="--max-old-space-size=${NODE_HEAP_MB}" npx vite build

# Copy built assets to nginx html directory. Write the real config (and
# stamp index.html) inside dist first: during the boot refresh nginx is
# already serving, and copying first would briefly serve an unstamped
# index.html and the placeholder config.
write_runtime_config /app/packages/admin/dist/runtime-config.js
cp -r /app/packages/admin/dist/* /usr/share/nginx/html/
write_runtime_config /usr/share/nginx/html/runtime-config.js
build_embed

if [ -n "$PREBUILD" ]; then
  echo "[admin] PREBUILD=1 — build complete, exiting without starting nginx (Dockerfile will snapshot the dist)"
  exit 0
fi

if [ -n "$ADMIN_REFRESH_CHILD" ]; then
  echo "[admin] Boot refresh complete — reloading nginx with the fresh bundle"
  nginx -s reload 2>/dev/null || true
  exit 0
fi

echo "[admin] Build complete. Starting nginx..."
exec nginx -g "daemon off;"
