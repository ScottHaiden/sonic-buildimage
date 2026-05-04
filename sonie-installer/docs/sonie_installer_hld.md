# SONIE Installer HLD

## Table of Content
1.  [Scope](#1-scope)
2.  [Definitions/Abbreviations](#2-definitionsabbreviations)
3.  [Overview](#3-overview)
4.  [Requirements](#4-requirements)
5.  [Architecture Design](#5-architecture-design)
6.  [High-Level Design](#6-high-level-design)
7.  [SAI API](#7-sai-api)
8.  [Configuration and management](#8-configuration-and-management)
9.  [Warmboot and Fastboot Design Impact](#9-warmboot-and-fastboot-design-impact)
10. [Memory Consumption](#10-memory-consumption)
11. [Testing Requirements/Design](#11-testing-requirementsdesign)
12. [Open/Action items](#12-openaction-items)

### 1. Scope
This document describes the high-level design of the `sonie-installer`, a specialized installer for the SONIE (SONiC Initial Environment) recovery system. It covers the installation logic, partitioning strategy, bootloader configuration, and state machine used for A/B updates.

### 2. Definitions/Abbreviations
*   **SONIE**: SONiC Initial Environment (Recovery OS)
*   **ONIE**: Open Network Install Environment
*   **UKI**: Unified Kernel Image
*   **ESP**: EFI System Partition
*   **XBOOTLDR**: Extended Boot Loader Partition (used for SONIE/OS)
*   **GPT**: GUID Partition Table
*   **GRUB**: GRand Unified Bootloader

### 3. Overview
The `sonie-installer` is responsible for installing the SONIE recovery image onto the target storage device. It handles device detection, partitioning, payload extraction, and bootloader installation, ensuring a robust recovery environment that replaces ONIE and the main SONiC OS. It implements a state machine in GRUB to handle A/B partitioning and seamless updates.

### 4. Requirements
*   **UEFI Support**: The installer requires a UEFI-compliant platform (`/sys/firmware/efi/efivars` must exist).
*   **Start Environment**: Must run from ONIE, existing SONiC, or RAM-based SONIE environment.
*   **Storage**: Requires a block device capable of GPT partitioning.
*   **Privileges**: Must run as root.

### 5. Architecture Design
The installer architecture relies on shell scripts (`install.sh`, `default_platform.conf`) orchestrating standard Linux tools (`sgdisk`, `mkfs`, `grub-install`). It uses a specific partition layout to maintain the recovery OS alongside the main OS.

#### Partition Layout
*   **Partition 1 (ESP)**: FAT32, type `EF00`. Stores GRUB bootloader and environment.
*   **SONIE Partition**: FAT32/Ext4, type `EA00` (XBOOTLDR). Stores the SONIE UKI and potentially the main OS images during updates.

### 6. High-Level Design

#### 6.1 Logic Flow
The installation process follows a sequential flow: Environment Detection -> Config Loading -> Device Discovery -> Partitioning -> Payload Extraction -> Bootloader Setup.

```mermaid
graph TD
    Start[Start install.sh] --> DetectEnv{Detect Environment}
    DetectEnv -- ONIE --> SetONIEVars[Set ONIE paths]
    DetectEnv -- SONiC/SONIE --> SetGenericVars[Set Generic vars]
    DetectEnv -- Build --> BuildMode[Build Mode (Image Gen)]

    SetONIEVars --> LoadConfigs[Load Configs\n(machine.conf, platform.conf)]
    SetGenericVars --> LoadConfigs

    LoadConfigs --> CheckRoot{Is Root?}
    CheckRoot -- No --> Error[Exit 1]
    CheckRoot -- Yes --> DetectBlocking[Detect Block Device]

    DetectBlocking --> VerifyUEFI{Verify UEFI\n(/sys/firmware/efi/efivars)}
    VerifyUEFI -- Warning/Fail --> Exit[Exit]
    VerifyUEFI -- Exists --> CreatePart[Create/Verify Partitions]

    CreatePart --> EnsureESP[Ensure ESP (Part 1)]
    EnsureESP --> CreateSoniePart[Create SONIE Partition\n(Type EA00/XBOOTLDR)]

    CreateSoniePart --> MountPart[Mount SONIE Partition]
    MountPart --> ExtractPayload[Extract Payload\nUnzip boot/* from .zip]

    ExtractPayload --> InstallGRUB[Install GRUB to ESP]
    InstallGRUB --> GenConfig[Generate grub.cfg]

    GenConfig --> MergeConfig{Merge Existing Config?}
    MergeConfig -- Yes --> MergeLogic[Preserve SONIC_A/B entries]
    MergeLogic --> FinalizeConfig
    MergeConfig -- No --> FinalizeConfig

    FinalizeConfig --> End[Installation Complete]
```

#### 6.2 Data Flow & Dependencies
*   **Directory/File Conditions**:
    *   `/proc/mounts`: Used to detect RAM root (`rootfs`/`tmpfs`).
    *   `/etc/lsb-release`: Checked for `DISTRIB_ID=onie`.
    *   `/etc/machine.conf` or `/host/machine.conf`: Platform configuration source.
    *   `*.zip`: The installer looks for a zip payload in `SCRIPT_DIR` to extract.
    *   `default_platform.conf`: Sourced for platform-specific functions.
    *   `bootloader_state_machine.grub`: Sourced and appended to `grub.cfg`.

#### 6.3 Bootloader State Machine
The GRUB configuration implements a state machine to manage boot priorities between SONIE (Recovery) and SONiC (A/B slots).

```mermaid
stateDiagram-v2
    [*] --> LoadState
    LoadState --> ComputeState

    state "Compute State Logic" as ComputeState {
        direction LR
        CheckWarmboot: Warmboot?
        CheckInstall: Install Flag?
        CheckBootcount: Bootcount=0?
        CheckRollback: Rollback Preference?

        [*] --> CheckWarmboot
        CheckWarmboot --> BootSonie: No/Unset
        CheckWarmboot --> CheckInstall: No

        CheckInstall --> BootSonie: Yes
        CheckInstall --> CheckBootcount: No

        CheckBootcount --> BootSonie: Yes
        CheckBootcount --> CheckRollback: No

        CheckRollback --> BranchA: 0 (Prefer A)
        CheckRollback --> BranchB: 1 (Prefer B)

        BranchA --> SonicA: Bootcount=2
        BranchA --> SonicB: Bootcount=1

        BranchB --> SonicB: Bootcount=2
        BranchB --> SonicA: Bootcount=1
    }

    BootSonie --> [*]: Default=SONIE
    SonicA --> [*]: "Default=SONIC_A\n(Decr Bootcount)"
    SonicB --> [*]: "Default=SONIC_B\n(Decr Bootcount)"
```

**State Variables (stored in `sonie_env` on ESP):**
*   `warmboot_env`: Forces boot to SONIE if set.
*   `install_env`: Forces boot to SONIE if set (used during updates).
*   `bootcount_env`: 3-state counter (0=Recovery, 1, 2). Decrements on successful boot selection.
*   `rollback_env`: Determines preference order (0 = A then B, 1 = B then A).

### 7. SAI API
N/A - This feature is an installer/bootloader component and does not interact with SAI.

### 8. Configuration and management
*   **CLI**: N/A
*   **Config DB**: N/A
*   **Files**:
    *   Input: `machine.conf`, `platform.conf`
    *   Output: `grub.cfg`, `sonie_env` (GRUB environment block)

### 9. Warmboot and Fastboot Design Impact
The installer itself runs offline (or during ONIE/Recovery). The bootloader logic supports `warmboot_env` flag to strictly control boot targets, ensuring that a warm reboot can be directed back to valid images or recovery as needed.

### 10. Memory Consumption
Minimal. Runs standard Linux shell commands.

### 11. Testing Requirements/Design
#### 11.1 Unit Test cases
*   Verify `install.sh` logic using mocks (as seen in `tests/test_installer_sonie_logic.sh`).
*   Verify `bootloader_state_machine.grub` logic by simulating GRUB environment variables.

#### 11.2 System Test cases
*   **Fresh Install**: Install on a blank disk via ONIE. Verify partition creation and boot.
*   **Re-install/Update**: Install over existing SONiC. Verify preservation of A/B partitions.
*   **State Machine**: Manually manipulate `sonie_env` and verify boot selection (A vs B vs Recovery).

### 12. Open/Action items
*   None.
