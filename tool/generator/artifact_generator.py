"""
Phase 3 — Container Artifact Generator
Renders all deployment artifacts from a populated AppManifest:

  • Containerfile        (Tomcat or Spring Boot variant)
  • ConfigMap            (non-secret application properties)
  • Secret               (passwords, keystores, tokens)
  • Deployment           (with probes, resource limits, env injection)
  • Service              (ClusterIP mapping all declared ports)
  • Route                (OpenShift edge-TLS termination)
  • HorizontalPodAutoscaler (when HPA is enabled)
  • migration-manifest.yaml (canonical source of truth)

All templates are embedded as Jinja2 strings — no external template files required.
"""
from __future__ import annotations

import base64
import os
import re
import textwrap
from pathlib import Path
from typing import Dict, List

import yaml
from jinja2 import Environment, BaseLoader, StrictUndefined
from rich.console import Console
from rich.tree import Tree

from models.app_manifest import AppManifest, AppType

console = Console()

# ── Jinja2 environment ────────────────────────────────────────────────────────

_jinja = Environment(loader=BaseLoader(), undefined=StrictUndefined, trim_blocks=True, lstrip_blocks=True)
_jinja.filters["b64encode"] = lambda s: base64.b64encode(s.encode()).decode()
_jinja.filters["indent_yaml"] = lambda s, n=6: textwrap.indent(s, " " * n)


# ── Template strings ──────────────────────────────────────────────────────────

_CONTAINERFILE_TOMCAT = """\
# ── Base image ────────────────────────────────────────────────────────────────
FROM registry.access.redhat.com/ubi9/openjdk-{{ manifest.java_version }}:latest AS builder

USER root

# Install Tomcat
ARG TOMCAT_VERSION={{ manifest.tomcat_version or '10.1.19' }}
ARG TOMCAT_MAJOR=10
RUN curl -fsSL \\
    "https://downloads.apache.org/tomcat/tomcat-${TOMCAT_MAJOR}/v${TOMCAT_VERSION}/bin/apache-tomcat-${TOMCAT_VERSION}.tar.gz" \\
    -o /tmp/tomcat.tar.gz \\
    && tar -xzf /tmp/tomcat.tar.gz -C /opt \\
    && mv /opt/apache-tomcat-${TOMCAT_VERSION} /opt/tomcat \\
    && rm /tmp/tomcat.tar.gz

# Copy application WAR(s)
{% for webapp in manifest.tomcat_webapps %}
COPY --chown=185:0 {{ webapp }} /opt/tomcat/webapps/
{% endfor %}

# Copy Tomcat configuration (preserved from source VM)
COPY --chown=185:0 config/server.xml      /opt/tomcat/conf/server.xml
COPY --chown=185:0 config/context.xml     /opt/tomcat/conf/context.xml

{% if manifest.tls.enabled %}
# TLS keystore — mounted at runtime from OpenShift Secret
RUN mkdir -p /opt/tomcat/conf/ssl
{% endif %}

# ── Runtime image ─────────────────────────────────────────────────────────────
FROM registry.access.redhat.com/ubi9/openjdk-{{ manifest.java_version }}:latest

LABEL app="{{ manifest.app_name }}" \\
      version="{{ manifest.version }}" \\
      migrated-from="{{ manifest.source_host }}"

USER root
COPY --from=builder --chown=185:0 /opt/tomcat /opt/tomcat
USER 185

# JVM tuning — preserved from source VM
ENV JAVA_TOOL_OPTIONS="{{ manifest.jvm_opts | join(' ') }} \\
  -Xms{{ manifest.heap_min }} \\
  -Xmx{{ manifest.heap_max }} \\
  -XX:+UseContainerSupport \\
  -XX:MaxRAMPercentage=75.0 \\
  -Djava.security.egd=file:/dev/./urandom"

{% for k, v in manifest.env_vars.items() %}
ENV {{ k }}="{{ v }}"
{% endfor %}

{% for k, v in manifest.system_properties.items() %}
ENV JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS} -D{{ k }}={{ v }}"
{% endfor %}

{% for ds in manifest.datasources %}
# Datasource: {{ ds.name }} — password injected at runtime from Secret
ENV DATASOURCE_{{ ds.name | upper | replace('-','_') }}_URL="{{ ds.url }}"
ENV DATASOURCE_{{ ds.name | upper | replace('-','_') }}_USERNAME="{{ ds.username }}"
{% endfor %}

EXPOSE {% for p in manifest.ports %}{{ p.container_port }} {% endfor %}

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \\
  CMD curl -sf http://localhost:{{ manifest.ports[0].container_port }}{{ manifest.health.liveness_path }} || exit 1

ENTRYPOINT ["/opt/tomcat/bin/catalina.sh", "run"]
"""

