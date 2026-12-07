#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Lanzador interactivo para desplegar y gestionar Odoo 19 (Jilanquiri SAC) en AWS EC2.
Usa configuración persistente en scripts/aws_config.json (ignorado por Git) y
solo requiere ingresar la IP pública del día y confirmar el inicio.
"""

import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_DIR = SCRIPT_DIR.parent
CONFIG_FILE = SCRIPT_DIR / "aws_config.json"
ENV_FILE = SCRIPT_DIR / "deploy_ec2.env"
DEPLOY_SCRIPT = SCRIPT_DIR / "deploy_ec2.sh"

DEFAULT_CONFIG = {
    "ec2_host": "",
    "ec2_user": "ubuntu",
    "ssh_key": "~/Documents/Jilanquiri/llave_jilanquiri.pem",
    "remote_addons_path": "~/odoo19/addons,~/custom_addons",
    "remote_venv_python": "~/odoo19-venv/bin/python3",
    "remote_odoo_bin": "~/odoo19/odoo-bin",
    "remote_log_file": "~/odoo19.log",
    "odoo_port": 8069,
    "db_target": "ALL",
    "git_branch": "main",
    "auto_git_push": False,
}


def parse_env_file(path: Path) -> dict:
    """Lee pares KEY=VALUE simples de deploy_ec2.env si existe."""
    data = {}
    if not path.is_file():
        return data
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip().strip('"').strip("'")
        data[k] = v
    return data


def update_env_host(path: Path, new_host: str, ssh_key: str, user: str) -> None:
    """Sincroniza EC2_HOST (y llave/usuario si faltaban) en deploy_ec2.env."""
    if not path.is_file():
        content = (
            f'EC2_HOST="{new_host}"\n'
            f'EC2_USER="{user}"\n'
            f'EC2_SSH_KEY="{ssh_key}"\n'
            'GIT_BRANCH="main"\n'
            'MODULES_LIST="jilanquiri_custom autoclient_ruc"\n'
        )
        path.write_text(content, encoding="utf-8")
        return

    lines = path.read_text(encoding="utf-8").splitlines()
    found_host = False
    new_lines = []
    for line in lines:
        if re.match(r"^\s*EC2_HOST\s*=", line):
            new_lines.append(f'EC2_HOST="{new_host}"')
            found_host = True
        else:
            new_lines.append(line)
    if not found_host:
        new_lines.insert(0, f'EC2_HOST="{new_host}"')
    path.write_text("\n".join(new_lines) + "\n", encoding="utf-8")


def load_config() -> dict:
    cfg = dict(DEFAULT_CONFIG)
    env_vals = parse_env_file(ENV_FILE)
    if env_vals.get("EC2_HOST") and env_vals["EC2_HOST"] != "TU_IP_PUBLICA_DE_AWS":
        cfg["ec2_host"] = env_vals["EC2_HOST"]
    if env_vals.get("EC2_USER"):
        cfg["ec2_user"] = env_vals["EC2_USER"]
    if env_vals.get("EC2_SSH_KEY") and "tu-llave-ec2.pem" not in env_vals["EC2_SSH_KEY"]:
        cfg["ssh_key"] = env_vals["EC2_SSH_KEY"]
    if env_vals.get("DB_NAME"):
        cfg["db_target"] = env_vals["DB_NAME"]
    if env_vals.get("GIT_BRANCH"):
        cfg["git_branch"] = env_vals["GIT_BRANCH"]

    if CONFIG_FILE.is_file():
        try:
            saved = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
            if isinstance(saved, dict):
                cfg.update({k: v for k, v in saved.items() if v is not None})
        except Exception as e:
            print(f"[AVISO] No se pudo leer {CONFIG_FILE.name}: {e}")
    return cfg


def save_config(cfg: dict) -> None:
    CONFIG_FILE.write_text(
        json.dumps(cfg, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )


def build_ssh_base(cfg: dict) -> list:
    key_path = os.path.expanduser(cfg["ssh_key"])
    if not os.path.isfile(key_path):
        raise FileNotFoundError(f"No se encontró la llave SSH: {key_path}")
    try:
        os.chmod(key_path, 0o400)
    except OSError:
        pass
    return [
        "ssh",
        "-o", "StrictHostKeyChecking=accept-new",
        "-o", "ConnectTimeout=15",
        "-i", key_path,
        f"{cfg['ec2_user']}@{cfg['ec2_host']}",
    ]


def run_step(cmd: list, cwd: Path = None, check: bool = True) -> int:
    print(f"\n>>> Ejecutando: {' '.join(shlex.quote(c) for c in cmd)}")
    res = subprocess.run(cmd, cwd=str(cwd) if cwd else None)
    if check and res.returncode != 0:
        raise RuntimeError(f"El comando falló con código {res.returncode}")
    return res.returncode


def action_git_push(cfg: dict) -> None:
    branch = cfg.get("git_branch", "main")
    run_step(["git", "push", "origin", branch], cwd=REPO_DIR)


def action_deploy_modules(cfg: dict, dry_run: bool = False) -> None:
    update_env_host(ENV_FILE, cfg["ec2_host"], cfg["ssh_key"], cfg["ec2_user"])
    cmd = [str(DEPLOY_SCRIPT), "--remote"]
    db_target = (cfg.get("db_target") or "ALL").strip()
    if db_target.upper() == "ALL":
        cmd.append("--all-dbs")
    else:
        cmd.extend(["--db", db_target])
    if dry_run:
        cmd.append("--dry-run")
    run_step(cmd, cwd=REPO_DIR)


def action_restart_odoo(cfg: dict) -> None:
    ssh_cmd = build_ssh_base(cfg)
    addons_raw = cfg["remote_addons_path"]
    venv_py_raw = cfg["remote_venv_python"]
    odoo_bin_raw = cfg["remote_odoo_bin"]
    log_raw = cfg["remote_log_file"]

    remote_script = f"""set -euo pipefail
