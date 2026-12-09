import argparse
import json
import subprocess
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

USERS = [f"u{i}" for i in range(1, 21)]
STOCK, PRICE, BALANCE = 10, 1000, 1500
DEPLOY = Path(__file__).resolve().parents[1] / ".deploy"


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def request(url, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = Request(url + path, data=data, headers={"Content-Type": "application/json"})
    try:
        response = urlopen(req, timeout=30)
    except HTTPError as exc:
        response = exc
    with response:
        raw = response.read().decode()
        try:
            payload = json.loads(raw)
        except ValueError:
            payload = raw
        return response.code, payload


def get_state(url):
    code, body = request(url, "/state")
    check(code == 200, f"GET /state: HTTP {code}, {body}")
    return body


def reset(url):
    code, body = request(url, "/admin/reset", {})
    check((code, body) == (200, {"status": "ok"}), f"POST /admin/reset: HTTP {code}, {body}")
    state = get_state(url)
    check(
        state["stock"] == {"p1": STOCK}
        and state["balances"] == dict.fromkeys(USERS, BALANCE)
        and not any(state["orders"].values()),
        f"Після скидання отримано інший початковий стан: {state}",
    )
    return state


def purchase(url, user, naive=False):
    path = "/orders?naive=true" if naive else "/orders"
    return request(url, path, {"user": user, "product": "p1", "qty": 1})


def concurrent_purchases(url, users, naive=False):
    start = Barrier(len(users), timeout=10)

    def send(user):
        start.wait()
        return purchase(url, user, naive)

    with ThreadPoolExecutor(max_workers=len(users)) as pool:
        return list(pool.map(send, users))


def summary(initial, final, responses):
    counts = Counter(code for code, _ in responses)
    confirmed = final["orders"]["CONFIRMED"]
    stock = final["stock"]["p1"]
    balances = final["balances"]
    spent = sum(initial["balances"].values()) - sum(balances.values())
    checks = {
        "залишок невід’ємний": stock >= 0,
        "продано + залишок = 10": confirmed + stock == STOCK,
        "баланси невід’ємні": balances.keys() == initial["balances"].keys() and min(balances.values()) >= 0,
        "списання відповідають кількості підтверджень": spent == confirmed * PRICE,
        "немає PENDING": final["orders"]["PENDING"] == 0,
        "підтвердження відповідають кількості HTTP 201": confirmed == counts[201],
    }
    for label, passed in checks.items():
        print(f"  {'OK' if passed else 'ПОРУШЕНО'} — {label}")
    return counts, stock, spent, all(checks.values())


def show_response(code, body):
    print(f"HTTP {code}: {json.dumps(body, ensure_ascii=False)}")


def single_purchase(url, bucket):
    print("\n1.1. Звичайна покупка")
    initial = reset(url)
    print('POST /orders {"user":"u1","product":"p1","qty":1}')
    code, body = purchase(url, "u1")
    show_response(code, body)
    check(code == 201 and body.get("status") == "CONFIRMED" and body.get("order_id"),
          "Звичайна покупка має повернути 201, CONFIRMED та order_id.")
    final = get_state(url)
    print("GET /state:", json.dumps(final, ensure_ascii=False))
    _, stock, spent, valid = summary(initial, final, [(code, body)])
    check(valid and stock == 9 and spent == PRICE and final["balances"]["u1"] == 500,
          "Після покупки очікується залишок 9, баланс u1 — 500 грн.")

    uri = f"s3://{bucket}/receipts/{body['order_id']}.json"
    receipt = json.loads(subprocess.run(
        ["aws", "s3", "cp", uri, "-", "--region", "us-east-1", "--only-show-errors"],
        capture_output=True, text=True, check=True, timeout=30,
    ).stdout)
    expected = {"order_id": body["order_id"], "status": "CONFIRMED",
                "user": "u1", "product": "p1", "qty": 1, "unit_price": PRICE, "amount": PRICE}
    check(all(receipt.get(key) == value for key, value in expected.items()), f"Некоректний чек: {receipt}")
    print(f"Чек у S3: {uri}")


def sale(url):
    rows = []
    for naive, mode in ((True, "Наївний"), (False, "Атомарний")):
        print(f"\n1.2. Розпродаж — {mode.lower()} режим")
        initial = reset(url)
        responses = concurrent_purchases(url, USERS, naive)
        final = get_state(url)
        counts, stock, spent, valid = summary(initial, final, responses)
        print("Коди HTTP:", dict(sorted(counts.items())))
        rows.append((mode, counts, stock, spent, valid))

    print("\n| Режим | HTTP 201 | HTTP 409 | Залишок | Списано, грн |")
    print("| --- | ---: | ---: | ---: | ---: |")
    for mode, counts, stock, spent, _ in rows:
        print(f"| {mode} | {counts[201]} | {counts[409]} | {stock} | {spent} |")

    naive_counts = rows[0][1]
    check(naive_counts[201] + naive_counts[409] == len(USERS), "Наївний запуск повернув неочікуваний HTTP-код.")
    if naive_counts[201] <= STOCK:
        print("Цього разу наївний запуск не відтворив перепродаж. Повтори сценарій 1.2 для демонстрації.")
    _, counts, stock, spent, valid = rows[1]
    check(valid and counts == {201: 10, 409: 10} and stock == 0 and spent == 10000,
          "Атомарний розпродаж: очікуються 10 × 201, 10 × 409, залишок 0 і списання 10 000 грн.")


def double_click(url):
    print("\n1.3. Подвійне натискання")
    initial = reset(url)
    responses = concurrent_purchases(url, ["u1", "u1"])
    for code, body in responses:
        show_response(code, body)
    final = get_state(url)
    print("GET /state:", json.dumps(final, ensure_ascii=False))
    counts, stock, spent, valid = summary(initial, final, responses)
    check(valid and counts == {201: 1, 402: 1} and stock == 9
          and spent == PRICE and final["balances"]["u1"] == 500,
          "Подвійне натискання: очікуються 201 і 402, залишок 9 і баланс u1 500 грн.")


def deployment_value(name):
    path = DEPLOY / name
    return path.read_text().strip() if path.is_file() else ""


def main(scenario=None):
    parser = argparse.ArgumentParser(description="Сценарії лабораторної роботи №6, рівень 1")
    parser.add_argument("url", nargs="?", help="адреса Магазину (типово з .deploy/shop-url)")
    parser.add_argument("--bucket", help="бакет із чеками (типово з .deploy/bucket)")
    if scenario is None:
        parser.add_argument("--scenario", choices=("all", "1.1", "1.2", "1.3"), default="all")
    args = parser.parse_args()
    selected = scenario or args.scenario
    url = (args.url or deployment_value("shop-url")).rstrip("/")
    bucket = args.bucket or deployment_value("bucket")
    if not url:
        parser.error("укажи адресу Магазину або спочатку запусти up.sh")
    if selected in ("all", "1.1") and not bucket:
        parser.error("для сценарію 1.1 укажи --bucket або спочатку запусти up.sh")
    if selected in ("all", "1.1"):
        single_purchase(url, bucket)
    if selected in ("all", "1.2"):
        sale(url)
    if selected in ("all", "1.3"):
        double_click(url)


def run(scenario=None):
    try:
        main(scenario)
    except subprocess.CalledProcessError as exc:
        sys.exit(f"Перевірка чека в S3 не вдалася: {exc.stderr.strip() or exc}")
    except (OSError, URLError, RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired) as exc:
        sys.exit(f"Сценарій не пройшов: {exc}")


if __name__ == "__main__":
    run()
