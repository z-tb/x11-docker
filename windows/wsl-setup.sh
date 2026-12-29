#!/usr/bin/env bash
# ----------------------------------------------------------------------
# windows/wsl-setup.sh
#
# One-time setup of an Ubuntu WSL2 distro so x11-docker can build and run.
# Run this INSIDE the WSL distro as your normal user (it uses sudo):
#
#     ./windows/wsl-setup.sh
#
# Safe to re-run: each step checks whether it is already done.
#
# What it does:
#   1. Checks the environment (not root, Ubuntu, WSL2, repo not on /mnt/c)
#      and fixes a wrong system clock before apt is used
#   2. Installs the packages the Makefile and network script need
#   3. Installs Docker Engine from Docker's official apt repo
#   4. Adds you to the docker group
#   5. Enables systemd in /etc/wsl.conf (so dockerd runs as a service)
#   6. Sets the Docker address pool (default 192.168.250.0/24) used for all
#      docker networks, carved into /28s ('kironet' takes one of them)
#   7. Creates /etc/timezone if missing (the Makefile bind-mounts it). The time
#      zone itself comes from Windows, so it is not asked for here
#   8. Checks GUI (WSLg) and GPU (/dev/dri) prerequisites
#   9. Offers to create an SSH key and set up ssh-agent (optional; used for git
#      over SSH and for agent forwarding into the container)
#   10. Offers to clone the x11-docker repo (asks for a destination directory),
#       unless the script is already running from a checkout
#   11. Asks whether to use the ide-extensions policies (public repo, cloned
#       over HTTPS by 'make build'). If not, it creates empty stand-in policy
#       files so the image builds without them
# ----------------------------------------------------------------------
set -uo pipefail

# ----------------------------------------------------------------------
# Logging helpers: single place to control output format
# ----------------------------------------------------------------------
RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
CYAN=$'\033[0;36m'
BWHITE=$'\033[1;37m'
RESET=$'\033[0m'

log.step()  { printf '\n%s==> %s%s\n' "$CYAN" "$1" "$RESET"; }
log.info()  { printf '%s[INFO]%s %s\n' "$CYAN" "$RESET" "$1"; }
log.ok()    { printf '%s[ OK ]%s %s\n' "$GREEN" "$RESET" "$1"; }
log.warn()  { printf '%s[WARN]%s %s\n' "$YELLOW" "$RESET" "$1"; }
log.error() { printf '%s[FAIL]%s %s\n' "$RED" "$RESET" "$1" >&2; }

# Count of items the user must act on after the script finishes
NEEDS_RESTART=0
WARNINGS=0
note_warn() { log.warn "$1"; WARNINGS=$((WARNINGS + 1)); }

# Run a command, show it, and report success or failure.
# Usage: run "description" command args...
run() {
    local desc="$1"; shift
    printf '%s  $ %s%s\n' "$BWHITE" "$*" "$RESET"
    if "$@"; then
        log.ok "$desc"
        return 0
    fi
    log.error "$desc (command failed: $*)"
    return 1
}

# Stop the script on a fatal error, after logging it
die() { log.error "$1"; exit 1; }

# Printed when 'apt-get update' fails. A wrong clock is the usual cause on WSL,
# and WSL copies its clock from Windows, so the fix is on the Windows side.
apt_clock_hint() {
    log.warn "If the errors above mention 'Release file ... is not valid yet' or a bad signature, the system clock is wrong."
    log.warn "WSL copies the Windows clock. In Windows open Settings > Time & language > Date & time, select your time zone,"
    log.warn "turn on 'Set time automatically', and click 'Sync now'. Then run 'wsl --shutdown' in PowerShell,"
    log.warn "reopen the distro and run this script again."
}

# ----------------------------------------------------------------------
# 1. Environment checks
# ----------------------------------------------------------------------
log.step "1/11 Checking environment"

[ "$(id -u)" -ne 0 ] || die "Run as your normal user, not root. The script calls sudo where needed."

if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
else
    die "/etc/os-release not found. This script supports Ubuntu."
fi
[ "${ID:-}" = "ubuntu" ] || die "Detected '${ID:-unknown}'. This script supports Ubuntu only."
log.ok "Ubuntu ${VERSION_ID:-?} (${VERSION_CODENAME:-?})"

if grep -qi microsoft /proc/version 2>/dev/null; then
    log.ok "Running inside WSL"
