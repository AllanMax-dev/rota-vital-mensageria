# Rota Vital · Fila de guias de transporte (mensageria)

Atividade individual 2 (Mensageria) · Infraestrutura de Software · ADS · CESAR School · 2026.2
Aluno: Allan Max de Jesus Rodrigues de Lima ([AllanMax-dev](https://github.com/AllanMax-dev))

Comunicação assíncrona com fila: o produtor publica pedidos de guia de transporte do Rota Vital na fila `guias`, e os consumidores retiram, processam (geram a guia) e só então confirmam, apagando a mensagem.

## Caminho escolhido

**Caminho A: ElasticMQ local** (imagem `softwaremill/elasticmq-native` no Docker), que implementa a API do Amazon SQS. Python 3.12 com boto3 e AWS CLI v2. Tudo roda no computador, sem conta na AWS.

## Estrutura

```
.
├── produtor.py              # Passo 4: publica 20 pedidos válidos e 1 inválido
├── consumidor.py            # Passo 3: recebe, processa e só então apaga
├── executar-atividade.sh    # roda os Passos 2 e 5 e salva as evidências
└── evidencias/              # saídas dos comandos (.txt) e prints do terminal (.png)
```

`produtor.py` e `consumidor.py` são os códigos do enunciado, sem alteração.

## Pré-requisitos

- Docker Desktop rodando
- AWS CLI v2 (`aws --version`)
- Python 3.12 e boto3 (`pip install boto3`)
- No Windows: Git Bash ou WSL

## Como rodar

### Modo rápido

No Git Bash, dentro da pasta do projeto:

```bash
./executar-atividade.sh        # Passos 2 e 5 (1 consumidor, depois 2)
./executar-atividade.sh dlq    # opcional: DLQ com maxReceiveCount=3
```

O script sobe o ElasticMQ, cria a fila, roda os consumidores em segundo plano, roda o produtor, mostra as saídas ao vivo e salva tudo em `evidencias/`. No fim, ele para o ElasticMQ.

### Passo a passo manual

1. Subir a fila (deixar rodando num terminal):
   ```bash
   docker run --rm -p 9324:9324 softwaremill/elasticmq-native
   ```
2. Em outro terminal, criar a fila com visibility timeout de 15 s:
   ```bash
   export AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=x AWS_DEFAULT_REGION=us-east-1
   aws sqs create-queue --queue-name guias --attributes VisibilityTimeout=15 \
       --endpoint-url http://localhost:9324
   ```
3. Um consumidor: em um terminal `python consumidor.py`; em outro, `python produtor.py`.
4. Dois consumidores: parar tudo, subir a fila de novo, abrir dois terminais com `python consumidor.py` e rodar `python produtor.py`.

## Resultados

| Observação | Resultado |
|---|---|
| 1 consumidor · guias geradas | 20 de 20 |
| 1 consumidor · ApproximateReceiveCount da inválida | 1, 2, 3, 4 |
| 2 consumidores · divisão | A: 10 guias · B: 10 guias |
| 2 consumidores · consumidor A | PID 22716: 10 guias (R-002, R-004, R-006, R-008, R-010, R-012, R-014, R-016, R-018, R-020) - ordem crescente (mantida) |
| 2 consumidores · consumidor B | PID 22204: 10 guias (R-001, R-003, R-005, R-007, R-009, R-011, R-013, R-015, R-017, R-019) - ordem crescente (mantida) |

## Respostas

### 1. Por que o consumidor só apaga a mensagem depois de processar? O que aconteceria se apagasse antes?

Porque apagar é a confirmação de que o trabalho foi feito. Enquanto o consumidor não apaga, a mensagem só fica invisível pelo visibility timeout; se ele falhar no meio, a mensagem volta para a fila e outro consumidor tenta de novo. Se apagasse antes de processar e desse erro (ou o processo caísse) no meio, a mensagem já teria sumido e a guia nunca seria gerada: o pedido se perderia sem ninguém saber.

### 2. Com dois consumidores, como as mensagens se dividiram? A ordem foi mantida? O que a documentação do SQS diz sobre ordem nas filas padrão?

As mensagens se dividiram meio a meio e alternando: o consumidor A (PID 22716) ficou com as pares (R-002, R-004, ..., R-020) e o B (PID 22204) com as ímpares (R-001, R-003, ..., R-019), 10 guias para cada. Isso aconteceu porque os dois já estavam esperando na fila (long polling, `WaitTimeSeconds=10`) quando o produtor publicou, e cada mensagem que chegava era entregue a um deles. Nenhuma guia saiu duplicada, porque a mensagem recebida por um fica invisível para o outro. Dentro de cada consumidor a ordem foi crescente, mas a ordem global não foi mantida: as guias saíram intercaladas entre os dois processos, e não de R-001 a R-020 em sequência. A documentação do SQS diz que a fila padrão faz *best-effort ordering*: tenta manter a ordem de envio, mas as mensagens podem chegar fora de ordem de vez em quando. Quem precisa de ordem garantida usa uma fila FIFO.

### 3. A fila padrão garante entrega pelo menos uma vez, e a mesma mensagem pode chegar duas vezes. O que isso exige do consumidor? Como vocês o tornariam idempotente?

Exige que processar a mesma mensagem duas vezes dê o mesmo resultado que processar uma vez. No Rota Vital, eu usaria o `requisicaoId` como chave: antes de gerar a guia, o consumidor verifica se já existe guia para aquela requisição (por exemplo, uma tabela `guias` com `requisicao_id` como chave única). Se já existir, ele só apaga a mensagem e não gera de novo. Com a restrição de unicidade no banco, mesmo dois consumidores ao mesmo tempo não conseguem criar duas guias para a mesma requisição.

### 4. Expliquem o visibility timeout com o que viram na mensagem inválida. Para que serve uma DLQ?

Quando um consumidor recebe uma mensagem, ela fica invisível para os outros pelo visibility timeout (15 s na fila `guias`). Se ele não apagar nesse tempo, ela volta a ficar visível. Foi o que aconteceu com a mensagem sem `requisicaoId`: o `processar` lança erro, o consumidor não apaga, e a cada 15 s ela reaparece, com o `ApproximateReceiveCount` subindo (1, 2, 3...). Sem DLQ, essa mensagem ficaria voltando para sempre, gastando processamento. A DLQ (fila de mensagens mortas) recebe a mensagem depois de um número máximo de tentativas (`maxReceiveCount`); assim ela sai da fila principal e fica guardada para alguém analisar o erro. No teste opcional, com `maxReceiveCount=3`, a inválida foi para a `guias-dlq` depois da terceira tentativa.

### 5. No Rota Vital, qual a diferença entre o hospital chamar a emissão de guia diretamente (síncrono) e passar por uma fila (assíncrono)? O que se ganha e o que se perde?

No síncrono, o hospital chama o serviço de guias e espera a resposta: recebe a guia na hora, mas, se o serviço estiver lento ou fora do ar, o pedido falha e o hospital precisa tentar de novo. Com a fila, o hospital só publica o pedido e segue; a guia é gerada quando um consumidor pegar a mensagem.

- **Ganha:** desacoplamento (o hospital não depende de o serviço estar no ar naquele momento), absorção de picos (a fila segura os pedidos e os consumidores processam no ritmo deles), escala (é só subir mais consumidores) e nova tentativa automática quando o processamento falha.
- **Perde:** a resposta imediata (a guia chega depois, e o hospital precisa consultar o status ou ser avisado), a ordem garantida na fila padrão e a simplicidade: é preciso tratar mensagem duplicada, mensagem que sempre falha (DLQ) e monitorar o tamanho da fila.

## Evidências

Pasta [`evidencias/`](evidencias/). Cada passo tem a saída completa (`.txt`) e uma imagem (`.png`). A imagem 01 é captura da janela do terminal. As imagens 02 a 05 foram geradas a partir dos arquivos `.txt` da mesma execução (01/12/2026), porque o terminal não estava em primeiro plano no momento da captura; o conteúdo é a saída real, sem alteração.

| Arquivo | Conteúdo |
|---|---|
| `01-ferramentas` | Versões do Docker, AWS CLI, Python e boto3 |
| `02-fila` | ElasticMQ no ar, criação da fila `guias` e `VisibilityTimeout = 15` |
| `03-produtor` · `03-consumidor-unico` | 1 consumidor: 20 guias e a inválida voltando a cada 15 s |
| `04-produtor` · `04-consumidor-A` · `04-consumidor-B` · `04-divisao` · `04-dois-consumidores` | 2 consumidores dividindo as mensagens |
| `05-dlq-*` | Opcional: DLQ com `maxReceiveCount=3` |

Vídeo (até 3 min): https://youtu.be/bzknvt2WHFo

## Uso de IA

Declaração conforme a PO-CESAR-021.

- **Ferramenta:** Claude (Anthropic).
- **Finalidade:** apoio para escrever o script `executar-atividade.sh` (subir a fila, rodar os consumidores em segundo plano e salvar as evidências), para gerar as imagens 02 a 05 da pasta `evidencias/` a partir dos logs `.txt` da execução e para revisar a redação do README e das respostas.
- **Como validei:** rodei os experimentos no meu computador com o ElasticMQ e conferi as saídas com o que o enunciado pede: as 20 guias geradas, a mensagem inválida voltando a cada 15 s com o `ApproximateReceiveCount` subindo, a divisão entre os dois consumidores e a DLQ. Conferi as respostas com a documentação do SQS sobre visibility timeout, filas padrão e DLQ.
