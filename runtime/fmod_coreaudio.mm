#import <AudioToolbox/AudioToolbox.h>
#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include <cstdio>
#include <cstring>
#include <cmath>
#include <vector>
#include <string>
#include <mutex>
#include <algorithm>
#include <unordered_map>
#include <chrono>
#include <cstdlib>
#include <thread>
#include <atomic>
#include <deque>
#include <condition_variable>
#include <time.h>

extern bool g_scit_prof_frames;
extern std::atomic<uint64_t> g_scit_prof_fmod_ns;

// FMOD flags
static constexpr uint32_t FMOD_LOOP_OFF          = 0x00000001u;
static constexpr uint32_t FMOD_LOOP_NORMAL       = 0x00000002u;
static constexpr uint32_t FMOD_CREATESTREAM      = 0x00000080u;
static constexpr uint32_t FMOD_OPENMEMORY        = 0x00000800u;
static constexpr uint32_t FMOD_OPENMEMORY_POINT  = 0x10000000u;

struct FmodSound {
    std::string name;
    std::vector<float> pcm; // interleaved stereo 44100Hz float32
    uint32_t mode = FMOD_LOOP_OFF;
    uint32_t sample_rate = 44100;
    uint32_t length_samples = 0;
    uint32_t guest_handle = 0;
    bool decoding = false;
};

struct FmodChannelGroup {
    std::string name;
    float volume = 1.0f;
    float pitch = 1.0f;
    bool mute = false;
    bool paused = false;
    uint32_t user_data = 0;
    uint32_t guest_handle = 0;
};

struct FmodChannel {
    FmodSound* sound = nullptr;
    FmodChannelGroup* group = nullptr;
    double play_pos = 0.0;
    float volume = 1.0f;
    float pitch = 1.0f;
    float pan = 0.0f;
    float frequency = 44100.0f;
    bool paused = false;
    bool mute = false;
    bool playing = false;
    bool looping = false;
    uint32_t mode = 0;
    uint32_t user_data = 0;
    uint32_t callback_va = 0;
    float pos[3] = {0, 0, 0};
    float min_dist = 1.0f, max_dist = 1000.0f;
    uint32_t guest_handle = 0;
};

struct FmodAudioState {
    std::mutex mtx;
    AudioQueueRef queue = nullptr;
    AudioQueueBufferRef bufs[3] = {};
    uint64_t dsp_clock = 0;

    // File system callbacks registered by the game
    uint32_t cb_open = 0;
    uint32_t cb_close = 0;
    uint32_t cb_read = 0;
    uint32_t cb_seek = 0;

    float listener_pos[3] = {0, 0, 0};
    FmodChannelGroup* master_group = nullptr;
    std::unordered_map<uint32_t, FmodSound*> sounds;
    std::unordered_map<uint32_t, FmodChannelGroup*> groups;
    std::unordered_map<uint32_t, FmodChannel*> channels;
    uint32_t studio_handle = 0;
    uint32_t sys_handle = 0;
};

static FmodAudioState g_fmod;

// --- AudioToolbox in-memory WAV/MP3 decoder -> 44.1kHz Stereo Float32 ---
struct MemAudioRead {
    const uint8_t* data;
    size_t size;
};

static OSStatus mem_audio_read_proc(void* client, SInt64 pos, UInt32 req_cnt, void* buf, UInt32* actual_cnt) {
    MemAudioRead* mr = (MemAudioRead*)client;
    if (pos < 0 || (size_t)pos >= mr->size) { *actual_cnt = 0; return noErr; }
    size_t avail = mr->size - (size_t)pos;
    UInt32 n = (UInt32)std::min<size_t>(avail, req_cnt);
    std::memcpy(buf, mr->data + pos, n);
    *actual_cnt = n;
    return noErr;
}
static SInt64 mem_audio_size_proc(void* client) {
    return (SInt64)((MemAudioRead*)client)->size;
}

