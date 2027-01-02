---
name: epic-plan
description: Descompone una Épica aprobada (en Lista) en Tareas hijas ordenadas (de dos a ocho, sin relleno), las deja en Lista, publica el desglose como comentario; el bucle toma la primera. Si el diseño da un solo cambio, no crea hijas: convierte la Épica en Tarea, la deja en Lista y lo explica en un comentario. Si da más de ocho hijas, parte la Épica: la original sigue y lo que sobra va a una Épica nueva en Por refinar; si no se puede partir limpio, bloquea. Úsala cuando el humano mueva una Épica a Lista o pida planificarla. Argumento: la Clave de la Épica, por ejemplo DEVKIT-1.
---

# epic-plan

Argumento: Clave de la Épica (`CÓDIGO-n`).

## Pasos

1. Localiza la Épica en Tareas (por `ID` y `Proyecto`, como dice el
   `README.md` de skills). Si `Nivel` es Tarea (por ejemplo, ya se convirtió),
   no toques nada: di en una línea que ya es una Tarea y que no hay nada que
   planificar, y termina sin error. Verifica que `Nivel` es Épica y `Estado`
   es `Lista`. Si `Estado` es `En progreso`, compara los Criterios de aceptación
   vigentes -los del cuerpo tal cual están ahora, el humano pudo haberlos
   editado ahí en vez de comentar- contra el último comentario de desglose:
   si traen algo nuevo (DEVKIT-94: relanzamiento sobre una Épica ya
   planificada, para no repetir lo del grupo 3 de DEVKIT-59, que quedó sin
   hijas propias para un criterio agregado tarde), sigue igual: el paso 5
   evita duplicar las hijas que ya existen. Con cualquier otro `Estado`,
   detente y explica por qué en una línea.
2. Lee su Objetivo, Criterios de aceptación y Notas. Lee también el estado del
   repo: `git log --oneline -20`, estructura de directorios, `AGENTS.md`. Y lee
   el estado de la cola, lo que todavía no aterrizó en el repo (DEVKIT-626):
   - Las cards del proyecto en `Lista` y `En progreso`, con Clave y título: los
     títulos dicen qué mecanismo se va a cambiar. Es una sola consulta a
     Tareas, que trae todas las cards; la Clave se arma como dice el
     `README.md` de skills.
   - Los archivos que toca cada PR abierto: son la fuente autoritativa de qué
     se está cambiando en este momento. Es una sola consulta a GitHub, que trae
     todos los PR con sus archivos; por ejemplo, `gh pr list --state open
     --limit 100 --json number,headRefName,files`.

   No abras el cuerpo de cada card: solo el de la que, por su título o por los
   archivos de su PR, apunta al mismo archivo o al mismo mecanismo que la
   Épica. Si una de las dos consultas falla, sigue con la otra y dilo en el
   comentario de desglose (o en el de conversión); no bloquees la Épica por eso.
