#!/bin/bash
# Script: git-latexdiff.sh
# Descripcion: Compara dos versiones de un archivo LaTeX usando git y latexdiff.
#              Soporta archivos con \include{} / \input{}: extrae recursivamente
#              todos los archivos incluidos de ambas referencias git y aplana
#              el contenido antes de comparar con latexdiff.
#
# Uso: ./git-latexdiff.sh <commit1> <commit2> <ruta-del-archivo>
#
# Ejemplos:
#   bash git-latexdiff.sh e2d61ff9 0461d4 FQ-basica.tex
#   bash git-latexdiff.sh v1.0 HEAD    tesis.tex
#   bash git-latexdiff.sh main develop capitulos/intro.tex

set -euo pipefail

# ---------------------------------------------------------------------------
# Colores
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# ---------------------------------------------------------------------------
# Ayuda
# ---------------------------------------------------------------------------
mostrar_ayuda() {
    cat <<EOF
Uso: $0 <referencia1> <referencia2> <archivo>

Compara dos versiones de un proyecto LaTeX completo almacenado en git.
Extrae recursivamente los archivos declarados con \\include{} e \\input{}
desde ambas referencias y genera un PDF de diferencias con latexdiff.

Las referencias pueden ser:
  - Tags:    v1.0, v2.0, release-final, etc.
  - Ramas:   main, develop, feature/nueva-seccion
  - Commits: HEAD~3, 1a2b3c4, e2d61ff9, etc.

Ejemplos:
  $0 v1.0   HEAD      FQ-basica.tex
  $0 v1.0   v2.0      capitulos/tesis.tex
  $0 main   feature   articulo.tex
  $0 HEAD~5 HEAD      FQ-basica.tex
EOF
    exit 1
}

# ---------------------------------------------------------------------------
# Validar que una referencia git existe
# ---------------------------------------------------------------------------
validar_referencia() {
    local ref="$1"
    local etiqueta="$2"

    if git rev-parse --verify "$ref" >/dev/null 2>&1; then
        if git show-ref --tags 2>/dev/null | grep -q "refs/tags/${ref}$"; then
            echo -e "${GREEN}  [OK] ${etiqueta}: Tag '${ref}'${NC}"
        elif git show-ref --heads 2>/dev/null | grep -q "refs/heads/${ref}$"; then
            echo -e "${GREEN}  [OK] ${etiqueta}: Rama '${ref}'${NC}"
        else
            echo -e "${GREEN}  [OK] ${etiqueta}: Commit '${ref}'${NC}"
        fi
        return 0
    else
        echo -e "${RED}  [ERROR] La referencia '${ref}' no existe en el repositorio${NC}"
        return 1
    fi
}

# ---------------------------------------------------------------------------
# Informacion detallada de una referencia
# ---------------------------------------------------------------------------
info_referencia() {
    local ref="$1"
    local hash
    hash=$(git rev-parse --short "$ref")
    local msg
    msg=$(git log -1 --pretty=%s "$ref" 2>/dev/null | cut -c1-60)
    local fecha
    fecha=$(git log -1 --pretty=%ci "$ref" 2>/dev/null | cut -c1-19)

    echo -e "${YELLOW}    Hash  : ${hash}${NC}"
    echo -e "${YELLOW}    Fecha : ${fecha}${NC}"
    echo -e "${YELLOW}    Commit: ${msg}${NC}"
}

# ---------------------------------------------------------------------------
# Directorio base de un archivo (relativo al repo)
# Devuelve "" si esta en la raiz, o "subdir/" si esta en subdirectorio
# ---------------------------------------------------------------------------
dir_base() {
    local archivo="$1"
    local d
    d=$(dirname "$archivo")
    [[ "$d" == "." ]] && echo "" || echo "${d}/"
}

