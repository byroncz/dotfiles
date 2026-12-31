#!/usr/bin/env bash
# Prueba del bloque de respaldo de «Recrear la VM» sin VM ni Docker: extrae de
# README.md el bloque `sh` del paso «2. Respaldar» y lo corre en un directorio
# temporal, con `docker`, `sudo` y `devkit` dobles. Cubre DEVKIT-569 (copiar
# /workspace con y sin volumen) y DEVKIT-570 (cortar en el primer fallo).
# Uso: bash infra/gcp/recrear-respaldo-test.sh
set -u
export LC_ALL=C.UTF-8 # fija el orden en que se listan las copias
aqui="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

awk '/^### 2\. Respaldar/ { s = 1; next }
     s && /^##/ && !b { exit }
     s && /^```sh$/ { b = 1; next }
     b && /^```$/ { exit }
     b' "$aqui/README.md" >"$tmp/readme.sh"
grep -q 'respaldo' "$tmp/readme.sh" ||
  { echo "FAIL no encontré el bloque sh de «2. Respaldar» en README.md"; exit 1; }

bien='respaldo: todos los comandos terminaron bien'
mal='respaldo: FALLÓ'
fallos=0
compara() {  # compara <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then echo "ok    $1"; return; fi
  echo "FAIL $1"
  printf 'esperado: %s\nobtenido: %s\nsalida del bloque:\n' "$2" "$3" | sed 's/^/      /'
  sed 's/^/        /' "$t/salida"
  fallos=1
}

# Una VM de mentira en $t, con dos proyectos: devkit y demo. `nuevo <caso>`
# la crea y rompe lo que el caso pide.
nuevo() {
  t="$tmp/$1"
  casa="$t/home"
  mkdir -p "$t/bin" "$casa/.devkit/bin" "$t/etc/default" "$t/etc/docker" "$t/capa/workspace/.git"
  local p v
  for p in devkit demo; do
    for v in claude history workspace; do
      mkdir -p "$t/volumes/$v-$p/_data"
      echo x >"$t/volumes/$v-$p/_data/f"
    done
    echo volumen >"$t/volumes/workspace-$p/_data/README.md"
    mkdir -p "$casa/.devkit/$p"
    : >"$casa/.devkit/$p/devkit.env"
  done
  : >"$casa/.devkit/demo/.env"
  : >"$t/etc/default/devkit-apagado"
  : >"$t/etc/docker/daemon.json"
  echo capa >"$t/capa/workspace/README.md"
  echo ref >"$t/capa/workspace/.git/HEAD"

  case $1 in
    sin | falla-cp) rm -r "$t/volumes/workspace-devkit" ;;
    sin-daemon) rm "$t/etc/docker/daemon.json" ;;
    falla-tar | interactiva-falla) rm -r "$t/volumes/claude-devkit" ;;
    falla-otro) rm -r "$t/volumes/history-demo" ;;
    falla-capa-otro) rm -r "$t/volumes/workspace-demo" ;;
  esac

  # `docker cp` entrega el /workspace del contenedor como tar por stdout. El de
  # demo siempre falla: solo se llega a él si demo no tiene volumen.
  cat >"$t/bin/docker" <<FIN
#!/bin/sh
case "\$1 \$2" in
  "volume inspect") test -d "$t/volumes/\$3" ;;
  "cp devkit-devkit:/workspace")
    [ $1 != falla-cp ] || { echo "docker cp: error" >&2; exit 1; }
    tar -C "$t/capa" -cf - workspace ;;
  "cp devkit-demo:/workspace") echo "docker cp: error" >&2; exit 1 ;;
esac
FIN
  printf '#!/bin/sh\nexec "$@"\n' >"$t/bin/sudo"
  cat >"$casa/.devkit/bin/devkit" <<FIN
#!/bin/sh
[ "\$1" = ls ] || exit 0
[ $1 != falla-ls ] || { echo "ls: error" >&2; exit 1; }
printf 'demo\ndevkit\n'
FIN
  chmod +x "$t/bin/"* "$casa/.devkit/bin/devkit"

  sed "s#/var/lib/docker/volumes#$t/volumes#g; s#/etc/#$t/etc/#g" "$tmp/readme.sh" >"$t/bloque.sh"
}

