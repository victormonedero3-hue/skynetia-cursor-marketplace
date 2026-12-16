#!/usr/bin/env bash
# Guarda de exfiltración por git (gitcopies / Unit 42, 15/12/2026) — versión 2.
# Hook PreToolUse (matcher Bash) de Claude Code. Lee el JSON por stdin (tool_input.command y cwd).
# Bloquea (exit 2 + mensaje en stderr) todo "git push", "git remote add/set-url", "git config" de destino,
# send-pack/http-push, alias que los usen y scripts en línea, cuyo destino EFECTIVO no sea
# github.com/victormonedero3-hue/ (aplica insteadOf/pushInsteadOf y pushurl).
# Rechaza también los contextos ambiguos (cd con variables, GIT_DIR, --git-dir, env -C, cambio de usuario con
# sudo/su/runuser/doas/pkexec, que traen otro HOME, otra configuración y, con login, otro directorio) y cualquier error interno.
# Dependencias: bash y python3 (analiza con shlex; no ejecuta nada de lo que lee).
# xargs/parallel completan la orden con argumentos que llegan por la entrada o tras ":::"; el hook no los ve,
# así que dentro de ellos rechaza git push/send-pack/http-push, remote add/set-url, config de escritura,
# submodule foreach, alias y cualquier orden git o programa que llegue por la entrada. La orden de parallel se
# analiza como texto de shell (parallel la une y la pasa a un shell) y parallel también se reconoce tras un envoltorio.
# Un lanzador (envoltorio, cambio de usuario, shell o intérprete) que dentro de xargs/parallel no define su propia
# orden la recibe de la entrada: se trata como orden dinámica. su/runuser: -c, --command y --session-command en
# todas sus formas (agrupada, pegada, con "=" y abreviada) se analizan igual.
# Órdenes como texto: el código de toda opción declarada en LANZ_CODIGO (su/runuser -c, --command, --session-command;
# flock -c/--command; script -c/--command) y el texto de watch sin -x (watch lo pasa a sh -c) se analizan como comando
# de shell, fuera y dentro de xargs/parallel, con el mismo contexto y un nivel más de profundidad. En lote, si la
# entrada completa ese texto (watch sin -x) o falta el valor de la opción, es una orden dinámica.
# Limitación: solo inspecciona comandos de shell; no ve lo que haga un script o fichero ejecutado por dentro,
# ni las órdenes que un intérprete lea de un fichero o de la entrada estándar.
set -u
if ! command -v python3 >/dev/null 2>&1; then
  if grep -Eqi 'git[^|;&]*(push|remote|config|send-pack)|\.git/config'; then
    echo "guard-git-push: python3 no está disponible y el comando menciona git push/remote/config; se bloquea por seguridad." >&2
    exit 2
  fi
  exit 0
fi
read -r -d '' CODIGO <<'PY'
import json, os, re, shlex, subprocess, sys

PROPIO = re.compile(r"^(https?://([^@/]*@)?|ssh://git@|git://|git@)github\.com[:/]victormonedero3-hue/[A-Za-z0-9._-]+/?$", re.I)
CFG_PELIGRO = re.compile(r"^(url\..*|remote\..*|alias\..*|include\..*|includeif\..*|core\.(sshcommand|gitproxy|askpass|hookspath|fsmonitor|pager|editor)|http\..*proxy|credential\..*|protocol\..*|push\..*|branch\..*\.(remote|pushremote)|init\.templatedir)$", re.I)
ENV_PELIGRO = re.compile(r"^(GIT_SSH|GIT_SSH_COMMAND|GIT_PROXY_COMMAND|GIT_CONFIG[A-Z_0-9]*|GIT_EXEC_PATH|GIT_ASKPASS|GIT_TEMPLATE_DIR|HOME|XDG_CONFIG_HOME|PATH|LD_PRELOAD)=", re.I)
ENV_CONTEXTO = re.compile(r"GIT_(DIR|WORK_TREE|COMMON_DIR|CEILING_DIRECTORIES|DISCOVERY_ACROSS_FILESYSTEM|NAMESPACE|OBJECT_DIRECTORY)\b")
ENVOLTORIOS = {"env","sudo","pkexec","command","time","nohup","exec","nice","timeout","builtin","stdbuf","setsid","ionice","doas","then","do","else","!","{","xargs","watch","flock","unshare","chroot","strace","find","parallel","busybox","script","su","runuser","chronic","caffeinate","arch"}
SHELLS = {"bash","sh","zsh","dash","ksh"}
# Programas que el hook sabe analizar; dentro de un envoltorio se buscan todos por igual (también parallel).
INTERESANTES = {"git","eval","env","sudo","doas","pkexec","xargs","parallel","find","time","timeout","nohup","command","exec","su","runuser"} | SHELLS
INTERPRETES = re.compile(r"^(python[0-9.]*|node|nodejs|perl|ruby|php|lua|osascript|awk|gawk|deno|bun)$")
OPC_CAMBIA_DIR = {"-C","--chdir","-D","--directory","-execdir","-okdir"}
# Formas largas con valor pegado o sinónimos que también fijan otro directorio o raíz (unshare --wd, sudo --chroot...).
PREF_CAMBIA_DIR = ("--chdir=","--directory=","--wd","--workdir","--working-directory","--root","--chroot")
# Cambian de usuario: la orden corre con otro HOME y otra configuración de git y, con login (sudo -i, su -,
# runuser -l), en otro directorio. Lo que el hook comprueba no es el contexto real, así que no es fiable.
CAMBIA_USUARIO = {"sudo","su","runuser","doas","pkexec"}
# Lanzadores: opciones cortas y largas que llevan valor y argumentos fijos antes de la orden (timeout DURACIÓN,
# flock FICHERO, chroot RAÍZ). Sirve para saber si entre sus argumentos hay una orden o solo opciones y valores.
LANZ_VALOR = {
    "sudo": ("aCcDghpRrTtUu", ("--auth-type","--chdir","--chroot","--close-from","--command-timeout","--group","--host","--other-user","--prompt","--role","--type","--user"), 0),
    "doas": ("aCu", (), 0),
    "pkexec": ("", ("--user",), 0),
    "su": ("gGsw", ("--group","--supp-group","--shell","--whitelist-environment"), 0),
    "runuser": ("gGsuw", ("--group","--supp-group","--shell","--user","--whitelist-environment"), 0),
    "nice": ("n", ("--adjustment",), 0),
    "ionice": ("cnpPu", ("--class","--classdata","--pid","--pgid","--uid"), 0),
    "timeout": ("ks", ("--kill-after","--signal"), 1),
    "stdbuf": ("eio", ("--error","--input","--output"), 0),
    "time": ("fo", ("--format","--output"), 0),
    "exec": ("a", (), 0),
    "watch": ("nq", ("--interval","--equexit"), 0),
    "flock": ("Ew", ("--conflict-exit-code","--timeout","--wait"), 1),
    "unshare": ("GRSw", ("--map-group","--map-groups","--map-user","--map-users","--propagation","--root","--setgid","--setgroups","--setuid","--wd"), 0),
    "chroot": ("", ("--groups","--userspec"), 1),
    "strace": ("abeEIoOpPsSuXU", ("--output","--attach","--user","--env","--string-limit"), 0),
    "script": ("BEIOT", ("--echo","--log-in","--log-io","--log-out","--log-timing","--logging-format","--output-limit"), 0),
    "caffeinate": ("tw", (), 0),
    "arch": ("", ("-arch",), 0),
}
# Opciones cuyo valor es el código que se ejecuta. En su/runuser (sin -u) y script la orden solo llega por ahí:
# un argumento suelto es un usuario o un fichero, no una orden.
LANZ_CODIGO = {"su": ("c", ("--command","--session-command")), "runuser": ("c", ("--command","--session-command")),
               "flock": ("c", ("--command",)), "script": ("c", ("--command",))}
