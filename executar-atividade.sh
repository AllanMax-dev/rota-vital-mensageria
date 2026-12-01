#!/usr/bin/env bash
# Atividade individual 2 · Mensageria · Rota Vital (Caminho A: ElasticMQ local)
#
# Uso (no Git Bash, dentro da pasta do projeto, com o Docker Desktop aberto):
#   ./executar-atividade.sh                 Passos 2 e 5: fila, 1 consumidor, depois 2 consumidores
#   ./executar-atividade.sh dlq             Opcional: fila de mensagens mortas (DLQ) com maxReceiveCount=3
#   ./executar-atividade.sh publicar [URL]  cria o repositório no GitHub e envia (URL = link do vídeo, opcional)

set -u
cd "$(dirname "$0")"

EVID="evidencias"
ENDPOINT="http://localhost:9324"
CONTAINER="rota-vital-elasticmq"
IMAGEM="softwaremill/elasticmq-native"
FILA="guias"
ESPERA_1=50     # segundos observando 1 consumidor (a inválida volta a cada 15 s)
ESPERA_2=35     # segundos observando 2 consumidores
ESPERA_DLQ=55   # segundos até a inválida ir para a DLQ (3 recebimentos de 15 s)
PIDS=()

export AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=x AWS_DEFAULT_REGION=us-east-1
export PYTHONUNBUFFERED=1 PYTHONIOENCODING=utf-8 PYTHONUTF8=1

# ---------------------------------------------------------------- utilidades

titulo() { printf '\n\033[1;36m========== %s ==========\033[0m\n' "$*"; }
info()   { printf '\033[0;33m> %s\033[0m\n' "$*"; }
falha()  { printf '\033[1;31mERRO: %s\033[0m\n' "$*"; exit 1; }

# Destaques para a gravação: fundo amarelo no que deve ser apontado na tela.
AM=$'\033[30;43m'; VE=$'\033[30;42m'; FIM=$'\033[0m'
# Legenda explicativa para o vídeo (sem narração): caixa azul + pausa para leitura.
AZ=$'\033[1;37;44m'
legenda() {
    printf '\n'
    local l
    for l in "$@"; do printf '%s  %-96s  %s\n' "$AZ" "$l" "$FIM"; done
    sleep 4
}
destaque() { printf '\n%s  >>> %s  %s\n' "$AM" "$*" "$FIM"; sleep 2; }
realce() {
    sed -u -E \
        -e "s/(falhou; volta para a fila:.*)/${AM}\1${FIM}/" \
        -e "s/(guia G-R-[0-9]+)/${VE}\1${FIM}/" \
        -e "s/(\"VisibilityTimeout\": \"[0-9]+\")/${AM}\1${FIM}/" \
        -e "s/(21 mensagens enviadas)/${AM}\1${FIM}/" \
        -e "s/(\"QueueUrl\": \"[^\"]+\")/${AM}\1${FIM}/"
}

detectar_comandos() {
    command -v docker >/dev/null 2>&1 || falha "Docker não encontrado. Instale o Docker Desktop."
    docker info >/dev/null 2>&1 || falha "Docker instalado, mas não está rodando. Abra o Docker Desktop e espere 'Engine running'."
    command -v aws >/dev/null 2>&1 || falha "AWS CLI não encontrada. Instale: winget install --id Amazon.AWSCLI -e (e reabra o Git Bash)"
    command -v curl >/dev/null 2>&1 || falha "curl não encontrado."

    PY=""
    if command -v py >/dev/null 2>&1 && py -3.12 -c "import sys" >/dev/null 2>&1; then PY="py -3.12"
    elif command -v python >/dev/null 2>&1 && python -c "import sys" >/dev/null 2>&1; then PY="python"
    elif command -v python3 >/dev/null 2>&1; then PY="python3"
    else falha "Python não encontrado."; fi

    if ! $PY -c "import boto3" >/dev/null 2>&1; then
        info "Instalando boto3 (pip install boto3), como pede o Passo 1"
        $PY -m pip install --user -q boto3 || falha "Não consegui instalar o boto3. Rode: $PY -m pip install boto3"
    fi
}

