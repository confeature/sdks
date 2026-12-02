#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail

integration=$(cd "$(dirname "$0")" && pwd)
readonly ios_version=27.2
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode_${ios_version}.app/Contents/Developer}"
readonly ios_runtime="com.apple.CoreSimulator.SimRuntime.iOS-${ios_version//./-}"
readonly boot_timeout_seconds=180
# Every new simctl process initializes a CoreSimulator service context. Its
# device-profile scan can still be in progress after bootstatus reports
# Finished. Give it time to complete before replacing the booted device.
readonly probe_timeout_seconds=180

if [[ "$#" != 0 ]]; then
  printf 'Usage: %s\n' "$0" >&2
  exit 64
fi

xcodebuild -version | grep -Fx "Xcode $ios_version"
[[ "$(uname -m)" == arm64 ]]
if core_simulator_version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' \
  /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Info.plist 2>/dev/null); then
  printf 'Installed CoreSimulator: %s\n' "$core_simulator_version"
fi

simctl() {
  local seconds=$1
  shift
  printf 'iOS simulator: %s (timeout %ss)\n' "$1" "$seconds" >&2
  # JavaScript receives the shell arguments through argv.
  # shellcheck disable=SC2016
  node --input-type=module -e '
    import { spawn } from "node:child_process";

    const [seconds, action, ...args] = process.argv.slice(1);
    const child = spawn("xcrun", ["simctl", action, ...args], {
      detached: true,
      stdio: ["ignore", "pipe", "inherit"],
    });
    child.stdout.pipe(process.stdout, { end: false });
    let timedOut = false;
    let interrupted;

    function stop() {
      if (child.pid === undefined) return;
      try {
        // Only the process group created for this particular simctl command.
        process.kill(-child.pid, "SIGKILL");
      } catch (error) {
        if (error.code !== "ESRCH") console.error(error.message);
      }
      child.stdout.destroy();
    }

    const timer = setTimeout(() => {
      timedOut = true;
      console.error(`simctl ${action} did not finish within ${seconds}s`);
      stop();
    }, Number(seconds) * 1000);
    for (const [signal, status] of [["SIGINT", 130], ["SIGTERM", 143]]) {
      process.once(signal, () => {
        interrupted = status;
        stop();
      });
    }

    child.on("error", (error) => console.error(`simctl ${action} failed: ${error.message}`));
    child.on("close", (code, signal) => {
      clearTimeout(timer);
      if (interrupted !== undefined) {
        process.exitCode = interrupted;
      } else if (timedOut) {
        process.exitCode = 124;
      } else if (signal || code === null || code < 0 || code === 124) {
        console.error(`simctl ${action} exited with ${signal ?? code}`);
        process.exitCode = 1;
      } else {
        process.exitCode = code;
      }
    });
  ' "$seconds" "$@"
}

runtime_available() {
  local listing status
  # CoreSimulator can take time to mount its runtimes (runner-images#15247).
  listing=$(simctl 240 list runtimes --json) || {
    status=$?
    [[ "$status" == 124 ]] || return "$status"
    printf '%s\n' 'Retrying simulator discovery after a timeout.' >&2
    listing=$(simctl 120 list runtimes --json) || return "$?"
  }
  node --input-type=module -e '
    import { readFileSync } from "node:fs";
    const { runtimes } = JSON.parse(readFileSync(0, "utf8"));
    if (!Array.isArray(runtimes) || runtimes.some((runtime) =>
      typeof runtime?.identifier !== "string" || typeof runtime.isAvailable !== "boolean"))
      throw new Error("Invalid simulator runtime listing");
    console.log(runtimes.some((runtime) =>
      runtime.identifier === process.argv[1] && runtime.isAvailable));
  ' "$ios_runtime" <<< "$listing"
}

available=$(runtime_available)
if [[ "$available" != true ]]; then
  printf 'Required simulator runtime %s is unavailable.\n' "$ios_runtime" >&2
  exit 1
fi

device=
pending_retirement=
create_device() {
  device=$(simctl 120 create 'Confeature Kotlin OpenFeature' \
    com.apple.CoreSimulator.SimDeviceType.iPhone-17 "$ios_runtime")
}

wait_for_launchd() {
  local manager probe_started
  # Let CoreSimulator wait for boot and report migration progress. Probing
  # spawn during boot hid the stage at which GitHub's runner stopped responding.
  simctl "$boot_timeout_seconds" bootstatus "$device" -b -d || return "$?"
  # Kotlin/Native still needs spawn to work after bootstatus completes.
  probe_started=$SECONDS
  manager=$(simctl "$probe_timeout_seconds" spawn "$device" launchctl managerpid) || return "$?"
  if [[ ! "$manager" =~ ^[1-9][0-9]*$ ]]; then
    printf '%s\n' 'The simulator returned an invalid launchd PID.' >&2
    return 1
  fi
  printf 'iOS simulator %s is accepting processes (spawn took %ss).\n' \
    "$device" "$((SECONDS - probe_started))" >&2
}

retire_device() {
  local retiring=$1 shutdown_status=0 delete_status=0
  # The device may already be stopped. Deletion still has to succeed.
  simctl 30 shutdown "$retiring" || shutdown_status=$?
  simctl 30 delete "$retiring" || delete_status=$?
  if [[ "$shutdown_status" == 130 || "$shutdown_status" == 143 ]]; then
    return "$shutdown_status"
  fi
  return "$delete_status"
}

cleanup() {
  local status=$?
  if [[ -n "$device" ]] && ! retire_device "$device" && [[ "$status" == 0 ]]; then
    status=1
  fi
  if [[ -n "$pending_retirement" ]] && ! retire_device "$pending_retirement" && [[ "$status" == 0 ]]; then
    status=1
  fi
  return "$status"
}
trap cleanup EXIT
create_device
wait_for_launchd || {
  status=$?
  [[ "$status" == 124 ]] || exit "$status"
  printf '%s\n' 'Retrying simulator readiness with a fresh device after a timeout.' >&2
  retiring=$device
  device=
  retire_device "$retiring" || {
    status=$?
    [[ "$status" == 124 ]] || exit "$status"
    printf 'Retirement of simulator %s timed out. Retrying cleanup after the replacement attempt.\n' \
      "$retiring" >&2
    pending_retirement=$retiring
  }
  create_device
  wait_for_launchd || {
    status=$?
    if [[ "$status" == 124 ]]; then
      # Capture CoreSimulator's reported state without extending the retry.
      simctl 10 list devices "$device" >&2 || true
    fi
    exit "$status"
  }
}
export CONFEATURE_KOTLIN_SIMULATOR="$device"
node "$integration/run-fixture.mjs" apple
if [[ -n "${GITHUB_ENV:-}" ]]; then
  printf 'DEVELOPER_DIR=%s\n' "$DEVELOPER_DIR" >> "$GITHUB_ENV"
fi
