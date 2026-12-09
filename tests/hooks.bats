#!/usr/bin/env bats
# shellcheck disable=SC2016,SC2030,SC2031

bats_require_minimum_version 1.5.0

setup() {
  TEST_TMPDIR="$(mktemp -d)"
  export TEST_TMPDIR
  export HOME="${TEST_TMPDIR}/home"
  export BUILDKITE_BUILD_CHECKOUT_PATH="${TEST_TMPDIR}/builds/agent-1/checkout"
  export BUILDKITE_ENV_FILE="${TEST_TMPDIR}/env"
  export BUILDKITE_AGENT_NAME="agent-1"
  export MOCK_LOG="${TEST_TMPDIR}/calls.log"
  export MISE_DATA_DIR="${TEST_TMPDIR}/mise-data"
  # Only the mocks and the base system, so a Node, pnpm, or Yarn on the
  # machine running the tests can't leak in.
  export PATH="${TEST_TMPDIR}/mock-bin:/usr/bin:/bin"

  mkdir -p "$HOME" "$BUILDKITE_BUILD_CHECKOUT_PATH" "${TEST_TMPDIR}/mock-bin"
  : > "$MOCK_LOG"
  : > "$BUILDKITE_ENV_FILE"

  for var in $(compgen -e | grep -E '^(BUILDKITE_PLUGIN_|SETUP_NODE_|npm_config_|NPM_CONFIG_|PNPM_|pnpm_config_|YARN_|XDG_)' || true); do
    unset "$var"
  done
  unset BUILDKITE_COMPUTE_TYPE BUILDKITE_COMMAND_EXIT_STATUS

  write_mise_mock
  write_agent_mock
  write_corepack_mock
}

teardown() {
  rm -rf "$TEST_TMPDIR"
}

write_mise_mock() {
  cat > "${TEST_TMPDIR}/mock-bin/mise" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
version_of() {
  case "$1" in
    node) printf '%s' "${MISE_MOCK_CONFIG_NODE_VERSION:?}" ;;
    *) printf '%s' "${1#node@}" ;;
  esac
}
case "$1" in
  --version) echo "2026.12.5 linux-x64 (2026-12-07)" ;;
  ls)
    if [ -n "${MISE_MOCK_CONFIG_NODE_VERSION:-}" ]; then
      printf '[\n  {\n    "version": "%s",\n    "source": {\n      "path": "%s"\n    }\n  }\n]\n' \
        "$MISE_MOCK_CONFIG_NODE_VERSION" "${BUILDKITE_BUILD_CHECKOUT_PATH}/mise.toml"
    else
      echo "[]"
    fi
    ;;
  install)
    echo "mise install $2" >> "$MOCK_LOG"
    version="$(version_of "$2")"
    bin="${MISE_DATA_DIR}/installs/node/${version}/bin"
    mkdir -p "$bin"
    printf '#!/usr/bin/env bash\necho v%s\n' "${MISE_MOCK_INSTALLED_NODE:-$version}" > "${bin}/node"
    printf '#!/usr/bin/env bash\necho "npm $*" >> "$MOCK_LOG"\n[ "$1" != --version ] || echo 11.0.0\n' > "${bin}/npm"
    chmod +x "${bin}/node" "${bin}/npm"
    if [ -z "${MISE_MOCK_NO_COREPACK:-}" ]; then
      ln -s "${TEST_TMPDIR}/corepack" "${bin}/corepack"
    fi
    ;;
  env)
    echo "export PATH=\"${MISE_DATA_DIR}/installs/node/$(version_of "$4")/bin:\$PATH\""
    ;;
  *) echo "unexpected mise $*" >&2; exit 1 ;;
esac
MOCK
  chmod +x "${TEST_TMPDIR}/mock-bin/mise"
}

write_agent_mock() {
  cat > "${TEST_TMPDIR}/mock-bin/buildkite-agent" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  --version) echo "buildkite-agent version ${AGENT_MOCK_VERSION:-4.16.0}+1.abc" ;;
  cache)
    echo "agent cache $2 pwd=${PWD} ${*:3} lock=${SETUP_NODE_LOCK_HASH:-} platform=${SETUP_NODE_PLATFORM:-}" >> "$MOCK_LOG"
    if [ "$2" = restore ] && [ -n "${AGENT_MOCK_RESTORE_FAIL:-}" ]; then
      mkdir -p npm && touch npm/partial
      exit 1
    fi
    ;;
  *) echo "unexpected buildkite-agent $*" >&2; exit 1 ;;
esac
MOCK
  chmod +x "${TEST_TMPDIR}/mock-bin/buildkite-agent"
}

