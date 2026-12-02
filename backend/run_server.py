"""Launch ChaCha FastAPI backend on 0.0.0.0:8000 for iPhone / LAN connection."""
from __future__ import annotations

import argparse
import socket
from pathlib import Path
import uvicorn


def detect_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("10.255.255.255", 1))
            return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8000)
    parser.add_argument("--reload", action="store_true")
    args = parser.parse_args()

    lan_ip = detect_lan_ip()
    print(f"============================================================")
    print(" ChaCha Backend запущен!")
    print(f" Папка проекта:    {Path(__file__).resolve().parents[1]}")
    print(f" Локально:         http://127.0.0.1:{args.port}/api/health")
    print(f" Для iPhone в Wi-Fi: http://{lan_ip}:{args.port}")
    print(f" Swagger UI:       http://127.0.0.1:{args.port}/docs")
    print(f"============================================================", flush=True)
    env_file = Path(__file__).with_name(".env")
    uvicorn.run("app.main:app", host=args.host, port=args.port, reload=args.reload,
                env_file=str(env_file) if env_file.is_file() else None)


if __name__ == "__main__":
    main()
