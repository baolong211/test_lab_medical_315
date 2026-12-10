#!/usr/bin/env bash
set -euo pipefail

# Chuẩn bị chứng chỉ TLS nội bộ trong /etc/patroni/certs (tránh lỗi sticky-bit /tmp và quyền NTFS)
mkdir -p /etc/patroni/certs /etc/pgbackrest /var/lib/postgresql/data /var/log/pgbackrest
if [[ -f /certs-ro/pg-prod.crt && -f /certs-ro/pg-prod.key && -f /certs-ro/root_ca.crt ]]; then
  cp -f /certs-ro/pg-prod.crt /etc/patroni/certs/server.crt
  cp -f /certs-ro/pg-prod.key /etc/patroni/certs/server.key
  cp -f /certs-ro/root_ca.crt /etc/patroni/certs/root_ca.crt
  chown -R postgres:postgres /etc/patroni/certs
  chmod 0644 /etc/patroni/certs/server.crt /etc/patroni/certs/root_ca.crt
  chmod 0600 /etc/patroni/certs/server.key
fi
chown -R postgres:postgres /var/lib/postgresql/data /var/log/pgbackrest /etc/pgbackrest
chmod 0700 /var/lib/postgresql/data

PATRONI_SCOPE="${PATRONI_SCOPE:-his-prod-pg}"
PATRONI_NAME="${PATRONI_NAME:?Thiếu PATRONI_NAME}"
NODE_IP="${NODE_IP:?Thiếu NODE_IP}"
ETCD_HOSTS="${ETCD_HOSTS:?Thiếu ETCD_HOSTS}"
PG_SUPERUSER_PASS="${PG_SUPERUSER_PASS:?Thiếu PG_SUPERUSER_PASS}"
PG_REPL_PASS="${PG_REPL_PASS:?Thiếu PG_REPL_PASS}"
PG_REWIND_PASS="${PG_REWIND_PASS:-$PG_SUPERUSER_PASS}"
SYNC_MODE="${SYNC_MODE:-true}"
STANDBY_HOST="${STANDBY_HOST:-}"
STANDBY_PORT="${STANDBY_PORT:-5432}"

# Cấu hình pgBackRest 3-2-1 (AES-256 CMK tự quản) nếu bật BACKUP_ENABLED=true
BACKUP_ENABLED="${BACKUP_ENABLED:-false}"
BACKUP_STANZA="${BACKUP_STANZA:-his-prod}"
ARCHIVE_YAML=""
if [[ "${BACKUP_ENABLED}" == "true" ]]; then
  S3_ACCESS_KEY="${S3_ACCESS_KEY:?Thiếu S3_ACCESS_KEY}"
  S3_SECRET_KEY="${S3_SECRET_KEY:?Thiếu S3_SECRET_KEY}"
  BACKUP_CIPHER_PASS="${BACKUP_CIPHER_PASS:?Thiếu BACKUP_CIPHER_PASS}"
  S3_REPO1_ENDPOINT="${S3_REPO1_ENDPOINT:?Thiếu S3_REPO1_ENDPOINT}"
  S3_REPO1_BUCKET="${S3_REPO1_BUCKET:-his-backups-a}"
  S3_REPO2_ENDPOINT="${S3_REPO2_ENDPOINT:-}"
  S3_REPO2_BUCKET="${S3_REPO2_BUCKET:-his-backups-b}"

  rm -f /etc/pgbackrest/pgbackrest.conf
  cat > /etc/pgbackrest/pgbackrest.conf <<EOF
[global]
process-max=2
start-fast=y
log-level-console=warn
log-level-file=info

repo1-type=s3
repo1-path=/pgbackrest
repo1-s3-bucket=${S3_REPO1_BUCKET}
repo1-s3-endpoint=${S3_REPO1_ENDPOINT}
repo1-s3-region=us-east-1
repo1-s3-key=${S3_ACCESS_KEY}
repo1-s3-key-secret=${S3_SECRET_KEY}
repo1-s3-uri-style=path
repo1-s3-verify-tls=n
repo1-cipher-type=aes-256-cbc
repo1-cipher-pass=${BACKUP_CIPHER_PASS}
repo1-retention-full=5
repo1-retention-diff=7
EOF

  if [[ -n "${S3_REPO2_ENDPOINT}" ]]; then
    cat >> /etc/pgbackrest/pgbackrest.conf <<EOF

