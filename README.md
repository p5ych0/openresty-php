# openresty-php
Openresty Server for Laravel

## Testing an image

`tests/smoke.sh` verifies a built image against what this repo's example
config and the downstream projects (`../pulse`, `../strumok`) rely on:
bundled Lua modules, the `su-exec` entrypoint, auto-ssl fallback certs,
outbound HTTPS via `resty.http`, and each project's nginx config loading
and answering `/_health/openresty`.

```bash
docker build -t p5ych0/openresty:YYYYMMDD .
tests/smoke.sh p5ych0/openresty:YYYYMMDD
```

Downstream checks are skipped if the sibling project directory is missing
(override with `PULSE_DIR=` / `STRUMOK_DIR=`).
