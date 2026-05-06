# examples/sample-output

Pre-generated migration artifacts — browse these to understand tool output without running a scan.

## `legacy-crm/` — Tomcat app

Source: Apache Tomcat 10, two WARs (`crm.war` + `reporting.war`), two JNDI datasources, HTTPS connector, named thread executor, Java 11.

Risk: **high** — JNDI datasources, multi-WAR deployment, TLS keystore migration.

```
legacy-crm/
├── migration-manifest.yaml   Full config snapshot — risk level, issues, JVM flags
├── Containerfile             Tomcat 10 + UBI9 OpenJDK 11 + WAR deployment
├── config/
│   ├── server.xml            Preserved verbatim from source
│   └── context.xml           Preserved verbatim (JNDI Resource refs visible)
└── k8s/
    ├── configmap.yaml        server.xml / context.xml mounted as ConfigMap
    ├── secret.yaml           DB passwords (REPLACE_ME placeholders)
    ├── deployment.yaml       Liveness probe, resource limits from heap settings
    ├── service.yaml          Port 8090 ClusterIP
    ├── route.yaml            Edge TLS termination
    └── kustomization.yaml
```

## `payment-service/` — Spring Boot app

Source: Spring Boot 3.2, PostgreSQL datasource, Redis cache, Spring profiles `prod,cloud`, HTTPS enabled, management port 8090, HPA configured.

Risk: **medium** — TLS keystore migration, Redis password.

```
payment-service/
├── migration-manifest.yaml   Spring profiles, datasource, HPA config
├── Containerfile             Layered JAR extraction, UBI9 OpenJDK 17
└── k8s/
    ├── configmap.yaml        application.properties from config_properties
    ├── secret.yaml           SPRING_DATASOURCE_PASSWORD, REDIS_PASSWORD
    ├── deployment.yaml       Actuator probes, prod+cloud profiles, 2 ports
    ├── service.yaml          Ports 8080 + 8090
    ├── route.yaml            Path /api, edge TLS
    ├── hpa.yaml              CPU 70% / memory 80% thresholds, max 8 replicas
    └── kustomization.yaml
```
