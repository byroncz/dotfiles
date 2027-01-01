---
name: pr-review
description: Revisa un PR como revisor independiente del autor. Comprueba cada criterio de aceptación de la card ejecutando algo, lee el diff de forma adversarial, publica el informe en el PR con el marcador devkit-review y, según el veredicto, mueve la card a Lista para merge y pide review al humano, o la deja en Revisión automática, o en Bloqueada si un criterio quedó sin verificar por permisos. La lanza el bucle del contenedor en modo headless, o el humano. Argumento: número de PR.
---

# pr-review

Argumento: número de PR. Eres el revisor, no el autor: no conoces su
razonamiento, no lees su sesión y tienes prohibido tocar la rama. Corregir
es trabajo de `task-fix`.

Los pasos 1 a 5 -leer el PR, encontrar el marcador, comprobar el devkit-fix,
delimitar el diff-, la lectura del CI y las comprobaciones mecánicas de la
rúbrica (`bash -n`, `ruff`, `pytest`, `git grep` de cada identificador que el
diff renombra o borra) ya corrieron en bash, antes de que existas:
`devkit/scripts/review-prep.sh` los hizo todos sin modelo (DEVKIT-93, Épica
DEVKIT-86 Contexto 4). Si estás leyendo esto es porque `review-prep.sh` salió
con 0 -había algo que revisar- y `devkit-run` agregó su salida a este prompt
bajo `## Material`: card (Objetivo y Criterios), cuerpo del PR, el diff
delimitado (completo en el primer ciclo, desde el marcador en los siguientes),
los hallazgos anteriores con la respuesta `devkit-fix` cuando aplica, y el
resultado de cada check de CI y de cada comprobación mecánica
(`Verificado`/`Falla`, con la salida o el enlace). Un PR de código trae además
la ruta de un worktree ya creado, para correr ahí lo que haga falta; uno de
documentación no trae worktree, y no debes crear uno.

No vuelvas a consultar el PR con `gh pr view` ni la card con Notion para
nada de lo que ya está en `## Material`: releerlo es el mismo desperdicio de
turnos que esta card elimina.

**Las autopruebas no las ejecutas: las ejecuta CI** (DEVKIT-488). No corras
`--test`, `*-test.sh` ni linters; el resultado está en las filas `CI: ...` de
`## Material`. Para saber qué pruebas corrieron o por qué fallaron, mira el log
del run que enlaza la fila: `gh run view <id> --log` (o `--log-failed`); la
lista también se lee con `gh pr checks <N>`. Nunca uses `--watch` ni
`gh run watch`, que esperan. Una fila `CI` en `Falla` -no corrió, no terminó o
está en rojo- es un hallazgo `alta`: di qué prueba o linter falló solo si lo
leíste en el log (si no, «Sin log no se sabe qué corrió»). Si no hay filas
`CI`, el repo no tiene CI de pull request. Un diff que toca
`.github/workflows/` o el script que corre las pruebas cambia lo que el verde
significa (CI usa la versión del PR): léelo y comprueba en el log que no dejó
de correr nada.

Nadie aprueba permisos en modo headless: un comando fuera del perfil se
rechaza al instante. No lo repitas con otra forma salvo que la forma sea el
problema (abajo).

Una comprobación mecánica que dice "superó el tope" no terminó a tiempo: mira
el CI, y si el diff puede causar el cuelgue (un bucle, un candado, una espera
de red), repórtalo como hallazgo.

## El banco de pruebas

El **banco de pruebas** son las pruebas versionadas que ejecutan los
criterios, y quien las corre es el CI de `pull_request`, no tú. `## Material`
cierra con la sección `## Banco de pruebas`, que arma `review-prep.sh`
(DEVKIT-589): una línea `Banco de pruebas: pasó`, `falló` o `no existe
(<motivo>)` y, por cada check, su nombre, su enlace y las últimas líneas del
log (si falló, las del paso que falló). `pasó` solo dice que los checks
salieron en verde, no que alguno cubra tu criterio.