else
    note_warn "This does not look like WSL. Continuing anyway."
fi

if [ -n "${WSL_INTEROP:-}" ] || [ -d /run/WSL ]; then
    log.ok "WSL2 interop detected"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "$SCRIPT_DIR" in
    /mnt/*) note_warn "Repo is on the Windows drive ($SCRIPT_DIR). Move it under your Linux home (for example ~/apps) for much better file performance." ;;
    *)      log.ok "Repo is on the Linux filesystem ($SCRIPT_DIR)" ;;
esac

log.info "This script asks for sudo (administrator rights inside this Linux environment) to install packages and Docker, adding you to the docker group, and writing /etc/docker/daemon.json, /etc/wsl.conf and /etc/timezone."
log.info "The script itself runs as your normal user. This will also ask to create your SSH key, configure ~/.bashrc, and clone the Kiro container repo."
run "sudo access works" sudo -v || die "sudo is required."

# Check the clock before anything calls apt. WSL2 loses time after the host
# sleeps or a VM is paused, and a clock that is behind makes apt reject the
# package repositories ("Release file ... is not valid yet").
# The reference is the HTTP Date header of the Ubuntu archive (plain HTTP, so a
# wrong clock cannot break TLS certificate checks during this test).
get_reference_epoch() {
    local hdr
    hdr="$(curl -fsSI --max-time 8 http://archive.ubuntu.com 2>/dev/null | tr -d '\r' | sed -n 's/^[Dd]ate: //p' | head -n1)"
    [ -n "$hdr" ] && date -d "$hdr" +%s 2>/dev/null
}

# Sets REF_EPOCH and SKEW (seconds the local clock is behind; negative = ahead).
# Returns 1 if no reference time could be read.
clock_skew() {
    REF_EPOCH="$(get_reference_epoch)" || return 1
    [ -n "$REF_EPOCH" ] || return 1
    SKEW=$(( REF_EPOCH - $(date +%s) ))
}

log.info "Checking the system clock (a wrong clock makes apt reject the package repositories)"
if ! clock_skew; then
    note_warn "Could not read a reference time (no network, or curl is missing). If apt later says 'Release file ... is not valid yet', fix the clock and run this script again."
elif [ "${SKEW#-}" -le 30 ]; then
    log.ok "System clock is accurate (off by ${SKEW}s)"
else
    log.warn "System clock is off by ${SKEW}s (positive means behind)."
    log.info "Why this matters: an incorrect time on a Linux host may affect package installation (apt rejects repositories whose signatures look not yet valid or expired)."
    if sudo hwclock -s 2>/dev/null; then
        log.info "Synced from the hardware clock"
    else
        log.info "hwclock is not available in this distro"
    fi
    if clock_skew && [ "${SKEW#-}" -le 30 ]; then
        log.ok "System clock is now accurate"
    else
        log.info "Setting the clock from the Ubuntu archive's reported time"
        if ! clock_skew; then
            note_warn "Lost the reference time. Fix the clock by hand, then run this script again."
        else
            run "Set the system clock" sudo date -u -s "@${REF_EPOCH}" || note_warn "Could not set the clock."
            if clock_skew && [ "${SKEW#-}" -le 30 ]; then
                log.ok "System clock is now accurate"
            else
                note_warn "Clock is still wrong. WSL takes its time from Windows: check the Windows (or VM) clock, then run 'wsl --shutdown' in PowerShell and try again."
            fi
        fi
    fi
    log.info "WSL can drift again after the host sleeps. If it does, rerun this script or run: sudo hwclock -s"
fi

# ----------------------------------------------------------------------
# 2. Base packages
#    make, python3, git, openssh-client : used by the Makefile
#    iptables                           : used by host-setup-docker-network.py
#    ca-certificates, curl, gnupg       : needed to add Docker's apt repo
# ----------------------------------------------------------------------
log.step "2/11 Installing base packages"

run "Update apt package index" sudo apt-get update || { apt_clock_hint; die "apt-get update failed."; }
run "Install base packages" sudo apt-get install -y \
    make python3 git openssh-client iptables sudo \
    ca-certificates curl gnupg || die "Base package install failed."

# ----------------------------------------------------------------------
# 3. Docker Engine from Docker's official apt repo
#    Installed inside WSL (not Docker Desktop) so the iptables isolation
#    rules are applied on the same kernel as the Docker daemon.
# ----------------------------------------------------------------------
log.step "3/11 Installing Docker Engine"

if command -v docker >/dev/null 2>&1 && dpkg -s docker-ce >/dev/null 2>&1; then
    log.ok "Docker Engine already installed ($(docker --version 2>/dev/null))"
else
    KEYRING=/etc/apt/keyrings/docker.asc
    run "Create keyring directory" sudo install -m 0755 -d /etc/apt/keyrings || die "Could not create /etc/apt/keyrings."
    run "Download Docker GPG key" sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o "$KEYRING" || die "Could not download Docker GPG key."
    run "Make key readable" sudo chmod a+r "$KEYRING" || die "chmod on $KEYRING failed."

    REPO_LINE="deb [arch=$(dpkg --print-architecture) signed-by=$KEYRING] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable"
    printf '%s  $ write /etc/apt/sources.list.d/docker.list%s\n' "$BWHITE" "$RESET"
    if echo "$REPO_LINE" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null; then
        log.ok "Docker apt repository added"
    else
        die "Could not write /etc/apt/sources.list.d/docker.list."
    fi

    run "Refresh apt package index" sudo apt-get update || { apt_clock_hint; die "apt-get update failed."; }
    run "Install Docker packages" sudo apt-get install -y \
        docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin || die "Docker install failed."
fi

# ----------------------------------------------------------------------
# 4. docker group (the Makefile reads it with: getent group docker)
# ----------------------------------------------------------------------
log.step "4/11 Configuring the docker group"

getent group docker >/dev/null || run "Create docker group" sudo groupadd docker || die "groupadd failed."
if id -nG "$USER" | tr ' ' '\n' | grep -qx docker; then
    log.ok "$USER is already in the docker group"
else
    run "Add $USER to docker group" sudo usermod -aG docker "$USER" || die "usermod failed."
    NEEDS_RESTART=1
fi

# ----------------------------------------------------------------------
# 5. systemd in WSL so the docker service starts automatically
# ----------------------------------------------------------------------
log.step "5/11 Enabling systemd in /etc/wsl.conf"

if [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]; then
    log.ok "systemd is already running as PID 1"
elif grep -qE '^\s*systemd\s*=\s*true' /etc/wsl.conf 2>/dev/null; then
    log.ok "systemd=true already set in /etc/wsl.conf (restart WSL to apply)"
    NEEDS_RESTART=1
else
    printf '%s  $ append [boot] systemd=true to /etc/wsl.conf%s\n' "$BWHITE" "$RESET"
    if printf '\n[boot]\nsystemd=true\n' | sudo tee -a /etc/wsl.conf >/dev/null; then
        log.ok "systemd enabled in /etc/wsl.conf"
        NEEDS_RESTART=1
    else
        die "Could not write /etc/wsl.conf."
    fi
fi

if [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ]; then
    run "Enable docker service at boot" sudo systemctl enable docker || note_warn "Could not enable docker service."
    run "Start docker service now" sudo systemctl start docker || note_warn "Could not start docker service."
else
    log.info "Skipping service enable/start until WSL restarts with systemd"
fi

# ----------------------------------------------------------------------
# 6. Docker address pool
#    usr/local/bin/host-setup-docker-network.py (run by 'make run') creates the
#    isolated 'kironet' network. It takes a subnet from "default-address-pools"
#    in /etc/docker/daemon.json, and stops to ask for one when none is set.
#    The pool "base" is the whole range Docker may use for its networks. "size"
#    is the prefix length of each network carved from it: a /24 base with size
#    28 holds 16 networks of 14 addresses. 'kironet' takes one /28 and the rest
#    stay available for other networks (for example compose projects).
# ----------------------------------------------------------------------
log.step "6/11 Docker address pool"

DAEMON_JSON="/etc/docker/daemon.json"
DEFAULT_POOL="192.168.250.0/24"

# Returns 0 if $1 is an IPv4 CIDR that overlaps no existing route.
# 'ip route show root' lists routes inside the range, 'match' lists routes
# that cover it. 'ip' itself rejects bad octets and prefix lengths.
pool_is_free() {
    local cidr="$1" found
    if ! [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || ! ip -4 route show root "$cidr" >/dev/null 2>&1; then
        log.warn "'$cidr' is not a valid IPv4 CIDR (example: $DEFAULT_POOL)."
        return 1
    fi
    found="$( (ip -4 route show root "$cidr"; ip -4 route show match "$cidr") | grep -v '^default' )"
    if [ -n "$found" ]; then
        log.warn "'$cidr' overlaps existing route(s):"
        printf '    %s\n' "$found"
        return 1
    fi
    return 0
}

CURRENT="$(sudo cat "$DAEMON_JSON" 2>/dev/null | tr -d '[:space:]')"

if printf '%s' "$CURRENT" | grep -q 'default-address-pools'; then
    log.ok "default-address-pools already set in $DAEMON_JSON (leaving it unchanged)"
else
    POOL_CIDR="$DEFAULT_POOL"
    if [ -t 0 ]; then
        log.info "Docker needs a private address range for its networks ('kironet' will take a /28 of it). It must not collide with your office, VPN or home networks."
        while true; do
            read -r -p "Subnet for docker networks [${DEFAULT_POOL}]: " POOL_CIDR
            POOL_CIDR="${POOL_CIDR:-$DEFAULT_POOL}"
            pool_is_free "$POOL_CIDR" && break
        done
    elif ! pool_is_free "$POOL_CIDR"; then
        note_warn "Default pool $POOL_CIDR is unusable here. Set default-address-pools in $DAEMON_JSON by hand."
        POOL_CIDR=""
    fi

    if [ -n "$POOL_CIDR" ]; then
        PREFIX="${POOL_CIDR#*/}"
        POOL_SIZE=$(( PREFIX > 28 ? PREFIX : 28 ))
        POOL_JSON="$(printf '"default-address-pools": [ { "base": "%s", "size": %s } ]' "$POOL_CIDR" "$POOL_SIZE")"
        if [ -z "$CURRENT" ] || [ "$CURRENT" = "{}" ]; then
            run "Create /etc/docker" sudo mkdir -p /etc/docker || note_warn "Could not create /etc/docker."
            printf '%s  $ write %s%s\n' "$BWHITE" "$DAEMON_JSON" "$RESET"
            if printf '{\n  %s\n}\n' "$POOL_JSON" | sudo tee "$DAEMON_JSON" >/dev/null; then
                log.ok "Docker address pool set to $POOL_CIDR (networks of /$POOL_SIZE)"
                if [ "$(ps -p 1 -o comm= 2>/dev/null)" = "systemd" ] && systemctl is-active --quiet docker; then
                    run "Restart docker to apply the pool" sudo systemctl restart docker || note_warn "Could not restart docker. Run: sudo systemctl restart docker"
                else
                    log.info "Docker is not running yet. The pool applies when it starts."
                fi
            else
                note_warn "Could not write $DAEMON_JSON."
            fi
        else
            # Other settings exist. Merging JSON by hand is safer than guessing.
            note_warn "$DAEMON_JSON already has other settings. Add this line inside the top-level { }, then run: sudo systemctl restart docker"
            printf '    %s\n' "$POOL_JSON"
        fi
    fi
