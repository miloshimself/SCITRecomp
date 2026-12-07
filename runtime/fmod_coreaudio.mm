#import <AudioToolbox/AudioToolbox.h>
#include "thunk_bridge.hpp"
#include "guest_mem.hpp"
#include "ios_platform.hpp"
#include <cstdio>
#include <cstring>
#include <cmath>
#include <vector>
#include <string>
#include <mutex>
#include <memory>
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
extern void win32_flush_guest_settings_to_ini();

// Optional audio diagnostics (zero overhead when SCIT_DEBUG_AUDIO is unset)
static bool g_debug_audio = false;

// FMOD 5 mode flags
static constexpr uint32_t FMOD_LOOP_OFF               = 0x00000001u;
static constexpr uint32_t FMOD_LOOP_NORMAL            = 0x00000002u;
static constexpr uint32_t FMOD_LOOP_BIDI              = 0x00000004u;
static constexpr uint32_t FMOD_2D                     = 0x00000008u;
static constexpr uint32_t FMOD_3D                     = 0x00000010u;
static constexpr uint32_t FMOD_CREATESTREAM           = 0x00000080u;
static constexpr uint32_t FMOD_OPENMEMORY             = 0x00000800u;
static constexpr uint32_t FMOD_3D_HEADRELATIVE        = 0x00040000u;
[[maybe_unused]] static constexpr uint32_t FMOD_3D_INVERSEROLLOFF = 0x00100000u;
static constexpr uint32_t FMOD_3D_LINEARROLLOFF       = 0x00200000u;
static constexpr uint32_t FMOD_3D_LINEARSQUAREROLLOFF = 0x00400000u;
static constexpr uint32_t FMOD_OPENMEMORY_POINT       = 0x10000000u;

// FMOD 5 timeunit flags
static constexpr uint32_t FMOD_TIMEUNIT_MS       = 0x00000001u;
static constexpr uint32_t FMOD_TIMEUNIT_PCM      = 0x00000002u;
static constexpr uint32_t FMOD_TIMEUNIT_PCMBYTES = 0x00000004u;

// FMOD 5 channelcontrol callback types
static constexpr uint32_t FMOD_CHANNELCONTROL_CHANNEL      = 0u;
static constexpr uint32_t FMOD_CHANNELCONTROL_CHANNELGROUP = 1u;
static constexpr uint32_t FMOD_CHANNELCONTROL_CALLBACK_END = 0u;

struct FmodSound {
    std::string name;
    std::vector<float> pcm; // interleaved stereo 44100Hz float32
    uint32_t raw_size = 0;
    uint32_t raw_hash = 0;
    uint32_t mode = FMOD_LOOP_OFF;
    uint32_t sample_rate = 44100;
    uint32_t length_samples = 0; // estimated from header immediately, finalized when decoded
    uint32_t decoded_samples = 0;
    uint32_t guest_handle = 0;
    bool decoding = false;
    bool released = false;
};

struct FmodChannelGroup {
    std::string name;
    float volume = 1.0f;
    float pitch = 1.0f;
    bool mute = false;
    bool paused = false;
    uint32_t mode = 0;
    uint32_t user_data = 0;
    uint32_t callback_va = 0;
    bool was_playing = false;
    bool pending_end_cb = false;
    bool has_3d_pos = false;
    float pos[3] = {0, 0, 0};
    float min_dist = 1.0f;
    float max_dist = 10000.0f;
    uint64_t delay_start = 0;
    uint64_t delay_end = 0;
    bool delay_stop = true;
    uint32_t guest_handle = 0;
};

struct FmodChannel {
    std::shared_ptr<FmodSound> sound;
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
    bool is_3d = false;
    bool has_3d_pos = false;
    bool pending_end_cb = false;
    bool retired = false;
    uint32_t mode = 0;
    uint32_t user_data = 0;
    uint32_t callback_va = 0;
    float pos[3] = {0, 0, 0};
    float min_dist = 1.0f;
    float max_dist = 10000.0f;
    uint64_t delay_start = 0;
    uint64_t delay_end = 0;
    bool delay_stop = true;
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

    // 3D listener state (FMOD left-handed coordinates: +X right, +Y up, +Z forward)
    float listener_pos[3]   = {0.0f, 0.0f, 0.0f};
    float listener_fwd[3]   = {0.0f, 0.0f, 1.0f};
    float listener_up[3]    = {0.0f, 1.0f, 0.0f};
    float listener_right[3] = {1.0f, 0.0f, 0.0f};
    float doppler_scale     = 1.0f;
    float distance_factor   = 1.0f;
    float rolloff_scale     = 1.0f;

    FmodChannelGroup* master_group = nullptr;
    std::unordered_map<uint32_t, std::shared_ptr<FmodSound>> sounds;
    std::unordered_map<uint32_t, FmodChannelGroup*> groups;
    std::unordered_map<uint32_t, FmodChannel*> channels;
    uint32_t studio_handle = 0;
    uint32_t sys_handle = 0;

    // Telemetry counters for SCIT_DEBUG_AUDIO
    uint64_t total_sounds_created = 0;
    uint64_t total_plays = 0;
    uint64_t total_replays = 0;
    uint64_t total_end_cbs = 0;
    uint64_t total_3d_updates = 0;
    uint64_t total_listener_updates = 0;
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

// Instant header-only WAV PCM length probe (at 44100 Hz) so Sound::getLength() is exact immediately even during async decode
static uint32_t probe_wav_pcm_length_44100(const uint8_t* data, size_t size) {
    if (!data || size < 44) return 0;
    if (std::memcmp(data, "RIFF", 4) != 0 || std::memcmp(data + 8, "WAVE", 4) != 0) return 0;
    uint16_t audio_fmt = 0, ch = 0, bits = 0;
    uint32_t rate = 0, pcm_bytes = 0;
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
            pcm_bytes = csz;
            break;
        }
        pos += 8 + csz + (csz & 1u);
    }
    if (audio_fmt != 1 || (bits != 16 && bits != 8) || (ch != 1 && ch != 2) || rate < 8000 || rate > 96000) return 0;
    uint32_t bpf = (uint32_t)ch * (bits / 8u);
    if (pcm_bytes < bpf) return 0;
    uint32_t in_frames = pcm_bytes / bpf;
    if (rate == 44100) return in_frames;
    return (uint32_t)std::max<uint64_t>(1u, ((uint64_t)in_frames * 44100u + rate / 2u) / rate);
}

