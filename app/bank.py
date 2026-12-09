from contextlib import asynccontextmanager, contextmanager
from os import environ
from typing import Annotated

import pymysql
from fastapi import FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field


class Debit(BaseModel):
    user: Annotated[str, Field(min_length=1, max_length=32)]
    amount: Annotated[int, Field(strict=True, gt=0, le=2147483647)]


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


ACCOUNTS = [(f"u{number}", 1500) for number in range(1, 21)]
SEED = "INSERT INTO accounts (user_id, balance) VALUES (%s, %s) "


@asynccontextmanager
async def lifespan(app):
    with cursor() as db:
        db.execute("""
            CREATE TABLE IF NOT EXISTS accounts (
                user_id VARCHAR(32) PRIMARY KEY,
                balance INT UNSIGNED NOT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        db.executemany(SEED + "ON DUPLICATE KEY UPDATE user_id = user_id", ACCOUNTS)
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
        db.execute("SELECT user_id, balance FROM accounts")
        return {"balances": dict(db.fetchall())}


@app.post("/admin/reset")
def reset():
    with cursor() as db:
        db.executemany(SEED + "ON DUPLICATE KEY UPDATE balance = 1500", ACCOUNTS)
    return {"status": "ok"}


@app.post("/debit")
def debit(payment: Debit):
    with cursor() as db:
        updated = db.execute(
            "UPDATE accounts SET balance = balance - %s WHERE user_id = %s AND balance >= %s",
            (payment.amount, payment.user, payment.amount),
        )
    if not updated:
        return JSONResponse({"error": "insufficient_funds"}, status_code=402)
    return {"status": "ok"}