print_tela() {
    # Captura SÓ a janela do terminal em primeiro plano (não a tela inteira), para
    # não registrar outras janelas abertas. Só no Windows, via PowerShell.
    local destino="$1"
    command -v powershell.exe >/dev/null 2>&1 || return 0
    local ps1 caminho
    ps1="$(mktemp --suffix=.ps1)"
    cat > "$ps1" <<'PS'
param([string]$Destino)
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System; using System.Runtime.InteropServices;
public struct RECT { public int Left, Top, Right, Bottom; }
public static class Janela {
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
}
"@
$h = [Janela]::GetForegroundWindow()
$cls = New-Object System.Text.StringBuilder 256
[void][Janela]::GetClassName($h, $cls, 256)
# Só captura se a janela da frente for um terminal (mintty do Git Bash ou console do Windows)
if ($cls.ToString() -notmatch 'mintty|ConsoleWindowClass|CASCADIA_HOSTING_WINDOW_CLASS') { exit 2 }
$r = New-Object RECT
[void][Janela]::GetWindowRect($h, [ref]$r)
$w = $r.Right - $r.Left; $a = $r.Bottom - $r.Top
if ($w -le 0 -or $a -le 0) { exit 3 }
$bmp = New-Object System.Drawing.Bitmap $w, $a
$g = [System.Drawing.Graphics]::FromImage($bmp)
$g.CopyFromScreen($r.Left, $r.Top, 0, 0, $bmp.Size)
$bmp.Save($Destino, [System.Drawing.Imaging.ImageFormat]::Png)
$g.Dispose(); $bmp.Dispose()
PS
    caminho="$(cygpath -w "$(pwd)/$destino" 2>/dev/null || echo "$destino")"
    sleep 1
    if powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(cygpath -w "$ps1" 2>/dev/null || echo "$ps1")" -Destino "$caminho" >/dev/null 2>&1; then
        info "print salvo: $destino"
    else
        info "print NÃO salvo ($destino): deixe o terminal em primeiro plano; o log .txt foi salvo normalmente"
    fi
    rm -f "$ps1"
}

# ---------------------------------------------------------------- fila

subir_elasticmq() {
    docker rm -f "$CONTAINER" >/dev/null 2>&1
    info "docker run --rm -p 9324:9324 $IMAGEM   (em segundo plano, container $CONTAINER)"
    docker run -d --rm --name "$CONTAINER" -p 9324:9324 "$IMAGEM" >/dev/null || falha "não consegui subir o ElasticMQ"
    for _ in $(seq 1 60); do
        aws sqs list-queues --endpoint-url "$ENDPOINT" >/dev/null 2>&1 && return 0
        sleep 1
    done
    falha "ElasticMQ não respondeu em 60 s"
}

parar_elasticmq() { docker rm -f "$CONTAINER" >/dev/null 2>&1; true; }

criar_fila() {
    # criar_fila <nome> [atributos extras no formato da CLI]
    local nome="$1"; shift
    echo "\$ aws sqs create-queue --queue-name $nome --attributes VisibilityTimeout=15$* --endpoint-url $ENDPOINT"
    aws sqs create-queue --queue-name "$nome" --attributes "VisibilityTimeout=15$*" --endpoint-url "$ENDPOINT"
}

url_da_fila() { aws sqs get-queue-url --queue-name "$1" --endpoint-url "$ENDPOINT" --query QueueUrl --output text | tr -d '\r'; }

# ---------------------------------------------------------------- consumidores

iniciar_consumidor() {
    # iniciar_consumidor <log>
    $PY consumidor.py > "$1" 2>&1 &
    PIDS+=("$!")
    disown "$!" 2>/dev/null
}

