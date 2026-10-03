#!/usr/bin/env python3
"""
Systemd generator to create mount units that set up the system in multipartition
environments.
"""

import argparse
import collections
import enum
import pathlib
import string
import textwrap

_HOST_PATH = pathlib.Path("/host")


class DuplicateMountError(Exception):
    pass


class UnknownSiteError(Exception):
    pass


class Site(enum.Enum):
    A = "A"
    B = "B"


_MOUNT_TEMPLATE = string.Template(textwrap.dedent("""
    [Unit]
    Before=local-fs.target

    [Mount]
    What=${what}
    Where=${where}
    ${options_line}
"""))


class MountGenerator:
    """Class that generates mount units."""
    def __init__(
            self,
            *,
            out_dir: pathlib.Path,
            early_dir: pathlib.Path | None,
            late_dir: pathlib.Path | None,
            proc_mounts_path: pathlib.Path,
            dev_mountpoint: pathlib.Path,
    ):
        """Initializes the MountGenerator.

        Args:
            out_dir, early_dir, late_dir:
                see
                https://freedesktop.org/software/systemd/man/latest/systemd.generator.html#Output%20directories
                -- these are the directories where mount units should  be
                created by the generator. They correspond to default, early, and
                late systemd units respectively.
            proc_mounts_path: path to /proc/mounts
            dev_mountpoint: path to /dev
        """
        def path_or(
                val: pathlib.Path | None, default: pathlib.Path
        ) -> pathlib.Path:
            return val if val is not None else default

        self._out_dir: pathlib.Path = out_dir
        self._early_dir: pathlib.Path = path_or(early_dir, out_dir)
        self._late_dir: pathlib.Path = path_or(late_dir, out_dir)

        self._proc_mounts_path = proc_mounts_path
        self._dev_mountpoint = dev_mountpoint

    def _get_disk_property(
            self, dev: pathlib.Path, prop: str
    ) -> str | None:
        """Find a property for a block device by scanning /dev/disk/by-{prop}.

        Finds a property of the given disk (such as partuuid, partlabel, or file
        system label) by enumerating the symlinks in /dev/disk/by-{prop} until
        it finds one that points to the given device, or None if it can't be
        found.

        If the named property cannot be found, return None, otherwise return the
        value as a string.
        """
        # We expect dev to exist, but notably we do not check that it is a block
        # device; that's to make testing easier.
        if not dev.exists():
            raise FileNotFoundError(f"{dev} does not exist")

        propdir = self._dev_mountpoint / f"disk/by-{prop}"
        # If there is no directory for this property that means there are no disks
        # detected by the kernel with said property; this is normal, so we just
        # return None.
        if not propdir.exists():
            return None

        # If /dev/disk/by-{prop} exists, it must be a directory. If it isn't
        # something is terribly wrong, since that violates the devtmpfs API.
        assert propdir.is_dir(), f"{propdir} exists but is not a directory"

        # Glob /dev/disk/by-{prop} to find all the symlinks.
        for link in propdir.glob("*"):
            # For each of these symlinks, use samefile to see if the link points
            # to our device.
            if link.samefile(dev):
                # If it does, the name of the link will be the corresponding
                # property, so return it.
                return link.name

        # If we nothing is found that's not an error, we just return None.
        return None

    def _parse_proc_mounts(self) -> dict[pathlib.Path, list[str]]:
        """Read /proc/mounts and return a dict detailing all devices mounted on
        all mountpoints.

        Since a mountpoint can be shadowed, this function returns a dict with list
        values rather than a single string key.

        For example if the only thing mounted on the system is /, /tmp, and
        /shadowed_mount, and shadowed_mount has two things mounted on it (a
        normal mounted filesystem and an overlay atop that, for example), this
        function would return:
        {
            "/": ["rootfs"],
            "/tmp": ["tmpfs"],
            "/shadowed_mount": ["/dev/sda1", "overlay"],
        }
        """

        # Yield tokenized lines from /proc/mounts.
        def iter_proc_mounts():
            with self._proc_mounts_path.open() as f:
                yield from (line.split() for line in f)

        ret = collections.defaultdict(list)

        for mountline in iter_proc_mounts():
            assert len(mountline) >= 2
            what, where = mountline[:2]
            ret.setdefault(pathlib.Path(where), []).append(what)

        return dict(ret)

    def _get_side_from_host(self):
        """Look at /host/ to identify which side we're on."""

        if not self._all_partitions_exist():
            raise RuntimeError("Cannot get side on a non multipartition system.")

        mounts = self._parse_proc_mounts()

        host_mounts = mounts.get(_HOST_PATH, [])

        if (l := len(host_mounts)) == 0:
            # /host is not mounted.
            return None
        elif l > 1:
            # /host is double mounted or more, this is an unexpected condition we
            # don't know how to handle. Throw an error.
            raise DuplicateMountError(
                    f"found multiple devices mounted to /host: {host_mounts}"
            )

        mount_dev = pathlib.Path(host_mounts[0])
        if not mount_dev.exists():
            # This can happen if /host/ is mounted to 'overlay' or 'tmpfs' but it is
            # not supposed to happen on proper multipartition system.
            raise FileNotFoundError(f"Could not find /host/ mount {mount_dev}")

        host_partlabel = self._get_disk_property(mount_dev, "partlabel")
        match host_partlabel:
            case None:
                return None
            case "ROOT_A":
                return Site.A
            case "ROOT_B":
                return Site.B

        raise UnknownSiteError(f"Unrecognized /host partlabel {host_partlabel}")

    def _generate_mount(
            self,
            what: str,
            where: pathlib.Path,
            options: str | None = None,
    ):
        """Create an enabled mount unit for {where} which mounts {what}."""
        # We are only handling mount unit escaping partially here. In particular
        # we don't handle . or bare / mountpoints. This is fine because we have
        # a small set of mountpoints we are interested in at this time.
        escaped = str(where).lstrip("/").replace("-", r"\x2d").replace("/", "-")
        mount_file = self._out_dir / f"{escaped}.mount"
        with mount_file.open("w") as f:
            f.write(
                    _MOUNT_TEMPLATE.substitute(
                            what=str(what),
                            where=str(where),
                            options_line=f"Options={options}" if options else "",
                    )
            )

        lfs_wants = self._out_dir / "local-fs.target.wants"
        lfs_wants.mkdir(parents=True, exist_ok=True)

        enabling_link = lfs_wants / mount_file.name
        enabling_link.symlink_to(pathlib.Path("..") / mount_file.name)

    def _all_partitions_exist(self):
        # On a monopartition scheme system, /host/ will be mounted to ROOT_A, but
        # none of the other partitions will exist. We need to check whether all the
        # other partitions exist in order to know if we're on a true multipartition
        # install.
        want_labels = [
                "ROOT_A",
                "LOGS_A",
                "CONFIG_A",
                "ROOT_B",
                "LOGS_B",
                "CONFIG_B",
                "SHARED",
        ]
        by_partlabel = self._dev_mountpoint / "disk/by-partlabel"
        block_devs = ((by_partlabel / label) for label in want_labels)
        missing = [dev for dev in block_devs if not dev.exists()]
        if missing:
            print(f"Devices {missing} not found: not a multipartition system.")
            return False
        return True

    def generate_site_mounts(self):
        # If we're not on a multipart setup, don't do the mounts.
        if not self._all_partitions_exist():
            print("Not a multipart system. Exiting.")
            return

        site = self._get_side_from_host()
        # If we can't find the site, don't do the mounts, but it's not an error.
        if site is None:
            print("Cannot find site from /host mountpoint. Aborting.")
            return

        site_letter = site.value
        self._generate_mount(
                f"PARTLABEL=CONFIG_{site_letter}",
                pathlib.Path("/etc/sonic"),
                "nosuid,nodev,noexec",
        )
        self._generate_mount(
                f"PARTLABEL=LOGS_{site_letter}",
                pathlib.Path("/var/log"),
                "nosuid,nodev,noexec",
        )

        other_site = "B" if site_letter == "A" else "A"
        self._generate_mount(
                f"PARTLABEL=ROOT_{other_site}",
                pathlib.Path("/mnt/other_host"),
        )
        self._generate_mount(
                f"PARTLABEL=CONFIG_{other_site}",
                pathlib.Path("/mnt/other_config"),
                "nosuid,nodev,noexec",
        )
        self._generate_mount(
                f"PARTLABEL=LOGS_{other_site}",
                pathlib.Path("/mnt/other_logs"),
                "nosuid,nodev,noexec",
        )

        self._generate_mount(
                f"PARTLABEL=SHARED",
                pathlib.Path("/mnt/shared"),
        )


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()

    parser.add_argument("out_dir", type=pathlib.Path)
    parser.add_argument("early_dir", type=pathlib.Path, nargs="?")
    parser.add_argument("late_dir", type=pathlib.Path, nargs="?")

    parser.add_argument(
            "--proc-mounts-path",
            default=pathlib.Path("/proc/mounts"),
            type=pathlib.Path,
    )
    parser.add_argument(
            "--dev-mountpoint",
            default=pathlib.Path("/dev"),
            type=pathlib.Path,
    )

    return parser.parse_args()


def main(args: argparse.Namespace) -> None:
    generator = MountGenerator(
            out_dir=args.out_dir,
            early_dir=args.early_dir,
            late_dir=args.late_dir,
            proc_mounts_path=args.proc_mounts_path,
            dev_mountpoint=args.dev_mountpoint,
    )

    generator.generate_site_mounts()


if __name__ == "__main__":
    main(parse_args())
