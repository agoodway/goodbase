#!/usr/bin/env python3
import base64
import fcntl
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import time


class Failure(Exception):
    pass


def invoke(*args, timeout=30):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, timeout=timeout, text=True)


def checked(*args, timeout=30):
    result = invoke(*args, timeout=timeout)
    if result.returncode:
        raise Failure("failed")
    return result.stdout.strip()


def traffic(*args):
    return checked("./traffic", *args, timeout=120)


def active():
    slot = traffic("active")
    if slot not in ("blue", "green", "none"):
        raise Failure("unsupported")
    return slot


def fence():
    path = Path("intent.json")
    if path.exists():
        prior = json.loads(path.read_text())
        if prior == release:
            return True
        if prior["generation"] >= release["generation"]:
            raise Failure("stale")
    if phase == "status":
        return False
    if phase != "migrate":
        raise Failure("stale")
    with open("intent.tmp", "w") as file:
        json.dump(release, file)
        file.flush()
        os.fsync(file)
    os.replace("intent.tmp", path)
    os.fsync(os.open(".", os.O_RDONLY))
    return True


def container(slot, group):
    return f"gb-{slot}-{group}"


def inventory():
    names = checked("docker", "ps", "-a", "--filter", "label=goodbase.slot",
                    "--format", "{{.Names}}").splitlines()
    if not set(names) <= {container(s, g) for s in slots for g in groups}:
        raise Failure("unsupported")
    return set(names)


def matches(slot, roles=None):
    if slot == "none":
        return False
    for group in roles or groups:
        name = container(slot, group)
        record = json.loads(checked("docker", "inspect", name))[0]
        config = record["Config"]
        labels = config["Labels"]
        if (config["Image"] != image or record["Image"] != image_id or
                labels.get("goodbase.slot") != slot or
                labels.get("goodbase.deployment") != release["deployment_id"] or
                labels.get("goodbase.revision") != release["revision"] or
                record["State"]["Status"] != "running"):
            return False
    return True


def ready():
    slot = active()
    return (inventory() == {container(slot, g) for g in groups} and
            matches(slot) and traffic("ready", slot) == "ready")


def retire(slot):
    names = inventory()
    if any(container(slot, g) in names for g in groups):
        if slot == active() or traffic("drain", slot) != "drained" or slot == active():
            raise Failure("failed")
        for group in groups:
            name = container(slot, group)
            if name in names:
                checked("docker", "stop", "--timeout", str(STOP_SECONDS), name, timeout=STOP_SECONDS + 15)
                checked("docker", "rm", name)


def rollout():
    active_slot = active()
    names = inventory()
    if active_slot == "none" and names:
        present = [g for g in groups if container("blue", g) in names]
        if len(present) != len(names):
            raise Failure("unsupported")
    inactive_slot = "green" if active_slot == "blue" else "blue"
    if matches(active_slot):
        retire(inactive_slot)
        return
    if traffic("capacity", inactive_slot) != "available":
        raise Failure("unsupported")
    retire(inactive_slot)
    for group in groups:
        command = ["/app/bin/server"] if group == "web" else ["/app/bin/goodbase", "start"]
        checked("docker", "run", "-d", "--name", container(inactive_slot, group),
                "--label", "goodbase.slot=" + inactive_slot,
                "--label", "goodbase.deployment=" + release["deployment_id"],
                "--label", "goodbase.revision=" + release["revision"],
                *common, "--env-file", group + ".env", image, *command)
    deadline = time.monotonic() + 120
    while True:
        if not matches(inactive_slot):
            raise Failure("failed")
        health = traffic("ready", inactive_slot)
        if health == "ready":
            break
        if health != "starting" or time.monotonic() >= deadline:
            raise Failure("failed")
        time.sleep(2)
    if active() != active_slot or traffic("switch", active_slot, inactive_slot) != "switched" or active() != inactive_slot:
        raise Failure("failed")
    if active_slot != "none":
        retire(active_slot)


def report(output):
    return json.loads(output.strip().splitlines()[-1])


STOP_SECONDS = 60


def budget(*command):
    result = report(checked(*command, "/app/bin/data-migrations", "shutdown", timeout=120))
    value = result["shutdown_ms"]
    if type(value) is not int or not 0 <= value <= STOP_SECONDS * 1000:
        raise Failure("failed")


def preflight():
    slot = active()
    names = inventory()
    if slot != "none" and not {container(slot, g) for g in groups} <= names:
        raise Failure("failed")
    for name in sorted(names):
        # These containers have no live owners to drain.
        state = json.loads(checked("docker", "inspect", name))[0]["State"]["Status"]
        if state not in ("created", "exited"):
            budget("docker", "exec", name)
    for group in groups:
        budget("docker", "run", "--rm", "--network", "none", "--env-file", "release.env",
               "--env-file", group + ".env", image)
    if slot != active() or names != inventory():
        raise Failure("failed")
    return True


