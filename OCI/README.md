# OCI

## clone-oci-volumes.sh

Clones the boot and block volumes of one or more OCI instances.
Select instances as `1`, `1,3,5`, `1-4`, or `all`; the tool builds one
consolidated plan with every boot/block volume and asks for a single
confirmation. Compartments are discovered dynamically across the tenancy
tree, so new compartments are picked up automatically with no code change.

Safety design:

- Dry-run by default; `--apply` executes after an explicit confirmation
- Retries only on reads; clone creation is never auto-retried, so a
  timeout cannot silently duplicate a clone
- Selection input validated against the list size
- Summary shows each volume size, total cloned storage, and a
  crash-consistency warning when the instance is running
- Existing clone names are detected and skipped
- Logs never contain OCIDs or raw API output

Usage:

```bash
./clone-oci-volumes.sh                 # dry-run
./clone-oci-volumes.sh --apply         # create clones after confirmation
./clone-oci-volumes.sh --profile PROD --prefix CHANGE123 --apply
```

Tenancy OCID resolution: `--tenancy-ocid`, `$TENANCY_OCID`, or the
`tenancy` entry of the selected profile in `~/.oci/config`. It is used
locally only and never printed or logged.

Authors: Rodrigo Viegas and Ronaldo Takara.

## copy-oci-security-list.sh

Copies a Security List to a target compartment/VCN in one flow: fetch
the source list, extract ingress/egress rules, show a summary, confirm
once, create. This replaces the manual sequence of downloading the
list JSON, splitting rules with jq into intermediate files, and
creating the new list by hand - typical when replicating network rules
to a DR region or a new environment.

Safety design:

- Dry-run by default; `--apply` executes after an explicit confirmation
- Summary shows rule counts, protocols, and TCP ports - never IPs or OCIDs
- Warns when ingress rules open SSH/RDP to 0.0.0.0/0
- Refuses to create a duplicate name in the target VCN
- Creation is never auto-retried; logs contain no OCIDs or IP addresses
- Optional `--source-region` / `--target-region` for cross-region copies

Usage:

```bash
./copy-oci-security-list.sh \
    --source-sl-id "$SOURCE_SL_ID" \
    --target-compartment-id "$TARGET_COMPARTMENT_ID" \
    --target-vcn-id "$TARGET_VCN_ID" \
    --name sl-app-dr            # dry-run; add --apply to create
```

Author: Ronaldo Takara.

## oci-volume-clone-gui.py (front-end)

Local desktop window for the volume clone flow on Windows 11.
Double-click `run-volume-clone-gui.bat` (or run
`py -3 oci-volume-clone-gui.py`):

1. Load compartments, pick one, instances load automatically
2. Select one or more instances (Ctrl/Shift click)
3. Build the consolidated plan and review names, sizes, and warnings
4. Tick the confirmation checkbox and execute; a final dialog confirms

Same safety rules as the CLI: dry-run until explicit confirmation,
creation never auto-retried, duplicate names skipped, OCIDs never
shown on screen. Requires Python 3.10+ with Tkinter (included in the
standard Windows installer) and a configured OCI CLI. jq is not
required by the front-end.
