# Arquivo CSV do mainframe → S3 → Lambda → PostgreSQL (RDS) com MiniStack

1. recebe um arquivo CSV gerado por um **mainframe** (colunas `operacao`, `evento`, `valor`, `dataehora`);
2. guarda o arquivo em um **bucket S3**;
3. dispara automaticamente uma **Lambda em Python**, que lê o arquivo, valida e grava as linhas numa tabela **PostgreSQL no RDS**.

Tudo roda sobre o [MiniStack](https://ministack.org/), um emulador local de serviços AWS. Neste cenário, S3 e Lambda são emulados, e o RDS sobe um **Postgres real em container**.

## Diagrama

![Fluxo](imagens/fluxo-mainframe-s3-lambda-rds.png)

---

## Visão geral das tarefas

| # | Tarefa | Resultado |
|---|---|---|
| 1 | Preparar o projeto | Estrutura de pastas, ambiente Python e dependências |
| 2 | Subir o MiniStack | Emulador AWS rodando em `localhost:4566` |
| 3 | Criar a infraestrutura base (Terraform) | Bucket S3 e instância RDS PostgreSQL |
| 4 | Criar a tabela no Postgres | Tabela `evento_operacao` pronta |
| 5 | Construir o código da Lambda | Parser, repositório e handler |
| 6 | Testes unitários | 23 testes passando, sem depender de infraestrutura |
| 7 | Publicar a Lambda e ligar o gatilho do S3 | Função criada e acionada por eventos do bucket |
| 8 | Teste ponta a ponta manual | CSV "do mainframe" chegando na tabela |
| 9 | Teste de integração automatizado | `pytest` validando o fluxo completo |
| 10 | Limpeza | Ambiente removido |

## Pré-requisitos

- **Docker** (com Docker Compose v2) em execução
- **Terraform** 1.5 ou superior
- **Python** 3.12 (o mesmo runtime que usaremos na Lambda)
- **AWS CLI** v2 (usado só para enviar o arquivo ao S3 local)
- Acesso à internet na primeira execução (imagens Docker e providers do Terraform)

---

## Tarefa 1 - Preparar o projeto

### 1.1 Estrutura de pastas

```bash
mkdir mainframe-s3-lambda-rds && cd mainframe-s3-lambda-rds
mkdir -p terraform sql scripts samples \
         lambda/src lambda/tests/unit lambda/tests/integration
```

Ao final do tutorial a estrutura será esta:

```
mainframe-s3-lambda-rds/
├── docker-compose.yml
├── sql/schema.sql
├── terraform/
│   ├── main.tf          # provider, bucket S3 e RDS
│   ├── variables.tf
│   ├── outputs.tf
│   └── lambda.tf        # função, IAM e gatilho (Tarefa 7)
├── lambda/
│   ├── src/
│   │   ├── app.py           # handler (orquestra tudo)
│   │   ├── csv_parser.py    # leitura e validação do CSV
│   │   └── repository.py    # INSERT em lotes
│   ├── tests/
│   │   ├── unit/
│   │   └── integration/
│   ├── requirements.txt
│   ├── requirements-dev.txt
│   └── pytest.ini
├── scripts/
│   ├── build_lambda.sh
│   ├── db.py
│   ├── enviar_arquivo.sh
│   └── gerar_csv.py
└── samples/
```

### 1.2 Dependências Python

`lambda/requirements.txt` (vai dentro do pacote da Lambda):

```text
pg8000>=1.31,<2
```

`lambda/requirements-dev.txt` (só para desenvolvimento e testes):

```text
-r requirements.txt
boto3>=1.34
pytest>=8.0
pytest-cov>=5.0
```

> **Por que `pg8000` e não `psycopg2`?** O `pg8000` é **Python puro**. O pacote que você monta no Windows, macOS ou Linux funciona igual dentro da Lambda (Linux). Com `psycopg2` seria preciso compilar ou baixar binários específicos da plataforma.

### 1.3 Ambiente virtual e `.gitignore`

Na raiz do projeto:

```bash
python3 -m venv .venv
source .venv/bin/activate          # Windows: .venv\Scripts\activate
pip install -r lambda/requirements-dev.txt
```

`.gitignore`:

```gitignore
.venv/
data/
lambda/build/
terraform/.terraform/
terraform/*.tfstate*
__pycache__/
.pytest_cache/
.coverage
```

✅ **Pronto quando:** `python -c "import pg8000, boto3, pytest"` não dá erro.

---

## Tarefa 2 - Subir o MiniStack

Crie o `docker-compose.yml` na raiz:

```yaml
name: mainframe-demo   # a rede criada se chamará "mainframe-demo_default"

services:
  ministack:
    image: ministackorg/ministack:latest
    container_name: ministack
    ports:
      - "4566:4566"
    environment:
      - LOG_LEVEL=INFO
      - LAMBDA_EXECUTOR=docker               # roda a Lambda em container (imagem de runtime da AWS)
      - DOCKER_NETWORK=mainframe-demo_default # RDS e Lambda entram na mesma rede
      - PERSIST_STATE=1
      - S3_PERSIST=1
      - RDS_PERSIST=1
    volumes:
      - ./data/state:/tmp/ministack-state
      - ./data/s3:/tmp/ministack-data/s3
      - /var/run/docker.sock:/var/run/docker.sock   # permite ao MiniStack criar o Postgres e a Lambda
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://localhost:4566/_ministack/health')"]
      interval: 10s
      timeout: 3s
      retries: 3
```

O que cada ajuste faz:

| Configuração | Para que serve |
|---|---|
| `/var/run/docker.sock` montado | O RDS do MiniStack cria um **container Postgres real**, e a Lambda roda em container. Para isso o MiniStack precisa falar com o Docker da sua máquina. |
| `DOCKER_NETWORK` | Coloca o Postgres e a Lambda **na mesma rede** do MiniStack. Assim a Lambda enxerga o banco e o S3 pelo nome (`http://ministack:4566`). O valor é o nome da rede do Compose: `<name>_default`. |
| `LAMBDA_EXECUTOR=docker` | Executa a função na imagem de runtime da AWS, parecida com a produção. A primeira invocação demora mais porque baixa a imagem. |
| `PERSIST_STATE`, `S3_PERSIST`, `RDS_PERSIST` | Mantêm bucket, objetos e dados do banco entre reinícios (úteis em desenvolvimento). |

Suba e confira:

```bash
docker compose up -d
curl -s http://localhost:4566/_ministack/health
```

✅ **Pronto quando:** o `curl` devolve um JSON com a lista de serviços e `docker compose ps` mostra o container `ministack` como `healthy`.

---

## Tarefa 3 - Infraestrutura base com Terraform (S3 e RDS)

Primeiro a infraestrutura que **não depende do código da Lambda**: o bucket e o banco.

`terraform/variables.tf`:

```hcl
variable "endpoint" {
  description = "Endpoint do MiniStack visto pela sua máquina"
  type        = string
  default     = "http://localhost:4566"
}

variable "bucket_name" {
  type    = string
  default = "mainframe-input"
}

variable "db_password" {
  description = "Senha do banco (somente para uso local)"
  type        = string
  default     = "Senha12345"
  sensitive   = true
}

variable "lambda_s3_endpoint" {
  description = "Endpoint do S3 visto de DENTRO do container da Lambda. Deixe vazio na AWS real."
  type        = string
  default     = "http://ministack:4566"
}
```

`terraform/main.tf`:

```hcl
terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  access_key = "test"
  secret_key = "test"
  region     = "us-east-1"

  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  s3_use_path_style           = true

  endpoints {
    s3     = var.endpoint
    rds    = var.endpoint
    lambda = var.endpoint
    iam    = var.endpoint
    sts    = var.endpoint
  }
}

# Bucket onde o mainframe deposita os arquivos CSV
resource "aws_s3_bucket" "entrada" {
  bucket        = var.bucket_name
  force_destroy = true
}

# Banco PostgreSQL (no MiniStack vira um container Postgres real)
resource "aws_db_instance" "postgres" {
  identifier          = "mainframe-db"
  engine              = "postgres"
  engine_version      = "15"
  instance_class      = "db.t3.micro"
  allocated_storage   = 20
  db_name             = "mainframe"
  username            = "admin"
  password            = var.db_password
  skip_final_snapshot = true
}
```

`terraform/outputs.tf`:

```hcl
output "bucket" {
  value = aws_s3_bucket.entrada.bucket
}

output "db_address" {
  value = aws_db_instance.postgres.address
}

output "db_port" {
  value = aws_db_instance.postgres.port
}
```

Aplique:

```bash
terraform -chdir=terraform init
terraform -chdir=terraform apply -auto-approve
```

Na primeira vez o MiniStack baixa a imagem do Postgres, então o RDS pode levar alguns minutos para ficar disponível.

Confira os recursos:

```bash
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1

# bucket criado?
aws --endpoint-url=http://localhost:4566 s3 ls

# instância RDS e endpoint
aws --endpoint-url=http://localhost:4566 rds describe-db-instances \
    --query "DBInstances[].{id:DBInstanceIdentifier,status:DBInstanceStatus,endpoint:Endpoint}"

# o container Postgres criado pelo MiniStack
docker ps --format "table {{.Names}}\t{{.Image}}\t{{.Ports}}"
```

> **Dois endereços para o mesmo banco.** Como o `DOCKER_NETWORK` está definido, o endpoint que o RDS devolve (e que o Terraform usa para configurar a Lambda) é o **endereço interno da rede Docker**. Da sua máquina, o banco é acessado por **`localhost:15432`**, a primeira porta que o MiniStack publica para o RDS. Se você já usa essa porta, confira a coluna `Ports` do `docker ps`.

✅ **Pronto quando:** o bucket `mainframe-input` aparece no `s3 ls` e o RDS está com status `available`.

---

## Tarefa 4 - Criar a tabela no Postgres

`sql/schema.sql`:

```sql
CREATE TABLE IF NOT EXISTS evento_operacao (
    id         BIGSERIAL     PRIMARY KEY,
    arquivo    TEXT          NOT NULL,
    linha      INTEGER       NOT NULL,
    operacao   TEXT          NOT NULL,
    evento     TEXT          NOT NULL,
    valor      NUMERIC(18,2) NOT NULL,
    data_hora  TIMESTAMP     NOT NULL,
    criado_em  TIMESTAMP     NOT NULL DEFAULT now(),
    CONSTRAINT uq_arquivo_linha UNIQUE (arquivo, linha)
);

CREATE INDEX IF NOT EXISTS ix_evento_data_hora ON evento_operacao (data_hora);
```

Pontos importantes do desenho da tabela:

- **`UNIQUE (arquivo, linha)`** garante **idempotência**: se o S3 entregar o mesmo evento duas vezes (comportamento *at-least-once*) ou se você reenviar o arquivo, as linhas não duplicam.
- **`NUMERIC(18,2)`** para dinheiro (nunca `float`).
- **`TIMESTAMP`** sem fuso: datas de mainframe costumam ser "horário local" sem timezone. Se o seu caso tiver fuso, use `TIMESTAMPTZ`.

Utilitário para aplicar o schema e fazer consultas, `scripts/db.py`:

```python
"""Utilitário para o Postgres do RDS (MiniStack).

Uso:
    python scripts/db.py init                      # aplica sql/schema.sql
    python scripts/db.py query "SELECT count(*) FROM evento_operacao"
"""
import os
import pathlib
import sys

import pg8000.dbapi


def conectar():
    return pg8000.dbapi.connect(
        host=os.getenv("DB_HOST", "localhost"),
        port=int(os.getenv("DB_PORT", "15432")),  # porta publicada no host pelo MiniStack
        database=os.getenv("DB_NAME", "mainframe"),
        user=os.getenv("DB_USER", "admin"),
        password=os.getenv("DB_PASSWORD", "Senha12345"),
    )


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("init", "query"):
        sys.exit(__doc__)

    conn = conectar()
    cur = conn.cursor()
    if sys.argv[1] == "init":
        schema = pathlib.Path(__file__).resolve().parent.parent / "sql" / "schema.sql"
        for comando in schema.read_text(encoding="utf-8").split(";"):
            if comando.strip():
                cur.execute(comando)
        conn.commit()
        print("Schema aplicado.")
    else:
        sql = sys.argv[2] if len(sys.argv) > 2 else "SELECT count(*) FROM evento_operacao"
        cur.execute(sql)
        for linha in cur.fetchall():
            print(linha)
    conn.close()


if __name__ == "__main__":
    main()
```

Aplique:

```bash
python scripts/db.py init
python scripts/db.py query "SELECT count(*) FROM evento_operacao"
```

✅ **Pronto quando:** aparece `Schema aplicado.` e a contagem retorna `[0]`.

---

## Tarefa 5 - Construir o código da Lambda

A Lambda foi dividida em três módulos pequenos. Essa divisão deixa cada parte testável sozinha:

| Módulo | Responsabilidade | Depende de infra? |
|---|---|---|
| `csv_parser.py` | Ler o texto, validar colunas, converter tipos | Não |
| `repository.py` | Gravar em lotes com `ON CONFLICT DO NOTHING` | Só de uma conexão (injetada) |
| `app.py` | Receber o evento do S3, buscar o objeto, orquestrar e controlar a transação | S3 e Postgres |

### 5.1 `lambda/src/csv_parser.py`

```python
"""Leitura e validação do CSV enviado pelo mainframe (sem dependências externas)."""
import csv
import io
from dataclasses import dataclass
from datetime import datetime
from decimal import Decimal, InvalidOperation

COLUNAS_OBRIGATORIAS = ("operacao", "evento", "valor", "dataehora")


class CsvInvalidoError(ValueError):
    """O arquivo não passou na validação (a mensagem informa as linhas com problema)."""


@dataclass(frozen=True)
class Registro:
    linha: int  # número da linha no arquivo (cabeçalho = 1)
    operacao: str
    evento: str
    valor: Decimal
    data_hora: datetime


def parse_csv(conteudo: str, delimitador: str = ",") -> list[Registro]:
    leitor = csv.DictReader(io.StringIO(conteudo), delimiter=delimitador)
    cabecalho = [c.strip().lower() for c in (leitor.fieldnames or [])]

    faltando = [c for c in COLUNAS_OBRIGATORIAS if c not in cabecalho]
    if faltando:
        raise CsvInvalidoError(f"Colunas ausentes no cabeçalho: {', '.join(faltando)}")
    leitor.fieldnames = cabecalho  # normaliza os nomes das colunas

    registros: list[Registro] = []
    erros: list[str] = []
    for numero, linha in enumerate(leitor, start=2):
        try:
            registros.append(_converter_linha(numero, linha))
        except ValueError as exc:
            erros.append(f"linha {numero}: {exc}")

    if erros:
        amostra = "; ".join(erros[:10])
        raise CsvInvalidoError(f"{len(erros)} linha(s) inválida(s) - {amostra}")
    return registros


def _converter_linha(numero: int, linha: dict) -> Registro:
    operacao = (linha.get("operacao") or "").strip()
    evento = (linha.get("evento") or "").strip()
    valor_txt = (linha.get("valor") or "").strip()
    data_txt = (linha.get("dataehora") or "").strip()

    if not operacao or not evento:
        raise ValueError("operacao e evento são obrigatórios")

    try:
        valor = Decimal(valor_txt)
    except InvalidOperation:
        raise ValueError(f"valor inválido: {valor_txt!r}") from None
    if not valor.is_finite():
        raise ValueError(f"valor inválido: {valor_txt!r}")

    try:
        data_hora = datetime.fromisoformat(data_txt)
    except ValueError:
        raise ValueError(f"dataehora inválida: {data_txt!r}") from None

    return Registro(numero, operacao, evento, valor, data_hora)
```

Decisões de projeto:

- **Valida o arquivo inteiro antes de gravar** e informa *todas* as linhas com erro (até 10 na mensagem). O arquivo é aceito inteiro ou rejeitado inteiro.
- **`Decimal`** para `valor`; `NaN` e infinito são rejeitados.
- **`dataehora`** no formato ISO 8601 (`2026-11-29T10:15:30`). Se o mainframe usar outro formato, ajuste `datetime.fromisoformat` para `datetime.strptime(...)`.

### 5.2 `lambda/src/repository.py`

```python
"""Gravação dos registros no PostgreSQL, em lotes e de forma idempotente."""
from csv_parser import Registro

TAMANHO_LOTE = 500
_LINHA = "(%s, %s, %s, %s, %s, %s)"
_SQL = (
    "INSERT INTO evento_operacao (arquivo, linha, operacao, evento, valor, data_hora) "
    "VALUES {valores} "
    "ON CONFLICT (arquivo, linha) DO NOTHING"
)


def inserir_registros(conn, arquivo: str, registros: list[Registro],
                      tamanho_lote: int = TAMANHO_LOTE) -> int:
    """Insere os registros em lotes e devolve quantos foram realmente gravados.

    Linhas já existentes (mesmo arquivo + linha) são ignoradas, então reprocessar
    o mesmo arquivo não duplica dados. O commit fica a cargo de quem chama.
    """
    cursor = conn.cursor()
    inseridos = 0
    for inicio in range(0, len(registros), tamanho_lote):
        lote = registros[inicio:inicio + tamanho_lote]
        sql = _SQL.format(valores=", ".join([_LINHA] * len(lote)))
        params = [
            valor
            for r in lote
            for valor in (arquivo, r.linha, r.operacao, r.evento, r.valor, r.data_hora)
        ]
        cursor.execute(sql, params)
        inseridos += max(cursor.rowcount, 0)
    return inseridos
```

Cada lote de até 500 linhas vira **um único `INSERT` com várias linhas** (`VALUES (...), (...), ...`), bem mais rápido que um `INSERT` por linha. O `commit` fica fora, no handler, para que **o arquivo inteiro seja uma única transação**.

### 5.3 `lambda/src/app.py`

```python
"""Handler da Lambda: S3 (CSV do mainframe) -> PostgreSQL (RDS)."""
import logging
import os
from urllib.parse import unquote_plus

import boto3
import pg8000.dbapi
from botocore.config import Config

from csv_parser import parse_csv
from repository import inserir_registros

logger = logging.getLogger()
logger.setLevel(logging.INFO)


def _s3_client():
    endpoint = os.environ.get("S3_ENDPOINT_URL")
    if endpoint:  # ambiente local (MiniStack)
        return boto3.client(
            "s3",
            endpoint_url=endpoint,
            region_name=os.environ.get("AWS_REGION", "us-east-1"),
            aws_access_key_id="test",
            aws_secret_access_key="test",
            config=Config(s3={"addressing_style": "path"}),
        )
    return boto3.client("s3")  # AWS real: usa a role da função


def _conectar():
    return pg8000.dbapi.connect(
        host=os.environ["DB_HOST"],
        port=int(os.environ.get("DB_PORT", "5432")),
        database=os.environ["DB_NAME"],
        user=os.environ["DB_USER"],
        password=os.environ["DB_PASSWORD"],
        ssl_context=True if os.environ.get("DB_SSL") == "true" else None,
        timeout=10,
    )


def handler(event, context):
    resultados = []
    for registro in event.get("Records", []):
        bucket = registro["s3"]["bucket"]["name"]
        chave = unquote_plus(registro["s3"]["object"]["key"])
        resultados.append(_processar_arquivo(bucket, chave))
    return {"arquivos": resultados}


def _processar_arquivo(bucket: str, chave: str) -> dict:
    logger.info("Processando s3://%s/%s", bucket, chave)

    corpo = _s3_client().get_object(Bucket=bucket, Key=chave)["Body"].read()
    texto = corpo.decode(os.environ.get("CSV_ENCODING", "utf-8-sig"))
    registros = parse_csv(texto, os.environ.get("CSV_DELIMITER", ","))

    conn = _conectar()
    try:
        inseridos = inserir_registros(conn, chave, registros)
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()

    logger.info("%s: %d lidos, %d inseridos", chave, len(registros), inseridos)
    return {"arquivo": chave, "lidos": len(registros), "inseridos": inseridos}
```

Detalhes do handler:

- `unquote_plus` decodifica a chave do objeto: o S3 envia espaços como `+` e acentos codificados no evento.
- **`CSV_ENCODING`**: arquivos de mainframe costumam vir em **EBCDIC** (por exemplo `cp037` ou `cp500`, conforme o code page). O padrão é `utf-8-sig`, que também remove o BOM.
- **`CSV_DELIMITER`**: use `;` se o arquivo vier assim.
- **`S3_ENDPOINT_URL`**: só é definido no ambiente local. Na AWS real fica vazio e o `boto3` usa a role da função.
- **`rollback` em qualquer erro**: se algo falhar, nenhum registro do arquivo é gravado e a exceção sobe. A invocação falha e pode ser repetida com segurança, graças à idempotência.

---

## Tarefa 6 - Testes unitários

Os testes unitários **não precisam de MiniStack, Docker ou banco**. Usam *fakes* simples (S3, conexão e cursor falsos), então rodam em menos de um segundo.

`lambda/pytest.ini`:

```ini
[pytest]
pythonpath = src
testpaths = tests/unit
addopts = -ra
markers =
    integration: testes que dependem do MiniStack em execução
```

### 6.1 Parser: `lambda/tests/unit/test_csv_parser.py`

```python
from datetime import datetime
from decimal import Decimal

import pytest

from csv_parser import CsvInvalidoError, parse_csv

CSV_OK = (
    "operacao,evento,valor,dataehora\n"
    "DEPOSITO,CRIADO,100.50,2026-11-29T10:15:30\n"
    "SAQUE,APROVADO,20.00,2026-11-29T10:16:00\n"
)


def test_converte_linhas_validas():
    registros = parse_csv(CSV_OK)

    assert len(registros) == 2
    primeiro = registros[0]
    assert primeiro.linha == 2  # a linha 1 é o cabeçalho
    assert primeiro.operacao == "DEPOSITO"
    assert primeiro.evento == "CRIADO"
    assert primeiro.valor == Decimal("100.50")
    assert primeiro.data_hora == datetime(2026, 11, 29, 10, 15, 30)
    assert registros[1].linha == 3


def test_aceita_ponto_e_virgula_como_delimitador():
    conteudo = "operacao;evento;valor;dataehora\nSAQUE;APROVADO;10.00;2026-11-29T10:00:00\n"

    registros = parse_csv(conteudo, delimitador=";")

    assert registros[0].operacao == "SAQUE"
    assert registros[0].valor == Decimal("10.00")


def test_cabecalho_ignora_maiusculas_e_espacos():
    conteudo = " Operacao , EVENTO ,Valor,DataeHora\nSAQUE,APROVADO,1,2026-11-29T10:00:00\n"

    assert len(parse_csv(conteudo)) == 1


def test_remove_espacos_dos_campos_de_texto():
    conteudo = "operacao,evento,valor,dataehora\n  SAQUE  , APROVADO ,1,2026-11-29T10:00:00\n"

    registro = parse_csv(conteudo)[0]

    assert (registro.operacao, registro.evento) == ("SAQUE", "APROVADO")


def test_falha_quando_falta_coluna():
    with pytest.raises(CsvInvalidoError, match="valor"):
        parse_csv("operacao,evento,dataehora\nSAQUE,APROVADO,2026-11-29T10:00:00\n")


def test_falha_com_valor_invalido():
    conteudo = "operacao,evento,valor,dataehora\nSAQUE,APROVADO,abc,2026-11-29T10:00:00\n"

    with pytest.raises(CsvInvalidoError, match="valor inválido"):
        parse_csv(conteudo)


def test_rejeita_nan_e_infinito():
    conteudo = "operacao,evento,valor,dataehora\nSAQUE,APROVADO,NaN,2026-11-29T10:00:00\n"

    with pytest.raises(CsvInvalidoError, match="valor inválido"):
        parse_csv(conteudo)


def test_falha_com_data_invalida():
    conteudo = "operacao,evento,valor,dataehora\nSAQUE,APROVADO,1.00,29/11/2026\n"

    with pytest.raises(CsvInvalidoError, match="dataehora inválida"):
        parse_csv(conteudo)


def test_falha_com_operacao_vazia():
    conteudo = "operacao,evento,valor,dataehora\n,APROVADO,1.00,2026-11-29T10:00:00\n"

    with pytest.raises(CsvInvalidoError, match="obrigatórios"):
        parse_csv(conteudo)


def test_informa_todas_as_linhas_com_erro():
    conteudo = (
        "operacao,evento,valor,dataehora\n"
        "SAQUE,APROVADO,x,2026-11-29T10:00:00\n"  # linha 2
        "SAQUE,APROVADO,1.00,2026-11-29T10:00:00\n"  # linha 3 (ok)
        "SAQUE,APROVADO,2.00,ontem\n"  # linha 4
    )

    with pytest.raises(CsvInvalidoError) as erro:
        parse_csv(conteudo)

    mensagem = str(erro.value)
    assert "2 linha(s) inválida(s)" in mensagem
    assert "linha 2" in mensagem and "linha 4" in mensagem
    assert "linha 3" not in mensagem


def test_arquivo_so_com_cabecalho_devolve_lista_vazia():
    assert parse_csv("operacao,evento,valor,dataehora\n") == []


def test_ignora_linhas_em_branco():
    conteudo = "operacao,evento,valor,dataehora\n\nSAQUE,APROVADO,1.00,2026-11-29T10:00:00\n\n"

    registros = parse_csv(conteudo)

    assert len(registros) == 1
```

### 6.2 Repositório: `lambda/tests/unit/test_repository.py`

```python
from datetime import datetime
from decimal import Decimal

from csv_parser import Registro
from repository import inserir_registros


class CursorFalso:
    """Registra o que foi executado, sem acessar banco algum."""

    def __init__(self, rowcount_fixo=None):
        self.chamadas = []
        self.rowcount = -1
        self._fixo = rowcount_fixo

    def execute(self, sql, params):
        self.chamadas.append((sql, params))
        # cada registro usa 6 parâmetros
        self.rowcount = self._fixo if self._fixo is not None else len(params) // 6


class ConexaoFalsa:
    def __init__(self, cursor):
        self._cursor = cursor

    def cursor(self):
        return self._cursor


def _registros(quantidade):
    return [
        Registro(i + 2, "SAQUE", "APROVADO", Decimal("1.00"), datetime(2026, 11, 29, 10, 0, 0))
        for i in range(quantidade)
    ]


def test_divide_em_lotes():
    cursor = CursorFalso()

    total = inserir_registros(ConexaoFalsa(cursor), "input/a.csv", _registros(1200), tamanho_lote=500)

    assert [len(params) // 6 for _, params in cursor.chamadas] == [500, 500, 200]
    assert total == 1200


def test_sql_e_idempotente():
    cursor = CursorFalso()

    inserir_registros(ConexaoFalsa(cursor), "input/a.csv", _registros(1))

    sql, _ = cursor.chamadas[0]
    assert "ON CONFLICT (arquivo, linha) DO NOTHING" in sql


def test_parametros_na_ordem_das_colunas():
    cursor = CursorFalso()
    registro = Registro(7, "PAGAMENTO", "LIQUIDADO", Decimal("9.90"), datetime(2026, 11, 29, 8, 0, 0))

    inserir_registros(ConexaoFalsa(cursor), "input/a.csv", [registro])

    _, params = cursor.chamadas[0]
    assert params == ["input/a.csv", 7, "PAGAMENTO", "LIQUIDADO", Decimal("9.90"),
                      datetime(2026, 11, 29, 8, 0, 0)]


def test_conta_apenas_linhas_realmente_inseridas():
    cursor = CursorFalso(rowcount_fixo=0)  # tudo já existia (conflito)

    total = inserir_registros(ConexaoFalsa(cursor), "input/a.csv", _registros(3))

    assert total == 0


def test_lista_vazia_nao_executa_sql():
    cursor = CursorFalso()

    total = inserir_registros(ConexaoFalsa(cursor), "input/a.csv", [])

    assert total == 0
    assert cursor.chamadas == []
```

### 6.3 Handler: `lambda/tests/unit/test_app.py`

```python
import io

import pytest

import app
from csv_parser import CsvInvalidoError

CSV = (
    "operacao,evento,valor,dataehora\n"
    "DEPOSITO,CRIADO,100.50,2026-11-29T10:15:30\n"
    "SAQUE,APROVADO,20.00,2026-11-29T10:16:00\n"
)


def evento_s3(chave="input/eventos.csv"):
    return {"Records": [{"s3": {"bucket": {"name": "mainframe-input"}, "object": {"key": chave}}}]}


class S3Falso:
    def __init__(self, conteudo: bytes):
        self.conteudo = conteudo
        self.pedidos = []

    def get_object(self, Bucket, Key):
        self.pedidos.append((Bucket, Key))
        return {"Body": io.BytesIO(self.conteudo)}


class ConexaoFalsa:
    def __init__(self):
        self.commits = 0
        self.rollbacks = 0
        self.fechada = False

    def commit(self):
        self.commits += 1

    def rollback(self):
        self.rollbacks += 1

    def close(self):
        self.fechada = True


@pytest.fixture
def conn(monkeypatch):
    conexao = ConexaoFalsa()
    monkeypatch.setattr(app, "_conectar", lambda: conexao)
    return conexao


def usar_s3(monkeypatch, conteudo: bytes) -> S3Falso:
    s3 = S3Falso(conteudo)
    monkeypatch.setattr(app, "_s3_client", lambda: s3)
    return s3


def test_processa_arquivo_e_faz_commit(monkeypatch, conn):
    s3 = usar_s3(monkeypatch, CSV.encode())
    monkeypatch.setattr(app, "inserir_registros", lambda c, arquivo, regs: len(regs))

    resultado = app.handler(evento_s3(), None)

    assert resultado == {"arquivos": [{"arquivo": "input/eventos.csv", "lidos": 2, "inseridos": 2}]}
    assert s3.pedidos == [("mainframe-input", "input/eventos.csv")]
    assert conn.commits == 1 and conn.rollbacks == 0
    assert conn.fechada


def test_decodifica_a_chave_do_objeto(monkeypatch, conn):
    s3 = usar_s3(monkeypatch, CSV.encode())
    monkeypatch.setattr(app, "inserir_registros", lambda c, arquivo, regs: len(regs))

    app.handler(evento_s3("input/eventos+2026%2B11.csv"), None)

    assert s3.pedidos == [("mainframe-input", "input/eventos 2026+11.csv")]


def test_faz_rollback_quando_o_insert_falha(monkeypatch, conn):
    usar_s3(monkeypatch, CSV.encode())

    def falha(*_):
        raise RuntimeError("banco indisponível")

    monkeypatch.setattr(app, "inserir_registros", falha)

    with pytest.raises(RuntimeError):
        app.handler(evento_s3(), None)

    assert conn.rollbacks == 1 and conn.commits == 0
    assert conn.fechada


def test_csv_invalido_nem_abre_conexao_com_o_banco(monkeypatch):
    usar_s3(monkeypatch, b"operacao,evento,valor,dataehora\nSAQUE,APROVADO,x,2026-11-29T10:00:00\n")

    def nao_deveria_conectar():
        raise AssertionError("não deveria conectar no banco")

    monkeypatch.setattr(app, "_conectar", nao_deveria_conectar)

    with pytest.raises(CsvInvalidoError):
        app.handler(evento_s3(), None)


def test_le_arquivo_em_ebcdic_do_mainframe(monkeypatch, conn):
    monkeypatch.setenv("CSV_ENCODING", "cp037")
    usar_s3(monkeypatch, CSV.encode("cp037"))
    monkeypatch.setattr(app, "inserir_registros", lambda c, arquivo, regs: len(regs))

    resultado = app.handler(evento_s3(), None)

    assert resultado["arquivos"][0]["lidos"] == 2


def test_evento_sem_registros_nao_faz_nada():
    assert app.handler({"Records": []}, None) == {"arquivos": []}
```

### 6.4 Executar

```bash
cd lambda
pytest
pytest --cov=src --cov-report=term-missing   # com cobertura
cd ..
```

Resultado esperado:

```text
collected 23 items
tests/unit/test_app.py ......
tests/unit/test_csv_parser.py ............
tests/unit/test_repository.py .....
Name                Stmts   Miss  Cover   Missing
src/app.py             39      5    87%   18-28, 32
src/csv_parser.py      50      0   100%
src/repository.py      14      0   100%
============================== 23 passed ==============================
```

As linhas não cobertas de `app.py` são `_s3_client` e `_conectar`, que só fazem sentido com S3 e banco reais. Elas são exercitadas pelo teste de integração (Tarefa 9).

| Cenário testado | Onde |
|---|---|
| CSV válido, delimitador `;`, cabeçalho com espaços e maiúsculas | `test_csv_parser` |
| Coluna ausente, valor inválido, `NaN`, data inválida, campo vazio | `test_csv_parser` |
| Relatório com todas as linhas inválidas | `test_csv_parser` |
| Divisão em lotes (1200 linhas → 500 + 500 + 200) | `test_repository` |
| SQL idempotente e ordem dos parâmetros | `test_repository` |
| Commit, rollback e fechamento da conexão | `test_app` |
| CSV inválido **não** abre conexão com o banco | `test_app` |
| Arquivo em EBCDIC (`cp037`) e chave com `+`/`%2B` | `test_app` |

✅ **Pronto quando:** `23 passed`.

---

## Tarefa 7 - Publicar a Lambda e ligar o gatilho do S3

Agora que o código está testado, vamos empacotá-lo e criar a função.

### 7.1 Empacotar

`scripts/build_lambda.sh`:

```bash
#!/usr/bin/env bash
# Monta a pasta lambda/build/package (código + dependências).
# O Terraform (archive_file) transforma essa pasta em function.zip.
set -euo pipefail

cd "$(dirname "$0")/../lambda"
rm -rf build
mkdir -p build/package

pip install -r requirements.txt --target build/package --quiet --upgrade --no-warn-conflicts
cp src/*.py build/package/

echo "Pacote pronto em lambda/build/package"
```

```bash
chmod +x scripts/*.sh
./scripts/build_lambda.sh
```

O script instala as dependências na pasta `lambda/build/package` junto com o código. O Terraform transforma essa pasta em `function.zip`. O pacote fica com poucos MB, porque tudo é Python puro.

### 7.2 Terraform da função, das permissões e do gatilho

`terraform/lambda.tf`:

```hcl
# --- Pacote: zipa a pasta gerada por scripts/build_lambda.sh ---
data "archive_file" "lambda" {
  type        = "zip"
  source_dir  = "${path.module}/../lambda/build/package"
  output_path = "${path.module}/../lambda/build/function.zip"
}

# --- Permissões da função ---
resource "aws_iam_role" "lambda" {
  name = "processa-csv-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy" "lambda" {
  name = "ler-s3-e-gravar-logs"
  role = aws_iam_role.lambda.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject"]
        Resource = "${aws_s3_bucket.entrada.arn}/input/*"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "*"
      }
    ]
  })
}

# --- A função ---
resource "aws_lambda_function" "processa_csv" {
  function_name    = "processa-csv-mainframe"
  role             = aws_iam_role.lambda.arn
  runtime          = "python3.12"
  handler          = "app.handler"
  filename         = data.archive_file.lambda.output_path
  source_code_hash = data.archive_file.lambda.output_base64sha256
  timeout          = 60
  memory_size      = 256

  environment {
    variables = {
      DB_HOST         = aws_db_instance.postgres.address
      DB_PORT         = tostring(aws_db_instance.postgres.port)
      DB_NAME         = aws_db_instance.postgres.db_name
      DB_USER         = aws_db_instance.postgres.username
      DB_PASSWORD     = var.db_password
      S3_ENDPOINT_URL = var.lambda_s3_endpoint
      CSV_ENCODING    = "utf-8-sig"
      CSV_DELIMITER   = ","
    }
  }
}

# --- Gatilho: S3 avisa a Lambda quando um .csv chega em input/ ---
resource "aws_lambda_permission" "s3_invoca" {
  statement_id  = "AllowS3Invoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.processa_csv.function_name
  principal     = "s3.amazonaws.com"
  source_arn    = aws_s3_bucket.entrada.arn
}

resource "aws_s3_bucket_notification" "entrada" {
  bucket = aws_s3_bucket.entrada.id

  lambda_function {
    lambda_function_arn = aws_lambda_function.processa_csv.arn
    events              = ["s3:ObjectCreated:*"]
    filter_prefix       = "input/"
    filter_suffix       = ".csv"
  }

  depends_on = [aws_lambda_permission.s3_invoca]
}

output "lambda_name" {
  value = aws_lambda_function.processa_csv.function_name
}
```

O que cada bloco faz:

| Recurso | Função |
|---|---|
| `aws_iam_role` + `aws_iam_role_policy` | Permissões mínimas: ler `input/*` do bucket e escrever logs |
| `aws_lambda_function` | A função; as variáveis de ambiente apontam para o banco e para o S3 |
| `aws_lambda_permission` | Autoriza o S3 a invocar a função |
| `aws_s3_bucket_notification` | Dispara a função em todo `.csv` criado em `input/` |

Aplique:

```bash
terraform -chdir=terraform apply -auto-approve
```

Confirme o gatilho:

```bash
aws --endpoint-url=http://localhost:4566 s3api get-bucket-notification-configuration \
    --bucket mainframe-input
```

> **Ciclo de desenvolvimento:** sempre que mudar o código, rode `./scripts/build_lambda.sh` e depois `terraform -chdir=terraform apply -auto-approve`. O Terraform detecta a mudança pelo `source_code_hash` e atualiza a função.

✅ **Pronto quando:** o `get-bucket-notification-configuration` mostra a função `processa-csv-mainframe` com o evento `s3:ObjectCreated:*`.

---

## Tarefa 8 - Teste ponta a ponta manual

Os scripts abaixo simulam o mainframe depositando arquivos no bucket.

`scripts/enviar_arquivo.sh`:

```bash
#!/usr/bin/env bash
# Simula o mainframe entregando um arquivo CSV no bucket de entrada.
set -euo pipefail

ARQUIVO="${1:?uso: $0 caminho/do/arquivo.csv}"

export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1
aws --endpoint-url=http://localhost:4566 s3 cp "$ARQUIVO" \
    "s3://mainframe-input/input/$(basename "$ARQUIVO")"
```

`samples/eventos_pequeno.csv`:

```csv
operacao,evento,valor,dataehora
DEPOSITO,CRIADO,1500.00,2026-11-29T08:00:00
SAQUE,APROVADO,200.50,2026-11-29T08:05:12
TRANSFERENCIA,PENDENTE,999.99,2026-11-29T08:10:45
PAGAMENTO,LIQUIDADO,350.00,2026-11-29T08:15:03
```

`samples/eventos_invalido.csv` (duas linhas com problema):

```csv
operacao,evento,valor,dataehora
DEPOSITO,CRIADO,1500.00,2026-11-29T08:00:00
SAQUE,APROVADO,abc,2026-11-29T08:05:12
PAGAMENTO,LIQUIDADO,350.00,29/11/2026
```

`scripts/gerar_csv.py` (gera o cenário típico de **1.000 linhas**):

```python
"""Gera um CSV de exemplo no formato do mainframe.

Uso: python scripts/gerar_csv.py [linhas] [arquivo_saida]
"""
import csv
import random
import sys
from datetime import datetime, timedelta

OPERACOES = ["DEPOSITO", "SAQUE", "TRANSFERENCIA", "PAGAMENTO"]
EVENTOS = ["CRIADO", "APROVADO", "PENDENTE", "LIQUIDADO", "NEGADO"]

linhas = int(sys.argv[1]) if len(sys.argv) > 1 else 1000
saida = sys.argv[2] if len(sys.argv) > 2 else "samples/eventos.csv"

random.seed(42)
inicio = datetime(2026, 11, 29, 8, 0, 0)
with open(saida, "w", newline="", encoding="utf-8") as f:
    escritor = csv.writer(f)
    escritor.writerow(["operacao", "evento", "valor", "dataehora"])
    for i in range(linhas):
        escritor.writerow([
            random.choice(OPERACOES),
            random.choice(EVENTOS),
            f"{random.uniform(1, 5000):.2f}",
            (inicio + timedelta(seconds=30 * i)).isoformat(),
        ])
print(f"{linhas} linhas gravadas em {saida}")
```

### Cenário A: arquivo pequeno

```bash
./scripts/enviar_arquivo.sh samples/eventos_pequeno.csv
sleep 15   # a primeira invocação baixa a imagem de runtime da Lambda e demora mais
python scripts/db.py query "SELECT * FROM evento_operacao ORDER BY linha"
```

Você deve ver 4 linhas, com `arquivo = 'input/eventos_pequeno.csv'`.

### Cenário B: 1.000 linhas

```bash
python scripts/gerar_csv.py 1000 samples/eventos.csv
./scripts/enviar_arquivo.sh samples/eventos.csv
sleep 10
python scripts/db.py query "SELECT arquivo, count(*) FROM evento_operacao GROUP BY arquivo ORDER BY arquivo"
```

Resultado esperado:

```text
['input/eventos.csv', 1000]
['input/eventos_pequeno.csv', 4]
```

### Cenário C: reenvio do mesmo arquivo (idempotência)

```bash
./scripts/enviar_arquivo.sh samples/eventos.csv
sleep 10
python scripts/db.py query "SELECT count(*) FROM evento_operacao WHERE arquivo = 'input/eventos.csv'"
```

A contagem **continua em `[1000]`**. A Lambda rodou de novo, mas o `ON CONFLICT DO NOTHING` ignorou as linhas já existentes.

### Cenário D: arquivo inválido

```bash
./scripts/enviar_arquivo.sh samples/eventos_invalido.csv
sleep 10
python scripts/db.py query "SELECT count(*) FROM evento_operacao WHERE arquivo = 'input/eventos_invalido.csv'"
```

A contagem é **`[0]`**: nada do arquivo foi gravado, nem a primeira linha, que era válida. O motivo da rejeição está nos logs da função:

```bash
docker compose logs --tail 50 ministack | grep -i "linha"
```

A mensagem esperada é algo como `2 linha(s) inválida(s) - linha 3: valor inválido: 'abc'; linha 4: dataehora inválida: '29/11/2026'`.

✅ **Pronto quando:** os cenários A a D se comportam como descrito.

---

## Tarefa 9 - Teste de integração automatizado

Os cenários manuais viram teste repetível. O `pytest` envia arquivos ao S3 do MiniStack e espera as linhas aparecerem no Postgres.

`lambda/tests/integration/test_e2e.py`:

```python
"""Teste ponta a ponta: S3 -> Lambda -> Postgres, tudo rodando no MiniStack.

Pré-requisitos: MiniStack no ar, `terraform apply` concluído e tabela criada.
Execute com:  pytest tests/integration -m integration
"""
import os
import time
import uuid

import boto3
import pg8000.dbapi
import pytest
from botocore.config import Config

pytestmark = pytest.mark.integration

ENDPOINT = os.getenv("AWS_ENDPOINT_URL", "http://localhost:4566")
BUCKET = os.getenv("BUCKET", "mainframe-input")


def _s3():
    return boto3.client(
        "s3",
        endpoint_url=ENDPOINT,
        region_name="us-east-1",
        aws_access_key_id="test",
        aws_secret_access_key="test",
        config=Config(s3={"addressing_style": "path"}),
    )


def _contar(chave: str) -> int:
    conn = pg8000.dbapi.connect(
        host=os.getenv("DB_HOST", "localhost"),
        port=int(os.getenv("DB_PORT", "15432")),
        database=os.getenv("DB_NAME", "mainframe"),
        user=os.getenv("DB_USER", "admin"),
        password=os.getenv("DB_PASSWORD", "Senha12345"),
    )
    try:
        cursor = conn.cursor()
        cursor.execute("SELECT count(*) FROM evento_operacao WHERE arquivo = %s", (chave,))
        return cursor.fetchone()[0]
    finally:
        conn.close()


def _esperar_linhas(chave: str, esperado: int, timeout: int = 90) -> bool:
    limite = time.time() + timeout
    while time.time() < limite:
        if _contar(chave) == esperado:
            return True
        time.sleep(2)
    return False


def _csv(linhas: int) -> bytes:
    cabecalho = "operacao,evento,valor,dataehora"
    corpo = [f"DEPOSITO,CRIADO,{i}.00,2026-11-29T10:00:{i:02d}" for i in range(1, linhas + 1)]
    return "\n".join([cabecalho, *corpo]).encode()


def test_csv_enviado_pelo_mainframe_chega_na_tabela():
    chave = f"input/teste-{uuid.uuid4().hex[:8]}.csv"

    _s3().put_object(Bucket=BUCKET, Key=chave, Body=_csv(10))

    assert _esperar_linhas(chave, 10), "a Lambda não gravou as 10 linhas a tempo"


def test_reenvio_do_mesmo_arquivo_nao_duplica_registros():
    chave = f"input/teste-{uuid.uuid4().hex[:8]}.csv"
    s3 = _s3()

    s3.put_object(Bucket=BUCKET, Key=chave, Body=_csv(5))
    assert _esperar_linhas(chave, 5)

    s3.put_object(Bucket=BUCKET, Key=chave, Body=_csv(5))  # novo evento para o mesmo arquivo
    time.sleep(10)

    assert _contar(chave) == 5
```

Execute (com o MiniStack no ar e a Tarefa 7 aplicada):

```bash
cd lambda
pytest tests/integration -m integration -v
```

Os testes unitários (`pytest`) e os de integração ficam separados de propósito: os primeiros rodam a cada alteração de código; os segundos, antes de um *merge* ou no pipeline de CI, com o MiniStack subindo no próprio pipeline.

✅ **Pronto quando:** `2 passed`.

---

## Tarefa 10 - Limpeza

```bash
terraform -chdir=terraform destroy -auto-approve
docker compose down -v
rm -rf data lambda/build
```

Como o RDS usa volumes Docker nomeados (`RDS_PERSIST=1`), confira com `docker volume ls` se sobrou algum volume do Postgres e remova com `docker volume rm <nome>`.

---

## Problemas comuns

| Sintoma | Causa provável | O que fazer |
|---|---|---|
| `terraform apply` demora ou falha ao criar o RDS | Primeira execução baixando a imagem do Postgres, ou Docker socket não montado | Aguarde e rode `apply` de novo; confirme o volume `/var/run/docker.sock` no Compose |
| `connection refused` ao rodar `scripts/db.py` | Porta do host diferente de `15432` | Veja a coluna `Ports` em `docker ps` e use `DB_PORT=<porta> python scripts/db.py ...` |
| Lambda não grava, erro de conexão com o banco | Lambda e Postgres em redes diferentes | O valor de `DOCKER_NETWORK` deve ser igual ao da rede do Compose (`docker network ls`). Recrie com `docker compose up -d --force-recreate` e rode o `terraform apply` de novo |
| Nada acontece após enviar o CSV | Gatilho ausente ou arquivo fora do filtro | O arquivo precisa estar em `input/` e terminar em `.csv`; confira com `get-bucket-notification-configuration` |
| Primeiro arquivo demora vários segundos | Download da imagem de runtime da Lambda | Normal só na primeira invocação |
| `ModuleNotFoundError: boto3` (usando `LAMBDA_EXECUTOR=local`) | O executor local roda no Python do próprio MiniStack | Volte para `LAMBDA_EXECUTOR=docker` (usa o runtime da AWS, que já traz o `boto3`) |
| `NoCredentialsError` ou `AccessDenied` no S3 dentro da Lambda | Credenciais fictícias não chegaram ao cliente | Confirme que `S3_ENDPOINT_URL` está na função (`aws lambda get-function-configuration ...`); com esse valor definido, o código usa `test`/`test` |
| `terraform apply` não atualiza o código | O pacote não foi reconstruído | Rode `./scripts/build_lambda.sh` antes do `apply` |
| `ResourceAlreadyExistsException` ao reaplicar | Estado persistido de execução anterior | `curl -X POST http://localhost:4566/_ministack/reset` limpa o estado em memória (depois reaplique o Terraform) |

Para depurar, `LOG_LEVEL=DEBUG` no Compose mostra cada requisição que o MiniStack recebe.

---

## Do ambiente local para a AWS real

A lógica da Lambda não muda. O que muda é o entorno, como mostra a página 1 do diagrama:

| Tema | Local (MiniStack) | AWS real |
|---|---|---|
| Entrega do arquivo | `aws s3 cp` simula o mainframe | **AWS Transfer Family (SFTP)**, Connect:Direct ou DataSync, conforme o que o mainframe suporta |
| Rede | Sem VPC | Lambda e RDS em **subnets privadas** de uma VPC; **Gateway Endpoint** para o S3 |
| Credenciais do banco | Variável de ambiente | **Secrets Manager** (ou autenticação IAM do RDS). Exige NAT Gateway ou Interface Endpoint |
| `S3_ENDPOINT_URL` | `http://ministack:4566` | **Vazio** (use o `boto3` com a role da função) |
| TLS no banco | Desligado | `DB_SSL=true` |
| Falhas | Aparecem nos logs | Configure **DLQ** ou *on-failure destination* na Lambda e **alarmes** no CloudWatch |
| Concorrência no banco | Irrelevante | Se muitos arquivos chegarem juntos, use **RDS Proxy** ou limite a concorrência reservada da função |
| Alta disponibilidade | Um container | RDS **Multi-AZ** |
| Código da Lambda | Empacotado em zip | Idem, via CI/CD (zip no S3 ou imagem de container no ECR) |

Sobre o **formato do mainframe**: arquivos reais costumam vir em **EBCDIC** (basta ajustar `CSV_ENCODING`), às vezes com **largura fixa** ou **decimais compactados** (COMP-3). Nesses casos, converta no próprio mainframe ou adicione uma etapa de conversão antes do parser.

### Quando esta arquitetura deixa de bastar

Esta Lambda atende bem arquivos de milhares de linhas. Se o volume crescer para centenas de milhares ou milhões de linhas, se o processamento ultrapassar o limite de **15 minutos** da Lambda, ou se você precisar de *restart* parcial e controle de falhas por registro, considere **Spring Batch** ou um job em **ECS Fargate / AWS Batch**.

---

## Referências

- [MiniStack: documentação](https://ministack.org/docs/): em especial as páginas de [Lambda](https://ministack.org/docs/services/lambda), [RDS](https://ministack.org/docs/services/rds), [S3](https://ministack.org/docs/services/s3) e [Configuration](https://ministack.org/docs/configuration)
- [pg8000](https://github.com/tlocke/pg8000): driver PostgreSQL em Python puro
- [Lambda quotas (AWS)](https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html)