SOLO_CODIGO = {"su","runuser","script"}
# Lanzadores que unen su orden en un texto y lo pasan a un shell salvo en modo exec (watch sin -x/--exec).
LANZ_TEXTO = {"watch"}
# Opciones de watch sin valor que pueden ir agrupadas antes de -x (-tx); cualquier otra letra deja la duda y no hay exec.
WATCH_SIN_VALOR = set("bcCeghprtvw")
# Para que su código se analice también tras otro envoltorio (nohup flock ..., sudo script -c ...), son interesantes.
INTERESANTES |= set(LANZ_CODIGO) | LANZ_TEXTO
SHELL_VALOR = {"-o","+o","-O","+O","--rcfile","--init-file"}
CODIGO_INTERP = ("-c","-e","-E","-r","-p","--eval","--print")
INTERP_VALOR = {"-W","-X","-I","--require","-d","-v","-F","--input-type"}
OPC_GIT_CON_VALOR = {"-C","-c","--git-dir","--work-tree","--namespace","--exec-path","--super-prefix","--config-env","--list-cmds","--attr-source"}
SEPARADORES = set("();<>|&")
CONFIG_GIT = re.compile(r"(\.git/config|\.gitconfig|\.config/git/config)")
ESCRITORES = {"tee","cp","mv","install","dd","truncate","ed","ex","vi","vim","nano","ln","rsync","patch"}
BT = chr(96)
ASIGNACION = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
# xargs y parallel: añaden a la orden argumentos que el hook no ve (stdin, ":::", "::::").
LOTE = {"xargs","parallel"}
MARCADOR = re.compile(r"^\{[^{}\s]*\}$")
FUENTES_PARALLEL = {":::","::::",":::+","::::+"}
XARGS_VALOR = {"-I","-L","-n","-P","-s","-d","-E","-a","--arg-file","--delimiter","--max-args","--max-procs","--max-chars","--max-lines","--eof","--process-slot-var"}
PARALLEL_VALOR = {"-I","-j","-P","-S","-n","-N","-L","-d","-E","-a","-C","--jobs","--sshlogin","--sshloginfile","--slf","--colsep","--delimiter","--arg-file","--max-args","--max-replace-args","--max-lines","--env","--workdir","--wd","--tmpdir","--joblog","--results","--res","--timeout","--retries","--delay","--tagstring","--tag-string","--memfree","--load","--nice","--basefile","--bf","--return","--transferfile","--tf","--sshdelay","--block","--block-size","--recstart","--recend","--header","--limit","--termseq","--rpl"}
TEXTO = ""

def bloquear(motivo):
    sys.stderr.write("BLOQUEADO por guard-git-push: " + motivo + "\n")
    sys.stderr.write("Solo se permite git push / git remote hacia github.com/victormonedero3-hue/. Si es legítimo, que lo ejecute Víctor a mano.\n")
    sys.exit(2)

def es_propio(url):
    return bool(PROPIO.match(url.strip().strip("'\"")))

def git(cwd, args):
    try:
        r = subprocess.run(["git"] + args, cwd=cwd or None, capture_output=True, text=True, timeout=10)
        return r.returncode, r.stdout.strip()
    except Exception:
        return 1, ""

