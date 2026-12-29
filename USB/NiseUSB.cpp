#include "cypress_optimize_3ds_communications.hpp"
#include <array>
#include <algorithm>
#include <cctype>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstring>
#include <memory>
#include <string>
#include <thread>
#include <unistd.h>

using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;
using Board = cyop_device_usb_device;
using Handle = cy_device_device_handlers;
using Interface = cy_device_usb_device;
static volatile sig_atomic_t finished = 0;
static void stop(int) { finished = 1; }

static int error(int code, const char *text) {
    fprintf(stderr, "%s\n", text);
    return code;
}

// Only the normal, volatile FX2 RAM loader (A0) and the board's capture
// control endpoints are used. Never detach drivers or write to EEPROM.
int cypress_ctrl_out_transfer(Handle *h, const Interface *, uint8_t *b,
                             int n, uint8_t req, uint16_t a, uint16_t index, int *out) {
    if (req != 0xa0 || n < 0 || n > 0xffff || index ||
        !(a + n <= 0x4000 || (a == 0xe600 && n == 1))) return LIBUSB_ERROR_INVALID_PARAM;
    int r = libusb_control_transfer(h->usb_handle, 0x40, req, a, index, b, n, 500);
    if (r < 0) return r;
    *out = r;
    return r == n ? 0 : LIBUSB_ERROR_IO;
}
int cypress_ctrl_bulk_out_transfer(Handle *h, const Interface *d, const uint8_t *b, int n, int *count, int) {
    int r = libusb_bulk_transfer(h->usb_handle, d->ep_ctrl_bulk_out, const_cast<uint8_t *>(b), n, count, 500);
    return r < 0 ? r : *count == n ? 0 : LIBUSB_ERROR_IO;
}
int cypress_ctrl_bulk_in_transfer(Handle *h, const Interface *d, uint8_t *b, int n, int *count, int) {
    return libusb_bulk_transfer(h->usb_handle, d->ep_ctrl_bulk_in, b, n, count, 500);
}
void cypress_pipe_reset_bulk_in(Handle *h, const Interface *d) { libusb_clear_halt(h->usb_handle, d->ep_bulk_in); }
void cypress_pipe_reset_ctrl_bulk_in(Handle *h, const Interface *d, int) { libusb_clear_halt(h->usb_handle, d->ep_ctrl_bulk_in); }
void cypress_pipe_reset_ctrl_bulk_out(Handle *h, const Interface *d, int) { libusb_clear_halt(h->usb_handle, d->ep_ctrl_bulk_out); }

struct USB {
    libusb_context *ctx = nullptr;
    Handle h{};
    bool claimed = false;
    bool started = false;
    const Board *board = nullptr;

    void close() {
        if (!h.usb_handle) return;
        if (started) capture_end(&h, board);
        if (claimed) libusb_release_interface(h.usb_handle, 0);
        libusb_close(h.usb_handle);
        h.usb_handle = nullptr;
        started = claimed = false;
    }
    ~USB() { close(); if (ctx) libusb_exit(ctx); }

    // Match only the blank high-speed FX2 boot descriptor or the running
    // Optimize O3DS descriptor. Refuse an ambiguous set of connected boards.
    int find(bool list, bool waiting = false) {
        libusb_device **all = nullptr;
        ssize_t n = libusb_get_device_list(ctx, &all);
        if (n < 0) return 4;
        libusb_device *match = nullptr;
        int count = 0;
        for (ssize_t i=0; i<n; ++i) {
            libusb_device_descriptor d{};
            if (libusb_get_device_descriptor(all[i], &d) < 0 || d.idVendor != 0x04b4) continue;
            bool boot = d.idProduct == 0x8613 && d.bcdDevice == 0xa001 &&
                        d.bDeviceClass == 255 && d.iSerialNumber == 0 && d.iProduct == 0;
            bool running = d.idProduct == 0x1004 && (d.bcdDevice & 0xff00) == 0xfd00;
            if ((!boot && !running) || (waiting && !running)) continue;
            ++count;
            match = all[i];
            board = GetCyOpDeviceDesc(boot ? 0 : 1);
        }
        int rc = count == 1 ? 0 : 3;
        if (!rc && libusb_get_device_speed(match) < LIBUSB_SPEED_HIGH) rc = 4;
        if (!rc && !list && libusb_open(match, &h.usb_handle) != 0) rc = 4;
        libusb_free_device_list(all, 1);
        if (rc || list) return rc;
        int c = 0;
        if (libusb_get_configuration(h.usb_handle, &c) != 0) return 4;
        if (c != 1 && libusb_set_configuration(h.usb_handle, 1) != 0) return 4;
        if (libusb_claim_interface(h.usb_handle, 0) != 0) return 4;
        claimed = true;
        if (has_to_load_firmware(board) && libusb_set_interface_alt_setting(h.usb_handle, 0, 1) != 0) return 4;
        return 0;
    }

