#!/data/data/com.termux/files/usr/bin/bash
set -e

[ -n "${BASH_VERSION:-}" ] || { echo "Run with: bash jarvis_fresh_start.sh"; exit 1; }

APP="$HOME/.jarvis-lite"
PFX="${PREFIX:-/data/data/com.termux/files/usr}"
LAUNCHER="$PFX/bin/jarvis"
mkdir -p "$APP"

if [ -d "$APP" ] && [ -f "$APP/jarvis_lite.py" ]; then
  cp "$APP/jarvis_lite.py" "$APP/jarvis_lite.py.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
fi

case "$(uname -m)" in
  aarch64|arm64) ;;
  *) echo "A 64-bit ARM phone is required."; exit 1 ;;
esac

pkg update -y >/dev/null 2>&1 || true
pkg install -y python ollama termux-api curl >/dev/null 2>&1 || true

RAM_MB=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)
if [ "${RAM_MB:-0}" -ge 6000 ]; then
  MODEL="qwen2.5:1.5b"
elif [ "${RAM_MB:-0}" -ge 3500 ]; then
  MODEL="qwen2.5:0.5b"
else
  MODEL="qwen2.5:0.5b"
fi
printf '%s\n' "$MODEL" > "$APP/model"

if ! ollama list >/dev/null 2>&1; then
  nohup ollama serve >"$APP/ollama.log" 2>&1 &
  for _ in $(seq 1 30); do
    ollama list >/dev/null 2>&1 && break
    sleep 1
  done
fi
ollama pull "$MODEL" || { echo "Could not download the local model."; exit 1; }

cat > "$APP/jarvis_lite.py" <<'PYTHON'
import argparse
import getpass
import http.server
import json
import os
import secrets
import sqlite3
import subprocess
import time
import urllib.error
import urllib.request

HOME = os.path.expanduser("~/.jarvis-lite")
DB = os.path.join(HOME, "jarvis.db")
CONFIG = os.path.join(HOME, "config.json")

