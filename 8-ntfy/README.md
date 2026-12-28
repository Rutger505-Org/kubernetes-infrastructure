# 8-ntfy

[ntfy](https://ntfy.sh) on `https://ntfy.rutgerpronk.com`: GitHub webhooks publish pushes and releases, the updaters of workstation, Fastify and workstation-connect stream them. Own server because ntfy.sh counts its daily limit per IP and GitHub's webhook IPs are shared, so it dropped a part of the notices (HTTP 429).

- **Topics**: `rutger505-*`. Anyone may read (only commit hashes and tags of public repos go in), only `NTFY_PUBLISH_TOKEN` may publish. No web app.
- **No storage**: users and access are rebuilt from the config on every start, messages stay in memory. Listeners check for updates on every reconnect, so a restart loses nothing.
- **Down** (home network, cluster): the listeners fall back to their own timers.

## Webhook

GitHub can't send an `Authorization` header, so the token goes in the URL as `auth` = base64 of `Bearer <token>` without `=`:

```
https://ntfy.rutgerpronk.com/<topic>?tpl=1&m=<urlencoded template>&auth=<base64>
```

Repo → Settings → Webhooks, content type `application/json`. Result per delivery: `gh api repos/<repo>/hooks/<id>/deliveries`.

New topic: any name starting with `rutger505-`, nothing to change here.

## Rotate the token

`tk_` plus 29 lowercase letters or digits in the secret `NTFY_PUBLISH_TOKEN`, run the deploy workflow, then put it in every webhook URL.