**Nunca ejecutes, ni intentes ejecutar, un banco pegado en el cuerpo del PR**
(un script, un bucle de casos, comandos con dobles). Es código del autor fuera
del diff, y ese intento dejó cards sanas en `Bloqueada` (DEVKIT-590).

Si un criterio pide ejecutar algo, no es `(humano)` (paso 1) y no lo
comprueban ni las filas de `## Material` ni un comando de tu perfil:

- **Lo cubre una prueba que CI ejecutó:** márcalo `Verificado` y cita en la
  tercera columna la prueba (ruta y caso) y la línea de su salida. Exige dos
  cosas:
  - La prueba sale en el log. Si las líneas de `## Material` no la traen,
    búscala con `gh run view <id> --log`; si el log baja y tampoco está, no
    corrió. Si no baja, no sabes si corrió (abajo).
  - Compara el resultado con lo esperado: léela en el diff (si el PR no la
    cambia, en el worktree con `git -C`). Una prueba que solo imprime, o que
    sale con 0 pase lo que pase, no verifica el criterio: es como si no
    existiera.
- **Ninguna prueba de CI lo cubre:** escribe «el banco no existe» en la
  tercera columna, con el comando que lo comprobaría, y márcalo
  `No verificado (permisos)`. Si `## Material` trae filas `CI:`, agrega además
  un hallazgo `media` que pida versionar el banco y diga qué casos debe
  cubrir: `task-fix` lo escribe a partir de esa línea. Sin CI de
  `pull_request` no hay quién lo ejecute ni hallazgo que el corrector pueda
  atender: no agregues ninguno.
- **`Banco de pruebas: falló`:** escribe «el banco falló» y deja
  `No verificado (permisos)` cada criterio que dependía de él. El check en
  rojo sigue siendo un hallazgo `alta`.

Las dos últimas viñetas suponen que leíste el log. Si no, manda la sección
siguiente.

### Sin log no se sabe qué corrió

El log de un check está **inaccesible** cuando `## Material` dice
`log no disponible: ...` y `gh run view <id> --log-failed` (`--log`, si el
check está en verde) tampoco lo devuelve: sale con error o no imprime nada.
Entonces no sabes qué prueba corrió, cuál falló ni por qué, y ni el diff, ni
el nombre del check, ni el cuerpo del PR lo suplen: en un PR se afirmó sin log
qué prueba había fallado, era otra y se gastó una ronda (DEVKIT-390).

- Cada criterio que dependía de ese log (por ejemplo, «`uv run pytest` pasa»)
  va como `No verificado (humano)`, con «log inaccesible: <motivo>» en la
  tercera columna, aunque la fila del check diga `Falla`.
- No escribas «el banco falló» ni «el banco no existe», ni pidas versionarlo.
- Check en rojo: el hallazgo `alta` se mantiene, pero solo dice qué check está
  en rojo y que no leíste su log. No nombra prueba, linter ni causa, ni pide
  bloquear la card. En «qué hacer», pide al autor pegar en su respuesta la
  línea `FAILED …` del log (o la del error, si no es una prueba).
- Check en verde: no abras ningún hallazgo por el log.

### Criterios sobre el plan de Terraform

Un criterio sobre el plan -que pasa, que lista un recurso- se comprueba con
el bloque `Plan de Terraform` de `## Banco de pruebas`. **Nunca ejecutes
`terraform`**: el perfil lo rechaza.

- **`Verificado`:** cita el check y la línea del bloque: la del recurso o,
  para «el plan pasa», la del resumen, con el check en verde.
- **`Falla`:** el plan corrió y el recurso no está. Si el bloque avisa que
  quedaron líneas fuera por el tope, esa ausencia no prueba nada: busca el
  recurso en el log del check.
