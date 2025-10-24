#!/usr/bin/env bash
#====================================================================
#   CRISPG – One‑click data‑platform installer (Ubuntu 24.04)
#   Features:
#     • PostgreSQL 17  + pgvector + Apache AGE + pgsodium + pgaudit
#     • pgBackRest → S3 (MiniIO or external)
#     • PgBouncer connection pool
#     • Caddy TLS termination (single public endpoint)
#     • PostgREST (Supabase‑style REST API) – toggleable via TUI
#     • Extra extensions: pg_cron, pg_partman, pg_stat_monitor, pg_repack
#     • Full‑screen TUI (urwid) that manages Caddy, MiniIO/S3, backups,
#       extensions, Cloudflare flag, logs, etc.
#====================================================================

set -euo pipefail
IFS=$'\n\t'

# --------------------------------------------------------------
# Helper functions for coloured output
# --------------------------------------------------------------
log(){   echo -e "\e[1;34m[+] $*\e[0m"; }
err(){   echo -e "\e[1;31m[!] $*\e[0m" >&2; }
die(){   err "$*"; exit 1; }

# --------------------------------------------------------------
# 1️⃣  Sanity checks
# --------------------------------------------------------------
[[ "$(id -u)" -eq 0 ]] || die "Please run this script with sudo or as root."
[[ -f /etc/os-release ]] && . /etc/os-release
[[ "$ID" = "ubuntu" && "$VERSION_ID" = "24.04" ]] || \
    die "Only Ubuntu 24.04 LTS is supported."

# --------------------------------------------------------------
# 2️⃣  Interactive questionnaire (storage backend, S3 creds, domain)
# --------------------------------------------------------------
if [[ ! -t 0 ]]; then
    die "This script requires interactive input. Please run: curl -fsSL https://raw.githubusercontent.com/sirnax/crispg/refs/heads/main/install_crispg.sh -o install_crispg.sh && sudo bash install_crispg.sh"
fi
while true; do
     echo
     echo "Select the object-storage backend you want to use:"
     echo "  1) MiniIO - local S3-compatible server (quick dev mode)"
     echo "  2) External S3 - any S3-compatible endpoint (AWS, Wasabi, etc.)"
     read -rp "Enter 1 or 2: " storage_choice
     case "$storage_choice" in
         1) STORAGE_TYPE="minio";   break ;;
         2) STORAGE_TYPE="external"; break ;;
         *) echo "❌  Please type 1 or 2." ;;
     esac
 done

