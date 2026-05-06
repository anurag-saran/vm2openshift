"""
Data models for the migration manifest — the canonical source of truth
that flows through all four phases of the pipeline.
"""
from __future__ import annotations
from dataclasses import dataclass, field, asdict
from typing import List, Dict, Optional, Any
from enum import Enum
import yaml
import json


class AppType(str, Enum):
    TOMCAT = "tomcat"
    SPRING_BOOT = "spring_boot"
    JWS = "jws"
    UNKNOWN = "unknown"


class MigrationRisk(str, Enum):
    LOW = "low"
    MEDIUM = "medium"
    HIGH = "high"
    BLOCKED = "blocked"


@dataclass
class PortMapping:
    container_port: int
    protocol: str = "TCP"
    name: str = "http"
    service_port: int = 8080


@dataclass
class DataSource:
    name: str
    url: str
    username: str
    driver_class: str = "org.postgresql.Driver"
    max_pool_size: int = 10
    min_pool_size: int = 2
    jndi_name: Optional[str] = None
    secret_ref: Optional[str] = None   # name of the K8s Secret holding the password


@dataclass
class TLSConfig:
    enabled: bool = False
    keystore_path: Optional[str] = None
    keystore_type: str = "JKS"
    keystore_password_env: Optional[str] = None
    truststore_path: Optional[str] = None
    certificate_secret: Optional[str] = None  # K8s Secret name after migration


@dataclass
class HealthConfig:
    liveness_path: str = "/actuator/health/liveness"
    readiness_path: str = "/actuator/health/readiness"
    startup_path: str = "/actuator/health"
    liveness_initial_delay: int = 30
    readiness_initial_delay: int = 15
    period_seconds: int = 10
    failure_threshold: int = 3


@dataclass
class ResourceConfig:
    cpu_request: str = "250m"
    cpu_limit: str = "1000m"
    memory_request: str = "512Mi"
    memory_limit: str = "1Gi"
    replicas: int = 1
    hpa_enabled: bool = False
    hpa_min_replicas: int = 1
    hpa_max_replicas: int = 5
    hpa_cpu_threshold: int = 70


@dataclass
class MigrationIssue:
    severity: str          # info | warning | error
    code: str
    message: str
    detail: Optional[str] = None


@dataclass
class AppManifest:
    # ── Identity ───────────────────────────────────────────────────────────────
    app_name: str
    app_type: AppType
    java_version: str = "17"
    version: str = "1.0.0"

    # ── Source VM ──────────────────────────────────────────────────────────────
    source_host: str = "localhost"
    source_pid: Optional[int] = None
    source_install_dir: Optional[str] = None
    artifact_path: Optional[str] = None        # WAR / fat JAR path on source VM
    context_path: str = "/"

    # ── JVM / runtime ──────────────────────────────────────────────────────────
    heap_min: str = "256m"
    heap_max: str = "512m"
    jvm_opts: List[str] = field(default_factory=list)
    system_properties: Dict[str, str] = field(default_factory=dict)
    spring_profiles: List[str] = field(default_factory=list)

    # ── Network ────────────────────────────────────────────────────────────────
    ports: List[PortMapping] = field(default_factory=list)

    # ── Configuration ──────────────────────────────────────────────────────────
    env_vars: Dict[str, str] = field(default_factory=dict)
    config_properties: Dict[str, str] = field(default_factory=dict)   # non-secret app props
    secret_properties: Dict[str, str] = field(default_factory=dict)   # passwords, tokens, etc.
    config_files: Dict[str, str] = field(default_factory=dict)        # path → file content

    # ── Data sources ───────────────────────────────────────────────────────────
    datasources: List[DataSource] = field(default_factory=list)

    # ── TLS ────────────────────────────────────────────────────────────────────
    tls: TLSConfig = field(default_factory=TLSConfig)

    # ── OpenShift target ───────────────────────────────────────────────────────
    namespace: str = "apps"
    image_repo: str = "image-registry.openshift-image-registry.svc:5000"
    health: HealthConfig = field(default_factory=HealthConfig)
    resources: ResourceConfig = field(default_factory=ResourceConfig)

    # ── Migration metadata ─────────────────────────────────────────────────────
    risk: MigrationRisk = MigrationRisk.LOW
    issues: List[MigrationIssue] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)

    # ── Tomcat-specific ────────────────────────────────────────────────────────
    tomcat_version: Optional[str] = None
    tomcat_connector_protocol: str = "HTTP/1.1"
    tomcat_max_threads: int = 200
    tomcat_base_dir: Optional[str] = None
    tomcat_webapps: List[str] = field(default_factory=list)

    def add_issue(self, severity: str, code: str, message: str, detail: str = None):
        self.issues.append(MigrationIssue(severity, code, message, detail))
        if severity == "error" and self.risk != MigrationRisk.BLOCKED:
            self.risk = MigrationRisk.HIGH
        elif severity == "warning" and self.risk == MigrationRisk.LOW:
            self.risk = MigrationRisk.MEDIUM

    def to_dict(self) -> dict:
        d = asdict(self)
        d["app_type"] = self.app_type.value
        d["risk"] = self.risk.value
        return d

    def to_yaml(self) -> str:
        return yaml.dump(self.to_dict(), default_flow_style=False, sort_keys=False)

    def to_json(self) -> str:
        return json.dumps(self.to_dict(), indent=2)

    def image_name(self) -> str:
        safe = self.app_name.lower().replace("_", "-").replace(" ", "-")
        return f"{self.image_repo}/{self.namespace}/{safe}:{self.version}"

    def k8s_name(self) -> str:
        return self.app_name.lower().replace("_", "-").replace(" ", "-")

    @staticmethod
    def from_dict(d: dict) -> "AppManifest":
        d = dict(d)
        d["app_type"] = AppType(d.get("app_type", "unknown"))
        d["risk"] = MigrationRisk(d.get("risk", "low"))
        if "tls" in d and isinstance(d["tls"], dict):
            d["tls"] = TLSConfig(**d["tls"])
        if "health" in d and isinstance(d["health"], dict):
            d["health"] = HealthConfig(**d["health"])
        if "resources" in d and isinstance(d["resources"], dict):
            d["resources"] = ResourceConfig(**d["resources"])
        if "ports" in d:
            d["ports"] = [PortMapping(**p) if isinstance(p, dict) else p for p in d["ports"]]
        if "datasources" in d:
            d["datasources"] = [DataSource(**ds) if isinstance(ds, dict) else ds for ds in d["datasources"]]
        if "issues" in d:
            d["issues"] = [MigrationIssue(**i) if isinstance(i, dict) else i for i in d["issues"]]
        return AppManifest(**d)

    @staticmethod
    def from_yaml_file(path: str) -> "AppManifest":
        with open(path) as f:
            return AppManifest.from_dict(yaml.safe_load(f))
