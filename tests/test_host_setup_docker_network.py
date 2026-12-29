"""Integration tests for usr/local/bin/host-setup-docker-network.py.

These tests run the real script against real iptables, but inside a throwaway
Linux network namespace. The namespace has its own empty firewall, so nothing
on the host is touched. A small stand-in "docker" program replaces the docker
CLI, so no docker daemon is needed.

The tests exercise the "network already exists" path of the script, which is
where firewall rules are cleared and applied again.

Requirements: root, plus the "ip" and "iptables" commands. Run with:

    sudo -E env "PATH=$PATH" python3 -m pytest tests/

When the requirements are missing, the tests are skipped instead of failing.
"""

import os
import shlex
import shutil
import subprocess
import sys
import uuid
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "usr/local/bin/host-setup-docker-network.py"

NETWORK = "kironet"
BRIDGE = "br-kironet"
FORWARD_CHAIN = "NI-kironet-F"
INPUT_CHAIN = "NI-kironet-I"

pytestmark = pytest.mark.skipif(
    os.geteuid() != 0 or not (shutil.which("ip") and shutil.which("iptables")),
    reason="needs root and the ip and iptables commands",
)

# Output of "docker network inspect kironet", reduced to the fields the
# script reads: the bridge name option and the subnet.
FAKE_DOCKER = """#!/bin/sh
# Stand-in for the docker CLI. It only knows "docker network inspect".
if [ "$1" = "network" ] && [ "$2" = "inspect" ]; then
    cat <<'JSON'
[{
  "Name": "kironet",
  "Id": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
  "Options": {"com.docker.network.bridge.name": "br-kironet"},
  "IPAM": {"Config": [{"Subnet": "172.80.1.0/24"}]}
}]
JSON
    exit 0
fi
exit 1
"""


class Sandbox:
    """A network namespace plus helpers to run commands inside it."""

    def __init__(self, namespace, bin_dir):
        self.namespace = namespace
        self.bin_dir = bin_dir

    def _in_namespace(self, command, env=None):
        return subprocess.run(
            ["ip", "netns", "exec", self.namespace, *command],
            capture_output=True, text=True, env=env,
        )

    def iptables(self, *args, check=True):
        """Run iptables inside the namespace and return the finished process."""
        result = self._in_namespace(["iptables", "-w", *args])
        if check and result.returncode != 0:
            raise AssertionError(f"iptables {' '.join(args)} failed: {result.stderr}")
        return result

    def run_script(self, *extra_args):
        """Run the script under test inside the namespace."""
        env = dict(os.environ)
        env["PATH"] = f"{self.bin_dir}{os.pathsep}{env['PATH']}"
        command = [sys.executable, str(SCRIPT), NETWORK,
                   "--daemon-json", "/nonexistent", *extra_args]
        return self._in_namespace(command, env=env)

    def add_command(self, name, body):
        """Install an executable shell script that shadows a real command."""
        path = Path(self.bin_dir) / name
        path.write_text(body)
        path.chmod(0o755)

    def jumps_to(self, chain):
        """Return every rule, in any chain, that jumps to the given chain."""
        rules = self.iptables("-S").stdout.splitlines()
        return [rule for rule in rules
                if shlex.split(rule)[-2:] == ["-j", chain]]


@pytest.fixture
def sandbox(tmp_path):
    """Create a namespace with an empty DOCKER-USER chain, remove it afterward."""
    namespace = f"nitest-{uuid.uuid4().hex[:8]}"
    created = subprocess.run(["ip", "netns", "add", namespace],
                             capture_output=True, text=True)
    if created.returncode != 0:
        pytest.skip(f"cannot create a network namespace: {created.stderr.strip()}")

    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    box = Sandbox(namespace, str(bin_dir))
    box.add_command("docker", FAKE_DOCKER)
    try:
        # The script requires Docker's DOCKER-USER chain to exist.
        box.iptables("-N", "DOCKER-USER")
        yield box
    finally:
        # Deleting the namespace also discards its firewall rules.
        subprocess.run(["ip", "netns", "delete", namespace], check=False)


EXPECTED_FORWARD_JUMP = [f"-A DOCKER-USER -i {BRIDGE} -j {FORWARD_CHAIN}"]
EXPECTED_INPUT_JUMP = [f"-A INPUT -i {BRIDGE} -j {INPUT_CHAIN}"]


def test_fresh_apply_creates_chains_and_one_jump_each(sandbox):
    result = sandbox.run_script()

    assert result.returncode == 0, result.stdout + result.stderr
    assert sandbox.jumps_to(FORWARD_CHAIN) == EXPECTED_FORWARD_JUMP
    assert sandbox.jumps_to(INPUT_CHAIN) == EXPECTED_INPUT_JUMP


def test_running_twice_does_not_duplicate_jumps(sandbox):
    first = sandbox.run_script()
    second = sandbox.run_script()

    assert first.returncode == 0, first.stdout + first.stderr
    assert second.returncode == 0, second.stdout + second.stderr
    assert sandbox.jumps_to(FORWARD_CHAIN) == EXPECTED_FORWARD_JUMP
    assert sandbox.jumps_to(INPUT_CHAIN) == EXPECTED_INPUT_JUMP


def test_stale_jumps_on_an_old_bridge_are_removed(sandbox):
    """Regression test.

    If the docker network was recreated, jumps naming the previous bridge
    are left behind. They keep the chain "in use", so deleting it used to
    fail with "Device or resource busy".
    """
    for chain, parent in ((FORWARD_CHAIN, "DOCKER-USER"), (INPUT_CHAIN, "INPUT")):
        sandbox.iptables("-N", chain)
        sandbox.iptables("-I", parent, "-i", "br-oldbridge", "-j", chain)

    result = sandbox.run_script()

    assert result.returncode == 0, result.stdout + result.stderr
    assert sandbox.jumps_to(FORWARD_CHAIN) == EXPECTED_FORWARD_JUMP
    assert sandbox.jumps_to(INPUT_CHAIN) == EXPECTED_INPUT_JUMP


def test_unrelated_rules_are_left_alone(sandbox):
    sandbox.iptables("-A", "INPUT", "-p", "icmp",
                     "-m", "comment", "--comment", "BIO:allow ping/icmp",
                     "-j", "ACCEPT")

    result = sandbox.run_script()

    assert result.returncode == 0, result.stdout + result.stderr
    assert "BIO:allow ping/icmp" in sandbox.iptables("-S", "INPUT").stdout


def test_missing_rules_after_apply_are_reported(sandbox):
    # Shadow iptables so that inserting the INPUT jump silently does nothing.
    # The script must notice the jump is missing and exit with an error.
    real_iptables = shutil.which("iptables")
    sandbox.add_command("iptables", f"""#!/bin/sh
case "$*" in
    *"-I INPUT"*) exit 0 ;;
esac
exec {real_iptables} "$@"
""")

    result = sandbox.run_script()

    assert result.returncode != 0
    assert "not active" in result.stdout + result.stderr


def test_allowed_cidr_comes_before_the_rfc1918_rejects(sandbox):
    result = sandbox.run_script("--allow", "192.168.1.53/32")

    assert result.returncode == 0, result.stdout + result.stderr
    rules = sandbox.iptables("-S", FORWARD_CHAIN).stdout.splitlines()
    allow_at = next(i for i, r in enumerate(rules) if "-d 192.168.1.53/32" in r)
    reject_at = next(i for i, r in enumerate(rules) if "-d 192.168.0.0/16" in r)
    assert allow_at < reject_at
