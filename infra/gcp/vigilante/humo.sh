#!/usr/bin/env bash
# La prueba de humo de la imagen del vigilante (DEVKIT-564): la construye y la
# usa como servicio, con peticiones HTTP reales, y como job. Necesita Docker: la
# corre el workflow `imagen-vigilante`, no las autopruebas.
# En el servicio, `curl` es un doble de las tres APIs de GCP (metadatos, Secret
# Manager y Cloud Run), puesto delante en el PATH del contenedor con un volumen.
# Uso: bash infra/gcp/vigilante/humo.sh
set -u
aqui="$(cd "$(dirname "$0")" && pwd)"
raiz="$(cd "$aqui/../../.." && pwd)"
imagen=devkit-vigilante:humo
contenedor="devkit-vigilante-humo-$$"
tmp="$(mktemp -d)"
trap 'docker rm -f "$contenedor" >/dev/null 2>&1; rm -rf "$tmp"' EXIT

fallos=0
ok() { echo "ok    $1"; }
falla() {
  echo "FALLA $1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" | sed 's/^/      /'
  fallos=1
}

docker build -t "$imagen" "$aqui" || { echo "FALLA la imagen no se construye"; exit 1; }

plataforma="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$imagen")"
if [ "$plataforma" = linux/amd64 ]; then ok "la imagen es linux/amd64"; else
  falla "plataforma de la imagen" "$plataforma"
fi

if salida="$(docker run --rm "$imagen" bash -c '
  for programa in bash curl jq git gh gcloud perl awk flock ps lighttpd; do
    command -v "$programa" || { echo "falta $programa"; exit 1; }
  done
  perl -MDigest::SHA -e 1 && gh --version && gcloud version' 2>&1)"; then
  ok "trae las herramientas que llaman la puerta y la pasada"
else
  falla "herramientas de la imagen" "$salida"
fi

# --- Como job ----------------------------------------------------------------
salida="$(docker run --rm "$imagen" bash /opt/vigilante/pasada.sh 2>&1)"
rc=$?
if [ "$rc" = 1 ] && [[ "$salida" == "devkit-vigilante: no enciendo: "* ]]; then
  ok "pasada.sh sin configuración sale con 1 y dice por qué"
else
  falla "pasada.sh sin configuración (rc=$rc)" "$salida"
fi

if salida="$(docker run --rm --network none -v "$raiz:/repo:ro" "$imagen" \
  bash /repo/infra/gcp/ciclo-test.sh 2>&1)"; then
  ok "ciclo-test.sh pasa dentro de la imagen"
else
  falla "ciclo-test.sh dentro de la imagen" "$salida"
fi

# --- Como servicio -----------------------------------------------------------
clave="clave-de-humo"
mkdir "$tmp/doble"
printf '%s' "$clave" >"$tmp/doble/clave"
cat >"$tmp/doble/curl" <<'FIN'
#!/usr/bin/env bash
salida="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) salida="$2"; shift ;;
    -w | --max-time | -H | --data) shift ;;
    http*) url="$1" ;;
  esac
  shift
done
echo "$url" >>/tmp/llamadas
case "$url" in
  http://metadata.google.internal/*) echo '{"access_token":"token-de-humo"}' ;;
  https://secretmanager.googleapis.com/*)
    printf '{"payload":{"data":"%s"}}' "$(base64 -w0 "$(dirname "$0")/clave")" ;;
  https://run.googleapis.com/*) echo '{}' ;;
  *) exit 64 ;;
esac >"$salida"
printf 200
FIN
# El contenedor corre con otro usuario: tiene que poder leer el volumen.
chmod 755 "$tmp/doble" "$tmp/doble/curl"
chmod 644 "$tmp/doble/clave"

ruta="$(docker run --rm "$imagen" printenv PATH)"
# Un puerto distinto del de la imagen: prueba que escucha en `$PORT`.
docker run -d --name "$contenedor" -p 127.0.0.1::9090 -v "$tmp/doble:/doble:ro" \
  -e PORT=9090 -e PATH="/doble:$ruta" \
  -e DEVKIT_GCP_PROJECT=p -e DEVKIT_GCP_REGION=r \
  -e DEVKIT_PUERTA_JOB=pasada -e DEVKIT_PUERTA_SECRETO_GITHUB=secreto \
  "$imagen" >/dev/null || { echo "FALLA el servicio no arranca"; exit 1; }
