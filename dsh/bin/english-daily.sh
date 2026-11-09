#!/bin/bash
# english-daily.sh — 每日英语复习流水线（先生 2026-10-12 令建立）
#
# 做什么（一条命令跑完五件事）：
#   ① 从 Easydict 读「单词收藏」（UserDefaults: com.izual.Easydict / EZConfiguration_kFavorites）
#      → 同步进 vocab/easydict-favorites.csv（复习状态机：active / reviewCount / nextDue）
#   ② 新词（查重后）追加进 vocab/global-vocab.tsv（唯一词表源），并刷新派生文件
#   ③ 消费 vocab/review-results.jsonl（Daily Deck.app 写回的作答）→ 推进三次接触法 D+1 / D+3 / D+10
#   ④ 算出「今天该复习的词」→ 写 vocab/review-today.json（喂 App）+ vocab/review-today.md（给人看）
#   ⑤ notify.sh 播报；带 --open 且确有待复习词时，打开 Daily Deck.app
#
# 用法：
#   english-daily.sh            # 只同步 + 出题单 + 播报
#   english-daily.sh --open     # 同上，且有待复习词时弹窗（launchd 21:40 用这个）
#   english-daily.sh --prepare  # 静默模式：只刷新题单、不播报不弹窗（Daily Deck.app 启动时自调）
#   english-daily.sh --audit    # 跑完流水线后做词表审计，结果写 vocab/AUDIT.md
#   english-daily.sh --dry      # 只读演练：不改任何文件，只打印将要做什么
#
# 环境覆盖：
#   ENGLISH_OPEN_APP=1   强制打开弹窗   SYNC_VOCAB=0  不写全局词表
#   ENGLISH_VOCAB_DIR=<dir>  换词表目录（默认 ~/env/learning/vocab）
#
# 词表铁律（见 vocab/README.md）：global-vocab.tsv 是唯一源、只追加不重复收录、编号递增；
# 派生文件（global-vocab.csv / -2col.tsv）一律由 python3 vocab/export.py 重新生成，不手改。
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/lib/notify.sh" ]; then . "$HERE/lib/notify.sh"; fi
COMPONENT="english-daily"
VA="${ENGLISH_VOCAB_DIR:-$HOME/env/learning/vocab}"
APP="${ENGLISH_APP:-$HOME/Applications/Daily Deck.app}"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
say() { [ "${QUIET:-0}" = "1" ] && return 0
        if declare -f notify >/dev/null 2>&1; then notify "$@" --component "$COMPONENT"; else log "notify: $*"; fi; }

OPEN="${ENGLISH_OPEN_APP:-0}"
QUIET=0        # 1 = 不播报（App 自调用 / 前台点开时不刷事件流）
DO_AUDIT=0
case "${1:-}" in
  --open)    OPEN=1 ;;
  --prepare) OPEN=0; QUIET=1 ;;                    # App 启动时自调：只刷新题单
  --audit)   DO_AUDIT=1 ;;
  --dry)     OPEN=0; export ENGLISH_DRY=1 ;;
  --help|-h) sed -n '2,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//' | sed '$d'; exit 0 ;;
esac

mkdir -p "$VA" 2>/dev/null

out="$(python3 - <<'PY'
import csv, datetime, json, os, plistlib, subprocess, sys

VA      = os.path.expanduser(os.environ.get("ENGLISH_VOCAB_DIR", "~/env/learning/vocab"))
STATE   = os.path.join(VA, "easydict-favorites.csv")
RESULTS = os.path.join(VA, "review-results.jsonl")
ARCHIVE = os.path.join(VA, "review-results.archive.jsonl")
TODAY_JSON = os.path.join(VA, "review-today.json")
TODAY_MD   = os.path.join(VA, "review-today.md")
GV      = os.path.join(VA, "global-vocab.tsv")

SYNC_VOCAB = os.environ.get("SYNC_VOCAB", "1") != "0"
DRY        = os.environ.get("ENGLISH_DRY", "0") == "1"

today = datetime.date.today()
DONE  = "9999-12-31"
INTERVALS = {1: 3, 2: 10}                 # 三次接触法：首次 D+1，之后 D+3、D+10
SRC   = "Large-Scale C++ Volume I"
TAG   = "技术英语,LS-C++,Easydict"
TSV   = ["单词","音标","词性","中文释义","英文例句","例句翻译","出处","标签","记录日期","编号"]
FIELDS = ["word","meaning","phonetic","firstSeen","active","reviewCount","nextDue","lastResult","lastReview"]

