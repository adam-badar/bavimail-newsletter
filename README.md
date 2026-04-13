# BaviMail Newsletter

Self-hosted newsletter using [Listmonk](https://listmonk.app/) + AWS SES. Sends from `newsletter@adambadar.com`, admin at `newsletter.adambadar.com`.

## Architecture

```
newsletter.adambadar.com (Cloudflare proxy + Origin CA)
        |
        v
Azure Container Apps (Listmonk v6.1.0)
        |
        +-- Azure PostgreSQL (shared server, separate DB)
        +-- AWS SES (SMTP relay, scoped IAM)
        +-- AWS SNS (bounce/complaint webhooks)
```

## Local Development

```bash
docker compose up -d
# Admin UI: http://localhost:9000/admin/
# Login: admin / admin
```

## Production Setup

1. Copy `.env.example` to `.env` and fill in all values
2. Run `scripts/setup.sh` for one-time infrastructure provisioning
3. Follow the DNS instructions output by the script
4. After Listmonk is accessible: run `scripts/configure.sh`
5. Verify with `scripts/smoke-test.sh`

## Deployment

Push to `main` triggers GitHub Actions: backup DB, update Container App image, run smoke test.

## Operations

- **Admin UI**: `https://newsletter.adambadar.com/admin/` (behind Cloudflare Access SSO)
- **Public signup**: `POST https://newsletter.adambadar.com/api/public/subscription`
- **Newsletter archive**: `https://newsletter.adambadar.com/archive`
- **Logs**: `az containerapp logs show --name listmonk-newsletter --resource-group rg-Bavlio`

### Upgrading Listmonk

1. Update image tag in `docker-compose.yml` and `.github/workflows/deploy.yml`
2. Push to `main` — CI takes a DB backup before the upgrade
3. Listmonk's `--upgrade` flag runs migrations automatically on container start
4. If rollback needed: restore DB from CI artifact, deploy previous image tag

### configure.sh overwrites admin changes

`configure.sh` uses Listmonk's settings API which is full-replace. Any manual changes made in the admin UI will be overwritten on next run. For persistent settings changes, update `configure.sh`.

## License

Listmonk is used unmodified under [AGPL-3.0](https://github.com/knadh/listmonk/blob/master/LICENSE). This repository contains only deployment configuration and templates.
