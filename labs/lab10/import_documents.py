"""Потоковый импорт JSONL в lab10.documents, пакетами по 500 документов.

После подготовки таблицы SQL-скриптом или первым разделом ноутбука:
python import_documents.py data/services.jsonl
Подключение: PGHOST/PGPORT/PGUSER/PGPASSWORD/PGDATABASE или .pgpass.
Импорт атомарный; ошибки не оставляют частично загруженный корпус.
"""

import argparse
import json
import os
from decimal import Decimal
from pathlib import Path

import psycopg


UPSERT = """
INSERT INTO lab10.documents(id, title, description, rating, rating_count)
VALUES (%s, %s, %s, %s, %s)
ON CONFLICT (id) DO UPDATE SET title = EXCLUDED.title,
    description = EXCLUDED.description, rating = EXCLUDED.rating,
    rating_count = EXCLUDED.rating_count
"""


def import_documents(path: Path, batch_size: int = 500) -> int:
    if batch_size < 1:
        raise ValueError("Размер пакета должен быть положительным")
    total = 0
    # libpq сам использует остальные PG* и .pgpass.
    with psycopg.connect(host=os.getenv("PGHOST", "127.0.0.1"),
                         dbname=os.getenv("PGDATABASE", "parking")) as conn:
        with conn.cursor() as cur, path.open(encoding="utf-8") as source:
            batch = []
            for line_no, line in enumerate(source, 1):
                if not line.strip():
                    continue
                try:
                    row = json.loads(line)
                    if type(row["id"]) is not int or type(row["rating_count"]) is not int:
                        raise ValueError("id и rating_count должны быть целыми числами")
                    if not isinstance(row["title"], str) or not row["title"].strip():
                        raise ValueError("Заголовок обязателен")
                    description = row.get("description")
                    if description is not None and not isinstance(description, str):
                        raise ValueError("Описание должно быть строкой или null")
                    rating = Decimal(str(row["rating"]))
                    if not rating.is_finite() or not 0 <= rating <= 5 or row["rating_count"] < 0:
                        raise ValueError("Недопустимый рейтинг или количество оценок")
                    batch.append((row["id"], row["title"], description,
                                  rating, row["rating_count"]))
                except (KeyError, ValueError, TypeError, ArithmeticError) as exc:
                    raise ValueError(f"Строка {line_no}: {exc}") from exc
                if len(batch) >= batch_size:
                    cur.executemany(UPSERT, batch)
                    total += len(batch)
                    batch.clear()
            if batch:
                cur.executemany(UPSERT, batch)
                total += len(batch)
    return total


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--batch-size", type=int, default=500)
    args = parser.parse_args()
    print(f"Импортировано строк: {import_documents(args.source, args.batch_size)}")