def d2s(d): return d.isoformat()
def s2d(s, fb=None):
    try: return datetime.date.fromisoformat(s)
    except Exception: return fb if fb is not None else today

# ---- 词表（全局词表唯一源） --------------------------------------------------
gv = {}
if os.path.exists(GV):
    with open(GV, encoding="utf-8", newline="") as f:
        for r in csv.DictReader(f, delimiter="\t"):
            if r.get("单词"): gv[r["单词"].strip()] = r

def phonetic_of(w):
    p = (gv.get(w) or {}).get("音标", "")
    return "" if p.strip() in ("", "—", "-") else p.strip()

# ---- 状态机 ------------------------------------------------------------------
rows = {}
if os.path.exists(STATE):
    with open(STATE, encoding="utf-8", newline="") as f:
        for r in csv.DictReader(f):
            w = (r.get("word") or "").strip()
            if not w: continue
            for k in FIELDS: r.setdefault(k, "")
            rows[w] = r

# ---- ③ 先消费 App 写回的作答 -------------------------------------------------
applied = 0
if os.path.exists(RESULTS):
    with open(RESULTS, encoding="utf-8") as f:
        lines = [l.strip() for l in f if l.strip()]
    dedup = {}                                  # 同一 (词, 日期) 只认最后一次，防一晚重复作答把复习阶段推进两次
    for ln in lines:
        try: ev = json.loads(ln)
        except Exception: continue
        w, res = ev.get("word", ""), ev.get("result", "")
        if w not in rows or res not in ("known", "unknown"): continue
        dedup[(w, ev.get("date") or d2s(today))] = res
    for (w, dstr), res in dedup.items():
        row = rows[w]
        try: c = int(row.get("reviewCount") or 0)
        except Exception: c = 0
        d = s2d(dstr)
        if res == "known":
            c = min(c + 1, 3)
            row["reviewCount"] = str(c)
            row["nextDue"] = DONE if c >= 3 else d2s(d + datetime.timedelta(days=INTERVALS[c]))
        else:
            row["nextDue"] = d2s(d + datetime.timedelta(days=1))
        row["lastResult"] = res
        row["lastReview"] = d2s(d)
        applied += 1
    if lines and not DRY:
        with open(ARCHIVE, "a", encoding="utf-8") as f:
            f.write("".join(l + "\n" for l in lines))
        open(RESULTS, "w").close()

# ---- ① 读 Easydict 收藏 ------------------------------------------------------
favs, read_ok, read_err = [], False, ""
try:
    p = subprocess.run(["/usr/bin/defaults", "export", "com.izual.Easydict", "-"],
                       capture_output=True, timeout=25)
    if p.returncode == 0 and p.stdout:
        pl = plistlib.loads(p.stdout)
        for s in (pl.get("EZConfiguration_kFavorites") or []):
            try: favs.append(json.loads(s))
            except Exception: pass
        read_ok = True
    else:
        read_err = "defaults export 退出码 %s" % p.returncode
except Exception as e:
    read_err = str(e)

seen, added = set(), 0
for f in favs:
    w = (f.get("queryText") or "").strip()
    if not w: continue
    seen.add(w)
    mean = (f.get("translatedResult") or "").strip()
    ts   = f.get("timestamp")
    try: fs = d2s((datetime.datetime(2001, 1, 1) + datetime.timedelta(seconds=float(ts))).date())
    except Exception: fs = d2s(today)
    if w in rows:
        rows[w]["active"] = "1"
        if mean and not rows[w].get("meaning"): rows[w]["meaning"] = mean
    else:
        rows[w] = {"word": w, "meaning": mean, "phonetic": "", "firstSeen": fs, "active": "1",
                   "reviewCount": "0", "nextDue": d2s(s2d(fs) + datetime.timedelta(days=1)),
                   "lastResult": "-", "lastReview": "-"}
        added += 1

if read_ok:                                    # 只在确实读到收藏时同步「取消收藏」
    for w, r in rows.items():
        if w not in seen: r["active"] = "0"

