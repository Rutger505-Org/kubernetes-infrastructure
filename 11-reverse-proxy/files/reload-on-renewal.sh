# Caddy reads a certificate from files only when it loads its config.
trap exit TERM

loaded=$(sha256sum /certificate/tls.crt)
while true; do
  sleep "${CHECK_INTERVAL:-300}" &
  wait $!
  current=$(sha256sum /certificate/tls.crt)
  [ "$current" = "$loaded" ] && continue
  echo "certificate renewed, reloading"
  if caddy reload --force --config /etc/caddy/Caddyfile; then
    loaded=$current
  else
    echo "reload failed, trying again later" >&2
  fi
done
