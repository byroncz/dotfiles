#!/usr/bin/env bash
# Autoprueba de pr-verify-correr.sh (DEVKIT-655), con un repo de juguete y un
# worktree suelto en un directorio temporal.
#
# Uso: pr-verify-correr-test.sh
set -u
aqui=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ejecutor="$aqui/pr-verify-correr.sh"
tmp=$(mktemp -d) || exit 1
tmp=$(realpath "$tmp")
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
fallos=0

check() { # check <nombre> <esperado> <obtenido>
  if [ "$2" = "$3" ]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s: esperado [%s], obtenido [%s]\n' "$1" "$2" "$3"
    fallos=1
  fi
}

# main con una función, su prueba y un archivo versionado que es un enlace hacia
# fuera; el worktree queda en HEAD suelto, como el de un PR.
repo="$tmp/repo"
git init -q "$repo"
git -C "$repo" symbolic-ref HEAD refs/heads/main
git -C "$repo" config user.email prueba@example.invalid
git -C "$repo" config user.name prueba
mkdir "$repo/lib"
printf '%s\n' 'suma() { echo $(($1 + $2)); }' '# sin usar' >"$repo/lib/suma.sh"
cat >"$repo/suite.sh" <<'EOF'
. lib/suma.sh
[ "$(suma 2 3)" = 5 ] || { echo "FAIL suma 2 3"; exit 1; }
echo "ok suma"
EOF
echo 'fuera' >"$tmp/ajeno"
ln -s "$tmp/ajeno" "$repo/enlace"
ln -s "$tmp" "$repo/dir-enlace"
echo '*.local' >"$repo/.gitignore"
git -C "$repo" add -A
git -C "$repo" commit -qm base
wt="$tmp/wt/devkit-verify-7"
git -C "$repo" worktree add -q --detach "$wt"
head=$(git -C "$wt" rev-parse HEAD)
registro="$wt.mutaciones"
export DEVKIT_VERIFY_WORKTREE_DIR="$tmp/wt"
unset DEVKIT_VERIFY_TIMEOUT
original=$(cat "$wt/lib/suma.sh")

# correr <args del ejecutor...>: deja la salida en $tmp/salida y $tmp/err.
correr() {
  bash "$ejecutor" "$@" >"$tmp/salida" 2>"$tmp/err"
  echo $?
}
# mutar <guion> <args...>: como `correr`, con el guion por la entrada.
mutar() {
  local guion=$1
  shift
  printf '%s\n' "$guion" | bash "$ejecutor" "$@" >"$tmp/salida" 2>"$tmp/err"
  echo $?
}
ultima() { tail -n 1 "$tmp/salida"; }
lineas() { if [ -f "$registro" ]; then wc -l <"$registro" | tr -d ' '; else echo 0; fi; }
intacto() { # intacto <caso>
  check "$1: el archivo vuelve al head" "$original" "$(cat "$wt/lib/suma.sh")"
  check "$1: status vacío" "" "$(git -C "$wt" status --porcelain --untracked-files=all | grep -v '\.local$')"
  check "$1: HEAD no se movió" "$head" "$(git -C "$wt" rev-parse HEAD)"
}
# muerto <archivo con un pid>: "si" si ese proceso ya no corre.
muerto() {
  [ -s "$1" ] || { echo "sin pid"; return; }
  case "$(ps -o stat= -p "$(cat "$1")" 2>/dev/null)" in
    '' | Z*) echo si ;;
    *) echo no ;;
  esac
}

# --- corrida simple ---
check "corrida: sale con el código del comando" 7 \
  "$(correr 7 -- bash -c 'pwd; echo a-stderr >&2; exit 7')"
check "corrida: imprime toda la salida, en el worktree" "$wt
a-stderr" "$(cat "$tmp/salida")"
check "corrida: la entrada está cerrada" "" \
  "$(echo intruso | bash "$ejecutor" 7 -- cat)"
GH_TOKEN=secreto DEVKIT_HEREDADA=1 DEVKIT_RUN_DIR=/run/devkit LANG=POSIX LC_ALL=POSIX OTRA=x \
  bash "$ejecutor" 7 -- bash -c 'env; [ -d "$HOME" ] && [ -d "$DEVKIT_RUN_DIR" ] && echo dirs-ok' >"$tmp/env" 2>&1
