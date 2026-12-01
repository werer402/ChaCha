"""Local speech-to-text bridge for ChaCha."""
import argparse
import io
import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from faster_whisper import WhisperModel

MAX_BODY = 8 * 1024 * 1024


def make_handler(model, language):
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        def reply(self, status, value):
            data = json.dumps(value, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/health":
                self.reply(200, {"status": "ok", "language": language})
            else:
                self.reply(404, {"error": "Not found"})

        def do_POST(self):
            if self.path != "/transcribe":
                self.reply(404, {"error": "Not found"})
                return
            # Browser-originated requests arrive via the authenticated ChaCha UI.
            if self.headers.get("Origin"):
                self.reply(403, {"error": "Use the ChaCha application"})
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                size = 0
            if not 0 < size <= MAX_BODY:
                self.reply(413, {"error": "Invalid audio size"})
                return
            self.connection.settimeout(20)
            try:
                audio = io.BytesIO(self.rfile.read(size))
                with lock:
                    segments, _ = model.transcribe(
                        audio, language=language, beam_size=3, vad_filter=True
                    )
                    text = " ".join(segment.text.strip() for segment in segments).strip()
            except Exception:
                self.reply(422, {"error": "Could not decode or transcribe audio"})
                return
            self.reply(200, {"text": text})

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model", default="small", help="Whisper size or local CT2 model path")
    parser.add_argument("--device", choices=("cpu", "cuda"), default="cpu")
    parser.add_argument("--compute-type", default="int8")
    parser.add_argument("--language", default="ru")
    parser.add_argument("--port", type=int, default=8765)
    parser.add_argument("--cache-dir", default=None, help="Local model download directory")
    parser.add_argument("--offline", action="store_true", help="Use already cached model files")
    args = parser.parse_args()
    model = WhisperModel(
        args.model, device=args.device, compute_type=args.compute_type,
        download_root=args.cache_dir, local_files_only=args.offline,
    )
    address = ("127.0.0.1", args.port)
    with ThreadingHTTPServer(address, make_handler(model, args.language)) as server:
        print(f"Whisper: http://{address[0]}:{address[1]} ({args.model}, {args.language})", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
