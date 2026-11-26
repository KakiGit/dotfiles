#!/usr/bin/env python3
"""Render docker-compose.yml from sandbox.yaml and drive the sandbox container."""
import getpass
import fnmatch
import os
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

import yaml

SCRIPT_DIR = os.environ["SANDBOX_SCRIPT_DIR"]
SANDBOX_TYPE = os.environ["SANDBOX_TYPE"]
SANDBOX_DIR = os.environ["SANDBOX_DIR"]
TYPE_DIR = os.path.join(SCRIPT_DIR, SANDBOX_TYPE)
BASE_DEFAULT = os.path.join(SCRIPT_DIR, "sandbox.default.yaml")
TYPE_DEFAULT = os.path.join(TYPE_DIR, "sandbox.default.yaml")
CONFIG = os.path.join(SANDBOX_DIR, "sandbox.yaml")
COMPOSE_FILE = os.path.join(SANDBOX_DIR, "docker-compose.yml")
BASE_DOCKERFILE = os.path.join(TYPE_DIR, "Dockerfile")
OVERLAY_DIR = os.path.join(SANDBOX_DIR, "Dockerfile.d")
GENERATED_DOCKERFILE = os.path.join(TYPE_DIR, "Dockerfile.sandbox")


def load(path):
    with open(path) as f:
        return yaml.safe_load(f) or {}


def read_text(path):
    with open(path) as f:
        return f.read()


def deep_merge(dst, src):
    for key, value in (src or {}).items():
        if isinstance(dst.get(key), list) and isinstance(value, list):
            dst[key] += value
        elif isinstance(dst.get(key), dict) and isinstance(value, dict):
            deep_merge(dst[key], value)
        else:
            dst[key] = value
    return dst


def resolve_runtime(node, runtime):
    """Recursively apply `<runtimes: {runtime: {...}}>` overlays for the active runtime."""
    if isinstance(node, list):
        return [resolve_runtime(item, runtime) for item in node]
    if isinstance(node, dict):
        base = {k: resolve_runtime(v, runtime) for k, v in node.items() if k != "runtimes"}
        overlay = node.get("runtimes", {}).get(runtime, {})
        return deep_merge(base, resolve_runtime(overlay, runtime)) if overlay else base
    return node


def compose_cmd(runtime):
    if os.environ.get("SANDBOX_COMPOSE"):
        return shlex.split(os.environ["SANDBOX_COMPOSE"])
    if runtime == "docker":
        return ["docker", "compose"]
    if shutil.which("podman-compose"):
        return ["podman-compose"]
    if shutil.which("podman"):
        return ["podman", "compose"]
    sys.exit(f"sandbox: no compose provider for runtime '{runtime}'")


def expand_mount(mount):
    if isinstance(mount, str):
        mount = {"source": mount}
    source = str(mount["source"]).replace("~", "${HOME}")
    target = str(mount.get("target", mount["source"])).replace("~", "${HOME}")
    return f"{source}:{target}:{mount.get('options', 'z')}"


YUBICO_VENDOR = "1050"
SMARTCARD_CLASS = "0b"


def smartcard_devices():
    """Device nodes for plugged Yubico tokens (vendor match) and smart-card
    readers (CCID interface class, e.g. built-in NFC modules): the CCID usb
    node (ykman/PIV via pcscd) and hidraw (FIDO2). Empty when none is present."""
    devices = []
    try:
        for dev in Path("/sys/bus/usb/devices").iterdir():
            if ":" in dev.name:
                continue
            yubico = (dev / "idVendor").read_text().strip() == YUBICO_VENDOR
            reader = any(
                (i / "bInterfaceClass").read_text().strip() == SMARTCARD_CLASS
                for i in dev.iterdir()
                if ":" in i.name
            )
            if not (yubico or reader):
                continue
            bus = int((dev / "busnum").read_text())
            num = int((dev / "devnum").read_text())
            devices.append(f"/dev/bus/usb/{bus:03d}/{num:03d}")
        for hid in Path("/sys/bus/hid/devices").iterdir():
            hid_id = next(
                (line for line in (hid / "uevent").read_text().splitlines()
                 if line.startswith("HID_ID=")),
                "",
            )
            if f":0000{YUBICO_VENDOR}:" not in hid_id.lower():
                continue
            hidraw = next((hid / "hidraw").glob("hidraw*"), None)
            if hidraw:
                devices.append(f"/dev/{hidraw.name}")
    except OSError:
        pass
    return devices


