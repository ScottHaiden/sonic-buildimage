# HLD - Populating machine.conf via UEFI SMBIOS

## 1. Scope

This document describes the High-Level Design for a discovery and recovery
mechanism using UEFI SMBIOS tables to dynamically populate the
`/host/machine.conf` file. This mechanism applies to both SONiC (if
`/host/machine.conf` is missing on first boot or becomes absent) and SONIE (to
populate a bare recovery environment out-of-the-box). By using UEFI SMBIOS
tables and vendor plugins, the system provides a standardized, platform-agnostic
way to construct hardware configuration without relying on external database
lookups or hardcoded per-platform image builds.

## 2. Definitions/Abbreviations
*   **SMBIOS**: System Management BIOS
*   **DMI**: Desktop Management Interface (often used interchangeably with
    SMBIOS)
*   **sysfs**: Linux virtual filesystem providing kernel object interfaces
*   **SONIE**: SONiC Install Environment (Recovery OS)

## 3. Overview & Background

Traditionally, SONiC relies on hardcoded static configurations being placed on
the system by some means, or platform-specific image builds. By reading UEFI
SMBIOS tables, a generic SONIE or SONiC image can discover its platform identity
dynamically and populate `/host/machine.conf` itself. This enables a single
image to support multiple platforms from various vendors and removes a
dependency on ONIE to install the system.

### 3.1 UEFI SMBIOS Background

The Unified Extensible Firmware Interface (UEFI) specification defines a
standard interface between platform firmware and the operating system. One of
the key structures it provides is the **System Management BIOS (SMBIOS)** table.

SMBIOS tables describe the hardware configuration of the platform. Key types
include:
*   **Type 1 (System Information)**: Product Name, SKU, Serial Number, UUID.
*   **Type 2 (Baseboard/Module Information)**: Manufacturer, Product Name (often
    for the motherboard).
*   **Type 3 (Chassis Information)**: Enclosure Type, Vendor.
*   **Type 11 (OEM Strings)**: Custom strings defined by the vendor/OEM.

