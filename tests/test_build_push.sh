#!/usr/bin/env bash
# Tests for build-push.sh against a stub `docker` that records its calls: no
# daemon, registry or build. Run: bash tests/test_build_push.sh
# No -e: a false assertion must reach check() and print FAIL, not abort.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "${STUB_DIR}"' EXIT
CALLS="${STUB_DIR}/calls"

# Stub docker. TAG_EXISTS=1: the tag is already in the registry.
# BUILDER_EXISTS=0: no builder yet. HOST_PLATFORMS: what `buildx inspect` lists.
cat > "${STUB_DIR}/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "${CALLS}"
case "$1 $2" in
  "manifest inspect") [[ "${TAG_EXISTS:-0}" == 1 ]] ;;
  "buildx inspect")
    if [[ "$3" == --bootstrap ]]; then
      printf 'Name: x\nDriver: docker-container\nPlatforms:             %s\n' "${HOST_PLATFORMS}"
      # SECOND_NODE: a second builder node with its own Platforms line.
      [[ -z "${SECOND_NODE:-}" ]] || printf 'Name: y\nPlatforms:             %s\n' "${SECOND_NODE}"
    else
      [[ "${BUILDER_EXISTS:-1}" == 1 ]]
    fi ;;
  "buildx imagetools")
    [[ "${INSPECT_FAILS:-0}" == 1 ]] && { echo "denied" >&2; exit 1; }
    # A one-platform push is a plain manifest: no Platform lines.
    [[ "${SINGLE_MANIFEST:-0}" == 1 ]] && { printf 'Name: x\nMediaType: application/vnd.oci.image.manifest.v1+json\nDigest: sha256:abc\n'; exit 0; }
    printf '  Platform:  linux/amd64\n  Platform:  linux/arm64\n  Platform:  unknown/unknown\n' ;;
  *) exit 0 ;;
esac
STUB
chmod +x "${STUB_DIR}/docker"

failures=0
check() {  # check <name> <condition-exit-code>
  if [[ "$2" -eq 0 ]]; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}
run() {  # run <env...>: sets out, rc, calls
  : > "${CALLS}"
  rc=0
  out="$(env -i PATH="${STUB_DIR}:${PATH}" CALLS="${CALLS}" "$@" \
    bash "${ROOT}/build-push.sh" v-test 2>&1)" || rc=$?
  calls="$(cat "${CALLS}")"
}
IMG="ghcr.io/infratailors/vllm-alloy"

# An ARM host without amd64 emulation (the original failure): stop before
# building, and say how to fix it.
run HOST_PLATFORMS="linux/arm64, linux/arm/v7"
[[ ${rc} -ne 0 && "${calls}" != *"buildx build"* ]]; check "missing platform stops before building" $?
[[ "${out}" == *"cannot build: linux/amd64"* && "${out}" == *"tonistiigi/binfmt --install amd64"* ]]
check "names the missing platform and the binfmt fix" $?

# Same on an x86 host without arm64 emulation.
run HOST_PLATFORMS="linux/amd64, linux/386"
[[ ${rc} -ne 0 && "${out}" == *"--install arm64"* ]]; check "x86 host without arm64 emulation is told to install arm64" $?

# Both platforms available (* marks are tolerated): one multi-arch push.
run HOST_PLATFORMS="linux/amd64*, linux/arm64, linux/386"
[[ ${rc} -eq 0 ]]; check "builds when every platform is available" $?
[[ "${calls}" == *"buildx build --builder vllm-alloy --platform linux/amd64,linux/arm64 --provenance=false -t ${IMG}:v-test -t ${IMG}:latest --build-arg VLLM_PASS_TASK=1 --push "* ]]
check "one buildx push for both platforms, with :latest" $?
[[ "${out}" == *"linux/amd64"*"linux/arm64"* && "${out}" != *"unknown/unknown"* ]]
check "reports the pushed platforms, without attestation entries" $?

# One platform only, e.g. no emulation wanted.
run HOST_PLATFORMS="linux/arm64" PLATFORMS=linux/arm64
[[ ${rc} -eq 0 && "${calls}" == *"--platform linux/arm64 "* ]]; check "PLATFORMS narrows the build" $?

run HOST_PLATFORMS="linux/amd64, linux/arm64" PUSH_LATEST=0
[[ ${rc} -eq 0 && "${calls}" != *":latest"* ]]; check "PUSH_LATEST=0 skips :latest" $?

run HOST_PLATFORMS="linux/amd64, linux/arm64" BUILDER_EXISTS=0
[[ "${calls}" == *"buildx create --name vllm-alloy --driver docker-container"* ]]
check "creates the builder when it is missing" $?

# A builder with one native node per architecture (no QEMU needed).
run HOST_PLATFORMS="linux/amd64, linux/amd64/v2" SECOND_NODE="linux/arm64, linux/arm/v7"
[[ ${rc} -eq 0 && "${calls}" == *"buildx build"* ]]; check "a multi-node builder's platforms are combined" $?

run HOST_PLATFORMS="linux/amd64, linux/arm64" PLATFORMS="linux/amd64, linux/arm64"
[[ ${rc} -eq 0 && "${calls}" == *"--platform linux/amd64,linux/arm64 "* ]]
check "spaces in PLATFORMS are tolerated" $?