check "entorno: sin GH_TOKEN ni DEVKIT_ heredadas" "" \
  "$(grep -E '^(GH_TOKEN|DEVKIT_HEREDADA|DEVKIT_VERIFY|OTRA)' "$tmp/env")"
check "entorno: LANG y LC_ALL" "LANG=C.UTF-8
LC_ALL=C.UTF-8" "$(grep -E '^(LANG|LC_ALL)=' "$tmp/env" | sort)"
check "entorno: HOME y DEVKIT_RUN_DIR existen" 1 "$(grep -c '^dirs-ok$' "$tmp/env")"
h=$(sed -n 's/^HOME=//p' "$tmp/env")
r=$(sed -n 's/^DEVKIT_RUN_DIR=//p' "$tmp/env")
check "entorno: HOME es temporal" "no no" \
  "$([ "$h" = "$HOME" ] && echo si || echo no) $([ -e "$h" ] && echo si || echo no)"
check "entorno: DEVKIT_RUN_DIR es temporal" "no no" \
  "$([ "$r" = /run/devkit ] && echo si || echo no) $([ -e "$r" ] && echo si || echo no)"
check "corrida simple: no registra" 0 "$(lineas)"
check "corrida: deshace lo que cambie el comando" 0 \
  "$(correr 7 -- bash -c 'echo x >>lib/suma.sh; echo y >nuevo; git init -q anidado; rm suite.sh')"
intacto "corrida que ensucia"
check "corrida: deshace un commit y un cambio de rama sin mover main" 0 \
  "$(correr 7 -- bash -c 'git checkout -q -b otra && echo x >>suite.sh && git -c user.name=p -c user.email=p@x commit -qam x')"
intacto "corrida que comitea"
check "corrida: main sigue en su sitio" "$head" "$(git -C "$repo" rev-parse main)"
mkdir "$wt/previo.local"
echo x >"$wt/previo.local/dato"
check "ignorados: sale con 0" 0 \
  "$(correr 7 -- bash -c 'echo y >raiz.local; echo y >lib/dentro.local; mkdir "con espacio.local"; echo y >"con espacio.local/f"')"
check "ignorados: borra los nuevos y respeta los previos" "previo.local/" \
  "$(git -C "$wt" ls-files --others --ignored --exclude-standard --directory)"
check "ignorados: no toca el contenido previo" x "$(cat "$wt/previo.local/dato")"
rm -rf "$wt/previo.local"


# Un worktree parado en una rama, no en HEAD suelto: lo que se comitee allí se
# descarta y la rama vuelve a su head.
en_rama="$tmp/wt/devkit-verify-10"
git -C "$repo" worktree add -q -b revision "$en_rama"
check "worktree en una rama: sale con 0" 0 \
  "$(correr 10 -- bash -c 'echo x >>suite.sh && git -c user.name=p -c user.email=p@x commit -qam x; echo y >>lib/suma.sh')"
check "worktree en una rama: vuelve a la rama, en su head y limpio" "revision $head " \
  "$(git -C "$en_rama" branch --show-current) $(git -C "$en_rama" rev-parse HEAD) $(git -C "$en_rama" status --porcelain)"

# --- procesos ---
check "corrida: sale normal aunque deje un proceso" 0 \
  "$(correr 7 -- bash -c "sleep 60 & echo \$! >'$tmp/huerfano'")"
check "corrida: mata lo que queda vivo" si "$(muerto "$tmp/huerfano")"
correr 7 -- bash -c "setsid sleep 60 & echo \$! >'$tmp/otra-sesion'
  env -i setsid sleep 60 & echo \$! >'$tmp/sin-entorno'" >/dev/null
