#!/usr/bin/env python3
"""Join Azure VM inventory CSV rows to SI collector output files."""

from __future__ import annotations

import argparse
import csv
import json
import re
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path

FIELD_ALIASES = {
    "Environment": ["Environment"],
    "EnvironmentBasis": ["EnvironmentBasis", "Environment basis"],
    "EnvironmentConflict": ["EnvironmentConflict", "Environment conflict"],
    "Subscription": ["Subscription", "SubscriptionName"],
    "SubscriptionId": ["SubscriptionId", "Subscription ID"],
    "ResourceGroup": ["ResourceGroup", "Resource group"],
    "VMResourceName": ["VMResourceName", "Azure resource name"],
    "HostName": ["HostName", "Host name"],
    "PrivateIP": ["PrivateIP", "Internal IP"],
    "OSType": ["OSType", "OS type"],
    "OSName": ["OSName", "OS name"],
    "PowerState": ["PowerState", "Power state"],
    "Location": ["Location", "Region"],
    "ApplicationName": ["ApplicationName", "Application name"],
    "ApplicationOwner": ["ApplicationOwner", "Application owner"],
    "TDABOwner": ["TDABOwner", "TDAB owner"],
    "Role": ["Role", "Role tag"],
    "ResourceId": ["ResourceId", "Resource ID"],
}

MACHINE_COLUMNS = [
    "CollectionTimeUtc", "CollectionStatus", "CollectionMessage", "Environment",
    "EnvironmentBasis", "EnvironmentConflict", "Subscription", "SubscriptionId",
    "ResourceGroup", "VMResourceName", "HostName", "PrivateIP", "OSType", "OSName",
    "PowerState", "Location", "ApplicationName", "ApplicationOwner", "TDABOwner", "Role",
    "ResourceId",
]

INVENTORY_COLUMNS = [
    "CollectionTimeUtc", "Environment", "EnvironmentBasis", "EnvironmentConflict",
    "Subscription", "SubscriptionId", "ResourceGroup", "VMResourceName", "HostName",
    "PrivateIP", "OSType", "OSName", "ApplicationName", "ApplicationOwner", "TDABOwner",
    "Role", "Category", "Name", "Version", "Vendor", "Architecture", "State", "Evidence",
    "Path", "Port", "Protocol", "Details", "ResourceId",
]

SI_COLUMNS = [
    "Marker", "Category", "Name", "Version", "Vendor", "Architecture", "State",
    "Evidence", "Path", "Port", "Protocol", "Details", "CollectorResourceId",
]

APPLIANCE_NAMES = ("fortios", "freebsd", "flatcar", "gaia")


def first(row: dict[str, str], aliases: list[str]) -> str:
    for alias in aliases:
        value = row.get(alias)
        if value is not None and value.strip():
            return value.strip()
    return ""


def canonicalize(row: dict[str, str]) -> dict[str, str]:
    return {name: first(row, aliases) for name, aliases in FIELD_ALIASES.items()}


def subscription_id_from_resource_id(resource_id: str) -> str:
    match = re.search(r"/subscriptions/([^/]+)", resource_id, re.I)
    return match.group(1) if match else ""


def load_machines(path: Path) -> list[dict[str, str]]:
    grouped: dict[str, dict[str, str]] = {}
    ips: dict[str, set[str]] = defaultdict(set)
    with path.open(newline="", encoding="utf-8-sig") as handle:
        for source in csv.DictReader(handle):
            row = canonicalize(source)
            rid = row["ResourceId"].lower()
            if not rid:
                continue
            if not row["SubscriptionId"]:
                row["SubscriptionId"] = subscription_id_from_resource_id(row["ResourceId"])
            grouped.setdefault(rid, row)
            for value in row["PrivateIP"].split(","):
                if value.strip():
                    ips[rid].add(value.strip())
    for rid, row in grouped.items():
        row["PrivateIP"] = ", ".join(sorted(ips[rid]))
    return list(grouped.values())


def file_key(machine: dict[str, str]) -> str:
    return "__".join([
        machine["SubscriptionId"], machine["ResourceGroup"], machine["VMResourceName"]
    ]).lower()


def parse_raw(path: Path) -> tuple[list[dict[str, str]], bool]:
    records: list[dict[str, str]] = []
    complete = False
    with path.open(encoding="utf-8", errors="replace") as handle:
        for raw_line in handle:
            if "SI_END\t1" in raw_line:
                complete = True
                continue
            marker = raw_line.find("SI\t")
            if marker < 0:
                continue
            values = raw_line[marker:].rstrip("\r\n").split("\t")
            values += [""] * (len(SI_COLUMNS) - len(values))
            record = dict(zip(SI_COLUMNS, values[: len(SI_COLUMNS)]))
            if record["Marker"] == "SI":
                records.append(record)
    return records, complete


