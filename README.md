# Azure VM software inventory plugin

This plugin adds the `azure-vm-software-inventory` skill. It discovers Azure VMs with Azure Resource Graph and creates a zero-day-response inventory for Windows and Linux.

## Install

1. Commit this folder to a GitHub repository.
2. In the agent portal, open **Builder > Plugins > Install from URL**.
3. Enter the repository URL and, if applicable, this folder's path in the repository.
4. Install and verify the skill under **Builder > Skill builder**.

The skill is read-only inside guest operating systems, but Azure VM Run Command is a control-plane action and must pass the agent's normal approval policy.

## Included files

- `skills/azure-vm-software-inventory/SKILL.md`: workflow and safety policy.
- `queries/discover-vms.kql`: authoritative Azure VM discovery query.
- `queries/defender-zero-day.kql`: Defender Advanced Hunting examples.
- `scripts/collect-windows.ps1`: Windows collector.
- `scripts/collect-linux.sh`: Linux collector.
- `scripts/normalize-inventory.py`: joins collector output to the VM inventory CSV and emits loader-ready JSONL.
- `schemas/software-inventory-columns.json`: normalized report columns.
- `tests/test_normalizer.py`: deterministic normalization, failure-state and JSONL contract tests.

Collected machine records are uploaded with managed-identity authentication to the approved `taliccloudopsstorage/sre-inventory` container. The loader result is checked under `inventory/loads/<input-file-name>.result.json`; upload success alone is not ingestion success.

The package is structurally validated locally. Final plugin discovery and installation validation occurs after this folder is committed to a GitHub repository and installed on a test agent.
