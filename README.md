# Dockerized X11 Environment for LLM/plugin isolation

This project provides a Dockerized development environment capable of running X11 graphical applications from within the container. This allows for a containerized security boundary around the application and data it has access to. I primarily use this as a DevOps environment so much of the tooling to support that work is included. Various LLM environments like Amazon Kiro IDE can be pulled in during build time. VS Code is pulled in which gives some isolation around their problematic plugin ecosystem. Much of this project was developed using LLM tooling.

The environment supports:
* X11 forwarding from the host (a Xephyr version is on the `feature/xephyr-x11` branch)
* Volume mounting for persistence
* Optional IDE/LLM tooling (Kiro, Claude, VS Code)
* An isolated Docker network that cannot reach private networks (RFC1918) or the host

This started as a project using [Xephyr](https://www.x.org/archive/X11R7.5/doc/man/man1/Xephyr.1.html#toc7) for a dedicated X display which is faster than VNC, but difficult to use cut-and-paste with. Using `ssh -X` to display remote X apps is fine too, but there can be some limitations and latency with the compression and ciphers. The X11 pass-through was the next idea, so the Xephyr version now lives on the `feature/xephyr-x11` branch. It's really designed for those who need a consistent X11 environment (or one managed by a security team) for testing, development, or experimentation.  It runs on Linux and on Windows through WSL2 (see `windows/wsl-setup.sh`). macOS is untested.

Sound support was originally available from the container also but it was added as a curiosity rather than out of need and haven't maintained it.

---

## Purpose / Security-minded rationale

This setup is designed for better isolation of applications and data instead of just running an application blindly on a host system and hoping everything is fine (you know, the way we've been doing it). Malicious extensions and plugins are becoming more common, and running an AI stack within easy reach of data is becoming commonplace. This project attempts to narrow the opportunities for those attack surfaces by isolating the data and application runtime inside a container.  

That said, this is still subject to all the regular foot‑guns of Docker. Some steps that are taken to remedy some of the common docker problems:
* A user account is created in the container at start-up (`xdocker` by default, set with `CON_USER`) using your host UID and GID, so starting the container isn't just a root shell.
* Your real home directory is not mounted. The container gets its own home, `SRC_HOME` (default `./dockerhome`), mounted read-write at `/home/xdocker`. Files that need to persist, such as the `~/.kiro` settings, live there.
* The `/apps` directory is mounted read-write from `APP_PATH` (default `$HOME/apps`) so you can work on projects.
* The `sudo` package is installed to make it easier to administer/experiment/investigate inside the container
* Credential directories are mounted as memory-only tmpfs, so tokens stored there are never written to the bind-mounted home on disk. This is a starting list and more locations may be added later. Today it covers `~/.aws/sso/cache`, `~/.docker` and `~/.config/gh`. The contents are lost when the container stops, so you sign in again on each start. Processes inside the container (including AI agents and extensions) can still read them while it is running, so this limits exposure at rest only. The mounts are the `--tmpfs` flags in the `run` and `rundock` targets of the Makefile.

Be aware Docker itself introduces attack surfaces that could be exercised if malicious software runs inside the container; these vectors are becoming easier to exploit as automation and AI tools improve. Having isolation and consistency is a good first step for safe development workflows, but it is not a complete security boundary. Still, it's better than just trusting fate.

All this being what it is, there are two notable security related work-arounds needed to get Kiro to run in the container:
* The Chromium startup script is modified to start using `--no-sandbox`
* Kiro must be started using `--no-sandbox` (or use the `ks` alias defined in `/etc/bash.bashrc`)

Kiro uses Chromium for sign-on but the only available Chromium package on Ubuntu is a "Snap" which doesn't work in the container and has it's own set of security issues anyway. To get around this, I added the [Xtradb](https://launchpad.net/~xtradeb/+archive/ubuntu/apps) repo in the container and pull in the Chromium package from there. Chromium is super dependendent on system features which don't work the same way in Docker without turning the container into little more than a root shell so unless there's a way to configure Kiro to use firefox instead, this "works". I would not recommend using Chromium in the container for anything else besides logging into Kiro. If it pops up for some reason, like installing a Kiro exension, be super careful. 

Kiro must be started with `kiro --no-sandbox` for the same reasons above. Simply running `kiro` will just get you a blank stare from your terminal.

Symlinks are connected in the container from `/mnt/home/$USER` to `$HOME` which Kiro needs to maintain persistence. This way plugins and things for Kiro won't have to be installed every time you start the container. Some other directories (`.config/pulse`) are volume-mounted R/W on the R/O volume mount for `/mnt/home/$USER`. This allows for some pieces of $HOME on the host to be written to, but the majority of $HOME on the host remains read-only, or mostly ephemeral. Those symlinks are created from `/etc/bash.bashrc` so see the Dockerfile if you want to edit the source file to disable them.

I should mention the `vcode` directory contains a shell script you can drop into your path that will give you some single-instance usability of the containerized install of VS Code. It's not exactly perfect but will work for simple edits.  It does gymnastics with the runtime arguments and volume mounts to provide some amount of sanity and persistence, if needed. There is room to build this out.  I use it for one-shot edits one a directory of files or single files when primarly working at the command line.  

Lastly, there are many ways to butcher docker security in the interest of increasing usability. Custom [Seccomp profiles](https://docs.docker.com/engine/security/seccomp/) seem like the most [favorable and granular](https://stackoverflow.com/questions/76833201/how-to-run-chrome-securely-in-docker) method so there are indeed other ways to cross this bridge.

---

## Features
* Non-root user created in the container at start-up, matching your host UID/GID to avoid permission issues.
* Passwordless sudo for the non-root user (adjustable if you prefer).
* Optional add-ons chosen with `WITH_*` variables, for example Amazon Kiro IDE (`WITH_KIRO=1`). See "Building the Docker Image".
* Forward X11 display to host.
* Volume mounts for `/apps`, `/scratch` and the container home directory.

**Home directory and mounts (persistence):**
* The container user is created when the container starts, by `usr/local/bin/entrypoint.sh`, from the UID, GID and name that `make run` passes in. It is not created at build time.
* `make run` mounts `SRC_HOME` (default `./dockerhome`) at `/home/xdocker`, read-write. Kiro settings and other files kept in the home directory persist there.
* `$HOME/apps` on the host (`APP_PATH`) is mounted at `/apps`, read-write, so you can edit and build projects there.
* `SCRATCH_PATH` (default `./scratch`, in the repository directory) is mounted at `/scratch`, read-write, for temporary files you want to share between the host and the container.
* If the host has no SSH agent, the entrypoint tries to link `~/.ssh` to `/mnt/home/<user>/.ssh`. That path exists only if you mount it yourself.
* All mounts are defined in the `run` and `rundock` targets of the Makefile. Edit them there if you need stricter access.

**Note:** `make run` and `make rundock` first run `host-dirs`, which creates the host directories they mount (listed in `HOST_DIRS`) as your user. If a directory cannot be created, the command stops with an error that names it.
---
## Prerequisites

* Docker installed on the host

---

## Building the Docker Image
Build the image with:

```bash
make build
```

This creates an image named `x11-image:latest`, built for your host user (UID, GID and user name are passed in as build arguments). The first step is `ide-extensions-update`, which clones the `ide-extensions` repo over HTTPS, so the build needs network access.
To rebuild without cache:

```bash
make rebuild
```

Optional tools are chosen with `WITH_*` variables. For example:

```bash
# To keep your choices between pulls, put them in a `.make` file in this directory 
# (for example `WITH_CLAUDE = 1`). Run `make info` to see the values in effect.
make build WITH_CLAUDE=1 WITH_GOLANG=1
---
## Running the Docker Container
### Interactive session
```bash
make run
```
  
This starts a container named `x11-kiro` and opens a bash shell as the container user (`xdocker`). Before the container starts, `make run` does the following:
* **Network setup.** It runs `host-setup-docker-network` with `sudo`, so you will be asked for your password. This creates the `kironet` Docker network and adds host firewall rules that block the container from reaching private networks (RFC1918) and the host. Run `make run DOCKER_NETWORK=` to skip this and use the default Docker network.
* **Kiro steering files.** If the files in `kiro-steering/` are new or changed, it asks whether to install them.
* **Host directories.** It creates the host directories it mounts: `$HOME/apps` (`APP_PATH`), the container home directory (`./dockerhome` by default, set with `SRC_HOME`) and the scratch directory (`SCRATCH_PATH`). If one cannot be created, it stops with an error naming it.

The container mounts the X11 socket, your home directory (`SRC_HOME`, at `/home/xdocker`), `$HOME/apps` (at `/apps`, set with `APP_PATH`) and `SCRATCH_PATH` (at `/scratch`, default `./scratch`). If an SSH agent is running on the host, it is forwarded into the container. The AWS SSO cache, `~/.docker` and `~/.config/gh` are memory-only (tmpfs), so tokens stored there are not written to disk and are lost when the container stops.

The container is started with `--rm`, so it is deleted when you exit. Only the mounted directories keep their contents.

To start Kiro inside the container, use `ks` (an alias for `kiro --no-sandbox`). Plain `kiro` will not start.

### Docker-in-Docker session
```bash
make rundock
```
This is like `make run`, but also mounts the host's Docker socket, so Docker commands inside the container control the host's Docker. That gives the container a lot of access to the host. Use it for short sessions only. The container is named `x11-kiro-docksock`.

### Refreshing DNS
If the host's DNS servers change while a container is running (for example after connecting to a VPN), run `make dns-renew` to copy the current DNS servers on the host into the running containers. The change lasts until the container restarts.


## Stopping and Cleaning
Stop the running container:
```bash
make stop
```
Stop the Docker-in-Docker container:
```bash
make stopdock
```
Because containers are started with `--rm`, stopping one also removes it. To stop both containers and delete the image:
```bash
make clean
```
After `make clean` you need to run `make build` again before the next `make run`.
---
## Notes & tips

* The Dockerfile targets **Ubuntu 24.04**.
* Kiro IDE installation is optional and controlled via `WITH_KIRO` build argument in the Makefile.
* Symlinks inside the container point to `/mnt/$USER_HOME/*` targets; the security and persistence semantics follow how you mount those host paths (read‑only vs read‑write). Double‑check your `docker run` flags if you need stricter controls.
* If you do not want `sudo` in the container, remove it from the Dockerfile or adjust the created sudoers file — but remember many troubleshooting tasks become easier with it available.
* Running a full desktop environment in Docker is unconventional — treat this as a reproducible development/testing environment rather than a hardened production appliance.

---

## Makefile Targets Summary

| Target                      | Description |
|-----------------------------|-------------|
| `build`                     | Build the Docker image using cached layers |
| `rebuild`                   | Build the Docker image without cache |
| `run`                       | Create the isolated network if needed, then run the container interactively and start Kiro |
| `rundock`                   | Like `run`, with Docker-in-Docker access. Not for long sessions: it gives the container a lot of host root access |
| `stop`                      | Stop the container |
| `stopdock`                  | Stop the Docker-in-Docker container |
| `clean`                     | Stop and remove the containers and the image |
| `connect`                   | Start an interactive shell in the running container |
| `host-dirs`                 | Create the host directories that `run` and `rundock` mount (`APP_PATH`, the container home, `SCRATCH_PATH`). Runs automatically before them and stops with an error if one cannot be created |
| `host-setup-docker-network` | Create the `kironet` network and apply the host firewall rules that block RFC1918 and the host. Runs automatically before `run` and `rundock` |
| `dns-renew`                 | Copy the host's current DNS servers into the running containers' `/etc/resolv.conf`. The change lasts until the container restarts |
| `kiro-steering`             | Offer to install the steering files from `kiro-steering/` into `~/.kiro/steering`. Existing files are backed up first |
| `ide-extensions-update`     | Clone or update the `ide-extensions` repo that the build copies into the image. Runs automatically before `build` and `rebuild` |
| `test`                      | Run the firewall integration tests in `tests/` (needs root and `python3-pytest`) |
| `push`                      | Tag the image and push it to Docker Hub |
| `info`                      | Show the current build and run settings |
---