url="http://$(docker port "$contenedor" 9090/tcp | head -n 1)/"

# pedir <archivo del cuerpo> [opciones de curl]: imprime el código HTTP.
pedir() {
  curl -sS --max-time 30 -o /dev/null -w '%{http_code}' \
    -H 'Content-Type: application/json' -H 'X-GitHub-Event: pull_request' \
    --data-binary "@$1" "${@:2}" "$url" 2>"$tmp/error"
}
firmar() {
  printf 'X-Hub-Signature-256: sha256=%s' \
    "$(openssl dgst -sha256 -hmac "${2:-$clave}" <"$1" | awk '{print $NF}')"
}

printf '{"action":"closed","pull_request":{"merged":true}}\n' >"$tmp/cuerpo"
for _ in $(seq 30); do
  curl -sS --max-time 2 -o /dev/null "$url" 2>/dev/null && break
  sleep 1
done

# aviso <nombre> <código esperado> <archivo del cuerpo> [opciones de curl]
aviso() {
  local codigo
  codigo="$(pedir "$3" "${@:4}")"
  if [ "$codigo" = "$2" ]; then ok "$1: $2"; else
    falla "$1: esperaba $2, llegó $codigo" "$(cat "$tmp/error")"
  fi
}
# El 202 exige las dos cabeceras de GitHub: sin la firma sería 401 y sin el
# evento, 200.
aviso "aviso firmado" 202 "$tmp/cuerpo" -H "$(firmar "$tmp/cuerpo")"
aviso "aviso sin firma" 401 "$tmp/cuerpo"
aviso "aviso firmado con otra clave" 401 "$tmp/cuerpo" -H "$(firmar "$tmp/cuerpo" otra)"
# Un cuerpo grande pasa por un archivo temporal del servidor, no por memoria.
printf '{"action":"closed","pull_request":{"merged":true},"relleno":"%s"}' \
  "$(head -c 2000000 /dev/zero | tr '\0' a)" >"$tmp/grande"
aviso "aviso firmado de 2 MB" 202 "$tmp/grande" -H "$(firmar "$tmp/grande")"

llamadas="$(docker exec "$contenedor" cat /tmp/llamadas 2>&1)"
if [ "$(grep -c '^https://run\.googleapis\.com/.*/jobs/pasada:run$' <<<"$llamadas")" = 2 ]; then
  ok "solo los dos avisos firmados lanzan una pasada"
else
  falla "lanzamientos del job" "$llamadas"
fi

log="$(docker logs "$contenedor" 2>&1)"
for linea in 'devkit-puerta: lancé una pasada (pull_request)' \
  'devkit-puerta: aviso sin firma' 'devkit-puerta: la firma de GitHub no coincide'; do
  if grep -qxF "$linea" <<<"$log"; then ok "el contenedor dice: $linea"; else
    falla "falta en la salida del contenedor: $linea" "$log"
  fi
done

# Junto a puerta.sh viven otros scripts, y lighttpd ejecuta como CGI todo `.sh`:
# pedirlos por su nombre tiene que llegar igual a la puerta. Se miran solo las
# líneas nuevas: las de los avisos a la raíz ya están en el log.
base="$url"
for script in pasada.sh entorno.sh; do
  antes="$(docker logs "$contenedor" 2>&1 | wc -l)"
  url="$base$script"
  aviso "aviso firmado a /$script" 202 "$tmp/cuerpo" -H "$(firmar "$tmp/cuerpo")"
  nuevo="$(docker logs "$contenedor" 2>&1 | tail -n "+$((antes + 1))")"
  if [ "$nuevo" = 'devkit-puerta: lancé una pasada (pull_request)' ]; then
    ok "/$script lo atiende la puerta"
  else
    falla "salida del contenedor ante /$script" "$nuevo"
  fi
done

exit "$fallos"
