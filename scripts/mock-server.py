"""UI check 用的假伺服器：依百煉的 WebSocket 協議回辨識結果，依 OpenAI 相容格式回整理結果。
模型名稱 # 後面的字決定行為，見 KeyboardHarness.engineTests；沒有 # 的是退回用的舊模型。"""
import asyncio
import json

from aiohttp import web

HEAD = "明天下午三點"
drops = 0
hangs = 0
cuts = 0
nofinals = 0


async def asr(request):
    global drops, hangs, cuts, nofinals
    ws = web.WebSocketResponse()
    await ws.prepare(request)
    model, started, received, live, summary = "", False, 0, False, ""

    async def event(name, output=None, **header):
        await ws.send_json({"header": {"event": name, **header}, "payload": {"output": output or {}}})

    async def text(value, end=False):
        await event("result-generated", {"sentence": {"text": value, "sentence_end": end}})

    async for msg in ws:
        if msg.type == web.WSMsgType.BINARY:
            if not started:
                await event("task-failed", error_message="audio before task-started")
                break
            if model == "pause" and received == 0:
                await text("第一句，", end=True)
            elif received == 0 and live and model not in ("count", "late", "hang", "params"):
                await text(HEAD)
            received += len(msg.data)
            if model == "cut" and cuts == 0 and received > 64000:
                cuts += 1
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
            summary = f'{payload["parameters"].get("vad_model")}|{live}|{context}'
            if model == "reject":
                await event("task-failed", error_message="Model not exist.")
                break
            if model == "down":
                await ws.close()
                break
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
                    nofinals += 1
                    if nofinals % 2:  # 每兩次連線有一次等不到正式結果
                        continue
                await asyncio.sleep(1.0)
            if model == "pause":
                await asyncio.sleep(6)
                await text("第二句", end=True)
                await event("task-finished")
                continue
            final = {"count": f"收到{received}", "params": summary, "cut": f"補送{received}|{summary}",
                     "fallback": f"退回{name[-9:]}{received}|{summary}", "drop": "重送成功", "hang": "重送成功"}.get(model, HEAD + "開會記得帶電腦")
            await text(final, end=True)
            await event("task-finished")
    return ws


async def chat(request):
    body = await request.json()
    model = body["model"]
    content = body["messages"][-1]["content"]
    transcript = content.split("【逐字稿】\n")[-1]
    await asyncio.sleep(3 if model == "slow" else 0.6)
    answer = "整理：" + transcript + ("（慢）" if model == "slow" else "")
    reason = "stop"
    if model == "repeat":
        answer = content.split("上下文，僅供理解語意與專有名詞，不要輸出】…")[1].split("【游標在此】")[0] + transcript
    if model == "context":
        answer = "有前文" if "【游標在此】" in content else "沒有前文"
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
