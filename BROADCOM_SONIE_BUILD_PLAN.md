# Broadcom SONiC + SONIE Build Plan (Jetski Handoff)

> Self-contained plan for making `target/sonic-broadcom.bin` and `target/sonie-broadcom.bin` build cleanly on the rebased `sonie-upstreaming-mk1` branches. Intended to be picked up directly by a fresh Jetski session in `/usr/local/google/home/scotthaiden/Documents/GitRepos/sonic/upstream/workdir`.

---

## 1. Current Repository State

### Superproject: `sonic-buildimage` (`/usr/local/google/home/scotthaiden/Documents/GitRepos/sonic/upstream/workdir`)
- **Branch**: `sonie-upstreaming-mk1` (tracking `scotthaiden/sonie-upstreaming-mk1`) at `83198c8ae2` (`95` commits ahead of `sonic-net/master` `3ba7215f64`).
- **Remotes**:
  - `sonic-net`: `https://github.com/sonic-net/sonic-buildimage.git` (upstream master = `3ba7215f64`)
  - `origin`: `sso://nss/third_party/sonic-buildimage.git/` (internal NSS mirror, `origin/master` = `51b0485e7e`)
  - `scotthaiden`: `git@github.com:ScottHaiden/sonic-buildimage.git` (branch: `sonie-upstreaming-mk1`)
- **Feature tags on `sonie-upstreaming-mk1`**:
  - `sonic-net-master-do-not-submit` → `aa760caf92`
  - `sonic-net-master-secure-boot-stuff` → `5fdb3d6e0d`
  - `sonic-net-master-sonie-core` → `a3ce964b03`
  - `sonic-net-master-bootz-provisioning-configwriter` → `8d87219adc`
  - `sonic-net-master-multipartition` → `4ac651d022`
  - `sonic-net-master-sonie-self-upgrade` → `51bf1d14a8`
  - `sonic-net-master-secure-boot-install-verify` → `83198c8ae2`
- **Commit tracking CSVs**:
  - `sonie_commits.csv` (`137` rows: `94` cherry-picked, `43` deferred/skipped) and `sonic_utilities_sonie_commits.csv` (`38` rows: `27` cherry-picked, `11` deferred/skipped).
- **Untracked / working tree state**:
  - `.platform` and `.arch` do not exist yet (`make configure PLATFORM=broadcom` has not been run).
  - `sonic-slave-trixie/files/` and `BROADCOM_SONIE_BUILD_PLAN.md` are untracked.
  - Non-`sonic-utilities` submodules are already synced to `sonic-net/master` pointers; `src/sonic-utilities` shows `M` intentionally because it is checked out to its own `sonie-upstreaming-mk1` branch.

### Submodule: `src/sonic-utilities`
- **Branch**: `sonie-upstreaming-mk1` (tracking `scotthaiden/sonie-upstreaming-mk1`) at `62211a19` (`27` commits ahead of `origin/master` `7902b31e`).
- **Remotes**:
  - `origin`: `https://github.com/sonic-net/sonic-utilities`
  - `nss`: `sso://nss/third_party/sonic-utilities`
  - `scotthaiden`: `git@github.com:ScottHaiden/sonic-utilities.git` (branch: `sonie-upstreaming-mk1`)
- **Feature tags on `sonie-upstreaming-mk1`**:
  - `sonic-net-master-platform-info` → `26e54a34`
  - `sonic-net-master-secure-boot-install-verify` → `dd228596`
  - `sonic-net-master-sonie-core` → `8d36647a`
  - `sonic-net-master-multipartition` → `7abc2768`
  - `sonic-net-master-sonie-self-upgrade` → `62211a19`

### Operational Constraints for Future Sessions
- **Never reset or overwrite `src/sonic-utilities`** when updating submodules (do not run a bare `git submodule update`).
- **Python style**: All SONIE Python files must use 4-space indentation (not 2-space).
- **Git pushes to `scotthaiden`**: Require interactive gnubby touch; provide push commands to the user instead of executing `git push` to GitHub directly.
- **`GIT_EDITOR=false`**: Set in the shell environment; pass `GIT_EDITOR=true` for commands that launch an editor (such as `git rebase --continue`) or use `-m` / `--no-edit` for commits.
- **Do not commit this file** (`BROADCOM_SONIE_BUILD_PLAN.md`) into upstream PR commits.

---

## 2. Open Decisions to Confirm Before Executing