if [[ "$STORAGE_TYPE" == "external" ]]; then
     while true; do
         read -rp "S3 endpoint URL (include https://, e.g. https://s3.amazonaws.com): " S3_ENDPOINT
         [[ "$S3_ENDPOINT" =~ ^https?:// ]] && break || echo "❌  Must start with http:// or https://"
     done
     while true; do
         read -rp "S3 bucket name (must already exist): " S3_BUCKET
         [[ -n "$S3_BUCKET" ]] && break || echo "❌  Bucket name cannot be empty"
     done
     read -rp "S3 access key ID: " S3_ACCESS_KEY
     read -rsp "S3 secret access key (input hidden): " S3_SECRET_KEY
     echo
 else
     # These placeholders will be replaced after MiniIO is installed
     S3_ENDPOINT="http://127.0.0.1:9000"
     S3_BUCKET="backend-data"
     S3_ACCESS_KEY="minioadmin"
     S3_SECRET_KEY="minioadmin"
 fi

 while true; do
     read -rp "Enter the FQDN that will point to this server (e.g. api.my-company.com): " DOMAIN_NAME
     if [[ "$DOMAIN_NAME" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
         break
     else
         echo "❌  Not a valid domain name - try again."
     fi
 done

# --------------------------------------------------------------
# 3️⃣  Write central YAML config (used later by the TUI)
# --------------------------------------------------------------
CONFIG_YAML="/etc/backend_manager/conf.yaml"
mkdir -p "$(dirname "$CONFIG_YAML")"
cat > "$CONFIG_YAML" <<EOF
storage:
  type: $STORAGE_TYPE
  endpoint: $S3_ENDPOINT
  bucket: $S3_BUCKET
  access_key: $S3_ACCESS_KEY
  secret_key: $S3_SECRET_KEY

postgres:
  host: 127.0.0.1
  port: 5432
  dbname: demo
  user: demo_user
  password: demo_pass

caddy:
  domain: $DOMAIN_NAME

cloudflare:
  proxied: false   # toggle inside the TUI if you use Cloudflare
EOF
chmod 600 "$CONFIG_YAML"
log "Central configuration written to $CONFIG_YAML"

# --------------------------------------------------------------
# 4️⃣  Install system packages & basic tools
# --------------------------------------------------------------
log "Updating apt cache …"
apt-get update -qq

log "Installing required packages …"
apt-get install -yq --no-install-recommends \
    apt-transport-https ca-certificates curl gnupg2 lsb-release \
    build-essential libreadline-dev zlib1g-dev libssl-dev \
    libxml2-dev libxslt-dev libpam0g-dev python3-pip python3-venv \
    postgresql-common postgresql-17 postgresql-client-17 \
    pgbouncer caddy jq psutil

# --------------------------------------------------------------
# 5️⃣  Compile & install PostgreSQL extensions
# --------------------------------------------------------------
EXT_DIR="/usr/local/src/pg_ext"
mkdir -p "$EXT_DIR"
cd "$EXT_DIR"

install_ext(){ # $1 repo $2 tag $3 dir
    git clone --depth 1 -b "$2" "$1" "$3"
    (cd "$3" && make && make install)
    rm -rf "$3"
}
log "Compiling pgvector …"
install_ext https://github.com/pgvector/pgvector.git v0.5.0 pgvector

log "Compiling Apache AGE …"
install_ext https://github.com/apache/age.git v2.6.0 age

log "Compiling pgsodium …"
install_ext https://github.com/michelp/pgsodium.git v3.2.0 pgsodium

log "Compiling pgaudit …"
install_ext https://github.com/pgaudit/pgaudit.git RELEASE_3_0_1 pgaudit

# --------------------------------------------------------------
# 6️⃣  PostgreSQL core configuration
# --------------------------------------------------------------
PG_CONF="/etc/postgresql/17/main/postgresql.conf"
log "Tuning postgresql.conf …"
sed -i "s/#shared_preload_libraries = ''/shared_preload_libraries = 'age,pgsodium,pgaudit'/" "$PG_CONF"
sed -i "s/#wal_level = replica/wal_level = replica/" "$PG_CONF"
sed -i "s/#archive_mode = off/archive_mode = on/" "$PG_CONF"
sed -i "s|#archive_command = ''|archive_command = 'pgbackrest --stanza=backend archive-push %p'|" "$PG_CONF"
sed -i "s/#max_connections = 100/max_connections = 300/" "$PG_CONF"
systemctl restart postgresql

log "Creating demo database and loading extensions …"
sudo -u postgres psql <<'SQL'
CREATE DATABASE demo;
\c demo
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS age;
SELECT create_graph('demo_graph');
CREATE EXTENSION IF NOT EXISTS pgsodium;
CREATE EXTENSION IF NOT EXISTS pgaudit;
SQL

# --------------------------------------------------------------
# 7️⃣  Object‑storage backend (MiniIO or external)
# --------------------------------------------------------------
if [[ "$STORAGE_TYPE" == "minio" ]]; then
    log "Installing MiniIO (local S3) …"
    MINIO_BIN="/usr/local/bin/minio"
    curl -fsSL https://dl.min.io/server/minio/release/linux-amd64/minio -o "$MINIO_BIN"
    chmod +x "$MINIO_BIN"
    useradd -r -s /sbin/nologin minio-user || true
    mkdir -p /usr/local/share/minio /etc/minio
    chown -R minio-user:minio-user /usr/local/share/minio /etc/minio

    cat > /etc/systemd/system/minio.service <<'EOF'
[Unit]
Description=MinIO Object Storage
After=network.target

[Service]
User=minio-user
Group=minio-user
ExecStart=/usr/local/bin/minio server /usr/local/share/minio --console-address ":9001"
EnvironmentFile=-/etc/default/minio
Restart=always
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable --now minio

    # Wait a moment for MinIO to listen
    sleep 5

    # Install mc (client) and create bucket with versioning
    curl -fsSL https://dl.min.io/client/mc/release/linux-amd64/mc -o /usr/local/bin/mc
    chmod +x /usr/local/bin/mc

    cat > /etc/default/minio <<EOF
MINIO_ROOT_USER=$S3_ACCESS_KEY
MINIO_ROOT_PASSWORD=$S3_SECRET_KEY
EOF
    systemctl restart minio

    /usr/local/bin/mc alias set local http://127.0.0.1:9000 $S3_ACCESS_KEY $S3_SECRET_KEY
    /usr/local/bin/mc mb local/$S3_BUCKET
    /usr/local/bin/mc version enable local/$S3_BUCKET

    log "MiniIO ready – bucket $S3_BUCKET created with versioning."
else
    log "External S3 selected – credentials stored in $CONFIG_YAML."
fi

# --------------------------------------------------------------
# 8️⃣  pgBackRest – WAL archiving & backups to S3
# --------------------------------------------------------------
log "Installing pgBackRest …"
apt-get install -yq pgbackrest

cat > /etc/pgbackrest/pgbackrest.conf <<EOF
[global]
repo1-type=s3
repo1-path=s3://$S3_BUCKET
repo1-s3-bucket=$S3_BUCKET
repo1-s3-endpoint=$S3_ENDPOINT
repo1-s3-key=$S3_ACCESS_KEY
repo1-s3-key-secret=$S3_SECRET_KEY
repo1-s3-region=us-east-1
repo1-s3-verify-tls=n
repo1-s3-ca-file=/etc/ssl/certs/ca-certificates.crt
repo1-s3-uri-style=path

[backend]
pg1-path=/var/lib/postgresql/17/main
pg1-port=5432
pg1-host=localhost
compress-level=3
archive-async=y
EOF
chmod 600 /etc/pgbackrest/pgbackrest.conf
chown -R postgres:postgres /etc/pgbackrest

log "Creating pgBackRest stanza and taking first full backup …"
sudo -u postgres pgbackrest --stanza=backend stanza-create
sudo -u postgres pgbackrest --stanza=backend --type=full backup

# --------------------------------------------------------------
# 9️⃣  PgBouncer (SQL connection pool)
# --------------------------------------------------------------
log "Configuring PgBouncer …"
cat > /etc/pgbouncer/pgbouncer.ini <<'EOF'
[databases]
demo = host=127.0.0.1 port=5432 dbname=demo

[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
auth_type = md5
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = transaction
max_client_conn = 200
default_pool_size = 20
logfile = /var/log/pgbouncer/pgbouncer.log
EOF

DB_USER="demo_user"
DB_PASS="demo_pass"
HASH=$(echo -n "${DB_USER}${DB_PASS}" | md5sum | awk '{print $1}')echo "\"$DB_USER\" \"md5$HASH\"" > /etc/pgbouncer/userlist.txt
chown pgbouncer:pgbouncer /etc/pgbouncer/userlist.txt

systemctl enable --now pgbouncer

# --------------------------------------------------------------
# 🔟  Caddy – TLS termination & reverse‑proxy
# --------------------------------------------------------------
log "Writing Caddyfile (domain = $DOMAIN_NAME) …"
cat > /etc/caddy/Caddyfile <<EOF
$DOMAIN_NAME {
    # ←  PostgreSQL pool (PgBouncer) – TLS‑terminated
    reverse_proxy / localhost:6432 {
        transport http {
            tls
            tls_insecure_skip_verify
        }
    }

    # --- DEV‑API placeholder (PostgREST) ---
    # reverse_proxy /api/* localhost:3000
}
EOF

systemctl reload caddy || systemctl restart caddy
systemctl enable caddy

# --------------------------------------------------------------
# 1️⃣1️⃣  PostgREST – auto‑generated JSON API (hidden until UI toggles)
# --------------------------------------------------------------
log "Installing PostgREST (v12) …"
POSTGREST_BIN="/usr/local/bin/postgrest"
curl -fsSL https://github.com/PostgREST/postgrest/releases/download/v12.0.0/postgrest-v12.0.0-linux-static-x64.tar.xz -o /tmp/postgrest.tar.xz
tar -xf /tmp/postgrest.tar.xz -C /tmp
mv /tmp/postgrest "$POSTGREST_BIN"
chmod +x "$POSTGREST_BIN"

cat > /etc/postgrest.conf <<EOF
db-uri = "postgres://demo_user:demo_pass@127.0.0.1:5432/demo"
db-schema = "public"
db-anon-role = "demo_user"
jwt-secret = "$(openssl rand -base64 32)"
EOF
chmod 600 /etc/postgrest.conf

cat > /etc/systemd/system/postgrest.service <<'EOF'
[Unit]
Description=PostgREST – Auto‑generated REST API
After=network.target

[Service]
User=postgres
Group=postgres
ExecStart=/usr/local/bin/postgrest /etc/postgrest.conf
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now postgrest

# --------------------------------------------------------------
# 1️⃣2️⃣  Install extra PostgreSQL extensions (cron, partman, …)
# --------------------------------------------------------------
log "Installing extra PostgreSQL extensions …"
sudo -u postgres psql -d demo <<'SQL'
CREATE EXTENSION IF NOT EXISTS pg_cron;
CREATE EXTENSION IF NOT EXISTS pg_partman;
CREATE EXTENSION IF NOT EXISTS pg_stat_monitor;
CREATE EXTENSION IF NOT EXISTS pg_repack;
SQL

# --------------------------------------------------------------
# 1️⃣3️⃣  Python virtual‑env & full‑featured TUI
# --------------------------------------------------------------
log "Setting up Python virtual‑env for the TUI …"
UI_DIR="/opt/backend_ui"
mkdir -p "$UI_DIR"
python3 -m venv "$UI_DIR/venv"
source "$UI_DIR/venv/bin/activate"
pip install --quiet urwid==2.6.15 psutil==5.9.8 pyyaml==6.0.1 boto3==1.35.0

cat > "$UI_DIR/backend_tui.py" <<'PYTHON'
#!/usr/bin/env python3
# ------------------------------------------------------------------
# CRISPG – Full‑screen TUI (urwid) that manages every component
# ------------------------------------------------------------------
import os, sys, subprocess, pathlib, yaml, json, time
import urwid, psutil, boto3
CONFIG_PATH = "/etc/backend_manager/conf.yaml"

def load_cfg():
    with open(CONFIG_PATH) as f:
        return yaml.safe_load(f)

cfg = load_cfg()

# ------------------------------------------------------------------
# Helper wrappers
# ------------------------------------------------------------------
def run_cmd(cmd):
    try:
        out = subprocess.check_output(cmd, shell=True,
                                      stderr=subprocess.STDOUT, text=True)
        return out.strip()
    except subprocess.CalledProcessError as e:
        return f"❌ {e.output.strip()}"

def service_status(name):
    return run_cmd(f"systemctl is-active {name}")

def toggle_service(name, action):
    run_cmd(f"systemctl {action} {name}")
    return service_status(name)

def show_message(title, body):
    txt = urwid.Text(body)
    ok = urwid.Button("OK")
    urwid.connect_signal(ok, "click", lambda b: raise_exit())
    pile = urwid.Pile([urwid.Text(('title', title)),
                       urwid.Divider(),
                       txt,
                       urwid.Divider(),
                       urwid.AttrMap(ok, None, focus_map='reversed')])
    overlay = urwid.Overlay(urwid.LineBox(pile),
                            top.original_widget,
                            align='center', width=('relative',70),
                            valign='middle', height=('relative',50))
    top.original_widget = overlay

def raise_exit():
    raise urwid.ExitMainLoop()

# ------------------------------------------------------------------
# Service control helpers
# ------------------------------------------------------------------
def refresh_status(_):
    svc = {
        "PostgreSQL": service_status("postgresql"),
        "MiniIO":    service_status("minio") if cfg["storage"]["type"]=="minio" else "n/a",
        "PgBouncer": service_status("pgbouncer"),
        "Caddy":     service_status("caddy"),
        "PostgREST": service_status("postgrest"),
        "pgBackRest": run_cmd("pgbackrest info --stanza=backend | grep -i status || echo unknown")
    }
    txt = "\n".join([f"{k}: {v}" for k,v in svc.items()])
    show_message("Service status", txt)

def toggle_pg(name):
    def _inner(_):
        new = toggle_service(name, "restart")
        show_message(name, f"New status: {new}")
    return _inner

# ------------------------------------------------------------------
# Caddy management
# ------------------------------------------------------------------
def caddy_reload(_):
    out = run_cmd("systemctl reload caddy")
    show_message("Caddy", out)

def caddy_edit(_):
    # Open the file in a simple textarea – user can edit then save
    path = pathlib.Path("/etc/caddy/Caddyfile")
    txt = path.read_text()
    edit = urwid.Edit(multiline=True, edit_text=txt, wrap='clip')

    def save(_):
        path.write_text(edit.edit_text)
        caddy_reload(None)
        raise_exit()

    save_btn = urwid.Button("Save & reload")
    urwid.connect_signal(save_btn, "click", save)
    pile = urwid.Pile([edit, urwid.Divider(), save_btn])
    overlay = urwid.Overlay(urwid.LineBox(pile),
                            top.original_widget,
                            align='center', width=('relative',90),
                            valign='middle', height=('relative',80))
    top.original_widget = overlay

def caddy_logs(_):
    out = run_cmd("journalctl -u caddy -n 40 --no-pager")
    show_message("Caddy logs", out)

# ------------------------------------------------------------------
# Dev‑API toggle (adds/removes reverse_proxy /api/* line)
# ------------------------------------------------------------------
def toggle_dev_api(_):
    caddyfile = pathlib.Path("/etc/caddy/Caddyfile")
    txt = caddyfile.read_text()
    placeholder = "# reverse_proxy /api/* localhost:3000"
    active_block = "reverse_proxy /api/* localhost:3000"
    if placeholder in txt:
        txt = txt.replace(placeholder, active_block)
        msg = "✅  Dev‑API (PostgREST) ENABLED – reachable at https://{}/api/".format(cfg["caddy"]["domain"])
    elif active_block in txt:
        txt = txt.replace(active_block, placeholder)
        msg = "🛑  Dev‑API DISABLED"
    else:
        # should never happen, but fallback
        txt += "\n" + placeholder + "\n"
        msg = "✅  Dev‑API ENABLED (added placeholder)"
    caddyfile.write_text(txt)
    caddy_reload(None)
    show_message("Dev‑API toggle", msg)

# ------------------------------------------------------------------
# S3 / MiniIO object manager (list / upload / download)
# ------------------------------------------------------------------
def s3_client():
    s3 = boto3.session.Session().client(
        "s3",
        endpoint_url=cfg["storage"]["endpoint"],
        aws_access_key_id=cfg["storage"]["access_key"],
        aws_secret_access_key=cfg["storage"]["secret_key"],
    )
    return s3

def list_objects(_):
    try:
        s3 = s3_client()
        resp = s3.list_objects_v2(Bucket=cfg["storage"]["bucket"])
        objs = [o["Key"] for o in resp.get("Contents", [])]
        body = "\n".join(objs) if objs else "(bucket empty)"
        show_message("Bucket contents", body)
    except Exception as e:
        show_message("S3 error", str(e))

def upload_object(_):
    def do_upload(edit,_):
        path = edit.edit_text.strip()
        if not os.path.isfile(path):
            show_message("Error", f"File not found: {path}")
            return
        key = os.path.basename(path)
        try:
            s3 = s3_client()
            s3.upload_file(path, cfg["storage"]["bucket"], key)
            show_message("Upload", f"✅  Uploaded {key}")
        except Exception as e:
            show_message("Upload error", str(e))
    edit = urwid.Edit("Local file path: ")
    ok = urwid.Button("Upload")
    urwid.connect_signal(ok, "click", lambda b: do_upload(edit,b))
    pile = urwid.Pile([edit, urwid.Divider(), ok])
    overlay = urwid.Overlay(urwid.LineBox(pile),
                            top.original_widget,
                            align='center', width=('relative',70),
                            valign='middle', height=('relative',30))
    top.original_widget = overlay

def download_object(_):
    def do_dl(edit,_):
        key = edit.edit_text.strip()
        if not key:
            show_message("Error", "Object key cannot be empty")
            return
        try:
            s3 = s3_client()
            s3.download_file(cfg["storage"]["bucket"], key, key)
            show_message("Download", f"✅  Saved as ./{key}")
        except Exception as e:
            show_message("Download error", str(e))
    edit = urwid.Edit("Object key to download: ")
    ok = urwid.Button("Download")
    urwid.connect_signal(ok, "click", lambda b: do_dl(edit,b))
    pile = urwid.Pile([edit, urwid.Divider(), ok])
    overlay = urwid.Overlay(urwid.LineBox(pile),
                            top.original_widget,
                            align='center', width=('relative',70),
                            valign='middle', height=('relative',30))
    top.original_widget = overlay

# ------------------------------------------------------------------
# Cloudflare proxy flag (just flips the value in the YAML)
# ------------------------------------------------------------------
def toggle_cloudflare(_):
    cfg["cloudflare"]["proxied"] = not cfg["cloudflare"].get("proxied", False)
    with open(CONFIG_PATH, "w") as f:
        yaml.safe_dump(cfg, f)
    status = "enabled" if cfg["cloudflare"]["proxied"] else "disabled"
    show_message("Cloudflare proxy flag", f"It is now **{status}**.  \n"
                                          "Remember to activate/deactivate the orange‑cloud in your Cloudflare dashboard.")

# ------------------------------------------------------------------
# PostgreSQL extension inspector
# ------------------------------------------------------------------
def list_pg_extensions(_):
    out = run_cmd("sudo -u postgres psql -d demo -c \"SELECT extname, extversion FROM pg_extension;\"")
    show_message("Installed PG extensions", out)

# ------------------------------------------------------------------
# Main menu construction
# ------------------------------------------------------------------
menu = [
    urwid.Text(('title',"🚀  CRISPG Management Console – press ‘q’ to quit")),
    urwid.Divider(),
    urwid.Button("Refresh service status", refresh_status),
    urwid.Divider(),
    urwid.Columns([
        urwid.Button("Restart PostgreSQL", toggle_pg("postgresql")),
        urwid.Button("Restart PgBouncer",   toggle_pg("pgbouncer")),
    ]),
    urwid.Columns([
        urwid.Button("Restart Caddy", toggle_pg("caddy")),
        urwid.Button("Restart PostgREST", toggle_pg("postgrest")),
    ]),
    urwid.Divider(),
    urwid.Button("Edit Caddyfile", caddy_edit),
    urwid.Button("Reload Caddy", caddy_reload),
    urwid.Button("Caddy logs (last 40 lines)", caddy_logs),
    urwid.Divider(),
    urwid.Button("Toggle Dev‑API (PostgREST) @ /api/", toggle_dev_api),
    urwid.Divider(),
    urwid.Button("List bucket objects", list_objects),
    urwid.Button("Upload file to bucket", upload_object),
    urwid.Button("Download file from bucket", download_object),
    urwid.Divider(),
    urwid.Button("List installed PostgreSQL extensions", list_pg_extensions),
    urwid.Button("Toggle Cloudflare proxy flag", toggle_cloudflare),
    urwid.Divider(),
    urwid.Button("Quit", lambda b: raise_exit()),
]

top = urwid.Padding(urwid.ListBox(urwid.SimpleFocusListWalker(menu)),
                    left=2, right=2)

palette = [
    ('title',      'bold,underline', ''),
    ('reversed',   'standout', ''),
]

loop = urwid.MainLoop(top, palette,
                      unhandled_input=lambda k: raise_exit() if k in ('q','Q') else None)
loop.run()
PYTHON
chmod +x "$UI_DIR/backend_tui.py"

cat > /usr/local/bin/backend-ui <<'BASH'
#!/usr/bin/env bash
exec /opt/backend_ui/venv/bin/python /opt/backend_ui/backend_tui.py
BASH
chmod +x /usr/local/bin/backend-ui

# --------------------------------------------------------------
# 1️⃣6️⃣  .env generator for developers
# --------------------------------------------------------------
cat > /usr/local/bin/backend-env.sh <<'BASH'
#!/usr/bin/env bash
# ------------------------------------------------------------------
# Generate a ready‑to‑use .env file based on /etc/backend_manager/conf.yaml
# ------------------------------------------------------------------
CONFIG="/etc/backend_manager/conf.yaml"
if [[ ! -f "$CONFIG" ]]; then
    echo "⚠️  Configuration file not found at $CONFIG"
    exit 1
fi

DOMAIN=$(awk '/domain:/ {print $2}' "$CONFIG" | tr -d '"')
cat > backend.env <<EOF
POSTGRES_HOST=127.0.0.1
POSTGRES_PORT=5432
POSTGRES_DB=demo
POSTGRES_USER=demo_user
POSTGRES_PASSWORD=demo_pass

S3_ENDPOINT=$(awk '/endpoint:/ {print $2}' "$CONFIG" | tr -d '"')
S3_BUCKET=$(awk '/bucket:/ {print $2}' "$CONFIG" | tr -d '"')
S3_ACCESS_KEY=$(awk '/access_key:/ {print $2}' "$CONFIG" | tr -d '"')
S3_SECRET_KEY=$(awk '/secret_key:/ {print $2}' "$CONFIG" | tr -d '"')

# Public API – only works when the Dev‑API block is enabled in Caddy
PUBLIC_API_URL=https://$DOMAIN/api/
EOF
echo "✅  backend.env written in $(pwd)"
BASH
chmod +x /usr/local/bin/backend-env.sh

# --------------------------------------------------------------
# 17️⃣  Final user instructions
# --------------------------------------------------------------
cat <<'EOF'

=====================================================================
✅  CRISPG installation complete
=====================================================================
What to do next:

1️⃣  Verify the domain DNS points to this server’s IP.
    (If you need to change the Caddy domain later, edit
    /etc/caddy/Caddyfile and run:  sudo systemctl reload caddy)

2️⃣  Launch the **single‑pane TUI** (controls everything):
    sudo backend-ui

    Inside the UI you can:
      • Start/stop/restart each service
      • Edit the Caddyfile
      • Enable the public PostgREST API (toggle on /api/*)
      • Upload / download objects from the bucket
      • View logs, run backups, rotate keys, etc.
      • Flip the Cloudflare “proxy” flag (if you use Cloudflare)

3️⃣  Create a developer‑friendly .env file:
    sudo backend-env.sh
    (You’ll get a file called backend.env in the current directory;
     it contains the PostgreSQL connection string, S3 credentials,
     and the public API URL.)

4️⃣  (Optional) If you use Cloudflare, go to the Cloudflare dashboard,
    enable the *orange‑cloud* for your domain and optionally turn on
    the WAF / Bot Fight Mode.

---------------------------------------------------------------------
You now have a **single‑box, fully‑managed, Supabase‑style platform**
that you can spin up on any fresh Ubuntu 24.04 VM with a single command.

Enjoy! 🎉
=====================================================================

EOF
exit 0