# ---------------------------------------------------------------------------
# Extraer recursivamente los archivos \include{} e \input{} de un .tex
# dado una referencia git.
#
# Argumentos:
#   $1 = referencia git (commit/tag/rama)
#   $2 = ruta del archivo .tex relativa al repo  (p.ej. "FQ-basica.tex")
#   $3 = directorio destino local donde guardar los archivos extraidos
#   $4 = prefijo de subdirectorio dentro del repo (p.ej. "" o "capitulos/")
# ---------------------------------------------------------------------------
extraer_arbol() {
    local ref="$1"
    local archivo_repo="$2"
    local destino="$3"
    local base_repo="$4"

    # Ruta local de destino
    local archivo_local="${destino}/${archivo_repo}"
    local dir_local
    dir_local=$(dirname "$archivo_local")
    mkdir -p "$dir_local"

    # Extraer del commit (si no existe en esa version, crear vacio)
    if git show "${ref}:${archivo_repo}" > "$archivo_local" 2>/dev/null; then
        echo -e "${GREEN}    [+] ${archivo_repo}${NC}"
    else
        echo -e "${YELLOW}    [-] ${archivo_repo} (no existe en '${ref}', se crea vacio)${NC}"
        touch "$archivo_local"
        return 0
    fi

    # Extraer nombres declarados con \include{} o \input{}
    # Ignorar lineas comentadas (%) y espacios iniciales
    local incluidos
    incluidos=$(grep -E '^\s*\\(include|input)\{[^}]+\}' "$archivo_local" \
        | grep -v '^\s*%' \
        | sed -E 's/.*\\(include|input)\{([^}]+)\}.*/\2/' \
        || true)

    for inc in $incluidos; do
        # Agregar .tex si no tiene extension
        [[ "$inc" != *.tex ]] && inc="${inc}.tex"

        # Ruta dentro del repo: mismo directorio que el padre
        local ruta_repo="${base_repo}${inc}"

        # Evitar doble extraccion (ciclos / duplicados)
        if [[ -f "${destino}/${ruta_repo}" ]]; then
            echo -e "${BLUE}    [=] ${ruta_repo} (ya extraido)${NC}"
            continue
        fi

        # Llamada recursiva para \include anidados
        extraer_arbol "$ref" "$ruta_repo" "$destino" "$(dir_base "$ruta_repo")"
    done
}

# ---------------------------------------------------------------------------
# Aplanar un archivo .tex: sustituir cada \include{X} / \input{X}
# por el contenido real del archivo X.tex (recursivamente).
# Produce un solo .tex auto-contenido listo para latexdiff.
#
# Argumentos:
#   $1 = archivo .tex local a aplanar (se modifica en sitio)
#   $2 = directorio raiz de los archivos extraidos
# ---------------------------------------------------------------------------
aplanar_tex() {
    local archivo="$1"
    local raiz="$2"
    local tmp
    tmp=$(mktemp)

    # "|| [[ -n ...]]" conserva la ultima linea aunque el archivo no termine en salto de linea
    while IFS= read -r linea || [[ -n "$linea" ]]; do
        # Detectar \include o \input no comentados
        if echo "$linea" | grep -qE '^\s*\\(include|input)\{[^}]+\}' && \
           ! echo "$linea" | grep -qE '^\s*%'; then

            local inc_nombre
            inc_nombre=$(echo "$linea" | sed -E 's/.*\\(include|input)\{([^}]+)\}.*/\2/')
            [[ "$inc_nombre" != *.tex ]] && inc_nombre="${inc_nombre}.tex"

            # Buscar el archivo: primero junto al padre, luego desde la raiz
            local dir_padre
            dir_padre=$(dirname "$archivo")
            local inc_ruta="${dir_padre}/${inc_nombre}"
            [[ ! -f "$inc_ruta" ]] && inc_ruta="${raiz}/${inc_nombre}"

            if [[ -f "$inc_ruta" ]]; then
                # Aplanar recursivamente el hijo antes de insertarlo
                aplanar_tex "$inc_ruta" "$raiz"
                printf '\n%% --- INICIO: %s ---\n' "$inc_nombre" >> "$tmp"
                cat "$inc_ruta" >> "$tmp"
                printf '\n%% --- FIN: %s ---\n\n' "$inc_nombre" >> "$tmp"
            else
                printf '%% [ARCHIVO NO DISPONIBLE EN ESTE COMMIT: %s]\n' "$inc_nombre" >> "$tmp"
            fi
        else
            printf '%s\n' "$linea" >> "$tmp"
        fi
    done < "$archivo"

    mv "$tmp" "$archivo"
}

# ===========================================================================
# PROGRAMA PRINCIPAL
# ===========================================================================

