"""UI check 用的假伺服器：依百煉的 WebSocket 協議回辨識結果，依 OpenAI 相容格式回整理結果。
模型名稱決定行為，見 KeyboardHarness.engineTests。"""
import asyncio
import json

from aiohttp import web

HEAD = "明天下午三點"
drops = 0
hangs = 0


async def asr(request):
    global drops, hangs
    ws = web.WebSocketResponse()
    await ws.prepare(request)
    model, started, received = "", False, 0

    async def event(name, output=None, **header):
        await ws.send_json({"header": {"event": name, **header}, "payload": {"output": output or {}}})

    async def text(value, end=False):
        await event("result-generated", {"sentence": {"text": value, "sentence_end": end}})

    async for msg in ws:
        if msg.type == web.WSMsgType.BINARY:
            if not started:
                await event("task-failed", error_message="audio before task-started")
                break
            if received == 0 and model not in ("count", "late", "hang"):
                await text(HEAD)
            received += len(msg.data)
            continue
        data = json.loads(msg.data)
        action = data["header"]["action"]
        print(action, model, received, flush=True)
        if action == "run-task":
            model = data["payload"]["model"]
            if model == "hang" and hangs == 0:
                hangs += 1
                continue
            await asyncio.sleep(6 if model == "late" else 0.2)  # 逼客戶端先緩衝
            started = True
            await event("task-started")
        elif action == "finish-task":
            if model == "drop" and drops == 0:
                drops += 1
                await ws.close()
                break
            if model in ("tail", "nofinal"):
                await asyncio.sleep(0.5)
                await text(HEAD + "開會")
                if model == "nofinal":
                    continue
                await asyncio.sleep(1.0)
            final = {"count": f"收到{received}", "drop": "重送成功", "hang": "重送成功"}.get(model, HEAD + "開會記得帶電腦")
            await text(final, end=True)
            await event("task-finished")
    return ws


async def chat(request):
    body = await request.json()
    model = body["model"]
    transcript = body["messages"][-1]["content"].split("【逐字稿】\n")[-1]
    await asyncio.sleep(3 if model == "slow" else 0.6)
    answer = "整理：" + transcript + ("（慢）" if model == "slow" else "")
    reason = "stop"
    if model == "length":
        answer, reason = answer[:6], "length"
    print("chat", model, transcript, reason, flush=True)
    response = web.StreamResponse(headers={"Content-Type": "text/event-stream"})
    await response.prepare(request)
    for choice in ({"delta": {"content": answer}, "finish_reason": None}, {"delta": {}, "finish_reason": reason}):
        await response.write(f"data: {json.dumps({'choices': [choice]})}\n\n".encode())
    await response.write(b"data: [DONE]\n\n")
    return response


app = web.Application()
app.add_routes([web.get("/asr", asr), web.post("/v1/chat/completions", chat)])
web.run_app(app, host="127.0.0.1", port=8765, print=None)
