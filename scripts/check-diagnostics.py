#!/usr/bin/env python3
"""Validate real diagnostic output without printing process or app names."""

import argparse
import json
import math
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(f"Diagnostic check failed: {message}")


def finite_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def non_bool_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def validate(samples, expected):
    require(expected >= 1, "Expected sample count must be at least 1")
    require(len(samples) == expected, "Unexpected diagnostic sample count")
    for sample in samples:
        require(isinstance(sample, dict), "Snapshot must be an object")
        require(isinstance(sample.get("date"), str) and sample["date"].strip(), "Missing timestamp")
        require(isinstance(sample.get("chip"), str) and sample["chip"].strip(), "Missing chip description")
        require(sample.get("thermalState") in {"Normal", "Warm", "High", "Critical", "Unknown"}, "Invalid thermalState")
        require(sample.get("memoryPressure") in {"Normal", "Warning", "Critical", "Unavailable"}, "Invalid memoryPressure")
        for key in ("cpuTemperature", "cpuPeak", "gpuTemperature", "batteryTemperature"):
            value = sample.get(key)
            require(value is None or (finite_number(value) and 10 <= value < 150), f"Invalid {key}")
        if sample.get("cpuTemperature") is None:
            notice = sample.get("notice")
            require(isinstance(notice, str) and "unavailable" in notice.lower(), "Missing unavailable notice")
        gpu = sample.get("gpuUsage")
        require(gpu is None or (finite_number(gpu) and 0 <= gpu <= 100), "Invalid GPU usage")
        power = sample.get("systemPowerWatts")
        require(power is None or (finite_number(power) and 0.1 <= power < 500), "Invalid systemPowerWatts")
        clock = sample.get("cpuFrequencyGHz")
        require(clock is None or (finite_number(clock) and 0.1 <= clock <= 10), "Invalid cpuFrequencyGHz")
        fan = sample.get("fanRPM")
        require(fan is None or (finite_number(fan) and 0 <= fan <= 20000), "Invalid fan speed")
        fan_count = sample.get("fanCount")
        require(fan_count is None or (non_bool_int(fan_count) and 0 <= fan_count <= 8), "Invalid fan count")
        for key in ("fanMinimum", "fanMaximum"):
            val = sample.get(key)
            require(val is None or (finite_number(val) and 0 <= val <= 20000), f"Invalid {key}")
        for key in ("sampleSeconds", "evidenceSeconds"):
            require(finite_number(sample.get(key)) and sample[key] >= 0, f"Invalid {key}")
        for key in ("observedProcesses", "cpuCores"):
            require(non_bool_int(sample.get(key)) and sample[key] >= 0, f"Invalid {key}")
        for key in ("contributors", "treeContributors", "agents", "processes", "orphanedProcesses", "sensors"):
            require(isinstance(sample.get(key), list), f"Missing {key}")
        require(isinstance(sample.get("workloads"), dict), "Missing workloads")
        for workload in sample["workloads"].values():
            require(isinstance(workload, dict), "Invalid workload entry")
            require(isinstance(workload.get("subsystems"), list), "Invalid subsystems")
            require(isinstance(workload.get("topHelpers"), list), "Invalid topHelpers")
            for helper in workload["topHelpers"]:
                require(isinstance(helper, dict), "Invalid workload helper entry")
                require("executablePath" not in helper, "Executable path leaked into workload helpers")
                require("bsdBirth" not in helper, "Birth stamp leaked into workload helpers")
        for group_key in ("contributors", "treeContributors", "agents"):
            for contributor in sample[group_key]:
                require(isinstance(contributor, dict), f"Invalid {group_key} entry")
                require("applicationPaths" not in contributor, "UI-only paths leaked into diagnostics")
                require("executablePath" not in contributor, "Executable paths leaked into diagnostics")
                require("rootPIDs" not in contributor, "Local root PIDs leaked into diagnostics")
                require("bsdBirth" not in contributor, "Birth stamps leaked into diagnostics")
                for key in ("cpu", "averageCPU"):
                    require(finite_number(contributor.get(key)) and contributor[key] >= 0, f"Invalid {key}")
        for proc in sample["processes"] + sample["orphanedProcesses"]:
            require(isinstance(proc, dict), "Invalid process entry")
            require("executablePath" not in proc, "Executable path leaked into process diagnostics")
            require("bsdBirth" not in proc, "Kernel birth stamp leaked into process diagnostics")
        memory = sample.get("memory")
        require(isinstance(memory, dict), "Missing memory")
        for key in ("physicalBytes", "swapUsedBytes", "swapTotalBytes", "compressedBytes"):
            val = memory.get(key)
            require(val is None or (non_bool_int(val) and val >= 0), f"Invalid memory {key}")
        leaders = sample.get("memoryLeaders")
        require(isinstance(leaders, list) and len(leaders) <= 8, "Invalid memoryLeaders")
        for leader in leaders:
            require(isinstance(leader, dict), "Invalid memory leader entry")
            require(isinstance(leader.get("name"), str) and leader["name"], "Invalid memory leader name")
            require(finite_number(leader.get("memoryMB")) and leader["memoryMB"] > 0, "Invalid memory leader size")
            require(non_bool_int(leader.get("processCount")) and leader["processCount"] >= 1, "Invalid memory leader count")
            require("executablePath" not in leader and "applicationPaths" not in leader, "Paths leaked into memory leaders")
        for sensor in sample["sensors"]:
            require(isinstance(sensor, dict), "Invalid sensor entry")
            require(finite_number(sensor.get("value")) and 10 <= sensor["value"] < 150, "Invalid sensor")
    print(f"Passed {expected} live diagnostic snapshots. Missing hardware readings are allowed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--samples", type=int, default=2)
    args = parser.parse_args()
    samples = []
    for line_no, line in enumerate(args.path.read_text(encoding="utf-8").splitlines(), start=1):
        if not line.strip():
            continue
        try:
            samples.append(json.loads(line))
        except json.JSONDecodeError:
            raise SystemExit(f"Diagnostic check failed: invalid JSON on line {line_no}")
    validate(samples, args.samples)


if __name__ == "__main__":
    main()
