#!/usr/bin/env bash
# Ephemeral CI: tunnel regional Alertmanager to localhost for e2e-cli silence specs.
#
# Uses scripts/dev/env-common.sh bastion_port_forward (same pattern as dev port-forward).
# Sets ALERTMANAGER_URL (Makefile maps to E2E_ALERTMANAGER_URL for ginkgo).

set -euo pipefail

_AM_CLEANUP_REGISTERED=false
_AM_PRIOR_EXIT_TRAP=""
_AM_CLEANED=false
_AM_KEEPALIVE_PID=""
# PIDs of forwards started by a reconnect inside the keepalive subshell. The
# subshell cannot write back to the parent's BASTION_PF_PIDS, so it records
# them here for cleanup_alertmanager_forward to pick up.
_AM_PID_FILE=""

# Probe cadence and reconnect policy. A short interval with a small failure
# threshold detects a dead tunnel in ~40s rather than letting the silence
# specs burn their full 600s Eventually timeout.
_AM_PROBE_INTERVAL="${ALERTMANAGER_PROBE_INTERVAL:-20}"
_AM_FAIL_THRESHOLD="${ALERTMANAGER_PROBE_FAIL_THRESHOLD:-2}"
_AM_MAX_RECONNECTS="${ALERTMANAGER_MAX_RECONNECTS:-5}"

_am_probe() {
  curl -fsS --connect-timeout 2 --max-time 5 "$1" -o /dev/null 2>&1
}

_am_wait_healthy() {
  local health_url="$1" i
  for i in $(seq 1 30); do
    if _am_probe "${health_url}" >/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# Merge everything recorded by earlier reconnects into this shell's view.
# A reconnect runs in a nested subshell and cannot assign to its caller's
# BASTION_PF_PIDS / ECS context, so the record file is the only channel — and
# both the next reconnect and the final cleanup must read it, or they target
# forwards that are already gone and leak the live ones.
_am_adopt_recorded() {
  local kind rest a b c
  [[ -n "${_AM_PID_FILE}" && -r "${_AM_PID_FILE}" ]] || return 0
  while read -r kind rest; do
    case "${kind}" in
      pids)
        # Replace, do not append: each attempt kills the previous forwards
        # before starting its own, so only the last batch is ever live.
        # Carrying retired PIDs forward would risk killing an unrelated
        # process that has since been handed a recycled PID.
        read -r -a BASTION_PF_PIDS <<<"${rest}"
        ;;
      task)
        # A reconnect had to relaunch the bastion. Adopt the replacement so
        # cleanup targets it, carrying its ownership so the "stop only tasks
        # this run launched" rule still holds. Tracked separately from the
        # forwards: a task outlives the PID batches pointing through it.
        read -r a b c <<<"${rest}"
        ecs_cluster="${a}"
        task_id="${b}"
        bastion_task_owned="${c}"
        ;;
    esac
  done <"${_AM_PID_FILE}"
  return 0
}