// Fast path for uncompressed 8/16-bit PCM WAV (any sample rate, mono or stereo)
static bool try_fast_decode_pcm_wav(const uint8_t* data, size_t size, std::vector<float>& out_pcm) {
    if (!data || size < 44) return false;
    if (std::memcmp(data, "RIFF", 4) != 0 || std::memcmp(data + 8, "WAVE", 4) != 0) return false;
    uint16_t audio_fmt = 0, ch = 0, bits = 0;
    uint32_t rate = 0;
    const uint8_t* pcm_ptr = nullptr;
    uint32_t pcm_bytes = 0;
    size_t pos = 12;
    while (pos + 8 <= size) {
        uint32_t csz = 0;
        std::memcpy(&csz, data + pos + 4, 4);
        if (pos + 8 + csz > size) break;
        if (std::memcmp(data + pos, "fmt ", 4) == 0 && csz >= 16) {
            std::memcpy(&audio_fmt, data + pos + 8, 2);
            std::memcpy(&ch,        data + pos + 10, 2);
            std::memcpy(&rate,      data + pos + 12, 4);
            std::memcpy(&bits,      data + pos + 22, 2);
        } else if (std::memcmp(data + pos, "data", 4) == 0) {
            pcm_ptr = data + pos + 8;
            pcm_bytes = csz;
            break;
        }
        pos += 8 + csz + (csz & 1u);
    }
    if (audio_fmt != 1 || (bits != 16 && bits != 8) || (ch != 1 && ch != 2) || rate < 8000 || rate > 96000) return false;
    uint32_t bpf = (uint32_t)ch * (bits / 8u);
    if (!pcm_ptr || pcm_bytes < bpf) return false;
    uint32_t in_frames = pcm_bytes / bpf;

    auto read_sample = [&](uint32_t frame, uint32_t c) -> float {
        if (bits == 16) {
            int16_t v;
            std::memcpy(&v, pcm_ptr + ((size_t)frame * ch + c) * 2u, 2);
            return (float)v * (1.0f / 32768.0f);
        }
        return ((float)pcm_ptr[(size_t)frame * ch + c] - 128.0f) * (1.0f / 128.0f);
    };

    if (rate == 44100 && bits == 16) {
        out_pcm.resize((size_t)in_frames * 2u);
        const int16_t* s = (const int16_t*)pcm_ptr;
        constexpr float kInv = 1.0f / 32768.0f;
        if (ch == 2) {
            for (uint32_t i = 0; i < in_frames * 2u; i++) out_pcm[i] = (float)s[i] * kInv;
        } else {
            for (uint32_t i = 0; i < in_frames; i++) {
                float v = (float)s[i] * kInv;
                out_pcm[i * 2 + 0] = v;
                out_pcm[i * 2 + 1] = v;
            }
        }
        return true;
    }

    uint32_t out_frames = (uint32_t)std::max<uint64_t>(1u, ((uint64_t)in_frames * 44100u + rate / 2u) / rate);
    out_pcm.resize((size_t)out_frames * 2u);
    double step = (double)rate / 44100.0;
    for (uint32_t i = 0; i < out_frames; i++) {
        double src_pos = (double)i * step;
        uint32_t idx0 = (uint32_t)src_pos;
        if (idx0 >= in_frames) idx0 = in_frames - 1;
        uint32_t idx1 = (idx0 + 1 < in_frames) ? (idx0 + 1) : idx0;
        float frac = (float)(src_pos - (double)idx0);
        float l = read_sample(idx0, 0) * (1.0f - frac) + read_sample(idx1, 0) * frac;
        float r = (ch == 2) ? (read_sample(idx0, 1) * (1.0f - frac) + read_sample(idx1, 1) * frac) : l;
        out_pcm[i * 2 + 0] = l;
        out_pcm[i * 2 + 1] = r;
    }
    return true;
}

static void decode_audio_async_into_sound(FmodSound* snd, const uint8_t* raw_ptr, size_t raw_size);

struct AudioDecodeJob {
    FmodSound* snd = nullptr;
    std::vector<uint8_t> raw;
    uint32_t guest_va = 0; // if non-zero, owns guest heap buffer freed after decode (zero-copy!)
    uint32_t guest_sz = 0;
};
static std::mutex g_decode_mtx;
static std::condition_variable g_decode_cv;
static std::deque<AudioDecodeJob> g_decode_queue;
static bool g_decode_worker_started = false;

static void start_decode_worker_locked() {
    if (g_decode_worker_started) return;
    g_decode_worker_started = true;
    std::thread([]() {
        while (true) {
            AudioDecodeJob job;
            {
                std::unique_lock<std::mutex> ul(g_decode_mtx);
                g_decode_cv.wait(ul, [] { return !g_decode_queue.empty(); });
                job = std::move(g_decode_queue.front());
                g_decode_queue.pop_front();
            }
            if (job.guest_va) {
                decode_audio_async_into_sound(job.snd, (const uint8_t*)MEM_PTR(job.guest_va), job.guest_sz);
                guest_free(job.guest_va);
            } else {
                decode_audio_async_into_sound(job.snd, job.raw.data(), job.raw.size());
            }
        }
    }).detach();
}

static void enqueue_audio_decode(FmodSound* snd, std::vector<uint8_t>&& raw) {
    std::lock_guard<std::mutex> lk(g_decode_mtx);
    start_decode_worker_locked();
    AudioDecodeJob job;
    job.snd = snd;
    job.raw = std::move(raw);
    g_decode_queue.push_back(std::move(job));
    g_decode_cv.notify_one();
}

static void enqueue_audio_decode_guest(FmodSound* snd, uint32_t guest_va, uint32_t guest_sz) {
    std::lock_guard<std::mutex> lk(g_decode_mtx);
    start_decode_worker_locked();
    AudioDecodeJob job;
    job.snd = snd;
    job.guest_va = guest_va;
    job.guest_sz = guest_sz;
    g_decode_queue.push_back(std::move(job));
    g_decode_cv.notify_one();
}