# A failed read-back after a successful push must not hide the summary.
run HOST_PLATFORMS="linux/amd64, linux/arm64" INSPECT_FAILS=1
[[ ${rc} -eq 0 && "${out}" == *"could not read back"* && "${out}" == *"Done:"* ]]
check "a failed read-back still prints the summary and exits 0" $?

run HOST_PLATFORMS="linux/arm64" PLATFORMS=linux/arm64 SINGLE_MANIFEST=1
[[ ${rc} -eq 0 && "${out}" == *"Pushed platforms:"$'\n'"  linux/arm64"* && "${out}" != *"MediaType"* ]]
check "a one-platform push reports its platform, not the raw manifest" $?

# A platform name that is a prefix of a supported one must not match.
run HOST_PLATFORMS="linux/arm64/v8" PLATFORMS=linux/arm64
[[ ${rc} -ne 0 ]]; check "platform match is exact, not a prefix" $?

# Immutability guard still runs first.
run HOST_PLATFORMS="linux/amd64, linux/arm64" TAG_EXISTS=1
[[ ${rc} -ne 0 && "${calls}" != *"buildx"* && "${out}" == *"already exists"* ]]
check "an existing tag is refused before any build" $?

# A runtime profile's image: another base, passed as a build argument.
BASE="vllm/vllm-openai:qwen4@sha256:abc"
run HOST_PLATFORMS="linux/amd64, linux/arm64" VLLM_BASE_IMAGE="${BASE}" VLLM_PASS_TASK=0
[[ ${rc} -eq 0 && "${calls}" == *"--build-arg VLLM_PASS_TASK=0 --build-arg VLLM_BASE_IMAGE=${BASE} --push"* ]]
check "VLLM_BASE_IMAGE and VLLM_PASS_TASK reach the build as build arguments" $?
[[ "${out}" == *"NOT in"*"deployment.vllm_alloy_image"* && "${out}" != *"Then pin this exact tag"* ]]
check "a profile image is not to be pinned as the default image" $?
[[ "${calls}" != *":latest"* ]]
check "a profile image does not move :latest by default" $?
run HOST_PLATFORMS="linux/amd64, linux/arm64" VLLM_BASE_IMAGE="${BASE}" PUSH_LATEST=1
[[ ${rc} -ne 0 && "${calls}" != *"buildx build"* && "${out}" == *"never moves :latest"* ]]
check "a profile image refuses PUSH_LATEST=1" $?

# The default build is unchanged: the Dockerfile's base, --task passed.
run HOST_PLATFORMS="linux/amd64, linux/arm64"
[[ ${rc} -eq 0 && "${calls}" == *"--build-arg VLLM_PASS_TASK=1 --push"* && "${calls}" != *"VLLM_BASE_IMAGE"* ]]
check "the default build keeps the Dockerfile base and passes --task" $?

# Another base under the derived default tag would mislabel the image.
rc=0
out="$(env -i PATH="${STUB_DIR}:${PATH}" CALLS="${CALLS}" HOST_PLATFORMS="linux/amd64, linux/arm64" \
  VLLM_BASE_IMAGE="${BASE}" bash "${ROOT}/build-push.sh" 2>&1)" || rc=$?
[[ ${rc} -ne 0 && "${out}" == *"give the tag explicitly"* ]]
check "another base needs an explicit tag" $?
rc=0
out="$(env -i PATH="${STUB_DIR}:${PATH}" CALLS="${CALLS}" HOST_PLATFORMS="linux/amd64, linux/arm64" \
  VLLM_PASS_TASK=0 bash "${ROOT}/build-push.sh" 2>&1)" || rc=$?
[[ ${rc} -ne 0 && "${out}" == *"give the tag explicitly"* ]]
check "VLLM_PASS_TASK=0 needs an explicit tag" $?

run HOST_PLATFORMS="linux/amd64, linux/arm64" VLLM_PASS_TASK=false
[[ ${rc} -ne 0 && "${calls}" != *"buildx build"* && "${out}" == *"must be 0 or 1"* ]]
check "VLLM_PASS_TASK other than 0/1 is refused before building" $?

# The derived default tag names the Dockerfile's default base.
version="$(sed -n 's/^VLLM_VERSION="\(.*\)"$/\1/p' "${ROOT}/build-push.sh")"
grep -qxF "ARG VLLM_BASE_IMAGE=vllm/vllm-openai:v${version}" "${ROOT}/Dockerfile"
check "Dockerfile's default base matches build-push.sh's VLLM_VERSION" $?
grep -qxF 'FROM ${VLLM_BASE_IMAGE}' "${ROOT}/Dockerfile"
check "Dockerfile builds FROM the VLLM_BASE_IMAGE argument" $?

# A default on TARGETARCH overrides BuildKit's value: the arm64 half of the
# image would install the amd64 Alloy binary and fail with "Exec format error".
grep -qxE 'ARG TARGETARCH' "${ROOT}/Dockerfile" && ! grep -qE '^ARG TARGETARCH=' "${ROOT}/Dockerfile"
check "Dockerfile declares TARGETARCH without a default" $?
! grep -nE 'alloy-linux-(amd64|arm64)' "${ROOT}/Dockerfile" | grep -v '^[0-9]*:#' | grep -q .
check "Dockerfile hard-codes no architecture" $?

exit "${failures}"
