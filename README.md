# setup-node Buildkite Plugin

Install Node.js via [mise](https://mise.jdx.dev/), put npm, pnpm, or Yarn on the `PATH`, and cache packages with [Buildkite Cache](https://buildkite.com/docs/pipelines/configure/cache).

- the `mise` on the `PATH` is used; mise is installed if missing or when `mise-version` is set
- Node is installed with mise, unless the `node` on the `PATH` already is the requested version
- pnpm and Yarn come from the `PATH`, or from [Corepack](https://github.com/nodejs/corepack) (installed with npm when Node doesn't include it, as in Node 25 and later)
- on Buildkite hosted agents, the package manager's cache is restored before the command and saved after it succeeds

## Examples

### Read the version from the repository

```yml
steps:
  - label: ":nodejs: Test"
    plugins:
      - setup-node#v0.1.0: ~
    command: npm ci && npm test
```

If `version` and `version-file` are unset, the plugin uses the first of:

1. Node in `mise.toml`, `.mise.toml`, or `.tool-versions`
2. the nearest `.node-version`, `.nvmrc`, or `package.json` with an `engines.node` that names a release line (`22`, `22.x`, `^22.11.0`, or `~22.11.0`), searching `dir` and its parents up to the checkout
3. the `node` already on the `PATH`
4. the latest LTS release

`.nvmrc` values such as `lts/*`, `lts/jod`, and `node` work.

### Pin a version

```yml
steps:
  - label: ":nodejs: Test"
    plugins:
      - setup-node#v0.1.0:
          version: "24"
    command: npm ci && npm test
```

### Monorepo

```yml
steps:
  - label: ":pnpm: Test web"
    plugins:
      - setup-node#v0.1.0:
          dir: packages/web
    command: pnpm install --frozen-lockfile && pnpm --filter web test
```

The lockfile, and the `packageManager` field beside it, come from the nearest directory at or above `dir`, so a workspace package finds the workspace root's.

## Buildkite Cache

On Buildkite hosted agents, the plugin caches the package manager's download cache or store: npm's cache, pnpm's store, or Yarn 2+'s cache. Yarn 1's cache holds every package unpacked and restores slower than Yarn downloads it, so it isn't cached. It doesn't cache `node_modules`, so it works with `npm ci`, every workspace, and any Node version. Elsewhere, set `buildkite-cache: true`; it needs Buildkite agent v4.0.3 or later. When the plugin installs Node into its own cache directory, it caches Node too (not on hosted agents, whose images set `MISE_DATA_DIR`).

- The package manager comes from `packageManager` in `package.json`, or from the lockfile: `pnpm-lock.yaml`, `yarn.lock`, `package-lock.json`, or `npm-shrinkwrap.json`.
- Entries are keyed by the lockfile, so parallel and matrix jobs share one. A changed lockfile restores the newest entry for the same platform and fetches only what changed.
- A cache directory set with `npm_config_cache`, `PNPM_HOME`, pnpm's `store-dir`, or `YARN_GLOBAL_FOLDER` isn't cached.
- A failed restore doesn't fail the job; it starts cold.
- Saved entries hold packages the next job runs, so use a cache registry policy that stops untrusted builds, such as forks, from saving them.

```yml
steps:
  - label: ":nodejs: Test"
    plugins:
      - setup-node#v0.1.0:
          buildkite-cache: true
    command: npm ci && npm test
```

## Configuration

- `version`: Node version to install, for example `24.11.1`, `24`, or `lts`. Highest precedence.
- `version-file`: file containing the Node version, such as `.nvmrc` or `package.json`. Relative paths are resolved from `dir`.
- `dir`: directory used for version and package manager discovery. Relative paths are resolved from the checkout, which is the default. It doesn't change where the command runs.
- `mise-version`: mise version to install. Defaults to the `mise` on the `PATH`, or `latest` when there's none.
- `buildkite-cache` (default: `true` on Buildkite hosted agents, `false` elsewhere): restore and save caches with [Buildkite Cache](#buildkite-cache).

## Development

```bash
docker run --rm -v "$PWD:/plugin:ro" buildkite/plugin-tester
docker run --rm -v "$PWD:/plugin:ro" buildkite/plugin-linter --id setup-node --path /plugin
shellcheck hooks/* tests/*.bats
```