static void decode_audio_async_into_sound(FmodSound* snd, const uint8_t* raw_ptr, size_t raw_size) {
    if (!snd || !raw_ptr || raw_size < 16) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        if (snd) snd->decoding = false;
        return;
    }
    // Fast inline PCM WAV decode on background thread (avoids ExtAudioFile overhead for WAV SFX!)
    std::vector<float> fast_pcm;
    if (try_fast_decode_pcm_wav(raw_ptr, raw_size, fast_pcm)) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        snd->pcm = std::move(fast_pcm);
        snd->length_samples = (uint32_t)(snd->pcm.size() / 2);
        snd->decoding = false;
        return;
    }
    MemAudioRead mr{raw_ptr, raw_size};
    AudioFileID afid = nullptr;
    AudioFileTypeID hint = 0;
    if (std::memcmp(raw_ptr, "RIFF", 4) == 0) hint = kAudioFileWAVEType;
    else if (std::memcmp(raw_ptr, "ID3", 3) == 0 || (raw_ptr[0] == 0xFF && (raw_ptr[1] & 0xE0) == 0xE0)) hint = kAudioFileMP3Type;

    OSStatus st = AudioFileOpenWithCallbacks(&mr, mem_audio_read_proc, nullptr, mem_audio_size_proc, nullptr, hint, &afid);
    if (st != noErr || !afid) {
        st = AudioFileOpenWithCallbacks(&mr, mem_audio_read_proc, nullptr, mem_audio_size_proc, nullptr, 0, &afid);
    }
    if (st != noErr || !afid) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        snd->decoding = false;
        return;
    }
    ExtAudioFileRef ext = nullptr;
    st = ExtAudioFileWrapAudioFileID(afid, false, &ext);
    if (st != noErr || !ext) {
        AudioFileClose(afid);
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        snd->decoding = false;
        return;
    }

    AudioStreamBasicDescription dst_fmt = {};
    dst_fmt.mSampleRate = 44100.0;
    dst_fmt.mFormatID = kAudioFormatLinearPCM;
    dst_fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    dst_fmt.mBitsPerChannel = 32;
    dst_fmt.mChannelsPerFrame = 2;
    dst_fmt.mBytesPerFrame = 8;
    dst_fmt.mFramesPerPacket = 1;
    dst_fmt.mBytesPerPacket = 8;
    ExtAudioFileSetProperty(ext, kExtAudioFileProperty_ClientDataFormat, sizeof(dst_fmt), &dst_fmt);

    // Pre-reserve output PCM capacity so appending chunks never triggers a giant realloc while holding g_fmod.mtx
    {
        SInt64 src_frames = 0;
        UInt32 prop_sz = sizeof(src_frames);
        AudioStreamBasicDescription src_fmt = {};
        UInt32 fmt_sz = sizeof(src_fmt);
        if (ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileLengthFrames, &prop_sz, &src_frames) == noErr && src_frames > 0) {
            double ratio = 1.0;
            if (ExtAudioFileGetProperty(ext, kExtAudioFileProperty_FileDataFormat, &fmt_sz, &src_fmt) == noErr && src_fmt.mSampleRate > 0) {
                ratio = 44100.0 / src_fmt.mSampleRate;
            }
            size_t est_frames = (size_t)((double)src_frames * ratio) + 32768u;
            if (est_frames > 44100u * 600u) est_frames = 44100u * 600u;
            std::lock_guard<std::mutex> lk(g_fmod.mtx);
            snd->pcm.reserve(est_frames * 2u);
        }
    }

    const UInt32 kChunkFrames = 16384; // ~0.37s per chunk
    std::vector<float> tmp(kChunkFrames * 2);
    size_t total_frames = 0;
    while (true) {
        AudioBufferList abl;
        abl.mNumberBuffers = 1;
        abl.mBuffers[0].mNumberChannels = 2;
        abl.mBuffers[0].mDataByteSize = kChunkFrames * 8;
        abl.mBuffers[0].mData = tmp.data();
        UInt32 frames = kChunkFrames;
        st = ExtAudioFileRead(ext, &frames, &abl);
        if (st != noErr || frames == 0) break;
        {
            std::lock_guard<std::mutex> lk(g_fmod.mtx);
            snd->pcm.insert(snd->pcm.end(), tmp.begin(), tmp.begin() + frames * 2);
            snd->length_samples = (uint32_t)(snd->pcm.size() / 2);
        }
        total_frames += frames;
        if (total_frames > 44100u * 600u) break;
    }

    ExtAudioFileDispose(ext);
    AudioFileClose(afid);
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        snd->decoding = false;
    }
}

// --- CoreAudio AudioQueue Mixer Callback ---
static void audio_queue_cb(void* userdata, AudioQueueRef q, AudioQueueBufferRef buf) {
    (void)userdata;
    UInt32 frames = buf->mAudioDataBytesCapacity / 8;
    float* out = (float*)buf->mAudioData;
    std::memset(out, 0, frames * 8);

    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        g_fmod.dsp_clock += frames;
        float master_vol = (g_fmod.master_group && !g_fmod.master_group->mute) ? g_fmod.master_group->volume : 0.0f;
        bool master_paused = g_fmod.master_group && g_fmod.master_group->paused;

        if (!master_paused && master_vol > 0.0001f) {
            for (auto& kv : g_fmod.channels) {
                FmodChannel* ch = kv.second;
                if (!ch || !ch->playing || ch->paused || ch->mute || !ch->sound) continue;
                if (ch->sound->pcm.empty()) {
                    if (!ch->sound->decoding) ch->playing = false;
                    continue;
                }
                float gvol = 1.0f;
                if (ch->group) {
                    if (ch->group->mute || ch->group->paused) continue;
                    gvol = ch->group->volume;
                }
                float vol = ch->volume * gvol * master_vol;
                if (vol <= 0.0001f) continue;

                float pan_l = std::min(1.0f, 1.0f - ch->pan);
                float pan_r = std::min(1.0f, 1.0f + ch->pan);
                double step = std::clamp((double)ch->pitch * ((double)ch->frequency / 44100.0), 0.1, 4.0);
                const float* src = ch->sound->pcm.data();
                size_t total = ch->sound->length_samples;

                for (UInt32 i = 0; i < frames; i++) {
                    size_t idx = (size_t)ch->play_pos;
                    if (idx >= total) {
                        if (ch->sound->decoding) {
                            break; // wait for next async-decoded audio chunk
                        } else if (ch->looping) {
                            ch->play_pos = std::fmod(ch->play_pos, (double)total);
                            idx = (size_t)ch->play_pos;
                        } else {
                            ch->playing = false;
                            break;
                        }
                    }
                    out[i * 2 + 0] += src[idx * 2 + 0] * vol * pan_l;
                    out[i * 2 + 1] += src[idx * 2 + 1] * vol * pan_r;
                    ch->play_pos += step;
                }
            }
        }
    }

    // Soft clamp
    for (UInt32 i = 0; i < frames * 2; i++) {
        out[i] = std::clamp(out[i], -1.0f, 1.0f);
    }
    buf->mAudioDataByteSize = frames * 8;
    AudioQueueEnqueueBuffer(q, buf, 0, nullptr);
}

