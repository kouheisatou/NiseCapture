#include "Frames.hpp"
#include "capture_structs.hpp"
#include "display_structs.hpp"
#include <cassert>
#include <cstdio>
#include <random>
#include <memory>

// The test script extracts the upstream reference conversion functions.
#include "reference.hpp"

static_assert(sizeof(USB5653DSOptimizeCaptureReceived_3D)==frames::maxRaw);
static_assert(sizeof(USB5653DSOptimizeCaptureReceivedExtraHeader)==401*frames::pairColumn);
static_assert(sizeof(USB5653DSOptimizeCaptureReceived)==401*frames::pairColumn-frames::sound);

static void testMode(bool stereo, bool extra) {
    bool both = stereo && !extra;
    size_t wire = both ? sizeof(USB5653DSOptimizeCaptureReceived_3D)
                       : (extra ? sizeof(USB5653DSOptimizeCaptureReceivedExtraHeader) : sizeof(USB5653DSOptimizeCaptureReceived));
    auto source = std::make_unique<CaptureReceived>();
    auto correct = std::make_unique<VideoOutputData>();
    auto decoder = std::make_unique<frames::Decoder>(stereo);
    std::mt19937 rng(467);
    uint16_t lastSample = 0xffff;
    for (unsigned i=0; i<12; i++) {
        auto raw = reinterpret_cast<uint8_t *>(source.get());
        for (size_t k=0; k<wire; ++k) raw[k] = uint8_t(rng());
        // Build a frame with per-column sample counts that include repeats.
        uint16_t column = 0, sample = uint16_t(i*545);
        auto fill = [&](USB3DSOptimizeHeaderSoundData &hs) {
            hs.header_info.magic = 0xcc33;
            hs.header_info.column_info.column_index = column++;
            hs.header_info.column_info.has_extra_header_data_2d_only = extra;
            for (auto &s : hs.samples) {
                s.sample_index = sample & 511;
                if (rng()%3) ++sample;
            }
        };
        if (both) {
            auto &src = source->cypress_optimize_received_565_3d;
            for (auto &c : src.columns_data) {
                fill(c.top_r_screen_column.header_sound);
                fill(c.bot_top_l_screens_column.header_sound);
            }
            fill(src.bottom_only_column.header_sound);
        } else {
            for (auto &c : source->cypress_optimize_received_565.columns_data) fill(c.header_sound);
            if (extra) fill(source->cypress_optimize_received_565_extra_header.columns_data[400].header_sound);
        }
        usb_3ds_optimize_convertVideoToOutput(source.get(),correct.get(),both,stereo,false,false,stereo,false,false);
        int16_t audio[4096];
        uint64_t nSamples;
        if (both) copyAudioOptimize3DS3DLE(audio, nSamples, lastSample, source.get(),false);
        else copyAudioOptimize3DSLE(audio,nSamples,lastSample,source.get(),false,false);
        bool called = false;
        auto check = [&](const uint8_t *b, size_t n) {
            assert(!called); called = true;
            auto p = reinterpret_cast<const uint32_t *>(b);
            assert(p[0]==0x3344534e && p[1]==1 && p[2]==(both?7:5) && p[3]==nSamples*2);
            assert(p[4]==32728 && p[5]==i && p[6]==0 && p[7]==0);
            p += 8;
            auto ref = reinterpret_cast<uint16_t *>(correct->rgb16_video_output_data.screen_data);
            auto compare = [&](int w, int start) {
                for(int y=0;y<240;++y) for(int x=0;x<w;++x) {
                    uint16_t expected = ref[start+(x*240)+(239-y)];
                    assert(*p == frames::bgra(expected));
                    ++p;
                }
            };
            if (both) compare(400, BOT_SIZE_3DS+TOP_SIZE_3DS);
            compare(400, BOT_SIZE_3DS);
            compare(320, 0);
            assert(reinterpret_cast<const uint8_t *>(p)-b + nSamples*2==n);
            assert(!std::memcmp(p, audio, nSamples*2));
            return true;
        };
        // A truncated packet and damaged frame must not leak into output.
        if (i==1) {
            std::vector<uint8_t> bad(raw,raw+wire);
            bad[frames::pairColumn+(both?frames::singleColumn:0)] ^= 127;
            assert(decoder->push(bad.data(),wire-17,check));
            assert(!called);
        }
        for (size_t k=0;k<wire;) {
            size_t len=std::min(wire-k,size_t(rng()%16384+1));
            assert(decoder->push(raw+k,len,check));
            k += len;
        }
        assert(called);
    }
    printf("OK stereo=%d extra=%d, 12 frames, full pixel + PCM comparison\n",stereo,extra);
}

int main() {
    assert(frames::bgra(0xf800)==0xffff0000u && frames::bgra(0x07e0)==0xff00ff00u && frames::bgra(0x001f)==0xff0000ffu);
    testMode(false,false); testMode(false,true); testMode(true,true); testMode(true,false);
}