def execute():
    global image_id, common
    if phase == "prepare":
        checked("docker", "pull", image, timeout=600)
        fenced = True
    elif phase != "preflight":
        fenced = fence()
    info = invoke("docker", "image", "inspect", image)
    if info.returncode:
        raise Failure("missing_image")
    record = json.loads(info.stdout)[0]
    if image not in record["RepoDigests"]:
        raise Failure("missing_image")
    image_id = record["Id"]
    if phase == "preflight":
        return preflight()
    if phase == "prepare":
        plan = report(checked("docker", "run", "--rm", "--network", "none",
                              image, "/app/bin/data-migrations", "plan", timeout=120))
        plan["compatible"] = request["rollback"] and traffic("compatible", image) == "yes"
        return plan
    if phase == "status" and not fenced:
        return {"status": None, "migrate_started": False, "ready": False, "switched": False}

    common = ["--network", "goodbase", "--env-file", "release.env"]
    for key, value in request["env"].items():
        common.extend(["--env", key + "=" + value])
    for key in ("build_id", "migration_plan_digest", "revision"):
        common.extend(["--env", "GOODBASE_DEPLOY_" + key.upper() + "=" + release[key]])
    run = ["docker", "run", "--rm", *common, image]
    if phase == "migrate":
        result = invoke(*run, "/app/bin/migrate", timeout=1500)
        if result.returncode:
            raise Failure({75: "busy", 1: "blocked"}.get(result.returncode, "unknown"))
    elif phase == "rollout":
        rollout()
    elif phase == "status":
        status = report(checked(*run, "/app/bin/data-migrations", "status", timeout=120))
        slot = active()
        switched = matches(slot) and traffic("ready", slot) == "ready"
        return {"status": status, "ready": ready(), "switched": switched}
    elif phase in ("await_ready", "postdeploy"):
        if phase == "await_ready" and not ready():
            slot = active()
            if matches(slot) and traffic("ready", slot) == "ready":
                retire("green" if slot == "blue" else "blue")
        if not ready():
            raise Failure("failed")
        if phase == "postdeploy":
            result = invoke(*run, "/app/bin/postdeploy", *request["args"], timeout=1500)
            return {"code": result.returncode, "stdout": result.stdout.strip().splitlines()[-1]}
    elif phase == "setup_check":
        if not ready():
            raise Failure("failed")
        result = invoke(*run, "/app/bin/setup-check", "--json", timeout=120)
        lines = result.stdout.strip().splitlines()
        return {"code": result.returncode, "stdout": lines[-1] if lines else ""}
    else:
        raise Failure("unsupported")
    return True


slots = ("blue", "green")
groups = ("web", "worker")
try:
    os.chdir(Path(__file__).resolve().parent)
    request = json.loads(base64.urlsafe_b64decode(sys.argv[1] + "==="))
    phase = request["phase"]
    release = request["release"]
    image = release["image"]
    target = json.loads(Path("target.json").read_text())
    if (target["app"] != request["app"] or target["environment"] != release["environment"]
            or image != target["repository"] + "@" + release["digest"]):
        raise Failure("unsupported")
    if not re.fullmatch(r"sha256:[a-f0-9]{64}", release["digest"]):
        raise Failure("unsupported")
    if phase != "prepare":
        fields = ("environment", "deployment_id", "generation", "digest", "plugin_fingerprint")
        expected = {"GOODBASE_DEPLOY_" + k.upper(): str(release[k]) for k in fields}
        signed = "GOODBASE_DEPLOY_PROOF" in request["env"]
        if signed:
            proof = request["env"]["GOODBASE_DEPLOY_PROOF"]
            if not re.fullmatch(r"[a-zA-Z0-9_-]{86}", proof):
                raise Failure("unsupported")
            expected["GOODBASE_DEPLOY_PROOF"] = proof
        elif release["environment"] != "development":
            raise Failure("unsupported")
        if request["env"] != expected:
            raise Failure("unsupported")
        if phase == "postdeploy":
            args = []
            for key in fields:
                args.extend(["--" + key.replace("_", "-"), str(release[key])])
            if signed:
                proof = request["args"][-1]
                if not re.fullmatch(r"[a-zA-Z0-9_-]{86}", proof):
                    raise Failure("unsupported")
                args.extend(["--proof", proof])
            if args != request["args"]:
                raise Failure("unsupported")
    if not os.access("./traffic", os.X_OK):
        raise Failure("unsupported")
    with open("lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Failure("busy")
        print(json.dumps({"ok": execute()}))
except Failure as error:
    print(json.dumps({"error": str(error)}))
except Exception:
    print(json.dumps({"error": "unknown"}))
