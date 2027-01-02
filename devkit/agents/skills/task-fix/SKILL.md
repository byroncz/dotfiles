---
name: task-fix
description: Corrige un PR dentro del ciclo automático. Lee el bloque devkit-findings del último informe de pr-review con veredicto CAMBIOS, o el comentario del humano sobre una card en Lista para merge, aplica los cambios en la rama de la card, hace push, responde en el PR con una línea por hallazgo y deja la card en Revisión automática, o en Lista para merge si no hubo commits y el último informe de ese head es OK. La lanza el bucle del contenedor en modo headless, o el humano. Argumento: la Clave; opcionalmente el texto de un comentario humano.
---

# task-fix

Argumento: Clave. Opcional: texto de un comentario humano. Eres el corrector,
no el revisor: no discutes el informe, lo atiendes. Revisar de nuevo es
trabajo de `pr-review`.

## Pasos

1. El argumento es la Clave, no el número de PR: si lo que llega antes del
   primer espacio es solo dígitos (sin letras ni guion), no es una Clave.
   Responde "task-fix recibe la Clave (por ejemplo DEVKIT-94), no el número
   de PR (<lo recibido>)" y termina ahí mismo, sin consultar Notion
   (DEVKIT-102: `devkit-run task-fix 68` tomó "68" como si fuera DEVKIT-68,
   una card distinta ya Hecha, y salió sin avisar del error de uso).
   Si es una Clave, localiza la card por `ID` y `Proyecto`. Su `Estado` debe
   ser `Revisión automática` o `Lista para merge`. Si es `Bloqueada` y llegó
   texto como argumento (un comentario humano), sigue igual: es justo el
   bloqueo que deja la excepción del paso 9 cuando un hallazgo necesitó
   aprobación humana, y al publicar la respuesta (paso 8) la card sale de
   `Bloqueada` sola (DEVKIT-142: sin esto, `fix-humano` nunca la atendía y el
   comentario del humano quedaba atascado). En cualquier otro estado, o sin
   texto como argumento, responde el estado y termina. Toma el número de PR
   de la propiedad `PR`; si está vacía, comenta en la card que falta el PR y
   termina.
2. Lee el PR: `gh pr view <N> --json state,url,headRefName,headRefOid,reviews,comments`.
   Si `state` no es `OPEN`, responde "PR no abierto" y termina.