ESP_MASK_PATTERNS = (
    "uinput", "uhid", "rfkill", "kvm", "vhost-*", "fuse", "cuse",
    "net", "udmabuf", "kmsg", "fb*", "dri", "bus", "input", "snd",
    "dma_heap", "pts", "shm", "mqueue", "hugepages", "console",
    "mem", "kmem", "port", "hwrng", "rtc*", "watchdog*", "tpm*",
    "tee*", "vfio", "ppp", "bsg", "char", "block", "disk", "mapper",
    "loop*", "md*", "nvme*", "sd*", "sg*", "drm_*",
    "video*", "media*", "hidraw*", "ttyUSB*", "nvidia*", "kfd",
)


def esp_masks():
    """Compose volumes that hide non-ESP host devices inside /host-dev."""
    empty = "./sandbox_home/.esp-empty"
    masks = []
    for dev in Path("/dev").iterdir():
        if dev.is_symlink() or not any(
            fnmatch.fnmatch(dev.name, pattern) for pattern in ESP_MASK_PATTERNS
        ):
            continue
        source = empty if dev.is_dir() else "/dev/null"
        masks.append(f"{source}:/host-dev/{dev.name}")
    return masks


def seed_config():
    if os.path.exists(CONFIG):
        return
    config = load(BASE_DEFAULT)
    if os.path.exists(TYPE_DEFAULT):
        deep_merge(config, load(TYPE_DEFAULT))
    with open(CONFIG, "w") as f:
        yaml.safe_dump(config, f, default_flow_style=False, sort_keys=False)


def overlay_dockerfiles():
    """User overlays, applied in sorted filename order (use NN- prefixes)."""
    if not os.path.isdir(OVERLAY_DIR):
        return []
    return sorted(
        os.path.join(OVERLAY_DIR, name)
        for name in os.listdir(OVERLAY_DIR)
        if name.endswith(".Dockerfile")
    )


def compose_dockerfile(overlays):
    """Append user overlay Dockerfiles to the base into one generated file."""
    if not overlays:
        return None
    parts = [read_text(BASE_DOCKERFILE)]
    parts += [f"# ---- {os.path.basename(p)} ----\n{read_text(p)}" for p in overlays]
    with open(GENERATED_DOCKERFILE, "w") as f:
        f.write("\n".join(part.rstrip("\n") for part in parts) + "\n")
    return os.path.basename(GENERATED_DOCKERFILE)


def build_service(config, dockerfile=None):
    user = config.get("user", {})
    service = {
        "build": {
            "context": TYPE_DIR,
            "args": {
                "USERNAME": str(user.get("name", getpass.getuser())),
                "USER_UID": str(user.get("uid", os.getuid())),
                "USER_GID": str(user.get("gid", os.getgid())),
            },
        }
    }
    if dockerfile:
        service["build"]["dockerfile"] = dockerfile
    deep_merge(service, config.get("base"))
    features = config.get("features", [])
    feature_sets = config.get("feature_sets", {})
    for name in features:
        deep_merge(service, feature_sets.get(name, {}))
    if "yubikey" in features:
        devices = service.get("devices", [])
        service["devices"] = devices + [d for d in smartcard_devices() if d not in devices]
    if "esp" in features:
        service["volumes"] = service.get("volumes", []) + esp_masks()
    mounts = [expand_mount(m) for m in config.get("mounts", [])]
    if mounts:
        service["volumes"] = service.get("volumes", []) + mounts
    return config.get("service", "sandbox"), service