# Recycle the local SSM session and the bastion-side kubectl port-forward.
# Runs inside the keepalive subshell.
_am_reconnect() {
  local health_url="$1" cluster_id="$2" remote_port="$3" local_port="$4"

  # Nested subshell: bastion_run_task calls die (exit 1) on any AWS error,
  # which would otherwise take the keepalive down with it. Forwards it starts
  # are background jobs, so they outlive the subshell and are torn down by PID.
  (
    local prior_task
    # Pick up forwards from earlier reconnects; without this the cleanup below
    # kills only the long-dead original PIDs and strands the current ones —
    # including the SSM session still holding the local port, which would make
    # every later attempt fail to bind.
    _am_adopt_recorded
    prior_task="${task_id:-}"

    # Keep the bastion ECS task: only the forwards on either end are stale, and
    # the outermost shell still owns the task's lifecycle.
    bastion_task_owned=false
    bastion_port_forward_cleanup || true
    bastion_port_forward "${cluster_id}" monitoring monitoring-alertmanager 9093 \
      "${remote_port}" "${local_port}"

    # Record the new forwards before anything else can fail. If this cannot be
    # written we would lose track of them entirely, so tear them down and fail
    # the attempt rather than leak.
    {
      # Only when bastion_run_task had to relaunch: otherwise the outer shell's
      # existing context is already correct, and recording owned=false here
      # would stop it stopping a task it launched itself.
      if [[ "${task_id:-}" != "${prior_task}" ]]; then
        printf 'task %s %s %s\n' "${ecs_cluster}" "${task_id}" "${bastion_task_owned}"
      fi
      # One line per attempt: the reader takes the last batch as the live one.
      printf 'pids'
      printf ' %s' ${BASTION_PF_PIDS[@]+"${BASTION_PF_PIDS[@]}"}
      printf '\n'
    } >>"${_AM_PID_FILE}" || {
      echo "ERROR: cannot record Alertmanager forward PIDs in ${_AM_PID_FILE}" >&2
      bastion_task_owned=false
      bastion_port_forward_cleanup || true
      exit 1
    }
  ) || return 1

  _am_wait_healthy "${health_url}"
}

_am_keepalive() {
  local health_url="$1" cluster_id="$2" remote_port="$3" local_port="$4"
  local sleep_pid="" probe_err="" failures=0 reconnects=0
  trap - EXIT
  trap '
    if [[ -n "${sleep_pid}" ]]; then
      kill "${sleep_pid}" 2>/dev/null || true
      wait "${sleep_pid}" 2>/dev/null || true
    fi
    exit 0
  ' TERM

  while true; do
    sleep "${_AM_PROBE_INTERVAL}" &
    sleep_pid=$!
    wait "${sleep_pid}" || return
    sleep_pid=""

    if probe_err="$(_am_probe "${health_url}")"; then
      if ((failures > 0)); then
        echo "ALERTMANAGER_FORWARD_HEALTHY url=${health_url} (recovered after ${failures} failed probe(s))"
      fi
      failures=0
      continue
    fi

    failures=$((failures + 1))
    echo "WARNING: Alertmanager tunnel probe ${failures}/${_AM_FAIL_THRESHOLD} failed: ${probe_err}" >&2
    ((failures >= _AM_FAIL_THRESHOLD)) || continue

    if ((reconnects >= _AM_MAX_RECONNECTS)); then
      echo "ERROR: Alertmanager tunnel down, reconnect budget exhausted (${_AM_MAX_RECONNECTS}) — giving up" >&2
      return 1
    fi
    reconnects=$((reconnects + 1))

    echo "=== Alertmanager tunnel reconnect ${reconnects}/${_AM_MAX_RECONNECTS} ==="
    if _am_reconnect "${health_url}" "${cluster_id}" "${remote_port}" "${local_port}"; then
      echo "ALERTMANAGER_FORWARD_RECONNECTED url=${health_url%/-/healthy}"
    else
      echo "WARNING: Alertmanager tunnel reconnect ${reconnects} failed — retrying after the next probes" >&2
    fi
    # Either way, start counting afresh: on success the tunnel is live, on
    # failure the probe threshold acts as backoff before the next attempt.
    failures=0
  done
}

cleanup_alertmanager_forward() {
  # Idempotent: after-suites.sh stops the tunnel explicitly; the EXIT trap
  # (registered for early exits) then runs again — the guard prevents a
  # repeated remote port-forward kill.
  if [[ "${_AM_CLEANED}" == "true" ]]; then
    return 0
  fi
  _AM_CLEANED=true
  if [[ -n "${_AM_KEEPALIVE_PID}" ]]; then
    kill "${_AM_KEEPALIVE_PID}" 2>/dev/null || true
    wait "${_AM_KEEPALIVE_PID}" 2>/dev/null || true
    _AM_KEEPALIVE_PID=""
  fi
  # Forwards (and any replacement bastion task) created by a reconnect live in
  # the keepalive subshell, so they are absent from this shell's state.
  _am_adopt_recorded
  if [[ -n "${_AM_PID_FILE}" ]]; then
    rm -f "${_AM_PID_FILE}"
    _AM_PID_FILE=""
  fi
  if declare -F bastion_port_forward_cleanup >/dev/null 2>&1; then
    bastion_port_forward_cleanup
  fi
}