3. Decide qué atender, en este orden:
   - **Texto de mezcla de main (DEVKIT-262)**: si lo recibido como argumento
     es exactamente el texto fijo que lanza el bucle cuando GitHub marca el
     PR `mergeable=CONFLICTING` -"mezcla origin/main en la rama con un
     commit de merge, resuelve los conflictos conservando ambos lados, corre
     las pruebas y haz push; nunca --force ni rebase"-, no es un hallazgo
     `C<n>`: sigue la sección "Mezclar origin/main", más abajo, en vez del
     resto de este paso 3 y de los pasos 4 a 12.
   - **Texto recibido como argumento**: es un hallazgo único con id `C<n>`,
     donde `n` es uno más que el último `C` que hayas respondido en ese PR.
     Si el comentario no pide cambios (por ejemplo, "revisa el PR tal cual"),
     responde `C<n> | descartado | no pide cambios` y publícalo igual: esa
     respuesta es la que levanta un bloqueo (DEVKIT-288).
     Si ese texto nombra otro PR -una URL `github.com/.../pull/<M>` con `M`
     distinto de este PR, u otra Clave del proyecto que no sea la de esta
     card- no es un comentario sobre este PR: no lo trates como hallazgo.
     Comenta en la card qué llegó como argumento y por qué no aplica, y
     termina sin publicar ningún `devkit-fix` (DEVKIT-102: una fila ajena de
     `gh pr list` se coló una vez como argumento por una tubería de
     `watch.sh` sin cerrar, y el corrector la trató como un hallazgo real en
     vez de notar que hablaba de otro PR).
   - **Sin argumento y card en `Revisión automática`**: busca el último
     marcador `<!-- devkit-review sha=<head> verdict=<OK|CAMBIOS> -->` sobre
     `reviews` del paso 2, el mismo `jq` del paso 3 de `pr-review`:

     ```sh
     gh pr view <N> --json reviews \
       --jq '[.reviews[] | select(.body | test("<!-- devkit-review "))] | sort_by(.submittedAt) | last | .body' \
       | grep -o '<!-- devkit-review [^>]*-->'
     ```

     Si no hay marcador, o su `verdict` es `OK`, responde "nada que
     corregir" y termina. Si su `sha` no es `headRefOid`, el head ya cambió
     después del informe: responde "informe desactualizado, esperando a
     pr-review" y termina. Si ya existe un comentario de la cuenta máquina
     (`gh api user --jq .login`) cuyo marcador `devkit-fix` tenga `review=`
     igual a ese `sha`, responde "ya atendido" y termina. Este otro
     `jq`, distinto del de arriba, es solo para hallar ese marcador
     `devkit-fix` sobre `comments` del paso 2; no sirve para el marcador
     `devkit-review`, que vive en `reviews`:

     ```sh
     gh pr view <N> --json comments --jq '.comments[].body' \
       | grep -o 'devkit-fix sha=[0-9a-f]* review=[0-9a-f]*' \
       | grep -c 'review=<ese sha>'
     ```

     Si pasa todo, extrae el bloque
     `<!-- devkit-findings -->` ... `<!-- /devkit-findings -->` de ese
     informe: una línea por hallazgo, cinco campos separados por ` | `:
     `id | severidad | archivo:línea | qué falla | qué hacer`. Si ese bloque
     no trae ninguna línea con id `H<n>` -viene vacío, con otro formato, o el
     propio informe nombra un PR distinto de este-, no lo proceses como si
     tuviera hallazgos: comenta en la card qué trae el bloque y termina sin
     publicar.
   - **Sin argumento y card en `Lista para merge`**: toma los comentarios y
     reviews del PR de un autor distinto de la cuenta máquina
     (`gh api user --jq .login`), posteriores al último marcador. Cada uno es
     un hallazgo `C<n>`. Si no hay ninguno, responde "sin comentario humano"
     y termina.
4. Prepara la rama de la card:
   - Si la rama actual ya es `headRefName`, trabaja aquí. Antes,
     `git status --porcelain` debe estar vacío: si no, detente y explica.
   - Si no, usa una copia aparte para no tocar la sesión interactiva:

     ```sh
     git fetch origin <headRefName>
     git worktree add /tmp/devkit-fix-<N> <headRefName>
     ```

     Todo lo que sigue corre ahí. Al terminar, `git worktree remove --force
     /tmp/devkit-fix-<N>`.
   - `git pull --ff-only origin <headRefName>` para partir del head que el
     revisor leyó.
   - Si `git log origin/<headRefName>..HEAD` trae commits, los dejó un
     `task-fix` cortado por el tope de tiempo (DEVKIT-380), incluido un
     `wip(<Clave>): ...` con lo que estaba a medias. Son parte de tu trabajo:
     revísalos, completa lo que falte y súbelos con el push del paso 7.
