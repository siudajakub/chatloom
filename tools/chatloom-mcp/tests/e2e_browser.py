#!/usr/bin/env python3
"""End to end with a real browser and the official MCP client. Synthetic data only.

Needs ``pip install mcp playwright cryptography`` and a Chromium build:
``CHROMIUM=/path/to/chrome e2e_browser.py [screenshot folder]``.

A virtual authenticator stands in for the phone's passkey. The official SDK
does discovery, registration, PKCE, the token exchange and both MCP revisions.
"""
import asyncio
import json
import os
import re
import socket
import sys

from mcp import Client, types
from mcp.client.oauth import BrowserAuth
from playwright.async_api import async_playwright
from remote_support import Service

SHOTS = sys.argv[1] if len(sys.argv) > 1 else None
WA = "!wa1:beeper.local"


def check(name, ok):
    print(("ok   " if ok else "FAIL ") + name, flush=True)
    if not ok:
        raise SystemExit(1)


def data(result):
    return json.loads(result.content[0].text)


async def shot(page, name):
    if not SHOTS:
        return
    for scheme, width in (("dark", 390), ("light", 1100)):
        await page.emulate_media(color_scheme=scheme)
        await page.set_viewport_size({"width": width, "height": 844})
        await page.screenshot(path=os.path.join(SHOTS, f"{name}-{scheme}-{width}.png"), full_page=True)


async def main(services):
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        port = s.getsockname()[1]
    origin = f"http://localhost:{port}"
    service = Service(public_url=origin, rp_id="localhost", address=("127.0.0.1", port))
    services.append(service)
    async with async_playwright() as p:
        browser = await p.chromium.launch(executable_path=os.environ.get("CHROMIUM"))
        context = await browser.new_context()
        context.set_default_timeout(90_000)  # a busy machine is slow, not broken
        page = await context.new_page()
        problems = []
        page.on("console", lambda m: problems.append(m.text) if m.type == "error" else None)
        page.on("pageerror", lambda e: problems.append(str(e)))
        cdp = await context.new_cdp_session(page)
        await cdp.send("WebAuthn.enable")
        await cdp.send("WebAuthn.addVirtualAuthenticator", {"options": {
            "protocol": "ctap2", "transport": "internal", "hasResidentKey": True, "hasUserVerification": True,
            "isUserVerified": True, "automaticPresenceSimulation": True}})

        link = service.store.put_once("enrolments", 900)
        await page.goto(f"{origin}/enrol#{link}")
        check("the secret leaves the address bar", link not in page.url)
        await shot(page, "enrol")
        await page.click("#enrol")
        await page.get_by_text("Passkey added").wait_for()
        check("passkey added", len(service.store.all("SELECT * FROM passkeys")) == 1)
        service.trust()
        await page.goto(origin)
        if await page.locator("#login").count():
            await page.click("#login")
        await page.locator("#connect").wait_for()
        await shot(page, "connect")
        check("connecting is off until the owner turns it on", service.store.window() is None)
        await page.click("#connect")
        await page.get_by_text("Waiting for one agent").wait_for()

        async def open_url(url):
            async def drive():
                await page.goto(url)
                if await page.locator("#login").count():
                    await shot(page, "login")
                    await page.click("#login")
                await page.locator("#allow").wait_for()
                await page.click("#allow")  # no network chosen yet
                await page.get_by_text("Choose at least one network").wait_for()
                await page.click("#all")
                await page.check("input[value='chats.write']")
                await page.check("input[value='chats.manage']")
                await shot(page, "consent")
                await page.click("#allow")
                await page.wait_for_url(re.compile(r"^http://(127\.0\.0\.1|localhost):(?!%d)" % port))
            open_url.task = asyncio.create_task(drive())

        asked = []

        async def approve(context_, params):
            asked.append(params)
            await page.goto(params.url)
            await page.locator("#approve").wait_for()
            await shot(page, "approve")
            await page.click("#approve")
            await page.get_by_text("Sent.", exact=True).wait_for()
            await shot(page, "approved")
            return types.ElicitResult(action="accept")

        auth = BrowserAuth("Test agent", open_url=open_url)
        url = f"{origin}/mcp"
        async with Client(url, auth=auth, elicitation_callback=approve) as client:
            await open_url.task
            names = [t.name for t in (await client.list_tools()).tools]
            check("connecting is off again", service.store.window() is None)
            check("modern: tools listed", "chatloom_inbox" in names and "send_message" in names)
            inbox = data(await client.call_tool("chatloom_inbox", {}))
            check("modern: ChatLoom inbox", inbox["conversations"][0]["name"] == "Ania")
            sent = data(await client.call_tool("send_message", {"chat_id": WA, "text": "Będę o 18. 🙂",
                                                                "reply_to_message_id": "m1"}))
            check("modern: approved in the browser and sent once",
                  sent["state"] == "sent" and len(asked) == 1 and len(service.beeper.state["sent"]) == 1)
        async with Client(url, auth=auth, mode="legacy") as client:
            check("legacy: tools listed", len((await client.list_tools()).tools) == len(names))
            out = data(await client.call_tool("send_message", {"chat_id": WA, "text": "Drugi raz"}))
            check("legacy: gets a link instead", out["state"] == "pending" and out["approve_at"].startswith(origin))
            await page.goto(out["approve_at"])
            await page.click("#reject")
            await page.get_by_text("Rejected").wait_for()
            out = data(await client.call_tool("approval_status", {"approval_id": out["approval_id"]}))
            check("legacy: rejection reported", out["state"] == "rejected")
            await client.call_tool("react", {"chat_id": WA, "message_id": "m1", "emoji": "👍"})
        await page.goto(origin)
        await shot(page, "dashboard")
        await page.click("button[data-revoke]")
        await page.get_by_text("No agents are connected.").wait_for()
        check("disconnected from the page", not service.store.all("SELECT * FROM grants WHERE revoked IS NULL"))
        check("exactly one message left the server", len(service.beeper.state["sent"]) == 1)
        check("no browser errors", not problems or print(problems))
        await browser.close()


running = []
try:
    asyncio.run(asyncio.wait_for(main(running), 400))
finally:
    for item in running:
        item.close()