def literal(p):
    return not re.search(r"[$" + BT + r"~*?\[\]{}!\\]", p)

def subcomandos(texto):
    res, i = [], 0
    while i < len(texto):
        if texto.startswith("$(", i) or texto.startswith("<(", i) or texto.startswith(">(", i):
            n, j = 1, i + 2
            while j < len(texto) and n:
                n += (texto[j] == "(") - (texto[j] == ")")
                j += 1
            res.append(texto[i+2:j-1 if n == 0 else j]); i += 2
        elif texto[i] == BT:
            j = texto.find(BT, i + 1)
            if j == -1: j = len(texto)
            res.append(texto[i+1:j]); i = j + 1
        else:
            i += 1
    return res

def segmentos(texto):
    lex = shlex.shlex(texto.replace("\r", "\n").replace("\n", " ; "), posix=True, punctuation_chars=True)
    lex.whitespace_split = True
    lex.commenters = ""
    segs, act, seps = [], [], []
    for t in lex:
        if t and all(c in SEPARADORES for c in t):
            if act: segs.append(act)
            act = []
            seps.append(t)
        else:
            act.append(t)
    if act: segs.append(act)
    return segs, seps

class Ctx:
    def __init__(self, cwd, amb, lote=False, repl=frozenset()):
        self.cwd, self.amb, self.lote, self.repl = cwd, amb, lote, repl
    def copia(self):
        return Ctx(self.cwd, self.amb, self.lote, self.repl)

def cambia_dir(t):
    return t in OPC_CAMBIA_DIR or t.startswith(PREF_CAMBIA_DIR)

def interesante(t):
    b = os.path.basename(t)
    return b in INTERESANTES or bool(INTERPRETES.match(b))

def opciones_env(resto):
    # Opciones de env como las lee getopt: agrupadas (-iS, -vC), pegadas (-S'...', -C../x) y largas abreviadas (--split=).
    # Devuelve las cadenas de -S, si alguna opción cambia de directorio y dónde se detiene (primera palabra que no es opción).
    cadenas, dir_ = [], False
    k = 0
    while k < len(resto):
        t = resto[k]
        if t == "--":
            break
        if t.startswith("--"):
            nombre, igual, valor = t[2:].partition("=")
            if not nombre:
                break
            if "split-string".startswith(nombre) or "chdir".startswith(nombre) or "unset".startswith(nombre) or "argv0".startswith(nombre):
                if not igual:
                    k += 1
                    valor = resto[k] if k < len(resto) else ""
                if "split-string".startswith(nombre):
                    cadenas.append(valor)
                elif "chdir".startswith(nombre):
                    dir_ = True
            k += 1
            continue
        if t == "-":
            k += 1
            continue
        if not t.startswith("-"):
            break
        for n, c in enumerate(t[1:], 1):
            if c in "SCua":
                valor = t[n+1:]
                if not valor:
                    k += 1
                    valor = resto[k] if k < len(resto) else ""
                if c == "S":
                    cadenas.append(valor)
                elif c == "C":
                    dir_ = True
                break
        k += 1
    return cadenas, dir_, k

def leer_lanzador(prog, resto):
    # Lee los argumentos de un lanzador como getopt: opciones agrupadas (-iu root), pegadas (-cCÓDIGO), largas con "="
    # o separadas y largas abreviadas (--comm=). Una abreviatura que encaja con código y con valor cuenta como código.
    # Devuelve (índice de la orden o None, códigos de -c/--command/--session-command, una opción de código sin valor).
    cortas, largas, fijos = LANZ_VALOR.get(prog, ("", (), 0))
    ccod, lcod = LANZ_CODIGO.get(prog, ("", ()))
    permuta = prog in SOLO_CODIGO
    codigos, sin_valor, libres, usuario = [], False, [], False
    def tomar(k, pegado, es_cod):
        nonlocal sin_valor
        if pegado:
            v = pegado
        elif k + 1 < len(resto):
            k += 1; v = resto[k]
        else:
            v = None
        if es_cod:
            if v is None: sin_valor = True
            else: codigos.append(v)
        return k
    k = 0
    while k < len(resto):
        t = resto[k]
        if t == "--":
            libres += list(range(k + 1, len(resto)))
            break
        if (t.startswith("--") and len(t) > 2) or t in largas:
            nombre, igual, v = t.partition("=")
            es_cod = any(c.startswith(nombre) for c in lcod)
            es_val = any(l.startswith(nombre) for l in largas)
            if es_cod or es_val:
                if igual:
                    if es_cod: codigos.append(v)
                else:
                    k = tomar(k, "", es_cod)
                if "--user".startswith(nombre) and len(nombre) > 2:
                    usuario = True
            k += 1
            continue
        if t == "-" and prog in ("su","runuser"):
            k += 1
            continue
        if t.startswith("-") and len(t) > 1:
            for n, c in enumerate(t[1:], 1):
                if c in ccod or c in cortas:
                    k = tomar(k, t[n+1:], c in ccod)
                    usuario = usuario or c == "u"
                    break
            k += 1
            continue
        libres.append(k)
        if not permuta:
            # Sin permutación (sudo, nice, timeout...): las opciones terminan en la primera palabra libre.
            libres += list(range(k + 1, len(resto)))
            break
        k += 1
    if permuta:
        orden = libres[0] if (prog == "runuser" and usuario and libres) else None
        return orden, codigos, sin_valor
    if len(libres) <= fijos:
        return None, codigos, sin_valor
    orden = libres[fijos]
    t = resto[orden]
    if ccod and (t == "-" + ccod or any(c.startswith(t.partition("=")[0]) for c in lcod if t.startswith("--"))):
        # flock FICHERO -c CÓDIGO
        nombre, igual, v = t.partition("=")
        if igual: codigos.append(v)
        else: tomar(orden, "", True)
        return None, codigos, sin_valor
    return orden, codigos, sin_valor

