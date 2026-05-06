# Quickstart — End-to-End Walkthrough

This guide takes you from zero to a fully migrated OpenShift deployment in four steps.

---

## Step 1 — Set up the tool

```bash
git clone https://github.com/your-org/vm2openshift.git
cd vm2openshift/tool

python -m venv .venv
source .venv/bin/activate          # Windows: .venv\Scripts\activate

pip install -r requirements.txt

python main.py --help              # verify install
```

---

## Step 2 — Start the test environment

Choose **Docker Compose** (easiest) or **full VM** (most realistic).

### Option A — Docker Compose

```bash
cd ../test-env
docker compose up -d --build
```

First build takes ~10 minutes (Maven compiles inside containers). When done, six services are running:

```
http://localhost:8081/inventory/api/v1/products/health   ← inventory-service
http://localhost:8082/orders/api/v2/orders/health        ← order-management
http://localhost:8083/analytics/api/v1/analytics/health  ← analytics-service
http://localhost:8090/reporting/                         ← tomcat-crm
http://localhost:9090/portal/                            ← tomcat-legacy
http://localhost:7080/payments/                          ← jws-payments
```

### Option B — Full VM (Ubuntu 22.04 / 24.04)

```bash
# On the target VM (or a fresh cloud instance)
chmod +x test-env/setup-test-vm.sh
sudo bash test-env/setup-test-vm.sh

# Check all services are up
bash test-env/scripts/scan-test-vm.sh --status
```

This installs OpenJDK 11 + 17, Maven, PostgreSQL, builds all apps, and registers six systemd services. Takes ~12 minutes.

---

## Step 3 — Run the migration pipeline

### Against Docker Compose (local)

```bash
cd tool

# Phases 1–3 only (scan + extract + build, no OpenShift required)
python main.py migrate \
  --host localhost \
  --namespace my-project \
  --image-repo quay.io/your-org \
  --output-dir ./output \
  --skip-deploy

# Note: scanning /proc requires root on Linux.
# With Docker Compose, pass --ssh-* instead to avoid needing sudo.
```

### Against a remote VM over SSH

```bash
python main.py migrate \
  --host 10.0.1.50 \
  --ssh-user ubuntu \
  --ssh-key ~/.ssh/id_rsa \
  --namespace my-project \
  --image-repo quay.io/your-org \
  --output-dir ./output \
  --skip-deploy
```

### Or run phases individually

```bash
# Phase 1 — scan only
python main.py scan \
  --host 10.0.1.50 \
  --ssh-user ubuntu \
  --output-dir ./output

# Phase 2 — extract config (reads scan-results.json)
python main.py extract \
  --scan-results ./output/scan-results.json \
  --host 10.0.1.50 \
  --ssh-user ubuntu \
  --namespace my-project

# Phase 3 — generate artifacts
python main.py build --output-dir ./output

# Inspect a manifest
python main.py show ./output/inventory-service/migration-manifest.yaml
```

---

## Step 4 — Review and deploy to OpenShift

### Review the generated manifests

After Phase 3, each app has its own directory:

```
output/
├── inventory-service/
│   ├── migration-manifest.yaml   ← READ THIS FIRST — risk level + issues list
│   ├── Containerfile
│   ├── config/
│   └── k8s/
│       ├── secret.yaml           ← patch passwords before deploying
│       └── deployment.yaml
└── ...
```

Open each `migration-manifest.yaml` and check the `risk` and `issues` fields. Fix any `HIGH` or `BLOCKED` issues before proceeding.

### Patch secrets

Secrets are generated with `REPLACE_ME` placeholder values. Create a `secrets.env` file:

```ini
# secrets.env — never commit this file
datasource-primary-password=MyRealPassword!
SPRING_DATASOURCE_PASSWORD=MyRealPassword!
REDIS_PASSWORD=RedisSecure!
```

### Build and push the image

```bash
cd output/inventory-service
podman build -t quay.io/your-org/my-project/inventory-service:1.0.0 -f Containerfile .
podman push quay.io/your-org/my-project/inventory-service:1.0.0
```

Or use the generated helper:

```bash
bash build.sh
```

### Deploy to OpenShift

```bash
# Dry run first — validates manifests without applying
python main.py deploy \
  --output-dir ./output \
  --namespace my-project \
  --dry-run

# Real deploy with secret injection
python main.py deploy \
  --output-dir ./output \
  --namespace my-project \
  --secret-file ./secrets.env
```

Phase 4 will:
1. Pre-flight check (`oc whoami`, namespace, quota)
2. Seed secrets from `secrets.env`
3. Apply all manifests in dependency order
4. Watch the rollout (5-minute timeout)
5. Run smoke tests (liveness, readiness, external Route)
6. Check for config drift between the manifest and the running pod
7. Write `deploy-report.json`

---

## CLI Reference

```
python main.py --help

Commands:
  migrate   Full pipeline: scan → extract → build → deploy
  scan      Phase 1 — discover Java processes
  extract   Phase 2 — extract configuration
  build     Phase 3 — generate container artifacts
  deploy    Phase 4 — apply to OpenShift and validate
  show      Pretty-print a migration-manifest.yaml

Common flags (migrate / scan / extract):
  --host               Target VM hostname or IP [default: localhost]
  --ssh-port           SSH port [default: 22]
  --ssh-user           SSH username [default: root]
  --ssh-key            Path to SSH private key
  --ssh-password       SSH password (prefer --ssh-key)

Common flags (migrate / build / deploy):
  --namespace          OpenShift project name [default: apps]
  --image-repo         Container registry prefix
  --output-dir         Where to write artifacts [default: ./output]
  --dry-run            Validate without applying (Phase 4)
  --secret-file        KEY=VALUE file for secret injection
  --skip-deploy        Stop after Phase 3
  --rollout-timeout    Seconds to wait for rollout [default: 300]
```

---

## What to expect from the test environment

The test environment is designed to trigger every scanner warning type:

| Warning | Triggered by |
|---------|-------------|
| `JNDI_DATASOURCE` | `tomcat-crm`, `jws-payments` JNDI Resource elements |
| `TLS_CERT_MIGRATION` | All apps — keystores at `/etc/ssl/test-apps/` |
| `MULTIPLE_WEBAPPS` | `tomcat-crm` — `crm.war` + `reporting.war` |
| `ABSOLUTE_FILE_PATH` | `tomcat-legacy`, all WAR `web.xml` files |
| `PERSISTENT_SESSIONS` | `tomcat-legacy` — `PersistentManager` with `FileStore` |
| `SECURITY_CONSTRAINT` | `crm.war`, `payments.war` — `<security-constraint>` blocks |
| `KEYSTORE_FILE` | All Tomcat/JWS — detected by `find *.jks *.p12` |

Expected risk levels after scanning the test environment:

```
inventory-service   → medium  (TLS keystore warning)
order-management    → medium  (file path refs, external credentials)
analytics-service   → medium  (ES + mail credentials)
tomcat-crm          → high    (JNDI datasources + multi-WAR + SSL)
tomcat-legacy       → high    (AJP + persistent sessions + LDAP + abs paths)
jws-payments        → high    (PCI vault config + 2 SSL connectors)
```