5. Atiende cada hallazgo, uno por uno y en orden de severidad (`alta`,
   `media`, `baja`; los `C<n>` primero):
   - Lee solo los archivos que el hallazgo nombra y lo que haga falta para
     entenderlos. No releas el PR entero ni la card.
   - Aplica el cambio mínimo que resuelve "qué falla" siguiendo "qué hacer".
     Si el hallazgo obliga a corregir la sección "Cambios requeridos" del PR
     (regla de `AGENTS.md`), hazlo en el mismo commit.
   - Un commit por hallazgo, con Conventional Commits y la Clave como
     ámbito, empezando por el id: `fix(DEVKIT-13): H2 validar el marcador`.
     Si dos hallazgos se resuelven con el mismo cambio, un solo commit y las
     dos líneas de respuesta citan el mismo sha.
   - Si un hallazgo es incorrecto, ambiguo o queda fuera del alcance de la
     card, no lo fuerces: se responde `descartado` con el motivo en una
     frase. El revisor decide en el siguiente ciclo.
   - Si un hallazgo exige una decisión que no te corresponde tomar -una
     elección de diseño, un trade-off de negocio, acceso a un secreto- no lo
     descartes como los anteriores ni lo apliques a ciegas: responde
     `descartado | necesita aprobación humana: <detalle de la decisión que
     falta>`, con esa frase tal cual (`decide` en watch.sh la reconoce,
     DEVKIT-142). Sigue con el resto de los hallazgos normalmente.
   - Si un hallazgo pide retirar un dato porque el revisor no pudo
     verificarlo, y ese dato vive en un comentario de la card (el revisor
     tiene prohibido leerlos), no lo retires: cita la fuente exacta en el
     commit (URL o fecha del comentario) y responde `atendido` con esa cita.
     Retirarlo sin más perdió información real en DEVKIT-41.
6. Verificación local antes de subir, igual que en `task-submit`: si existe
   `.devkit/verify.sh`, córrelo con esta orden (DEVKIT-448, DEVKIT-449):

   ```sh
   DEVKIT_WS=<copia> "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/verify-run.sh"
   ```

   `<copia>` es la ruta de la copia de trabajo del paso 4:
   `/tmp/devkit-fix-<N>` si la creaste, `/workspace` si corregiste ahí. Va en
   la misma línea y no se omite: sin `DEVKIT_WS`, el script verifica
   `/workspace` aunque lo llames desde la copia, y puede dar verde sobre otra
   rama (DEVKIT-539). El script ejecuta `verify.sh` desde la raíz de esa copia
   bajo el timeout que declara el proyecto (`verify_timeout`); si no existe, el
   proyecto no define verificación local y no hay nada que correr. Pide en esa
   llamada de Bash
   `timeout: 2100000` (35 min): el corte por defecto (120 s) es más corto que
   `verify_timeout`, y solo esta llamada lleva el límite largo (DEVKIT-449).
   Si falla (salida 1), corrígelo
   dentro del commit del hallazgo correspondiente. Si vence el timeout (salida
   124, mensaje `TIMEOUT`), el script se colgó o es más lento que el límite: no
   lo reintentes en bucle; si no lo resuelves en un intento, bloquea la card con
   `task-block.sh` y el motivo del mensaje.
7. `git push origin <headRefName>`. Nunca `--force`: el revisor compara
   heads, y reescribir la historia lo dejaría sin referencia.
