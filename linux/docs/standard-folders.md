# `standard-folders.sh`

Safely points standard XDG user directories (`Pictures`, `Videos`, `Music`) and optional home symlinks at custom folder locations.

## Safety Rules

- **Dry-run by default:** Does not modify anything unless `--apply` is passed.
- **Refuses non-empty folders by default:** Requires `--apply --merge` to merge existing contents.
- **Verified merge before delete:** Copies files into the target, verifies every directory, symlink target, and file `sha256sum`, and aborts deleting the source folder on any mismatch or conflict.
- **Existing links:** Leaves matching symlinks alone and reports symlinks pointing elsewhere without replacing them.

## Configuration

Copy `linux/config/standard-folders.conf.example` to `~/.config/scriptlabs/standard-folders.conf` and edit your mappings:

```ini
XDG:PICTURES:Pictures=~/Media/Pictures
XDG:VIDEOS:Videos=~/Media/Videos
XDG:MUSIC:Music=~/Media/Music
```

## Usage

```sh
./linux/bin/standard-folders.sh                  # dry-run preview
./linux/bin/standard-folders.sh --apply          # link empty/missing folders + update xdg-user-dirs
./linux/bin/standard-folders.sh --apply --merge  # verify & merge non-empty folders first
```
