import asyncio
import json
import os
import re
from datetime import datetime
from pathlib import Path

from dotenv import load_dotenv
from telethon import TelegramClient, events

load_dotenv()
API_ID = int(os.environ["TELEGRAM_API_ID"])
API_HASH = os.environ["TELEGRAM_API_HASH"]
PHONE = os.environ.get("TELEGRAM_PHONE")
SESSION = os.environ.get("TELEGRAM_SESSION_NAME", "tg_bridge_session")
CHATS = json.loads(os.environ.get("WATCH_CHATS_JSON", '["me"]'))
OUT_DIR = Path(os.environ["MT5_FILES_DIR"])
OUT_FILE = OUT_DIR / "eastsignal_signal.txt"

NUM = r"(\d+(?:\.\d+)?)"
RE_MAIN = re.compile(r"\b(BUY|SELL)\s+([A-Z]{3,10})\s+" + NUM, re.I)
RE_TP = re.compile(r"\bTP\s*([123])\s*:?\s*" + NUM, re.I)
RE_SL = re.compile(r"\bSL\s*:?\s*" + NUM, re.I)

client = TelegramClient(SESSION, API_ID, API_HASH)


def parse(text):
    m = RE_MAIN.search(text)
    if not m:
        return None
    side, symbol, entry = m.group(1).upper(), m.group(2).upper(), float(m.group(3))
    tps = {int(n): float(v) for n, v in RE_TP.findall(text)}
    sl_m = RE_SL.search(text)
    if len(tps) < 3 or not sl_m:
        return None
    tp1, tp2, tp3, sl = tps[1], tps[2], tps[3], float(sl_m.group(1))
    if side == "SELL":
        ok = sl > entry > tp1 > tp2 > tp3
    else:
        ok = sl < entry < tp1 < tp2 < tp3
    if not ok:
        print("REJECTED (levels do not make sense):", side, symbol, entry, tp1, tp2, tp3, sl)
        return None
    return side, symbol, entry, tp1, tp2, tp3, sl


def write_signal(msg_id, sig):
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    line = "{};{};{};{};{};{};{};{}".format(msg_id, *sig)
    tmp = OUT_FILE.with_suffix(".tmp")
    tmp.write_text(line, encoding="ascii")
    os.replace(tmp, OUT_FILE)
    return line


async def on_message(event):
    text = event.raw_text or ""
    sig = parse(text)
    stamp = datetime.now().strftime("%H:%M:%S")
    if not sig:
        print(stamp, "ignored message:", text[:60].replace("\n", " "))
        return
    line = write_signal(event.id, sig)
    print(stamp, "SIGNAL SENT TO EA:", line)


async def resolve_chats():
    me = await client.get_me()
    dialogs = [d async for d in client.iter_dialogs()]
    ids = []
    for name in CHATS:
        if name.strip().lower() == "me":
            ids.append(me.id)
            print("watching: Saved Messages")
            continue
        hit = [d for d in dialogs if (d.name or "").strip().lower() == name.strip().lower()]
        if hit:
            ids.append(hit[0].id)
            print("watching:", hit[0].name)
        else:
            print("NOT FOUND in your Telegram:", name)
    return ids


async def main():
    await client.start(phone=PHONE)
    ids = await resolve_chats()
    if not ids:
        print("Nothing to watch. Fix WATCH_CHATS_JSON in .env")
        return
    client.add_event_handler(on_message, events.NewMessage(chats=ids))
    print("Bridge running. Press Ctrl+C to stop.")
    await client.run_until_disconnected()


if __name__ == "__main__":
    asyncio.run(main())