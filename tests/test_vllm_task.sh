#!/usr/bin/env bash
# Tests for how entrypoint.sh passes --task to vLLM (VLLM_PASS_TASK, baked into
# the image by the Dockerfile). Runs the real entrypoint.sh with alloy, the GPU
# exporter and vLLM stubbed; the vLLM stub records its argv and exits 0.
# Run: bash tests/test_vllm_task.sh
# No -e: a false assertion must reach check() and print FAIL, not abort.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STUB_DIR="$(mktemp -d)"
trap 'rm -rf "${STUB_DIR}"' EXIT
BIN_DIR="${STUB_DIR}/bin"; mkdir -p "${BIN_DIR}"
cp "${ROOT}/entrypoint.sh" "${ROOT}/egress_preflight.sh" "${BIN_DIR}/"
ARGV="${STUB_DIR}/vllm-argv"

cat > "${STUB_DIR}/getent" <<'STUB'
#!/usr/bin/env bash
echo "127.0.0.1 $2"
STUB
cat > "${STUB_DIR}/alloy" <<'STUB'
#!/usr/bin/env bash
# exec: TERM ends the sleep itself, so no orphan keeps the output pipe open.
exec sleep 30
STUB
cat > "${STUB_DIR}/python3" <<'STUB'
#!/usr/bin/env bash
[[ "$*" == *gpu_exporter* ]] && exit 0
printf '%s\n' "$@" > "${ARGV}"
STUB
chmod +x "${STUB_DIR}/getent" "${STUB_DIR}/alloy" "${STUB_DIR}/python3"

failures=0
check() {  # check <name> <condition-exit-code>
  if [[ "$2" -eq 0 ]]; then echo "ok   $1"; else echo "FAIL $1"; failures=$((failures + 1)); fi
}
entry() {  # entry <env...>: sets out, rc and argv (one vLLM arg per line)
  rm -f "${ARGV}"
  rc=0
  out="$(env -i PATH="${STUB_DIR}:${PATH}" ARGV="${ARGV}" "$@" \
    bash "${BIN_DIR}/entrypoint.sh" 2>&1)" || rc=$?
  argv="$(cat "${ARGV}" 2>/dev/null)"
}
NL=$'\n'

# Default image (VLLM_PASS_TASK unset or 1): --task is passed, as before.
entry VLLM_TASK=embed
[[ ${rc} -eq 0 && "${argv}" == *"${NL}--task${NL}embed${NL}"* ]]
check "the default image passes --task VLLM_TASK" $?
entry
[[ ${rc} -eq 0 && "${argv}" == *"${NL}--task${NL}generate${NL}"* ]]
check "the default image passes --task generate when VLLM_TASK is unset" $?
entry VLLM_PASS_TASK=1 VLLM_TASK=generate
[[ ${rc} -eq 0 && "${argv}" == *"${NL}--task${NL}generate${NL}"* ]]
check "VLLM_PASS_TASK=1 passes --task" $?

# An image built with VLLM_PASS_TASK=0: no --task, generation only.
entry VLLM_PASS_TASK=0 VLLM_TASK=generate EXTRA_VLLM_ARGS="--enforce-eager"
[[ ${rc} -eq 0 && "${argv}" != *"--task"* && "${argv}" == *"${NL}--host${NL}"* \
   && "${argv}" == *"${NL}--enforce-eager" ]]
check "VLLM_PASS_TASK=0 drops --task and keeps the other args" $?
entry VLLM_PASS_TASK=0
[[ ${rc} -eq 0 && "${argv}" != *"--task"* ]]
check "VLLM_PASS_TASK=0 with VLLM_TASK unset starts vLLM without --task" $?
entry VLLM_PASS_TASK=0 VLLM_TASK=embed
[[ ${rc} -eq 2 && -z "${argv}" && "${out}" == *"VLLM_TASK=embed is not supported"* ]]
check "VLLM_PASS_TASK=0 refuses another task before vLLM starts" $?

entry VLLM_PASS_TASK=false
[[ ${rc} -eq 2 && -z "${argv}" && "${out}" == *"must be 0 or 1"* ]]
check "a VLLM_PASS_TASK other than 0/1 is refused" $?

# The Dockerfile bakes the build argument into the image's env.
grep -qxF 'ARG VLLM_PASS_TASK=1' "${ROOT}/Dockerfile" \
  && grep -qxF 'ENV VLLM_PASS_TASK=${VLLM_PASS_TASK}' "${ROOT}/Dockerfile"
check "Dockerfile defaults VLLM_PASS_TASK to 1 and bakes it into the env" $?

exit "${failures}"
