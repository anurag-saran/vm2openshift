"""
Phase 2 — Configuration Extractor
Reads every configuration artefact from a discovered application and
populates a complete AppManifest.  Handles:

  Tomcat / JWS
    • server.xml    — connectors, ports, TLS, executor settings
    • context.xml   — JNDI datasources, session config, resource links
    • web.xml       — servlet mappings, filter chains, security constraints
    • setenv.sh     — JAVA_OPTS / CATALINA_OPTS
    • webapps/      — deployed WAR names / exploded directories

  Spring Boot
    • application.properties / application-{profile}.properties
    • application.yml / application-{profile}.yml
    • Actuator endpoint detection

  Universal
    • Process environment variables (scrubbed for secrets)
    • JVM flags already parsed in Phase 1
    • /etc/sysconfig/<service> or /etc/default/<service> for system-level opts
    • Keystore / truststore file detection
"""
from __future__ import annotations

import base64
import io
import os
import re
from typing import Optional, List, Dict, Any

import yaml
from lxml import etree
from rich.console import Console

# We import from sibling packages using sys.path manipulation in main.py
from models.app_manifest import (
    AppManifest, AppType, DataSource, PortMapping, TLSConfig, HealthConfig,
    ResourceConfig, MigrationRisk,
)
from scanner.vm_scanner import DiscoveredApp, CommandRunner, SSHConfig

console = Console()

# Patterns for scrubbing secrets from env / properties
_SECRET_KEYS = re.compile(
    r"(password|secret|key|token|credential|apikey|api_key|passwd|pwd)",
    re.IGNORECASE,
)


def _is_secret(key: str) -> bool:
    return bool(_SECRET_KEYS.search(key))


def _bytes_to_b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


# ── Helpers ──────────────────────────────────────────────────────────────────

def _parse_xml(content: str) -> Optional[etree._Element]:
    try:
        return etree.fromstring(content.encode(), parser=etree.XMLParser(recover=True))
    except Exception as e:
        console.print(f"    [red]XML parse error:[/red] {e}")
        return None


def _parse_properties(content: str) -> Dict[str, str]:
    props = {}
    for line in content.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or line.startswith("!"):
            continue
        if "=" in line:
            k, _, v = line.partition("=")
        elif ":" in line:
            k, _, v = line.partition(":")
        else:
            continue
        props[k.strip()] = v.strip()
    return props


def _parse_yaml(content: str) -> dict:
    try:
        result = yaml.safe_load(content)
        return result if isinstance(result, dict) else {}
    except Exception:
        return {}


def _flatten_yaml(d: dict, prefix: str = "") -> Dict[str, str]:
    """Flatten nested YAML dict to dotted-key strings (Spring Boot style)."""
    items = {}
    for k, v in d.items():
        full = f"{prefix}.{k}" if prefix else k
        if isinstance(v, dict):
            items.update(_flatten_yaml(v, full))
        elif v is not None:
            items[full] = str(v)
    return items


# ── Tomcat config parsing ────────────────────────────────────────────────────

def _extract_tomcat_server_xml(manifest: AppManifest, content: str):
    root = _parse_xml(content)
    if root is None:
        return

    # Connectors → ports
    for connector in root.findall(".//Connector"):
        port = int(connector.get("port", 8080))
        protocol = connector.get("protocol", "HTTP/1.1")
        scheme = connector.get("scheme", "http")
        redirect_port = int(connector.get("redirectPort", 8443))

        # Determine name
        if "AJP" in protocol:
            name = "ajp"
        elif connector.get("SSLEnabled", "false").lower() == "true" or scheme == "https":
            name = "https"
        else:
            name = "http"

        # TLS detection
        ssl_enabled = connector.get("SSLEnabled", "false").lower() == "true"
        keystore_file = connector.get("keystoreFile")
        if ssl_enabled or keystore_file:
            manifest.tls.enabled = True
            if keystore_file:
                manifest.tls.keystore_path = keystore_file
                manifest.tls.keystore_type = connector.get("keystoreType", "JKS")
            manifest.add_issue(
                "warning", "TLS_CERT_MIGRATION",
                f"Connector on port {port} uses TLS — keystore must be migrated to an OpenShift Secret",
                f"keystoreFile={keystore_file}",
            )

        manifest.ports.append(
            PortMapping(container_port=port, name=name, protocol="TCP", service_port=port)
        )

        # Executor / thread settings → derive memory hints
        max_threads = int(connector.get("maxThreads", 200))
        manifest.tomcat_max_threads = max_threads
        manifest.tomcat_connector_protocol = protocol

    # Executor element for max threads
    for executor in root.findall(".//Executor"):
        manifest.tomcat_max_threads = int(executor.get("maxThreads", manifest.tomcat_max_threads))

    # Tomcat version from Server element
    server = root.find(".")
    if server is not None:
        ver = server.get("serverInfo", "")
        if not ver:
            # Try child Server element
            ver_elem = root.find(".//Server")
            ver = ver_elem.get("serverInfo", "") if ver_elem is not None else ""
        manifest.tomcat_version = ver or None


