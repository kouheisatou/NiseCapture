#pragma once
#include <array>
#include <cstdint>
#include <cstring>
#include <vector>

// Optimize original 3DS RGB565. Layout follows cc3dsfs
// cypress_optimize_3ds_acquisition.cpp and conversions.cpp (see THIRD_PARTY.md).
// Header fields and BGRA pixels are little endian on macOS arm64.
namespace frames {
constexpr size_t h = 240, upper = 400, lower = 320;
constexpr size_t sound = 16, pairColumn = sound+h*4, singleColumn = sound+h*2;
constexpr size_t pixels = (upper*2+lower)*h;
constexpr size_t maxRaw = upper*(pairColumn+singleColumn)+pairColumn;
constexpr size_t header = 8, maxAudioWords = (2*upper+1)*2;
constexpr uint32_t rate = 32728;
inline uint16_t le(const uint8_t *p) { return p[0] | uint16_t(p[1]) << 8; }
inline uint32_t bgra(uint16_t p) {
    uint32_t b = p & 31, g = (p >> 5) & 63, r = p >> 11;
    b = (b<<3) | (b>>2); g = (g<<2) | (g>>4); r = (r<<3) | (r>>2);
    return 0xff000000u | (r<<16) | (g<<8) | b;
}
inline bool isHeader(const uint8_t *p, size_t n) {
    return le(p) == 0xcc33 && (le(p+2) & 1023) == n;
}

struct Decoder {
    bool stereo;
    uint32_t sequence = 0;
    int lastSample = -1;
    std::vector<uint8_t> input;
    std::array<uint32_t, header+pixels+maxAudioWords> packet;
    explicit Decoder(bool enableStereo): stereo(enableStereo) { input.reserve(maxRaw+65536); }

    // Check every column identifier before exposing any video or audio.
    static bool valid(const uint8_t *p, bool right, bool extra) {
        size_t idx = 0;
        for (size_t x=0; x<upper; ++x) {
            if (right) {
                if (!isHeader(p, idx++)) return false;
                p += singleColumn;
            }
            if (!isHeader(p, idx++)) return false;
            p += pairColumn;
        }
        return (!right && !extra) || isHeader(p, idx);
    }

    void soundData(const uint8_t *p, uint32_t *&dst) {
        // The board repeats samples inside its 512-position circular buffer.
        for (int i=0; i<2; ++i) {
            const auto *s = p+4+i*6;
            int index = le(s) & 511;
            if (index == lastSample) continue;
            *dst++ = le(s+4) | (uint32_t(le(s+2)) << 16);
            lastSample = index;
        }
    }
    size_t decode(const uint8_t *p, bool right, bool extra) {
        uint32_t *leftPixels = packet.data()+header;
        uint32_t *rightPixels = leftPixels+upper*h;
        uint32_t *bottom = rightPixels+(right ? upper*h : 0);
        uint32_t *audio = bottom+lower*h;
        uint32_t *end = audio;
        // cc3dsfs sets is_second_top_screen_right=false for this board.
        // Its first packed upper plane shares the lower transfer. The
        // second plane (a standalone column) is displayed as the left eye.
        auto *paired = right ? rightPixels : leftPixels;
        // USB columns run bottom to top. Send upright rows to AVFoundation.
        for (size_t x=0; x<upper; ++x) {
            if (right) {
                soundData(p, end);
                for (size_t y=0; y<h; ++y)
                    leftPixels[(h-1-y)*upper+x] = bgra(le(p+sound+y*2));
                p += singleColumn;
            }
            soundData(p, end);
            // Misaligned lower LCD columns wrap at the edge of the transfer.
            int bx = -1;
            if (extra) {
                if (x == 78) bx = 319;
                if (x >= 81) bx = int(x)-81;
            } else {
                if (x == 80) bx = 318;
                if (x >= 82) bx = int(x)-82;
            }
            for (size_t y=0; y<h; ++y) {
                const uint8_t *v = p+sound+y*4;
                paired[(h-1-y)*upper+x] = bgra(le(v+2));
                if (bx >= 0) bottom[(h-1-y)*lower+bx] = bgra(le(v));
            }
            p += pairColumn;
        }
        if (right || extra) { soundData(p, end); p += sound; }
        if (!extra) {
            for (size_t y=0; y<h; ++y) bottom[(h-1-y)*lower+319] = bgra(le(p+y*4));
        }
        uint32_t fields[] = {0x3344534e, 1, right ? 7u : 5u, uint32_t((end-audio)*4),
                             rate, sequence++, 0, 0};
        std::memcpy(packet.data(), fields, sizeof fields);
        return size_t(end-packet.data()) * 4;
    }

    template<class Sink>
    bool push(const uint8_t *p, size_t n, Sink &&emit) {
        input.insert(input.end(), p, p+n);
        size_t at=0;
        while (input.size()-at >= 4) {
            const auto *f = input.data()+at;
            if (!isHeader(f, 0)) { ++at; continue; }
            // In 2D-only mode the last paired column has its own header.
            const bool extra = le(f+2) & 0x8000;
            const bool right = stereo && !extra;
            const size_t bytes = upper*(pairColumn+(right ? singleColumn : 0)) +
                                 ((right || extra) ? pairColumn : pairColumn-sound);
            if (input.size()-at < bytes) break;
            if (!valid(f,right,extra)) { ++at; continue; }
            auto size = decode(f, right, extra);
            if (!emit(reinterpret_cast<const uint8_t *>(packet.data()), size)) return false;
            at += bytes;
        }
        if (at) input.erase(input.begin(), input.begin()+at);
        return true;
    }
};
}
