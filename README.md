# vm2openshift

> **Automate the migration of Tomcat, Spring Boot, and JBoss Web Server (JWS) applications from virtual machines to OpenShift containers — with full configuration preservation.**

---

## Overview

`vm2openshift` is a Python CLI tool that scans a running VM, extracts every piece of application configuration, and generates production-ready OpenShift deployment artifacts — Containerfiles, ConfigMaps, Secrets, Deployments, Routes, and HPA — all derived from what was actually running on the source machine.

```
VM / Bare Metal
  └─ Tomcat instances        ──┐
  └─ Spring Boot fat JARs    ──┤  vm2openshift  ──►  OpenShift Cluster
  └─ JBoss Web Server (JWS)  ──┘
```

This repository contains two top-level components:

| Directory | Purpose |
|-----------|---------|
| [`tool/`](tool/) | The vm2openshift migration tool (4-phase Python pipeline) |
| [`test-env/`](test-env/) | Test environment — a VM setup script + Docker Compose stack with 6 realistic Java apps |

---

## Quick Start

```bash
# 1. Clone
git clone https://github.com/your-org/vm2openshift.git
cd vm2openshift

# 2. Set up the tool
cd tool
python -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt

# 3. Start the test environment (Docker Compose, no VM needed)
cd ../test-env
docker compose up -d --build   # ~10 min first run

# 4. Run the full migration pipeline
cd ../tool
python main.py migrate \
  --host localhost \
  --namespace my-project \
  --image-repo quay.io/your-org \
  --output-dir ./output \
  --skip-deploy        # omit this flag to also deploy to OpenShift
```

See [docs/quickstart.md](docs/quickstart.md) for a step-by-step walkthrough.

---

## Repository Layout

```
vm2openshift/
│
├── tool/                          ← Migration tool (Python)
│   ├── main.py                    CLI entry point — scan / extract / build / deploy
│   ├── requirements.txt
│   ├── models/
│   │   └── app_manifest.py        AppManifest dataclass (canonical source of truth)
│   ├── scanner/
│   │   └── vm_scanner.py          Phase 1 — discovers Java processes locally or via SSH
│   ├── extractor/
│   │   └── config_extractor.py    Phase 2 — parses all server.xml / application.yml / env
│   ├── generator/
│   │   └── artifact_generator.py  Phase 3 — renders Containerfiles + K8s manifests
│   └── deployer/
│       └── openshift_deployer.py  Phase 4 — oc apply, rollout watch, smoke tests, drift check
│
├── test-env/                      ← Test environment (source VM simulation)
│   ├── setup-test-vm.sh           Full VM setup (Ubuntu 22.04/24.04, runs as root)
│   ├── docker-compose.yml         Docker Compose alternative — no VM needed
│   ├── docker/
│   │   ├── Dockerfile.springboot  Generic Spring Boot image builder
│   │   ├── Dockerfile.tomcat-crm  Tomcat CRM instance image
│   │   ├── Dockerfile.jws         JBoss Web Server 5 image (simulated /opt/rh layout)
│   │   └── postgres-init.sh       Creates test databases
│   └── scripts/
│       └── scan-test-vm.sh        Convenience wrapper to run scan against test env
│
├── docs/
│   ├── quickstart.md              End-to-end walkthrough
│   ├── architecture.md            Four-phase pipeline design
│   ├── configuration.md           AppManifest schema reference
│   └── troubleshooting.md         Common issues and fixes
│
├── examples/
│   └── sample-output/             Pre-generated artifacts (no tool run needed)
│       ├── legacy-crm/            Tomcat app — Containerfile, k8s/, config/
│       └── payment-service/       Spring Boot app — Containerfile, k8s/, HPA
│
├── .gitignore
├── LICENSE
└── README.md                      ← You are here
```

---

## The Four Phases

```
Phase 1        Phase 2          Phase 3           Phase 4
─────────────  ───────────────  ────────────────  ──────────────────
VM Scanner  →  Config        →  Artifact       →  OpenShift
               Extractor        Generator          Deployer

psutil/SSH     server.xml       Containerfile      oc apply
ps/proc        context.xml      ConfigMap          rollout watch
port scan      app.yml          Secret             smoke tests
JVM flags      setenv.sh        Deployment         drift check
systemd        env vars         Route              report
               JNDI/TLS        HPA
                    ↓
            migration-manifest.yaml
            (canonical source of truth)
```

