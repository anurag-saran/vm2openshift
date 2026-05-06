"""
Phase 1 — VM Scanner
Discovers all running Tomcat, Spring Boot, and JWS application instances
on a local or remote VM. Produces a list of partially-populated AppManifest
objects ready for Phase 2 extraction.

Supports:
  • Local scanning (psutil)
  • Remote scanning via SSH (paramiko)
  • Systemd unit introspection
  • RPM-based JWS detection
"""
from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass
from typing import List, Optional, Tuple

from rich.console import Console
from rich.table import Table

# Lazy import — paramiko is only needed for remote scanning
_paramiko = None

console = Console()


# ── SSH helpers ─────────────────────────────────────────────────────────────

@dataclass
class SSHConfig:
    host: str
    port: int = 22
    username: str = "root"
    key_path: Optional[str] = None
    password: Optional[str] = None
    timeout: int = 15


class CommandRunner:
    """Runs shell commands locally or over SSH, returns (stdout, stderr, rc)."""

    def __init__(self, ssh: Optional[SSHConfig] = None):
        self.ssh = ssh
        self._client = None
        if ssh:
            self._connect()

    def _connect(self):
        global _paramiko
        if _paramiko is None:
            import paramiko as _pm
            _paramiko = _pm
        client = _paramiko.SSHClient()
        client.set_missing_host_key_policy(_paramiko.AutoAddPolicy())
        connect_kwargs = dict(
            hostname=self.ssh.host,
            port=self.ssh.port,
            username=self.ssh.username,
            timeout=self.ssh.timeout,
        )
        if self.ssh.key_path:
            connect_kwargs["key_filename"] = self.ssh.key_path
        elif self.ssh.password:
            connect_kwargs["password"] = self.ssh.password
        client.connect(**connect_kwargs)
        self._client = client

    def run(self, cmd: str) -> Tuple[str, str, int]:
        if self._client:
            _, stdout, stderr = self._client.exec_command(cmd, timeout=30)
            exit_code = stdout.channel.recv_exit_status()
            return stdout.read().decode(), stderr.read().decode(), exit_code
        else:
            result = subprocess.run(
                cmd, shell=True, capture_output=True, text=True
            )
            return result.stdout, result.stderr, result.returncode

    def read_file(self, path: str) -> Optional[str]:
        out, _, rc = self.run(f"cat {shlex.quote(path)} 2>/dev/null")
        return out if rc == 0 else None

    def file_exists(self, path: str) -> bool:
        _, _, rc = self.run(f"test -f {shlex.quote(path)}")
        return rc == 0

    def dir_exists(self, path: str) -> bool:
        _, _, rc = self.run(f"test -d {shlex.quote(path)}")
        return rc == 0

    def close(self):
        if self._client:
            self._client.close()


# ── Raw discovery result (pre-manifest) ─────────────────────────────────────

@dataclass
class DiscoveredApp:
    pid: int
    app_type: str            # "tomcat" | "spring_boot" | "jws"
    java_version: str
    cmdline: List[str]
    env: dict                # environment variables of the process
    install_dir: Optional[str]
    artifact_path: Optional[str]
    listen_ports: List[int]
    heap_min: str
    heap_max: str
    jvm_flags: List[str]
    system_props: dict
    spring_profiles: List[str]
    catalina_home: Optional[str] = None
    catalina_base: Optional[str] = None
    jws_version: Optional[str] = None
    service_name: Optional[str] = None  # systemd unit name if applicable
    webapps_dir: Optional[str] = None


# ── JVM flag parsing ─────────────────────────────────────────────────────────

_HEAP_RE = re.compile(r"-X(ms|mx|ss)(\d+[kmgKMG]?)")
_SYSPROP_RE = re.compile(r"-D([^=\s]+)=?([^\s]*)")
_PROFILE_RE = re.compile(r"spring\.profiles\.active=([^\s]+)")
_JAVA_VERSION_RE = re.compile(r'version "(\d+(?:\.\d+)*)')


def parse_jvm_flags(cmdline: List[str]) -> dict:
    """Extract heap, system properties, and other JVM flags from a process cmdline."""
    heap_min = "256m"
    heap_max = "512m"
    flags = []
    props = {}
    profiles = []

    for token in cmdline:
        m = _HEAP_RE.match(token)
        if m:
            kind, val = m.group(1), m.group(2).lower()
            if kind == "ms":
                heap_min = val
            elif kind == "mx":
                heap_max = val
            flags.append(token)
            continue

        m = _SYSPROP_RE.match(token)
        if m:
            key, val = m.group(1), m.group(2)
            props[key] = val
            if "spring.profiles.active" in key:
                profiles.extend(val.split(","))
            flags.append(token)
            continue

        m = _PROFILE_RE.search(token)
        if m:
            profiles.extend(m.group(1).split(","))

        if token.startswith("-"):
            flags.append(token)

    return {
        "heap_min": heap_min,
        "heap_max": heap_max,
        "flags": flags,
        "props": props,
        "profiles": [p.strip() for p in profiles if p.strip()],
    }


# ── Process enumeration ──────────────────────────────────────────────────────