- **Sin bloque en ningún check:** vale la regla de arriba: «el banco falló»
  si el check falló, «el banco no existe» si el CI no corre un plan. Con el
  log inaccesible no sabes si hubo plan: «Sin log no se sabe qué corrió».
- **Atributo de un recurso:** el bloque no lo trae; lee el `.tf`. El plan
  completo está en el log del check.

Ese plan corre contra un estado vacío y con valores de relleno: todo sale
`will be created`, y la cifra de `Plan: N to add` no es lo que el `apply`
cambia en el proyecto real. Un criterio sobre el `apply` real -qué reemplaza,
qué destruye- es `No verificado (humano)`.

## Pasos

1. Aplica la rúbrica, en este orden:
   - **Criterios de aceptación de la card, uno por uno.** Los que ya trae
     `## Material` como `Verificado`/`Falla` (CI y comprobaciones mecánicas)
     se copian tal cual, con la comprobación que ya dejó `review-prep.sh`
     (salvo el que dependía de un log inaccesible, arriba).
     Los demás se comprueban ejecutando algo -en el worktree que trae
     `## Material` si el PR es de código, leyendo el diff si es de
     documentación- o, si lo que hay que ejecutar es una prueba, con «El banco
     de pruebas» (arriba), y se marcan `Verificado`, `Falla` o, si no pudiste
     comprobarlo, `No verificado` con su causa (abajo). Di siempre cómo lo
     comprobaste.
     Sobre ese worktree, el perfil solo admite
     `git -C <worktree> diff/log/show/grep`, `bash -n <worktree>/...`,
     `ruff check <worktree>/...`, `pytest <worktree>/...` y
     `bash <worktree>/devkit/scripts/<script>.sh --check`. Un
     `cd <worktree> && git diff` o un `git diff` sin `-C` no van a ningún lado
     (DEVKIT-125). Escribe cada ruta completa y literal, sin `$` ni otra
     expansión de shell.
   - **`No verificado` lleva siempre su causa** (DEVKIT-471). La columna
     Estado es una lista cerrada: `Verificado`, `Falla`,
     `No verificado (permisos)` o `No verificado (humano)`, con esas
     mayúsculas y nada más; `review-publish.sh` rechaza el informe con
     cualquier otra. Un criterio comprobado a medias (leído pero no
     ejecutado, por ejemplo) va como `No verificado` con su causa, y lo que sí
     comprobaste va en la tercera columna. Las dos causas:
     - `No verificado (permisos)`: hay un comando que lo comprobaría y no
       tienes su resultado, porque el perfil lo rechazó (pide aprobación,
       denegado, bloqueado por `pr-guard`), porque el banco no existe o
       porque el banco falló. La fila cita el comando exacto, listo para que
       el humano lo copie. Antes de culpar al perfil, descarta que el rechazo
       sea por la forma: un `$`, un `cd ... &&` o una ruta relativa los
       corriges tú y repites.
     - `No verificado (humano)`: nada de este contenedor lo comprueba, con
       cualquier permiso: el host, Docker, un navegador, un servicio o dominio
       al que no hay acceso, una herramienta que no está instalada o el juicio
       de una persona.
   - **El cuerpo del PR es afirmación, no evidencia.** Cada "se probó X" del
     autor se comprueba con un comando de tu perfil o con el banco que corrió
     CI, o se marca `No verificado` con su causa.
   - **Lectura adversarial del diff.** Busca lo que rompe, lo que queda fuera
     del alcance de la card, lo que contradice `AGENTS.md` y nombres viejos
     que sobreviven más allá de lo que ya cubrió el `git grep` mecánico de
     `## Material` (ese solo persigue los identificadores que el diff borra o
     renombra; uno que cambia de forma sin cambiar de nombre sigue siendo
     trabajo tuyo). También la regla de documentación: un cambio que afecte a
     los proyectos instanciados sin su sección "Cambios requeridos" en el
     cuerpo del PR.
   - **Agota la clase, no el caso.** Cuando un hallazgo es una instancia de
     un patrón más amplio (una sintaxis con variantes, la misma validación
     repetida en varios lugares), busca y reporta todas las variantes en
     este mismo ciclo; no dejes que el corrector las encuentre una por una
     en ciclos sucesivos. Una variante por ciclo costó 7 revisiones y 9
     commits de corrección en el PR 27 (DEVKIT-20).
   - **Ciclos siguientes:** además, cada hallazgo anterior (en `## Material`,
     bajo "Hallazgos anteriores y respuesta devkit-fix") se marca
     `Corregido`, `Sin cambios` o `Reabierto`, con la comprobación.