| Phase | What it handles |
|-------|----------------|
| **Scan** | Detects Tomcat Bootstrap, Spring Boot fat JARs, JWS `/opt/rh` layout, and systemd units. Works locally or over SSH. |
| **Extract** | Parses `server.xml`, `context.xml`, `web.xml`, `application.properties/yml` (all profiles), `setenv.sh`, `/etc/sysconfig/<unit>`, keystore paths, JNDI datasources, JVM heap flags, and environment variables. Scrubs secrets into a separate bucket. |
| **Build** | Renders all artifacts via Jinja2 templates: Containerfile (Spring Boot layered JAR or Tomcat variant), ConfigMap, Secret, Deployment with probes + resource limits, Service, OpenShift Route, HPA, kustomization.yaml, and a build helper script. |
| **Deploy** | Pre-flight checks, secret seeding from a file, ordered `oc apply`, rollout timeout watch, HTTP smoke tests (liveness, readiness, external route), config drift comparison, and a JSON report. |

---

## Supported Runtimes

| Runtime | Detection method | Config extracted |
|---------|-----------------|-----------------|
| Apache Tomcat 8–11 | `org.apache.catalina.startup.Bootstrap` in cmdline | `server.xml`, `context.xml`, `web.xml`, `setenv.sh`, JNDI datasources, SSL connectors |
| Spring Boot (embedded Tomcat/Jetty/Undertow) | `-jar *.jar` + `org.springframework.boot.loader` | `application.yml`, all profiles, external config dir, actuator paths, datasource, TLS |
| Red Hat JWS 4/5/6 | `/opt/rh/jws*` path + `rpm -qa jws*` | Same as Tomcat + `/etc/sysconfig/jws5-tomcat`, vault references |

---

## Generated Artifacts

For each discovered app, the tool produces:

```
output/<app-name>/
├── migration-manifest.yaml     Canonical config snapshot — review this first
├── Containerfile               UBI9 OpenJDK base, non-root user 185
├── config/                     Source config files copied verbatim (server.xml, etc.)
│   └── ...
├── k8s/
│   ├── configmap.yaml          Non-secret properties + config files
│   ├── secret.yaml             Passwords as REPLACE_ME — patch before deploy
│   ├── deployment.yaml         Liveness/readiness/startup probes, resource limits
│   ├── service.yaml            ClusterIP for all declared ports
│   ├── route.yaml              Edge TLS termination, context path
│   ├── hpa.yaml                CPU + memory autoscaling (when enabled)
│   └── kustomization.yaml      kustomize entry point
└── build.sh                    podman build + oc apply helper
```

See [`examples/sample-output/`](examples/sample-output/) for real examples.

---

## Test Environment Apps

The `test-env/` stack creates **6 Java app server instances** covering the full range of scanner complexity:

| App | Type | Port | Complexity highlights |
|-----|------|------|-----------------------|
| `inventory-service` | Spring Boot 3.2 | 8081 | JPA + Security + TLS + Redis + Flyway + multi-profile YAML |
| `order-management` | Spring Boot 3.2 | 8082 | Multi-datasource + RabbitMQ + external config at `/etc/testcorp/` |
| `analytics-service` | Spring Boot 3.2 | 8083 | Elasticsearch + Spring Mail + scheduled report outputs |
| `tomcat-crm` | Apache Tomcat 10 | 8090 | 2 WARs + JNDI datasources + HTTPS + named thread executor |
| `tomcat-legacy` | Apache Tomcat 10 (Java 11) | 9090 | AJP + LDAP realm + persistent sessions + absolute path refs |
| `jws-payments` | JBoss Web Server 5 | 7080 | `/opt/rh/jws5` layout + RPM detection + PCI TLS + vault |

---

## Prerequisites

### Migration tool
- Python 3.11+
- `oc` or `kubectl` in PATH (Phase 4 only)
- SSH access to the target VM (for remote scanning)

### Test environment (Docker Compose)
- Docker + Docker Compose v2

### Test environment (full VM)
- Ubuntu 22.04 or 24.04
- `sudo` / root access
- Internet access (Maven Central, Tomcat downloads)

---

## Contributing

Pull requests welcome. See [docs/architecture.md](docs/architecture.md) for design details before adding new runtime support.

---

## License

Apache 2.0 — see [LICENSE](LICENSE).