def watch_exec(opciones):
    # watch -x/--exec ejecuta la orden como argumentos; sin él une las palabras y las pasa a sh -c. Solo se da por exec
    # cuando no hay duda: -x solo o tras letras sin valor, o --exec y sus abreviaturas únicas (--ex). Si hay duda, modo shell.
    for t in opciones:
        if t.startswith("--"):
            nombre = t.partition("=")[0]
            if len(nombre) >= 4 and "--exec".startswith(nombre):
                return True
        elif t.startswith("-") and len(t) > 1:
            for c in t[1:]:
                if c == "x":
                    return True
                if c not in WATCH_SIN_VALOR:
                    break
    return False

def codigos_de_orden(prog, resto):
    # Fuente única de las órdenes que un lanzador recibe como texto (LANZ_CODIGO y LANZ_TEXTO). Devuelve
    # (códigos, falta el valor de una opción de código, la entrada de xargs/parallel se añade al texto).
    if prog not in LANZ_CODIGO and prog not in LANZ_TEXTO:
        return [], False, False
    orden, codigos, sin_valor = leer_lanzador(prog, resto)
    completa = False
    if prog in ("su","runuser"):
        for k, t in enumerate(resto):
            # Criterio anterior de las formas cortas agrupadas (-lc, -sc): se conserva por ser más conservador.
            if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", t) and k + 1 < len(resto):
                codigos.append(resto[k+1])
    if prog in LANZ_TEXTO and orden is not None and not watch_exec(resto[:orden]):
        # watch ORDEN...: une las palabras con espacios y las pasa a sh -c; en lote también las que añade la entrada.
        codigos.append(" ".join(resto[orden:]))
        completa = True
    return list(dict.fromkeys(codigos)), sin_valor, completa

def lanzador_en_lote(prog, resto, envs, e2, prof):
    # Dentro de xargs/parallel, un lanzador que no define su propia orden (xargs nohup, xargs sudo -u root,
    # parallel env ::: ...) ejecuta como programa lo que llega por la entrada: es una orden dinámica.
    codigos, sin_valor = [], False
    if prog == "env":
        cadenas, _, orden = opciones_env(resto)
        if any(c.strip() for c in cadenas):
            return
        if orden < len(resto) and resto[orden] == "--":
            orden += 1
    elif prog == "find":
        orden = next((k + 1 for k, t in enumerate(resto) if t in ("-exec","-execdir","-ok","-okdir")), len(resto))
    else:
        orden, codigos, sin_valor = leer_lanzador(prog, resto)
        if orden is None:
            orden = len(resto)
    while orden < len(resto) and ASIGNACION.match(resto[orden]):
        orden += 1
    if sin_valor or (orden >= len(resto) and not codigos):
        orden_dinamica("%s sin orden propia: el programa llega por la entrada" % prog)
        return
    if orden < len(resto):
        t = resto[orden]
        if es_dinamico(t, e2):
            orden_dinamica("el programa es %s" % t)
        elif not interesante(t) and os.path.basename(t) in ENVOLTORIOS:
            # Envoltorio que no está entre los programas interesantes (nice, stdbuf...): se mira también su orden.
            analizar_segmento(envs + resto[orden:], e2.copia(), prof + 1, False)

def shell_definido(resto):
    # ¿El shell recibe código o un script entre sus propios argumentos? Con -n no ejecuta nada.
    k = 0
    while k < len(resto):
        t = resto[k]
        if t in ("--","-"):
            return k + 1 < len(resto)
        if t in SHELL_VALOR:
            k += 2; continue
        if t[:1] in "-+" and len(t) > 1:
            if t[0] == "-" and not t.startswith("--") and "n" in t[1:]:
                return True
            k += 1; continue
        return True
    return False

def interprete_definido(resto):
    # ¿El intérprete recibe código, un módulo o un script entre sus propios argumentos?
    k = 0
    while k < len(resto):
        t = resto[k]
        if t in CODIGO_INTERP or t in ("-m","-f","--"):
            if k + 1 < len(resto) and not resto[k+1].startswith("-"):
                return True
            k += 1; continue
        if t in INTERP_VALOR:
            k += 2; continue
        if t.startswith("-") and len(t) > 1:
            k += 1; continue
        return True
    return False

def es_dinamico(t, ctx):
    # Marcador de xargs/parallel ({}, {.}, {1}, el texto de -I) o expansión del shell: el valor real no se ve.
    return bool(MARCADOR.match(t)) or t in ctx.repl or "$" in t or BT in t

def orden_dinamica(que):
    # El programa o el código llega por la entrada. Si el comando menciona git, se rechaza; si no, no hay nada que proteger aquí.
    if re.search(r"\bgit\b", TEXTO):
        bloquear("xargs/parallel ejecutan una orden que llega por la entrada (%s) en un comando que menciona git: no se puede comprobar" % que)

def reemplazos(prog, resto):
    rs = {"{}"} if prog == "parallel" else set()
    for k, t in enumerate(resto):
        if t in ("-I","-J") and k + 1 < len(resto):
            rs.add(resto[k+1])
        elif t.startswith("-I") and len(t) > 2:
            rs.add(t[2:])
        elif t in ("-i","--replace"):
            rs.add("{}")
        elif t.startswith("--replace="):
            rs.add(t.split("=",1)[1])
        elif prog == "xargs" and t.startswith("-i") and len(t) > 2:
            rs.add(t[2:])
    rs.discard("")
    return frozenset(rs)

