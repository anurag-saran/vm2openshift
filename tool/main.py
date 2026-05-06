#!/usr/bin/env python3
"""
vm2openshift — Migrate Tomcat / Spring Boot / JWS apps from a VM to OpenShift

Usage examples:
  # Full pipeline against a remote VM
  python main.py migrate --host 192.168.1.10 --ssh-user ec2-user --namespace myproject

  # Full pipeline against the local machine
  python main.py migrate --namespace myproject

  # Run individual phases
  python main.py scan   --host 192.168.1.10 --ssh-user ec2-user --output-dir ./output
  python main.py extract --manifest ./output/myapp/migration-manifest.yaml
  python main.py build   --manifest ./output/myapp/migration-manifest.yaml
  python main.py deploy  --manifest ./output/myapp/migration-manifest.yaml --dry-run
"""
from __future__ import annotations

import json
import os
import sys
from pathlib import Path

import click
import yaml
from rich.console import Console
from rich.rule import Rule

# Ensure the project root is on sys.path
sys.path.insert(0, str(Path(__file__).parent))

from models.app_manifest import AppManifest, AppType, PortMapping
from scanner.vm_scanner import scan_vm, SSHConfig, DiscoveredApp
from extractor.config_extractor import extract_config
from generator.artifact_generator import generate_artifacts
from deployer.openshift_deployer import deploy_and_validate

console = Console()


# ── Helpers ──────────────────────────────────────────────────────────────────

def _ssh_config(host, port, user, key, password) -> SSHConfig | None:
    if host and host != "localhost":
        return SSHConfig(
            host=host, port=port, username=user,
            key_path=key, password=password,
        )
    return None


def _make_runner(ssh):
    from scanner.vm_scanner import CommandRunner
    return CommandRunner(ssh)


def _banner():
    console.print(Rule("[bold blue]vm2openshift[/bold blue] — VM → OpenShift Migration Tool"))
    console.print()


# ── Phase 1: scan command ────────────────────────────────────────────────────

