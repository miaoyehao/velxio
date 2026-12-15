"""
stm32_lib_manager.py — OSS STM32 worker manager.

The upstream Velxio OSS tree ships `stm32_worker.py` and the QEMU source
contains the STM32 PICSimLab machines, but the manager that launches the
worker lives in the private Pro overlay. This module fills that gap for a
self-hosted OSS build: it compiles/loads `libqemu-arm` and speaks the same
worker protocol as `esp32_lib_manager.py`.

It reuses the generic worker plumbing (stdout reader, UART buffering, stop,
firmware reload, GPIO/serial commands) from EspLibManager and only replaces
the launch step (arm library + STM32 machine mapping).
"""
from __future__ import annotations

import asyncio
import json
import logging
import os
import pathlib
import subprocess
import sys
import threading

from app.services.esp32_lib_manager import (
    EspLibManager,
    EventCallback,
    _UartBuffer,
    _WorkerInstance,
)

logger = logging.getLogger(__name__)

_SERVICES_DIR = pathlib.Path(__file__).parent

if sys.platform == 'win32':
    _LIB_EXT = '.dll'
elif sys.platform == 'darwin':
    _LIB_EXT = '.dylib'
else:
    _LIB_EXT = '.so'

_LIB_ARM_NAME = f'libqemu-arm{_LIB_EXT}'
_DEFAULT_LIB_ARM = str(_SERVICES_DIR / _LIB_ARM_NAME)
_WORKER_SCRIPT = _SERVICES_DIR / 'stm32_worker.py'

# Board kind -> QEMU machine. The F1/F4 SoCs in the Velxio QEMU tree are the
# closest matches for the STM32duino boards the frontend exposes.
_MACHINE: dict[str, str] = {
    'stm32-bluepill':        'stm32vldiscovery',
    'stm32-bluepill-f103cb': 'stm32vldiscovery',
    'stm32-blackpill':       'netduinoplus2',
    'stm32-blackpill-f401':  'netduinoplus2',
    'stm32-f4-discovery':    'olimex-stm32-h405',
    'stm32-olimex-h405':     'olimex-stm32-h405',
    'stm32-netduino-plus2':  'netduinoplus2',
    'stm32-netduino2':       'netduino2',
}


def _resolve_lib(env_var: str, lib_name: str, default_path: str) -> str:
    direct = os.environ.get(env_var, '')
    if direct and os.path.isfile(direct):
        return direct
    qemu_dir = os.environ.get('VELXIO_QEMU_PATH', '')
    if qemu_dir:
        candidate = os.path.join(qemu_dir, lib_name)
        if os.path.isfile(candidate):
            return candidate
    if os.path.isfile(default_path):
        return default_path
    return ''


def lib_arm_path() -> str:
    return _resolve_lib('QEMU_STM32_LIB', _LIB_ARM_NAME, _DEFAULT_LIB_ARM)


class Stm32LibManager(EspLibManager):
    """Same lifecycle as the ESP32 manager, but launches stm32_worker.py."""

    @staticmethod
    def is_available() -> bool:
        return bool(lib_arm_path()) and _WORKER_SCRIPT.exists()

    @staticmethod
    def is_riscv_available() -> bool:
        return False

    async def _start_locked(
        self,
        client_id: str,
        request: int,
        board_type: str,
        callback: EventCallback,
        firmware_b64: str | None,
        sensors: list | None,
        wifi_enabled: bool,
        wifi_hostfwd_port: int,
        bus_map: dict | None,
    ) -> None:
        if client_id in self._instances:
            logger.info('start_instance: %s already running — stopping first', client_id)
            await self._stop_locked(client_id)

        if not firmware_b64:
            logger.info('start_instance %s: no firmware — skipping worker launch', client_id)
            return

        machine = _MACHINE.get(board_type, 'stm32vldiscovery')
        lib_path = lib_arm_path()
        if not lib_path:
            await callback('error', {'message': f'{_LIB_ARM_NAME} not found — build it with build_libqemu-arm.sh'})
            return

        config = json.dumps({
            'lib_path': lib_path,
            'firmware_b64': firmware_b64,
            'machine': machine,
            'sensors': sensors or [],
        })

        logger.info('Launching stm32_worker for %s (machine=%s, lib=%s)',
                    client_id, machine, lib_path)
        try:
            await callback('system', {'event': 'booting'})
        except Exception as exc:
            logger.warning('start_instance %s: booting event delivery failed: %s', client_id, exc)

        if self._superseded(client_id, request):
            logger.info('start_instance %s: replaced before launch', client_id)
            return

        try:
            proc = subprocess.Popen(
                [sys.executable, str(_WORKER_SCRIPT)],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
        except Exception as exc:
            logger.error('Failed to launch stm32_worker for %s: %r', client_id, exc, exc_info=True)
            await callback('error', {'message': f'Worker launch failed: {type(exc).__name__}: {exc}'})
            return

        try:
            assert proc.stdin is not None
            assert proc.stdout is not None
            assert proc.stderr is not None
            proc.stdin.write((config + '\n').encode())
            proc.stdin.flush()
        except Exception as exc:
            logger.error('Failed to write config to stm32_worker %s: %r', client_id, exc)
            proc.kill()
            return

        loop = asyncio.get_running_loop()
        inst = _WorkerInstance(
            process=proc,
            stdin_lock=threading.Lock(),
            callback=callback,
            board_type=board_type,
            uart_bufs={0: _UartBuffer(0), 1: _UartBuffer(1), 2: _UartBuffer(2)},
            threads=[],
            loop=loop,
            wifi_enabled=False,
            wifi_hostfwd_port=0,
        )

        with self._instances_lock:
            self._instances[client_id] = inst

        t_out = threading.Thread(
            target=self._thread_read_stdout,
            args=(inst, client_id),
            daemon=True,
            name=f'stm32-stdout-{client_id[:8]}',
        )
        t_err = threading.Thread(
            target=self._thread_read_stderr,
            args=(inst, client_id),
            daemon=True,
            name=f'stm32-stderr-{client_id[:8]}',
        )
        inst.threads = [t_out, t_err]
        t_out.start()
        t_err.start()


stm32_lib_manager = Stm32LibManager()