check "corrida: mata a uno que abrió otra sesión" si "$(muerto "$tmp/otra-sesion")"
check "corrida: mata a uno sin entorno y con otra sesión" si "$(muerto "$tmp/sin-entorno")"
inicio=$SECONDS
check "tope: sale con 124" 124 "$(DEVKIT_VERIFY_TIMEOUT=2 correr 7 -- bash -c "
  bash -c 'trap \"\" TERM; echo \$\$ >\"$tmp/terco\"; sleep 60' &
  timeout 60 sleep 60 & echo \$! >'$tmp/otro-grupo'
  setsid sleep 60 & echo \$! >'$tmp/sesion-tope'
  echo antes; wait")"
check "tope: corta a tiempo" si "$([ $((SECONDS - inicio)) -lt 30 ] && echo si || echo no)"
check "tope: conserva la salida" antes "$(cat "$tmp/salida")"
check "tope: lo dice" 1 "$(grep -c 'tope de 2 s agotado' "$tmp/err")"
check "tope: mata a un nieto que ignora TERM" si "$(muerto "$tmp/terco")"
check "tope: mata a un timeout anidado, con grupo propio" si "$(muerto "$tmp/otro-grupo")"
check "tope: mata a uno que abrió otra sesión" si "$(muerto "$tmp/sesion-tope")"
check "un 124 del comando no es el tope" 124 "$(correr 7 -- bash -c 'exit 124')"
check "un 124 del comando: sin aviso de tope" "" "$(cat "$tmp/err")"

# --- mutación ---
check "cazada: sale con 0" 0 "$(mutar 's/+/-/' 7 --mutar lib/suma.sh -- bash suite.sh)"
check "cazada: última línea" "mutación: cazada" "$(ultima)"
check "cazada: muestra línea base y mutada" "1 1" \
  "$(grep -c '^ok suma$' "$tmp/salida") $(grep -c '^FAIL suma 2 3$' "$tmp/salida")"
intacto "cazada"
check "cazada: registro" "$head	cazada	lib/suma.sh	bash suite.sh" "$(tail -n 1 "$registro")"
check "no cazada" "0 mutación: no cazada" \
  "$(mutar 's/sin usar/otra/' 7 --mutar lib/suma.sh -- bash suite.sh) $(ultima)"
intacto "no cazada"
check "línea base falla" "0 mutación: línea base falla" \
  "$(mutar 's/+/-/' 7 --mutar lib/suma.sh -- bash -c "echo x >>'$tmp/veces'; false") $(ultima)"
check "línea base falla: no llega a mutar" 1 "$(wc -l <"$tmp/veces" | tr -d ' ')"
check "no aplica" "0 mutación: no aplica" \
  "$(mutar 's/no-está/x/' 7 --mutar lib/suma.sh -- bash suite.sh) $(ultima)"
intacto "no aplica"
check "tope con la mutación" "0 mutación: tope" \
  "$(DEVKIT_VERIFY_TIMEOUT=2 mutar 's/+/-/' 7 --mutar lib/suma.sh -- \
    bash -c 'bash suite.sh || sleep 60') $(ultima)"
intacto "tope"
check "registro: una línea por corrida con --mutar" 5 "$(lineas)"
check "registro: resultados en orden" "cazada
no cazada
línea base falla
no aplica
tope" "$(cut -f2 "$registro")"
check "registro: cuatro campos" "" "$(awk -F'\t' 'NF != 4' "$registro")"

# --- señales: el archivo vuelve al head ---
for senal in INT TERM HUP; do
  rm -f "$tmp/mutando"
  printf 's/+/-/\n' >"$tmp/guion"
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' bash "$ejecutor" 7 --mutar lib/suma.sh -- \
    bash -c "grep -q -- ' - ' lib/suma.sh || exit 0; setsid sleep 60 & echo \$! >'$tmp/sesion-senal'; echo \$\$ >'$tmp/mutando'; sleep 60" \
    <"$tmp/guion" >/dev/null 2>&1 &
  pid=$!
  for _ in {1..100}; do
    [ -s "$tmp/mutando" ] && break
    sleep 0.1
  done
  check "$senal: llega con la mutación puesta" 1 "$(grep -c -- ' - ' "$wt/lib/suma.sh")"
  kill "-$senal" "$pid"
  wait "$pid"
  check "$senal: sale con error" si "$([ $? -gt 128 ] && echo si || echo no)"
  check "$senal: mata el comando" si "$(muerto "$tmp/mutando")"
  check "$senal: mata a uno que abrió otra sesión" si "$(muerto "$tmp/sesion-senal")"
  intacto "$senal"
