# Install and update ugit

The [quickstart](../../README.md#try-ugit) installs the latest Linux release
into `~/.local/bin`. The [installer](../../install.sh) uses curl, tar and
either sha256sum or shasum. It checks the archive before replacing the executable.
For other build targets, see [development](../development.md).

## Pin a version

Choose a tag from the [release notes](../releases/README.md). For example,
from a source checkout, install v0.6.12 into a separate directory.

```sh
UGIT_VERSION=v0.6.12 UGIT_INSTALL_DIR="$HOME/.local/ugit-test" sh install.sh
"$HOME/.local/ugit-test/ugit" --version
```

Keep invoking the pinned binary by its full path. Running `ugit update`
can replace it with a newer version.

## Verify a manual download

Download the matching archive and its adjacent `.sha256` file from the
[same release](https://github.com/maci0/ugit/releases). In a fresh directory
containing only those two files, run the following on Linux.

```sh
sha256sum -c ugit-*.tar.gz.sha256 && tar -xzf ugit-*.tar.gz bin/ugit
./bin/ugit --version
```

## Check for updates

```sh
ugit update --check
```

To install the update, run `ugit update` or its alias `ugit upgrade`.
Check `ugit --version` afterward.

## Use with an updater

For Moonraker or Phobos, first check the [supported calls and memory limits](../CONTRACT.md).
Printer RAM use has not been profiled. If an integration requires the executable
name `git`, keep a symlink to ugit in a directory used only by that integration.
Leave system Git available for unsupported workflows.