// Probe exact/estimated length at 44100 Hz for any audio file (WAV fast-path + AudioToolbox MP3/M4A fallback)
// so Sound::getLength() is immediately accurate even for asynchronously-decoded streams like playlist01.mp3.
static uint32_t probe_audio_length_44100(const uint8_t* data, size_t size) {
    uint32_t wav_len = probe_wav_pcm_length_44100(data, size);
    if (wav_len > 0) return wav_len;
    if (!data || size < 16) return 0;
    MemAudioRead mr{data, size};
    AudioFileID afid = nullptr;
    AudioFileTypeID hint = 0;
    if (std::memcmp(data, "ID3", 3) == 0 || (data[0] == 0xFF && (data[1] & 0xE0) == 0xE0)) hint = kAudioFileMP3Type;
    OSStatus st = AudioFileOpenWithCallbacks(&mr, mem_audio_read_proc, nullptr, mem_audio_size_proc, nullptr, hint, &afid);
    if (st != noErr || !afid) {
        st = AudioFileOpenWithCallbacks(&mr, mem_audio_read_proc, nullptr, mem_audio_size_proc, nullptr, 0, &afid);
    }
    if (st != noErr || !afid) return 0;
    Float64 est_sec = 0.0;
    UInt32 prop_sz = sizeof(est_sec);
    uint32_t samples = 0;
    if (AudioFileGetProperty(afid, kAudioFilePropertyEstimatedDuration, &prop_sz, &est_sec) == noErr && est_sec > 0.0) {
        double s = est_sec * 44100.0;
        if (s > 1.0 && s < (double)UINT32_MAX) samples = (uint32_t)s;
    }
    AudioFileClose(afid);
    return samples;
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

static void decode_audio_async_into_sound(const std::shared_ptr<FmodSound>& snd, const uint8_t* raw_ptr, size_t raw_size);

struct AudioDecodeJob {
    std::shared_ptr<FmodSound> snd;
    std::vector<uint8_t> raw;
    uint32_t guest_va = 0; // if non-zero, owns guest heap buffer freed after decode (zero-copy!)
    uint32_t guest_sz = 0;
};

// Separate worker queues for SFX vs long MP3/stream decodes so streaming playlist01.mp3
// can NEVER starve or delay short WAV sound effects!
struct DecodeWorker {
    std::mutex mtx;
    std::condition_variable cv;
    std::deque<AudioDecodeJob> queue;
    bool started = false;

    void enqueue(AudioDecodeJob&& job) {
        std::lock_guard<std::mutex> lk(mtx);
        if (!started) {
            started = true;
            std::thread([this]() {
                while (true) {
                    AudioDecodeJob j;
                    {
                        std::unique_lock<std::mutex> ul(mtx);
                        cv.wait(ul, [this] { return !queue.empty(); });
                        j = std::move(queue.front());
                        queue.pop_front();
                    }
                    if (j.guest_va) {
                        decode_audio_async_into_sound(j.snd, (const uint8_t*)MEM_PTR(j.guest_va), j.guest_sz);
                        guest_free(j.guest_va);
                    } else {
                        decode_audio_async_into_sound(j.snd, j.raw.data(), j.raw.size());
                    }
                }
            }).detach();
        }
        queue.push_back(std::move(job));
        cv.notify_one();
    }
};

static DecodeWorker g_sfx_worker;
static DecodeWorker g_stream_worker;

static void decode_audio_async_into_sound(const std::shared_ptr<FmodSound>& snd, const uint8_t* raw_ptr, size_t raw_size) {
    if (!snd || !raw_ptr || raw_size < 16) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        if (snd) snd->decoding = false;
        return;
    }
    // Fast inline PCM WAV decode on worker thread (avoids ExtAudioFile overhead for WAV SFX!)
    std::vector<float> fast_pcm;
    if (try_fast_decode_pcm_wav(raw_ptr, raw_size, fast_pcm)) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        snd->pcm = std::move(fast_pcm);
        snd->decoded_samples = (uint32_t)(snd->pcm.size() / 2);
        snd->length_samples = snd->decoded_samples;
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

    // Allow up to 25 minutes so full 15.3-minute playlist01.mp3 decodes completely without truncation!
    static constexpr size_t kMaxStreamFrames = 44100u * 1500u;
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
            if (est_frames > kMaxStreamFrames) est_frames = kMaxStreamFrames;
            std::lock_guard<std::mutex> lk(g_fmod.mtx);
            snd->pcm.reserve(est_frames * 2u);
            if (snd->length_samples == 0) snd->length_samples = (uint32_t)std::min(est_frames, kMaxStreamFrames);
        }
    }

    const UInt32 kChunkFrames = 16384; // ~0.37s per chunk
    std::vector<float> tmp(kChunkFrames * 2);
    size_t total_frames = 0;
    while (true) {
        if (snd->released) break;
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
            snd->decoded_samples = (uint32_t)(snd->pcm.size() / 2);
            if (snd->decoded_samples > snd->length_samples) snd->length_samples = snd->decoded_samples;
        }
        total_frames += frames;
        if (total_frames >= kMaxStreamFrames) break;
    }

    ExtAudioFileDispose(ext);
    AudioFileClose(afid);
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        snd->decoded_samples = (uint32_t)(snd->pcm.size() / 2);
        snd->length_samples = snd->decoded_samples;
        snd->decoding = false;
    }
}

