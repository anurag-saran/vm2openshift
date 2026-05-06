# Troubleshooting

## Installation

### `lxml` fails to build on macOS
```bash
brew install libxml2 libxslt
pip install lxml --no-binary lxml
```

### `paramiko` SSH errors
```
AuthenticationException: Authentication failed
```
Ensure your SSH key is in the correct format. Try explicitly specifying it:
```bash
python main.py scan --host 10.0.1.50 --ssh-key ~/.ssh/id_rsa --ssh-user ec2-user
```

---

## Phase 1 — Scan

### No apps found on local machine
The scanner reads `/proc/<pid>/environ` which requires root on Linux:
```bash
sudo python main.py scan
```
Or scan over SSH instead — the remote shell runs with the SSH user's permissions.

### False negatives (app running but not detected)
The scanner classifies apps by process cmdline. If your app uses a custom launcher wrapper, add a heuristic in `scanner/vm_scanner.py → _classify_springboot()`.

Check what the scanner sees:
```bash
ps -eo pid,cmd | grep java
```

---

## Phase 2 — Extract

### `server.xml not found or not readable`
The scanner infers `CATALINA_BASE` from the process environment. If Tomcat was started with a custom script that doesn't set `CATALINA_HOME`, pass it via systemd `Environment=` or `setenv.sh`:
```bash
export CATALINA_HOME=/opt/my-tomcat
```

### YAML parse error in application.yml
The extractor uses `pyyaml` which is strict about tabs vs spaces. Validate your YAML:
```bash
python -c "import yaml; yaml.safe_load(open('application.yml'))"
```

### Properties from external config dir not found
The scanner checks `SPRING_CONFIG_LOCATION` from the process environment. Ensure it is set in the systemd unit or startup script:
```
Environment="SPRING_CONFIG_LOCATION=optional:file:/etc/myapp/"
```

---

## Phase 3 — Build

### Jinja2 `UndefinedError`
A template variable is missing from the manifest. Inspect the manifest:
```bash
python main.py show ./output/<app>/migration-manifest.yaml
```
The missing field will be `null`. Edit the YAML and re-run `build`.

### `basename` filter error on None artifact_path
If the tool cannot determine the JAR/WAR path (Spring Boot apps started without `-jar`), set it manually in the manifest:
```yaml
artifact_path: /opt/apps/my-app.jar
```

---

## Phase 4 — Deploy

### `Neither 'oc' nor 'kubectl' found in PATH`
```bash
# OpenShift CLI
curl -LO https://mirror.openshift.com/pub/openshift-v4/clients/ocp/latest/openshift-client-linux.tar.gz
tar -xzf openshift-client-linux.tar.gz && sudo mv oc /usr/local/bin/

# Log in
oc login --token=<token> --server=https://api.cluster.example.com:6443
```

### `imagePullBackOff` after deploy
The image hasn't been pushed yet. Run `bash output/<app>/build.sh` to build and push before deploying, or use `--skip-deploy` to stop after Phase 3 and push separately.

### Liveness probe failing
Check the actual health endpoint on the running container:
```bash
oc exec <pod-name> -- curl -sf http://localhost:8080/actuator/health
```
Update `health.liveness_path` in `migration-manifest.yaml` if the path differs, then re-run `build` and `deploy`.

### Config drift detected
Phase 4f compares the pod's env against the manifest. Common causes:
- A secret was not patched (still `REPLACE_ME`) → patch the Secret and restart the pod
- An env var was added to the Deployment manually → add it to the manifest and regenerate
- JVM flags differ → check `JAVA_TOOL_OPTIONS` in the Deployment vs `jvm_opts` in the manifest

---

## Test environment

### Docker Compose — port already in use
```bash
docker compose down
# Change host port mappings in test-env/docker-compose.yml if 8081/8082/etc. are taken
docker compose up -d --build
```

### Maven build fails inside container
Memory issue — Docker Desktop default is 2GB which may be insufficient for 6 concurrent Maven builds. Increase to 4GB+ in Docker Desktop → Settings → Resources.

Build one service at a time:
```bash
docker compose up -d postgres
docker compose up -d inventory-service
# etc.
```

### VM setup fails — `openjdk-17-jdk not found`
```bash
sudo apt-get update
sudo apt-get install -y openjdk-17-jdk
```
On RHEL/CentOS:
```bash
sudo dnf install java-17-openjdk-devel
```
Then update `JAVA_HOME_17` in `setup-test-vm.sh` to match your installation path.

### Tomcat fails to start — `Address already in use`
Check for port conflicts:
```bash
ss -tlnp | grep -E '(8090|9090|7080|8005|9005|7005)'
```
Stop the conflicting process or change the port in the relevant `server.xml`.
