#!/usr/bin/env bash
set -euo pipefail

# Chuẩn bị chứng chỉ TLS nội bộ trong /etc/patroni/certs (tránh lỗi sticky-bit /tmp và quyền NTFS)
mkdir -p /etc/patroni/certs /var/lib/postgresql/data
if [[ -f /certs-ro/pg-prod.crt && -f /certs-ro/pg-prod.key && -f /certs-ro/root_ca.crt ]]; then
  cp -f /certs-ro/pg-prod.crt /etc/patroni/certs/server.crt
  cp -f /certs-ro/pg-prod.key /etc/patroni/certs/server.key
  cp -f /certs-ro/root_ca.crt /etc/patroni/certs/root_ca.crt
  chown -R postgres:postgres /etc/patroni/certs
  chmod 0644 /etc/patroni/certs/server.crt /etc/patroni/certs/root_ca.crt
  chmod 0600 /etc/patroni/certs/server.key
fi
chown -R postgres:postgres /var/lib/postgresql/data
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