static void fmod_start_coreaudio() {
    if (g_fmod.queue) return;
    AudioStreamBasicDescription fmt = {};
    fmt.mSampleRate = 44100.0;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    fmt.mBitsPerChannel = 32;
    fmt.mChannelsPerFrame = 2;
    fmt.mBytesPerFrame = 8;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerPacket = 8;

    OSStatus st = AudioQueueNewOutput(&fmt, audio_queue_cb, nullptr, nullptr, nullptr, 0, &g_fmod.queue);
    if (st != noErr || !g_fmod.queue) {
        std::fprintf(stderr, "[fmod_coreaudio] AudioQueueNewOutput failed (%d)\n", (int)st);
        return;
    }
    for (int i = 0; i < 3; i++) {
        AudioQueueAllocateBuffer(g_fmod.queue, 2048 * 8, &g_fmod.bufs[i]);
        g_fmod.bufs[i]->mAudioDataByteSize = 2048 * 8;
        std::memset(g_fmod.bufs[i]->mAudioData, 0, 2048 * 8);
        AudioQueueEnqueueBuffer(g_fmod.queue, g_fmod.bufs[i], 0, nullptr);
    }
    AudioQueueStart(g_fmod.queue, nullptr);
    std::printf("[fmod_coreaudio] Started native CoreAudio mixer (44100Hz Stereo Float32)\n");
}

// Helper to load audio bytes using the game's custom FMOD filesystem callbacks or memory/disk.
// When out_guest_va is set, ownership of the guest heap buffer transfers directly to the async decode worker (zero-copy!).
static bool fmod_load_sound_bytes(CpuCtx* ctx, uint32_t name_or_data, uint32_t mode, uint32_t exinfo,
                                  std::vector<uint8_t>& out_bytes, uint32_t& out_guest_va, uint32_t& out_guest_sz,
                                  std::string& out_name) {
    out_guest_va = 0;
    out_guest_sz = 0;
    if ((mode & FMOD_OPENMEMORY) || (mode & FMOD_OPENMEMORY_POINT)) {
        uint32_t len = exinfo ? MEM32(exinfo + 4) : 0; // FMOD_CREATESOUNDEXINFO::length at +4
        if (name_or_data && len > 0 && len < (64u << 20)) {
            out_bytes.resize(len);
            std::memcpy(out_bytes.data(), MEM_PTR(name_or_data), len);
            out_name = "<memory>";
            return true;
        }
        return false;
    }

    out_name = guest_read_cstr(name_or_data);
    if (g_fmod.cb_open && g_fmod.cb_read && g_fmod.cb_close) {
        uint32_t scratch = guest_alloc(64, 16);
        uint32_t sz_va = scratch + 0;
        uint32_t h_va  = scratch + 4;
        uint32_t br_va = scratch + 8;
        MEM32(sz_va) = 0; MEM32(h_va) = 0; MEM32(br_va) = 0;
        uint32_t r = call_guest_stdcall(ctx, g_fmod.cb_open, {name_or_data, sz_va, h_va, 0});
        uint32_t fsz = MEM32(sz_va);
        uint32_t fh  = MEM32(h_va);
        if (r == 0 && fh && fsz > 0 && fsz < (64u << 20)) {
            uint32_t buf_va = guest_alloc(fsz, 16, false);
            if (buf_va) {
                uint32_t total = 0;
                while (total < fsz) {
                    MEM32(br_va) = 0;
                    uint32_t rr = call_guest_stdcall(ctx, g_fmod.cb_read, {fh, buf_va + total, fsz - total, br_va, 0});
                    uint32_t got = MEM32(br_va);
                    total += got;
                    if (got == 0 || rr != 0) break;
                }
                if (total > 0) {
                    // Transfer guest buffer directly to async worker (zero 36.7MB host copy!)
                    out_guest_va = buf_va;
                    out_guest_sz = total;
                } else {
                    guest_free(buf_va);
                }
            }
            call_guest_stdcall(ctx, g_fmod.cb_close, {fh, 0});
        }
        guest_free(scratch);
        if (out_guest_va) return true;
    }

    // Fallback: read from host path
    std::string hp = win_path_to_host(out_name);
    FILE* f = std::fopen(hp.c_str(), "rb");
    if (!f) return false;
    std::fseek(f, 0, SEEK_END);
    size_t sz = (size_t)std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    out_bytes.resize(sz);
    std::fread(out_bytes.data(), 1, sz, f);
    std::fclose(f);
    return !out_bytes.empty();
}

