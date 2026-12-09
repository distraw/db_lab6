from contextlib import asynccontextmanager, contextmanager
from os import environ
from time import sleep
from typing import Annotated

import pymysql
from fastapi import FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field


class StockChange(BaseModel):
    product: Annotated[str, Field(min_length=1, max_length=32)]
    qty: Annotated[int, Field(strict=True, gt=0, le=2147483647)]


@contextmanager
def cursor():
    ca = environ.get("DB_CA")
    with pymysql.connect(
        host=environ["DB_HOST"], port=int(environ.get("DB_PORT", 3306)),
        database=environ["DB_NAME"], user=environ["DB_USER"], password=environ["DB_PASSWORD"],
        ssl_ca=ca, ssl_verify_cert=bool(ca), ssl_verify_identity=bool(ca),
        autocommit=True, connect_timeout=5, read_timeout=5, write_timeout=5,
    ) as connection, connection.cursor() as db:
        yield db


SEED = """
    INSERT INTO stock (product, name, qty, price)
    VALUES ('p1', 'Зарядна станція', 10, 1000)
"""


@asynccontextmanager
async def lifespan(app):
    with cursor() as db:
        db.execute("""
            CREATE TABLE IF NOT EXISTS stock (
                product VARCHAR(32) PRIMARY KEY,
                name VARCHAR(100) NOT NULL,
                qty INT NOT NULL,
                price INT UNSIGNED NOT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        db.execute(SEED + "ON DUPLICATE KEY UPDATE product = product")
    yield


app = FastAPI(lifespan=lifespan)


@app.get("/health")
def health():
    with cursor() as db:
        db.execute("SELECT 1")
    return {"status": "ok"}


@app.get("/state")
def state():
    with cursor() as db:
        db.execute("SELECT product, qty FROM stock")
        return {"stock": dict(db.fetchall())}


@app.post("/admin/reset")
def reset():
    with cursor() as db:
        db.execute(SEED + "ON DUPLICATE KEY UPDATE name = 'Зарядна станція', qty = 10, price = 1000")
    return {"status": "ok"}


@app.post("/reserve")
def reserve(change: StockChange, naive: bool = False):
    with cursor() as db:
        if naive:
            # Лише для демонстрації гонки під час розпродажу.
            db.execute("SELECT qty FROM stock WHERE product = %s", (change.product,))
            row = db.fetchone()
            if row is None or row[0] < change.qty:
                return JSONResponse({"error": "out_of_stock"}, status_code=409)
            sleep(0.2)
            db.execute("UPDATE stock SET qty = qty - %s WHERE product = %s",
                       (change.qty, change.product))
        else:
            updated = db.execute(
                "UPDATE stock SET qty = qty - %s WHERE product = %s AND qty >= %s",
                (change.qty, change.product, change.qty),
            )
            if not updated:
                return JSONResponse({"error": "out_of_stock"}, status_code=409)
        db.execute("SELECT price FROM stock WHERE product = %s", (change.product,))
        return {"unit_price": db.fetchone()[0]}


@app.post("/release")
def release(change: StockChange):
    with cursor() as db:
        updated = db.execute("UPDATE stock SET qty = qty + %s WHERE product = %s",
                             (change.qty, change.product))
    if not updated:
        return JSONResponse({"error": "product_not_found"}, status_code=404)
    return {"status": "ok"}
