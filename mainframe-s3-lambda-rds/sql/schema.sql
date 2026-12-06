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