def _extract_tomcat_context_xml(manifest: AppManifest, content: str):
    root = _parse_xml(content)
    if root is None:
        return

    # Resource / ResourceLink elements (JNDI datasources)
    for resource in root.findall(".//Resource"):
        res_type = resource.get("type", "")
        if "DataSource" not in res_type:
            continue

        name = resource.get("name", "unnamed")
        url = resource.get("url", resource.get("driverUrl", ""))
        username = resource.get("username", "")
        password = resource.get("password", "")
        driver = resource.get("driverClassName", "")
        max_pool = int(resource.get("maxTotal", resource.get("maxActive", "10")))
        jndi = f"java:comp/env/{name}"

        ds = DataSource(
            name=re.sub(r"[^a-z0-9-]", "-", name.lower()),
            url=url,
            username=username,
            driver_class=driver,
            max_pool_size=max_pool,
            jndi_name=jndi,
            secret_ref=f"{manifest.k8s_name()}-db-secret",
        )
        manifest.datasources.append(ds)

        if password:
            manifest.secret_properties[f"datasource.{ds.name}.password"] = password

        manifest.add_issue(
            "warning", "JNDI_DATASOURCE",
            f"JNDI datasource '{name}' must be converted to Spring/env-var datasource config",
            f"JNDI name: {jndi}",
        )

    # Session persistence
    for manager in root.findall(".//Manager"):
        if manager.get("className", "").endswith("PersistentManager"):
            manifest.add_issue(
                "info", "PERSISTENT_SESSIONS",
                "Persistent session manager detected — consider stateless sessions or Redis for OpenShift",
            )

    # Context path
    ctx = root.find(".")
    if ctx is not None and ctx.tag == "Context":
        cp = ctx.get("path", "/")
        if cp:
            manifest.context_path = cp


def _extract_tomcat_web_xml(manifest: AppManifest, content: str):
    root = _parse_xml(content)
    if root is None:
        return

    ns = {"j": "http://xmlns.jcp.org/xml/ns/javaee"}

    # Check for security constraints that reference local realms
    for constraint in root.findall(".//security-constraint") + root.findall(".//j:security-constraint", ns):
        manifest.add_issue(
            "info", "SECURITY_CONSTRAINT",
            "Security constraints found in web.xml — verify they work with OpenShift Routes and OAuth proxy",
        )
        break

    # Check for absolute file path references in params
    for param in root.iter():
        val = param.text or ""
        if re.search(r"/(var|opt|home|etc|usr)/", val):
            manifest.add_issue(
                "warning", "ABSOLUTE_FILE_PATH",
                f"Absolute filesystem path '{val.strip()}' found in web.xml — must be mapped to a ConfigMap or PVC",
            )


def _extract_setenv(manifest: AppManifest, content: str):
    """Parse CATALINA_OPTS / JAVA_OPTS from setenv.sh."""
    for line in content.splitlines():
        line = line.strip()
        for var in ("CATALINA_OPTS", "JAVA_OPTS", "JAVA_TOOL_OPTIONS"):
            if line.startswith(f"export {var}=") or line.startswith(f"{var}="):
                opts_raw = re.sub(rf'^(export\s+)?{var}=["\']?', "", line).rstrip("'\"")
                # These will already be in jvm_flags from the process, but capture extras
                for token in opts_raw.split():
                    if token not in manifest.jvm_opts:
                        manifest.jvm_opts.append(token)


