# ----------------------------------------------------------------------
# Makefile for building and running X11 + Kiro IDE Docker
# ----------------------------------------------------------------------
# Optional local settings - don't check into git
-include .make

# ----------------------------------------------------------------------
# .make - Your own preferences can be created locally so future pull doesn't overwrite
# WITH_KIRO        ?= 1
# WITH_AWS_CLI     ?= 0
# WITH_TOFU        ?= 0
# ...
# ----------------------------------------------------------------------
-include $(CURDIR)/.make

.PHONY: build rebuild run runm stop clean connect runx runx2 xrunx info

# ----------------------------------------------------------------------
# Image / container names
# ----------------------------------------------------------------------
IMAGE_NAME       := x11-image
CONTAINER_NAME   := x11-kiro
SOCK_CONTAINER   := $(CONTAINER_NAME)-docksock

# ----------------------------------------------------------------------
# writable project path and container mount location
# ----------------------------------------------------------------------
APP_PATH         ?= $(HOME)/apps/
CONT_APP_MNT     ?= /apps

# ----------------------------------------------------------------------
# scratch directory shared with the container (host path and mount location)
# ----------------------------------------------------------------------
SCRATCH_PATH     ?= ./scratch
CONT_SCRATCH_MNT ?= /scratch

# ----------------------------------------------------------------------
# User info
# ----------------------------------------------------------------------
USER_UID         := $(shell id -u)
USER_GROUP_GID   := $(shell id -g)
USER_GROUP_NAME  := $(shell id -gn)
USER_NAME        := $(shell id -un)
USER_SHELL       := /bin/bash
USER_HOME        := $(HOME)


# ----------------------------------------------------------------------
# This is the default displayed username in the container (using specified UID/GID).
# You can override this on the CLI or in .make file: eg CON_USER=$(shell id -un) or CON_USER=user101
# ----------------------------------------------------------------------
CON_USER         ?= xdocker

# ----------------------------------------------------------------------
# The home directory (source) to use for /home/${CON_USER}.
# This allows for isolation of runtime user's "real" home directory in container.
# Maintains persistence, only active in container so any docker content is meshed with runtime user content.
# ----------------------------------------------------------------------
SRC_HOME         ?= ./dockerhome

# ----------------------------------------------------------------------
# Host directories that host-dirs creates before the container starts, so
# Docker does not create them as root. Separate entries with spaces, so the
# paths themselves must not contain spaces.
# ----------------------------------------------------------------------
HOST_DIRS        ?= $(APP_PATH) \
                    $(SRC_HOME)/.kiro \
                    $(SRC_HOME)/bash \
                    $(SRC_HOME)/.config/Kiro \
                    $(SRC_HOME)/.ssh \
                    $(SCRATCH_PATH)

# ----------------------------------------------------------------------
# Docker group for socket forwarding - if using Docker inside container
# ----------------------------------------------------------------------
DOCKER_GID       := $(shell getent group docker | cut -d: -f3)

# ----------------------------------------------------------------------
# Docker group for socket forwarding - if using Docker inside container
# ----------------------------------------------------------------------
DOCKER_NETWORK   := kironet

# ----------------------------------------------------------------------
# Optional installation flags
# Can override in .make
# ----------------------------------------------------------------------
WITH_KIRO        ?= 1
WITH_AWS_CLI     ?= 1
WITH_TOFU        ?= 1
WITH_VSCODE      ?= 1
WITH_CLAUDE      ?= 0
WITH_BREW        ?= 0
WITH_SPACECTL    ?= 0
WITH_GHCLI       ?= 0
WITH_DOCKER      ?= 1
WITH_GOLANG      ?= 0
 
