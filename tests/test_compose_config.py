"""Validate docker-compose.yml structure and security settings."""

import subprocess
import yaml
import pytest
from pathlib import Path

PROJECT_DIR = Path(__file__).parent.parent


@pytest.fixture
def compose():
    with open(PROJECT_DIR / "docker-compose.yml") as f:
        return yaml.safe_load(f)


def test_compose_valid_syntax():
    env_file = Path.home() / ".openclaw" / ".env"
    env_file.parent.mkdir(parents=True, exist_ok=True)
    created = False
    if not env_file.exists():
        env_file.touch()
        created = True
    try:
        result = subprocess.run(
            ["docker", "compose", "config", "--quiet"],
            cwd=PROJECT_DIR,
            capture_output=True,
        )
        assert result.returncode == 0, f"docker compose config failed: {result.stderr.decode()}"
    finally:
        if created:
            env_file.unlink(missing_ok=True)


def test_all_services_present(compose):
    expected = {"openclaw-gateway", "blocky", "searxng", "egress-firewall", "docker-socket-proxy", "dozzle"}
    assert set(compose["services"].keys()) == expected


def test_all_services_read_only(compose):
    for name, svc in compose["services"].items():
        if svc.get("network_mode") == "host":
            continue
        assert svc.get("read_only") is True, f"{name} missing read_only: true"


def test_all_services_no_new_privileges(compose):
    for name, svc in compose["services"].items():
        if name == "egress-firewall":
            continue  # host network mode, different security model
        sec = svc.get("security_opt", [])
        assert "no-new-privileges:true" in sec, f"{name} missing no-new-privileges"


def test_all_services_cap_drop_all(compose):
    for name, svc in compose["services"].items():
        if svc.get("network_mode") == "host":
            continue  # host network containers have different cap model
        caps = svc.get("cap_drop", [])
        assert "ALL" in caps, f"{name} missing cap_drop: ALL"


def test_egress_firewall_has_net_admin(compose):
    svc = compose["services"]["egress-firewall"]
    assert "NET_ADMIN" in svc.get("cap_add", [])
    assert svc.get("network_mode") == "host"


def test_gateway_only_exposes_loopback(compose):
    ports = compose["services"]["openclaw-gateway"]["ports"]
    for port in ports:
        assert port.startswith("127.0.0.1:"), f"Port {port} not bound to loopback"


def test_internal_network_is_internal(compose):
    net = compose["networks"]["openclaw-internal"]
    assert net.get("internal") is True


def test_all_services_have_memory_limits(compose):
    for name, svc in compose["services"].items():
        limits = svc.get("deploy", {}).get("resources", {}).get("limits", {})
        assert "memory" in limits, f"{name} missing memory limit"


def test_all_services_have_healthcheck_or_entrypoint(compose):
    infra_services = {"docker-socket-proxy"}
    for name, svc in compose["services"].items():
        if name in infra_services:
            continue
        has_health = "healthcheck" in svc
        has_entry = "entrypoint" in svc
        assert has_health or has_entry, f"{name} missing healthcheck or entrypoint"


def test_config_dir_mounted_readonly(compose):
    volumes = compose["services"]["openclaw-gateway"]["volumes"]
    config_mount = [v for v in volumes if ".openclaw" in str(v) and "workspace" not in str(v) and "agents" not in str(v)]
    assert len(config_mount) == 1
    assert ":ro" in config_mount[0]


def test_docker_socket_only_on_proxy(compose):
    for name, svc in compose["services"].items():
        volumes = svc.get("volumes", [])
        sock_mounts = [v for v in volumes if "docker.sock" in str(v)]
        if name == "docker-socket-proxy":
            assert len(sock_mounts) == 1
            assert ":ro" in sock_mounts[0]
        else:
            assert len(sock_mounts) == 0, f"{name} has direct Docker socket access"


def test_socket_proxy_blocks_writes(compose):
    env = compose["services"]["docker-socket-proxy"]["environment"]
    assert env.get("POST") == 0
    assert env.get("EXEC") == 0
    assert env.get("BUILD") == 0


def test_dozzle_loopback_only(compose):
    ports = compose["services"]["dozzle"]["ports"]
    for port in ports:
        assert port.startswith("127.0.0.1:"), f"Dozzle port {port} not bound to loopback"


def test_no_latest_tag_except_openclaw(compose):
    for name, svc in compose["services"].items():
        image = svc.get("image", "")
        if name == "openclaw-gateway":
            continue
        assert ":latest" not in image, f"{name} uses :latest tag"