def _scan_webapps(runner: CommandRunner, manifest: AppManifest, webapps_dir: str):
    out, _, rc = runner.run(f"ls {webapps_dir} 2>/dev/null")
    if rc != 0:
        return
    items = out.splitlines()
    wars = [i for i in items if i.endswith(".war")]
    dirs = [i for i in items if not "." in i and i not in (".", "..")]
    manifest.tomcat_webapps = wars + dirs
    if len(manifest.tomcat_webapps) > 1:
        manifest.add_issue(
            "warning", "MULTIPLE_WEBAPPS",
            f"Multiple webapps deployed: {manifest.tomcat_webapps} — each should become a separate container",
        )


# ── Spring Boot config parsing ────────────────────────────────────────────────

def _extract_spring_properties(manifest: AppManifest, content: str, filename: str = ""):
    props = _parse_properties(content)
    _apply_spring_props(manifest, props, filename)


def _extract_spring_yaml(manifest: AppManifest, content: str, filename: str = ""):
    raw = _parse_yaml(content)
    props = _flatten_yaml(raw)
    _apply_spring_props(manifest, props, filename)


def _apply_spring_props(manifest: AppManifest, props: dict, source: str):
    for key, val in props.items():
        if _is_secret(key):
            manifest.secret_properties[key] = val
        else:
            manifest.config_properties[key] = val

        # Port extraction
        if key in ("server.port", "management.server.port"):
            try:
                port = int(val)
                name = "management" if "management" in key else "http"
                existing = [p.container_port for p in manifest.ports]
                if port not in existing:
                    manifest.ports.append(PortMapping(
                        container_port=port, name=name, service_port=port
                    ))
            except ValueError:
                pass

        # Health paths
        if key == "management.endpoints.web.base-path":
            base = val.rstrip("/")
            manifest.health.liveness_path = f"{base}/health/liveness"
            manifest.health.readiness_path = f"{base}/health/readiness"

        # Context path
        if key == "server.servlet.context-path":
            manifest.context_path = val

        # TLS
        if key in ("server.ssl.enabled",) and val.lower() == "true":
            manifest.tls.enabled = True
        if key == "server.ssl.key-store":
            manifest.tls.keystore_path = val
            manifest.add_issue(
                "warning", "TLS_CERT_MIGRATION",
                f"Spring Boot TLS keystore '{val}' must be migrated to an OpenShift Secret",
            )

        # Datasource
        if key == "spring.datasource.url":
            existing_urls = [d.url for d in manifest.datasources]
            if val not in existing_urls:
                manifest.datasources.append(DataSource(
                    name="primary",
                    url=val,
                    username=props.get("spring.datasource.username", ""),
                    driver_class=props.get("spring.datasource.driver-class-name", ""),
                    max_pool_size=int(props.get("spring.datasource.hikari.maximum-pool-size", "10")),
                    secret_ref=f"{manifest.k8s_name()}-db-secret",
                ))

        # File path detection
        if re.search(r"/(var|opt|home|etc|usr)/", val):
            manifest.add_issue(
                "warning", "ABSOLUTE_FILE_PATH",
                f"Property '{key}={val}' contains an absolute path — map to ConfigMap mount or PVC",
            )

    # Actuator health endpoints enabled?
    if "management.endpoint.health.enabled" not in props:
        manifest.health.liveness_path = "/actuator/health/liveness"
        manifest.health.readiness_path = "/actuator/health/readiness"


# ── Universal extraction ─────────────────────────────────────────────────────

def _extract_env_vars(manifest: AppManifest, env: dict):
    skip_prefixes = ("LS_COLORS", "BASH", "TERM", "USER", "HOME", "SHELL",
                     "OLDPWD", "DBUS", "XDG", "SSH_")
    for k, v in env.items():
        if any(k.startswith(p) for p in skip_prefixes):
            continue
        if _is_secret(k):
            manifest.secret_properties[k] = v
        else:
            manifest.env_vars[k] = v