def ensure_mount_dirs(service):
    """Pre-create host dirs for mounts that podman would otherwise auto-create
    as container-root, which in the rootless userns lands on the host as an uid
    the container user cannot write; creating them here keeps them owned by
    the invoking user. Covers targets inside the sandbox_home home mount and
    relative ./ bind sources.
    """
    volumes = service.get("volumes", [])
    home_target = next(
        (v.split(":")[1] for v in volumes if os.path.normpath(v.split(":")[0]) == "sandbox_home"),
        None,
    )
    prefix = home_target.rstrip("/") + "/" if home_target else None
    sandbox_home = os.path.join(SANDBOX_DIR, "sandbox_home")
    for volume in volumes:
        source, target = volume.split(":")[:2]
        if prefix and target.startswith(prefix):
            os.makedirs(os.path.join(sandbox_home, target[len(prefix):]), exist_ok=True)
        elif source.startswith("./"):
            os.makedirs(os.path.join(SANDBOX_DIR, source[2:]), exist_ok=True)


def prepare():
    seed_config()
    raw = load(CONFIG)
    runtime = os.environ.get("CONTAINER_RUNTIME") or raw.get("runtime") or "podman"
    dockerfile = compose_dockerfile(overlay_dockerfiles())
    name, service = build_service(resolve_runtime(raw, runtime), dockerfile)
    ensure_mount_dirs(service)
    with open(COMPOSE_FILE, "w") as f:
        yaml.safe_dump({"services": {name: service}}, f, default_flow_style=False, sort_keys=False)
    return runtime, name


def running(runtime, service):
    """True iff the service has a container in the running state.

    podman-compose `ps` also lists stopped containers (docker compose does
    not), so for podman ask the engine directly for running containers
    carrying the project/service labels it stamps on compose containers.
    """
    compose = compose_cmd(runtime)
    if compose[0].startswith("podman"):
        project = os.path.basename(SANDBOX_DIR)
        result = subprocess.run(
            [
                "podman",
                "ps",
                "-q",
                "--filter",
                f"label=io.podman.compose.project={project}",
                "--filter",
                f"label=io.podman.compose.service={service}",
            ],
            capture_output=True,
            text=True,
        )
    else:
        result = subprocess.run([*compose, "ps", "-q"], capture_output=True, text=True)
    return bool(result.stdout.strip())


def cmd_build(args):
    runtime, _ = prepare()
    subprocess.run([*compose_cmd(runtime), "build", *args], check=True)


def cmd_up(args):
    if not os.path.exists(CONFIG):
        cmd_build([])
    runtime, _ = prepare()
    subprocess.run([*compose_cmd(runtime), "up", "-d", *args], check=True)


def cmd_exec(args):
    runtime, name = prepare()
    if not running(runtime, name):
        cmd_up([])
        runtime, name = prepare()
    command = args or [load(CONFIG).get("shell", "fish")]
    cmd = [*compose_cmd(runtime), "exec", name, *command]
    os.execvp(cmd[0], cmd)


def usage():
    print("usage: sandbox.sh [exec|up|build] [args...]")
    print("  exec (default)  open a shell in the sandbox, starting it if needed")
    print("  up              start the sandbox in the background")
    print("  build           (re)build the sandbox image")
    print("other arguments are run as a command inside the sandbox")


def main():
    args = sys.argv[1:]
    action = args[0] if args else "exec"
    if action == "build":
        cmd_build(args[1:])
    elif action == "up":
        cmd_up(args[1:])
    elif action == "exec":
        cmd_exec(args[1:])
    elif action in ("-h", "--help", "help"):
        usage()
    else:
        cmd_exec(args)


if __name__ == "__main__":
    os.chdir(SANDBOX_DIR)
    main()
