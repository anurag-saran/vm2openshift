# test-env — Source VM Simulation

This directory creates a realistic source VM with six Java application server instances, designed to exercise every detection and extraction path in the vm2openshift scanner.

---

## What gets created

| App | Type | HTTP Port | Mgmt Port |
|-----|------|-----------|-----------|
| `inventory-service` | Spring Boot 3.2 + JPA + Security + Redis | 8081 | 8091 |
| `order-management` | Spring Boot 3.2 + multi-datasource + RabbitMQ | 8082 | 8092 |
| `analytics-service` | Spring Boot 3.2 + Elasticsearch + Mail | 8083 | 8093 |
| `tomcat-crm` | Apache Tomcat 10 — 2 WARs, JNDI, HTTPS | 8090 | — |
| `tomcat-legacy` | Apache Tomcat 10 (Java 11) — AJP, LDAP, persistent sessions | 9090 | — |
| `jws-payments` | Red Hat JWS 5 simulation — PCI TLS, vault, RPM detection | 7080 | — |

---

## Option A — Docker Compose (recommended for local testing)

**Requirements:** Docker Engine + Docker Compose v2

```bash
cd test-env

# Build and start all services
docker compose up -d --build

# Tail logs for a specific app
docker compose logs -f inventory-service

# Check all health endpoints
curl http://localhost:8081/inventory/api/v1/products/health
curl http://localhost:8082/orders/api/v2/orders/health
curl http://localhost:8083/analytics/api/v1/analytics/health
curl http://localhost:8090/reporting/
curl http://localhost:9090/portal/
curl http://localhost:7080/payments/

# Stop everything
docker compose down
```

First build takes 8–12 minutes (Maven compiles inside the containers). Subsequent starts are fast.

---

## Option B — Full VM Install (most realistic — closest to production)

**Requirements:** Ubuntu 22.04 or 24.04, `sudo` access, internet connectivity

```bash
# Copy setup-test-vm.sh to your VM, then:
chmod +x setup-test-vm.sh
sudo bash setup-test-vm.sh

# Check status
bash scripts/scan-test-vm.sh --status
# or
sudo bash setup-test-vm.sh --status

# Teardown (removes all apps and services)
sudo bash setup-test-vm.sh --teardown
```

**What the VM setup installs:**

| Component | Details |
|-----------|---------|
| OpenJDK 11 | For `tomcat-legacy` |
| OpenJDK 17 | For all Spring Boot apps, `tomcat-crm`, `jws-payments` |
| Apache Maven 3.9 | Builds all Spring Boot jars and WAR files |
| PostgreSQL 16 | Six test databases (inventory, orders, analytics, crm, payments, etc.) |
| Apache Tomcat 10.1.24 | Two Tomcat instances (`tomcat-crm`, `tomcat-legacy`) |
| Simulated JWS 5 layout | `/opt/rh/jws5/root/usr/share/tomcat` + RPM mock + sysconfig |
| TLS keystore | Self-signed cert at `/etc/ssl/test-apps/keystore.jks` |
| External config files | `/etc/testcorp/`, `/etc/legacy-portal/`, `/etc/sysconfig/jws5-tomcat` |
| 6 systemd units | Each app registered and enabled as a service |

Build time: ~12 minutes from a fresh Ubuntu image.

---

## Scanning the test environment

### Local scan (Docker Compose or local VM)

```bash
cd ../tool
source .venv/bin/activate

# Requires root to read /proc/<pid>/environ on Linux
sudo python main.py migrate \
  --namespace testmig \
  --image-repo quay.io/your-org \
  --output-dir ./output \
  --skip-deploy
```

### Remote scan (VM over SSH)

```bash
python main.py migrate \
  --host <VM_IP_ADDRESS> \
  --ssh-user ubuntu \
  --ssh-key ~/.ssh/id_rsa \
  --namespace testmig \
  --image-repo quay.io/your-org \
  --output-dir ./output \
  --skip-deploy
```

Or use the convenience script:

```bash
bash scripts/scan-test-vm.sh <VM_IP> ubuntu ~/.ssh/id_rsa
```

---

## Expected scanner warnings

The test environment deliberately includes configuration patterns that the scanner flags as migration issues:

| Warning code | Source |
|-------------|--------|
| `JNDI_DATASOURCE` | `tomcat-crm` context.xml — `jdbc/CrmDS`, `jdbc/ReportingDS` |
| `JNDI_DATASOURCE` | `jws-payments` context.xml — `jdbc/PaymentsDS` |
| `TLS_CERT_MIGRATION` | All apps — keystore at `/etc/ssl/test-apps/keystore.jks` |
| `MULTIPLE_WEBAPPS` | `tomcat-crm` — `crm.war` + `reporting.war` deployed together |
| `ABSOLUTE_FILE_PATH` | `tomcat-legacy` — context.xml params for upload/export dirs |
| `ABSOLUTE_FILE_PATH` | All WAR `web.xml` files — `crm.config.dir`, `report.output.dir`, etc. |
| `PERSISTENT_SESSIONS` | `tomcat-legacy` — `PersistentManager` + `FileStore` |
| `SECURITY_CONSTRAINT` | `crm.war` — FORM-based auth with `<security-constraint>` |
| `SECURITY_CONSTRAINT` | `payments.war` — `CONFIDENTIAL` transport guarantee |
| `KEYSTORE_FILE` | All Tomcat/JWS — detected by filesystem search |

Expected risk levels:

```
inventory-service   medium   (TLS keystore warning)
order-management    medium   (file path refs + external credentials)
analytics-service   medium   (Elasticsearch + mail passwords)
tomcat-crm          high     (JNDI datasources + multi-WAR + SSL + security realm)
tomcat-legacy       high     (AJP + LDAP realm + persistent sessions + absolute paths)
jws-payments        high     (PCI vault + dual SSL connectors + JWS-specific layout)
```

---

## File layout

```
test-env/
├── setup-test-vm.sh          Full VM install (Ubuntu, runs as root)
├── docker-compose.yml        Docker Compose alternative
│
├── docker/
│   ├── Dockerfile.springboot Generic Spring Boot image (used by compose)
│   ├── Dockerfile.tomcat-crm Tomcat CRM with JNDI + WAR apps + SSL
│   ├── Dockerfile.jws        JWS 5 simulation (/opt/rh layout + RPM mock)
│   └── postgres-init.sh      Creates all test databases
│
└── scripts/
    └── scan-test-vm.sh       Convenience scan wrapper
```