8. Escribe la respuesta en `.devkit/fix-<N>.md`. Solo esto, sin saludos ni
   resumen:

   ```
   <!-- devkit-fix sha=<head nuevo> review=<sha del marcador atendido><marca manual> -->
   <!-- devkit-fixes -->
   H1 | atendido | <sha corto>
   H2 | atendido | <sha corto>
   H3 | descartado | <motivo en una frase>
   C1 | atendido | <sha corto>
   <!-- /devkit-fixes -->
   ```

   Una línea por hallazgo, tres campos separados por ` | `: id, `atendido`
   o `descartado`, y el commit o el motivo. Sin saltos de línea dentro de
   una línea. Es lo único que `pr-review` lee de ti en el siguiente ciclo.
   Si al atender un `H<n>` aplicas una decisión del humano (el humano las
   numera `C1`, `C2`... en el PR), cítala en el texto de la fila de ese
   hallazgo, no como fila propia: `H5 | atendido | <sha corto> (decisión
   C3)`. Las filas `C<n>` son solo para un comentario que atiendes como
   hallazgo (paso 3).
   Cuando atiendes un comentario humano sin marcador previo, `review=` lleva
   el `headRefOid` que leíste en el paso 2.
   `<marca manual>` es ` manual=1` (con el espacio delante) si no te lanzó el
   bucle, y nada si te lanzó. Lo sabes por la variable de entorno:
   `printenv DEVKIT_LANZADOR` imprime `watch` solo cuando te lanzó `watch.sh`.
   Con `manual=1`, el bucle reinicia su conteo de tres ciclos y revisa tu
   head en vez de bloquear la card (DEVKIT-56).

   Publícala con
   `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/fix-publish.sh" <N> .devkit/fix-<N>.md`
   (mismo patrón que `review-publish.sh`: arma el archivo con el número de PR
   en el nombre y el script lo borra al terminar, publique o no). El script
   toma el último marcador `devkit-review` del PR, no el que tu respuesta
   declara en `review=`: si ese último informe es CAMBIOS y tu respuesta trae
   algún id `H<n>`, o no trae ni `manual=1` ni responde a un comentario
   humano posterior al último `devkit-fix`/`devkit-block`/`devkit-resume` (o,
   sin ellos, al primer `devkit-review`), exige una fila por cada `H<n>` de ese
   informe y aborta antes de comentar en el PR si falta alguna -la guarda
   mecánica de DEVKIT-102, para que una lectura equivocada de un paso anterior
   no cierre un informe con hallazgos reales sin atender-. Una fila con un id
   que no es hallazgo no lo frena: publica y deja un aviso en watch.log
   (DEVKIT-389). Si el último informe
   es OK, o tu respuesta solo trae `C<n>` y lleva `manual=1` o responde a ese
   comentario humano, publica sin comparar (DEVKIT-102, H5: cubre el
   `fix-humano` que lanza el bucle sobre un informe CAMBIOS vigente, sin
   `manual=1`). Si aborta, deja el motivo en watch.log y en la card. Si
   aborta, no insistas ni reescribas la respuesta para forzarla: ya quedó el
   motivo; termina sin repetir el paso 9.
9. No cambies el `Estado` de la card: `fix-publish.sh` ya lo fijó al publicar
   y lo dice en su última línea (DEVKIT-480). Deja `Lista para merge` si el
   último informe es OK y no hubo commits sobre el head que ese informe
   revisó -no queda nada que revisar y decide el humano-; si no,
   `Revisión automática`. Solo si sale con 3 (publicó, pero no pudo mover la
   card), muévela tú al `Estado` que indica. No comentes en la card: el ciclo
   vive en el PR.
   Excepción (DEVKIT-142): si tu respuesta publicada trae al menos un
   hallazgo `descartado | necesita aprobación humana: ...`, no dejes la card
   en `Revisión automática` -bloquéala en su lugar:
   `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh" <Clave>
   "<hallazgo> necesita una decisión que no me corresponde: <detalle>.
   Responde en el PR <url>, no aquí en la card: el bucle retoma solo en
   cuanto comentes ahí."`. `task-block.sh` deja el marcador `devkit-block` en
   el PR (DEVKIT-246): `decide` en watch.sh lo lee igual que cualquier otro
   bloqueo. De respaldo, si el marcador faltara, también reconoce la frase
   fija del hallazgo y trata tu siguiente comentario humano en el PR como si
   respondiera a un bloqueo, aunque el informe siga en CAMBIOS. No hace falta
   relanzar nada a mano.
10. Limpia la copia de trabajo si la creaste (paso 4).
11. `touch /run/devkit/poke`. Despierta a `watch.sh`, que duerme en tramos de
    5 s, para que no espere el resto del intervalo antes de revisar la
    corrección. Es solo un aviso, no lanza nada ni decide nada. Escribe el
    comando tal cual, sin redirecciones ni `|| true`: así es como lo autoriza
    `settings.json`. Si falla, no pasa nada y no se reintenta: el bucle llega
    igual en el siguiente intervalo.