# ---- ② 新词进全局词表 --------------------------------------------------------
vocab_added = []
if SYNC_VOCAB and read_ok:
    maxn = 0
    for r in gv.values():
        n = (r.get("编号") or "").strip()
        if n.startswith("EN-"):
            try: maxn = max(maxn, int(n[3:]))
            except Exception: pass
    for w in sorted(seen):
        if w in gv: continue
        maxn += 1
        rec = {"单词": w, "音标": "—", "词性": "—", "中文释义": rows[w]["meaning"] or "—",
               "英文例句": "—", "例句翻译": "—", "出处": SRC + "（Easydict 收藏）",
               "标签": TAG, "记录日期": rows[w]["firstSeen"], "编号": "EN-%04d" % maxn}
        gv[w] = rec
        vocab_added.append("EN-%04d %s" % (maxn, w))
    if vocab_added and not DRY:
        new_file = not os.path.exists(GV)
        with open(GV, "a", encoding="utf-8", newline="") as f:
            if new_file: f.write("\t".join(TSV) + "\n")
            for w in sorted(seen):
                if gv.get(w, {}).get("标签") != TAG: continue
                if gv[w]["编号"] in [x.split()[0] for x in vocab_added]:
                    f.write("\t".join(gv[w][k] for k in TSV) + "\n")

for r in rows.values():                        # 音标尽量从词表补齐
    if not r.get("phonetic"): r["phonetic"] = phonetic_of(r["word"])

# ---- ④ 今天到期 --------------------------------------------------------------
due = []
for r in rows.values():
    if r.get("active") != "1": continue
    nd = (r.get("nextDue") or DONE).strip()
    if nd == DONE: continue
    if s2d(nd, today) <= today: due.append(r)
due.sort(key=lambda r: (r.get("nextDue", ""), r.get("firstSeen", "")))

STAGE = {0: "第 1 次", 1: "第 2 次", 2: "第 3 次", 3: "已毕业"}
cards = [{"word": r["word"], "meaning": r.get("meaning", ""),
          "phonetic": r.get("phonetic", ""), "source": SRC,
          "stage": STAGE.get(int(r.get("reviewCount") or 0), "?"),
          "due": r.get("nextDue", "")} for r in due]

if not DRY:
    with open(STATE, "w", encoding="utf-8", newline="") as f:
        wtr = csv.DictWriter(f, fieldnames=FIELDS)
        wtr.writeheader()
        for w in sorted(rows, key=lambda x: (rows[x].get("firstSeen", ""), x)):
            wtr.writerow({k: rows[w].get(k, "") for k in FIELDS})
    with open(TODAY_JSON, "w", encoding="utf-8") as f:
        json.dump({"date": d2s(today), "generated": datetime.datetime.now().strftime("%F %T"),
                   "total": len(cards), "cards": cards}, f, ensure_ascii=False, indent=1)
    md = ["# 今日英语复习 · %s" % d2s(today), "",
          "- Easydict 收藏：**%d** 词（阅读状态 %s）" % (len(seen), "正常" if read_ok else "读取失败：" + read_err),
          "- 本轮新增：**%d** 词　|　本轮新进全局词表：**%d** 词" % (added, len(vocab_added)),
          "- 待复习（到期）：**%d** 词" % len(cards), ""]
    if vocab_added: md += ["新进词表：" + "、".join(vocab_added), ""]
    if cards:
        md += ["| # | 单词 | 释义 | 音标 | 阶段 | 到期 |", "|---|---|---|---|---|---|"]
        for i, c in enumerate(cards, 1):
            md.append("| %d | %s | %s | %s | %s | %s |" %
                      (i, c["word"], c["meaning"] or "—", c["phonetic"] or "—", c["stage"], c["due"]))
        md += ["", "复习方式：`open -a \"$HOME/Applications/Daily Deck.app\"`（空格翻面 / → 认识 / ← 不认识 / Esc 退出）"]
    else:
        md += ["今天没有到期的词 —— 读完新章节、在 Easydict 里收藏的生词会自动排进明天。"]
    open(TODAY_MD, "w", encoding="utf-8").write("\n".join(md) + "\n")

print("DUE=%d|NEW=%d|FAV=%d|VOCAB=%d|APPLIED=%d|READ=%s"
      % (len(cards), added, len(seen), len(vocab_added), applied, "ok" if read_ok else "fail"))
PY
)" || { say alert "英语流水线失败" "python 阶段非零退出，检查 ~/env/learning/vocab 权限" ; exit 1; }
echo "$out"

