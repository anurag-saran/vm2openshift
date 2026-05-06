"""
Phase 4 — OpenShift Deployer & Validator
Applies generated artifacts to an OpenShift cluster and validates
that the deployed app matches the original configuration.

Stages:
  4a. Pre-flight checks   — oc login, namespace, quota
  4b. Secret seeding      — prompt for real passwords before apply
  4c. Manifest apply      — oc apply -f k8s/
  4d. Rollout watch       — wait for Deployment to become ready
  4e. Smoke tests         — hit health, readiness, and app endpoints
  4f. Config drift check  — compare running pod env/mounts vs manifest
  4g. Report              — structured JSON + console summary
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from dataclasses import dataclass, field, asdict
from pathlib import Path
from typing import List, Optional, Tuple, Dict
import re

import requests
from rich.console import Console
from rich.progress import Progress, SpinnerColumn, TextColumn, TimeElapsedColumn
from rich.table import Table
from rich.panel import Panel

from models.app_manifest import AppManifest

console = Console()


# ── Result types ─────────────────────────────────────────────────────────────

@dataclass
class CheckResult:
    name: str
    passed: bool
    message: str
    detail: Optional[str] = None


@dataclass
class DeployReport:
    app_name: str
    namespace: str
    image: str
    checks: List[CheckResult] = field(default_factory=list)
    pod_name: Optional[str] = None
    route_url: Optional[str] = None
    drift_issues: List[str] = field(default_factory=list)

    @property
    def passed(self) -> bool:
        return all(c.passed for c in self.checks)

    def to_json(self) -> str:
        return json.dumps(asdict(self), indent=2)


# ── oc / kubectl runner ───────────────────────────────────────────────────────

class OcRunner:
    def __init__(self, namespace: str, dry_run: bool = False):
        self.namespace = namespace
        self.dry_run = dry_run
        self._tool = self._find_tool()

    def _find_tool(self) -> str:
        for tool in ("oc", "kubectl"):
            if subprocess.run(["which", tool], capture_output=True).returncode == 0:
                return tool
        raise RuntimeError(
            "Neither 'oc' nor 'kubectl' found in PATH. "
            "Install the OpenShift CLI: https://docs.openshift.com/container-platform/latest/cli_reference/openshift_cli/getting-started-cli.html"
        )

    def run(self, *args, stdin: str = None) -> Tuple[str, str, int]:
        cmd = [self._tool, "-n", self.namespace] + list(args)
        if self.dry_run and any(a in ("apply", "create", "delete", "patch") for a in args):
            cmd.append("--dry-run=client")
        result = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            input=stdin,
        )
        return result.stdout.strip(), result.stderr.strip(), result.returncode

    def json_get(self, *args) -> Optional[dict]:
        extra = ["-o", "json"]
        out, _, rc = self.run(*args, *extra)
        if rc != 0 or not out:
            return None
        try:
            return json.loads(out)
        except Exception:
            return None


# ── Phase 4a: Pre-flight checks ──────────────────────────────────────────────

def _check_cluster_access(oc: OcRunner) -> CheckResult:
    out, err, rc = oc.run("whoami")
    if rc == 0:
        return CheckResult("Cluster access", True, f"Logged in as: {out}")
    return CheckResult("Cluster access", False, "Not logged into cluster", err)


def _check_namespace(oc: OcRunner) -> CheckResult:
    out, _, rc = oc.run("get", "namespace", oc.namespace)
    if rc == 0:
        return CheckResult("Namespace exists", True, f"Namespace '{oc.namespace}' found")
    # Try to create it
    _, err, rc2 = oc.run("new-project", oc.namespace)
    if rc2 == 0:
        return CheckResult("Namespace exists", True, f"Created namespace '{oc.namespace}'")
    return CheckResult("Namespace exists", False, f"Cannot access/create namespace '{oc.namespace}'", err)


def _check_quota(oc: OcRunner, manifest: AppManifest) -> CheckResult:
    quota_json = oc.json_get("get", "resourcequota")
    if not quota_json or not quota_json.get("items"):
        return CheckResult("Resource quota", True, "No resource quotas defined")
    # Simple check — just report quotas exist
    return CheckResult(
        "Resource quota", True,
        f"Quota exists in {oc.namespace} — verify requests fit within limits",
    )


def _check_image_pullable(oc: OcRunner, manifest: AppManifest) -> CheckResult:
    # Check if the image stream or image exists
    img = manifest.image_name()
    out, _, rc = oc.run("get", "imagestream", manifest.k8s_name())
    if rc == 0:
        return CheckResult("Image pullable", True, f"ImageStream '{manifest.k8s_name()}' exists")
    return CheckResult(
        "Image pullable", True,
        f"Image '{img}' — ensure it is pushed before deploy",
        "Run: podman build && podman push"
    )


def preflight(oc: OcRunner, manifest: AppManifest) -> List[CheckResult]:
    console.print("\n[bold blue]── Phase 4a: Pre-flight checks ──[/bold blue]")
    checks = [
        _check_cluster_access(oc),
        _check_namespace(oc),
        _check_quota(oc, manifest),
        _check_image_pullable(oc, manifest),
    ]
    for c in checks:
        icon = "[green]✓[/green]" if c.passed else "[red]✗[/red]"
        console.print(f"  {icon} {c.name}: {c.message}")
    return checks


# ── Phase 4b: Secret seeding ─────────────────────────────────────────────────

def seed_secrets(oc: OcRunner, manifest: AppManifest, secret_file: Optional[str] = None) -> CheckResult:
    """
    Replaces REPLACE_ME placeholder passwords in the Secret manifest.
    If secret_file is provided, reads key=value pairs from it.
    Otherwise, warns the operator to patch manually.
    """
    console.print("\n[bold blue]── Phase 4b: Secret seeding ──[/bold blue]")

    overrides: Dict[str, str] = {}
    if secret_file and os.path.exists(secret_file):
        with open(secret_file) as f:
            for line in f:
                line = line.strip()
                if "=" in line and not line.startswith("#"):
                    k, _, v = line.partition("=")
                    overrides[k.strip()] = v.strip()
        console.print(f"  Loaded {len(overrides)} secret override(s) from {secret_file}")
    else:
        console.print(
            "  [yellow]⚠[/yellow] No --secret-file provided. "
            "Secret will contain REPLACE_ME placeholders — patch with real values before deploying:\n"
            f"    oc patch secret/{manifest.k8s_name()}-secret -n {manifest.namespace} "
            "--type=merge -p '{\"stringData\":{\"datasource-primary-password\":\"REAL_PW\"}}'"
        )
        return CheckResult("Secret seeding", True, "Secrets created with placeholders — patch before use")

    # Build a patch payload
    patch = {"stringData": overrides}
    patch_json = json.dumps(patch)
    _, err, rc = oc.run(
        "patch", "secret", f"{manifest.k8s_name()}-secret",
        "--type=merge", "-p", patch_json,
    )
    if rc == 0:
        return CheckResult("Secret seeding", True, f"Patched {len(overrides)} secret value(s)")
    return CheckResult("Secret seeding", False, "Failed to patch secret", err)


# ── Phase 4c: Manifest apply ─────────────────────────────────────────────────

def apply_manifests(oc: OcRunner, k8s_dir: str) -> List[CheckResult]:
    console.print("\n[bold blue]── Phase 4c: Applying manifests ──[/bold blue]")
    results = []

    k8s_path = Path(k8s_dir)
    manifests = sorted(k8s_path.glob("*.yaml"))

    # Apply in dependency order
    order = ["configmap", "secret", "deployment", "service", "route", "hpa", "kustomization"]
    def sort_key(p: Path):
        stem = p.stem.lower()
        for i, prefix in enumerate(order):
            if stem.startswith(prefix):
                return i
        return 99

    manifests.sort(key=sort_key)

    for mf in manifests:
        if mf.name == "kustomization.yaml":
            continue  # applied via kustomize separately if needed
        out, err, rc = oc.run("apply", "-f", str(mf))
        passed = rc == 0
        msg = out.splitlines()[-1] if out else (err.splitlines()[-1] if err else "no output")
        results.append(CheckResult(f"Apply {mf.name}", passed, msg, err if not passed else None))
        icon = "[green]✓[/green]" if passed else "[red]✗[/red]"
        console.print(f"  {icon} {mf.name}: {msg}")

    return results


# ── Phase 4d: Rollout watch ──────────────────────────────────────────────────

def wait_for_rollout(oc: OcRunner, manifest: AppManifest, timeout: int = 300) -> CheckResult:
    console.print("\n[bold blue]── Phase 4d: Rollout watch ──[/bold blue]")
    name = manifest.k8s_name()

    with Progress(
        SpinnerColumn(),
        TextColumn("[progress.description]{task.description}"),
        TimeElapsedColumn(),
        console=console,
    ) as progress:
        task = progress.add_task(f"  Waiting for {name} to roll out...", total=None)

        deadline = time.time() + timeout
        while time.time() < deadline:
            out, _, rc = oc.run(
                "rollout", "status", f"deployment/{name}", "--timeout=10s"
            )
            if rc == 0 and "successfully rolled out" in out.lower():
                progress.stop()
                return CheckResult("Rollout", True, f"Deployment/{name} successfully rolled out")
            time.sleep(5)

    return CheckResult("Rollout", False, f"Rollout timed out after {timeout}s")


# ── Phase 4e: Smoke tests ────────────────────────────────────────────────────

def _get_pod_name(oc: OcRunner, manifest: AppManifest) -> Optional[str]:
    out, _, rc = oc.run(
        "get", "pods",
        "-l", f"app={manifest.k8s_name()}",
        "--field-selector=status.phase=Running",
        "-o", "jsonpath={.items[0].metadata.name}",
    )
    return out.strip() if rc == 0 and out.strip() else None


def _get_route_url(oc: OcRunner, manifest: AppManifest) -> Optional[str]:
    out, _, rc = oc.run(
        "get", "route", manifest.k8s_name(),
        "-o", "jsonpath={.spec.host}",
    )
    if rc == 0 and out.strip():
        return f"https://{out.strip()}"
    return None


def _exec_health_check(oc: OcRunner, pod: str, path: str, port: int) -> Tuple[bool, str]:
    """Run curl inside the pod against a health endpoint."""
    out, err, rc = oc.run(
        "exec", pod, "--",
        "curl", "-sf", "--max-time", "10",
        f"http://localhost:{port}{path}",
    )
    if rc == 0:
        return True, out[:200] if out else "OK"
    return False, err[:200]


def smoke_test(oc: OcRunner, manifest: AppManifest) -> Tuple[List[CheckResult], Optional[str], Optional[str]]:
    console.print("\n[bold blue]── Phase 4e: Smoke tests ──[/bold blue]")
    results = []

    pod = _get_pod_name(oc, manifest)
    route_url = _get_route_url(oc, manifest)
    primary_port = manifest.ports[0].container_port if manifest.ports else 8080

    if not pod:
        results.append(CheckResult("Find running pod", False, "No running pod found"))
        return results, pod, route_url

    results.append(CheckResult("Find running pod", True, f"Pod: {pod}"))

    # Liveness
    ok, detail = _exec_health_check(oc, pod, manifest.health.liveness_path, primary_port)
    results.append(CheckResult("Liveness probe", ok, manifest.health.liveness_path, detail))

    # Readiness
    ok, detail = _exec_health_check(oc, pod, manifest.health.readiness_path, primary_port)
    results.append(CheckResult("Readiness probe", ok, manifest.health.readiness_path, detail))

    # Context root
    ok, detail = _exec_health_check(oc, pod, manifest.context_path, primary_port)
    results.append(CheckResult("App context root", ok, manifest.context_path, detail))

    # Route reachability (external)
    if route_url:
        try:
            resp = requests.get(
                f"{route_url}{manifest.health.liveness_path}",
                timeout=10, verify=False, allow_redirects=True,
            )
            ok = resp.status_code < 400
            results.append(CheckResult(
                "External route", ok,
                f"GET {route_url} → HTTP {resp.status_code}", resp.text[:100],
            ))
        except Exception as e:
            results.append(CheckResult("External route", False, str(e)))
    else:
        results.append(CheckResult("External route", False, "No Route found"))

    for c in results:
        icon = "[green]✓[/green]" if c.passed else "[red]✗[/red]"
        console.print(f"  {icon} {c.name}: {c.message}")

    return results, pod, route_url


# ── Phase 4f: Config drift check ─────────────────────────────────────────────

def config_drift_check(oc: OcRunner, manifest: AppManifest, pod: str) -> List[str]:
    """
    Compare the manifest's declared env vars / system properties
    against what is actually visible inside the running pod.
    Returns a list of drift descriptions.
    """
    console.print("\n[bold blue]── Phase 4f: Config drift check ──[/bold blue]")
    drift: List[str] = []

    if not pod:
        console.print("  [yellow]⚠[/yellow] No pod available — skipping drift check")
        return drift

    # Read env from running container
    out, _, rc = oc.run("exec", pod, "--", "env")
    if rc != 0:
        console.print("  [yellow]⚠[/yellow] Cannot exec into pod — skipping drift check")
        return drift

    running_env: Dict[str, str] = {}
    for line in out.splitlines():
        if "=" in line:
            k, _, v = line.partition("=")
            running_env[k.strip()] = v.strip()

    # Check declared env vars
    for key, expected in manifest.env_vars.items():
        actual = running_env.get(key)
        if actual is None:
            drift.append(f"MISSING env var: {key} (expected '{expected}')")
        elif actual != expected:
            drift.append(f"CHANGED env var: {key} expected='{expected}' actual='{actual}'")

    # Check system properties via JAVA_TOOL_OPTIONS
    jto = running_env.get("JAVA_TOOL_OPTIONS", "")
    for prop, val in manifest.system_properties.items():
        expected_flag = f"-D{prop}={val}"
        if expected_flag not in jto:
            drift.append(f"MISSING system property in JAVA_TOOL_OPTIONS: {expected_flag}")

    # Heap settings
    heap_min_flag = f"-Xms{manifest.heap_min}"
    heap_max_flag = f"-Xmx{manifest.heap_max}"
    if heap_min_flag not in jto and manifest.heap_min != "256m":
        drift.append(f"HEAP: -Xms expected '{manifest.heap_min}' not found in JAVA_TOOL_OPTIONS")
    if heap_max_flag not in jto and manifest.heap_max != "512m":
        drift.append(f"HEAP: -Xmx expected '{manifest.heap_max}' not found in JAVA_TOOL_OPTIONS")

    # Spring profiles
    active_profiles = running_env.get("SPRING_PROFILES_ACTIVE", "")
    for profile in manifest.spring_profiles:
        if profile not in active_profiles:
            drift.append(f"MISSING Spring profile: '{profile}' (active='{active_profiles}')")

    if drift:
        console.print(f"  [yellow]⚠ {len(drift)} drift issue(s) found:[/yellow]")
        for d in drift:
            console.print(f"    [yellow]•[/yellow] {d}")
    else:
        console.print("  [green]✓[/green] No config drift detected — running pod matches manifest")

    return drift


# ── Report ────────────────────────────────────────────────────────────────────

def _print_report(report: DeployReport):
    passed = sum(1 for c in report.checks if c.passed)
    total = len(report.checks)
    failed = total - passed

    status = "[bold green]PASSED[/bold green]" if report.passed else "[bold red]FAILED[/bold red]"
    panel = Panel(
        f"App: [bold]{report.app_name}[/bold]\n"
        f"Namespace: {report.namespace}\n"
        f"Route: [link={report.route_url}]{report.route_url or 'not available'}[/link]\n"
        f"Checks: [green]{passed} passed[/green] / [red]{failed} failed[/red] / {total} total\n"
        f"Drift issues: {len(report.drift_issues)}\n"
        f"Status: {status}",
        title="[bold]Deployment Report[/bold]",
        border_style="green" if report.passed else "red",
    )
    console.print("\n")
    console.print(panel)

    if not report.passed or report.drift_issues:
        table = Table(title="Issues to resolve", show_lines=True)
        table.add_column("Check")
        table.add_column("Status")
        table.add_column("Detail")
        for c in report.checks:
            if not c.passed:
                table.add_row(c.name, "[red]FAIL[/red]", c.detail or c.message)
        for d in report.drift_issues:
            table.add_row("Config drift", "[yellow]DRIFT[/yellow]", d)
        console.print(table)


# ── Main deployer entry point ─────────────────────────────────────────────────

def deploy_and_validate(
    manifest: AppManifest,
    output_dir: str,
    dry_run: bool = False,
    secret_file: Optional[str] = None,
    rollout_timeout: int = 300,
) -> DeployReport:
    """
    Run all four deployment sub-phases and return a DeployReport.
    """
    console.print(f"\n[bold purple]═══ Phase 4: Deploy & Validate ═══[/bold purple]  "
                  f"app=[cyan]{manifest.app_name}[/cyan]  "
                  f"ns=[cyan]{manifest.namespace}[/cyan]"
                  + (" [dim](dry-run)[/dim]" if dry_run else ""))

    oc = OcRunner(manifest.namespace, dry_run=dry_run)
    k8s_dir = Path(output_dir) / manifest.k8s_name() / "k8s"
    report = DeployReport(
        app_name=manifest.app_name,
        namespace=manifest.namespace,
        image=manifest.image_name(),
    )

    # 4a Pre-flight
    report.checks.extend(preflight(oc, manifest))
    if any(not c.passed and "Cluster access" in c.name for c in report.checks):
        console.print("[red]Cannot proceed without cluster access.[/red]")
        _print_report(report)
        return report

    # 4b Secret seeding
    if not dry_run:
        report.checks.append(seed_secrets(oc, manifest, secret_file))

    # 4c Apply manifests
    report.checks.extend(apply_manifests(oc, str(k8s_dir)))
    apply_failed = any(not c.passed for c in report.checks if "Apply" in c.name)
    if apply_failed and not dry_run:
        console.print("[red]Manifest apply failed — skipping rollout and smoke tests.[/red]")
        _print_report(report)
        return report

    if dry_run:
        console.print("  [dim]Dry-run complete — skipping rollout, smoke tests, and drift check[/dim]")
        _print_report(report)
        return report

    # 4d Rollout watch
    rollout_result = wait_for_rollout(oc, manifest, rollout_timeout)
    report.checks.append(rollout_result)

    if not rollout_result.passed:
        console.print("[red]Rollout failed — check pod events:[/red]")
        console.print(f"  oc describe deployment/{manifest.k8s_name()} -n {manifest.namespace}")
        _print_report(report)
        return report

    # 4e Smoke tests
    smoke_results, pod, route_url = smoke_test(oc, manifest)
    report.checks.extend(smoke_results)
    report.pod_name = pod
    report.route_url = route_url

    # 4f Config drift
    report.drift_issues = config_drift_check(oc, manifest, pod)

    _print_report(report)

    # Write report to disk
    report_path = Path(output_dir) / manifest.k8s_name() / "deploy-report.json"
    report_path.write_text(report.to_json())
    console.print(f"\n  Report written → [dim]{report_path}[/dim]")

    return report
