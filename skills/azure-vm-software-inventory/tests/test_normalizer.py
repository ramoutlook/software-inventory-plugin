#!/usr/bin/env python3

import csv
import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NORMALIZER = ROOT / "scripts" / "normalize-inventory.py"


def write_csv(path: Path, rows: list[dict[str, str]]) -> None:
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)


def main() -> int:
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        raw = root / "raw"
        out = root / "out"
        raw.mkdir()
        vm_csv = root / "vms.csv"
        base = {
            "Environment": "Prod",
            "EnvironmentBasis": "TCNP/TCNU naming prefix",
            "EnvironmentConflict": "false",
            "Subscription": "Prod Sub",
            "SubscriptionId": "11111111-1111-1111-1111-111111111111",
            "ResourceGroup": "rg-prod",
            "HostName": "",
            "PrivateIP": "10.0.0.4",
            "OSType": "Linux",
            "OSName": "rhel",
            "PowerState": "VM running",
            "Location": "centralindia",
            "ApplicationName": "Test",
            "ApplicationOwner": "Owner",
            "TDABOwner": "TDAB",
            "Role": "App",
        }
        rows = []
        names = ("vm-complete", "vm-partial", "vm-failed", "vm-offline", "vm-appliance", "vm-mismatch")
        for name in names:
            row = dict(base)
            row["VMResourceName"] = name
            row["HostName"] = name
            row["ResourceId"] = f"/subscriptions/{base['SubscriptionId']}/resourceGroups/rg-prod/providers/Microsoft.Compute/virtualMachines/{name}"
            rows.append(row)
        duplicate = dict(rows[0])
        duplicate["PrivateIP"] = "10.0.0.5"
        rows.append(duplicate)
        rows[3]["PowerState"] = "VM deallocated"
        rows[4]["OSName"] = "FortiOS"
        rows[4]["EnvironmentConflict"] = "true"
        write_csv(vm_csv, rows)

        prefix = f"{base['SubscriptionId']}__rg-prod__"
        complete_resource_id = rows[0]["ResourceId"]
        (raw / f"{prefix}vm-complete.txt").write_text(
            f"SI\tsoftware\tExample\t1.2.3\tVendor\tx86_64\tInstalled\trpm\t\t\t\t\t{complete_resource_id}\n"
            f"SI\toperating-system\tRHEL\t9.8\tRed Hat\tx86_64\tActive\t/etc/os-release\t\t\t\t\t{complete_resource_id}\n"
            "SI_END\t1\n",
            encoding="utf-8",
        )
        (raw / f"{prefix}vm-complete.status.json").write_text(json.dumps({
            "resourceId": complete_resource_id,
            "status": "Succeeded", "completedUtc": "2026-12-16T10:00:00Z", "exitCode": 0
        }), encoding="utf-8")
        (raw / f"{prefix}vm-partial.txt").write_text(
            f"SI\truntime\tJava\t21\t\t\tInstalled\tjava -version\t\t\t\t\t{rows[1]['ResourceId']}\n",
            encoding="utf-8",
        )
        (raw / f"{prefix}vm-failed.status.json").write_text(json.dumps({
            "resourceId": rows[2]["ResourceId"],
            "status": "AccessDenied", "message": "Run Command permission denied", "exitCode": 1
        }), encoding="utf-8")
        (raw / f"{prefix}vm-mismatch.txt").write_text(
            "SI\tsoftware\tWrongHostProduct\t1.0\tVendor\tx86_64\tInstalled\trpm\t\t\t\t\t/subscriptions/wrong/resourceGroups/wrong/providers/Microsoft.Compute/virtualMachines/wrong\nSI_END\t1\n",
            encoding="utf-8",
        )

        subprocess.run([
            sys.executable, str(NORMALIZER), "--vm-csv", str(vm_csv),
            "--raw-dir", str(raw), "--out-dir", str(out),
        ], check=True, capture_output=True, text=True)

        summary = json.loads((out / "summary.json").read_text(encoding="utf-8"))
        assert summary["uniqueMachines"] == 6
        assert summary["statusCounts"] == {
            "Collected": 1,
            "Failed": 2,
            "Offline": 1,
            "Partial": 1,
            "PotentiallyUnsupported": 1,
        }
        inventory = list(csv.DictReader((out / "software-inventory.csv").open(encoding="utf-8-sig")))
        complete = next(row for row in inventory if row["VMResourceName"] == "vm-complete")
        assert complete["CollectionTimeUtc"] == "2026-12-16T10:00:00Z"
        assert complete["PrivateIP"] == "10.0.0.4, 10.0.0.5"
        assert complete["ResourceId"] == complete_resource_id
        coverage = list(csv.DictReader((out / "machine-coverage.csv").open(encoding="utf-8-sig")))
        appliance = next(row for row in coverage if row["VMResourceName"] == "vm-appliance")
        mismatch = next(row for row in coverage if row["VMResourceName"] == "vm-mismatch")
        assert appliance["EnvironmentConflict"] == "true"
        assert mismatch["CollectionStatus"] == "Failed"
        assert "ResourceId" in mismatch["CollectionMessage"]
        assert not any(row["Name"] == "WrongHostProduct" for row in inventory)

        loader_lines = (out / "software-inventory.jsonl").read_text(encoding="utf-8").splitlines()
        assert len(loader_lines) == 1
        loader = json.loads(loader_lines[0])
        assert loader["schemaVersion"] == "azure-vm-software-inventory/1.0"
        assert loader["resourceId"] == complete_resource_id
        assert loader["hostname"] == "vm-complete"
        assert loader["privateIps"] == ["10.0.0.4", "10.0.0.5"]
        assert loader["ipAddresses"] == loader["privateIps"]
        assert loader["collection"]["status"] == "Collected"
        assert loader["software"][0]["name"] == "Example"
        assert loader["software"][0]["resourceId"] == complete_resource_id
        assert loader["other"][0]["category"] == "operating-system"
        assert not any(json.loads(line)["hostname"] == "vm-partial" for line in loader_lines)
        assert summary["loaderMachineRecords"] == 1
        assert summary["loaderExcludedMachines"] == 5
        assert summary["loaderReady"] is True
        assert Path(summary["loaderJsonl"]).suffix == ".jsonl"

        invalid = subprocess.run([
            sys.executable, str(NORMALIZER), "--vm-csv", str(vm_csv),
            "--raw-dir", str(raw), "--out-dir", str(out),
            "--loader-jsonl", str(out / "invalid.txt"),
        ], capture_output=True, text=True)
        assert invalid.returncode != 0
        assert "must end in .jsonl or .ndjson" in invalid.stderr

        collision_csv = root / "collisions.csv"
        collision_rows = []
        for resource_group, vm_name in (("rg__part", "vm"), ("rg", "part__vm")):
            row = dict(base)
            row["ResourceGroup"] = resource_group
            row["VMResourceName"] = vm_name
            row["HostName"] = vm_name
            row["ResourceId"] = (
                f"/subscriptions/{base['SubscriptionId']}/resourceGroups/{resource_group}"
                f"/providers/Microsoft.Compute/virtualMachines/{vm_name}"
            )
            collision_rows.append(row)
        write_csv(collision_csv, collision_rows)
        collision = subprocess.run([
            sys.executable, str(NORMALIZER), "--vm-csv", str(collision_csv),
            "--raw-dir", str(raw), "--out-dir", str(out),
        ], capture_output=True, text=True)
        assert collision.returncode != 0
        assert "ambiguous raw filename key" in collision.stderr
        print("normalizer-tests-ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