# A Corepack that mise's Node links to, and that npm can install for Node 25+.
write_corepack_mock() {
  cat > "${TEST_TMPDIR}/corepack" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "corepack $*" >> "$MOCK_LOG"
mkdir -p "$3"
printf '#!/usr/bin/env bash\necho %s-shim\n' "$4" > "$3/$4"
chmod +x "$3/$4"
MOCK
  chmod +x "${TEST_TMPDIR}/corepack"
}

# A Node already on the PATH, like the one on Buildkite hosted images.
write_path_node() {
  mkdir -p "${TEST_TMPDIR}/path-node"
  printf '#!/usr/bin/env bash\necho v%s\n' "$1" > "${TEST_TMPDIR}/path-node/node"
  printf '#!/usr/bin/env bash\necho "npm $*" >> "$MOCK_LOG"\n[ "$1" != --version ] || echo 11.0.0\n' > "${TEST_TMPDIR}/path-node/npm"
  ln -s "${TEST_TMPDIR}/corepack" "${TEST_TMPDIR}/path-node/corepack"
  chmod +x "${TEST_TMPDIR}/path-node/node" "${TEST_TMPDIR}/path-node/npm"
  export PATH="${TEST_TMPDIR}/path-node:${PATH}"
}

checkout_file() {
  mkdir -p "$(dirname "${BUILDKITE_BUILD_CHECKOUT_PATH}/$1")"
  printf '%s\n' "$2" > "${BUILDKITE_BUILD_CHECKOUT_PATH}/$1"
}

run_pre_command() {
  run --separate-stderr bash -c 'cd "$BUILDKITE_BUILD_CHECKOUT_PATH" && "$0"' "${BATS_TEST_DIRNAME}/../hooks/pre-command"
}

# Sources the env file the agent would apply to the command and later hooks.
job_env() {
  bash -c 'source "$BUILDKITE_ENV_FILE" && printf "%s" "${!1}"' _ "$1"
}

cache_root() {
  printf '%s' "${TEST_TMPDIR}/builds/agent-1/.setup-node-buildkite-cache/agent-1"
}

@test "installs the pinned version with mise and puts it on the job's PATH" {
  export BUILDKITE_PLUGIN_SETUP_NODE_VERSION=v24.11.1

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node@24.11.1" "$MOCK_LOG"
  [ "$(PATH="$(job_env PATH)" node --version)" = "v24.11.1" ]
  [ "$(job_env MISE_DATA_DIR)" = "$MISE_DATA_DIR" ]
  [[ "$output" == *"Not using Buildkite Cache: buildkite-cache is off"* ]]
}

@test "reads lts/* from .nvmrc in a parent of dir" {
  checkout_file .nvmrc "lts/*"
  checkout_file packages/web/package.json '{}'
  export BUILDKITE_PLUGIN_SETUP_NODE_DIR=packages/web

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node@lts" "$MOCK_LOG"
}

@test "prefers the nearest version file, and .node-version over .nvmrc" {
  checkout_file .node-version "20"
  checkout_file app/.nvmrc "v22.11.0 # comment"
  checkout_file app/.node-version "22.12.0"
  export BUILDKITE_PLUGIN_SETUP_NODE_DIR=app

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node@22.12.0" "$MOCK_LOG"
}

@test "takes a release line from package.json engines" {
  checkout_file package.json '{
  "name": "app",
  "dependencies": { "node": "1.0.0" },
  "engines": {
    "npm": ">=10",
    "node": "^22.11.0"
  }
}'

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node@22" "$MOCK_LOG"
}

@test "ignores an open engines range and uses the Node on the PATH" {
  checkout_file package.json '{ "engines": { "node": ">=18" } }'
  write_path_node 24.22.1

  run_pre_command

  [ "$status" -eq 0 ]
  [[ "$output" == *"Using Node 24.22.1 from the PATH"* ]]
  run ! grep -q "mise install" "$MOCK_LOG"
}

@test "installs lts when nothing asks for a version and there's no Node" {
  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node@lts" "$MOCK_LOG"
}

@test "mise config wins over .nvmrc" {
  checkout_file .nvmrc "20"
  checkout_file mise.toml '[tools]
node = "26.1.0"'
  export MISE_MOCK_CONFIG_NODE_VERSION=26.1.0

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node" "$MOCK_LOG"
}

@test "skips installing when the Node on the PATH is the requested release line" {
  checkout_file .nvmrc "24"
  write_path_node 24.22.1

  run_pre_command

  [ "$status" -eq 0 ]
  run ! grep -q "mise install" "$MOCK_LOG"
}

@test "installs when the Node on the PATH is another release line" {
  checkout_file .nvmrc "24"
  write_path_node 240.1.0

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "mise install node@24" "$MOCK_LOG"
}