assistir() {
    # assistir <segundos> <log> [log...]: mostra na tela, ao vivo, o que os consumidores
    # escrevem, lendo só o trecho novo de cada log a cada segundo. Roda em primeiro plano
    # (sem tail -f em segundo plano), então não sobra nenhum processo no fim.
    local dur="$1"; shift
    local arqs=("$@") i f tam t0=$SECONDS ultimo=""
    local -a off=()
    for i in "${!arqs[@]}"; do off[$i]=0; done
    while [ $((SECONDS - t0)) -lt "$dur" ]; do
        for i in "${!arqs[@]}"; do
            f="${arqs[$i]}"
            tam=$(wc -c < "$f" 2>/dev/null); tam=${tam//[^0-9]/}; tam=${tam:-0}
            if [ "$tam" -gt "${off[$i]}" ]; then
                if [ "${#arqs[@]}" -gt 1 ] && [ "$ultimo" != "$f" ]; then
                    printf '\n\033[1;36m--- %s ---\033[0m\n' "$(rotulo "$f")"; ultimo="$f"
                fi
                tail -c +"$(( off[$i] + 1 ))" "$f" | head -c "$(( tam - off[$i] ))" | realce
                off[$i]=$tam
            fi
        done
        sleep 1
    done
}

rotulo() {
    case "$1" in
        *-A.txt) echo "Consumidor A ($1)" ;;
        *-B.txt) echo "Consumidor B ($1)" ;;
        *)       echo "Consumidor ($1)" ;;
    esac
}

matar() {
    local p="$1" winpid=""
    [ -r "/proc/$p/winpid" ] && winpid="$(cat "/proc/$p/winpid")"
    if [ -n "$winpid" ] && command -v taskkill >/dev/null 2>&1; then
        taskkill //F //T //PID "$winpid" >/dev/null 2>&1
    fi
    kill "$p" >/dev/null 2>&1
    wait "$p" 2>/dev/null
}

parar_consumidores() {
    local p
    for p in "${PIDS[@]}"; do matar "$p"; done
    PIDS=()
    sleep 1
}

encerrar() { parar_consumidores; parar_elasticmq; }
trap encerrar EXIT

contagem() { local n; n=$(grep -c "$1" "$2" 2>/dev/null); echo "${n:-0}"; }

analisar() {
    # analisar <log> -> "N guias · ordem: ..." (ordem dos ids R-xxx que esse consumidor processou)
    local log="$1"
    $PY - "$log" <<'PY'
import re, sys
linhas = open(sys.argv[1], encoding="utf-8", errors="ignore").read().splitlines()
ids = [int(m.group(1)) for l in linhas for m in [re.search(r"G-R-(\d+)", l)] if m]
pids = sorted({l.split()[0] for l in linhas if re.search(r"G-R-\d+", l)})
ordem = "crescente (mantida)" if ids == sorted(ids) else "fora de ordem"
print(f"PID {','.join(pids) or '?'}: {len(ids)} guias ({', '.join(f'R-{i:03d}' for i in ids)}) - ordem {ordem}")
PY
}

# ---------------------------------------------------------------- experimentos

