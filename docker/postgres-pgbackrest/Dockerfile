FROM postgres:16

RUN apt-get update \
    && apt-get install -y --no-install-recommends pgbackrest \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /var/lib/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest /etc/pgbackrest /var/lib/postgresql/pitr_recovery \
    && chown -R postgres:postgres /var/lib/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest /etc/pgbackrest /var/lib/postgresql/pitr_recovery \
    && chmod 750 /var/lib/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest \
    && chmod 700 /var/lib/postgresql/pitr_recovery