_CONTAINERFILE_SPRINGBOOT = """\
# ── Build stage ───────────────────────────────────────────────────────────────
FROM registry.access.redhat.com/ubi9/openjdk-{{ manifest.java_version }}:latest AS builder
WORKDIR /build

COPY --chown=185:0 {{ manifest.artifact_path | default('app.jar', true) | basename }} app.jar

# Extract Spring Boot layered jar for optimal layer caching
RUN java -Djarmode=tools -jar app.jar extract --layers --launcher --destination /build/extracted

# ── Runtime image ─────────────────────────────────────────────────────────────
FROM registry.access.redhat.com/ubi9/openjdk-{{ manifest.java_version }}:latest

LABEL app="{{ manifest.app_name }}" \\
      version="{{ manifest.version }}" \\
      migrated-from="{{ manifest.source_host }}"

USER 185
WORKDIR /app

# Spring Boot layered copy (maximises layer reuse on updates)
COPY --from=builder --chown=185:0 /build/extracted/dependencies/          ./
COPY --from=builder --chown=185:0 /build/extracted/spring-boot-loader/    ./
COPY --from=builder --chown=185:0 /build/extracted/snapshot-dependencies/ ./
COPY --from=builder --chown=185:0 /build/extracted/application/           ./

# JVM tuning — preserved from source VM
ENV JAVA_TOOL_OPTIONS="{{ manifest.jvm_opts | join(' ') }} \\
  -Xms{{ manifest.heap_min }} \\
  -Xmx{{ manifest.heap_max }} \\
  -XX:+UseContainerSupport \\
  -XX:MaxRAMPercentage=75.0 \\
  -Djava.security.egd=file:/dev/./urandom"

{% if manifest.spring_profiles %}
ENV SPRING_PROFILES_ACTIVE="{{ manifest.spring_profiles | join(',') }}"
{% endif %}

# Non-secret application config is mounted from ConfigMap at /config
ENV SPRING_CONFIG_ADDITIONAL_LOCATION=optional:file:/config/

{% for k, v in manifest.env_vars.items() %}
ENV {{ k }}="{{ v }}"
{% endfor %}

{% for ds in manifest.datasources %}
# Datasource: {{ ds.name }} — password from Secret
ENV SPRING_DATASOURCE_URL="{{ ds.url }}"
ENV SPRING_DATASOURCE_USERNAME="{{ ds.username }}"
{% endfor %}

{% for k, v in manifest.system_properties.items() %}
ENV JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS} -D{{ k }}={{ v }}"
{% endfor %}

EXPOSE {% for p in manifest.ports %}{{ p.container_port }} {% endfor %}

ENTRYPOINT ["java", "org.springframework.boot.loader.launch.JarLauncher"]
"""

_CONFIGMAP = """\
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ manifest.k8s_name() }}-config
  namespace: {{ manifest.namespace }}
  labels:
    app: {{ manifest.k8s_name() }}
    app.kubernetes.io/managed-by: vm2openshift
data:
{% if manifest.app_type.value == 'spring_boot' %}
  application.properties: |
{% for k, v in manifest.config_properties.items() %}
    {{ k }}={{ v }}
{% endfor %}
{% else %}
{% for fname, content in manifest.config_files.items() if fname.endswith(('.xml', '.properties')) %}
  {{ fname | basename }}: |
{{ content | indent_yaml }}
{% endfor %}
{% endif %}
{% for k, v in manifest.env_vars.items() %}
  {{ k }}: "{{ v }}"
{% endfor %}
"""