def read_json(path, default):
    try:
        with open(path, "encoding" if False else "r", encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default

def read_model():
    try:
        with open(os.path.join(HOME, "model"), encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return "qwen2.5:0.5b"

settings = read_json(CONFIG, {})
provider = settings.get("provider", "ollama")
api_key = os.environ.get("JARVIS_API_KEY", "") or settings.get("api_key", "")
model = os.environ.get("JARVIS_MODEL", "") or settings.get("model", "") or read_model()
port = 8765
token = ""

def init_db():
    with sqlite3.connect(DB) as db:
        db.execute("CREATE TABLE IF NOT EXISTS chats(id INTEGER PRIMARY KEY, ts TEXT, role TEXT, text TEXT)")

def save_chat(role, text):
    with sqlite3.connect(DB) as db:
        db.execute("INSERT INTO chats(ts,role,text) VALUES(datetime('now'),?,?)", (role, text[:4000]))

def ollama_ready():
    try:
        with urllib.request.urlopen("http://127.0.0.1:11434/api/tags", timeout=2):
            return True
    except Exception:
        return False

def start_ollama():
    if ollama_ready():
        return True
    exe = shutil_which("ollama")
    if not exe:
        return False
    env = dict(os.environ, OLLAMA_NUM_PARALLEL="1", OLLAMA_MAX_LOADED_MODELS="1")
    with open(os.path.join(HOME, "ollama.log"), "ab") as log:
        subprocess.Popen([exe, "serve"], stdout=log, stderr=log, env=env, start_new_session=True)
    for _ in range(30):
        time.sleep(1)
        if ollama_ready():
            return True
    return False

def shutil_which(name):
    import shutil
    return shutil.which(name)

def provider_request(messages, stream):
    global provider, api_key, model

    if provider == "ollama":
        body = {"model": model, "messages": messages, "stream": stream,
                "options": {"temperature": 0.4, "num_predict": 512}}
        req = urllib.request.Request(
            "http://127.0.0.1:11434/api/chat",
            json.dumps(body).encode("utf-8"),
            {"Content-Type": "application/json"},
        )
        return req, "ollama"

    if provider == "gemini":
        body = {"model": model, "messages": messages, "stream": stream,
                "temperature": 0.4, "max_tokens": 512}
        url = "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions"
        req = urllib.request.Request(
            url, json.dumps(body).encode("utf-8"),
            {"Content-Type": "application/json", "Authorization": "Bearer " + api_key},
        )
        return req, "openai"

    if provider == "openai":
        body = {"model": model, "messages": messages, "stream": stream,
                "temperature": 0.4, "max_tokens": 512}
        req = urllib.request.Request(
            "https://api.openai.com/v1/chat/completions",
            json.dumps(body).encode("utf-8"),
            {"Content-Type": "application/json", "Authorization": "Bearer " + api_key},
        )
        return req, "openai"

    if provider == "anthropic":
        system = "\n".join(m["content"] for m in messages if m["role"] == "system")
        body = {"model": model, "max_tokens": 512, "stream": stream,
                "messages": [m for m in messages if m["role"] != "system"]}
        if system:
            body["system"] = system
        req = urllib.request.Request(
            "https://api.anthropic.com/v1/messages",
            json.dumps(body).encode("utf-8"),
            {"Content-Type": "application/json", "x-api-key": api_key,
             "anthropic-version": "2023-06-01"},
        )
        return req, "anthropic"

    raise RuntimeError("Provider is not configured")

def call_provider(messages, stream=True):
    providers = [provider]
    if provider != "ollama":
        providers.append("ollama")

    last_error = "No provider is available"
    for candidate in providers:
        old = globals()["provider"]
        globals()["provider"] = candidate
        if candidate == "ollama":
            if not start_ollama():
                globals()["provider"] = old
                continue
        else:
            if not api_key:
                globals()["provider"] = old
                continue
        try:
            req, kind = provider_request(messages, stream)
            response = urllib.request.urlopen(req, timeout=300)
            globals()["provider"] = old
            return response, kind
        except Exception as exc:
            last_error = str(exc)
            globals()["provider"] = old
    raise RuntimeError(last_error)

def configure_provider():
    print("Choose a provider:")
    print("1. Ollama local")
    print("2. OpenAI")
    print("3. Gemini")
    print("4. Claude")
    choice = input("Number: ").strip()
    names = {"1": "ollama", "2": "openai", "3": "gemini", "4": "anthropic"}
    if choice not in names:
        raise SystemExit("Invalid choice.")
    chosen = names[choice]
    key = ""
    if chosen != "ollama":
        key = getpass.getpass("API key (hidden): ").strip()
        if not key:
            raise SystemExit("No API key entered.")
    defaults = {
        "ollama": read_model(),
        "openai": "gpt-4o-mini",
        "gemini": "gemini-2.5-flash",
        "anthropic": "claude-3-5-haiku-latest",
    }
    value = input("Model [" + defaults[chosen] + "]: ").strip() or defaults[chosen]
    data = {"provider": chosen, "api_key": key, "model": value}
    fd = os.open(CONFIG, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f)
        f.write("\n")
    os.chmod(CONFIG, 0o600)
    with open(os.path.join(HOME, "model"), "w", encoding="utf-8") as f:
        f.write(value + "\n")
    print("Saved privately in " + CONFIG)

PAGE = r"""<!doctype html>
<html lang="ar" dir="rtl"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><title>جارفيس</title>
<style>body{margin:0;height:100dvh;background:#f4f6fb;color:#111827;font-family:system-ui;display:flex;flex-direction:column}header{padding:14px;background:#fff;border-bottom:1px solid #ddd}#log{flex:1;overflow:auto;padding:16px}form{display:flex;gap:8px;padding:10px;background:#fff;border-top:1px solid #ddd}input{flex:1;border:1px solid #ccc;border-radius:20px;padding:12px;font-size:16px}button{width:48px;height:48px;border:0;border-radius:50%;background:#4f7cff;color:#fff;font-size:18px}.m{max-width:85%;margin:8px 0;padding:10px 14px;border-radius:18px;white-space:pre-wrap}.me{margin-right:auto;background:#4f7cff;color:#fff}.ai{margin-left:auto;background:#fff;border:1px solid #ddd}</style></head>
<body><header><b>جارفيس</b></header><div id="log"></div><form id="f"><input id="i" placeholder="اكتب رسالتك..."><button>↑</button></form>
<script>const log=document.querySelector('#log'),f=document.querySelector('#f'),i=document.querySelector('#i');
function add(role,text){const d=document.createElement('div');d.className='m '+(role=='me'?'me':'ai');d.textContent=text;log.append(d);log.scrollTop=log.scrollHeight;return d}
f.onsubmit=async e=>{e.preventDefault();const q=i.value.trim();if(!q)return;add('me',q);i.value='';const ai=add('ai','...');try{const r=await fetch('/chat',{method:'POST',headers:{'Content-Type':'application/json','X-Token':location.search.includes('k=')?'yes':''},body:JSON.stringify({message:q})});const d=await r.json();if(!r.ok)throw Error(d.error||'HTTP '+r.status);ai.textContent=d.reply}catch(e){ai.textContent='خطأ: '+e.message}};</script></body></html>"""

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def send_json(self, code, data):
        raw = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        raw = PAGE.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            data = json.loads(self.rfile.read(length) or b"{}")
            message = str(data.get("message", "")).strip()
            if not message:
                self.send_json(400, {"error": "Empty message"})
                return
            save_chat("user", message)
            messages = [
                {"role": "system", "content": "You are Jarvis, a concise and helpful assistant. Reply in the user's language."},
                {"role": "user", "content": message},
            ]
            response, kind = call_provider(messages, False)
            data = json.load(response)
            if kind == "ollama":
                reply = data.get("message", {}).get("content", "")
            elif kind == "anthropic":
                reply = "".join(p.get("text", "") for p in data.get("content", []) if p.get("type") == "text")
            else:
                reply = data["choices"][0]["message"].get("content", "")
            reply = reply.strip() or "(No response)"
            save_chat("assistant", reply)
            self.send_json(200, {"reply": reply})
        except urllib.error.HTTPError as exc:
            detail = exc.read(500).decode("utf-8", "replace")
            self.send_json(exc.code, {"error": detail or "Cloud API error"})
        except Exception as exc:
            self.send_json(503, {"error": str(exc)})

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", nargs="?", default="gui")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--provider")
    args = parser.parse_args()
    if args.command == "provider":
        configure_provider()
        return
    if args.provider:
        globals()["provider"] = args.provider
    init_db()
    if provider == "ollama":
        if not start_ollama():
            raise SystemExit("Ollama could not start.")
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print("Jarvis server ready:")
    print("http://127.0.0.1:" + str(args.port) + "/")
    server.serve_forever()

if __name__ == "__main__":
    main()
PYTHON

cat > "$LAUNCHER" <<'SH'
#!/data/data/com.termux/files/usr/bin/sh
python "$HOME/.jarvis-lite/jarvis_lite.py" "$@"
SH
chmod 755 "$LAUNCHER"

echo "Fresh setup complete."
echo "The fastest local model is: $MODEL"
echo "Start it now with:"
echo "  jarvis"