echo "[EC2] Deteniendo procesos previos de odoo-bin..."
sudo pkill -f odoo-bin || true
sleep 2

ADDONS_PATH=$(echo {shlex.quote(addons_raw)} | sed "s|~|$HOME|g")
VENV_PY=$(echo {shlex.quote(venv_py_raw)} | sed "s|~|$HOME|g")
ODOO_BIN=$(echo {shlex.quote(odoo_bin_raw)} | sed "s|~|$HOME|g")
LOG_FILE=$(echo {shlex.quote(log_raw)} | sed "s|~|$HOME|g")

echo "[EC2] Iniciando Odoo 19 en segundo plano (log: ${{LOG_FILE}})..."
nohup "${{VENV_PY}}" "${{ODOO_BIN}}" --addons-path="${{ADDONS_PATH}}" > "${{LOG_FILE}}" 2>&1 < /dev/null &
sleep 3

if pgrep -af odoo-bin >/dev/null; then
    echo "[OK] Odoo 19 activo:"
    pgrep -af odoo-bin | head -n 2
else
    echo "[ERROR] Odoo 19 no quedó en ejecución. Últimas líneas del log:"
    tail -n 30 "${{LOG_FILE}}" || true
    exit 1
fi
"""
    print(f"\n>>> Reiniciando Odoo 19 en {cfg['ec2_user']}@{cfg['ec2_host']}...")
    proc = subprocess.run(ssh_cmd + ["bash", "-s"], input=remote_script, text=True)
    if proc.returncode != 0:
        raise RuntimeError(f"Error al reiniciar Odoo en EC2 (código {proc.returncode}).")
    print(f"\n[LISTO] Abre Odoo en tu navegador: http://{cfg['ec2_host']}:{cfg.get('odoo_port', 8069)}")


def action_check_status(cfg: dict) -> None:
    ssh_cmd = build_ssh_base(cfg)
    remote_script = f"""set -euo pipefail