For reference, the outdated ONIE specification is located
[here](https://opencomputeproject.github.io/onie/design-spec/x86_hw_requirements.html#system-bios-and-the-smbios-dmi-standard).

### 3.2 Interaction with the Operating System

1.  **UEFI Handoff**: During boot, the UEFI firmware creates SMBIOS tables in
    RAM. It passes a pointer to these tables via the UEFI Configuration Table.
2.  **Kernel Parsing**: The Linux kernel locates the tables and parses them into
    the DMI (Desktop Management Interface) subsystem.
3.  **Sysfs Exposure**: The kernel exposes parsed fields via `sysfs` at
    `/sys/class/dmi/id/` and raw SMBIOS table entries at
    `/sys/firmware/dmi/entries/`. Exposing `/sys/firmware/dmi/entries/` requires
    the `dmi-sysfs` kernel module to be loaded before user space reads raw
    entries.
4.  **User Space Consumption**: Early-boot services read
    `/sys/class/dmi/id/chassis_vendor` to select a vendor plugin, which may in
    turn read DMI/SMBIOS entries or vendor EEPROM interfaces to further identify
    the platform.

### 3.3 Functional Architecture Diagram

```mermaid
graph TD
    subgraph Firmware ["Platform Firmware"]
        UEFI[UEFI Firmware] -->|Generates| SMB[SMBIOS Tables]
    end

    subgraph Kernel ["Linux Kernel"]
        CFG[UEFI Configuration Table] -->|Pointer to| SMB
        DMI[DMI Subsystem] -->|Parses| SMB
        SYS["sysfs: /sys/class/dmi/id/chassis_vendor"] -->|Exposes| DMI
    end

    subgraph UserSpace ["SONiC / SONIE (User Space)"]
        SYS -->|Read Vendor| SCR["generate_machine_conf.py"]
        SCR -->|Loads & Matches| FAC["MachineConfPluginFactory"]
        FAC -->|Instantiates| CB["Vendor MachineConfPlugin"]
        FAC -->|Atomic Write| CONF["/host/machine.conf"]
    end
```

### 3.4 Platform Discovery Flow Chart

```mermaid
graph TD
    Start([Start Discovery]) --> CheckExists{"/host/machine.conf\nexists?"}
    CheckExists -- Yes --> Skip([Skip / Success])
    CheckExists -- No --> CheckCmdline{"Check /proc/cmdline for\nonie_platform or aboot_platform?"}
    CheckCmdline -- Found --> WriteConf["Write atomically to\n/host/machine.conf"]
    CheckCmdline -- Not Found --> ReadVendor["Read /sys/class/dmi/id/chassis_vendor"]

    ReadVendor --> LoadPlugins["Import plugins from\n/usr/share/sonic/platform_plugins/*/"]
    LoadPlugins --> LocatePlugin["Match via Factory Registry\n(normalized SMBIOS strings)"]
    LocatePlugin --> CheckPlugin{"Match Found?"}

    CheckPlugin -- Yes --> RunPlugin["Instantiate plugin & call\npopulate_machine_conf()"]
    RunPlugin --> WriteConf
    WriteConf --> EndSuccess([Success])

    CheckPlugin -- No --> EndFail([Fail])
```

## 4. Requirements

*   **Idempotency**: Preserve `/host/machine.conf` if it already exists; never
    overwrite an existing configuration during discovery.
*   **Command Line Override**: Allow overriding discovery via kernel command
    line parameters (`onie_platform=...`, `aboot_platform=...`).
*   **Lightweight Extraction & Lazy Probing**: Read
    `/sys/class/dmi/id/chassis_vendor` (sysfs) to identify the vendor if no
    override is present. Importing and registering plugins must not instantiate
    hardware-probing code or import vendor platform libraries on non-matching
    hardware.
*   **Vendor Delegation & Isolation**: Delegate platform-specific discovery to
    vendor-provided plugins, isolating load failures in one vendor plugin so
    they do not block discovery for other vendors.
*   **Safe Formatting & Atomic Writes**: Allow spaces in values (e.g.,
    `onie_vendor=Example Vendor` or space-separated lists), reject malformed
    keys and line breaks, omit empty/unset non-platform properties, and write
    `/host/machine.conf` atomically with `0644` permissions so errors or power
    loss never leave a partial config behind.

## 5. High-Level Design

### 5.1 Proposed Mapping

The discovery script reads the SMBIOS Type 3 Chassis Vendor to select a
registered vendor plugin, then delegates to that plugin to populate
`/host/machine.conf` fields:

| Variable | Source | Note |
| :--- | :--- | :--- |
| `onie_platform` | Vendor Callback (`get_onie_platform`) | Required; discovery fails without writing if empty/`None` |
| `onie_vendor` | Vendor Callback (`get_onie_vendor`) | Typically matches SMBIOS Type 3 `chassis_vendor` (may contain spaces, e.g., `Example Vendor`) |
| `onie_machine` | Vendor Callback (`get_onie_machine`) | Omitted if empty |
| `onie_arch` | Vendor Callback (`get_onie_arch`) | Omitted if empty |
| `onie_machine_rev` | Vendor Callback (`get_onie_machine_rev`) | Omitted if empty |
| `onie_switch_asic` | Vendor Callback (`get_onie_switch_asic`) | Omitted if empty |
| `onie_version` | Vendor Callback (`get_onie_version`) | Omitted if empty |
| `onie_base_mac` | Vendor Callback (`get_onie_base_mac`) | Optional; omitted if `None`/empty |
| Additional keys | Vendor Callback (`get_optional_properties`) | Optional extra `key=value` pairs; omitted if empty |

#### 5.1.1 Command Line Overrides

If `/proc/cmdline` contains `onie_platform=...` or `aboot_platform=...` with a
non-empty value, the discovery script honors those values over SMBIOS discovery
and writes them atomically to `/host/machine.conf`. This is used for emulation
(such as VS platforms) and debugging image builds when target hardware is not
available.

#### 5.1.2 `machine.conf` Format

Entries are written unquoted as `key=value\n` (matching existing ONIE/SONiC
`machine.conf` conventions and Python parsers such as
`sonic_py_common.device_info.get_machine_info()`, which do not strip quotes):

*   **Keys** must be non-empty and must not contain `=` or whitespace.
*   **Values** may contain spaces, but must not contain `\r` or `\n`.

> **Note:** Because values such as `onie_vendor=Example Vendor` or
> `onie_disco_ntpsrv=192.168.0.1 192.168.0.2` may contain spaces, shell scripts
> reading `/host/machine.conf` should parse `key=value` lines directly rather
> than naively sourcing the file with `.` or `source`. Updating individual
> downstream consumers is outside the scope of this document.

### 5.2 Vendor Callback Mechanism

Once `chassis_vendor` is read from SMBIOS Type 3
(`/sys/class/dmi/id/chassis_vendor`), the discovery script imports all installed
vendor plugins so they self-register with `MachineConfPluginFactory`, then looks
up the plugin matching the normalized SMBIOS string.

#### 5.2.1 Plugin Location & Installation

Plugins are located under `/usr/share/sonic/platform_plugins/`:
`/usr/share/sonic/platform_plugins/${vendor}/machine_conf_plugin.py`

> **Note:** `platform_plugins` is proposed instead of
> `/usr/share/sonic/platform` because `sonic_py_common.device_info` treats that
> directory's existence as a container bind-mount indicator, breaking host-side
> platform and HwSKU resolution if present on the host.

**Installation Requirements**:
*   **Framework Module**: `machine_conf_plugin_base.py` must be installed
    directly in the base image so both the discovery script and vendor plugins
    can import and run it before any platform-specific modules are loaded. (When
    moved into `sonic-platform-common`, this module can migrate to
    `sonic_platform_base.machine_conf_plugin_base`.)
*   **Pre-installed**: Plugins must be pre-installed in the generic image to
    enable out-of-the-box discovery without network or runtime package
    installation dependencies.
*   **Lazy Vendor Imports**: Plugins should defer importing vendor-specific
    hardware packages (e.g., `example_vendor.platform`) until `__init__()` so
    that importing all plugins during registration succeeds on non-matching
    hardware.
*   **Source Origin & Build Integration**: Plugins are maintained in
    `sonic-buildimage` (e.g., `files/image_config/platform/` or the
    corresponding vendor platform module source/submodule) and installed to
    `/usr/share/sonic/platform_plugins/${vendor}/machine_conf_plugin.py` during
    both SONiC (`files/build_templates/sonic_debian_extension.j2`) and SONIE
    recovery (`recovery_image_build.sh`) image assembly.

#### 5.2.2 Plugin Interface

Plugins inherit from `MachineConfPlugin(ABC)`. `get_match_strings()` is a
`@classmethod` so the factory can register SMBIOS match strings without
instantiating hardware-probing plugins on non-matching platforms:

```python
from abc import ABC, abstractmethod
from typing import Optional


class MachineConfPlugin(ABC):
    """Abstract base class for vendor-specific platform discovery plugins."""

    @abstractmethod
    def get_onie_platform(self) -> Optional[str]:
        """Returns the onie_platform string (e.g., 'x86_64-google-toggle')."""

    @abstractmethod
    def get_onie_vendor(self) -> str:
        """Returns the onie_vendor string (e.g., 'Example Vendor')."""

    @abstractmethod
    def get_onie_machine(self) -> str:
        """Returns the onie_machine string (e.g., 'toggle')."""

    @abstractmethod
    def get_onie_arch(self) -> str:
        """Returns the onie_arch string (e.g., 'x86_64')."""

    @abstractmethod
    def get_onie_machine_rev(self) -> str:
        """Returns the onie_machine_rev string (e.g., '0')."""

    @abstractmethod
    def get_onie_switch_asic(self) -> str:
        """Returns the onie_switch_asic string (e.g., 'mlnx')."""

    @abstractmethod
    def get_onie_version(self) -> str:
        """Returns the onie_version string (e.g., '2021.11')."""

    @classmethod
    @abstractmethod
    def get_match_strings(cls) -> list[str]:
        """Returns a list of SMBIOS strings this plugin matches against.

        Defined as a classmethod so plugins can be registered without
        instantiating hardware-probing code on non-matching platforms.
        """

    def get_onie_base_mac(self) -> Optional[str]:
        """Optionally returns the base MAC address, or None if unavailable."""
        return None

    def get_optional_properties(self) -> dict[str, str]:
        """Optionally returns additional key-value pairs for machine.conf."""
        return {}
```

#### 5.2.3 Factory Class, Registration & Atomic Writer

`MachineConfPluginFactory` manages vendor plugin registration, SMBIOS lookup,
and writing `/host/machine.conf`:

*   **Normalization**: SMBIOS strings are normalized before registration and
    lookup so minor case or whitespace differences do not prevent a match.
*   **Registration**: `register_plugin()` reads `get_match_strings()` without
    instantiating the plugin, rejecting empty vendor names, empty match strings,
    or conflicting matches across vendors before updating the registry.
*   **Atomic Write**: Ensures `/host/machine.conf` is fully populated and
    prepared before being `rename`d into place, so it does not accidentally
    create a partial or empty `machine.conf`.

```python
import pathlib
from typing import Iterable


def resolve_machine_conf_path(
    target_path: pathlib.Path = pathlib.Path("/"),
) -> pathlib.Path:
    """Returns the full path to host/machine.conf under target_path."""
    ...


def format_machine_conf(entries: Iterable[tuple[str, str]]) -> list[str]:
    """Validates and formats key/value entries as machine.conf lines."""
    ...


def write_machine_conf_atomic(
    conf_path: pathlib.Path, entries: Iterable[tuple[str, str]]
) -> None:
    """Formats entries, prepares the complete file, and renames it into place."""
    ...


class MachineConfPluginFactory:
    """Registry and writer for vendor-specific MachineConfPlugin classes."""

    _plugins: dict[str, type[MachineConfPlugin]] = {}
    _string_to_vendor: dict[str, str] = {}

    @classmethod
    def register_plugin(
        cls, vendor_name: str, plugin_cls: type[MachineConfPlugin]
    ) -> None:
        """Registers plugin_cls under its normalized vendor name and SMBIOS
        match strings (via get_match_strings(), without instantiating it).
        Raises ValueError on empty values or conflicts with another vendor.
        """
        ...

    @classmethod
    def get_plugin(cls, vendor_name: str) -> MachineConfPlugin:
        """Instantiates and returns the registered plugin for vendor_name."""
        ...

    @classmethod
    def get_plugin_for_smbios_string(cls, smbios_val: str) -> MachineConfPlugin:
        """Looks up a normalized SMBIOS string and returns a plugin instance."""
        ...

    @classmethod
    def populate_machine_conf(
        cls,
        vendor_name: str,
        target_path: pathlib.Path = pathlib.Path("/"),
    ) -> bool:
        """Collects properties from the vendor's plugin, requires onie_platform,
        omits empty fields, and writes host/machine.conf atomically under
        target_path. Returns True on success, False otherwise.
        """
        ...
```

#### 5.2.4 Fallback Mechanism

If no vendor plugin matches, or if the matched plugin fails, the script exits
non-zero without creating `/host/machine.conf` and logs the error to `stderr`
(forwarded to `journal+console`). The system will fail to load platform drivers;
out-of-band communication with the device via the CPU complex *should* remain
available.

#### 5.2.5 Example: Vendor Platform Plugin

Here is an example of what a plugin for the `vs` platform looks like:

```python
# /usr/share/sonic/platform_plugins/vs/machine_conf_plugin.py
from machine_conf_plugin_base import MachineConfPlugin, MachineConfPluginFactory


class VsMachineConfPlugin(MachineConfPlugin):
    def get_onie_platform(self) -> str:
        return "x86_64-kvm_x86_64-r0"

    def get_onie_vendor(self) -> str:
        return "vs"

    def get_onie_machine(self) -> str:
        return "kvm_x86_64"

    def get_onie_arch(self) -> str:
        return "x86_64"

    def get_onie_machine_rev(self) -> str:
        return "0"

    def get_onie_switch_asic(self) -> str:
        return "kvm"

    def get_onie_version(self) -> str:
        return "2021.11"

    @classmethod
    def get_match_strings(cls) -> list[str]:
        return ["KVM", "Virtual Switch", "QEMU", "OVMF"]

    def get_optional_properties(self) -> dict[str, str]:
        return {"optional_key": "optional_value"}


# Register the plugin at import time
MachineConfPluginFactory.register_plugin("vs", VsMachineConfPlugin)
```

**Hardware Plugin Guidelines**:
Hardware-backed vendor plugins (for example, matching and registering
`"Example Vendor"` and returning `onie_vendor="Example Vendor"`) should
import vendor-specific platform libraries (e.g., `example_vendor.platform`)
lazily inside `__init__()` rather than at module import time, read SMBIOS/DMI or
system EEPROM metadata only once instantiated, return the canonical
`onie_platform` name matching `/usr/share/sonic/device/`, and return `None` or
`""` for unavailable optional fields.

### 5.3 Integration Point

The mechanism supports both SONIE recovery environments and standard SONiC
boots:

#### 5.3.1 During OS Installation (Recovery OS Mode)

In environments where ONIE is present (traditional ONIE installations),
discovery via SMBIOS is unnecessary because ONIE already supplies platform
identifiers via the environment (e.g., `$onie_platform`) or `/etc/machine.conf`.

When booting a generic/bare recovery environment (SONIE) without ONIE,
`generate-machine-conf.service` populates `/host/machine.conf` early during
SONIE boot. The OS installer (`installer/install.sh`) then reads
`/host/machine.conf` and copies it into the installed target slot.

#### 5.3.2 During OS Boot

`/usr/local/bin/generate_machine_conf.py` runs early in the boot sequence via
`generate-machine-conf.service` to ensure `/host/machine.conf` exists. The
example pseudocode below illustrates the discovery flow:

```python
# Example pseudocode for generate_machine_conf.py

CONF_FILE = "/host/machine.conf"
DMI_VENDOR_FILE = "/sys/class/dmi/id/chassis_vendor"
PLUGIN_GLOB = "/usr/share/sonic/platform_plugins/*/machine_conf_plugin.py"


def main():
    if exists(CONF_FILE):
        return 0

    overrides = read_cmdline_overrides("/proc/cmdline")
    if overrides:
        write_machine_conf_atomic(CONF_FILE, overrides)
        return 0

    smbios_vendor = read_trimmed(DMI_VENDOR_FILE)
    if not smbios_vendor:
        return 1

    # Import installed plugins so they self-register, isolating failures
    # in individual plugins so they do not block other vendors.
    for plugin_path in find_plugins(PLUGIN_GLOB):
        try_import_plugin(plugin_path)

    try:
        plugin = MachineConfPluginFactory.get_plugin_for_smbios_string(
            smbios_vendor
        )
        ok = MachineConfPluginFactory.populate_machine_conf(
            plugin.get_onie_vendor()
        )
        return 0 if ok else 1
    except ValueError:
        return 1
```

**Systemd Unit (`generate-machine-conf.service`)**:

```ini
[Unit]
Description=Generate /host/machine.conf via vendor platform detection plugin
DefaultDependencies=no
ConditionPathExists=!/host/machine.conf
After=local-fs.target systemd-modules-load.service systemd-udevd.service
Before=sysinit.target shutdown.target rc-local.service
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/sbin/modprobe dmi-sysfs
ExecStart=/usr/local/bin/generate_machine_conf.py
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=sysinit.target
```

*   `ExecStartPre=-/sbin/modprobe dmi-sysfs` ensures `/sys/firmware/dmi/entries/`
    is populated before plugins read raw SMBIOS tables.
*   Early-boot platform services that inspect `/host/machine.conf` (such as
    vendor console-configuration or EFI variable enrollment services) order
    `After=generate-machine-conf.service` and gate on
    `ConditionPathExists=/host/machine.conf`.
*   `rc.local` also retains a fallback invocation of
    `/usr/local/bin/generate_machine_conf.py` if `/host/machine.conf` is still
    absent after ONIE partition extraction and kernel command-line checks.

## 6. Verification Plan

### 6.1 Unit Testing

Automated unit tests cover the framework, vendor plugins, and discovery
dispatcher (`files/image_config/platform/generate_machine_conf_test.py`):

*   **Framework & Registration (`MachineConfPluginBaseTest`)**:
    *   ABC enforcement prevents instantiating incomplete plugin subclasses.
    *   SMBIOS string normalization trims leading/trailing whitespace, collapses
        internal whitespace runs, and lowercases strings.
    *   `register_plugin()` registers a plugin via `get_match_strings()` without
        instantiating the plugin class; instantiation occurs only once upon
        matching and calling `populate_machine_conf(..., plugin=plugin)`.
    *   Conflicting match strings across vendors raise `ValueError`
        transactionally without leaving partial entries in `_plugins` or
        `_string_to_vendor`.
    *   `resolve_machine_conf_path()` resolves default `/`, explicit
        `Path("/")`, and custom `Path("/mnt/target")` prefixes.
*   **Sanitization & Atomic Writes**:
    *   Content sanitization: Ensure that spaces are preserved in values, and
        that empty keys, keys containing `=` or whitespace, and values
        containing newlines are all rejected.
    *   `populate_machine_conf()` writes all populated fields (including values
        with spaces) with file mode `0o644` and omits empty/`None` non-platform
        and optional properties.
    *   Missing or empty `onie_platform` returns `False` without creating
        `machine.conf`.
    *   An exception raised partway through reading plugin getters logs an error
        to `stderr`, returns `False`, and leaves neither `machine.conf` nor any
        partially constructed machine.conf tempfile behind.
*   **Vendor Plugins**:
    *   Importing a vendor plugin module succeeds and registers its expected
        SMBIOS match strings (e.g., `"Example Vendor"`) even when the
        vendor's hardware Python package is absent.
    *   With mocked vendor platform/EEPROM libraries (e.g.,
        `example_vendor.platform`), `populate_machine_conf()` writes the expected
        `onie_platform`, `onie_vendor` (e.g., `onie_vendor=Example Vendor`),
        and populated hardware/optional fields, omitting empty fields.
*   **Discovery Script & Precedence (`GenerateMachineConfDispatcherTest`)**:
    *   Existing `machine.conf` is left untouched (exit `0`).
    *   Kernel command line override (`onie_platform=` / `aboot_platform=`) takes
        precedence over SMBIOS `chassis_vendor` and writes machine conf properly
        (exit `0`).
    *   Dynamic glob discovery loads plugins in sorted order, logs and isolates
        a plugin that raises during import, ensuring that a broken plugin
        doesn't interfere with the operation of other plugins.
    *   If SMBIOS vendor matches no plugins, returns exit `1` with an error on
        `stderr`.

### 6.2 System & Hardware Verification

*   **Fresh Boot (SONiC & SONIE)**: Boot a generic image with no
    `/host/machine.conf` on supported hardware (e.g., a switch with DMI
    `chassis_vendor` = `Example Vendor`). Confirm `dmi-sysfs` loads,
    `generate-machine-conf.service` exits `0`, and `/host/machine.conf` is
    created atomically with mode `0644` and accurate fields (including
    `onie_vendor=Example Vendor`).
*   **Idempotency**: Reboot with an existing `/host/machine.conf` (or a
    customized one) and confirm `ConditionPathExists=!/host/machine.conf` skips
    the service and leaves the file unmodified.
*   **Command Line Override**: Boot with an explicit `onie_platform=<override>`
    (or `aboot_platform=`) on the kernel command line and verify it overrides
    SMBIOS discovery and writes `/host/machine.conf`.
*   **End-to-End SONIE Install**: Boot SONIE on a blank disk so
    `generate-machine-conf.service` populates `/host/machine.conf`, run
    `installer/install.sh` to install SONiC, reboot into the installed OS, and
    confirm `/host/machine.conf` was propagated and the platform initializes
    cleanly.
*   **Downstream Early-Boot Consumers**: Verify services ordered
    `After=generate-machine-conf.service` (e.g., vendor console-configuration or
    EFI variable enrollment services) start successfully after
    `/host/machine.conf` is generated, including when values contain spaces
    (e.g., `onie_vendor=Example Vendor`).
*   **Failure & Unmatched Vendor Behavior**: Boot on hardware with an unmatched
    `chassis_vendor` (or a temporarily broken plugin alongside a valid one) and
    verify: (a) a broken unrelated plugin does not prevent a valid plugin from
    matching, and (b) an unmatched vendor logs a clear error, exits non-zero,
    leaves no partial `/host/machine.conf`, and keeps out-of-band CPU/console
    access usable.

### 6.3 Open / Future Considerations

*   **Upstream Module Location**: Move `machine_conf_plugin_base.py` into
    `sonic-platform-common` under `sonic_platform_base.machine_conf_plugin_base`
    once the interface stabilizes upstream.
*   **Vendor Package Dependencies**: Define how vendor-specific runtime
    dependencies (such as `example_vendor.platform` or other EEPROM/platform
    libraries) are packaged or lazily installed in multi-vendor generic images
    without bloating or conflicting across vendors.
