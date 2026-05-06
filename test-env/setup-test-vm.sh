#!/usr/bin/env bash
# =============================================================================
# setup-test-vm.sh
# Creates a realistic test VM with 6 Java app server instances:
#
#   Spring Boot apps:
#     • inventory-service   port 8081  JPA + Security + TLS + Redis/H2
#     • order-management    port 8082  Multi-datasource + RabbitMQ + File mounts
#     • analytics-service   port 8083  Elasticsearch + Mail + management port 8093
#
#   Tomcat instances:
#     • tomcat-crm          port 8090  JNDI datasources + SSL + multiple WARs
#     • tomcat-legacy       port 9090  AJP + security-realm + two WARs
#
#   JWS (Red Hat JBoss Web Server):
#     • jws-payments        port 7080  /opt/rh/jws5 layout + RPM simulation
#
# Usage:
#   sudo bash setup-test-vm.sh            # full install
#   sudo bash setup-test-vm.sh --build-only   # skip system deps (already installed)
#   sudo bash setup-test-vm.sh --status   # show running app status
#   sudo bash setup-test-vm.sh --teardown # stop and remove everything
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="/var/log/vm2openshift-setup.log"
APPS_BASE="/opt/test-apps"
JAVA_HOME_17="/usr/lib/jvm/java-17-openjdk-amd64"
JAVA_HOME_11="/usr/lib/jvm/java-11-openjdk-amd64"
TOMCAT_VERSION="10.1.24"
MAVEN_VERSION="3.9.6"

# Colours
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*" | tee -a "$LOG_FILE"; }
success() { echo -e "${GREEN}[OK]${NC}    $*" | tee -a "$LOG_FILE"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*" | tee -a "$LOG_FILE"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" | tee -a "$LOG_FILE"; exit 1; }
banner()  { echo -e "\n${BOLD}${CYAN}═══ $* ═══${NC}\n" | tee -a "$LOG_FILE"; }

# =============================================================================
# CLI args
# =============================================================================
BUILD_ONLY=false
STATUS=false
TEARDOWN=false
for arg in "$@"; do
  case "$arg" in
    --build-only) BUILD_ONLY=true ;;
    --status)     STATUS=true ;;
    --teardown)   TEARDOWN=true ;;
  esac
done

if [[ "$STATUS" == "true" ]]; then
  bash "${SCRIPT_DIR}/status.sh"
  exit 0
fi

if [[ "$TEARDOWN" == "true" ]]; then
  banner "Teardown"
  for svc in inventory-service order-management analytics-service \
             tomcat-crm tomcat-legacy jws-payments; do
    systemctl stop "$svc" 2>/dev/null || true
    systemctl disable "$svc" 2>/dev/null || true
    rm -f "/etc/systemd/system/${svc}.service"
  done
  systemctl daemon-reload
  rm -rf "$APPS_BASE"
  success "All test apps removed."
  exit 0
fi

[[ $EUID -ne 0 ]] && error "Run as root: sudo bash setup-test-vm.sh"

mkdir -p "$LOG_FILE" 2>/dev/null || true
touch "$LOG_FILE"

# =============================================================================
# 1. System prerequisites
# =============================================================================
install_prerequisites() {
  banner "Installing system prerequisites"

  apt-get update -qq

  # Java 11 and 17
  apt-get install -y -qq \
    openjdk-17-jdk openjdk-11-jdk \
    maven curl wget unzip git \
    postgresql postgresql-client \
    openssl ca-certificates \
    net-tools lsof \
    2>&1 | tee -a "$LOG_FILE"

  # Verify Java
  java_17=$("${JAVA_HOME_17}/bin/java" -version 2>&1 | head -1)
  java_11=$("${JAVA_HOME_11}/bin/java" -version 2>&1 | head -1)
  success "Java 17: $java_17"
  success "Java 11: $java_11"

  # Set up a test PostgreSQL database
  info "Configuring PostgreSQL for test databases"
  systemctl start postgresql
  sudo -u postgres psql -c "CREATE USER testapp WITH PASSWORD 'testpass123';" 2>/dev/null || true
  sudo -u postgres psql -c "CREATE DATABASE inventory    OWNER testapp;" 2>/dev/null || true
  sudo -u postgres psql -c "CREATE DATABASE orders       OWNER testapp;" 2>/dev/null || true
  sudo -u postgres psql -c "CREATE DATABASE orders_replica OWNER testapp;" 2>/dev/null || true
  sudo -u postgres psql -c "CREATE DATABASE analytics    OWNER testapp;" 2>/dev/null || true
  sudo -u postgres psql -c "CREATE DATABASE crm          OWNER testapp;" 2>/dev/null || true
  sudo -u postgres psql -c "CREATE DATABASE payments     OWNER testapp;" 2>/dev/null || true
  success "PostgreSQL databases created"

  # Generate a shared TLS keystore for tests
  info "Generating TLS keystores"
  mkdir -p /etc/ssl/test-apps
  keytool -genkeypair -alias server -keyalg RSA -keysize 2048 \
    -keystore /etc/ssl/test-apps/keystore.jks \
    -storepass keystorePass123 -keypass keystorePass123 -validity 3650 \
    -dname "CN=localhost, OU=Engineering, O=TestCorp, L=Boston, ST=MA, C=US" \
    2>/dev/null
  # Export PEM for Tomcat SSL
  keytool -export -alias server -keystore /etc/ssl/test-apps/keystore.jks \
    -storepass keystorePass123 -file /etc/ssl/test-apps/server.crt \
    -rfc 2>/dev/null
  chmod 644 /etc/ssl/test-apps/keystore.jks /etc/ssl/test-apps/server.crt
  success "TLS keystores generated at /etc/ssl/test-apps/"

  mkdir -p "$APPS_BASE"
  success "Prerequisites installed"
}

# =============================================================================
# 2. Download and configure Apache Tomcat
# =============================================================================
install_tomcat_base() {
  local TOMCAT_DIR="$APPS_BASE/tomcat-base"
  if [[ -d "$TOMCAT_DIR" ]]; then
    info "Tomcat base already downloaded"
    return
  fi

  banner "Downloading Apache Tomcat ${TOMCAT_VERSION}"
  local major="${TOMCAT_VERSION%%.*}"
  local url="https://downloads.apache.org/tomcat/tomcat-${major}/v${TOMCAT_VERSION}/bin/apache-tomcat-${TOMCAT_VERSION}.tar.gz"

  # Try primary, fall back to archive
  wget -q "$url" -O /tmp/tomcat.tar.gz 2>/dev/null || \
  wget -q "https://archive.apache.org/dist/tomcat/tomcat-${major}/v${TOMCAT_VERSION}/bin/apache-tomcat-${TOMCAT_VERSION}.tar.gz" \
    -O /tmp/tomcat.tar.gz

  mkdir -p "$TOMCAT_DIR"
  tar -xzf /tmp/tomcat.tar.gz -C "$TOMCAT_DIR" --strip-components=1
  rm /tmp/tomcat.tar.gz
  success "Tomcat ${TOMCAT_VERSION} installed at $TOMCAT_DIR"
}

# =============================================================================
# 3. Build Spring Boot applications
# =============================================================================
build_spring_boot_apps() {
  banner "Building Spring Boot applications"

  local SB_APPS=("inventory-service" "order-management" "analytics-service")
  for app in "${SB_APPS[@]}"; do
    build_spring_app "$app"
  done
}