def load_status(raw_dir: Path, key: str) -> dict[str, object]:
    path = raw_dir / f"{key}.status.json"
    if not path.exists():
        return {}
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {"status": "Failed", "message": "Invalid execution status sidecar"}


def write_csv(path: Path, columns: list[str], rows: list[dict[str, str]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8-sig") as handle:
        writer = csv.DictWriter(handle, fieldnames=columns, extrasaction="ignore")
        writer.writeheader()
        writer.writerows(rows)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--vm-csv", required=True, type=Path)
    parser.add_argument("--raw-dir", required=True, type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    args = parser.parse_args()

    machines = load_machines(args.vm_csv)
    machine_by_key = {file_key(machine): machine for machine in machines}
    collected: dict[str, int] = defaultdict(int)
    completed: dict[str, bool] = defaultdict(bool)
    resource_id_mismatch: set[str] = set()
    raw_seen: set[str] = set()
    statuses = {key: load_status(args.raw_dir, key) for key in machine_by_key}
    inventory_rows: list[dict[str, str]] = []
    now = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")

    for raw_path in sorted(args.raw_dir.glob("*.txt")):
        key = raw_path.stem.lower()
        machine = machine_by_key.get(key)
        if not machine:
            continue
        raw_seen.add(key)
        records, complete = parse_raw(raw_path)
        completed[key] = complete
        execution = statuses[key]
        execution_status = str(execution.get("status", "")).lower()
        record_time = str(execution.get("completedUtc") or now)
        expected_resource_id = machine["ResourceId"].lower()
        sidecar_resource_id = str(execution.get("resourceId", "")).lower()
        if execution and sidecar_resource_id != expected_resource_id:
            resource_id_mismatch.add(key)
        if any(record.get("CollectorResourceId", "").lower() != expected_resource_id for record in records):
            resource_id_mismatch.add(key)

        publish_records = (
            key not in resource_id_mismatch
            and execution_status not in {"failed", "timeout", "accessdenied"}
        )
        if not publish_records:
            continue
        for record in records:
            collected[key] += 1
            inventory_rows.append({
                **{column: machine.get(column, "") for column in INVENTORY_COLUMNS},
                **{column: record.get(column, "") for column in SI_COLUMNS if column != "Marker"},
                "CollectionTimeUtc": record_time,
                "ResourceId": machine["ResourceId"],
            })

    coverage_rows: list[dict[str, str]] = []
    for machine in machines:
        key = file_key(machine)
        power = machine["PowerState"].lower()
        os_name = machine["OSName"].lower()
        execution = statuses[key]
        execution_status = str(execution.get("status", "")).lower()
        execution_message = str(execution.get("message", "")).strip()
        truncated = execution.get("truncated") is True
        if key in resource_id_mismatch:
            status = "Failed"
            message = "Collector or sidecar ResourceId does not match the Azure inventory"
        elif execution_status in {"failed", "timeout", "accessdenied"}:
            status = "Failed"
            message = execution_message or f"Execution status: {execution_status}"
        elif truncated:
            status = "Partial"
            message = execution_message or "Execution metadata reports truncated output"
        elif key in raw_seen and collected[key] and completed[key]:
            status = "Collected"
            message = f"{collected[key]} inventory records; completion marker verified"
        elif key in raw_seen or execution_status == "succeeded":
            status = "Partial"
            message = execution_message or "Collector output was empty or missing its completion marker"
        elif power and not any(token in power for token in ("running", "vm running")):
            status = "Offline"
            message = "Guest collection skipped because the VM was not running"
        elif any(token in os_name for token in APPLIANCE_NAMES):
            status = "PotentiallyUnsupported"
            message = "Vendor appliance or nonstandard guest requires collector validation"
        else:
            status = "NotCollected"
            message = execution_message or "No matching collector output or execution status"
        coverage_rows.append({
            **machine,
            "CollectionTimeUtc": str(execution.get("completedUtc") or now),
            "CollectionStatus": status,
            "CollectionMessage": message,
        })

    write_csv(args.out_dir / "machine-coverage.csv", MACHINE_COLUMNS, coverage_rows)
    write_csv(args.out_dir / "software-inventory.csv", INVENTORY_COLUMNS, inventory_rows)

    known_keys = set(machine_by_key)
    raw_keys = {path.stem.lower() for path in args.raw_dir.glob("*.txt")}
    status_keys = {path.name[:-12].lower() for path in args.raw_dir.glob("*.status.json")}
    summary = {
        "collectionTimeUtc": now,
        "uniqueMachines": len(machines),
        "inventoryRecords": len(inventory_rows),
        "unmatchedRawFiles": sorted(raw_keys - known_keys),
        "unmatchedStatusFiles": sorted(status_keys - known_keys),
        "statusCounts": dict(sorted(
            ((status, sum(row["CollectionStatus"] == status for row in coverage_rows))
             for status in {row["CollectionStatus"] for row in coverage_rows}),
            key=lambda item: item[0],
        )),
    }
    (args.out_dir / "summary.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