fi

# ----------------------------------------------------------------------
# 7. /etc/timezone (bind-mounted read-only by 'make run')
#    WSL takes its time zone from Windows each time it boots, so this script
#    does not ask for one. It only makes sure /etc/timezone exists, because the
#    Makefile mounts it. If the zone is wrong, change it in Windows.
# ----------------------------------------------------------------------
log.step "7/11 Checking /etc/timezone"
if [ -f /etc/timezone ]; then
    log.ok "/etc/timezone exists ($(cat /etc/timezone))"
else
    TZ_NAME="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
    if [ -z "$TZ_NAME" ] && [ -L /etc/localtime ]; then
        TZ_NAME="$(readlink /etc/localtime | sed 's|.*/zoneinfo/||')"
    fi
    TZ_NAME="${TZ_NAME:-Etc/UTC}"
    printf '%s  $ write %s to /etc/timezone%s\n' "$BWHITE" "$TZ_NAME" "$RESET"
    if echo "$TZ_NAME" | sudo tee /etc/timezone >/dev/null; then
        log.ok "Created /etc/timezone ($TZ_NAME)"
    else
        note_warn "Could not create /etc/timezone. 'make run' bind mount may fail."
    fi
fi
log.info "WSL follows the Windows time zone. If the time is wrong, set it in Windows (Settings > Time & language > Date & time), then run 'wsl --shutdown' in PowerShell and reopen the distro."
# ----------------------------------------------------------------------
# 8. GUI and GPU checks (report only, nothing is changed)
# ----------------------------------------------------------------------
log.step "8/11 Checking GUI and GPU prerequisites"