// --- FMOD Studio (6 methods) ---
static void fmod_studio_create(CpuCtx* ctx) {
    uint32_t out_pp = stack_arg(ctx, 0);
    if (!g_fmod.studio_handle) {
        g_fmod.studio_handle = guest_alloc_static(32);
        g_fmod.sys_handle    = guest_alloc_static(32);
        g_fmod.master_group  = new FmodChannelGroup();
        g_fmod.master_group->name = "master";
        g_fmod.master_group->guest_handle = guest_alloc_static(32);
        g_fmod.groups[g_fmod.master_group->guest_handle] = g_fmod.master_group;
    }
    if (out_pp) MEM32(out_pp) = g_fmod.studio_handle;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_studio_init(CpuCtx* ctx) {
    fmod_start_coreaudio();
    ret_stdcall(ctx, 5, 0);
}
static void fmod_studio_getLowLevel(CpuCtx* ctx) {
    uint32_t out_pp = stack_arg(ctx, 1);
    if (out_pp) MEM32(out_pp) = g_fmod.sys_handle;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_studio_update(CpuCtx* ctx)      { ret_stdcall(ctx, 1, 0); }
static void fmod_studio_release(CpuCtx* ctx) {
    if (g_fmod.queue) {
        AudioQueueStop(g_fmod.queue, true);
        AudioQueueDispose(g_fmod.queue, false);
        g_fmod.queue = nullptr;
    }
    ret_stdcall(ctx, 1, 0);
}
static void fmod_studio_setListener(CpuCtx* ctx) {
    uint32_t attr = stack_arg(ctx, 2);
    if (attr) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        g_fmod.listener_pos[0] = MEMF32(attr + 0);
        g_fmod.listener_pos[1] = MEMF32(attr + 4);
        g_fmod.listener_pos[2] = MEMF32(attr + 8);
    }
    ret_stdcall(ctx, 3, 0);
}

// --- FMOD Low-Level System / Sound / ChannelControl / Channel / Group / DSP (51 methods) ---
static void fmod_sys_setFileSystem(CpuCtx* ctx) {
    // (this, useropen, userclose, userread, userseek, userasyncread, userasynccancel, blockalign) = 8 args
    g_fmod.cb_open  = stack_arg(ctx, 1);
    g_fmod.cb_close = stack_arg(ctx, 2);
    g_fmod.cb_read  = stack_arg(ctx, 3);
    g_fmod.cb_seek  = stack_arg(ctx, 4);
    std::printf("[fmod_coreaudio] setFileSystem open=0x%08X read=0x%08X close=0x%08X\n", g_fmod.cb_open, g_fmod.cb_read, g_fmod.cb_close);
    ret_stdcall(ctx, 8, 0);
}
static void fmod_sys_createSound(CpuCtx* ctx) {
    // (this, name_or_data, mode, exinfo, sound**) = 5 args
    uint64_t fm_t0 = g_scit_prof_frames ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    uint32_t nd = stack_arg(ctx, 1), mode = stack_arg(ctx, 2), ex = stack_arg(ctx, 3), out_pp = stack_arg(ctx, 4);
    std::vector<uint8_t> raw;
    uint32_t guest_va = 0, guest_sz = 0;
    std::string nm;
    FmodSound* snd = new FmodSound();
    snd->mode = mode;
    snd->guest_handle = guest_alloc(32, 16);
    bool async_decode = false;
    if (fmod_load_sound_bytes(ctx, nd, mode, ex, raw, guest_va, guest_sz, nm)) {
        snd->name = nm;
        if (!guest_va && !(mode & FMOD_CREATESTREAM) && raw.size() <= (16u << 10) && try_fast_decode_pcm_wav(raw.data(), raw.size(), snd->pcm)) {
            snd->length_samples = (uint32_t)(snd->pcm.size() / 2);
        } else {
            // Decode all larger WAV/MP3/streamed audio asynchronously on the persistent worker thread (0ms main-thread hitch!)
            snd->decoding = true;
            async_decode = true;
        }
    }
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        g_fmod.sounds[snd->guest_handle] = snd;
    }
    if (async_decode) {
        if (mode & FMOD_CREATESTREAM) {
            std::printf("[fmod_coreaudio] Streaming '%s' (%u bytes) on background thread\n",
                        snd->name.c_str(), guest_va ? guest_sz : (uint32_t)raw.size());
        }
        if (guest_va) enqueue_audio_decode_guest(snd, guest_va, guest_sz);
        else enqueue_audio_decode(snd, std::move(raw));
    }
    if (fm_t0) {
        g_scit_prof_fmod_ns.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - fm_t0, std::memory_order_relaxed);
    }
    if (out_pp) MEM32(out_pp) = snd->guest_handle;
    ret_stdcall(ctx, 5, 0);
}
static void fmod_sys_playSound(CpuCtx* ctx) {
    // (this, sound, channelgroup, paused, channel**) = 5 args
    uint32_t sh = stack_arg(ctx, 1), gh = stack_arg(ctx, 2), paused = stack_arg(ctx, 3), out_ch = stack_arg(ctx, 4);
    FmodChannel* ch = new FmodChannel();
    ch->guest_handle = guest_alloc(32, 16);
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        auto sit = g_fmod.sounds.find(sh);
        if (sit != g_fmod.sounds.end()) {
            ch->sound = sit->second;
            ch->mode = ch->sound->mode;
            ch->looping = (ch->mode & FMOD_LOOP_NORMAL) != 0;
        }
        auto git = g_fmod.groups.find(gh);
        ch->group = (git != g_fmod.groups.end()) ? git->second : g_fmod.master_group;
        ch->paused = (paused != 0);
        ch->playing = (ch->sound != nullptr && (ch->sound->length_samples > 0 || ch->sound->decoding));
        // Periodically prune finished non-looping channels so the CoreAudio mixer stays fast over long sessions
        if (g_fmod.channels.size() > 96) {
            for (auto it = g_fmod.channels.begin(); it != g_fmod.channels.end() && g_fmod.channels.size() > 48; ) {
                if (!it->second->playing && !it->second->looping) {
                    delete it->second;
                    it = g_fmod.channels.erase(it);
                } else {
                    ++it;
                }
            }
        }
        g_fmod.channels[ch->guest_handle] = ch;
    }
    if (out_ch) MEM32(out_ch) = ch->guest_handle;
    ret_stdcall(ctx, 5, 0);
}
static void fmod_sys_createChannelGroup(CpuCtx* ctx) {
    std::string nm = guest_read_cstr(stack_arg(ctx, 1));
    uint32_t out = stack_arg(ctx, 2);
    FmodChannelGroup* g = new FmodChannelGroup();
    g->name = nm;
    g->guest_handle = guest_alloc(32, 16);
    { std::lock_guard<std::mutex> lk(g_fmod.mtx); g_fmod.groups[g->guest_handle] = g; }
    if (out) MEM32(out) = g->guest_handle;
    ret_stdcall(ctx, 3, 0);
}
static void fmod_sys_getMasterChannelGroup(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 1);
    if (out && g_fmod.master_group) MEM32(out) = g_fmod.master_group->guest_handle;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_sys_getSoftwareFormat(CpuCtx* ctx) {
    uint32_t sr = stack_arg(ctx, 1), sm = stack_arg(ctx, 2), raw = stack_arg(ctx, 3);
    if (sr) MEM32(sr) = 44100;
    if (sm) MEM32(sm) = 3; // STEREO
    if (raw) MEM32(raw) = 2;
    ret_stdcall(ctx, 4, 0);
}
static void fmod_sys_getDSPBufferSize(CpuCtx* ctx) {
    uint32_t bl = stack_arg(ctx, 1), nb = stack_arg(ctx, 2);
    if (bl) MEM32(bl) = 1024;
    if (nb) MEM32(nb) = 4;
    ret_stdcall(ctx, 3, 0);
}
static void fmod_sys_createDSP(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 2);
    if (out) MEM32(out) = guest_alloc(32, 16);
    ret_stdcall(ctx, 3, 0);
}
static void fmod_sys_getOutputHandle(CpuCtx* ctx) {
    uint32_t out = stack_arg(ctx, 1);
    if (out) MEM32(out) = 0;
    ret_stdcall(ctx, 2, 0);
}

