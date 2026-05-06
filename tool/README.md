# tool — vm2openshift Migration Tool

Python CLI that migrates Tomcat, Spring Boot, and JWS applications from a VM to OpenShift.

---

## Install

```bash
cd tool
python -m venv .venv
source .venv/bin/activate     # Windows: .venv\Scripts\activate
pip install -r requirements.txt
python main.py --help
```

**Requirements:** Python 3.11+, `oc` or `kubectl` (Phase 4 only)

---

## Commands

### `migrate` — full pipeline

```bash
# Remote VM
python main.py migrate \
  --host 10.0.1.50 \
  --ssh-user ubuntu \
  --ssh-key ~/.ssh/id_rsa \
  --namespace my-project \
  --image-repo quay.io/your-org \
  --output-dir ./output

# Local machine (root required for /proc reads on Linux)
sudo python main.py migrate \
  --namespace my-project \
  --output-dir ./output \
  --skip-deploy           # stop before OpenShift deploy
```

### `scan` — Phase 1 only

```bash
python main.py scan \
  --host 10.0.1.50 --ssh-user ubuntu \
  --output-dir ./output
```

### `extract` — Phase 2 only

```bash
python main.py extract \
  --scan-results ./output/scan-results.json \
  --host 10.0.1.50 --ssh-user ubuntu \
  --namespace my-project
```

### `build` — Phase 3 only

```bash
python main.py build --output-dir ./output
# or a single app:
python main.py build --manifest ./output/my-app/migration-manifest.yaml
```

### `deploy` — Phase 4 only

```bash
# Dry run (no changes applied)
python main.py deploy --output-dir ./output --dry-run

# Real deploy
python main.py deploy \
  --output-dir ./output \
  --secret-file ./secrets.env \
  --rollout-timeout 300
```

### `show` — inspect a manifest

```bash
python main.py show ./output/my-app/migration-manifest.yaml
python main.py show ./output/my-app/migration-manifest.yaml --format json
```

---

## secrets.env format

```ini
# One KEY=VALUE per line. Lines starting with # are ignored.
datasource-primary-password=MyRealPassword!
SPRING_DATASOURCE_PASSWORD=MyRealPassword!
REDIS_PASSWORD=RedisSecure!
RABBITMQ_PASSWORD=MqPass!
```

Pass with `--secret-file secrets.env`. **Never commit this file.**

---

## Source layout

```
tool/
├── main.py                    CLI entry point (click)
├── requirements.txt
│
├── models/
│   └── app_manifest.py        AppManifest dataclass — flows through all phases
│
├── scanner/
│   └── vm_scanner.py          Detects Java processes locally or over SSH
│
├── extractor/
│   └── config_extractor.py    Parses server.xml / application.yml / env vars
│
├── generator/
│   └── artifact_generator.py  Jinja2 templates → Containerfile + K8s YAML
│
└── deployer/
    └── openshift_deployer.py  oc apply + rollout watch + smoke tests + drift check
```