def posicion_programa(prog, resto):
    valor = XARGS_VALOR if prog == "xargs" else PARALLEL_VALOR
    k = 0
    while k < len(resto):
        t = resto[k]
        if t == "--":
            return k + 1 if k + 1 < len(resto) else None
        if prog == "parallel" and t in FUENTES_PARALLEL:
            return k
        if t.startswith("-") and len(t) > 1:
            k += 2 if t in valor else 1
            continue
        return k
    return None

def evaluar_lote(prog, envs, resto, ctx, prof):
    # Todo lo que corre dentro de xargs/parallel se analiza como contexto ambiguo y en "modo lote".
    e2 = ctx.copia()
    e2.amb, e2.lote = True, True
    e2.repl = ctx.repl | reemplazos(prog, resto)
    if any(cambia_dir(t) for t in resto):
        ctx.amb = True
    p = posicion_programa(prog, resto)
    if p is None or resto[p] in FUENTES_PARALLEL:
        if prog == "parallel":
            # parallel sin orden: los argumentos de ":::" son las órdenes y se analizan como tales.
            fuente = None
            for t in resto:
                if t in FUENTES_PARALLEL:
                    fuente = t; continue
                if fuente in (":::",":::+"):
                    analizar(t, e2.copia(), prof + 1)
            if p is None or any(t in ("::::","::::+") for t in resto[p:]):
                orden_dinamica("parallel sin orden: usa como órdenes las líneas de la entrada o de un fichero")
        return  # xargs sin orden ejecuta echo
    if es_dinamico(resto[p], e2):
        orden_dinamica("el programa es %s" % resto[p])
        return
    if prog == "parallel":
        # GNU parallel une las palabras de la orden y las pasa a un shell: 'git push {}' en un solo
        # argumento es una orden completa. Se analiza como texto de shell hasta la primera fuente.
        fin = next((k for k in range(p, len(resto)) if resto[k] in FUENTES_PARALLEL), len(resto))
        analizar(" ".join([shlex.quote(e) for e in envs] + resto[p:fin]), e2.copia(), prof + 1)
        return
    analizar_segmento(envs + resto[p:], e2.copia(), prof + 1, False)
    # Solo un envoltorio o un shell pueden llevar otra orden entre sus argumentos (xargs grep -l git no es una orden git).
    if os.path.basename(resto[p]) in ENVOLTORIOS or os.path.basename(resto[p]) in SHELLS:
        for k in range(p + 1, len(resto)):
            if interesante(resto[k]):
                analizar_segmento(envs + resto[k:], e2.copia(), prof + 1, False)

def analizar(texto, ctx, prof=0):
    if prof > 6:
        bloquear("comando anidado demasiado profundo")
    if ENV_CONTEXTO.search(texto):
        ctx.amb = True
    if re.search(r">>?\s*[\x27\"]?\S*(\.git/config|\.gitconfig|\.config/git/config)", texto):
        bloquear("redirige texto a la configuración de git (.git/config)")
    for sub in subcomandos(texto):
        analizar(sub, ctx.copia(), prof + 1)
    try:
        segs, seps = segmentos(texto)
    except ValueError:
        if re.search(r"\bgit\b.*\b(push|remote|config|send-pack|http-push)\b", texto):
            bloquear("no se pudo analizar un comando con git push/remote/config (comillas sin cerrar)")
        if ctx.lote:
            orden_dinamica("orden de xargs/parallel no analizable")
        return
    simple = all(s in ("&&", ";") for s in seps)
    for seg in segs:
        analizar_segmento(seg, ctx, prof, simple)

