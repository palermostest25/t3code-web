# t3code-web

T3 Code without Docker. The same server, setup console and additions as
[palermostest25/t3code-docker](https://github.com/palermostest25/t3code-docker)
(Global System Prompt, Remote Dev Boxes, the Cloudflare Access proxy and the
rest), installed straight onto Debian 12 or 13 and run by systemd: it starts at
boot, restarts if it crashes and updates itself every night.

## Install

As root on the machine:

```sh
curl -fsSLo /root/t3-native.sh https://raw.githubusercontent.com/palermostest25/t3code-web/main/install.sh && bash /root/t3-native.sh install
```

Set `T3_PORT` (default 8080) and `T3_BIND` (default 127.0.0.1) first to choose
where it listens. With `ACCESS_TEAM`, `ACCESS_AUD`, `ACCESS_EMAILS` and
`T3_PUBLIC_URL` set, it also runs the Cloudflare Access proxy on that port.

## Move a Docker install here

The `/opt/denby-t3` deployment, as root, with the container running:

```sh
curl -fsSLo /root/t3-native.sh https://raw.githubusercontent.com/palermostest25/t3code-web/main/install.sh && bash /root/t3-native.sh migrate
```

Everything is checked before anything changes. Then the home folder is moved
into place (not copied), so it needs no extra space, and it keeps everything in
it: projects, threads and their history, settings, agent sign-ins, toolchains.
`/home/t3dev` and `/workspace` stay where they were, as bind mounts. The setup
key, the Access login and the public URL carry over unchanged. Packages
installed inside the container are installed here, and every other file the
container changed is kept in `/root/t3-migration`.

If T3 does not come up afterwards, Docker is put back automatically. The
stopped Docker deployment stays until you remove it:

```sh
/usr/local/lib/t3code-native/install.sh rollback-migration   # back to Docker
/usr/local/lib/t3code-native/install.sh remove-docker        # delete Docker for good
```

## Updates

```
pingdotgg/t3code -> dizys/t3code-docker -> palermostest25/t3code-docker -> t3code-web release -> your machine
                    (upstream)             upstream-sync Action, every     Native release Action,  t3code-update.timer,
                                           3 days, plus your additions     every 6 hours           daily at 4am
```

The Native release Action builds from the newest commit on t3code-docker's
`main` whose unit tests passed, for Debian 12 and 13, and runs
`tests/e2e-migrate.sh` (migration, rollback, updates, a broken update rolled
back) on each before publishing. On the machine, an update that does not come
back up is undone automatically.

Or from any browser or phone: **Setup → Updates → This server → Update now**
(Check looks for a new release first). Setup runs as the `t3` user, so it
only leaves a request in `/var/lib/t3code-update/request`; root's
`t3code-update-request.path` runs the same updater as the nightly timer and
reports back to the page.

```sh
/usr/local/lib/t3code-native/install.sh update            # now
/usr/local/lib/t3code-native/install.sh check             # is there a newer release?
/usr/local/lib/t3code-native/install.sh auto-update off   # stop the nightly update
/usr/local/lib/t3code-native/install.sh status
journalctl -u t3code -f                                    # logs
```

## Layout

| Path | What |
|---|---|
| `/home/t3` | your home: projects, `~/.t3` (threads, settings, sign-ins) |
| `/etc/t3code` | `t3code.env` and `access.env` (settings and secrets, root only) |
| `/opt/t3*`, `/usr/local/...` | the T3 Code files, replaced by updates |
| `/var/lib/t3code-native` | installed release, migration records |
| `/var/lib/t3code-update` | what Setup's Updates page shows, and its update requests |
| `t3code.service`, `t3code-access.service`, `t3code-update.timer`, `t3code-update-request.path` | the systemd units |