12. Responde con una línea: PR, hallazgos atendidos y descartados, head nuevo.

## Mezclar origin/main (DEVKIT-262)

`watch.sh` te lanza con el texto fijo del paso 3 como argumento cuando
GitHub marca el PR `mergeable=CONFLICTING`: aprobado y "Lista para merge" en
la card, pero con conflictos contra `main` que el auto-merge no puede
resolver. Los pasos 1 y 2 (Clave, no número de PR; leer el PR) ya corrieron
igual; sigue esta sección entera en vez del resto del paso 3 y de los pasos
4 a 12.

1. Prepara la rama de la card, igual que el paso 4: si ya estás sobre
   `headRefName` con el árbol limpio, trabaja aquí; si no, un worktree
   aparte (`git fetch origin <headRefName>`, `git worktree add
   /tmp/devkit-fix-<N> <headRefName>`, `git pull --ff-only origin
   <headRefName>`).
2. `git fetch origin main` y `git merge origin/main` -un commit de merge,
   nunca `--rebase` ni `--force`: la regla de nunca reescribir la rama de la
   card manda incluso acá, y el squash del auto-merge lo aplana al cerrar.
3. Resuelve cada conflicto conservando ambos lados: combina los cambios de
   las dos ramas, no elijas uno y descartes el otro, salvo que sean
   exactamente el mismo cambio. Un archivo que genera un script del devkit
   (`README.md` con `gen-readme.sh`) se resuelve regenerándolo con su script,
   no a mano.
4. Si algún conflicto no se puede resolver conservando ambos lados -cambios
   incompatibles en la misma línea, una decisión de diseño que no te
   corresponde-, no lo fuerces: `git merge --abort`, limpia la copia de
   trabajo si la creaste (paso 10) y bloquea la card:

   ```sh
   "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh" <Clave> "Qué intenté: mezclar origin/main, conflicto en <archivo> que no puedo resolver conservando ambos lados: <qué decisión falta>. Qué necesito: que decidas <la resolución> y la apliques tú, o me digas qué lado priorizar."
   ```

   Termina ahí, sin publicar ningún `devkit-fix`.
5. Verificación local, igual que el paso 6, con `<copia>` igual a la ruta de
   la copia de trabajo del paso 1:

   ```sh
   DEVKIT_WS=<copia> "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/verify-run.sh"
   ```

   Corre `.devkit/verify.sh` bajo timeout si existe; la llamada de Bash lleva
   `timeout: 2100000`, igual que en el paso 6. Si falla o vence el timeout,
   resuélvelo como allí, dentro del commit de merge.
6. `git push origin <headRefName>`. Nunca `--force`.
7. Escribe la respuesta en `.devkit/fix-<N>.md`, con `review=` igual al
   `headRefOid` que leíste en el paso 2 -el head en conflicto, no el nuevo
   tras el merge-. El marcador lleva `merge=1` (DEVKIT-262, H1 de la
   revisión del PR 151): así `decide` en `watch.sh` y `fix-publish.sh` la
   excluyen de `human_cutoff`, de la guarda de tres ciclos y de
   `head_fix_body` -esta respuesta no atiende ningún hallazgo real ni ningún
   comentario humano, y contarla ahí adelantaría el corte de un comentario
   humano sin responder, sumaría un ciclo que nadie resolvió, o taparía una
   espera de aprobación pendiente sobre el head anterior-:

   ```
   <!-- devkit-fix sha=<head nuevo> review=<head del paso 2> merge=1 -->
   <!-- devkit-fixes -->
   H0 | atendido | <sha corto del commit de merge>
   <!-- /devkit-fixes -->
   ```

   `H0` es el id fijo de esta acción, reservado y distinto de cualquier
   `H<n>` de un informe real. Publícala con `fix-publish.sh`, igual que el
   paso 8: reconoce `H0` como válido siempre, sin compararlo contra los
   hallazgos del informe vigente -el conflicto puede llegar a mitad de un
   ciclo `CAMBIOS` real, con hallazgos que todavía no atendiste-. El head
   nuevo queda distinto del que revisó el último informe, así que el ciclo
   sigue con `revisar`: `decide` en `watch.sh` ya lo hace solo, sin caso
   especial para esto.
