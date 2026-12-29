#pragma once
#include "Frames.hpp"
#include <cerrno>
#include <fcntl.h>
#include <poll.h>

// Bounded streaming queue. Consume callbacks in submission order, even when
// the USB stack delivers completions out of order. No extra event thread.
struct Reads {
    static constexpr size_t count = 64;
    static constexpr size_t chunk = 0x4000;
    struct Read {
        libusb_transfer *transfer = nullptr;
        bool busy = false;
        std::array<uint8_t,chunk> bytes;
    };
    std::array<Read,count> requests;
    USB &usb;
    explicit Reads(USB &connection): usb(connection) {}
    static void LIBUSB_CALL complete(libusb_transfer *t) {
        static_cast<Read *>(t->user_data)->busy = false;
    }
    static bool submit(Read &r) {
        if (libusb_submit_transfer(r.transfer) < 0) return false;
        r.busy = true;
        return true;
    }
    bool start() {
        for (Read &r : requests) {
            r.transfer = libusb_alloc_transfer(0);
            if (!r.transfer) return false;
            libusb_fill_bulk_transfer(r.transfer, usb.h.usb_handle, usb.board->usb_device_info.ep_bulk_in,
                                      r.bytes.data(), int(r.bytes.size()), complete, &r, 0);
            if (!submit(r)) return false;
        }
        return true;
    }
    bool pollEvents() {
        timeval tv{0,20000};
        int rc = libusb_handle_events_timeout_completed(usb.ctx, &tv, nullptr);
        return rc == 0 || rc == LIBUSB_ERROR_INTERRUPTED;
    }
    ~Reads() {
        for (Read &r : requests) if (r.busy) libusb_cancel_transfer(r.transfer);
        for (Read &r : requests) {
            while (r.busy) pollEvents();
            if (r.transfer) libusb_free_transfer(r.transfer);
        }
    }
};

static bool sendPacket(const uint8_t *data, size_t length) {
    auto deadline = Clock::now()+2s;
    while (length && !finished) {
        ssize_t n = write(STDOUT_FILENO, data, length);
        if (n > 0) { data += n; length -= n; continue; }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && errno == EAGAIN && Clock::now()<deadline) {
            pollfd fd{STDOUT_FILENO,POLLOUT,0};
            poll(&fd, 1, 40);
            continue;
        }
        return false;
    }
    return !finished;
}

static int stream(USB &usb, bool stereo, const std::string &key) {
    int flags = fcntl(STDOUT_FILENO,F_GETFL);
    if (flags != -1) fcntl(STDOUT_FILENO,F_SETFL,flags|O_NONBLOCK);
    auto decoder = std::make_unique<frames::Decoder>(stereo);
    auto reads = std::make_unique<Reads>(usb);
    CaptureOptimizeOldFirmwareConfig parameters{};
    if (!reads->start() || StartCaptureDma(&usb.h, usb.board, false, stereo, &parameters, key)<0)
        return error(6, "映像を開始できません。USB接続を確認してください。");
    error(0, "映像を待っています。");
    auto deadline = Clock::now()+8s;
    size_t next=0;
    bool delivered = false;
    auto emit = [&](const uint8_t *data, size_t n) {
        if (!delivered) error(0, "旧3DSの映像を受信しています。");
        delivered = true;
        deadline = Clock::now()+5s;
        return sendPacket(data, n);
    };
    while (!finished) {
        if (!reads->pollEvents()) return error(6,"USBの受信に失敗しました。");
        if (Clock::now() > deadline) return error(6, "映像信号がありません。3DSを開き、電源を確認してください。");
        while (!finished && !reads->requests[next].busy) {
            auto &r = reads->requests[next];
            if (r.transfer->status != LIBUSB_TRANSFER_COMPLETED)
                return error(6,"USBの接続が切れました。再接続してください。");
            if (!decoder->push(r.bytes.data(), size_t(r.transfer->actual_length), emit))
                return finished ? 0 : error(6,"映像の出力が停止しました。");
            if (!Reads::submit(r)) return error(6,"USBの受信を再開できません。");
            next = (next+1) % Reads::count;
        }
    }
    return 0;
}