// Compute 3D distance attenuation & stereo pan (FMOD left-handed coordinate system)
static void compute_3d_spatial(const FmodChannel* ch, float& out_atten, float& out_pan) {
    out_atten = 1.0f;
    out_pan = ch->pan;

    bool has_pos = ch->has_3d_pos || (ch->group && ch->group->has_3d_pos);
    bool is_3d = ch->is_3d || has_pos;
    if (!is_3d || !has_pos) return;

    const float* sp = ch->has_3d_pos ? ch->pos : ch->group->pos;
    float min_d = ch->has_3d_pos ? ch->min_dist : ch->group->min_dist;
    float max_d = ch->has_3d_pos ? ch->max_dist : ch->group->max_dist;
    if (min_d < 0.01f) min_d = 0.01f;
    if (max_d < min_d) max_d = min_d;

    uint32_t eff_mode = ch->mode | (ch->group ? ch->group->mode : 0u);
    float dx = sp[0], dy = sp[1], dz = sp[2];
    if ((eff_mode & FMOD_3D_HEADRELATIVE) == 0u) {
        dx -= g_fmod.listener_pos[0];
        dy -= g_fmod.listener_pos[1];
        dz -= g_fmod.listener_pos[2];
    }
    float dist = std::sqrt(dx * dx + dy * dy + dz * dz);

    // Distance attenuation matching FMOD rolloff modes
    if (dist <= min_d) {
        out_atten = 1.0f;
    } else if (eff_mode & FMOD_3D_LINEARROLLOFF) {
        if (dist >= max_d) out_atten = 0.0f;
        else out_atten = 1.0f - (dist - min_d) / std::max(0.001f, max_d - min_d);
    } else if (eff_mode & FMOD_3D_LINEARSQUAREROLLOFF) {
        if (dist >= max_d) out_atten = 0.0f;
        else {
            float t = 1.0f - (dist - min_d) / std::max(0.001f, max_d - min_d);
            out_atten = t * t;
        }
    } else {
        // Default FMOD 5 inverse rolloff: clamps attenuation at max_d (does NOT drop to 0)
        float eff_dist = std::min(dist, max_d);
        float inv = min_d / (min_d + g_fmod.rolloff_scale * (eff_dist - min_d));
        out_atten = std::clamp(inv, 0.0f, 1.0f);
    }

    // Stereo panning along listener's right vector (gentle inside min_d so close sounds stay centered)
    if (dist > 0.001f) {
        float dot_r = (dx * g_fmod.listener_right[0] +
                       dy * g_fmod.listener_right[1] +
                       dz * g_fmod.listener_right[2]) / dist;
        float closeness = std::min(1.0f, dist / std::max(0.5f, min_d));
        out_pan = std::clamp(dot_r * closeness * 0.85f, -1.0f, 1.0f);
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
        uint64_t buf_clock_start = g_fmod.dsp_clock;
        g_fmod.dsp_clock += frames;

        float master_vol = (g_fmod.master_group && !g_fmod.master_group->mute) ? g_fmod.master_group->volume : 0.0f;
        float master_pitch = g_fmod.master_group ? g_fmod.master_group->pitch : 1.0f;
        bool master_paused = g_fmod.master_group && g_fmod.master_group->paused;

        if (!master_paused && master_vol > 0.0001f) {
            for (auto& kv : g_fmod.channels) {
                FmodChannel* ch = kv.second;
                if (!ch || !ch->playing || ch->paused || !ch->sound) continue;
                if (ch->group && ch->group->paused) continue;

                // Check DSP-clock start/end delays (used by FMOD chained/scheduled playback!)
                uint64_t d_start = ch->delay_start;
                uint64_t d_end   = ch->delay_end;
                bool     d_stop  = ch->delay_stop;
                if (ch->group) {
                    if (ch->group->delay_start > d_start) d_start = ch->group->delay_start;
                    if (ch->group->delay_end > 0 && (d_end == 0 || ch->group->delay_end < d_end)) {
                        d_end = ch->group->delay_end;
                        d_stop = ch->group->delay_stop;
                    }
                }
                if (d_start > 0 && (buf_clock_start + frames) <= d_start) {
                    continue; // scheduled in the future
                }
                if (d_end > 0 && buf_clock_start >= d_end) {
                    if (d_stop) {
                        ch->playing = false;
                        ch->pending_end_cb = true;
                    } else {
                        ch->paused = true;
                    }
                    continue;
                }

                size_t total = ch->sound->decoded_samples;
                if (total == 0) {
                    if (!ch->sound->decoding) {
                        ch->playing = false;
                        ch->pending_end_cb = true;
                    }
                    continue;
                }

                float gvol = 1.0f;
                float gpitch = 1.0f;
                bool muted = ch->mute;
                if (ch->group) {
                    if (ch->group->mute) muted = true;
                    gvol = ch->group->volume;
                    gpitch = ch->group->pitch;
                }

                float atten = 1.0f, pan = ch->pan;
                compute_3d_spatial(ch, atten, pan);
                float vol = muted ? 0.0f : (ch->volume * gvol * master_vol * atten);

                // Constant-power stereo panning (unity gain at pan=0)
                float angle = (std::clamp(pan, -1.0f, 1.0f) + 1.0f) * 0.78539816339f; // [0, pi/2]
                float pan_l = std::cos(angle) * 1.41421356f;
                float pan_r = std::sin(angle) * 1.41421356f;

                double step = std::clamp((double)ch->pitch * (double)gpitch * (double)master_pitch *
                                         ((double)ch->frequency / 44100.0), 0.1, 4.0);
                const float* src = ch->sound->pcm.data();

                UInt32 start_i = 0;
                if (d_start > buf_clock_start) {
                    start_i = (UInt32)(d_start - buf_clock_start);
                }

                for (UInt32 i = start_i; i < frames; i++) {
                    if (d_end > 0 && (buf_clock_start + i) >= d_end) {
                        if (d_stop) {
                            ch->playing = false;
                            ch->pending_end_cb = true;
                        } else {
                            ch->paused = true;
                        }
                        break;
                    }
                    size_t idx = (size_t)ch->play_pos;
                    if (idx >= total) {
                        bool is_loop = ch->looping || (ch->group && (ch->group->mode & (FMOD_LOOP_NORMAL | FMOD_LOOP_BIDI)) != 0u);
                        if (ch->sound->decoding) {
                            break; // wait for next async-decoded chunk
                        } else if (is_loop) {
                            ch->play_pos = std::fmod(ch->play_pos, (double)total);
                            idx = (size_t)ch->play_pos;
                        } else {
                            ch->playing = false;
                            ch->pending_end_cb = true;
                            break;
                        }
                    }
                    if (vol > 0.0001f) {
                        out[i * 2 + 0] += src[idx * 2 + 0] * vol * pan_l;
                        out[i * 2 + 1] += src[idx * 2 + 1] * vol * pan_r;
                    }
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
    const char* dbg = std::getenv("SCIT_DEBUG_AUDIO");
    g_debug_audio = (dbg && dbg[0] != '\0' && std::atoi(dbg) != 0);

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    ios_configure_audio_session();
#endif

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
        AudioQueueAllocateBuffer(g_fmod.queue, 1024 * 8, &g_fmod.bufs[i]);
        g_fmod.bufs[i]->mAudioDataByteSize = 1024 * 8;
        std::memset(g_fmod.bufs[i]->mAudioData, 0, 1024 * 8);
        AudioQueueEnqueueBuffer(g_fmod.queue, g_fmod.bufs[i], 0, nullptr);
    }
    AudioQueueStart(g_fmod.queue, nullptr);
    std::printf("[fmod_coreaudio] Started native CoreAudio mixer (44100Hz Stereo Float32)\n");
}

#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
static std::atomic<bool> g_fmod_ios_paused{false};

void fmod_ios_set_paused(bool paused) {
    bool prev = g_fmod_ios_paused.exchange(paused, std::memory_order_acq_rel);
    if (prev == paused) return;
    if (!g_fmod.queue) return;
    if (paused) {
        AudioQueuePause(g_fmod.queue);
    } else {
        ios_configure_audio_session();
        AudioQueueStart(g_fmod.queue, nullptr);
    }
}
#endif

// Helper to load audio bytes using the game's custom FMOD filesystem callbacks or memory/disk.
// When out_guest_va is set, ownership of the guest heap buffer transfers directly (zero-copy!).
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

// Dispatch FMOD_CHANNELCONTROL_CALLBACK_END on the main guest thread (never inside CoreAudio!)
// and cleanly recycle retired channels.
static void fmod_studio_update(CpuCtx* ctx) {
    struct PendingCb {
        uint32_t handle;
        uint32_t control_type;
        uint32_t cb_va;
    };
    std::vector<PendingCb> to_fire;

    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        // 1. Collect finished Channel end callbacks
        for (auto& kv : g_fmod.channels) {
            FmodChannel* ch = kv.second;
            if (!ch || !ch->pending_end_cb) continue;
            ch->pending_end_cb = false;
            if (ch->callback_va) {
                to_fire.push_back({ch->guest_handle, FMOD_CHANNELCONTROL_CHANNEL, ch->callback_va});
            }
            ch->retired = true;
        }
        // 2. Check ChannelGroups that were playing and now have 0 active channels
        for (auto& gkv : g_fmod.groups) {
            FmodChannelGroup* grp = gkv.second;
            if (!grp || grp == g_fmod.master_group) continue;
            if (grp->was_playing) {
                bool any_active = false;
                for (const auto& ckv : g_fmod.channels) {
                    const FmodChannel* ch = ckv.second;
                    if (ch && ch->group == grp && (ch->playing || ch->pending_end_cb)) {
                        any_active = true;
                        break;
                    }
                }
                if (!any_active) {
                    grp->was_playing = false;
                    if (grp->callback_va) {
                        to_fire.push_back({grp->guest_handle, FMOD_CHANNELCONTROL_CHANNELGROUP, grp->callback_va});
                    }
                }
            } else if (grp->pending_end_cb) {
                grp->pending_end_cb = false;
                if (grp->callback_va) {
                    to_fire.push_back({grp->guest_handle, FMOD_CHANNELCONTROL_CHANNELGROUP, grp->callback_va});
                }
            }
        }
    }

    // Fire guest callbacks WITHOUT holding g_fmod.mtx (callbacks call getUserData / stop / etc.)
    for (const auto& cb : to_fire) {
        g_fmod.total_end_cbs++;
        if (g_debug_audio) {
            std::printf("[fmod_dbg] CALLBACK_END handle=0x%08X type=%u cb=0x%08X (total=%llu)\n",
                        cb.handle, cb.control_type, cb.cb_va, (unsigned long long)g_fmod.total_end_cbs);
        }
        call_guest_stdcall(ctx, cb.cb_va, {cb.handle, cb.control_type, FMOD_CHANNELCONTROL_CALLBACK_END, 0u, 0u});
    }

    // Safely prune retired channels AFTER callbacks have cleared guest pointers to them
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        if (g_fmod.channels.size() > 64) {
            for (auto it = g_fmod.channels.begin(); it != g_fmod.channels.end() && g_fmod.channels.size() > 32; ) {
                FmodChannel* ch = it->second;
                if (ch && ch->retired && !ch->playing && !ch->pending_end_cb) {
                    uint32_t gh = ch->guest_handle;
                    delete ch;
                    it = g_fmod.channels.erase(it);
                    if (gh) guest_free(gh);
                } else {
                    ++it;
                }
            }
        }
    }

    ret_stdcall(ctx, 1, 0);
}

static void fmod_studio_release(CpuCtx* ctx) {
    if (g_fmod.queue) {
        AudioQueueStop(g_fmod.queue, true);
        AudioQueueDispose(g_fmod.queue, false);
        g_fmod.queue = nullptr;
    }
    if (g_debug_audio) {
        std::printf("[fmod_dbg] Shutdown summary: sounds=%llu plays=%llu replays=%llu end_cbs=%llu 3d_updates=%llu\n",
                    (unsigned long long)g_fmod.total_sounds_created,
                    (unsigned long long)g_fmod.total_plays,
                    (unsigned long long)g_fmod.total_replays,
                    (unsigned long long)g_fmod.total_end_cbs,
                    (unsigned long long)g_fmod.total_3d_updates);
    }
    ret_stdcall(ctx, 1, 0);
}

static void fmod_studio_setListener(CpuCtx* ctx) {
    uint32_t attr = stack_arg(ctx, 2);
    if (attr) {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        // FMOD_3D_ATTRIBUTES: pos (+0), vel (+12), forward (+24), up (+36)
        g_fmod.listener_pos[0] = MEMF32(attr + 0);
        g_fmod.listener_pos[1] = MEMF32(attr + 4);
        g_fmod.listener_pos[2] = MEMF32(attr + 8);
        float fx = MEMF32(attr + 24), fy = MEMF32(attr + 28), fz = MEMF32(attr + 32);
        float ux = MEMF32(attr + 36), uy = MEMF32(attr + 40), uz = MEMF32(attr + 44);
        float flen = std::sqrt(fx * fx + fy * fy + fz * fz);
        float ulen = std::sqrt(ux * ux + uy * uy + uz * uz);
        if (flen > 0.0001f) { fx /= flen; fy /= flen; fz /= flen; }
        else { fx = 0.0f; fy = 0.0f; fz = 1.0f; }
        if (ulen > 0.0001f) { ux /= ulen; uy /= ulen; uz /= ulen; }
        else { ux = 0.0f; uy = 1.0f; uz = 0.0f; }
        g_fmod.listener_fwd[0] = fx; g_fmod.listener_fwd[1] = fy; g_fmod.listener_fwd[2] = fz;
        g_fmod.listener_up[0]  = ux; g_fmod.listener_up[1]  = uy; g_fmod.listener_up[2]  = uz;
        // Left-handed FMOD coordinate system: right = cross(up, forward)
        float rx = uy * fz - uz * fy;
        float ry = uz * fx - ux * fz;
        float rz = ux * fy - uy * fx;
        float rlen = std::sqrt(rx * rx + ry * ry + rz * rz);
        if (rlen > 0.0001f) { rx /= rlen; ry /= rlen; rz /= rlen; }
        else { rx = 1.0f; ry = 0.0f; rz = 0.0f; }
        g_fmod.listener_right[0] = rx; g_fmod.listener_right[1] = ry; g_fmod.listener_right[2] = rz;
        g_fmod.total_listener_updates++;
        if (g_debug_audio && (g_fmod.total_listener_updates <= 3 || (g_fmod.total_listener_updates % 120) == 0)) {
            std::printf("[fmod_dbg] setListener #%llu pos=(%.2f,%.2f,%.2f) fwd=(%.2f,%.2f,%.2f) up=(%.2f,%.2f,%.2f)\n",
                        (unsigned long long)g_fmod.total_listener_updates,
                        g_fmod.listener_pos[0], g_fmod.listener_pos[1], g_fmod.listener_pos[2],
                        fx, fy, fz, ux, uy, uz);
        }
    }
    ret_stdcall(ctx, 3, 0);
}

// --- FMOD Low-Level System / Sound / ChannelControl / Channel / Group / DSP (51 methods) ---
static void fmod_sys_setFileSystem(CpuCtx* ctx) {
    g_fmod.cb_open  = stack_arg(ctx, 1);
    g_fmod.cb_close = stack_arg(ctx, 2);
    g_fmod.cb_read  = stack_arg(ctx, 3);
    g_fmod.cb_seek  = stack_arg(ctx, 4);
    std::printf("[fmod_coreaudio] setFileSystem open=0x%08X read=0x%08X close=0x%08X\n",
                g_fmod.cb_open, g_fmod.cb_read, g_fmod.cb_close);
    ret_stdcall(ctx, 8, 0);
}

static void fmod_sys_createSound_impl(CpuCtx* ctx, bool force_stream) {
    // (this, name_or_data, mode, exinfo, sound**) = 5 args
    uint64_t fm_t0 = g_scit_prof_frames ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    uint32_t nd = stack_arg(ctx, 1), mode = stack_arg(ctx, 2), ex = stack_arg(ctx, 3), out_pp = stack_arg(ctx, 4);
    if (force_stream) mode |= FMOD_CREATESTREAM;

    std::vector<uint8_t> raw;
    uint32_t guest_va = 0, guest_sz = 0;
    std::string nm;
    auto snd = std::make_shared<FmodSound>();
    snd->mode = mode;
    snd->guest_handle = guest_alloc(32, 16);

    bool async_decode = false;
    bool is_stream = (mode & FMOD_CREATESTREAM) != 0;
    if (fmod_load_sound_bytes(ctx, nd, mode, ex, raw, guest_va, guest_sz, nm)) {
        snd->name = nm;
        const uint8_t* ptr = guest_va ? (const uint8_t*)MEM_PTR(guest_va) : raw.data();
        size_t sz = guest_va ? (size_t)guest_sz : raw.size();
        snd->raw_size = (uint32_t)sz;
        if (g_debug_audio) {
            uint32_t h = 2166136261u;
            size_t n = std::min<size_t>(sz, 4096u);
            for (size_t i = 0; i < n; i++) { h ^= ptr[i]; h *= 16777619u; }
            snd->raw_hash = h;
        }

        // Always probe exact/estimated sample length upfront (WAV + MP3) so Sound::getLength() is accurate immediately!
        uint32_t probed_len = probe_audio_length_44100(ptr, sz);
        if (probed_len > 0) snd->length_samples = probed_len;

        // Decode ALL non-stream uncompressed PCM WAV SFX inline synchronously (~12 ms total for all 246 WAVs on Apple Silicon)
        // so every SFX (including >256 KB files like fire_01.wav, santa_respawn_01.wav, jumper_idle_01.wav) is immediately ready
        // with zero async-decode race or startup silence; offload streams/MP3 to dedicated Stream worker.
        if (!is_stream && try_fast_decode_pcm_wav(ptr, sz, snd->pcm)) {
            snd->decoded_samples = (uint32_t)(snd->pcm.size() / 2);
            snd->length_samples = snd->decoded_samples;
            if (guest_va) { guest_free(guest_va); guest_va = 0; }
        } else {
            snd->decoding = true;
            async_decode = true;
        }
    }
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        g_fmod.sounds[snd->guest_handle] = snd;
        g_fmod.total_sounds_created++;
    }
    if (g_debug_audio) {
        std::printf("[fmod_dbg] %s '%s' sz=%u hash=0x%08X mode=0x%08X len=%u inline=%s handle=0x%08X\n",
                    is_stream ? "createStream" : "createSound",
                    snd->name.c_str(), snd->raw_size, snd->raw_hash, mode, snd->length_samples,
                    async_decode ? "no(async)" : "yes", snd->guest_handle);
    }
    if (async_decode) {
        if (is_stream) {
            std::printf("[fmod_coreaudio] Streaming '%s' (%u bytes) on background thread\n",
                        snd->name.c_str(), guest_va ? guest_sz : (uint32_t)raw.size());
        }
        AudioDecodeJob job;
        job.snd = snd;
        if (guest_va) {
            job.guest_va = guest_va;
            job.guest_sz = guest_sz;
        } else {
            job.raw = std::move(raw);
        }
        if (is_stream) g_stream_worker.enqueue(std::move(job));
        else g_sfx_worker.enqueue(std::move(job));
    }
    if (fm_t0) {
        g_scit_prof_fmod_ns.fetch_add(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - fm_t0, std::memory_order_relaxed);
    }
    if (out_pp) MEM32(out_pp) = snd->guest_handle;
    ret_stdcall(ctx, 5, 0);
}

