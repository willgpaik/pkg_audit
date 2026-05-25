# pkg_audit

A Bash utility for auditing RPM package consistency across cluster nodes. Compares installed packages between a baseline node and one or more target nodes, clearly separating missing packages, extra packages, and version mismatches.

Designed for HPC clusters running RPM-based Linux distributions (Rocky Linux, RHEL, CentOS).

---

## Features

- Compares packages by name and version separately, so version mismatches and missing packages are reported as distinct categories
- Partition sweep mode: audits all active nodes in a Slurm partition at once with interactive baseline selection
- Terminal output shows summary only; detailed reports are written to files for differing nodes only
- Optional sudo SSH support for clusters that restrict inter-node access to sudoers
- Parallel execution support via GNU Parallel or `xargs -P`

---

## Requirements

- RPM-based Linux (Rocky Linux, RHEL, CentOS, etc.)
- Bash 4+
- SSH public key authentication between nodes
- Slurm (`sinfo`, `scontrol`) for partition sweep mode
- GNU Parallel (optional, falls back to `xargs -P`)

---

## Installation

```bash
git clone https://github.com/willgpaik/pkg_audit.git
cd pkg_audit
chmod +x pkg_audit.sh
```
---

## Usage

### Single node comparison

```bash
./pkg_audit.sh -b <BASELINE_NODE> -t <TARGET_NODE>
```

### Partition sweep

```bash
./pkg_audit.sh -p <PARTITION_NAME>
```

### All options

```
-b  Baseline node (required for single mode)
-t  Target node   (required for single mode)
-p  Slurm partition name (enables sweep mode)
-j  Number of parallel jobs (default: 1)
-o  Output directory for reports (default: ./pkg_audit_reports)
-s  Use sudo for SSH (needed on some clusters)
-v  Verbose: print full diff to terminal in addition to summary
-h  / --help     Show help
--version        Show version (e.g. Version: v1.0)
```

> **Note on `-j`:** Be cautious when running on a login node. Keep parallel jobs low (e.g. `-j 4`) to avoid impacting other users.

---

## SSH Access

By default the script uses plain `ssh`. If your cluster restricts inter-node access to sudoers, add the `-s` flag:

```bash
./pkg_audit.sh -p cpu -s
```

SSH public key authentication (passwordless) is required in either case.

---

## Example Output

### Partition sweep with differences found

```
[INFO] Fetching node list for partition: cpu
       Found 2 up node(s): interceptor-[01-02]

Select a baseline node:
  [  1] interceptor-01
  [  2] interceptor-02

Enter node number or hostname: 1

[INFO] Starting Partition Sweep
       Partition : cpu
       Baseline  : interceptor-01
       Targets   : 1 node(s)
       Parallel  : 1 job(s)
======================================================
Summary:
  [DIFF] interceptor-02  (1 issue(s))
======================================================
Results:
  Clean : 0 / 2
  Diffs : 1 / 2

Reports saved to: ./pkg_audit_reports/
  ./pkg_audit_reports/audit_interceptor-02.txt
======================================================
```

### Partition sweep, all nodes clean

```
[INFO] Fetching node list for partition: cpu
       Found 2 up node(s): interceptor-[01-02]

Select a baseline node:
  [  1] interceptor-01
  [  2] interceptor-02

Enter node number or hostname: 1

[INFO] Starting Partition Sweep
       Partition : cpu
       Baseline  : interceptor-01
       Targets   : 1 node(s)
       Parallel  : 1 job(s)
======================================================
Summary:
  [OK]  interceptor-02
======================================================
Results:
  Clean : 1 / 2
  Diffs : 0 / 2

[OK] All nodes match baseline. No report files generated.
======================================================
```

### Example report file (`audit_interceptor-02.txt`)

```
======================================================
  Package Audit Report
  Baseline : interceptor-01
  Target   : interceptor-02
  Generated: Thu May 21 14:32:01 EDT 2026
======================================================

[MISSING] 1 package(s) in baseline but NOT in interceptor-02:
------------------------------------------------------
  nvtop                                     (baseline: 3.3.2-1.el10_1)

  >> Quick Fix:
  ssh interceptor-02 'sudo dnf install -y nvtop'

======================================================
```

---

## Report Categories

| Category | Meaning |
|---|---|
| `[MISSING]` | Present in baseline, not found on target. Includes a suggested `dnf install` command. |
| `[EXTRA]` | Present on target, not in baseline. Informational only. |
| `[VERSION MISMATCH]` | Same package name, different version between nodes. |

Reports are only generated for nodes with at least one difference. Clean nodes produce no output files.

---

## License

MIT