@test "hosted agents cache the pnpm store of the workspace root and get pnpm through Corepack" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  write_path_node 24.22.1
  checkout_file package.json '{ "packageManager": "pnpm@10.20.0+sha512.abc" }'
  checkout_file pnpm-lock.yaml "lockfileVersion: '9.0'"
  checkout_file packages/web/package.json '{ "name": "web" }'
  export BUILDKITE_PLUGIN_SETUP_NODE_DIR=packages/web
  lock_hash="$(sha256sum < "${BUILDKITE_BUILD_CHECKOUT_PATH}/pnpm-lock.yaml" | cut -c1-16)"

  run_pre_command

  [ "$status" -eq 0 ]
  grep -qx "agent cache restore pwd=$(cache_root) --cache-config-file ${BATS_TEST_DIRNAME%/tests}/buildkite-cache.yml --name setup_node_pnpm lock=${lock_hash} platform=$(job_env SETUP_NODE_PLATFORM)" "$MOCK_LOG"
  [ "$(job_env PNPM_HOME)" = "$(cache_root)/pnpm" ]
  [ "$(job_env SETUP_NODE_BUILDKITE_CACHES)" = "setup_node_pnpm" ]
  grep -qx "corepack enable --install-directory $(cache_root)/bin pnpm" "$MOCK_LOG"
  [ "$(PATH="$(job_env PATH)" pnpm)" = "pnpm-shim" ]
}

@test "packageManager beats the lockfile, and a pnpm on the PATH skips Corepack" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  write_path_node 24.22.1
  printf '#!/usr/bin/env bash\n' > "${TEST_TMPDIR}/path-node/pnpm"
  chmod +x "${TEST_TMPDIR}/path-node/pnpm"
  checkout_file package.json '{ "packageManager": "pnpm@10.20.0" }'
  checkout_file package-lock.json '{}'

  run_pre_command

  [ "$status" -eq 0 ]
  [ "$(job_env SETUP_NODE_BUILDKITE_CACHES)" = "setup_node_pnpm" ]
  run ! grep -q "^corepack" "$MOCK_LOG"
}

@test "caches Yarn 2+'s global folder but not Yarn 1's cache" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  write_path_node 24.22.1
  checkout_file yarn.lock '__metadata:
  version: 8'

  run_pre_command
  [ "$status" -eq 0 ]
  [ "$(job_env YARN_GLOBAL_FOLDER)" = "$(cache_root)/yarn" ]
  [ -z "$(job_env YARN_CACHE_FOLDER)" ]
  [ "$(job_env SETUP_NODE_BUILDKITE_CACHES)" = "setup_node_yarn" ]

  : > "$BUILDKITE_ENV_FILE"
  checkout_file yarn.lock "# yarn lockfile v1"
  run_pre_command
  [ "$status" -eq 0 ]
  [ -z "$(job_env YARN_GLOBAL_FOLDER)" ]
  [ -z "$(job_env SETUP_NODE_BUILDKITE_CACHES)" ]
  [[ "$output" == *"Not caching Yarn 1 packages"* ]]
}

@test "doesn't cache an npm cache the environment already set" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  export npm_config_cache=/shared/npm
  write_path_node 24.22.1
  checkout_file package-lock.json '{}'

  run_pre_command

  [ "$status" -eq 0 ]
  [[ "$output" == *"npm_config_cache is set"* ]]
  run ! grep -q "agent cache" "$MOCK_LOG"
}

@test "buildkite-cache: false turns the cache off on hosted agents" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  export BUILDKITE_PLUGIN_SETUP_NODE_BUILDKITE_CACHE=false
  write_path_node 24.22.1
  checkout_file package-lock.json '{}'

  run_pre_command

  [ "$status" -eq 0 ]
  run ! grep -q "agent cache" "$MOCK_LOG"
  [ -z "$(job_env npm_config_cache)" ]
}

@test "skips Buildkite Cache on agents older than v4.0.3" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  export AGENT_MOCK_VERSION=4.0.2
  checkout_file package-lock.json '{}'

  run_pre_command

  [ "$status" -eq 0 ]
  [[ "$output" == *"needs agent v4.0.3 or later"* ]]
  run ! grep -q "agent cache" "$MOCK_LOG"
}

@test "opting in on a self-hosted agent also caches the toolchain it installs and keeps global installs out of it" {
  unset MISE_DATA_DIR
  export BUILDKITE_PLUGIN_SETUP_NODE_BUILDKITE_CACHE=true
  export BUILDKITE_PLUGIN_SETUP_NODE_VERSION=24.11.1
  checkout_file package-lock.json '{}'

  run_pre_command

  [ "$status" -eq 0 ]
  [ "$(job_env SETUP_NODE_BUILDKITE_CACHES)" = "setup_node_toolchain setup_node_npm" ]
  [ "$(job_env MISE_DATA_DIR)" = "$(cache_root)/mise" ]
  [ -x "$(cache_root)/mise/installs/node/24.11.1/bin/node" ]
  [ "$(job_env npm_config_prefix)" = "$(cache_root)/npm-global" ]
  [ "$(job_env npm_config_cache)" = "$(cache_root)/npm" ]
}