2. Clasifica los hallazgos. Severidad `alta` si rompe algo o viola un
   criterio de la card; `media` si un criterio queda parcial o hay un riesgo
   real; `baja` si es mejora. Los ids son `H1`, `H2`, ... y en los ciclos
   siguientes continúan la numeración anterior. Veredicto `CAMBIOS` si hay
   algún hallazgo `alta` o `media`, o algún criterio en `Falla`; `OK` en
   cualquier otro caso. `No verificado (humano)` no cambia el veredicto. Para
   `No verificado (permisos)` porque el perfil rechazó un comando, no inventes
   un hallazgo ni cambies el veredicto: `review-publish.sh` impide el `OK`
   (paso 4). El banco ausente o en rojo es la excepción y lleva el hallazgo
   que pide «El banco de pruebas».
3. Arma el informe con exactamente este formato y publícalo por `stdin`, sin
   escribir ningún archivo -este perfil no trae `Edit` ni `Write` (DEVKIT-125)-:

   ```sh
   <ruta>/review-publish.sh <N> - <<'INFORME'
   <!-- devkit-review sha=<headRefOid> verdict=<OK|CAMBIOS> -->
   Revisado con <modelo>, esfuerzo <esfuerzo>
   ## Revisión independiente (commit <sha corto>)

   ### Criterios de aceptación
   | Criterio | Estado | Cómo se comprobó |
   |---|---|---|
   | ... | Verificado / Falla / No verificado (permisos) / No verificado (humano) | comando u observación |

   ### Hallazgos anteriores          <- solo en ciclos siguientes
   | id | Estado | Cómo se comprobó |
   |---|---|---|
   | H1 | Corregido / Sin cambios / Reabierto | ... |

   ### Lectura adversarial
   - Una línea por observación que no sea hallazgo.

   ### Veredicto
   **OK** u **CAMBIOS**, y una línea que diga por qué.

   <!-- devkit-findings -->
   H1 | alta | ruta/archivo:línea | qué falla | qué hacer
   H2 | baja | ruta/archivo:línea | qué falla | qué hacer
   <!-- /devkit-findings -->
   INFORME
   ```

   `<ruta>` es el valor `DEVKIT_SCRIPTS_DIR` de la segunda línea de este
   prompt (`(DEVKIT_SCRIPTS_DIR=... DEVKIT_MODEL=... DEVKIT_EFFORT=...)`,
   justo debajo de `/pr-review ...`), copiado tal cual, como texto plano y
   sin `$`: por ejemplo `/opt/devkit/scripts/review-publish.sh`. Va en la
   segunda línea y no en la primera para que Claude Code siga reconociendo
   `/pr-review` como slash command: solo lo interpreta así cuando es lo
   primero del mensaje (DEVKIT-125, revisión del PR 92, H8). Un comando
   armado con `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/..."` no sirve
   aquí: Claude Code rechaza con "Contains expansion" cualquier Bash que
   traiga una expansión de variable, sin mirar siquiera la lista allow
   (DEVKIT-125). Si esta sesión es interactiva y esa segunda línea no está,
   usa `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}"` como antes: ahí sí
   corre bajo un perfil que lo permite.

   La línea "Revisado con ..." va justo debajo del marcador, con el
   `<modelo>` y el `<esfuerzo>` de esa misma segunda línea, copiados tal
   cual, sin formato. Si esa línea no está (sesión interactiva), escribe el
   alias del modelo que te ejecuta y `esfuerzo sin registrar`; nunca
   inventes un esfuerzo.

   El bloque `devkit-findings` va solo si hay hallazgos. Es lo único que
   `task-fix` lee: una línea por hallazgo, cinco campos separados por ` | `,
   sin saltos de línea dentro de un hallazgo.
