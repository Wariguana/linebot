import os
import re
import time
import atexit
import threading

from flask import Flask, request, abort

from linebot.v3 import WebhookHandler
from linebot.v3.exceptions import InvalidSignatureError
from linebot.v3.messaging import (
    Configuration,
    ApiClient,
    MessagingApi,
    ReplyMessageRequest,
    TextMessage,
)
from linebot.v3.webhooks import MessageEvent, TextMessageContent

from selenium import webdriver
from selenium.webdriver.common.by import By
from selenium.webdriver.chrome.options import Options
from selenium.webdriver.support.ui import WebDriverWait


# =========================
# LINE Bot 設定
# =========================
CHANNEL_ACCESS_TOKEN = ("nQBKdo+JBVwWaDKlDUQ2msoIs4voIwtbZCmTwzRduc4Ir3uygHM+DC0wKrCgEp9fVQSzclFtOS7hHf1wEv2MYUABt++DN+/HMm2UrVZLi/L3ww1RSewBlvh98/cEWkzKtwdpUlz1byKeop3qVHcE+QdB04t89/1O/w1cDnyilFU=")
CHANNEL_SECRET = ("47d94813b957cdd4f4a9994b7b500bd8")

if not CHANNEL_ACCESS_TOKEN or not CHANNEL_SECRET:
    raise ValueError(
        "請先設定環境變數 LINE_CHANNEL_ACCESS_TOKEN 與 LINE_CHANNEL_SECRET"
    )

app = Flask(__name__)
handler = WebhookHandler(CHANNEL_SECRET)
configuration = Configuration(access_token=CHANNEL_ACCESS_TOKEN)


# =========================
# 爬蟲設定
# =========================
URLS = {
    "gainer": "https://www.wantgoo.com/stock/ranking/top-gainer",
    "loser": "https://www.wantgoo.com/stock/ranking/top-loser",
    "volume": "https://www.wantgoo.com/stock/ranking/volume",
}

driver = None
driver_lock = threading.Lock()

# 簡單快取：避免短時間重複爬
cache = {}
CACHE_EXPIRE_SECONDS = 60


# =========================
# Selenium
# =========================
def get_driver():
    global driver
    if driver is None:
        options = Options()
        options.add_argument("--headless=new")
        options.add_argument("--disable-blink-features=AutomationControlled")
        options.add_argument("--disable-gpu")
        options.add_argument("--no-sandbox")
        options.add_argument("--disable-dev-shm-usage")
        options.add_argument("--window-size=1920,1080")
        options.page_load_strategy = "eager"
        options.add_argument(
            "user-agent=Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
            "AppleWebKit/537.36 (KHTML, like Gecko) "
            "Chrome/124.0.0.0 Safari/537.36"
        )
        driver = webdriver.Chrome(options=options)
    return driver


def close_driver():
    global driver
    if driver is not None:
        try:
            driver.quit()
        except Exception:
            pass
        driver = None


atexit.register(close_driver)


def fetch_page_text(url: str) -> str:
    """
    抓取玩股網頁面文字
    """
    drv = get_driver()
    with driver_lock:
        drv.get(url)

        # 等到排行表頭真的出現
        WebDriverWait(drv, 10).until(
            lambda d: "排名 代碼 股票" in d.find_element(By.TAG_NAME, "body").text
        )

        body_text = drv.find_element(By.TAG_NAME, "body").text
        return body_text


# =========================
# 排行解析
# =========================
def parse_ranking_text(text: str, top_n: int = 10):
    lines = [line.strip() for line in text.split("\n") if line.strip()]
    results = []

    # 格式範例：
    # 1 2464 盟立 86.90 ▲7.90 10 ▲10 7.09 86.90 81.30 19,312 16.64 9.36
    row_pattern = re.compile(
        r"^(\d+)\s+"
        r"(\d{4,6}[A-Z\-\*]*)\s+"
        r"(\S+)\s+"
        r"([\d\.]+)\s+"
        r"([▲▼][\-]?\d+(?:\.\d+)?)\s+"
        r"([\-]?\d+(?:\.\d+)?)\s+"
        r"([▲▼][\-]?\d+(?:\.\d+)?)\s+"
        r"([\d\.]+)\s+"
        r"([\d\.]+)\s+"
        r"([\d\.]+)\s+"
        r"([\d,]+)\s+"
        r"([\d\.]+)"
    )

    for line in lines:
        m = row_pattern.match(line)
        if not m:
            continue

        results.append(
            {
                "rank": m.group(1),
                "code": m.group(2),
                "name": m.group(3),
                "price": m.group(4),
                "change": m.group(5),
                "change_percent": m.group(6),
                "week_change_percent": m.group(7),
                "amplitude": m.group(8),
                "high": m.group(9),
                "low": m.group(10),
                "volume": m.group(11),
                "value": m.group(12),
            }
        )

        if len(results) >= top_n:
            break

    return results