DUE=$(printf '%s' "$out" | sed -n 's/.*DUE=\([0-9]*\).*/\1/p')
NEW=$(printf '%s' "$out" | sed -n 's/.*NEW=\([0-9]*\).*/\1/p')
FAV=$(printf '%s' "$out" | sed -n 's/.*FAV=\([0-9]*\).*/\1/p')
VOC=$(printf '%s' "$out" | sed -n 's/.*VOCAB=\([0-9]*\).*/\1/p')
DUE="${DUE:-0}"; NEW="${NEW:-0}"; FAV="${FAV:-0}"; VOC="${VOC:-0}"

if [ "$VOC" -gt 0 ]; then
  ( cd "$HOME/env/learning" && python3 vocab/export.py >/dev/null 2>&1 ) \
    && echo "已刷新派生词表（global-vocab.csv / -2col.tsv）" \
    || say warn "派生词表刷新失败" "python3 vocab/export.py 非零退出" --persona anna
fi

POINTS="待复习：${DUE} 词；Easydict 收藏：${FAV} 词；本轮新词：${NEW}；新进词表：${VOC}；题单：~/env/learning/vocab/review-today.md"
if [ "$DUE" -gt 0 ]; then
  say info "英语复习 · 今天 ${DUE} 个词" "三次接触法（D+1 / D+3 / D+10）——空格翻面、→ 认识、← 不认识、Esc 退出" \
      --persona anna --points "$POINTS"
else
  say info "英语复习 · 今天无到期" "读完新章节后在 Easydict 收藏生词，明天自动排上" --persona anna --points "$POINTS"
fi

if [ "$OPEN" = "1" ] && [ "$DUE" -gt 0 ]; then
  if pgrep -f "Daily Deck.app/Contents/MacOS/DailyDeck" >/dev/null 2>&1; then
    echo "Daily Deck 已在运行，跳过重复打开"
  elif [ -d "$APP" ]; then
    open -a "$APP" && echo "已弹窗：$APP"
  else
    say warn "复习弹窗缺失" "$APP 不存在，先看 ~/.files/dsh/apps/word-review/" --persona anna
  fi
fi

# ---- ⑤ 词表审计（vocab/audit.py） --------------------------------------------
AUDIT_PY="$VA/audit.py"

run_audit() {                                  # $1=1 播报；$1=0 静默
  if [ ! -f "$AUDIT_PY" ]; then log "审计脚本缺失：$AUDIT_PY"; return 2; fi
  python3 "$AUDIT_PY" --write-report >/dev/null 2>&1; rc=$?
  line="$(python3 "$AUDIT_PY" 2>/dev/null | sed -n 's/^AUDIT=//p' | tail -1)"
  ae="$(printf '%s' "$line" | sed -n 's/^E\([0-9]*\).*/\1/p')"; ae="${ae:-?}"
  aw="$(printf '%s' "$line" | sed -n 's/.*|W\([0-9]*\)|.*/\1/p')"; aw="${aw:-?}"
  av="$(printf '%s' "$line" | sed -n 's/.*|VOC=\([0-9]*\).*/\1/p')"; av="${av:-?}"
  if [ "$rc" -eq 0 ]; then
    log "词表审计：通过（0 错误 · ${aw} 提示 · 共 ${av} 词）"
    [ "$1" = "1" ] && say info "词表审计通过" "0 错误 · ${aw} 个提示 · 共 ${av} 词" \
        --persona anna --points "报告：~/env/learning/vocab/AUDIT.md"
  else
    log "词表审计：${ae} 个错误 · ${aw} 个提示"
    [ "$1" = "1" ] && say warn "词表审计发现问题" "${ae} 个错误 · ${aw} 个提示，报告已写 ~/env/learning/vocab/AUDIT.md" \
        --persona anna --points "跑 python3 ~/env/learning/vocab/audit.py 看明细"
  fi
  return "$rc"
}

if [ "${ENGLISH_DRY:-0}" = "1" ]; then exit 0; fi

if [ "$DO_AUDIT" = "1" ]; then
  QUIET=0; run_audit 1; exit $?
fi

# 每周日（date +%u = 7）随 21:40 流水线自动审计一次
if [ "$QUIET" = "0" ] && [ "$(date '+%u')" = "7" ]; then
  QUIET=0; run_audit 1 || true
fi

exit 0