static void fmod_sys_createSound(CpuCtx* ctx)  { fmod_sys_createSound_impl(ctx, false); }
static void fmod_sys_createStream(CpuCtx* ctx) { fmod_sys_createSound_impl(ctx, true); }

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
            ch->looping = (ch->mode & (FMOD_LOOP_NORMAL | FMOD_LOOP_BIDI)) != 0;
            ch->is_3d = (ch->mode & FMOD_3D) != 0;
        }
        auto git = g_fmod.groups.find(gh);
        ch->group = (git != g_fmod.groups.end()) ? git->second : g_fmod.master_group;
        ch->paused = (paused != 0);
        ch->playing = (ch->sound != nullptr && (ch->sound->length_samples > 0 || ch->sound->decoded_samples > 0 || ch->sound->decoding));
        if (ch->playing && ch->group) {
            ch->group->was_playing = true;
        }
        g_fmod.channels[ch->guest_handle] = ch;
        g_fmod.total_plays++;
        if (g_debug_audio) {
            std::printf("[fmod_dbg] playSound '%s' ch=0x%08X grp='%s' paused=%u 3d=%u loop=%u (active=%zu)\n",
                        ch->sound ? ch->sound->name.c_str() : "<null>",
                        ch->guest_handle,
                        ch->group ? ch->group->name.c_str() : "none",
                        paused ? 1u : 0u, ch->is_3d ? 1u : 0u, ch->looping ? 1u : 0u,
                        g_fmod.channels.size());
        }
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
static void fmod_sys_set3DSettings(CpuCtx* ctx) {
    float doppler = stack_arg_f32(ctx, 1);
    float dist    = stack_arg_f32(ctx, 2);
    float rolloff = stack_arg_f32(ctx, 3);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (doppler >= 0.0f) g_fmod.doppler_scale = doppler;
    if (dist > 0.0f)     g_fmod.distance_factor = dist;
    if (rolloff > 0.0f)  g_fmod.rolloff_scale = rolloff;
    if (g_debug_audio) {
        std::printf("[fmod_dbg] set3DSettings doppler=%.3f dist=%.3f rolloff=%.3f\n", doppler, dist, rolloff);
    }
    ret_stdcall(ctx, 4, 0);
}