1. **Bootloader target**: Should `sonie-broadcom.bin` and `sonic-broadcom.bin` target `TARGET_BOOTLOADER=systemd-boot` only, or must `TARGET_BOOTLOADER=grub` also build cleanly?
2. **Signing mode**: Start build verification with `SECURE_UPGRADE_MODE=no_sign` (default) or `SECURE_UPGRADE_MODE=dev` (with local dev cert/key)?
3. **SONIE UKI contents**: Keep `rules/sonie-uki.mk` with its current 4 dockers + `$(SONIC_ONE_IMAGE)_INSTALLS`/`LAZY_INSTALLS`, or also include `$(BRCM_OPENNSL_KERNEL)` (`LAZY_BUILD_INSTALLS`) / deferred Arista platform modules (`sonie_commits.csv` #16 and #35)?
4. **Build scope & caching**: Is `NOBOOKWORM=1` acceptable for Trixie-only Broadcom builds, and is a local/remote DPKG cache configured?

---

## 3. Implementation Plan

### Phase 1: Workspace Configuration

1. **Verify submodule state** (non-`sonic-utilities` submodules are already synced to `sonic-net/master`; confirm `git -C src/sonic-utilities status -sb` shows `sonie-upstreaming-mk1` at `62211a19`).
2. **Configure Broadcom platform**:
   ```bash
   NOBOOKWORM=1 make configure PLATFORM=broadcom
   ```

---

### Phase 2: Fix Blockers for `target/sonic-broadcom.bin` (and Shared by `sonie-broadcom.bin`)

1. **Fix `Bootloader.__init__` backward-incompatible signature in `src/sonic-utilities` (guaranteed `pytest` failure during wheel build)**
   - **Root cause**: `rules/sonic-utilities.mk` runs `pytest` when building `target/python-wheels/trixie/sonic_utilities-1.2-py3-none-any.whl`. Currently `Bootloader.__init__(self, *, allow_duplicate_versions: bool | None)` (`src/sonic-utilities/sonic_installer/bootloader/bootloader.py:29`) and `OnieInstallerBootloader.__init__` (`src/sonic-utilities/sonic_installer/bootloader/onie.py:23`) have no default value for `allow_duplicate_versions`.
   - **Affected upstream callers & tests (all raise `TypeError`)**:
     - `src/sonic-utilities/tests/installer_bootloader_bmc_uboot_test.py` (11 calls to `BmcUbootBootloader()` and `loader.get_bootloader()`)
     - `src/sonic-utilities/tests/test_get_installed_images_preserves_slot_ordering.py` (8 calls to `UbootBootloader()`)
     - `src/sonic-utilities/sonic_installer/secure_boot_db.py:324` (`get_bootloader().get_installed_images()`)
     - `src/sonic-utilities/scripts/sonic-kdump-config:86,103` (`get_bootloader()`)
   - **Also check**: `src/sonic-utilities/tests/installer_bootloader_bootloader_test.py:155-191` mocks `AbootBootloader`, `UbootBootloader`, `SonieGrubBootloader`, `GrubBootloader`, `SystemdBootBootloader`, but does not mock `BmcUbootBootloader.detect`.
   - **Fix**:
     - Default `allow_duplicate_versions: bool | None = None` in `Bootloader.__init__` and every subclass (`OnieInstallerBootloader`, `AbootBootloader`, `GrubBootloader`, `UbootBootloader`, `SonieGrubBootloader`, `SystemdBootBootloader`, `NullBootloader`; `BmcUbootBootloader` inherits `OnieInstallerBootloader.__init__`).
     - Patch `BmcUbootBootloader.detect` (return `False`) in `tests/installer_bootloader_bootloader_test.py`.

2. **Fix Stage-1 `FILESYSTEM_ROOT` reuse crash and systemd symlink bugs in `build_debian.sh`**
   - **Root cause**: `platform/broadcom/one-image.mk` sets `$(SONIC_ONE_IMAGE)_MACHINE = broadcom` and `$(SONIC_ONE_IMAGE)_DEPENDENT_MACHINE = broadcom-dnx broadcom-legacy-th`. That produces 3 Stage-1 RFS targets that all share `FILESYSTEM_ROOT=./fsroot`. `build_debian.sh:165-166` currently skips cleanup and `debootstrap` when `$FILESYSTEM_ROOT/etc/debian_version` exists, causing the 2nd RFS target (or any rebuild) to fall through into `useradd -G sudo,docker $USERNAME` (line 426) and abort under `set -e` with `useradd: user 'admin' already exists` (plus duplicate `/etc/hosts` / `/etc/fstab` lines and `ln -s` `File exists` failures).
   - **Fix**:
     - Always unmount (`unmount-recursively "${FILESYSTEM_ROOT}" || true`) and `sudo rm -rf "$FILESYSTEM_ROOT"` before Stage-1 `debootstrap` (matching upstream `sonic-net/master`).
     - Add `sudo mkdir -p "${FILESYSTEM_ROOT}/lib/systemd/system/local-fs.target.wants/"` before linking `var-log-tmp.mount` (`build_debian.sh:682-684`), and change `ln -s` to `ln -sf` on lines 672–684.

3. **Remove extraneous RAW and KVM image generation from `build_onie_image()` in `build_image.sh`**
   - **Root cause**: `build_image.sh:331-390` runs RAW disk creation (`fallocate` 8 GB + loop-mounting + executing the installer in `build` mode) and KVM image creation (referencing already-unset `$PASSWORD` plus `generate_kvm_image 4` / `6`) inside `build_onie_image()` (`IMAGE_TYPE=onie`). Upstream `sonic-net/master` only runs `generate_onie_installer_image` for `IMAGE_TYPE=onie` (`raw` and `kvm` are separate `IMAGE_TYPE`s). Inside a slave container, loop mounts and an 8 GB raw partition sized below Broadcom's full Docker store will fail `target/sonic-broadcom.bin`.
   - **Fix**: Trim `build_onie_image()` back to `generate_device_list`, `generate_onie_installer_image`, and the `image_timing.py` switch calls, leaving `build_raw_image()` and `build_kvm_image_logic()` untouched.

4. **Verify and fix Go toolchain resolution for `bootz-client` and `configwriter`**
   - **Root cause**:
     - `src/bootz-client/Makefile:8` (`go 1.26.1`) and `src/configwriter/Makefile:7` (`go 1.26.0`) hardcode `GO := /usr/local/go/bin/go`.
     - `sonic-slave-trixie/Dockerfile.j2:616-617` (`INCLUDE_FIPS != y`) installs `golang-go` from `trixie-backports` and runs `ln -sf /usr/lib/go-{{ FIPS_GOLANG_MAIN_VERSION }} /usr/local/go` (`FIPS_GOLANG_MAIN_VERSION = 1.26`). If `trixie-backports` installs a different Go minor version or `< 1.26.1`, `/usr/local/go/bin/go` will either be a broken symlink or fail unless `GOTOOLCHAIN` can fetch `1.26.1`.
     - `rules/bootz-client.dep` and `rules/configwriter.dep` do not exist yet (cache invalidation gap if DPKG cache is enabled).
   - **Fix**:
     - Check actual installed Go path and version inside `sonic-slave-trixie` immediately after Phase 4 step 1.
     - Fix the symlink in `sonic-slave-trixie/Dockerfile.j2` if `trixie-backports` version differs from `1.26` (and/or change `GO` in both Makefiles to `GO ?= $(shell [ -x /usr/local/go/bin/go ] && echo /usr/local/go/bin/go || command -v go)`), and verify module fetching / `GOTOOLCHAIN` works under `dpkg-buildpackage`.
     - Add `rules/bootz-client.dep` and `rules/configwriter.dep` following standard `SONIC_DPKG_DEBS` `.dep` conventions.

5. **Clean up unnecessary `bookworm-backports` systemd pins in `sonic-slave-bookworm/Dockerfile.j2`**
   - **Root cause**: Top-level `Makefile` defaults to `NOBOOKWORM ?= 0`, so running `make target/sonic-broadcom.bin` or `make target/sonie-broadcom.bin` without `NOBOOKWORM=1` builds `sonic-slave-bookworm` first. `sonic-slave-bookworm/Dockerfile.j2:478-491` currently pins 11 `*/bookworm-backports` systemd packages for SONIE UKI builds, even though `IMAGE_DISTRO := trixie`, SONIE UKIs build exclusively in `sonic-slave-trixie`, and Broadcom uses zero `SONIC_BOOKWORM_DOCKERS`.
   - **Fix**: Revert the SONIE `bookworm-backports` systemd changes in `sonic-slave-bookworm/Dockerfile.j2` (and pass `NOBOOKWORM=1` when building Trixie-only Broadcom images).

---

### Phase 3: Fix Blockers for `target/sonie-broadcom.bin` (`sonie-broadcom.efi` + `.bin`)

1. **Install `systemd-boot-efi` explicitly in `build_debian.sh`**
   - **Root cause**: `build_debian.sh:492` installs `systemd-boot` with `APT::Install-Recommends "false"` (`files/apt/apt.conf.d/81norecommends`). On Debian Trixie, `systemd-boot` depends on `systemd-boot-efi-signed | systemd-boot-efi`. If `apt` picks `systemd-boot-efi-amd64-signed`, `${FILESYSTEM_ROOT}/usr/lib/systemd/boot/efi/linuxx64.efi.stub` (required by `recovery_image_build.sh:317` for `ukify`) and unsigned `systemd-bootx64.efi` (required by `build_image.sh:734` and `scripts/signing_secure_boot_dev.sh:76-105`) are absent.
   - **Fix**: Add `systemd-boot-efi` alongside `systemd-boot` in `build_debian.sh`.

2. **Fix `recovery_image_build.sh` bootloader and signing failures**
   - **Missing GRUB boot-control files (`recovery_image_build.sh:144-151`)**: `Makefile.work:164` defaults `TARGET_BOOTLOADER ?= grub`. Under `grub`, `recovery_image_build.sh` attempts to install `files/image_config/boot-control/set_sonic_boot.sh` and `sonic-boot-next.service`, which do not exist (only the `systemd-boot` units exist in `files/image_config/boot-control/`).
     - **Fix**: Guard those installs with file-existence checks (or drop GRUB boot-control if `systemd-boot` is the only supported bootloader for SONIE) and build with `TARGET_BOOTLOADER=systemd-boot`.
   - **Permission error under `SKIP_SIGNING=1` (`recovery_image_build.sh:674`)**: `find "${FILESYSTEM_ROOT}/lib/modules" -type f -name "*.ko" -print0 | xargs -0 -P "$(nproc)" -I {} strip --strip-debug --strip-unneeded {}` runs `strip` without `sudo` on root-owned `.ko` files.
     - **Fix**: Prefix `strip` with `sudo`.
   - **Unsigned build behavior (`SECURE_UPGRADE_MODE=no_sign`)**: `build_image.sh:build_recovery_image()` (`lines 655-670`) does not export `SKIP_SIGNING=1` when `SECURE_UPGRADE_MODE=no_sign` and no keys are set. As a result, `recovery_image_build.sh` creates throwaway `db.key`/`db.crt` in the repo root and single-threadedly signs every `.ko` module via `scripts/signing_kernel_modules.sh`, while leaving untracked `db.key`, `db.crt`, `initramfs.img`, and `cmdline.txt` in the working directory.
     - **Fix**: Export `SKIP_SIGNING=1` in `build_recovery_image()` when `SECURE_UPGRADE_MODE == no_sign` and no explicit `SIGNING_KEY`/`SIGNING_CERT` were given, and stage `initramfs.img` / `cmdline.txt` inside a temp directory cleaned up via `trap`.

3. **Fix `rules/sonie-image.mk` and `slave.mk` include order**
   - **Missing environment variables in `rules/sonie-image.mk:25-39`**: `./build_image.sh $@` is invoked without:
     - `TARGET_MACHINE=$(CONFIGURED_PLATFORM)` (without this, `onie-image.conf` defaults `TARGET_MACHINE=generic`, causing `sonie-mk-image.sh` to bake `machine=generic` and `onie_platform=generic` into `machine.conf` and cmdline)
     - `ONIE_IMAGE_PART_SIZE=$(ONIE_IMAGE_PART_SIZE)` and `XBOOTLDR_PART_SIZE=$(XBOOTLDR_PART_SIZE)`
     - `SECURE_UPGRADE_MODE`, `SECURE_UPGRADE_SIGNING_CERT`, `SECURE_UPGRADE_DEV_SIGNING_KEY`, `SECURE_UPGRADE_PROD_SIGNING_TOOL`, `SECURE_UPGRADE_PROD_TOOL_ARGS` (without these, `sonie-mk-image.sh` skips CMS signing)
   - **Rebuild & executable-bit bugs in `rules/sonie-image.mk`**:
     - `ln $(TARGET_PATH)/$(SONIE_IMAGE_MULTIPART) $(TARGET_PATH)/$(SONIE_IMAGE)` (lines 15 and 19) fails with `File exists` on rebuild; change to `ln -f`.
     - Add `chmod +x $@` to `$(TARGET_PATH)/$(SONIE_IMAGE_MONOPART)` (line 30) to match `MULTIPART`.
   - **Include order & target registration in `slave.mk:313-333`**:
     - Move `include $(RULES_PATH)/sonie-uki.mk` and `include $(RULES_PATH)/sonie-image.mk` **after** `include $(PLATFORM_PATH)/rules.mk` so `SONIC_ONE_IMAGE` and `DOCKER_SYNCD_BASE` are already defined before parsing.
     - Add `SONIE_IMAGE`, `SONIE_IMAGE_MONOPART`, and `SONIE_IMAGE_MULTIPART` to `SONIC_TARGET_LIST` and clean targets.

---

### Phase 4: Staged Build & Verification Sequence

Run smaller targets first to fail fast before running multi-hour image builds:

1. **Slave container & toolchain check**:
   ```bash
   NOBOOKWORM=1 make configure PLATFORM=broadcom
   NOBOOKWORM=1 make sonic-slave-build
   ```
   Verify inside `sonic-slave-trixie`: `ukify --version`, `sbsign --version`, `/usr/local/go/bin/go version` (>= 1.26.1), `zstd --version`, `python3 -c 'import pefile'`.

2. **SONIE-modified leaf packages**:
   ```bash
   NOBOOKWORM=1 make target/debs/trixie/bootz-client_1.0.0-1_amd64.deb
   NOBOOKWORM=1 make target/debs/trixie/configwriter_1.0.0_amd64.deb
   NOBOOKWORM=1 make target/python-wheels/trixie/sonic_utilities-1.2-py3-none-any.whl
   NOBOOKWORM=1 make target/debs/trixie/sonic-utilities-data_1.0-1_all.deb
   ```
   Confirm `configwriter` `go test ./...` and the full `sonic-utilities` `pytest` suite pass.

3. **Build and inspect `target/sonie-broadcom.bin`** (smaller Docker set: `database`, `orchagent`, `platform-monitor`, `syncd-brcm`; 1 RFS target):
   ```bash
   NOBOOKWORM=1 TARGET_BOOTLOADER=systemd-boot MULTIPART_SCHEME=y make target/sonie-broadcom.bin
   ```
   Verify:
   - `target/sonie-broadcom.efi` has valid PE/UKI sections (`.linux`, `.initrd`, `.cmdline` via `objdump -h` / `ukify inspect`).
   - `target/sonie-broadcom.bin` is executable, passes sharch SHA1 check, and embeds `machine=broadcom`, `TARGET_BOOTLOADER=systemd-boot`, `MULTIPART_SCHEME=y`, `systemd-bootx64.efi`, and `sonie-broadcom.efi`.

4. **Build and inspect `target/sonic-broadcom.bin`**:
   ```bash
   NOBOOKWORM=1 TARGET_BOOTLOADER=systemd-boot MULTIPART_SCHEME=y make target/sonic-broadcom.bin
   ```
   Verify:
   - `target/sonic-broadcom.bin` (plus `-dnx` / `-legacy-th`) exists and passes `python3 scripts/validate_sonic_version.py --installer --secure-upgrade-mode no_sign target/sonic-broadcom.bin`.
   - Embedded rootfs contains `env_type: 'sonic'` in `/etc/sonic/sonic_version.yml`, `bootz-client`, `configwriter`, `sitemountgenerator`, `systemd-installer`, and `sonic-boot-control`.

5. **Optional Secure Boot dev-signing pass**:
   - Re-run Steps 3–4 with `SECURE_UPGRADE_MODE=dev` and dev cert/key paths to verify `scripts/signing_secure_boot_dev.sh`, UKI `sbsign`, and CMS signature trailers on both `.bin` files.

---

## 4. Reference Note: Secure Boot Signing Scripts (`HEAD` vs. Upstream vs. Internal `origin/master`)

- **Current `HEAD` vs. `sonic-net/master`**: Only `scripts/signing_secure_boot_dev.sh` differs (`+10 / -2`: searches `${FS_ROOT}/usr/lib` instead of unset `${KERNEL_MODULES_DIR}`, includes `systemd-boot`, creates `systemd-bootx64.efi.signed -> systemd-bootx64.efi-signed`). All other `scripts/*sign*` and `scripts/*secure*` files match upstream; upstream ships no prod signing scripts.
- **Internal `origin/master` (deferred `secure-boot-pkcs11-kms`)**: Adds `scripts/signing_secure_boot_gcloud_kms.sh`, `scripts/sign_image_gcloud_kms.sh` (+ `sign_image_cisco-8000.sh`), and `scripts/batch_sign_kernel_modules.py` (1,619 lines: multi-worker `libcrypto.so.3` PKCS#11 + local PEM signing, `.ko` deduplication/caching, parallel platform `.deb` unpack/repack, structural trailer validation), plus PKCS#11 URI and retry support in `efi-sign.sh`, `signing_kernel_modules.sh`, `signing_secure_boot_dev.sh`, and `secure_boot_signature_verification.sh`.
- Note on Trixie kernel kbuild path: `sonic-net/master`'s `scripts/signing_kernel_modules.sh` uses `/usr/lib/linux-kbuild-${LINUX_KERNEL_VERSION}/...` (matching Trixie's `linux-kbuild-6.12.94+deb13`), whereas `origin/master` uses `<major.minor>` for Bookworm.