echo "=== Procesos Odoo activos ==="
pgrep -af odoo-bin || echo "(Ningún proceso odoo-bin en ejecución)"
echo ""
echo "=== Puerto {cfg.get('odoo_port', 8069)} ==="
ss -tlnp 2>/dev/null | grep ":{cfg.get('odoo_port', 8069)} " || echo "(Puerto {cfg.get('odoo_port', 8069)} no está escuchando)"
"""
    subprocess.run(ssh_cmd + ["bash", "-s"], input=remote_script, text=True)


def action_tail_logs(cfg: dict) -> None:
    ssh_cmd = build_ssh_base(cfg)
    log_raw = cfg["remote_log_file"]
    print(f"\n>>> Mostrando logs en vivo ({log_raw}) — presiona Ctrl+C para salir...")
    remote_cmd = f'LOG_FILE=$(echo {shlex.quote(log_raw)} | sed "s|~|$HOME|g"); tail -n 50 -f "$LOG_FILE"'
    try:
        subprocess.run(ssh_cmd + ["-t", remote_cmd])
    except KeyboardInterrupt:
        print("\n[OK] Saliste de los logs.")


def prompt(label: str, default: str = "") -> str:
    suffix = f" [{default}]" if default else ""
    val = input(f"{label}{suffix}: ").strip()
    return val if val else default


def main() -> int:
    if "--help" in sys.argv or "-h" in sys.argv:
        print(__doc__.strip())
        print(f"\nUso: {sys.argv[0]}")
        print(f"Archivo de configuración JSON: {CONFIG_FILE}")
        return 0

    cfg = load_config()

    print("=" * 60)
    print("  LANZADOR AWS EC2 - ODOO 19 (JILANQUIRI SAC)")
    print("=" * 60)

    # 1. Pedir IP pública del día
    ip_input = prompt("IP pública de AWS EC2", cfg.get("ec2_host", ""))
    if not ip_input:
        print("[ERROR] Debes ingresar la IP pública de tu instancia EC2.")
        return 1
    cfg["ec2_host"] = ip_input

    # Verificar llave SSH (si no existe, pedirla una sola vez y guardarla en JSON)
    if not os.path.isfile(os.path.expanduser(cfg["ssh_key"])):
        cfg["ssh_key"] = prompt("Ruta de tu llave .pem", cfg["ssh_key"])

    # 2. Elegir acción
    print("\n¿Qué deseas hacer hoy?")
    print("  1) Desplegar módulos + Reiniciar Odoo 19 en EC2  [Recomendado]")
    print("  2) Solo iniciar / reiniciar Odoo 19 en EC2       (encendido diario)")
    print("  3) Solo desplegar módulos (sin reiniciar)")
    print("  4) Ver estado de Odoo en EC2")
    print("  5) Ver logs en vivo de Odoo en EC2")
    choice = prompt("Elige una opción", "1")

    if choice in ("1", "3"):
        cfg["db_target"] = prompt(
            "Base(s) de datos a actualizar (ALL, jilanquiri_demo, jilanquiri_prod)",
            cfg.get("db_target", "ALL"),
        )
        push_ans = prompt("¿Hacer git push a GitHub antes de desplegar? (s/N)", "n").lower()
        do_push = push_ans in ("s", "si", "sí", "y", "yes")
    else:
        do_push = False

    # Guardar configuración actualizada en aws_config.json y sincronizar EC2_HOST en .env
    save_config(cfg)
    update_env_host(ENV_FILE, cfg["ec2_host"], cfg["ssh_key"], cfg["ec2_user"])

    # 3. Resumen y confirmación
    action_names = {
        "1": "Desplegar módulos + Reiniciar Odoo 19",
        "2": "Iniciar / Reiniciar Odoo 19",
        "3": "Desplegar módulos (sin reiniciar)",
        "4": "Ver estado de Odoo",
        "5": "Ver logs en vivo",
    }
    print("\n" + "-" * 60)
    print(f"  IP EC2      : {cfg['ec2_user']}@{cfg['ec2_host']}")
    print(f"  Llave SSH   : {cfg['ssh_key']}")
    print(f"  Acción      : {action_names.get(choice, choice)}")
    if choice in ("1", "3"):
        print(f"  BDs         : {cfg['db_target']}")
        print(f"  Git push    : {'Sí' if do_push else 'No'}")
    print("-" * 60)

    confirm = prompt("¿Confirmas iniciar? (S/n)", "S").lower()
    if confirm not in ("s", "si", "sí", "y", "yes", ""):
        print("[CANCELADO] Operación cancelada por el usuario.")
        return 0

    try:
        if choice == "1":
            if do_push:
                action_git_push(cfg)
            action_deploy_modules(cfg)
            action_restart_odoo(cfg)
        elif choice == "2":
            action_restart_odoo(cfg)
        elif choice == "3":
            if do_push:
                action_git_push(cfg)
            action_deploy_modules(cfg)
        elif choice == "4":
            action_check_status(cfg)
        elif choice == "5":
            action_tail_logs(cfg)
        else:
            print(f"[ERROR] Opción no válida: {choice}")
            return 1
    except Exception as e:
        print(f"\n[ERROR] {e}", file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())
