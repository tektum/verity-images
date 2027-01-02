ARG BASE=scratch
FROM ${BASE}

ARG NPM_VERSION=12.0.2 # renovate: datasource=npm depName=npm
ARG IP_ADDRESS_VERSION=10.7.4 # renovate: datasource=npm depName=ip-address
ARG UNDICI_VERSION=6.29.1 # renovate: datasource=npm depName=undici
ARG BRACE_EXPANSION_VERSION=5.1.6 # renovate: datasource=npm depName=brace-expansion
ARG POSTCSS_SELECTOR_PARSER_VERSION=7.1.8 # renovate: datasource=npm depName=postcss-selector-parser
ARG SEMVER_VERSION=7.8.6 # renovate: datasource=npm depName=semver
ARG HTTP_CACHE_SEMANTICS_VERSION=4.3.0 # renovate: datasource=npm depName=http-cache-semantics
# tar 7.5.22 through 7.5.24 carry GHSA-25mm-r35j-6hgm, fixed only in 8.0.0,
# which is outside npm's tar ^7 range; 7.5.21 is the newest 7.x without it.
# The advisories 7.5.21 does carry are ignored in .grype.yaml until npm moves
# to tar 8, so a tar bump here must update those entries too.
ARG TAR_VERSION=7.5.24 # renovate: datasource=npm depName=tar versioning=regex:^(?<major>7)\.(?<minor>\d+)\.(?<patch>\d+)$
ARG GLOB_VERSION=15.0.14 # renovate: datasource=npm depName=glob
ARG MINIMATCH_VERSION=11.0.26 # renovate: datasource=npm depName=minimatch
ARG PATH_SCURRY_VERSION=4.1.5 # renovate: datasource=npm depName=path-scurry
ARG NONRECURSIVE_GLOB_MATCH_VERSION=1.1.13 # renovate: datasource=npm depName=@isaacs/nonrecursive-glob-match

# glob 15 and minimatch 11 are outside the ranges npm and its bundled
# dependents declare, so `npm ls -g --all` would report them invalid. After the
# overlay, raise each such range to the overlaid version. The rewritten
# consumers are pinned in `expected` and were checked for APIs that glob 15 and
# minimatch 11 removed; the build fails if an npm bump changes that set.
RUN set -eux; \
    tmp="$(mktemp -d)"; \
    export npm_config_cache="$tmp/cache"; \
    npm install --global "npm@${NPM_VERSION}" --ignore-scripts; \
    npm_dir="$(npm root --global)/npm"; \
    npm pack --ignore-scripts --silent --pack-destination "$tmp" \
      "ip-address@${IP_ADDRESS_VERSION}" "undici@${UNDICI_VERSION}" \
      "brace-expansion@${BRACE_EXPANSION_VERSION}" \
      "postcss-selector-parser@${POSTCSS_SELECTOR_PARSER_VERSION}" \
      "semver@${SEMVER_VERSION}" \
      "http-cache-semantics@${HTTP_CACHE_SEMANTICS_VERSION}" \
      "tar@${TAR_VERSION}" "glob@${GLOB_VERSION}" \
      "minimatch@${MINIMATCH_VERSION}" "path-scurry@${PATH_SCURRY_VERSION}" \
      "@isaacs/nonrecursive-glob-match@${NONRECURSIVE_GLOB_MATCH_VERSION}"; \
    for spec in \
      "ip-address ${IP_ADDRESS_VERSION}" \
      "undici ${UNDICI_VERSION}" \
      "brace-expansion ${BRACE_EXPANSION_VERSION}" \
      "postcss-selector-parser ${POSTCSS_SELECTOR_PARSER_VERSION}" \
      "semver ${SEMVER_VERSION}" \
      "http-cache-semantics ${HTTP_CACHE_SEMANTICS_VERSION}" \
      "tar ${TAR_VERSION}" \
      "glob ${GLOB_VERSION}" \
      "minimatch ${MINIMATCH_VERSION}" \
      "path-scurry ${PATH_SCURRY_VERSION}" \
      "@isaacs/nonrecursive-glob-match ${NONRECURSIVE_GLOB_MATCH_VERSION}"; do \
      set -- $spec; \
      rm -rf "$npm_dir/node_modules/$1"; \
      mkdir -p "$npm_dir/node_modules/$1"; \
      tgz="$tmp/$(printf '%s' "${1#@}" | tr / -)-$2.tgz"; \
      tar -xzf "$tgz" --strip-components=1 -C "$npm_dir/node_modules/$1"; \
      test "$(node -p "require('$npm_dir/node_modules/$1/package.json').version")" = "$2"; \
    done; \
    node -e ' \
      const fs = require("fs"); \
      const path = require("path"); \
      const [dir, ...names] = process.argv.slice(1); \
      const expected = [ \
        "node_modules/@npmcli/arborist/package.json:minimatch", \
        "node_modules/@npmcli/map-workspaces/package.json:glob", \
        "node_modules/@npmcli/map-workspaces/package.json:minimatch", \
        "node_modules/@npmcli/package-json/package.json:glob", \
        "node_modules/@tufjs/models/package.json:minimatch", \
        "node_modules/cacache/package.json:glob", \
        "node_modules/libnpmdiff/package.json:minimatch", \
        "node_modules/npm-packlist/node_modules/ignore-walk/package.json:minimatch", \
        "node_modules/npm-packlist/package.json:glob", \
        "package.json:glob", \
        "package.json:minimatch", \
      ]; \
      const rewritten = []; \
      const semver = require(path.join(dir, "node_modules/semver")); \
      const resolve = (from, name) => { \
        for (let d = from; ; d = path.dirname(d)) { \
          const p = path.join(d, "node_modules", name); \
          if (fs.existsSync(p)) return p; \
          if (d === dir) return null; \
        } \
      }; \
      for (const f of fs.readdirSync(dir, { recursive: true })) { \
        if (!/^(node_modules\/(@[^/]+\/)?[^/]+\/)*package\.json$/.test(f)) continue; \
        const file = path.join(dir, f); \
        const pkg = JSON.parse(fs.readFileSync(file, "utf8")); \
        const before = rewritten.length; \
        for (const deps of [pkg.dependencies, pkg.optionalDependencies, pkg.peerDependencies]) { \
          for (const name of names) { \
            const top = path.join(dir, "node_modules", name); \
            const { version } = require(path.join(top, "package.json")); \
            if (deps?.[name] && resolve(path.dirname(file), name) === top && !semver.satisfies(version, deps[name])) { \
              deps[name] = "^" + version; \
              rewritten.push(f + ":" + name); \
            } \
          } \
        } \
        if (rewritten.length > before) fs.writeFileSync(file, JSON.stringify(pkg, null, 2) + "\n"); \
      } \
      if (rewritten.sort().join(" ") !== expected.join(" ")) { \
        console.error("rewritten npm dependency ranges changed: " + rewritten.join(" ")); \
        process.exit(1); \
      } \
    ' "$npm_dir" glob minimatch path-scurry; \
    npm ls --global --all >/dev/null; \
    test "$(npm --version)" = "${NPM_VERSION}"; \
    rm -rf "$tmp"