# ----------------------------------------------------------------------
# colors for shell messagees
# ----------------------------------------------------------------------
YELLOW := \033[0;33m
RED    := \033[0;31m
CYAN   := \033[0;36m
BWHITE := \033[1;37m
RESET  := \033[0;0m

# ----------------------------------------------------------------------
# supplemental groups for runtime user add to the container user groups
# use current user groups, or define your own here
# ----------------------------------------------------------------------
SUPP_GROUPS := $(shell id -Gn | tr ' ' '\n' | while read g; do \
    gid=$$(getent group "$$g" | cut -d: -f3); \
    [ -n "$$gid" ] && printf "%s:%s," "$$g" "$$gid"; \
done | sed 's/,$$//')


# ----------------------------------------------------------------------
# Set your Docker Hub username (for rundock target), or override
# on CLI: make push DOCKER_USER=foo
# Tip: can also be set in .make
# ----------------------------------------------------------------------
DOCKER_USER ?= $(USER_NAME)


.PHONY: host-setup-docker-network run rundock

# ----------------------------------------------------------------------
# Creates the network if missing and applies the host firewall rules that
# isolate it from RFC1918. If the network exists, the script prompts to clear
# and re-apply the rules. Add extra flags with DOCKER_NETWORK_ARGS, for example
# DOCKER_NETWORK_ARGS="--allow 192.168.1.53/32" to permit an internal DNS server.
# ----------------------------------------------------------------------
host-setup-docker-network:
	@if [ -n "$(strip $(DOCKER_NETWORK))" ]; then \
		printf '$(YELLOW)Running ./usr/local/bin/host-setup-docker-network.py with root access on Docker host.\nIf you prefer to set up $(BWHITE)$(DOCKER_NETWORK)$(YELLOW) manually, leave DOCKER_NETWORK empty and this step will be skipped.$(RESET)\n'; \
		printf '$(CYAN)Setting up kiro docker network $(BWHITE)%s$(RESET)\n' "$(DOCKER_NETWORK)"; \
		sudo python3 ./usr/local/bin/host-setup-docker-network.py "$(DOCKER_NETWORK)" $(DOCKER_NETWORK_ARGS); \
	fi


# ----------------------------------------------------------------------
# Create the host directories that the run targets mount into the container.
# They are created here, as the current user, so Docker does not create a
# missing one as root. If a directory cannot be created, the target stops
# with an error that names it, before any container or firewall work starts.
# ----------------------------------------------------------------------
.PHONY: host-dirs
host-dirs:
	@# Check if the base directory exists and print the requested colored messages
	@if [ ! -d "$(SRC_HOME)" ]; then \
		echo "\033[1;33mCreating directory $(SRC_HOME)\033[0m"; \
	else \
		echo "\033[1;32mDirectory $(SRC_HOME) already exists\033[0m"; \
	fi
	@for d in $(HOST_DIRS); do \
		mkdir -p "$$d" || { printf '$(RED)ERROR: cannot create %s. Check the permissions on its parent directory.$(RESET)\n' "$$d"; exit 1; }; \
	done


# ----------------------------------------------------------------------
# Run the firewall integration tests in tests/. It needs root, because
# they create a temporary network namespace, and python3 with pytest
# installed for root:
# On Ubuntu and Debian: sudo apt install python3-pytest
#
# Extra pytest flags can be passed with PYTEST_ARGS, for example
# make test PYTEST_ARGS="-k stale"
# ----------------------------------------------------------------------
PYTEST_ARGS ?=
.PHONY: test
test:
	@if ! sudo python3 -c 'import pytest' 2>/dev/null; then \
		printf '$(RED)pytest is not installed for root'"'"'s python3.$(RESET)\n'; \
		printf '$(YELLOW)Install it with: sudo apt install python3-pytest$(RESET)\n'; \
		exit 1; \
	fi
	sudo -E env "PATH=$$PATH" PYTHONDONTWRITEBYTECODE=1 python3 -m pytest -p no:cacheprovider tests/ -v $(PYTEST_ARGS)

# ----------------------------------------------------------------------
# Update the ide-extensions repo (Kiro/VS Code extension policies)
# that the Dockerfile copies into /etc/kiro and /etc/vscode.
# The repo is public and is cloned over HTTPS, so no SSH key is needed.
# Override the location with IDE_EXT_DIR, or the clone URL with IDE_EXT_REPO.
# ----------------------------------------------------------------------
IDE_EXT_DIR  ?= ide-extensions
IDE_EXT_REPO ?= https://github.com/wslh-bio/ide-extensions.git
.PHONY: ide-extensions-update
ide-extensions-update:
	@if [ -d "$(IDE_EXT_DIR)/.git" ]; then \
		printf '$(CYAN)Updating $(IDE_EXT_DIR)$(RESET)\n'; \
		if [ "$$(git -C "$(IDE_EXT_DIR)" remote get-url origin)" != "$(IDE_EXT_REPO)" ]; then \
			printf '$(YELLOW)Pointing origin at $(IDE_EXT_REPO) (an older clone may use SSH)$(RESET)\n'; \
			git -C "$(IDE_EXT_DIR)" remote set-url origin "$(IDE_EXT_REPO)"; \
		fi; \
		git -C "$(IDE_EXT_DIR)" pull --ff-only || { echo "ERROR: could not update $(IDE_EXT_DIR)"; exit 1; }; \
	elif [ -n "$$(ls -A "$(IDE_EXT_DIR)" 2>/dev/null)" ]; then \
		printf '$(RED)ERROR: $(IDE_EXT_DIR) exists but is not a git checkout (for example empty stand-in policy files).$(RESET)\n'; \
		printf '  To fetch the real policies: mv $(IDE_EXT_DIR) $(IDE_EXT_DIR).bak && make build\n'; \
		printf '  To keep what is there:      make -o ide-extensions-update build\n'; \
		exit 1; \
	else \
		printf '$(CYAN)Cloning $(IDE_EXT_REPO) into $(IDE_EXT_DIR)$(RESET)\n'; \
		git clone --depth=1 "$(IDE_EXT_REPO)" "$(IDE_EXT_DIR)" || { echo "ERROR: could not clone $(IDE_EXT_REPO)"; exit 1; }; \
	fi
	
# ----------------------------------------------------------------------
# Build the Docker image using cached layers (normal build)
# Passes host user information and optional install flags into the image.
# ----------------------------------------------------------------------
build: info ide-extensions-update
	docker build --progress=plain \
		--build-arg USER_UID=$(USER_UID) \
		--build-arg USER_GROUP_GID=$(USER_GROUP_GID) \
		--build-arg USER_GROUP_NAME=$(USER_GROUP_NAME) \
		--build-arg USER_NAME=$(USER_NAME) \
		--build-arg USER_SHELL=$(USER_SHELL) \
		--build-arg USER_HOME=$(USER_HOME) \
		--build-arg CONT_APP_MNT=$(CONT_APP_MNT) \
		--build-arg IMAGE_NAME=$(IMAGE_NAME) \
		--build-arg WITH_KIRO=$(WITH_KIRO) \
		--build-arg WITH_AWS_CLI=$(WITH_AWS_CLI) \
		--build-arg WITH_TOFU=$(WITH_TOFU) \
		--build-arg WITH_VSCODE=$(WITH_VSCODE) \
		--build-arg WITH_CLAUDE=$(WITH_CLAUDE) \
		--build-arg WITH_BREW=$(WITH_BREW) \
		--build-arg WITH_SPACECTL=$(WITH_SPACECTL) \
		--build-arg WITH_GHCLI=$(WITH_GHCLI) \
		--build-arg WITH_GOLANG=$(WITH_GOLANG) \
		--build-arg WITH_DOCKER=$(WITH_DOCKER) \
		-t $(IMAGE_NAME):latest -f ./Dockerfile .

# ----------------------------------------------------------------------
# Rebuild the image without cache
# Useful when Dockerfile changes or when forcing a clean rebuild.
# ----------------------------------------------------------------------
rebuild: info ide-extensions-update
	docker build --pull --no-cache --progress=plain\
		--build-arg USER_UID=$(USER_UID) \
		--build-arg USER_GROUP_GID=$(USER_GROUP_GID) \
		--build-arg USER_GROUP_NAME=$(USER_GROUP_NAME) \
		--build-arg USER_NAME=$(USER_NAME) \
		--build-arg USER_SHELL=$(USER_SHELL) \
		--build-arg USER_HOME=$(USER_HOME) \
		--build-arg CONT_APP_MNT=$(CONT_APP_MNT) \
		--build-arg IMAGE_NAME=$(IMAGE_NAME) \
		--build-arg WITH_KIRO=$(WITH_KIRO) \
		--build-arg WITH_AWS_CLI=$(WITH_AWS_CLI) \
		--build-arg WITH_TOFU=$(WITH_TOFU) \
		--build-arg WITH_VSCODE=$(WITH_VSCODE) \
		--build-arg WITH_CLAUDE=$(WITH_CLAUDE) \
		--build-arg WITH_BREW=$(WITH_BREW) \
		--build-arg WITH_SPACECTL=$(WITH_SPACECTL) \
		--build-arg WITH_GHCLI=$(WITH_GHCLI) \
		--build-arg WITH_GOLANG=$(WITH_GOLANG) \
		--build-arg WITH_DOCKER=$(WITH_DOCKER) \
		-t $(IMAGE_NAME):latest -f ./Dockerfile .


# ----------------------------------------------------------------------
# Stop containers by name
# ----------------------------------------------------------------------
stop:
	-docker stop $(CONTAINER_NAME)
stopdock:
	-docker stop $(SOCK_CONTAINER)


# ----------------------------------------------------------------------
# Remove containers and images (ignore errors)
# ----------------------------------------------------------------------
clean: stop
	-docker rm $(CONTAINER_NAME)
	-docker rm $(SOCK_CONTAINER)
	-docker rmi $(IMAGE_NAME)


# ----------------------------------------------------------------------
# Connect to a running container with a shell
# ----------------------------------------------------------------------
connect:
	docker exec -it $(CONTAINER_NAME) /bin/bash



# ----------------------------------------------------------------------
# Copy the host's /etc/resolv.conf into the running container(s) so DNS keeps
# working after the host changes networks, without restarting the container.
#
# Why: on the kironet network the container resolves through Docker's built-in
# resolver (127.0.0.11), which keeps forwarding to the DNS servers the host had
# when the container started. This writes the host's current servers straight
# into the container's /etc/resolv.conf (cat >, not mv: it is a bind mount).
#
# NOTE: the change lasts until the container restarts. The container will not
# resolve other containers by name while it is in place. The host's servers
# must be real addresses (not a local stub such as 127.0.0.53), and internal
# (RFC1918) servers also need DOCKER_NETWORK_ARGS="--allow <ip>/32".
# ----------------------------------------------------------------------
.PHONY: dns-renew
dns-renew:
	@for c in $(CONTAINER_NAME) $(SOCK_CONTAINER); do \
		if [ -n "$$(docker ps -q -f name=^$$c$$)" ]; then \
			docker exec -i -u root $$c sh -c 'cat > /etc/resolv.conf' < /etc/resolv.conf \
				&& printf '$(CYAN)DNS updated in %s$(RESET)\n' "$$c" \
				|| printf '$(RED)DNS update failed in %s$(RESET)\n' "$$c"; \
		else \
			printf '$(YELLOW)%s is not running$(RESET)\n' "$$c"; \
		fi; \
	done

# ----------------------------------------------------------------------
# Offer to install the Kiro steering files from kiro-steering/ into the
# container user's home ($(SRC_HOME)/.kiro/steering, which is
# /home/$(CON_USER)/.kiro/steering in the container).
#
# A file is offered when it is missing from the destination ("new") or when its
# content differs from the repo copy ("changed", for example the repo copy was
# updated or you edited it in the container). Identical files are not offered,
# so nothing is printed when everything matches. If you accept, a changed file
# is overwritten after the old copy is saved next to it as <name>.~N~
# (numbered backups, which Kiro ignores). If you decline, nothing is touched
# and you are asked again next time. Skipped without a terminal.
# Run on its own with: make kiro-steering
# ----------------------------------------------------------------------
STEERING_SRC     ?= kiro-steering
STEERING_DST     ?= $(SRC_HOME)/.kiro/steering
.PHONY: kiro-steering
kiro-steering:
	@if [ -d "$(STEERING_SRC)" ]; then \
		todo=""; list=""; \
		for f in "$(STEERING_SRC)"/*; do \
			[ -f "$$f" ] || continue; \
			b=$$(basename "$$f"); \
			d="$(STEERING_DST)/$$b"; \
			if [ ! -e "$$d" ]; then todo="$$todo $$b"; list="$$list $$b(new)"; \
			elif ! cmp -s "$$f" "$$d"; then todo="$$todo $$b"; list="$$list $$b(changed)"; fi; \
		done; \
		if [ -n "$$todo" ]; then \
			printf '$(YELLOW)Kiro steering files to install into %s:$(RESET)%s\n' "$(STEERING_DST)" "$$list"; \
			if [ -t 0 ]; then \
				printf 'Install them now? Changed files are backed up first. [y/N] '; read ans; \
				case "$$ans" in \
					[Yy]*) mkdir -p "$(STEERING_DST)" && \
						for b in $$todo; do cp --backup=numbered "$(STEERING_SRC)/$$b" "$(STEERING_DST)/$$b" && printf '$(CYAN)Installed %s$(RESET)\n' "$$b"; done ;; \
					*) echo "Skipped steering files." ;; \
				esac; \
			else \
				echo "No terminal, skipping. Run: make kiro-steering"; \
			fi; \
		fi; \
	fi
# ----------------------------------------------------------------------
# Run the container and start the interactive session for Kiro
#
# NOTE: some locations are mounted as a tmpfs (memory only) 
# so any secrets/tokens stored as plain JSON, never reach the bind-mounted
# home on disk. They are lost when the container stops, so you must sign in
# again on each start. This limits exposure at rest, but anything running in
# the container (including AI agents) can still read them while it is up.
# TODO: maybe start dbus and use gnome keyring?
# ----------------------------------------------------------------------
run: info host-dirs host-setup-docker-network
	@# Optional: offer to install the Kiro steering files (not a prerequisite, declining is fine)
	@$(MAKE) --no-print-directory kiro-steering

	@# Detect SSH Agent on the host and construct flags natively in Make variables
	$(eval SSH_FORWARD_FLAGS := $(if $(SSH_AUTH_SOCK),--env SSH_AUTH_SOCK=$(SSH_AUTH_SOCK) --volume $(SSH_AUTH_SOCK):$(SSH_AUTH_SOCK),))
	$(if $(SSH_AUTH_SOCK),,@echo "⚠️ SSH_AUTH_SOCK not set on host; mount ~/.ssh manually or start an ssh-agent.")

	docker run -it --rm --shm-size=1g \
		$(if $(strip $(DOCKER_NETWORK)),--network "$(DOCKER_NETWORK)") \
		--ipc=host \
		--name "$(CONTAINER_NAME)" \
		--hostname "$(IMAGE_NAME)" \
		--env DISPLAY="$(DISPLAY)" \
		--env USER_UID="$(USER_UID)" \
		--env USER_GROUP_GID="$(USER_GROUP_GID)" \
		--env USER_GROUP_NAME="$(USER_GROUP_NAME)" \
		--env USER_NAME="$(CON_USER)" \
		--env USER_SHELL="$(USER_SHELL)" \
		--env USER_HOME="/home/$(CON_USER)" \
		--env USER_GROUPS="$(SUPP_GROUPS)" \
		$(SSH_FORWARD_FLAGS) \
		--volume /tmp/.X11-unix:/tmp/.X11-unix:rw \
		--volume "$(SRC_HOME):/home/$(CON_USER):rw" \
		--volume "$(APP_PATH):$(CONT_APP_MNT):rw" \
		--volume "$(SCRATCH_PATH):$(CONT_SCRATCH_MNT):rw" \
		--volume /etc/localtime:/etc/localtime:ro \
		--volume /etc/timezone:/etc/timezone:ro \
		--volume /dev/dri:/dev/dri:rw \
		--tmpfs "/home/$(CON_USER)/.aws/sso/cache:rw,noexec,nosuid,nodev,size=8m,mode=0700,uid=$(USER_UID),gid=$(USER_GROUP_GID)" \
  		--tmpfs "/home/$(CON_USER)/.docker:rw,noexec,nosuid,nodev,size=1m,mode=0700,uid=$(USER_UID),gid=$(USER_GROUP_GID)" \
      --tmpfs "/home/$(CON_USER)/.config/gh:rw,noexec,nosuid,nodev,size=1m,mode=0700,uid=$(USER_UID),gid=$(USER_GROUP_GID)" \
		"$(IMAGE_NAME)"



# ----------------------------------------------------------------------
# Run the container with DockerInDocker capability and start
# the interactive session for Kiro. 
#
# NOTE: Not intended as a long-term session. This exposes a considerable
# amount of host-based root access to the container
#
# NOTE: ~/.aws/sso/cache is mounted as a tmpfs (memory only) so the Kiro/AWS
# SSO tokens never reach the bind-mounted home on disk. See the run target.
# ----------------------------------------------------------------------
rundock: info host-dirs host-setup-docker-network
	@# Optional: offer to install the Kiro steering files (not a prerequisite, declining is fine)
	@$(MAKE) --no-print-directory kiro-steering

	@# Detect SSH Agent on the host and construct flags natively in Make variables
	$(eval SSH_FORWARD_FLAGS := $(if $(SSH_AUTH_SOCK),--env SSH_AUTH_SOCK=$(SSH_AUTH_SOCK) --volume $(SSH_AUTH_SOCK):$(SSH_AUTH_SOCK),))
	$(if $(SSH_AUTH_SOCK),,@echo "⚠️ SSH_AUTH_SOCK not set on host; mount ~/.ssh manually or start an ssh-agent.")

	docker run -it --rm --shm-size=1g \
		$(if $(strip $(DOCKER_NETWORK)),--network "$(DOCKER_NETWORK)") \
		--ipc=host \
		--name "$(SOCK_CONTAINER)" \
		--hostname "$(SOCK_CONTAINER)" \
		--env DISPLAY="$(DISPLAY)" \
		--env USER_UID="$(USER_UID)" \
		--env USER_GROUP_GID="$(USER_GROUP_GID)" \
		--env USER_GROUP_NAME="$(USER_GROUP_NAME)" \
		--env USER_NAME="$(CON_USER)" \
		--env USER_SHELL="$(USER_SHELL)" \
		--env USER_HOME="/home/$(CON_USER)" \
		--env USER_GROUPS="$(SUPP_GROUPS)" \
		$(SSH_FORWARD_FLAGS) \
		--volume /tmp/.X11-unix:/tmp/.X11-unix:rw \
		--volume "$(SRC_HOME):/home/$(CON_USER):rw" \
		--volume "$(APP_PATH):$(CONT_APP_MNT):rw" \
		--volume "$(SCRATCH_PATH):$(CONT_SCRATCH_MNT):rw" \
		--volume /etc/localtime:/etc/localtime:ro \
		--volume /etc/timezone:/etc/timezone:ro \
		--volume /dev/dri:/dev/dri:rw \
		--volume /var/run/docker.sock:/var/run/docker.sock \
		--tmpfs "/home/$(CON_USER)/.aws/sso/cache:rw,noexec,nosuid,nodev,size=8m,mode=0700,uid=$(USER_UID),gid=$(USER_GROUP_GID)" \
  		--tmpfs "/home/$(CON_USER)/.docker:rw,noexec,nosuid,nodev,size=1m,mode=0700,uid=$(USER_UID),gid=$(USER_GROUP_GID)" \
      --tmpfs "/home/$(CON_USER)/.config/gh:rw,noexec,nosuid,nodev,size=1m,mode=0700,uid=$(USER_UID),gid=$(USER_GROUP_GID)" \
		"$(IMAGE_NAME)"

# ----------------------------------------------------------------------
# Login, tag, and push image to Docker Hub
# ----------------------------------------------------------------------
push:
	@echo "==> Logging in to Docker Hub as $(DOCKER_USER)"
	docker login -u $(DOCKER_USER)

	@echo "==> Tagging image: $(IMAGE_NAME) -> $(DOCKER_USER)/$(IMAGE_NAME):latest"
	docker tag $(IMAGE_NAME):latest $(DOCKER_USER)/$(IMAGE_NAME):latest

	@echo "==> Pushing image to Docker Hub"
	docker push $(DOCKER_USER)/$(IMAGE_NAME):latest

	@echo "==> Push complete!"


# ----------------------------------------------------------------------
# just display some info
# ----------------------------------------------------------------------
info:
	@echo "===== MAKE VARS ====="
	@echo "USER_UID=$(USER_UID)"
	@echo "USER_GROUP_GID=$(USER_GROUP_GID)"
	@echo "USER_GROUP_NAME=$(USER_GROUP_NAME)"
	@echo "USER_NAME=$(USER_NAME)"
	@echo "USER_SHELL=$(USER_SHELL)"
	@echo "USER_HOME=$(USER_HOME)"
	@echo "SUPP_GROUPS=$(SUPP_GROUPS)"
	@echo "WITH_KIRO=$(WITH_KIRO)"
	@echo "WITH_AWS_CLI=$(WITH_AWS_CLI)"
	@echo "WITH_TOFU=$(WITH_TOFU)"
	@echo "WITH_VSCODE=$(WITH_VSCODE)"
	@echo "WITH_CLAUDE=$(WITH_CLAUDE)"
	@echo "WITH_BREW=$(WITH_BREW)"
	@echo "WITH_SPACECTL=$(WITH_SPACECTL)"
	@echo "WITH_DOCKER=$(WITH_DOCKER)"
	@echo



# vim: set ts=3 sw=3 tw=0 noet :
