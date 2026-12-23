#!/usr/bin/env python3
"""Validate real diagnostic output without printing process or app names."""

import argparse
import json
import math
from pathlib import Path


def finite_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def validate(samples, expected):
    assert len(samples) == expected, "Unexpected diagnostic sample count"
    for sample in samples:
        assert isinstance(sample, dict), "Snapshot must be an object"
        assert isinstance(sample.get("date"), str), "Missing timestamp"
        assert isinstance(sample.get("chip"), str), "Missing chip description"
        assert sample.get("thermalState") in {"Normal", "Warm", "High", "Critical", "Unknown"}
        assert sample.get("memoryPressure") in {"Normal", "Warning", "Critical", "Unavailable"}
        for key in ("cpuTemperature", "cpuPeak", "gpuTemperature", "batteryTemperature"):
            value = sample.get(key)
            assert value is None or (finite_number(value) and 10 <= value < 150), f"Invalid {key}"
        if sample.get("cpuTemperature") is None:
            assert "unavailable" in sample.get("notice", "").lower(), "Missing unavailable notice"
        gpu = sample.get("gpuUsage")
        assert gpu is None or (finite_number(gpu) and 0 <= gpu <= 100), "Invalid GPU usage"
        power = sample.get("systemPowerWatts")
        assert power is None or (finite_number(power) and 0.1 <= power < 500), "Invalid systemPowerWatts"
        clock = sample.get("cpuFrequencyGHz")
        assert clock is None or (finite_number(clock) and 0.1 <= clock <= 10), "Invalid cpuFrequencyGHz"
        fan = sample.get("fanRPM")
        assert fan is None or (finite_number(fan) and 0 <= fan <= 20000), "Invalid fan speed"
        fan_count = sample.get("fanCount")
        assert fan_count is None or (isinstance(fan_count, int) and not isinstance(fan_count, bool) and 0 <= fan_count <= 8), "Invalid fan count"
        for key in ("fanMinimum", "fanMaximum"):
            val = sample.get(key)
            assert val is None or (finite_number(val) and 0 <= val <= 20000), f"Invalid {key}"
        for key in ("sampleSeconds", "evidenceSeconds", "observedProcesses", "cpuCores"):
            assert finite_number(sample.get(key)) and sample[key] >= 0, f"Invalid {key}"
        for key in ("contributors", "treeContributors", "agents", "processes", "orphanedProcesses", "sensors"):
            assert isinstance(sample.get(key), list), f"Missing {key}"
        assert isinstance(sample.get("workloads"), dict), "Missing workloads"
        for workload in sample["workloads"].values():
            assert isinstance(workload.get("subsystems"), list), "Invalid subsystems"
            assert isinstance(workload.get("topHelpers"), list), "Invalid topHelpers"
            for helper in workload["topHelpers"]:
                assert "executablePath" not in helper, "Executable path leaked into workload helpers"
                assert "bsdBirth" not in helper, "Birth stamp leaked into workload helpers"
        for group_key in ("contributors", "treeContributors", "agents"):
            for contributor in sample[group_key]:
                assert "applicationPaths" not in contributor, "UI-only paths leaked into diagnostics"
                assert "executablePath" not in contributor, "Executable paths leaked into diagnostics"
                assert "rootPIDs" not in contributor, "Local root PIDs leaked into diagnostics"
                assert "bsdBirth" not in contributor, "Birth stamps leaked into diagnostics"
                for key in ("cpu", "averageCPU"):
                    assert finite_number(contributor.get(key)) and contributor[key] >= 0, f"Invalid {key}"
        for proc in sample["processes"] + sample["orphanedProcesses"]:
            assert "executablePath" not in proc, "Executable path leaked into process diagnostics"
            assert "bsdBirth" not in proc, "Kernel birth stamp leaked into process diagnostics"
        memory = sample.get("memory")
        assert isinstance(memory, dict), "Missing memory"
        for key in ("physicalBytes", "swapUsedBytes", "swapTotalBytes", "compressedBytes"):
            val = memory.get(key)
            assert val is None or (isinstance(val, int) and not isinstance(val, bool) and val >= 0), f"Invalid memory {key}"
        leaders = sample.get("memoryLeaders")
        assert isinstance(leaders, list) and len(leaders) <= 8, "Invalid memoryLeaders"
        for leader in leaders:
            assert isinstance(leader.get("name"), str) and leader["name"], "Invalid memory leader name"
            assert finite_number(leader.get("memoryMB")) and leader["memoryMB"] > 0, "Invalid memory leader size"
            assert isinstance(leader.get("processCount"), int) and leader["processCount"] >= 1, "Invalid memory leader count"
            assert "executablePath" not in leader and "applicationPaths" not in leader, "Paths leaked into memory leaders"
        for sensor in sample["sensors"]:
            assert finite_number(sensor.get("value")) and 10 <= sensor["value"] < 150, "Invalid sensor"
    print(f"Passed {expected} live diagnostic snapshots. Missing hardware readings are allowed.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--samples", type=int, default=2)
    args = parser.parse_args()
    samples = [json.loads(line) for line in args.path.read_text().splitlines() if line.strip()]
    validate(samples, args.samples)


if __name__ == "__main__":
    main()
