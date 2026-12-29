# Ansible Collection: cozystack.installer

Install [Cozystack](https://cozystack.io) on generic Kubernetes clusters (k3s, kubeadm, RKE2).

Supported targets:

| Example playbook | Distributions | Validated end-to-end |
| --- | --- | --- |
| `examples/ubuntu/` | Ubuntu 22.04, Ubuntu 24.04, Ubuntu 26.04, Debian 12 | Ubuntu 22.04, Ubuntu 24.04, Debian 12 on OCI: 3-node multi-master, 87/87 HelmReleases Ready. Ubuntu 26.04: best-effort — see Known limitations for the sudo-rs and `linux-modules-extra` notes |
| `examples/rhel/` | RHEL 8+, CentOS Stream 8+, Rocky 9/10, Alma 9/10 | Rocky 10 on OCI: 3-node multi-master, 87/87 HelmReleases Ready (`cozystack_enable_zfs: false` required — see Known limitations) |
| `examples/suse/` | openSUSE Leap 15.6+, openSUSE Tumbleweed, SLES 15 | — |

Cloud-image users **must** set `cozystack_flush_iptables: true` for multi-master k3s to bootstrap — Ubuntu cloud images ship with `REJECT icmp-host-prohibited` in INPUT that blocks etcd peer port 2380 between nodes. See **Node Prerequisites → Known limitations** below.

Deploys the Cozystack operator and Platform Package using the `kubernetes.core.helm` module with automatic Helm and helm-diff installation.

## Prerequisites

### Controller (where you run Ansible)

- Python >= 3.11
- ansible-core >= 2.19 (required by the pinned `community.general`)
- Required collections (install via `requirements.yml` in the repository root):

```bash
ansible-galaxy collection install --requirements-file requirements.yml
```

They are installed from their git repositories at pinned tags, so the controller needs access to github.com. For an air-gapped controller, fetch them elsewhere with `ansible-galaxy collection download` or point `source` at a mirror.

- SSH access to the target nodes

The role automatically installs Helm and the [helm-diff](https://github.com/databus23/helm-diff) plugin on the control-plane node. No manual Helm installation is needed.

### Node Prerequisites

> **Important:** Cozystack components have several non-obvious node requirements that must be configured on ALL cluster nodes. The example prepare playbooks install everything, load required kernel modules, and apply a critical multipath blacklist. Running Cozystack on hand-prepared nodes without these will cause silent failures: LINSTOR volumes inaccessible after reboot, VMs stuck in Pending, OVN tunnels not coming up.

Use the per-distro example playbooks as the authoritative list of what to set up:

- `examples/ubuntu/prepare-ubuntu.yml` (Ubuntu 22.04+, Debian 12)
- `examples/rhel/prepare-rhel.yml` (RHEL 8+/CentOS Stream 8+/Rocky/Alma)
- `examples/suse/prepare-suse.yml` (openSUSE/SLE)

The sections below document each subsystem's requirement so you understand why the prepare playbook installs what it installs. Package names are verified against the current LTS repos (Ubuntu 22.04/24.04, RHEL 9, openSUSE Leap 15.6).

#### Required: Base storage I/O

| Purpose | Ubuntu/Debian | RHEL/CentOS | openSUSE/SLE |
| --- | --- | --- | --- |
| NFS client | `nfs-common` | `nfs-utils` | `nfs-client` |
| iSCSI initiator | `open-iscsi` | `iscsi-initiator-utils` | `open-iscsi` |
| Multipath I/O | `multipath-tools` | `device-mapper-multipath` | `multipath-tools` |

The `iscsid` and `multipathd` services must be enabled and running.

#### Required: LINSTOR LVM/thin provisioning

LINSTOR uses LVM thin pools by default for local block storage.

| Purpose | Ubuntu/Debian | RHEL/CentOS | openSUSE/SLE |
| --- | --- | --- | --- |
| LVM2 | `lvm2` | `lvm2` | `lvm2` |
| Thin provisioning | `thin-provisioning-tools` | `device-mapper-persistent-data` | `thin-provisioning-tools` |

#### Required: Kernel headers (Piraeus DRBD loader)

LINSTOR uses DRBD 9.x for replication. The Piraeus operator's init container compiles the DRBD kernel module from source **against the running kernel** at runtime, so kernel headers must be installed on the host. Pin the headers package to `ansible_kernel` so a staged-but-not-yet-booted kernel update doesn't install headers for the wrong kernel.

| Ubuntu/Debian | RHEL/CentOS | openSUSE/SLE |
| --- | --- | --- |
| `linux-headers-{{ ansible_kernel }}` | `kernel-devel-{{ ansible_kernel }}` plus `kernel-modules-extra-{{ ansible_kernel }}` | `kernel-default-devel` (zypper resolves to running kernel — SUSE's NVR format differs from `uname -r`) |

On Oracle Linux the playbook auto-detects the UEK kernel (`uek` substring in `ansible_kernel`) and installs `kernel-uek-devel-{{ ansible_kernel }}` / `kernel-uek-modules-extra-{{ ansible_kernel }}` instead. Oracle Linux is not on the validated-end-to-end list; this code path is retained best-effort for users who still run the example playbook there. ZFS automation skips on UEK kernels because OpenZFS does not publish kmod builds for UEK.

#### Required on Ubuntu Secure Boot hosts: drbd-dkms

The in-cluster compile path above produces unsigned modules. UEFI Secure Boot's kernel lockdown rejects them at `insmod` time with `Key was rejected by service`, breaking the satellite Pod boot. Common on bare-metal Ubuntu installs (Secure Boot is the firmware default on most modern boards) and on Secure-Boot-enabled cloud SKUs; standard cloud-VM images on AWS/GCP/Azure typically ship without it and the in-cluster path works as-is.

`examples/ubuntu/prepare-ubuntu.yml` installs `drbd-dkms` from the LINBIT PPA on Ubuntu LTS hosts (22.04 / 24.04) so dkms+shim signs the module against a per-host MOK key. The Piraeus loader detects the host-loaded module and exits cleanly without attempting its own compile + insmod.

`drbd-dkms` has a hard apt dependency on `drbd-utils` (≥ 9.28.0), so `drbdadm`/`drbdmeta`/`drbdsetup` land on the host transitively. They are unused at runtime: piraeus-operator's satellite container ships its own copy of `drbd-utils` and invokes that one. The host's `drbd.service` ships disabled by maintainer; the playbook also `systemctl mask`s it so a future `systemctl enable drbd` cannot accidentally race the satellite container. Net result: the only DRBD state managed on the host is the kernel module.

On hosts where Secure Boot is disabled the module loads on first run and no MOK enrollment is needed; the prepare playbook is still safe to run because the dkms build succeeds with an unsigned key the kernel happily accepts under unenforced lockdown. On Secure Boot hosts, the dkms-generated MOK key must be enrolled at the shim console on the next reboot (Enroll MOK → View key → Continue → dkms password). The playbook tolerates the initial modprobe failure pending enrollment and emits a reminder; idempotent re-run after enrollment converges.

Variables (define in inventory to override):

- `cozystack_enable_drbd_dkms` (bool, default `true`): set `false` on Talos hosts (Talos ships signed DRBD modules in extensions) or where Secure Boot is disabled and you prefer the in-cluster compile path.
- `cozystack_drbd_ppa` (string, default `ppa:linbit/linbit-drbd9-stack`): point at a local mirror of the LINBIT archive.

The PPA-based path is automated only on Ubuntu releases LINBIT keeps current — Jammy (22.04 LTS) and Noble (24.04 LTS) as of 2026. Interim non-LTS releases (Oracular 24.10, Plucky 25.04, etc.) and the next LTS (Resolute 26.04) before LINBIT publishes for them are not in the LINBIT PPA, so the playbook skips the install and emits a notice on those hosts. The supported list is exposed as `cozystack_drbd_supported_releases` (default `[jammy, noble]`); operators can extend it from inventory once LINBIT publishes for a new series, without waiting for a collection release. Operators on unsupported releases must build and sign `drbd-dkms` manually, downgrade to a supported LTS, or disable Secure Boot. Debian is not automated either (no LINBIT Debian PPA). RHEL/SUSE need a separate flow (LINBIT-managed RPM repo + pre-signed kmods) and are out of scope for this collection.

#### Required: Multipath DRBD blacklist

> **Silent failure if omitted.** `multipathd` defaults to grabbing any device matching common patterns including DRBD's `drbd*`. Once that happens LINSTOR cannot access its own volumes and volumes become unreadable after the next reboot.

The prepare playbooks drop this file into place:

```text
# /etc/multipath/conf.d/cozystack-drbd-blacklist.conf
blacklist {
    devnode "^drbd[0-9]+"
}
```

#### Required: Host LVM global_filter

> **Silent failure if omitted.** Without a `global_filter` the host's LVM can scan and auto-activate volume groups that live on DRBD/LINSTOR volumes, ZFS zvols, device-mapper targets, or loop-mounted images. Once the host activates a VG backed by a LINSTOR volume the Piraeus satellite can no longer manage it, and stacked volumes become unavailable after the next reboot.

The prepare playbooks set a `global_filter` in `/etc/lvm/lvm.conf` that rejects virtual and loop devices, mirroring the filter shipped in the Talos machine config:

```text
global_filter = [ "r|^/dev/drbd.*|", "r|^/dev/dm-.*|", "r|^/dev/zd.*|", "r|^/dev/loop.*|" ]
```

The list is exposed as `cozystack_lvm_global_filter` (see [Example playbook variables](#example-playbook-variables)). Override it from inventory on hosts whose own physical volumes sit on device-mapper devices — LVM-on-LUKS or LVM-on-multipath, where the PVs are `/dev/dm-*` — so they are not filtered out. Dedicated storage nodes use the default unchanged. The task replaces whatever `global_filter` is already in `lvm.conf` (commented or active), so if a host already has custom filter rules set `cozystack_lvm_global_filter` to the full list you want, not just the entries to add.

After writing the filter the playbook asks LVM itself (`lvmconfig devices/global_filter`) whether it is effective and fails loudly if it is not — for example when `lvm.conf` has no `devices {` section and the setting would land outside any block. This turns a silent no-op into an actionable failure at prep time instead of an unfiltered host after reboot.

#### Required: Containerd + Kubernetes kernel modules

Required for containerd's overlay storage driver and standard Kubernetes bridge networking. Loaded via `/etc/modules-load.d/cozystack.conf`:

```text
overlay
br_netfilter
```

Plus the following sysctls:

| Parameter | Value | Why |
| --- | --- | --- |
| `fs.inotify.max_user_watches` | `524288` | Kubernetes watch events |
| `fs.inotify.max_user_instances` | `8192` | Multiple inotify watchers |
| `fs.inotify.max_queued_events` | `65536` | Event queue depth |
| `fs.file-max` | `2097152` | Open file descriptors limit |
| `fs.aio-max-nr` | `1048576` | Async I/O operations (databases) |
| `vm.swappiness` | `1` | Minimize swap usage |
| `net.ipv4.ip_forward` | `1` | Pod-to-pod routing |
| `net.ipv4.conf.all.forwarding` | `1` | Global IP forwarding |
| `net.ipv6.conf.all.forwarding` | `1` | Required for Kube-OVN dual-stack |
| `net.bridge.bridge-nf-call-iptables` | `1` | Bridge traffic visible to iptables |
| `net.bridge.bridge-nf-call-ip6tables` | `1` | Same for IPv6 |

#### Required: Kube-OVN kernel modules

Kube-OVN bundles the OVS userspace daemon in its own DaemonSet — only the kernel modules are needed on the host:

```text
# /etc/modules-load.d/cozystack.conf (same file)
openvswitch
geneve
ip_tables
iptable_nat
```

The `openvswitch` kernel module is in the upstream kernel since 3.3; no OVS userspace package is required on the host.

#### Enabled by default: ZFS backend for LINSTOR

`cozystack_enable_zfs: true` (default) installs ZFS userspace tools and loads the kernel module. Set to `false` to skip.

| Distribution | Package | Repo |
| --- | --- | --- |
| Ubuntu 22.04 / 24.04 | `zfsutils-linux` | Default repos (kernel module ships in `linux-modules-extra-*`) |
| RHEL 8+ / Rocky 8+ / Alma 8+ / CentOS Stream 8+ | `zfs` | OpenZFS release RPM — prepare playbook imports the GPG key and installs it automatically. No release RPM is yet published for EL10; set `cozystack_enable_zfs: false` on Rocky 10 / Alma 10 until upstream ships one. |
| openSUSE Leap 15.6 / SLE 15 | `zfs` | OBS `filesystems` repo — prepare playbook imports the repo key and adds it automatically |

#### Enabled by default: KubeVirt virtualization

`cozystack_enable_kubevirt: true` (default) loads the kernel modules KubeVirt needs. Set to `false` to skip.

> **No host userspace packages are installed.** KubeVirt bundles QEMU and libvirt in its own pods. Only the kernel modules listed below are loaded on the host.

Loaded via `/etc/modules-load.d/cozystack-kubevirt.conf`. The prepare playbook detects the CPU vendor (via `ansible_processor`) and writes only the matching `kvm_*` module so `systemd-modules-load` does not report a failure at boot:

```text
vhost_net
tun
kvm_intel  # or kvm_amd depending on the CPU
```

#### Enabled by default: containerd device ownership for CDI block imports

When KubeVirt is enabled, the prepare playbook drops a containerd CRI config that sets `device_ownership_from_security_context = true`. KubeVirt's CDI (Containerized Data Importer) writes VM disk images into raw **block** volumes from a non-root importer pod; containerd only chowns the block device to the pod's `SecurityContext` UID/GID when this option is on, and k3s ships it disabled. Without it the importer fails with `blockdev: cannot open /dev/cdi-block-volume: Permission denied`, the `DataVolume` is stuck in `ImportInProgress`, and every VM that references the disk stays `Pending` — one of the silent "VMs stuck in Pending" failure modes called out above.

Written as a drop-in that containerd merges on top of k3s's generated `config.toml`:

```text
/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/10-cozystack-cri.toml
```

`config-v3.toml.d` and the `io.containerd.cri.v1.runtime` plugin table are the containerd 2.x (config version 3) paths shipped by current k3s (the example inventories pin such a version in `k3s_version`), and the drop-in content is hardcoded for that — `version = 3` and the v3 table. `cozystack_k3s_containerd_dropin_dir` only relocates the file; it does not rewrite the content. So on a containerd 1.x cluster (older k3s) this drop-in does not apply as-is — write your own under `config.toml.d/` with `version = 2` and the `io.containerd.grpc.v1.cri` table. The drop-in is read at first k3s start in the full pipeline; on a re-run against a running cluster a handler restarts k3s so the change takes effect.

k3s also exposes a native `--nonroot-devices` flag (valid on both server and agent) that sets the same containerd option. This collection uses the config drop-in instead because it applies uniformly to every node in the `cluster` group — including agent/worker nodes, for which the example playbooks do not wire `extra_agent_args` — and because it can be applied to an already-running cluster, which an install-time k3s flag cannot.

The restart handler only fires when the drop-in is first created or its content changes; idempotent re-runs leave k3s untouched. When it does fire, `systemctl restart k3s` (or `k3s-agent`) briefly disrupts the control plane and the node's workloads on that host, so apply such a change in a maintenance window rather than casually mid-day.

#### Opt-in: NVIDIA vGPU host state across reboots

`cozystack_enable_nvidia_vgpu_host: false` (default) installs nothing. Set it to `true` on hosts where you installed the NVIDIA vGPU host driver directly on the node, and the prepare playbook drops a systemd unit that restores vGPU state at boot. Set it as well on hosts whose cards are only given whole through `vfio: true`, with or without the vGPU host driver: the bind unit described below needs no driver, and the restore unit is skipped by its `ConditionPathExists` where the driver is absent and exits without touching anything where it is present.

A reboot on such a host loses more than this role restores. These are the three it restores:

- SR-IOV virtual functions. NVIDIA states it outright: "the virtual functions for the physical GPU in the sysfs file system are disabled after the hypervisor host is rebooted or if the driver is reloaded or upgraded". The same section says to use `sriov-manage` and nothing else. Loading the kernel module does not bring them back.
- Per-VF vGPU profiles. Each function's `current_vgpu_type` resets on PCI re-enumeration, and a function with no profile advertises nothing, so no VM can request it.
- MIG mode, on Hopper and later. The status bit that kept the setting across reboots on Ampere is gone from the InfoROM on newer parts, so the mode has to be set again after every boot. Enabling it there needs no GPU reset. On Ampere, where a reset would be needed, the mode already persisted and there is nothing to restore. So the unit never resets a GPU.

Where gpu-operator manages the vGPU Manager, that container's entrypoint enables the virtual functions itself and its driver root lives under `/run/nvidia/driver`, so the host has no `sriov-manage`. The restore unit carries `ConditionPathExists` on the host's `sriov-manage` and systemd reports it skipped. The same covers a host with no NVIDIA GPU and a host running a plain compute driver. If a host-installed driver and an operator-managed driver root are both present, ownership is undecidable, and the unit declines every stage and logs why.

Those are skips, and they exit zero. The unit fails instead when work the operator named did not happen, and the journal names which one. The exception is the per-PF `vgpu_profile` shorthand, which the role writes to every function the card exposes: functions past the card's instance limit reject it, and that is logged and skipped rather than failed, as described below. The other exception is a card whose driver does not report `Host VGPU Mode: SR-IOV`. The virtual-function and profile stages ask the driver first and skip such a card whatever was declared for it: no virtual functions are created, no profile is written to any function the card already exposes, and the mode each stage saw is logged. Common causes of a failure are a declared address that is not present on this host, virtual functions that could not be created, a function named in `vgpu_profiles` that would not take its profile, and MIG mode that could not be set. Treat that as examples rather than the whole set: every failing path logs its own line, so read the journal instead of matching a failure against this paragraph. The declared-address case is the one to watch when copying the example below, since an address left unedited names a card that does not exist. Declaring nothing at all is neither a skip nor a failure: with an empty device list the unit exits zero before looking at the hardware.

This covers the host-installed, ansible-managed path only. For clusters where the operator manages the driver, a DaemonSet reconciling per-VF profiles from a ConfigMap is the right mechanism and this role is not a substitute for one.

The unit only touches GPUs named in `cozystack_nvidia_vgpu_devices`, which is empty by default, so enabling the role is not enough to make it act. Nothing is inferred from the hardware: a card that is not named is never touched, whatever its PCI capabilities advertise. Addresses are PCI addresses or GPU UUIDs, never indices, because indices shift on PCI, BIOS and kernel re-enumeration.

A card sliced uniformly, which is the common case:

```yaml
cozystack_nvidia_vgpu_devices:
  - address: "0000:41:00.0"     # PF PCI address, or GPU-<uuid>
    sriov: true                 # create virtual functions on this PF
    vgpu_profile: 1155          # the same profile on every VF
```

A card whose functions do not all carry the same profile:

```yaml
cozystack_nvidia_vgpu_devices:
  - address: "0000:41:00.0"
    sriov: true
    vgpu_profiles:
      "0000:41:00.4": 1155
      "0000:41:00.5": 1160
```

Every entry must ask for something: `sriov`, `mig` or `vfio` set to `true`, a `vgpu_profile`, or a non-empty `vgpu_profiles`. An entry carrying only an address is rejected rather than ignored, so trimming an example down to `mig: false` on a card you do not want sliced is a playbook failure. Leave that card out instead.

`vgpu_profile` is written to every virtual function the card exposes, which is the maximum the driver created rather than the number you intend to use. A card holds only as many instances of a type as its frame buffer divides into, so the functions past that limit reject the write; the unit logs each one and does not treat it as a failure. `vgpu_profiles` names one function each and wins over `vgpu_profile` for any function it names, and functions named by neither are left alone. Setting both on one card only works where the driver and the GPU support heterogeneous types on a single device, so check that first. Profile ids are the numeric vGPU types listed in a function's `creatable_vgpu_types`; they are per-SKU and per-driver, so read them off the host rather than copying them from here.

The `sriov` and `mig` flags are separate on purpose. Creating virtual functions on a card whose driver reports SR-IOV mode is additive, while enabling MIG mode changes how the card is partitioned. They also have different preconditions, and on a mixed host the answer is per card.

A card given whole to VMs, rather than split into virtual functions, is declared with `vfio: true` and nothing else:

```yaml
cozystack_nvidia_vgpu_devices:
  - address: "0000:42:00.0"     # PCI address only
    vfio: true
```

Whole or split is host configuration, chosen per card. Each `vfio: true` card gets bound to `vfio-pci` at every boot by a second unit, `cozystack-nvidia-vfio-bind.service`. The role installs that unit only while at least one entry sets `vfio: true`, and removes it once none does. Removing it does not move a card back: the card stays on `vfio-pci` until the host reboots. Moving a card between whole and split takes a finished run of the role and then a reboot. A run that stops partway can leave the previous unit in place, so run it again before rebooting. The unit is ordered before `nvidia-vgpu-mgr`, `nvidia-vgpud`, `nvidia-persistenced`, `nvidia-fabricmanager`, `nvidia-dcgm`, the restore unit and the kubelet (`k3s`, `k3s-agent`, `rke2-server`, `rke2-agent` or `kubelet`, whichever the host has). The nvidia module may still claim the card first during boot. Once the unit succeeds, none of those services sees the card on the nvidia driver, and the device plugin finds it already on `vfio-pci`. The ordering does not make them wait for that: if the unit fails, they start anyway, and the card stays wherever the failure left it. A udev rule setting `driver_override` is not used: it only works if it runs before the nvidia module claims the card, while unbinding and probing works whichever came first. `driverctl` is not used either, because the build in Ubuntu 26.04 does not work (LP: #2158463, #2158692). The unit loads `vfio-pci` once and stops before touching any card if it cannot. It touches only NVIDIA devices: an address that names anything else, a network card or a disk through a typo, is left alone and fails the unit. Then for each card it writes `driver_override`, removes any virtual functions, unbinds the card from its driver and asks the kernel to probe it again. A card already on `vfio-pci` is left completely alone: rebinding it recreates `/dev/vfio/<group>`, and the KubeVirt device plugin then reports that device unhealthy until the plugin restarts. The address must be a PCI address, because a GPU UUID can only be resolved through the nvidia driver, which a card given whole does not stay on. For the same reason, do not list that card again under its UUID in another entry: the role cannot tell that the two name one card, and the bind unit takes it from the driver before the restore unit looks for the UUID. An entry with `vfio: true` that also sets `sriov`, `mig`, `vgpu_profile` or `vgpu_profiles` is rejected. As with the restore unit, a card that cannot be bound fails the unit, for example one that is declared but absent, or one that is not on `vfio-pci` after probing, and the journal (`journalctl --unit cozystack-nvidia-vfio-bind`) says which one. The usual cause of the second case is an IOMMU that is not enabled. Some workstation-class GPUs carry a companion function in the same IOMMU group, typically an audio function at `xx:00.1`; declare that function with `vfio: true` as well, or the group is not viable for passthrough. Declare whole cards here only where no GPU Operator VFIO manager runs on the node: on nodes that use the GPU host layer, or that have no GPU Operator operands. In the platform's `default` GPU variant that manager binds every GPU of the node to `vfio-pci` by itself, so `vfio: true` adds nothing there.

`cozystack_nvidia_vgpu_layout: true` hands the vGPU profiles of virtual functions on this host to the cluster's GPU host layer, whose node agent is then their only writer. With it set, `vgpu_profile` and `vgpu_profiles` are rejected rather than skipped, so the inventory and the cluster layout can never both claim a function. `sriov` and `mig` keep working as before. Let the cluster layout give the node a profile only after a run with the flag set has finished on the host: until then, the restore script installed earlier still writes its own profiles at every boot.

MIG instances are out of scope. The unit restores MIG mode and does not create GPU instances: that geometry is declared state owned by another component, and a second copy of it in a host script will drift from the first. MIG instances survive a reboot on no architecture, and the MIG user guide points at the MIG Partition Editor (`nvidia-mig-parted`) for it, "including creating a systemd service that could recreate the MIG geometry at system startup". That is what to pair with this role if you slice cards.

Setting `cozystack_enable_nvidia_vgpu_host: false` and re-running the prepare playbook disables the units and removes them along with their scripts, so the host stops restoring GPU state at the next boot. It does not undo state already applied to the hardware; virtual functions, MIG mode and a card's binding to `vfio-pci` stay as they are until the host reboots or you change them.

Applying the role enables the unit but does not start it, because creating virtual functions or enabling MIG mode changes hardware state that running VMs depend on. To apply it sooner, restart `cozystack-nvidia-vgpu-restore.service` inside a maintenance window. A plain start does nothing once the unit has run successfully since boot, because it stays active after it exits. Check what it did with `systemctl status cozystack-nvidia-vgpu-restore` and `journalctl --unit cozystack-nvidia-vgpu-restore`. Every declined stage logs its reason, and where a driver-reported value drove the decision, the value it saw. The bind unit is likewise enabled and not started, since unbinding a card from the nvidia driver takes it away from whatever is using it; a newly declared `vfio` card moves to `vfio-pci` at the next boot.

The restore unit is ordered after the driver's own vGPU daemons and before nothing else, so a node finishes booting and rejoins the cluster while its GPUs are still being restored. GPU VMs may sit `Pending` for a short window after a reboot until the device plugin rescans and advertises the functions again. That clears on its own.

#### Known limitations

ZFS support depends on the OS ecosystem and kernel flavor. The prepare playbooks skip ZFS automation gracefully in these cases and emit an informational notice:

| OS / kernel | ZFS automation | Reason |
| --- | --- | --- |
| Ubuntu 22.04 / 24.04 | Automated | `zfsutils-linux` in main repo; kernel module ships in `linux-modules-extra-*` |
| Debian 12+ | **Not automated** | `zfsutils-linux` lives in `contrib`; kernel module requires `zfs-dkms`. Enable contrib and install manually, or set `cozystack_enable_zfs: false`. |
| RHEL 9 / Rocky 9 / Alma 9 (stock kernel) | Automated | OpenZFS release RPM via `cozystack_zfs_release_rpm_by_major` |
| RHEL 10 (stock kernel) | **Fails fast** when `cozystack_enable_zfs: true` (default). Skipped cleanly when set to `false`. | OpenZFS has not yet published an el10 release RPM. Set `cozystack_enable_zfs: false` for now; once upstream publishes one, supply the URL from inventory via `cozystack_zfs_release_rpm_extra: {"10": "<url>"}`. |
| openSUSE Leap 15.6 / Tumbleweed / SLE | Automated | OBS `filesystems` repo; the playbook auto-detects the path segment |

Other subsystem notes:

- **Ubuntu 26.04 LTS:** three changes to be aware of.
  1. *Auto-applied by `examples/ubuntu/site.yml`*: `sudo-rs` ships as the default `/usr/bin/sudo` alternative and does not honour ansible's `become_method: sudo` privilege-escalation pseudo-tty — every `become: true` task hangs with `Timeout (12s) waiting for privilege escalation prompt`. The classical sudo binary is co-installed at `/usr/bin/sudo.ws`. `site.yml` imports `prepare-sudo.yml` first, which switches the `sudo` alternative back via `update-alternatives` using a `raw` command (so it works even when become is broken). The play is a no-op on releases without sudo-rs. If you bypass `site.yml` and call the prepare playbooks directly, run `prepare-sudo.yml` before any task with `become: true` on 26.04 hosts.
  2. *Manual inventory setting on 26.04 hosts*: the playbook auto-skips `linux-modules-extra-*` on Ubuntu 26.04+ because the package no longer exists for kernel 7.x — `openvswitch` and `vport-geneve` are bundled into `linux-image-generic`. The auto-skip relies on `ansible_distribution_version`; on hosts where that fact is unreliable, set `cozystack_ubuntu_extra_packages: []` in inventory to skip the apt install explicitly.
  3. *DRBD via `drbd-dkms` is not automated on releases LINBIT does not publish for*: LINBIT's PPA only ships drbd-dkms for the LTS series they keep current (Jammy 22.04 + Noble 24.04 as of 2026). Interim releases (Oracular 24.10, Plucky 25.04) and the next LTS (Resolute 26.04) before LINBIT publishes are skipped with a notice; on Secure Boot hosts the in-cluster compile path will fail with `Key was rejected by service`. Build and sign `drbd-dkms` manually, downgrade to a supported LTS, extend `cozystack_drbd_supported_releases` from inventory once LINBIT publishes for your release, or disable Secure Boot.
- **Cloud providers (Ubuntu on OCI, AWS, GCP):** stock Ubuntu cloud images ship an iptables INPUT chain that ends with `REJECT icmp-host-prohibited`, which blocks k3s ports 2380/6443 between nodes. Set `cozystack_flush_iptables: true` in your inventory so the prepare playbook flushes the INPUT chain before k3s installs. Oracle Linux images on OCI do not have this restriction out of the box.
- **Rocky 10 / Alma 10 (and other RHEL 10 rebuilds):** the `iptables` userspace binary is not installed by default. `examples/rhel/prepare-rhel.yml` installs `iptables-nft` so the `cozystack_flush_iptables` task and k3s kube-proxy replacement have a working `iptables` wrapper over nftables.
- **ARM64 (aarch64):** OpenZFS does not publish aarch64 RPMs for RHEL-family distributions via `zfsonlinux.org/epel`. Cozystack itself targets x86_64.
- **Piraeus DRBD loader + staged kernel updates:** kernel headers must match the *running* kernel. The playbooks pin `linux-headers-{{ ansible_kernel }}` / `kernel-devel-{{ ansible_kernel }}` for this reason. On openSUSE/SLE, zypper rejects the version suffix because SUSE's NVR format differs from `uname -r`; `kernel-default-devel` is used unversioned and zypper resolves it to the installed kernel. Reboot after any kernel update before running the playbook.

#### Recommended: BPF filesystem mount for Cilium

Cilium stores eBPF maps at `/sys/fs/bpf`. The Cilium DaemonSet mounts this path itself when missing, but for production durability across reboots add:

```text
# /etc/fstab
bpffs /sys/fs/bpf bpf defaults 0 0
```

The prepare playbook does not automate this.

#### System services

Enable and start:

- `iscsid` — iSCSI initiator daemon
- `multipathd` — multipath device manager

#### iptables (cloud providers)

Cloud providers (OCI, AWS, GCP) may ship images with restrictive iptables INPUT rules that block inter-node Kubernetes traffic (API 6443, kubelet 10250, etcd 2379-2380) even when security groups allow it.

Fix: flush the INPUT chain and set policy to ACCEPT before deploying k3s.

#### k3s configuration

Cozystack replaces several k3s built-in components. Required server flags:

```text
--disable=traefik,servicelb,local-storage,metrics-server,gateway-api-crd
--disable-network-policy --disable-kube-proxy
--flannel-backend=none --cluster-domain=cozy.local
--kubelet-arg=max-pods=220
```

| Flag | Reason |
| --- | --- |
| `--disable=traefik` | Cozystack deploys its own Ingress |
| `--disable=servicelb` | Replaced by MetalLB |
| `--disable=local-storage` | Replaced by LINSTOR |
| `--disable=metrics-server` | Replaced by VictoriaMetrics |
| `--disable=gateway-api-crd` | Cozystack installs its own Gateway API CRDs (experimental channel) |
| `--disable-network-policy` | Network policies managed by KubeOVN |
| `--disable-kube-proxy` | Replaced by Cilium/KubeOVN |
| `--flannel-backend=none` | CNI provided by Cozystack (Cilium + KubeOVN) |
| `--cluster-domain=cozy.local` | Required service discovery domain |
| `--kubelet-arg=max-pods=220` | Cozystack runs many pods per node |

Since v1.37, k3s deploys standard channel Gateway API CRDs as the packaged `gateway-api-crd` component. The Cozystack `gateway-api-crds` package cannot install over them: the `safe-upgrades` admission policy that ships with them rejects experimental CRDs on top of standard ones.

On a cluster where k3s already deployed the component, the steps below need Cozystack v1.7.0 or later: the `gateway-api-crds` package of v1.6.x does not serve the v1 TCPRoute and UDPRoute that the k3s CRDs store, and the API server refuses the forced reconcile there. Add the flag to `cozystack_k3s_server_args` and re-run `k3s.orchestration.site` (or the whole `site.yml`). Every server has to restart with the flag, because a server that restarts without it applies the chart again. `k3s.orchestration` 1.2.1 restarts the joined servers only when `config.yaml` changes, so run `systemctl restart k3s` on each of them yourself, one at a time. The command returns once that server's etcd and API server are up again; restart the next server only after that. This prints every server that does not report the flag yet, and nothing once all of them do:

```bash
kubectl get nodes --selector node-role.kubernetes.io/control-plane=true \
  --output jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.annotations.k3s\.io/node-args}{"\n"}{end}' \
  | grep --invert-match --extended-regexp '[",]gateway-api-crd[",]'
```

The annotation can trail a restart by a few seconds, so run it again if it lists a server you have just restarted.

k3s then uninstalls its chart in the background. The CRDs stay behind because they carry `helm.sh/resource-policy: keep`. Wait for the uninstall to finish, then force a reconcile of the Cozystack release, which does not notice the change by itself while it is Ready, and wait until the release has handled it:

```bash
ts=$(date +%s)
kubectl --namespace kube-system wait --for=delete helmchart.helm.cattle.io/gateway-api-crd --timeout=10m &&
  kubectl --namespace cozy-gateway-api annotate helmrelease gateway-api-crds --overwrite \
    reconcile.fluxcd.io/requestedAt="$ts" reconcile.fluxcd.io/forceAt="$ts" &&
  kubectl --namespace cozy-gateway-api wait helmrelease gateway-api-crds \
    --for=jsonpath='{.status.lastHandledForceAt}'="$ts" --timeout=10m
```

If a wait times out, stop there. The release has picked up the forced reconcile once these commands return, and runs the upgrade for a while after that: run the checks below, and run them again while the release reports READY `Unknown`. The release has taken the CRDs over in place, with the objects stored in them, if the first check prints `experimental`, where the k3s CRDs print `standard`, and the second reports the release as Ready:

```bash
kubectl get crd gateways.gateway.networking.k8s.io \
  --output jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/channel}{"\n"}'
kubectl --namespace cozy-gateway-api get helmrelease gateway-api-crds
```

If the release fails with `Installing experimental CRDs on top of standard channel CRDs is prohibited` instead, the policy that rejects it is the one of the same name that the Cozystack package ships: a failed Cozystack install over the k3s CRDs takes that policy over, and the k3s uninstall leaves it in place. On any other failure, stop there. Check that the policy is the Cozystack one, which prints `gateway-api-crds`, and stop if it prints anything else:

```bash
kubectl get validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io \
  --output jsonpath='{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}'
```

Then delete the policy and its binding and force the reconcile again. The release takes the CRDs over in place and re-creates both, which the two checks above confirm, run the same way:

```bash
kubectl delete validatingadmissionpolicybinding safe-upgrades.gateway.networking.k8s.io
kubectl delete validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io
ts=$(date +%s)
kubectl --namespace cozy-gateway-api annotate helmrelease gateway-api-crds --overwrite \
  reconcile.fluxcd.io/requestedAt="$ts" reconcile.fluxcd.io/forceAt="$ts" &&
  kubectl --namespace cozy-gateway-api wait helmrelease gateway-api-crds \
    --for=jsonpath='{.status.lastHandledForceAt}'="$ts" --timeout=10m
```

Required server config (`/etc/rancher/k3s/config.yaml`):

```yaml
cluster-cidr: 10.42.0.0/16
service-cidr: 10.43.0.0/16
```

These CIDRs are the k3s defaults. The example clusters set them via the `server_config_yaml` variable consumed by `k3s.orchestration`, defined in `examples/<distro>/inventory.yml`. The role variables `cozystack_pod_cidr` and `cozystack_svc_cidr` must match — they default to the same values. On isp-slim-generic, the slim variant for k3s, the chart ignores both: Cilium takes pod ranges from k3s.

## Installation

Install the [required collections](#controller-where-you-run-ansible) first: any that are missing are resolved from Ansible Galaxy.

```bash
ansible-galaxy collection install git+https://github.com/cozystack/ansible-cozystack.git
```

Or via `requirements.yml`:

```yaml
collections:
  - name: cozystack.installer
    source: https://github.com/cozystack/ansible-cozystack.git
    type: git
    version: main
```

Add `--force` when `cozystack.installer` is already installed, from this file or from another source: `ansible-galaxy` can't compare the branch name `main` with the installed version and fails with `Non integer values in LooseVersion`.

## Quick start

1. Create your environment (pick your distro — see `examples/ubuntu/`, `examples/rhel/`, or `examples/suse/`):

```text
my-env/
├── ansible.cfg
├── inventory.yml
├── requirements.yml
├── prepare-<distro>.yml  (copy from examples/<distro>/)
└── site.yml              (copy from examples/<distro>/)
```

2. Install collections:

```bash
ansible-galaxy collection install --requirements-file requirements.yml
```

Add `--force` when `cozystack.installer` is already installed: `ansible-galaxy` can't compare its `v`-prefixed git tag with the installed version and fails with `Non integer values in LooseVersion`.

3. Run the full pipeline:

```bash
ansible-playbook site.yml
```

## How it works

The collection uses a **two-stage installation**:

1. **Stage 1** (Helm install): Deploys the Cozystack operator. The operator starts, installs CRDs via `--install-crds`, and creates the PackageSource.
2. **Stage 2** (Platform Package): Creates the Platform Package CR with variant, networking CIDRs, and optional publishing config.

Both stages are handled automatically by the `cozystack` role.

## Playbooks

| Playbook | Description |
| --- | --- |
| `cozystack.installer.site` | Install Cozystack on `server[0]` |
| `cozystack.installer.k3s_oidc` | Configure opt-in OIDC on parent k3s servers after Keycloak is reachable |

## Role: cozystack.installer.cozystack

Installs Cozystack via the official `cozy-installer` Helm chart using the `kubernetes.core.helm` module with automatic Helm and helm-diff installation.

Runs on `server[0]` only.

### Required variables

| Variable | Description | Example |
| --- | --- | --- |
| `cozystack_api_server_host` | Internal IP of the control-plane node (NOT public/NAT IP) | `10.0.0.10` |

### Optional variables

| Variable | Default | Description |
| --- | --- | --- |
| `cozystack_chart_ref` | `oci://ghcr.io/cozystack/cozystack/cozy-installer` | Helm chart OCI reference |
| `cozystack_chart_version` | same as the collection version | Helm chart version |
| `cozystack_release_name` | `cozy-installer` | Helm release name |
| `cozystack_release_namespace` | `cozy-system` | Namespace for Helm release secret |
| `cozystack_operator_variant` | `generic` | Operator variant: generic, talos, hosted |
| `cozystack_api_server_port` | `6443` | API server port |
| `cozystack_kubeconfig` | `/etc/rancher/k3s/k3s.yaml` | Kubeconfig path on target |
| `cozystack_helm_version` | `3.20.0` | Helm binary version to install |
| `cozystack_helm_binary` | `/usr/local/bin/helm` | Path to Helm binary on target |
| `cozystack_helm_diff_version` | `3.12.5` | helm-diff plugin version to install |
| `cozystack_create_platform_package` | `true` | Create Platform Package CR after install |
| `cozystack_platform_variant` | `isp-full-generic` | Platform variant: default, isp-full, isp-hosted, isp-full-generic. Cozystack releases that include cozystack/cozystack#4595 also accept isp-slim-generic (the minimal variant for k3s), isp-slim (its Talos counterpart) and isp-hosted-slim. |
| `cozystack_root_host` | `""` | Domain for Cozystack services (empty = skip publishing) |
| `cozystack_oidc_enabled` | `false` | Unreleased: enable platform OIDC. Configure the parent k3s API separately with `cozystack.installer.k3s_oidc`. Requires `cozystack_root_host`. |
| `cozystack_external_ips` | `[]` | List of external IPs for ingress-nginx Service. Required on platforms without a native LB (cloud VMs, bare metal). Each entry must be a valid IPv4/IPv6 address. |
| `cozystack_tenant_root_ingress` | `false` | Enable ingress on the root tenant. When `true`, patches the root Tenant CR after Platform Package apply to create IngressClass and ingress-nginx controller. |
| `cozystack_pod_cidr` | `10.42.0.0/16` | Pod CIDR for Platform Package |
| `cozystack_pod_gateway` | `10.42.0.1` | Pod gateway |
| `cozystack_svc_cidr` | `10.43.0.0/16` | Service CIDR |
| `cozystack_join_cidr` | `100.64.0.0/16` | Join CIDR |
| `cozystack_master_nodes` | `""` (auto-detect) | Comma-separated control-plane node IPs for kube-ovn RAFT. Empty = auto-detect from `server` group |
| `cozystack_operator_wait_timeout` | `300` | Timeout for operator/CRD readiness (seconds) |

### Example playbook variables

These variables are consumed only by the example prepare playbooks in `examples/*/`, not by the role itself. Set them as inventory host/group vars to opt out of the corresponding prepare step:

| Variable | Default | Description |
| --- | --- | --- |
| `cozystack_enable_zfs` | `true` | Example playbooks: install ZFS userspace and load the module. Set `false` to skip. |
| `cozystack_enable_kubevirt` | `true` | Example playbooks: load KubeVirt kernel modules **and** install the containerd `device_ownership_from_security_context` drop-in for CDI block imports. Set `false` to skip both. |
| `cozystack_k3s_containerd_dropin_dir` | `/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d` | Example playbooks: directory for the containerd CRI drop-in (gated on `cozystack_enable_kubevirt`). Only relocates the file — the drop-in content is hardcoded for containerd 2.x (config v3); a containerd 1.x cluster needs a hand-written `config.toml.d` drop-in instead. |
| `cozystack_flush_iptables` | `false` | Example playbooks: flush the iptables INPUT chain before k3s installs. Set `true` on Ubuntu/Debian cloud images (OCI/AWS/GCP) where the default INPUT chain ends with `REJECT icmp-host-prohibited` and blocks k3s inter-node ports 2380/6443. |
| `cozystack_lvm_global_filter` | `["r\|^/dev/drbd.*\|", "r\|^/dev/dm-.*\|", "r\|^/dev/zd.*\|", "r\|^/dev/loop.*\|"]` | Example playbooks: LVM `global_filter` written into `/etc/lvm/lvm.conf` so the host does not scan or activate volume groups backed by DRBD/LINSTOR volumes, ZFS zvols, device-mapper targets, or loop images. Override on hosts whose own PVs live on device-mapper devices (LVM-on-LUKS, multipath) — e.g. drop the `r\|^/dev/dm-.*\|` entry. |
| `cozystack_zfs_release_rpm_extra` | `{}` | `examples/rhel/` only: merged on top of the built-in `cozystack_zfs_release_rpm_by_major` dict, so you can add (or override) a single EL-major → OpenZFS release RPM entry from inventory without wiping the base dict. Example: `{"10": "https://zfsonlinux.org/epel/zfs-release-X-Y.el10.noarch.rpm"}` once upstream ships one. |
| `cozystack_enable_drbd_dkms` | `true` | `examples/ubuntu/` only: install `drbd-dkms` from the LINBIT PPA on Ubuntu LTS 22.04 / 24.04 hosts so DRBD's kernel module is signed via dkms+shim under Secure Boot. Set `false` on Talos hosts (Talos ships pre-signed DRBD modules in extensions) or where Secure Boot is disabled and the in-cluster compile path is preferred. The toggle stops *future* installs but does NOT undo a prior install — manually `apt purge drbd-dkms` and remove the LINBIT entry from `/etc/apt/sources.list.d/` if you flipped to `false` after a successful run. |
| `cozystack_drbd_ppa` | `ppa:linbit/linbit-drbd9-stack` | `examples/ubuntu/` only: override to point at a Launchpad PPA mirror of the LINBIT archive. `ansible.builtin.apt_repository` resolves the signing key for `ppa:` URIs by querying Launchpad's REST API directly (no extra packages required). Non-Launchpad URIs (`deb http://internal-mirror/...`) work but you must manage the apt signing key separately — drop a keyring under `/etc/apt/keyrings/` and add `signed-by=` to the repo line. |
| `cozystack_drbd_supported_releases` | `[jammy, noble]` | `examples/ubuntu/` only: list of Ubuntu release codenames LINBIT's PPA publishes drbd-dkms for. Extend from inventory when LINBIT adds a new series (e.g. `[jammy, noble, resolute]`) without waiting for a collection release. The playbook skips the install and emits a notice on Ubuntu hosts whose `ansible_distribution_release` is not in this list. |

## Role: cozystack.installer.nvidia_vgpu_host

Installs up to two systemd units. The restore unit brings back vGPU-relevant GPU state at boot on hosts where the NVIDIA vGPU host driver is installed directly on the node, and is skipped on every other host. The bind unit exists only while an entry in `cozystack_nvidia_vgpu_devices` sets `vfio: true`, and binds those GPUs to `vfio-pci` at boot whether or not the vGPU host driver is installed. Opt-in and disabled by default. See [Opt-in: NVIDIA vGPU host state across reboots](#opt-in-nvidia-vgpu-host-state-across-reboots) for what a reboot loses, when the restore unit declines to act, and how per-VF profiles are addressed.

Runs on every node in the `cluster` group. The `examples/*/prepare-*.yml` playbooks include it unconditionally and the role gates itself on `cozystack_enable_nvidia_vgpu_host`, so turning the toggle off reaches the path that removes both units.

### Optional variables

| Variable | Default | Description |
| --- | --- | --- |
| `cozystack_enable_nvidia_vgpu_host` | `false` | Install and enable the restore unit, and the bind unit when a GPU is declared with `vfio`. Off by default. Enabling it alone changes nothing: both units act only on GPUs named in `cozystack_nvidia_vgpu_devices`, and the restore unit declines when its preconditions do not hold. Takes `true`, `false`, `yes`, `no`, `on`, `off`, `1` or `0`; any other value, empty or null included, fails the run. |
| `cozystack_nvidia_vgpu_devices` | `[]` | GPUs the units may touch and what they may do to each. Empty means the restore unit is installed but inert. Entry keys: `address` (PCI address or `GPU-<uuid>`, required), `sriov` (create virtual functions on this PF), `mig` (enable MIG mode on this GPU), `vgpu_profile` (profile for every VF of this PF), `vgpu_profiles` (per-VF map; overrides `vgpu_profile`), `vfio` (bind this whole GPU to `vfio-pci` at boot; with `vfio: true`, PCI address only, and no other flag on the same entry). A bare GPU index is rejected, because indices shift on re-enumeration. Every entry must ask for something: `sriov`, `mig` or `vfio` set to `true`, a `vgpu_profile`, or a non-empty `vgpu_profiles`. An entry that asks for nothing is rejected rather than ignored. So is a key not listed here, so a misspelled one cannot leave its setting unapplied. Profile ids must be positive, since 0 is not a profile id. |
| `cozystack_nvidia_vgpu_layout` | `false` | The cluster's GPU host layer owns the vGPU profiles of virtual functions on this host. `vgpu_profile` and `vgpu_profiles` are then rejected, so there is one source of truth for them; `sriov` and `mig` are unaffected. |
| `cozystack_nvidia_vgpu_wait_seconds` | `120` | How long the restore unit waits for `nvidia-smi` to enumerate a GPU before giving up. It also sets the restore unit's `TimeoutStartSec`, as this value plus two minutes plus a minute for each declared card. The profile stage spends one waiting budget per card rather than one per function, so the margin does not need raising as a card exposes more of them. The driver's own units may still be starting, and `sriov-manage` is documented to fail while the Virtual GPU Manager initialises. Exceeding it is the one precondition that fails the unit rather than skipping quietly, because reaching it means a host driver is installed and GPUs were declared. |
| `cozystack_nvidia_vgpu_sriov_manage` | `/usr/lib/nvidia/sriov-manage` | Where the vGPU host driver installs `sriov-manage`. Doubles as the restore unit's `ConditionPathExists`: absent means either no host-installed driver or a gpu-operator-managed vGPU Manager, and systemd skips the unit. Override only for a non-standard driver install. |
| `cozystack_nvidia_vgpu_pci_root` | `/sys/bus/pci/devices` | Where the units look up PCI devices. No reason to change this on a real host; it exists so the boot scripts' stages can be exercised against a fake device tree in tests rather than only on GPU hardware. |
| `cozystack_nvidia_vgpu_operator_driver_root` | `/run/nvidia/driver` | Driver root that gpu-operator's driver container mounts on the host. Finding a driver there as well as on the host leaves GPU ownership ambiguous, and the restore unit declines every stage rather than guess. |

## Using with k3s

This collection is designed to work alongside [k3s.orchestration](https://github.com/k3s-io/k3s-ansible). The inventory structure (groups: `cluster`, `server`, `agent`) is fully compatible.

Example full pipeline (`site.yml`) — see `examples/ubuntu/`, `examples/rhel/`, or `examples/suse/`:

```yaml
- name: Prepare nodes
  ansible.builtin.import_playbook: prepare-<distro>.yml

- name: Deploy k3s cluster
  ansible.builtin.import_playbook: k3s.orchestration.site

- name: Install Cozystack
  ansible.builtin.import_playbook: cozystack.installer.site
```

The Cozystack-tuned k3s flags (component disables, CIDRs, cluster domain) and the static `k3s_cluster` group both live in each example's `inventory.yml`. Being inventory-scoped, they apply to every play in every `ansible-playbook` process — including the `k3s.orchestration.site` playbook that `site.yml` imports from the collection directory — so the steps can be run chained through `site.yml` or as separate invocations:

```bash
ansible-playbook --inventory inventory.yml prepare-<distro>.yml
ansible-playbook --inventory inventory.yml k3s.orchestration.site
```

Keeping them in the inventory is required, not cosmetic. `set_fact`/`group_by` (play scope) live only inside one process, so splitting the run dropped them. A playbook-adjacent `group_vars/all.yml` is not loaded for the imported `k3s.orchestration.site` play either, so under an external inventory (as CI uses) it silently produced an upstream-default k3s. Inventory vars avoid both traps. Custom inventories must carry these k3s vars and the `k3s_cluster` group (`children: server, agent`) themselves.

### Opt-in OIDC for the parent k3s API

This feature is **Unreleased** and is not in a tagged collection release yet. It requires the collection from `main` or a build of the current source checkout. The example requirements remain pinned to the released version; their normal pipelines do not import the new playbook. After installing the example requirements, install the unreleased collection explicitly:

```bash
ansible-galaxy collection install 'git+https://github.com/cozystack/ansible-cozystack.git,main' --force
```

Platform OIDC and API-server OIDC are separate settings. Set these variables in the `cluster` inventory group's `vars`:

```yaml
cozystack_oidc_enabled: true
cozystack_root_host: "example.org"
cozystack_tenant_root_ingress: true
```

Run the normal bootstrap/site workflow first, then invoke the parent API configuration separately:

```bash
ansible-playbook --inventory inventory.yml site.yml
ansible-playbook --inventory inventory.yml cozystack.installer.k3s_oidc
```

With the unreleased collection installed, the first command bootstraps k3s without OIDC arguments and enables platform OIDC during Cozystack installation. Storage, ingress routing, DNS and a trusted HTTPS certificate for `keycloak.example.org` must be available. The second command waits for matching issuer discovery and non-empty signing keys from every server before modifying any server. It then writes `/etc/rancher/k3s/config.yaml.d/90-cozystack-oidc.yaml`, restarts changed servers one at a time, and waits for each local API's `/readyz` before continuing. A failed preflight leaves every server unchanged; a failed rollout stops before the next server. If Cozystack and Keycloak are already installed and published, only the second command is needed.

The issuer defaults to `https://keycloak.<cozystack_root_host>/realms/cozy`. Set `cozystack_oidc_issuer` to override it when the published Keycloak issuer differs. The client is `kubernetes`, the username claim is `preferred_username`, and the group claim is `groups`. The optional `cozystack_kubeconfig_context` defaults to `default`; the readiness check uses `cozystack_kubeconfig`, defaulting to `/etc/rancher/k3s/k3s.yaml` on each server. The API address is explicitly `https://127.0.0.1:<api_port>` (`api_port` defaults to `6443`), so readiness cannot be satisfied by another server behind a load balancer.

The drop-in appends with `kube-apiserver-arg+`, preserving API arguments in the base configuration and surviving `k3s.orchestration` site/upgrade reruns. Existing OIDC flags, structured `authentication-config`, command-line or environment API-argument overrides, custom config paths, and later drop-ins that replace the argument list are rejected before rollout. Migrate those settings explicitly rather than mixing authentication mechanisms. This workflow requires systemd-managed k3s with its default configuration path and [k3s YAML drop-in support](https://docs.k3s.io/installation/configuration#value-merge-behavior); it does not configure other Kubernetes distributions.

Setting `cozystack_oidc_enabled: false` skips the parent API playbook: it does **not** remove the existing drop-in, disable API OIDC or restart k3s. Plan authentication removal separately. A normal rerun with unchanged content does not restart servers. In `--check` mode, enabled preflight still reads discovery, signing keys and local configuration, but no drop-in is written and no service is restarted.

The generic `cozystack.installer.site` playbook only enables the platform setting; it never changes the host Kubernetes control plane. On kubeadm, RKE2 or managed Kubernetes, configure API authentication using that distribution's supported procedure. Creating users and granting tenant or administrator RBAC are separate from enabling OIDC; keep an administrative client-certificate kubeconfig available during rollout.

## Important notes

### apiServerHost must be the internal IP

On cloud providers with NAT (OCI, AWS, GCP), nodes have internal IPs different from public IPs. KubeOVN validates the host IP against `NODE_IPS` and crashes if they don't match. Always use the IP visible on the node's network interface.

### Multi-master setup (kube-ovn RAFT)

Kube-ovn requires `MASTER_NODES` — a comma-separated list of all control-plane node IPs for OVN RAFT consensus. By default, the role auto-detects these IPs from the `server` inventory group host keys.

This works when host keys are internal IPs (the recommended inventory pattern):

```yaml
server:
  hosts:
    10.0.0.10:
      ansible_host: 203.0.113.10
    10.0.0.11:
      ansible_host: 203.0.113.11
```

If your inventory uses hostnames or non-IP host keys, set `cozystack_master_nodes` explicitly:

```yaml
cozystack_master_nodes: "10.0.0.10,10.0.0.11,10.0.0.12"
```

### Automatic Helm installation

The role installs Helm and the [helm-diff](https://github.com/databus23/helm-diff) plugin on the target node automatically. The `helm-diff` plugin enables true idempotency — repeated runs report no changes when the release is already up to date.

### Customizing variables

All k3s variables live in `examples/<distro>/inventory.yml`. The tuned defaults (`cozystack_k3s_server_args`, `cozystack_k3s_server_config_yaml`, and the composed `extra_server_args` / `server_config_yaml`) sit in the `cluster` group's `vars:` block — edit them there to change the base flags or CIDRs, and use `cozystack_k3s_extra_args` to append flags without touching the defaults (it is concatenated onto `extra_server_args`). These must stay at inventory scope: a playbook-adjacent `group_vars/all.yml` would not reach the `k3s.orchestration.site` play that `site.yml` imports, silently dropping the flags.

### Idempotency

All tasks are idempotent. Running the playbook multiple times produces no changes if the state is already correct. The `--check` mode is supported.

## License

Apache-2.0
