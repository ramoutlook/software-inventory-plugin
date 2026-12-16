---
name: azure-vm-software-inventory
description: Build an estate-wide Azure VM software inventory for zero-day and CVE response. Discovers VMs with the agreed Resource Graph query, excludes Databricks-managed VMs, collects Windows and Linux software, .NET, IIS and other web servers, Java, OpenSSL, services, listeners, patches and containers, then reports coverage by subscription, resource group, owner and private IP.
---

# Azure VM software inventory

## Use this skill when

Use this skill for requests such as:

- Inventory installed software across Azure VMs.
- Find every server that has a named product, runtime or version.
- Assess estate exposure to a zero-day or CVE.
- Find .NET Framework, .NET runtime/SDK, IIS, IBM HTTP Server, Apache, nginx, Java, OpenSSL, Python, Node.js, PHP, Docker or Podman versions.
- Produce coverage by subscription, resource group, private IP, application and owner.

This is a vulnerability-response inventory, not only an Add/Remove Programs or package-manager export.

## Mandatory source order

1. Search organizational knowledge for ownership, environment and inventory conventions.
2. Use a user-supplied VM inventory when the user explicitly identifies it as current. Record that it is a point-in-time snapshot.
3. Otherwise run [queries/discover-vms.kql](queries/discover-vms.kql) with Azure Resource Graph across every readable subscription.
4. If Defender XDR is connected, query its software and vulnerability inventory. Treat Defender as vulnerability-aware evidence, not proof that every Azure VM is onboarded.
5. Use guest collection for missing detail and uncovered machines.

Never infer that extension presence means Defender or monitoring data is healthy. Verify device last-seen and inventory records when that data source is available.

## Discovery and normalization

Use the supplied Resource Graph query without weakening its Databricks exclusions or environment convention.

After the query:

- Group rows by lowercase `ResourceId` because multiple NICs and IP configurations can produce several rows.
- Preserve all unique private IPs as a comma-separated list.
- Keep subscription ID and subscription display name.
- Keep machines whose environment is `Unknown` or conflicted; report them separately rather than dropping them.
- Classify a VM as online only from current instance state (`PowerState/running` or `VM running`). If the supplied CSV has no power-state column, refresh state before guest collection.
- Do not start stopped or deallocated VMs for inventory unless the user explicitly requests it.

## Collector eligibility

| Guest type | Action |
|---|---|
| Windows Server with ready Azure VM Guest Agent | Run the Windows collector. |
| RHEL, Oracle Linux, Ubuntu, Debian, SLES or another conventional Linux guest with a ready agent | Run the Linux collector. |
| FreeBSD, FortiOS, Flatcar, Gaia and vendor appliances | Attempt collection only when the vendor supports Azure Run Command and the user approves it. Otherwise report `Unsupported guest collector`; never report `No software`. |
| Agent not ready, access denied, timeout or command failure | Record the exact collection gap and continue. |
| Stopped/deallocated | Record `Offline`; do not start it automatically. |

## Safety requirements

- Guest collectors are inspection-only. They must not install packages, repair MSI products, change services, modify files, restart workloads or alter configuration.
- Never use `Win32_Product`; it can trigger MSI consistency checks.
- Azure VM Run Command is a control-plane action even when its guest script is read-only. Use the normal approval path and state the selected machines and batch size.
- Pilot one Windows and one Linux VM before an estate run.
- Default to batches of five VMs and stop the batch if more than 20 percent fail for the same reason.
- Retry a failed VM at most once and only after changing the diagnostic approach.
- Use an existing approved storage location for full outputs. Do not create storage, generate account-key SAS tokens, install agents or change RBAC without an explicit request.
- Treat owner names, private IPs and software paths as internal operational data.

## Collection levels

### Level 1: Defender inventory

When Defender XDR Advanced Hunting is available, use [queries/defender-zero-day.kql](queries/defender-zero-day.kql). Confirm coverage by reconciling Azure `ResourceId`/hostname/FQDN with Defender `DeviceInfo`, last-seen time and sensor health.