    int connect(bool list) {
        if (libusb_init_context(&ctx, nullptr, 0) < 0) return error(4, "USBを初期化できません。");
        int rc = find(list);
        if (rc == 3) return error(3, "旧3DSの偽トロをUSBに1台だけ接続してください。");
        if (rc) return error(4, "USBを開けません。他のキャプチャアプリを終了して再接続してください。");
        if (list) return error(0, has_to_load_firmware(board) ? "USB FX2を検出しました。旧3DSの接続を確認してください。" : "旧3DS用の偽トロを検出しました。");
        if (has_to_load_firmware(board)) {
            error(0, "旧3DSのUSBキャプチャを起動しています。");
            if (!load_firmware(&h, board, 0)) return error(4, "USBキャプチャの起動に失敗しました。USBを差し直してください。");
            close();
            for (int i=0; i<100 && !finished; ++i) {
                std::this_thread::sleep_for(100ms);
                rc = find(false, true);
                if (!rc) break;
                close();
            }
            if (!h.usb_handle) return error(4, "起動後のUSB機器が見つかりません。USBを差し直してください。");
        }
        return 0;
    }
};

static int stream(USB &, bool, const std::string &);

int main(int argc, const char **argv) {
    signal(SIGINT, stop);
    signal(SIGTERM, stop);
    signal(SIGPIPE, SIG_IGN);
    bool list = false, probe = false, old = false, stereo = true;
    for (int i=1; i<argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--model" && i+1 < argc && std::string(argv[i+1]) == "old") { old = true; ++i; }
        else if (arg == "--list") list = true;
        else if (arg == "--probe") probe = true;
        else if (arg == "--3d") stereo = true;
        else if (arg == "--2d") stereo = false;
        else return error(2, "起動オプションを確認してください。");
    }
    if (!list && !old) return error(2, "旧3DSを指定してください。");
    std::string key;
    if (!probe && !list) {
        if (isatty(STDIN_FILENO)) return error(5, "アプリでプロダクトキーを入力してください。");
        for (int ch; (ch=getchar())!=EOF && ch!='\n'; ) {
            if (std::isspace(ch) || ch == '-') continue;
            if (!std::isalnum(ch) || key.size() == 20) return error(5, "プロダクトキーの形式を確認してください。");
            key.push_back(std::toupper(ch));
        }
        if (key.size() != 20 || !check_key_valid(key, false)) return error(5, "旧3DS用プロダクトキーの20文字を確認してください。");
    }
    USB usb;
    int rc = usb.connect(list);
    if (rc || list || finished) return rc;
    uint64_t id = 0;
    std::string unused;
    if (capture_start(&usb.h, usb.board, true, false, id, unused) < 0 || !id || id == 0x1ffffffffffffffULL)
        return error(4, "旧3DSの基板から応答がありません。電源とUSB接続を確認してください。");
    usb.started = true;
    if (probe) return error(0, "旧3DSキャプチャ基板の応答を確認しました。");
    if (!check_key_matches_device_id(id, key, usb.board)) return error(5, "この基板のプロダクトキーを確認してください。");
    if (finished) return 0;
    return stream(usb, stereo, key);
}
#include "Stream.hpp"
