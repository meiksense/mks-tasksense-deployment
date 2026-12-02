# certs

Anything in this directory is visible inside the application containers (app,
sync, worker, migrate) at `/certs`, read-only. It is mounted by
`docker-compose.yml` and ships empty.

Put your internal CA here when anything TaskSense connects to uses a
certificate your organisation issued — your own PostgreSQL over TLS, the SMTP
relay, the OIDC identity provider, an internal LLM gateway:

```bash
cp /etc/pki/ca-trust/source/anchors/corp-ca.pem compose/certs/
chmod 644 compose/certs/corp-ca.pem
```

The containers run as uid 1001, group 0: the file must be readable by them —
`644` is.

The stack sets `SSL_CERT_DIR=/certs`, so **every PEM file in this directory is
trusted in addition to the system roots**, for every outbound TLS connection
the application makes. Nothing to name in `.env` for that. A bundle with
several certificates (root plus intermediates) in one PEM file is fine.

PostgreSQL is the one connection that also names its CA itself, in
`DATABASE_URL`, by its path **inside** the container — `/certs/…`, not the
path on this host. That is the usual mistake, and it fails at first connect:

```bash
DATABASE_URL=postgres://tasksense:<pw>@pg.corp.internal:5432/tasksense?sslmode=verify-full&sslrootcert=/certs/corp-ca.pem
```

The **directory (LDAP)** CA does not go here: LDAP is configured inside the
application (Admin → Authentication), where the CA certificate is pasted as
PEM text — no file on the server, no mount, no restart.

Certificates are public by nature; private keys do not belong here. TLS for
the address users type is terminated by your reverse proxy, not by TaskSense —
see `examples/nginx.conf`.
