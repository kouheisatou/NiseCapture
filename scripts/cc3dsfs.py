"""Prepare the pinned external dependency in a disposable build directory."""

import hashlib

REVISION = "6c039255a32970ac77b16ae5d8ef52d44464ede5"
COMMUNICATIONS = "source/CaptureDeviceSpecific/Optimize_3DS/cypress_optimize_3ds_communications.cpp"
BOARD_FILES = (
    "optimize_old_3ds_fw", "optimize_old_3ds_565_fpga_pl",
    "optimize_serial_key_to_byte_table", "adler_crc32_table_sp",
)


def verify(root, files, expected, label):
    digest = hashlib.sha256()
    for name in sorted(files):
        digest.update(name.encode() + b"\0")
        digest.update(hashlib.sha256((root / name).read_bytes()).digest())
    if digest.hexdigest() != expected:
        raise SystemExit(f"cc3dsfs の {label} が参照版と異なります。指定の版を用意してください。\n{REVISION}")


def prepare(root, work, test):
    if not (root / "source/utils.cpp").is_file():
        raise SystemExit(f"展開済みの cc3dsfs フォルダを指定してください。\n{REVISION}")
    headers = [file.relative_to(root).as_posix() for file in (root / "include").rglob("*")
               if file.is_file() and file.suffix in (".hpp", ".h")]
    verify(root, headers, "98cd6d326d850a1d5c9207727ba3fc13985d08861d6f51af6c6e558a8ed60364",
           "ヘッダ")
    verify(root, ["source/utils.cpp", "source/conversions.cpp", COMMUNICATIONS],
           "3b0fdb0abc6ac8a79575b4e22a9bbdbffd71e8f67209fb15caf90b1d30e5171f", "ソースコード")
    if test:
        prepare_reference(root, work)
    else:
        verify(root, [f"bin/{name}.bin" for name in BOARD_FILES],
               "66ff2c35e3eecc13fcec8142a55d1ddacdacb1142bda54f23a670fe2c5210fb8", "基板用ファイル")
        prepare_protocol(root, work)


def prepare_reference(root, work):
    source = (root / "source/conversions.cpp").read_text(encoding="utf-8")
    first = source.index("#include <cstring>")
    end = source.index("static void usb_is_device_convertVideoToOutput(", first)
    audio = source.index("static USB3DSOptimizeHeaderSoundData* getAudioHeaderPtrOptimize3DS(")
    stop = source.index("static void copyAudioOptimize3DS3DForced2DLE(", audio)
    (work / "reference.hpp").write_text(source[first:end] + source[audio:stop], encoding="utf-8")
    (work / "shaders_list.hpp").touch()


def prepare_protocol(root, work):
    source = (root / COMMUNICATIONS).read_text(encoding="utf-8")

    def cut(start, stop, replacement=""):
        nonlocal source
        a = source.index(start)
        b = source.index(stop, a)
        source = source[:a] + replacement + source[b:]

    # GUI and other hardware variants are not used. Build zero EEPROM operations.
    cut('#include "frontend.hpp"', '#include "cypress_optimize_3ds_communications.hpp"')
    cut('#include "cypress_optimize_3ds_acquisition_general.hpp"', '#include <libusb.h>',
        '#define SERIAL_KEY_OPTIMIZE_NO_DASHES_SIZE 20\n#include "data.h"\n')
    cut('static const cyop_device_usb_device cypress_optimize_new_3ds_generic_device',
        'static const cyop_device_usb_device cypress_optimize_old_3ds_generic_device')
    cut('static const cyop_device_usb_device cypress_optimize_old_old_2ds_generic_device',
        'const cy_device_usb_device* get_cy_usb_info', '''
    static const cyop_device_usb_device* all_usb_cyop_device_devices_desc[] = {
        &cypress_optimize_old_3ds_generic_device, &cypress_optimize_old_3ds_instantiated_device
    };
    ''')
    cut('bool read_firmware(', 'static uint64_t bytes_to_serial_device_id(')
    cut('if(device->is_new_device && device->has_eeprom) {', 'cypress_pipe_reset_ctrl_bulk_in(handlers,')
    cut('static void populate_capture_setup_old_fw_config_case(', 'static void populate_capture_setup_key_buffer(')
    cut('if(device->is_old_firmware)\n\t\tpopulate_capture_setup_old_fw_config(', 'ret = cypress_ctrl_bulk_out_transfer(')
    source = source[:source.index('int ReadFrame(')]
    source = source.replace('cypress_optimize_3ds_get_serial,', 'nullptr,').replace('cypress_optimize_3ds_create_device,', 'nullptr,')
    source = source.replace('optimize_old_3ds_888_fpga_pl_len','0').replace('optimize_old_3ds_888_fpga_pl','nullptr')
    if "device_eeprom(" in source or "check_key_matches_device_id(" not in source:
        raise SystemExit("Unexpected cc3dsfs device protocol.")
    (work / "protocol.cpp").write_text(source, encoding="utf-8")
    with (work / "data.h").open("w", encoding="utf-8") as output:
        for name in BOARD_FILES:
            raw = (root / "bin" / f"{name}.bin").read_bytes()
            output.write(f"static uint8_t {name}[] = {{\n")
            for i in range(0, len(raw), 32):
                output.write(",".join(map(str, raw[i:i + 32])) + ",\n")
            output.write(f"}};\nstatic constexpr unsigned {name}_len = sizeof {name};\n")