@test "keeps global installs out of a reused Node in the cache root" {
  unset MISE_DATA_DIR
  export BUILDKITE_PLUGIN_SETUP_NODE_BUILDKITE_CACHE=true
  export BUILDKITE_PLUGIN_SETUP_NODE_VERSION=24.11.1
  mkdir -p "$(cache_root)/mise/installs/node/24.11.1/bin"
  printf '#!/usr/bin/env bash\necho v24.11.1\n' > "$(cache_root)/mise/installs/node/24.11.1/bin/node"
  chmod +x "$(cache_root)/mise/installs/node/24.11.1/bin/node"

  run_pre_command

  [ "$status" -eq 0 ]
  [[ "$output" == *"Node 24.11.1 is already installed"* ]]
  [ "$(job_env npm_config_prefix)" = "$(cache_root)/npm-global" ]
}

@test "a failed restore starts the caches cold instead of failing the job" {
  export BUILDKITE_COMPUTE_TYPE=hosted
  export AGENT_MOCK_RESTORE_FAIL=1
  write_path_node 24.22.1
  checkout_file package-lock.json '{}'

  run_pre_command

  [ "$status" -eq 0 ]
  [ -d "$(cache_root)/npm" ]
  [ -z "$(ls -A "$(cache_root)/npm")" ]
}

@test "installs Corepack with npm when Node doesn't ship it" {
  export BUILDKITE_PLUGIN_SETUP_NODE_VERSION=26.1.0
  export MISE_MOCK_NO_COREPACK=1
  checkout_file yarn.lock "# yarn lockfile v1"
  # The mocked npm "installs" Corepack where the hook expects it.
  mkdir -p "${HOME}/.local/share/setup-node-buildkite-plugin/corepack/bin"
  ln -s "${TEST_TMPDIR}/corepack" "${HOME}/.local/share/setup-node-buildkite-plugin/corepack/bin/corepack"

  run_pre_command

  [ "$status" -eq 0 ]
  grep -q "^npm install --global .* --prefix ${HOME}/.local/share/setup-node-buildkite-plugin/corepack corepack" "$MOCK_LOG"
  grep -qx "corepack enable --install-directory ${HOME}/.local/share/setup-node-buildkite-plugin/bin yarn" "$MOCK_LOG"
}

run_post_command() {
  run --separate-stderr "${BATS_TEST_DIRNAME}/../hooks/post-command"
}

@test "post-command saves non-empty caches from the cache root after success" {
  export SETUP_NODE_BUILDKITE_CACHE_DIR="${TEST_TMPDIR}/root"
  export SETUP_NODE_BUILDKITE_CACHES="setup_node_toolchain setup_node_pnpm"
  export BUILDKITE_COMMAND_EXIT_STATUS=0
  mkdir -p "${TEST_TMPDIR}/root/pnpm/store/v10" "${TEST_TMPDIR}/root/mise/installs/node"

  run_post_command

  [ "$status" -eq 0 ]
  grep -qx "agent cache save pwd=${TEST_TMPDIR}/root --cache-config-file ${BATS_TEST_DIRNAME%/tests}/buildkite-cache.yml --name setup_node_pnpm lock= platform=" "$MOCK_LOG"
  [[ "$output" == *"Not saving setup_node_toolchain"* ]]
}

@test "post-command doesn't save an npm cache that only holds logs" {
  export SETUP_NODE_BUILDKITE_CACHE_DIR="${TEST_TMPDIR}/root"
  export SETUP_NODE_BUILDKITE_CACHES="setup_node_npm"
  export BUILDKITE_COMMAND_EXIT_STATUS=0
  mkdir -p "${TEST_TMPDIR}/root/npm/_logs"

  run_post_command

  [ "$status" -eq 0 ]
  [[ "$output" == *"Not saving setup_node_npm"* ]]
  run ! grep -q "agent cache" "$MOCK_LOG"
}

@test "post-command doesn't save after a failed command" {
  export SETUP_NODE_BUILDKITE_CACHE_DIR="${TEST_TMPDIR}/root"
  export SETUP_NODE_BUILDKITE_CACHES="setup_node_npm"
  export BUILDKITE_COMMAND_EXIT_STATUS=1
  mkdir -p "${TEST_TMPDIR}/root/npm/_cacache"

  run_post_command

  [ "$status" -eq 0 ]
  run ! grep -q "agent cache" "$MOCK_LOG"
}