_SECRET = """\
apiVersion: v1
kind: Secret
metadata:
  name: {{ manifest.k8s_name() }}-secret
  namespace: {{ manifest.namespace }}
  labels:
    app: {{ manifest.k8s_name() }}
    app.kubernetes.io/managed-by: vm2openshift
type: Opaque
stringData:
{% for k, v in manifest.secret_properties.items() %}
  {{ k }}: "{{ v }}"
{% endfor %}
{% for ds in manifest.datasources %}
  datasource-{{ ds.name }}-password: "REPLACE_ME"
{% endfor %}
"""

_DEPLOYMENT = """\
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ manifest.k8s_name() }}
  namespace: {{ manifest.namespace }}
  labels:
    app: {{ manifest.k8s_name() }}
    version: "{{ manifest.version }}"
    app.kubernetes.io/managed-by: vm2openshift
spec:
  replicas: {{ manifest.resources.replicas }}
  selector:
    matchLabels:
      app: {{ manifest.k8s_name() }}
  template:
    metadata:
      labels:
        app: {{ manifest.k8s_name() }}
        version: "{{ manifest.version }}"
    spec:
      # Spread pods across nodes for HA
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app: {{ manifest.k8s_name() }}

      containers:
        - name: {{ manifest.k8s_name() }}
          image: {{ manifest.image_name() }}
          imagePullPolicy: Always

          ports:
{% for p in manifest.ports %}
            - name: {{ p.name }}
              containerPort: {{ p.container_port }}
              protocol: {{ p.protocol }}
{% endfor %}

          resources:
            requests:
              cpu: "{{ manifest.resources.cpu_request }}"
              memory: "{{ manifest.resources.memory_request }}"
            limits:
              cpu: "{{ manifest.resources.cpu_limit }}"
              memory: "{{ manifest.resources.memory_limit }}"

          # ── Health probes ──────────────────────────────────────────────────
          livenessProbe:
            httpGet:
              path: {{ manifest.health.liveness_path }}
              port: {{ manifest.ports[0].container_port }}
            initialDelaySeconds: {{ manifest.health.liveness_initial_delay }}
            periodSeconds: {{ manifest.health.period_seconds }}
            failureThreshold: {{ manifest.health.failure_threshold }}

          readinessProbe:
            httpGet:
              path: {{ manifest.health.readiness_path }}
              port: {{ manifest.ports[0].container_port }}
            initialDelaySeconds: {{ manifest.health.readiness_initial_delay }}
            periodSeconds: {{ manifest.health.period_seconds }}
            failureThreshold: {{ manifest.health.failure_threshold }}

          startupProbe:
            httpGet:
              path: {{ manifest.health.startup_path }}
              port: {{ manifest.ports[0].container_port }}
            failureThreshold: 30
            periodSeconds: 10

          # ── Environment — secrets injected as env vars ─────────────────────
          env:
            - name: JAVA_TOOL_OPTIONS
              value: "-Xms{{ manifest.heap_min }} -Xmx{{ manifest.heap_max }} -XX:+UseContainerSupport -XX:MaxRAMPercentage=75.0"
{% if manifest.spring_profiles %}
            - name: SPRING_PROFILES_ACTIVE
              value: "{{ manifest.spring_profiles | join(',') }}"
{% endif %}
{% for ds in manifest.datasources %}
            - name: DATASOURCE_{{ ds.name | upper | replace('-','_') }}_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: {{ manifest.k8s_name() }}-secret
                  key: datasource-{{ ds.name }}-password
{% endfor %}
{% for k in manifest.secret_properties.keys() %}
            - name: {{ k | upper | replace('.','_') | replace('-','_') }}
              valueFrom:
                secretKeyRef:
                  name: {{ manifest.k8s_name() }}-secret
                  key: {{ k }}
{% endfor %}

          # ── Volume mounts ─────────────────────────────────────────────────
          volumeMounts:
            - name: app-config
              mountPath: /config
              readOnly: true
{% if manifest.tls.enabled %}
            - name: tls-certs
              mountPath: /opt/certs
              readOnly: true
{% endif %}
            - name: tmp-dir
              mountPath: /tmp

      # ── Volumes ───────────────────────────────────────────────────────────
      volumes:
        - name: app-config
          configMap:
            name: {{ manifest.k8s_name() }}-config
{% if manifest.tls.enabled %}
        - name: tls-certs
          secret:
            secretName: {{ manifest.k8s_name() }}-tls
{% endif %}
        - name: tmp-dir
          emptyDir: {}
"""