# en_vm <comando>...: entorno limpio, con los dobles primero en el PATH.
en_vm() {
  (cd "$t" && env -i HOME="$casa" USER="$(id -un)" LC_ALL=C.UTF-8 \
    PATH="$t/bin:$casa/.devkit/bin:$PATH" "$@")
}
corre() {  # corre <caso>: deja $rc, $ultima y $t/salida
  nuevo "$1"
  en_vm bash "$t/bloque.sh" >"$t/salida" 2>&1
  rc=$?
  ultima=$(tail -n 1 "$t/salida")
}
# Archivos de ~/respaldo en una línea, sin los que se le pasen.
copias() {
  local f lista=""
  for f in "$casa/respaldo/"*; do
    [ -e "$f" ] || continue
    f=${f##*/}
    case " $* " in *" $f "*) continue ;; esac
    lista="$lista $f"
  done
  echo "${lista# }"
}
# estado y última línea de una corrida que terminó bien o que se cortó.
termina_bien() { compara "$1: termina bien" "0 $bien" "$rc $ultima"; }
termina_mal() {
  local estado=0
  [ "$rc" -eq 0 ] || estado="distinto de 0"
  compara "$1: estado distinto de 0 y FALLÓ" "distinto de 0 $mal" "$estado ${ultima%%;*}"
}

# Listas en el orden en que las da `copias`.
antes_de_demo="apagado.conf claude.tgz daemon.json devkit.env history.tgz home.tgz workspace.tgz"
todas="apagado.conf claude-demo.tgz claude.tgz daemon.json demo.compose.env demo.devkit.env devkit.env history-demo.tgz history.tgz home.tgz workspace-demo.tgz workspace.tgz"

# DEVKIT-569: de dónde sale /workspace.
corre con
termina_bien "con volumen"
compara "con volumen: deja todas las copias" "$todas" "$(copias)"
compara "con volumen: workspace.tgz trae el volumen" "volumen" \
  "$(tar -xzOf "$casa/respaldo/workspace.tgz" ./README.md 2>&1)"

corre sin
termina_bien "sin volumen"
compara "sin volumen: deja workspace-capa.tgz y no workspace.tgz" \
  "${todas/workspace-demo.tgz workspace.tgz/workspace-capa.tgz workspace-demo.tgz}" "$(copias)"
compara "sin volumen: el contenido va bajo workspace/" \
  "workspace/ workspace/.git/ workspace/.git/HEAD workspace/README.md" \
  "$(tar -tzf "$casa/respaldo/workspace-capa.tgz" 2>&1 | LC_ALL=C sort | paste -sd ' ')"
compara "sin volumen: trae lo que había en el contenedor" "capa" \
  "$(tar -xzOf "$casa/respaldo/workspace-capa.tgz" workspace/README.md 2>&1)"

corre falla-cp
termina_mal "docker cp falla"
# El .tar vacío queda; ningún .tgz.
compara "docker cp falla: ningún .tgz" "" "$(copias workspace-capa.tar)"

# DEVKIT-570: el primer fallo corta. Cada lista excluye el archivo a medias del
# comando que falló, así que lo que queda es solo lo anterior a él.
corre falla-tar
termina_mal "tar falla"
compara "tar falla: sin copias posteriores" "workspace.tgz" "$(copias claude.tgz)"

corre falla-otro
termina_mal "tar de otro proyecto falla"
compara "tar de otro proyecto falla: sin copias posteriores" \
  "apagado.conf claude-demo.tgz claude.tgz daemon.json devkit.env history.tgz home.tgz workspace.tgz" \
  "$(copias history-demo.tgz)"

corre falla-capa-otro
termina_mal "docker cp de otro proyecto falla"
compara "docker cp de otro proyecto falla: sin copias posteriores" \
  "apagado.conf claude-demo.tgz claude.tgz daemon.json devkit.env history-demo.tgz history.tgz home.tgz workspace.tgz" \
  "$(copias capa-demo.tar)"

corre falla-ls
termina_mal "devkit ls falla"
compara "devkit ls falla: sin copias posteriores" "$antes_de_demo" "$(copias)"

corre sin-daemon
termina_bien "sin daemon.json"
compara "sin daemon.json: ningún error lo nombra" "" "$(grep daemon.json "$t/salida")"
compara "sin daemon.json: copia todo lo demás" "${todas/ daemon.json/}" "$(copias)"

# Pegado en una shell interactiva: sigue viva, con las mismas opciones, traps y
# directorio. `setsid` la separa de la terminal, para que no se detenga al
# correr en segundo plano.
for caso in interactiva-con interactiva-falla; do
  nuevo "$caso"
  {
    echo 'foto() { echo "$-"; pwd; shopt -po; trap -p; }'
    echo "foto >'$t/antes'"
    cat "$t/bloque.sh"
    echo "foto >'$t/despues'"
  } >"$t/pegado.sh"
  en_vm setsid -w bash --norc --noprofile -i <"$t/pegado.sh" >"$t/salida" 2>&1
  if [ "$caso" = interactiva-con ]; then esperado=$bien; else esperado=$mal; fi
  compara "$caso: el bloque avisa cómo terminó" "1" \
    "$(grep -c "^$esperado" "$t/salida")"
  compara "$caso: la shell sigue viva" "sí" \
    "$([ -s "$t/despues" ] && echo sí || echo no)"
  compara "$caso: la shell no cambia" "" "$(diff "$t/antes" "$t/despues" 2>&1)"
done

exit "$fallos"