_PROC_FIELDS = "pid,ppid,cmd"

def _list_java_processes(runner: CommandRunner) -> List[dict]:
    """Returns a list of dicts with pid, cmdline, and env for all java processes."""
    procs = []

    # Use /proc on Linux for reliable env capture
    out, _, rc = runner.run(
        "ps -eo pid,cmd --no-headers | grep -E '\\bjava\\b' | grep -v grep"
    )
    if rc != 0 or not out.strip():
        return procs

    for line in out.strip().splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) < 2:
            continue
        pid = int(parts[0])
        cmd = parts[1]
        cmdline = shlex.split(cmd) if cmd else []

        # Read environment from /proc/<pid>/environ
        env_raw, _, env_rc = runner.run(
            f"cat /proc/{pid}/environ 2>/dev/null | tr '\\0' '\\n'"
        )
        env = {}
        if env_rc == 0:
            for entry in env_raw.splitlines():
                if "=" in entry:
                    k, _, v = entry.partition("=")
                    env[k] = v

        procs.append({"pid": pid, "cmdline": cmdline, "env": env})

    return procs


def _get_java_version(runner: CommandRunner, java_bin: Optional[str] = None) -> str:
    java = java_bin or "java"
    out, err, _ = runner.run(f"{java} -version 2>&1")
    text = out + err
    m = _JAVA_VERSION_RE.search(text)
    if m:
        ver = m.group(1)
        # Map old 1.8 style → 8
        if ver.startswith("1."):
            return ver.split(".")[1]
        return ver.split(".")[0]
    return "17"


def _listening_ports(runner: CommandRunner, pid: int) -> List[int]:
    ports = []
    out, _, rc = runner.run(
        f"ss -tlnp 2>/dev/null | grep 'pid={pid},' || "
        f"netstat -tlnp 2>/dev/null | grep {pid}/"
    )
    if rc != 0:
        return ports
    for line in out.splitlines():
        m = re.search(r":(\d{2,5})\s", line)
        if m:
            p = int(m.group(1))
            if p not in ports:
                ports.append(p)
    return ports


# ── App type classifiers ─────────────────────────────────────────────────────

def _classify_tomcat(proc: dict) -> Optional[DiscoveredApp]:
    cmd = proc["cmdline"]
    env = proc["env"]
    cmd_str = " ".join(cmd)

    catalina_home = env.get("CATALINA_HOME") or env.get("catalina.home")

    # Heuristics: Bootstrap class or catalina home in cmd
    is_tomcat = (
        "org.apache.catalina.startup.Bootstrap" in cmd_str
        or "catalina" in cmd_str.lower()
        or (catalina_home and catalina_home in cmd_str)
    )
    if not is_tomcat:
        return None

    catalina_base = env.get("CATALINA_BASE", catalina_home)
    jvm = parse_jvm_flags(cmd)
    java_bin = next((t for t in cmd if t.endswith("/java")), None)

    return DiscoveredApp(
        pid=proc["pid"],
        app_type="tomcat",
        java_version=_get_java_version(None, java_bin) if java_bin else "17",
        cmdline=cmd,
        env=env,
        install_dir=catalina_home,
        artifact_path=None,  # will be filled in by extractor
        listen_ports=[],     # filled after port scan
        heap_min=jvm["heap_min"],
        heap_max=jvm["heap_max"],
        jvm_flags=jvm["flags"],
        system_props=jvm["props"],
        spring_profiles=jvm["profiles"],
        catalina_home=catalina_home,
        catalina_base=catalina_base,
        webapps_dir=os.path.join(catalina_base, "webapps") if catalina_base else None,
    )


def _classify_springboot(proc: dict) -> Optional[DiscoveredApp]:
    cmd = proc["cmdline"]
    cmd_str = " ".join(cmd)

    # Spring Boot fat jar signature
    is_sb = (
        "org.springframework.boot.loader" in cmd_str
        or re.search(r"-jar\s+\S+\.jar", cmd_str)
        or "SpringApplication" in cmd_str
    )
    if not is_sb:
        return None

    # Find the jar path
    jar_path = None
    for i, token in enumerate(cmd):
        if token == "-jar" and i + 1 < len(cmd):
            jar_path = cmd[i + 1]
            break

    jvm = parse_jvm_flags(cmd)
    java_bin = next((t for t in cmd if t.endswith("/java")), None)

    return DiscoveredApp(
        pid=proc["pid"],
        app_type="spring_boot",
        java_version=_get_java_version(None, java_bin) if java_bin else "17",
        cmdline=cmd,
        env=proc["env"],
        install_dir=os.path.dirname(jar_path) if jar_path else None,
        artifact_path=jar_path,
        listen_ports=[],
        heap_min=jvm["heap_min"],
        heap_max=jvm["heap_max"],
        jvm_flags=jvm["flags"],
        system_props=jvm["props"],
        spring_profiles=jvm["profiles"],
    )