# Verificar argumentos
if [[ $# -ne 3 ]]; then
    mostrar_ayuda
fi

REF1="$1"
REF2="$2"
FILE="$3"

# Verificar repositorio git
if ! git rev-parse --git-dir > /dev/null 2>&1; then
    echo -e "${RED}Error: No estas dentro de un repositorio git.${NC}"
    exit 1
fi

# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Validando referencias git ===${NC}"
validar_referencia "$REF1" "Referencia 1 (antigua)" || exit 1
validar_referencia "$REF2" "Referencia 2 (nueva)"   || exit 1

echo -e "\n${YELLOW}Referencia 1 (${REF1}):${NC}"
info_referencia "$REF1"
echo -e "${YELLOW}Referencia 2 (${REF2}):${NC}"
info_referencia "$REF2"

# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Verificando archivo principal ===${NC}"
for ref in "$REF1" "$REF2"; do
    if ! git show "${ref}:${FILE}" > /dev/null 2>&1; then
        echo -e "${RED}Error: '${FILE}' no existe en la referencia '${ref}'${NC}"
        echo "Archivos .tex disponibles en esa referencia:"
        git ls-tree -r --name-only "$ref" | grep -i '\.tex$' | head -10
        exit 1
    fi
    echo -e "${GREEN}  [OK] '${FILE}' encontrado en '${ref}'${NC}"
done

# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Verificando herramientas ===${NC}"
for cmd in latexdiff pdflatex; do
    if ! command -v "$cmd" > /dev/null 2>&1; then
        echo -e "${RED}  [ERROR] Comando '$cmd' no encontrado${NC}"
        echo "  Instalar con: sudo apt install texlive-extra-utils texlive-latex-base"
        exit 1
    fi
    echo -e "${GREEN}  [OK] $cmd: $(command -v $cmd)${NC}"
done

# ---------------------------------------------------------------------------
# Preparar directorios de trabajo
# ---------------------------------------------------------------------------
TEMP_DIR=$(mktemp -d)
DIR_OLD="${TEMP_DIR}/old"
DIR_NEW="${TEMP_DIR}/new"
mkdir -p "$DIR_OLD" "$DIR_NEW"

# Limpiar al salir exitosamente
cleanup() {
    echo -e "\n${YELLOW}Limpiando archivos temporales...${NC}"
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
BASE_DIR=$(dir_base "$FILE")

echo -e "\n${BLUE}=== Extrayendo archivos de REF1 (${REF1}) ===${NC}"
extraer_arbol "$REF1" "$FILE" "$DIR_OLD" "$BASE_DIR"

echo -e "\n${BLUE}=== Extrayendo archivos de REF2 (${REF2}) ===${NC}"
extraer_arbol "$REF2" "$FILE" "$DIR_NEW" "$BASE_DIR"

# ---------------------------------------------------------------------------
# Comparacion ARCHIVO POR ARCHIVO.
# Antes se aplanaba todo el libro y se corria un solo latexdiff; con ~9,000
# lineas latexdiff alineaba mal capitulos enteros (los marcaba como borrados
# y reinsertados) y el diff.tex quedaba con grupos desbalanceados. Ahora se
# compara cada capitulo con su version anterior y despues se aplana el
# resultado. Es mas rapido (segundos en vez de minutos) y mas preciso.
# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Preparando copias para comparar ===${NC}"
OLD_MAIN="${DIR_OLD}/${FILE}"
NEW_MAIN="${DIR_NEW}/${FILE}"
DIR_DIFF="${TEMP_DIR}/diffsrc"
mkdir -p "$DIR_DIFF"

# Solo en las copias temporales: $$...$$ -> \[ ... \] (mismo resultado
# tipografico). latexdiff no maneja bien $$ y deja \MATHBLOCK... sueltos.
python3 - "$DIR_OLD" "$DIR_NEW" << 'PREPEOF'
import re, sys, pathlib
for d in sys.argv[1:]:
    for p in pathlib.Path(d).rglob('*.tex'):
        s = p.read_text(encoding='utf-8', errors='replace')
        n = [0]
        def r(m):
            n[0] += 1
            return m.group(1) + '\\[ ' + m.group(2) + ' \\]'
        s = re.sub(r'(^|[\s:;,.(])\$\$([^$]+?)\$\$', r, s, flags=re.M)
        s = s.replace('\\[[', '\\[ [')
        p.write_text(s, encoding='utf-8')
        if n[0]:
            print('  $$ -> \\[ \\]: %d en %s/%s' % (n[0], pathlib.Path(d).name, p.name))
PREPEOF

echo -e "\n${BLUE}=== Generando diferencias con latexdiff (archivo por archivo) ===${NC}"
DIFF_TEX="${TEMP_DIR}/diff.tex"

# --type=UNDERLINE  : marca cambios con subrayado/tachado
# --math-markup=whole: trata bloques matematicos como unidad
# --graphics-markup=none: ignora cambios en \includegraphics
# --ignore-warnings : continua ante advertencias no criticas
while IFS= read -r -d '' nuevo; do
    rel="${nuevo#${DIR_NEW}/}"
    viejo="${DIR_OLD}/${rel}"
    salida="${DIR_DIFF}/${rel}"
    mkdir -p "$(dirname "$salida")"
    [[ -f "$viejo" ]] || { mkdir -p "$(dirname "$viejo")"; touch "$viejo"; }
    if latexdiff --encoding=utf8 --type=UNDERLINE --math-markup=whole \
            --graphics-markup=none --ignore-warnings \
            "$viejo" "$nuevo" > "$salida" 2>/dev/null; then
        echo -e "${GREEN}  [OK] ${rel}${NC}"
    elif latexdiff --encoding=utf8 --type=UNDERLINE --graphics-markup=none \
            "$viejo" "$nuevo" > "$salida" 2>/dev/null; then
        echo -e "${YELLOW}  [OK] ${rel} (modo intermedio)${NC}"
    else
        latexdiff "$viejo" "$nuevo" > "$salida"
        echo -e "${YELLOW}  [OK] ${rel} (modo minimo)${NC}"
    fi
done < <(find "$DIR_NEW" -name '*.tex' -print0)

# FIX 13: los archivos cargados con \input antes de \begin{document} (p. ej.
# glossary_entries.tex) no pueden llevar marcas: los comandos \DIF... aun no
# existen en el preambulo y pdflatex da "Undefined control sequence".
# Se usa la version nueva sin marcas.
while IFS= read -r pre; do
    pre="${pre%.tex}.tex"
    if [[ -f "${DIR_NEW}/${pre}" ]]; then
        cp "${DIR_NEW}/${pre}" "${DIR_DIFF}/${pre}"
        echo -e "${YELLOW}  FIX 13: ${pre} se carga en el preambulo; se usa la version nueva sin marcas${NC}"
    fi
done < <(sed -n '1,/\\begin{document}/p' "${DIR_NEW}/${FILE}" | grep -v '^[[:space:]]*%' \
         | grep -o '\\input{[^}]*}' | sed 's/\\input{\(.*\)}/\1/')

echo "  Aplanando el diff (expandiendo \\include e \\input)..."
aplanar_tex "${DIR_DIFF}/${FILE}" "$DIR_DIFF"
cp "${DIR_DIFF}/${FILE}" "$DIFF_TEX"

echo -e "  Lineas en diff.tex: $(wc -l < "$DIFF_TEX")"

# Sanity check: verificar que el diff tiene \begin{document}
if ! grep -q '\\begin{document}' "$DIFF_TEX"; then
    echo -e "${RED}  [ERROR] El diff.tex generado no tiene \\begin{document}${NC}"
    echo "  Esto indica un problema grave con latexdiff. Revisa OLD y NEW:"
    echo "    OLD: $OLD_MAIN"
    echo "    NEW: $NEW_MAIN"
    exit 1
fi

# ---------------------------------------------------------------------------
# POST-PROCESAMIENTO del diff.tex
# latexdiff genera bugs conocidos que rompen la compilacion con WileySix.
# Se corrigen aqui automaticamente antes de pasar a pdflatex.
# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Post-procesando diff.tex ===${NC}"

sanear_diff() {
    local f="$1"
    # Usar Python para aplicar todas las correcciones de forma robusta
    # (evita diferencias entre sed/perl de Linux vs macOS)
    python3 - "$f" << 'INNER_PYEOF'
import re, sys, shutil

path = sys.argv[1]
with open(path, 'r', encoding='utf-8', errors='replace') as fh:
    content = fh.read()

total_fixes = 0

# ------------------------------------------------------------------
# FIX 1: "!palabra" al inicio de linea
# latexdiff produce lineas como "!enlaces texto..." o "!terciarios..."
# LaTeX interpreta "!" solitario seguido de texto como \errmessage.
# ------------------------------------------------------------------
n, content = len(content), re.sub(r'^!([a-zA-Z])', r'\1', content, flags=re.MULTILINE)
total_fixes += len(content) - n  # aproximacion; usar contador real:
count = len(re.findall(r'^!([a-zA-Z])', content, re.MULTILINE))
# ya sustituido, contar en original
orig = open(path, 'r', encoding='utf-8', errors='replace').read()
c1 = len(re.findall(r'^!([a-zA-Z])', orig, re.MULTILINE))
if c1: print(f'  FIX 1: {c1} lineas con "!palabra" corregidas')

# ------------------------------------------------------------------
# FIX 2: \graphicspath{dir/}}  ->  \graphicspath{{dir/}}
# latexdiff elimina la { de apertura extra que requiere \graphicspath
# ------------------------------------------------------------------
pattern = re.compile(r'\\graphicspath\{([^{}]+)\}\}')
c2 = len(pattern.findall(content))
content = pattern.sub(r'\\graphicspath{{\1}}', content)
if c2: print(f'  FIX 2: {c2} ocurrencias de \\graphicspath corregidas')

# ------------------------------------------------------------------
# FIX 3: \frac{numerador}}{denominador}  ->  \frac{numerador}{denominador}
# latexdiff inserta } extra despues del numerador cuando lo marca con DIF.
# El patron es: \frac{ ... }  }  {  que genera "Argument of \frac has extra }"
# ------------------------------------------------------------------
c3 = [0]
def fix_frac(m):
    c3[0] += 1
    return m.group(1) + '{' + m.group(2)
# \frac{ numerador }  }{  denominador }
content = re.sub(
    r'(\\frac\{(?:[^{}]|\{[^{}]*\})*\})\}\{',
    fix_frac, content)
if c3[0]: print(f'  FIX 3: {c3[0]} instancias de \\frac{{...}}}}{{ corregidas')

# ------------------------------------------------------------------
# FIX 4: \newglossaryentry name={\'x}resto,  ->  name={\'xresto},
# latexdiff interpreta {\\'a} como grupo cerrado y deja } suelta,
# rompiendo la llave del campo name={...}.
# ------------------------------------------------------------------
c4 = [0]
def fix_gloss_name(m):
    c4[0] += 1
    return "    name={\\" + m.group(1) + m.group(2) + "},"
content = re.sub(
    r"    name=\{(\\'[a-zA-Z])\}([a-zA-Z\xc0-\xff ]+)\},",
    fix_gloss_name, content)
if c4[0]: print(f'  FIX 4: {c4[0]} entradas de glosario con name={{\\X}} corregidas')

# ------------------------------------------------------------------
# FIX 5: description={},  ->  description={--},
# El paquete glossaries requiere description no vacio.
# latexdiff agrega entradas nuevas (gnu, a...) con description vacío.
# ------------------------------------------------------------------
c5 = len(re.findall(r'description=\{\},', content))
content = re.sub(r'description=\{\},', r'description={--},', content)
if c5: print(f'  FIX 5: {c5} entradas de glosario con description={{}} corregidas')

# ------------------------------------------------------------------
# FIX 6: markup DIFdel/DIFadd dentro de \index{...}
# Rompe \@wrindex: "Paragraph ended before \@wrindex was complete"
# ------------------------------------------------------------------
c6 = [0]
def fix_index(m):
    c6[0] += 1
    inner = re.sub(r'\\DIF(?:del|add)\{[^{}]*\}', '', m.group(1))
    return '\\index{' + inner + '}'
content = re.sub(r'\\index\{((?:[^{}]|\{[^{}]*\})*\\DIF(?:del|add)[^}]*(?:[^{}]|\{[^{}]*\})*)\}',
                 fix_index, content)
if c6[0]: print(f'  FIX 6: {c6[0]} entradas \\index con markup DIF corregidas')

# ------------------------------------------------------------------
# FIX 7: \DIFdel{} y \DIFadd{} completamente vacios
# ------------------------------------------------------------------
c7 = content.count(r'\DIFdel{}') + content.count(r'\DIFadd{}')
content = content.replace(r'\DIFdel{}', '').replace(r'\DIFadd{}', '')
if c7: print(f'  FIX 7: {c7} comandos DIF vacios eliminados')

# ------------------------------------------------------------------
# FIX 8: \index{pKa@$p$$K_a$$$ (triple $, missing }) -> \index{pKa@$pK_a$}
# ------------------------------------------------------------------
import re as _re
c8_content = content
content = _re.sub(
    r'\\index\{([^@}]*)@\$[^$]*\$\$\$([^}]*)',
    lambda m: '\\index{' + m.group(1) + '@$' + m.group(1) + '$}',
    content)
c8 = content != c8_content
if c8: print('  FIX 8: \\index con $$$ corregido')

# ------------------------------------------------------------------
# FIX 9: stray "} " at the beginning of a text line (not in comments,
# not closing an environment, not a DIF block).
# These are latexdiff artifacts where a group-close leaked outside math.
# ------------------------------------------------------------------
c9 = [0]
def fix_stray_brace(m):
    c9[0] += 1
    return m.group(1)
content = _re.sub(r'^} ([a-z][A-Za-z])', fix_stray_brace, content, flags=_re.MULTILINE)
if c9[0]: print('  FIX 9: ' + str(c9[0]) + ' llaves espurias al inicio de linea eliminadas')

# ------------------------------------------------------------------
# FIX 10: \DIFdelbegin \begin{ENV}...\DIFdelend blocks (deleted envs)
# These cause unbalanced environments. Remove entirely.
# ------------------------------------------------------------------
c10a = len(_re.findall(
    r'\\DIFdelbegin\s+\\begin\{\w+\*?\}\s*\\DIFdel\{.*?}\\end\{\w+\*?}%DIFAUXCMD\s*\\DIFdelend',
    content, _re.DOTALL))
content = _re.sub(
    r'\\DIFdelbegin\s+\\begin\{(\w+\*?)\}\s*\\DIFdel\{.*?\}\\end\{\1\}%DIFAUXCMD\s*\\DIFdelend',
    '', content, flags=_re.DOTALL)
c10b = len(_re.findall(r'\\DIFdelbegin\s+\\begin\{displaymath\}.*?\\DIFdelend', content, _re.DOTALL))
content = _re.sub(r'\\DIFdelbegin\s+\\begin\{displaymath\}.*?\\DIFdelend', '', content, flags=_re.DOTALL)
total10 = c10a + c10b
if total10: print('  FIX 10: ' + str(total10) + ' entornos eliminados (DIFdelbegin+begin{ENV})')

# ------------------------------------------------------------------
# FIX 11: markup DIF dentro de entornos matematicos de varias lineas
# (eqnarray, align y sus versiones *). latexdiff marca palabra por
# palabra dentro de ellos y parte \left...\right, \ce{...} y celdas &.
# Se quitan los \DIFadd/\DIFdel internos y se colorea el entorno
# completo: azul si es nuevo, rojo si fue eliminado.
# ------------------------------------------------------------------
def _strip_dif(body, keep):
    out = []; i = 0
    tag = re.compile(r'\\DIF(add|del)(?:FL)?\{')
    while True:
        m = tag.search(body, i)
        if not m:
            out.append(body[i:]); break
        out.append(body[i:m.start()])
        j = m.end(); depth = 1
        while j < len(body) and depth:
            if body[j] == '\\': j += 2; continue
            if body[j] == '{': depth += 1
            elif body[j] == '}': depth -= 1
            j += 1
        inner = body[m.end():j-1]
        if m.group(1) in keep: out.append(inner)
        i = j
    res = ''.join(out)
    res = re.sub(r'\\DIF(?:add|del)(?:begin|end)(?:FL)?\s?', '', res)
    return res
c11 = [0]
def fix_matharr(m):
    env, body = m.group(1), m.group(2)
    has_add = re.search(r'\\DIFadd(?:FL)?\{', body) is not None
    has_del = re.search(r'\\DIFdel(?:FL)?\{', body) is not None
    if not (has_add or has_del):
        return m.group(0)
    c11[0] += 1
    if has_del and not has_add:
        body = _strip_dif(body, ('del',)); color = 'red'
    else:
        body = _strip_dif(body, ('add',)); color = 'blue'
    return ('\\begingroup\\color{%s}\\begin{%s}%s\\end{%s}\\endgroup' % (color, env, body, env))
content = re.sub(r'\\begin\{((?:eqnarray|align)\*?)\}(.*?)\\end\{\1\}', fix_matharr, content, flags=re.S)
if c11[0]: print('  FIX 11: ' + str(c11[0]) + ' entornos eqnarray/align con markup interno corregidos')

# ------------------------------------------------------------------
# FIX 12: texto borrado (\DIFdelFL{...}) entre un \multicolumn borrado y
# el \multicolumn nuevo deja contenido antes de \multicolumn en la celda
# y produce "Misplaced \omit". Se elimina ese texto borrado.
# ------------------------------------------------------------------
c12 = [0]
def fix_mc(m):
    c12[0] += 1
    return m.group(1) + m.group(2)
content = _re.sub(r'(\\DIFdelbeginFL %DIFDELCMD < \\multicolumn[^\n]*\n)\\DIFdelFL\{[^{}]*\}(\\DIFdelendFL \\DIFaddbeginFL \\multicolumn)', fix_mc, content)
if c12[0]: print('  FIX 12: ' + str(c12[0]) + ' \\multicolumn con texto borrado previo corregidos')

with open(path, 'w', encoding='utf-8') as fh:
    fh.write(content)

n_add = content.count(r'\DIFadd{')
n_del = content.count(r'\DIFdel{')
print('  Marcadores DIF intactos: ' + str(n_add) + ' adiciones, ' + str(n_del) + ' eliminaciones')
INNER_PYEOF
}

sanear_diff "$DIFF_TEX"

N_DIFADD=$(grep -c '\\DIFadd{' "$DIFF_TEX" 2>/dev/null) || N_DIFADD=0
N_DIFDEL=$(grep -c '\\DIFdel{' "$DIFF_TEX" 2>/dev/null) || N_DIFDEL=0
echo -e "${GREEN}  [OK] Saneamiento completado${NC}"
echo -e "  Cambios detectados: ${N_DIFADD} adiciones, ${N_DIFDEL} eliminaciones"


# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Copiando recursos del proyecto al directorio de compilacion ===${NC}"

# Copiar archivos de soporte (.sty, .cls, .bib, imagenes)
for ext in sty cls bib png jpg jpeg pdf eps; do
    while IFS= read -r -d '' f; do
        rel="${f#./}"
        mkdir -p "${TEMP_DIR}/$(dirname "$rel")"
        cp "$f" "${TEMP_DIR}/${rel}" 2>/dev/null || true
    done < <(find . -maxdepth 4 -name "*.${ext}" ! -path "./.git/*" -print0 2>/dev/null)
done

# Copiar directorios comunes de figuras
for fig_dir in figuras figures img images; do
    [[ -d "$fig_dir" ]] && cp -r "$fig_dir" "$TEMP_DIR/" 2>/dev/null && \
        echo -e "${GREEN}  [OK] Directorio '$fig_dir' copiado${NC}" || true
done

# Sobrescribir con los recursos de la referencia NUEVA (REF2): el arbol de
# trabajo puede tener otra rama activa (p. ej. main) y le faltarian figuras
# nuevas o tendria una version distinta de la clase/estilos/bibliografia.
git archive "$REF2" | tar -x -C "$TEMP_DIR" \
    --exclude='*.tex' 2>/dev/null && \
    echo -e "${GREEN}  [OK] Recursos (.cls, .sty, .bib, figuras) tomados de '${REF2}'${NC}" || \
    echo -e "${YELLOW}  [!] No se pudieron extraer recursos de '${REF2}'${NC}"

# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Compilando PDF de diferencias ===${NC}"
DIFF_PDF="${TEMP_DIR}/diff.pdf"

# NOTAS sobre las opciones de pdflatex:
#   -interaction=nonstopmode : continua ante errores recuperables (NO usar -halt-on-error
#                              porque aborta en referencias no definidas, que son normales
#                              en pasadas 1 y 2 cuando el .aux todavia no esta completo)
#   -output-directory        : todos los archivos auxiliares van al temp dir
#
# Se hacen 3 pasadas para resolver referencias cruzadas, etiquetas y el TOC.
# Las advertencias "Reference undefined" en pasadas 1-2 son normales y esperadas.

compilar_pasada() {
    local pasada="$1"
    local logfile="${TEMP_DIR}/compile_${pasada}.log"

    pdflatex \
        -interaction=nonstopmode \
        -output-directory="$TEMP_DIR" \
        "$DIFF_TEX" > "$logfile" 2>&1

    local exit_code=$?

    # Contar errores reales (lineas que empiezan con "!")
    local n_errores
    n_errores=$(grep -c '^!' "$logfile" 2>/dev/null) || n_errores=0

    # Mostrar errores reales si los hay
    if [[ $n_errores -gt 0 ]]; then
        echo -e "${YELLOW}  Errores en pasada ${pasada} (${n_errores} encontrados):${NC}"
        # Mostrar contexto de cada error: la linea "!" y las 3 siguientes
        grep -n '^!' "$logfile" | head -8 | while IFS=: read -r linenum content; do
            echo -e "${RED}    ! ${content}${NC}"
            # Mostrar las lineas siguientes como contexto
            sed -n "$((linenum+1)),$((linenum+3))p" "$logfile" \
                | grep -v '^$' | sed 's/^/      /' || true
        done
    fi

    return $exit_code
}

for i in 1 2 3; do
    echo -e "  Pasada ${i}/3..."
    compilar_pasada "$i" || true   # "|| true" para no abortar el script en errores
                                    # recuperables; el PDF se verifica al final
    if [[ $i -eq 1 ]] && command -v bibtex >/dev/null 2>&1; then
        # Resolver citas del diff con la bibliografia de REF2 (copiada al temp dir)
        (cd "$TEMP_DIR" && bibtex diff > "${TEMP_DIR}/bibtex.log" 2>&1) \
            && echo -e "${GREEN}  [OK] bibtex ejecutado sobre el diff${NC}" \
            || echo -e "${YELLOW}  [!] bibtex sobre el diff termino con avisos (ver bibtex.log)${NC}"
    fi
done

# Verificar si se genero el PDF
if [[ -f "$DIFF_PDF" ]]; then
    echo -e "${GREEN}  [OK] PDF generado exitosamente${NC}"
else
    # -----------------------------------------------------------------------
    # DIAGNOSTICO DETALLADO cuando no se genera el PDF
    # -----------------------------------------------------------------------
    echo -e "${RED}\n[ERROR FATAL] No se genero el PDF.${NC}"
    echo -e "${YELLOW}Analizando la causa del error...${NC}\n"

    LOGFILE="${TEMP_DIR}/compile_3.log"

    # 1. Mostrar todos los errores fatales (lineas "!")
    echo -e "${RED}--- Errores LaTeX encontrados: ---${NC}"
    if grep -q '^!' "$LOGFILE" 2>/dev/null; then
        grep -n '^!' "$LOGFILE" | while IFS=: read -r linenum content; do
            echo -e "  ${RED}!${NC} ${content}"
            # Contexto: numero de linea del .tex fuente
            sed -n "$((linenum+1)),$((linenum+5))p" "$LOGFILE" \
                | grep -v '^$' | sed 's/^/    /' || true
            echo ""
        done
    else
        echo "  (No se encontraron lineas de error '!' en el log)"
    fi

    # 2. Buscar el numero de linea del .tex que causo el error
    echo -e "${YELLOW}--- Lineas del diff.tex relacionadas con el error: ---${NC}"
    grep -o 'l\.[0-9][0-9]*' "$LOGFILE" | sed 's/l\.//g' | sort -un | head -10 | while read -r lineno; do
        echo -e "  Linea ${lineno} en diff.tex:"
        sed -n "${lineno}p" "$DIFF_TEX" | sed 's/^/    /' || true
    done

    # 3. Mostrar paquetes/comandos no encontrados
    echo -e "\n${YELLOW}--- Paquetes o archivos no encontrados: ---${NC}"
    grep -i "not found\|cannot find\|no file\|file.*not exist" "$LOGFILE" \
        | grep -v '^%' | head -10 | sed 's/^/  /' || echo "  (ninguno)"

    # 4. Ultimas 30 lineas del log para contexto adicional
    echo -e "\n${YELLOW}--- Ultimas 30 lineas del log (compile_3.log): ---${NC}"
    tail -30 "$LOGFILE" | sed 's/^/  /'

    # 5. Guardar log y diff.tex para depuracion manual
    cp "$LOGFILE" "./compile_error.log"
    cp "$DIFF_TEX" "./diff_debug.tex"
    echo -e "\n${YELLOW}Archivos guardados para depuracion:${NC}"
    echo -e "  ./compile_error.log  <- log completo de pdflatex"
    echo -e "  ./diff_debug.tex     <- archivo .tex generado por latexdiff"
    echo -e "\nPuedes compilar manualmente con:"
    echo -e "  pdflatex -interaction=nonstopmode ./diff_debug.tex"

    trap '' EXIT   # No borrar temp dir para depuracion adicional
    exit 1
fi

# ---------------------------------------------------------------------------
# Guardar PDF con nombre descriptivo
# ---------------------------------------------------------------------------
REF1_CLEAN=$(echo "$REF1" | tr '/\\:*?"<>|' '-' | cut -c1-20)
REF2_CLEAN=$(echo "$REF2" | tr '/\\:*?"<>|' '-' | cut -c1-20)
OUTPUT_NAME="diff_${REF1_CLEAN}_vs_${REF2_CLEAN}.pdf"

cp "$DIFF_PDF" "./${OUTPUT_NAME}"

# ---------------------------------------------------------------------------
echo -e "\n${BLUE}=== Resumen ===${NC}"
N_OLD=$(find "$DIR_OLD" -name "*.tex" | wc -l)
N_NEW=$(find "$DIR_NEW" -name "*.tex" | wc -l)
echo -e "  Referencia antigua  : ${REF1}"
echo -e "  Referencia nueva    : ${REF2}"
echo -e "  Archivo principal   : ${FILE}"
echo -e "  Archivos .tex (OLD) : ${N_OLD}"
echo -e "  Archivos .tex (NEW) : ${N_NEW}"
echo -e "  PDF generado        : ${GREEN}./${OUTPUT_NAME}${NC}"
echo -e "  Tamano del PDF      : $(du -h "./${OUTPUT_NAME}" | cut -f1)"

# Intentar abrir el PDF
if command -v xdg-open > /dev/null 2>&1; then
    xdg-open "./${OUTPUT_NAME}" 2>/dev/null &
elif command -v open > /dev/null 2>&1; then
    open "./${OUTPUT_NAME}" 2>/dev/null &
else
    echo -e "\n${YELLOW}Abrir manualmente: ./${OUTPUT_NAME}${NC}"
fi

echo -e "\n${GREEN}Proceso completado exitosamente.${NC}\n"