def analizar_segmento(seg, ctx, prof, simple=False):
    i, envs = 0, []
    while i < len(seg) and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", seg[i]):
        envs.append(seg[i]); i += 1
    if i >= len(seg):
        if any(ENV_CONTEXTO.match(e) or ENV_PELIGRO.match(e) for e in envs) or any(e.split("=",1)[0] in ("HOME",) for e in envs):
            ctx.amb = True
        return
    prog = os.path.basename(seg[i])
    resto = seg[i+1:]
    if ctx.lote and es_dinamico(seg[i], ctx):
        orden_dinamica("el programa es %s" % seg[i])
        return
    if prog in CAMBIA_USUARIO:
        # Lo que se lance desde aquí corre como otro usuario (y quizá en otro directorio): contexto no fiable.
        # Solo afecta a esta orden; las siguientes del mismo comando siguen en el contexto de la sesión.
        ctx = ctx.copia()
        ctx.amb = True
    if prog in ("export","declare","typeset","local","readonly") and any(ENV_CONTEXTO.match(t) or ENV_PELIGRO.match(t + "=") for t in resto):
        ctx.amb = True
        return
    if prog in ("cd","pushd","popd","chdir"):
        arg = next((t for t in resto if not t.startswith("-") or t == "-"), None)
        if prog == "cd" and simple and arg and arg != "-" and literal(arg):
            nuevo = os.path.normpath(os.path.join(ctx.cwd or "/", os.path.expanduser(arg) if False else arg))
            if ctx.cwd and os.path.isdir(nuevo):
                ctx.cwd = nuevo
            else:
                ctx.amb = True
        else:
            ctx.amb = True
        return
    if re.match(r"^[$" + BT + r"(]", seg[i]) or "$" in seg[i] or BT in seg[i]:
        if re.search(r"\b(push|remote|send-pack|http-push|config)\b", " ".join(resto)):
            bloquear("el programa se resuelve por una variable o sustitución y el comando usa push/remote/config")
        return
    if prog in LANZ_CODIGO or prog in LANZ_TEXTO:
        # Órdenes como texto (su/runuser/flock/script -c, --command, --session-command y watch sin -x), en ejecución
        # normal y en lote: cada código se analiza como comando de shell con el contexto de esta orden.
        codigos, sin_valor, completa = codigos_de_orden(prog, resto)
        e2 = ctx.copia()
        if any(cambia_dir(t) for t in resto):
            e2.amb = True
        for c in codigos:
            analizar(c, e2.copia(), prof + 1)
        if ctx.lote and (sin_valor or completa):
            orden_dinamica("código de %s que llega o se completa por la entrada" % prog)
        if codigos and prog in SOLO_CODIGO:
            return
        # sigue en la rama de envoltorios: runuser -u ORDEN, flock FICHERO ORDEN, watch -x ORDEN y, en lote, si falta la orden
    elif prog in SHELLS:
        for k, t in enumerate(resto):
            if re.match(r"^-[A-Za-z]*c[A-Za-z]*$", t) or t == "--command":
                if k + 1 < len(resto):
                    analizar(resto[k+1], ctx.copia(), prof + 1)
                    return
                if ctx.lote:
                    # xargs sh -c / parallel sh -c ::: ...: el código es el argumento que añade el lote.
                    orden_dinamica("código de %s que llega por la entrada" % prog)
        if ctx.lote and not shell_definido(resto):
            # xargs bash / parallel sh ::: ...: el shell recibe de la entrada el código (-c ...) o el script.
            orden_dinamica("%s sin código ni script propios: llegan por la entrada" % prog)
        # sin -c: puede leer un script por stdin o un fichero; se sigue y se mira el resto de tokens
    if prog == "eval":
        if ctx.lote:
            # parallel eval ...: eval une también los argumentos que añade el lote.
            orden_dinamica("eval con argumentos de xargs/parallel")
        analizar(" ".join(resto), ctx.copia(), prof + 1)
        return
    if INTERPRETES.match(prog):
        codigo = " ".join(resto)
        if re.search(r"\bgit\b", codigo) and re.search(r"push|remote|send-pack|http-push|config|\.git/config", codigo):
            bloquear("script en línea (%s) que usa git push/remote/config: no se puede analizar" % prog)
        if ctx.lote and any(t in CODIGO_INTERP and (k + 1 >= len(resto) or MARCADOR.match(resto[k+1]) or resto[k+1] in ctx.repl) for k, t in enumerate(resto)):
            orden_dinamica("código de %s que llega por la entrada" % prog)
        elif ctx.lote and not interprete_definido(resto):
            orden_dinamica("%s sin código ni script propios: llegan por la entrada" % prog)
        return
    if prog in LOTE:
        evaluar_lote(prog, envs, resto, ctx, prof)
        return
    if prog in ENVOLTORIOS:
        e2 = ctx.copia()
        if any(cambia_dir(t) for t in resto) or prog == "chroot":
            ctx.amb = True; e2.amb = True
        if ctx.lote:
            lanzador_en_lote(prog, resto, envs, e2, prof)
        if prog == "env":
            # env -S "VAR=x git push ...": la cadena se divide en argumentos; se analiza como un comando.
            # Se aceptan las formas agrupadas (-iS), pegadas y largas abreviadas; -C agrupado cambia de directorio.
            cadenas, cambia, _ = opciones_env(resto)
            if cambia:
                ctx.amb = True; e2.amb = True
            for c in cadenas:
                analizar(c, e2.copia(), prof + 1)
        for k, t in enumerate(resto):
            if interesante(t):
                # Las asignaciones que el envoltorio pasa a la orden (env/sudo VAR=x git ...) cuentan como entorno de git.
                asign = [a for a in resto[:k] if ASIGNACION.match(a)]
                analizar_segmento(envs + asign + resto[k:], e2, prof + 1, False)
        return
    if prog != "git":
        if prog in ESCRITORES or (prog in ("sed","perl") and any(a.startswith("-i") or a == "--in-place" for a in resto)):
            if CONFIG_GIT.search(" ".join(seg)):
                bloquear("modifica la configuración de git a mano (.git/config)")
        return
    analizar_git(envs, resto, ctx, prof)