// --- ChannelControl methods (work identically on both Channel and ChannelGroup!) ---
static void fmod_cc_setVolume(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0); float v = stack_arg_f32(ctx, 1);
    bool is_group = false;
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
            it->second->volume = v;
        } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
            if (std::fabs(gi->second->volume - v) > 1e-4f) is_group = true;
            gi->second->volume = v;
        }
    }
#if defined(TARGET_OS_IOS) && TARGET_OS_IOS
    // Persist audio group slider changes immediately on iOS (since apps are typically swiped closed)
    if (is_group) {
        win32_flush_guest_settings_to_ini();
    }
#else
    (void)is_group;
#endif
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
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        FmodChannel* ch = it->second;
        bool was_paused = ch->paused;
        ch->paused = v;
        if (g_debug_audio && was_paused && !v) {
            float atten = 1.0f, pan = ch->pan;
            compute_3d_spatial(ch, atten, pan);
            float gvol = ch->group ? ch->group->volume : 1.0f;
            float mvol = g_fmod.master_group ? g_fmod.master_group->volume : 1.0f;
            float dx = ch->pos[0] - g_fmod.listener_pos[0];
            float dy = ch->pos[1] - g_fmod.listener_pos[1];
            float dz = ch->pos[2] - g_fmod.listener_pos[2];
            float dist = std::sqrt(dx*dx + dy*dy + dz*dz);
            std::printf("[fmod_dbg] START ch=0x%08X snd='%s'(sz=%u,h=0x%08X) grp='%s'(gv=%.2f) vol=%.2f 3d=%u hasPos=%u mode=0x%X pos=(%.1f,%.1f,%.1f) dist=%.1f mm=(%.1f,%.1f) atten=%.3f eff=%.3f pan=%.2f freq=%.0f loop=%u\n",
                        ch->guest_handle,
                        ch->sound ? ch->sound->name.c_str() : "<null>",
                        ch->sound ? ch->sound->raw_size : 0u,
                        ch->sound ? ch->sound->raw_hash : 0u,
                        ch->group ? ch->group->name.c_str() : "none", gvol,
                        ch->volume, ch->is_3d ? 1u : 0u, ch->has_3d_pos ? 1u : 0u, ch->mode,
                        ch->pos[0], ch->pos[1], ch->pos[2], dist, ch->min_dist, ch->max_dist,
                        atten, ch->volume * gvol * mvol * atten, pan, ch->frequency, ch->looping ? 1u : 0u);
        }
    }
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
static void fmod_cc_setCallback(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), cb = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        it->second->callback_va = cb;
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        gi->second->callback_va = cb;
    }
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_stop(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        FmodChannel* ch = it->second;
        ch->delay_start = 0;
        ch->delay_end = 0;
        if (ch->playing) {
            ch->playing = false;
            if (ch->callback_va) ch->pending_end_cb = true;
            else ch->retired = true;
        } else if (!ch->pending_end_cb) {
            ch->retired = true;
        }
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        FmodChannelGroup* grp = gi->second;
        grp->delay_start = 0;
        grp->delay_end = 0;
        bool is_master = (grp == g_fmod.master_group);
        bool stopped_any = false;
        for (auto& ckv : g_fmod.channels) {
            FmodChannel* ch = ckv.second;
            if (ch && (is_master || ch->group == grp) && ch->playing) {
                ch->playing = false;
                ch->delay_start = 0;
                ch->delay_end = 0;
                if (ch->callback_va) ch->pending_end_cb = true;
                else ch->retired = true;
                stopped_any = true;
            }
        }
        if ((stopped_any || grp->was_playing) && grp->callback_va) {
            grp->pending_end_cb = true;
        }
        grp->was_playing = false;
    }
    ret_stdcall(ctx, 1, 0);
}
static void fmod_cc_isPlaying(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1); bool v = false;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        v = it->second->playing;
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        FmodChannelGroup* grp = gi->second;
        for (const auto& ckv : g_fmod.channels) {
            if (ckv.second && ckv.second->group == grp && ckv.second->playing) {
                v = true;
                break;
            }
        }
    }
    if (p) MEM8(p) = v ? 1 : 0;
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_setMode(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), m = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        FmodChannel* ch = it->second;
        // Preserve existing 3D bit unless explicitly switched to FMOD_2D or FMOD_3D
        uint32_t prev_dim = ch->mode & (FMOD_2D | FMOD_3D);
        ch->mode = m;
        if ((m & (FMOD_2D | FMOD_3D)) == 0u) ch->mode |= prev_dim;
        if (m & FMOD_2D) ch->is_3d = false;
        else if (m & FMOD_3D) ch->is_3d = true;
        if (m & (FMOD_LOOP_NORMAL | FMOD_LOOP_BIDI)) ch->looping = true;
        else if (m & FMOD_LOOP_OFF) ch->looping = false;
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        gi->second->mode = m;
    }
    ret_stdcall(ctx, 2, 0);
}
static void fmod_cc_getMode(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    uint32_t m = 0;
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) m = it->second->mode;
    else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) m = gi->second->mode;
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
    uint64_t clk = 0;
    {
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        clk = g_fmod.dsp_clock;
    }
    if (p1) MEM64(p1) = clk;
    if (p2) MEM64(p2) = clk;
    ret_stdcall(ctx, 3, 0);
}
static void fmod_cc_setDelay(CpuCtx* ctx) {
    // (this, uint64_t dspclock_start, uint64_t dspclock_end, bool stopchannels) = 6 DWORDs
    uint32_t h = stack_arg(ctx, 0);
    uint64_t d_start = ((uint64_t)stack_arg(ctx, 2) << 32) | (uint64_t)stack_arg(ctx, 1);
    uint64_t d_end   = ((uint64_t)stack_arg(ctx, 4) << 32) | (uint64_t)stack_arg(ctx, 3);
    bool d_stop      = (stack_arg(ctx, 5) != 0);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        it->second->delay_start = d_start;
        it->second->delay_end   = d_end;
        it->second->delay_stop  = d_stop;
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        gi->second->delay_start = d_start;
        gi->second->delay_end   = d_end;
        gi->second->delay_stop  = d_stop;
    }
    ret_stdcall(ctx, 6, 0);
}
static void fmod_cc_getDelay(CpuCtx* ctx) {
    // (this, uint64_t* start, uint64_t* end, bool* stop) = 4 DWORDs
    uint32_t h = stack_arg(ctx, 0), ps = stack_arg(ctx, 1), pe = stack_arg(ctx, 2), pstop = stack_arg(ctx, 3);
    uint64_t d_start = 0, d_end = 0;
    bool d_stop = true;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        d_start = it->second->delay_start;
        d_end   = it->second->delay_end;
        d_stop  = it->second->delay_stop;
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        d_start = gi->second->delay_start;
        d_end   = gi->second->delay_end;
        d_stop  = gi->second->delay_stop;
    }
    if (ps) MEM64(ps) = d_start;
    if (pe) MEM64(pe) = d_end;
    if (pstop) MEM8(pstop) = d_stop ? 1 : 0;
    ret_stdcall(ctx, 4, 0);
}
static void fmod_cc_set3DAttributes(CpuCtx* ctx) {
    // (this, pos*, vel*, alt_pan_pos*) = 4 DWORDs
    uint32_t h = stack_arg(ctx, 0), pos_va = stack_arg(ctx, 1);
    if (pos_va) {
        float x = MEMF32(pos_va + 0);
        float y = MEMF32(pos_va + 4);
        float z = MEMF32(pos_va + 8);
        std::lock_guard<std::mutex> lk(g_fmod.mtx);
        if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
            it->second->pos[0] = x; it->second->pos[1] = y; it->second->pos[2] = z;
            it->second->has_3d_pos = true;
            it->second->is_3d = true;
            g_fmod.total_3d_updates++;
        } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
            gi->second->pos[0] = x; gi->second->pos[1] = y; gi->second->pos[2] = z;
            gi->second->has_3d_pos = true;
            g_fmod.total_3d_updates++;
        }
    }
    ret_stdcall(ctx, 4, 0);
}
static void fmod_cc_set3DMinMaxDistance(CpuCtx* ctx) {
    // (this, min, max) = 3 DWORDs
    uint32_t h = stack_arg(ctx, 0);
    float mn = std::max(0.01f, stack_arg_f32(ctx, 1));
    float mx = std::max(mn, stack_arg_f32(ctx, 2));
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        it->second->min_dist = mn;
        it->second->max_dist = mx;
    } else if (auto gi = g_fmod.groups.find(h); gi != g_fmod.groups.end()) {
        gi->second->min_dist = mn;
        gi->second->max_dist = mx;
    }
    ret_stdcall(ctx, 3, 0);
}

