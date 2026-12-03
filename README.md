# berth

Start and stop your Docker projects, and choose which start when the computer starts. A small TUI, and every action is also a command with JSON output, so scripts and AI agents can use it too.

```
 berth                           3 of 8 running  636 MB   Docker 52 MB

   PROJECT        STATE         UP   MEMORY  BOOT
 > shop           running      7/7   591 MB  yes
   blog           running      1/1    21 MB  yes
   notes          stopped      0/3        -  no

   containers
   shop-db        running    healthy      22 MB  always
   ...

 Stopped notes (1.2 s)
 ↑↓ move   enter start/stop   x stop   b boot on/off   d docker   r refresh   q quit
```

- **Projects**: Docker Compose projects (the Supabase CLI's too). A container outside any project is its own project. One-off `docker compose run` containers are left out.
- **Real memory**: what the containers hold, from their cgroups. File cache is left out, so it is less than `docker stats` shows, and closer to the truth.
- **Start order**: Compose `depends_on` with its conditions (started, healthy, completed successfully): each container starts as soon as what it waits for holds. Broken dependencies are refused before anything changes. Without `depends_on`, data stores go first, and the rest once they are healthy.
- **Boot on/off**: sets the restart policy, so a project you rarely use stops taking memory from the moment you log in. (At boot Docker starts everything at once, without health-check waits, and only containers that have run at least once.)
- **Docker itself**: `berth docker` shows whether Docker runs, starts at boot, and what dockerd and containerd hold; `berth docker stop` / `start` / `boot off` switch it through systemd (your password, unless a polkit rule allows it: `sudo install -m 644 docs/50-berth-docker.rules /etc/polkit-1/rules.d/` lets the docker group do it without one). In the TUI, `d` (then `y` to stop). containerd keeps running.
- **Light**: talks to the Docker socket directly. One static 600 KB program, about 50 ms and 1.5 MB per command; no Docker CLI, no root. The open TUI uses 1.7 MB and next to no CPU, and spares Docker too: it lists containers only when they come or go, and otherwise looks up the ones it knows.

## Use

```sh
berth                     # the TUI
berth list                # every project: state, memory, boot
berth start shop          # start, data stores first
berth stop shop blog      # stop, several at once
berth boot off --all      # nothing starts at boot
berth docker stop         # Docker itself off (asks for your password)
berth list --json         # for scripts and agents
```

`berth --help` and `man berth` say everything, including the JSON shapes and exit codes.

## Install

Needs Linux, Docker, and [Zig](https://ziglang.org) 0.17.1 to build.

```sh
scripts/install.sh        # builds, then copies berth to ~/.local/bin and the man page to ~/.local/share/man
```

You need Docker Engine 19.03 or later and access to its socket (the `docker` group).

## Check

```sh
zig build test                            # unit tests
python3 -I tests/e2e.py zig-out/bin/berth # against real Docker, on throwaway berth-e2e-* containers it removes
```

The end-to-end tests reach Docker only through a filter that shows and allows nothing but their own `berth-e2e-*` containers, so they cannot touch yours.

## Licence

GPL-3.0. See [LICENSE](LICENSE).