if [ -n "${DISPLAY:-}" ]; then
    log.ok "DISPLAY is set (${DISPLAY})"
else
    note_warn "DISPLAY is not set. WSLg needs Windows 11 and a current 'wsl --update'."
fi

if [ -d /tmp/.X11-unix ]; then
    log.ok "/tmp/.X11-unix exists"
else
    note_warn "/tmp/.X11-unix is missing. GUI apps will not display (check WSLg)."
fi

if [ -d /dev/dri ]; then
    log.ok "/dev/dri exists"
else
    note_warn "/dev/dri is missing. 'make run' mounts it, so remove or guard that --volume line in the Makefile."
fi


# ----------------------------------------------------------------------
# 9. SSH key and ssh-agent (guided)
#    Optional, but recommended. Why it is offered:
#      - 'make run' forwards the host ssh-agent socket into the container,
#        so git over SSH works there without copying private keys in
#      - you need an SSH key for your own private repos and for pushing over SSH
#    (The ide-extensions repo is public and cloned over HTTPS, so it needs no key.)
#    The agent is started once per WSL session through a block in ~/.bashrc
#    (fixed socket at ~/.ssh/agent.sock), so every terminal shares it.
# ----------------------------------------------------------------------
log.step "9/11 SSH key and ssh-agent"