3. Diseña las hijas. Reglas de corte:
   - Cada hija cabe en una rama de menos de un día y produce un PR revisable
     en menos de quince minutos.
   - Cada hija tiene criterios de aceptación propios y verificables.
   - Tamaño de una hija (DEVKIT-94): un solo cambio observable -un comando,
     una opción, un script, una regla de una skill-, con un diff estimado de
     menos de 150 líneas y como máximo cinco criterios de aceptación. Un
     criterio que necesita otra prueba distinta del resto (otro comando para
     verificarlo, otro archivo que tocar sin relación con los demás) es otra
     card, no un sexto criterio de la misma. DEVKIT-81 agrupó cuatro
     criterios de ese tipo y costó 125 turnos y tres revisiones; DEVKIT-74,
     seis líneas de cambio, 93 turnos igual: el tamaño de la card, no el del
     cambio, dispara el costo.
   - El conjunto cubre todos los criterios de la Épica y nada más. Distingue
     dos cosas que se parecen (DEVKIT-624):
     - **Texto que el cambio deja falso**: queda dentro del alcance y nunca
       sale a `Por refinar`. La prueba no depende de tu criterio: si el
       cambio de la Épica deja falso un texto versionado del repo,
       corregirlo es parte de la Épica. Si el texto seguiría siendo cierto
       después del cambio, es trabajo nuevo y puede salir.
     - **Trabajo nuevo**, que excede el alcance: va a una Épica nueva en Por
       refinar vía `task-create` y ahí espera al humano. Trabajo nuevo nunca
       nace en `Lista` ni entra como criterio de una card de esta Épica.

     Dónde mirar primero en el repo del template (DEVKIT-625):
     - `devkit/scripts/comandos.txt`
     - `devkit/agents/skills/README.md`
     - `infra/gcp/README.md`
     - el cuerpo de cada `SKILL.md`: `devkit/agents/skills/*/SKILL.md`
     - las plantillas: `devkit/README.tmpl.md` y
       `devkit/agents/*.template.*`
     - `AGENTS.md`

     La lista dice por dónde empezar, no acota la prueba: vale para cualquier
     texto versionado. Esas rutas son las del repo del template; en otro
     proyecto la prueba es la misma, con sus propios archivos.

     En el repo del template, `README.md` de la raíz no se edita a mano: se
     regenera con `devkit/scripts/gen-readme.sh`, y por eso tocar
     `comandos.txt` o la `description` de una `SKILL.md` obliga a regenerarlo
     en la misma card, no en una hija aparte. Sus demás fuentes están en
     `AGENTS.md`.

     Dónde entra la corrección de un texto que queda falso:
     - En el mismo archivo o el mismo comando que cambia una hija: criterio
       de aceptación de esa hija.
     - En un archivo aparte que ninguna otra hija toca: una hija más de la
       misma Épica, en `Lista`, con la que hace el cambio en `Depende de`
       (antes de ese merge, la corrección describiría algo que no existe).
     - En un archivo aparte que otra hija ya toca: criterio de esa otra, que
       va después de la que hace el cambio y la lleva en `Depende de`.
     - Si la Épica es un solo cambio, la corrección no la parte en dos hijas:
       entra como criterio de la propia card, sea cual sea el archivo (ver
       "Conversión en Tarea").
   - Cuántas hijas (DEVKIT-500): las que den las reglas de arriba. No hay
     mínimo: nunca inventes hijas de relleno ni bloquees una Épica por
     pequeña. Decide sin preguntar:
     - Una sola, es decir, toda la Épica cumple el tamaño de una hija: no
       crees ninguna y sigue en "Conversión en Tarea". Solo vale si la Épica
       tiene cero hijas; si ya tiene alguna, sigue estos pasos.
     - De dos a ocho: crea exactamente esas.
     - Más de ocho: la Épica es demasiado grande; sigue con la partición del
       paso 4 antes de crear nada.
   - Dependencias (DEVKIT-628). Compara cada hija con las demás hijas y
     también con las cards en cola que leyó el paso 2: las que están en
     `Lista` o `En progreso` y las que tienen un PR abierto en `Revisión
     automática` o `Lista para merge`. La propia Épica y sus hijas no cuentan
     como cards en cola. Para cada par, anota qué archivos va a tocar cada
     una; de una card en cola, los de su PR y, si no tiene, los que diga su
     cuerpo.
     - **Si tocan los mismos archivos, dependen**, y la que espera lleva a la
       otra en `Depende de` hasta que esté `Hecha` (mergeada). Entre hijas,
       espera la de mayor `Orden`.
     - Contra una card en cola espera siempre la hija nueva: nace con esa
       card en `Depende de` y con el motivo en sus Notas. No edites el
       `Depende de` de la card en cola.
     - Excepción: si la card en cola ya espera a la Épica o a una de sus
       hijas, no declares la dependencia inversa: sería un ciclo y la cola no
       tomaría ninguna de las dos.
     - También depende la hija que necesita código que otra hija o una card
       en cola crea (un script, una función), aunque no edite su archivo.
     - Si no comparten archivos ni código, no dependen, aunque una siga a la
       otra en `Orden`.
     - **Mismo mecanismo en archivos distintos** (las dos resuelven la misma
       necesidad, por ejemplo mostrar un dato en el log de CI): no hay
       dependencia; las Notas de la hija nombran la otra card y la
       convención. Contra una card en cola, la convención es la que esa card
       establece.
     - Entre dos hijas con el mismo mecanismo, la convención la decide este
       plan y va en las Notas de las dos.
     - Una card `Bloqueada` con PR abierto no está en cola y nadie sabe
       cuándo aterriza: si su PR toca los archivos de una hija, nómbralo en
       las Notas de la hija, sin dependencia.

     La cola arranca la siguiente hija aunque otra espere el merge
     (DEVKIT-474): `Depende de` es lo único que la retiene, así que es
     obligatorio si comparten archivos o código.
