"""
stm32_oss.py — register the OSS STM32 simulation lane.

The OSS route sends STM32 messages through `dispatch_ws_sim_message`; the
private Pro overlay normally owns that lane. This module registers a handler
that uses the local `stm32_lib_manager` + `stm32_worker.py`, so a self-hosted
OSS build can run STM32 boards without the overlay.
"""
from __future__ import annotations

import logging

from app.core.hooks import register_ws_sim_handler, register_ws_sim_disconnect
from app.services.stm32_lib_manager import stm32_lib_manager

logger = logging.getLogger(__name__)

_HANDLED = {
    'start_stm32', 'stop_stm32', 'stm32_load_firmware',
    'stm32_gpio_in', 'stm32_serial_input',
    'stm32_sensor_attach', 'stm32_sensor_update', 'stm32_sensor_detach',
    'stm32_bus_map', 'stm32_bus_attrs',
}


async def _handle(websocket, client_id: str, msg_type: str, data: dict, callback) -> bool:
    if msg_type not in _HANDLED:
        return False

    if msg_type == 'start_stm32':
        board = data.get('board', 'stm32-bluepill')
        firmware_b64 = data.get('firmware_b64')
        sensors = data.get('sensors') or []
        if not stm32_lib_manager.is_available():
            await callback('error', {
                'message': 'STM32 emulation is not available: libqemu-arm.dylib is missing.',
                'code': 'stm32_unavailable',
            })
            return True
        await stm32_lib_manager.start_instance(
            client_id, board, callback, firmware_b64, sensors,
        )
        return True

    if msg_type == 'stop_stm32':
        await stm32_lib_manager.stop_instance(client_id)
        return True

    if msg_type == 'stm32_load_firmware':
        firmware_b64 = data.get('firmware_b64', '')
        if firmware_b64:
            stm32_lib_manager.load_firmware(client_id, firmware_b64)
        return True

    if msg_type == 'stm32_gpio_in':
        stm32_lib_manager.set_pin_state(client_id, int(data.get('pin', 0)),
                                        int(data.get('state', 0)))
        return True

    if msg_type == 'stm32_serial_input':
        raw = data.get('bytes') or []
        if raw:
            await stm32_lib_manager.send_serial_bytes(
                client_id, bytes(int(b) & 0xFF for b in raw), int(data.get('uart', 0)))
        return True

    if msg_type == 'stm32_sensor_attach':
        stm32_lib_manager.sensor_attach(
            client_id, str(data.get('sensor_type', '')), int(data.get('pin', 0)), data)
        return True

    if msg_type == 'stm32_sensor_update':
        stm32_lib_manager.sensor_update(client_id, int(data.get('pin', 0)), data)
        return True

    if msg_type == 'stm32_sensor_detach':
        stm32_lib_manager.sensor_detach(client_id, int(data.get('pin', 0)))
        return True

    if msg_type == 'stm32_bus_map':
        stm32_lib_manager.set_bus_map(
            client_id, data.get('spi'), data.get('i2c'),
            data.get('uart'), data.get('pulls'))
        return True

    if msg_type == 'stm32_bus_attrs':
        stm32_lib_manager.set_bus_attrs(
            client_id, str(data.get('owner', '')), data.get('attrs') or {})
        return True

    return False


async def _disconnect(client_id: str) -> None:
    await stm32_lib_manager.stop_instance(client_id)


def register_stm32_oss() -> None:
    register_ws_sim_handler(_handle)
    register_ws_sim_disconnect(_disconnect)
    logger.info('[stm32-oss] STM32 simulation lane registered')