def _extract_sysconfig(manifest: AppManifest, runner: CommandRunner, service_name: Optional[str]):
    if not service_name:
        return
    unit = service_name.replace(".service", "")
    for path in (f"/etc/sysconfig/{unit}", f"/etc/default/{unit}"):
        content = runner.read_file(path)
        if content:
            console.print(f"      Reading {path}")
            _extract_setenv(manifest, content)


def _detect_keystores(manifest: AppManifest, runner: CommandRunner, base_dir: Optional[str]):
    if not base_dir:
        return
    out, _, _ = runner.run(
        f"find {base_dir} -name '*.jks' -o -name '*.p12' -o -name '*.pfx' "
        f"-o -name '*.cer' -o -name '*.crt' 2>/dev/null | head -10"
    )
    for path in out.splitlines():
        path = path.strip()
        if path:
            manifest.add_issue(
                "warning", "KEYSTORE_FILE",
                f"Keystore/cert file found: {path} — must be stored as an OpenShift Secret",
                path,
            )
            if not manifest.tls.keystore_path and path.endswith((".jks", ".p12", ".pfx")):
                manifest.tls.keystore_path = path


def _read_cert_as_secret(runner: CommandRunner, path: str) -> Optional[str]:
    content = runner.read_file(path)
    if content:
        return _bytes_to_b64(content.encode())
    return None


# ── Resource sizing heuristics ────────────────────────────────────────────────