def _classify_jws(runner: CommandRunner, proc: dict) -> Optional[DiscoveredApp]:
    cmd = proc["cmdline"]
    env = proc["env"]
    cmd_str = " ".join(cmd)

    jws_markers = ["/opt/rh/jws", "jws5", "jws6", "tomcat-native", "jboss-web"]
    is_jws = any(m in cmd_str for m in jws_markers) or any(
        m in env.get("CATALINA_HOME", "") for m in jws_markers
    )

    if not is_jws:
        # Try RPM check for process owner
        rpm_out, _, rc = runner.run(
            "rpm -qa 2>/dev/null | grep -iE 'jws|jboss-web-server' | head -3"
        )
        if rc == 0 and rpm_out.strip():
            is_jws = True

    if not is_jws:
        return None

    jvm = parse_jvm_flags(cmd)
    catalina_home = env.get("CATALINA_HOME")

    # Determine JWS version from RPM or path
    jws_version = None
    rpm_out, _, _ = runner.run("rpm -qa 2>/dev/null | grep -iE '^jws[0-9]'")
    m = re.search(r"jws(\d+\.\d+)", rpm_out, re.IGNORECASE)
    if m:
        jws_version = m.group(1)
    elif catalina_home:
        m = re.search(r"jws(\d+(?:\.\d+)?)", catalina_home, re.IGNORECASE)
        if m:
            jws_version = m.group(1)

    return DiscoveredApp(
        pid=proc["pid"],
        app_type="jws",
        java_version=_get_java_version(None, None),
        cmdline=cmd,
        env=env,
        install_dir=catalina_home,
        artifact_path=None,
        listen_ports=[],
        heap_min=jvm["heap_min"],
        heap_max=jvm["heap_max"],
        jvm_flags=jvm["flags"],
        system_props=jvm["props"],
        spring_profiles=jvm["profiles"],
        catalina_home=catalina_home,
        catalina_base=env.get("CATALINA_BASE", catalina_home),
        jws_version=jws_version,
        webapps_dir=os.path.join(catalina_home, "webapps") if catalina_home else None,
    )


# ── Systemd integration ──────────────────────────────────────────────────────

def _find_service_for_pid(runner: CommandRunner, pid: int) -> Optional[str]:
    out, _, rc = runner.run(
        f"systemctl status {pid} 2>/dev/null | head -1 | awk '{{print $2}}'"
    )
    return out.strip() if rc == 0 and out.strip() else None


def _scan_systemd_units(runner: CommandRunner) -> List[str]:
    """Return names of all Tomcat/JWS/Spring systemd units even if not running."""
    out, _, _ = runner.run(
        "systemctl list-units --type=service --all --no-pager --plain 2>/dev/null "
        "| grep -iE 'tomcat|jws|spring|jboss' | awk '{print $1}'"
    )
    return [u.strip() for u in out.splitlines() if u.strip()]


# ── Main scanner entry point ─────────────────────────────────────────────────

def scan_vm(ssh: Optional[SSHConfig] = None, verbose: bool = False) -> List[DiscoveredApp]:
    """
    Scan a VM (local or remote) for Java app server processes.
    Returns a list of DiscoveredApp instances.
    """
    runner = CommandRunner(ssh)
    host = ssh.host if ssh else "localhost"

    console.print(f"\n[bold blue]═══ Phase 1: VM Discovery ═══[/bold blue]  host=[cyan]{host}[/cyan]")

    # Enumerate all java processes
    console.print("  [dim]→ Enumerating Java processes...[/dim]")
    procs = _list_java_processes(runner)
    console.print(f"    Found [yellow]{len(procs)}[/yellow] Java process(es)")

    discovered: List[DiscoveredApp] = []

    for proc in procs:
        pid = proc["pid"]
        app = None

        # Order matters: JWS is Tomcat-based so check it first
        app = _classify_jws(runner, proc)
        if app is None:
            app = _classify_tomcat(proc)
        if app is None:
            app = _classify_springboot(proc)
        if app is None:
            if verbose:
                console.print(f"    [dim]PID {pid}: not a recognised app server, skipping[/dim]")
            continue

        # Enrich with listening ports
        app.listen_ports = _listening_ports(runner, pid)

        # Enrich with systemd unit name
        app.service_name = _find_service_for_pid(runner, pid)

        discovered.append(app)
        console.print(
            f"    [green]✓[/green] PID [bold]{pid}[/bold] → "
            f"[bold]{app.app_type}[/bold]  ports={app.listen_ports}  "
            f"heap={app.heap_min}/{app.heap_max}"
        )

    # Also check for stopped systemd services
    console.print("  [dim]→ Checking systemd units...[/dim]")
    units = _scan_systemd_units(runner)
    if units:
        console.print(f"    Related units: {', '.join(units)}")

    runner.close()

    # Summary table
    table = Table(title=f"Discovered apps on {host}", show_lines=True)
    table.add_column("PID", style="cyan")
    table.add_column("Type", style="bold")
    table.add_column("Ports")
    table.add_column("Heap")
    table.add_column("Artifact")

    for a in discovered:
        table.add_row(
            str(a.pid),
            a.app_type,
            ",".join(str(p) for p in a.listen_ports) or "—",
            f"{a.heap_min}/{a.heap_max}",
            os.path.basename(a.artifact_path) if a.artifact_path else "—",
        )

    console.print(table)
    return discovered
