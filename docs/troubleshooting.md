# Troubleshooting

For SSO failures, see [OIDC troubleshooting](oidc.md). Provider outages affect new
SSO sign-ins only; existing local sessions, password fallback when enabled, and
guest uploads remain independent. Do not share callback URLs or provider tokens.

## Audit the whole deployment

[`scripts/audit-deployment.sh`](../scripts/audit-deployment.sh) checks a running
deployment end to end and prints names and verdicts, never values, so its report
is safe to share. Copy it to the server, read it, and run it from the folder that
holds your Compose files and `.env`:

```sh
sh audit-deployment.sh             # --offline skips the identity provider, Immich, GitHub and public URL checks
```

It only reads. It checks:

- **`.env`:** mode, duplicate keys (the last one wins), commented-out settings and
  names PhotoDrop doesn't read.
- **Compose files:** which files `COMPOSE_FILE` loads, override files that hard-code
  `image:` (an unloaded one too), and settings in `.env` that never reach the app.
- **Container:** whether it's out of date with the files, health, image and
  reported version, and the UID it runs as.
- **Settings:** sign-in, the identity provider's discovery document, and trusted
  proxies.
- **Secrets key:** owner, mode and length, and that it lives outside `/data`.
- **Immich targets:** version, OAuth, and the configured key's permissions, checked
  from inside the container.
- **Data and logs:** data folder ownership and free space, the startup log, and the
  public `/healthz`.

Exit status 1 means at least one `[FAIL]`. Run it with `sudo` if host-side file
checks report that they couldn't read a file.

## Safe diagnostics

Start with these commands:

```sh
docker compose ps
docker compose config --quiet
docker compose logs --tail=100 photodrop
docker compose exec --user 10001 photodrop photodrop version
curl --fail http://localhost:8080/healthz
```

Read logs privately first. Before sharing, redact credentials, presigned URLs,
cookies, tokens, administrator password, Turnstile secret, Immich API keys, guest
links/personal data and host paths as appropriate. Do not post full `docker inspect`,
expanded Compose configuration or environment dumps: they can contain secrets.

| Symptom | Check / recovery |
| --- | --- |
| Unhealthy container | Startup logs, required password, storage settings, writable data mount, port conflicts; health is not a remote provider check |
| `/data` permission error | UID/GID 10001 access, parent mount, existing file ownership; entrypoint prepares only top-level directory; do not chmod 777 |
| Sign-in failure | Password bytes/current environment, correct public origin, HTTPS Secure cookie, clock/session expiry; password rotation revokes sessions |
| Wrong guest links | BASE_URL must be the exact public origin, no subpath; recreate app after changing environment |
| CSRF/origin rejection | Use the configured origin, preserve Origin/Referer through proxy; admin needs session and CSRF token; never disable checks |
| Everyone shares rate limit | Check actual socket peer and controlled XFF chain; trust only real proxy CIDRs, not all networks |
| Closed event | Enable state/expiration; expiration never deletes originals; public link remains stable |
| Quota reached | Ready plus pending reservations count; review typed/overall/session limits and stale cleanup, which can wait on old storage credentials |
| S3 authorization failure | Scoped permissions, correct region/endpoint/path style, expired credentials, clock and conditional PUT support |
| Browser S3 PUT fails | Exact CORS origin, PUT method, Content-Type and If-None-Match headers, HTTPS, expiry; inspect without sharing signed URL |
| Historical backend unavailable | Restore matching named credentials/configuration; never repoint an existing backend key |
| Turnstile failure | Both keys, allowed public hostname, BASE_URL, fixed action, outbound HTTPS; test-key dummy hostname is not a production bypass |
| Immich connection/import error | Tested v3.4.2 API, reachable single target URL, same account, four permissions in the integration guide; retry only failed work |
| Host sees no events, or `404` for an event | Events belong to the host who created it; an administrator can move one before it has an Immich album. Check the host signed in with the expected identity |
| Old events missing after upgrade | The first admin OIDC sign-in claims host 1; sign in as the original administrator (or with the password) to see them |
| Startup error naming the secrets key file | 32 random bytes in base64 (`openssl rand -base64 32`), owner 10001, mode 400; previous keys need an active key |
| `422 immich_no_account` | The event's host has no account on that Immich server; the host links one under Account, or choose another server |
| Link result "different person" | The identity provider was signed in as someone else at the Immich step; sign out there and link again |
| Link result "subject mismatch" | PhotoDrop and Immich use different subject modes; set `PHOTODROP_IMMICH_<KEY>_LINK_MATCH=email` (needs `email_verified`) |
| Link result "didn't finish" | The host needs an existing Immich account (Auto Register off), Immich 3.4.2+, OAuth enabled, the exact redirect URI on the Immich client, and a secrets key |
| Account "needs relinking" | Immich rejected the stored key or it was replaced; relink from Account. Network errors never change this state |
| Export error | New output directory with writable parent and hard-link support, correct UID, old backend credentials, existing source objects |
| Migration error | Stop and preserve state/logs; verify target image and original migration checksums, permissions/disk space; restore backup for rollback, never edit history |

Do not delete pending rows or change storage IDs to clear an error. For ambiguous
uploads keep the page open and use failed-only retry so finalize-first recovery can
preserve identity. See [security/recovery](security.md), [storage](storage.md),
[Immich/export](export-immich.md) and [backup/restore](backup-restore.md).