static void fmod_ch_setChannelGroup(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), gh = stack_arg(ctx, 1);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    auto it = g_fmod.channels.find(h);
    auto gi = g_fmod.groups.find(gh);
    if (it != g_fmod.channels.end() && gi != g_fmod.groups.end()) {
        it->second->group = gi->second;
        if (it->second->playing) gi->second->was_playing = true;
    }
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
        FmodChannel* ch = it->second;
        double sample_pos = (unit == FMOD_TIMEUNIT_MS)       ? (double)pos * 44.1
                          : (unit == FMOD_TIMEUNIT_PCMBYTES) ? (double)pos / 4.0
                          : (unit == FMOD_TIMEUNIT_PCM)      ? (double)pos
                          : (double)pos;
        ch->play_pos = sample_pos;
        // Rewinding a finished reused channel must make it playable again!
        if (ch->sound && (ch->sound->length_samples > 0 || ch->sound->decoded_samples > 0 || ch->sound->decoding)) {
            if (!ch->playing) g_fmod.total_replays++;
            ch->playing = true;
            ch->pending_end_cb = false;
            ch->retired = false;
            ch->delay_start = 0;
            ch->delay_end = 0;
            if (ch->group) ch->group->was_playing = true;
        }
    }
    ret_stdcall(ctx, 3, 0);
}
static void fmod_ch_getPosition(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1), unit = stack_arg(ctx, 2);
    uint32_t val = 0;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.channels.find(h); it != g_fmod.channels.end()) {
        double sp = it->second->play_pos;
        val = (unit == FMOD_TIMEUNIT_MS)       ? (uint32_t)(sp / 44.1)
            : (unit == FMOD_TIMEUNIT_PCMBYTES) ? (uint32_t)(sp * 4.0)
            : (unit == FMOD_TIMEUNIT_PCM)      ? (uint32_t)sp
            : (uint32_t)sp;
    }
    if (p) MEM32(p) = val;
    ret_stdcall(ctx, 3, 0);
}