_register_am_cleanup_trap() {
  if [[ "${_AM_CLEANUP_REGISTERED}" == "true" ]]; then
    return 0
  fi
  local trap_output
  trap_output="$(trap -p EXIT 2>/dev/null || true)"
  if [[ -n "${trap_output}" ]]; then
    _AM_PRIOR_EXIT_TRAP="${trap_output#trap -- \'}"
    _AM_PRIOR_EXIT_TRAP="${_AM_PRIOR_EXIT_TRAP%\' EXIT}"
  fi
  trap '_am_run_exit_traps' EXIT
  _AM_CLEANUP_REGISTERED=true
}

_am_run_exit_traps() {
  cleanup_alertmanager_forward
  if [[ -n "${_AM_PRIOR_EXIT_TRAP}" ]]; then
    eval "${_AM_PRIOR_EXIT_TRAP}"
  fi
}

# Start bastion + SSM tunnel. Uses CLUSTER_PREFIX (eph-<hash>-) when cluster_id omitted.
start_alertmanager_forward() {
  # Reset the cleanup guard so a start → clean → start cycle works correctly.
  _AM_CLEANED=false
  local cluster_id="${1:-}"
  local local_port="${ALERTMANAGER_LOCAL_PORT:-9093}"
  local remote_port="${ALERTMANAGER_REMOTE_PORT:-9093}"
  local am_url="http://127.0.0.1:${local_port}"
  local health_url="${am_url}/-/healthy"

  if [[ -z "${cluster_id}" ]]; then
    [[ -n "${CLUSTER_PREFIX:-}" ]] || {
      echo "ERROR: CLUSTER_PREFIX required to derive ephemeral cluster id" >&2
      return 1
    }
    cluster_id="${CLUSTER_PREFIX}regional"
  fi

  local repo_root script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  repo_root="$(cd "${script_dir}/.." && pwd)"
  # shellcheck source=scripts/dev/env-common.sh
  source "${repo_root}/scripts/dev/env-common.sh"

  _register_am_cleanup_trap

  echo "=== Alertmanager forward: cluster_id=${cluster_id} ==="
  export REPO_ROOT="${repo_root}"
  if ! bastion_port_forward "${cluster_id}" monitoring monitoring-alertmanager 9093 "${remote_port}" "${local_port}"; then
    cleanup_alertmanager_forward
    return 1
  fi

  if _am_wait_healthy "${health_url}"; then
    # Required: the keepalive's reconnect has no other way to hand new forwards
    # back for teardown, so without it a reconnect would leak them.
    if ! _AM_PID_FILE="$(mktemp -t am-forward-pids.XXXXXX)"; then
      echo "ERROR: could not create Alertmanager forward record file" >&2
      _AM_PID_FILE=""
      cleanup_alertmanager_forward
      return 1
    fi
    # ECS Exec heartbeats do not send traffic through the separate SSM port
    # forward, so this probe is what keeps it alive — and what detects and
    # repairs it when the bastion-side forward dies.
    _am_keepalive "${health_url}" "${cluster_id}" "${remote_port}" "${local_port}" &
    _AM_KEEPALIVE_PID=$!
    export ALERTMANAGER_URL="${am_url}"
    export E2E_ALERTMANAGER_URL="${am_url}"
    echo "ALERTMANAGER_FORWARD_OK url=${ALERTMANAGER_URL}"
    return 0
  fi

  echo "ERROR: Alertmanager health check failed at ${am_url}" >&2
  cleanup_alertmanager_forward
  return 1
}