repo2-type=s3
repo2-path=/pgbackrest
repo2-s3-bucket=${S3_REPO2_BUCKET}
repo2-s3-endpoint=${S3_REPO2_ENDPOINT}
repo2-s3-region=us-east-1
repo2-s3-key=${S3_ACCESS_KEY}
repo2-s3-key-secret=${S3_SECRET_KEY}
repo2-s3-uri-style=path
repo2-s3-verify-tls=n
repo2-cipher-type=aes-256-cbc
repo2-cipher-pass=${BACKUP_CIPHER_PASS}
repo2-retention-full=5
repo2-retention-diff=7
EOF
  fi

  cat >> /etc/pgbackrest/pgbackrest.conf <<EOF

[${BACKUP_STANZA}]
pg1-path=/var/lib/postgresql/data
pg1-port=5432
pg1-user=postgres
EOF

  chown postgres:postgres /etc/pgbackrest/pgbackrest.conf
  chmod 0640 /etc/pgbackrest/pgbackrest.conf

  ARCHIVE_YAML=$(cat <<EOF
        archive_mode: "on"
        archive_timeout: 30
        archive_command: "pgbackrest --stanza=${BACKUP_STANZA} archive-push %p"
EOF
)
fi

# Sinh danh sách etcd3 hosts dạng YAML
ETCD_YAML=""
IFS=',' read -ra ETCD_ARR <<< "${ETCD_HOSTS}"
for h in "${ETCD_ARR[@]}"; do
  ETCD_YAML="${ETCD_YAML}    - ${h}"$'\n'
done

STANDBY_BLOCK=""
if [[ -n "${STANDBY_HOST}" ]]; then
  STANDBY_BLOCK=$(cat <<EOF
    standby_cluster:
      host: ${STANDBY_HOST}
      port: ${STANDBY_PORT}
      create_replica_methods:
        - basebackup
EOF
)
fi

rm -f /etc/patroni/patroni.yml
cat > /etc/patroni/patroni.yml <<EOF
scope: ${PATRONI_SCOPE}
namespace: /service/
name: ${PATRONI_NAME}

restapi:
  listen: 0.0.0.0:8008
  connect_address: ${NODE_IP}:8008

etcd3:
  hosts:
${ETCD_YAML}
bootstrap:
  dcs:
    ttl: 15
    loop_wait: 5
    retry_timeout: 5
    maximum_lag_on_failover: 1048576
    synchronous_mode: ${SYNC_MODE}
    synchronous_mode_strict: ${SYNC_MODE}
    synchronous_node_count: 1
${STANDBY_BLOCK}
    postgresql:
      use_pg_rewind: true
      use_slots: true
      parameters:
        wal_level: replica
        wal_log_hints: "on"
        hot_standby: "on"
        max_wal_senders: 10
        max_replication_slots: 10
        max_connections: 150
${ARCHIVE_YAML}
        ssl: "on"
        ssl_cert_file: /etc/patroni/certs/server.crt
        ssl_key_file: /etc/patroni/certs/server.key
        ssl_ca_file: /etc/patroni/certs/root_ca.crt
        shared_preload_libraries: pgaudit
        pgaudit.log: "ddl,write,role"
        password_encryption: scram-sha-256
      pg_hba:
        - local all all trust
        - hostssl all his_app 172.16.0.0/16 scram-sha-256
        - hostssl all postgres 172.16.0.0/16 scram-sha-256
        - hostssl replication replicator 172.16.0.0/16 scram-sha-256
        - host all postgres 127.0.0.1/32 scram-sha-256
        - host replication replicator 127.0.0.1/32 scram-sha-256

  initdb:
    - encoding: UTF8
    - data-checksums

postgresql:
  listen: 0.0.0.0:5432
  connect_address: ${NODE_IP}:5432
  data_dir: /var/lib/postgresql/data
  bin_dir: /usr/lib/postgresql/16/bin
  authentication:
    replication:
      username: replicator
      password: ${PG_REPL_PASS}
    superuser:
      username: postgres
      password: ${PG_SUPERUSER_PASS}
    rewind:
      username: postgres
      password: ${PG_REWIND_PASS}

tags:
  nofailover: false
  noloadbalance: false
  clonefrom: false
  nosync: false
EOF

chown postgres:postgres /etc/patroni/patroni.yml
exec gosu postgres /opt/patroni-venv/bin/patroni /etc/patroni/patroni.yml