_SERVICE = """\
apiVersion: v1
kind: Service
metadata:
  name: {{ manifest.k8s_name() }}
  namespace: {{ manifest.namespace }}
  labels:
    app: {{ manifest.k8s_name() }}
    app.kubernetes.io/managed-by: vm2openshift
spec:
  selector:
    app: {{ manifest.k8s_name() }}
  ports:
{% for p in manifest.ports %}
    - name: {{ p.name }}
      port: {{ p.service_port }}
      targetPort: {{ p.container_port }}
      protocol: {{ p.protocol }}
{% endfor %}
  type: ClusterIP
"""

_ROUTE = """\
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: {{ manifest.k8s_name() }}
  namespace: {{ manifest.namespace }}
  labels:
    app: {{ manifest.k8s_name() }}
    app.kubernetes.io/managed-by: vm2openshift
spec:
  to:
    kind: Service
    name: {{ manifest.k8s_name() }}
    weight: 100
  port:
    targetPort: {{ manifest.ports[0].name }}
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
{% if manifest.context_path and manifest.context_path != '/' %}
  path: {{ manifest.context_path }}
{% endif %}
  wildcardPolicy: None
"""

_HPA = """\
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ manifest.k8s_name() }}
  namespace: {{ manifest.namespace }}
  labels:
    app: {{ manifest.k8s_name() }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ manifest.k8s_name() }}
  minReplicas: {{ manifest.resources.hpa_min_replicas }}
  maxReplicas: {{ manifest.resources.hpa_max_replicas }}
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: {{ manifest.resources.hpa_cpu_threshold }}
    - type: Resource
      resource:
        name: memory
        target:
          type: Utilization
          averageUtilization: 80
"""

_KUSTOMIZATION = """\
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization

namespace: {{ manifest.namespace }}

resources:
  - configmap.yaml
  - secret.yaml
  - deployment.yaml
  - service.yaml
  - route.yaml
{% if manifest.resources.hpa_enabled %}
  - hpa.yaml
{% endif %}

commonLabels:
  app: {{ manifest.k8s_name() }}
  migrated-by: vm2openshift
  source-host: {{ manifest.source_host }}
"""

_ALL_TEMPLATES: Dict[str, str] = {
    "configmap.yaml":    _CONFIGMAP,
    "secret.yaml":       _SECRET,
    "deployment.yaml":   _DEPLOYMENT,
    "service.yaml":      _SERVICE,
    "route.yaml":        _ROUTE,
    "hpa.yaml":          _HPA,
    "kustomization.yaml": _KUSTOMIZATION,
}


# ── Extra Jinja filters ───────────────────────────────────────────────────────

def _basename_filter(s: str) -> str:
    return os.path.basename(s) if s else ""


_jinja.filters["basename"] = _basename_filter


# ── Renderer ─────────────────────────────────────────────────────────────────

def _render(template_str: str, manifest: AppManifest) -> str:
    tmpl = _jinja.from_string(template_str)
    return tmpl.render(manifest=manifest)


# ── Output helpers ────────────────────────────────────────────────────────────