SSH_KEY="$HOME/.ssh/id_ed25519"
AGENT_SOCK="$HOME/.ssh/agent.sock"
BASHRC="$HOME/.bashrc"
MARK_BEGIN="# >>> wsl-setup ssh-agent >>>"
MARK_END="# <<< wsl-setup ssh-agent <<<"

ssh_skip_warning() {
    note_warn "SSH setup skipped. Until it is done:"
    log.warn "  - 'make run' starts without SSH agent forwarding (SSH_AUTH_SOCK empty)"
    log.warn "  - git over SSH inside the container will not work (HTTPS clones still work)"
    log.warn "Re-run this script, or use ssh-keygen and ssh-add yourself."
}

if [ ! -t 0 ]; then
    log.info "Not an interactive terminal, cannot guide SSH setup."
    ssh_skip_warning
else
    log.info "An SSH key and ssh-agent are optional. They give you git over SSH, and the agent is forwarded into the container by 'make run'."
    # Look for an existing private key first (files named id_*, ignoring .pub)
    EXISTING_KEY="$(ls "$HOME"/.ssh/id_* 2>/dev/null | grep -v '\.pub$' | head -n1)"
    if [ -n "$EXISTING_KEY" ]; then
        log.info "An SSH key already exists ($EXISTING_KEY). Remove it if you wish to generate a new one."
        SSH_KEY="$EXISTING_KEY"
        ANSWER="Y"   # nothing to ask: just make sure the agent is set up with this key
    else
        read -r -p "Set up your SSH key and ssh-agent now? [Y/n] " ANSWER
    fi
    case "${ANSWER:-Y}" in
        [Yy]*)
            # --- a. key ---
            run "Ensure ~/.ssh exists with mode 700" install -d -m 700 "$HOME/.ssh" || note_warn "Could not prepare ~/.ssh."
            if [ -n "$EXISTING_KEY" ]; then
                log.ok "Using the existing SSH key: $SSH_KEY"
            else
                log.info "No SSH key found. Creating an ed25519 key."
                log.info "You will be asked for a passphrase. Use one: it protects the key if the file is copied."
                read -r -p "Comment for the key (usually your email) [${USER}@$(hostname)]: " KEY_COMMENT
                KEY_COMMENT="${KEY_COMMENT:-${USER}@$(hostname)}"
                if ! run "Generate ed25519 key" ssh-keygen -t ed25519 -C "$KEY_COMMENT" -f "$SSH_KEY"; then
                    note_warn "Key generation failed or was cancelled."
                    ssh_skip_warning
                fi
            fi

            if [ -f "$SSH_KEY" ]; then
                # --- b. persistent agent block in ~/.bashrc ---
                if grep -qF "$MARK_BEGIN" "$BASHRC" 2>/dev/null; then
                    log.ok "ssh-agent block already present in $BASHRC"
                else
                    printf '%s  $ append ssh-agent block to %s%s\n' "$BWHITE" "$BASHRC" "$RESET"
                    if cat >> "$BASHRC" <<BASHRC_EOF