4. Partición (solo si el paso 3 dio más de ocho hijas):
   - Las hijas que ya existían antes de este desglose (`Padre` = la Épica,
     de un relanzamiento previo) se quedan siempre en la original: no
     cuentan para el corte de "las primeras ocho". Del resto, agrupa en dos
     conjuntos usando la matriz de archivos y de dependencias de código del
     paso 3: junta primero las que comparten archivos o dependen entre sí, y
     completa hasta ocho, en `Orden`, en la Épica original; el resto sale a
     una Épica nueva. Si algún archivo aparece en hijas de los dos
     conjuntos, la partición no es limpia: salta al último punto de este
     paso. Trata también como cruce cualquier dependencia de código del
     paso 3 entre los dos conjuntos: si una hija que se queda depende de
     código de una que sale, la partición tampoco es limpia -la original no
     puede avanzar sin una Épica que queda bloqueada en Por refinar-; si es
     al revés, la partición sigue limpia y la Épica nueva lleva a la
     original en `Depende de`, además de las dependencias propias de sus
     hijas.
   - Revisa los Criterios de aceptación vigentes de la Épica: cada uno debe
     quedar cubierto por hijas de un solo conjunto. Si alguno necesita
     hijas de los dos lados, la partición tampoco es limpia.
   - Partición limpia: crea la Épica nueva con `task-create` (nace en `Por
     refinar`, su comportamiento por defecto), con el Objetivo y los
     Criterios de aceptación que cubren solo las hijas que salieron.
     Reescribe el Objetivo y los Criterios de aceptación de la Épica
     original para que cubran solo las hijas que se quedan, y agrega en sus
     Notas la línea `Partida el <fecha ISO>: <qué salió> pasó a <Clave
     nueva>.`. Busca en Tareas del proyecto las cards (cualquier `Estado`)
     que tengan la Épica original en `Depende de` y agrégales también la
     Clave nueva: recortar los Criterios de una Épica en Lista o En
     progreso es reducción de alcance, no ampliación, así que no hace
     falta la aprobación del humano que sí pide crecer una card. Sigue con
     el paso 5 usando solo las hijas que se quedaron.
   - Partición no limpia (archivos o criterios cruzados): bloquea la
     Épica con `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh"
     <Clave> "<motivo>"`, con la propuesta de partición en el motivo -qué
     hijas irían a cada lado y qué la cruza- y termina aquí, sin crear
     ninguna hija.
5. Si alguna hija ya existe (misma Épica como Padre), no la dupliques:
   reutilízala y ajusta `Orden`.