experimentos() {
    detectar_comandos
    mkdir -p "$EVID"
    rm -f "$EVID"/*.pid

    legenda "ATIVIDADE INDIVIDUAL 2 · MENSAGERIA · Rota Vital" \
            "Caminho A: ElasticMQ no Docker, uma fila compatível com o Amazon SQS." \
            "O produtor publica pedidos de guia de transporte; os consumidores processam e confirmam."
    titulo "Passo 1 · Ferramentas"
    {
        echo "\$ docker --version"; docker --version
        echo "\$ aws --version";    aws --version
        echo "\$ python --version"; $PY --version
        echo "\$ python -c 'import boto3; print(boto3.__version__)'"; $PY -c "import boto3; print('boto3', boto3.__version__)"
    } 2>&1 | tr -d '\r' | tee "$EVID/01-ferramentas.txt" | realce
    print_tela "$EVID/01-ferramentas.png"

    legenda "PASSO 2 · Subindo o ElasticMQ e criando a fila 'guias'." \
            "VisibilityTimeout = 15 s: mensagem recebida e não apagada volta para a fila depois de 15 s."
    titulo "Passo 2 · Subir a fila (ElasticMQ) e criar a fila guias com VisibilityTimeout=15"
    subir_elasticmq
    {
        echo "\$ docker ps --filter name=$CONTAINER"
        docker ps --filter "name=$CONTAINER" --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}\t{{.Status}}'
        criar_fila "$FILA"
        echo "\$ aws sqs get-queue-attributes --queue-url \$URL --attribute-names VisibilityTimeout --endpoint-url $ENDPOINT"
        aws sqs get-queue-attributes --queue-url "$(url_da_fila "$FILA")" --attribute-names VisibilityTimeout --endpoint-url "$ENDPOINT"
    } 2>&1 | tr -d '\r' | tee "$EVID/02-fila.txt" | realce
    destaque "Fila guias no ar no ElasticMQ, com VisibilityTimeout = 15 s"
    print_tela "$EVID/02-fila.png"

    legenda "PASSO 5.1 · UM consumidor rodando; depois o produtor envia 21 mensagens (20 válidas + 1 inválida)." \
            "Verde: guia gerada. O consumidor só APAGA a mensagem (confirma) depois de processar." \
            "Amarelo: a mensagem inválida falha, não é apagada e VOLTA a cada 15 s (ApproximateReceiveCount sobe)."
    titulo "Passo 5.1 · Um consumidor, depois o produtor"
    : > "$EVID/03-consumidor-unico.txt"
    iniciar_consumidor "$EVID/03-consumidor-unico.txt"
    sleep 3
    echo "\$ python consumidor.py   (em segundo plano)"
    {
        echo "\$ python produtor.py"
        $PY produtor.py
    } 2>&1 | tr -d '\r' | tee "$EVID/03-produtor.txt" | realce
    info "observando o consumidor por $ESPERA_1 s (a mensagem inválida deve voltar a cada 15 s)"
    assistir "$ESPERA_1" "$EVID/03-consumidor-unico.txt"
    parar_consumidores
    local guias falhas
    guias=$(contagem "guia G-R-" "$EVID/03-consumidor-unico.txt")
    falhas=$(grep -oE "ApproximateReceiveCount'?\"?: ?'?\"?[0-9]+" "$EVID/03-consumidor-unico.txt" | grep -oE "[0-9]+$" | paste -sd, - | sed 's/,/, /g')
    destaque "1 consumidor: $guias guias geradas · inválida voltou com ApproximateReceiveCount = ${falhas:-?}"
    echo "RESUMO: $guias guias geradas; ApproximateReceiveCount da inválida: ${falhas:-?}" >> "$EVID/03-consumidor-unico.txt"
    print_tela "$EVID/03-consumidor-unico.png"

    legenda "PASSO 5.2 · Paramos tudo e recomeçamos com a fila vazia e DOIS consumidores." \
            "Cada consumidor imprime o seu PID: assim dá para ver como as mensagens se dividem entre eles." \
            "A fila padrão entrega cada mensagem a um consumidor por vez; a ordem não é garantida."
    titulo "Passo 5.2 · Parar tudo e repetir com DOIS consumidores"
    info "reiniciando o ElasticMQ para começar com a fila vazia"
    parar_elasticmq
    subir_elasticmq
    criar_fila "$FILA" 2>&1 | tr -d '\r' > "$EVID/04-fila-recriada.txt"
    : > "$EVID/04-consumidor-A.txt"; : > "$EVID/04-consumidor-B.txt"
    iniciar_consumidor "$EVID/04-consumidor-A.txt"
    iniciar_consumidor "$EVID/04-consumidor-B.txt"
    sleep 3
    echo "\$ python consumidor.py   (terminal A, em segundo plano)"
    echo "\$ python consumidor.py   (terminal B, em segundo plano)"
    {
        echo "\$ python produtor.py"
        $PY produtor.py
    } 2>&1 | tr -d '\r' | tee "$EVID/04-produtor.txt" | realce
    info "observando os dois consumidores por $ESPERA_2 s"
    assistir "$ESPERA_2" "$EVID/04-consumidor-A.txt" "$EVID/04-consumidor-B.txt"
    parar_consumidores
    local resA resB
    resA=$(analisar "$EVID/04-consumidor-A.txt" | tr -d '\r')
    resB=$(analisar "$EVID/04-consumidor-B.txt" | tr -d '\r')
    {
        echo "Consumidor A: $resA"
        echo "Consumidor B: $resB"
    } | tee "$EVID/04-divisao.txt"
    destaque "2 consumidores: A = $(contagem 'guia G-R-' "$EVID/04-consumidor-A.txt") guias, B = $(contagem 'guia G-R-' "$EVID/04-consumidor-B.txt") guias"
    print_tela "$EVID/04-dois-consumidores.png"

    preencher_readme

    legenda "CONCLUSÃO" \
            "1) A mensagem só sai da fila quando o consumidor confirma (apaga)." \
            "2) Dois consumidores dividiram o trabalho." \
            "3) A mensagem inválida voltou depois do visibility timeout de 15 s." \
            "Código, evidências e respostas no README do repositório."
    titulo "Pronto"
    info "Evidências em $EVID/. Opcional: ./executar-atividade.sh dlq · Para publicar: ./executar-atividade.sh publicar"
}

dlq() {
    detectar_comandos
    mkdir -p "$EVID"
    titulo "Opcional · Fila de mensagens mortas (DLQ) com maxReceiveCount=3"
    subir_elasticmq
    {
        echo "\$ aws sqs create-queue --queue-name guias-dlq --endpoint-url $ENDPOINT"
        aws sqs create-queue --queue-name guias-dlq --endpoint-url "$ENDPOINT"
        local arn
        arn=$(aws sqs get-queue-attributes --queue-url "$(url_da_fila guias-dlq)" --attribute-names QueueArn \
              --endpoint-url "$ENDPOINT" --query Attributes.QueueArn --output text | tr -d '\r')
        echo "ARN da DLQ: $arn"
        local politica="{\"deadLetterTargetArn\":\"$arn\",\"maxReceiveCount\":\"3\"}"
        echo "\$ aws sqs create-queue --queue-name guias --attributes VisibilityTimeout=15,RedrivePolicy=<maxReceiveCount=3 → guias-dlq> --endpoint-url $ENDPOINT"
        $PY - "$ENDPOINT" "$politica" <<'PY'
import sys, boto3
s = boto3.client("sqs", endpoint_url=sys.argv[1], region_name="us-east-1", aws_access_key_id="x", aws_secret_access_key="x")
r = s.create_queue(QueueName="guias", Attributes={"VisibilityTimeout": "15", "RedrivePolicy": sys.argv[2]})
print(r["QueueUrl"])
print(s.get_queue_attributes(QueueUrl=r["QueueUrl"], AttributeNames=["RedrivePolicy"])["Attributes"])
PY
    } 2>&1 | tr -d '\r' | tee "$EVID/05-dlq-filas.txt" | realce

    : > "$EVID/05-dlq-consumidor.txt"
    iniciar_consumidor "$EVID/05-dlq-consumidor.txt"
    sleep 3
    echo "\$ python produtor.py"
    $PY produtor.py 2>&1 | tr -d '\r' | realce
    info "observando por $ESPERA_DLQ s: a inválida deve ser recebida 3 vezes e depois ir para a DLQ"
    assistir "$ESPERA_DLQ" "$EVID/05-dlq-consumidor.txt"
    parar_consumidores
    {
        echo "\$ aws sqs get-queue-attributes (guias e guias-dlq) --attribute-names ApproximateNumberOfMessages"
        for f in guias guias-dlq; do
            printf '%s: ' "$f"
            aws sqs get-queue-attributes --queue-url "$(url_da_fila $f)" --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
                --endpoint-url "$ENDPOINT" --query Attributes --output json | tr -d '\r\n '
            echo
        done
        echo "\$ aws sqs receive-message --queue-url <guias-dlq> --endpoint-url $ENDPOINT"
        aws sqs receive-message --queue-url "$(url_da_fila guias-dlq)" --endpoint-url "$ENDPOINT" --query 'Messages[].Body' --output text
    } 2>&1 | tr -d '\r' | tee "$EVID/05-dlq-resultado.txt" | realce
    destaque "Depois de 3 recebimentos, a mensagem inválida saiu da fila guias e foi para a guias-dlq"
    print_tela "$EVID/05-dlq.png"
    titulo "Pronto"
}

preencher_readme() {
    titulo "Preenchendo a tabela de resultados do README"
    local guias1 rc1 a b ga gb
    guias1=$(contagem "guia G-R-" "$EVID/03-consumidor-unico.txt")
    rc1=$(grep -oE "ApproximateReceiveCount'?\"?: ?'?\"?[0-9]+" "$EVID/03-consumidor-unico.txt" | grep -oE "[0-9]+$" | paste -sd, - | sed 's/,/, /g')
    ga=$(contagem "guia G-R-" "$EVID/04-consumidor-A.txt"); gb=$(contagem "guia G-R-" "$EVID/04-consumidor-B.txt")
    a=$(sed -n 's/^Consumidor A: //p' "$EVID/04-divisao.txt"); b=$(sed -n 's/^Consumidor B: //p' "$EVID/04-divisao.txt")
    $PY - "$guias1" "${rc1:-?}" "$ga" "$gb" "$a" "$b" <<'PY'
import re, sys
g1, rc, ga, gb, a, b = sys.argv[1:7]
linhas = {
    "1 consumidor · guias geradas": f"{g1} de 20",
    "1 consumidor · ApproximateReceiveCount da inválida": rc,
    "2 consumidores · divisão": f"A: {ga} guias · B: {gb} guias",
    "2 consumidores · consumidor A": a,
    "2 consumidores · consumidor B": b,
}
txt = open("README.md", encoding="utf-8").read()
for k, v in linhas.items():
    txt = re.sub(r"^\| " + re.escape(k) + r"\s*\|.*\|$", f"| {k} | {v} |", txt, flags=re.M)
open("README.md", "w", encoding="utf-8", newline="\n").write(txt)
for k, v in linhas.items():
    print(f"  {k}: {v}")
PY
}

# ---------------------------------------------------------------- publicação

publicar() {
    local video="${1:-}"
    command -v git >/dev/null 2>&1 || falha "git não encontrado."
    if [ -n "$video" ]; then
        sed -i -E "s#^Vídeo \(até 3 min\):.*#Vídeo (até 3 min): ${video}#" README.md
        info "Link do vídeo gravado no README."
    fi
    [ -d .git ] || git init -q -b main
    git config user.name "AllanMax-dev"
    [ -n "$(git config user.email)" ] || falha "Defina seu e-mail do GitHub: git config --global user.email \"seu-email\""
    git add -A
    if git diff --cached --quiet; then
        info "Nada novo para commitar."
    elif git rev-parse --verify -q HEAD >/dev/null; then
        git commit -q -m "Atualiza entrega da atividade de mensageria"
    else
        git commit -q -m "Atividade individual 2: fila SQS com ElasticMQ, produtor e dois consumidores"
    fi
    if git remote get-url origin >/dev/null 2>&1; then
        git push -u origin main
    elif command -v gh >/dev/null 2>&1; then
        gh auth status >/dev/null 2>&1 || gh auth login --web
        gh repo create rota-vital-mensageria --public --source . --remote origin --push \
            --description "Atividade individual 2 (Mensageria) · Infraestrutura de Software · CESAR School"
    else
        falha "GitHub CLI não encontrado. Instale (winget install GitHub.cli) ou crie o repositório no site e rode: git remote add origin <url> && ./executar-atividade.sh publicar"
    fi
    titulo "Repositório publicado"
    git remote get-url origin
}

case "${1:-}" in
    publicar) shift; publicar "$@" ;;
    dlq)      dlq ;;
    "")       experimentos ;;
    *)        echo "Uso: $0 [dlq | publicar [link-do-video]]"; exit 1 ;;
esac