def _write(path: Path, content: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


# ── Main generator entry point ────────────────────────────────────────────────

def generate_artifacts(manifest: AppManifest, output_dir: str) -> List[str]:
    """
    Generate all container artifacts for an AppManifest.
    Returns list of written file paths.
    """
    base = Path(output_dir) / manifest.k8s_name()
    base.mkdir(parents=True, exist_ok=True)

    console.print(f"\n[bold yellow]═══ Phase 3: Artifact Generation ═══[/bold yellow]  "
                  f"app=[cyan]{manifest.app_name}[/cyan]  dir=[dim]{base}[/dim]")

    written: List[str] = []

    # ── 1. Migration manifest (canonical YAML) ─────────────────────────────
    manifest_path = base / "migration-manifest.yaml"
    _write(manifest_path, manifest.to_yaml())
    written.append(str(manifest_path))
    console.print(f"  [green]✓[/green] migration-manifest.yaml")

    # ── 2. Containerfile ───────────────────────────────────────────────────
    if manifest.app_type == AppType.SPRING_BOOT:
        cf_template = _CONTAINERFILE_SPRINGBOOT
    else:
        cf_template = _CONTAINERFILE_TOMCAT

    cf_path = base / "Containerfile"
    _write(cf_path, _render(cf_template, manifest))
    written.append(str(cf_path))
    console.print(f"  [green]✓[/green] Containerfile  ({manifest.app_type.value} variant)")

    # ── 3. Embedded config files used in the Containerfile ─────────────────
    config_dir = base / "config"
    for file_path, content in manifest.config_files.items():
        fname = os.path.basename(file_path)
        dest = config_dir / fname
        _write(dest, content)
        written.append(str(dest))
        console.print(f"  [green]✓[/green] config/{fname}  [dim](preserved from source)[/dim]")

    # ── 4. Kubernetes / OpenShift manifests ────────────────────────────────
    k8s_dir = base / "k8s"
    for filename, template in _ALL_TEMPLATES.items():
        if filename == "hpa.yaml" and not manifest.resources.hpa_enabled:
            continue
        try:
            rendered = _render(template, manifest)
            dest = k8s_dir / filename
            _write(dest, rendered)
            written.append(str(dest))
            console.print(f"  [green]✓[/green] k8s/{filename}")
        except Exception as e:
            console.print(f"  [red]✗[/red] k8s/{filename}: {e}")

    # ── 5. Build + deploy helper scripts ───────────────────────────────────
    _write_build_script(base, manifest)
    written.append(str(base / "build.sh"))
    console.print(f"  [green]✓[/green] build.sh")

    # ── 6. Summary tree ───────────────────────────────────────────────────
    tree = Tree(f"[bold]{manifest.k8s_name()}/[/bold]")
    tree.add("migration-manifest.yaml [dim](source of truth)[/dim]")
    tree.add("Containerfile")
    cfg = tree.add("config/")
    for f in (config_dir.glob("*") if config_dir.exists() else []):
        cfg.add(f.name)
    k8s = tree.add("k8s/")
    for f in sorted(k8s_dir.glob("*.yaml")) if k8s_dir.exists() else []:
        k8s.add(f.name)
    tree.add("build.sh")
    console.print(tree)

    return written


def _write_build_script(base: Path, manifest: AppManifest):
    name = manifest.k8s_name()
    image = manifest.image_name()
    ns = manifest.namespace
    script = f"""\
#!/usr/bin/env bash
# Generated by vm2openshift — Phase 3
# Build, push, and deploy {name} to OpenShift
set -euo pipefail

APP="{name}"
IMAGE="{image}"
NAMESPACE="{ns}"

echo "=== Building image ==="
podman build -t "$IMAGE" -f Containerfile .

echo "=== Pushing image ==="
podman push "$IMAGE"

echo "=== Applying Kubernetes manifests ==="
oc apply -f k8s/ -n "$NAMESPACE"

echo "=== Waiting for rollout ==="
oc rollout status deployment/"$APP" -n "$NAMESPACE" --timeout=5m

echo "=== Done! ==="
oc get route "$APP" -n "$NAMESPACE" -o jsonpath='{{.spec.host}}' && echo
"""
    script_path = base / "build.sh"
    _write(script_path, script)
    script_path.chmod(0o755)