// Helper lookups for ChannelControl (can be either Channel or ChannelGroup!)
static void fmod_cc_setVolume(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); float v = stack_arg_f32(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->volume = v;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) gi->second->volume = v;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getVolume(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); float v = 1.0f;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) v = it->second->volume;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) v = gi->second->volume;
    if (p) MEMF32(p) = v;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setPaused(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); bool v = stack_arg(ctx, 1) != 0;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->paused = v;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) gi->second->paused = v;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getPaused(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); bool v = false;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) v = it->second->paused;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) v = gi->second->paused;
    if (p) MEM8(p) = v ? 1 : 0;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setMute(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); bool v = stack_arg(ctx, 1) != 0;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->mute = v;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) gi->second->mute = v;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getMute(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); bool v = false;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) v = it->second->mute;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) v = gi->second->mute;
    if (p) MEM8(p) = v ? 1 : 0;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setPitch(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); float v = stack_arg_f32(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->pitch = v;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) gi->second->pitch = v;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setPan(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); float v = stack_arg_f32(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->pan = v;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_stop(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->playing = false;
    ret_stdcall(ctx, 1, 0);
}
static void fmod_cc_isPlaying(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); bool v = false;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) v = it->second->playing;
    if (p) MEM8(p) = v ? 1 : 0;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setMode(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), m = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        it->second->mode = m;
        it->second->looping = (m & FMOD_LOOP_NORMAL) != 0;
    }
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getMode(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    uint32_t m = 0;
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) m = it->second->mode;
    if (p) MEM32(p) = m;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setUserData(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), ud = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->user_data = ud;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) gi->second->user_data = ud;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getUserData(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); uint32_t ud = 0;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) ud = it->second->user_data;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) ud = gi->second->user_data;
    if (p) MEM32(p) = ud;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getDSPClock(CpuCtx* ctx) {
    uint32_t p1 = stack_arg(ctx, 1), p2 = stack_arg(ctx, 2);
    if (p1) MEM64(p1) = g_fmod.dsp_clock;
    if (p2) MEM64(p2) = g_fmod.dsp_clock;
    ret_stdcall(ctx, 3, 0);
}
static void fmod_ch_setChannelGroup(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), gh = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    auto it = g_fmod.channels.find(h);
    auto gi = g_fmod.groups.find(gh);
    if (it != g_fmod.channels.end() && gi != g_fmod.groups.end()) it->second->group = gi->second;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_ch_setFrequency(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); float f = stack_arg_f32(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) it->second->frequency = f;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_ch_getFrequency(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); float f = 44100.0f;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) f = it->second->frequency;
    if (p) MEMF32(p) = f;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_ch_setPosition(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), pos = stack_arg(ctx, 1), unit = stack_arg(ctx, 2);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        it->second->play_pos = (unit == 1) ? (double)pos * 44.1 : (double)pos;
    }
    ret_stdcall(ctx, 3, 0);
}
static void fmod_ch_getPosition(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1), unit = stack_arg(ctx, 2);
    uint32_t val = 0;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        val = (unit == 1) ? (uint32_t)(it->second->play_pos / 44.1) : (uint32_t)it->second->play_pos;
    }
    if (p) MEM32(p) = val;
    ret_stdcall(ctx, 3, 0);
}