$MARK_BEGIN
# Reuse one ssh-agent for all terminals. ssh-add exit codes:
# 0 = keys loaded, 1 = agent running with no keys, 2 = no agent reachable.
export SSH_AUTH_SOCK="\$HOME/.ssh/agent.sock"
ssh-add -l >/dev/null 2>&1
if [ \$? -eq 2 ]; then
    rm -f "\$SSH_AUTH_SOCK"
    eval "\$(ssh-agent -a "\$SSH_AUTH_SOCK" -s)" >/dev/null
fi
$MARK_END
BASHRC_EOF
                    then
                        log.ok "Added ssh-agent block to $BASHRC (active in new terminals)"
                    else
                        note_warn "Could not write to $BASHRC."
                    fi
                fi

                # --- c. start agent now and load the key ---
                export SSH_AUTH_SOCK="$AGENT_SOCK"
                ssh-add -l >/dev/null 2>&1
                if [ $? -eq 2 ]; then
                    rm -f "$SSH_AUTH_SOCK"
                    eval "$(ssh-agent -a "$SSH_AUTH_SOCK" -s)" >/dev/null
                fi
                if ssh-add -l 2>/dev/null | grep -q .; then
                    if ssh-add -l 2>&1 | grep -q "no identities"; then
                        run "Load key into ssh-agent (enter your passphrase)" ssh-add "$SSH_KEY" || note_warn "Could not load the key into ssh-agent."
                    else
                        log.ok "ssh-agent already has keys loaded"
                    fi
                fi

                # --- d. register a newly created public key with GitHub ---
                #     (an existing key is assumed to be registered already; step e tests it)
                if [ -z "$EXISTING_KEY" ]; then
                    printf '\n%sYour PUBLIC key (safe to share):%s\n' "$BWHITE" "$RESET"
                    cat "${SSH_KEY}.pub"
                    printf '\n%sAdd it to GitHub:%s https://github.com/settings/ssh/new\n' "$BWHITE" "$RESET"
                    log.info "If your organization uses SSO, authorize the key for the org after adding it (Configure SSO)."
                    read -r -p "Press Enter once the key is added to GitHub (or type 's' to skip the test): " SKIP_TEST
                fi
                # --- e. test GitHub ---
                if [ "${SKIP_TEST:-}" != "s" ]; then
                    GH_OUT="$(ssh -T git@github.com 2>&1 || true)"
                    if echo "$GH_OUT" | grep -q "successfully authenticated"; then
                        log.ok "GitHub SSH authentication works"
                    else
                        note_warn "GitHub SSH test did not succeed: $GH_OUT"
                    fi
                fi
                SSH_CONFIGURED=1
            fi
            ;;
        *) ssh_skip_warning ;;
    esac
fi

# ----------------------------------------------------------------------
# 10. Offer to clone the repo, unless this script is already running from a
#     checkout (HTTPS, so no SSH key is needed for this step)
# ----------------------------------------------------------------------
log.step "10/11 Cloning the x11-docker repository"

REPO_URL="https://github.com/z-tb/x11-docker"
CLONE_DIR=""

# If this script lives in a checkout of the repo (windows/ inside it), there is nothing to clone.
SELF_REPO=""
if [ -f "$SCRIPT_DIR/../Makefile" ] && git -C "$SCRIPT_DIR/.." rev-parse --git-dir >/dev/null 2>&1; then
    SELF_REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

if [ -n "$SELF_REPO" ]; then
    log.ok "Already running from a checkout of the repository ($SELF_REPO), nothing to clone"
    CLONE_DIR="$SELF_REPO"
elif [ ! -t 0 ]; then
    log.info "Not an interactive terminal, skipping clone prompt. To clone later: git clone $REPO_URL"
