#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
dsh-im iMessage「自聊」修复补丁 —— 允许机器人读取自聊会话里「自己发出」的消息。

背景：插件原生只读 is_from_me=0（别人发来的），并假设「自聊会被 Apple 以入站副本回投」。
实测（2026-10-16）该假设在先生的设备组合下不成立：自聊发出的行永远是 is_from_me=1，
因此机器人永远收不到。本补丁在**明确配置的自聊会话白名单**内额外接受 is_from_me=1 的行，
并排除机器人自己的回复（文本以 🤖 开头的行），其它会话行为完全不变（fail-closed）。

配置：~/.dsh/integrations/dsh-imessage/self-chat.json  {"chats": ["any;-;+8619982340341"]}
      文件不存在 / 内容非法 ⇒ 行为与原生完全一致（补丁静默失效），可随时用删文件回滚。
生效：需重启 DSH 宿主（插件模块在宿主启动时载入）。插件升级会覆盖 lib/index.js ⇒ 重跑本脚本。

用法：python3 apply.py [--check]     --check 只检查是否已打补丁/目标是否存在
"""
import json
import os
import shutil
import subprocess
import sys
import time

HOME = os.path.expanduser('~')
PLUGIN = f'{HOME}/.dsh/profiles/web/node_modules/@xmanrui/dsh-im'
LIB = f'{PLUGIN}/lib/index.js'
SRC_API = f'{PLUGIN}/src/channels/imessage/imessage-api.mjs'
SRC_RT = f'{PLUGIN}/src/channels/imessage/runtime.mjs'
CONFIG = f'{HOME}/.dsh/integrations/dsh-imessage/self-chat.json'
CONFIG_VALUE = {'chats': ['any;-;+8619982340341'],
                'note': 'iMessage 自聊会话白名单：仅这些会话里「自己发出」的消息会被机器人处理（首条为 341 自聊）。'}

MARK_LIB = 'selfChats:M=[]'
MARK_API = 'selfChats = [] } = {}) {'
MARK_RT = 'readSelfChats()'

# ---------------- lib/index.js（宿主实际加载的产物） ----------------
LIB_EDITS = [
    ('listMessages 签名/自聊过滤片段',
     'async listMessages({after:A=0,limit:o=50,chatGuid:a}={}){let e=Number.isSafeInteger(A)&&A>=0?A:0,'
     'i=Math.max(1,Math.min(100,Number(o)||50)),t=a?` AND c.guid = ${kit(REe(a))}`:""',
     'async listMessages({after:A=0,limit:o=50,chatGuid:a,selfChats:M=[]}={}){let e=Number.isSafeInteger(A)&&A>=0?A:0,'
     'i=Math.max(1,Math.min(100,Number(o)||50)),t=a?` AND c.guid = ${kit(REe(a))}`:"",'
     'V=(()=>{let L=(Array.isArray(M)?M:[]).map(x=>kit(String(x).trim())).filter(Boolean);'
     "return L.length?` OR (m.is_from_me = 1 AND m.text NOT LIKE '🤖%' AND "
     '(c.guid IN (${L.join(",")}) OR h.id IN (${L.join(",")})))`:""})()'),
    ('listMessages SQL 条件',
     'WHERE m.ROWID > ${e} AND m.is_from_me = 0',
     'WHERE m.ROWID > ${e} AND (m.is_from_me = 0${V})'),
    ('normalizeIMessage 签名',
     'function LEe(n,{botId:A}={}){',
     'function LEe(n,{botId:A,selfChats:S=[]}={}){'),
    ('normalizeIMessage 自聊放行',
     'e.startsWith(IJ)||n.isFromMe===1||n.isFromMe===!0||A&&i===A?null:',
     'e.startsWith(IJ)||((n.isFromMe===1||n.isFromMe===!0)&&!((S||[]).includes(a)&&!e.startsWith("🤖")))||A&&i===A?null:'),
    ('runtime 轮询：读配置 + 传参',
     'let A=await this.#n.listMessages({after:this.#r.cursor()??0,limit:100}),'
     'o=Array.isArray(A)?A:A?.messages??A?.data??[];for(let a of o){let e=LEe(a,{botId:this.#e.platformId});',
     'let SC=(()=>{try{let j=JSON.parse(require("node:fs").readFileSync('
     '(process.env.HOME||"")+"/.dsh/integrations/dsh-imessage/self-chat.json","utf8"));'
     'return Array.isArray(j?.chats)?j.chats.map(v=>String(v).trim()).filter(Boolean):[]}catch{return[]}})(),'
     'A=await this.#n.listMessages({after:this.#r.cursor()??0,limit:100,selfChats:SC}),'
     'o=Array.isArray(A)?A:A?.messages??A?.data??[];'
     'for(let a of o){let e=LEe(a,{botId:this.#e.platformId,selfChats:SC});'),
]

# ---------------- src（可读源码，保持与 lib 语义一致，便于审计/重建） ----------------
SRC_API_EDITS = [
    ('api 签名',
     'async listMessages({ after = 0, limit = 50, chatGuid } = {}) {',
     'async listMessages({ after = 0, limit = 50, chatGuid, selfChats = [] } = {}) {'),
    ('api 自聊过滤片段',
     "    const chatFilter = chatGuid ? ` AND c.guid = ${sqlString(normalizeChatGuid(chatGuid))}` : '';",
     "    const chatFilter = chatGuid ? ` AND c.guid = ${sqlString(normalizeChatGuid(chatGuid))}` : '';\n"
     '    const selfChatGuids = (Array.isArray(selfChats) ? selfChats : [])\n'
     '      .map((v) => sqlString(String(v).trim())).filter(Boolean);\n'
     '    const selfChatFilter = selfChatGuids.length\n'
     "      ? ` OR (m.is_from_me = 1 AND m.text NOT LIKE '🤖%' AND (c.guid IN (${selfChatGuids.join(', ')})"
     " OR h.id IN (${selfChatGuids.join(', ')})))`\n"
     "      : '';"),
    ('api SQL 条件',
     '      WHERE m.ROWID > ${cursor} AND m.is_from_me = 0',
     '      WHERE m.ROWID > ${cursor} AND (m.is_from_me = 0${selfChatFilter})'),
    ('normalize 签名',
     'export function normalizeIMessage(value, { botId } = {}) {',
     'export function normalizeIMessage(value, { botId, selfChats = [] } = {}) {'),
    ('normalize 自聊放行',
     '  if (value.isFromMe === 1 || value.isFromMe === true) return null;',
     "  const outgoingSelfChat = (value.isFromMe === 1 || value.isFromMe === true)\n"
     '    && (Array.isArray(selfChats) ? selfChats : []).includes(chatGuid)\n'
     "    && !text.startsWith('🤖');\n"
     '  if (!outgoingSelfChat && (value.isFromMe === 1 || value.isFromMe === true)) return null;'),
]

SRC_RT_EDITS = [
    ('rt 导入 fs',
     "import { createConnectionDiagnostics, atConnectionStage } from '../shared/connection-error.mjs';",
     "import { readFileSync } from 'node:fs';\n"
     "import { createConnectionDiagnostics, atConnectionStage } from '../shared/connection-error.mjs';"),
    ('rt 自聊配置读取',
     'const DEFAULT_POLL_INTERVAL_MS = 2_000;',
     'const DEFAULT_POLL_INTERVAL_MS = 2_000;\n'
     '// 自聊会话白名单（缺省无配置 ⇒ 与原生行为一致，fail-closed）。\n'
     "const SELF_CHAT_CONFIG = `${process.env.HOME ?? ''}/.dsh/integrations/dsh-imessage/self-chat.json`;\n"
     'function readSelfChats() {\n'
     '  try {\n'
     "    const parsed = JSON.parse(readFileSync(SELF_CHAT_CONFIG, 'utf8'));\n"
     '    return Array.isArray(parsed?.chats)\n'
     "      ? parsed.chats.map((v) => String(v).trim()).filter(Boolean) : [];\n"
     '  } catch { return []; }\n'
     '}'),
    ('rt 轮询传参',
     '      const rows = await this.#api.listMessages({ after: this.#state.cursor() ?? 0, limit: 100 });',
     '      const selfChats = readSelfChats();\n'
     '      const rows = await this.#api.listMessages({ after: this.#state.cursor() ?? 0, limit: 100, selfChats });'),
    ('rt normalize 传参',
     '        const message = normalizeIMessage(raw, { botId: this.#config.platformId });',
     '        const message = normalizeIMessage(raw, { botId: this.#config.platformId, selfChats });'),
]


def read(path):
    with open(path, encoding='utf-8') as handle:
        return handle.read()


def write(path, text):
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(text)


def backup(path):
    stamp = time.strftime('%Y%m%d-%H%M%S')
    target = f'{path}.bak-{stamp}'
    shutil.copy2(path, target)
    return target


def apply_edits(path, edits, mark):
    text = read(path)
    if mark in text:
        print(f'  = 已打过补丁，跳过：{path}')
        return False, []
    missing = [label for label, old, _ in edits if text.count(old) != 1]
    if missing:
        raise SystemExit(f'  ✗ 目标串不唯一/缺失（{path}）：{missing}')
    bak = backup(path)
    for label, old, new in edits:
        text = text.replace(old, new, 1)
    write(path, text)
    print(f'  ✓ {path}\n      备份 {bak}')
    return True, [label for label, _, _ in edits]


def syntax_check():
    tmp = '/tmp/dshapi/_im_selfchat_check.mjs'
    shutil.copy2(LIB, tmp)
    result = subprocess.run(['/opt/homebrew/bin/node', '--check', tmp],
                            capture_output=True, text=True)
    if result.returncode != 0:
        raise SystemExit(f'  ✗ lib/index.js 语法检查失败：\n{result.stderr}')
    print('  ✓ node --check lib/index.js 通过')


def write_config():
    os.makedirs(os.path.dirname(CONFIG), exist_ok=True)
    existed = os.path.exists(CONFIG)
    old = read(CONFIG) if existed else None
    if existed and json.loads(old) == CONFIG_VALUE:
        print(f'  = 配置已存在且一致：{CONFIG}')
        return
    if existed:
        print(f'  ! 配置已存在且不同，未覆盖：{CONFIG}\n    现值 {old.strip()}')
        return
    write(CONFIG, json.dumps(CONFIG_VALUE, ensure_ascii=False, indent=2) + '\n')
    os.chmod(CONFIG, 0o600)
    print(f'  ✓ 写入配置 {CONFIG}')


def main():
    check_only = '--check' in sys.argv
    print('dsh-im iMessage 自聊补丁')
    if check_only:
        print(f'  lib 已打补丁: {MARK_LIB in read(LIB)}')
        print(f'  src/api 已打补丁: {MARK_API in read(SRC_API)}')
        print(f'  src/runtime 已打补丁: {MARK_RT in read(SRC_RT)}')
        print(f'  配置存在: {os.path.exists(CONFIG)}')
        return
    if not os.path.exists(LIB):
        raise SystemExit(f'  ✗ 找不到插件：{LIB}')
    print('· lib/index.js（宿主实际加载）')
    apply_edits(LIB, LIB_EDITS, MARK_LIB)
    syntax_check()
    print('· src/channels/imessage/imessage-api.mjs')
    apply_edits(SRC_API, SRC_API_EDITS, MARK_API)
    print('· src/channels/imessage/runtime.mjs')
    apply_edits(SRC_RT, SRC_RT_EDITS, MARK_RT)
    print('· 配置')
    write_config()
    print('\n完成。需重启 DSH 宿主后生效。')


if __name__ == '__main__':
    main()