@click.command("scan")
@click.option("--host", default="localhost", help="Target VM hostname or IP")
@click.option("--ssh-port", default=22, help="SSH port")
@click.option("--ssh-user", default="root", help="SSH username")
@click.option("--ssh-key", default=None, help="Path to SSH private key")
@click.option("--ssh-password", default=None, help="SSH password (prefer key)")
@click.option("--output-dir", default="./output", help="Output directory")
@click.option("--verbose", is_flag=True)
def cmd_scan(host, ssh_port, ssh_user, ssh_key, ssh_password, output_dir, verbose):
    """Phase 1 — Discover Java app server processes on a VM."""
    _banner()
    ssh = _ssh_config(host, ssh_port, ssh_user, ssh_key, ssh_password)
    apps = scan_vm(ssh, verbose=verbose)

    if not apps:
        console.print("[yellow]No Tomcat / Spring Boot / JWS processes found.[/yellow]")
        sys.exit(0)

    # Persist raw discovery results for subsequent phases
    out_dir = Path(output_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    scan_path = out_dir / "scan-results.json"

    # Serialise DiscoveredApp (basic dataclass → dict)
    import dataclasses
    scan_path.write_text(
        json.dumps([dataclasses.asdict(a) for a in apps], indent=2)
    )
    console.print(f"\nScan results → [dim]{scan_path}[/dim]")
    return apps


# ── Phase 2: extract command ─────────────────────────────────────────────────

@click.command("extract")
@click.option("--scan-results", default="./output/scan-results.json",
              help="Path to scan-results.json from Phase 1")
@click.option("--host", default="localhost")
@click.option("--ssh-port", default=22)
@click.option("--ssh-user", default="root")
@click.option("--ssh-key", default=None)
@click.option("--ssh-password", default=None)
@click.option("--namespace", default="apps", help="OpenShift namespace/project")
@click.option("--image-repo",
              default="image-registry.openshift-image-registry.svc:5000",
              help="Container image registry prefix")
@click.option("--output-dir", default="./output")
def cmd_extract(scan_results, host, ssh_port, ssh_user, ssh_key, ssh_password,
                namespace, image_repo, output_dir):
    """Phase 2 — Extract full configuration from discovered apps."""
    _banner()
    scan_path = Path(scan_results)
    if not scan_path.exists():
        console.print(f"[red]Scan results not found:[/red] {scan_path}")
        sys.exit(1)

    import dataclasses
    raw_apps = json.loads(scan_path.read_text())
    apps = [DiscoveredApp(**a) for a in raw_apps]

    ssh = _ssh_config(host, ssh_port, ssh_user, ssh_key, ssh_password)
    runner = _make_runner(ssh)

    manifests = []
    for app in apps:
        mf = extract_config(app, runner, namespace=namespace, image_repo=image_repo)
        # Write manifest
        out = Path(output_dir) / mf.k8s_name()
        out.mkdir(parents=True, exist_ok=True)
        (out / "migration-manifest.yaml").write_text(mf.to_yaml())
        console.print(f"  Manifest → [dim]{out}/migration-manifest.yaml[/dim]")
        manifests.append(mf)

    runner.close()
    return manifests


# ── Phase 3: build command ───────────────────────────────────────────────────

@click.command("build")
@click.option("--manifest", default=None,
              help="Path to a single migration-manifest.yaml (or omit to process all in --output-dir)")
@click.option("--output-dir", default="./output")
def cmd_build(manifest, output_dir):
    """Phase 3 — Generate Containerfiles and OpenShift manifests."""
    _banner()
    out = Path(output_dir)

    manifests_to_build: list[AppManifest] = []

    if manifest:
        manifests_to_build.append(AppManifest.from_yaml_file(manifest))
    else:
        # Find all migration-manifest.yaml files under output_dir
        for path in sorted(out.rglob("migration-manifest.yaml")):
            manifests_to_build.append(AppManifest.from_yaml_file(str(path)))

    if not manifests_to_build:
        console.print("[yellow]No migration manifests found. Run 'extract' first.[/yellow]")
        sys.exit(1)

    all_written = []
    for mf in manifests_to_build:
        written = generate_artifacts(mf, str(out))
        all_written.extend(written)

    console.print(f"\n[green]✓[/green] Generated {len(all_written)} file(s) under [dim]{out}[/dim]")


# ── Phase 4: deploy command ──────────────────────────────────────────────────

@click.command("deploy")
@click.option("--manifest", default=None,
              help="Path to migration-manifest.yaml (or omit to deploy all)")
@click.option("--output-dir", default="./output")
@click.option("--namespace", default=None,
              help="Override namespace (defaults to manifest value)")
@click.option("--dry-run", is_flag=True, help="Validate manifests without applying")
@click.option("--secret-file", default=None,
              help="File with KEY=VALUE pairs to seed Secret values")
@click.option("--rollout-timeout", default=300,
              help="Seconds to wait for rollout (default 300)")
def cmd_deploy(manifest, output_dir, namespace, dry_run, secret_file, rollout_timeout):
    """Phase 4 — Apply manifests, watch rollout, smoke test, drift check."""
    _banner()
    out = Path(output_dir)

    manifests_to_deploy: list[AppManifest] = []
    if manifest:
        manifests_to_deploy.append(AppManifest.from_yaml_file(manifest))
    else:
        for path in sorted(out.rglob("migration-manifest.yaml")):
            manifests_to_deploy.append(AppManifest.from_yaml_file(str(path)))

    if not manifests_to_deploy:
        console.print("[yellow]No migration manifests found. Run 'build' first.[/yellow]")
        sys.exit(1)

    reports = []
    for mf in manifests_to_deploy:
        if namespace:
            mf.namespace = namespace
        report = deploy_and_validate(
            mf, str(out),
            dry_run=dry_run,
            secret_file=secret_file,
            rollout_timeout=rollout_timeout,
        )
        reports.append(report)

    failed = [r for r in reports if not r.passed]
    if failed:
        console.print(f"\n[red]{len(failed)} app(s) failed deployment.[/red]")
        sys.exit(1)


# ── Full migrate command (all phases) ────────────────────────────────────────

@click.command("migrate")
@click.option("--host", default="localhost", help="Target VM hostname or IP")
@click.option("--ssh-port", default=22)
@click.option("--ssh-user", default="root")
@click.option("--ssh-key", default=None)
@click.option("--ssh-password", default=None)
@click.option("--namespace", default="apps")
@click.option("--image-repo",
              default="image-registry.openshift-image-registry.svc:5000")
@click.option("--output-dir", default="./output")
@click.option("--dry-run", is_flag=True)
@click.option("--secret-file", default=None)
@click.option("--rollout-timeout", default=300)
@click.option("--skip-deploy", is_flag=True, help="Stop after Phase 3 (build only)")
@click.option("--verbose", is_flag=True)
def cmd_migrate(host, ssh_port, ssh_user, ssh_key, ssh_password, namespace,
               image_repo, output_dir, dry_run, secret_file,
               rollout_timeout, skip_deploy, verbose):
    """Full pipeline: scan → extract → build → deploy (all 4 phases)."""
    _banner()
    console.print(f"[bold]Target VM:[/bold]      {host}")
    console.print(f"[bold]Namespace:[/bold]      {namespace}")
    console.print(f"[bold]Output dir:[/bold]     {output_dir}")
    console.print(f"[bold]Dry run:[/bold]        {dry_run}")
    console.print()

    out = Path(output_dir)
    out.mkdir(parents=True, exist_ok=True)

    # ── Phase 1 ──────────────────────────────────────────────────────────────
    ssh = _ssh_config(host, ssh_port, ssh_user, ssh_key, ssh_password)
    apps = scan_vm(ssh, verbose=verbose)

    if not apps:
        console.print("[yellow]No applications found. Exiting.[/yellow]")
        sys.exit(0)

    # ── Phase 2 ──────────────────────────────────────────────────────────────
    runner = _make_runner(ssh)
    manifests: list[AppManifest] = []
    for app in apps:
        mf = extract_config(app, runner, namespace=namespace, image_repo=image_repo)
        app_dir = out / mf.k8s_name()
        app_dir.mkdir(parents=True, exist_ok=True)
        (app_dir / "migration-manifest.yaml").write_text(mf.to_yaml())
        manifests.append(mf)
    runner.close()

    # ── Phase 3 ──────────────────────────────────────────────────────────────
    for mf in manifests:
        generate_artifacts(mf, str(out))

    if skip_deploy:
        console.print("\n[green]--skip-deploy set — stopping after Phase 3.[/green]")
        console.print(f"Artifacts in: [dim]{out}[/dim]")
        sys.exit(0)

    # ── Phase 4 ──────────────────────────────────────────────────────────────
    failed = []
    for mf in manifests:
        report = deploy_and_validate(
            mf, str(out),
            dry_run=dry_run,
            secret_file=secret_file,
            rollout_timeout=rollout_timeout,
        )
        if not report.passed:
            failed.append(mf.app_name)

    if failed:
        console.print(f"\n[red]Failed: {', '.join(failed)}[/red]")
        sys.exit(1)
    else:
        console.print("\n[bold green]✓ All apps migrated successfully![/bold green]")


# ── Utility: show-manifest ───────────────────────────────────────────────────

@click.command("show")
@click.argument("manifest_path")
@click.option("--format", "fmt", default="yaml", type=click.Choice(["yaml", "json"]))
def cmd_show(manifest_path, fmt):
    """Pretty-print a migration manifest."""
    mf = AppManifest.from_yaml_file(manifest_path)
    if fmt == "json":
        console.print_json(mf.to_json())
    else:
        console.print(mf.to_yaml())


# ── CLI group ────────────────────────────────────────────────────────────────

@click.group()
def cli():
    """vm2openshift — Migrate VM-hosted Java apps to OpenShift containers."""
    pass


cli.add_command(cmd_scan)
cli.add_command(cmd_extract)
cli.add_command(cmd_build)
cli.add_command(cmd_deploy)
cli.add_command(cmd_migrate)
cli.add_command(cmd_show)


if __name__ == "__main__":
    cli()
