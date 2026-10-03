#!/usr/bin/env python3

import pathlib
import tempfile
import unittest

import sitemountgenerator


class SitemountgeneratorTest(unittest.TestCase):

    def setUp(self):
        self._workdir = tempfile.TemporaryDirectory()

        def make_dir(path: pathlib.Path) -> pathlib.Path:
            path.mkdir(parents=True)
            return path

        (make_dir(self.workdir / "proc") / "mounts").touch()

        self._generator = sitemountgenerator.MountGenerator(
                out_dir=make_dir(self.out_dir),
                early_dir=make_dir(self.early_dir),
                late_dir=make_dir(self.late_dir),
                proc_mounts_path=self.proc_mounts,
                dev_mountpoint=make_dir(self.dev_dir),
        )

    def tearDown(self):
        self._workdir.cleanup()

    def _fgrep(self, needle: str, path: pathlib.Path) -> bool:
        """Search {path} for {needle}, return true if it's found."""
        with path.open("r") as f:
            return any(needle in line for line in f)

    def _create_fake_device(self, name: str, properties: dict[str, str]):
        device = self.dev_dir / name
        device.touch()

        for key, val in properties.items():
            key_dir = self.dev_dir / f"disk/by-{key}"
            key_dir.mkdir(parents=True, exist_ok=True)

            val_link = key_dir / val
            val_link.symlink_to(pathlib.Path("../..") / device.name)

    def _add_mount(self, what: str, where: pathlib.Path):
        with self.proc_mounts.open("a") as f:
            f.write(f"{what} {where}\n")

    def _create_all_multipart_devices(self, prefix: str = "nvme0n1p"):
        labels = {
                "ROOT_A",
                "LOGS_A",
                "CONFIG_A",
                "ROOT_B",
                "LOGS_B",
                "CONFIG_B",
                "SHARED",
        }
        for i, label in enumerate(labels, start=1):
            self._create_fake_device(f"{prefix}{i}", {"partlabel": label})

    @property
    def workdir(self) -> pathlib.Path:
        return pathlib.Path(self._workdir.name)

    @property
    def proc_mounts(self) -> pathlib.Path:
        return pathlib.Path(self.workdir / "proc/mounts")

    @property
    def dev_dir(self) -> pathlib.Path:
        return self.workdir / "dev"

    @property
    def out_dir(self) -> pathlib.Path:
        return self.workdir / "units/out"

    @property
    def early_dir(self) -> pathlib.Path:
        return self.workdir / "units/early"

    @property
    def late_dir(self) -> pathlib.Path:
        return self.workdir / "units/late"

    def test_parse_proc_mounts_empty(self):
        self.assertDictEqual(self._generator._parse_proc_mounts(), {})

    def test_parse_proc_mounts_one_entry(self):
        self._add_mount(str(self.dev_dir / "nvme0n1p3"),
                        sitemountgenerator._HOST_PATH)
        self.assertDictEqual(
                self._generator._parse_proc_mounts(),
                {sitemountgenerator._HOST_PATH: [str(self.dev_dir /
                                                     "nvme0n1p3")]},
        )

    def test_parse_proc_mounts_double_mount(self):
        self._add_mount(str(self.dev_dir / "nvme0n1p3"),
                        sitemountgenerator._HOST_PATH)
        self._add_mount(str(self.dev_dir / "loop0"),
                        sitemountgenerator._HOST_PATH)
        self.assertDictEqual(
                self._generator._parse_proc_mounts(),
                {
                        sitemountgenerator._HOST_PATH: [
                                str(self.dev_dir / "nvme0n1p3"),
                                str(self.dev_dir / "loop0"),
                        ]
                },
        )

    def test_disk_property_from_devtmpfs_no_propdir(self):
        dev_name = "nvme0n1p3"
        self._create_fake_device(dev_name, {})
        self.assertIsNone(
                self._generator._get_disk_property(
                        self.dev_dir / dev_name,
                        "label",
                )
        )

    def test_disk_property_from_devtmpfs_no_property_but_yes_propdir(self):
        self._create_fake_device("nvme0n1p1", {"label": "EFI_SYSTEM"})
        self._create_fake_device("nvme0n1p2", {"label": "XBOOTLOADER"})
        self._create_fake_device("nvme0n1p3", {"label": "ROOT_A"})
        self._create_fake_device("nvme0n1p4", {})

        self.assertIsNone(
                self._generator._get_disk_property(
                        self.dev_dir / "nvme0n1p4",
                        "label",
                )
        )

    def test_disk_property_from_devtmpfs_property_found(self):
        self._create_fake_device("nvme0n1p1", {"label": "EFI_SYSTEM"})
        self._create_fake_device("nvme0n1p2", {"label": "XBOOTLOADER"})
        self._create_fake_device("nvme0n1p3", {"label": "ROOT_A"})
        self._create_fake_device("nvme0n1p4", {})

        self.assertEqual(
                self._generator._get_disk_property(
                        self.dev_dir / "nvme0n1p3",
                        "label",
                ),
                "ROOT_A",
        )

    def test_disk_property_from_devtmpfs_bad_device(self):
        dev = self.dev_dir / "sda1"

        with self.assertRaisesRegex(FileNotFoundError,
                                    f"{dev} does not exist"):
            self._generator._get_disk_property(
                    self.dev_dir / "sda1", "partuuid"
            )

    def test_disk_property_from_devtmpfs_bad_propdir(self):
        dev = self.dev_dir / "sda1"
        self._create_fake_device(dev.name, {})

        partuuid_file = self.dev_dir / "disk/by-partuuid"
        partuuid_file.parent.mkdir(parents=True)
        partuuid_file.touch()

        with self.assertRaisesRegex(
                AssertionError,
                f"{partuuid_file} exists but is not a directory"
        ):
            self._generator._get_disk_property(
                    self.dev_dir / "sda1", "partuuid"
            )

    def test_get_side_from_host_no_devices(self):
        with self.assertRaisesRegex(
                RuntimeError, "Cannot get side on a non multipartition system."
        ):
            self.assertIsNone(self._generator._get_side_from_host())

    def test_get_side_from_host_no_mount(self):
        self._create_all_multipart_devices()
        self.assertIsNone(self._generator._get_side_from_host())

    def test_get_side_from_host_double_mount(self):
        self._create_all_multipart_devices()
        sda1 = self.dev_dir / "sda1"
        sda2 = self.dev_dir / "sda2"

        self._create_fake_device(sda1.name, {"partlabel": "FAKE_ROOT_A"})
        self._create_fake_device(sda2.name, {"partlabel": "FAKE_ROOT_B"})

        self._add_mount(str(sda1), sitemountgenerator._HOST_PATH)
        self._add_mount(str(sda2), sitemountgenerator._HOST_PATH)

        with self.assertRaises(sitemountgenerator.DuplicateMountError):
            self._generator._get_side_from_host()

    def test_get_side_from_host_dev_does_not_exist(self):
        self._create_all_multipart_devices()
        loop0 = self.dev_dir / "loop0"
        self._add_mount(str(loop0), sitemountgenerator._HOST_PATH)

        with self.assertRaisesRegex(
                FileNotFoundError, f"Could not find /host/ mount {loop0}"
        ):
            self._generator._get_side_from_host()

    def test_get_side_from_host_side_a(self):
        self._create_all_multipart_devices(prefix="sda")
        root_a = (self.dev_dir / "disk/by-partlabel/ROOT_A").resolve()
        self._add_mount(str(root_a), sitemountgenerator._HOST_PATH)

        self.assertEqual(
                self._generator._get_side_from_host(),
                sitemountgenerator.Site.A
        )

    def test_get_side_from_host_side_b(self):
        self._create_all_multipart_devices(prefix="vda")
        root_b = (self.dev_dir / "disk/by-partlabel/ROOT_B").resolve()
        self._add_mount(str(root_b), sitemountgenerator._HOST_PATH)

        self.assertEqual(
                self._generator._get_side_from_host(),
                sitemountgenerator.Site.B
        )

    def test_get_side_from_host_unknown_side(self):
        self._create_all_multipart_devices()
        ram0 = self.dev_dir / "ram0"
        self._create_fake_device(ram0.name, {"partlabel": "ROOT_C"})
        self._add_mount(str(ram0), sitemountgenerator._HOST_PATH)

        with self.assertRaisesRegex(
                sitemountgenerator.UnknownSiteError,
                "Unrecognized /host partlabel ROOT_C",
        ):
            self._generator._get_side_from_host()

    def test_generate_mount_happy_path_simple(self):
        self._create_all_multipart_devices()
        dev = self.dev_dir / "sda3"
        unit_path = self.out_dir / r"host.mount"
        link_path = self.out_dir / r"local-fs.target.wants/host.mount"
        self._generator._generate_mount(
                dev,
                pathlib.Path("/host"),
        )
        self.assertTrue(unit_path.is_file())
        self.assertTrue(link_path.is_file())
        self.assertTrue(link_path.is_symlink())
        self.assertTrue(link_path.samefile(unit_path))
        self.assertTrue(self._fgrep(f"What={dev}", unit_path))
        self.assertTrue(self._fgrep(f"Where=/host", unit_path))
        self.assertFalse(self._fgrep("Options=", unit_path))

    def test_generate_mount_escapes_dashes_and_slashes(self):
        dev = self.dev_dir / "sda3"
        unit_path = self.out_dir / r"mnt-other\x2dhost.mount"
        link_path = (
                self.out_dir / r"local-fs.target.wants/mnt-other\x2dhost.mount"
        )
        self._generator._generate_mount(
                dev,
                pathlib.Path("/mnt/other-host"),
        )
        self.assertTrue((unit_path).is_file())
        self.assertTrue(link_path.is_file())
        self.assertTrue(link_path.is_symlink())
        self.assertTrue(link_path.samefile(unit_path))
        self.assertTrue(self._fgrep(f"What={dev}", unit_path))
        self.assertTrue(self._fgrep(f"Where=/mnt/other-host", unit_path))
        self.assertFalse(self._fgrep("Options=", unit_path))

    def test_generate_mount_happy_path_simple_with_options(self):
        dev = self.dev_dir / "sda3"
        unit_path = self.out_dir / r"host.mount"
        link_path = self.out_dir / r"local-fs.target.wants/host.mount"
        self._generator._generate_mount(
                dev,
                pathlib.Path("/host"),
                "nosuid,nodev,noexec",
        )
        self.assertTrue(unit_path.is_file())
        self.assertTrue(link_path.is_file())
        self.assertTrue(link_path.is_symlink())
        self.assertTrue(link_path.samefile(unit_path))
        self.assertTrue(self._fgrep(f"What={dev}", unit_path))
        self.assertTrue(self._fgrep(f"Where=/host", unit_path))
        self.assertTrue(self._fgrep("Options=nosuid,nodev,noexec", unit_path))

    def _check_mount_file(self, path: pathlib.Path, what: str, where: str):
        self.assertTrue(path.exists())
        self.assertTrue(self._fgrep(f"What={what}", path))
        self.assertTrue(self._fgrep(f"Where={where}", path))

        # Check that it's enabled.
        link = path.parent / "local-fs.target.wants" / path.name
        self.assertTrue(link.is_symlink())
        self.assertTrue(link.samefile(path))

    def test_generate_site_mounts_e2e_site_a(self):
        self._create_all_multipart_devices()
        root_a = (self.dev_dir / "disk/by-partlabel/ROOT_A").resolve()
        self._add_mount(str(root_a), sitemountgenerator._HOST_PATH)

        self._generator.generate_site_mounts()

        self._check_mount_file(
                self.out_dir / "etc-sonic.mount",
                "PARTLABEL=CONFIG_A",
                pathlib.Path("/etc/sonic"),
        )
        self._check_mount_file(
                self.out_dir / "var-log.mount",
                "PARTLABEL=LOGS_A",
                pathlib.Path("/var/log"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-other_host.mount",
                "PARTLABEL=ROOT_B",
                pathlib.Path("/mnt/other_host"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-other_config.mount",
                "PARTLABEL=CONFIG_B",
                pathlib.Path("/mnt/other_config"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-other_logs.mount",
                "PARTLABEL=LOGS_B",
                pathlib.Path("/mnt/other_logs"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-shared.mount",
                "PARTLABEL=SHARED",
                pathlib.Path("/mnt/shared"),
        )

    def test_generate_site_mounts_e2e_site_b(self):
        self._create_all_multipart_devices()
        root_b = (self.dev_dir / "disk/by-partlabel/ROOT_B").resolve()
        self._add_mount(str(root_b), sitemountgenerator._HOST_PATH)

        self._generator.generate_site_mounts()

        self._check_mount_file(
                self.out_dir / "etc-sonic.mount",
                "PARTLABEL=CONFIG_B",
                pathlib.Path("/etc/sonic"),
        )
        self._check_mount_file(
                self.out_dir / "var-log.mount",
                "PARTLABEL=LOGS_B",
                pathlib.Path("/var/log"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-other_host.mount",
                "PARTLABEL=ROOT_A",
                pathlib.Path("/mnt/other_host"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-other_config.mount",
                "PARTLABEL=CONFIG_A",
                pathlib.Path("/mnt/other_config"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-other_logs.mount",
                "PARTLABEL=LOGS_A",
                pathlib.Path("/mnt/other_logs"),
        )
        self._check_mount_file(
                self.out_dir / "mnt-shared.mount",
                "PARTLABEL=SHARED",
                pathlib.Path("/mnt/shared"),
        )

    def _is_dir_empty(self, path: pathlib.Path) -> bool:
        """Returns True if there are no entries in the directory."""
        return all(False for _ in path.glob("*"))

    def test_generate_site_mounts_e2e_host_unmounted(self):
        self._create_all_multipart_devices()
        self._generator.generate_site_mounts()
        self.assertTrue(self._is_dir_empty(self.out_dir))

    def test_generate_site_mounts_e2e_host_dev_not_found(self):
        self._create_all_multipart_devices()
        self._add_mount("overlay", sitemountgenerator._HOST_PATH)
        with self.assertRaisesRegex(FileNotFoundError, "Could not find /host/ mount overlay"):
            self._generator.generate_site_mounts()
        self.assertTrue(self._is_dir_empty(self.out_dir))

    def test_all_partitions_exist_nodevs(self):
        self.assertFalse(self._generator._all_partitions_exist())

    def test_all_partitions_exist_true(self):
        self._create_all_multipart_devices()
        self.assertTrue(self._generator._all_partitions_exist())


if __name__ == "__main__":
    unittest.main()