Defender is the primary CVE-aware source, but it is not exclusive. Products without CPE mappings, manually unpacked software, JARs, portable Windows software and container contents can require guest discovery.

### Level 2: Full guest inventory

Use:

- [scripts/collect-windows.ps1](scripts/collect-windows.ps1)
- [scripts/collect-linux.sh](scripts/collect-linux.sh)

Read the applicable collector file before execution. For a bounded pilot, pass the complete collector content to `az vm run-command invoke` with `RunPowerShellScript` on Windows or `RunShellScript` on Linux. For full output, use managed Run Command with a unique command name, `--script` or an approved `--script-uri`, and `--output-blob-uri`. Always include the exact subscription, resource group and VM name.

Pass the Azure VM resource ID into every run: use the Windows collector's `AzureResourceId` parameter, or set `AZURE_RESOURCE_ID` for the Linux collector. Do not derive it from the guest hostname.

Do not place SAS URIs, credentials or collector output in chat. Record each execution result in the status sidecar described below.

The collectors emit tab-separated records beginning with `SI`. The schema is:

`SI, category, name, version, vendor, architecture, state, evidence, path, port, protocol, details, resource_id`

Collect at least:

- OS version, build, architecture and kernel.
- Installer/package inventory.
- .NET Framework release, .NET runtimes and SDKs.
- IIS role state, IIS service state, configuration evidence and app pools/sites when available.
- Active web-server processes and executable versions so IIS artifacts are not mistaken for active IIS.
- Java, OpenSSL, Python, Node.js, npm and PHP.
- Installed Windows features or Linux running services.
- Windows KBs or native Linux package versions.
- Listening ports with process and executable path.
- Docker/Podman runtime and running container images.

### Output transport

Full package inventories exceed the normal Run Command response limit. Do not claim a full inventory from truncated stdout.

Use the approved inventory loader destination for normalized machine records:

- Storage account: `taliccloudopsstorage`
- Subscription: `69c09498-6e2e-4aad-a2bb-48a1eb067773`
- Resource group: `talic-cloudops`
- Input container: `sre-inventory`
- Accepted suffixes: `.json`, `.jsonl`, `.ndjson`
- Preferred format: JSONL with one complete machine object per line
- Loader result: container `inventory`, blob `loads/<input-file-name>.result.json`

Authenticate with the existing managed identity and data-plane RBAC; use `--auth-mode login`. Do not use account keys or generate a SAS token. Before the first upload, verify that principal `04169f32-4e8c-479c-9608-826b7ce58aaf` has `Storage Blob Data Contributor` on the `sre-inventory` container and that the execution environment can reach the storage private endpoint or permitted network path. Do not create or change RBAC or networking unless the user explicitly requests it.

Raw collector output can use an existing approved staging mechanism. Name each raw output file:

`<subscription-id>__<resource-group>__<vm-resource-name>.txt`

Because `__` can occur in Azure resource names, the normalizer detects generated-key collisions and fails instead of associating output with the wrong `ResourceId`. If a collision occurs, use a manifest keyed by canonical `ResourceId` or migrate the raw naming convention before collection.

The collectors end successful output with `SI_END<TAB>1`. Missing completion markers are `Partial`, never `Collected`.

For every attempted VM, also write an optional execution sidecar:

`<subscription-id>__<resource-group>__<vm-resource-name>.status.json`

Use this shape:

```json
{
  "resourceId": "/subscriptions/.../resourceGroups/.../providers/Microsoft.Compute/virtualMachines/...",
  "status": "Succeeded",
  "message": "",
  "exitCode": 0,
  "startedUtc": "2026-12-16T10:00:00Z",
  "completedUtc": "2026-12-16T10:03:00Z",
  "truncated": false,
  "collectorVersion": "1.0.0"
}
```

Set `status` to `Failed`, `Timeout` or `AccessDenied` with the exact error when collection fails. The normalizer rejects a collector or sidecar resource ID that does not match the Azure inventory. Every normalized machine and software row includes the canonical Azure `ResourceId` for post-facto correlation.

## Validation rules

For every sampled machine, cross-check at least two evidence types:

- Installer/package record versus executable version.
- Role/feature state versus service state.
- Service/process state versus listening socket.
- Azure image metadata versus guest OS version.
- Defender software record versus guest evidence when both exist.

Use these classifications:

- `Installed`: installation evidence exists.
- `Active`: process or service is running.
- `Exposed locally`: a process owns a listening socket.
- `Potentially network exposed`: local listener exists, but network path was not tested.
- `Artifact only`: registry/configuration remains but the role/service is absent.
- `Unknown`: evidence is incomplete.

Never claim public or remote exploitability from a local listener alone.

## Normalize, upload and report

Run [scripts/normalize-inventory.py](scripts/normalize-inventory.py) against the VM inventory CSV and raw collector directory. It produces:

- `machine-coverage.csv`: one row per Azure VM with collection status.
- `software-inventory.csv`: one row per software/runtime/feature/service/listener record, enriched with Azure context.
- `software-inventory.jsonl`: one complete loader-compatible machine object per line.

The JSONL contains canonical `resourceId`, `hostname`, `privateIps`/`ipAddresses`, Azure context, collection state, OS details and arrays for `software`, `runtimes`, `roles`, `services`, `listeners`, `patches`, `containers` and `other`. Only machines with `Collected` status are emitted. Never upload `Partial`, failed, mismatched, offline, unsupported or uncollected records because the loader replaces prior machine state.

Use a collision-resistant blob name ending in `.jsonl`, for example:

`software-inventory-<UTC-YYYYMMDDTHHMMSSZ>-<run-id>.jsonl`

Upload only after local JSONL validation, `summary.json` reports `"loaderReady": true` with `loaderMachineRecords` greater than zero, and approval of the blob write. Never upload a zero-byte/empty JSONL file:

```bash
az storage blob upload \
  --account-name taliccloudopsstorage \
  --container-name sre-inventory \
  --name "$BLOB_NAME" \
  --file "$JSONL_FILE" \
  --auth-mode login \
  --overwrite false \
  --subscription 69c09498-6e2e-4aad-a2bb-48a1eb067773
```

After Event Grid processing, retrieve the result with managed-identity authentication:

```bash
az storage blob download \
  --account-name taliccloudopsstorage \
  --container-name inventory \
  --name "loads/${BLOB_NAME}.result.json" \
  --file "${BLOB_NAME}.result.json" \
  --auth-mode login \
  --overwrite true \
  --subscription 69c09498-6e2e-4aad-a2bb-48a1eb067773
```

Verify accepted/rejected counts and individual rejection messages. Do not report ingestion success from upload success alone. Reading the result requires blob data read access on the `inventory` container; report a missing permission rather than broadening scope automatically. Preserve the local CSV and summary outputs for machines excluded from the loader JSONL.

The canonical CSV and loader JSONL fields are documented in [schemas/software-inventory-columns.json](schemas/software-inventory-columns.json).

Every report must include:

1. Total VMs and readable subscriptions.
2. Counts by environment and OS.
3. Online, offline, collected, failed, unsupported and not-collected counts.
4. Coverage percentage based on unique `ResourceId`, not rows after NIC expansion.
5. Missing owner, missing OS and conflicting-environment counts.
6. A clear source line and collection timestamp.

## Zero-day workflow

When the user supplies a CVE or advisory:

1. Extract product names, affected version ranges, platforms and known CPEs.
2. Query Defender inventory and vulnerability tables when available.
3. Search normalized guest inventory using product aliases, executable names and paths.
4. Verify active exposure with service, process, listener and container evidence.
5. Group affected and unknown machines by subscription, RG, application owner and TDAB owner.
6. Return four lists: `Confirmed affected`, `Installed but not active`, `Not affected by version`, and `Unknown/uncollected`.
7. Do not recommend closure until unknown/uncollected production machines are resolved.

## Required closing line

End with a coverage statement such as:

`Source: Resource Graph, Defender XDR and guest collection; 20 subscriptions and 567 unique VMs in scope; 531 collected, 12 offline, 8 unsupported and 16 failed or unknown.`

Use actual figures only.
