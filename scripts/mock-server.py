"""UI check 用的假伺服器：依百煉的 WebSocket 協議回辨識結果，依 OpenAI 相容格式回整理結果。
模型名稱 # 後面的字決定行為，見 KeyboardHarness.engineTests；沒有 # 的是退回用的舊模型。"""
import asyncio
import json

from aiohttp import web

HEAD = "週五傍晚六點"
PRAISE = "赞赞，点赞，赞助"  # 服務回傳的是簡體
drops = 0
hangs = 0
cuts = set()
total = 0  # 全部連線收到的聲音位元組，用來確認停止後真的沒有再送
nofinals = 0
said = {}  # 照稿講的模型各連了幾次


def script(model):
    """「say:編號:第一條連線/第二條連線」。每條是「字@收到幾秒聲音時送出|…|=結束時的正式結果」，
    字後面的 $ 是這句講完（停頓），! 是斷線。回傳這條連線的（即時文字, 正式結果）。"""
    said[model] = said.get(model, -1) + 1
    lines = model.split(":", 2)[2].split("/")
    items = lines[said[model]].split("|") if said[model] < len(lines) else []
    steps = [(float(at), text) for text, _, at in (i.rpartition("@") for i in items if not i.startswith("="))]
    return steps, next((i[1:] for i in items if i.startswith("=")), None)