def _derive_resource_limits(manifest: AppManifest):
    """Convert heap settings to sane Kubernetes resource limits."""
    def parse_mem(s: str) -> int:
        s = s.lower().replace(" ", "")
        if s.endswith("g"):
            return int(float(s[:-1]) * 1024)
        if s.endswith("m"):
            return int(s[:-1])
        if s.endswith("k"):
            return int(s[:-1]) // 1024
        return int(s) // (1024 * 1024)

    try:
        heap_max_mb = parse_mem(manifest.heap_max)
        # Container memory = heap + 256MB for JVM overhead (code cache, GC, etc.)
        container_mb = heap_max_mb + 256
        manifest.resources.memory_limit = f"{container_mb}Mi"
        manifest.resources.memory_request = f"{max(heap_max_mb // 2, 256)}Mi"
        # CPU: rough heuristic — 1 CPU per GB of heap
        cpus = max(250, heap_max_mb // 4)
        manifest.resources.cpu_limit = f"{min(cpus * 4, 4000)}m"
        manifest.resources.cpu_request = f"{cpus}m"
    except Exception:
        pass  # keep defaults


# ── Main extractor entry point ───────────────────────────────────────────────

def extract_config(
    app: DiscoveredApp,
    runner: CommandRunner,
    namespace: str = "apps",
    image_repo: str = "image-registry.openshift-image-registry.svc:5000",
) -> AppManifest:
    """
    Given a DiscoveredApp from Phase 1, produce a fully-populated AppManifest.
    """
    console.print(f"\n[bold green]═══ Phase 2: Config Extraction ═══[/bold green]  "
                  f"PID=[cyan]{app.pid}[/cyan] type=[cyan]{app.app_type}[/cyan]")

    # Derive a stable app name
    if app.artifact_path:
        base = os.path.basename(app.artifact_path)
        app_name = re.sub(r"\.(war|jar)$", "", base).lower().replace("_", "-")
    elif app.catalina_base:
        app_name = os.path.basename(app.catalina_base.rstrip("/")).lower()
    else:
        app_name = f"{app.app_type}-{app.pid}"

    manifest = AppManifest(
        app_name=app_name,
        app_type=AppType(app.app_type),
        java_version=app.java_version,
        source_host=runner.ssh.host if runner.ssh else "localhost",
        source_pid=app.pid,
        source_install_dir=app.install_dir,
        artifact_path=app.artifact_path,
        heap_min=app.heap_min,
        heap_max=app.heap_max,
        jvm_opts=list(app.jvm_flags),
        system_properties=dict(app.system_props),
        spring_profiles=list(app.spring_profiles),
        ports=[PortMapping(container_port=p, service_port=p) for p in app.listen_ports],
        tomcat_base_dir=app.catalina_base,
        tomcat_webapps=app.tomcat_webapps or [],
        namespace=namespace,
        image_repo=image_repo,
    )
    if app.jws_version:
        manifest.tomcat_version = f"JWS {app.jws_version}"

    # Environment variables
    _extract_env_vars(manifest, app.env)
    _extract_sysconfig(manifest, runner, app.service_name)

    # ── Tomcat / JWS specific ─────────────────────────────────────────────────
    if app.app_type in ("tomcat", "jws"):
        base = app.catalina_base or app.catalina_home or ""
        conf = os.path.join(base, "conf")

        for fname, extractor in [
            ("server.xml",  _extract_tomcat_server_xml),
            ("context.xml", _extract_tomcat_context_xml),
            ("web.xml",     _extract_tomcat_web_xml),
        ]:
            path = os.path.join(conf, fname)
            console.print(f"    Reading {path}")
            content = runner.read_file(path)
            if content:
                extractor(manifest, content)
                manifest.config_files[path] = content
            else:
                console.print(f"      [yellow]⚠ not found or not readable[/yellow]")

        # setenv.sh
        setenv_path = os.path.join(base, "bin", "setenv.sh")
        content = runner.read_file(setenv_path)
        if content:
            console.print(f"    Reading {setenv_path}")
            _extract_setenv(manifest, content)
            manifest.config_files[setenv_path] = content

        # Webapps inventory
        if app.webapps_dir:
            _scan_webapps(runner, manifest, app.webapps_dir)

        # Tomcat health path default
        manifest.health.liveness_path = "/manager/status"
        manifest.health.readiness_path = "/manager/status"

    # ── Spring Boot specific ───────────────────────────────────────────────────
    if app.app_type == "spring_boot":
        search_dirs = []
        if app.install_dir:
            search_dirs.append(app.install_dir)
        search_dirs += [
            "/etc/myapp", "/opt/app/config",
            app.system_props.get("spring.config.location", "").strip(),
        ]

        for search_dir in search_dirs:
            if not search_dir:
                continue
            for fname in (
                "application.properties", "application.yml", "application.yaml",
                *[f"application-{p}.properties" for p in app.spring_profiles],
                *[f"application-{p}.yml" for p in app.spring_profiles],
            ):
                path = os.path.join(search_dir, fname)
                if not runner.file_exists(path):
                    continue
                content = runner.read_file(path)
                if not content:
                    continue
                console.print(f"    Reading {path}")
                manifest.config_files[path] = content
                if fname.endswith(".yml") or fname.endswith(".yaml"):
                    _extract_spring_yaml(manifest, content, fname)
                else:
                    _extract_spring_properties(manifest, content, fname)

        # Ensure default port if none found
        if not manifest.ports:
            manifest.ports.append(PortMapping(container_port=8080, name="http", service_port=8080))

    # ── Universal ─────────────────────────────────────────────────────────────
    _detect_keystores(manifest, runner, app.install_dir or app.catalina_home)
    _derive_resource_limits(manifest)

    # Ensure at least one port
    if not manifest.ports:
        manifest.ports.append(PortMapping(container_port=8080, name="http", service_port=8080))

    # Risk assessment summary
    errors = [i for i in manifest.issues if i.severity == "error"]
    warnings = [i for i in manifest.issues if i.severity == "warning"]
    console.print(
        f"    Risk: [bold]{manifest.risk.value}[/bold]  "
        f"issues: [red]{len(errors)} error(s)[/red]  "
        f"[yellow]{len(warnings)} warning(s)[/yellow]"
    )
    for issue in manifest.issues:
        colour = {"error": "red", "warning": "yellow", "info": "dim"}.get(issue.severity, "white")
        console.print(f"      [{colour}]{issue.severity.upper()}[/{colour}] [{issue.code}] {issue.message}")

    return manifest