else
    read -r -p "Clone $REPO_URL now? [Y/n] " ANSWER
    case "${ANSWER:-Y}" in
        [Yy]*)
            read -r -p "Destination directory [${HOME}]: " DEST
            DEST="${DEST:-$HOME}"
            DEST="${DEST/#\~/$HOME}"   # expand a leading ~
            case "$DEST" in
                /mnt/*) note_warn "Destination is on the Windows drive. A Linux path such as \$HOME performs much better." ;;
            esac
            CLONE_DIR="$DEST/x11-docker"
            if [ -d "$CLONE_DIR/.git" ]; then
                log.ok "Already cloned at $CLONE_DIR"
            elif ! run "Create $DEST" mkdir -p "$DEST"; then
                note_warn "Could not create $DEST, skipping clone."
                CLONE_DIR=""
            elif ! run "Clone repository into $CLONE_DIR" git clone "$REPO_URL" "$CLONE_DIR"; then
                note_warn "Clone failed. Try manually: git clone $REPO_URL $CLONE_DIR"
                CLONE_DIR=""
            fi
            ;;
        *) log.info "Skipping clone" ;;
    esac
fi

# ----------------------------------------------------------------------
# 11. ide-extensions policies (optional)
#     The Dockerfile copies ide-extensions/kiro/policy.json and
#     ide-extensions/vscode/policy.json into the image (/etc/kiro, /etc/vscode)
#     and checks that they are valid JSON. Normally 'make build' clones them
#     from the public repo over HTTPS. To build without the policies, empty
#     stand-ins let the image build, and 'make -o ide-extensions-update build'
#     skips the clone. Empty policies mean NO extension restrictions are applied
#     in the container.
# ----------------------------------------------------------------------
log.step "11/11 IDE extension policies (ide-extensions)"

BUILD_CMD="make build"
REPO_DIR="$CLONE_DIR"
if [ -z "$REPO_DIR" ] && [ -f "$SCRIPT_DIR/../Makefile" ]; then
    REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

if [ ! -t 0 ]; then
    log.info "Not an interactive terminal: 'make build' will fetch the ide-extensions policies. To build without them, run these in the repo root:"
    log.info "  mkdir -p ide-extensions/kiro ide-extensions/vscode && echo '{}' | tee ide-extensions/kiro/policy.json > ide-extensions/vscode/policy.json"
    log.info "  make -o ide-extensions-update build"
elif [ -z "$REPO_DIR" ]; then
    log.info "No x11-docker checkout found, so there is nothing to set up here. Run this script again after cloning."
else
    log.info "The image installs managed Kiro/VS Code extension policies from the public wslh-bio/ide-extensions repo (cloned over HTTPS)."
    read -r -p "Use the ide-extensions policies? [Y/n] " ANSWER
    case "${ANSWER:-Y}" in
        [Yy]*)
            log.ok "'make build' will fetch the policies from the ide-extensions repo"
            ;;
        *)
            log.info "Creating empty stand-in policy files in $REPO_DIR/ide-extensions (this directory is gitignored)"
            if run "Create policy directories" mkdir -p "$REPO_DIR/ide-extensions/kiro" "$REPO_DIR/ide-extensions/vscode"; then
                for f in kiro vscode; do
                    POLICY="$REPO_DIR/ide-extensions/$f/policy.json"
                    if [ -s "$POLICY" ]; then
                        log.ok "$f/policy.json already exists (keeping it)"
                    elif printf '{}\n' > "$POLICY"; then
                        log.ok "Created empty $f/policy.json"
                    else
                        note_warn "Could not write $POLICY"
                    fi
                done
                BUILD_CMD="make -o ide-extensions-update build"
                note_warn "No extension restrictions will be applied in the container (empty policies). If your organization requires them, delete the ide-extensions directory and run 'make build' to fetch the real ones."
            else
                note_warn "Could not create the policy directories."
            fi
            ;;
    esac
fi

# ----------------------------------------------------------------------
# Summary
# ----------------------------------------------------------------------
printf '\n%s======================= SUMMARY =======================%s\n' "$CYAN" "$RESET"
if [ "$NEEDS_RESTART" -eq 1 ]; then
    log.warn "Restart WSL to apply group and systemd changes. In PowerShell run:  wsl --shutdown"
    log.info "Then reopen the distro and run this script again to finish the Docker service steps."
fi
if [ "$WARNINGS" -gt 0 ]; then
    log.warn "$WARNINGS item(s) above need attention."
fi
if [ "$NEEDS_RESTART" -eq 0 ] && [ "$WARNINGS" -eq 0 ]; then
    log.ok "Setup complete."
fi
if [ "${SSH_CONFIGURED:-0}" -eq 1 ]; then
    log.info "Open a new terminal (or run: source ~/.bashrc) so SSH_AUTH_SOCK is set before 'make run'."
fi
if [ -n "$CLONE_DIR" ]; then
    log.info "Next: cd $CLONE_DIR && $BUILD_CMD && make run"
else
    log.info "Next: cd to the repo and run: $BUILD_CMD && make run"
fi
