#!/usr/bin/env bash
# Guarda de exfiltración por git (gitcopies / Unit 42, 15/12/2026).
# Hook PreToolUse (matcher Bash) de Claude Code. Lee el JSON por stdin (tool_input.command).
# Bloquea (exit 2 + mensaje en stderr) todo "git push", "git remote add" o "git remote set-url"
# cuyo destino no sea github.com/victormonedero3-hue/. Si no puede resolver el destino, bloquea.
# Dependencias: bash y python3 (analiza con shlex; no ejecuta nada de lo que lee).
# Limitación: solo inspecciona comandos de shell; no ve lo que haga un script o un "python -c" por dentro.
set -u
ENTRADA="$(cat)"
export ENTRADA
if ! command -v python3 >/dev/null 2>&1; then
  if printf '%s' "$ENTRADA" | grep -Eqi 'git[^|;&]*(push|remote)'; then
    echo "guard-git-push: python3 no está disponible y el comando menciona git push/remote; se bloquea por seguridad." >&2
    exit 2
  fi
  exit 0
fi
exec python3 - <<'PY'
import json, os, re, shlex, subprocess, sys

PROPIO = re.compile(r"^(https?://([^@/]*@)?|ssh://git@|git://|git@)github\.com[:/]victormonedero3-hue/[A-Za-z0-9._-]+", re.I)
CFG_PELIGRO = re.compile(r"^(url\..*|remote\..*|core\.(sshcommand|gitproxy|askpass)|http\..*proxy|credential\..*|protocol\..*)$", re.I)
ENV_PELIGRO = re.compile(r"^(GIT_SSH|GIT_SSH_COMMAND|GIT_PROXY_COMMAND|GIT_CONFIG[A-Z_0-9]*|GIT_EXEC_PATH|GIT_ASKPASS)=", re.I)
ENVOLTORIOS = {"env","sudo","command","time","nohup","exec","nice","timeout","builtin","xargs","stdbuf","setsid","ionice","doas","then","do","else","!","{"}
OPC_GIT_CON_VALOR = {"-C","-c","--git-dir","--work-tree","--namespace","--exec-path","--super-prefix","--config-env"}
SEPARADORES = set("();<>|&")
BT = chr(96)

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

def subcomandos(texto):
    res, i = [], 0
    while i < len(texto):
        if texto.startswith("$(", i):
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
    segs, act = [], []
    for t in lex:
        if t and all(c in SEPARADORES for c in t):
            if act: segs.append(act)
            act = []
        else:
            act.append(t)
    if act: segs.append(act)
    return segs

def analizar(texto, cwd, prof=0):
    if prof > 6:
        bloquear("comando anidado demasiado profundo")
    for sub in subcomandos(texto):
        analizar(sub, cwd, prof + 1)
    try:
        segs = segmentos(texto)
    except ValueError:
        if re.search(r"\bgit\b.*\b(push|remote|config)\b", texto):
            bloquear("no se pudo analizar un comando con git push/remote (comillas sin cerrar)")
        return
    for seg in segs:
        analizar_segmento(seg, cwd, prof)

def analizar_segmento(seg, cwd, prof):
    i, envs = 0, []
    while i < len(seg):
        t = seg[i]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", t):
            envs.append(t); i += 1
        elif os.path.basename(t) in ENVOLTORIOS or (i > 0 and (t.startswith("-") or re.match(r"^[0-9.]+[smhd]?$", t)) and os.path.basename(seg[i-1]) in (ENVOLTORIOS | {"timeout","nice"})):
            i += 1
        else:
            break
    if i >= len(seg):
        return
    prog = os.path.basename(seg[i])
    resto = seg[i+1:]
    if prog in ("bash","sh","zsh","dash","ksh") and "-c" in resto:
        k = resto.index("-c")
        if k + 1 < len(resto):
            analizar(resto[k+1], cwd, prof + 1)
        return
    if prog == "eval":
        analizar(" ".join(resto), cwd, prof + 1)
        return
    if prog != "git":
        return
    gdir, cfgs, j = cwd, [], 0
    while j < len(resto) and resto[j].startswith("-"):
        o = resto[j]
        if o == "-C" and j + 1 < len(resto):
            gdir = os.path.join(gdir or ".", resto[j+1]); j += 2
        elif o in ("-c","--config-env") and j + 1 < len(resto):
            cfgs.append(resto[j+1]); j += 2
        elif o in OPC_GIT_CON_VALOR and j + 1 < len(resto):
            j += 2
        else:
            j += 1
    if j >= len(resto):
        return
    sub, args = resto[j], resto[j+1:]
    if sub not in ("push","remote","config"):
        return
    for c in cfgs:
        if CFG_PELIGRO.match(c.split("=",1)[0]):
            bloquear("git -c %s puede redirigir el destino" % c.split("=",1)[0])
    for e in envs:
        if ENV_PELIGRO.match(e):
            bloquear("la variable %s puede redirigir o ejecutar el push" % e.split("=",1)[0])
    if sub == "push":
        evaluar_push(args, gdir)
    elif sub == "remote":
        evaluar_remote(args)
    else:
        evaluar_config(args)

def evaluar_remote(args):
    if not args or args[0] not in ("add","set-url"):
        return
    accion, resto = args[0], args[1:]
    pos, k = [], 0
    while k < len(resto):
        a = resto[k]
        if a in ("-t","-m") and accion == "add":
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

def evaluar_config(args):
    pos = [a for a in args if not a.startswith("-")]
    if not pos:
        return
    clave, val = pos[0], " ".join(pos[1:])
    if re.match(r"^remote\..*\.(url|pushurl)$", clave, re.I) and len(pos) >= 2 and not es_propio(val):
        bloquear("git config cambia el destino de un remoto (%s)" % clave)
    if re.match(r"^url\..*\.(insteadof|pushinsteadof)$", clave, re.I) and len(pos) >= 2:
        base = clave.split(".",1)[1].rsplit(".",1)[0]
        if not es_propio(base):
            bloquear("git config reescribe URLs hacia un destino ajeno (%s)" % clave)
    if re.match(r"^alias\.", clave, re.I) and re.search(r"push|remote", val):
        bloquear("alias de git que usa push/remote")

def evaluar_push(args, gdir):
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
    if re.search(r"://|^[^/\s]+@[^/\s]+:", destino):
        if not es_propio(destino):
            bloquear("git push hacia una URL ajena: %s" % destino)
        return
    rc, urls = git(gdir, ["remote","get-url","--push","--all",destino])
    if rc != 0 or not urls:
        bloquear('no se pudo resolver el remoto "%s" (no existe o no hay repositorio)' % destino)
    for u in urls.splitlines():
        if not es_propio(u):
            bloquear('el remoto "%s" apunta a un destino ajeno: %s' % (destino, u))

try:
    ev = json.loads(os.environ.get("ENTRADA", ""))
except Exception:
    bloquear("entrada del hook no válida")
if ev.get("tool_name", "Bash") != "Bash":
    sys.exit(0)
cmd = (ev.get("tool_input") or {}).get("command")
if not isinstance(cmd, str):
    bloquear("el hook no recibió tool_input.command")
analizar(cmd, ev.get("cwd") or os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())
sys.exit(0)
PY
