#!/usr/bin/env python3
"""Сверка: что приложение считает отправленным и что реально лежит на тестовом сервере."""
import json, os, sys

app = json.load(open(sys.argv[1], encoding="utf-8"))
root = sys.argv[2]
vhod = os.path.join(root, "vhod")
events = [json.loads(l) for l in open(os.path.join(root, "_server_log.jsonl"), encoding="utf-8")]
files = sorted(f for f in os.listdir(vhod))
ok = True
rows = []

def check(cond, text):
    global ok
    rows.append(("✅" if cond else "❌") + " " + text)
    if not cond: ok = False

check(not any(f.endswith(".part") for f in files), "на сервере нет недокачанных файлов (.part)")
check(len(files) == len(app["jobs"]), f"файлов на сервере {len(files)} = файлов в списке приложения {len(app['jobs'])} (дублей нет)")
total = 0
for j in app["jobs"]:
    name = j["name"]
    title = name.split("__")[1]
    path = os.path.join(vhod, name)
    exists = os.path.isfile(path)
    check(j["state"] == "done", f"«{name}»: состояние в приложении — {j['state']} ({j['note']})")
    if exists:
        size = os.path.getsize(path)
        total += size
        check(size == j["size"], f"«{name}»: размер на сервере {size} = размеру на телефоне {j['size']}")
        put = [e for e in events if e.get("name") == name and e.get("sha256")]
        check(bool(put) and put[-1]["sha256"] == app["shas"][title], f"«{name}»: содержимое совпало побайтно (sha256)")
    else:
        check(False, f"«{name}»: файла нет на сервере")

def codes(sub):
    return [e["code"] for e in events if e.get("ev") == "put" and sub in e.get("name", "")]

check("dropped-mid" in codes("drop-mid") and 201 in codes("drop-mid"),
      f"обрыв посреди отправки: попытки сервера {codes('drop-mid')} → файл дошёл, дубля нет")
check("stored-dropped" in codes("drop-after") and 412 in codes("drop-after"),
      f"обрыв до ответа сервера: попытки {codes('drop-after')} → повтор получил 412, приложение сверило размер и приняло файл")
main = [j for j in app["jobs"] if "Тест отправки" in j["name"]]
check(len(main) == 2 and all(j["state"] == "done" for j in main) and 412 not in codes("Тест отправки"),
      "одно и то же видео, отправленное дважды, ушло под разными именами без ошибки 412")

mb = total / 1048576
print(f"# Самопроверка отправки (симулятор iPhone + тестовый сервер на том же компьютере)\n")
print(f"Передано всего: {mb:.0f} МБ за {app['seconds']:.0f} с (≈ {mb / max(app['seconds'], 1):.1f} МБ/с)\n")
print("\n".join("- " + r for r in rows))
print("\nИтог:", "ВСЁ ПРОШЛО" if ok else "ЕСТЬ ОШИБКИ")
sys.exit(0 if ok else 1)