6. Crea las hijas con `task-create`, con `Padre` = la Épica, `Nivel` Tarea,
   `Orden` 1..n, `Depende de` según las reglas del paso 3 y `Estado`
   **`Lista`**: la aprobación de la Épica cubre a sus hijas. Las reglas
   comparan también con las cards en cola: una hija sin hermanas anteriores
   puede nacer con `Depende de`, y esa dependencia se pone al crearla, porque
   en `Lista` el bucle la puede tomar enseguida. En las Notas de cada hija, lo
   que pida el paso 3: el motivo de cada `Depende de` (qué archivos comparten
   o de qué cambio depende) y, si hay un mecanismo común, la otra card y la
   convención.
7. Publica en la Épica un comentario con el desglose: una línea por hija con
   Clave, título y dependencias ("espera a Hecha de X" o "sin
   dependencias"). Si el paso 4 partió la Épica, agrega una
   línea con qué salió, la Clave nueva y que espera en Por refinar a que el
   humano la mueva a Lista. Máximo doce líneas.
8. Mueve la Épica a `En progreso`.
9. Termina aquí: no consultes la cola ni lances nada. Cierra diciendo que las
   hijas quedaron en `Lista` y que el bucle toma la primera libre en su
   siguiente pasada; no afirmes que alguna ya arrancó. Agrega que, si el
   bucle no está tomando cards (está en pausa, o el contenedor no tiene
   `GH_TOKEN`), el humano la lanza con `dk task-start <Clave>` desde su
   terminal, con la Clave real de esa hija. No lances desde aquí: el Bash de
   la skill no tiene la credencial de Claude y el lanzamiento fallaba siempre
   (DEVKIT-556). Tampoco trabajes la hija en esta misma ejecución: correría
   con el rol `revisión` de `epic-plan` (modelo fuerte, esfuerzo alto) en vez
   del rol `implementación` que le toca (DEVKIT-50).

## Conversión en Tarea

Solo llegas aquí desde el paso 3, cuando el diseño da una sola hija
(DEVKIT-500). Una Épica con una sola hija es una capa de más: se ejecuta la
propia card.

1. Consulta en Tareas las cards con `Padre` = la Épica, en cualquier `Estado`.
   Si hay alguna, no conviertas (quedarían huérfanas): vuelve al paso 5.
2. Publica en la card un comentario, antes de cambiar nada: "Convertida de
   Épica a Tarea por epic-plan: <el cambio, en una frase>. Es un solo cambio
   observable y una Épica con una sola hija es una capa de más. Corre como card
   suelta." Si el cambio deja falso algún texto (regla del paso 3), añade al
   comentario "Criterios añadidos:" y cada uno tal como va a quedar en el
   cuerpo. La card convertida recibe el mismo trato que una hija en las reglas
   de dependencias del paso 3: si comparte archivos o código con una card en
   cola, añade "Depende de <Clave>: <motivo>."; si comparten mecanismo, añade
   "Convención: <la convención>, la de <Clave>.". Si el comentario ya está de
   un intento anterior, no lo repitas.
3. Si hay criterios que añadir, agrégalos antes de convertir al final de los
   Criterios de aceptación de la card, sin reescribir los que ya están ni
   duplicar los de un intento anterior. Después, en una sola actualización:
   `Nivel` = Tarea, `Estado` = `Lista` y, si las reglas de dependencias lo
   piden, suma a `Depende de` la card en cola, sin quitar lo que ya tenía. Si
   `Prioridad` está vacía, pon `media`; si `Agente` está vacío, el agente en
   curso (`claude` o `codex`): sin ellos la cola no la ordena bien. No toques
   nada más: `Tipo` y el resto del cuerpo quedan como estaban.
4. Termina aquí. No crees hijas, no la pases a `En progreso` y no lances
   `task-start`: el bucle la toma de `Lista` como card suelta.

## Reglas

- El humano puede vetar en cualquier momento moviendo una hija a Backlog o
  Bloqueada. No discutas el veto; respétalo.
- Si la Épica no tiene criterios de aceptación, no planifiques: bloquéala
  con `"${DEVKIT_SCRIPTS_DIR:-/opt/devkit/scripts}/task-block.sh" <Clave>
  "<motivo>"` pidiendo criterios.