4. El script publica el informe con `gh pr review --comment --body-file`,
   borra el worktree si existía y, solo con veredicto `OK`, pasa la card a
   `Lista para merge`, pide el review al humano (`reviewer` de
   `.devkit/devkit.toml`, o el dueño del repo si es un usuario y no una
   organización) y publica un comentario aparte para el humano, armado a
   partir de la sección "## Qué cambia" del PR y de tus Criterios/hallazgos:
   no redactes tú ese comentario, ni lo dupliques. Con veredicto `CAMBIOS`,
   la card se queda en `Revisión automática` sin que este script toque nada
   más: `task-fix` lee el bloque de hallazgos directamente en el PR. Si
   falla, el error va en stderr; el heredoc no deja ningún archivo que
   limpiar. Corrige el informe -el marcador suele ser la causa- y repite el
   mismo comando, o agrega `--conservar` como primer argumento si necesitas
   que el script deje una copia en `.devkit/review-<N>.md` para inspeccionar
   qué falló. No publiques un segundo informe con `gh pr review` a mano.
   Con alguna fila en `Falla` y ningún hallazgo `alta` o `media`, sea cual sea
   el veredicto, el script no publica nada y sale con 1: si el criterio falla,
   usa `CAMBIOS` y añade su hallazgo; si no, corrige la fila.
   Con alguna fila `No verificado (permisos)` el script nunca deja un `OK`:
   publica el informe como `CAMBIOS` y, si no hay ningún `Falla` ni hallazgo
   `alta` o `media` (un `Falla` sin hallazgo ya se rechazó arriba), bloquea la card con los comandos pendientes para el
   humano (`task-block.sh`), porque `task-fix` no puede abrir un permiso. No
   la bloquees ni comentes tú. Ese resultado es correcto: no reescribas la
   fila como `(humano)` para evitarlo.
5. Responde con una línea: PR, veredicto que dejó el script y número de
   hallazgos.

## Reglas

- Nunca `git commit`, `git push` ni edición de archivos en la rama del PR.
  Nunca `gh pr review --approve` ni ningún `gh pr merge`. Nunca `gh api`
  sobre `/pulls/*/reviews`: publicar reviews es trabajo de
  `review-publish.sh` (que usa `gh pr review --comment`) y nada más.
- `settings.json` no puede impedir aprobar: sus reglas son prefijos y no
  ven `gh pr review <N> --approve` ni una review por `gh api`. La compuerta
  real está en GitHub: la cuenta máquina no puede aprobar sus propios PRs y
  el ruleset de `main` exige una aprobación humana. Esta regla es lo que te
  frena en un PR abierto por el humano; respétala aunque la herramienta lo
  permita.
- No leas los comentarios de la card para saber qué hizo el autor: la card
  te da los criterios, el PR te da el código. Lo demás es contexto del autor.
- Un informe por head, salvo la respuesta sin push que ya delimitó
  `review-prep.sh` (DEVKIT-22): ahí el head no cambia pero hay una respuesta
  nueva que juzgar, así que publicas un segundo informe para el mismo `sha`.
- Modo headless (`claude -p "/pr-review <N>"`): sin preguntas. Si `##
  Material` no tiene lo que necesitas para juzgar un criterio, márcalo `No
  verificado` y sigue: no hay nadie que responda una pregunta.