def get_cached_result(key: str, fetch_func):
    now = time.time()
    if key in cache:
        data, ts = cache[key]
        if now - ts < CACHE_EXPIRE_SECONDS:
            return data

    data = fetch_func()
    cache[key] = (data, now)
    return data


def get_top_gainers(top_n=10):
    def _fetch():
        text = fetch_page_text(URLS["gainer"])
        return parse_ranking_text(text, top_n)

    return get_cached_result(f"gainer_{top_n}", _fetch)


def get_top_losers(top_n=10):
    def _fetch():
        text = fetch_page_text(URLS["loser"])
        return parse_ranking_text(text, top_n)

    return get_cached_result(f"loser_{top_n}", _fetch)


def get_hot_stocks(top_n=10):
    def _fetch():
        text = fetch_page_text(URLS["volume"])
        return parse_ranking_text(text, top_n)

    return get_cached_result(f"volume_{top_n}", _fetch)


def format_ranking_message(title: str, stocks: list) -> str:
    if not stocks:
        return f"{title}\n抓不到資料"

    lines = [title]
    for s in stocks:
        lines.append(
            f"{s['rank']}. {s['name']}({s['code']}) "
            f"價:{s['price']} "
            f"漲跌:{s['change']} "
            f"漲跌幅:{s['change_percent']}% "
            f"量:{s['volume']}"
        )
    return "\n".join(lines)


# =========================
# LINE 回覆
# =========================
def reply_text(reply_token: str, text: str):
    with ApiClient(configuration) as api_client:
        line_bot_api = MessagingApi(api_client)
        line_bot_api.reply_message(
            ReplyMessageRequest(
                reply_token=reply_token,
                messages=[TextMessage(text=text)]
            )
        )


@app.route("/callback", methods=["POST"])
def callback():
    signature = request.headers.get("X-Line-Signature", "")
    body = request.get_data(as_text=True)

    try:
        handler.handle(body, signature)
    except InvalidSignatureError:
        abort(400)
    except Exception as e:
        print("Webhook error:", e)
        abort(500)

    return "OK"


@handler.add(MessageEvent, message=TextMessageContent)
def handle_message(event):
    user_msg = event.message.text.strip()

    try:
        if user_msg == "漲幅排行":
            stocks = get_top_gainers(10)
            reply_msg = format_ranking_message("今日漲幅前10名", stocks)

        elif user_msg == "跌幅排行":
            stocks = get_top_losers(10)
            reply_msg = format_ranking_message("今日跌幅前10名", stocks)

        elif user_msg == "熱門股":
            stocks = get_hot_stocks(10)
            reply_msg = format_ranking_message("今日熱門股(成交量前10)", stocks)

        elif user_msg == "功能":
            reply_msg = (
                "可用指令：\n"
                "1. 漲幅排行\n"
                "2. 跌幅排行\n"
                "3. 熱門股"
            )

        else:
            reply_msg = (
                "請輸入以下指令：\n"
                "1. 漲幅排行\n"
                "2. 跌幅排行\n"
                "3. 熱門股\n"
                "4. 功能"
            )

        reply_text(event.reply_token, reply_msg)

    except Exception as e:
        print("handle_message error:", e)
        reply_text(event.reply_token, "系統忙碌中，請稍後再試。")


@app.route("/", methods=["GET"])
def home():
    return "LINE Bot is running."


if __name__ == "__main__":
    # 本機測試用
    app.run(host="0.0.0.0", port=5000, debug=True)
