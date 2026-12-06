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