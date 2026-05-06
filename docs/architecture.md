# Architecture

## Pipeline overview

```
┌─────────────────────────────────────────────────────────────────────┐
│                         Source VM / SSH                              │
│                                                                      │
│   Java PID 12345              Java PID 23456          Java PID 7890  │
│   spring-boot.jar             catalina.startup         /opt/rh/jws5  │
│   port 8080                   port 8090                port 7080      │
└───────────────────────────────────────────────────────────────────┬─┘
                                                                    │ SSH / /proc
                                    ┌───────────────────────────────▼──────────────────┐
                                    │             Phase 1 — VM Scanner                  │
                                    │  scanner/vm_scanner.py                            │
                                    │                                                    │
                                    │  • ps / /proc/<pid>/environ                       │
                                    │  • JVM flag parsing (heap, -D props, profiles)    │
                                    │  • App type classification (Tomcat/SB/JWS)        │
                                    │  • Port detection via ss / netstat                │
                                    │  • Systemd unit discovery                         │
                                    │  • RPM-based JWS detection                        │
                                    └───────────────────────┬──────────────────────────┘
                                                            │ List[DiscoveredApp]
                                    ┌───────────────────────▼──────────────────────────┐
                                    │           Phase 2 — Config Extractor              │
                                    │  extractor/config_extractor.py                    │
                                    │                                                    │
                                    │  Tomcat/JWS                                       │
                                    │  • server.xml  → ports, TLS, executor threads     │
                                    │  • context.xml → JNDI datasources, session cfg    │
                                    │  • web.xml     → security constraints, abs paths  │
                                    │  • setenv.sh   → CATALINA_OPTS flags              │
                                    │  • /etc/sysconfig/<unit>                          │
                                    │                                                    │
                                    │  Spring Boot                                       │
                                    │  • application.yml (all profiles)                  │
                                    │  • External config (SPRING_CONFIG_LOCATION)        │
                                    │  • Actuator health paths                           │
                                    │                                                    │
                                    │  Universal                                         │
                                    │  • /proc/<pid>/environ (scrubbed)                 │
                                    │  • Keystore / truststore detection                 │
                                    │  • Resource limit derivation from heap             │
                                    └───────────────────────┬──────────────────────────┘
                                                            │ AppManifest
                                    ┌───────────────────────▼──────────────────────────┐
                                    │       migration-manifest.yaml                     │
                                    │       (canonical source of truth)                 │
                                    │                                                    │
                                    │  app metadata · ports · env vars · JVM opts       │
                                    │  datasources · TLS config · health paths          │
                                    │  resource limits · migration risk + issues        │
                                    └────────────┬─────────────────────────────────────┘
                                                 │
                                    ┌────────────▼─────────────────────────────────────┐
                                    │          Phase 3 — Artifact Generator             │
                                    │  generator/artifact_generator.py                  │
                                    │                                                    │
                                    │  Containerfile       UBI9 OpenJDK, user 185       │
                                    │  ConfigMap           non-secret app properties     │
                                    │  Secret              passwords as REPLACE_ME       │
                                    │  Deployment          probes + limits + vol mounts  │
                                    │  Service             ClusterIP                     │
                                    │  Route               edge TLS termination          │
                                    │  HPA                 CPU + memory autoscaling      │
                                    │  kustomization.yaml  kustomize entry point         │
                                    │  build.sh            podman build + oc apply       │
                                    └────────────┬─────────────────────────────────────┘
                                                 │
                                    ┌────────────▼─────────────────────────────────────┐
                                    │          Phase 4 — OpenShift Deployer             │
                                    │  deployer/openshift_deployer.py                   │
                                    │                                                    │
                                    │  4a  Pre-flight  → cluster access, namespace      │
                                    │  4b  Secrets     → seed from secrets.env          │
                                    │  4c  Apply       → ordered oc apply               │
                                    │  4d  Rollout     → watch with timeout             │
                                    │  4e  Smoke test  → liveness, readiness, route     │
                                    │  4f  Drift check → env vs manifest comparison     │
                                    │  4g  Report      → deploy-report.json             │
                                    └──────────────────────────────────────────────────┘
```

---

## Key design decisions

### AppManifest as the single source of truth

Every piece of configuration flows through `models/app_manifest.py`. The manifest is serialised to `migration-manifest.yaml` after Phase 2 and re-loaded in Phases 3 and 4. This means:

- Phases are independently re-runnable — edit the YAML and re-run `build` without re-scanning
- The manifest is reviewable/editable by a human before artifacts are generated
- Config drift in Phase 4 is detected by comparing the live pod against this same document

### Secret handling

Secrets are **never baked into images**. The extractor identifies secret values by key name pattern matching (`password`, `secret`, `token`, `key`, `credential`). These values are moved to `secret_properties` in the manifest and rendered into a Kubernetes `Secret` object with `REPLACE_ME` placeholder values. Operators inject real values either via `--secret-file` or by patching after deploy.

### JVM flag preservation

All JVM flags (`-Xms`, `-Xmx`, `-XX:*`, `-D*`) are extracted from the process cmdline and rendered verbatim into `JAVA_TOOL_OPTIONS` in the Containerfile and Deployment. The tool always adds `-XX:+UseContainerSupport` and `-XX:MaxRAMPercentage=75.0` for correct container-aware memory behaviour.

### Containerfile variants

**Spring Boot**: uses the [layered JAR](https://docs.spring.io/spring-boot/docs/current/reference/html/container-images.html#container-images.layered-jars) approach — `java -Djarmode=tools -jar app.jar extract` — for optimal layer caching between rebuilds.

**Tomcat/JWS**: downloads Apache Tomcat in the builder stage, layers in WARs and config files, and copies the full Tomcat installation to the runtime stage. All config files from the source VM are `COPY`'d verbatim.

Both use `registry.access.redhat.com/ubi9/openjdk-<version>` as the base and run as non-root user `185`.

### Resource limit derivation

The tool converts heap settings to Kubernetes resource limits using this heuristic:

```
container memory limit  = heap_max_mb + 256 MB (JVM overhead)
container memory request = max(heap_max_mb / 2, 256 MB)
cpu limit               = min(heap_max_mb / 4 × 4, 4000) millicores
cpu request             = heap_max_mb / 4 millicores
```

These are starting points — review and adjust based on actual load.

---

## Module reference

| Module | Key class / function | Input | Output |
|--------|---------------------|-------|--------|
| `models/app_manifest.py` | `AppManifest` | dict / YAML | structured dataclass |
| `scanner/vm_scanner.py` | `scan_vm(ssh)` | `SSHConfig` or `None` | `List[DiscoveredApp]` |
| `extractor/config_extractor.py` | `extract_config(app, runner)` | `DiscoveredApp` | `AppManifest` |
| `generator/artifact_generator.py` | `generate_artifacts(manifest, output_dir)` | `AppManifest` | written files |
| `deployer/openshift_deployer.py` | `deploy_and_validate(manifest, output_dir)` | `AppManifest` | `DeployReport` |

---

## Adding support for a new runtime

1. Add a new classifier function in `scanner/vm_scanner.py` (follow the `_classify_tomcat` pattern)
2. Add extraction logic in `extractor/config_extractor.py`
3. Add a new Containerfile template string in `generator/artifact_generator.py`
4. Add a new `AppType` value in `models/app_manifest.py`