build_spring_app() {
  local APP_NAME="$1"
  local APP_DIR="$APPS_BASE/spring-apps/${APP_NAME}"

  if [[ -f "${APP_DIR}/target/${APP_NAME}.jar" ]]; then
    info "  ${APP_NAME} already built, skipping"
    return
  fi

  info "Building ${APP_NAME}..."
  mkdir -p "${APP_DIR}/src/main/java/com/testcorp/${APP_NAME//-/}/config"
  mkdir -p "${APP_DIR}/src/main/java/com/testcorp/${APP_NAME//-/}/model"
  mkdir -p "${APP_DIR}/src/main/java/com/testcorp/${APP_NAME//-/}/controller"
  mkdir -p "${APP_DIR}/src/main/resources/db/migration"

  # Generate pom.xml, source files and config files
  "generate_${APP_NAME//-/_}_files" "$APP_DIR"

  # Build
  cd "$APP_DIR"
  mvn -q package -DskipTests -Dmaven.compiler.source=17 \
    -Dmaven.compiler.target=17 2>&1 | tee -a "$LOG_FILE"

  # Rename jar for clarity
  mv target/*.jar "target/${APP_NAME}.jar" 2>/dev/null || true
  cd - > /dev/null
  success "  ✓ ${APP_NAME} built"
}

# =============================================================================
# 4. Create WAR projects for Tomcat
# =============================================================================
build_war_apps() {
  banner "Building WAR applications for Tomcat"
  build_crm_war
  build_reporting_war
  build_legacy_portal_war
  build_payments_war
}

# =============================================================================
# 5. Set up Tomcat CRM instance
# =============================================================================
setup_tomcat_crm() {
  banner "Setting up Tomcat CRM instance (port 8090)"
  local INST="$APPS_BASE/tomcat-instances/tomcat-crm"

  cp -r "$APPS_BASE/tomcat-base" "$INST"
  mkdir -p "${INST}/conf/ssl" "${INST}/logs" "${INST}/temp" "${INST}/work"

  # Copy WAR files
  cp "$APPS_BASE/war-apps/crm.war"       "${INST}/webapps/" 2>/dev/null || true
  cp "$APPS_BASE/war-apps/reporting.war" "${INST}/webapps/" 2>/dev/null || true
  # Remove default ROOT to avoid port conflict
  rm -rf "${INST}/webapps/ROOT" "${INST}/webapps/docs" \
         "${INST}/webapps/examples" "${INST}/webapps/host-manager" 2>/dev/null || true

  # server.xml — two connectors (HTTP + HTTPS), thread executor, AJP disabled
  cat > "${INST}/conf/server.xml" << 'SERVERXML'
<?xml version="1.0" encoding="UTF-8"?>
<Server port="8005" shutdown="SHUTDOWN">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener"/>
  <Listener className="org.apache.catalina.core.AprLifecycleListener" SSLEngine="on"/>
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener"/>
  <Listener className="org.apache.catalina.mbeans.GlobalResourcesLifecycleListener"/>
  <Listener className="org.apache.catalina.core.ThreadLocalLeakPreventionListener"/>

  <GlobalNamingResources>
    <Resource name="UserDatabase" auth="Container"
              type="org.apache.catalina.UserDatabase"
              description="User database that can be updated and saved"
              factory="org.apache.catalina.users.MemoryUserDatabaseFactory"
              pathname="conf/tomcat-users.xml"/>

    <!-- Primary CRM datasource (JNDI) -->
    <Resource name="jdbc/CrmDS"
              auth="Container"
              type="javax.sql.DataSource"
              factory="org.apache.tomcat.jdbc.pool.DataSourceFactory"
              driverClassName="org.postgresql.Driver"
              url="jdbc:postgresql://localhost:5432/crm"
              username="testapp"
              password="testpass123"
              maxTotal="30"
              maxIdle="10"
              minIdle="5"
              maxWaitMillis="10000"
              validationQuery="SELECT 1"
              testOnBorrow="true"
              removeAbandoned="true"
              removeAbandonedTimeout="60"
              logAbandoned="true"/>

    <!-- Reporting read-replica datasource (JNDI) -->
    <Resource name="jdbc/ReportingDS"
              auth="Container"
              type="javax.sql.DataSource"
              factory="org.apache.tomcat.jdbc.pool.DataSourceFactory"
              driverClassName="org.postgresql.Driver"
              url="jdbc:postgresql://db-replica.internal:5432/crm"
              username="reportuser"
              password="reportpass456"
              maxTotal="10"
              maxIdle="3"
              validationQuery="SELECT 1"/>
  </GlobalNamingResources>

  <Service name="Catalina">
    <!-- Thread Executor with named pool -->
    <Executor name="tomcatThreadPool"
              namePrefix="catalina-exec-"
              maxThreads="300"
              minSpareThreads="25"
              maxIdleTime="60000"/>

    <!-- HTTP/1.1 connector -->
    <Connector port="8090"
               protocol="HTTP/1.1"
               executor="tomcatThreadPool"
               connectionTimeout="20000"
               redirectPort="8443"
               maxHttpHeaderSize="65536"
               compression="on"
               compressionMinSize="2048"
               compressableMimeType="text/html,text/xml,text/plain,application/json"
               URIEncoding="UTF-8"
               server="Apache"/>

    <!-- HTTPS connector with keystore -->
    <Connector port="8443"
               protocol="org.apache.coyote.http11.Http11NioProtocol"
               maxThreads="200"
               SSLEnabled="true"
               scheme="https"
               secure="true">
      <SSLHostConfig>
        <Certificate certificateKeystoreFile="/etc/ssl/test-apps/keystore.jks"
                     certificateKeystorePassword="keystorePass123"
                     certificateKeyAlias="server"
                     type="RSA"/>
      </SSLHostConfig>
    </Connector>

    <Engine name="Catalina" defaultHost="localhost">
      <Realm className="org.apache.catalina.realm.LockOutRealm">
        <Realm className="org.apache.catalina.realm.UserDatabaseRealm"
               resourceName="UserDatabase"/>
      </Realm>

      <Host name="localhost" appBase="webapps"
            unpackWARs="true" autoDeploy="true">
        <Valve className="org.apache.catalina.valves.AccessLogValve"
               directory="logs"
               prefix="localhost_access_log"
               suffix=".txt"
               pattern="%h %l %u %t &quot;%r&quot; %s %b %D"/>
      </Host>
    </Engine>
  </Service>
</Server>
SERVERXML

  # context.xml — JNDI resource links + session config
  cat > "${INST}/conf/context.xml" << 'CONTEXTXML'
<?xml version="1.0" encoding="UTF-8"?>
<Context>
  <!-- Disable session persistence across restarts -->
  <Manager className="org.apache.catalina.session.StandardManager"
           maxInactiveInterval="1800"
           pathname=""/>

  <!-- Resource links to global JNDI -->
  <ResourceLink name="jdbc/CrmDS"
                global="jdbc/CrmDS"
                type="javax.sql.DataSource"/>
  <ResourceLink name="jdbc/ReportingDS"
                global="jdbc/ReportingDS"
                type="javax.sql.DataSource"/>

  <!-- Cache filter -->
  <CacheLoader/>

  <!-- Security: disable JAR scanning for performance -->
  <JarScanner scanManifest="false">
    <JarScanFilter defaultPluggabilityScan="false"
                   defaultTldScan="false"/>
  </JarScanner>
</Context>
CONTEXTXML

  # tomcat-users.xml — admin user for manager app
  cat > "${INST}/conf/tomcat-users.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<tomcat-users xmlns="http://tomcat.apache.org/xml"
              xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
              xsi:schemaLocation="http://tomcat.apache.org/xml tomcat-users.xsd"
              version="1.0">
  <role rolename="manager-gui"/>
  <role rolename="manager-script"/>
  <role rolename="admin-gui"/>
  <role rolename="crm-user"/>
  <role rolename="crm-admin"/>
  <user username="admin"    password="Admin#2024!" roles="manager-gui,admin-gui"/>
  <user username="deployer" password="Deploy#789"  roles="manager-script"/>
  <user username="crmadmin" password="CrmAdmin!55" roles="crm-admin,crm-user"/>
</tomcat-users>
EOF

  # setenv.sh — complex JVM tuning
  cat > "${INST}/bin/setenv.sh" << 'EOF'
#!/bin/bash
# Tomcat CRM instance — JVM tuning and system properties

export CATALINA_OPTS="\
  -Xms1g \
  -Xmx2g \
  -XX:MetaspaceSize=256m \
  -XX:MaxMetaspaceSize=512m \
  -XX:+UseG1GC \
  -XX:G1HeapRegionSize=16m \
  -XX:MaxGCPauseMillis=200 \
  -XX:+UseStringDeduplication \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/tomcat-crm/heap.hprof \
  -Xlog:gc*:file=/var/log/tomcat-crm/gc.log:time,uptime:filecount=5,filesize=20m \
  -Djava.security.egd=file:/dev/./urandom \
  -Dfile.encoding=UTF-8 \
  -Dapp.environment=production \
  -Dapp.region=us-east-1 \
  -Dapp.feature.new-ui=true \
  -Dcrm.integration.endpoint=https://erp.internal:8443/api \
  -Dcrm.session.timeout=1800 \
  -Dlog4j2.formatMsgNoLookups=true \
  -Dnetworkaddress.cache.ttl=30 \
  -Dnetworkaddress.cache.negative.ttl=10"

export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64

# External config directory
export CATALINA_HOME=/opt/test-apps/tomcat-instances/tomcat-crm

# Additional classpath for JDBC drivers
export CLASSPATH="${CATALINA_HOME}/lib/postgresql.jar:${CLASSPATH:-}"
EOF
  chmod +x "${INST}/bin/setenv.sh"

  # log4j2.xml for CRM
  mkdir -p "${INST}/conf/logging"
  cat > "${INST}/conf/logging/log4j2.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Configuration status="WARN">
  <Properties>
    <Property name="LOG_DIR">/var/log/tomcat-crm</Property>
    <Property name="PATTERN">%d{yyyy-MM-dd HH:mm:ss.SSS} [%t] %-5level %logger{36} - %msg%n</Property>
  </Properties>
  <Appenders>
    <Console name="Console" target="SYSTEM_OUT">
      <PatternLayout pattern="${PATTERN}"/>
    </Console>
    <RollingFile name="AppLog" fileName="${LOG_DIR}/crm-app.log"
                 filePattern="${LOG_DIR}/crm-app-%d{yyyy-MM-dd}-%i.log.gz">
      <PatternLayout pattern="${PATTERN}"/>
      <Policies>
        <TimeBasedTriggeringPolicy/>
        <SizeBasedTriggeringPolicy size="50MB"/>
      </Policies>
      <DefaultRolloverStrategy max="30"/>
    </RollingFile>
  </Appenders>
  <Loggers>
    <Logger name="com.testcorp.crm" level="DEBUG" additivity="false">
      <AppenderRef ref="AppLog"/>
    </Logger>
    <Root level="INFO">
      <AppenderRef ref="Console"/>
      <AppenderRef ref="AppLog"/>
    </Root>
  </Loggers>
</Configuration>
EOF

  # Download PostgreSQL JDBC driver
  download_postgres_jdbc "${INST}/lib"

  mkdir -p /var/log/tomcat-crm
  chown -R www-data:www-data "${INST}" /var/log/tomcat-crm 2>/dev/null || \
    chown -R nobody:nogroup "${INST}" /var/log/tomcat-crm 2>/dev/null || true

  success "Tomcat CRM configured at ${INST}"
}

# =============================================================================
# 6. Set up Tomcat Legacy instance
# =============================================================================
setup_tomcat_legacy() {
  banner "Setting up Tomcat Legacy instance (port 9090)"
  local INST="$APPS_BASE/tomcat-instances/tomcat-legacy"

  cp -r "$APPS_BASE/tomcat-base" "$INST"
  mkdir -p "${INST}/logs" "${INST}/temp" "${INST}/work"

  cp "$APPS_BASE/war-apps/legacy-portal.war" "${INST}/webapps/" 2>/dev/null || true
  cp "$APPS_BASE/war-apps/reporting.war"      "${INST}/webapps/" 2>/dev/null || true
  rm -rf "${INST}/webapps/ROOT" "${INST}/webapps/docs" \
         "${INST}/webapps/examples" "${INST}/webapps/host-manager" 2>/dev/null || true

  cat > "${INST}/conf/server.xml" << 'SERVERXML'
<?xml version="1.0" encoding="UTF-8"?>
<Server port="9005" shutdown="SHUTDOWN">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener"/>
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener"/>

  <GlobalNamingResources>
    <Resource name="UserDatabase" auth="Container"
              type="org.apache.catalina.UserDatabase"
              factory="org.apache.catalina.users.MemoryUserDatabaseFactory"
              pathname="conf/tomcat-users.xml"/>

    <!-- Legacy portal datasource -->
    <Resource name="jdbc/LegacyPortalDS"
              auth="Container"
              type="javax.sql.DataSource"
              driverClassName="org.postgresql.Driver"
              url="jdbc:postgresql://legacy-db.internal:5432/portal"
              username="portaluser"
              password="PortalPass!99"
              maxTotal="25"
              maxIdle="8"
              validationQuery="SELECT 1"
              timeBetweenEvictionRunsMillis="30000"/>

    <!-- LDAP realm config for legacy auth -->
    <Resource name="ldap/LegacyRealm"
              auth="Container"
              type="com.sun.jndi.ldap.LdapCtxFactory"
              connectionURL="ldap://ldap.internal:389"
              connectionName="cn=admin,dc=internal,dc=com"
              connectionPassword="LdapAdmin!2024"/>
  </GlobalNamingResources>

  <Service name="Catalina">
    <!-- Legacy HTTP connector — intentionally old protocol settings -->
    <Connector port="9090"
               protocol="HTTP/1.1"
               connectionTimeout="30000"
               redirectPort="9443"
               maxThreads="150"
               acceptCount="100"
               enableLookups="false"
               URIEncoding="ISO-8859-1"
               server="Apache Tomcat"/>

    <!-- AJP connector for legacy Apache httpd frontend -->
    <Connector port="9009"
               protocol="AJP/1.3"
               redirectPort="9443"
               secretRequired="false"
               maxThreads="100"
               address="0.0.0.0"/>

    <Engine name="Catalina" defaultHost="localhost" jvmRoute="worker1">
      <!-- Legacy LDAP realm -->
      <Realm className="org.apache.catalina.realm.JNDIRealm"
             connectionURL="ldap://ldap.internal:389"
             userPattern="uid={0},ou=people,dc=internal,dc=com"
             roleBase="ou=groups,dc=internal,dc=com"
             roleName="cn"
             roleSearch="(uniqueMember={0})"/>

      <Host name="localhost" appBase="webapps"
            unpackWARs="true" autoDeploy="false">
        <Context path="/portal"    docBase="legacy-portal" reloadable="false"/>
        <Context path="/reporting" docBase="reporting"     reloadable="false"/>
        <Valve className="org.apache.catalina.valves.AccessLogValve"
               directory="logs" prefix="access_log" suffix=".txt"
               pattern="%h %l %u %t &quot;%r&quot; %s %b"/>
        <Valve className="org.apache.catalina.valves.RemoteIpValve"
               remoteIpHeader="x-forwarded-for"
               protocolHeader="x-forwarded-proto"/>
      </Host>
    </Engine>
  </Service>
</Server>
SERVERXML

  cat > "${INST}/conf/context.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Context>
  <ResourceLink name="jdbc/LegacyPortalDS"
                global="jdbc/LegacyPortalDS"
                type="javax.sql.DataSource"/>

  <!-- Shared file upload directory — flagged by scanner as filesystem ref -->
  <Parameter name="upload.dir"     value="/var/data/portal-uploads"/>
  <Parameter name="export.dir"     value="/var/data/portal-exports"/>
  <Parameter name="template.path"  value="/opt/portal/templates"/>
  <Parameter name="report.output"  value="/var/reports/legacy"/>

  <!-- Persistent session store — scanner should flag this -->
  <Manager className="org.apache.catalina.session.PersistentManager"
           maxIdleSwap="5" minIdleSwap="3">
    <Store className="org.apache.catalina.session.FileStore"
           directory="/var/data/portal-sessions"/>
  </Manager>
</Context>
EOF

  cat > "${INST}/bin/setenv.sh" << 'EOF'
#!/bin/bash
# Tomcat Legacy — conservative JVM settings (Java 11 era)
export JAVA_HOME=/usr/lib/jvm/java-11-openjdk-amd64

export CATALINA_OPTS="\
  -Xms512m \
  -Xmx1g \
  -XX:MetaspaceSize=128m \
  -XX:MaxMetaspaceSize=256m \
  -XX:+UseConcMarkSweepGC \
  -XX:CMSInitiatingOccupancyFraction=75 \
  -XX:+UseCMSInitiatingOccupancyOnly \
  -Xss512k \
  -Djava.security.egd=file:/dev/./urandom \
  -Dfile.encoding=UTF-8 \
  -Dapp.environment=production \
  -Dportal.config.dir=/etc/legacy-portal \
  -Dportal.data.dir=/var/data/portal \
  -Dportal.ldap.url=ldap://ldap.internal:389 \
  -Dportal.ldap.basedn=dc=internal,dc=com \
  -Dportal.session.timeout=3600 \
  -Dcom.sun.jndi.ldap.connect.pool=true \
  -Djava.naming.factory.initial=com.sun.jndi.ldap.LdapCtxFactory"

export JAVA_OPTS="${CATALINA_OPTS}"
EOF
  chmod +x "${INST}/bin/setenv.sh"

  # Simulate legacy config directory
  mkdir -p /etc/legacy-portal /var/data/portal/uploads \
           /var/data/portal/exports /var/reports/legacy

  cat > /etc/legacy-portal/app.properties << 'EOF'
# Legacy Portal Configuration
portal.name=Legacy Enterprise Portal
portal.version=3.7.2
portal.baseUrl=https://portal.internal

# Database (legacy JNDI)
db.jndi.name=jdbc/LegacyPortalDS
db.dialect=org.hibernate.dialect.PostgreSQLDialect
db.hbm2ddl=validate
db.show_sql=false

# Legacy LDAP auth
ldap.enabled=true
ldap.url=ldap://ldap.internal:389
ldap.baseDN=dc=internal,dc=com
ldap.userDN=ou=people,dc=internal,dc=com
ldap.groupDN=ou=groups,dc=internal,dc=com
ldap.bindUser=cn=admin,dc=internal,dc=com
ldap.bindPassword=LdapAdmin!2024

# File paths — scanner should detect these
upload.maxSize=50MB
upload.dir=/var/data/portal-uploads
export.outputDir=/var/data/portal-exports
report.templateDir=/opt/portal/templates
report.outputDir=/var/reports/legacy

# Session
session.timeout=3600
session.persistenceEnabled=true
session.storeDir=/var/data/portal-sessions

# Mail
mail.host=smtp.internal
mail.port=587
mail.username=portal-noreply@internal.com
mail.password=MailPass!2024
mail.tls=true

# Integrations
erp.endpoint=https://erp.internal:443/soap/PortalService
erp.timeout=30000
erp.keystoreFile=/etc/ssl/test-apps/keystore.jks
erp.keystorePassword=keystorePass123
EOF

  download_postgres_jdbc "${INST}/lib"
  mkdir -p /var/log/tomcat-legacy
  success "Tomcat Legacy configured at ${INST}"
}

# =============================================================================
# 7. Set up JWS (Red Hat JBoss Web Server) simulated instance
# =============================================================================
setup_jws() {
  banner "Setting up JWS (Red Hat JBoss Web Server) instance (port 7080)"
  local JWS_HOME="/opt/rh/jws5/root/usr/share/tomcat"
  local INST="$APPS_BASE/tomcat-instances/jws-payments"

  # Simulate JWS directory layout (matches what scanner looks for)
  mkdir -p "$JWS_HOME"
  mkdir -p "/opt/rh/jws5/root/etc/tomcat"
  mkdir -p "${INST}/conf" "${INST}/webapps" "${INST}/logs" "${INST}/work"

  cp -r "$APPS_BASE/tomcat-base/." "$INST/"
  cp "$APPS_BASE/war-apps/payments.war" "${INST}/webapps/" 2>/dev/null || true
  rm -rf "${INST}/webapps/ROOT" "${INST}/webapps/docs" \
         "${INST}/webapps/examples" "${INST}/webapps/host-manager" 2>/dev/null || true

  # Symlink so CATALINA_HOME points through JWS path
  ln -sf "$INST" "$JWS_HOME/catalina_home" 2>/dev/null || true

  # Simulate RPM database entry (JWS-style)
  mkdir -p /var/lib/rpm-test
  echo "jws5-tomcat-9.0.70-1.redhat.jws5.el8.noarch" \
    > /var/lib/rpm-test/jws-packages.txt

  # Create a fake rpm wrapper that returns JWS packages
  cat > /usr/local/bin/rpm-jws-mock << 'EOF'
#!/bin/bash
# Mock rpm output for JWS detection testing
if [[ "$*" == *"-qa"* ]]; then
  echo "jws5-tomcat-9.0.70-1.redhat.jws5.el8.noarch"
  echo "jws5-tomcat-native-1.2.31-1.redhat.jws5.el8.x86_64"
  echo "jws5-tomcat-vault-1.1.8-2.redhat.jws5.el8.noarch"
fi
EOF
  chmod +x /usr/local/bin/rpm-jws-mock

  cat > "${INST}/conf/server.xml" << 'SERVERXML'
<?xml version="1.0" encoding="UTF-8"?>
<!--
  JBoss Web Server 5.x — Payment Processing Service
  Managed by Red Hat JWS 5.5.1 (Tomcat 9.0.70 base)
-->
<Server port="7005" shutdown="SHUTDOWN">
  <Listener className="org.apache.catalina.startup.VersionLoggerListener"/>
  <Listener className="org.apache.catalina.core.AprLifecycleListener" SSLEngine="on"/>
  <Listener className="org.apache.catalina.core.JreMemoryLeakPreventionListener"/>

  <GlobalNamingResources>
    <Resource name="UserDatabase" auth="Container"
              type="org.apache.catalina.UserDatabase"
              factory="org.apache.catalina.users.MemoryUserDatabaseFactory"
              pathname="conf/tomcat-users.xml"/>

    <!-- Primary payment datasource (PCI-DSS compliant pool) -->
    <Resource name="jdbc/PaymentsDS"
              auth="Container"
              type="javax.sql.DataSource"
              factory="org.apache.tomcat.jdbc.pool.DataSourceFactory"
              driverClassName="org.postgresql.Driver"
              url="jdbc:postgresql://payments-db.internal:5432/payments?ssl=true&amp;sslmode=require"
              username="payapp"
              password="PayDb!Secure2024"
              maxTotal="50"
              maxIdle="15"
              minIdle="10"
              maxWaitMillis="5000"
              validationQuery="SELECT 1"
              testOnBorrow="true"
              testWhileIdle="true"
              timeBetweenEvictionRunsMillis="30000"
              numTestsPerEvictionRun="3"
              removeAbandoned="true"
              removeAbandonedTimeout="30"
              logAbandoned="true"
              jdbcInterceptors="org.apache.tomcat.jdbc.pool.interceptor.ConnectionState;org.apache.tomcat.jdbc.pool.interceptor.StatementFinalizer"/>

    <!-- Vault-encrypted credential store (JWS vault integration) -->
    <Resource name="vault/PaymentVault"
              auth="Container"
              type="org.picketbox.datasource.security.SecureIdentityLoginModule"
              vaultDir="/etc/vault/jws-vault"
              vaultAlias="payment-keys"
              keystoreURL="/etc/ssl/test-apps/keystore.jks"
              keystorePassword="keystorePass123"/>
  </GlobalNamingResources>

  <Service name="Catalina">
    <Executor name="httpThreadPool"
              namePrefix="http-exec-"
              maxThreads="400"
              minSpareThreads="50"
              maxIdleTime="60000"
              prestartminSpareThreads="true"/>

    <!-- HTTP connector — all payment traffic redirected to HTTPS -->
    <Connector port="7080"
               protocol="org.apache.coyote.http11.Http11NioProtocol"
               executor="httpThreadPool"
               connectionTimeout="10000"
               redirectPort="7443"
               maxHttpHeaderSize="16384"
               URIEncoding="UTF-8"
               server=""/>

    <!-- HTTPS — PCI-DSS TLS 1.2+ only -->
    <Connector port="7443"
               protocol="org.apache.coyote.http11.Http11NioProtocol"
               executor="httpThreadPool"
               maxThreads="400"
               SSLEnabled="true"
               scheme="https" secure="true">
      <SSLHostConfig sslProtocol="TLS"
                     protocols="TLSv1.2+TLSv1.3"
                     ciphers="TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256:ECDHE-RSA-AES256-GCM-SHA384"
                     honorCipherOrder="true">
        <Certificate certificateKeystoreFile="/etc/ssl/test-apps/keystore.jks"
                     certificateKeystorePassword="keystorePass123"
                     certificateKeyAlias="server"
                     type="RSA"/>
      </SSLHostConfig>
    </Connector>

    <Engine name="Catalina" defaultHost="localhost">
      <Host name="localhost" appBase="webapps" unpackWARs="true" autoDeploy="false">
        <Context path="/payments" docBase="payments" reloadable="false"
                 sessionCookieName="PAYMENTSID"
                 sessionCookieHttpOnly="true"
                 sessionCookieSecure="true"/>
        <Valve className="org.apache.catalina.valves.AccessLogValve"
               directory="logs" prefix="payments_access" suffix=".log"
               pattern="%h %l %u %t &quot;%r&quot; %s %b %D %{X-Request-ID}i"
               rotatable="true"/>
        <Valve className="org.apache.catalina.valves.ErrorReportValve"
               showReport="false" showServerInfo="false"/>
      </Host>
    </Engine>
  </Service>
</Server>
SERVERXML

  cat > "${INST}/conf/context.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Context>
  <!-- PCI-DSS: No session persistence on disk -->
  <Manager className="org.apache.catalina.session.StandardManager"
           maxInactiveInterval="900"
           pathname=""/>

  <ResourceLink name="jdbc/PaymentsDS"
                global="jdbc/PaymentsDS"
                type="javax.sql.DataSource"/>

  <!-- Vault reference for payment keys -->
  <Environment name="payments.vault.path"
               value="/etc/vault/jws-vault"
               type="java.lang.String" override="false"/>
  <Environment name="payments.encryption.keyAlias"
               value="payment-aes-key"
               type="java.lang.String" override="false"/>

  <!-- PCI: disable TRACE method, enforce HTTPS -->
  <Parameter name="org.apache.tomcat.util.http.Parameters.MAX_COUNT" value="1000"/>
</Context>
EOF

  # sysconfig-style env file (JWS uses /etc/sysconfig/jws5-tomcat)
  mkdir -p /etc/sysconfig
  cat > /etc/sysconfig/jws5-tomcat << 'EOF'
# JBoss Web Server 5 — Payment service tuning
# Managed by: Red Hat JWS 5.5.1

CATALINA_HOME=/opt/test-apps/tomcat-instances/jws-payments
CATALINA_BASE=/opt/test-apps/tomcat-instances/jws-payments

JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64

# PCI-DSS compliant JVM flags
CATALINA_OPTS="\
  -Xms2g \
  -Xmx4g \
  -XX:MetaspaceSize=512m \
  -XX:MaxMetaspaceSize=1g \
  -XX:+UseG1GC \
  -XX:G1HeapRegionSize=32m \
  -XX:MaxGCPauseMillis=100 \
  -XX:+ParallelRefProcEnabled \
  -XX:+DisableExplicitGC \
  -XX:+UseStringDeduplication \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/jws-payments/heap.hprof \
  -Xlog:gc*:file=/var/log/jws-payments/gc.log:time,uptime:filecount=10,filesize=50m \
  -Djava.security.egd=file:/dev/./urandom \
  -Dfile.encoding=UTF-8 \
  -Djava.security.manager \
  -Djava.security.policy=/opt/test-apps/tomcat-instances/jws-payments/conf/catalina.policy \
  -Dapp.environment=production \
  -Dpayments.pci.mode=strict \
  -Dpayments.fraud.service=https://fraud.internal:8443/api/v2 \
  -Dpayments.gateway.url=https://gateway.payments.internal/v3 \
  -Dpayments.vault.dir=/etc/vault/jws-vault \
  -Dpayments.keystore=/etc/ssl/test-apps/keystore.jks \
  -Dpayments.keystore.password=keystorePass123 \
  -Dnetworkaddress.cache.ttl=30"

# JWS-specific flags
JWS_HOME=/opt/rh/jws5/root/usr/share/tomcat
JBOSS_PIDFILE=/var/run/jws5-tomcat.pid
EOF

  mkdir -p /var/log/jws-payments /etc/vault/jws-vault
  download_postgres_jdbc "${INST}/lib"
  success "JWS instance configured at ${INST}"
}

# =============================================================================
# 8. Helper: download PostgreSQL JDBC driver
# =============================================================================
download_postgres_jdbc() {
  local LIB_DIR="$1"
  mkdir -p "$LIB_DIR"
  local JAR="${LIB_DIR}/postgresql.jar"
  if [[ ! -f "$JAR" ]]; then
    local PG_VER="42.7.3"
    wget -q "https://jdbc.postgresql.org/download/postgresql-${PG_VER}.jar" \
      -O "$JAR" 2>/dev/null || \
    curl -fsSL "https://repo1.maven.org/maven2/org/postgresql/postgresql/${PG_VER}/postgresql-${PG_VER}.jar" \
      -o "$JAR" 2>/dev/null || \
    warn "Could not download PostgreSQL JDBC driver to ${LIB_DIR}"
  fi
}

# =============================================================================
# 9. Generate Spring Boot source files
# =============================================================================

generate_inventory_service_files() {
  local APP_DIR="$1"
  local PKG="com/testcorp/inventoryservice"

  cat > "${APP_DIR}/pom.xml" << 'POMEOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <parent>
    <groupId>org.springframework.boot</groupId>
    <artifactId>spring-boot-starter-parent</artifactId>
    <version>3.2.3</version>
    <relativePath/>
  </parent>
  <groupId>com.testcorp</groupId>
  <artifactId>inventory-service</artifactId>
  <version>2.4.1</version>
  <name>Inventory Service</name>
  <description>Product inventory management microservice</description>
  <properties>
    <java.version>17</java.version>
  </properties>
  <dependencies>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-web</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-data-jpa</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-actuator</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-security</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-validation</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-cache</artifactId></dependency>
    <dependency><groupId>com.h2database</groupId><artifactId>h2</artifactId><scope>runtime</scope></dependency>
    <dependency><groupId>org.postgresql</groupId><artifactId>postgresql</artifactId><scope>runtime</scope></dependency>
    <dependency><groupId>org.flywaydb</groupId><artifactId>flyway-core</artifactId></dependency>
    <dependency><groupId>io.micrometer</groupId><artifactId>micrometer-registry-prometheus</artifactId></dependency>
  </dependencies>
  <build>
    <plugins>
      <plugin>
        <groupId>org.springframework.boot</groupId>
        <artifactId>spring-boot-maven-plugin</artifactId>
      </plugin>
    </plugins>
    <finalName>inventory-service</finalName>
  </build>
</project>
POMEOF

  mkdir -p "${APP_DIR}/src/main/java/${PKG}/"{model,controller,repository,service,config,security}
  mkdir -p "${APP_DIR}/src/main/resources/db/migration"

  # Application entry point
  cat > "${APP_DIR}/src/main/java/${PKG}/InventoryServiceApplication.java" << 'EOF'
package com.testcorp.inventoryservice;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.cache.annotation.EnableCaching;
import org.springframework.scheduling.annotation.EnableScheduling;

@SpringBootApplication
@EnableCaching
@EnableScheduling
public class InventoryServiceApplication {
    public static void main(String[] args) {
        SpringApplication.run(InventoryServiceApplication.class, args);
    }
}
EOF

  # Product entity
  cat > "${APP_DIR}/src/main/java/${PKG}/model/Product.java" << 'EOF'
package com.testcorp.inventoryservice.model;
import jakarta.persistence.*;
import jakarta.validation.constraints.*;
import java.math.BigDecimal;
import java.time.Instant;

@Entity @Table(name = "products",
  indexes = { @Index(name = "idx_sku", columnList = "sku", unique = true),
              @Index(name = "idx_category", columnList = "category") })
public class Product {
    @Id @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;
    @NotBlank @Size(max = 64) @Column(nullable = false, unique = true)
    private String sku;
    @NotBlank @Size(max = 255) @Column(nullable = false)
    private String name;
    @Column(length = 2000)
    private String description;
    @NotNull @DecimalMin("0.0") @Column(nullable = false, precision = 12, scale = 2)
    private BigDecimal price;
    @Min(0) @Column(nullable = false)
    private Integer quantityOnHand = 0;
    @Min(0)
    private Integer reorderLevel = 10;
    @Column(nullable = false)
    private String category;
    @Column(nullable = false)
    private String warehouseLocation;
    @Column(nullable = false, updatable = false)
    private Instant createdAt = Instant.now();
    private Instant updatedAt;
    @PreUpdate
    void onUpdate() { this.updatedAt = Instant.now(); }
    // getters/setters omitted for brevity — Lombok would handle these
    public Long getId() { return id; }
    public String getSku() { return sku; }
    public String getName() { return name; }
    public Integer getQuantityOnHand() { return quantityOnHand; }
}
EOF

  # REST Controller
  cat > "${APP_DIR}/src/main/java/${PKG}/controller/ProductController.java" << 'EOF'
package com.testcorp.inventoryservice.controller;
import com.testcorp.inventoryservice.model.Product;
import jakarta.persistence.EntityManager;
import jakarta.persistence.PersistenceContext;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;
import java.util.List;

@RestController
@RequestMapping("/api/v1/products")
public class ProductController {
    @PersistenceContext
    private EntityManager em;

    @GetMapping
    public ResponseEntity<List<Product>> list(
            @RequestParam(defaultValue = "0")  int page,
            @RequestParam(defaultValue = "20") int size) {
        var products = em.createQuery("SELECT p FROM Product p ORDER BY p.id", Product.class)
            .setFirstResult(page * size).setMaxResults(size).getResultList();
        return ResponseEntity.ok(products);
    }

    @GetMapping("/{id}")
    public ResponseEntity<Product> get(@PathVariable Long id) {
        Product p = em.find(Product.class, id);
        return p != null ? ResponseEntity.ok(p) : ResponseEntity.notFound().build();
    }

    @GetMapping("/health")
    public ResponseEntity<String> health() { return ResponseEntity.ok("UP"); }
}
EOF

  # Flyway migration
  cat > "${APP_DIR}/src/main/resources/db/migration/V1__create_products.sql" << 'EOF'
CREATE TABLE IF NOT EXISTS products (
    id               BIGSERIAL PRIMARY KEY,
    sku              VARCHAR(64)    NOT NULL UNIQUE,
    name             VARCHAR(255)   NOT NULL,
    description      TEXT,
    price            NUMERIC(12,2)  NOT NULL,
    quantity_on_hand INTEGER        NOT NULL DEFAULT 0,
    reorder_level    INTEGER        NOT NULL DEFAULT 10,
    category         VARCHAR(128)   NOT NULL,
    warehouse_location VARCHAR(64),
    created_at       TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
    updated_at       TIMESTAMPTZ
);
INSERT INTO products (sku, name, price, quantity_on_hand, category, warehouse_location)
VALUES ('SKU-001','Widget Pro',9.99,500,'Electronics','A-01-03'),
       ('SKU-002','Gizmo Deluxe',24.99,200,'Electronics','A-02-01'),
       ('SKU-003','Thingamajig',4.49,1000,'Hardware','B-05-12');
EOF

  # application.yml — complex multi-profile configuration
  cat > "${APP_DIR}/src/main/resources/application.yml" << 'EOF'
spring:
  application:
    name: inventory-service
  profiles:
    active: ${SPRING_PROFILES_ACTIVE:dev}

  datasource:
    url: ${SPRING_DATASOURCE_URL:jdbc:h2:mem:inventory;DB_CLOSE_DELAY=-1;MODE=PostgreSQL}
    username: ${SPRING_DATASOURCE_USERNAME:sa}
    password: ${SPRING_DATASOURCE_PASSWORD:}
    driver-class-name: ${SPRING_DATASOURCE_DRIVER:org.h2.Driver}
    hikari:
      pool-name: InventoryHikariPool
      maximum-pool-size: ${DB_POOL_MAX:20}
      minimum-idle: ${DB_POOL_MIN:5}
      idle-timeout: 300000
      connection-timeout: 30000
      max-lifetime: 1800000
      leak-detection-threshold: 60000
      validation-timeout: 5000
      data-source-properties:
        cachePrepStmts: true
        prepStmtCacheSize: 250
        prepStmtCacheSqlLimit: 2048
        useServerPrepStmts: true

  jpa:
    hibernate:
      ddl-auto: validate
    show-sql: false
    open-in-view: false
    properties:
      hibernate:
        dialect: org.hibernate.dialect.H2Dialect
        jdbc:
          batch_size: 30
          fetch_size: 50
        cache:
          use_second_level_cache: true
          region:
            factory_class: org.hibernate.cache.jcache.JCacheCacheRegionFactory

  flyway:
    enabled: true
    locations: classpath:db/migration
    baseline-on-migrate: true
    out-of-order: false
    validate-on-migrate: true

  cache:
    type: simple
    cache-names:
      - products
      - product-counts
      - warehouse-locations

  security:
    user:
      name: ${MGMT_USER:admin}
      password: ${MGMT_PASSWORD:admin123}

server:
  port: ${SERVER_PORT:8081}
  servlet:
    context-path: /inventory
  tomcat:
    max-threads: 200
    accept-count: 100
    connection-timeout: 20s
    keep-alive-timeout: 75s
  ssl:
    enabled: ${SSL_ENABLED:false}
    key-store: ${SSL_KEYSTORE_PATH:/etc/ssl/test-apps/keystore.jks}
    key-store-password: ${SSL_KEYSTORE_PASSWORD:keystorePass123}
    key-store-type: JKS
    key-alias: server
    protocol: TLS
    enabled-protocols: TLSv1.2,TLSv1.3

management:
  server:
    port: ${MANAGEMENT_PORT:8091}
  endpoints:
    web:
      exposure:
        include: health,info,metrics,prometheus,flyway,loggers,env,beans
      base-path: /actuator
  endpoint:
    health:
      show-details: when-authorized
      probes:
        enabled: true
      group:
        readiness:
          include: db,diskSpace
        liveness:
          include: ping
  metrics:
    tags:
      application: ${spring.application.name}
      environment: ${app.environment:dev}
    export:
      prometheus:
        enabled: true

logging:
  level:
    root: INFO
    com.testcorp: DEBUG
    org.springframework.security: INFO
    org.hibernate.SQL: ${LOG_SQL:OFF}
    org.hibernate.type.descriptor.sql: OFF
  file:
    name: ${LOG_DIR:/var/log/inventory-service}/app.log
    max-size: 50MB
    max-history: 30

app:
  environment: ${APP_ENV:development}
  region: ${APP_REGION:us-east-1}
  feature:
    low-stock-alerts: true
    bulk-import: ${FEATURE_BULK_IMPORT:false}
    audit-trail: true
  pagination:
    default-page-size: 20
    max-page-size: 100
  cache:
    product-ttl-seconds: 300
    count-ttl-seconds: 60

---
spring:
  config:
    activate:
      on-profile: prod

  datasource:
    url: jdbc:postgresql://${DB_HOST:inventory-db.internal}:${DB_PORT:5432}/${DB_NAME:inventory}?ssl=true&sslmode=require
    username: ${DB_USER:inventoryapp}
    password: ${DB_PASSWORD:REPLACE_IN_SECRET}
    driver-class-name: org.postgresql.Driver
    hikari:
      maximum-pool-size: 50
      minimum-idle: 10

  jpa:
    hibernate:
      ddl-auto: validate
    properties:
      hibernate:
        dialect: org.hibernate.dialect.PostgreSQLDialect

  cache:
    type: redis

  data:
    redis:
      host: ${REDIS_HOST:redis.internal}
      port: ${REDIS_PORT:6379}
      password: ${REDIS_PASSWORD:}
      timeout: 2000ms
      lettuce:
        pool:
          max-active: 20
          max-idle: 10
          min-idle: 5

server:
  ssl:
    enabled: true

logging:
  level:
    root: WARN
    com.testcorp: INFO

app:
  environment: production

---
spring:
  config:
    activate:
      on-profile: staging

  datasource:
    url: jdbc:postgresql://${DB_HOST:staging-db.internal}:5432/inventory_staging
    username: ${DB_USER:inventoryapp_stg}
    password: ${DB_PASSWORD:StagingPass!99}
    driver-class-name: org.postgresql.Driver

app:
  environment: staging
  feature:
    bulk-import: true
EOF
}

generate_order_management_files() {
  local APP_DIR="$1"
  local PKG="com/testcorp/ordermanagement"

  cat > "${APP_DIR}/pom.xml" << 'POMEOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <parent>
    <groupId>org.springframework.boot</groupId>
    <artifactId>spring-boot-starter-parent</artifactId>
    <version>3.2.3</version>
    <relativePath/>
  </parent>
  <groupId>com.testcorp</groupId>
  <artifactId>order-management</artifactId>
  <version>1.8.5</version>
  <name>Order Management Service</name>
  <properties>
    <java.version>17</java.version>
  </properties>
  <dependencies>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-web</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-data-jpa</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-actuator</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-amqp</artifactId></dependency>
    <dependency><groupId>com.h2database</groupId><artifactId>h2</artifactId><scope>runtime</scope></dependency>
    <dependency><groupId>org.postgresql</groupId><artifactId>postgresql</artifactId><scope>runtime</scope></dependency>
    <dependency><groupId>io.micrometer</groupId><artifactId>micrometer-registry-prometheus</artifactId></dependency>
  </dependencies>
  <build>
    <plugins>
      <plugin>
        <groupId>org.springframework.boot</groupId>
        <artifactId>spring-boot-maven-plugin</artifactId>
      </plugin>
    </plugins>
    <finalName>order-management</finalName>
  </build>
</project>
POMEOF

  mkdir -p "${APP_DIR}/src/main/java/${PKG}/"{model,controller,config}
  mkdir -p "${APP_DIR}/src/main/resources"

  cat > "${APP_DIR}/src/main/java/${PKG}/OrderManagementApplication.java" << 'EOF'
package com.testcorp.ordermanagement;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.scheduling.annotation.EnableScheduling;

@SpringBootApplication
@EnableScheduling
public class OrderManagementApplication {
    public static void main(String[] args) {
        SpringApplication.run(OrderManagementApplication.class, args);
    }
}
EOF

  cat > "${APP_DIR}/src/main/java/${PKG}/model/Order.java" << 'EOF'
package com.testcorp.ordermanagement.model;
import jakarta.persistence.*;
import java.math.BigDecimal;
import java.time.Instant;

@Entity @Table(name = "orders",
  indexes = { @Index(name = "idx_order_number", columnList = "orderNumber", unique = true),
              @Index(name = "idx_customer", columnList = "customerId"),
              @Index(name = "idx_status", columnList = "status") })
public class Order {
    @Id @GeneratedValue(strategy = GenerationType.IDENTITY)
    private Long id;
    @Column(nullable = false, unique = true)
    private String orderNumber;
    @Column(nullable = false)
    private Long customerId;
    @Enumerated(EnumType.STRING)
    @Column(nullable = false)
    private OrderStatus status = OrderStatus.PENDING;
    @Column(nullable = false, precision = 14, scale = 2)
    private BigDecimal totalAmount;
    @Column(nullable = false, updatable = false)
    private Instant placedAt = Instant.now();
    private Instant shippedAt;
    private Instant deliveredAt;
    private String trackingNumber;
    private String shippingAddress;
    private String notes;

    public enum OrderStatus {
        PENDING, CONFIRMED, PROCESSING, SHIPPED, DELIVERED, CANCELLED, REFUNDED
    }
    public Long getId() { return id; }
    public String getOrderNumber() { return orderNumber; }
    public OrderStatus getStatus() { return status; }
}
EOF

  cat > "${APP_DIR}/src/main/java/${PKG}/controller/OrderController.java" << 'EOF'
package com.testcorp.ordermanagement.controller;
import com.testcorp.ordermanagement.model.Order;
import jakarta.persistence.*;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;
import java.util.List;
import java.util.Map;

@RestController
@RequestMapping("/api/v2/orders")
public class OrderController {
    @PersistenceContext EntityManager em;

    @GetMapping
    public ResponseEntity<List<Order>> list() {
        return ResponseEntity.ok(
            em.createQuery("SELECT o FROM Order o ORDER BY o.placedAt DESC", Order.class)
              .setMaxResults(50).getResultList()
        );
    }

    @GetMapping("/health")
    public ResponseEntity<Map<String,String>> health() {
        return ResponseEntity.ok(Map.of("status","UP","service","order-management"));
    }
}
EOF

  # External config — scanner should find this via SPRING_CONFIG_LOCATION
  mkdir -p /etc/testcorp/order-management
  cat > /etc/testcorp/order-management/application-prod.properties << 'EOF'
# External production config — /etc/testcorp/order-management/
# This file is loaded via SPRING_CONFIG_LOCATION

# Primary datasource (write)
spring.datasource.primary.url=jdbc:postgresql://orders-db-primary.internal:5432/orders
spring.datasource.primary.username=orderapp
spring.datasource.primary.password=OrderDbPrimary!2024
spring.datasource.primary.driver-class-name=org.postgresql.Driver
spring.datasource.primary.hikari.pool-name=OrderPrimaryPool
spring.datasource.primary.hikari.maximum-pool-size=40
spring.datasource.primary.hikari.minimum-idle=10
spring.datasource.primary.hikari.idle-timeout=300000
spring.datasource.primary.hikari.connection-timeout=30000

# Read-replica datasource
spring.datasource.replica.url=jdbc:postgresql://orders-db-replica.internal:5432/orders_replica
spring.datasource.replica.username=orderapp_ro
spring.datasource.replica.password=OrderDbReplica!2024
spring.datasource.replica.driver-class-name=org.postgresql.Driver
spring.datasource.replica.hikari.pool-name=OrderReplicaPool
spring.datasource.replica.hikari.maximum-pool-size=20

# RabbitMQ event bus
spring.rabbitmq.host=rabbitmq.internal
spring.rabbitmq.port=5672
spring.rabbitmq.username=orderservice
spring.rabbitmq.password=RabbitMQPass!2024
spring.rabbitmq.virtual-host=/orders
spring.rabbitmq.ssl.enabled=true
spring.rabbitmq.ssl.algorithm=TLSv1.2
spring.rabbitmq.ssl.key-store=/etc/ssl/test-apps/keystore.jks
spring.rabbitmq.ssl.key-store-password=keystorePass123
spring.rabbitmq.ssl.trust-store=/etc/ssl/test-apps/keystore.jks
spring.rabbitmq.ssl.trust-store-password=keystorePass123

# Shipment provider integration
app.shipping.fedex.apiKey=fedex-api-key-prod-abc123
app.shipping.fedex.secret=fedex-secret-prod-xyz789
app.shipping.fedex.accountNumber=123456789
app.shipping.fedex.endpoint=https://apis.fedex.com/ship/v1

# File system references (scanner flags these)
app.order.invoice.template=/opt/testcorp/templates/invoice-template.pdf
app.order.export.directory=/var/data/order-exports
app.order.archive.directory=/var/data/order-archive
app.order.attachment.upload.dir=/var/data/order-attachments
app.reporting.output.dir=/var/reports/orders

# Fraud detection service
app.fraud.endpoint=https://fraud.internal:8443/api/v1/check
app.fraud.apiKey=fraud-detection-key-prod!
app.fraud.timeout=5000
app.fraud.circuitBreaker.enabled=true

# Notification service
app.notifications.url=http://notification-service.internal:8083/api/notify
app.notifications.apiKey=notif-internal-key-2024

# Scheduling
app.order.cleanup.cron=0 0 2 * * *
app.order.archive.cron=0 30 1 1 * *
app.order.report.cron=0 0 6 * * MON
EOF

  # application.yml
  cat > "${APP_DIR}/src/main/resources/application.yml" << 'EOF'
spring:
  application:
    name: order-management
  profiles:
    active: ${SPRING_PROFILES_ACTIVE:dev}

  # Dev/test uses H2
  datasource:
    url: ${SPRING_DATASOURCE_URL:jdbc:h2:mem:orders;DB_CLOSE_DELAY=-1;MODE=PostgreSQL}
    username: ${SPRING_DATASOURCE_USERNAME:sa}
    password: ${SPRING_DATASOURCE_PASSWORD:}
    hikari:
      pool-name: OrderDevPool
      maximum-pool-size: 10

  jpa:
    hibernate:
      ddl-auto: create-drop
    show-sql: false
    open-in-view: false

  rabbitmq:
    host: ${RABBITMQ_HOST:localhost}
    port: ${RABBITMQ_PORT:5672}
    username: ${RABBITMQ_USER:guest}
    password: ${RABBITMQ_PASS:guest}

server:
  port: ${SERVER_PORT:8082}
  servlet:
    context-path: /orders

management:
  server:
    port: ${MANAGEMENT_PORT:8092}
  endpoints:
    web:
      exposure:
        include: health,info,metrics,prometheus,scheduledtasks
  endpoint:
    health:
      probes:
        enabled: true

logging:
  level:
    root: INFO
    com.testcorp: DEBUG
  file:
    name: ${LOG_DIR:/var/log/order-management}/app.log

app:
  order:
    invoice:
      template: ${INVOICE_TEMPLATE:/tmp/invoice-template.pdf}
    export:
      directory: ${EXPORT_DIR:/tmp/order-exports}
  fraud:
    endpoint: ${FRAUD_SERVICE_URL:http://localhost:9090/fraud}
    apiKey: ${FRAUD_API_KEY:dev-key}
EOF
}

generate_analytics_service_files() {
  local APP_DIR="$1"
  local PKG="com/testcorp/analyticsservice"

  cat > "${APP_DIR}/pom.xml" << 'POMEOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <parent>
    <groupId>org.springframework.boot</groupId>
    <artifactId>spring-boot-starter-parent</artifactId>
    <version>3.2.3</version>
    <relativePath/>
  </parent>
  <groupId>com.testcorp</groupId>
  <artifactId>analytics-service</artifactId>
  <version>3.1.0</version>
  <name>Analytics Service</name>
  <properties>
    <java.version>17</java.version>
  </properties>
  <dependencies>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-web</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-data-jpa</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-actuator</artifactId></dependency>
    <dependency><groupId>org.springframework.boot</groupId><artifactId>spring-boot-starter-mail</artifactId></dependency>
    <dependency><groupId>com.h2database</groupId><artifactId>h2</artifactId><scope>runtime</scope></dependency>
    <dependency><groupId>org.postgresql</groupId><artifactId>postgresql</artifactId><scope>runtime</scope></dependency>
    <dependency><groupId>io.micrometer</groupId><artifactId>micrometer-registry-prometheus</artifactId></dependency>
  </dependencies>
  <build>
    <plugins>
      <plugin>
        <groupId>org.springframework.boot</groupId>
        <artifactId>spring-boot-maven-plugin</artifactId>
      </plugin>
    </plugins>
    <finalName>analytics-service</finalName>
  </build>
</project>
POMEOF

  mkdir -p "${APP_DIR}/src/main/java/${PKG}/"{model,controller}
  mkdir -p "${APP_DIR}/src/main/resources"

  cat > "${APP_DIR}/src/main/java/${PKG}/AnalyticsServiceApplication.java" << 'EOF'
package com.testcorp.analyticsservice;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.scheduling.annotation.EnableScheduling;

@SpringBootApplication
@EnableScheduling
public class AnalyticsServiceApplication {
    public static void main(String[] args) {
        SpringApplication.run(AnalyticsServiceApplication.class, args);
    }
}
EOF

  cat > "${APP_DIR}/src/main/java/${PKG}/controller/AnalyticsController.java" << 'EOF'
package com.testcorp.analyticsservice.controller;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;
import java.time.Instant;
import java.util.Map;

@RestController
@RequestMapping("/api/v1/analytics")
public class AnalyticsController {
    @GetMapping("/health")
    public ResponseEntity<Map<String,Object>> health() {
        return ResponseEntity.ok(Map.of(
            "status", "UP", "service", "analytics-service",
            "timestamp", Instant.now().toString()
        ));
    }
    @GetMapping("/dashboards")
    public ResponseEntity<Map<String,Object>> dashboards() {
        return ResponseEntity.ok(Map.of("dashboards", new String[]{"sales","inventory","operations"}));
    }
}
EOF

  cat > "${APP_DIR}/src/main/resources/application.yml" << 'EOF'
spring:
  application:
    name: analytics-service
  profiles:
    active: ${SPRING_PROFILES_ACTIVE:dev}

  datasource:
    url: ${SPRING_DATASOURCE_URL:jdbc:h2:mem:analytics;DB_CLOSE_DELAY=-1}
    username: ${SPRING_DATASOURCE_USERNAME:sa}
    password: ${SPRING_DATASOURCE_PASSWORD:}
    hikari:
      maximum-pool-size: 15
      minimum-idle: 3

  jpa:
    hibernate:
      ddl-auto: create-drop
    show-sql: false

  mail:
    host: ${MAIL_HOST:smtp.internal}
    port: ${MAIL_PORT:587}
    username: ${MAIL_USER:analytics-reports@testcorp.internal}
    password: ${MAIL_PASSWORD:MailPass!Analytics2024}
    properties:
      mail:
        smtp:
          auth: true
          starttls:
            enable: true
            required: true
          ssl:
            trust: smtp.internal
          connectiontimeout: 5000
          timeout: 10000

server:
  port: ${SERVER_PORT:8083}
  servlet:
    context-path: /analytics

management:
  server:
    port: ${MANAGEMENT_PORT:8093}
  endpoints:
    web:
      exposure:
        include: health,info,metrics,prometheus,scheduledtasks
  endpoint:
    health:
      probes:
        enabled: true

logging:
  level:
    root: INFO
    com.testcorp: DEBUG
  file:
    name: ${LOG_DIR:/var/log/analytics-service}/app.log

app:
  elasticsearch:
    hosts: ${ES_HOSTS:https://elasticsearch.internal:9200}
    username: ${ES_USER:analytics_svc}
    password: ${ES_PASSWORD:ElasticPass!2024}
    ssl:
      keystore: /etc/ssl/test-apps/keystore.jks
      keystorePassword: keystorePass123
      verifyHostname: true
    index:
      prefix: testcorp-analytics
      shards: 5
      replicas: 1

  reporting:
    scheduledReports:
      - name: daily-sales
        cron: "0 0 6 * * *"
        recipients: ["sales-team@testcorp.internal"]
        template: /opt/testcorp/report-templates/daily-sales.jrxml
        outputDir: /var/reports/analytics/daily
      - name: weekly-ops
        cron: "0 0 7 * * MON"
        recipients: ["ops-team@testcorp.internal","management@testcorp.internal"]
        template: /opt/testcorp/report-templates/weekly-ops.jrxml
        outputDir: /var/reports/analytics/weekly

  dataRetention:
    rawEvents: 90d
    aggregates: 730d
    archiveDir: /var/data/analytics-archive

---
spring:
  config:
    activate:
      on-profile: prod

  datasource:
    url: jdbc:postgresql://${DB_HOST:analytics-db.internal}:5432/analytics
    username: ${DB_USER:analyticsapp}
    password: ${DB_PASSWORD:AnalyticsDbPass!2024}
    driver-class-name: org.postgresql.Driver
    hikari:
      maximum-pool-size: 30
      minimum-idle: 8

logging:
  level:
    root: WARN
    com.testcorp: INFO
EOF
}

# =============================================================================
# 10. Build minimal WAR apps
# =============================================================================
build_crm_war() {
  local WAR_DIR="$APPS_BASE/war-apps/crm-src"
  mkdir -p "${WAR_DIR}/src/main/java/com/testcorp/crm"
  mkdir -p "${WAR_DIR}/src/main/webapp/WEB-INF"

  cat > "${WAR_DIR}/pom.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.testcorp</groupId>
  <artifactId>crm</artifactId>
  <version>4.2.1</version>
  <packaging>war</packaging>
  <name>CRM Application</name>
  <properties>
    <maven.compiler.source>11</maven.compiler.source>
    <maven.compiler.target>11</maven.compiler.target>
    <failOnMissingWebXml>false</failOnMissingWebXml>
  </properties>
  <dependencies>
    <dependency>
      <groupId>jakarta.servlet</groupId>
      <artifactId>jakarta.servlet-api</artifactId>
      <version>6.0.0</version>
      <scope>provided</scope>
    </dependency>
  </dependencies>
  <build>
    <finalName>crm</finalName>
    <plugins>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-war-plugin</artifactId>
        <version>3.4.0</version>
      </plugin>
    </plugins>
  </build>
</project>
EOF

  cat > "${WAR_DIR}/src/main/java/com/testcorp/crm/CrmServlet.java" << 'EOF'
package com.testcorp.crm;
import jakarta.servlet.*;
import jakarta.servlet.http.*;
import jakarta.servlet.annotation.WebServlet;
import java.io.IOException;

@WebServlet(urlPatterns = {"/", "/api/*", "/health"})
public class CrmServlet extends HttpServlet {
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        String path = req.getPathInfo() == null ? req.getServletPath() : req.getPathInfo();
        resp.setContentType("application/json;charset=UTF-8");
        if ("/health".equals(path) || "/health".equals(req.getServletPath())) {
            resp.getWriter().write("{\"status\":\"UP\",\"app\":\"crm\",\"version\":\"4.2.1\"}");
        } else {
            resp.getWriter().write("{\"app\":\"CRM\",\"status\":\"running\",\"customers\":1842}");
        }
    }
}
EOF

  cat > "${WAR_DIR}/src/main/webapp/WEB-INF/web.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<web-app xmlns="https://jakarta.ee/xml/ns/jakartaee"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="https://jakarta.ee/xml/ns/jakartaee https://jakarta.ee/xml/ns/jakartaee/web-app_6_0.xsd"
         version="6.0">
  <display-name>TestCorp CRM</display-name>
  <description>Customer Relationship Management System v4.2.1</description>

  <!-- JNDI datasource reference -->
  <resource-ref>
    <description>CRM Primary Datasource</description>
    <res-ref-name>jdbc/CrmDS</res-ref-name>
    <res-type>javax.sql.DataSource</res-type>
    <res-auth>Container</res-auth>
  </resource-ref>
  <resource-ref>
    <description>Reporting Datasource</description>
    <res-ref-name>jdbc/ReportingDS</res-ref-name>
    <res-type>javax.sql.DataSource</res-type>
    <res-auth>Container</res-auth>
  </resource-ref>

  <!-- Security constraint — scanner should flag this -->
  <security-constraint>
    <web-resource-collection>
      <web-resource-name>CRM Admin Area</web-resource-name>
      <url-pattern>/admin/*</url-pattern>
    </web-resource-collection>
    <auth-constraint>
      <role-name>crm-admin</role-name>
    </auth-constraint>
    <user-data-constraint>
      <transport-guarantee>CONFIDENTIAL</transport-guarantee>
    </user-data-constraint>
  </security-constraint>

  <login-config>
    <auth-method>FORM</auth-method>
    <realm-name>CRM</realm-name>
    <form-login-config>
      <form-login-page>/login.jsp</form-login-page>
      <form-error-page>/login-error.jsp</form-error-page>
    </form-login-config>
  </login-config>

  <security-role><role-name>crm-user</role-name></security-role>
  <security-role><role-name>crm-admin</role-name></security-role>

  <!-- Absolute path references — scanner should flag -->
  <context-param>
    <param-name>crm.config.dir</param-name>
    <param-value>/etc/testcorp/crm</param-value>
  </context-param>
  <context-param>
    <param-name>crm.upload.dir</param-name>
    <param-value>/var/data/crm-uploads</param-value>
  </context-param>
  <context-param>
    <param-name>crm.reports.dir</param-name>
    <param-value>/var/reports/crm</param-value>
  </context-param>

  <session-config>
    <session-timeout>30</session-timeout>
    <cookie-config>
      <http-only>true</http-only>
      <secure>true</secure>
    </cookie-config>
    <tracking-mode>COOKIE</tracking-mode>
  </session-config>

  <error-page>
    <error-code>404</error-code>
    <location>/error/404.html</location>
  </error-page>
  <error-page>
    <error-code>500</error-code>
    <location>/error/500.html</location>
  </error-page>
</web-app>
EOF

  cd "${WAR_DIR}"
  mvn -q package -DskipTests 2>&1 | tee -a "$LOG_FILE"
  mkdir -p "$APPS_BASE/war-apps"
  cp "${WAR_DIR}/target/crm.war" "$APPS_BASE/war-apps/"
  cd - > /dev/null
  success "crm.war built"
}

build_reporting_war() {
  local WAR_DIR="$APPS_BASE/war-apps/reporting-src"
  mkdir -p "${WAR_DIR}/src/main/java/com/testcorp/reporting"
  mkdir -p "${WAR_DIR}/src/main/webapp/WEB-INF"

  cat > "${WAR_DIR}/pom.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.testcorp</groupId>
  <artifactId>reporting</artifactId>
  <version>2.0.3</version>
  <packaging>war</packaging>
  <name>Reporting Application</name>
  <properties>
    <maven.compiler.source>11</maven.compiler.source>
    <maven.compiler.target>11</maven.compiler.target>
    <failOnMissingWebXml>false</failOnMissingWebXml>
  </properties>
  <dependencies>
    <dependency>
      <groupId>jakarta.servlet</groupId>
      <artifactId>jakarta.servlet-api</artifactId>
      <version>6.0.0</version>
      <scope>provided</scope>
    </dependency>
  </dependencies>
  <build>
    <finalName>reporting</finalName>
    <plugins>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-war-plugin</artifactId>
        <version>3.4.0</version>
      </plugin>
    </plugins>
  </build>
</project>
EOF

  cat > "${WAR_DIR}/src/main/java/com/testcorp/reporting/ReportingServlet.java" << 'EOF'
package com.testcorp.reporting;
import jakarta.servlet.*;
import jakarta.servlet.http.*;
import jakarta.servlet.annotation.WebServlet;
import java.io.IOException;

@WebServlet(urlPatterns = {"/", "/reports/*", "/health"})
public class ReportingServlet extends HttpServlet {
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        resp.setContentType("application/json;charset=UTF-8");
        resp.getWriter().write("{\"status\":\"UP\",\"app\":\"reporting\",\"version\":\"2.0.3\"}");
    }
}
EOF

  cat > "${WAR_DIR}/src/main/webapp/WEB-INF/web.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<web-app xmlns="https://jakarta.ee/xml/ns/jakartaee"
         version="6.0">
  <display-name>TestCorp Reporting</display-name>
  <resource-ref>
    <res-ref-name>jdbc/ReportingDS</res-ref-name>
    <res-type>javax.sql.DataSource</res-type>
    <res-auth>Container</res-auth>
  </resource-ref>
  <context-param>
    <param-name>report.template.dir</param-name>
    <param-value>/opt/testcorp/report-templates</param-value>
  </context-param>
  <context-param>
    <param-name>report.output.dir</param-name>
    <param-value>/var/reports/generated</param-value>
  </context-param>
  <session-config><session-timeout>60</session-timeout></session-config>
</web-app>
EOF

  cd "${WAR_DIR}"
  mvn -q package -DskipTests 2>&1 | tee -a "$LOG_FILE"
  cp "${WAR_DIR}/target/reporting.war" "$APPS_BASE/war-apps/"
  cd - > /dev/null
  success "reporting.war built"
}

build_legacy_portal_war() {
  local WAR_DIR="$APPS_BASE/war-apps/portal-src"
  mkdir -p "${WAR_DIR}/src/main/java/com/testcorp/portal"
  mkdir -p "${WAR_DIR}/src/main/webapp/WEB-INF"

  cat > "${WAR_DIR}/pom.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.testcorp</groupId>
  <artifactId>legacy-portal</artifactId>
  <version>3.7.2</version>
  <packaging>war</packaging>
  <properties>
    <maven.compiler.source>11</maven.compiler.source>
    <maven.compiler.target>11</maven.compiler.target>
    <failOnMissingWebXml>false</failOnMissingWebXml>
  </properties>
  <dependencies>
    <dependency>
      <groupId>jakarta.servlet</groupId>
      <artifactId>jakarta.servlet-api</artifactId>
      <version>6.0.0</version>
      <scope>provided</scope>
    </dependency>
  </dependencies>
  <build>
    <finalName>legacy-portal</finalName>
    <plugins>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-war-plugin</artifactId>
        <version>3.4.0</version>
      </plugin>
    </plugins>
  </build>
</project>
EOF

  cat > "${WAR_DIR}/src/main/java/com/testcorp/portal/PortalServlet.java" << 'EOF'
package com.testcorp.portal;
import jakarta.servlet.*;
import jakarta.servlet.http.*;
import jakarta.servlet.annotation.WebServlet;
import java.io.IOException;

@WebServlet(urlPatterns = {"/*"})
public class PortalServlet extends HttpServlet {
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        resp.setContentType("application/json");
        resp.getWriter().write("{\"status\":\"UP\",\"app\":\"legacy-portal\",\"version\":\"3.7.2\"}");
    }
}
EOF

  cat > "${WAR_DIR}/src/main/webapp/WEB-INF/web.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<web-app xmlns="https://jakarta.ee/xml/ns/jakartaee" version="6.0">
  <display-name>TestCorp Legacy Portal v3.7.2</display-name>
  <resource-ref>
    <res-ref-name>jdbc/LegacyPortalDS</res-ref-name>
    <res-type>javax.sql.DataSource</res-type>
    <res-auth>Container</res-auth>
  </resource-ref>
  <context-param>
    <param-name>portal.config.file</param-name>
    <param-value>/etc/legacy-portal/app.properties</param-value>
  </context-param>
  <session-config>
    <session-timeout>60</session-timeout>
    <tracking-mode>COOKIE</tracking-mode>
  </session-config>
</web-app>
EOF

  cd "${WAR_DIR}"
  mvn -q package -DskipTests 2>&1 | tee -a "$LOG_FILE"
  cp "${WAR_DIR}/target/legacy-portal.war" "$APPS_BASE/war-apps/"
  cd - > /dev/null
  success "legacy-portal.war built"
}

build_payments_war() {
  local WAR_DIR="$APPS_BASE/war-apps/payments-src"
  mkdir -p "${WAR_DIR}/src/main/java/com/testcorp/payments"
  mkdir -p "${WAR_DIR}/src/main/webapp/WEB-INF"

  cat > "${WAR_DIR}/pom.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 https://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>com.testcorp</groupId>
  <artifactId>payments</artifactId>
  <version>5.1.3</version>
  <packaging>war</packaging>
  <properties>
    <maven.compiler.source>11</maven.compiler.source>
    <maven.compiler.target>11</maven.compiler.target>
    <failOnMissingWebXml>false</failOnMissingWebXml>
  </properties>
  <dependencies>
    <dependency>
      <groupId>jakarta.servlet</groupId>
      <artifactId>jakarta.servlet-api</artifactId>
      <version>6.0.0</version>
      <scope>provided</scope>
    </dependency>
  </dependencies>
  <build>
    <finalName>payments</finalName>
    <plugins>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-war-plugin</artifactId>
        <version>3.4.0</version>
      </plugin>
    </plugins>
  </build>
</project>
EOF

  cat > "${WAR_DIR}/src/main/java/com/testcorp/payments/PaymentsServlet.java" << 'EOF'
package com.testcorp.payments;
import jakarta.servlet.*;
import jakarta.servlet.http.*;
import jakarta.servlet.annotation.WebServlet;
import java.io.IOException;

@WebServlet(urlPatterns = {"/*"})
public class PaymentsServlet extends HttpServlet {
    @Override
    protected void doGet(HttpServletRequest req, HttpServletResponse resp)
            throws ServletException, IOException {
        resp.setContentType("application/json");
        resp.getWriter().write("{\"status\":\"UP\",\"app\":\"payments\",\"version\":\"5.1.3\",\"pci\":\"compliant\"}");
    }
}
EOF

  cat > "${WAR_DIR}/src/main/webapp/WEB-INF/web.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<web-app xmlns="https://jakarta.ee/xml/ns/jakartaee" version="6.0">
  <display-name>TestCorp Payment Processing v5.1.3</display-name>
  <resource-ref>
    <res-ref-name>jdbc/PaymentsDS</res-ref-name>
    <res-type>javax.sql.DataSource</res-type>
    <res-auth>Container</res-auth>
  </resource-ref>
  <security-constraint>
    <web-resource-collection>
      <web-resource-name>Payment API</web-resource-name>
      <url-pattern>/*</url-pattern>
    </web-resource-collection>
    <user-data-constraint>
      <transport-guarantee>CONFIDENTIAL</transport-guarantee>
    </user-data-constraint>
  </security-constraint>
  <session-config>
    <session-timeout>15</session-timeout>
    <cookie-config>
      <http-only>true</http-only>
      <secure>true</secure>
    </cookie-config>
  </session-config>
</web-app>
EOF

  cd "${WAR_DIR}"
  mvn -q package -DskipTests 2>&1 | tee -a "$LOG_FILE"
  cp "${WAR_DIR}/target/payments.war" "$APPS_BASE/war-apps/"
  cd - > /dev/null
  success "payments.war built"
}

# =============================================================================
# 11. Create systemd service units
# =============================================================================
create_systemd_services() {
  banner "Creating systemd service units"

  local SB_BASE="$APPS_BASE/spring-apps"

  # ── inventory-service ────────────────────────────────────────────────────
  cat > /etc/systemd/system/inventory-service.service << EOF
[Unit]
Description=TestCorp Inventory Service (Spring Boot 3.2)
After=network.target postgresql.service
Wants=postgresql.service

[Service]
Type=simple
User=nobody
Group=nogroup
WorkingDirectory=${SB_BASE}/inventory-service

Environment="JAVA_HOME=${JAVA_HOME_17}"
Environment="SPRING_PROFILES_ACTIVE=prod"
Environment="SERVER_PORT=8081"
Environment="MANAGEMENT_PORT=8091"
Environment="APP_ENV=production"
Environment="APP_REGION=us-east-1"
Environment="SSL_ENABLED=true"
Environment="SSL_KEYSTORE_PATH=/etc/ssl/test-apps/keystore.jks"
Environment="SSL_KEYSTORE_PASSWORD=keystorePass123"
Environment="SPRING_DATASOURCE_URL=jdbc:postgresql://localhost:5432/inventory"
Environment="SPRING_DATASOURCE_USERNAME=testapp"
Environment="SPRING_DATASOURCE_PASSWORD=testpass123"
Environment="DB_POOL_MAX=30"
Environment="REDIS_HOST=redis.internal"
Environment="REDIS_PORT=6379"
Environment="REDIS_PASSWORD=RedisSecure!2024"
Environment="LOG_DIR=/var/log/inventory-service"
Environment="FEATURE_BULK_IMPORT=true"

ExecStart=${JAVA_HOME_17}/bin/java \
  -Xms512m \
  -Xmx1g \
  -XX:MetaspaceSize=256m \
  -XX:MaxMetaspaceSize=512m \
  -XX:+UseG1GC \
  -XX:MaxGCPauseMillis=200 \
  -XX:+UseStringDeduplication \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/inventory-service/heap.hprof \
  -Djava.security.egd=file:/dev/./urandom \
  -Dfile.encoding=UTF-8 \
  -Dapp.environment=production \
  -Dapp.region=us-east-1 \
  -Dapp.feature.audit=true \
  -Dspring.config.additional-location=optional:file:/etc/testcorp/inventory/ \
  -jar ${SB_BASE}/inventory-service/target/inventory-service.jar

Restart=on-failure
RestartSec=15
StandardOutput=append:/var/log/inventory-service/stdout.log
StandardError=append:/var/log/inventory-service/stderr.log
LimitNOFILE=65536
LimitNPROC=4096

[Install]
WantedBy=multi-user.target
EOF

  # ── order-management ─────────────────────────────────────────────────────
  cat > /etc/systemd/system/order-management.service << EOF
[Unit]
Description=TestCorp Order Management Service (Spring Boot 3.2)
After=network.target postgresql.service

[Service]
Type=simple
User=nobody
Group=nogroup
WorkingDirectory=${SB_BASE}/order-management

Environment="JAVA_HOME=${JAVA_HOME_17}"
Environment="SPRING_PROFILES_ACTIVE=prod"
Environment="SERVER_PORT=8082"
Environment="MANAGEMENT_PORT=8092"
Environment="SPRING_CONFIG_LOCATION=optional:classpath:/,optional:file:/etc/testcorp/order-management/"
Environment="SPRING_DATASOURCE_URL=jdbc:postgresql://localhost:5432/orders"
Environment="SPRING_DATASOURCE_USERNAME=testapp"
Environment="SPRING_DATASOURCE_PASSWORD=testpass123"
Environment="RABBITMQ_HOST=rabbitmq.internal"
Environment="RABBITMQ_USER=orderservice"
Environment="RABBITMQ_PASS=RabbitMQPass!2024"
Environment="FRAUD_SERVICE_URL=https://fraud.internal:8443/api/v1/check"
Environment="FRAUD_API_KEY=fraud-prod-key-abc!2024"
Environment="INVOICE_TEMPLATE=/opt/testcorp/templates/invoice-template.pdf"
Environment="EXPORT_DIR=/var/data/order-exports"
Environment="LOG_DIR=/var/log/order-management"

ExecStart=${JAVA_HOME_17}/bin/java \
  -Xms768m \
  -Xmx1536m \
  -XX:MetaspaceSize=256m \
  -XX:MaxMetaspaceSize=512m \
  -XX:+UseG1GC \
  -XX:G1HeapRegionSize=16m \
  -XX:MaxGCPauseMillis=150 \
  -XX:+ParallelRefProcEnabled \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/order-management/heap.hprof \
  -Djava.security.egd=file:/dev/./urandom \
  -Dfile.encoding=UTF-8 \
  -Dapp.environment=production \
  -Dapp.service.name=order-management \
  -Dapp.version=1.8.5 \
  -Dcom.sun.jndi.ldap.connect.pool=false \
  -Dspring.rabbitmq.listener.simple.concurrency=3 \
  -Dspring.rabbitmq.listener.simple.max-concurrency=10 \
  -jar ${SB_BASE}/order-management/target/order-management.jar

Restart=on-failure
RestartSec=15
StandardOutput=append:/var/log/order-management/stdout.log
StandardError=append:/var/log/order-management/stderr.log
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

  # ── analytics-service ────────────────────────────────────────────────────
  cat > /etc/systemd/system/analytics-service.service << EOF
[Unit]
Description=TestCorp Analytics Service (Spring Boot 3.2)
After=network.target postgresql.service

[Service]
Type=simple
User=nobody
Group=nogroup
WorkingDirectory=${SB_BASE}/analytics-service

Environment="JAVA_HOME=${JAVA_HOME_17}"
Environment="SPRING_PROFILES_ACTIVE=prod"
Environment="SERVER_PORT=8083"
Environment="MANAGEMENT_PORT=8093"
Environment="SPRING_DATASOURCE_URL=jdbc:postgresql://localhost:5432/analytics"
Environment="SPRING_DATASOURCE_USERNAME=testapp"
Environment="SPRING_DATASOURCE_PASSWORD=testpass123"
Environment="MAIL_HOST=smtp.internal"
Environment="MAIL_PORT=587"
Environment="MAIL_USER=analytics@testcorp.internal"
Environment="MAIL_PASSWORD=MailSecure!2024"
Environment="ES_HOSTS=https://elasticsearch.internal:9200"
Environment="ES_USER=analytics_svc"
Environment="ES_PASSWORD=ElasticSecure!2024"
Environment="LOG_DIR=/var/log/analytics-service"

ExecStart=${JAVA_HOME_17}/bin/java \
  -Xms256m \
  -Xmx512m \
  -XX:MetaspaceSize=128m \
  -XX:MaxMetaspaceSize=256m \
  -XX:+UseG1GC \
  -XX:+HeapDumpOnOutOfMemoryError \
  -Djava.security.egd=file:/dev/./urandom \
  -Dfile.encoding=UTF-8 \
  -Dapp.environment=production \
  -Dapp.service.name=analytics-service \
  -Dapp.elasticsearch.truststore=/etc/ssl/test-apps/keystore.jks \
  -Dapp.elasticsearch.truststorePassword=keystorePass123 \
  -Dapp.reporting.outputRoot=/var/reports/analytics \
  -jar ${SB_BASE}/analytics-service/target/analytics-service.jar

Restart=on-failure
RestartSec=15
StandardOutput=append:/var/log/analytics-service/stdout.log
StandardError=append:/var/log/analytics-service/stderr.log

[Install]
WantedBy=multi-user.target
EOF

  # ── tomcat-crm ───────────────────────────────────────────────────────────
  cat > /etc/systemd/system/tomcat-crm.service << EOF
[Unit]
Description=Tomcat CRM Instance (port 8090/8443)
After=network.target postgresql.service

[Service]
Type=forking
User=nobody
Group=nogroup
Environment="JAVA_HOME=${JAVA_HOME_17}"
Environment="CATALINA_HOME=${APPS_BASE}/tomcat-instances/tomcat-crm"
Environment="CATALINA_BASE=${APPS_BASE}/tomcat-instances/tomcat-crm"
Environment="CATALINA_PID=${APPS_BASE}/tomcat-instances/tomcat-crm/tomcat.pid"
PIDFile=${APPS_BASE}/tomcat-instances/tomcat-crm/tomcat.pid
ExecStart=${APPS_BASE}/tomcat-instances/tomcat-crm/bin/startup.sh
ExecStop=${APPS_BASE}/tomcat-instances/tomcat-crm/bin/shutdown.sh
Restart=on-failure
RestartSec=20
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

  # ── tomcat-legacy ────────────────────────────────────────────────────────
  cat > /etc/systemd/system/tomcat-legacy.service << EOF
[Unit]
Description=Tomcat Legacy Portal Instance (port 9090)
After=network.target

[Service]
Type=forking
User=nobody
Group=nogroup
Environment="JAVA_HOME=${JAVA_HOME_11}"
Environment="CATALINA_HOME=${APPS_BASE}/tomcat-instances/tomcat-legacy"
Environment="CATALINA_BASE=${APPS_BASE}/tomcat-instances/tomcat-legacy"
Environment="CATALINA_PID=${APPS_BASE}/tomcat-instances/tomcat-legacy/tomcat.pid"
PIDFile=${APPS_BASE}/tomcat-instances/tomcat-legacy/tomcat.pid
ExecStart=${APPS_BASE}/tomcat-instances/tomcat-legacy/bin/startup.sh
ExecStop=${APPS_BASE}/tomcat-instances/tomcat-legacy/bin/shutdown.sh
Restart=on-failure
RestartSec=20

[Install]
WantedBy=multi-user.target
EOF

  # ── jws-payments ─────────────────────────────────────────────────────────
  cat > /etc/systemd/system/jws-payments.service << EOF
[Unit]
Description=JBoss Web Server 5 — Payment Processing (port 7080/7443)
After=network.target

[Service]
Type=forking
User=nobody
Group=nogroup
EnvironmentFile=/etc/sysconfig/jws5-tomcat
Environment="CATALINA_PID=${APPS_BASE}/tomcat-instances/jws-payments/jws.pid"
PIDFile=${APPS_BASE}/tomcat-instances/jws-payments/jws.pid
ExecStart=${APPS_BASE}/tomcat-instances/jws-payments/bin/startup.sh
ExecStop=${APPS_BASE}/tomcat-instances/jws-payments/bin/shutdown.sh
Restart=on-failure
RestartSec=20

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  success "Systemd services registered"
}

# =============================================================================
# 12. Create log dirs and start all services
# =============================================================================
start_all_services() {
  banner "Starting all services"
  local DIRS=(
    /var/log/inventory-service /var/log/order-management
    /var/log/analytics-service /var/log/tomcat-crm
    /var/log/tomcat-legacy /var/log/jws-payments
    /var/data/crm-uploads /var/data/portal /var/data/order-exports
    /var/reports/analytics/daily /var/reports/analytics/weekly
    /var/reports/crm /var/reports/orders /var/reports/legacy
    /opt/testcorp/templates /opt/testcorp/report-templates
  )
  for d in "${DIRS[@]}"; do mkdir -p "$d"; done

  # Set ownership to nobody (matches service User=nobody)
  chown -R nobody:nogroup /var/log/inventory-service \
    /var/log/order-management /var/log/analytics-service \
    /var/log/tomcat-crm /var/log/tomcat-legacy /var/log/jws-payments \
    /var/data 2>/dev/null || true

  for svc in inventory-service order-management analytics-service \
             tomcat-crm tomcat-legacy jws-payments; do
    info "Starting ${svc}..."
    systemctl enable "${svc}" 2>/dev/null || true
    systemctl start  "${svc}" 2>/dev/null || warn "  ${svc} failed to start (may need dependencies)"
    sleep 2
  done
}

# =============================================================================
# 13. Verification
# =============================================================================
verify_all() {
  banner "Verification"
  sleep 10  # Allow apps to initialise

  local ALL_OK=true
  local CHECK=(
    "inventory-service:8081:/inventory/api/v1/products/health"
    "order-management:8082:/orders/api/v2/orders/health"
    "analytics-service:8083:/analytics/api/v1/analytics/health"
    "tomcat-crm:8090:/reporting/"
    "tomcat-legacy:9090:/portal/"
    "jws-payments:7080:/payments/"
  )

  printf "\n%-24s %-10s %-10s %s\n" "Service" "Port" "Status" "Details"
  printf "%-24s %-10s %-10s %s\n" "──────────────────────" "──────" "──────" "───────────"

  for entry in "${CHECK[@]}"; do
    IFS=: read -r name port path <<< "$entry"
    local status
    local details
    if systemctl is-active --quiet "$name" 2>/dev/null; then
      status="${GREEN}running${NC}"
      http_code=$(curl -sk -o /dev/null -w "%{http_code}" \
        "http://localhost:${port}${path}" --max-time 5 2>/dev/null || echo "???")
      details="HTTP ${http_code}"
    else
      status="${RED}stopped${NC}"
      ALL_OK=false
      details="$(systemctl status $name 2>&1 | grep -m1 'Active:' | sed 's/.*Active://')"
    fi
    printf "%-24s %-10s $(echo -e $status)%-8s %s\n" "$name" "$port" "" "$details"
  done

  echo ""
  info "Java processes visible to scanner:"
  ps aux | grep -E '(java|catalina)' | grep -v grep | \
    awk '{printf "  PID %-6s %s\n", $2, substr($0, index($0,$11), 80)}'

  if $ALL_OK; then
    success "\n✓ All 6 apps running — VM ready for vm2openshift scanning!"
  else
    warn "\nSome apps not running — check logs in /var/log/"
    warn "Run: sudo bash setup-test-vm.sh --status"
  fi
}

# =============================================================================
# Write status helper
# =============================================================================
write_status_script() {
  cat > "${SCRIPT_DIR}/status.sh" << 'STATUSEOF'
#!/usr/bin/env bash
GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; NC='\033[0m'; BOLD='\033[1m'

echo -e "\n${BOLD}vm2openshift Test VM — App Status${NC}\n"
printf "%-24s %-8s %-10s %-10s %s\n" "Service" "Port" "Systemd" "HTTP" "PID"
printf "%-24s %-8s %-10s %-10s %s\n" "──────────────────────" "──────" "───────" "────" "───"

declare -A PORTS=(
  [inventory-service]="8081" [order-management]="8082" [analytics-service]="8083"
  [tomcat-crm]="8090"        [tomcat-legacy]="9090"    [jws-payments]="7080"
)
declare -A PATHS=(
  [inventory-service]="/inventory/api/v1/products/health"
  [order-management]="/orders/api/v2/orders/health"
  [analytics-service]="/analytics/api/v1/analytics/health"
  [tomcat-crm]="/reporting/" [tomcat-legacy]="/portal/" [jws-payments]="/payments/"
)

for svc in inventory-service order-management analytics-service \
           tomcat-crm tomcat-legacy jws-payments; do
  port="${PORTS[$svc]}"
  path="${PATHS[$svc]}"
  if systemctl is-active --quiet "$svc" 2>/dev/null; then
    sd="${GREEN}active${NC}"
  else
    sd="${RED}stopped${NC}"
  fi
  http=$(curl -sk -o /dev/null -w "%{http_code}" \
    "http://localhost:${port}${path}" --max-time 3 2>/dev/null || echo "---")
  pid=$(pgrep -f "$(systemctl cat $svc 2>/dev/null | grep ExecStart | head -1 | awk '{print $NF}')" 2>/dev/null | head -1 || echo "—")
  printf "%-24s %-8s $(echo -e $sd)%-10s %-10s %s\n" "$svc" "$port" "" "HTTP $http" "${pid:-—}"
done

echo ""
echo "Ports in use:"
ss -tlnp 2>/dev/null | grep -E ':(7080|7443|8081|8082|8083|8090|8091|8092|8093|8443|9090|9443)\b' | \
  awk '{print "  " $4}' | sort || \
  netstat -tlnp 2>/dev/null | grep -E ':(7080|7443|8081|8082|8083|8090|8091|8092|8093|8443|9090|9443) ' | \
  awk '{print "  " $4}' | sort
STATUSEOF
  chmod +x "${SCRIPT_DIR}/status.sh"
}

# =============================================================================
# Main execution
# =============================================================================
main() {
  banner "vm2openshift Test VM Setup"
  echo "Log: $LOG_FILE"

  if [[ "$BUILD_ONLY" == "false" ]]; then
    install_prerequisites
  fi

  install_tomcat_base

  banner "Building WAR Applications"
  mkdir -p "$APPS_BASE/war-apps"
  build_crm_war
  build_reporting_war
  build_legacy_portal_war
  build_payments_war

  banner "Building Spring Boot Applications"
  mkdir -p "$APPS_BASE/spring-apps"
  build_spring_boot_apps

  banner "Configuring Tomcat Instances"
  mkdir -p "$APPS_BASE/tomcat-instances"
  setup_tomcat_crm
  setup_tomcat_legacy
  setup_jws

  create_systemd_services
  write_status_script
  start_all_services
  verify_all

  echo ""
  success "═══════════════════════════════════════════════════"
  success " Test VM setup complete!"
  success ""
  success " Scan this VM with:"
  success "   python main.py migrate \\"
  success "     --host $(hostname -I | awk '{print $1}') \\"
  success "     --namespace testmig \\"
  success "     --output-dir ./output"
  success ""
  success " Or locally (this machine):"
  success "   sudo python main.py migrate \\"
  success "     --namespace testmig --output-dir ./output"
  success "═══════════════════════════════════════════════════"
}

main "$@"