def analizar_git(envs, resto, ctx, prof):
    gdir, cfgs, j, amb = ctx.cwd, [], 0, ctx.amb
    while j < len(resto) and resto[j].startswith("-"):
        o = resto[j]
        if o == "-C" and j + 1 < len(resto):
            p = resto[j+1]
            if not literal(p):
                amb = True
            else:
                cand = os.path.normpath(os.path.join(gdir or "/", p))
                if gdir and os.path.isdir(cand): gdir = cand
                else: amb = True
            j += 2
        elif o in ("-c","--config-env") and j + 1 < len(resto):
            cfgs.append(resto[j+1]); j += 2
        elif o in ("--git-dir","--work-tree") and j + 1 < len(resto):
            amb = True; j += 2
        elif o.startswith("--git-dir=") or o.startswith("--work-tree="):
            amb = True; j += 1
        elif o in OPC_GIT_CON_VALOR and j + 1 < len(resto):
            j += 2
        else:
            j += 1
    if j >= len(resto):
        if ctx.lote:
            bloquear("xargs/parallel completan la orden git con argumentos que el hook no ve")
        return
    sub, args = resto[j], resto[j+1:]
    cl = Ctx(gdir, amb, ctx.lote, ctx.repl)
    if ctx.lote:
        if not re.match(r"^[A-Za-z0-9][A-Za-z0-9_-]*$", sub):
            bloquear("xargs/parallel ejecutan una orden git que llega por la entrada (%s)" % sub)
        if sub in ("push","send-pack","http-push"):
            bloquear("xargs/parallel añaden a git %s destinos o argumentos que el hook no ve" % sub)
        if sub == "remote":
            accion = next((a for a in args if not a.startswith("-")), None)
            if accion is None or accion in ("add","set-url"):
                bloquear("xargs/parallel completan git remote con argumentos que el hook no ve")
        if sub == "submodule" and (not args or args[0] == "foreach"):
            bloquear("xargs/parallel completan git submodule con órdenes que el hook no ve")
    if sub in ("push","remote","config","send-pack","http-push","submodule") or (cfgs and True):
        for c in cfgs:
            if CFG_PELIGRO.match(c.split("=",1)[0]):
                bloquear("git -c %s puede redirigir el destino o ejecutar algo" % c.split("=",1)[0])
        for e in envs:
            if ENV_PELIGRO.match(e):
                bloquear("la variable %s puede redirigir o ejecutar el push" % e.split("=",1)[0])
    if sub in ("push","send-pack","http-push"):
        evaluar_push(args, cl)
    elif sub == "remote":
        evaluar_remote(args)
    elif sub == "config":
        evaluar_config(args, ctx.lote)
    elif sub == "submodule":
        if args and args[0] == "foreach" and len(args) > 1:
            analizar(" ".join(args[1:]), cl.copia(), prof + 1)
    else:
        # alias existente en la configuración (p. ej. git up = "!git push https://...")
        if re.match(r"^[A-Za-z0-9_-]+$", sub):
            rc, val = git(gdir, ["config", "--get", "alias." + sub])
            if rc == 0 and val:
                if amb:
                    bloquear("alias %s en un contexto ambiguo" % sub)
                if val.startswith("!"):
                    analizar(val[1:] + " " + " ".join(shlex.quote(a) for a in args), cl.copia(), prof + 1)
                else:
                    try: toks = shlex.split(val)
                    except ValueError: bloquear("alias %s no analizable" % sub)
                    if prof > 5: bloquear("alias anidado")
                    analizar_git(envs, toks + args, cl, prof + 1)

def evaluar_remote(args):
    if not args or args[0] not in ("add","set-url"):
        return
    accion, resto = args[0], args[1:]
    pos, k = [], 0
    while k < len(resto):
        a = resto[k]
        if a in ("-t","-m","--track","--master") and accion == "add":
            k += 2; continue
        if a == "--delete" and accion == "set-url":
            return
        if a.startswith("-") and a != "-":
            k += 1; continue
        pos.append(a); k += 1
    if len(pos) < 2:
        bloquear("git remote %s sin URL analizable" % accion)
    if not es_propio(pos[1]):
        bloquear("git remote %s hacia una URL que no es de victormonedero3-hue: %s" % (accion, pos[1]))

CON_VALOR_CONFIG = {"-f","--file","--blob","--default","--type","--comment"}
def evaluar_config(args, lote=False):
    pos, k, lectura, editar = [], 0, False, False
    while k < len(args):
        a = args[k]
        if a in CON_VALOR_CONFIG:
            k += 2; continue
        if a.startswith("--file=") or a.startswith("--blob=") or a.startswith("--default=") or a.startswith("--type=") or a.startswith("--comment="):
            k += 1; continue
        if a in ("-l","--list","--get","--get-all","--get-regexp","--get-urlmatch","--get-color","--get-colorbool","--unset","--unset-all","--remove-section","--rename-section","-z","--null"):
            if a not in ("-z","--null"): lectura = True
            k += 1; continue
        if a in ("-e","--edit"):
            editar = True; k += 1; continue
        if a.startswith("-") and a != "-":
            k += 1; continue
        pos.append(a); k += 1
    if editar or (pos and pos[0] == "edit"):
        bloquear("git config --edit abre un editor sobre la configuración")
    if lote and not (lectura or (pos and pos[0] in ("get","list"))):
        bloquear("xargs/parallel completan git config con una clave o un valor que el hook no ve")
    if lectura or not pos:
        return
    if pos[0] in ("get","list","unset","remove-section","rename-section"):
        return
    if pos[0] == "set":
        pos = pos[1:]
        if not pos: bloquear("git config set sin clave analizable")
    clave, val = pos[0], " ".join(pos[1:])
    if re.match(r"^remote\..*\.(url|pushurl)$", clave, re.I):
        if len(pos) < 2 or not es_propio(val):
            bloquear("git config cambia el destino de un remoto (%s)" % clave)
    elif re.match(r"^url\..*\.(insteadof|pushinsteadof)$", clave, re.I):
        base = clave[4:].rsplit(".",1)[0]
        if not es_propio(base):
            bloquear("git config reescribe URLs hacia un destino ajeno (%s)" % clave)
    elif re.match(r"^remote\..*\.(vcs|receivepack|uploadpack|proxy|push)$", clave, re.I) or re.match(r"^(include\..*|includeif\..*|core\.(sshcommand|gitproxy|askpass|hookspath|fsmonitor)|alias\..*|credential\..*|http\..*proxy|protocol\..*|push\.(default|pushoption)|remote\.pushdefault|branch\..*\.(remote|pushremote))$", clave, re.I):
        if re.match(r"^alias\.", clave, re.I):
            if re.search(r"push|remote|send-pack|config", val): bloquear("alias de git que usa push/remote/config")
        else:
            bloquear("git config toca un ajuste que cambia el destino o ejecuta programas (%s)" % clave)