done

# --- no puede restaurar ---
candado=$(git -C "$wt" rev-parse --path-format=absolute --git-path index.lock)
check "sin restaurar: sale con 3" 3 "$(mutar 's/+/-/' 7 --mutar lib/suma.sh -- \
  bash -c "bash suite.sh || touch '$candado'")"
check "sin restaurar: lo dice" 1 "$(grep -c 'NO pude restaurar' "$tmp/err")"
rm -f "$candado"
git -C "$wt" checkout -q -f "$head"
intacto "tras reparar"

# --- se niega: ni corre ni registra ---
antes=$(lineas)
marca="$tmp/corrio"
# niega <caso> <args...>
niega() {
  local caso=$1
  shift
  rm -f "$marca"
  check "$caso: sale con 2" 2 "$(mutar 's/+/-/' "$@")"
  check "$caso: no corre nada" no "$([ -e "$marca" ] && echo si || echo no)"
  check "$caso: no registra" "$antes" "$(lineas)"
}
niega "sin worktree" 8 --mutar lib/suma.sh -- touch "$marca"
niega "archivo que no existe" 7 --mutar lib/no.sh -- touch "$marca"
niega "ruta absoluta" 7 --mutar "$wt/lib/suma.sh" -- touch "$marca"
niega "ruta con .." 7 --mutar lib/../lib/suma.sh -- touch "$marca"
niega "enlace hacia fuera" 7 --mutar enlace -- touch "$marca"
niega "directorio enlazado hacia fuera" 7 --mutar dir-enlace/ajeno -- touch "$marca"
echo x >"$wt/x.local"
niega "archivo sin versionar" 7 --mutar x.local -- touch "$marca"
rm "$wt/x.local"
niega "sin comando" 7 --mutar lib/suma.sh --
niega "sin --" 7 --mutar lib/suma.sh touch "$marca"
niega "sin nada tras el número" 7
niega "número inválido" ../7 -- touch "$marca"
niega "motivo vacío" 7 --sin-mutacion ""
niega "sin mutación con comando" 7 --sin-mutacion motivo -- touch "$marca"
DEVKIT_VERIFY_TIMEOUT=1m niega "tope inválido" 7 -- touch "$marca"
check "guion inválido: sale con 2, sin correr" "2 no" \
  "$(mutar 's/(' 7 --mutar lib/suma.sh -- touch "$marca") $([ -e "$marca" ] && echo si || echo no)"
check "guion que escribe otro archivo: sale con 2" "2 no" \
  "$(mutar "w $tmp/escrito" 7 --mutar lib/suma.sh -- touch "$marca") $([ -e "$tmp/escrito" ] && echo si || echo no)"
for caso in "sin fin::a;ba" "que sale con error:q5"; do
  rm -f "$marca"
  check "guion ${caso%%:*}: sale con 2, sin correr ni registrar" "2 no $antes" \
    "$(mutar "${caso#*:}" 7 --mutar lib/suma.sh -- touch "$marca") $([ -e "$marca" ] && echo si || echo no) $(lineas)"
done
echo x >>"$wt/suite.sh"
niega "worktree con cambios" 7 --mutar lib/suma.sh -- touch "$marca"
check "worktree con cambios: no los borra" x "$(tail -n 1 "$wt/suite.sh")"
git -C "$wt" checkout -q -- suite.sh
mkdir -p "$tmp/wt/devkit-verify-9"
niega "directorio que no es worktree" 9 -- touch "$marca"
exec 8<"$wt"
flock 8
niega "otra corrida en curso" 7 -- touch "$marca"
exec 8<&-

# --- sin mutación ---
check "sin mutación: sale con 0" 0 "$(correr 7 --sin-mutacion 'solo cambia texto')"
check "sin mutación: registro" "$head	sin mutación	-	solo cambia texto" "$(tail -n 1 "$registro")"
check "sin mutación: una línea más" $((antes + 1)) "$(lineas)"

exit "$fallos"