8. No cambies el `Estado` de la card: `fix-publish.sh` ya la dejó en
   `Revisión automática`, porque el merge trae un commit; si sale con 3, muévela
   tú, igual que en el paso 9.
9. Limpia la copia de trabajo si la creaste, toca `/run/devkit/poke` y
   responde con una línea, igual que los pasos 10 a 12.

## Un dominio bloqueado

Si algún comando de los pasos de arriba falla con "connection refused",
corre `devkit-net-denied` para confirmarlo. Sobre la rama de la card,
`devkit recreate` no sirve: lee `domains` de `origin/main`, donde la card aún
no llegó, así que el dominio no le llega antes del merge (DEVKIT-182). En su
lugar, sin publicar ninguna respuesta `devkit-fix`:

1. Agrega el dominio a `domains` de `.devkit/devkit.toml`, comitea
   (`fix(<Clave>): agregar <dominio> a domains`) y pushea.
2. Resuelve el proyecto con `hostname`, como comando aparte: en headless, un
   `Bash` con sustitución de comando (`$(...)`) dentro del argumento de
   `task-block.sh` pide aprobación aunque el prefijo esté permitido, y nadie
   la da (H4, DEVKIT-182). La rama ya la tienes de `headRefName` (paso 2); no
   la vuelvas a resolver con `git branch --show-current`, porque fuera de la
   copia de trabajo `/tmp/devkit-fix-<N>` devuelve `main`. Con esos dos
   valores literales, bloquea la card con `DEVKIT_HALLAZGO_TITULO` puesta
   antes del comando, en la misma línea -no en una asignación de shell
   aparte, que sin `export` no pasaría al comando siguiente-: le dice a
   `task-block.sh` que además del bloqueo cree una card de hallazgo en
   DEVKIT -un dominio nuevo bloqueado es un problema del template, no de la
   card en curso (DEVKIT-184)-:

   ```sh
   DEVKIT_HALLAZGO_TITULO="Dominio <dominio(s)> bloqueado por el proxy en <proyecto>" "${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh" <Clave> "Qué intenté: <comando> necesitaba <dominio(s)>, rechazados por el proxy. Qué necesito: corre devkit proxy <proyecto> --ref <headRefName> en el host, mueve la card a En progreso y relanza con dk task-start <Clave>."
   ```

   y termina ahí: el motivo lleva los dominios para que el humano los vea
   antes de aprobarlos. Limpia la copia de trabajo si la creaste (paso 4).

## Reglas

- Nunca `gh pr review` de ningún tipo, nunca `gh pr merge`, nunca push a
  `main`, nunca `--force`. El corrector solo escribe en la rama de la card y
  en los comentarios del PR.
- No amplíes el alcance: un hallazgo no autoriza a refactorizar lo que no
  nombra. Lo que descubras fuera del alcance va a una card nueva con
  `task-create`, y se menciona en la línea de respuesta del hallazgo.
- La guardia contra bucles infinitos (tres ciclos respondidos y otro
  `CAMBIOS` sobre el head vigente → `task-block.sh`) la aplica el bucle del
  contenedor, no esta skill. Si recibes un hallazgo
  que ya atendiste dos veces con el mismo texto, en vez de insistir bloquea
  la card con `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh"
  <Clave> "<motivo>"`, con ese hallazgo como motivo.
- Modo headless (`claude -p "/task-fix <Clave> [texto]"`): sin preguntas.
  Si falta algo (card sin PR, PR cerrado, hallazgo ilegible), responde qué
  falta y termina sin tocar la rama. Un hallazgo ilegible se responde como
  `descartado | formato inválido` y se sigue con los demás.