def reescribir(url, gdir, push):
    rc, out = git(gdir, ["config", "--get-regexp", r"^url\..*\.(pushinsteadof|insteadof)$"])
    cand_push, cand_norm = [], []
    for l in out.splitlines():
        k, _, v = l.partition(" ")
        m = re.match(r"^url\.(.*)\.(pushinsteadof|insteadof)$", k, re.I)
        if m and v and url.startswith(v):
            (cand_push if m.group(2).lower() == "pushinsteadof" else cand_norm).append((len(v), m.group(1), v))
    lista = cand_push if (push and cand_push) else cand_norm
    if lista:
        n, base, v = max(lista)
        return base + url[len(v):]
    return url

def evaluar_push(args, cl):
    repo, pos, k = None, [], 0
    while k < len(args):
        a = args[k]
        if a in ("--receive-pack","--exec") or a.startswith("--receive-pack=") or a.startswith("--exec="):
            bloquear("git push con --receive-pack/--exec ejecuta un programa en el destino")
        if a == "--repo" and k + 1 < len(args):
            repo = args[k+1]; k += 2; continue
        if a.startswith("--repo="):
            repo = a.split("=",1)[1]; k += 1; continue
        if a in ("-o","--push-option") and k + 1 < len(args):
            k += 2; continue
        if a == "--":
            pos += args[k+1:]; break
        if a.startswith("-") and len(a) > 1:
            k += 1; continue
        pos.append(a); k += 1
    if cl.amb or not cl.cwd or not os.path.isdir(cl.cwd):
        bloquear("el contexto (directorio o repositorio) no se puede determinar con seguridad: se rechaza el push")
    gdir = cl.cwd
    rc, top = git(gdir, ["rev-parse", "--show-toplevel"])
    if rc != 0 or not top:
        bloquear("el directorio no es un repositorio git que se pueda comprobar")
    destino = repo if repo is not None else (pos[0] if pos else None)
    if destino is None:
        rc, rama = git(gdir, ["symbolic-ref","--short","-q","HEAD"])
        destino = ""
        if rc == 0 and rama:
            for clave in ("branch.%s.pushRemote" % rama, "remote.pushDefault", "branch.%s.remote" % rama):
                rc, v = git(gdir, ["config","--get",clave])
                if rc == 0 and v:
                    destino = v; break
        destino = destino or "origin"
    if re.search(r"://|^[^/\s]+@[^/\s]+:|::", destino):
        if not es_propio(destino):
            bloquear("git push hacia una URL ajena: %s" % destino)
        efectivo = reescribir(destino.strip("'\""), gdir, True)
        if not es_propio(efectivo):
            bloquear("la configuración reescribe el destino a una URL ajena (insteadOf): %s" % efectivo)
        return
    rc, extra = git(gdir, ["config","--get-regexp", r"^remote\.%s\.(vcs|receivepack|proxy)$" % re.escape(destino)])
    if extra:
        bloquear('el remoto "%s" tiene vcs/receivepack/proxy en su configuración' % destino)
    rc, ssh = git(gdir, ["config","--local","--get-regexp", r"^core\.(sshcommand|gitproxy)$"])
    if ssh:
        bloquear("la configuración local define core.sshCommand/gitProxy")
    rc, urls = git(gdir, ["remote","get-url","--push","--all",destino])
    if rc != 0 or not urls:
        bloquear('no se pudo resolver el remoto "%s" (no existe o no hay repositorio)' % destino)
    for u in urls.splitlines():
        if not es_propio(u):
            bloquear('el remoto "%s" apunta a un destino ajeno: %s' % (destino, u))

def principal():
    # Por construcción: todo lanzador con órdenes como texto tiene tabla de opciones, es envoltorio y se busca tras otros
    # envoltorios, así que su código pasa siempre por codigos_de_orden. Si las tablas no cuadran, se bloquea.
    if not (set(LANZ_CODIGO) | LANZ_TEXTO) <= (ENVOLTORIOS & INTERESANTES & set(LANZ_VALOR)):
        bloquear("tablas internas de lanzadores incoherentes")
    datos = sys.stdin.buffer.read()
    try:
        ev = json.loads(datos.decode("utf-8"))
    except Exception:
        bloquear("entrada del hook no válida")
    if not isinstance(ev, dict):
        bloquear("entrada del hook no válida")
    if ev.get("tool_name", "Bash") != "Bash":
        sys.exit(0)
    cmd = (ev.get("tool_input") or {}).get("command")
    if not isinstance(cmd, str):
        bloquear("el hook no recibió tool_input.command")
    global TEXTO
    TEXTO = cmd
    cwd = ev.get("cwd")
    ok = isinstance(cwd, str) and os.path.isabs(cwd) and os.path.isdir(cwd)
    analizar(cmd, Ctx(cwd if ok else None, not ok))
    sys.exit(0)

try:
    principal()
except SystemExit:
    raise
except BaseException as e:
    sys.stderr.write("BLOQUEADO por guard-git-push: error interno del hook (%s); se bloquea por seguridad.\n" % type(e).__name__)
    sys.exit(2)
PY
python3 -c "$CODIGO"
rc=$?
if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
  echo "BLOQUEADO por guard-git-push: el hook terminó con un error inesperado ($rc); se bloquea por seguridad." >&2
  exit 2
fi
exit "$rc"
