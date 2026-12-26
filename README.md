# Net Mounts

Manage your network mounts (SMB, SFTP/SSH, NFS) from a window or a panel in
[Noctalia](https://noctalia.dev). Save a connection once, then mount and unmount it with a click, open it in your file manager, or have it mount when you log in. Passwords
live in your keyring, never in a config file.

![The window, tiled like any other: saved connections with mount, unmount, open and a menu](screenshots/window.png)

Or as a panel that floats above your windows:

![The panel: saved connections with mount, unmount, open, mount at login, edit, duplicate and delete](screenshots/list.png)

This is the Noctalia version of [mounts](https://github.com/jgarza9788/mounts), a plugin for the Omarchy shell. The
interface is new (Luau instead of QML); the Rust helper that does the mounting is the same one, adapted. It is made
for and tested on Umbriel, but doesn't use anything specific to that compositor.

## Plugin

| Field | Value |
| --- | --- |
| ID | `jgarza/netmounts` |
| Entries | Panel: `panel`, bar widget: `widget`, launcher provider: `/mnt`, service: `service` |

## Window or panel

By default Net Mounts opens as a **window**. It is a normal application window (GTK 4), so your compositor tiles, scrolls
and moves it like any other, and it follows Noctalia's GTK colors as they change. Noctalia panels are overlays and can't
do that. If you prefer the overlay, set **Open as** to **Panel** in the plugin's settings. Both do the same things.

The window needs `gtk4`, `libadwaita` and `python3-gobject`; without them the panel opens instead. The window's app id is
`io.github.jgarza9788.netmounts`, for window rules. `./setup.sh --desktop` adds it to your application list.

## What it does

- **Two ways to mount**, chosen per connection:
  - **gio** (default): GVfs, no root; the share also shows up in GTK file managers.
  - **sshfs** (SFTP only): a normal folder under `~/Mounts/<name>`, for tools that need a real path.
- **Mount all and Unmount all**, with one login per host at a time, so a server doesn't block you for too many logins.
- **Test** a connection before saving it.
- **Busy and dead mounts**: a failed unmount names what is using the folder and offers **Force unmount**. A dead sshfs
  mount shows as disconnected, with a **Remount** button.
- **Mount at login**: a systemd user service mounts the connections you chose and sends one notification. Unreachable
  hosts and a locked keyring are retried for about 2 minutes.
- **A log with fixes**: every failure is recorded with the problem, what to do about it, and the raw output.

## Install

```sh
git clone https://github.com/jgarza9788/netmounts ~/.local/share/noctalia-plugins/netmounts
~/.local/share/noctalia-plugins/netmounts/setup.sh --install
```

Run it as your normal user, inside your Noctalia session. It asks for sudo only to install packages, and it:

1. installs the missing packages with `dnf`
2. sets up a keyring for your passwords, if you don't have one (see [Keyring](#keyring))
3. adds the plugin to Noctalia and enables it
4. adds Net Mounts to your application list

Then add the **Net Mounts** widget to your bar in Noctalia's Settings.

| Command | What it does |
| --- | --- |
| `./setup.sh` | only checks, and lists what is missing |
| `./setup.sh --install --dry-run` | shows the commands without running them |
| `./setup.sh --install --yes` | doesn't wait for dnf's confirmation |
| `./setup.sh --desktop` | only adds the application entry |

It is safe to run again: it skips what is already done.

| Needed for | Fedora package |
| --- | --- |
| everything | `glib2` (`gio`), `libsecret` (`secret-tool`), `gvfs`, `openssh-clients`, `xdg-utils`, `python3` |
| the window | `gtk4`, `libadwaita`, `python3-gobject-base`, `adwaita-icon-theme` |
| saved passwords | a keyring: `oo7-daemon`, `pam_oo7` and `gcr3`, or one you already have |
| SMB shares | `gvfs-smb` |
| NFS exports | `gvfs-nfs` |
| the sshfs backend | `fuse-sshfs`, `fuse3` |
| the notification after login | `libnotify` |
| naming what keeps a mount busy | `psmisc` |

On other distributions, setup prints the package names for you to install, then does the rest when you run it again.

A prebuilt `bin/mountsctl` (x86_64) is included. To build it yourself (needs Rust), run `./build.sh`.

### Keyring

Passwords need a running Secret Service, such as oo7, gnome-keyring or KWallet. Full desktops start one for you; a
compositor on its own may not. If there is none, `setup.sh --install` sets up [oo7](https://github.com/linux-credentials/oo7):
`oo7-daemon` (the keyring), `pam_oo7` (unlocks it at login) and `gcr3` (its password window). A keyring you already have
is left alone. SFTP with SSH keys, SMB guest access and NFS work without one.

**When you are asked to choose a keyring password, use your login password.** Only then can the keyring unlock by itself
when you log in, which **Mount at login** needs to read a stored password. Logging in with a fingerprint or automatically
gives it no password, so it stays locked until you type it.

Unlocking is done by your login manager (PAM). Fedora's greetd is ready for it once `pam_oo7` is installed. If setup
says yours isn't, add these lines at the end of the `auth` and `session` parts of its file in `/etc/pam.d`. Setup never
edits that file for you, because a mistake there can lock you out.

```
-auth     optional  pam_oo7.so
-session  optional  pam_oo7.so auto_start
```

## Use

Open it in any of these ways:

- Add the **Net Mounts** widget (`jgarza/netmounts:widget`) to your bar in Settings and click it. Middle click refreshes.
- Search the launcher for `mounts`, `nas`, `smb` or a connection's name, or type `/mnt`. Choosing a connection mounts or
  unmounts it.
- Bind a key. For Umbriel, in the keybinds section of `~/.config/umbriel/config.toml`:

  ```toml
  "Mod+Shift+M" = "spawn noctalia msg plugin jgarza/netmounts:service all show"
  ```

  To always open the panel, use `noctalia msg panel-toggle jgarza/netmounts:panel`.

Keys in the window: `Ctrl+N` new connection, `Ctrl+L` log, `Ctrl+R` refresh, `Ctrl+F` search, `Ctrl+W` close.

Keys in the panel: `n` new connection, `l` log, `r` refresh, `Ctrl+F` search, `q` or `Esc` close. Letters go to a text
box while one has the focus. If you close the panel with a half-filled form, it is still there next time, without the
password.

From a script or a keybind:

```sh
noctalia msg plugin jgarza/netmounts:service all mount nas      # also: unmount, toggle, open
noctalia msg plugin jgarza/netmounts:service all mount_all      # also: unmount_all, refresh
noctalia msg panel-open jgarza/netmounts:panel log              # also: new, "edit nas", or text to search for
```

![The form, after a successful test](screenshots/form.png)

**SMB:** put the share name in **Share** (`media`), with an optional subfolder after it (`media/Movies`). A share needs a
saved password or **Guest access**.

**NFS:** there is no login, so the form hides User and Password. gvfs-nfs connects from an unprivileged port, so the
export needs the `insecure` option in `/etc/exports`.

**SFTP:** connect once with `ssh user@host` first, so the server's host key is known.

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `open_with` | select | `window` | What the bar icon, launcher and `show` open: `window` or `panel` (plugin setting) |
| `poll_interval` | int | `15` | Seconds between checks while the panel is closed (plugin setting) |
| `show_count` | bool | `true` | Show the number of mounted connections (widget) |
| `hide_when_empty` | bool | `false` | Hide the icon until a connection is saved (widget) |

## Where things are

| What | Where |
| --- | --- |
| Saved connections (no passwords) | `~/.config/netmounts/connections.toml` |
| Log | `~/.local/state/netmounts/mounts.log` |
| sshfs mounts | `~/Mounts/<id>` (the name in lowercase, with dashes) |
| gio mounts | `/run/user/<uid>/gvfs/` |
| Login service | `~/.config/systemd/user/jgarza-netmounts-autostart.service` |

![The log, with what went wrong and how to fix it](screenshots/log.png)

## How it works

The Luau entries and the window (`bin/netmounts-window`, Python) only show state. `service.luau` runs `bin/mountsctl`, a small Rust program (source in `helper/`) that
handles the config, keyring, `gio`, `sshfs` and systemd, and prints JSON. You can use it directly:

```sh
bin/mountsctl list            # saved connections and whether each is mounted
bin/mountsctl mount nas       # also: unmount nas [--force], remount nas
bin/mountsctl log             # the log; `log clear` starts a new one
bin/mountsctl deps            # which tools are installed
```

The window sends a password you type to `mountsctl` through a pipe. The panel can't, so it uses a file only you can read, in `$XDG_RUNTIME_DIR` (kept in memory, not on disk).
`mountsctl` deletes that file as it reads it. A password is never part of a command line.

Tests: `cd helper && cargo test`, then `tests/negative.sh`, which runs `mountsctl` in a sandbox with fake tools, and `tests/setup.sh`, which does the same for `setup.sh`.

### Verifying the prebuilt binary

`bin/mountsctl` is built by the `release` workflow and carries a signed GitHub build attestation that ties it to its
source commit:

```sh
gh attestation verify bin/mountsctl --repo jgarza9788/netmounts
```

A binary you build with `./build.sh` has no attestation.

## Uninstall

`./uninstall.sh` goes through what the plugin created (mounts, login service, passwords, config, log, folders) and asks
before each step. `--dry-run` shows what it would do.

## License

MIT, see [LICENSE](LICENSE).