static void fmod_snd_getLength(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1), unit = stack_arg(ctx, 2);
    uint32_t len = 1000;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.sounds.find(h); it != g_fmod.sounds.end()) {
        len = (unit == 1) ? (uint32_t)(it->second->length_samples / 44.1) : it->second->length_samples;
    }
    if (p) MEM32(p) = len;
    ret_stdcall(ctx, 3, 0);
}
static void fmod_snd_getName(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), buf = stack_arg(ctx, 1), blen = stack_arg(ctx, 2);
    std::string nm = "sound";
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.sounds.find(h); it != g_fmod.sounds.end()) nm = it->second->name;
    guest_write_cstr(buf, blen, nm);
    ret_stdcall(ctx, 3, 0);
}
static void fmod_snd_getDefaults(CpuCtx* ctx) {
    uint32_t f = stack_arg(ctx, 1), pri = stack_arg(ctx, 2);
    if (f) MEMF32(f) = 44100.0f;
    if (pri) MEM32(pri) = 128;
    ret_stdcall(ctx, 3, 0);
}
static void fmod_snd_getNumSubSounds(CpuCtx* ctx) {
    uint32_t p = stack_arg(ctx, 1);
    if (p) MEM32(p) = 0;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_snd_getOpenState(CpuCtx* ctx) {
    uint32_t st = stack_arg(ctx, 1), pct = stack_arg(ctx, 2), stv = stack_arg(ctx, 3), busy = stack_arg(ctx, 4);
    if (st) MEM32(st) = 0; // FMOD_OPENSTATE_READY
    if (pct) MEM32(pct) = 100;
    if (stv) MEM8(stv) = 0;
    if (busy) MEM8(busy) = 0;
    ret_stdcall(ctx, 5, 0);
}

// Generic ok stubs for remaining FMOD setters/releases with exact stdcall arg counts
static void fmod_ok1(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }
static void fmod_ok2(CpuCtx* ctx) { ret_stdcall(ctx, 2, 0); }
static void fmod_ok3(CpuCtx* ctx) { ret_stdcall(ctx, 3, 0); }
static void fmod_ok4(CpuCtx* ctx) { ret_stdcall(ctx, 4, 0); }
static void fmod_ok6(CpuCtx* ctx) { ret_stdcall(ctx, 6, 0); }

void register_fmod_stubs() {
    // fmodstudio.dll (6)
    register_import("fmodstudio.dll", "?create@System@Studio@FMOD@@SG?AW4FMOD_RESULT@@PAPAV123@I@Z", fmod_studio_create);
    register_import("fmodstudio.dll", "?initialize@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@HIIPAX@Z", fmod_studio_init);
    register_import("fmodstudio.dll", "?getLowLevelSystem@System@Studio@FMOD@@QBG?AW4FMOD_RESULT@@PAPAV13@@Z", fmod_studio_getLowLevel);
    register_import("fmodstudio.dll", "?update@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_studio_update);
    register_import("fmodstudio.dll", "?release@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_studio_release);
    register_import("fmodstudio.dll", "?setListenerAttributes@System@Studio@FMOD@@QAG?AW4FMOD_RESULT@@HPBUFMOD_3D_ATTRIBUTES@@@Z", fmod_studio_setListener);

    // fmod.dll (51)
    #define F(sym, fn) register_import("fmod.dll", sym, fn)
    F("?addDSP@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@HPAVDSP@2@@Z", fmod_ok3);
    F("?createChannelGroup@System@FMOD@@QAG?AW4FMOD_RESULT@@PBDPAPAVChannelGroup@2@@Z", fmod_sys_createChannelGroup);
    F("?createDSP@System@FMOD@@QAG?AW4FMOD_RESULT@@PBUFMOD_DSP_DESCRIPTION@@PAPAVDSP@2@@Z", fmod_sys_createDSP);
    F("?createSound@System@FMOD@@QAG?AW4FMOD_RESULT@@PBDIPAUFMOD_CREATESOUNDEXINFO@@PAPAVSound@2@@Z", fmod_sys_createSound);
    F("?createStream@System@FMOD@@QAG?AW4FMOD_RESULT@@PBDIPAUFMOD_CREATESOUNDEXINFO@@PAPAVSound@2@@Z", fmod_sys_createSound);
    F("?getDSPBufferSize@System@FMOD@@QAG?AW4FMOD_RESULT@@PAIPAH@Z", fmod_sys_getDSPBufferSize);
    F("?getDSPClock@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_K0@Z", fmod_cc_getDSPClock);
    F("?getDefaults@Sound@FMOD@@QAG?AW4FMOD_RESULT@@PAMPAH@Z", fmod_snd_getDefaults);
    F("?getDelay@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_K0PA_N@Z", fmod_ok4);
    F("?getFrequency@Channel@FMOD@@QAG?AW4FMOD_RESULT@@PAM@Z", fmod_ch_getFrequency);
    F("?getLength@Sound@FMOD@@QAG?AW4FMOD_RESULT@@PAII@Z", fmod_snd_getLength);
    F("?getMasterChannelGroup@System@FMOD@@QAG?AW4FMOD_RESULT@@PAPAVChannelGroup@2@@Z", fmod_sys_getMasterChannelGroup);
    F("?getMode@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PAI@Z", fmod_cc_getMode);
    F("?getMute@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_N@Z", fmod_cc_getMute);
    F("?getName@Sound@FMOD@@QAG?AW4FMOD_RESULT@@PADH@Z", fmod_snd_getName);
    F("?getNumSubSounds@Sound@FMOD@@QAG?AW4FMOD_RESULT@@PAH@Z", fmod_snd_getNumSubSounds);
    F("?getOpenState@Sound@FMOD@@QAG?AW4FMOD_RESULT@@PAW4FMOD_OPENSTATE@@PAIPA_N2@Z", fmod_snd_getOpenState);
    F("?getOutputHandle@System@FMOD@@QAG?AW4FMOD_RESULT@@PAPAX@Z", fmod_sys_getOutputHandle);
    F("?getPaused@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_N@Z", fmod_cc_getPaused);
    F("?getPosition@Channel@FMOD@@QAG?AW4FMOD_RESULT@@PAII@Z", fmod_ch_getPosition);
    F("?getSoftwareFormat@System@FMOD@@QAG?AW4FMOD_RESULT@@PAHPAW4FMOD_SPEAKERMODE@@0@Z", fmod_sys_getSoftwareFormat);
    F("?getSubSound@Sound@FMOD@@QAG?AW4FMOD_RESULT@@HPAPAV12@@Z", fmod_ok3);
    F("?getUserData@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PAPAX@Z", fmod_cc_getUserData);
    F("?getVolume@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PAM@Z", fmod_cc_getVolume);
    F("?isPlaying@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_N@Z", fmod_cc_isPlaying);
    F("?playSound@System@FMOD@@QAG?AW4FMOD_RESULT@@PAVSound@2@PAVChannelGroup@2@_NPAPAVChannel@2@@Z", fmod_sys_playSound);
    F("?release@ChannelGroup@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_ok1);
    F("?release@DSP@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_ok1);
    F("?release@Sound@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_ok1);
    F("?removeDSP@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PAVDSP@2@@Z", fmod_ok2);
    F("?set3DAttributes@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PBUFMOD_VECTOR@@00@Z", fmod_ok4);
    F("?set3DDopplerLevel@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", fmod_ok2);
    F("?set3DMinMaxDistance@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@MM@Z", fmod_ok3);
    F("?set3DSettings@System@FMOD@@QAG?AW4FMOD_RESULT@@MMM@Z", fmod_ok4);
    F("?setCallback@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@P6G?AW43@PAUFMOD_CHANNELCONTROL@@W4FMOD_CHANNELCONTROL_TYPE@@W4FMOD_CHANNELCONTROL_CALLBACK_TYPE@@PAX3@Z@Z", fmod_ok2);
    F("?setChannelGroup@Channel@FMOD@@QAG?AW4FMOD_RESULT@@PAVChannelGroup@2@@Z", fmod_ch_setChannelGroup);
    // Note: setDelay(this, uint64_t start, uint64_t end, bool stop) -> 1 + 2 + 2 + 1 = 6 DWORDs on 32-bit stack!
    F("?setDelay@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@_K0_N@Z", fmod_ok6);
    F("?setFileSystem@System@FMOD@@QAG?AW4FMOD_RESULT@@P6G?AW43@PBDPAIPAPAXPAX@ZP6G?AW43@33@ZP6G?AW43@33I13@ZP6G?AW43@3I3@ZP6G?AW43@PAUFMOD_ASYNCREADINFO@@3@Z9H@Z", fmod_sys_setFileSystem);
    F("?setFrequency@Channel@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", fmod_ch_setFrequency);
    F("?setMode@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@I@Z", fmod_cc_setMode);
    F("?setMute@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@_N@Z", fmod_cc_setMute);
    F("?setPan@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", fmod_cc_setPan);
    F("?setPaused@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@_N@Z", fmod_cc_setPaused);
    F("?setPitch@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", fmod_cc_setPitch);
    F("?setPosition@Channel@FMOD@@QAG?AW4FMOD_RESULT@@II@Z", fmod_ch_setPosition);
    F("?setReverbProperties@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@HM@Z", fmod_ok3);
    F("?setReverbProperties@System@FMOD@@QAG?AW4FMOD_RESULT@@HPBUFMOD_REVERB_PROPERTIES@@@Z", fmod_ok3);
    F("?setStreamBufferSize@System@FMOD@@QAG?AW4FMOD_RESULT@@II@Z", fmod_ok3);
    F("?setUserData@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PAX@Z", fmod_cc_setUserData);
    F("?setVolume@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", fmod_cc_setVolume);
    F("?stop@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_cc_stop);
    #undef F
}