static void fmod_grp_release(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    auto gi = g_fmod.groups.find(h);
    if (gi != g_fmod.groups.end() && gi->second != g_fmod.master_group) {
        FmodChannelGroup* grp = gi->second;
        for (auto& ckv : g_fmod.channels) {
            if (ckv.second && ckv.second->group == grp) {
                ckv.second->playing = false;
                ckv.second->pending_end_cb = false;
                ckv.second->callback_va = 0;
                ckv.second->group = g_fmod.master_group;
                ckv.second->retired = true;
            }
        }
        uint32_t gh = grp->guest_handle;
        delete grp;
        g_fmod.groups.erase(gi);
        if (gh) guest_free(gh);
    }
    ret_stdcall(ctx, 1, 0);
}

static void fmod_snd_release(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0);
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    auto sit = g_fmod.sounds.find(h);
    if (sit != g_fmod.sounds.end()) {
        auto snd = sit->second;
        snd->released = true;
        for (auto& ckv : g_fmod.channels) {
            if (ckv.second && ckv.second->sound == snd) {
                ckv.second->playing = false;
                ckv.second->pending_end_cb = false;
                ckv.second->callback_va = 0;
                ckv.second->sound.reset();
                ckv.second->retired = true;
            }
        }
        g_fmod.sounds.erase(sit);
        if (h) guest_free(h);
    }
    ret_stdcall(ctx, 1, 0);
}
static void fmod_snd_getLength(CpuCtx* ctx) {
    uint32_t h = stack_arg(ctx, 0), p = stack_arg(ctx, 1), unit = stack_arg(ctx, 2);
    uint32_t len = 1000;
    std::lock_guard<std::mutex> lk(g_fmod.mtx);
    if (auto it = g_fmod.sounds.find(h); it != g_fmod.sounds.end()) {
        uint32_t samples = std::max(it->second->length_samples, it->second->decoded_samples);
        len = (unit == FMOD_TIMEUNIT_MS)       ? (uint32_t)(samples / 44.1)
            : (unit == FMOD_TIMEUNIT_PCMBYTES) ? (uint32_t)(samples * 4u)
            : (unit == FMOD_TIMEUNIT_PCM)      ? samples
            : samples;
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

// Generic ok stubs for remaining DSP/Reverb/Doppler setters with exact stdcall arg counts
static void fmod_ok1(CpuCtx* ctx) { ret_stdcall(ctx, 1, 0); }
static void fmod_ok2(CpuCtx* ctx) { ret_stdcall(ctx, 2, 0); }
static void fmod_ok3(CpuCtx* ctx) { ret_stdcall(ctx, 3, 0); }

// Guest bugfix hook for Voice::Stop (0x005276D0):
// Original game code calls setCallback(NULL) + stop(ch) + clears voice->channel without decrementing
// SoundResource::active_instances ([soundRes + 0x38]), unlike Voice::~Voice (0x005278D0) and Voice::OnEnd (0x00527440).
// Every level load / death / respawn calls SoundSetManager::StopAll() -> Voice::Stop(), permanently leaking instance slots
// until active_instances >= max_instances and sounds (respawn, torches/fires, gears, jumpers, NPCs) stop playing completely!
static RecompFn g_orig_voice_stop = nullptr;
static void hook_voice_stop(CpuCtx* ctx) {
    uint32_t voice_va = ctx->ecx;
    if (voice_va) {
        uint32_t ch_va = MEM32(voice_va + 0x40u);
        if (ch_va) {
            uint32_t res_va = MEM32(voice_va + 0x3Cu);
            if (res_va) {
                uint32_t active = MEM32(res_va + 0x38u);
                if (active > 0u) {
                    MEM32(res_va + 0x38u) = active - 1u;
                    if (g_debug_audio) {
                        std::printf("[fmod_dbg] Voice::Stop fixed active_instances leak on res=0x%08X (%u -> %u)\n",
                                    res_va, active, active - 1u);
                    }
                }
            }
        }
    }
    if (g_orig_voice_stop) g_orig_voice_stop(ctx);
}

void register_fmod_stubs() {
    thunk_hook_guest_fn(0x005276D0u, hook_voice_stop, &g_orig_voice_stop);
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
    F("?createStream@System@FMOD@@QAG?AW4FMOD_RESULT@@PBDIPAUFMOD_CREATESOUNDEXINFO@@PAPAVSound@2@@Z", fmod_sys_createStream);
    F("?getDSPBufferSize@System@FMOD@@QAG?AW4FMOD_RESULT@@PAIPAH@Z", fmod_sys_getDSPBufferSize);
    F("?getDSPClock@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_K0@Z", fmod_cc_getDSPClock);
    F("?getDefaults@Sound@FMOD@@QAG?AW4FMOD_RESULT@@PAMPAH@Z", fmod_snd_getDefaults);
    F("?getDelay@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PA_K0PA_N@Z", fmod_cc_getDelay);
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
    F("?release@ChannelGroup@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_grp_release);
    F("?release@DSP@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_ok1);
    F("?release@Sound@FMOD@@QAG?AW4FMOD_RESULT@@XZ", fmod_snd_release);
    F("?removeDSP@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PAVDSP@2@@Z", fmod_ok2);
    F("?set3DAttributes@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@PBUFMOD_VECTOR@@00@Z", fmod_cc_set3DAttributes);
    F("?set3DDopplerLevel@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@M@Z", fmod_ok2);
    F("?set3DMinMaxDistance@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@MM@Z", fmod_cc_set3DMinMaxDistance);
    F("?set3DSettings@System@FMOD@@QAG?AW4FMOD_RESULT@@MMM@Z", fmod_sys_set3DSettings);
    F("?setCallback@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@P6G?AW43@PAUFMOD_CHANNELCONTROL@@W4FMOD_CHANNELCONTROL_TYPE@@W4FMOD_CHANNELCONTROL_CALLBACK_TYPE@@PAX3@Z@Z", fmod_cc_setCallback);
    F("?setChannelGroup@Channel@FMOD@@QAG?AW4FMOD_RESULT@@PAVChannelGroup@2@@Z", fmod_ch_setChannelGroup);
    F("?setDelay@ChannelControl@FMOD@@QAG?AW4FMOD_RESULT@@_K0_N@Z", fmod_cc_setDelay);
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