async def asr(request):
    global drops, hangs, nofinals, total
    ws = web.WebSocketResponse()
    await ws.prepare(request)
    model, started, received, live, summary = "", False, 0, False, ""
    steps, final, now = [], None, ""

    async def event(name, output=None, usage=None, **header):
        payload = {"output": output or {}} | ({"usage": usage} if usage else {})
        await ws.send_json({"header": {"event": name, **header}, "payload": payload})

    async def text(value, end=False, usage=None):
        await event("result-generated", {"sentence": {"text": value, "sentence_end": end}}, usage)

    async for msg in ws:
        if msg.type == web.WSMsgType.BINARY:
            if not started:
                await event("task-failed", error_message="audio before task-started")
                break
            if model.startswith("say:"):
                received += len(msg.data)
                total += len(msg.data)
                while steps and received >= steps[0][0] * 32000:
                    now = steps.pop(0)[1]
                    if now == "!":
                        await ws.close()
                        break
                    await text(now.rstrip("$"), end=now.endswith("$"))
                    now = "" if now.endswith("$") else now
                continue
            if model == "pause" and received == 0:
                await text("第一句，", end=True)
            elif received == 0 and live and model not in ("count", "praise", "praise-slow", "praise-drop", "words", "late", "hang", "params", "quiet", "mute"):
                await text(HEAD)
            received += len(msg.data)
            total += len(msg.data)
            if model.startswith("praise"):
                await text(PRAISE)
            if model == "talk":
                await text("說" * (received // 16000 + 1))  # 每半秒一個新的字
            if model.startswith("cut") and model not in cuts and received > 64000:
                cuts.add(model)
                await ws.close()
                break
            continue
        data = json.loads(msg.data)
        action = data["header"]["action"]
        print(action, model, received, flush=True)
        if action == "run-task":
            payload = data["payload"]
            name, _, model = payload["model"].partition("#")
            model = model or "fallback"
            live = payload["parameters"].get("intermediate_result_enabled", False)
            context = "".join(c["text"] for m in payload["input"].get("context", []) for c in m["content"])
            words = payload["parameters"].get("vocabulary", {})
            summary = f'{payload["parameters"].get("vad_model")}|{live}|{context}'
            if model.startswith("say:"):
                steps, final = script(model)
            if model == "reject":
                await event("task-failed", error_message="Model not exist.")
                break
            if model in ("down", "dead"):
                await ws.close()
                break
            if model == "hang" and hangs == 0:
                hangs += 1
                continue
            await asyncio.sleep(6 if model == "late" else 0.2)  # 逼客戶端先緩衝
            started = True
            await event("task-started")
        elif action == "finish-task" and model.startswith("say:"):
            await asyncio.sleep(0.3)
            if final == "!":
                await ws.close()
                break
            if final or now:
                await text(final or now, end=True)
            await event("task-finished")
        elif action == "finish-task":
            if model == "praise-slow":
                await asyncio.sleep(2)  # 逼客戶端先拿即時文字去整理
            if model == "praise-drop" and model not in cuts:
                cuts.add(model)
                await ws.close()
                break
            if model == "drop" and drops == 0:
                drops += 1
                await ws.close()
                break
            if model in ("tail", "nofinal"):
                await asyncio.sleep(0.5)
                await text(HEAD + "去接")
                if model == "nofinal":
                    nofinals += 1
                    if nofinals % 2:  # 每兩次連線有一次等不到正式結果
                        continue
                await asyncio.sleep(1.0)
            if model == "pause":
                await asyncio.sleep(6)
                await text("第二句", end=True)
                await event("task-finished")
                continue
            if model == "mute":
                continue  # 收下聲音，什麼都不回
            if model == "quiet":
                await event("task-finished")
                continue
            final = {"count": f"收到{received}", "params": summary, "cut": f"補送{received}|{summary}", "cut2": f"補送{received}", "cut3": f"補送{received}",
                     "fallback": f"退回{name[-9:]}{received}|{summary}", "drop": "重送成功", "hang": "重送成功",
                     "praise": PRAISE, "praise-slow": PRAISE, "praise-drop": PRAISE, "words": "|".join(f"{w}{n}" for w, n in sorted(words.items()))}.get(model, HEAD + "去接小孩再買牛奶")
            # 用量是這次任務的累計：中間先回一部分，結束時回全部。其他模型不回，讓客戶端估算
            counted = model == "fallback"
            await text(final, end=True, usage={"duration": 2, "input_tokens": 20, "output_tokens": 5} if counted else None)
            await event("task-finished", usage={"duration": 5, "input_tokens": 60, "output_tokens": 12} if counted else None)
    return ws


async def chat(request):
    body = await request.json()
    model = body["model"]
    content = body["messages"][-1]["content"]
    transcript = content.split("<逐字稿>\n")[1].split("\n</逐字稿>")[0]
    await asyncio.sleep(3 if model == "slow" else 0.6)
    answer = "整理：" + transcript + ("（慢）" if model == "slow" else "")
    reason = "stop"
    if model == "repeat":
        answer = content.split("<前文>")[1].split("</前文>")[0] + transcript
    if model == "context":
        answer = "有前文" if "<前文>" in content else "沒有前文"
    if model == "answer":
        answer = "我沒辦法查詢即時資料，建議你打開地圖看看路況再出發。"
    if model == "rules":
        answer = body["messages"][0]["content"]
    if model == "strip":  # 標點和換行都拿掉，看手動加的有沒有留住
        answer = "".join(c for c in transcript if c not in "，。？\n")
    if model == "length":
        answer, reason = answer[:6], "length"
    print("chat", model, transcript, reason, flush=True)
    response = web.StreamResponse(headers={"Content-Type": "text/event-stream"})
    await response.prepare(request)
    for choice in ({"delta": {"content": answer}, "finish_reason": None}, {"delta": {}, "finish_reason": reason}):
        await response.write(f"data: {json.dumps({'choices': [choice], 'usage': None})}\n\n".encode())
    if model == "qwen3.8-flash" and body.get("stream_options", {}).get("include_usage"):
        usage = {"prompt_tokens": 1000, "completion_tokens": 50, "prompt_tokens_details": {"cached_tokens": 200}}
        await response.write(f"data: {json.dumps({'choices': [], 'usage': usage})}\n\n".encode())
    await response.write(b"data: [DONE]\n\n")
    return response


async def received_total(request):
    return web.Response(text=str(total))


async def kill_keyboard(request):
    """模擬系統直接關掉鍵盤行程，沒有任何通知。"""
    process = await asyncio.create_subprocess_exec("pkill", "-9", "-x", "VoiceInputKeyboard")
    return web.Response(text=str(await process.wait()))


async def memory(request):
    """鍵盤和 WebKit 各行程實際佔用的記憶體（MB）。"""
    process = await asyncio.create_subprocess_exec("ps", "-axo", "rss=,comm=", stdout=asyncio.subprocess.PIPE)
    found = []
    for line in (await process.communicate())[0].decode().splitlines():
        rss, _, name = line.strip().partition(" ")
        name = name.strip().rsplit("/", 1)[-1]
        if name == "VoiceInputKeyboard" or "WebKit" in name:
            found.append(f"{name} {int(rss) // 1024}")
    return web.Response(text="、".join(found))


app = web.Application()
app.add_routes([web.get("/asr", asr), web.post("/v1/chat/completions", chat),
                web.get("/received", received_total), web.get("/kill-keyboard", kill_keyboard),
                web.get("/memory", memory)])
web.run_app(app, host="127.0.0.1", port=8765, print=None)
